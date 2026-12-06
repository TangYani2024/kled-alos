#!/usr/bin/env bash
# Step 0: 下载/接收官方 Lapis ALOS 恢复镜像 -> 切出 raw/ _a 槽分区 -> 解包非 root 审计视图 unpacked/ -> 提取 ikconfig -> 编译离线 secilc
# 用法:
#   ./scripts/00_download_and_unpack.sh                                # 自动下载 lapis-user/16833189/recovery.zip
#   ./scripts/00_download_and_unpack.sh /path/to/recovery.zip          # 使用本地已下载的 recovery.zip
#   ./scripts/00_download_and_unpack.sh /path/to/recovery_image.bin    # 使用本地已解压的 .bin 母版
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd curl unzip python3 fsck.erofs git make gcc zstd lz4 gzip xz

RECOVERY_BUILD="${RECOVERY_BUILD:-16833189}"
RECOVERY_DEVICE="${RECOVERY_DEVICE:-lapis}"
RECOVERY_URL="${RECOVERY_URL:-https://dl.google.com/device/recovery/${RECOVERY_DEVICE}-user/${RECOVERY_BUILD}/recovery.zip}"
RECOVERY_ZIP="$IMAGES_DIR/${RECOVERY_DEVICE}-${RECOVERY_BUILD}-recovery.zip"
SELINUX_VER="${SELINUX_VER:-3.11}"

mkdir -p "$IMAGES_DIR" "$RAW_DIR" "$UNPACKED_DIR" "$TOOLS_DIR" "$DL_DIR"

# --- 1. 获取并只读保护官方母版镜像 ---
if [ $# -ge 1 ] && [ -n "${1:-}" ]; then
  INPUT="$1"
  [ -f "$INPUT" ] || { echo "错误: 找不到输入文件 $INPUT" >&2; exit 1; }
  case "$INPUT" in
    *.zip)
      log "[1/5] 使用用户提供的恢复镜像压缩包: $INPUT"
      if [ ! -f "$MOTHER_IMG" ]; then
        unzip -o "$INPUT" "android-desktop_signed_recovery_image.bin" -d "$IMAGES_DIR"
      fi
      ;;
    *.bin)
      log "[1/5] 使用用户提供的原始母版镜像: $INPUT"
      MOTHER_IMG="$(realpath "$INPUT")"
      if [ "$MOTHER_IMG" != "$IMAGES_DIR/android-desktop_signed_recovery_image.bin" ] && [ ! -e "$IMAGES_DIR/android-desktop_signed_recovery_image.bin" ]; then
        ln -s "$MOTHER_IMG" "$IMAGES_DIR/android-desktop_signed_recovery_image.bin"
      fi
      ;;
    *)
      echo "不支持的输入文件格式: $INPUT（仅支持 .zip 或 .bin）" >&2
      exit 1
      ;;
  esac
else
  if [ ! -f "$MOTHER_IMG" ]; then
    if [ ! -f "$RECOVERY_ZIP" ]; then
      log "[1/5] 从 Google 官方地址下载 ${RECOVERY_DEVICE}-user/${RECOVERY_BUILD} 恢复镜像 (~7.3 GiB)..."
      log "      URL: $RECOVERY_URL"
      curl -fL -C - --retry 5 -o "$RECOVERY_ZIP.part" "$RECOVERY_URL"
      mv "$RECOVERY_ZIP.part" "$RECOVERY_ZIP"
    else
      log "[1/5] 复用已下载的 $RECOVERY_ZIP"
    fi
    log "      校验并解压 android-desktop_signed_recovery_image.bin (~18 GiB)..."
    unzip -o "$RECOVERY_ZIP" "android-desktop_signed_recovery_image.bin" -d "$IMAGES_DIR"
  else
    log "[1/5] 检测到已有母版镜像: $MOTHER_IMG"
  fi
fi

# 强制保护母版为只读，杜绝误写
chmod a-w "$MOTHER_IMG" 2>/dev/null || true

# --- 2. 从母版 GPT 与 super (liblp) 精准切出全部 11 个 _a 槽分区到 raw/ ---
log "[2/5] 从母版切出 _a 槽原始分区镜像到 $RAW_DIR..."
python3 - "$MOTHER_IMG" "$RAW_DIR" <<'PY'
import os, struct, sys

src, out_dir = sys.argv[1:3]
direct_parts = ["vbmeta_a", "boot_a", "init_boot_a", "vendor_boot_a", "pvmfw_a"]
super_parts = ["system_a", "system_ext_a", "product_a", "vendor_a", "system_dlkm_a", "vendor_dlkm_a"]

def copy_slice(fin, off, size, dst):
    if os.path.exists(dst) and os.path.getsize(dst) == size:
        print(f"  [复用] {os.path.basename(dst)} ({size/1024**2:.1f} MiB)")
        return
    print(f"  [切出] {os.path.basename(dst)} ({size/1024**2:.1f} MiB)")
    fin.seek(off)
    rem = size
    tmp = dst + ".part"
    with open(tmp, "wb") as fout:
        while rem > 0:
            chunk = fin.read(min(rem, 16 * 1024 * 1024))
            if not chunk:
                raise RuntimeError(f"意外到达文件末尾: {dst}")
            fout.write(chunk)
            rem -= len(chunk)
    os.replace(tmp, dst)

with open(src, "rb") as fin:
    fin.seek(512)
    assert fin.read(8) == b"EFI PART", "输入母版缺少有效 GPT 头"
    fin.seek(512)
    (_, _, _, _, _, _, _, _, _, _, part_lba, num_parts, ent_sz, _) = struct.unpack("<8sIIIIQQQQ16sQIII", fin.read(92))
    fin.seek(part_lba * 512)
    table = fin.read(num_parts * ent_sz)
    gpt = {}
    for i in range(num_parts):
        ent = table[i * ent_sz : (i + 1) * ent_sz]
        tguid, _, s_lba, e_lba, _ = struct.unpack("<16s16sQQQ", ent[:56])
        if tguid == b"\x00" * 16:
            continue
        name = ent[56:128].decode("utf-16le", errors="replace").split("\x00", 1)[0]
        gpt[name] = (s_lba * 512, (e_lba - s_lba + 1) * 512)

    for p in direct_parts:
        if p in gpt:
            off, sz = gpt[p]
            copy_slice(fin, off, sz, os.path.join(out_dir, f"{p}.img"))

    s_off, _ = gpt["super"]
    fin.seek(s_off + 12288)
    mh = fin.read(256)
    m_magic, _, _, h_sz = struct.unpack("<IHHI", mh[:12])
    assert m_magic == 0x414C5030, "super 分区 LP 元数据魔数无效"
    t_sz = struct.unpack("<I", mh[44:48])[0]
    p_off, p_num, p_esz = struct.unpack("<III", mh[80:92])
    e_off, e_num, e_esz = struct.unpack("<III", mh[92:104])
    fin.seek(s_off + 12288 + h_sz)
    tbuf = fin.read(t_sz)
    extents = [struct.unpack("<QIQI", tbuf[e_off + k * e_esz : e_off + k * e_esz + 24]) for k in range(e_num)]
    for pi in range(p_num):
        pe = tbuf[p_off + pi * p_esz : p_off + (pi + 1) * p_esz]
        pname = pe[:36].split(b"\x00", 1)[0].decode()
        _, fext, nexts, _ = struct.unpack("<IIII", pe[36:52])
        if pname in super_parts and nexts > 0:
            if nexts == 1:
                nsec, _, tgt, _ = extents[fext]
                copy_slice(fin, s_off + tgt * 512, nsec * 512, os.path.join(out_dir, f"{pname}.img"))
            else:
                dst = os.path.join(out_dir, f"{pname}.img")
                total = sum(extents[fext + k][0] for k in range(nexts)) * 512
                if os.path.exists(dst) and os.path.getsize(dst) == total:
                    print(f"  [复用] {pname}.img ({total/1024**2:.1f} MiB)")
                    continue
                print(f"  [切出] {pname}.img ({total/1024**2:.1f} MiB, {nexts} extents)")
                tmp = dst + ".part"
                with open(tmp, "wb") as fout:
                    for k in range(nexts):
                        nsec, _, tgt, _ = extents[fext + k]
                        fin.seek(s_off + tgt * 512)
                        rem = nsec * 512
                        while rem > 0:
                            c = fin.read(min(rem, 16 * 1024 * 1024))
                            fout.write(c)
                            rem -= len(c)
                os.replace(tmp, dst)
PY

# --- 3. 提取原厂 boot_a/kernel 与完整 8400+ 行 ikconfig ---
BOOT_UNP="$UNPACKED_DIR/boot_a"
mkdir -p "$BOOT_UNP"
if [ ! -s "$BOOT_UNP/kernel" ] || [ ! -s "$BOOT_UNP/ikconfig" ]; then
  log "[3/5] 从 raw/boot_a.img 提取原厂 kernel 与 ikconfig..."
  python3 - "$RAW_DIR/boot_a.img" "$BOOT_UNP/kernel" "$BOOT_UNP/ikconfig" <<'PY'
import gzip, struct, subprocess, sys

boot_img, out_k, out_cfg = sys.argv[1:4]
with open(boot_img, "rb") as f:
    hdr = f.read(4096)
    assert hdr[:8] == b"ANDROID!", "boot_a.img 魔数无效"
    ksize = struct.unpack("<I", hdr[8:12])[0]
    kblob = f.read(ksize)
open(out_k, "wb").write(kblob)

vmlinux = None
for sig, cmd in [
    (b"\x28\xb5\x2f\xfd", ["zstd", "-dc"]),
    (b"\x02\x21\x4c\x18", ["lz4", "-dc"]),
    (b"\x1f\x8b\x08", ["gzip", "-dc"]),
    (b"\xfd7zXZ\x00", ["xz", "-dc"]),
]:
    pos = 0
    while True:
        idx = kblob.find(sig, pos)
        if idx == -1:
            break
        pos = idx + 1
        p = subprocess.run(cmd, input=kblob[idx:], capture_output=True)
        if len(p.stdout) > 10 * 1024 * 1024 and p.stdout[:4] == b"\x7fELF":
            vmlinux = p.stdout
            break
    if vmlinux:
        break
assert vmlinux, "无法从 boot_a/kernel 解压出 vmlinux ELF"

s = vmlinux.find(b"IKCFG_ST")
e = vmlinux.find(b"IKCFG_ED", s)
assert s != -1 and e != -1, "未在 vmlinux 中找到 IKCFG_ST..IKCFG_ED"
cfg = gzip.decompress(vmlinux[s + 8 : e]).decode("utf-8")
open(out_cfg, "w").write(cfg)
print(f"  提取完成: kernel ({len(kblob)/1024**2:.2f} MiB), ikconfig ({len(cfg.splitlines())} 行)")
PY
else
  log "[3/5] 复用已提取的 unpacked/boot_a/{kernel,ikconfig}"
fi

# --- 4. 解包非 root 审计视图（供后续脚本读取原厂符号、APK、SELinux CIL、声卡曲线等） ---
log "[4/5] 解包非 root 只读审计视图到 $UNPACKED_DIR..."
for part in system_a system_ext_a product_a vendor_a; do
  dst="$UNPACKED_DIR/$part"
  if [ -d "$dst" ] && [ -n "$(ls -A "$dst" 2>/dev/null)" ]; then
    log "  [复用] unpacked/$part"
  else
    log "  [解包] unpacked/$part ..."
    rm -rf "$dst"
    fsck.erofs --extract="$dst" --no-preserve-owner "$RAW_DIR/${part}.img" >/dev/null
  fi
done

# --- 5. 编译静态链接 libsepol 的离线 SELinux 策略编译器 secilc (>= 3.8 以支持 Android 17 策略) ---
SECILC="$TOOLS_DIR/secilc"
if [ ! -x "$SECILC" ]; then
  log "[5/5] 编译离线 SELinux 策略编译器 secilc $SELINUX_VER -> $SECILC..."
  T="$(mktemp -d)"
  trap 'rm -rf "$T"' EXIT
  git -c advice.detachedHead=false clone -q --depth 1 -b "$SELINUX_VER" \
    https://github.com/SELinuxProject/selinux.git "$T/selinux"
  make -s -C "$T/selinux/libsepol/src" -j"$(nproc)" libsepol.a >/dev/null
  make -s -C "$T/selinux/secilc" -j"$(nproc)" secilc \
    LDFLAGS="-L$T/selinux/libsepol/src -Wl,--as-needed" \
    CFLAGS="-O2 -I$T/selinux/libsepol/include" \
    LDLIBS="$T/selinux/libsepol/src/libsepol.a" >/dev/null
  if ldd "$T/selinux/secilc/secilc" | grep -q libsepol; then
    echo "错误: secilc 仍动态链接了宿主旧版 libsepol！" >&2
    exit 1
  fi
  cp "$T/selinux/secilc/secilc" "$SECILC"
  chmod 0755 "$SECILC"
  log "  完成: $SECILC ($SELINUX_VER)"
else
  log "[5/5] 复用已编译的 $SECILC"
fi

log "=== Step 0 全部完成！下一步请运行 ./scripts/01_build_kernel.sh ==="
