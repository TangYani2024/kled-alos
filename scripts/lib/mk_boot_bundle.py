#!/usr/bin/env python3
"""
M1 安全最小 UEFI + Boot-v4 引导构建器（可选独立串口调试工具，零绝对路径）。
默认基于仓库根目录运行，也可通过环境变量 REPO_ROOT 覆盖。
"""

import os
import re
import shutil
import struct
import subprocess
import tempfile

REPO_ROOT = os.environ.get(
    "REPO_ROOT",
    os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")),
)
RAW = os.path.join(REPO_ROOT, "raw")
OUT = os.path.join(REPO_ROOT, "out")
ESP = os.path.join(OUT, "esp")

DANGEROUS_KOS = {
    "spi-intel.ko",
    "spi-intel-pci.ko",
    "spi-nor.ko",
    "mtd.ko",
    "tpm.ko",
    "tpm_tis_i2c_cr50.ko",
}

STRIP_CMDLINE_PREFIXES = (
    "spi-intel.writeable=",
    "spi-intel.ignore_protection_status=",
    "fred=",
    "console=",
    "module_blacklist=",
    "snd_intel_sdw_acpi.sdw_link_mask=",
    "snd_intel_dspcfg.dsp_driver=",
    "snd_sof_intel_hda_common.sof_use_tplg_nhlt=",
    "snd_sof_pci.ipc_type=",
)

SAFETY_MODULE_BLACKLIST = ",".join([
    "cros_ec_debugfs",
    "spi_intel",
    "spi_intel_pci",
    "spi_nor",
    "mtd",
    "tpm",
    "tpm_tis",
    "tpm_tis_core",
    "tpm_tis_spi",
    "tpm_tis_i2c_cr50",
    "tpm_crb",
])


def align_up(x: int, p: int) -> int:
    return ((x + p - 1) // p) * p


def pad4(data: bytes) -> bytes:
    rem = len(data) % 4
    return data if rem == 0 else data + b"\x00" * (4 - rem)


def make_bootconfig_trailer(text: str) -> bytes:
    raw = text.encode("utf-8")
    if not raw.endswith(b"\n"):
        raw += b"\n"
    raw += b"\x00"
    raw = pad4(raw)
    size = len(raw)
    csum = sum(raw) & 0xFFFFFFFF
    return raw + struct.pack("<II", size, csum) + b"#BOOTCONFIG\n"


def pack_dir_to_cpio(src_dir: str) -> bytes:
    entries = []
    for root, dirs, files in os.walk(src_dir):
        dirs.sort()
        files.sort()
        rel_root = os.path.relpath(root, src_dir)
        if rel_root != ".":
            entries.append(rel_root)
        for fn in files:
            entries.append(fn if rel_root == "." else os.path.join(rel_root, fn))
    file_list = ("\n".join(entries) + "\n").encode("utf-8")
    p_cpio = subprocess.run(
        ["cpio", "-o", "-H", "newc", "-R", "0:0", "--reproducible", "--quiet"],
        cwd=src_dir,
        input=file_list,
        capture_output=True,
        check=True,
    )
    return p_cpio.stdout


def compress_lz4_legacy(data: bytes) -> bytes:
    p_lz4 = subprocess.run(
        ["lz4", "-l", "-9", "-c"],
        input=data,
        capture_output=True,
        check=True,
    )
    return pad4(p_lz4.stdout + b"\x00\x00\x00\x00")


def sanitize_cmdline(orig: str, debug_serial: bool = True) -> tuple[str, list[str]]:
    tokens = orig.split()
    kept, removed = [], []
    for tok in tokens:
        if any(tok.startswith(pref) for pref in STRIP_CMDLINE_PREFIXES):
            removed.append(tok)
        else:
            kept.append(tok)

    if "bootconfig" not in kept:
        kept.append("bootconfig")

    kept.append("efi_pstore.pstore_disable=1")
    kept.append(f"module_blacklist={SAFETY_MODULE_BLACKLIST}")
    kept = [t for t in kept if t not in ("softlockup_panic=1", "nmi_watchdog=panic")]

    if debug_serial:
        kept.extend([
            "console=ttyS0,115200n8",
            "earlycon=uart8250,io,0x3f8,115200n8",
            "loglevel=7",
            "initcall_debug=0",
            "panic=0",
        ])
    else:
        kept.append("console=tty0")

    return " ".join(kept), removed


def main():
    os.makedirs(OUT, exist_ok=True)
    if os.path.exists(ESP):
        shutil.rmtree(ESP)
    os.makedirs(os.path.join(ESP, "EFI", "BOOT"), exist_ok=True)
    os.makedirs(os.path.join(ESP, "kled"), exist_ok=True)

    m2_kernel = os.path.join(REPO_ROOT, "kernel", "out-kled", "kernel")
    if os.path.exists(m2_kernel):
        kernel = open(m2_kernel, "rb").read()
        k_src = "自编同构内核 (kernel/out-kled/kernel)"
    else:
        with open(os.path.join(RAW, "boot_a.img"), "rb") as f:
            bh = f.read(4096)
            ksize = struct.unpack("<I", bh[8:12])[0]
            kernel = f.read(ksize)
        k_src = "原厂 boot_a 内核"
    kernel_out = os.path.join(ESP, "kled", "kernel")
    with open(kernel_out, "wb") as f:
        f.write(kernel)
    print(f"[1/4] 写入内核 [{k_src}]: {kernel_out} ({len(kernel)/1024**2:.2f} MiB)")

    with open(os.path.join(RAW, "init_boot_a.img"), "rb") as f:
        ibh = f.read(4096)
        ib_ksize, ib_rsize = struct.unpack("<II", ibh[8:16])
        f.seek(4096 + align_up(ib_ksize, 4096))
        init_boot_ramdisk = f.read(ib_rsize)

    with open(os.path.join(RAW, "vendor_boot_a.img"), "rb") as f:
        vh = f.read(4096)
        _, pgsz, _, _, vr_sz = struct.unpack("<IIIII", vh[8:28])
        orig_cmdline = vh[28:28 + 2048].split(b"\x00", 1)[0].decode("utf-8", errors="replace")
        hsz, dtb_sz, _ = struct.unpack("<IIQ", vh[2096:2112])
        vrt_sz, vrt_num, vrt_esz, bc_sz = struct.unpack("<IIII", vh[2112:2128])
        vr_off = align_up(hsz, pgsz)
        vrt_off = vr_off + align_up(vr_sz, pgsz) + align_up(dtb_sz, pgsz)
        bc_off = vrt_off + align_up(vrt_sz, pgsz)
        f.seek(bc_off)
        orig_bootconfig = f.read(bc_sz).decode("utf-8", errors="replace").strip("\x00")
        f.seek(vrt_off)
        vrt_buf = f.read(vrt_num * vrt_esz)

        microcode_cpio, platform_lz4_raw, dlkm_lz4_raw = b"", b"", b""
        for idx in range(vrt_num):
            ent = vrt_buf[idx * vrt_esz : (idx + 1) * vrt_esz]
            r_sz, r_rel, r_type = struct.unpack("<III", ent[:12])
            f.seek(vr_off + r_rel)
            blob = f.read(r_sz)
            if r_type == 1:
                tr = blob.find(b"TRAILER!!!")
                pos = tr + len(b"TRAILER!!!")
                while pos < len(blob) and blob[pos] == 0:
                    pos += 1
                microcode_cpio = blob[:pos]
                platform_lz4_raw = blob[pos:]
            elif r_type == 3:
                dlkm_lz4_raw = blob

    with tempfile.TemporaryDirectory() as td:
        plat_dir = os.path.join(td, "plat")
        os.makedirs(plat_dir)
        plat_cpio = subprocess.run(["lz4", "-dc"], input=platform_lz4_raw, capture_output=True, check=True).stdout
        subprocess.run(["cpio", "-idmu", "--quiet"], cwd=plat_dir, input=plat_cpio, check=True)
        fstab_path = os.path.join(plat_dir, "first_stage_ramdisk", "fstab.android-desktop")
        with open(fstab_path, "r") as ff:
            orig_lines = ff.readlines()
        new_lines = [l for l in orig_lines if not ("voldmanaged=" in l and not l.strip().startswith("/devices/*/usb"))]
        with open(fstab_path, "w") as ff:
            ff.writelines(new_lines)
        clean_plat_cpio = pack_dir_to_cpio(plat_dir)

        dlkm_dir = os.path.join(td, "dlkm")
        os.makedirs(dlkm_dir)
        dlkm_cpio = subprocess.run(["lz4", "-dc"], input=dlkm_lz4_raw, capture_output=True, check=True).stdout
        subprocess.run(["cpio", "-idmu", "--quiet"], cwd=dlkm_dir, input=dlkm_cpio, check=True)
        mod_dir = os.path.join(dlkm_dir, "lib", "modules")
        for ko in sorted(DANGEROUS_KOS):
            p = os.path.join(mod_dir, ko)
            if os.path.exists(p):
                os.remove(p)
        for meta in ("modules.load", "modules.dep", "modules.alias"):
            mp = os.path.join(mod_dir, meta)
            if os.path.exists(mp):
                lines = open(mp).readlines()
                base_names = tuple(k[:-3].replace("-", "[-_]") for k in DANGEROUS_KOS)
                pat = re.compile(r"\b(" + "|".join(base_names) + r")(\.ko)?\b")
                open(mp, "w").writelines([l for l in lines if not pat.search(l)])
        clean_dlkm_cpio = pack_dir_to_cpio(dlkm_dir)

    init_boot_cpio = subprocess.run(["lz4", "-dc"], input=init_boot_ramdisk, capture_output=True, check=True).stdout
    combined_lz4 = compress_lz4_legacy(pad4(clean_plat_cpio) + pad4(clean_dlkm_cpio) + pad4(init_boot_cpio))

    bootconfig_text = orig_bootconfig.strip() + "\n" + "\n".join([
        'androidboot.slot_suffix = "_a"',
        'androidboot.force_normal_boot = "1"',
        'androidboot.verifiedbootstate = "orange"',
        'androidboot.selinux = "permissive"',
        'androidboot.serialconsole = "1"',
    ]) + "\n"
    initrd_blob = pad4(microcode_cpio) + combined_lz4 + make_bootconfig_trailer(bootconfig_text)
    initrd_out = os.path.join(ESP, "kled", "initrd.img")
    with open(initrd_out, "wb") as f:
        f.write(initrd_blob)
    print(f"[2/4] 合成最小调试 Boot-v4 initrd: {initrd_out} ({len(initrd_blob)/1024**2:.2f} MiB)")

    cmdline_serial, _ = sanitize_cmdline(orig_cmdline, debug_serial=True)
    cmdline_normal, _ = sanitize_cmdline(orig_cmdline, debug_serial=False)
    grub_cfg = f"""serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1
terminal_input serial console
terminal_output serial console
set timeout=2
set default=0

menuentry "Kled ALOS - UEFI Safe Debug (Serial ttyS0)" {{
    linux /kled/kernel {cmdline_serial}
    initrd /kled/initrd.img
}}

menuentry "Kled ALOS - UEFI Safe Normal (tty0)" {{
    linux /kled/kernel {cmdline_normal}
    initrd /kled/initrd.img
}}
"""
    with open(os.path.join(ESP, "kled", "grub.cfg"), "w") as f:
        f.write(grub_cfg)

    with tempfile.NamedTemporaryFile("w", suffix=".cfg", delete=False) as stub:
        stub.write("search --no-floppy --file --set=root /kled/grub.cfg\nconfigfile ($root)/kled/grub.cfg\n")
        stub_path = stub.name
    try:
        bootx64 = os.path.join(ESP, "EFI", "BOOT", "BOOTX64.EFI")
        subprocess.run(
            [
                "grub-mkstandalone", "-O", "x86_64-efi", "-o", bootx64,
                "--modules=part_gpt part_msdos fat normal linux configfile search search_fs_file serial terminal echo test all_video efi_gop",
                "--locales=", "--fonts=", f"boot/grub/grub.cfg={stub_path}",
            ],
            check=True,
        )
        print(f"[3/4] 生成 UEFI 引导器: {bootx64}")
    finally:
        os.unlink(stub_path)
    print(f"[4/4] 完成，ESP 目录位于: {ESP}")


if __name__ == "__main__":
    main()
