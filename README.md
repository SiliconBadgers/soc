# SiliconBadgers accelerator system

This repository composes the device hardware and pins the component repositories
used to build and test it. It consolidates hardware composition with the cross-repository system
workspace. Compute, control and memory blocks share the RTL repository.
Architecture, Software, Verification and Physical Design own their respective
component sources.

## Start

```sh
git clone --recurse-submodules https://github.com/SiliconBadgers/soc.git
cd soc
./scripts/workspace.sh verify
./scripts/workspace.sh test
```

RTL simulation requires Synopsys VCS `Y-2026.03_Full64` on licensed Linux,
Make, Python 3.11+ and uv 0.12.23+. CPU/host probes also require a C++17 compiler.
Verilator is used only by `make lint`. For an existing clone,
run `./scripts/workspace.sh init`. [SETUP.md](SETUP.md) explains the CPU and
llama.cpp checks; [the workspace guide](docs/WORKSPACE.md) explains contributions
and revision updates. Component checkouts are pinned to commits, not floating
branches. The script rejects changed revisions and dirty component checkouts
before running reproducible tests.

For the hardware memory/register path and actual Qwen tensor co-execution,
start with the [HLS platform guide](docs/HLS.md). `make hls-check` verifies the
generated RTL and matrix integration; `make hls-workload-check` checks selected
Qwen projection outputs through both RISC-V cores.

## Source ownership

| Location | Responsibility |
|---|---|
| `rtl/`, `hls/`, `sim/` | Device composition, HLS RAM/register service, matrix memory interface, host-driven tests and earlier comparison fixtures |
| `components/architecture/` | Shared diagrams, interface specifications and architectural decisions |
| `components/rtl/` | Compute, control and memory blocks, including the shared block command package |
| `components/software/` | Workload evidence, device firmware and llama.cpp probes |
| `components/verification/` | Independent tests, including the RTL routing pilot |
| `components/physical-design/` | Synthesis flows, constraints and target wrappers |
| `components/planning/` | Current team assignments and plan |
| `experiments/` | Revision-specific combined-system evidence |

## What works

`soc_top` boots upstream Ibex or CV32E40P, executes RV32IM firmware and routes
signed INT8 matrix commands to Adam Shebani's unchanged systolic array. Bambu
generates the RAM, register decoding and descriptor capture from C++. The CPU,
host and matrix adapter access that memory through registered bus handshakes.
Success is reported after all output writes complete.

The Qwen co-execution test sends actual weights and activations through this
hardware, then feeds selected projection results back into prefill and decode.
It compares against a software reference using the same test INT8 conversion.
The remaining model operations run on the host. Vector, state and memory-command
endpoints still return `UNIMPLEMENTED`. Neither CPU is selected for the final
device; full hardware inference, physical SRAM mapping and PPA remain open.

The [HLS validation report](experiments/2026-10-13-hls-platform/README.md) records
the test scope and results. Earlier C++ memory fixtures and metadata-only Qwen
checks remain available to reproduce the following historical baselines.

Run `make matrix-check` for the CPU-to-array regression. It checks arithmetic,
strides, rejected commands, completion stalls and reset on both cores across
24 instruction/data memory configurations. See the
[matrix integration report](experiments/2026-10-13-matrix-integration/README.md)
for results and limits. The adapter is a simulation fixture, not a production
DMA or SRAM interface.

The CPU/llama.cpp harness uses a VCS DPI interface. Both cores pass the six-command
probe, all 24 memory-service configurations, the ggml numerical check and the
Qwen3.5-2B logit comparison. Invalid firmware and unknown active DPI outputs
produce failing simulator exits. See the [VCS validation report](experiments/2026-10-13-vcs-migration/README.md)
for measured counts, source fingerprints and reproduction commands. Code,
functional and assertion coverage have not been measured.

The [integration guide](docs/integration/README.md) documents behavior and limits.
The preserved [original experiment](experiments/2026-09-29-control-integration/ORIGIN.md)
identifies the earlier SoC source revision. New runs are recorded separately.
The existing small MAC pipeline remains available through
`./scripts/workspace.sh mac-test`.

## Ibex Matrix and HBM regression

The `codex/matrix-memory-e2e` SoC branch adds a firmware regression that copies
GEMM inputs from the F2 HBM model into banked SRAM, runs an INT8 matrix
multiplication, and stores the results back to HBM. The host checks all 64
results. A second run corrupts one expected value and checks that the simulator
reports the mismatch and exits with an error.

Run the test from the SoC worktree. Use a separate RTL worktree at the local
`codex/matrix-memory-e2e` merge (`ca6140d`), which combines memory/HBM revision
`295a57e` and Matrix PR #40 revision `406abb2`. Run `make deps` in SoC to fetch
the pinned `.deps/ibex` checkout. Firmware preparation also needs
`llvm-objdump` and the locked uv controller and toolchain groups.

```sh
RTL_ROOT=/path/to/rtl-matrix-memory-e2e
make -C "$RTL_ROOT" prepare-f2-hbm F2_HBM_ARGS='--vivado /path/to/Vivado/2024.2'
make matrix-memory-e2e-cae MATRIX_MEMORY_E2E_ARGS="--rtl-root $RTL_ROOT --host YOUR_NETID@best-linux.cae.wisc.edu"
```

The first command stages the pinned AWS F2 resources and the Vivado 2024.2
simulation models in the RTL worktree's `third_party/` directory. The CAE
target builds the firmware and registers locally, runs both cases on one CAE
host with VCS `Y-2026.03_Full64`, and copies the logs and summaries into
`build/matrix_memory_e2e/cae/`. The CAE account needs working SSH authentication
and `rsync`. To run on a licensed Linux host with the version loaded, use
`make matrix-memory-e2e MATRIX_MEMORY_E2E_ARGS="--rtl-root $RTL_ROOT"`.

[Shared architecture](https://github.com/SiliconBadgers/architecture/blob/main/docs/accelerator-diagram.md)
· [Current teams](https://github.com/SiliconBadgers/planning/blob/main/docs/team-start.md)
· [Contributing](CONTRIBUTING.md)
