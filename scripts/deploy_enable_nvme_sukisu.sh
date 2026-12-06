#!/usr/bin/env bash
# [可选] 将 SukiSU Nova v3.0.0 (LKM Root) 写入内置 NVMe 独立引导分区 (KLED-EFI)，并在 GRUB 新增 Root 启动项
# 完整保留原版无 Root 启动项，随时 1 秒切回，不改动 system/vendor/userdata。
# 用法: sudo ./scripts/deploy_enable_nvme_sukisu.sh --efi-part /dev/nvme0n1pX
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

if [ "$(id -u)" != "0" ]; then
  echo "请使用 sudo 运行本脚本" >&2
  exit 1
fi

PART_EFI=""
while [ $# -gt 0 ]; do
  case "$1" in
    --efi-part) PART_EFI="${2:?}"; shift 2 ;;
    -h|--help)  sed -n '2,4p' "$0"; exit 0 ;;
    *)          echo "未知参数: $1" >&2; exit 1 ;;
  esac
done

[ -b "$PART_EFI" ] || { echo "请通过 --efi-part 指定已创建的 KLED-EFI 分区（例如 /dev/nvme0n1p6）" >&2; exit 1; }

PART_LABEL=$(blkid -s PARTLABEL -o value "$PART_EFI" 2>/dev/null || true)
[ "$PART_LABEL" = "KLED-EFI" ] || {
  echo "安全拦截: $PART_EFI 的 PARTLABEL 为 '${PART_LABEL:-空}'（非 KLED-EFI）！" >&2
  exit 1
}

PART_UUID=$(blkid -s PARTUUID -o value "$PART_EFI")
INITRD_KSU="$BUILD_DIR/sukisu/initrd-nvme-ksu.img"

log "[1/3] 为 PARTUUID=$PART_UUID 生成 SukiSU Nova initrd-nvme-ksu.img..."
bash "$SCRIPT_DIR/09_build_sukisu_initrd.sh" "$PART_UUID" "$INITRD_KSU" "internal"

MNT=$(mktemp -d)
cleanup() {
  set +e
  mountpoint -q "$MNT" && umount "$MNT"
  rm -rf "$MNT"
}
trap cleanup EXIT

log "[2/3] 写入 /kled-nvme/initrd-ksu.img 到 $PART_EFI..."
mount "$PART_EFI" "$MNT"
[ -f "$MNT/kled-nvme/kernel" ] || { echo "错误: $PART_EFI 中未找到 /kled-nvme/kernel" >&2; exit 1; }
cp -f "$INITRD_KSU" "$MNT/kled-nvme/initrd-ksu.img"
sync
umount "$MNT"

CUSTOM="/etc/grub.d/40_custom"
if [ -f "$CUSTOM" ] && command -v grub-mkconfig >/dev/null 2>&1; then
  KLED_FS_UUID=$(blkid -s UUID -o value "$PART_EFI")
  CMD_NORMAL=$(awk '/linux \/kled-nvme\/kernel/ && /gfx=mesa/ && /loglevel=6/ {sub(/^.*\/kled-nvme\/kernel /, ""); sub(/ androidboot\.kled\.gfx=.*$/, ""); print; exit}' "$CUSTOM")
  [ -n "$CMD_NORMAL" ] || { echo "错误: 未能在 $CUSTOM 中找到已有的 Kled ALOS 内核参数" >&2; exit 1; }

  log "[3/3] 在 $CUSTOM 中新增 SukiSU Nova Root 菜单项并刷新 GRUB..."
  sed -i '/^# BEGIN KLED-ALOS SUKISU$/,/^# END KLED-ALOS SUKISU$/d' "$CUSTOM"
  cat >> "$CUSTOM" <<EOF
# BEGIN KLED-ALOS SUKISU
menuentry "Google Kled ALOS (SukiSU Nova Root - Intel Iris Mesa GL + ANV)" {
    insmod part_gpt
    insmod fat
    search --no-floppy --fs-uuid --set=root $KLED_FS_UUID
    linux /kled-nvme/kernel $CMD_NORMAL androidboot.kled.gfx=mesa androidboot.kled.vulkan=intel
    initrd /kled-nvme/initrd-ksu.img
}

menuentry "Google Kled ALOS (SukiSU Nova Root - Intel Native ANGLE + ANV)" {
    insmod part_gpt
    insmod fat
    search --no-floppy --fs-uuid --set=root $KLED_FS_UUID
    linux /kled-nvme/kernel $CMD_NORMAL androidboot.kled.gfx=native
    initrd /kled-nvme/initrd-ksu.img
}
# END KLED-ALOS SUKISU
EOF
  chmod 0755 "$CUSTOM"
  if [ -d /boot/grub ]; then
    grub-mkconfig -o /boot/grub/grub.cfg
  elif [ -d /boot/grub2 ]; then
    grub2-mkconfig -o /boot/grub2/grub.cfg
  fi
fi

sync
log "完成！原版无 Root 启动项已完整保留，开机按需选择 SukiSU Nova 项后在 ALOS 内安装 dl/sukisu-*/SukiSU_Nova*.apk 即可。"
