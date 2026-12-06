#!/usr/bin/env bash
# Step 10 [可选 / OTA 更新]: 在宿主机离线拉取 Google 官方增量/全量 OTA 并直接对纯净 raw/*.img 打补丁
# 特点：
#   - 零改动原始只读恢复镜像，无需复制 19 GB 母版
#   - 逐分区 SHA-256 强校验 -> 输出 raw-ota/<BUILD_ID>/ 与非 root 审计视图 unpacked-ota/<BUILD_ID>/
#   - 自动运行全套兼容性与安全体检（内核 KMI & 全部 dlkm 模块 CRC 冲突检测、BoringSSL/bionic ABI、功耗墙/固件服务）
#
# 用法：
#   ./scripts/10_ota_update_raw.sh                 # 基于当前 raw/ (或 RAW_SRC 指定的上一版 raw-ota/...) 检查并打补丁
#   RAW_SRC=raw-ota/CL3B.xxx UNP_SRC=unpacked-ota/CL3B.xxx ./scripts/10_ota_update_raw.sh
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd curl python3 sha1sum sha256sum fsck.erofs readelf modprobe strings

RAW_SRC="${RAW_SRC:-$RAW_DIR}"
UNP_SRC="${UNP_SRC:-$UNPACKED_DIR}"
OTA_CACHE="$DL_DIR/ota-cache"
OTATOOLS="$TOOLS_DIR/otatools"
HELPER="$SCRIPT_DIR/lib/ota_helper.py"

mkdir -p "$OTA_CACHE" "$TOOLS_DIR"

# 1. 查询官方最新 OTA
PROD_PROP="$UNP_SRC/product_a/etc/build.prop"
[ -f "$PROD_PROP" ] || { echo "缺少 $PROD_PROP，请先运行 00_download_and_unpack.sh 或指定 UNP_SRC" >&2; exit 1; }
CUR_FP=$(grep '^ro.product.build.fingerprint=' "$PROD_PROP" | cut -d= -f2)
CUR_TS=$(grep '^ro.product.build.date.utc=' "$PROD_PROP" | cut -d= -f2)

log "[1/6] 向 Google Checkin 查询最新 OTA (当前: $CUR_FP)..."
eval "$(python3 "$HELPER" checkin "$CUR_FP" "${CUR_TS:-0}")"
[ -n "${OTA_PKG:-}" ] || { log "当前版本已是最新，Google 未推送更高版本更新。"; exit 0; }

TGT_VER=$(echo "$OTA_NFO" | cut -d/ -f4)
TGT_INC=$(echo "$OTA_NFO" | cut -d/ -f5 | cut -d: -f1)
log "  发现官方 $OTA_TYPE 更新: $TGT_VER ($TGT_INC, patch $OTA_PATCH, $((OTA_SIZE / 1000000)) MB)"
log "  下载地址: $OTA_PKG"

# 2. 下载 OTA 压缩包并强校验 SHA-1（文件名即 SHA-1）
OTA_ZIP="$OTA_CACHE/${OTA_PKG##*/}"
EXPECT_SHA1="$(basename "$OTA_ZIP" .zip)"
if [ ! -f "$OTA_ZIP" ] || [ "$(sha1sum "$OTA_ZIP" | cut -d' ' -f1)" != "$EXPECT_SHA1" ]; then
  log "[2/6] 下载 OTA 包 (${OTA_PKG##*/}, $((OTA_SIZE / 1000000)) MB)..."
  rm -f "$OTA_ZIP.part" "$OTA_ZIP.aria2"
  if command -v aria2c >/dev/null 2>&1; then
    PROXY_ARG=()
    [ -n "${https_proxy:-}" ] && PROXY_ARG=(--all-proxy="$https_proxy")
    aria2c "${PROXY_ARG[@]}" -x 16 -s 16 -k 1M --max-tries=5 --retry-wait=2 \
      --summary-interval=5 --allow-overwrite=true --auto-file-renaming=false \
      -d "$OTA_CACHE" -o "$(basename "$OTA_ZIP").part" "$OTA_PKG"
  else
    curl -fL -C - --retry 5 --progress-bar -o "$OTA_ZIP.part" "$OTA_PKG"
  fi
  mv "$OTA_ZIP.part" "$OTA_ZIP"
  GOT_SHA1=$(sha1sum "$OTA_ZIP" | cut -d' ' -f1)
  [ "$GOT_SHA1" = "$EXPECT_SHA1" ] || { echo "OTA SHA-1 校验失败: got=$GOT_SHA1 want=$EXPECT_SHA1" >&2; exit 1; }
  log "  OTA SHA-1 校验通过: $GOT_SHA1"
else
  log "[2/6] 复用已校验通过的 OTA 包: $(basename "$OTA_ZIP")"
fi

# 3. 准备 AOSP 官方预编译 ota_extractor（优先 HTTP Range 远程精准抽取 ~15 MB，失败回落整包解压）
EXTRACTOR="$OTATOOLS/bin/ota_extractor"
if [ ! -x "$EXTRACTOR" ]; then
  log "[3/6] 从 AOSP CI 获取官方 ota_extractor + lib64..."
  ST=$(curl -fsS --retry 3 "https://ci.android.com/builds/branches/aosp-android-latest-release/status.json")
  TGT=$(python3 -c 'import sys,json; print([t["name"] for t in json.load(sys.stdin)["targets"] if "x86_64" in t["name"] and "phone" in t["name"]][0])' <<<"$ST")
  BID=$(python3 -c 'import sys,json; print([t["last_known_good_build"] for t in json.load(sys.stdin)["targets"] if t["name"]==sys.argv[1]][0])' "$TGT" <<<"$ST")
  OT_URL="https://ci.android.com/builds/submitted/$BID/$TGT/latest/raw/otatools.zip"
  log "  目标 AOSP CI build=$BID ($TGT)"

  rm -rf "$OTATOOLS"; mkdir -p "$OTATOOLS"
  if ! python3 "$HELPER" fetch-otatools "$OT_URL" "$OTATOOLS"; then
    log "  HTTP Range 抽取未成功，回落下载完整 otatools.zip..."
    need_cmd unzip
    if command -v aria2c >/dev/null 2>&1; then
      PROXY_ARG=()
      [ -n "${https_proxy:-}" ] && PROXY_ARG=(--all-proxy="$https_proxy")
      aria2c "${PROXY_ARG[@]}" -x 16 -s 16 -k 2M --max-tries=5 --allow-overwrite=true --auto-file-renaming=false \
        -d "$OTA_CACHE" -o "otatools.zip.part" "$OT_URL"
    else
      curl -fL -C - --retry 5 --progress-bar -o "$OTA_CACHE/otatools.zip.part" "$OT_URL"
    fi
    mv "$OTA_CACHE/otatools.zip.part" "$OTA_CACHE/otatools.zip"
    unzip -q -o "$OTA_CACHE/otatools.zip" 'bin/ota_extractor' 'lib64/*' -d "$OTATOOLS"
    rm -f "$OTA_CACHE/otatools.zip"
  fi
  chmod 0755 "$EXTRACTOR"
  echo "$BID $TGT" > "$OTATOOLS/BUILD"
  log "  ota_extractor 就绪 -> $EXTRACTOR"
else
  log "[3/6] 复用已缓存的 $EXTRACTOR ($(cat "$OTATOOLS/BUILD" 2>/dev/null || echo ok))"
fi

# 4. 对纯净 raw/*.img 逐分区运行 ota_extractor 并核验目标 SHA-256
RAW_NEW="$REPO_ROOT/raw-ota/$TGT_VER"
UNP_NEW="$REPO_ROOT/unpacked-ota/$TGT_VER"
mkdir -p "$RAW_NEW" "$UNP_NEW"

POFF=$(python3 "$HELPER" payload-offset "$OTA_ZIP")
WORK=$(mktemp -d "$OTA_CACHE/work.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/in" "$WORK/out"

log "[4/6] 开始逐分区离线打官方 $OTA_TYPE 补丁 (payload offset=$POFF)..."
while read -r name old_sz new_sz; do
  [ -n "$name" ] || continue
  dst="$RAW_NEW/${name}_a.img"
  read -r want_sz want_sha < <(python3 "$HELPER" payload-target "$OTA_ZIP" "$name")

  if [ -f "$dst" ] && [ "$(stat -c %s "$dst")" = "$want_sz" ] && [ "$(sha256sum "$dst" | cut -d' ' -f1)" = "$want_sha" ]; then
    log "  [复用] ${name}_a.img ($((want_sz / 1048576)) MiB, SHA-256 已匹配)"
    continue
  fi

  rm -rf "$WORK/in"/* "$WORK/out"/*
  if [ "$old_sz" -gt 0 ]; then
    src="$RAW_SRC/${name}_a.img"
    [ -f "$src" ] || { echo "缺少源分区: $src" >&2; exit 1; }
    src_sz=$(stat -c %s "$src")
    if [ "$src_sz" -eq "$old_sz" ]; then
      ln -s "$src" "$WORK/in/$name.img"
    elif [ "$src_sz" -gt "$old_sz" ]; then
      dd if="$src" of="$WORK/in/$name.img" bs=4M iflag=count_bytes count="$old_sz" status=none
    else
      echo "源分区 $src 大小 ($src_sz) 小于补丁期望 ($old_sz)" >&2
      exit 1
    fi
  fi

  "$EXTRACTOR" --payload "$OTA_ZIP" --payload_offset "$POFF" \
    --input_dir "$WORK/in" --output_dir "$WORK/out" --partitions "$name" \
    </dev/null 2> >(grep -v '^\[.*INFO:' >&2 || true)

  out_f="$WORK/out/$name.img"
  got_sz=$(stat -c %s "$out_f")
  got_sha=$(sha256sum "$out_f" | cut -d' ' -f1)
  if [ "$got_sz" != "$want_sz" ] || [ "$got_sha" != "$want_sha" ]; then
    echo "致命错误: ${name}_a 校验失败! size=$got_sz/$want_sz sha256=$got_sha/$want_sha" >&2
    exit 1
  fi
  mv "$out_f" "$dst"
  log "  [OK]   ${name}_a.img ($((old_sz / 1048576)) -> $((new_sz / 1048576)) MiB, SHA-256 100% 匹配)"
done < <(python3 "$HELPER" payload-parts "$OTA_ZIP")

for f in "$RAW_SRC"/*.img; do
  base=$(basename "$f")
  [ -e "$RAW_NEW/$base" ] || cp -a "$f" "$RAW_NEW/$base"
done

# 5. 解包新版非 root 审计视图
log "[5/6] 提取新版 boot_a/kernel、ikconfig 与非 root 审计视图到 $UNP_NEW..."
mkdir -p "$UNP_NEW/boot_a"
python3 - "$RAW_NEW/boot_a.img" "$UNP_NEW/boot_a/kernel" "$UNP_NEW/boot_a/ikconfig" <<'PY'
import gzip, struct, subprocess, sys
boot_img, out_k, out_cfg = sys.argv[1:4]
with open(boot_img, "rb") as f:
    hdr = f.read(4096)
    ksize = struct.unpack("<I", hdr[8:12])[0]
    kblob = f.read(ksize)
open(out_k, "wb").write(kblob)
vmlinux = None
for sig, cmd in [(b"\x28\xb5\x2f\xfd", ["zstd", "-dc"]), (b"\x02\x21\x4c\x18", ["lz4", "-dc"]), (b"\x1f\x8b\x08", ["gzip", "-dc"])]:
    pos = 0
    while True:
        idx = kblob.find(sig, pos)
        if idx == -1: break
        pos = idx + 1
        p = subprocess.run(cmd, input=kblob[idx:], capture_output=True)
        if len(p.stdout) > 10 * 1024 * 1024 and p.stdout[:4] == b"\x7fELF":
            vmlinux = p.stdout; break
    if vmlinux: break
assert vmlinux, "无法解出新版 vmlinux"
s = vmlinux.find(b"IKCFG_ST"); e = vmlinux.find(b"IKCFG_ED", s)
open(out_cfg, "w").write(gzip.decompress(vmlinux[s + 8 : e]).decode("utf-8"))
PY

for part in system_a system_ext_a product_a vendor_a; do
  rm -rf "$UNP_NEW/$part"
  fsck.erofs --extract="$UNP_NEW/$part" --no-preserve-owner "$RAW_NEW/${part}.img" >/dev/null
done

# 6. 全面兼容性与安全体检
log "[6/6] 生成 $TGT_VER 兼容性与安全体检报告..."
OLD_KREL=$(strings "$UNP_SRC/boot_a/kernel" | grep -oE '6\.[0-9]+\.[0-9]+-android[0-9]+-[0-9]+-g[0-9a-f]+-ab[0-9]+' | head -n1 || true)
NEW_KREL=$(strings "$UNP_NEW/boot_a/kernel" | grep -oE '6\.[0-9]+\.[0-9]+-android[0-9]+-[0-9]+-g[0-9a-f]+-ab[0-9]+' | head -n1 || true)
OLD_KMI=$(echo "$OLD_KREL" | cut -d- -f1-3)
NEW_KMI=$(echo "$NEW_KREL" | cut -d- -f1-3)

echo "============================================================"
echo "目标版本    : $OTA_NFO (patch $OTA_PATCH)"
echo "原厂旧内核  : $OLD_KREL"
echo "原厂新内核  : $NEW_KREL"
if [ "$OLD_KREL" = "$NEW_KREL" ]; then
  echo "内核结论    : [完美复用] 内核完全未变，直接复用现有内核。"
elif [ "$OLD_KMI" = "$NEW_KMI" ]; then
  echo "内核结论    : [同 KMI ($NEW_KMI)] 正在逐个核验新版 dlkm 模块 CRC 兼容性..."
  if [ -f "$KERNEL_DIR/out-kled/Module.symvers" ]; then
    python3 - "$KERNEL_DIR/out-kled/Module.symvers" "$RAW_NEW" <<'PY'
import pathlib, subprocess, sys, tempfile
sym_p, raw_dir = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
symvers = {}
for line in sym_p.read_text().splitlines():
    parts = line.split("\t")
    if len(parts) >= 2:
        symvers[parts[1]] = int(parts[0], 16)
total_bad = 0
for img in ("system_dlkm_a.img", "vendor_dlkm_a.img"):
    with tempfile.TemporaryDirectory() as td:
        subprocess.run(["fsck.erofs", f"--extract={td}", str(raw_dir / img)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        kos = list(pathlib.Path(td).rglob("*.ko"))
        bad = 0
        for ko in kos:
            r = subprocess.run(["modprobe", "--dump-modversions", str(ko)], capture_output=True, text=True)
            for l in r.stdout.splitlines():
                p = l.split()
                if len(p) >= 2 and p[1] in symvers and symvers[p[1]] != int(p[0], 16):
                    bad += 1
        total_bad += bad
        print(f"  {img}: {len(kos)} 个模块, CRC 冲突数={bad}")
if total_bad == 0:
    print("  -> [可免重编复用] 新版全部 dlkm 模块与现有内核 0 CRC 冲突。")
    print("     [关键!] 免重编复用现有内核时，Step 8 必须传入 SYSTEM_DLKM_IMG=raw/system_dlkm_a.img")
    print("     以配对原内核 X.509 GKI 签名，否则 ptp.ko/iwlmvm.ko (Wi-Fi) 与 btbcm.ko (蓝牙) 会因受保护符号被拒！")
else:
    print("  -> [必须重编内核] 检测到符号 CRC 冲突，请使用新内核 build ID 重编。")
PY
  fi
else
  echo "内核结论    : [跨 KMI 升级] 必须按新内核 build ID 重编同构内核！"
fi

syms() {
  readelf --dyn-syms -W "$1" | awk '$7 != "UND" && $5 != "LOCAL" && NF >= 8 {
    sub(/@.*/, "", $8);
    if ($8 != "__llvm_fs_discriminator__") print $8, $4, $5, ($4 == "OBJECT" ? $3 : "")
  }' | LC_ALL=C sort -u
}
if [ -f "$BUILD_DIR/boringssl/out/libcrypto.so" ]; then
  for l in crypto ssl; do
    miss=$(comm -23 <(syms "$UNP_NEW/system_a/system/lib64/lib$l.so") <(syms "$BUILD_DIR/boringssl/out/lib$l.so") | wc -l)
    echo "BoringSSL lib$l.so 缺失符号: $miss"
  done
fi
if [ -f "$BUILD_DIR/emu-assets/system-libs/lib64/libz.so" ]; then
  for rel in lib64/libz.so lib64/bootstrap/libc.so lib64/bootstrap/libm.so lib64/bootstrap/libdl.so lib64/bootstrap/libdl_android.so bin/bootstrap/linker64; do
    miss=$(comm -23 <(syms "$UNP_NEW/system_a/system/$rel") <(syms "$BUILD_DIR/emu-assets/system-libs/$rel") | wc -l)
    echo "Emu $rel 缺失符号: $miss"
  done
fi

echo "新版 vendor_a 功耗墙硬写扫描:"
grep -rnE '^\s*write /sys/.*(intel-rapl|tcc_offset)' "$UNP_NEW/vendor_a/etc/init/" 2>/dev/null || echo "  (无)"
echo "新版 vendor_a 固件/更新相关 init:"
ls "$UNP_NEW/vendor_a/etc/init/" | grep -iE 'flash|futility|vpd|fwupd|ec-exec|ota' || echo "  (无)"
echo "============================================================"
SDLKM_HINT=""
[ "$OLD_KREL" != "$NEW_KREL" ] && SDLKM_HINT=" SYSTEM_DLKM_IMG=$RAW_DIR/system_dlkm_a.img"
echo "完成！新版纯净分区位于: $RAW_NEW"
echo "新版只读审计视图位于  : $UNP_NEW"
echo ""
echo "[升级重要注意事项]"
echo "  - 请勿在 Root 的 /data/adb/service.d/ 或 /data/adb/post-fs-data.d/ 保留修改系统/硬件的开机启动脚本，"
echo "    跨版本 OTA 后极易引发黑屏卡死！如需持久化系统定制，请改入 08_build_uefi_disk.sh 打包进只读分区。"
echo ""
echo "下一步（以 $TGT_VER 为例）："
echo "  1) UNPACKED_DIR=$UNP_NEW OUT_DIR_SETUP=$BUILD_DIR/setup-no-ota-$TGT_VER ./scripts/05_build_setup_no_ota.sh"
echo "  2) sudo RAW_DIR=$RAW_NEW${SDLKM_HINT} UNPACKED_DIR=$UNP_NEW PATCHED_DIR=$BUILD_DIR/erofs-patched-$TGT_VER NOOTA_APK=$BUILD_DIR/setup-no-ota-$TGT_VER/KledSetupNoOta.apk OUT_IMG=$OUT_DIR/kled-alos-uefi-$TGT_VER.img ./scripts/08_build_uefi_disk.sh --clean"
echo "  3) （可选 Root）RAW_DIR=$RAW_NEW ./scripts/09_build_sukisu_initrd.sh <你的_KLED-EFI_PARTUUID> $BUILD_DIR/sukisu/initrd-ksu-$TGT_VER.img internal"
