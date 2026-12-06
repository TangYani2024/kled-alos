#!/usr/bin/env bash
# Step 4: 为 Google Kled (Comet Lake-U / AX201 / BT / SOF RT5682+MAX98357A) 提取并解压全部真机固件
# 注意：Android 17 GKI 内核未启用 CONFIG_FW_LOADER_COMPRESS，因此 .zst/.xz 压缩固件必须全部解压为原始文件！
# 支持通过 HOST_FW_DIR 指定宿主机 linux-firmware 路径（默认自动探测 /usr/lib/firmware 或 /lib/firmware）。
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd curl tar

OUT="$BUILD_DIR/kled-firmware"
SOF_VER="${SOF_VER:-2026.09.2}"
SOF_TGZ="$DL_DIR/sof-bin-$SOF_VER.tar.gz"
SOF_URL="${SOF_URL:-https://github.com/thesofproject/sof-bin/releases/download/v$SOF_VER/sof-bin-$SOF_VER.tar.gz}"

if [ -z "${HOST_FW_DIR:-}" ]; then
  if [ -d /usr/lib/firmware ]; then
    HOST_FW_DIR="/usr/lib/firmware"
  elif [ -d /lib/firmware ]; then
    HOST_FW_DIR="/lib/firmware"
  else
    echo "未找到宿主机固件目录，请安装 linux-firmware 或设置 HOST_FW_DIR 环境变量" >&2
    exit 1
  fi
fi
log "使用宿主机固件源目录: $HOST_FW_DIR"

mkdir -p "$DL_DIR"
rm -rf "$OUT"
mkdir -p "$OUT/i915" "$OUT/intel/sof/community" "$OUT/intel/sof-tplg"

extract_host_fw() {
  local src=$1 dst=$2
  mkdir -p "$(dirname "$dst")"
  case "$src" in
    *.zst) zstd -dqf "$src" -o "$dst" ;;
    *.xz)  xz -dc "$src" > "$dst" ;;
    *)     cp -f "$src" "$dst" ;;
  esac
  chmod 0644 "$dst"
}

strip_comp_ext() {
  local b
  b="$(basename "$1")"
  b="${b%.zst}"
  b="${b%.xz}"
  printf '%s' "$b"
}

# 1. Intel Comet Lake 核显固件 (i915 0000:00:02.0 PCI 8086:9b41)
log "[1/4] 提取并解压 Kled i915 核显固件..."
for f in "$HOST_FW_DIR"/i915/kbl_dmc_ver1*.bin* \
         "$HOST_FW_DIR"/i915/cml_guc_*.bin* \
         "$HOST_FW_DIR"/i915/cml_huc_*.bin* \
         "$HOST_FW_DIR"/i915/kbl_guc_*.bin* \
         "$HOST_FW_DIR"/i915/kbl_huc_*.bin*; do
  [ -e "$f" ] || continue
  extract_host_fw "$f" "$OUT/i915/$(strip_comp_ext "$f")"
done

# 2. Intel Wi-Fi 6 AX201 CNVi (0000:00:14.3 PCI 8086:02f0 -> QuZ-a0-hr-b0)
log "[2/4] 提取并解压 Kled AX201 Wi-Fi 固件..."
for f in "$HOST_FW_DIR"/iwlwifi-QuZ-a0-hr-b0-*.ucode* \
         "$HOST_FW_DIR"/iwlwifi-QuZ-a0-hr-b0-*.pnvm* \
         "$HOST_FW_DIR"/intel/iwlwifi/iwlwifi-QuZ-a0-hr-b0-*; do
  [ -e "$f" ] || continue
  extract_host_fw "$f" "$OUT/$(strip_comp_ext "$f")"
done

# 3. Intel AX201 集成蓝牙 (ibt-19-0-4.{sfi,ddc})
log "[3/4] 提取并解压 Kled Intel 蓝牙固件..."
for f in "$HOST_FW_DIR"/intel/ibt-19-0-4.*; do
  [ -e "$f" ] || continue
  extract_host_fw "$f" "$OUT/intel/$(strip_comp_ext "$f")"
done

# 4. Intel SOF Comet Lake DSP 固件与 RT5682+MAX98357A 拓扑
log "[4/4] 提取 Kled SOF 声卡固件与拓扑 (sof-bin v$SOF_VER)..."
if [ ! -s "$SOF_TGZ" ]; then
  log "  下载 $SOF_URL..."
  curl -fL --retry 3 -o "$SOF_TGZ.part" "$SOF_URL"
  mv "$SOF_TGZ.part" "$SOF_TGZ"
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
tar -xzf "$SOF_TGZ" -C "$TMP"
SOF_SRC=$(find "$TMP" -maxdepth 1 -type d -name 'sof-bin-*' -print -quit)
[ -d "$SOF_SRC" ] || { echo "sof-bin 解压目录异常" >&2; exit 1; }

for rel in \
  "sof/community/sof-cml.ri" \
  "sof/sof-cml.ri" \
  "sof/community/sof-cnl.ri" \
  "sof/sof-cnl.ri"; do
  if [ -e "$SOF_SRC/$rel" ]; then
    mkdir -p "$OUT/intel/$(dirname "$rel")"
    cp -fL "$SOF_SRC/$rel" "$OUT/intel/$rel"
    chmod 0644 "$OUT/intel/$rel"
  fi
done

for tplg in "$SOF_SRC"/sof-tplg/sof-cml-rt5682*.tplg; do
  [ -e "$tplg" ] || continue
  cp -fL "$tplg" "$OUT/intel/sof-tplg/$(basename "$tplg")"
  chmod 0644 "$OUT/intel/sof-tplg/$(basename "$tplg")"
done

[ -f "$OUT/i915/kbl_dmc_ver1_04.bin" ] || echo "警告: 未找到 i915/kbl_dmc_ver1_04.bin，请确认宿主机已安装完整 linux-firmware！" >&2
log "Step 4 完成: 共提取 $(find "$OUT" -type f | wc -l) 个解压固件 ($(du -sh "$OUT" | cut -f1)) -> $OUT"
