#!/usr/bin/env bash
# 通用内置 NVMe / 磁盘「未分配空闲区」安全安装脚本（零硬编码分区号/扇区号，保留原有全部系统）
# 警告：操作内置磁盘分区表具有高风险！运行前请务必用 sgdisk -p / lsblk 核对空闲扇区，并建议先在独立 U 盘验证通过。
#
# 用法:
#   sudo ./scripts/deploy_install_nvme_free.sh \
#     --disk /dev/nvme0n1 \
#     --start-sector <空闲区起始扇区(建议 2048 对齐)> \
#     --end-sector <空闲区结束扇区> \
#     --first-part-num <首个新建 GPT 分区编号，将连续创建 N..N+8 共 9 个分区> \
#     [--no-grub] [--reinstall]
#
# 提示：可通过 `sudo sgdisk -p /dev/nvme0n1` 或 `sudo parted /dev/nvme0n1 unit s print free` 查看精确空闲扇区。
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

if [ "$(id -u)" != "0" ]; then
  echo "请使用 sudo 运行本脚本" >&2
  exit 1
fi

need_cmd sgdisk mkfs.fat blkid dd python3 partx udevadm

DEV=""
FREE_START=""
FREE_END=""
FIRST_NUM=""
REINSTALL=0
UPDATE_GRUB=1

while [ $# -gt 0 ]; do
  case "$1" in
    --disk)           DEV="${2:?}"; shift 2 ;;
    --start-sector)   FREE_START="${2:?}"; shift 2 ;;
    --end-sector)     FREE_END="${2:?}"; shift 2 ;;
    --first-part-num) FIRST_NUM="${2:?}"; shift 2 ;;
    --reinstall)      REINSTALL=1; shift ;;
    --no-grub)        UPDATE_GRUB=0; shift ;;
    -h|--help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *) echo "未知参数: $1" >&2; exit 1 ;;
  esac
done

[ -n "$DEV" ] && [ -n "$FREE_START" ] && [ -n "$FREE_END" ] && [ -n "$FIRST_NUM" ] || {
  echo "缺少必需参数！请使用 --help 查看用法。" >&2
  exit 1
}

IMG="${ALOS_IMG:-$OUT_DIR/kled-alos-uefi.img}"
[ -b "$DEV" ] || { echo "错误: 未找到块设备 $DEV" >&2; exit 1; }
[ -f "$IMG" ] || { echo "错误: 未找到镜像 $IMG，请先运行 sudo ./scripts/08_build_uefi_disk.sh" >&2; exit 1; }

# 分区后缀规则（nvme0n1 -> p，sda -> 空）
case "$(basename "$DEV")" in
  nvme*|mmcblk*|loop*) PSEP="p" ;;
  *)                   PSEP=""  ;;
esac

# 计算并校验空闲空间至少 20 GiB（12G super + 元数据 + >=7G userdata）
SECTORS=$((FREE_END - FREE_START + 1))
MIN_SECTORS=$((20 * 1024 * 2048))
if [ "$FREE_END" -le "$FREE_START" ] || [ "$SECTORS" -lt "$MIN_SECTORS" ]; then
  echo "安全拦截: 空闲扇区区间 [$FREE_START..$FREE_END] 容量不足 20 GiB！" >&2
  exit 1
fi

# 严格校验目标扇区区间绝不与任何已有非目标分区重叠
python3 - "$DEV" "$FREE_START" "$FREE_END" "$FIRST_NUM" "$REINSTALL" <<'PY'
import re, subprocess, sys

dev, s_req, e_req, n0, reinstall = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
target_nums = set(range(n0, n0 + 9))
out = subprocess.check_output(["sgdisk", "-p", dev], text=True)

max_lba = None
for line in out.splitlines():
    m = re.search(r"last usable sector is (\d+)", line)
    if m:
        max_lba = int(m.group(1))
    pm = re.match(r"^\s*(\d+)\s+(\d+)\s+(\d+)\s+\S+\s+\S+\s+\S+\s*(.*)$", line)
    if not pm:
        continue
    pnum, ps, pe, pname = int(pm.group(1)), int(pm.group(2)), int(pm.group(3)), pm.group(4).strip()
    if pnum in target_nums:
        if not reinstall:
            raise SystemExit(f"安全拦截: 分区号 {pnum} ({pname}) 已存在！若要原地重装 ALOS 请加 --reinstall")
        if pnum == n0 and pname != "KLED-EFI":
            raise SystemExit(f"安全拦截: --reinstall 要求分区 {n0} 名称必须是 'KLED-EFI'，当前为 '{pname}'")
        continue
    if not (e_req < ps or s_req > pe):
        raise SystemExit(f"安全拦截: 指定扇区 [{s_req}..{e_req}] 与现有分区 #{pnum} ({pname}: [{ps}..{pe}]) 重叠！")

if max_lba is not None and e_req > max_lba:
    raise SystemExit(f"安全拦截: 结束扇区 {e_req} 超出磁盘可用末扇区 {max_lba}")
print(f"扇区重叠检查通过: [{s_req}..{e_req}] 共 {(e_req - s_req + 1)/2097152:.2f} GiB，与现有系统分区零冲突。")
PY

# 为本次内置安装生成唯一 PARTUUID（与 U 盘镜像彻底隔离，防止双盘同时挂载冲突）
NVME_KLED_EFI_UUID="${ALOS_NVME_PARTUUID:-$(python3 -c 'import uuid; print(uuid.uuid4())')}"

N_EFI=$FIRST_NUM
N_VBM=$((FIRST_NUM + 1))
N_BOOT=$((FIRST_NUM + 2))
N_IBOOT=$((FIRST_NUM + 3))
N_VBOOT=$((FIRST_NUM + 4))
N_META=$((FIRST_NUM + 5))
N_MISC=$((FIRST_NUM + 6))
N_SUPER=$((FIRST_NUM + 7))
N_DATA=$((FIRST_NUM + 8))

echo "============================================================"
echo "即将把 Kled ALOS 安装到内置磁盘空闲扇区："
echo "  目标磁盘 : $DEV"
echo "  严格区间 : 扇区 ${FREE_START} .. ${FREE_END} ($((SECTORS / 2097152)) GiB)"
echo "  新建分区 : ${DEV}${PSEP}${N_EFI} (128M KLED-EFI, PARTUUID=$NVME_KLED_EFI_UUID)"
echo "             .. 至 ${DEV}${PSEP}${N_DATA} (userdata 占满剩余空闲区)"
echo "  原有分区 : 完全只读不触碰，并自动备份原始 GPT 表"
echo "============================================================"
read -r -p "核对无误请输入 YES-INSTALL-KLED-NVME 并回车确认: " ANS
[ "$ANS" = "YES-INSTALL-KLED-NVME" ] || { echo "已取消安装。"; exit 1; }

WORK=$(mktemp -d "$BUILD_DIR/nvme-inst.XXXXXX")
MNT_SRC_ESP=""
MNT_DST_ESP=""
cleanup() {
  set +e
  [ -n "$MNT_SRC_ESP" ] && mountpoint -q "$MNT_SRC_ESP" && umount "$MNT_SRC_ESP"
  [ -n "$MNT_DST_ESP" ] && mountpoint -q "$MNT_DST_ESP" && umount "$MNT_DST_ESP"
  rm -rf "$WORK"
}
trap cleanup EXIT

GPT_BAK="$OUT_DIR/$(basename "$DEV")-gpt-backup-$(date +%Y%m%d-%H%M%S).bin"
log "[1/6] 备份原始 GPT 分区表到 $GPT_BAK..."
sgdisk --backup="$GPT_BAK" "$DEV" >/dev/null
[ -n "${SUDO_USER:-}" ] && chown "$SUDO_USER:$SUDO_USER" "$GPT_BAK"

log "[2/6] 在空闲区 [${FREE_START}..${FREE_END}] 精确创建 9 个 ALOS 分区..."
if [ "$REINSTALL" = "1" ]; then
  for n in $(seq "$N_EFI" "$N_DATA"); do
    umount "${DEV}${PSEP}${n}" 2>/dev/null || true
    sgdisk -d "$n" "$DEV" >/dev/null 2>&1 || true
  done
fi

s=$FREE_START
add_part() {
  local num=$1 mib=$2 code=$3 name=$4 uuid=${5:-}
  local len=$((mib * 2048))
  local e=$((s + len - 1))
  [ "$e" -le "$FREE_END" ] || { echo "越界保护触发！p$num end=$e > $FREE_END" >&2; exit 1; }
  if [ -n "$uuid" ]; then
    sgdisk -n "${num}:${s}:${e}" -t "${num}:${code}" -c "${num}:${name}" -u "${num}:${uuid}" "$DEV" >/dev/null
  else
    sgdisk -n "${num}:${s}:${e}" -t "${num}:${code}" -c "${num}:${name}" "$DEV" >/dev/null
  fi
  s=$((e + 1))
}

add_part "$N_EFI"   128   0700 KLED-EFI      "$NVME_KLED_EFI_UUID"
add_part "$N_VBM"   4     8300 vbmeta_a
add_part "$N_BOOT"  64    8300 boot_a
add_part "$N_IBOOT" 8     8300 init_boot_a
add_part "$N_VBOOT" 32    8300 vendor_boot_a
add_part "$N_META"  64    8300 metadata
add_part "$N_MISC"  4     8300 misc
add_part "$N_SUPER" 12288 8300 super
[ "$s" -lt "$FREE_END" ] || { echo "userdata 剩余空间不足" >&2; exit 1; }
sgdisk -n "${N_DATA}:${s}:${FREE_END}" -t "${N_DATA}:8300" -c "${N_DATA}:userdata" "$DEV" >/dev/null

partx -a "$DEV" 2>/dev/null || partx -u "$DEV" 2>/dev/null || partprobe "$DEV" 2>/dev/null || true
udevadm settle --timeout=10 || sleep 2

for n in $(seq "$N_EFI" "$N_DATA"); do
  [ -b "${DEV}${PSEP}${n}" ] || { echo "错误: 新分区设备节点 ${DEV}${PSEP}${n} 未出现！" >&2; exit 1; }
done

log "[3/6] 按字节精确偏移写入系统分区并清零 userdata 头部..."
img_part_info() {
  sgdisk -i "$1" "$IMG" | awk '/First sector:/ {a=$3} /Last sector:/ {b=$3} END {print a, (b-a+1)}'
}
copy_img_part() {
  local src_idx=$1 dst_part=$2 label=$3
  read -r off cnt < <(img_part_info "$src_idx")
  dd if="$IMG" of="$dst_part" bs=1M iflag=skip_bytes,count_bytes \
    skip="$((off * 512))" count="$((cnt * 512))" conv=fsync status=none
  log "  已写入 $label -> $dst_part ($((cnt / 2048)) MiB)"
}

copy_img_part 2 "${DEV}${PSEP}${N_VBM}"   "vbmeta_a"
copy_img_part 3 "${DEV}${PSEP}${N_BOOT}"  "boot_a"
copy_img_part 4 "${DEV}${PSEP}${N_IBOOT}" "init_boot_a"
copy_img_part 5 "${DEV}${PSEP}${N_VBOOT}" "vendor_boot_a"
copy_img_part 6 "${DEV}${PSEP}${N_META}"  "metadata"
copy_img_part 7 "${DEV}${PSEP}${N_MISC}"  "misc"

read -r s_off s_cnt < <(img_part_info 8)
log "  写入 super (12 GiB) -> ${DEV}${PSEP}${N_SUPER}..."
dd if="$IMG" of="${DEV}${PSEP}${N_SUPER}" bs=4M iflag=skip_bytes,count_bytes \
  skip="$((s_off * 512))" count="$((s_cnt * 512))" conv=fsync status=progress

dd if=/dev/zero of="${DEV}${PSEP}${N_DATA}" bs=1M count=32 conv=fsync status=none

log "[4/6] 准备独立引导分区 ${DEV}${PSEP}${N_EFI} (KLED-EFI) 与专属 initrd.img..."
mkfs.fat -F 32 -n KLED-NVME "${DEV}${PSEP}${N_EFI}" >/dev/null

MNT_SRC_ESP="$WORK/src-esp"; MNT_DST_ESP="$WORK/dst-esp"
mkdir -p "$MNT_SRC_ESP" "$MNT_DST_ESP"
read -r e_off e_cnt < <(img_part_info 1)
mount -o ro,loop,offset="$((e_off * 512))",sizelimit="$((e_cnt * 512))" "$IMG" "$MNT_SRC_ESP"
mount "${DEV}${PSEP}${N_EFI}" "$MNT_DST_ESP"

mkdir -p "$MNT_DST_ESP/kled-nvme"
cp "$MNT_SRC_ESP/kled/kernel" "$MNT_DST_ESP/kled-nvme/kernel"

python3 - "$MNT_SRC_ESP/kled/initrd.img" "$MNT_DST_ESP/kled-nvme/initrd.img" "$NVME_KLED_EFI_UUID" <<'PY'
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
PY

CMD_NORMAL=$(awk '/linux \/kled\/kernel/ && /gfx=mesa/ && /vulkan=intel/ && /loglevel=6/ {sub(/^.*\/kled\/kernel /, ""); sub(/ androidboot\.kled\.gfx=.*$/, ""); print; exit}' "$MNT_SRC_ESP/kled/grub.cfg")
CMD_DEBUG=$(awk '/linux \/kled\/kernel/ && /loglevel=7/ {sub(/^.*\/kled\/kernel /, ""); sub(/ androidboot\.kled\.gfx=.*$/, ""); print; exit}' "$MNT_SRC_ESP/kled/grub.cfg")
[ -n "$CMD_NORMAL" ] || { echo "错误: 未能从源 grub.cfg 解析内核参数" >&2; exit 1; }
[ -n "$CMD_DEBUG" ]  || CMD_DEBUG="$CMD_NORMAL ignore_loglevel loglevel=7"

umount "$MNT_SRC_ESP"; MNT_SRC_ESP=""
umount "$MNT_DST_ESP"; MNT_DST_ESP=""
KLED_FS_UUID=$(blkid -s UUID -o value "${DEV}${PSEP}${N_EFI}")

if [ "$UPDATE_GRUB" = "1" ] && [ -f /etc/grub.d/40_custom ] && command -v grub-mkconfig >/dev/null 2>&1; then
  log "[5/6] 写入 /etc/grub.d/40_custom 并刷新 GRUB 菜单..."
  CUSTOM="/etc/grub.d/40_custom"
  [ -f "${CUSTOM}.kled-bak" ] || cp -a "$CUSTOM" "${CUSTOM}.kled-bak"
  sed -i '/^# BEGIN KLED-ALOS NVME$/,/^# END KLED-ALOS NVME$/d' "$CUSTOM"

  cat >> "$CUSTOM" <<EOF
# BEGIN KLED-ALOS NVME
menuentry "Google Kled ALOS (Android 17 Desktop - Intel Iris Mesa GL + ANV)" {
    insmod part_gpt
    insmod fat
    search --no-floppy --fs-uuid --set=root $KLED_FS_UUID
    linux /kled-nvme/kernel $CMD_NORMAL androidboot.kled.gfx=mesa androidboot.kled.vulkan=intel
    initrd /kled-nvme/initrd.img
}

menuentry "Google Kled ALOS (Android 17 Desktop - Intel Native ANGLE + ANV)" {
    insmod part_gpt
    insmod fat
    search --no-floppy --fs-uuid --set=root $KLED_FS_UUID
    linux /kled-nvme/kernel $CMD_NORMAL androidboot.kled.gfx=native
    initrd /kled-nvme/initrd.img
}

menuentry "Google Kled ALOS (Verbose Debug Console - NVMe)" {
    insmod part_gpt
    insmod fat
    search --no-floppy --fs-uuid --set=root $KLED_FS_UUID
    linux /kled-nvme/kernel $CMD_DEBUG androidboot.kled.gfx=mesa androidboot.kled.vulkan=intel
    initrd /kled-nvme/initrd.img
}
# END KLED-ALOS NVME
EOF
  chmod 0755 "$CUSTOM"
  if [ -d /boot/grub ]; then
    grub-mkconfig -o /boot/grub/grub.cfg
  elif [ -d /boot/grub2 ]; then
    grub2-mkconfig -o /boot/grub2/grub.cfg
  fi
else
  log "[5/6] 已跳过自动更新 GRUB（--no-grub 或宿主非 GRUB）；独立引导 FAT32 UUID = $KLED_FS_UUID，PARTUUID = $NVME_KLED_EFI_UUID"
fi

log "[6/6] 刷新落盘完成！"
sync
lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTLABEL "$DEV"
