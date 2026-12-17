#!/usr/bin/env python3
"""Tiny model-pack ZIPs for the Swift tests: stored and DEFLATE-compressed (like the published packs), plus a ZIP64 variant."""
import hashlib
import random
import json
import struct
import zipfile
from pathlib import Path

OUT = Path(__file__).resolve().parents[1] / "Tests/VoiceCloneCoreTests/Fixtures"
NAMES = ["tokenizer.json", "text_encoder.onnx", "dit_step.onnx", "duration.onnx", "context_kv.onnx",
         "speaker_encoder.onnx", "dacvae_encode.onnx", "dacvae_decode.onnx"]


def payloads():
    return {name: (name.encode() * 40 + bytes(range(256)) * 3) for name in NAMES}


def manifest(files, bad_hash=None):
    entries = []
    for name, data in files.items():
        digest = hashlib.sha256(data).hexdigest()
        if name == bad_hash:
            digest = "0" * 64
        entries.append({"name": name, "size": len(data), "sha256": digest})
    return json.dumps({"format_version": 1, "profile": "mf-mixed8", "flow": "mf", "precision": "mixed8",
                       "deterministic_encoder": True, "files": entries}).encode()


def write_stored(path, items, compression=zipfile.ZIP_STORED):
    with zipfile.ZipFile(path, "w", compression=compression, allowZip64=True) as z:
        for name, data in items:
            z.writestr(name, data)


def write_zip64(path, items):
    """Hand-written ZIP whose central directory uses ZIP64 extra fields (sizes/offsets stored as 0xFFFFFFFF)."""
    body = b""
    central = b""
    for name, data in items:
        raw = name.encode()
        crc = zipfile.crc32(data)
        offset = len(body)
        body += struct.pack("<IHHHHHIIIHH", 0x04034b50, 45, 0, 0, 0, 0, crc, len(data), len(data), len(raw), 0) + raw + data
        extra = struct.pack("<HHQQQ", 1, 24, len(data), len(data), offset)
        central += struct.pack("<IHHHHHHIIIHHHHHII", 0x02014b50, 45, 45, 0, 0, 0, 0, crc, 0xFFFFFFFF, 0xFFFFFFFF,
                               len(raw), len(extra), 0, 0, 0, 0, 0xFFFFFFFF) + raw + extra
    directory_offset = len(body)
    zip64_end = struct.pack("<IQHHIIQQQQ", 0x06064b50, 44, 45, 45, 0, 0, len(items), len(items), len(central), directory_offset)
    locator = struct.pack("<IIQI", 0x07064b50, 0, directory_offset + len(central), 1)
    end = struct.pack("<IHHHHIIH", 0x06054b50, 0, 0, 0xFFFF, 0xFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0)
    Path(path).write_bytes(body + central + zip64_end + locator + end)


if __name__ == "__main__":
    files = payloads()
    good = list(files.items()) + [("manifest.json", manifest(files))]
    write_stored(OUT / "pack_ok.zip", good)
    write_zip64(OUT / "pack_zip64.zip", good)
    write_stored(OUT / "pack_badhash.zip", list(files.items()) + [("manifest.json", manifest(files, bad_hash="dit_step.onnx"))])
    write_stored(OUT / "pack_deflated.zip", good, compression=zipfile.ZIP_DEFLATED)
    write_stored(OUT / "pack_deflated_badhash.zip", list(files.items()) + [("manifest.json", manifest(files, bad_hash="dit_step.onnx"))],
                 compression=zipfile.ZIP_DEFLATED)
    # More than 1 MB compressed and uncompressed, so inflation needs several input and output pieces.
    rng = random.Random(1)
    large = dict(files)
    large["dit_step.onnx"] = bytes(rng.getrandbits(8) for _ in range(1_200_000)) + b"\0" * 2_000_000
    write_stored(OUT / "pack_deflated_large.zip", list(large.items()) + [("manifest.json", manifest(large))],
                 compression=zipfile.ZIP_DEFLATED)
    # The same large pack with part of dit_step.onnx's compressed data overwritten (offsets unchanged).
    corrupt = bytearray((OUT / "pack_deflated_large.zip").read_bytes())
    with zipfile.ZipFile(OUT / "pack_deflated_large.zip") as z:
        entry = z.getinfo("dit_step.onnx")
    start = entry.header_offset + 30 + len(entry.filename.encode()) + entry.compress_size // 3
    corrupt[start:start + 4096] = bytes(4096)
    (OUT / "pack_deflated_corrupt.zip").write_bytes(bytes(corrupt))
    (OUT / "pack_manifest.json").write_bytes(manifest(files))
    print("pack fixtures written")
