#!/usr/bin/env python3
"""Assemble the Vector dispatcher firmware and compare it with the hardware ROM."""

import argparse
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--update", action="store_true", help="replace the hardware ROM contents")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        elf = Path(directory) / "dispatch.elf"
        binary = elf.with_suffix(".bin")
        subprocess.run(
            [
                "clang",
                "-target",
                "riscv32",
                "-march=rv32i",
                "-mabi=ilp32",
                "-nostdlib",
                "-fuse-ld=lld",
                "-Wl,--image-base=0,-Ttext=0x80",
                ROOT / "firmware/vector/dispatch.S",
                "-o",
                elf,
            ],
            check=True,
        )
        subprocess.run(["llvm-objcopy", "-O", "binary", elf, binary], check=True)
        image = binary.read_bytes()
    rtl_path = ROOT / "rtl/vector_dispatch.sv"
    rtl = rtl_path.read_text()
    rom = re.search(r"\bROM\[(\d+)\]\s*=\s*'\{([^}]+)\};", rtl)
    if not rom:
        raise SystemExit("Vector dispatch ROM declaration missing")
    if args.update:
        words = [
            int.from_bytes(image[offset : offset + 4], "little")
            for offset in range(0, len(image), 4)
        ]
        entries = ",\n".join(f"    32'h{word:08x}" for word in words)
        updated_rom = f"ROM[{len(words)}] = '{{\n{entries}\n  }};"
        rtl_path.write_text(rtl[: rom.start()] + updated_rom + rtl[rom.end() :])
        print(f"Updated the Vector dispatch ROM with {len(words)} RV32I instructions")
        return
    words = re.findall(r"32'h([\da-fA-F]{8})\b", rom[2])
    if (
        len(words) != int(rom[1])
        or b"".join(int(w, 16).to_bytes(4, "little") for w in words) != image
    ):
        raise SystemExit("Vector dispatch ROM differs from firmware/vector/dispatch.S")
    print(f"Vector dispatch ROM matches all {len(words)} RV32I instructions")


if __name__ == "__main__":
    main()
