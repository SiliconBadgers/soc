"""Pack one complete layer-0 post-attention RMSNorm from a llama.cpp capture."""

import argparse
import hashlib
import json
import struct
from pathlib import Path

import numpy as np

WIDTH = 2048
EPSILON = 1e-6
WEIGHTS = "model.language_model.layers.0.post_attention_layernorm.weight"
TOKEN_ID = 760


def read_weights(path):
    with path.open("rb") as source:
        header_size = struct.unpack("<Q", source.read(8))[0]
        header = json.loads(source.read(header_size))
        tensor = header[WEIGHTS]
        start, end = tensor["data_offsets"]
        if tensor["shape"] != [WIDTH] or tensor["dtype"] != "BF16" or end - start != WIDTH * 2:
            raise ValueError(f"Unexpected tensor layout for {WEIGHTS}")
        source.seek(8 + header_size + start)
        raw = source.read(end - start)
    bits = np.frombuffer(raw, dtype="<u2").astype("<u4") << 16
    return bits.view("<f4"), hashlib.sha256(raw).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, required=True, help="Qwen3.5-2B HF safetensors")
    parser.add_argument("--capture", type=Path, required=True, help="capture_qwen_layer output")
    parser.add_argument("--out", type=Path, required=True, help="Fixture .hex output file")
    args = parser.parse_args()

    with (args.checkpoint.parent / "config.json").open() as source:
        cfg = json.load(source)["text_config"]
    if cfg["hidden_size"] != WIDTH or cfg["rms_norm_eps"] != EPSILON:
        raise ValueError("Unexpected Qwen3.5-2B RMSNorm configuration")

    x_path = args.capture / "attn_residual-0.f32"
    y_path = args.capture / "attn_post_norm-0.f32"
    x_rows = np.fromfile(x_path, dtype="<f4").reshape((-1, WIDTH))
    y_rows = np.fromfile(y_path, dtype="<f4").reshape((-1, WIDTH))
    if x_rows.shape != y_rows.shape or not len(x_rows):
        raise ValueError("Input and output captures must contain matching nonempty token rows")
    x, y = x_rows[0], y_rows[0]
    w, weight_sha256 = read_weights(args.checkpoint)
    mean_square = np.mean(np.square(x), dtype=np.float32)
    gain = np.float32(1) / np.sqrt(mean_square + np.float32(EPSILON))
    reference = (x * gain) * (np.float32(1) + w)
    np.testing.assert_allclose(y, reference, rtol=2e-6, atol=1e-8)

    args.out.parent.mkdir(parents=True, exist_ok=True)
    packed = np.concatenate((x, w, y)).astype("<f4", copy=False).view("<u4")
    args.out.write_text("".join(f"{int(word):08x}\n" for word in packed))
    metadata = {
        "model": "Qwen/Qwen3.5-2B",
        "checkpoint_revision": args.checkpoint.parent.name,
        "epsilon": EPSILON,
        "width": WIDTH,
        "token_position": 0,
        "token_id": TOKEN_ID,
        "input_tensor": "attn_residual-0",
        "weight_tensor": WEIGHTS,
        "weight_bf16_sha256": weight_sha256,
        "expected_tensor": "attn_post_norm-0",
        "capture_input_sha256": hashlib.sha256(x_path.read_bytes()).hexdigest(),
        "capture_output_sha256": hashlib.sha256(y_path.read_bytes()).hexdigest(),
        "capture_vs_numpy_max_abs": float(np.max(np.abs(y - reference))),
        "fixture_sha256": hashlib.sha256(args.out.read_bytes()).hexdigest(),
    }
    args.out.with_suffix(".json").write_text(json.dumps(metadata, indent=2) + "\n")
    print(json.dumps(metadata, indent=2))


if __name__ == "__main__":
    main()
