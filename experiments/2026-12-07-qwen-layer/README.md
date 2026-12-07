# Qwen3.5-2B layer regression

The system bench runs the first decoder block's post-attention RMSNorm at its
native width and an 8-channel tile of its gated MLP. Both jobs boot the
controller and Vector Ibex firmware and read their results back through HBM.

- **RMSNorm** uses token 0 of an eight-token prefill. It consumes all 2,048
  channels of the post-attention residual, computes one inverse RMS, and applies
  the learned scale. The golden output is the actual llama.cpp
  `attn_post_norm-0` tensor. Fixture generation independently evaluates
  `(x / sqrt(mean(x*x) + 1e-6)) * (1 + w)` with the original checkpoint weight.
- **Gated MLP** uses the normalized activations of all eight tokens. It selects
  the first eight input, intermediate and output channels of the real gate,
  up and down weights. Matrix computes both input projections. Vector evaluates
  `gate / (1 + exp(-gate))`, multiplies by the up projection and requantizes.
  Matrix then computes the down projection. The software oracle uses the same
  tile, INT8 quantization, Matrix rounding and operation ordering. The generator
  also compares the quantized result to a floating-point calculation on the
  same tile. The full checkpoint MLP is 2,048 → 6,144 → 2,048.

## Software comparison

| HBM readback | Values | Largest observed difference |
| --- | ---: | --- |
| Full-width RMSNorm vs llama.cpp | 2,048 | 4.76837158e-7 absolute, 3 FP32 ULP |
| Full-width RMSNorm vs the same FP32 lane reduction order | 2,048 | Bit-for-bit match |
| Gate and up projection INT8 codes | 128 | Exact |
| FP32 SiLU | 64 | 9.31322575e-10 absolute, 1 FP32 ULP |
| Requantized gated product | 64 | Exact |
| INT32 down projection | 64 | Exact |

These results use SoC `386267f`, RTL `edb4e97` and CAE VCS
`Y-2026.03_Full64`. The MLP issued 13 Memory, three Matrix and one Vector
command. RMSNorm issued four Memory commands and one Vector command.
The [split RTL regression](rtl-pr-validation.json) records a second run on the
component PRs, including the branch revisions, checker output and exits.

The Vector kernel accumulates four FP32 sums of squares and then reduces
them pairwise. Against llama.cpp, 341 normalized values matched bit for bit,
1,593 differed by one ULP, 112 by two, and two by three. Replaying the Vector
instruction order with software fused multiply-adds reproduced every readback bit.
To repeat that comparison, pass the generated fixture and positive VCS log to
`compare_rmsnorm.py` in this directory. It accepts plain and gzip-compressed logs. The [comparison data](rmsnorm-comparison.json)
includes the readback hash and the ULP distribution.

The MLP software oracle also compares its dequantized final tile to direct
floating-point evaluation on the original checkpoint slices. The relative L2
difference was 2.55% and the largest absolute difference was 1.11e-7. These
values measure the tile's quantization error.

The first gate-projection mismatch traced to fixture packing. For Matrix A,
serialize each reduction step's output-channel values contiguously. For B,
serialize each reduction step's token values contiguously. Applying this rule
to the three weight buffers fixed the mismatch with the original software
expectations. Both workloads ran with the existing Matrix, Vector and Memory
RTL and new firmware. The experiment covers one normalization layer and a
reduced MLP. Attention, DeltaNet, full-size MLP scheduling, and board operation
are outside its coverage.

## Reproduce

Follow the [accelerator setup](../../docs/integration/accelerator.md#run-on-cae)
to assemble the component RTL checkout and prepare the vendor model.
For the software capture, use the QwenProfiling CPU build of llama.cpp at
`308883b335798865e73f8fee0d9a5fbfa13c8480`. The input checkpoint is
`Qwen3.5-2B-BF16.gguf` (SHA-256
`dc11be2ca4519954a3e4b013ef59497b5522209987d67891851113eda89619f1`).
The RMSNorm fixture also reads the original Hugging Face safetensors and
adjacent `config.json` from Qwen3.5-2B revision
`15852e8c16360a2fea060d615a32b45270f8a8fc`.

From the SoC repository root, set `LLAMA_SRC` to the built llama.cpp checkout,
`QWEN_GGUF` to the GGUF file, and `QWEN_SAFETENSORS` to the safetensors
file containing `model.language_model.layers.0.post_attention_layernorm.weight`.
Use a Python environment with NumPy for fixture generation.

```sh
out=build/qwen_layer
mkdir -p "$out"
c++ -std=c++17 -O2 scripts/capture_qwen_layer.cpp \
  -I"$LLAMA_SRC/include" -I"$LLAMA_SRC/ggml/include" \
  -L"$LLAMA_SRC/build/bin" -Wl,-rpath,"$LLAMA_SRC/build/bin" \
  -lllama -lggml -lggml-base -o "$out/capture"
"$out/capture" "$QWEN_GGUF" "$out"
python3 scripts/qwen_layer_fixture.py "$QWEN_GGUF" "$out/attn_post_norm-0.f32" \
  "$out/qwen_gated_mlp.hex" > "$out/fixture.json"
python3 scripts/qwen_rmsnorm_fixture.py --checkpoint "$QWEN_SAFETENSORS" \
  --capture "$out" --out "$out/qwen_rmsnorm.hex"
python3 scripts/check_vector_rom.py
make accelerator-e2e-cae ACCELERATOR_E2E_ARGS="--rtl-root ../SiliconBadgers-rtl-full \
  --host YOUR_NETID@best-linux.cae.wisc.edu --qwen-only --gzip-logs \
  --qwen-fixture $out/qwen_gated_mlp.hex --qwen-rmsnorm-fixture $out/qwen_rmsnorm.hex"
```

The focused suite runs both workloads and their corrupt-reference controls.
Each positive case must check every output and the required command counts.
The negative MLP case changes a down-projection result, and the negative
RMSNorm case changes channel 0. The runner requires the corresponding mismatch
diagnostic and a failing simulator exit. The CAE launcher copies logs and the
run summary into the workspace.
