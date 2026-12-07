# Ten-class MNIST inference on the accelerator

The quantized 196→32→10 network classified 9,645 of the 10,000 MNIST test images
correctly in software (96.45%). CAE VCS reproduced all 160 logits for a batch of
16 test images across all ten classes. Fourteen predictions matched the labels.
The first selected 3 was classified as an 8 and the first selected 5 as a 6.
The batch contains the earliest test example of each class and the first six
remaining examples.

Matrix computed both dense layers. Vector zeroed 194 negative hidden values,
preserved 310 positive values and returned zero for the other eight. The host
read all 512 signed preactivations and 512 ReLU outputs back through HBM, then
checked every class logit and took the argmax. Changing one expected logit by
one produced the designated mismatch and VCS exit 3.

The system used SoC `f3eb391`, RTL `b360716`, and VCS
`Y-2026.03_Full64`. The firmware issued 24 Matrix, 44 Vector, and 31 Memory
commands. Both training and test images were pooled into 14×14 input features.
Only the 60,000 training images were used to fit weights, biases, and
quantization scales.

[Training and simulation commands](../../docs/integration/accelerator.md#run-the-mnist-classifier)
· [Model and regression measurements](results.json)
