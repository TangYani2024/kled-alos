#!/usr/bin/env bash
# Step 9 [可选]: 为 Kled ALOS 生成集成 SukiSU Nova v3.0.0 (LKM 模式) 的 initrd-ksu.img
# 特点：
#   - 100% 保持原版 GKI 6.18.21 内核与 4503 驱动 kABI 零差异、EROFS 只读与 SELinux Enforcing
#   - 纯 Python 字节流无损修改 init_boot_a newc cpio（保留 /dev/null 等设备节点，免 root！）
# 用法：
#   ./scripts/09_build_sukisu_initrd.sh <boot_part_uuid> [output_initrd] [boot_source]
# 示例：
#   ./scripts/09_build_sukisu_initrd.sh "$(sudo blkid -s PARTUUID -o value /dev/nvme0n1p6)"
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd curl python3 cpio lz4 depmod

ESP_UUID="${1:?用法: $0 <boot_part_uuid> [output_initrd] [boot_source]}"
OUT_INITRD="${2:-$BUILD_DIR/sukisu/initrd-ksu.img}"
BOOT_SRC="${3:-internal}"

SUKISU_VER="${SUKISU_VER:-v3.0.0}"
SUKISU_BASE="https://github.com/SukiSU-Ultra/SukiSU-Ultra/releases/download/${SUKISU_VER}"
SUKISU_DIR="$DL_DIR/sukisu-${SUKISU_VER}"
mkdir -p "$SUKISU_DIR" "$(dirname "$OUT_INITRD")"

KSUINIT="$SUKISU_DIR/ksuinit-x86_64"
LKM="$SUKISU_DIR/lkm-x86_64-android17-6.18_kernelsu.ko"
APK="$SUKISU_DIR/SukiSU_Nova_${SUKISU_VER}_35000-x86_64-release.apk"

fetch_if_missing() {
  local dst=$1 url=$2
  if [ ! -s "$dst" ]; then
    log "下载 $(basename "$dst")..."
    curl -fL --retry 3 -o "$dst.part" "$url"
    mv "$dst.part" "$dst"
  fi
}

fetch_if_missing "$KSUINIT" "$SUKISU_BASE/ksuinit-x86_64"
fetch_if_missing "$LKM"     "$SUKISU_BASE/lkm-x86_64-android17-6.18_kernelsu.ko"
fetch_if_missing "$APK"     "$SUKISU_BASE/SukiSU_Nova_${SUKISU_VER}_35000-x86_64-release.apk"

M2_OUT="${M2_OUT:-$KERNEL_DIR/out-kled}"
KREL=$(cat "$M2_OUT/kernel.release")

python3 - "$REPO_ROOT" "$RAW_DIR" "$M2_OUT" "$OUT_INITRD" "$ESP_UUID" "$BOOT_SRC" "$KSUINIT" "$LKM" "$KREL" <<'PY'
import os, re, shutil, struct, subprocess, sys, tempfile

PROJ, RAW, M2_OUT, OUT_INITRD, ESP_UUID, BOOT_SRC, KSUINIT, LKM, KREL = sys.argv[1:10]
EMU_LIBS = os.path.join(PROJ, "build", "emu-assets", "system-libs")
M2_MODS = os.path.join(M2_OUT, "modroot", "lib", "modules", KREL)

DANGEROUS_KOS = {"spi-intel.ko", "spi-intel-pci.ko", "spi-nor.ko", "mtd.ko", "tpm.ko", "tpm_tis_i2c_cr50.ko"}

def align_up(x, p): return ((x + p - 1) // p) * p
def pad4(b): return b if len(b) % 4 == 0 else b + b"\x00" * (4 - len(b) % 4)

def pack_cpio_root(d):
    entries = []
    for root, dirs, files in os.walk(d):
        dirs.sort(); files.sort()
        rel = os.path.relpath(root, d)
        if rel != ".": entries.append(rel)
        for fn in files: entries.append(fn if rel == "." else os.path.join(rel, fn))
    fl = ("\n".join(entries) + "\n").encode()
    return subprocess.run(
        ["cpio", "-o", "-H", "newc", "-R", "0:0", "--reproducible", "--quiet"],
        cwd=d, input=fl, capture_output=True, check=True
    ).stdout

def parse_newc(buf: bytes):
    entries = []
    pos, n = 0, len(buf)
    while pos + 110 <= n:
        magic = buf[pos:pos+6]
        if magic != b"070701":
            while pos < n and buf[pos] == 0: pos += 1
            if pos + 110 > n: break
            magic = buf[pos:pos+6]
            if magic != b"070701": raise ValueError(f"Unexpected cpio magic at {pos}: {magic!r}")
        fields = [int(buf[pos+6+i*8:pos+14+i*8], 16) for i in range(13)]
        filesize, namesize = fields[6], fields[11]
        name_start = pos + 110
        name = buf[name_start:name_start+namesize-1].decode("utf-8", "surrogateescape")
        data_start = align_up(name_start + namesize, 4)
        data = buf[data_start:data_start+filesize]
        pos = align_up(data_start + filesize, 4)
        if name == "TRAILER!!!": break
        entries.append([fields, name, data])
    return entries

def build_newc(entries) -> bytes:
    out = bytearray()
    for fields, name, data in entries:
        nb = name.encode("utf-8", "surrogateescape") + b"\x00"
        f = list(fields); f[6] = len(data); f[11] = len(nb)
        out += b"070701" + "".join(f"{v:08x}" for v in f).encode("ascii") + nb
        if len(out) % 4: out += b"\x00" * (4 - len(out) % 4)
        out += data
        if len(out) % 4: out += b"\x00" * (4 - len(out) % 4)
    tb = b"TRAILER!!!\x00"
    tf = [0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, len(tb), 0]
    out += b"070701" + "".join(f"{v:08x}" for v in tf).encode("ascii") + tb
    if len(out) % 4: out += b"\x00" * (4 - len(out) % 4)
    return bytes(out)

def make_newc_file(ino: int, mode: int, name: str, data: bytes):
    return [[ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name) + 1, 0], name, data]

with open(os.path.join(RAW, "init_boot_a.img"), "rb") as f:
    h = f.read(4096)
    ks, rs = struct.unpack("<II", h[8:16])
    f.seek(4096 + align_up(ks, 4096))
    ib_raw = subprocess.run(["lz4", "-dc"], input=f.read(rs), capture_output=True, check=True).stdout

ib_entries = parse_newc(ib_raw)
found_init, max_ino = False, 100
for ent in ib_entries:
    max_ino = max(max_ino, ent[0][0])
    if ent[1] in ("init", "./init"):
        ent[1] = "init.real"
        found_init = True
assert found_init, "init_boot_a 中未找到 /init！"
ib_entries.append(make_newc_file(max_ino + 1, 0o100755, "init", open(KSUINIT, "rb").read()))
ib_entries.append(make_newc_file(max_ino + 2, 0o100644, "kernelsu.ko", open(LKM, "rb").read()))
ib_cpio = build_newc(ib_entries)

with open(os.path.join(RAW, "vendor_boot_a.img"), "rb") as f:
    vh = f.read(4096)
    _, pgsz, _, _, vr_sz = struct.unpack("<IIIII", vh[8:28])
    hsz, dtb_sz, _ = struct.unpack("<IIQ", vh[2096:2112])
    vrt_sz, vrt_num, vrt_esz, bc_sz = struct.unpack("<IIII", vh[2112:2128])
    vr_off = align_up(hsz, pgsz)
    vrt_off = vr_off + align_up(vr_sz, pgsz) + align_up(dtb_sz, pgsz)
    bc_off = vrt_off + align_up(vrt_sz, pgsz)
    f.seek(bc_off)
    orig_bc = f.read(bc_sz).decode().strip("\x00")
    f.seek(vrt_off)
    vrt_buf = f.read(vrt_num * vrt_esz)
    micro, plat_lz4, dlkm_lz4 = b"", b"", b""
    for i in range(vrt_num):
        ent = vrt_buf[i*vrt_esz:(i+1)*vrt_esz]
        rsz, rrel, rtype = struct.unpack("<III", ent[:12])
        f.seek(vr_off + rrel); blob = f.read(rsz)
        if rtype == 1:
            pos = blob.find(b"TRAILER!!!") + len(b"TRAILER!!!")
            while pos < len(blob) and blob[pos] == 0: pos += 1
            micro, plat_lz4 = blob[:pos], blob[pos:]
        elif rtype == 3:
            dlkm_lz4 = blob

with tempfile.TemporaryDirectory() as td:
    pd = os.path.join(td, "plat"); os.makedirs(pd)
    subprocess.run(["cpio", "-idmu", "--quiet"], cwd=pd, input=subprocess.run(["lz4", "-dc"], input=plat_lz4, capture_output=True, check=True).stdout, check=True)
    fb = os.path.join(pd, "first_stage_ramdisk", "fstab.android-desktop")
    lines = [l for l in open(fb) if not ("voldmanaged=" in l and not l.strip().startswith("/devices/*/usb"))]
    assert len(lines) > 5
    open(fb, "w").writelines(lines)
    fs_map = {
        "first_stage_ramdisk/system/lib64/libc.so": "lib64/bootstrap/libc.so",
        "first_stage_ramdisk/system/lib64/libm.so": "lib64/bootstrap/libm.so",
        "first_stage_ramdisk/system/lib64/libdl.so": "lib64/bootstrap/libdl.so",
        "first_stage_ramdisk/system/lib64/libz.so": "lib64/libz.so",
        "first_stage_ramdisk/system/bin/linker64": "bin/bootstrap/linker64",
    }
    for dst_rel, src_rel in fs_map.items():
        dst_p = os.path.join(pd, dst_rel)
        if os.path.exists(dst_p):
            shutil.copyfile(os.path.join(EMU_LIBS, src_rel), dst_p)
    plat_cpio = pack_cpio_root(pd)

    dd = os.path.join(td, "dlkm"); os.makedirs(dd)
    subprocess.run(["cpio", "-idmu", "--quiet"], cwd=dd, input=subprocess.run(["lz4", "-dc"], input=dlkm_lz4, capture_output=True, check=True).stdout, check=True)
    md = os.path.join(dd, "lib", "modules")
    for ko in DANGEROUS_KOS:
        p = os.path.join(md, ko)
        if os.path.exists(p): os.remove(p)

    early_extras = [
        "virtio_pci_legacy_dev.ko", "virtio_pci_modern_dev.ko", "virtio_pci.ko",
        "virtio_blk.ko", "virtio_input.ko", "virtio_console.ko",
        "virtio_dma_buf.ko", "virtio-gpu.ko",
        "libata.ko", "libahci.ko", "ahci.ko",
    ]
    copied_early = []
    for name in early_extras:
        for r, _, fns in os.walk(M2_MODS):
            if name in fns:
                shutil.copy2(os.path.join(r, name), os.path.join(md, name))
                copied_early.append(name)
                break

    dt = os.path.join(td, "dep"); lm = os.path.join(dt, "lib", "modules", KREL); os.makedirs(lm)
    for fn in os.listdir(md):
        if fn.endswith(".ko"): shutil.copy2(os.path.join(md, fn), os.path.join(lm, fn))
    for aux in ("modules.order", "modules.builtin", "modules.builtin.modinfo"):
        open(os.path.join(lm, aux), "w").close()
    subprocess.run(["depmod", "-b", dt, KREL], check=True)
    dep_txt = re.sub(r"([^ :]+/)*([^ :/]+\.ko)", r"/lib/modules/\2", open(os.path.join(lm, "modules.dep")).read())
    open(os.path.join(md, "modules.dep"), "w").write(dep_txt)
    shutil.copy2(os.path.join(lm, "modules.alias"), os.path.join(md, "modules.alias"))

    ml_path = os.path.join(md, "modules.load")
    base_bad = tuple(k[:-3].replace("-", "[-_]") for k in DANGEROUS_KOS)
    bad_re = re.compile(r"\b(" + "|".join(base_bad) + r")(\.ko)?\b")
    ml = [l.strip() for l in open(ml_path) if l.strip() and not bad_re.search(l)]
    for name in copied_early:
        if name not in ml: ml.append(name)
    open(ml_path, "w").write("\n".join(ml) + "\n")
    dlkm_cpio = pack_cpio_root(dd)

combined = pad4(plat_cpio) + pad4(dlkm_cpio) + pad4(ib_cpio)
lz4_blob = subprocess.run(["lz4", "-l", "-9", "-c"], input=combined, capture_output=True, check=True).stdout
lz4_blob = pad4(lz4_blob + b"\x00\x00\x00\x00")

bc_lines = [
    orig_bc.strip(),
    f'androidboot.boot_part_uuid = "{ESP_UUID}"',
    'androidboot.slot_suffix = "_a"',
    'androidboot.force_normal_boot = "1"',
    'androidboot.verifiedbootstate = "orange"',
    'androidboot.vendor.apex.com.android.hardware.keymint.strongbox.desktop = "none"',
]
if BOOT_SRC:
    bc_lines.append(f'androidboot.boot_source = "{BOOT_SRC}"')
bc_text = "\n".join(bc_lines) + "\n"
bc_raw = pad4(bc_text.encode() + b"\x00")
bc_trailer = bc_raw + struct.pack("<II", len(bc_raw), sum(bc_raw) & 0xFFFFFFFF) + b"#BOOTCONFIG\n"

with open(OUT_INITRD, "wb") as f:
    f.write(pad4(micro) + lz4_blob + bc_trailer)

print(f">>> SukiSU Nova initrd 生成完成: {OUT_INITRD} ({os.path.getsize(OUT_INITRD)/1024**2:.2f} MiB, uuid={ESP_UUID})")
PY
log "管理器 APK 已下载至: $APK"
