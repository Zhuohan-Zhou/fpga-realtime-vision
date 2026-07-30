"""Train the planned pure INT4 CNN and report independent MNIST test accuracy."""

from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np

from qcnn_int4 import ARCHITECTURE, QatTrainer, accuracy, load_mnist_coverage, preprocessing_contract


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mnist", type=Path)
    parser.add_argument("--out", type=Path, default=Path("artifacts/qcnn_int4/model.npz"))
    parser.add_argument("--seed", type=int, default=20260724)
    parser.add_argument("--epochs", type=int, default=30)
    parser.add_argument("--batch", type=int, default=128)
    parser.add_argument("--lr", type=float, default=0.003)
    parser.add_argument("--decay-every", type=int, default=10)
    parser.add_argument("--resume", type=Path, help="resume quantized weights from a prior checkpoint")
    args = parser.parse_args()

    (x_train, y_train), (x_valid, y_valid), (x_test, y_test) = load_mnist_coverage(args.mnist)
    rng = np.random.default_rng(args.seed + 1)
    trainer = QatTrainer(args.seed)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    best_valid = -1.0
    if args.resume:
        saved = np.load(args.resume, allow_pickle=False)
        for name in ("w1", "w2", "wd", "b1", "b2", "bd"):
            setattr(trainer, name, saved[name].astype(np.float32))
        best_valid = float(saved["validation_accuracy"]) if "validation_accuracy" in saved else -1.0
        print(f"resumed_from={args.resume} validation={best_valid:.4%}")

    print(f"architecture: {ARCHITECTURE}")
    print("quantization: input/activations=u4 0..15; weights=s4 -8..7; shifts=(4,6); integer forward + STE")
    print(f"preprocessing: {preprocessing_contract()}")
    print(f"seed: {args.seed}")
    for epoch in range(args.epochs):
        order = rng.permutation(len(x_train))
        lr = args.lr * (0.5 ** (epoch // args.decay_every))
        for start in range(0, len(order), args.batch):
            idx = order[start:start + args.batch]
            trainer.train_batch(x_train[idx], y_train[idx], lr)
        valid = accuracy(trainer.quant_model(), x_valid, y_valid)
        print(f"epoch {epoch + 1:02d}: lr={lr:.6f}, validation={valid:.4%}")
        if valid > best_valid:
            best_valid = valid
            trainer.save(args.out, epoch + 1, valid)

    saved = np.load(args.out, allow_pickle=False)
    model = trainer.quant_model().__class__(saved["w1"], saved["b1"], saved["w2"], saved["b2"],
                                            saved["wd"], saved["bd"], int(saved["shift1"]), int(saved["shift2"]))
    test = accuracy(model, x_test, y_test)
    print(f"best_validation={best_valid:.4%}")
    print(f"held_out_standard_mnist_test={test:.4%} ({int(test * len(y_test))}/{len(y_test)})")


if __name__ == "__main__":
    main()
