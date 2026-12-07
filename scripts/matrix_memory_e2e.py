#!/usr/bin/env python3
"""Run the Ibex accelerator regression or the earlier Matrix and HBM fixture."""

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
ACCELERATOR_RESULT = "RESULT accelerator_e2e "
ACCELERATOR_MISMATCH = "ACCELERATOR_E2E_MISMATCH"
MNIST_MISMATCH = "MNIST_MLP_MISMATCH"
VECTOR_KERNEL_MISMATCH = "VECTOR_KERNEL_MISMATCH"
MNIST_SAMPLES = 16
MNIST_CLASSES = 10
MNIST_WORDS = 4896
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
CLASSIFIER_COUNTS = {
    "memory_commands": 6,
    "matrix_commands": 1,
    "vector_commands": 2,
    "memory_progress": 12,
    "matrix_progress": 3,
    "vector_progress": 4,
    "tlc_writes": 41,
    "tlc_reads": 8,
    "mu_writes": 8,
    "mu_reads": 33,
    "results": 128,
    "predictions": 8,
    "resets": 0,
}
MNIST_COUNTS = {
    "memory_commands": 31,
    "matrix_commands": 24,
    "vector_commands": 44,
    "memory_progress": 62,
    "matrix_progress": 72,
    "vector_progress": 88,
    "tlc_writes": 392,
    "tlc_reads": 32,
    "mu_writes": 32,
    "mu_reads": 392,
    "results": 512,
    "predictions": MNIST_SAMPLES,
    "resets": 0,
    "matrix_elements": 672,
}
VECTOR_KERNEL_COUNTS = {
    "memory_commands": 6,
    "matrix_commands": 0,
    "vector_commands": 2,
    "memory_progress": 12,
    "matrix_progress": 0,
    "vector_progress": 4,
    "tlc_writes": 40,
    "tlc_reads": 16,
    "mu_writes": 16,
    "mu_reads": 32,
    "results": 256,
    "predictions": 0,
    "resets": 0,
    "matrix_elements": 0,
    "kernel_simd_actions": 136,
}
FAULT_QUEUES = {"matrix_fault": 1, "vector_fault": 2, "memory_fault": 0, "hbm_fault": 0}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_files(directory, files):
    for name, expected in files.items():
        if digest(directory / name) != expected:
            raise ValueError(f"Prepared input changed: {directory / name}; rerun --prepare-only")


def verify_inputs(generated, firmware, pins, fixture):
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
        or f"firmware/controller/{fixture}.c" not in image["sources"]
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


def source_list(rtl_root, filelist):
    return [
        rtl_root / line
        for line in map(str.strip, filelist.read_text().splitlines())
        if line and not line.startswith("//")
    ]


def positive_counts(content, marker, mismatch, expected):
    lines = [line for line in content.splitlines() if line.startswith(marker)]
    if len(lines) != 1 or not lines[0].endswith(" PASS") or mismatch in content:
        raise ValueError("Expected one passing end-to-end RESULT line")
    counts = {key: int(value) for key, value in re.findall(r"(\w+)=(\d+)", lines[0])}
    for key, value in expected.items():
        if counts.get(key) != value:
            raise ValueError(f"{key}: expected {value}, observed {counts.get(key)}")
    return counts


def fault_counts(name, queue):
    read_error = int(name == "hbm_fault")
    return {
        "fault_queue": queue,
        "memory_commands": int(queue == 0),
        "matrix_commands": int(queue == 1),
        "vector_commands": int(queue == 2),
        "memory_progress": 0,
        "matrix_progress": 0,
        "vector_progress": 0,
        "tlc_writes": 8 + read_error,
        "tlc_reads": 8,
        "mu_writes": 0,
        "mu_reads": read_error,
        "results": 128,
    }


def write_summary(out, report):
    (out / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
    lines = [
        f"# {report['title']}",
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
    parser.add_argument("--suite", choices=("matrix", "accelerator"), default="matrix")
    parser.add_argument("--rtl-root", type=Path, default=ROOT / ".deps/controller_rtl")
    parser.add_argument("--rtl-revision", help="Require a clean RTL checkout at this commit")
    parser.add_argument("--mnist-fixture", type=Path, help="Add the MNIST MLP regression cases")
    parser.add_argument("--inputs", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--timeout", type=float, default=1200, help="Seconds per VCS invocation")
    args = parser.parse_args()
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be finite and positive")
    full = args.suite == "accelerator"
    if args.mnist_fixture and not full:
        parser.error("--mnist-fixture requires --suite accelerator")
    fixture = "accelerator_e2e" if full else "matrix_memory_e2e"
    top = f"{fixture}_tb" if full else TOP
    marker = ACCELERATOR_RESULT if full else RESULT
    mismatch = ACCELERATOR_MISMATCH if full else MISMATCH
    if full:
        cases = [
            (
                "vector_kernel",
                ["+scenario=vector_kernel"],
                marker + "case=vector_kernel ",
                VECTOR_KERNEL_COUNTS,
            ),
            (
                "vector_kernel_corrupt_golden",
                ["+scenario=vector_kernel", "+corrupt_expected=1"],
                f"{VECTOR_KERNEL_MISMATCH} run=2",
                None,
            ),
            (
                "vector_kernel_fault",
                ["+scenario=vector_kernel_fault"],
                marker + "case=vector_kernel_fault ",
                fault_counts("vector_kernel_fault", 2),
            ),
            (
                "classifier",
                ["+scenario=classifier"],
                marker + "case=classifier ",
                CLASSIFIER_COUNTS,
            ),
            (
                "axi_classifier",
                ["+scenario=axi_classifier"],
                marker + "case=axi_classifier ",
                CLASSIFIER_COUNTS,
            ),
            (
                "reset_restart",
                ["+scenario=reset_restart"],
                marker + "case=reset_restart ",
                {**CLASSIFIER_COUNTS, "mu_reads": 66, "resets": 1},
            ),
            (
                "odd_int4",
                ["+scenario=odd_int4"],
                marker + "case=odd_int4 ",
                {**CLASSIFIER_COUNTS, "predictions": 0, "matrix_elements": 15},
            ),
            *[
                (name, [f"+scenario={name}"], marker + f"case={name} ", fault_counts(name, queue))
                for name, queue in FAULT_QUEUES.items()
            ],
            ("corrupt_golden", ["+scenario=classifier", "+corrupt_expected=1"], mismatch, None),
        ]
    else:
        cases = [
            ("positive", [], marker, EXPECTED_COUNTS),
            ("corrupt_golden", ["+corrupt_expected=1"], mismatch, None),
        ]
    if args.mnist_fixture:
        mnist_flags = ["+scenario=mnist_mlp", f"+mnist_fixture={args.mnist_fixture.resolve()}"]
        cases.extend(
            (
                ("mnist_classifier", mnist_flags, marker + "case=mnist_mlp ", MNIST_COUNTS),
                (
                    "mnist_corrupt_golden",
                    [*mnist_flags, "+corrupt_expected=1"],
                    f"{MNIST_MISMATCH} tensor=logits",
                    None,
                ),
            )
        )
    out = (args.out or ROOT / f"build/{fixture}").resolve()
    inputs = (args.inputs or ROOT / f"build/{fixture}-inputs").resolve()
    generated = inputs / "generated"
    firmware = inputs / "firmware"
    rtl_root = args.rtl_root.resolve()
    out.mkdir(parents=True, exist_ok=True)
    start = time.monotonic()
    report = {
        "checks": [],
        "title": (
            "Ibex accelerator end-to-end regression"
            if full
            else "Ibex Matrix and HBM end-to-end regression"
        ),
        "coverage": "Not measured",
        "seed": "deterministic",
        "tests_planned": 0 if args.prepare_only else len(cases),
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
        if args.mnist_fixture:
            fixture_data = args.mnist_fixture.read_bytes()
            words = fixture_data.split()
            if len(words) != MNIST_WORDS or any(
                not re.fullmatch(rb"[0-9a-fA-F]{8}", word) for word in words
            ):
                raise ValueError(
                    f"MNIST MLP fixture must contain {MNIST_WORDS} eight-digit hex words"
                )
            classes = [int(word, 16) for word in words[-2 * MNIST_SAMPLES :]]
            if any(value >= MNIST_CLASSES for value in classes):
                raise ValueError("MNIST labels and reference classes must be digits 0 through 9")
            labels, predictions = classes[:MNIST_SAMPLES], classes[MNIST_SAMPLES:]
            mnist_correct = sum(
                label == predicted for label, predicted in zip(labels, predictions, strict=True)
            )
            report["mnist_fixture_sha256"] = hashlib.sha256(fixture_data).hexdigest()
            report["mnist_expected_correct"] = mnist_correct
            report["mnist_samples"] = MNIST_SAMPLES
        if args.rtl_revision or not args.prepare_only:
            report["rtl_revision"], report["rtl_dirty"] = controller_dependency(
                rtl_root, args.rtl_revision
            )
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
                    fixture,
                ),
            ]
            for name, *command in steps:
                entry, _ = execute(name, [sys.executable, *command], timeout=300)
                if entry["exit_code"]:
                    code = entry["exit_code"]
                    return code
        registers, image = verify_inputs(generated, firmware, pins, fixture)
        report.update(generated=registers, firmware=image)
        if args.prepare_only:
            code = 0
            return code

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
        vector_dir = rtl_root / "rtl/compute/Vector_Unit"
        filelists = [matrix_list]
        compute_sources = source_list(rtl_root, matrix_list)
        datapath_sources = [ROOT / "tb/matrix_memory_datapath.sv"]
        supporting_sources = []
        if full:
            vector_list = vector_dir / "vec_simd.f"
            filelists.append(vector_list)
            compute_sources += [
                *source_list(rtl_root, vector_list),
                vector_dir / "vector_unit.sv",
                vector_dir / "vector_kernel_engine.sv",
            ]
            datapath_sources = [
                ROOT / "rtl/vector_dispatch.sv",
                ROOT / "rtl/accelerator_datapath.sv",
                ROOT / "rtl/accelerator_system.sv",
            ]
            includes.append(ROOT / "tb")
            supporting_sources = [
                ROOT / "tb/accelerator_axi_host.svh",
                ROOT / "tb/mnist_fixture.svh",
                ROOT / "tb/odd_int4_fixture.svh",
                ROOT / "tb/vector_kernel_fixture.svh",
                ROOT / "firmware/vector/dispatch.S",
            ]
        sources = [
            *ibex_sources,
            *hbm.source_list("path")[:-1],
            *compute_sources,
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
            *datapath_sources,
            ROOT / f"tb/{top}.sv",
        ]
        report["source_sha256"] = {
            str(path): digest(path)
            for path in [
                *sources,
                *memory_files,
                *filelists,
                *supporting_sources,
                Path(__file__),
                rtl_root / "scripts/vcs.py",
                rtl_root / "scripts/run_with_timeout.py",
                rtl_root / "scripts/hbm_path.py",
                rtl_root / "scripts/f2_hbm.py",
                ROOT / "scripts/controller_tests.py",
                ROOT / "scripts/matrix_memory_e2e_cae.py",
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
                top,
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

        for name, flags, case_marker, expected in cases:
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
                if expected is None:
                    entry["expected_failure"] = case_marker
                    if not 0 < exit_code < 124 or case_marker not in content or marker in content:
                        raise ValueError(
                            "Expected a failing exit with the golden mismatch diagnostic"
                        )
                else:
                    if exit_code:
                        raise ValueError(f"Simulator exited {exit_code}")
                    case_mismatch = {
                        "mnist_classifier": MNIST_MISMATCH,
                        "vector_kernel": VECTOR_KERNEL_MISMATCH,
                    }.get(name, mismatch)
                    entry["observed_counts"] = positive_counts(
                        content, case_marker, case_mismatch, expected
                    )
                    if name == "axi_classifier":
                        matches = re.findall(
                            r"^AXI_HOST writes=(\d+) reads=(\d+) aw_first=(\d+) "
                            r"w_first=(\d+) errors=(\d+)$",
                            content,
                            re.M,
                        )
                        if len(matches) != 1:
                            raise ValueError("Expected one AXI_HOST line")
                        counts = dict(
                            zip(
                                ("writes", "reads", "aw_first", "w_first", "errors"),
                                map(int, matches[0]),
                                strict=True,
                            )
                        )
                        writes = image["hex_words"] + 5
                        expected_axi = {
                            "writes": writes,
                            "reads": 11,
                            "aw_first": (writes + 1) // 2,
                            "w_first": writes // 2,
                            "errors": 2,
                        }
                        if counts != expected_axi:
                            raise ValueError(
                                f"AXI host counts: expected {expected_axi}, got {counts}"
                            )
                        entry["axi_host"] = counts
                    if name == "mnist_classifier":
                        matches = re.findall(
                            rf"^MNIST_RESULT correct=(\d+) samples={MNIST_SAMPLES}$", content, re.M
                        )
                        if len(matches) != 1 or int(matches[0]) != mnist_correct:
                            raise ValueError(
                                f"Expected one MNIST_RESULT line with "
                                f"{mnist_correct}/{MNIST_SAMPLES} correct"
                            )
                        entry["mnist_correct"] = int(matches[0])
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
