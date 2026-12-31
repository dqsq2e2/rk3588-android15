#!/usr/bin/env python3
"""Minimal zero-dependency Android boot image v2 packer (compatible with AOSP mkbootimg)."""

import argparse
import hashlib
import struct
from pathlib import Path

BOOT_MAGIC = b"ANDROID!"
BOOT_ARGS_SIZE = 512
BOOT_EXTRA_ARGS_SIZE = 1024
BOOT_NAME_SIZE = 16
BOOT_IMAGE_HEADER_V2_SIZE = 1660


def pad_to(data: bytes, page_size: int) -> bytes:
    rem = len(data) % page_size
    return data if rem == 0 else data + b"\x00" * (page_size - rem)


def encode_os_version(version_str: str, patch_str: str) -> int:
    os_ver = 0
    if version_str:
        parts = [int(x) for x in version_str.split(".")]
        while len(parts) < 3:
            parts.append(0)
        a, b, c = parts[0], parts[1], parts[2]
        assert 0 <= a < 128 and 0 <= b < 128 and 0 <= c < 128
        os_ver = (a << 14) | (b << 7) | c
    os_lvl = 0
    if patch_str:
        parts = patch_str.split("-")
        year = int(parts[0]) - 2000
        month = int(parts[1])
        assert 0 <= year < 128 and 1 <= month <= 12
        os_lvl = (year << 4) | month
    return (os_ver << 11) | os_lvl


def main() -> None:
    p = argparse.ArgumentParser(description="Pack Android boot.img (header_version=2)")
    p.add_argument("--kernel", required=True)
    p.add_argument("--ramdisk", required=True)
    p.add_argument("--second", default="")
    p.add_argument("--dtb", default="")
    p.add_argument("--cmdline", default="")
    p.add_argument("--board", default="")
    p.add_argument("--base", type=lambda x: int(x, 0), default=0x10000000)
    p.add_argument("--kernel_offset", type=lambda x: int(x, 0), default=0x00008000)
    p.add_argument("--ramdisk_offset", type=lambda x: int(x, 0), default=0x01000000)
    p.add_argument("--second_offset", type=lambda x: int(x, 0), default=0x00F00000)
    p.add_argument("--tags_offset", type=lambda x: int(x, 0), default=0x00000100)
    p.add_argument("--dtb_offset", type=lambda x: int(x, 0), default=0x01F00000)
    p.add_argument("--pagesize", type=int, default=2048)
    p.add_argument("--header_version", type=int, default=2)
    p.add_argument("--os_version", default="")
    p.add_argument("--os_patch_level", default="")
    p.add_argument("--output", "-o", required=True)
    args = p.parse_args()

    if args.header_version != 2:
        raise SystemExit(f"Unsupported header_version={args.header_version}; expected 2")

    kernel = Path(args.kernel).read_bytes()
    ramdisk = Path(args.ramdisk).read_bytes()
    second = Path(args.second).read_bytes() if args.second else b""
    dtb = Path(args.dtb).read_bytes() if args.dtb else b""

    cmd_bytes = args.cmdline.encode("ascii")
    if len(cmd_bytes) >= BOOT_ARGS_SIZE + BOOT_EXTRA_ARGS_SIZE:
        raise SystemExit("cmdline too long")
    cmd_main = cmd_bytes[: BOOT_ARGS_SIZE - 1].ljust(BOOT_ARGS_SIZE, b"\x00")
    cmd_extra = cmd_bytes[BOOT_ARGS_SIZE - 1 :].ljust(BOOT_EXTRA_ARGS_SIZE, b"\x00")
    board_bytes = args.board.encode("ascii")[: BOOT_NAME_SIZE - 1].ljust(BOOT_NAME_SIZE, b"\x00")

    # AOSP SHA-1 boot id over (image, size) pairs for kernel, ramdisk, second, recovery_dtbo(0), dtb
    h = hashlib.sha1()
    for blob in (kernel, ramdisk, second):
        h.update(blob)
        h.update(struct.pack("<I", len(blob)))
    # recovery_dtbo (empty)
    h.update(struct.pack("<I", 0))
    # dtb
    h.update(dtb)
    h.update(struct.pack("<I", len(dtb)))
    boot_id = h.digest().ljust(32, b"\x00")

    os_version = encode_os_version(args.os_version, args.os_patch_level)

    hdr = struct.pack(
        "<8s10I16s512s32s1024sIQIIQ",
        BOOT_MAGIC,
        len(kernel),
        args.base + args.kernel_offset,
        len(ramdisk),
        args.base + args.ramdisk_offset,
        len(second),
        args.base + args.second_offset,
        args.base + args.tags_offset,
        args.pagesize,
        2,
        os_version,
        board_bytes,
        cmd_main,
        boot_id,
        cmd_extra,
        0,  # recovery_dtbo_size
        0,  # recovery_dtbo_offset
        BOOT_IMAGE_HEADER_V2_SIZE,
        len(dtb),
        args.base + args.dtb_offset,
    )
    assert len(hdr) == BOOT_IMAGE_HEADER_V2_SIZE

    with open(args.output, "wb") as out:
        out.write(pad_to(hdr, args.pagesize))
        out.write(pad_to(kernel, args.pagesize))
        out.write(pad_to(ramdisk, args.pagesize))
        if second:
            out.write(pad_to(second, args.pagesize))
        if dtb:
            out.write(pad_to(dtb, args.pagesize))


if __name__ == "__main__":
    main()
