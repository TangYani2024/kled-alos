#!/usr/bin/env bash
# QEMU + OVMF (UEFI) + KVM (-cpu host) + VirGL 3D 硬件加速验证脚本
# 注意：将 virtio-vga-gl 显式固定在 PCI 00:02.0 (addr=0x2) 以匹配原厂 SELinux sysfs_gpu genfscon 路径
# 用法:
#   ./scripts/test_qemu_disk.sh           # 默认自动选 SDL / GTK 3D 窗口
#   ./scripts/test_qemu_disk.sh sdl       # 强制 SDL 3D 窗口
#   ./scripts/test_qemu_disk.sh gtk       # 强制 GTK 3D 窗口
#   ./scripts/test_qemu_disk.sh headless  # 无头 egl-headless 自动化测试模式
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd qemu-system-x86_64

IMG="${ALOS_IMG:-$OUT_DIR/kled-alos-uefi.img}"
KLOG="$OUT_DIR/qemu-klog.log"
SLOG="$OUT_DIR/qemu-apgetty.log"
OVMF_VARS="$OUT_DIR/OVMF_VARS_DISK.fd"

find_first() {
  local p
  for p in "$@"; do
    [ -f "$p" ] && { printf '%s' "$p"; return 0; }
  done
  return 1
}

OVMF_CODE="${OVMF_CODE:-$(find_first \
  /usr/share/edk2/x64/OVMF_CODE.4m.fd \
  /usr/share/OVMF/OVMF_CODE_4M.fd \
  /usr/share/OVMF/OVMF_CODE.fd \
  /usr/share/edk2/ovmf/OVMF_CODE.fd \
  /usr/share/qemu/ovmf-x86_64-code.bin || true)}"

OVMF_VARS_SRC="${OVMF_VARS_SRC:-$(find_first \
  /usr/share/edk2/x64/OVMF_VARS.4m.fd \
  /usr/share/OVMF/OVMF_VARS_4M.fd \
  /usr/share/OVMF/OVMF_VARS.fd \
  /usr/share/edk2/ovmf/OVMF_VARS.fd \
  /usr/share/qemu/ovmf-x86_64-vars.bin || true)}"

[ -f "$IMG" ] || { echo "未找到 $IMG，请先运行 sudo ./scripts/08_build_uefi_disk.sh" >&2; exit 1; }
[ -n "$OVMF_CODE" ] && [ -n "$OVMF_VARS_SRC" ] || {
  echo "未找到 OVMF UEFI 固件，请安装 edk2-ovmf / ovmf，或手动设置 OVMF_CODE 与 OVMF_VARS_SRC 环境变量" >&2
  exit 1
}
[ -f "$OVMF_VARS" ] || cp "$OVMF_VARS_SRC" "$OVMF_VARS"

HAS_VGA_GL=0; qemu-system-x86_64 -device help 2>&1 | grep -q '"virtio-vga-gl"' && HAS_VGA_GL=1
HAS_SDL=0;    qemu-system-x86_64 -display help 2>&1 | grep -qw 'sdl' && HAS_SDL=1

MODE="${1:-auto}"
if [ "$MODE" = "auto" ]; then
  if [ "$HAS_SDL" = "1" ]; then MODE="sdl"; else MODE="gtk"; fi
fi

BASE_ARGS=(
  -machine q35
  -enable-kvm -cpu host
  -smp 4 -m 6144
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
  -drive "if=pflash,format=raw,file=$OVMF_VARS"
  -vga none
)
GPU_GL_ARGS=(-device "virtio-vga-gl,addr=0x2,xres=1280,yres=800")
GPU_2D_ARGS=(-device "virtio-vga,addr=0x2,xres=1280,yres=800")

REST_ARGS=(
  -drive "if=none,id=disk0,format=raw,file=$IMG"
  -device "nvme,addr=0x3,drive=disk0,serial=KLEDALOS01,bootindex=1"
  -device qemu-xhci,addr=0x4
  -device usb-kbd
  -device usb-tablet
  -netdev "user,id=net0,hostfwd=tcp::5555-:5555"
  -device "virtio-net-pci,addr=0x6,netdev=net0"
  -chardev "socket,id=s0,path=$OUT_DIR/apgetty.sock,server=on,wait=off,logfile=$SLOG"
  -serial chardev:s0
  -serial "file:$KLOG"
  -no-reboot
)

case "$MODE" in
  sdl)
    [ "$HAS_SDL" = "1" ] || { echo "当前 QEMU 不支持 sdl 显示后端，请安装 qemu-ui-sdl 或使用 gtk/headless" >&2; exit 1; }
    log "启动 QEMU OVMF UEFI (SDL VirGL 3D, GPU @ PCI 00:02.0) | 日志: $KLOG"
    exec qemu-system-x86_64 "${BASE_ARGS[@]}" "${GPU_GL_ARGS[@]}" "${REST_ARGS[@]}" -display sdl,gl=on,show-cursor=on
    ;;
  gtk)
    if [ "$HAS_VGA_GL" = "1" ]; then
      log "启动 QEMU OVMF UEFI (GTK VirGL 3D, GPU @ PCI 00:02.0) | 日志: $KLOG"
      exec qemu-system-x86_64 "${BASE_ARGS[@]}" "${GPU_GL_ARGS[@]}" "${REST_ARGS[@]}" -display gtk,gl=es,show-cursor=on,grab-on-hover=off
    else
      exec qemu-system-x86_64 "${BASE_ARGS[@]}" "${GPU_2D_ARGS[@]}" "${REST_ARGS[@]}" -display gtk,gl=off,grab-on-hover=off
    fi
    ;;
  headless)
    log "启动 QEMU OVMF UEFI (egl-headless VirGL 3D, GPU @ PCI 00:02.0) | 日志: $KLOG"
    exec qemu-system-x86_64 "${BASE_ARGS[@]}" "${GPU_GL_ARGS[@]}" "${REST_ARGS[@]}" -display "egl-headless,rendernode=/dev/dri/renderD128"
    ;;
  *)
    echo "未知模式: $MODE（可选: auto | sdl | gtk | headless）" >&2
    exit 1
    ;;
esac
