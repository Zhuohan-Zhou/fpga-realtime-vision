"""Export and independently check the Route-B hybrid BNN/QCNN integer model.

Generated .npz/.mem files are intentionally placed below artifacts/ (ignored by
Git).  This exporter is the single source of the future RTL constants; it does
not create or modify FPGA sources.
"""

from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np

from train_hybrid_bnn_qcnn import integer_predict, load_mnist


def write_rows(path: Path, array: np.ndarray, width: int) -> None:
    """One two's-complement, MSB-first bit row per filter/neuron."""
    mask = (1 << width) - 1
    with path.open("w", encoding="ascii") as file:
        for row in array.reshape(array.shape[0], -1):
            file.write("".join(f"{int(value) & mask:0{width}b}" for value in row))
            file.write("\n")


def write_binary_rows(path: Path, array: np.ndarray) -> None:
    """Binary BNN weights: 1 encodes +1, 0 encodes -1 (not two's complement)."""
    with path.open("w", encoding="ascii") as file:
        for row in array.reshape(array.shape[0], -1):
            file.write("".join("1" if value > 0 else "0" for value in row))
            file.write("\n")


def read_rows(path: Path, rows: int, items_per_row: int, width: int) -> np.ndarray:
    """Read the signed two's-complement .mem representation back from disk."""
    lines = path.read_text(encoding="ascii").splitlines()
    if len(lines) != rows or any(len(line) != items_per_row * width for line in lines):
        raise ValueError(f"malformed memory file: {path}")
    values = []
    sign_bit = 1 << (width - 1)
    modulus = 1 << width
    for line in lines:
        for offset in range(0, len(line), width):
            value = int(line[offset:offset + width], 2)
            values.append(value - modulus if value & sign_bit else value)
    return np.array(values, dtype=np.int16)


def read_binary_rows(path: Path, rows: int, items_per_row: int) -> np.ndarray:
    lines = path.read_text(encoding="ascii").splitlines()
    if len(lines) != rows or any(len(line) != items_per_row for line in lines):
        raise ValueError(f"malformed binary memory file: {path}")
    return np.array([1 if char == "1" else -1 for line in lines for char in line], dtype=np.int16)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path, help=".npz produced by train_hybrid_bnn_qcnn.py")
    parser.add_argument("--mnist", type=Path, required=True, help="same standard mnist.pkl.gz split")
    parser.add_argument("--out", type=Path, default=Path("artifacts/hybrid_bnn_qcnn_export"))
    args = parser.parse_args()

    raw = dict(np.load(args.model))
    required = {"w1", "w2", "wd", "b1", "b2", "bd", "c1", "c2", "q2_shift", "input_foreground_one"}
    missing = required.difference(raw)
    if missing:
        raise ValueError(f"not a hybrid BNN/QCNN export; missing {sorted(missing)}")
    if int(raw["c1"]) != 4 or int(raw["c2"]) != 8 or int(raw["q2_shift"]) != 3:
        raise ValueError("unexpected architecture; export contract is c1=4, c2=8, q2_shift=3")

    args.out.mkdir(parents=True, exist_ok=True)
    np.savez(args.out / "model_integer.npz", **raw)
    write_binary_rows(args.out / "conv1_binary.mem", raw["w1"])
    write_rows(args.out / "conv2_int4.mem", raw["w2"], width=4)
    write_rows(args.out / "dense_int4.mem", raw["wd"].T, width=4)
    write_rows(args.out / "bias1_int16.mem", raw["b1"].reshape(-1, 1), width=16)
    write_rows(args.out / "bias2_int16.mem", raw["b2"].reshape(-1, 1), width=16)
    write_rows(args.out / "dense_bias_int16.mem", raw["bd"].reshape(-1, 1), width=16)

    (_, _), (_, _), (x_test, y_test) = load_mnist(args.mnist)
    reference = integer_predict(x_test, raw)
    disk_model = {
        "w1": read_binary_rows(args.out / "conv1_binary.mem", rows=4, items_per_row=9).reshape(4, 1, 3, 3),
        "w2": read_rows(args.out / "conv2_int4.mem", rows=8, items_per_row=36, width=4).reshape(8, 4, 3, 3),
        "wd": read_rows(args.out / "dense_int4.mem", rows=10, items_per_row=200, width=4).reshape(10, 200).T,
        "b1": read_rows(args.out / "bias1_int16.mem", rows=4, items_per_row=1, width=16),
        "b2": read_rows(args.out / "bias2_int16.mem", rows=8, items_per_row=1, width=16),
        "bd": read_rows(args.out / "dense_bias_int16.mem", rows=10, items_per_row=1, width=16),
        "c1": raw["c1"], "c2": raw["c2"], "q2_shift": raw["q2_shift"],
        "input_foreground_one": raw["input_foreground_one"],
    }
    exported = integer_predict(x_test, disk_model)
    mismatches = int((reference != exported).sum())
    correct = int((exported == y_test).sum())

    with (args.out / "manifest.txt").open("w", encoding="ascii") as file:
        file.write("input: 28x28 foreground ink bit, 0=background, 1=ink\n")
        file.write("conv1: binary +/-1 weights, 4 filters, 3x3; output uint3 ReLU\n")
        file.write("pool1: 2x2 max, output 13x13x4 uint3\n")
        file.write("conv2: signed int4 weights, 8 filters, 3x3x4; output uint3 ReLU, shift=3\n")
        file.write("pool2: 2x2 max, output 5x5x8 uint3\n")
        file.write("dense: signed int4 weights, 200 inputs, 10 outputs\n")
        file.write("hardware DSP contract: conv2/dense operands are genuine multi-bit MACs\n")
        file.write(f"test_accuracy: {correct}/{len(y_test)} = {correct / len(y_test):.4%}\n")
        file.write(f"disk-export equivalence mismatches: {mismatches}/{len(y_test)}\n")

    print(f"held-out standard MNIST test={correct / len(y_test):.4%} ({correct}/{len(y_test)})")
    print(f"integer-reference/export equivalence mismatches={mismatches}/{len(y_test)}")
    print(f"export={args.out}")


if __name__ == "__main__":
    main()
