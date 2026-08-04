"""Verify that the FPGA-compressed W4A8 export is integer-exact."""

from __future__ import annotations

import re
from pathlib import Path

import numpy as np


ROOT = Path(__file__).resolve().parents[1]
MODEL = ROOT / "artifacts/gesture_qcnn100_results/gesture_qcnn100_w4a8.npz"
VECTORS = ROOT / "artifacts/gesture_qcnn100_results/rtl_test_vectors.npz"
RTL = ROOT / "rtl/vision/qcnn100"


def mif_words(path: Path) -> list[int]:
    result: dict[int, int] = {}
    pattern = re.compile(r"^\s*([0-9A-Fa-f]+)\s*:\s*([0-9A-Fa-f]+)\s*;")
    for line in path.read_text(encoding="ascii").splitlines():
        match = pattern.match(line)
        if match:
            result[int(match.group(1), 16)] = int(match.group(2), 16)
    return [result[index] for index in range(max(result) + 1)]


def signed_nibbles(words: list[int], count: int) -> np.ndarray:
    values = []
    for word in words:
        for lane in range(4):
            code = (word >> (4 * lane)) & 0xF
            values.append(code - 16 if code & 8 else code)
    return np.asarray(values[:count], dtype=np.int8)


def conv3(x: np.ndarray, w: np.ndarray) -> np.ndarray:
    windows = np.lib.stride_tricks.sliding_window_view(x, (3, 3), axis=(2, 3))
    return np.einsum("nchwkl,ockl->nohw", windows, w, dtype=np.int32, optimize=True)


def pool2(x: np.ndarray) -> np.ndarray:
    h = (x.shape[2] // 2) * 2
    w = (x.shape[3] // 2) * 2
    return x[:, :, :h, :w].reshape(
        x.shape[0], x.shape[1], h // 2, 2, w // 2, 2
    ).max(axis=(3, 5))


def main() -> None:
    model = np.load(MODEL)
    vectors = np.load(VECTORS)
    kept = [0, 1, 2, 3, 4, 5, 7]

    conv2 = signed_nibbles(
        mif_words(RTL / "qcnn100_conv2_weights.mif"), 12 * 7 * 3 * 3
    ).reshape(12, 7, 3, 3)
    np.testing.assert_array_equal(conv2, model["w2"][:, kept])

    masks = np.asarray(
        mif_words(RTL / "qcnn100_dense_masks.mif")[:6348], dtype=np.uint16
    )
    value_count = int(sum(int(mask).bit_count() for mask in masks))
    values = signed_nibbles(
        mif_words(RTL / "qcnn100_dense_values.mif"), value_count
    )
    dense = np.zeros((6348, 10), dtype=np.int8)
    cursor = 0
    for feature, mask in enumerate(masks):
        for digit in range(10):
            if int(mask) & (1 << digit):
                dense[feature, digit] = values[cursor]
                cursor += 1
    np.testing.assert_array_equal(dense, model["wd"])

    x = vectors["images"].astype(np.int32)[:, None, :, :]
    c1 = conv3(x, model["w1"].astype(np.int32))
    a1 = np.clip(c1 + model["b1"][None, :, None, None], 0, 255)
    p1 = pool2(a1)
    folded_b2 = model["b2"].astype(np.int32) + (
        128 * model["w2"][:, 6].astype(np.int32).sum(axis=(1, 2))
    )
    c2 = conv3(p1[:, kept], conv2.astype(np.int32))
    a2 = np.clip((c2 + folded_b2[None, :, None, None]) >> 3, 0, 255)
    flat = pool2(a2).reshape(len(x), -1)
    logits = flat @ dense.astype(np.int32) + model["bd"]
    predicted = logits.argmax(axis=1)

    np.testing.assert_array_equal(predicted, vectors["predictions"])

    # Endpoint-aligned 224 -> 100 DDA used by roi_binary_100x100.v.
    coordinate, remainder = 0, 49
    coordinates = [coordinate]
    for _ in range(99):
        remainder += 25
        coordinate += 3 if remainder >= 99 else 2
        if remainder >= 99:
            remainder -= 99
        coordinates.append(coordinate)
    assert len(coordinates) == 100 and coordinates[0] == 0 and coordinates[-1] == 223
    assert all(a < b for a, b in zip(coordinates, coordinates[1:]))

    top_two = np.sort(logits, axis=1)[:, -2:]
    margins = top_two[:, 1] - top_two[:, 0]
    print(
        f"PASS: {len(x)} vectors; compressed weights and labels exact; "
        f"nonzeros={value_count}; margin={margins.min()}..{margins.max()}"
    )


if __name__ == "__main__":
    main()
