# Accelerator simulation results

The complete Matrix, Vector, Memory, queue, and F2 HBM composition passed ten
firmware-driven system cases on CAE VCS `Y-2026.03_Full64`. The system run used
SoC `de0a827` and RTL `b360716`. The combined nine-suite regression used the
same RTL and SoC `c5e1c65`, immediately before the AXI4-Lite host test was added.
[Results and component revisions](results.json) · [Reproduction guide](../../docs/integration/accelerator.md)

| Check | Observed result |
| --- | --- |
| System | Native and AXI4-Lite classifiers, reset/restart, odd-K INT4, four fault paths, a corrupt expected logit, and MNIST all produced their expected outcomes. The corrupt oracle produced simulator exit 3. |
| Matrix | 93 of 93 passed across the three-seed regression. Poisoning unused SRAM bytes exposed an odd-K INT4 weight overread. Masking the final high nibble fixed the seeded unit regression and the 5×3×7 system job. |
| Vector | The block regression passed 139 directed checks. The four-port SRAM test checked 384 output words and 384 transpose bytes, plus contention, visibility milestones, and in-flight reset. The separate four- and eight-lane catalogue sweep tested all 135 legal signatures and 889 reserved encodings. |
| Memory and queues | All 21 Memory cases and all 24 queue cases passed. The Memory suite compared 44,507,388 bytes across 654 successful commands. |
| HBM | All 15 subsystem outcomes matched expectations across seven builds. Thirteen simulations started. Two tests intentionally exercised the pre-simulation timeout. The vendor model emitted clock timing warnings during functional simulation. |
| MNIST | The hardware returned all 64 reference logits and all eight reference predictions. Six predictions matched the labels. The eight-feature classifier was trained on 48,200 images of digits 0–7. The simulator processed the first held-out example of each digit. |

The local Vector firmware supports row addition and a software-selected SIMD
instruction with a 32-bit row result. The block-level ISA regression also
exercises scalar, predicate, and 64-bit register results. The end-to-end tests
cover the implemented row interface. Full Qwen inference, code-coverage closure,
and physical timing are outside the measured results.
