"""Compare one RMSNorm trace with llama.cpp and the SIMD arithmetic order."""

import argparse
import ctypes
import ctypes.util
import gzip
import hashlib
import json
import re
from decimal import Decimal, localcontext
from pathlib import Path

import numpy as np

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("fixture", type=Path, help="Generated RMSNorm fixture")
parser.add_argument("log", type=Path, help="Positive VCS log or .log.gz")
args = parser.parse_args()
fixture, log = args.fixture, args.log
words = np.array([int(line, 16) for line in fixture.read_text().splitlines()], dtype="<u4")
x, w, llama = words.view("<f4").reshape(3, 2048)
output_beat = re.compile(r"^QWEN_RMSNORM_OUTPUT beat=(\d+) bits=([0-9a-fA-F]{128})$")
actual_words = []
open_log = gzip.open if log.suffix == ".gz" else open
with open_log(log, "rt") as trace:
    for line in trace:
        if match := output_beat.fullmatch(line.rstrip()):
            if int(match[1]) * 16 != len(actual_words):
                raise ValueError(f"Out-of-order RMSNorm beat {match[1]}")
            raw = bytes.fromhex(match[2])[::-1]
            actual_words.extend(np.frombuffer(raw, dtype="<u4"))
actual = np.array(actual_words, dtype="<u4").view("<f4")
if actual.shape != (2048,) or not np.isfinite(actual).all():
    raise ValueError("Expected 2,048 finite readback values")

libm = ctypes.CDLL(ctypes.util.find_library("m"))
fmaf = libm.fmaf
fmaf.argtypes = [ctypes.c_float] * 3
fmaf.restype = ctypes.c_float
sums = [0.0] * 4
for row in x.reshape(16, 4, 32):
    for elements in row.T:
        for lane, value in enumerate(elements):
            sums[lane] = fmaf(value, value, sums[lane])
lane_0_and_1 = np.float32(sums[0] + sums[1])
lane_2_and_3 = np.float32(sums[2] + sums[3])
sum_squares = lane_0_and_1 + lane_2_and_3
mean_plus_epsilon = fmaf(sum_squares, 1 / 2048, np.float32(1e-6))
with localcontext() as ctx:
    ctx.prec = 100
    gain = np.float32(str(1 / Decimal(mean_plus_epsilon).sqrt()))
simd_reference = (x * gain) * (np.float32(1) + w)


def monotonic_words(values):
    bits = values.view("<u4")
    return np.where(bits >> 31, ~bits, bits ^ np.uint32(1 << 31)).astype(np.int64)


ulp = np.abs(monotonic_words(actual) - monotonic_words(llama))
error = np.abs(actual.astype(np.float64) - llama)
lane_mismatches = np.count_nonzero(actual.view("<u4") != simd_reference.view("<u4"))
nonzero = llama != 0
print(
    json.dumps(
        {
            "fixture_sha256": hashlib.sha256(fixture.read_bytes()).hexdigest(),
            "readback_sha256": hashlib.sha256(actual.tobytes()).hexdigest(),
            "channels": len(actual),
            "lane_sums": sums,
            "mean_plus_epsilon": mean_plus_epsilon,
            "full_token_gain": float(gain),
            "lane_order_bitwise_differences": int(lane_mismatches),
            "llama_cpp_bitwise_differences": int(
                np.count_nonzero(actual.view("<u4") != llama.view("<u4"))
            ),
            "llama_cpp_max_abs": float(error.max()),
            "llama_cpp_max_rel": float((error[nonzero] / np.abs(llama[nonzero])).max(initial=0)),
            "llama_cpp_max_ulp": int(ulp.max()),
            "llama_cpp_ulp_distribution": {
                str(int(k)): int(n) for k, n in zip(*np.unique(ulp, return_counts=True))
            },
        },
        indent=2,
    )
)

if lane_mismatches:
    raise SystemExit("RMSNorm readback differs from the SIMD operation order")
