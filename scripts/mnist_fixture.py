#!/usr/bin/env python3
"""Fit an eight-class linear MNIST classifier and export one accelerator batch."""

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


def examples(directory, split):
    labels = load_idx(directory, f"{split}-labels-idx1-ubyte.gz")
    images = load_idx(directory, f"{split}-images-idx3-ubyte.gz")
    # Pool each image into four horizontal bands and two columns. Quantize the
    # mean pixel intensity of each patch into the signed INT8 range 0..127.
    features = images.reshape(-1, 4, 7, 2, 14).sum(axis=(2, 4)) // (7 * 14 * 2)
    used = labels < 8
    return features[used].reshape(-1, 8).astype(np.int32), labels[used], np.flatnonzero(used)


def packed_words(matrix):
    data = matrix.astype(np.int8).tobytes()
    return [int.from_bytes(data[i : i + 4], "little") for i in range(0, len(data), 4)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=Path, help="Directory with the four official .gz IDX files")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    train, train_y, _ = examples(args.dataset, "train")
    test, test_y, indices = examples(args.dataset, "t10k")
    # Fit all eight scores jointly, then apply one weight scale to retain a
    # comparable logit magnitude across classes. Biases use the same scale.
    design = np.column_stack((train, np.ones(len(train))))
    coefficients, *_ = np.linalg.lstsq(design, np.eye(8)[train_y], rcond=None)
    scale = 127 / np.abs(coefficients[:-1]).max()
    quantized = np.rint(coefficients * scale).astype(np.int32)
    weights, bias = quantized[:-1], quantized[-1]
    scores = test @ weights + bias
    predictions = scores.argmax(axis=1)
    selected = [int(np.flatnonzero(test_y == digit)[0]) for digit in range(8)]
    words = [
        *packed_words(test[selected].T.copy()),
        *packed_words(weights),
        *bias,
        *scores[selected].flat,
        *test_y[selected],
        *predictions[selected],
    ]
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text("".join(f"{int(word) & 0xFFFFFFFF:08x}\n" for word in words))
    print(
        json.dumps(
            {
                "training_images": len(train),
                "heldout_images": len(test),
                "heldout_correct": int((predictions == test_y).sum()),
                "batch_image_indices": indices[selected].tolist(),
                "expected_classes": predictions[selected].tolist(),
                "labels": test_y[selected].tolist(),
                "batch_correct": int((predictions[selected] == test_y[selected]).sum()),
                "fixture_sha256": hashlib.sha256(args.output.read_bytes()).hexdigest(),
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
