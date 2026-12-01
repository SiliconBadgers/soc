# Simulate the accelerator

The accelerator bench boots controller firmware on Ibex, submits work through
all three command queues, and checks the results through the TLC port of the F2
HBM model. The controller and the local Vector processor are separate RISC-V
cores. The host loads the controller image through its register interface. The
Vector processor boots a small dispatch ROM and issues row operations against
the shared banked SRAM.

## Run on CAE

Use the SoC and RTL `codex/full-accelerator` checkouts together. The SoC checkout
provides the controller, firmware, and system bench. The RTL checkout provides
the engines, shared SRAM, HBM controller, and vendor model setup. From the SoC
checkout, with the [firmware toolchain](../../SETUP.md) installed:

```sh
RTL_ROOT=../SiliconBadgers-rtl-full
make deps
make -C "$RTL_ROOT" prepare-f2-hbm F2_HBM_ARGS='--vivado /path/to/Vivado/2024.2'
make accelerator-e2e-cae ACCELERATOR_E2E_ARGS="--rtl-root $RTL_ROOT --host YOUR_NETID@best-linux.cae.wisc.edu"
```

The CAE driver stages sources, builds, runs, and retrieves logs through one SSH
ControlMaster. Each run gets a directory under `build/accelerator_e2e/cae/`.
Read `summary.json` for source hashes, tool versions, commands, observed counts,
and simulator exit codes. The corrupt-oracle case must produce its designated
mismatch and a failing simulator exit. For local licensed Linux, load the pinned
VCS version and use `make accelerator-e2e` with the same RTL root.

Use `make accelerator-regression-cae` to run the system suite and its companion
Matrix, Vector, queue, Memory, and HBM regressions in one invocation. This target
accepts the same `ACCELERATOR_E2E_ARGS`. If the CAE host needs uv, pass
`--cae-uv /path/to/linux-x86_64/uv` to stage the local executable. Add
`--rtl-revision COMMIT` to require a clean checkout of that revision. The
aggregate writes per-suite exits, summaries, and logs under
`build/accelerator_regression/cae/`.

## What the bench checks

| Path | Observable result |
| --- | --- |
| Host → AXI4-Lite → controller | The classifier runs with firmware loading, START, status reads, and IRQ acknowledgement through the AXI bridge. The host sends address and data in both orders, stalls write and read responses, and checks errors for a partial CSR write and an unaligned read. |
| AXI4-Lite host → controller | The classifier also runs through the controller AXI4-Lite bridge. The bench separates write address and data in both orders, stalls read and write responses, and checks rejected accesses. |
| Controller → Memory → SRAM | Firmware issues byte transfers. The bench checks command payloads, HBM transaction counts, and dependency order. |
| SRAM → Vector → Matrix | The local Vector processor dispatches a row copy implemented with SIMD addition. Matrix waits for the copied inputs and multiplies signed INT8 matrices. |
| Matrix → Vector → HBM | SIMD adds a signed bias to each output logit. Memory stores the row after Vector signals write visibility. The host checks each logit, class, and padding word through HBM. |
| Packed INT4 and tails | A 5×3×7 multiply feeds a software-selected SIMD subtraction. Readback checks all 15 active results, 49 inactive tile positions, and 64 padding words. |
| Reset during a job | The bench resets the system after it accepts the second Vector command, verifies that counters and IRQ clear, and restarts the job from firmware retained in local RAM. |
| Completion and fault | The host checks progress counters, engine drain, IRQ and acknowledgement. Independent cases exercise malformed commands on each queue and a memory-side HBM response error. |

The [Vector firmware](../../firmware/vector/dispatch.S) reads the operation ID
from a blocking mailbox at `0x1000`. For operation 1 it issues an `ADD.I32`
instruction. For operation 2 it reads the instruction at `0x1004`. A store to
`0x1008` launches the instruction with the queued SRAM operands. Unsupported
IDs take the fault path at `0x100c`. Run `python3 scripts/check_vector_rom.py`
with Clang, LLD, and LLVM objcopy to verify the assembled RV32I program against
the ROM.

The system workload exercises a subset of the SIMD catalogue and Matrix modes.
The companion RTL repository has separate benches for the SIMD ISA, transpose,
Matrix numerical profiles, command queues, memory hazards, and HBM
configurations. Relevant review history includes the [queue
implementation](https://github.com/SiliconBadgers/rtl/pull/29), [Matrix command
profile](https://github.com/SiliconBadgers/rtl/pull/37), [Matrix
top](https://github.com/SiliconBadgers/rtl/pull/40), [Vector
unit](https://github.com/SiliconBadgers/rtl/pull/39), [memory/HBM
path](https://github.com/SiliconBadgers/rtl/pull/41), and [Vector transpose
contract](https://github.com/SiliconBadgers/rtl/issues/42). The earlier
[Matrix/HBM baseline](https://github.com/SiliconBadgers/soc/pull/15) remains
available through `make matrix-memory-e2e-cae`.

## Run the MNIST classifier

The workload classifies all ten digits with two learned dense layers and a
32-unit ReLU hidden layer. With NumPy installed and the four original compressed
MNIST IDX files in the same directory, run:

```sh
OPENBLAS_NUM_THREADS=1 python3 scripts/mnist_fixture.py /path/to/MNIST/raw build/mnist_mlp/model.hex
make accelerator-e2e-cae ACCELERATOR_E2E_ARGS="--rtl-root $RTL_ROOT --host YOUR_NETID@best-linux.cae.wisc.edu --mnist-fixture build/mnist_mlp/model.hex"
```

The generator checks the dataset hashes, averages each 2×2 pixel patch, and
converts its intensity to INT8. It trains the 196→32→10 network on all 60,000
training images with softmax cross-entropy and Adam. Training data also sets the
weight scales. The generator reports quantized-model accuracy on all 10,000
test images and selects 16 for RTL simulation: the first example of every digit,
followed by the first six remaining images in dataset order.

Matrix computes the first affine layer, including its bias through a constant
input of 127. It rounds the accumulator divided by 1024 to nearest even and
clamps it to the signed range −127 through 127. Vector applies ReLU to each
packed byte. Matrix reads these activations from SRAM and accumulates the
second layer across four hidden tiles. Vector then adds the ten output biases.
The host selects the digit with the largest signed logit.

The bench reads the hidden layer before and after ReLU and the final logits
through HBM. It compares them with the generator’s integer inference results,
including the zero padding in the second class tile. The corrupt-logit case
changes an expected result and requires a failing simulator exit.
