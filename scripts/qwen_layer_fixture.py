#!/usr/bin/env python3
"""Build the Qwen3.5 decoder layer 0 gated MLP tile and software reference."""

import argparse
import hashlib
import json
import struct
from pathlib import Path

import numpy as np

TILE = 8
HIDDEN_SIZE = 2048
INTERMEDIATE_SIZE = 6144
MATRIX_SHIFT = 7
WEIGHT_NAMES = (
    "blk.0.ffn_gate.weight",
    "blk.0.ffn_up.weight",
    "blk.0.ffn_down.weight",
)
GGUF_SCALAR_BYTES = (1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8)


def unpack(source, fmt):
    fmt = "<" + fmt
    return struct.unpack(fmt, source.read(struct.calcsize(fmt)))


def read_string(source):
    (size,) = unpack(source, "Q")
    return source.read(size).decode("utf-8")


def skip_gguf_metadata(source, kind, count=1):
    if kind == 8:
        for _ in range(count):
            (size,) = unpack(source, "Q")
            source.seek(size, 1)
    elif kind == 9:
        for _ in range(count):
            item_kind, items = unpack(source, "IQ")
            skip_gguf_metadata(source, item_kind, items)
    elif 0 <= kind < len(GGUF_SCALAR_BYTES):
        source.seek(count * GGUF_SCALAR_BYTES[kind], 1)
    else:
        raise ValueError(f"Unsupported GGUF metadata type {kind}")


def read_weight_tiles(model):
    """Read the first eight matching channels from each checkpoint matrix."""
    offsets = {}
    alignment = 32
    architecture = None
    with model.open("rb") as source:
        if source.read(4) != b"GGUF":
            raise ValueError("Expected a little-endian GGUF file")
        version, tensor_count, metadata_count = unpack(source, "IQQ")
        if version != 3:
            raise ValueError(f"Expected GGUF version 3, got {version}")
        for _ in range(metadata_count):
            name = read_string(source)
            (kind,) = unpack(source, "I")
            if name == "general.alignment" and kind == 4:
                (alignment,) = unpack(source, "I")
            elif name == "general.architecture" and kind == 8:
                architecture = read_string(source)
            else:
                skip_gguf_metadata(source, kind)
        if architecture != "qwen35":
            raise ValueError(f"Expected Qwen3.5 architecture, got {architecture!r}")
        for _ in range(tensor_count):
            name = read_string(source)
            (ndim,) = unpack(source, "I")
            shape = unpack(source, "Q" * ndim)
            kind, offset = unpack(source, "IQ")
            if name in WEIGHT_NAMES:
                offsets[name] = shape, kind, offset
        data_start = (source.tell() + alignment - 1) // alignment * alignment

    shapes = [(HIDDEN_SIZE, INTERMEDIATE_SIZE)] * 2 + [(INTERMEDIATE_SIZE, HIDDEN_SIZE)]
    result = []
    for name, shape in zip(WEIGHT_NAMES, shapes):
        if name not in offsets:
            raise ValueError(f"Missing {name}")
        actual, kind, offset = offsets[name]
        if (actual, kind) != (shape, 30):
            raise ValueError(f"Expected {name} to be GGML BF16 with shape {shape}")
        # GGUF stores the input axis contiguously, with one row per output channel.
        raw = np.memmap(model, "<u2", "r", offset=data_start + offset, shape=shape[::-1])
        result.append((raw[:TILE, :TILE].astype(np.uint32) << 16).view(np.float32))
    return result


def quantization_exponent(values):
    """Choose the smallest binary scale that represents the peak within signed INT8."""
    peak = float(np.max(np.abs(values)))
    if not np.isfinite(peak) or peak == 0:
        raise ValueError("Expected finite, nonzero values for calibration")
    return int(np.ceil(np.log2(peak / 127)))


def quantize(values, exponent):
    return np.clip(np.rint(np.ldexp(values, -exponent)), -128, 127).astype(np.int8)


def silu(values):
    """SiLU with a rounded FP32 result at each Vector operation."""
    return values / (np.float32(1) + np.exp(-values))


def prepare_reference(activations, matrices):
    gate, up, down = matrices
    inputs = dict(wgate=gate, wup=up, wdown=down, x=activations.T)
    exponents = {name: quantization_exponent(value) for name, value in inputs.items()}
    codes = {name: quantize(value, exponents[name]) for name, value in inputs.items()}

    x_codes = codes["x"].astype(np.int32)
    projections = {}
    for name in ("gate", "up"):
        weights = "w" + name
        acc = codes[weights].astype(np.int32) @ x_codes
        acc_exponent = exponents[weights] + exponents["x"]
        # The controller uses the same multiplier of one and shift for both projections.
        exponents[name] = acc_exponent + MATRIX_SHIFT
        scaled = np.ldexp(acc.astype(np.float64), -MATRIX_SHIFT)
        projections[name] = np.clip(np.rint(scaled), -127, 127).astype(np.int8)

    gate_values = np.ldexp(projections["gate"].astype(np.float32), exponents["gate"])
    silu_values = silu(gate_values)
    unscaled_product = silu_values * projections["up"].astype(np.float32)
    exponents["hidden"] = quantization_exponent(np.ldexp(unscaled_product, exponents["up"]))
    hidden_exponent = exponents["up"] - exponents["hidden"]
    hidden = quantize(unscaled_product, -hidden_exponent)
    output = codes["wdown"].astype(np.int32) @ hidden.astype(np.int32)
    output_exponent = exponents["wdown"] + exponents["hidden"]

    # This comparison measures tile quantization against the same slices of the
    # checkpoint, independently of the bit-exact integer hardware checks.
    float_gate = gate.astype(np.float64) @ activations.astype(np.float64).T
    float_up = up.astype(np.float64) @ activations.astype(np.float64).T
    float_output = down.astype(np.float64) @ (float_gate / (1 + np.exp(-float_gate)) * float_up)
    output_delta = np.ldexp(output.astype(np.float64), output_exponent) - float_output
    checks = {
        "gate_negative_count": int(np.count_nonzero(projections["gate"] < 0)),
        "gate_positive_count": int(np.count_nonzero(projections["gate"] > 0)),
        "hidden_nonzero_count": int(np.count_nonzero(hidden)),
        "down_max_abs_error": float(np.max(np.abs(output_delta))),
        "down_relative_l2_error": float(
            np.linalg.norm(output_delta) / np.linalg.norm(float_output)
        ),
    }
    if any(
        checks[name] == 0
        for name in ("gate_negative_count", "gate_positive_count", "hidden_nonzero_count")
    ):
        raise ValueError("Fixture must include both gate signs and a nonzero hidden result")

    constants = np.zeros(128, dtype="<i4")
    constants[:2] = [exponents["gate"], hidden_exponent]
    # SiLU readback groups elements by their byte position in the packed input,
    # preserving input word order within each of the four FP32 groups.
    silu_words = silu_values.reshape(-1, 4).T
    blocks = [
        # Matrix reads A one reduction step at a time, with the output channels
        # contiguous for each step. B stores the tokens contiguous for each step.
        *(codes[name].T.tobytes() for name in ("wgate", "wup", "wdown")),
        codes["x"].tobytes(),
        constants.tobytes(),
        projections["gate"].tobytes(),
        projections["up"].tobytes(),
        silu_words.astype("<f4").tobytes(),
        hidden.tobytes(),
        output.astype("<i4").tobytes(),
    ]
    return blocks, {
        "matrix_shifts": {"gate": MATRIX_SHIFT, "up": MATRIX_SHIFT},
        "quantization_exponents": {**exponents, "output": output_exponent},
        "vector_hidden_exponent": hidden_exponent,
        **checks,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path, help="Qwen3.5-2B BF16 GGUF checkpoint")
    parser.add_argument(
        "activation", type=Path, help="Little-endian FP32 layer 0 MLP input capture"
    )
    parser.add_argument("output", type=Path, help="Output fixture in hexadecimal 32-bit words")
    args = parser.parse_args()
    capture = args.activation.read_bytes()
    if len(capture) < TILE * HIDDEN_SIZE * 4 or len(capture) % (HIDDEN_SIZE * 4):
        parser.error(f"Activation must contain at least {TILE} rows of {HIDDEN_SIZE} FP32 values")
    activation = np.frombuffer(capture, dtype="<f4").reshape(-1, HIDDEN_SIZE)[:TILE, :TILE]
    tiles = read_weight_tiles(args.model)
    blocks, report = prepare_reference(activation, tiles)
    words = np.frombuffer(b"".join(blocks), dtype="<u4")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    contents = "".join(f"{word:08x}\n" for word in words).encode()
    args.output.write_bytes(contents)
    print(
        json.dumps(
            {
                "checkpoint": args.model.name,
                "activation_capture_sha256": hashlib.sha256(capture).hexdigest(),
                "weight_tile_sha256": {
                    name: hashlib.sha256(tile.astype("<f4").tobytes()).hexdigest()
                    for name, tile in zip(WEIGHT_NAMES, tiles)
                },
                "tile": {"layer": 0, "tokens": TILE, "input": TILE, "hidden": TILE, "output": TILE},
                "fixture_words": len(words),
                "fixture_sha256": hashlib.sha256(contents).hexdigest(),
                **report,
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
