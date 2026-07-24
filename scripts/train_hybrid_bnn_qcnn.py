"""Train the Route-B hybrid BNN/quantized-CNN digit recognizer.

Inference architecture (all dimensions are fixed for the FPGA):

    28x28 foreground bits (0/1)
      -> BNN 3x3 Conv, 4 channels (binary +/-1 weights)
      -> signed score -> uint3 ReLU quantization -> 2x2 max-pool
      -> int4 3x3 Conv, 8 channels -> uint3 ReLU quantization -> 2x2 max-pool
      -> int4 Dense (200 -> 10) -> argmax

The first convolution is deliberately binary, but its score is *not* turned
back into a single bit: the uint3 activation is the multi-bit feature map fed
to the genuine quantized convolution.  The integer model saved by this script
uses exactly the same operations as the planned RTL: binary weights, int4
weights, integer biases, fixed right shift, clipping, and max pooling.
"""

from __future__ import annotations

import argparse
import gzip
import pickle
from pathlib import Path

import numpy as np


def binary(weight: np.ndarray) -> np.ndarray:
    """BinaryConnect inference weights, represented as -1/+1 float values."""
    return np.where(weight >= 0.0, 1.0, -1.0).astype(np.float32)


def int4(weight: np.ndarray) -> np.ndarray:
    """Symmetric signed four-bit quantizer: -8 through +7."""
    return np.clip(np.rint(weight), -8, 7).astype(np.float32)


def qrelu3(value: np.ndarray, shift: int) -> np.ndarray:
    """RTL-equivalent uint3 quantizer: add half-LSB, shift, then clip.

    For shift=3 this is ``(accumulator + 4) >> 3`` before saturation, not
    NumPy's banker's rounding.  That exact rule is intentional: it can become
    a fixed adder and arithmetic right shift in RTL without a divider.
    """
    if shift == 0:
        rounded = value
    else:
        rounded = np.floor((value + (1 << (shift - 1))) / (1 << shift))
    return np.clip(rounded, 0, 7).astype(np.float32)


def qrelu3_ste_grad(value: np.ndarray, shift: int) -> np.ndarray:
    """Straight-through derivative of qrelu3, including the fixed scale."""
    upper = 7 * (1 << shift)
    return ((value > 0.0) & (value < upper)).astype(np.float32) / (1 << shift)


def conv3(x: np.ndarray, weight: np.ndarray) -> np.ndarray:
    """Valid 3x3 convolution, x=N,C,H,W and weight=O,C,3,3."""
    n, channels, height, width = x.shape
    out_channels = weight.shape[0]
    out_h, out_w = height - 2, width - 2
    windows = np.lib.stride_tricks.sliding_window_view(x, (3, 3), axis=(2, 3))
    matrix = np.ascontiguousarray(windows.transpose(0, 2, 3, 1, 4, 5)).reshape(
        n * out_h * out_w, channels * 9
    )
    result = matrix @ weight.reshape(out_channels, channels * 9).T
    return result.reshape(n, out_h, out_w, out_channels).transpose(0, 3, 1, 2)


def conv3_weight_grad(x: np.ndarray, dout: np.ndarray) -> np.ndarray:
    """Weight gradient for conv3; no framework dependency is required."""
    n, channels, height, width = x.shape
    _, out_channels, out_h, out_w = dout.shape
    windows = np.lib.stride_tricks.sliding_window_view(x, (3, 3), axis=(2, 3))
    matrix = np.ascontiguousarray(windows.transpose(0, 2, 3, 1, 4, 5)).reshape(
        n * out_h * out_w, channels * 9
    )
    grad = matrix.T @ dout.transpose(0, 2, 3, 1).reshape(n * out_h * out_w, out_channels)
    return grad.T.reshape(out_channels, channels, 3, 3)


def conv3_input_grad(dout: np.ndarray, weight: np.ndarray, input_shape: tuple[int, ...]) -> np.ndarray:
    """Input gradient for a valid 3x3 convolution."""
    n, in_channels, height, width = input_shape
    _, out_channels, out_h, out_w = dout.shape
    dx = np.zeros((n, in_channels, height, width), dtype=np.float32)
    flat_dout = dout.transpose(0, 2, 3, 1).reshape(n * out_h * out_w, out_channels)
    for ky in range(3):
        for kx in range(3):
            kernel = weight[:, :, ky, kx]  # O,C
            contribution = (flat_dout @ kernel).reshape(n, out_h, out_w, in_channels)
            dx[:, :, ky:ky + out_h, kx:kx + out_w] += contribution.transpose(0, 3, 1, 2)
    return dx


def pool2(x: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """2x2 max pool; trailing odd row/column are intentionally dropped."""
    n, channels, height, width = x.shape
    half_h, half_w = height // 2, width // 2
    blocks = x[:, :, :half_h * 2, :half_w * 2].reshape(n, channels, half_h, 2, half_w, 2)
    return blocks.max(axis=(3, 5)), blocks


def pool2_backward(dout: np.ndarray, blocks: np.ndarray, original_shape: tuple[int, ...]) -> np.ndarray:
    pooled = blocks.max(axis=(3, 5))
    winner = blocks == pooled[:, :, :, None, :, None]
    shares = winner.sum(axis=(3, 5), keepdims=True)
    grad_blocks = winner * dout[:, :, :, None, :, None] / shares
    dx = np.zeros(original_shape, dtype=np.float32)
    half_h, half_w = pooled.shape[2:]
    dx[:, :, :half_h * 2, :half_w * 2] = grad_blocks.reshape(
        original_shape[0], original_shape[1], half_h * 2, half_w * 2
    )
    return dx


def load_mnist(path: Path) -> tuple[tuple[np.ndarray, np.ndarray], ...]:
    """Load the standard 50k/10k/10k mnist.pkl.gz split used by this project."""
    with gzip.open(path, "rb") as file:
        train, valid, test = pickle.load(file, encoding="latin1")

    def prepare(split: tuple[np.ndarray, np.ndarray]) -> tuple[np.ndarray, np.ndarray]:
        pixels, labels = split
        # Hardware convention: foreground ink=1. MNIST's bright strokes map to 1.
        bits = (pixels.reshape(-1, 1, 28, 28) > 0.5).astype(np.float32)
        return bits, labels.astype(np.int64)

    return prepare(train), prepare(valid), prepare(test)


class HybridBnnQCnn:
    """Small NumPy QAT model whose frozen representation is integer-only."""

    def __init__(self, seed: int, c1: int = 4, c2: int = 8, q2_shift: int = 3):
        self.rng = np.random.default_rng(seed)
        self.c1, self.c2, self.q2_shift = c1, c2, q2_shift
        self.w1 = self.rng.normal(0.0, 0.30, (c1, 1, 3, 3)).astype(np.float32)
        self.w2 = self.rng.normal(0.0, 1.00, (c2, c1, 3, 3)).astype(np.float32)
        self.wd = self.rng.normal(0.0, 0.50, (c2 * 5 * 5, 10)).astype(np.float32)
        self.b1 = np.zeros(c1, dtype=np.float32)
        self.b2 = np.zeros(c2, dtype=np.float32)
        self.bd = np.zeros(10, dtype=np.float32)
        self.step = 0
        self.m = {name: np.zeros_like(getattr(self, name)) for name in self.parameter_names}
        self.v = {name: np.zeros_like(getattr(self, name)) for name in self.parameter_names}

    parameter_names = ("w1", "w2", "wd", "b1", "b2", "bd")

    def adam(self, name: str, grad: np.ndarray, lr: float) -> None:
        self.m[name] = 0.9 * self.m[name] + 0.1 * grad
        self.v[name] = 0.999 * self.v[name] + 0.001 * grad * grad
        m_hat = self.m[name] / (1.0 - 0.9 ** self.step)
        v_hat = self.v[name] / (1.0 - 0.999 ** self.step)
        value = getattr(self, name) - lr * m_hat / (np.sqrt(v_hat) + 1e-8)
        if name == "w1":
            value = np.clip(value, -1.0, 1.0)
        elif name in ("w2", "wd"):
            value = np.clip(value, -8.0, 7.0)
        setattr(self, name, value.astype(np.float32))

    def forward(self, bits: np.ndarray, cache: bool = False) -> tuple[np.ndarray, tuple] | np.ndarray:
        # A BNN sees +/-1 input values. RTL obtains the same signed dot product
        # from XNOR/popcount: score = 2*matches - 9.
        signed_input = bits * 2.0 - 1.0
        w1b = binary(self.w1)
        # Biases are quantized in the training forward path too.  This is
        # essential: otherwise the chosen QAT checkpoint can differ from the
        # int16 constants an FPGA will actually receive.
        b1q = np.rint(self.b1)
        pre1 = conv3(signed_input, w1b) + b1q[None, :, None, None]
        a1 = qrelu3(pre1, shift=0)  # retain a 3-bit, not a binary, feature map
        p1, p1_blocks = pool2(a1)

        w2q = int4(self.w2)
        b2q = np.rint(self.b2)
        pre2 = conv3(p1, w2q) + b2q[None, :, None, None]
        a2 = qrelu3(pre2, shift=self.q2_shift)
        p2, p2_blocks = pool2(a2)

        flat = p2.reshape(len(bits), -1)
        wdq = int4(self.wd)
        bdq = np.rint(self.bd)
        logits = flat @ wdq + bdq[None, :]
        if not cache:
            return logits
        return logits, (signed_input, w1b, pre1, a1, p1, p1_blocks, w2q, pre2, a2, p2_blocks, flat, wdq)

    def train_batch(self, bits: np.ndarray, labels: np.ndarray, lr: float) -> float:
        self.step += 1
        logits, cached = self.forward(bits, cache=True)
        probs = np.exp(logits - logits.max(axis=1, keepdims=True))
        probs /= probs.sum(axis=1, keepdims=True)
        probs[np.arange(len(labels)), labels] -= 1.0
        dlogits = probs / len(labels)

        signed_input, w1b, pre1, a1, p1, p1_blocks, w2q, pre2, a2, p2_blocks, flat, wdq = cached
        grad_wd = flat.T @ dlogits
        grad_bd = dlogits.sum(axis=0)
        dp2 = (dlogits @ wdq.T).reshape(a2.shape[0], self.c2, 5, 5)
        da2 = pool2_backward(dp2, p2_blocks, a2.shape)
        dpre2 = da2 * qrelu3_ste_grad(pre2, self.q2_shift)
        grad_w2 = conv3_weight_grad(p1, dpre2)
        grad_b2 = dpre2.sum(axis=(0, 2, 3))
        dp1 = conv3_input_grad(dpre2, w2q, p1.shape)
        da1 = pool2_backward(dp1, p1_blocks, a1.shape)
        dpre1 = da1 * qrelu3_ste_grad(pre1, 0)
        grad_w1 = conv3_weight_grad(signed_input, dpre1)
        grad_b1 = dpre1.sum(axis=(0, 2, 3))

        for name, grad in (("w1", grad_w1), ("w2", grad_w2), ("wd", grad_wd),
                           ("b1", grad_b1), ("b2", grad_b2), ("bd", grad_bd)):
            self.adam(name, grad, lr)
        return float((logits.argmax(axis=1) == labels).mean())

    def accuracy(self, bits: np.ndarray, labels: np.ndarray, batch: int = 256) -> float:
        return float((self.predict(bits, batch=batch) == labels).mean())

    def predict(self, bits: np.ndarray, batch: int = 256) -> np.ndarray:
        """Quantized-forward predictions, before exporting integer constants."""
        predictions = []
        for start in range(0, len(bits), batch):
            predictions.append(self.forward(bits[start:start + batch]).argmax(axis=1))
        return np.concatenate(predictions)

    def frozen(self) -> dict[str, np.ndarray]:
        """The complete integer representation that the export and RTL consume."""
        return {
            "w1": binary(self.w1).astype(np.int8),
            "w2": int4(self.w2).astype(np.int8),
            "wd": int4(self.wd).astype(np.int8),
            "b1": np.rint(self.b1).astype(np.int16),
            "b2": np.rint(self.b2).astype(np.int16),
            "bd": np.rint(self.bd).astype(np.int16),
            "c1": np.array(self.c1, dtype=np.int16),
            "c2": np.array(self.c2, dtype=np.int16),
            "q2_shift": np.array(self.q2_shift, dtype=np.int16),
            "input_foreground_one": np.array(True),
        }


def integer_predict(bits: np.ndarray, model: dict[str, np.ndarray]) -> np.ndarray:
    """Pure integer-equivalent inference used to prove exporter correctness."""
    c1, c2 = int(model["c1"]), int(model["c2"])
    if c1 != 4 or c2 != 8:
        raise ValueError("this fixed FPGA export expects c1=4 and c2=8")
    signed_input = bits.astype(np.int16) * 2 - 1
    pre1 = conv3(signed_input.astype(np.float32), model["w1"].astype(np.float32))
    pre1 += model["b1"].astype(np.float32)[None, :, None, None]
    a1 = qrelu3(pre1, shift=0)
    p1, _ = pool2(a1)
    pre2 = conv3(p1, model["w2"].astype(np.float32))
    pre2 += model["b2"].astype(np.float32)[None, :, None, None]
    a2 = qrelu3(pre2, shift=int(model["q2_shift"]))
    p2, _ = pool2(a2)
    logits = p2.reshape(len(bits), -1) @ model["wd"].astype(np.float32)
    logits += model["bd"].astype(np.float32)[None, :]
    return logits.argmax(axis=1)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mnist", type=Path, help="standard mnist.pkl.gz (50k train, 10k validation, 10k test)")
    parser.add_argument("--out", type=Path, default=Path("artifacts/hybrid_bnn_qcnn_model.npz"))
    parser.add_argument("--seed", type=int, default=20260724)
    parser.add_argument("--epochs", type=int, default=16)
    parser.add_argument("--batch", type=int, default=256)
    parser.add_argument("--lr", type=float, default=0.001)
    parser.add_argument("--decay-every", type=int, default=6)
    parser.add_argument("--decay-factor", type=float, default=0.5)
    args = parser.parse_args()

    (x_train, y_train), (x_valid, y_valid), (x_test, y_test) = load_mnist(args.mnist)
    model = HybridBnnQCnn(seed=args.seed)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    best_valid = -1.0
    best_frozen: dict[str, np.ndarray] | None = None
    best_quantized_integer_mismatches = 0

    for epoch in range(args.epochs):
        order = model.rng.permutation(len(x_train))
        lr = args.lr * args.decay_factor ** (epoch // args.decay_every)
        for start in range(0, len(order), args.batch):
            index = order[start:start + args.batch]
            model.train_batch(x_train[index], y_train[index], lr)
        quantized_valid_prediction = model.predict(x_valid)
        valid = float((quantized_valid_prediction == y_valid).mean())
        print(f"epoch {epoch + 1:02d}: lr={lr:.6f}, validation={valid:.4%}", flush=True)
        if valid > best_valid:
            best_valid = valid
            best_frozen = model.frozen()
            integer_valid_prediction = integer_predict(x_valid, best_frozen)
            best_quantized_integer_mismatches = int((quantized_valid_prediction != integer_valid_prediction).sum())

    assert best_frozen is not None
    np.savez(args.out, **best_frozen)
    integer_test = integer_predict(x_test, best_frozen)
    test_accuracy = float((integer_test == y_test).mean())
    print(f"best validation={best_valid:.4%}")
    print(f"quantized-forward/frozen-integer validation mismatches={best_quantized_integer_mismatches}/{len(y_valid)}")
    print(f"held-out standard MNIST test={test_accuracy:.4%} ({int((integer_test == y_test).sum())}/{len(y_test)})")
    print(f"seed={args.seed}; architecture=BNN-3x3x1x4 -> uint3 -> pool -> int4-3x3x4x8 -> uint3 -> pool -> int4-dense-200x10")
    print(f"model={args.out}")


if __name__ == "__main__":
    main()
