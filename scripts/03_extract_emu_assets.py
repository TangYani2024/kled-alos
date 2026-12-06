#!/usr/bin/env python3
"""
Step 3 (免 root):
自动下载并解析 Google 官方 Android 17 x86_64 模拟器系统镜像 (x86_64-37.0_r06.zip)：
  1. 校验 API 版本与原镜像一致；
  2. 提取通用指令集版 libz.so、bionic bootstrap (libc/libm/libdl/libdl_android/linker64)
     与 com.android.runtime.apex（严格符号 100% 覆盖 + 零 GFNI/AVX-VNNI/AVX-IFMA/SHA-NI 双门禁）；
  3. 提取 AOSP 软件 KeyMint 与软件 Gatekeeper 及在原厂 vendor_a/lib64 中缺失的依赖 .so 闭包；
输出至 build/emu-assets/（全相对路径，零硬编码）。
"""

import os
import re
import shutil
import struct
import subprocess
import tempfile
import zipfile

REPO_ROOT = os.environ.get(
    "REPO_ROOT",
    os.path.abspath(os.path.join(os.path.dirname(__file__), "..")),
)
EMU_URL = os.environ.get(
    "EMU_URL",
    "https://dl.google.com/android/repository/sys-img/google_apis/x86_64-37.0_r06.zip",
)
DL_DIR = os.path.join(REPO_ROOT, "dl")
DL_ZIP = os.path.join(DL_DIR, os.path.basename(EMU_URL))
UNP = os.path.join(REPO_ROOT, "unpacked")
OUT = os.path.join(REPO_ROOT, "build", "emu-assets")

BAD_ISA_RE = re.compile(
    r"\b(vgf2p8|gf2p8|vpdpbusd|vpdpwssd|vpmadd52|sha1rnds|sha1nexte|sha1msg|sha256rnds|sha256msg|vaesenc|vaesdec|vpclmulqdq)\b"
)


def parse_gpt_slice(img_path: str, part_name: str):
    sz = os.path.getsize(img_path)
    with open(img_path, "rb") as f:
        f.seek(512)
        if f.read(8) != b"EFI PART":
            return 0, sz
        f.seek(512)
        (_, _, _, _, _, _, _, _, _, _, part_lba, num_parts, ent_sz, _) = struct.unpack("<8sIIIIQQQQ16sQIII", f.read(92))
        f.seek(part_lba * 512)
        table = f.read(num_parts * ent_sz)
        gpt_parts = {}
        for i in range(num_parts):
            ent = table[i * ent_sz : (i + 1) * ent_sz]
            tguid, _, s_lba, e_lba, _ = struct.unpack("<16s16sQQQ", ent[:56])
            if tguid == b"\x00" * 16:
                continue
            name = ent[56:128].decode("utf-16le", errors="replace").split("\x00", 1)[0]
            gpt_parts[name] = (s_lba * 512, (e_lba - s_lba + 1) * 512)

        if part_name in gpt_parts:
            return gpt_parts[part_name]
        if "super" in gpt_parts:
            s_off, _ = gpt_parts["super"]
            f.seek(s_off + 12288)
            mh = f.read(256)
            m_magic, _, _, h_sz = struct.unpack("<IHHI", mh[:12])
            if m_magic == 0x414C5030:
                t_sz = struct.unpack("<I", mh[44:48])[0]
                p_off, p_num, p_esz = struct.unpack("<III", mh[80:92])
                e_off, e_num, e_esz = struct.unpack("<III", mh[92:104])
                f.seek(s_off + 12288 + h_sz)
                tbuf = f.read(t_sz)
                extents = [struct.unpack("<QIQI", tbuf[e_off + k * e_esz : e_off + k * e_esz + 24]) for k in range(e_num)]
                for pi in range(p_num):
                    pe = tbuf[p_off + pi * p_esz : p_off + (pi + 1) * p_esz]
                    pname = pe[:36].split(b"\x00", 1)[0].decode()
                    _, fext, nexts, _ = struct.unpack("<IIII", pe[36:52])
                    if nexts > 0 and pname in (part_name, f"{part_name}_a"):
                        return s_off + extents[fext][2] * 512, sum(extents[fext + k][0] for k in range(nexts)) * 512
    raise RuntimeError(f"在 {img_path} 的 GPT/super 中未找到分区 {part_name}")


def extract_selected_from_fs(img_path: str, part_hint: str, rel_paths: list[str], dst_dir: str):
    off, sz = parse_gpt_slice(img_path, part_hint)
    with open(img_path, "rb") as f:
        f.seek(off + 1024)
        m_erofs = f.read(4)
        f.seek(off + 1080)
        m_ext4 = f.read(2)

    os.makedirs(dst_dir, exist_ok=True)
    if m_erofs == b"\xe2\xe1\xf5\xe0":
        for rel in rel_paths:
            dst = os.path.join(dst_dir, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, "wb") as out:
                subprocess.run(
                    ["dump.erofs", f"--offset={off}", f"--path=/{rel}", "--cat", img_path],
                    stdout=out,
                    check=True,
                )
        return "erofs"
    elif m_ext4 == b"\x53\xef":
        tmp = img_path + f".{part_hint}.ext4"
        with open(img_path, "rb") as fin, open(tmp, "wb") as fout:
            fin.seek(off)
            rem = sz
            while rem > 0:
                c = fin.read(min(rem, 8 * 1024 * 1024))
                if not c:
                    break
                fout.write(c)
                rem -= len(c)
        try:
            cmds = []
            for rel in rel_paths:
                dst = os.path.join(dst_dir, rel)
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                cmds.append(f"dump /{rel} {dst}")
            subprocess.run(["debugfs", "-f", "/dev/stdin", tmp], input=("\n".join(cmds) + "\n").encode(), check=True, capture_output=True)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        return "ext4"
    else:
        raise RuntimeError(f"无法识别 {img_path} @ {off} 的文件系统")


def extract_fs_image(img_path: str, dst_dir: str, part_hint: str):
    off, sz = parse_gpt_slice(img_path, part_hint)
    with open(img_path, "rb") as f:
        f.seek(off + 1024)
        m_erofs = f.read(4)
        f.seek(off + 1080)
        m_ext4 = f.read(2)

    if os.path.exists(dst_dir):
        shutil.rmtree(dst_dir)
    os.makedirs(dst_dir, exist_ok=True)

    if m_erofs == b"\xe2\xe1\xf5\xe0":
        subprocess.run(
            ["fsck.erofs", f"--offset={off}", f"--extract={dst_dir}", "--no-preserve-owner", img_path],
            check=True,
            capture_output=True,
        )
        return "erofs"
    elif m_ext4 == b"\x53\xef":
        tmp = None if off == 0 else img_path + f".{part_hint}.ext4"
        ext_path = img_path
        if tmp:
            with open(img_path, "rb") as fin, open(tmp, "wb") as fout:
                fin.seek(off)
                rem = sz
                while rem > 0:
                    c = fin.read(min(rem, 8 * 1024 * 1024))
                    if not c:
                        break
                    fout.write(c)
                    rem -= len(c)
            ext_path = tmp
        try:
            subprocess.run(["debugfs", "-R", f"rdump / {dst_dir}", ext_path], check=True, capture_output=True)
        finally:
            if tmp and os.path.exists(tmp):
                os.unlink(tmp)
        return "ext4"
    else:
        raise RuntimeError(f"无法识别 {img_path} @ {off} 的文件系统")


def get_dyn_syms(elf_path: str) -> set[tuple[str, str, str]]:
    env = dict(os.environ, LC_ALL="C")
    r = subprocess.run(["readelf", "--dyn-syms", "-W", elf_path], capture_output=True, text=True, check=True, env=env)
    syms = set()
    for line in r.stdout.splitlines():
        parts = line.split()
        if "<OS" in parts and "specific>:" in parts:
            idx = parts.index("<OS")
            parts[idx : idx + 3] = ["FUNC"]
        if len(parts) >= 8 and parts[6] != "UND" and parts[4] != "LOCAL":
            name = parts[7].split("@", 1)[0]
            if name == "__llvm_fs_discriminator__":
                continue
            sym_type = "FUNC" if parts[3] in ("IFUNC", "FUNC") else parts[3]
            syms.add((name, sym_type, parts[4]))
    return syms


def get_needed(elf_path: str) -> list[str]:
    r = subprocess.run(["readelf", "-d", elf_path], capture_output=True, text=True, check=True)
    out = []
    for line in r.stdout.splitlines():
        if "(NEEDED)" in line:
            m = re.search(r"\[([^\]]+)\]", line)
            if m:
                out.append(m.group(1))
    return out


def has_bad_isa(elf_path: str) -> list[str]:
    r = subprocess.run(["objdump", "-d", elf_path], capture_output=True, text=True)
    return sorted(set(BAD_ISA_RE.findall(r.stdout)))


def check_lib_swap(img_elf: str, emu_elf: str, label: str):
    hits = has_bad_isa(emu_elf)
    if hits:
        raise RuntimeError(f"{label}: 模拟器版本仍含不支持的新指令 {hits}")
    s_img = get_dyn_syms(img_elf)
    s_emu = get_dyn_syms(emu_elf)
    missing = s_img - s_emu
    if missing:
        raise RuntimeError(f"{label}: 缺少 {len(missing)} 个原镜像导出符号，例如 {sorted(missing)[:5]}")
    print(f"  [门禁通过] {label}: 原厂 {len(s_img)} 符号全覆盖，零新指令")


def get_sdk(prop_path: str) -> str:
    for line in open(prop_path, errors="replace"):
        if line.startswith("ro.build.version.sdk=") or line.startswith("ro.vendor.build.version.sdk="):
            return line.split("=", 1)[1].strip()
    return "?"


def main():
    os.makedirs(DL_DIR, exist_ok=True)
    if not os.path.exists(DL_ZIP):
        print(f"[0/4] 自动下载 Android 17 x86_64 模拟器镜像 (~2.1 GiB): {EMU_URL}")
        part = DL_ZIP + ".part"
        subprocess.run(["curl", "-fL", "-C", "-", "--retry", "3", "-o", part, EMU_URL], check=True)
        os.replace(part, DL_ZIP)

    if os.path.exists(OUT):
        shutil.rmtree(OUT)
    os.makedirs(OUT, exist_ok=True)

    with tempfile.TemporaryDirectory() as td:
        print(f"[1/4] 从 {os.path.basename(DL_ZIP)} 解出 system.img 与 vendor.img...")
        with zipfile.ZipFile(DL_ZIP, "r") as zf:
            sys_entry = next(n for n in zf.namelist() if n.endswith("/system.img") or n == "system.img")
            vnd_entry = next(n for n in zf.namelist() if n.endswith("/vendor.img") or n == "vendor.img")
            sys_img = zf.extract(sys_entry, td)
            vnd_img = zf.extract(vnd_entry, td)

        emu_sys = os.path.join(td, "emu_sys")
        emu_vnd = os.path.join(td, "emu_vnd")
        sys_needed = [
            "system/build.prop",
            "system/lib64/libz.so",
            "system/lib64/bootstrap/libc.so",
            "system/lib64/bootstrap/libm.so",
            "system/lib64/bootstrap/libdl.so",
            "system/lib64/bootstrap/libdl_android.so",
            "system/bin/bootstrap/linker64",
            "system/apex/com.android.runtime.apex",
        ]
        t1 = extract_selected_from_fs(sys_img, "system", sys_needed, emu_sys)
        t2 = extract_fs_image(vnd_img, emu_vnd, "vendor")
        print(f"      解包完成: system({t1}, 按需提取 8 文件), vendor({t2})")

        img_sdk = get_sdk(os.path.join(UNP, "system_a/system/build.prop"))
        emu_sdk = get_sdk(os.path.join(emu_sys, "system/build.prop"))
        print(f"[2/4] 校验 Android API 版本: image={img_sdk}, emulator={emu_sdk}")
        if img_sdk != emu_sdk:
            raise SystemExit(f"API 版本不匹配: {img_sdk} vs {emu_sdk}")

        print("[3/4] 校验并提取通用基础库 (libz + bionic + runtime APEX)...")
        libs_out = os.path.join(OUT, "system-libs")
        os.makedirs(libs_out, exist_ok=True)
        for rel in (
            "lib64/libz.so",
            "lib64/bootstrap/libc.so",
            "lib64/bootstrap/libm.so",
            "lib64/bootstrap/libdl.so",
            "lib64/bootstrap/libdl_android.so",
            "bin/bootstrap/linker64",
        ):
            img_f = os.path.join(UNP, "system_a/system", rel)
            emu_f = os.path.join(emu_sys, "system", rel)
            check_lib_swap(img_f, emu_f, f"system/{rel}")
            dst = os.path.join(libs_out, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(emu_f, dst)

        apex_rel = "apex/com.android.runtime.apex"
        img_apex = os.path.join(UNP, "system_a/system", apex_rel)
        emu_apex = os.path.join(emu_sys, "system", apex_rel)
        for tag, ap in (("img", img_apex), ("emu", emu_apex)):
            pay = os.path.join(td, f"rt_{tag}.img")
            with zipfile.ZipFile(ap, "r") as az:
                open(pay, "wb").write(az.read("apex_payload.img"))
            extract_fs_image(pay, os.path.join(td, f"rt_{tag}"), "apex")
        for sub in ("lib64/bionic/libc.so", "lib64/bionic/libm.so", "lib64/bionic/libdl.so", "lib64/bionic/libdl_android.so", "bin/linker64"):
            check_lib_swap(os.path.join(td, "rt_img", sub), os.path.join(td, "rt_emu", sub), f"runtime.apex/{sub}")
        dst_apex = os.path.join(libs_out, apex_rel)
        os.makedirs(os.path.dirname(dst_apex), exist_ok=True)
        shutil.copy2(emu_apex, dst_apex)
        print("  [门禁通过] com.android.runtime.apex 已提取")

        print("[4/4] 提取软件 KeyMint + 软件 Gatekeeper 及缺失依赖库闭包...")
        sec_out = os.path.join(OUT, "vendor-security")
        for sub in ("bin/hw", "etc/init", "etc/vintf/manifest", "lib64"):
            os.makedirs(os.path.join(sec_out, sub), exist_ok=True)

        img_vlib = os.path.join(UNP, "vendor_a/lib64")
        emu_vlib = os.path.join(emu_vnd, "lib64")

        shutil.copy2(
            os.path.join(emu_vnd, "bin/hw/android.hardware.security.keymint-service"),
            os.path.join(sec_out, "bin/hw/android.hardware.security.keymint-service"),
        )
        shutil.copy2(
            os.path.join(emu_vnd, "etc/init/android.hardware.security.keymint-service.rc"),
            os.path.join(sec_out, "etc/init/android.hardware.security.keymint-service.rc"),
        )
        vintf_dir = os.path.join(emu_vnd, "etc/vintf/manifest")
        for fn in sorted(os.listdir(vintf_dir)):
            fp = os.path.join(vintf_dir, fn)
            if not os.path.isfile(fp):
                continue
            if re.search(r"security\.(keymint|sharedsecret|secureclock)", open(fp, errors="replace").read()):
                shutil.copy2(fp, os.path.join(sec_out, "etc/vintf/manifest", fn))

        gk_apex = os.path.join(emu_vnd, "apex/com.android.hardware.gatekeeper.nonsecure.apex")
        gk_pay = os.path.join(td, "gk.img")
        with zipfile.ZipFile(gk_apex, "r") as az:
            open(gk_pay, "wb").write(az.read("apex_payload.img"))
        gk_tree = os.path.join(td, "gk_tree")
        extract_fs_image(gk_pay, gk_tree, "apex")
        shutil.copy2(
            os.path.join(gk_tree, "bin/hw/android.hardware.gatekeeper-service.nonsecure"),
            os.path.join(sec_out, "bin/hw/android.hardware.gatekeeper-service"),
        )
        with open(os.path.join(sec_out, "etc/init/android.hardware.gatekeeper-service.rc"), "w") as f:
            f.write(
                "service vendor.gatekeeper-default /vendor/bin/hw/android.hardware.gatekeeper-service\n"
                "    class early_hal\n"
                "    user system\n"
                "    group system\n"
            )
        for fn in sorted(os.listdir(os.path.join(gk_tree, "etc/vintf"))):
            if fn.endswith(".xml"):
                shutil.copy2(os.path.join(gk_tree, "etc/vintf", fn), os.path.join(sec_out, "etc/vintf/manifest", fn))

        queue = [
            os.path.join(sec_out, "bin/hw/android.hardware.security.keymint-service"),
            os.path.join(sec_out, "bin/hw/android.hardware.gatekeeper-service"),
        ]
        added_libs = set()
        while queue:
            cur = queue.pop(0)
            for dep in get_needed(cur):
                if dep in added_libs or os.path.exists(os.path.join(img_vlib, dep)):
                    continue
                cand_gk = os.path.join(gk_tree, "lib64", dep)
                cand_ev = os.path.join(emu_vlib, dep)
                src = cand_gk if os.path.exists(cand_gk) else (cand_ev if os.path.exists(cand_ev) else None)
                if not src:
                    continue
                dst = os.path.join(sec_out, "lib64", dep)
                shutil.copy2(src, dst)
                added_libs.add(dep)
                queue.append(dst)
        print(f"  [依赖库闭包] 共补齐 {len(added_libs)} 个 .so: {', '.join(sorted(added_libs))}")

    print(f"\n=== Step 3 模拟器通用库与软件安全组件已全部就绪 -> {OUT} ===")


if __name__ == "__main__":
    main()
