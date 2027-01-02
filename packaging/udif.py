#!/usr/bin/env python3
"""Turn a raw volume into a compressed disk image (UDIF, UDZO), the format that hdiutil writes."""
import plistlib
import struct
import sys
import zlib

SECTOR, CHUNK = 512, 512 * 512
ZLIB, END = 0x80000005, 0xFFFFFFFF


def checksum(value):
    return struct.pack(">II", 2, 32) + struct.pack(">I", value) + bytes(124)  # type 2: CRC-32


def write(source, target):
    with open(source, "rb") as handle:
        raw = handle.read()
    raw += bytes(-len(raw) % SECTOR)
    sectors, data, runs = len(raw) // SECTOR, b"", []
    for start in range(0, len(raw), CHUNK):
        part = raw[start:start + CHUNK]
        packed = zlib.compress(part, 9)
        runs.append(struct.pack(">IIQQQQ", ZLIB, 0, start // SECTOR, len(part) // SECTOR, len(data), len(packed)))
        data += packed
    runs.append(struct.pack(">IIQQQQ", END, 0, sectors, 0, len(data), 0))
    volume = zlib.crc32(raw)
    table = (b"mish" + struct.pack(">IQQQII", 1, 0, sectors, 0, CHUNK // SECTOR + 8, 0) + bytes(24) +
             checksum(volume) + struct.pack(">I", len(runs)) + b"".join(runs))
    name = "whole disk (unknown partition : 0)"
    xml = plistlib.dumps({"resource-fork": {"blkx": [
        {"Attributes": "0x0050", "CFName": name, "Data": table, "ID": "0", "Name": name}], "plst": []}})
    trailer = (b"koly" + struct.pack(">IIIQQQQQII", 4, 512, 1, 0, 0, len(data), 0, 0, 1, 1) + bytes(range(1, 17)) +
               checksum(zlib.crc32(data)) + struct.pack(">QQ", len(data), len(xml)) + bytes(120) +
               checksum(zlib.crc32(struct.pack(">I", volume))) + struct.pack(">IQ", 1, sectors) + bytes(12))
    assert len(trailer) == 512
    with open(target, "wb") as handle:
        handle.write(data + xml + trailer)


if __name__ == "__main__":
    write(*sys.argv[1:])
