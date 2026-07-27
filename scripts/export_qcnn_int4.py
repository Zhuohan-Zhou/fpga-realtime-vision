"""Export an INT4 CNN model to reviewable hexadecimal memory images.

No FPGA source is changed here.  The generated files are inputs for a future
M9K ROM implementation and remain ignored under artifacts/.
"""

from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np

from qcnn_int4 import Int4Model, accuracy, load_mnist_coverage, preprocessing_contract


def nibble(value: int) -> str:
    return f"{value & 0xF:X}"


def write_hex(path: Path, values: np.ndarray):
    with path.open("w", encoding="ascii", newline="\n") as file:
        for value in values.reshape(-1):
            file.write(nibble(int(value)) + "\n")


def write_mif(path: Path, values: np.ndarray):
    """Pack four signed INT4 weights into each 16-bit Cyclone IV ROM word."""
    flat = values.reshape(-1).astype(np.int8)
    # qcnn_weight_rom.v instantiates a 1024x16 M9K mode.  The trained model
    # uses 984 words; the tail is explicit zero padding so Quartus sees an
    # exact init-file/depth match.
    depth = 1024
    with path.open("w", encoding="ascii", newline="\n") as file:
        file.write(f"DEPTH = {depth};\nWIDTH = 16;\nADDRESS_RADIX = UNS;\nDATA_RADIX = HEX;\nCONTENT BEGIN\n")
        for addr in range(depth):
            word = 0
            for lane in range(4):
                index = addr * 4 + lane
                if index < len(flat):
                    word |= (int(flat[index]) & 0xF) << (lane * 4)
            file.write(f"{addr} : {word:04X};\n")
        file.write("END;\n")


def load(path: Path) -> Int4Model:
    raw = np.load(path, allow_pickle=False)
    return Int4Model(raw["w1"], raw["b1"], raw["w2"], raw["b2"], raw["wd"], raw["bd"],
                     int(raw["shift1"]), int(raw["shift2"]))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("model", type=Path)
    parser.add_argument("--mnist", type=Path, required=True)
    parser.add_argument("--out", type=Path, default=Path("artifacts/qcnn_int4_export"))
    args = parser.parse_args()
    model = load(args.model)
    args.out.mkdir(parents=True, exist_ok=True)
    write_hex(args.out / "conv1_weights.hex", model.w1)
    write_hex(args.out / "conv2_weights.hex", model.w2)
    write_hex(args.out / "dense_weights.hex", model.wd.T)
    # Hardware order: conv1 (72), conv2 (864), then dense by output digit
    # (10 * 300). qcnn_weight_rom.v uses this exact address convention.
    write_mif(args.out / "qcnn_weights.mif", np.concatenate((
        model.w1.reshape(-1), model.w2.reshape(-1), model.wd.T.reshape(-1)
    )))
    np.savez(args.out / "integer_reference.npz", w1=model.w1, b1=model.b1, w2=model.w2,
             b2=model.b2, wd=model.wd, bd=model.bd, shift1=model.shift1, shift2=model.shift2)

    _, _, (x_test, y_test) = load_mnist_coverage(args.mnist)
    # Exported arrays are reloaded before measuring, proving serialization has
    # not changed signed nibbles, biases, shifts, logits or final labels.
    exported = load(args.out / "integer_reference.npz")
    # The whole held-out test split is compared, not merely a smoke subset.
    same_logits = np.array_equal(model.integer_logits(x_test), exported.integer_logits(x_test))
    same_labels = np.array_equal(model.predict(x_test), exported.predict(x_test))
    test = accuracy(exported, x_test, y_test)
    manifest = args.out / "manifest.txt"
    manifest.write_text(
        "architecture: 28x28x1 u4 -> conv3x3(8,s4) -> pool -> conv3x3(12,s4) -> pool -> dense(300,10,s4)\n"
        "quantization: u4 activations 0..15; s4 weights -8..7; signed integer accumulators; shifts 4,6\n"
        f"preprocessing: {preprocessing_contract()}\n"
        f"held_out_standard_mnist_test: {test:.6%} ({int(test * len(y_test))}/{len(y_test)})\n"
        f"integer_reference_export_equivalence_10000: logits={same_logits}, labels={same_labels}\n",
        encoding="ascii",
    )
    print(manifest.read_text(encoding="ascii"), end="")
    if not (same_logits and same_labels):
        raise SystemExit("export equivalence failed")


if __name__ == "__main__":
    main()
