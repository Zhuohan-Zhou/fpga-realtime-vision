"""Shared exact-integer reference for the EP4CE10 INT4 digit CNN.

The hardware contract is deliberately simple: all feature maps are unsigned
four-bit integers, all weights are signed four-bit integers, and each
convolution is followed by an arithmetic right shift, ReLU and saturation.
Training uses the same integer forward path with straight-through gradients.
"""

from __future__ import annotations

import gzip
import pickle
from dataclasses import dataclass
from pathlib import Path

import numpy as np


INPUT_BITS = 4
WEIGHT_BITS = 4
ACT_MAX = (1 << INPUT_BITS) - 1
WEIGHT_MIN = -(1 << (WEIGHT_BITS - 1))
WEIGHT_MAX = (1 << (WEIGHT_BITS - 1)) - 1
INPUT_SIZE = 56
CONV1_SIZE = INPUT_SIZE - 2
POOL1_SIZE = CONV1_SIZE // 2
CONV2_SIZE = POOL1_SIZE - 2
POOL2_SIZE = CONV2_SIZE // 2
FLAT_SIZE = 12 * POOL2_SIZE * POOL2_SIZE
ARCHITECTURE = (
    f"{INPUT_SIZE}x{INPUT_SIZE}x1 u4 -> conv3x3(8,s4) -> maxpool -> "
    f"conv3x3(12,s4) -> maxpool -> dense({FLAT_SIZE},10,s4)"
)


def resize_nearest(images: np.ndarray, size: int = INPUT_SIZE) -> np.ndarray:
    """Expand MNIST's 28x28 canvas to the FPGA's fixed input resolution.

    Nearest-neighbour expansion is deliberate: it preserves the foreground
    coverage convention exactly and introduces no floating-point filtering
    mismatch with the camera's integer 4x4 cells.
    """
    if images.shape[-2:] == (size, size):
        return images
    src_h, src_w = images.shape[-2:]
    y = np.floor(np.arange(size) * src_h / size).astype(np.intp)
    x = np.floor(np.arange(size) * src_w / size).astype(np.intp)
    return images[..., y, :][..., :, x]


def hardware_coverage_from_mnist(pixels: np.ndarray) -> np.ndarray:
    """Exact 4x4 camera coverage contract used by roi_coverage_56x56.v.

    A 56x56 feature is a 4x4 camera cell.  Its signed-dark pixel count is
    0..16; hardware and training both quantize it as q=min(15, count).
    MNIST foreground is bright, so its strength p represents round(16*p)
    dark camera pixels after polarity inversion.
    """
    dark_count = np.rint(np.clip(pixels, 0.0, 1.0) * 16.0).astype(np.int16)
    return np.minimum(ACT_MAX, dark_count).astype(np.int16)


def load_mnist_coverage(path: Path):
    with gzip.open(path, "rb") as file:
        train, valid, test = pickle.load(file, encoding="latin1")

    def prepare(split):
        pixels, labels = split
        expanded = resize_nearest(pixels.reshape(-1, 1, 28, 28))
        features = hardware_coverage_from_mnist(expanded)
        return features, labels.astype(np.int64)

    return prepare(train), prepare(valid), prepare(test)


def conv3_int(x: np.ndarray, w: np.ndarray) -> np.ndarray:
    """Valid 3x3 convolution using exact signed integer accumulation."""
    windows = np.lib.stride_tricks.sliding_window_view(x, (3, 3), axis=(2, 3))
    return np.einsum("nchwkl,ockl->nohw", windows, w, dtype=np.int32, optimize=True)


def pool2_int(x: np.ndarray) -> np.ndarray:
    return x[:, :, :x.shape[2] // 2 * 2, :x.shape[3] // 2 * 2].reshape(
        x.shape[0], x.shape[1], x.shape[2] // 2, 2, x.shape[3] // 2, 2
    ).max(axis=(3, 5))


def requantize(acc: np.ndarray, bias: np.ndarray, shift: int) -> np.ndarray:
    value = (acc + bias[None, :, None, None]) >> shift
    return np.clip(value, 0, ACT_MAX).astype(np.int16)


@dataclass
class Int4Model:
    w1: np.ndarray
    b1: np.ndarray
    w2: np.ndarray
    b2: np.ndarray
    wd: np.ndarray
    bd: np.ndarray
    shift1: int = 4
    shift2: int = 6

    def integer_logits(self, x: np.ndarray, return_cache: bool = False):
        c1 = conv3_int(x.astype(np.int16), self.w1.astype(np.int16))
        a1 = requantize(c1, self.b1.astype(np.int32), self.shift1)
        p1 = pool2_int(a1)
        c2 = conv3_int(p1, self.w2.astype(np.int16))
        a2 = requantize(c2, self.b2.astype(np.int32), self.shift2)
        p2 = pool2_int(a2)
        flat = p2.reshape(len(x), -1).astype(np.int32)
        logits = flat @ self.wd.astype(np.int32) + self.bd.astype(np.int32)
        if return_cache:
            return logits, (c1, a1, p1, c2, a2, p2, flat)
        return logits

    def predict(self, x: np.ndarray) -> np.ndarray:
        return self.integer_logits(x).argmax(axis=1)


def pool2_backward(dout: np.ndarray, source: np.ndarray) -> np.ndarray:
    h2, w2 = source.shape[2] // 2, source.shape[3] // 2
    block = source[:, :, :h2 * 2, :w2 * 2].reshape(
        source.shape[0], source.shape[1], h2, 2, w2, 2
    )
    winner = block == block.max(axis=(3, 5), keepdims=True)
    count = winner.sum(axis=(3, 5), keepdims=True)
    result = np.zeros_like(source, dtype=np.float32)
    result[:, :, :h2 * 2, :w2 * 2] = (winner * dout[:, :, :, None, :, None] / count).reshape(
        source.shape[0], source.shape[1], h2 * 2, w2 * 2
    )
    return result


class QatTrainer:
    """INT4 forward / STE backward trainer with Adam shadow parameters."""

    def __init__(self, seed: int, shift1: int = 4, shift2: int = 6):
        rng = np.random.default_rng(seed)
        self.seed, self.shift1, self.shift2 = seed, shift1, shift2
        self.w1 = rng.normal(0.0, 1.0, (8, 1, 3, 3)).astype(np.float32)
        self.w2 = rng.normal(0.0, 0.65, (12, 8, 3, 3)).astype(np.float32)
        self.wd = rng.normal(0.0, 0.35, (FLAT_SIZE, 10)).astype(np.float32)
        self.b1 = np.zeros(8, dtype=np.float32)
        self.b2 = np.zeros(12, dtype=np.float32)
        self.bd = np.zeros(10, dtype=np.float32)
        self.step = 0
        names = ("w1", "w2", "wd", "b1", "b2", "bd")
        self.m = {name: np.zeros_like(getattr(self, name)) for name in names}
        self.v = {name: np.zeros_like(getattr(self, name)) for name in names}

    def quant_model(self) -> Int4Model:
        return Int4Model(
            np.clip(np.rint(self.w1), WEIGHT_MIN, WEIGHT_MAX).astype(np.int8),
            np.rint(self.b1).astype(np.int32),
            np.clip(np.rint(self.w2), WEIGHT_MIN, WEIGHT_MAX).astype(np.int8),
            np.rint(self.b2).astype(np.int32),
            np.clip(np.rint(self.wd), WEIGHT_MIN, WEIGHT_MAX).astype(np.int8),
            np.rint(self.bd).astype(np.int32), self.shift1, self.shift2,
        )

    def adam(self, name: str, grad: np.ndarray, lr: float):
        self.m[name] = 0.9 * self.m[name] + 0.1 * grad
        self.v[name] = 0.999 * self.v[name] + 0.001 * grad * grad
        m_hat = self.m[name] / (1.0 - 0.9 ** self.step)
        v_hat = self.v[name] / (1.0 - 0.999 ** self.step)
        value = getattr(self, name) - lr * m_hat / (np.sqrt(v_hat) + 1e-8)
        if name.startswith("w"):
            value = np.clip(value, WEIGHT_MIN, WEIGHT_MAX)
        setattr(self, name, value.astype(np.float32))

    def train_batch(self, x: np.ndarray, labels: np.ndarray, lr: float) -> float:
        self.step += 1
        model = self.quant_model()
        logits, (c1, a1, p1, c2, a2, p2, flat) = model.integer_logits(x, return_cache=True)
        shifted = logits.astype(np.float32) - logits.max(axis=1, keepdims=True)
        probs = np.exp(shifted)
        probs /= probs.sum(axis=1, keepdims=True)
        probs[np.arange(len(labels)), labels] -= 1.0
        dlogits = probs / len(labels)

        grad_wd = flat.T @ dlogits
        grad_bd = dlogits.sum(axis=0)
        p2_h, p2_w = p2.shape[2:]
        dp2 = (dlogits @ model.wd.astype(np.float32).T).reshape(-1, 12, p2_h, p2_w)
        da2 = pool2_backward(dp2, a2)

        # STE: quantization is identity in range, while right-shift has 1/2^s gain.
        active2 = ((c2 + model.b2[None, :, None, None]) > 0) & (
            (c2 + model.b2[None, :, None, None]) < (ACT_MAX << self.shift2)
        )
        dpre2 = da2 * active2 / float(1 << self.shift2)
        p1_windows = np.lib.stride_tricks.sliding_window_view(p1, (3, 3), axis=(2, 3))
        grad_w2 = np.einsum("nohw,nchwkl->ockl", dpre2, p1_windows, optimize=True)
        grad_b2 = dpre2.sum(axis=(0, 2, 3))
        dp1 = np.zeros_like(p1, dtype=np.float32)
        for ky in range(3):
            for kx in range(3):
                dp1[:, :, ky:ky + dpre2.shape[2], kx:kx + dpre2.shape[3]] += np.einsum(
                    "nohw,oc->nchw", dpre2, model.w2[:, :, ky, kx], optimize=True
                )
        da1 = pool2_backward(dp1, a1)

        active1 = ((c1 + model.b1[None, :, None, None]) > 0) & (
            (c1 + model.b1[None, :, None, None]) < (ACT_MAX << self.shift1)
        )
        dpre1 = da1 * active1 / float(1 << self.shift1)
        x_windows = np.lib.stride_tricks.sliding_window_view(x, (3, 3), axis=(2, 3))
        grad_w1 = np.einsum("nohw,nchwkl->ockl", dpre1, x_windows, optimize=True)
        grad_b1 = dpre1.sum(axis=(0, 2, 3))

        self.adam("w1", grad_w1, lr)
        self.adam("b1", grad_b1, lr)
        self.adam("w2", grad_w2, lr)
        self.adam("b2", grad_b2, lr)
        self.adam("wd", grad_wd, lr)
        self.adam("bd", grad_bd, lr)
        return float((logits.argmax(axis=1) == labels).mean())

    def save(self, path: Path, epoch: int | None = None, validation: float | None = None):
        model = self.quant_model()
        payload = dict(w1=model.w1, b1=model.b1, w2=model.w2, b2=model.b2,
                       wd=model.wd, bd=model.bd, shift1=model.shift1, shift2=model.shift2,
                       seed=self.seed, architecture=ARCHITECTURE, input_size=INPUT_SIZE,
                       preprocessing=preprocessing_contract())
        if epoch is not None:
            payload["selected_epoch"] = epoch
        if validation is not None:
            payload["validation_accuracy"] = validation
        np.savez(path, **payload)


def accuracy(model: Int4Model, x: np.ndarray, labels: np.ndarray, batch: int = 256) -> float:
    correct = 0
    for start in range(0, len(x), batch):
        correct += (model.predict(x[start:start + batch]) == labels[start:start + batch]).sum()
    return correct / len(labels)


def preprocessing_contract() -> str:
    return "camera: 224x224 ROI -> 4x4 cells -> q=min(15,count(y8<thresh)); MNIST: 28x28 nearest-expanded to 56x56, count=round(16*foreground_strength)"
