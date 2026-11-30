#!/usr/bin/env python3
"""Prepare the Ibex firmware locally and run the matrix/HBM system test on CAE."""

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
    parser.add_argument("--host", default=os.environ.get("RTL_CAE_HOST"))
    parser.add_argument("--out", type=Path, default=ROOT / "build/matrix_memory_e2e/cae")
    parser.add_argument("--timeout", type=int, default=900, help="seconds per VCS build or run")
    args = parser.parse_args()
    if not args.host or args.host.startswith("-") or args.timeout <= 0:
        parser.error("set --host or RTL_CAE_HOST to your CAE login and use a positive timeout")
    rtl = args.rtl_root.resolve()
    with tempfile.TemporaryDirectory(prefix="matrix-e2e-") as temp:
        temp = Path(temp)
        snapshot = temp / "src"
        inputs = temp / "inputs"
        subprocess.run(
            [sys.executable, RUNNER, "--prepare-only", "--rtl-root", rtl, "--inputs", inputs],
            check=True,
        )
        snapshot.mkdir()
        stage_checkout(ROOT, snapshot / "soc")
        stage_checkout(rtl, snapshot / "rtl")
        deps = snapshot / "soc/.deps"
        deps.mkdir(exist_ok=True)
        stage_checkout(ROOT / ".deps/ibex", deps / "ibex")
        shutil.move(inputs, snapshot / "inputs")
        ssh = [
            "ssh",
            "-S",
            str(temp / "sock"),
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=30",
            "-o",
            "ServerAliveInterval=30",
            "-o",
            "ServerAliveCountMax=3",
        ]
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
            destination = args.out.resolve() / Path(scratch).name
            destination.mkdir(parents=True)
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
            command = (
                "set -eo pipefail\n"
                "export LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-} LIBRARY_PATH=${LIBRARY_PATH:-}\n"
                "if [ -f /etc/profile.d/modules.sh ]; then . /etc/profile.d/modules.sh; fi\n"
                "module load synopsys/vcs-mx/2026.03\n"
                "export VCS_LAUNCHER=synopsys-run\n"
                f"cd {scratch}/soc\n"
                "python3 -u scripts/matrix_memory_e2e.py --prepared --rtl-root ../rtl "
                f"--inputs ../inputs --out ../results --timeout {args.timeout}"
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
                    "--include=*.json",
                    "--include=*.md",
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
            subprocess.run([*ssh, "-O", "exit", args.host], check=False)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except subprocess.CalledProcessError as error:
        print(error, file=sys.stderr)
        raise SystemExit(error.returncode)
