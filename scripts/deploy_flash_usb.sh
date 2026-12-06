#!/usr/bin/env bash
# 独立 U 盘安全写入脚本（三重防误刷保护，绝不触碰内置 NVMe/系统盘）
# 用法: sudo ./scripts/deploy_flash_usb.sh /dev/sdX
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

IMG="${ALOS_IMG:-$OUT_DIR/kled-alos-uefi.img}"

if [ "$(id -u)" != "0" ]; then
  echo "请使用 sudo 运行本脚本" >&2
  exit 1
fi

if [ $# -ne 1 ]; then
  echo "用法: sudo $0 /dev/sdX" >&2
  echo "当前已连接的 USB 存储设备：" >&2
  lsblk -d -o NAME,MODEL,SIZE,TRAN | grep -E 'NAME|usb' || echo "  （暂未检测到 USB 存储设备）"
  exit 1
fi

DEV="$1"
[ -b "$DEV" ] || { echo "错误: $DEV 不是有效的块设备" >&2; exit 1; }
[ -f "$IMG" ] || { echo "错误: 找不到镜像文件 $IMG，请先运行 08_build_uefi_disk.sh" >&2; exit 1; }

TYPE=$(lsblk -dn -o TYPE "$DEV" | tr -d '[:space:]')
TRAN=$(lsblk -dn -o TRAN "$DEV" | tr -d '[:space:]')
BASE=$(basename "$DEV")

[ "$TYPE" = "disk" ] || { echo "安全拦截: 请传入整盘设备（如 /dev/sda），不要传入分区！" >&2; exit 1; }
case "$BASE" in
  nvme*|mmcblk*|loop*|dm-*|zram*)
    echo "安全拦截: 严禁写入内置盘或虚拟设备 $DEV！" >&2
    exit 1
    ;;
esac
[ "$TRAN" = "usb" ] || { echo "安全拦截: $DEV 总线类型为 '${TRAN:-未知}'（非 usb），已拒绝！" >&2; exit 1; }

for mp in / /boot /boot/efi /home; do
  src=$(findmnt -n -o SOURCE "$mp" 2>/dev/null || true)
  [ -n "$src" ] || continue
  pk=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1 || true)
  if [ "$pk" = "$BASE" ] || [ "$src" = "$DEV" ]; then
    echo "安全拦截: $DEV 承载当前宿主系统目录 $mp，严禁写入！" >&2
    exit 1
  fi
done

SUPER_END_SEC=$(sgdisk -i 8 "$IMG" | awk '/Last sector:/ {print $3}')
[ -n "$SUPER_END_SEC" ] || { echo "错误: 无法解析镜像中 super 分区边界" >&2; exit 1; }
WRITE_BYTES=$(( (SUPER_END_SEC + 1) * 512 ))
WRITE_MB=$(( (WRITE_BYTES + 4194303) / 4194304 * 4 ))
MIN_DEV_BYTES=$(( WRITE_BYTES + 2147483648 ))

DEV_BYTES=$(blockdev --getsize64 "$DEV")
if [ "$DEV_BYTES" -lt "$MIN_DEV_BYTES" ]; then
  echo "错误: U 盘容量 ($((DEV_BYTES/1024/1024/1024)) GiB) 过小，至少需要 16 GB（推荐 32 GB+ 高速 USB 3.0 盘）！" >&2
  exit 1
fi

echo "============================================================"
echo "即将把 Kled ALOS 镜像写入以下独立 USB 设备（原数据将被清空）："
lsblk -o NAME,MODEL,SIZE,TRAN,FSTYPE,MOUNTPOINTS "$DEV"
echo "镜像文件: $IMG (有效写入前 8 分区共 ${WRITE_MB} MiB，随后自动将 userdata 扩满剩余空间)"
echo "============================================================"
read -r -p "核对无误请输入 YES-FLASH-KLED-USB 并回车确认: " ANS
[ "$ANS" = "YES-FLASH-KLED-USB" ] || { echo "已取消写入。"; exit 1; }

for p in $(lsblk -ln -o PATH "$DEV" | tail -n +2); do
  umount "$p" 2>/dev/null || true
done

echo "[1/3] 正在写入系统分区（${WRITE_MB} MiB）..."
dd if="$IMG" of="$DEV" bs=4M count="$((WRITE_MB / 4))" conv=fsync status=progress

echo "[2/3] 同步 GPT 备份表到 U 盘实际末尾并扩展 userdata 分区..."
sgdisk -e "$DEV" >/dev/null
UD_START=$(sgdisk -i 9 "$DEV" | awk '/First sector:/ {print $3}')
if [ -n "$UD_START" ]; then
  sgdisk -d 9 -n "9:${UD_START}:0" -t 9:8300 -c 9:userdata "$DEV" >/dev/null
  partprobe "$DEV" 2>/dev/null || true
  sleep 1
  UD_PART=$(lsblk -ln -o PATH "$DEV" | grep -E "${BASE}p?9$" | head -n1 || true)
  if [ -b "${UD_PART:-}" ]; then
    echo "  清零 userdata 头部 32 MiB，确保首次启动自动初始化加密 f2fs..."
    dd if=/dev/zero of="$UD_PART" bs=1M count=32 conv=fsync status=none
  fi
fi

echo "[3/3] 刷新磁盘缓存..."
sync
sgdisk -p "$DEV"
echo "完成！重启在 MrChromebox 开机画面按 Esc -> Boot Menu 选择该 USB 设备即可启动。"
