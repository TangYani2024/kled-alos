#!/usr/bin/env bash
# 通用内置磁盘「100% 保数据原地无损热升级」脚本（零硬编码分区号/UUID/设备名，需 sudo）
# 安全保证：
#   1. 逐一强制校验 N..N+8 共 9 个目标分区的 PARTLABEL（KLED-EFI / vbmeta_a / boot_a / init_boot_a / vendor_boot_a / metadata / super / userdata）
#   2. 严禁触碰磁盘上其他系统分区，且绝不触碰 metadata (加密密钥) 与 userdata (全部用户 App / 数据 / 设置)！
#   3. 自动备份原 KLED-EFI 中的 /kled-nvme/{kernel,initrd.img,initrd-ksu.img} 到 /kled-nvme/prev-backup/
#   4. 保留原 KLED-EFI PARTUUID 与 FAT32 文件系统 UUID 不变，现有 GRUB 启动项无需修改直接可用
#
# 用法:
#   sudo ./scripts/deploy_upgrade_nvme_keepdata.sh \
#     --disk /dev/nvme0n1 \
#     --first-part-num <KLED-EFI 所在 GPT 分区号，例如 6> \
#     --img <新版_kled-alos-uefi.img> \
#     [--initrd-ksu <新版_initrd-ksu.img>]
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

if [ "$(id -u)" != "0" ]; then
  echo "请使用 sudo 运行本脚本" >&2
  exit 1
fi

need_cmd sgdisk blkid dd python3 mount umount

DEV=""
FIRST_NUM=""
IMG=""
INITRD_KSU=""

while [ $# -gt 0 ]; do
  case "$1" in
    --disk)           DEV="${2:?}"; shift 2 ;;
    --first-part-num) FIRST_NUM="${2:?}"; shift 2 ;;
    --img)            IMG="${2:?}"; shift 2 ;;
    --initrd-ksu)     INITRD_KSU="${2:?}"; shift 2 ;;
    -h|--help)
      sed -n '2,16p' "$0"
      exit 0
      ;;
    *) echo "未知参数: $1" >&2; exit 1 ;;
  esac
done

[ -n "$DEV" ] && [ -n "$FIRST_NUM" ] && [ -n "$IMG" ] || {
  echo "缺少必需参数！请使用 --help 查看用法。" >&2
  exit 1
}

[ -b "$DEV" ] || { echo "错误: 未找到块设备 $DEV" >&2; exit 1; }
[ -f "$IMG" ] || { echo "错误: 未找到新版镜像 $IMG" >&2; exit 1; }
[ -z "$INITRD_KSU" ] || [ -f "$INITRD_KSU" ] || { echo "错误: 未找到新版 SukiSU initrd: $INITRD_KSU" >&2; exit 1; }

case "$(basename "$DEV")" in
  nvme*|mmcblk*|loop*) PSEP="p" ;;
  *)                   PSEP=""  ;;
esac

P_EFI="${DEV}${PSEP}${FIRST_NUM}"
P_VBM="${DEV}${PSEP}$((FIRST_NUM + 1))"
P_BOOT="${DEV}${PSEP}$((FIRST_NUM + 2))"
P_IBOOT="${DEV}${PSEP}$((FIRST_NUM + 3))"
P_VBOOT="${DEV}${PSEP}$((FIRST_NUM + 4))"
P_META="${DEV}${PSEP}$((FIRST_NUM + 5))"
P_SUPER="${DEV}${PSEP}$((FIRST_NUM + 7))"
P_DATA="${DEV}${PSEP}$((FIRST_NUM + 8))"

check_part() {
  local part=$1 want=$2 got
  [ -b "$part" ] || { echo "安全拦截: 缺少分区节点 $part" >&2; exit 1; }
  got=$(blkid -s PARTLABEL -o value "$part" 2>/dev/null || true)
  [ "$got" = "$want" ] || { echo "安全拦截: $part 的 PARTLABEL 为 '${got:-空}'，预期 '$want'，已中止！" >&2; exit 1; }
}

check_part "$P_EFI"   "KLED-EFI"
check_part "$P_VBM"   "vbmeta_a"
check_part "$P_BOOT"  "boot_a"
check_part "$P_IBOOT" "init_boot_a"
check_part "$P_VBOOT" "vendor_boot_a"
check_part "$P_META"  "metadata"
check_part "$P_SUPER" "super"
check_part "$P_DATA"  "userdata"

NVME_EFI_PARTUUID=$(blkid -s PARTUUID -o value "$P_EFI")
[ -n "$NVME_EFI_PARTUUID" ] || { echo "错误: 无法读取 $P_EFI 的 PARTUUID" >&2; exit 1; }

echo "============================================================"
echo "即将对内置磁盘上的 Kled ALOS 执行【保数据无损原地热升级】："
echo "  目标磁盘     : $DEV (起始分区 #$FIRST_NUM)"
echo "  新版镜像     : $IMG"
[ -n "$INITRD_KSU" ] && echo "  新版 Root    : $INITRD_KSU (同步升级 SukiSU Nova Root 项)"
echo "  更新分区     : $P_EFI(内核/initrd), $P_VBM, $P_BOOT, $P_IBOOT, $P_VBOOT, $P_SUPER"
echo "  完全保留不动 : 其余系统分区 + $P_META(metadata 密钥) + $P_DATA(userdata 全部用户数据)"
echo "  EFI PARTUUID : $NVME_EFI_PARTUUID (保持不变)"
echo "------------------------------------------------------------"
echo "  [重要注意事项]"
echo "  1. 请勿在 Root 的 /data/adb/service.d/ 或 post-fs-data.d/ 保留开机自启修改脚本"
echo "     （尤其是 bind-mount 覆盖 /vendor /system 或重启 HAL 服务的脚本），跨版本升级极易卡黑屏！"
echo "  2. 若复用旧 KMI 内核，构建新版镜像时请务必传入 SYSTEM_DLKM_IMG=raw/system_dlkm_a.img"
echo "     以配对原内核 GKI 签名（避免 Wi-Fi / 蓝牙因受保护符号验签失败而失效）。"
echo "============================================================"
read -r -p "核对无误请输入 YES-UPGRADE-KEEPDATA 并回车确认: " ANS
[ "$ANS" = "YES-UPGRADE-KEEPDATA" ] || { echo "已取消升级。"; exit 1; }

WORK=$(mktemp -d)
MNT_SRC=""
MNT_DST=""
cleanup() {
  set +e
  [ -n "$MNT_SRC" ] && mountpoint -q "$MNT_SRC" && umount "$MNT_SRC"
  [ -n "$MNT_DST" ] && mountpoint -q "$MNT_DST" && umount "$MNT_DST"
  rm -rf "$WORK"
}
trap cleanup EXIT

img_part_info() {
  sgdisk -i "$1" "$IMG" | awk '/First sector:/ {a=$3} /Last sector:/ {b=$3} END {print a, (b-a+1)}'
}

copy_img_part() {
  local src_idx=$1 dst_part=$2 label=$3
  read -r off cnt < <(img_part_info "$src_idx")
  dd if="$IMG" of="$dst_part" bs=1M iflag=skip_bytes,count_bytes \
    skip="$((off * 512))" count="$((cnt * 512))" conv=fsync status=none
  log "  已更新 $label -> $dst_part ($((cnt / 2048)) MiB)"
}

log "[1/3] 写入新版只读系统与引导元数据分区 (绝不触碰 metadata / userdata)..."
copy_img_part 2 "$P_VBM"   "vbmeta_a"
copy_img_part 3 "$P_BOOT"  "boot_a"
copy_img_part 4 "$P_IBOOT" "init_boot_a"
copy_img_part 5 "$P_VBOOT" "vendor_boot_a"

read -r s_off s_cnt < <(img_part_info 8)
log "  正在高速写入新版 super (12 GiB) -> $P_SUPER..."
dd if="$IMG" of="$P_SUPER" bs=4M iflag=skip_bytes,count_bytes \
  skip="$((s_off * 512))" count="$((s_cnt * 512))" conv=fsync status=progress

log "[2/3] 备份旧版引导文件并写入新版 kernel + initrd 到 $P_EFI (KLED-EFI)..."
MNT_SRC="$WORK/src"; MNT_DST="$WORK/dst"
mkdir -p "$MNT_SRC" "$MNT_DST"
read -r e_off e_cnt < <(img_part_info 1)
mount -o ro,loop,offset="$((e_off * 512))",sizelimit="$((e_cnt * 512))" "$IMG" "$MNT_SRC"
mount "$P_EFI" "$MNT_DST"

mkdir -p "$MNT_DST/kled-nvme/prev-backup"
for oldf in kernel initrd.img initrd-ksu.img; do
  [ -f "$MNT_DST/kled-nvme/$oldf" ] && cp -f "$MNT_DST/kled-nvme/$oldf" "$MNT_DST/kled-nvme/prev-backup/$oldf"
done

cp -f "$MNT_SRC/kled/kernel" "$MNT_DST/kled-nvme/kernel"

python3 - "$MNT_SRC/kled/initrd.img" "$MNT_DST/kled-nvme/initrd.img" "$NVME_EFI_PARTUUID" <<'PY'
import re, struct, sys

src, dst, new_uuid = sys.argv[1:4]
data = open(src, "rb").read()
assert data.endswith(b"#BOOTCONFIG\n"), "initrd 尾部缺少 #BOOTCONFIG 魔数"
bc_size, _ = struct.unpack("<II", data[-20:-12])
base = data[:-20 - bc_size]
bc_txt = data[-20 - bc_size:-20].rstrip(b"\x00").decode("utf-8")

bc_txt = re.sub(r'androidboot\.boot_part_uuid\s*=\s*"[^"]+"', f'androidboot.boot_part_uuid = "{new_uuid}"', bc_txt)
if "androidboot.boot_source" not in bc_txt:
    bc_txt = bc_txt.rstrip() + '\nandroidboot.boot_source = "internal"\n'
else:
    bc_txt = re.sub(r'androidboot\.boot_source\s*=\s*"[^"]+"', 'androidboot.boot_source = "internal"', bc_txt)

raw = bc_txt.encode("utf-8") + b"\x00"
if len(raw) % 4:
    raw += b"\x00" * (4 - len(raw) % 4)
trailer = raw + struct.pack("<II", len(raw), sum(raw) & 0xFFFFFFFF) + b"#BOOTCONFIG\n"
open(dst, "wb").write(base + trailer)
print(f"  新版 initrd.img 已写入 (boot_part_uuid={new_uuid}, size={len(base)+len(trailer)} bytes)")
PY

if [ -n "$INITRD_KSU" ]; then
  cp -f "$INITRD_KSU" "$MNT_DST/kled-nvme/initrd-ksu.img"
  log "  新版 SukiSU Nova initrd-ksu.img 已同步更新！"
fi

ls -lh "$MNT_DST/kled-nvme/"
sync
umount "$MNT_SRC"; MNT_SRC=""
umount "$MNT_DST"; MNT_DST=""

log "[3/3] 刷新磁盘缓存完成！"
sync
echo "============================================================"
echo "保数据无损原地升级完成！"
echo "  - $P_META (metadata) 与 $P_DATA (userdata) 丝毫未动，全部 App/设置原封保留！"
echo "  - 现有 GRUB 菜单项直接可用，重启即可进入新版 ALOS。"
echo "============================================================"
