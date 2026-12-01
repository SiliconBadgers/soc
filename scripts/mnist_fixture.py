#!/usr/bin/env python3
"""Train and quantize a ten-class ReLU network for the Matrix and Vector engines."""

import argparse
import gzip
import hashlib
import json
import struct
from pathlib import Path

import numpy as np

HASHES = {
    "train-images-idx3-ubyte.gz": "440fcabf73cc546fa21475e81ea370265605f56be210a4024d2ca8f203523609",
    "train-labels-idx1-ubyte.gz": "3552534a0a558bbed6aed32b30c495cca23d567ec52cac8be1a0730e8010255c",
    "t10k-images-idx3-ubyte.gz": "8d422c7b0a1c1c79245a5bcf07fe86e33eeafee792b84584aec276f5a2dbc4e6",
    "t10k-labels-idx1-ubyte.gz": "f7ae60f92e00ec6debd23a6088c31dbd2371eca3ffa0defaefb259924204aec6",
}


def load_idx(directory, name):
    data = (directory / name).read_bytes()
    if hashlib.sha256(data).hexdigest() != HASHES[name]:
        raise ValueError(f"Unexpected dataset hash for {name}")
    data = gzip.decompress(data)
    dims = data[3]
    shape = struct.unpack_from(f">{dims}I", data, 4)
    return np.frombuffer(data, dtype=np.uint8, offset=4 + 4 * dims).reshape(shape)


HIDDEN = 32
CLASSES = 10
SHIFT = 10
SEED = 2026
EPOCHS = 28
BATCH_SIZE = 256


def examples(directory, split):
    labels = load_idx(directory, f"{split}-labels-idx1-ubyte.gz")
    images = load_idx(directory, f"{split}-images-idx3-ubyte.gz")
    # Average each 2x2 patch and halve the intensity for signed INT8 input.
    features = images.reshape(-1, 14, 2, 14, 2).sum(axis=(2, 4), dtype=np.uint16) // 8
    return features.reshape(-1, 196).astype(np.int8), labels


def train_network(pixels, labels):
    rng = np.random.default_rng(SEED)
    inputs = pixels.astype(np.float32) / 127
    w1 = rng.normal(0, np.sqrt(2 / inputs.shape[1]), (inputs.shape[1], HIDDEN)).astype(np.float32)
    w2 = rng.normal(0, np.sqrt(2 / HIDDEN), (HIDDEN, CLASSES)).astype(np.float32)
    b1 = np.zeros(HIDDEN, dtype=np.float32)
    b2 = np.zeros(CLASSES, dtype=np.float32)
    parameters = [w1, b1, w2, b2]
    means = [np.zeros_like(p) for p in parameters]
    variances = [np.zeros_like(p) for p in parameters]
    step = 0
    for epoch in range(EPOCHS):
        order = rng.permutation(len(labels))
        rate = 0.002 * (0.25 ** (epoch / (EPOCHS - 1)))
        for start in range(0, len(order), BATCH_SIZE):
            batch = order[start : start + BATCH_SIZE]
            x = inputs[batch]
            h = np.maximum(x @ w1 + b1, 0)
            scores = h @ w2 + b2
            # Gradient of mean softmax cross-entropy with respect to the logits.
            ds = np.exp(scores - scores.max(axis=1, keepdims=True))
            ds /= ds.sum(axis=1, keepdims=True)
            ds[np.arange(len(batch)), labels[batch]] -= 1
            ds /= len(batch)
            dh = (ds @ w2.T) * (h > 0)
            gradients = [x.T @ dh, dh.sum(axis=0), h.T @ ds, ds.sum(axis=0)]
            step += 1
            for param, mean, variance, grad in zip(parameters, means, variances, gradients):
                mean *= 0.9
                mean += 0.1 * grad
                variance *= 0.999
                variance += 0.001 * np.square(grad)
                param -= (
                    rate * (mean / (1 - 0.9**step)) / (np.sqrt(variance / (1 - 0.999**step)) + 1e-8)
                )
    return w1, b1, w2, b2


def quantize(parameters, training_pixels):
    w1, b1, w2, b2 = parameters
    # Matrix computes the first bias with one extra input fixed at 127. Choose
    # the weight scale on training activations for the hardware's fixed shift.
    folded = np.vstack((w1, b1))
    activations = np.maximum(training_pixels.astype(np.float32) / 127 @ w1 + b1, 0)
    calibration = np.quantile(activations, 0.999)
    scale1 = min(127 / np.max(np.abs(folded)), 120 * (1 << SHIFT) / (127 * calibration))
    scale2 = 127 / np.max(np.abs(w2))
    return (
        np.rint(folded * scale1).astype(np.int8),
        np.rint(w2 * scale2).astype(np.int8),
        np.rint(b2 * (127 * scale1 / (1 << SHIFT)) * scale2).astype(np.int32),
    )


def integer_inference(pixels, w1, w2, bias):
    x = np.column_stack((pixels, np.full(len(pixels), 127, dtype=np.int8)))
    acc = x.astype(np.int32) @ w1.astype(np.int32)
    # Division by a power of two is exact here. rint uses ties-to-even.
    signed = np.clip(np.rint(acc / (1 << SHIFT)), -127, 127).astype(np.int8)
    hidden = np.maximum(signed, 0)
    logits = hidden.astype(np.int32) @ w2.astype(np.int32) + bias
    return x, signed, hidden, logits


def select_batch(labels):
    # One example per class, then the earliest remaining six test images.
    first = [int(np.flatnonzero(labels == digit)[0]) for digit in range(CLASSES)]
    return first + [i for i in range(len(labels)) if i not in first][:6]


def write_fixture(path, w1, w2, bias, x, signed, hidden, scores, labels):
    samples = [slice(0, 8), slice(8, 16)]
    neurons = [slice(i, i + 8) for i in range(0, HIDDEN, 8)]
    classes = [slice(0, 8), slice(8, 16)]
    # Each output-class tile has eight physical columns. Columns 10..15
    # contribute zero weights, bias and output padding in the final tile.
    weights = np.pad(w2, ((0, 0), (0, 16 - CLASSES)))
    biases = np.pad(bias, (0, 16 - CLASSES))
    logits = np.pad(scores, ((0, 0), (0, 16 - CLASSES)))
    blocks = []

    def append(array, dtype, stride=None):
        data = np.asarray(array, dtype=dtype).tobytes(order="C")
        if stride is not None:
            if len(data) > stride:
                raise ValueError("Matrix tile exceeds its SRAM allocation")
            data = data.ljust(stride, b"\0")
        blocks.append(data)

    for group in neurons:
        append(w1[:, group], "i1", 2048)
    for batch in samples:
        append(x[batch].T, "i1", 2048)
    for tile in classes:
        for group in neurons:
            append(weights[group, tile], "i1", 512)
    for tile in classes:
        append(np.tile(biases[tile], (8, 1)), "<i4", 512)
    # Matrix1 writes hidden-major results so packed ReLU bytes already have
    # the physical order Matrix2 reads as its sample-by-hidden input A.
    for result in (signed, hidden):
        for batch in samples:
            for group in neurons:
                append(result[batch, group].T, "i1")
    for batch in samples:
        for tile in classes:
            append(logits[batch, tile], "<i4")
    append(labels, "<u4")
    append(scores.argmax(axis=1), "<u4")
    words = np.frombuffer(b"".join(blocks), dtype="<u4")
    if len(words) != 4896:
        raise ValueError(f"Expected 4896 fixture words, got {len(words)}")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(f"{word:08x}\n" for word in words))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=Path, help="Directory with the four original .gz IDX files")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    train, train_labels = examples(args.dataset, "train")
    test, labels = examples(args.dataset, "t10k")
    parameters = train_network(train, train_labels)
    w1, w2, bias = quantize(parameters, train)
    x, signed, hidden, scores = integer_inference(test, w1, w2, bias)
    selected = select_batch(labels)
    predicted = scores.argmax(axis=1)
    write_fixture(
        args.output,
        w1,
        w2,
        bias,
        x[selected],
        signed[selected],
        hidden[selected],
        scores[selected],
        labels[selected],
    )
    print(
        json.dumps(
            {
                "network": [196, HIDDEN, CLASSES],
                "activation": "ReLU",
                "seed": SEED,
                "epochs": EPOCHS,
                "training_images": len(train),
                "heldout_images": len(test),
                "heldout_correct": int((predicted == labels).sum()),
                "batch_image_indices": selected,
                "expected_classes": predicted[selected].tolist(),
                "labels": labels[selected].tolist(),
                "batch_correct": int((predicted[selected] == labels[selected]).sum()),
                "negative_preactivations": int((signed[selected] < 0).sum()),
                "positive_preactivations": int((signed[selected] > 0).sum()),
                "fixture_sha256": hashlib.sha256(args.output.read_bytes()).hexdigest(),
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
