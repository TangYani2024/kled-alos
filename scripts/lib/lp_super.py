#!/usr/bin/env python3
"""
极简透明的 Android super (liblp) 稀疏重建工具。
从原始母版 super 分区读取标准 Geometry / Metadata 骨架，
清空 system_b (4.2 GiB AICore 预装)，将修改后的 6 个 _a 槽 EROFS 镜像
按 1 MiB 对齐紧凑写入目标稀疏文件/分区，并精确重算 LP Header 与 Tables 的 SHA-256 校验和。

用法:
  python3 lp_super.py <母版.bin> <输出 super.img (可为裸文件或块设备)> <输出偏移字节> \
      system_a=path vendor_a=path product_a=path system_ext_a=path system_dlkm_a=path vendor_dlkm_a=path
"""

import hashlib
import os
import struct
import sys

RESERVED = 4096
GEOM_SIZE = 4096
HDR_MAX = 256


def find_gpt_part(img_path: str, target_name: str):
    with open(img_path, "rb") as f:
        f.seek(512)
        (_, _, _, _, _, _, _, _, _, _, part_lba, num_parts, ent_sz, _) = struct.unpack("<8sIIIIQQQQ16sQIII", f.read(92))
        f.seek(part_lba * 512)
        table = f.read(num_parts * ent_sz)
        for i in range(num_parts):
            ent = table[i * ent_sz : (i + 1) * ent_sz]
            tguid, _, s_lba, e_lba, _ = struct.unpack("<16s16sQQQ", ent[:56])
            if tguid == b"\x00" * 16:
                continue
            name = ent[56:128].decode("utf-16le", errors="replace").split("\x00", 1)[0]
            if name == target_name:
                return s_lba * 512, (e_lba - s_lba + 1) * 512
    raise SystemExit(f"在 {img_path} 中未找到 GPT 分区 {target_name}")


def main():
    if len(sys.argv) < 5:
        raise SystemExit(__doc__)

    src_bin = sys.argv[1]
    dst_path = sys.argv[2]
    dst_base = int(sys.argv[3])
    part_files = {}
    for arg in sys.argv[4:]:
        k, v = arg.split("=", 1)
        part_files[k] = v

    s_off, s_sz = find_gpt_part(src_bin, "super")
    with open(src_bin, "rb") as fin:
        # 1. 读取原厂 Geometry (4K) 与主 Metadata (slot 0)
        fin.seek(s_off + RESERVED)
        geom = bytearray(fin.read(GEOM_SIZE))
        magic, = struct.unpack_from("<I", geom, 0)
        if magic != 0x616C4467:
            raise SystemExit("母版 super LP Geometry 无效")
        max_meta, slots, lbs = struct.unpack_from("<III", geom, 40)

        meta_base = RESERVED + GEOM_SIZE * 2
        fin.seek(s_off + meta_base)
        hdr = bytearray(fin.read(HDR_MAX))
        hsize, = struct.unpack_from("<I", hdr, 8)
        hdr = hdr[:hsize]
        tsize, = struct.unpack_from("<I", hdr, 44)
        descs = [struct.unpack_from("<III", hdr, 80 + 12 * i) for i in range(4)]
        fin.seek(s_off + meta_base + hsize)
        tables = bytearray(fin.read(tsize))

    # 解析 4 张表: 0=partitions, 1=extents, 2=groups, 3=block_devices
    p_off, p_num, p_esz = descs[0]
    e_off, e_num, e_esz = descs[1]
    g_off, g_num, g_esz = descs[2]
    b_off, b_num, b_esz = descs[3]

    first_logical_sector, align_bytes, _, bd_size = struct.unpack_from("<QIIQ", tables, b_off)
    align_sec = max(align_bytes, 1 << 20) // 512

    # 2. 重新紧凑排布逻辑分区（清空 system_b 及任何未传入的分区，释放 4.2 GiB 空间）
    cur_sec = ((first_logical_sector + align_sec - 1) // align_sec) * align_sec
    new_extents = []
    write_plan = []

    for pi in range(p_num):
        prow = p_off + pi * p_esz
        pname = tables[prow : prow + 36].rstrip(b"\0").decode()
        pflags, _, _, grp_idx = struct.unpack_from("<IIII", tables, prow + 36)
        if pname in part_files:
            fpath = part_files[pname]
            fsize = os.path.getsize(fpath)
            nsec = (fsize + 511) // 512
            if (cur_sec + nsec) * 512 > bd_size:
                raise SystemExit(f"super 空间不足: 写入 {pname} 超出 {bd_size} 字节")
            first_ext_idx = len(new_extents)
            new_extents.append(struct.pack("<QIQI", nsec, 0, cur_sec, 0))
            struct.pack_into("<IIII", tables, prow + 36, pflags, first_ext_idx, 1, grp_idx)
            write_plan.append((pname, fpath, cur_sec * 512, fsize))
            cur_sec = ((cur_sec + nsec + align_sec - 1) // align_sec) * align_sec
        else:
            # 置空未使用的分区 (如 system_b 预装区和空 _b 槽)
            struct.pack_into("<IIII", tables, prow + 36, pflags, 0, 0, grp_idx)

    # 重组紧凑 tables（保持 4 张表相对布局，更新 extents 数量与 offsets）
    part_tbl = bytes(tables[p_off : p_off + p_num * p_esz])
    ext_tbl = b"".join(new_extents)
    grp_tbl = bytes(tables[g_off : g_off + g_num * g_esz])
    bd_tbl = bytes(tables[b_off : b_off + b_num * b_esz])

    new_tables = bytearray()
    np_off = 0
    new_tables.extend(part_tbl)
    ne_off = len(new_tables)
    new_tables.extend(ext_tbl)
    ng_off = len(new_tables)
    new_tables.extend(grp_tbl)
    nb_off = len(new_tables)
    new_tables.extend(bd_tbl)

    # 更新 Header 描述符与 SHA-256 校验和
    struct.pack_into("<I", hdr, 44, len(new_tables))
    struct.pack_into("<32s", hdr, 48, hashlib.sha256(new_tables).digest())
    struct.pack_into("<III", hdr, 80, np_off, p_num, p_esz)
    struct.pack_into("<III", hdr, 92, ne_off, len(new_extents), e_esz)
    struct.pack_into("<III", hdr, 104, ng_off, g_num, g_esz)
    struct.pack_into("<III", hdr, 116, nb_off, b_num, b_esz)
    struct.pack_into("<32s", hdr, 12, b"\0" * 32)
    struct.pack_into("<32s", hdr, 12, hashlib.sha256(hdr).digest())

    meta_blob = bytes(hdr) + bytes(new_tables)
    if len(meta_blob) > max_meta:
        raise SystemExit("LP Metadata 超出 max_metadata_size")

    # 3. 写入 Geometry (主 + 备)、Metadata (主 + 备所有 slots) 以及各逻辑分区 EROFS 数据
    with open(dst_path, "r+b") as fout:
        fout.seek(dst_base + RESERVED)
        fout.write(geom)
        fout.seek(dst_base + RESERVED + GEOM_SIZE)
        fout.write(geom)
        for copy in range(2):
            for sl in range(slots):
                fout.seek(dst_base + meta_base + (copy * slots + sl) * max_meta)
                fout.write(meta_blob)
        for pname, fpath, rel_off, fsize in write_plan:
            print(f"  [super] 写入 {pname:<15} @ +{rel_off/1024**2:7.2f} MiB ({fsize/1024**2:7.2f} MiB)")
            fout.seek(dst_base + rel_off)
            with open(fpath, "rb") as pf:
                while True:
                    chunk = pf.read(8 * 1024 * 1024)
                    if not chunk:
                        break
                    fout.write(chunk)
        fout.flush()

    print(f"  [super] 重建完成，共 {len(write_plan)} 个 _a 逻辑分区，紧凑占用 {cur_sec*512/1024**2:.1f} MiB (已清空 system_b 4.2 GiB 预装)")


if __name__ == "__main__":
    main()
