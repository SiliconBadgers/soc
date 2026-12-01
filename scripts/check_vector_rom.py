#!/usr/bin/env python3
"""Assemble the Vector dispatcher firmware and compare it with the hardware ROM."""

import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main():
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
    rtl = (ROOT / "rtl/vector_dispatch.sv").read_text()
    rom = re.search(r"\bROM\[(\d+)\]\s*=\s*'\{([^}]+)\};", rtl)
    if not rom:
        raise SystemExit("Vector dispatch ROM declaration missing")
    words = re.findall(r"32'h([\da-fA-F]{8})\b", rom[2])
    if (
        len(words) != int(rom[1])
        or b"".join(int(w, 16).to_bytes(4, "little") for w in words) != image
    ):
        raise SystemExit("Vector dispatch ROM differs from firmware/vector/dispatch.S")
    print(f"Vector dispatch ROM matches all {len(words)} RV32I instructions")


if __name__ == "__main__":
    main()
