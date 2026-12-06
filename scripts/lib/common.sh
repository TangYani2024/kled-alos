#!/usr/bin/env bash
# Shared path and helper utilities (100% relative to repository root, zero hardcoded absolute paths).

COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$COMMON_DIR/../.." && pwd)"

IMAGES_DIR="${IMAGES_DIR:-$REPO_ROOT/images}"
MOTHER_IMG="${MOTHER_IMG:-$IMAGES_DIR/android-desktop_signed_recovery_image.bin}"
RAW_DIR="${RAW_DIR:-$REPO_ROOT/raw}"
UNPACKED_DIR="${UNPACKED_DIR:-$REPO_ROOT/unpacked}"
DL_DIR="${DL_DIR:-$REPO_ROOT/dl}"
BUILD_DIR="${BUILD_DIR:-$REPO_ROOT/build}"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/out}"
KERNEL_DIR="${KERNEL_DIR:-$REPO_ROOT/kernel}"
TOOLS_DIR="${TOOLS_DIR:-$REPO_ROOT/tools}"
PATCHES_DIR="${PATCHES_DIR:-$REPO_ROOT/patches}"
SRC_DIR="${SRC_DIR:-$REPO_ROOT/src}"

log() {
  printf '[%s] >> %s\n' "$(date +%H:%M:%S)" "$*"
}

need_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || {
      echo "缺少必需宿主命令: '$c'，请先安装对应软件包后重试。" >&2
      exit 1
    }
  done
}
