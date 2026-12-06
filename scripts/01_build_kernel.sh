#!/usr/bin/env bash
# Step 1: 100% kABI 同构重编 GKI 6.18.21 内核（复用原厂全部 vendor_dlkm 模块）
# 特点：
#   - 自动从 unpacked/boot_a/kernel 解析构建号与完整 release 字符串
#   - 自动从 ci.android.com 拉取对应 manifest 与 vmlinux.symvers（强制 4503 符号 0 差异门禁）
#   - 从原厂 bzImage 提取 Google GKI X.509 公钥证书，使原厂模块无需重签直接加载
#   - 合入 patches/kernel/ 下 4 个精选补丁（含 #UD 指令模拟与 framebuffer 交接）
#   - 增量开启 Kled (i915/simpledrm/fbcon/pwm) 与 QEMU (virtio-gpu/input/net/vgem/ahci) 驱动
set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd curl git tar python3 openssl patch make cmake pigz zstd lz4 gzip xz

KDIR="$KERNEL_DIR"
PATCH_DIR="$PATCHES_DIR/kernel"
OUT="$KDIR/out-kled"
BOOT_KERNEL="$UNPACKED_DIR/boot_a/kernel"
IKCFG="$UNPACKED_DIR/boot_a/ikconfig"
G="${AOSP_BASE_URL:-https://android.googlesource.com}"

[ -s "$BOOT_KERNEL" ] && [ -s "$IKCFG" ] || {
  echo "缺少 unpacked/boot_a/{kernel,ikconfig}，请先运行 ./scripts/00_download_and_unpack.sh" >&2
  exit 1
}

# 自动从原厂 kernel 解析精确的 GKI release 字符串和 CI build ID（如 ab16560873 -> 16560873）
REL="${GKI_RELEASE:-$(strings "$BOOT_KERNEL" | grep -oE '6\.[0-9]+\.[0-9]+-android[0-9]+-[0-9]+-g[0-9a-f]+-ab[0-9]+' | head -n1)}"
[ -n "$REL" ] || {
  echo "无法从 $BOOT_KERNEL 自动解析 GKI release 字符串，可通过环境变量 GKI_RELEASE 手动指定" >&2
  exit 1
}
BID="${GKI_BUILD_ID:-${REL##*-ab}}"
log "目标原厂 GKI 内核: $REL (CI build $BID)"

SRC="$KDIR/src-$BID"
MANIFEST="$KDIR/manifest_$BID.xml"
SYMVERS_REF="$KDIR/vmlinux.symvers-$BID"
CERTS="$KDIR/gki-certs.pem"

mkdir -p "$SRC/bin" "$OUT"

# --- 步骤 0: 从 Android CI 下载同构建号 manifest 与黄金 vmlinux.symvers ---
if [ ! -s "$MANIFEST" ]; then
  log "从 ci.android.com 下载 manifest_$BID.xml..."
  curl -fsSL --retry 3 -o "$MANIFEST.part" \
    "https://ci.android.com/builds/submitted/$BID/kernel_x86_64/latest/raw/manifest_$BID.xml"
  mv "$MANIFEST.part" "$MANIFEST"
fi
if [ ! -s "$SYMVERS_REF" ]; then
  log "从 ci.android.com 下载黄金 kABI 校验表 vmlinux.symvers ($BID)..."
  curl -fsSL --retry 3 -o "$SYMVERS_REF.part" \
    "https://ci.android.com/builds/submitted/$BID/kernel_x86_64/latest/raw/vmlinux.symvers"
  mv "$SYMVERS_REF.part" "$SYMVERS_REF"
fi

rev() {
  grep -oE "<project [^>]*name=\"$1\"[^>]*" "$MANIFEST" | grep -oE 'revision="[^"]+"' | cut -d'"' -f2
}

# --- 步骤 1: 从原厂 boot_a/kernel 提取 Google GKI X.509 公钥证书 ---
if [ ! -s "$CERTS" ]; then
  log "从原厂 boot_a/kernel 提取 vmlinux 与 GKI X.509 公钥证书..."
  python3 - "$BOOT_KERNEL" "$CERTS" <<'PY'
import sys, subprocess, re
bz = open(sys.argv[1], "rb").read()
vmlinux = None
for sig, cmd in [
    (b"\x28\xb5\x2f\xfd", ["zstd", "-dc"]),
    (b"\x02\x21\x4c\x18", ["lz4", "-dc"]),
    (b"\x1f\x8b\x08", ["gzip", "-dc"]),
    (b"\xfd7zXZ\x00", ["xz", "-dc"]),
]:
    pos = 0
    while True:
        idx = bz.find(sig, pos)
        if idx == -1: break
        pos = idx + 1
        p = subprocess.run(cmd, input=bz[idx:], capture_output=True)
        if len(p.stdout) > 10 * 1024 * 1024 and p.stdout[:4] == b"\x7fELF":
            vmlinux = p.stdout
            break
    if vmlinux: break
if not vmlinux:
    raise SystemExit("无法从 bzImage 解出 vmlinux ELF")
pems = []
for m in re.finditer(rb"\x30\x82..\x30\x82", vmlinux, re.DOTALL):
    off = m.start()
    ln = (vmlinux[off+2] << 8) + vmlinux[off+3] + 4
    if ln >= 4096 or off + ln > len(vmlinux): continue
    r = subprocess.run(["openssl", "x509", "-inform", "DER", "-outform", "PEM"], input=vmlinux[off:off+ln], capture_output=True)
    if r.returncode == 0 and b"BEGIN CERTIFICATE" in r.stdout:
        pem = r.stdout.decode()
        if pem not in pems:
            pems.append(pem)
if not pems:
    raise SystemExit("未在 vmlinux 中找到有效 X.509 证书")
open(sys.argv[2], "w").write("".join(pems))
print(f"成功提取 {len(pems)} 张 GKI X.509 证书 -> {sys.argv[2]}")
PY
fi

# --- 步骤 2: 拉取与原厂完全一致的源码和工具链 ---
fetch_tar() {
  local url=$1 dst=$2 tries=${3:-3} i
  for ((i = 1; i <= tries; i++)); do
    log "下载 $(basename "$dst") (第 $i/$tries 次)..."
    if curl -fsSL --retry 3 -o "$dst.tgz" "$url" && rm -rf "$dst.tmp" && mkdir -p "$dst.tmp" && tar -I pigz -xmf "$dst.tgz" -C "$dst.tmp"; then
      rm -f "$dst.tgz"
      mv "$dst.tmp" "$dst"
      log "完成 $(basename "$dst")"
      return 0
    fi
    log "失败: $(basename "$dst") (第 $i/$tries 次)"
    rm -rf "$dst.tmp" "$dst.tgz"
    [ "$i" = "$tries" ] || sleep 5
  done
  return 1
}

get_common() {
  [ -d "$SRC/common" ] && return 0
  fetch_tar "$G/kernel/common/+archive/$(rev kernel/common).tar.gz" "$SRC/common" "$1"
}

get_clang() {
  [ -d "$SRC/clang" ] && return 0
  local cname crev git_url
  cname="clang-$(grep -oE 'based on r[0-9a-z]+' "$IKCFG" | head -1 | cut -d' ' -f3)"
  crev=$(rev platform/prebuilts/clang/host/linux-x86)
  git_url="${AOSP_CLANG_GIT_URL:-$G/platform/prebuilts/clang/host/linux-x86}"
  log "稀疏检出 $cname (@ $crev)..."
  rm -rf "$SRC/clang-git" "$SRC/clang.tgz"
  if git init -q "$SRC/clang-git" \
    && git -C "$SRC/clang-git" remote add origin "$git_url" \
    && git -C "$SRC/clang-git" sparse-checkout init --cone \
    && git -C "$SRC/clang-git" sparse-checkout set "$cname" \
    && git -C "$SRC/clang-git" fetch --depth=1 --filter=blob:none origin "$crev" \
    && git -C "$SRC/clang-git" checkout -q FETCH_HEAD \
    && [ -x "$SRC/clang-git/$cname/bin/clang" ]; then
    mv "$SRC/clang-git/$cname" "$SRC/clang"
    rm -rf "$SRC/clang-git"
    log "完成 clang: $("$SRC/clang/bin/clang" --version | head -n 1)"
    return 0
  fi
  rm -rf "$SRC/clang-git"
  fetch_tar "$G/platform/prebuilts/clang/host/linux-x86/+archive/$crev/$cname.tar.gz" "$SRC/clang" "$1"
}

get_rust() {
  [ -d "$SRC/rust" ] && return 0
  local rrev rver rbuild d
  rrev=$(rev platform/prebuilts/rust-toolchain/linux-x86)
  rver=$(grep -oE 'rustc [0-9.]+' "$IKCFG" | head -1 | cut -d' ' -f2)
  rbuild=$(grep -oE 'Toolchain version [0-9]+' "$IKCFG" | head -1 | awk '{print $3}')
  for d in $(curl -fsSL "$G/platform/prebuilts/rust-toolchain/linux-x86/+/$rrev/?format=JSON" | tail -c +5 | grep -oE "\"$rver[^\"]*\"" | tr -d '"' | sort -r); do
    fetch_tar "$G/platform/prebuilts/rust-toolchain/linux-x86/+archive/$rrev/$d.tar.gz" "$SRC/rust-$d" "$1" || return 1
    if "$SRC/rust-$d/bin/rustc" --version | grep -q "$rbuild"; then
      mv "$SRC/rust-$d" "$SRC/rust"
      log "匹配 Rust 工具链: $d"
      return 0
    fi
    rm -rf "$SRC/rust-$d"
  done
  echo "未找到匹配构建 $rbuild 的 Rust 工具链" >&2
  return 1
}

get_bindgen() {
  [ -x "$SRC/bin/bindgen" ] && return 0
  log "下载 bindgen..."
  curl -fsSL "$G/platform/prebuilts/clang-tools/+/$(rev platform/prebuilts/clang-tools)/linux-x86/bin/bindgen?format=TEXT" \
    | base64 -d > "$SRC/bin/bindgen.tmp"
  chmod +x "$SRC/bin/bindgen.tmp"
  mv "$SRC/bin/bindgen.tmp" "$SRC/bin/bindgen"
  log "完成 bindgen"
}

get_pahole() {
  [ -x "$SRC/bin/pahole" ] && return 0
  local pver
  pver="v$(grep -oE 'CONFIG_PAHOLE_VERSION=[0-9]+' "$IKCFG" | cut -d= -f2 | sed -E 's/^([0-9])([0-9]+)$/\1.\2/')"
  log "源码编译 pahole $pver..."
  local t; t=$(mktemp -d)
  (
    trap 'rm -rf "$t"' EXIT
    git clone -q --depth 1 -b "$pver" https://github.com/acmel/dwarves.git "$t/src" \
      || git clone -q --depth 1 -b "$pver" https://git.kernel.org/pub/scm/devel/pahole/pahole.git "$t/src"
    cmake -S "$t/src" -B "$t/b" -D__LIB=lib -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release >/dev/null
    make -C "$t/b" -s -j"$(nproc)" pahole >/dev/null
    cp "$t/b/pahole" "$SRC/bin/pahole"
  )
  log "完成 pahole: $("$SRC/bin/pahole" --version)"
}

log "开始并行拉取 GKI 源码与完全匹配的工具链..."
pids=()
for fn in get_common get_clang get_rust get_bindgen get_pahole; do
  "$fn" 1 &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid" || true; done

for fn in get_common get_clang get_rust get_bindgen get_pahole; do
  "$fn" 3
done

# --- 步骤 3: 应用 patches/kernel/ 下的精选补丁 ---
APPLIED="$SRC/.kled-applied"
mkdir -p "$APPLIED"
for p in "$PATCH_DIR"/*.patch; do
  [ -e "$p" ] || continue
  base=$(basename "$p")
  if [ -e "$APPLIED/$base" ] && cmp -s "$p" "$APPLIED/$base"; then
    continue
  fi
  [ -e "$APPLIED/$base" ] && { patch -d "$SRC/common" -p1 -R -s < "$APPLIED/$base"; rm -f "$APPLIED/$base"; }
  if patch -d "$SRC/common" -p1 -R -s -f --dry-run < "$p" >/dev/null 2>&1; then
    log "补丁 $base 已存在于源码中，跳过"
  else
    log "应用补丁: $base"
    patch -d "$SRC/common" -p1 -s -N < "$p"
  fi
  cp "$p" "$APPLIED/$base"
done

# --- 步骤 4: 配置并同构编译 Kled + QEMU 精简 GKI 内核 ---
export PATH="$SRC/clang/bin:$SRC/rust/bin:$SRC/bin:$PATH"
export LIBCLANG_PATH="$SRC/clang/lib"

OBJ="$SRC/out-kled"
mkdir -p "$OBJ"
MK=(make -C "$SRC/common" -j"$(nproc)" LLVM=1 LLVM_IAS=1 ARCH=x86_64 O="$OBJ" KBUILD_GENDWARFKSYMS_STABLE=1)

cp "$IKCFG" "$OBJ/.config"
cp "$OBJ/.config" "$OBJ/.config.orig"
SC() { "$SRC/common/scripts/config" --file "$OBJ/.config" "$@"; }

SC --set-str LOCALVERSION "-${REL#*-}"
SC -d TRIM_UNUSED_KSYMS -d MODULE_SIG_FORCE
SC --set-str SYSTEM_TRUSTED_KEYS "$(realpath "$CERTS")"

# Kled (Intel Comet Lake-U i915) + QEMU (virtio-gpu/input/net/vgem) 精准增量配置
for c in SYSFB SYSFB_SIMPLEFB DRM_SIMPLEDRM VT VT_CONSOLE FB FRAMEBUFFER_CONSOLE DRM_FBDEV_EMULATION PWM X86_PM_TIMER; do
  SC -e "$c"
done
for c in DRM_I915 DRM_VIRTIO_GPU VIRTIO_INPUT VIRTIO_NET DRM_VGEM ATA SATA_AHCI; do
  SC -m "$c"
done

"${MK[@]}" olddefconfig >/dev/null
for f in $(grep -oE '_LIST="[^"]+"' "$OBJ/.config" | cut -d'"' -f2); do
  [ -e "$SRC/common/$f" ] || : > "$SRC/common/$f"
done

log "开始编译 bzImage 与精简模块 (使用 $(nproc) 线程，完整日志见 $KDIR/build.log)..."
if ! "${MK[@]}" bzImage modules > "$KDIR/build.log" 2>&1; then
  log "内核编译失败！最后 60 行日志:"
  tail -n 60 "$KDIR/build.log" >&2
  exit 1
fi
grep -E 'WARNING: modpost|error:' "$KDIR/build.log" | head -n 20 || true

# --- 步骤 5: 严格校验全部 GKI 导出符号 kABI CRC 0 差异 ---
bad=$(awk 'NR==FNR {crc[$2]=$1; next} ($2 in crc) && crc[$2] != $1 {n++; if (n<=10) print "  CRC 差异: " $2 > "/dev/stderr"} END {print n+0}' \
      "$SYMVERS_REF" "$OBJ/Module.symvers")
total=$(wc -l < "$SYMVERS_REF")
log "kABI 黄金校验结果: $bad / $total 个 GKI 导出符号存在差异"
if [ "$bad" != "0" ]; then
  echo "致命错误：kABI 被破坏！原厂 vendor_dlkm 模块将无法加载。" >&2
  exit 1
fi

# --- 步骤 6: 收集输出产物 ---
rm -rf "$OUT/modroot"
cp "$OBJ/arch/x86/boot/bzImage" "$OUT/kernel"
cp "$OBJ/Module.symvers" "$OUT/Module.symvers"
cat "$OBJ/include/config/kernel.release" > "$OUT/kernel.release"
"${MK[@]}" INSTALL_MOD_PATH="$OUT/modroot" INSTALL_MOD_STRIP=1 modules_install >/dev/null

log "Step 1 内核编译与 kABI 校验全部成功！内核: $(cat "$OUT/kernel.release") ($(du -h "$OUT/kernel" | cut -f1))"
