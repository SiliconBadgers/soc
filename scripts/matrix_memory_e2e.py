#!/usr/bin/env python3
"""Build and run the Ibex, Matrix, SRAM and F2 HBM end-to-end regression."""

import argparse
import hashlib
import importlib
import json
import math
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

from controller_tests import controller_dependency, core_sources, git

ROOT = Path(__file__).resolve().parents[1]
TOP = "matrix_memory_e2e_tb"
RESULT = "RESULT matrix_memory_e2e "
MISMATCH = "MATRIX_MEMORY_E2E_MISMATCH"
EXPECTED_COUNTS = {
    "memory_commands": 3,
    "matrix_commands": 1,
    "memory_progress": 6,
    "matrix_progress": 3,
    "tlc_writes": 6,
    "tlc_reads": 4,
    "mu_writes": 4,
    "mu_reads": 2,
    "results": 64,
}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_files(directory, files):
    for name, expected in files.items():
        if digest(directory / name) != expected:
            raise ValueError(f"Prepared input changed: {directory / name}; rerun --prepare-only")


def verify_inputs(generated, firmware, pins):
    registers = json.loads((generated / "manifest.json").read_text())
    image = json.loads((firmware / "manifest.json").read_text())
    if (
        registers["payload_width"] != 512
        or registers["counter_width"] != 32
        or registers["versions"] != pins["tools"]["controller_generators"]
        or registers["source_sha256"] != digest(ROOT / "regs/controller.rdl")
        or registers["generator_sha256"] != digest(ROOT / "scripts/generate_controller_regs.py")
    ):
        raise ValueError("Prepared CSR configuration differs from the checked-in 512/32 inputs")
    if (
        image["compiler"] != f"Zig {pins['tools']['ziglang']}"
        or image["entry_address"] != 128
        or image["generated_manifest_sha256"] != digest(generated / "manifest.json")
        or "firmware/controller/matrix_memory_e2e.c" not in image["sources"]
    ):
        raise ValueError("Prepared firmware differs from the end-to-end fixture configuration")
    verify_files(generated, registers["files"])
    verify_files(ROOT, image["sources"])
    verify_files(firmware, image["outputs"])
    return registers, image


def hbm_model(rtl_root):
    sys.path.insert(0, str(rtl_root / "scripts"))
    try:
        return importlib.import_module("hbm_path")
    finally:
        sys.path.pop(0)


def positive_counts(content):
    lines = [line for line in content.splitlines() if line.startswith(RESULT)]
    if len(lines) != 1 or not lines[0].endswith(" PASS") or MISMATCH in content:
        raise ValueError("Expected one passing end-to-end RESULT line")
    counts = {key: int(value) for key, value in re.findall(r"(\w+)=(\d+)", lines[0])}
    for key, expected in EXPECTED_COUNTS.items():
        if counts.get(key) != expected:
            raise ValueError(f"{key}: expected {expected}, observed {counts.get(key)}")
    return counts


def write_summary(out, report):
    (out / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
    lines = [
        "# Ibex Matrix and HBM end-to-end regression",
        "",
        f"Status: {report['status']}. Coverage: {report['coverage']}.",
        "",
        "| Step | Result | Exit | Log |",
        "| --- | --- | --- | --- |",
    ]
    for check in report["checks"]:
        log = check["log"]
        lines.append(
            f"| {check['name']} | {check['status']} | {check['exit_code']} | [{log}]({log}) |"
        )
    if "error" in report:
        lines.extend(["", report["error"]])
    lines.extend(["", "See `summary.json` for commands, revisions, hashes and observed counts."])
    (out / "summary.md").write_text("\n".join(lines) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--prepare-only", action="store_true", help="Generate CSRs and firmware")
    modes.add_argument(
        "--prepared", action="store_true", help="Use existing CSR and firmware files"
    )
    parser.add_argument("--rtl-root", type=Path, default=ROOT / ".deps/controller_rtl")
    parser.add_argument("--inputs", type=Path, default=ROOT / "build/matrix_memory_e2e-inputs")
    parser.add_argument("--out", type=Path, default=ROOT / "build/matrix_memory_e2e")
    parser.add_argument("--timeout", type=float, default=1200, help="Seconds per VCS invocation")
    args = parser.parse_args()
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be finite and positive")
    out = args.out.resolve()
    generated = args.inputs.resolve() / "generated"
    firmware = args.inputs.resolve() / "firmware"
    rtl_root = args.rtl_root.resolve()
    out.mkdir(parents=True, exist_ok=True)
    start = time.monotonic()
    report = {
        "checks": [],
        "coverage": "Not measured",
        "seed": "deterministic",
        "tests_planned": 0 if args.prepare_only else 2,
        "simulations_started": 0,
    }

    def execute(name, command, directory=ROOT, timeout=None):
        log = out / f"{name}.log"
        command = list(map(str, command))
        began = time.monotonic()
        with log.open("w") as stream:
            try:
                exit_code = subprocess.run(
                    command, cwd=directory, stdout=stream, stderr=subprocess.STDOUT, timeout=timeout
                ).returncode
            except FileNotFoundError as error:
                print(error, file=stream)
                exit_code = 127
            except subprocess.TimeoutExpired:
                print(f"Timed out after {timeout} seconds", file=stream)
                exit_code = 124
        if exit_code < 0:
            exit_code = 128 - exit_code
        entry = {
            "name": name,
            "command": command,
            "cwd": str(directory),
            "exit_code": exit_code,
            "elapsed_seconds": time.monotonic() - began,
            "status": "FAIL" if exit_code else "PASS",
            "log": log.name,
        }
        report["checks"].append(entry)
        print(f"{name}: exit {exit_code}; {log}", flush=True)
        return entry, log.read_text(errors="replace")

    code = 1
    try:
        pins = json.loads((ROOT / "dependencies.json").read_text())
        report["soc_revision"] = git(ROOT, "rev-parse", "HEAD")
        report["soc_dirty"] = bool(git(ROOT, "status", "--porcelain"))
        if not args.prepared:
            steps = [
                (
                    "generate",
                    ROOT / "scripts/generate_controller_regs.py",
                    "--out",
                    generated,
                    "--payload-width",
                    "512",
                    "--counter-width",
                    "32",
                ),
                (
                    "firmware",
                    ROOT / "scripts/build_controller_firmware.py",
                    "--generated",
                    generated,
                    "--out",
                    firmware,
                    "--fixture",
                    "matrix_memory_e2e",
                ),
            ]
            for name, *command in steps:
                entry, _ = execute(name, [sys.executable, *command], timeout=300)
                if entry["exit_code"]:
                    code = entry["exit_code"]
                    return code
        registers, image = verify_inputs(generated, firmware, pins)
        report.update(generated=registers, firmware=image)
        if args.prepare_only:
            code = 0
            return code

        report["rtl_revision"], report["rtl_dirty"] = controller_dependency(rtl_root)
        ibex_sources, includes, defines = core_sources("ibex", pins["repositories"])
        report["ibex_revision"] = pins["repositories"]["ibex"]["revision"]
        hbm = hbm_model(rtl_root)
        assets = hbm.f2_hbm.verify_assets()
        report["hbm_dependencies"] = assets["dependencies"]
        report["hbm_manifest_sha256"] = digest(hbm.f2_hbm.VIVADO / "manifest.json")
        memory_files = sorted((hbm.f2_hbm.HBM / "hdl/rtl").glob("*.mem"))
        if not memory_files:
            raise ValueError("Missing F2 HBM configuration .mem files")
        matrix_list = rtl_root / "rtl/compute/Matrix_Unit/bpu_sa_array.f"
        matrix_sources = [
            rtl_root / line
            for line in map(str.strip, matrix_list.read_text().splitlines())
            if line and not line.startswith("//")
        ]
        sources = [
            *ibex_sources,
            *hbm.source_list("path")[:-1],
            *matrix_sources,
            *[
                generated / name
                for name in (
                    "controller_config_pkg.sv",
                    "controller_access_pkg.sv",
                    "controller_host_pkg.sv",
                    "controller_host.sv",
                    "controller_firmware_pkg.sv",
                    "controller_firmware.sv",
                )
            ],
            *[
                rtl_root / "rtl/control" / f"{name}.sv"
                for name in (
                    "command_queue",
                    "shared_scoreboard",
                    "command_queues",
                )
            ],
            *[
                ROOT / "rtl" / f"{name}.sv"
                for name in (
                    "riscv_wrapper",
                    "controller_regs",
                    "controller_system",
                    "controller_axi_lite",
                    "top_level_controller",
                )
            ],
            ROOT / "tb/matrix_memory_case_pkg.sv",
            ROOT / "tb/matrix_memory_hbm.sv",
            ROOT / "tb/matrix_memory_datapath.sv",
            ROOT / f"tb/{TOP}.sv",
        ]
        report["source_sha256"] = {
            str(path): digest(path)
            for path in [
                *sources,
                *memory_files,
                matrix_list,
                Path(__file__),
                rtl_root / "scripts/vcs.py",
                rtl_root / "scripts/run_with_timeout.py",
                rtl_root / "scripts/hbm_path.py",
                rtl_root / "scripts/f2_hbm.py",
                ROOT / "scripts/controller_tests.py",
                ROOT / "dependencies.json",
            ]
        }
        helper = [sys.executable, rtl_root / "scripts/vcs.py"]
        entry, version = execute("tool_version", [*helper, "check"], timeout=45)
        code = entry["exit_code"] or 1
        if entry["exit_code"]:
            return code
        report["tool_version"] = version.strip()
        if pins["tools"]["vcs"] not in version:
            raise ValueError("VCS version differs from dependencies.json")
        build = out / "compile"
        build.mkdir(exist_ok=True)
        simv = build / "simv"
        vcs = [*helper, "--timeout", args.timeout]
        entry, _ = execute(
            "compile",
            [
                *vcs,
                "compile",
                "-top",
                TOP,
                *hbm.vendor_flags(),
                *[f"+incdir+{path}" for path in includes],
                *[f"+define+{item}" for item in defines],
                *sources,
                "-o",
                simv,
            ],
            build,
        )
        code = entry["exit_code"]
        if code:
            return code

        for name, flags in (("positive", []), ("corrupt_golden", ["+corrupt_expected=1"])):
            directory = out / name
            directory.mkdir(exist_ok=True)
            for path in memory_files:
                shutil.copy2(path, directory / path.name)
            report["simulations_started"] += 1
            entry, content = execute(
                name,
                [
                    *vcs,
                    "run",
                    simv,
                    f"+firmware={firmware / 'firmware.hex'}",
                    f"+firmware_words={image['hex_words']}",
                    *flags,
                ],
                directory,
            )
            exit_code = entry["exit_code"]
            try:
                if flags:
                    entry["expected_failure"] = MISMATCH
                    if not 0 < exit_code < 124 or MISMATCH not in content or RESULT in content:
                        raise ValueError(
                            "Expected a failing exit with the golden mismatch diagnostic"
                        )
                else:
                    if exit_code:
                        raise ValueError(f"Simulator exited {exit_code}")
                    entry["observed_counts"] = positive_counts(content)
                entry["status"] = "PASS"
            except ValueError as error:
                entry.update(status="FAIL", error=str(error))
                code = code or exit_code or 1
        return code
    except (OSError, KeyError, ValueError, ImportError, subprocess.SubprocessError) as error:
        report["error"] = str(error)
        print(error, file=sys.stderr)
        code = code or 1
        return code
    finally:
        report["elapsed_seconds"] = time.monotonic() - start
        report["status"] = "FAIL" if code else "PASS"
        write_summary(out, report)
        print(f"{report['status']}: {out / 'summary.md'}")


if __name__ == "__main__":
    raise SystemExit(main())
