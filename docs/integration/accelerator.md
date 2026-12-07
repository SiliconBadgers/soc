# Simulate the accelerator

The accelerator bench boots controller firmware on Ibex, submits work through
all three command queues, and checks the results through the TLC port of the F2
HBM model. The controller and the local Vector processor are separate RISC-V
cores. The host loads the controller image through its register interface. The
Vector processor boots its dispatch ROM and runs kernels against shared banked
SRAM and the SIMD register file.

## Run on CAE

The SoC checkout provides the controller, firmware, and system bench. The
component RTL comes from two PRs. [RTL #43](https://github.com/SiliconBadgers/rtl/pull/43)
includes the SRAM arbiter and adds Vector transpose ports.
[RTL #44](https://github.com/SiliconBadgers/rtl/pull/44) includes the SIMD core
and adds the programmable Vector engine. From the SoC repository root, assemble
the component checkout in a new sibling directory:

```sh
RTL_ROOT=../SiliconBadgers-rtl-full
git clone https://github.com/SiliconBadgers/rtl.git "$RTL_ROOT"
git -C "$RTL_ROOT" fetch origin refs/pull/43/head:refs/heads/transpose-pr \
  refs/pull/44/head:refs/heads/vector-pr
git -C "$RTL_ROOT" switch -c accelerator-test origin/main
git -C "$RTL_ROOT" merge --no-edit transpose-pr
git -C "$RTL_ROOT" merge --no-edit vector-pr
```

With the [firmware toolchain](../../SETUP.md) installed, prepare the vendor
model and run the system bench:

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
| Controller → Memory → SRAM | Firmware issues byte transfers. The bench checks command payloads, HBM transaction counts, and dependency order. |
| SRAM → Vector → Matrix | The local Vector processor dispatches a row copy implemented with SIMD addition. Matrix waits for the copied inputs and multiplies signed INT8 matrices. |
| Matrix → Vector → HBM | SIMD adds a signed bias to each output logit. Memory stores the row after Vector signals write visibility. The host checks each logit, class, and padding word through HBM. |
| Multi-instruction Vector kernel | Two firmware-dispatched kernels each compute `(A + B) - C` for 128 signed words. The bench checks both rows through HBM, the dependent command order, the issued SIMD instructions, an invalid argument record, and a deliberately incorrect expected result. |
| Packed INT4 and tails | A 5×3×7 multiply feeds a software-selected SIMD subtraction. Readback checks all 15 active results, 49 inactive tile positions, and 64 padding words. |
| Reset during a job | The bench resets the system after it accepts the second Vector command, verifies that counters and IRQ clear, and restarts the job from firmware retained in local RAM. |
| Completion and fault | The host checks progress counters, engine drain, IRQ and acknowledgement. Independent cases exercise malformed commands on each queue and a memory-side HBM response error. |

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

## Write a Vector kernel

The controller submits one `VECTOR_RUN` record containing an 8-bit operation ID
and inline arguments. The local [Vector firmware](../../firmware/vector/dispatch.S)
selects the kernel by ID. Operations 1 and 2 retain their row-add and inline SIMD
interfaces. Operation 3 computes `D[i] = (A[i] + B[i]) - C[i]` with signed
32-bit SIMD instructions. The four SRAM addresses are 512-byte-aligned. Set
the source-C flag and clear the transpose flag, inline instruction and padding.
The complete example command is in the
[controller firmware](../../firmware/controller/accelerator_e2e.c).

The Vector Ibex uses aligned, 32-bit mailbox accesses at base `0x1000`.

| Offset | Access | Meaning |
| --- | --- | --- |
| `0x00` | Read | Wait for a command and return its operation ID. |
| `0x04`, `0x08` | Read, write | Read the inline row instruction or launch the legacy row operation. |
| `0x0c` | Write | Reject the current command and raise a sticky Vector fault. |
| `0x10`–`0x1c` | Read | SRAM row addresses A, B, C and destination, in that order, for the row-shaped argument layout. |
| `0x20`, `0x24` | Write | Load or store a vector register. Bits 31–9 select the row base, bit 8 selects 64-bit cells when set or 32-bit cells when clear, bits 7–3 select a cell in each lane slice, and bits 2–0 select V0–V7. |
| `0x28` | Write | Execute a SIMD instruction. Registers, predicates and VL carry across instructions. |
| `0x2c` | Write | Finish the kernel. The dispatcher publishes both Vector milestones together after outstanding work, including SRAM writes, completes. |
| `0x30` | Write | Select S0–S7 for scalar readback. |
| `0x34`, `0x38` | Read | Read the selected scalar register's low or high 32 bits. |
| `0x3c` | Read | Number of 32-bit words in the raw inline argument window. |
| `0x40`, `0x44`, `0x48` | Read | SRAM size in bytes, row alignment mask, and number of 32-bit cells per lane slice. |
| `0x100 + 4*i` | Read | Word `i` of the raw arguments, starting immediately after the operation ID. Word zero contains the lowest 32 bits. Unused high bits in the final word read as zero. |

Each memory action touches one cell in each of four 128-byte lane slices. Use
element indices 0–31 for 32-bit cells or 0–15 for 64-bit cells. A store preserves
the rest of each slice. Order commands that write the same slices using queue
dependencies. The mailbox serializes actions, so the next instruction sees the
previous instruction's results. Errors latch until reset. Stores completed before
a fault stay visible.

To add a kernel, assign an operation ID and argument layout, add a dispatch
branch and handler in `firmware/vector/dispatch.S`, and validate its arguments
before issuing memory operations. Use Clang, LLD and LLVM objcopy to regenerate
and check the built-in program from the SoC repository root.

```sh
python3 scripts/check_vector_rom.py --update
python3 scripts/check_vector_rom.py
```

The second command reports the number of assembled RV32I instructions matched
against the hardware ROM. Run the CAE system regression above with a workload
that submits the new ID.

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

## Run the Qwen layer regression

The [Qwen3.5-2B layer regression](../../experiments/2026-12-07-qwen-layer/README.md)
compares the full-width post-attention RMSNorm to llama.cpp and a quantized gated
MLP tile to a software oracle. It includes commands for capturing real
activations, generating fixtures and running the comparisons on CAE.
