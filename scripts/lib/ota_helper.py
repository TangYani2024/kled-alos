#!/usr/bin/env python3
"""Zero-dependency helper for Google Android OTA Checkin, CrAU payload.bin parsing,
and HTTP Range extraction of AOSP prebuilt ota_extractor.

Protocol references:
  - Google Checkin anonymous OTA query: tangalbert919/google-ota-prober & project-churro
  - A/B OTA CrAU payload manifest: AOSP system/update_engine/update_metadata.proto
"""
import gzip
import io
import os
import random
import re
import stat
import struct
import sys
import urllib.request
import zipfile


# --- Minimal protobuf encoder/decoder (zero third-party deps) ---
def _encode_varint(n: int) -> bytes:
    out = bytearray()
    while n >= 128:
        out.append((n & 0x7F) | 0x80)
        n >>= 7
    out.append(n)
    return bytes(out)


def _pb_varint(field: int, val: int) -> bytes:
    return _encode_varint(field << 3) + _encode_varint(val)


def _pb_bytes(field: int, data: bytes) -> bytes:
    return _encode_varint((field << 3) | 2) + _encode_varint(len(data)) + data


def _pb_str(field: int, s: str) -> bytes:
    return _pb_bytes(field, s.encode("utf-8"))


def _read_varint(buf: bytes, idx: int):
    val = shift = 0
    while True:
        b = buf[idx]
        idx += 1
        val |= (b & 0x7F) << shift
        shift += 7
        if b < 128:
            return val, idx


def _iter_pb_fields(buf: bytes):
    idx, n = 0, len(buf)
    while idx < n:
        key, idx = _read_varint(buf, idx)
        field, wire = key >> 3, key & 7
        if wire == 0:
            val, idx = _read_varint(buf, idx)
        elif wire == 2:
            ln, idx = _read_varint(buf, idx)
            val = buf[idx : idx + ln]
            idx += ln
        elif wire == 1:
            val = buf[idx : idx + 8]
            idx += 8
        elif wire == 5:
            val = buf[idx : idx + 4]
            idx += 4
        else:
            raise ValueError(f"Unsupported protobuf wire type: {wire}")
        yield field, val


def _rand_digits(n: int) -> str:
    return "".join(random.choice("0123456789") for _ in range(n))


def _rand_hex(n: int) -> str:
    return "".join(random.choice("0123456789abcdef") for _ in range(n))


def _parse_inc(fp: str):
    parts = fp.split("/")
    if len(parts) < 5:
        return None
    inc = parts[4].split(":")[0]
    return int(inc) if inc.isdigit() else None


def cmd_checkin(fp: str, ts: int = 0):
    m = re.match(r"^[^/]+/[^/]+/([^/:]+):([^/]+)/([^/]+)/[^/:]+:[^/]+/[^/]+$", fp)
    if not m:
        sys.exit(f"Invalid Android build fingerprint: {fp}")
    dev, rel, bid = m.group(1), m.group(2), m.group(3)

    build_pb = _pb_str(1, fp) + _pb_varint(7, ts) + _pb_str(9, dev)
    checkin_pb = (
        _pb_bytes(1, build_pb)
        + _pb_varint(2, 0)
        + _pb_str(8, "WIFI::")
        + _pb_varint(9, 0)
        + _pb_varint(14, 2)
        + _pb_varint(18, 0)
        + _pb_str(19, "WIFI")
    )
    req_pb = (
        _pb_str(1, _rand_digits(15))
        + _pb_varint(2, 0)
        + _pb_str(3, "1-" + _rand_hex(40))
        + _pb_bytes(4, checkin_pb)
        + _pb_str(6, "en-US")
        + _pb_str(9, _rand_hex(12))
        + _pb_str(12, "America/New_York")
        + _pb_varint(14, 3)
        + _pb_str(16, _rand_hex(8))
        + _pb_str(19, "wifi")
        + _pb_varint(20, 0)
        + _pb_varint(22, 0)
        + _pb_varint(29, 1)
        + _pb_varint(30, 0)
    )

    req = urllib.request.Request(
        "https://android.googleapis.com/checkin",
        data=gzip.compress(req_pb),
        headers={
            "Content-Type": "application/x-protobuffer",
            "Content-Encoding": "gzip",
            "Accept-Encoding": "gzip",
            "User-Agent": f"Dalvik/2.1.0 (Linux; U; Android {rel}; {dev} Build/{bid})",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read()
    if raw[:2] == b"\x1f\x8b":
        raw = gzip.decompress(raw)

    settings = {}
    for field, val in _iter_pb_fields(raw):
        if field == 5 and isinstance(val, bytes):  # GservicesSetting {1: name, 2: value}
            kv = dict(_iter_pb_fields(val))
            if 1 in kv and 2 in kv and isinstance(kv[1], bytes) and isinstance(kv[2], bytes):
                settings[kv[1].decode("utf-8", "ignore")] = kv[2].decode("utf-8", "ignore")

    url = settings.get("update_url", "")
    size = settings.get("update_size_value", "0")
    if not url:
        return

    # Fetch the first 16 KiB of the OTA zip to inspect uncompressed META-INF/com/android/metadata
    mreq = urllib.request.Request(url, headers={"Range": "bytes=0-16383"})
    with urllib.request.urlopen(mreq, timeout=30) as r:
        head = r.read()
    md = {}
    for line in re.sub(rb"[^\x20-\x7e\n]", b"\n", head).decode("ascii", "ignore").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            if k in ("post-build", "pre-build", "post-security-patch-level", "post-timestamp"):
                md[k] = v.strip()

    to_fp = md.get("post-build", "")
    if not to_fp:
        return
    src_inc, dst_inc = _parse_inc(fp), _parse_inc(to_fp)
    if src_inc is not None and dst_inc is not None and dst_inc <= src_inc:
        return

    ota_type = "delta" if md.get("pre-build") else "full"
    # Shell-safe KEY=value output
    def q(s: str) -> str:
        return "'" + s.replace("'", "'\\''") + "'"

    print(f"OTA_TYPE={q(ota_type)}")
    print(f"OTA_PKG={q(url)}")
    print(f"OTA_NFO={q(to_fp)}")
    print(f"OTA_PATCH={q(md.get('post-security-patch-level', ''))}")
    print(f"OTA_SIZE={q(str(size))}")
    print(f"OTA_TS={q(md.get('post-timestamp', '0'))}")


def _payload_partitions(zp: str):
    with zipfile.ZipFile(zp, "r") as zf:
        data = zf.open("payload.bin").read(4 * 1024 * 1024)
    if data[:4] != b"CrAU":
        sys.exit("Invalid payload.bin magic (expected CrAU)")
    manifest_len = struct.unpack(">Q", data[12:20])[0]
    manifest = data[24 : 24 + manifest_len]
    for f, v in _iter_pb_fields(manifest):
        if f == 13:  # PartitionUpdate
            d = dict(_iter_pb_fields(v))
            old_info = dict(_iter_pb_fields(d[6])) if 6 in d else {}
            new_info = dict(_iter_pb_fields(d[7]))
            yield d[1].decode("utf-8"), old_info.get(1, 0), new_info[1], new_info[2]


def cmd_payload_offset(zp: str):
    with zipfile.ZipFile(zp, "r") as zf:
        info = zf.getinfo("payload.bin")
        if info.compress_type != zipfile.ZIP_STORED:
            sys.exit("payload.bin is compressed; expected ZIP_STORED")
        with open(zp, "rb") as f:
            f.seek(info.header_offset)
            hdr = f.read(30)
        off = info.header_offset + 30 + struct.unpack_from("<H", hdr, 26)[0] + struct.unpack_from("<H", hdr, 28)[0]
    print(off)


def cmd_payload_parts(zp: str):
    for name, old_sz, new_sz, _ in _payload_partitions(zp):
        print(name, old_sz, new_sz)


def cmd_payload_target(zp: str, part: str):
    for name, _, new_sz, sha in _payload_partitions(zp):
        if name == part:
            print(new_sz, sha.hex())
            return
    sys.exit(f"Partition not found in payload.bin: {part}")


class _RangeHTTPFile(io.RawIOBase):
    def __init__(self, target_url: str):
        req = urllib.request.Request(target_url, headers={"Range": "bytes=0-0"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            self.url = resp.geturl()
            cr = resp.headers.get("Content-Range", "")
            if "/" in cr:
                self.size = int(cr.rsplit("/", 1)[1])
            elif resp.headers.get("Content-Length"):
                self.size = int(resp.headers.get("Content-Length"))
            else:
                raise RuntimeError("Server did not return Content-Range/Content-Length")
            resp.read()
        self.pos = 0
        self.tail_off = None
        self.tail_buf = b""

    def readable(self): return True
    def seekable(self): return True

    def seek(self, offset, whence=io.SEEK_SET):
        if whence == io.SEEK_SET:
            self.pos = offset
        elif whence == io.SEEK_CUR:
            self.pos += offset
        elif whence == io.SEEK_END:
            self.pos = self.size + offset
        return self.pos

    def tell(self): return self.pos

    def read(self, n=-1):
        if n < 0:
            n = self.size - self.pos
        if n <= 0 or self.pos >= self.size:
            return b""
        end = min(self.size, self.pos + n)
        if self.tail_off is not None and self.pos >= self.tail_off and end <= self.size:
            s = self.pos - self.tail_off
            self.pos = end
            return self.tail_buf[s : s + (end - (self.tail_off + s))]
        if self.tail_off is None and self.pos >= max(0, self.size - 524288):
            start_c = max(0, self.size - 524288)
            req = urllib.request.Request(self.url, headers={"Range": f"bytes={start_c}-{self.size - 1}"})
            with urllib.request.urlopen(req, timeout=60) as r:
                if r.status != 206:
                    raise RuntimeError(f"Range rejected: HTTP {r.status}")
                self.tail_buf = r.read()
                self.tail_off = start_c
            s = self.pos - self.tail_off
            self.pos = end
            return self.tail_buf[s : s + (end - (self.tail_off + s))]
        req = urllib.request.Request(self.url, headers={"Range": f"bytes={self.pos}-{end - 1}"})
        with urllib.request.urlopen(req, timeout=120) as r:
            if r.status != 206:
                raise RuntimeError(f"Range rejected: HTTP {r.status}")
            chunk = r.read()
        self.pos += len(chunk)
        return chunk


def cmd_fetch_otatools(url: str, out_dir: str):
    rf = _RangeHTTPFile(url)
    zf = zipfile.ZipFile(rf, "r")
    wanted = [zi for zi in zf.infolist() if zi.filename == "bin/ota_extractor" or zi.filename.startswith("lib64/")]
    comp_mb = sum(zi.compress_size for zi in wanted) / 1048576.0
    print(f"  HTTP Range 精准命中 {len(wanted)} 个文件，仅传输 {comp_mb:.2f} MiB (整包 {rf.size / 1048576.0:.1f} MiB)", flush=True)
    for zi in wanted:
        if zi.is_dir():
            continue
        dst = os.path.join(out_dir, zi.filename)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        is_link = stat.S_ISLNK(zi.external_attr >> 16)
        data = zf.read(zi)
        if is_link:
            if os.path.lexists(dst):
                os.unlink(dst)
            os.symlink(data.decode("utf-8"), dst)
        else:
            with open(dst, "wb") as f:
                f.write(data)
            if zi.filename == "bin/ota_extractor":
                os.chmod(dst, 0o755)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("Usage: ota_helper.py <checkin|payload-offset|payload-parts|payload-target|fetch-otatools> ...")
    sub = sys.argv[1]
    if sub == "checkin":
        cmd_checkin(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 0)
    elif sub == "payload-offset":
        cmd_payload_offset(sys.argv[2])
    elif sub == "payload-parts":
        cmd_payload_parts(sys.argv[2])
    elif sub == "payload-target":
        cmd_payload_target(sys.argv[2], sys.argv[3])
    elif sub == "fetch-otatools":
        cmd_fetch_otatools(sys.argv[2], sys.argv[3])
    else:
        sys.exit(f"Unknown subcommand: {sub}")
