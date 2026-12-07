#!/usr/bin/env python3
"""Prepare Ibex firmware locally and run the selected end-to-end suite on CAE."""

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts/matrix_memory_e2e.py"


def stage_checkout(source, destination):
    """Keep the tested revision and overlay working-tree edits for local development."""
    subprocess.run(
        ["git", "clone", "--quiet", "--no-local", "--depth=1", source, destination], check=True
    )
    changes = subprocess.check_output(
        ["git", "-C", source, "ls-files", "--modified", "--others", "--exclude-standard", "-z"]
    )
    for name in set(filter(None, changes.split(b"\0"))):
        path = Path(os.fsdecode(name))
        local = source / path
        staged = destination / path
        if local.is_symlink() or local.is_file():
            staged.parent.mkdir(parents=True, exist_ok=True)
            staged.unlink(missing_ok=True)
            shutil.copy2(local, staged, follow_symlinks=False)
        elif not local.exists():
            staged.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rtl-root", required=True, type=Path)
    parser.add_argument("--rtl-revision", help="Require a clean RTL checkout at this commit")
    parser.add_argument("--host", default=os.environ.get("RTL_CAE_HOST"))
    parser.add_argument("--control-socket", type=Path, help="Reuse an existing SSH master")
    parser.add_argument("--suite", choices=("matrix", "accelerator"), default="matrix")
    parser.add_argument("--components", action="store_true", help="Also run the RTL unit suites")
    parser.add_argument("--cae-uv", type=Path, help="Stage this Linux x86-64 uv binary for Matrix")
    parser.add_argument("--jobs", type=int, choices=(1, 2, 3), default=1, help="Concurrent suites")
    parser.add_argument("--mnist-fixture", type=Path, help="Add the MNIST MLP regression cases")
    parser.add_argument("--qwen-fixture", type=Path, help="Add the Qwen gated MLP cases")
    parser.add_argument("--qwen-rmsnorm-fixture", type=Path, help="Add the Qwen RMSNorm cases")
    parser.add_argument("--qwen-only", action="store_true", help="Run only selected Qwen cases")
    parser.add_argument("--gzip-logs", action="store_true", help="Compress simulation check logs")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--timeout", type=int, default=900, help="seconds per VCS build or run")
    args = parser.parse_args()
    if not args.host or args.host.startswith("-") or args.timeout <= 0:
        parser.error("set --host or RTL_CAE_HOST to your CAE login and use a positive timeout")
    fixtures = {
        flag: path
        for flag, path in (
            ("--mnist-fixture", args.mnist_fixture),
            ("--qwen-fixture", args.qwen_fixture),
            ("--qwen-rmsnorm-fixture", args.qwen_rmsnorm_fixture),
        )
        if path is not None
    }
    for flag, path in fixtures.items():
        if args.suite != "accelerator" or not path.is_file():
            parser.error(f"{flag} requires an existing file and --suite accelerator")
    if args.qwen_only and (
        args.components
        or args.mnist_fixture
        or not (args.qwen_fixture or args.qwen_rmsnorm_fixture)
    ):
        parser.error("--qwen-only requires a Qwen fixture without --components or --mnist-fixture")
    if args.components and args.suite != "accelerator":
        parser.error("--components requires --suite accelerator")
    if args.jobs != 1 and not args.components:
        parser.error("--jobs requires --components")
    if args.cae_uv and (
        not args.components or not args.cae_uv.is_file() or not os.access(args.cae_uv, os.X_OK)
    ):
        parser.error("--cae-uv requires an executable uv binary and --components")
    rtl = args.rtl_root.resolve()
    suite_name = "accelerator_e2e" if args.suite == "accelerator" else "matrix_memory_e2e"
    if args.components:
        suite_name = "accelerator_regression"
    output = args.out or ROOT / f"build/{suite_name}/cae"
    suite_args = ["--suite", args.suite]
    if args.rtl_revision:
        suite_args += ["--rtl-revision", args.rtl_revision]
    if args.qwen_only:
        suite_args.append("--qwen-only")
    if args.gzip_logs:
        suite_args.append("--gzip-logs")
    with tempfile.TemporaryDirectory(prefix="matrix-e2e-") as temp:
        temp = Path(temp)
        snapshot = temp / "src"
        inputs = temp / "inputs"
        ssh = [
            "ssh",
            "-S",
            str(args.control_socket.resolve() if args.control_socket else temp / "sock"),
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=30",
            "-o",
            "ServerAliveInterval=30",
            "-o",
            "ServerAliveCountMax=3",
        ]
        if args.control_socket:
            subprocess.run([*ssh, "-O", "check", args.host], check=True)
        else:
            subprocess.run([*ssh, "-M", "-fN", args.host], check=True)
        ssh += ["-o", "ControlMaster=no", "-o", "ProxyCommand=false"]
        remote = [*ssh, args.host]
        rsync = ["rsync", "-az", "-e", shlex.join(ssh)]
        try:
            scratch = subprocess.check_output(
                [*remote, "mktemp -d /tmp/sb-matrix-e2e.XXXXXXXX"], text=True
            ).strip()
            if not re.fullmatch(r"/tmp/sb-matrix-e2e\.[A-Za-z0-9]+", scratch):
                raise ValueError(f"Unexpected CAE scratch path {scratch!r}")
            destination = output.resolve() / Path(scratch).name
            destination.mkdir(parents=True)
            inputs.mkdir()
            prepare_fixtures = []
            staged_fixtures = []
            for flag, path in fixtures.items():
                filename = flag.removeprefix("--") + ".hex"
                local_fixture = inputs / filename
                shutil.copy2(path, local_fixture)
                prepare_fixtures.extend([flag, local_fixture])
                staged_fixtures.extend([flag, f"../inputs/{filename}"])
            subprocess.run(
                [
                    sys.executable,
                    RUNNER,
                    "--prepare-only",
                    "--rtl-root",
                    rtl,
                    "--inputs",
                    inputs,
                    "--out",
                    destination / "preparation",
                    *suite_args,
                    *prepare_fixtures,
                ],
                check=True,
            )
            snapshot.mkdir()
            stage_checkout(ROOT, snapshot / "soc")
            stage_checkout(rtl, snapshot / "rtl")
            deps = snapshot / "soc/.deps"
            deps.mkdir(exist_ok=True)
            stage_checkout(ROOT / ".deps/ibex", deps / "ibex")
            suite_args.extend(staged_fixtures)
            shutil.move(inputs, snapshot / "inputs")
            if args.cae_uv:
                shutil.copy2(args.cae_uv, snapshot / "uv")
            address = f"{args.host}:{scratch}"
            print(f"Staging sources in {address}", flush=True)
            subprocess.run([*rsync, f"{snapshot}/", f"{address}/"], check=True)
            manifest = Path("third_party/vivado-2024.2/manifest.json")
            files = list(json.loads((rtl / manifest).read_text())["files"])
            files += [str(manifest), "third_party/aws-fpga/hdk/common/lib/interfaces.sv"]
            subprocess.run(
                [*rsync, "--from0", "--files-from=-", f"{rtl}/", f"{address}/rtl/"],
                input=b"\0".join(os.fsencode(file) for file in files) + b"\0",
                check=True,
            )
            driver = (
                "scripts/accelerator_regression.py"
                if args.components
                else "scripts/matrix_memory_e2e.py"
            )
            system = [
                "--prepared",
                "--inputs",
                "../inputs",
                *(suite_args[2:] if args.components else suite_args),
            ]
            arguments = ["--rtl-root", "../rtl", "--out", "../results", "--timeout", args.timeout]
            if args.components:
                arguments.extend(["--jobs", args.jobs])
            command = (
                "set -eo pipefail\n"
                "export LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-} LIBRARY_PATH=${LIBRARY_PATH:-}\n"
                "if [ -f /etc/profile.d/modules.sh ]; then . /etc/profile.d/modules.sh; fi\n"
                "module load synopsys/vcs-mx/2026.03\n"
                "export VCS_LAUNCHER=synopsys-run\n"
                "hostname\n"
                f"cd {scratch}/soc\n"
                + (f"export UV={scratch}/uv\n" if args.cae_uv else "")
                + shlex.join(
                    [
                        "python3",
                        "-u",
                        driver,
                        *map(str, arguments),
                        *(["--"] if args.components else []),
                        *system,
                    ]
                )
            )
            with (destination / "driver.log").open("w") as log:
                status = subprocess.run(
                    [*remote, "bash -lc " + shlex.quote(command)],
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    check=False,
                ).returncode
            retrieval = subprocess.run(
                [
                    *rsync,
                    "--prune-empty-dirs",
                    "--exclude=csrc/",
                    "--exclude=*.daidir/",
                    "--include=*/",
                    "--include=*.log",
                    "--include=*.log.gz",
                    "--include=*.json",
                    "--include=*.md",
                    "--include=*.elapsed",
                    "--include=vectors.txt",
                    "--exclude=*",
                    f"{address}/results/",
                    f"{destination}/",
                ],
                check=False,
            ).returncode
            (destination / "remote.json").write_text(
                json.dumps(
                    {
                        "host": args.host,
                        "scratch": scratch,
                        "exit_code": status,
                        "retrieval_exit_code": retrieval,
                    },
                    indent=2,
                )
                + "\n"
            )
            print(f"CAE results: {destination}", flush=True)
            return status or retrieval
        finally:
            if not args.control_socket:
                subprocess.run([*ssh, "-O", "exit", args.host], check=False)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except subprocess.CalledProcessError as error:
        print(error, file=sys.stderr)
        raise SystemExit(error.returncode)
