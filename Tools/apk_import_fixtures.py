"""Generate ZIP/APK structure fixtures locally (no external apps/downloads)."""
import pathlib
import struct
import sys
import warnings
import zipfile

root = pathlib.Path(sys.argv[1])
root.mkdir(parents=True, exist_ok=True)

def chunk(kind, header, payload):
    return struct.pack("<HHI", kind, 8 + len(header), 8 + len(header) + len(payload)) + header + payload

def manifest(name="manifest", utf8=True):
    raw = name.encode("utf-8") if utf8 else name.encode("utf-16-le")
    if utf8:
        string = bytes([len(name), len(raw)]) + raw + b"\x00"
    else:
        string = struct.pack("<H", len(name)) + raw + b"\x00\x00"
    string += b"\x00" * (-len(string) % 4)
    # String pool header, one string offset, string payload.
    pool = chunk(1, struct.pack("<IIIII", 1, 0, 0x100 if utf8 else 0, 32, 0), struct.pack("<I", 0) + string)
    node_header = struct.pack("<II", 1, 0xffffffff)
    element_start = chunk(0x0102, node_header, struct.pack("<IIHHHHHH", 0xffffffff, 0, 20, 20, 0, 0, 0, 0))
    element_end = chunk(0x0103, node_header, struct.pack("<II", 0xffffffff, 0))
    return chunk(3, b"", pool + element_start + element_end)

def make(name, xml, compression=zipfile.ZIP_STORED, comments=b""):
    p = root / name
    with zipfile.ZipFile(p, "w", compression=compression) as z:
        z.writestr("assets/README", "Fixture data")
        if xml is not None:
            z.writestr("AndroidManifest.xml", xml)
        z.comment = comments
    return p

good = make("stored.apk", manifest())
make("deflated.bin", manifest(), zipfile.ZIP_DEFLATED, b"comment")
make("utf16.apk", manifest(utf8=False), zipfile.ZIP_DEFLATED)
make("bad-root.apk", manifest("not_manifest"))
make("text-xml.apk", b"<manifest/>")
make("ordinary.zip", None)
(root / "plain.apk").write_bytes(b"Not an Android package")
(root / "truncated.apk").write_bytes(good.read_bytes()[:-5])
(root / "empty.apk").write_bytes(b"")
with zipfile.ZipFile(root / "duplicate.apk", "w") as z:
    z.writestr("AndroidManifest.xml", manifest())
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        z.writestr("AndroidManifest.xml", manifest())
with zipfile.ZipFile(root / "bundle.apks", "w") as z:
    z.writestr("base.apk", good.read_bytes())
# Flip one byte of the manifest's stored payload without updating the ZIP CRC.
data = bytearray(good.read_bytes())
with zipfile.ZipFile(good) as z:
    offset = z.getinfo("AndroidManifest.xml").header_offset
name_len, extra_len = struct.unpack_from("<HH", data, offset + 26)
data[offset + 30 + name_len + extra_len + 8] ^= 1
(root / "bad-crc.apk").write_bytes(data)
# Central-directory manifest record with an out-of-bounds local-header pointer.
data = bytearray(good.read_bytes())
with zipfile.ZipFile(good) as z:
    central = z.start_dir
    while data[central:central+4] == b"PK\x01\x02":
        n, x, c = struct.unpack_from("<HHH", data, central + 28)
        if data[central+46:central+46+n] == b"AndroidManifest.xml":
            struct.pack_into("<I", data, central+42, 0xfffffff0)
            break
        central += 46 + n + x + c
(root / "bad-offset.apk").write_bytes(data)
(root / "folder.apk").mkdir()
with (root / "oversize.apk").open("wb") as oversized:
    oversized.truncate(512 * 1_048_576 + 1)
print("APK fixtures ready:", root)
