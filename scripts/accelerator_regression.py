#!/usr/bin/env python3
"""Run the staged accelerator and component VCS suites on the same host."""

import argparse
import json
import os
import socket
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

from matrix_memory_e2e import ROOT, digest, git


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rtl-root", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--timeout", type=int, required=True)
    parser.add_argument("--jobs", type=int, choices=(1, 2, 3), default=1)
    parser.add_argument("system_args", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("--timeout must be positive")

    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    rtl = args.rtl_root.resolve()
    timeout = str(args.timeout)
    vector_runner = "tb/compute/Vector_Unit/run_tests.sh"
    system_args = args.system_args
    if system_args and system_args[0] == "--":
        system_args = system_args[1:]
    suites = [
        (
            "system",
            ROOT,
            [
                sys.executable,
                ROOT / "scripts/matrix_memory_e2e.py",
                "--suite",
                "accelerator",
                "--rtl-root",
                rtl,
                "--out",
                out / "system",
                "--timeout",
                timeout,
                *system_args,
            ],
        ),
        (
            "matrix",
            rtl,
            [
                "bash",
                "tb/compute/Matrix_Unit/run_tests.sh",
                "--timeout",
                timeout,
                "--out",
                out / "matrix",
            ],
        ),
        *[
            (
                name,
                rtl,
                [
                    "env",
                    f"SIMD_ISA_OUT={out / name}",
                    f"SIMD_ISA_TIMEOUT={timeout}",
                    f"SIMD_ISA_LANES={lanes}",
                    f"SIMD_ISA_SEED={seed}",
                    "bash",
                    "tb/compute/Vector_Unit/run_isa_tests.sh",
                ],
            )
            for name, lanes, seed in (("vector_isa", 4, ""), ("vector_isa_seed7", 8, "7"))
        ],
        (
            "vector_directed",
            rtl,
            ["bash", vector_runner, "--timeout", timeout, "--out", out / "vector_directed"],
        ),
        (
            "vector_sram",
            rtl,
            [
                "bash",
                vector_runner,
                "--integration",
                "--timeout",
                timeout,
                "--out",
                out / "vector_sram",
            ],
        ),
        (
            "memory",
            rtl,
            [
                sys.executable,
                "scripts/memory_unit.py",
                "--timeout",
                timeout,
                "--out",
                out / "memory",
            ],
        ),
        (
            "queues",
            rtl,
            [
                sys.executable,
                "scripts/command_queues.py",
                "--compile-timeout",
                timeout,
                "--output",
                out / "queues",
            ],
        ),
        (
            "hbm",
            rtl,
            [sys.executable, "scripts/hbm_path.py", "--timeout", timeout, "--out", out / "hbm"],
        ),
    ]
    report = {
        "host": socket.gethostname(),
        "soc_revision": git(ROOT, "rev-parse", "HEAD"),
        "soc_dirty": bool(git(ROOT, "status", "--porcelain")),
        "rtl_revision": git(rtl, "rev-parse", "HEAD"),
        "rtl_dirty": bool(git(rtl, "status", "--porcelain")),
        "vcs_launcher": os.environ.get("VCS_LAUNCHER"),
        "matrix_uv": os.environ.get("UV", "uv"),
        "driver_sha256": digest(Path(__file__)),
        "jobs": args.jobs,
        "suites_planned": len(suites),
        "coverage": "Not measured",
    }

    def run_suite(name, directory, command):
        command = list(map(str, command))
        log = out / f"{name}.driver.log"
        started = time.monotonic()
        with log.open("w") as stream:
            try:
                code = subprocess.run(
                    command, cwd=directory, stdout=stream, stderr=subprocess.STDOUT, check=False
                ).returncode
            except OSError as error:
                print(error, file=stream)
                code = 127
        print(f"{name} exited {code}. See {log}", flush=True)
        return {
            "name": name,
            "cwd": str(directory),
            "command": command,
            "exit_code": code,
            "elapsed_seconds": time.monotonic() - started,
            "driver_log": log.name,
            "results_directory": name,
        }

    completed = {}
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        running = {pool.submit(run_suite, *suite): index for index, suite in enumerate(suites)}
        for future in as_completed(running):
            completed[running[future]] = future.result()
            report["suites"] = [completed[index] for index in sorted(completed)]
            code = next((suite["exit_code"] for suite in report["suites"] if suite["exit_code"]), 0)
            status = 128 - code if code < 0 else code
            report["exit_code"] = status
            (out / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
    return status


if __name__ == "__main__":
    raise SystemExit(main())
