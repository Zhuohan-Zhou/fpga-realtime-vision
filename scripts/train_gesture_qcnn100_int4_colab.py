"""Colab/GPU training for the 100x100 ten-class gesture W4A8 CNN.

Hardware contract inherited from qcnn_core.v:
binary 100x100x1 -> conv3x3(8,w4/a8) -> maxpool2 ->
conv3x3(12,w4/a8) -> maxpool2 -> dense(6348,10,w4).
Classes are ASL digits 0 through 9.
"""

from __future__ import annotations

import argparse
import json
import math
import random
import subprocess
from pathlib import Path

import cv2
import matplotlib.pyplot as plt
import numpy as np
import torch
import torch.nn.functional as F
from sklearn.metrics import (
    ConfusionMatrixDisplay, balanced_accuracy_score, classification_report, confusion_matrix,
)
from sklearn.model_selection import train_test_split
from torch import nn
from torch.utils.data import DataLoader, Dataset

SEED = 20260730
CLASS_NAMES = [str(i) for i in range(10)]
INPUT_SIZE = 100
C1_SIZE = INPUT_SIZE - 2
P1_SIZE = C1_SIZE // 2
C2_SIZE = P1_SIZE - 2
P2_SIZE = C2_SIZE // 2
FLAT_SIZE = 12 * P2_SIZE * P2_SIZE
WEIGHT_BITS, ACTIVATION_BITS = 4, 8
ACTIVATION_MAX = (1 << ACTIVATION_BITS) - 1
# Conv1 sees only nine binary terms, so any right shift would throw away
# information. Conv2 has 72 products and needs a modest power-of-two scale.
DEFAULT_SHIFT1, DEFAULT_SHIFT2 = 0, 3
DEFAULT_ACTIVATION_TARGET = 128
SKIN_CR_MIN, SKIN_CR_MAX = 133, 173
SKIN_CB_MIN, SKIN_CB_MAX = 77, 127


def conv3_int(x: np.ndarray, w: np.ndarray) -> np.ndarray:
    windows = np.lib.stride_tricks.sliding_window_view(x, (3, 3), axis=(2, 3))
    return np.einsum("nchwkl,ockl->nohw", windows, w, dtype=np.int32, optimize=True)


def pool2_int(x: np.ndarray) -> np.ndarray:
    h2, w2 = x.shape[2] // 2, x.shape[3] // 2
    return x[:, :, :h2 * 2, :w2 * 2].reshape(
        x.shape[0], x.shape[1], h2, 2, w2, 2
    ).max(axis=(3, 5))


class W4A8IntegerModel:
    """Exact integer reference: signed INT4 weights and UINT8 activations."""
    def __init__(
        self, w1, b1, w2, b2, wd, bd,
        shift1=DEFAULT_SHIFT1, shift2=DEFAULT_SHIFT2,
    ):
        self.w1, self.b1, self.w2, self.b2 = w1, b1, w2, b2
        self.wd, self.bd = wd, bd
        self.shift1, self.shift2 = shift1, shift2

    @staticmethod
    def requantize(acc, bias, shift):
        value = (acc + bias[None, :, None, None]) >> shift
        return np.clip(value, 0, ACTIVATION_MAX).astype(np.int16)

    def integer_logits(self, x):
        a1 = self.requantize(conv3_int(x.astype(np.int16), self.w1.astype(np.int16)), self.b1, self.shift1)
        p1 = pool2_int(a1)
        a2 = self.requantize(conv3_int(p1, self.w2.astype(np.int16)), self.b2, self.shift2)
        p2 = pool2_int(a2)
        return p2.reshape(len(x), -1).astype(np.int32) @ self.wd.astype(np.int32) + self.bd.astype(np.int32)

    def predict(self, x):
        return self.integer_logits(x).argmax(axis=1)


def seed_all() -> None:
    random.seed(SEED)
    np.random.seed(SEED)
    torch.manual_seed(SEED)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(SEED)


def ensure_dataset(root: Path) -> Path:
    dataset = root / "Dataset"
    if not dataset.is_dir():
        subprocess.run([
            "git", "clone", "--depth", "1",
            "https://github.com/ardamavi/Sign-Language-Digits-Dataset.git", str(root),
        ], check=True)
    return dataset


def preprocess(path: Path) -> np.ndarray:
    """Return the exact 100x100 one-bit silhouette expected by the FPGA."""
    bgr = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if bgr is None:
        raise ValueError(f"cannot read {path}")
    bgr = cv2.resize(bgr, (INPUT_SIZE, INPUT_SIZE), interpolation=cv2.INTER_LINEAR)
    ycrcb = cv2.cvtColor(bgr, cv2.COLOR_BGR2YCrCb)
    cr, cb = ycrcb[:, :, 1], ycrcb[:, :, 2]
    return (
        (cr >= SKIN_CR_MIN) & (cr <= SKIN_CR_MAX) &
        (cb >= SKIN_CB_MIN) & (cb <= SKIN_CB_MAX)
    ).astype(np.uint8)


def load_samples(dataset: Path) -> tuple[np.ndarray, np.ndarray]:
    by_class = {}
    for source in range(10):
        by_class[source] = sorted(
            p for p in (dataset / str(source)).iterdir()
            if p.suffix.lower() in {".jpg", ".jpeg", ".png", ".bmp"}
        )
        if not by_class[source]:
            raise RuntimeError(f"no images in {dataset / str(source)}")
    rng = random.Random(SEED)
    selected = [(p, label) for label in range(10) for p in by_class[label]]
    rng.shuffle(selected)
    return np.stack([preprocess(p) for p, _ in selected]), np.asarray([y for _, y in selected], np.int64)


def ste_round_clamp(x: torch.Tensor, low: int, high: int) -> torch.Tensor:
    q = torch.clamp(torch.round(x), low, high)
    return x + (q - x).detach()


def requantize(x: torch.Tensor, shift: int) -> torch.Tensor:
    scaled = x / float(1 << shift)
    rounded = scaled + (torch.floor(scaled) - scaled).detach()
    return torch.clamp(rounded, 0.0, float(ACTIVATION_MAX))


class GestureQCNN(nn.Module):
    def __init__(
        self,
        input_mean: float,
        shift1: int = DEFAULT_SHIFT1,
        shift2: int = DEFAULT_SHIFT2,
        activation_target: int = DEFAULT_ACTIVATION_TARGET,
    ):
        super().__init__()
        self.shift1 = int(shift1)
        self.shift2 = int(shift2)
        self.activation_target = int(activation_target)
        # Starting a QAT model from ordinary Xavier/low-variance floating
        # weights is fatal here: rounding makes the dense layer all zero,
        # equal logits then block every gradient flowing into the convolutions.
        # Start near actual {-1,0,+1} hardware codes, with small shadow noise
        # so Adam can move each weight across the next quantization boundary.
        def int4_start(shape, zero_probability=0.25, magnitude=1.0):
            code = torch.where(torch.rand(shape) < 0.5, -torch.ones(shape), torch.ones(shape))
            code[torch.rand(shape) < zero_probability] = 0.0
            return code * magnitude + (torch.rand(shape) - 0.5) * 0.30

        self.w1 = nn.Parameter(int4_start((8, 1, 3, 3), 0.15))
        # Keep every filter away from the zero clamp before calibration.
        w1_code = torch.round(self.w1.detach())
        self.b1 = nn.Parameter(
            self.activation_target * (1 << self.shift1)
            - float(input_mean) * w1_code.sum((1, 2, 3))
        )
        self.w2 = nn.Parameter(int4_start((12, 8, 3, 3), 0.25))
        w2_code = torch.round(self.w2.detach())
        self.b2 = nn.Parameter(
            self.activation_target * (1 << self.shift2)
            - self.activation_target * w2_code.sum((1, 2, 3))
        )
        self.wd = nn.Parameter(int4_start((10, FLAT_SIZE), 0.35))
        self.bd = nn.Parameter(torch.zeros(10))

    @torch.no_grad()
    def initialize_from_float(self, teacher):
        """Map learned floating filter shapes into useful INT4 code ranges."""
        def scaled(source, peak):
            value = source.detach()
            return value * (peak / max(float(value.abs().max()), 1e-9))
        # Use most of the signed INT4 code range. The wider UINT8 activations
        # now retain the resulting convolution variation instead of clipping it.
        self.w1.copy_(scaled(teacher.conv1.weight, 7.0))
        self.w2.copy_(scaled(teacher.conv2.weight, 7.0))
        self.wd.copy_(scaled(teacher.fc.weight, 7.0))

    @torch.no_grad()
    def calibrate_biases(self, x):
        """Centre post-shift activations in UINT8 using representative inputs."""
        w1 = torch.clamp(torch.round(self.w1), -8, 7)
        c1 = F.conv2d(x, w1, None)
        self.b1.copy_(torch.round(
            self.activation_target * (1 << self.shift1) - c1.mean((0, 2, 3))
        ))
        a1 = requantize(F.conv2d(x, w1, torch.round(self.b1)), self.shift1)
        p1 = F.max_pool2d(a1, 2)
        w2 = torch.clamp(torch.round(self.w2), -8, 7)
        c2 = F.conv2d(p1, w2, None)
        self.b2.copy_(torch.round(
            self.activation_target * (1 << self.shift2) - c2.mean((0, 2, 3))
        ))
        self.bd.zero_()

    def quantized(self):
        return (
            ste_round_clamp(self.w1, -8, 7), ste_round_clamp(self.b1, -(1 << 19), (1 << 19) - 1),
            ste_round_clamp(self.w2, -8, 7), ste_round_clamp(self.b2, -(1 << 19), (1 << 19) - 1),
            ste_round_clamp(self.wd, -8, 7), ste_round_clamp(self.bd, -(1 << 19), (1 << 19) - 1),
        )

    def forward(self, x):
        w1, b1, w2, b2, wd, bd = self.quantized()
        x = requantize(F.conv2d(x, w1, b1), self.shift1)
        x = F.max_pool2d(x, 2)
        x = requantize(F.conv2d(x, w2, b2), self.shift2)
        x = F.max_pool2d(x, 2)
        return F.linear(torch.flatten(x, 1), wd, bd)

    def integer_model(self) -> W4A8IntegerModel:
        def q(parameter, low, high, dtype):
            return torch.clamp(torch.round(parameter.detach().cpu()), low, high).to(dtype).numpy()
        return W4A8IntegerModel(
            q(self.w1, -8, 7, torch.int8), q(self.b1, -(1 << 19), (1 << 19) - 1, torch.int32),
            q(self.w2, -8, 7, torch.int8), q(self.b2, -(1 << 19), (1 << 19) - 1, torch.int32),
            q(self.wd, -8, 7, torch.int8).T, q(self.bd, -(1 << 19), (1 << 19) - 1, torch.int32),
            self.shift1, self.shift2,
        )

    @torch.no_grad()
    def clamp_shadows(self):
        self.w1.clamp_(-8.0, 7.0)
        self.w2.clamp_(-8.0, 7.0)
        self.wd.clamp_(-8.0, 7.0)

    @torch.no_grad()
    def quant_stats(self):
        stats = {}
        for name in ("w1", "w2", "wd"):
            value = torch.clamp(torch.round(getattr(self, name)), -8, 7)
            stats[name] = float((value != 0).float().mean())
        return stats

    @torch.no_grad()
    def activation_stats(self, x):
        w1, b1, w2, b2, _, _ = self.quantized()
        a1 = requantize(F.conv2d(x, w1, b1), self.shift1)
        p1 = F.max_pool2d(a1, 2)
        a2 = requantize(F.conv2d(p1, w2, b2), self.shift2)

        def stats(value):
            return {
                "zero_fraction": float((value == 0).float().mean()),
                "saturation_fraction": float((value == ACTIVATION_MAX).float().mean()),
                "mean": float(value.mean()),
                "std": float(value.std()),
                "min": float(value.min()),
                "max": float(value.max()),
            }

        return {"a1": stats(a1), "a2": stats(a2)}


class FloatGestureCNN(nn.Module):
    """Same topology, used only to measure the dataset/architecture ceiling."""
    def __init__(self):
        super().__init__()
        self.conv1 = nn.Conv2d(1, 8, 3)
        self.conv2 = nn.Conv2d(8, 12, 3)
        self.fc = nn.Linear(FLAT_SIZE, 10)

    def forward(self, x):
        x = F.max_pool2d(F.relu(self.conv1(x)), 2)
        x = F.max_pool2d(F.relu(self.conv2(x)), 2)
        return self.fc(torch.flatten(x, 1))


@torch.no_grad()
def infer(model, loader, device):
    model.eval()
    pred, truth = [], []
    for x, y in loader:
        pred.append(model(x.to(device)).argmax(1).cpu().numpy())
        truth.append(y.numpy())
    return np.concatenate(pred), np.concatenate(truth)


def normalized_logits(logits: torch.Tensor) -> torch.Tensor:
    centered = logits - logits.mean(dim=1, keepdim=True)
    return centered / (centered.std(dim=1, keepdim=True, unbiased=False) + 1e-5)


def integer_predict_batched(model, images, indices, batch_size=64):
    predictions = []
    indices = np.asarray(indices)
    for start in range(0, len(indices), batch_size):
        batch_indices = indices[start:start + batch_size]
        predictions.append(model.predict(images[batch_indices, None].astype(np.int16)))
    return np.concatenate(predictions)


class GestureDataset(Dataset):
    def __init__(self, images, labels, indices, augment=False):
        self.images, self.labels, self.indices = images, labels, np.asarray(indices)
        self.augment = augment

    def __len__(self):
        return len(self.indices)

    def __getitem__(self, item):
        index = int(self.indices[item])
        image = self.images[index]
        if self.augment:
            matrix = cv2.getRotationMatrix2D(
                (49.5, 49.5), random.uniform(-10.0, 10.0), random.uniform(0.92, 1.08)
            )
            matrix[:, 2] += (random.randint(-5, 5), random.randint(-5, 5))
            image = cv2.warpAffine(
                image, matrix, (INPUT_SIZE, INPUT_SIZE), flags=cv2.INTER_NEAREST,
                borderMode=cv2.BORDER_CONSTANT, borderValue=0,
            )
        return torch.from_numpy(image.copy()).float().unsqueeze(0), int(self.labels[index])


def loader(images, labels, indices, batch, shuffle=False, augment=False):
    return DataLoader(
        GestureDataset(images, labels, indices, augment), batch_size=batch, shuffle=shuffle
    )


def save_preview(images, labels, path):
    fig, axes = plt.subplots(2, 10, figsize=(18, 4))
    for label in range(10):
        for row, index in enumerate(np.flatnonzero(labels == label)[:2]):
            axes[row, label].imshow(images[index], cmap="gray", vmin=0, vmax=1)
            axes[row, label].set_title(CLASS_NAMES[label])
            axes[row, label].axis("off")
    fig.tight_layout()
    fig.savefig(path, dpi=160)
    plt.close(fig)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dataset", type=Path, default=Path("/content/Sign-Language-Digits-Dataset"))
    parser.add_argument("--out", type=Path, default=Path("/content/gesture_qcnn100_w4a8_results"))
    parser.add_argument("--epochs", type=int, default=100)
    parser.add_argument("--float-epochs", type=int, default=40)
    parser.add_argument("--batch", type=int, default=64)
    parser.add_argument("--lr", type=float, default=0.0015)
    parser.add_argument("--shift1", type=int, default=DEFAULT_SHIFT1)
    parser.add_argument("--shift2", type=int, default=DEFAULT_SHIFT2)
    parser.add_argument("--activation-target", type=int, default=DEFAULT_ACTIVATION_TARGET)
    parser.add_argument("--kd-weight", type=float, default=0.25)
    parser.add_argument("--teacher-checkpoint", type=Path)
    parser.add_argument("--warm-start", type=Path)
    args = parser.parse_args()
    if min(args.shift1, args.shift2) < 0:
        raise ValueError("hardware shifts must be non-negative")
    if not 1 <= args.activation_target < ACTIVATION_MAX:
        raise ValueError(f"activation target must be in 1..{ACTIVATION_MAX - 1}")
    seed_all()
    args.out.mkdir(parents=True, exist_ok=True)
    images, labels = load_samples(ensure_dataset(args.dataset))
    save_preview(images, labels, args.out / "input_binary_preview.png")

    index = np.arange(len(labels))
    train, test = train_test_split(index, test_size=0.20, random_state=SEED, stratify=labels)
    train, valid = train_test_split(train, test_size=0.20, random_state=SEED, stratify=labels[train])
    train_loader = loader(images, labels, train, args.batch, True, True)
    valid_loader = loader(images, labels, valid, 256)
    test_loader = loader(images, labels, test, 256)
    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    print(f"device={device}; samples={len(labels)}; split={len(train)}/{len(valid)}/{len(test)}")
    train_counts = np.bincount(labels[train], minlength=10)
    class_weights = torch.tensor(
        len(train) / (10.0 * train_counts), dtype=torch.float32, device=device
    )
    print("training class counts:", train_counts.tolist())
    print("cross-entropy class weights:", class_weights.cpu().numpy().round(3).tolist())

    # Phase 1: establish the accuracy ceiling without quantization. If this
    # model is weak, changing INT4 arithmetic cannot rescue the dataset/input.
    teacher = FloatGestureCNN().to(device)
    teacher_output = args.out / "gesture_float_teacher.pt"
    if args.teacher_checkpoint is not None:
        if not args.teacher_checkpoint.is_file():
            raise FileNotFoundError(f"teacher checkpoint not found: {args.teacher_checkpoint}")
        teacher.load_state_dict(torch.load(
            args.teacher_checkpoint, map_location=device, weights_only=True
        ))
        pred, truth = infer(teacher, valid_loader, device)
        teacher_best = float((pred == truth).mean())
        torch.save(teacher.state_dict(), teacher_output)
        print(f"phase 1: reused floating-point teacher; validation={teacher_best:.2%}")
    else:
        teacher_opt = torch.optim.Adam(teacher.parameters(), lr=0.001, weight_decay=1e-4)
        teacher_best = -1.0
        print("phase 1: floating-point baseline with the identical 8/12 topology")
        for epoch in range(1, args.float_epochs + 1):
            teacher.train()
            for x, y in train_loader:
                x, y = x.to(device), y.to(device)
                teacher_opt.zero_grad(set_to_none=True)
                loss = F.cross_entropy(teacher(x), y, weight=class_weights)
                loss.backward()
                teacher_opt.step()
            pred, truth = infer(teacher, valid_loader, device)
            value = float((pred == truth).mean())
            print(f"float epoch {epoch:02d}: validation={value:.2%}")
            if value > teacher_best:
                teacher_best = value
                torch.save(teacher.state_dict(), teacher_output)
        teacher.load_state_dict(torch.load(
            teacher_output, map_location=device, weights_only=True
        ))
    float_pred, float_truth = infer(teacher, test_loader, device)
    float_test_accuracy = float((float_pred == float_truth).mean())
    print(f"float ceiling: validation={teacher_best:.2%}, test={float_test_accuracy:.2%}")

    # Phase 2: keep signed INT4 weights but retain convolution detail in UINT8
    # activations. Biases are calibrated with representative training inputs.
    model = GestureQCNN(
        input_mean=float(images[train].mean()),
        shift1=args.shift1,
        shift2=args.shift2,
        activation_target=args.activation_target,
    ).to(device)
    if args.warm_start is not None:
        if not args.warm_start.is_file():
            raise FileNotFoundError(f"W4A8 warm-start checkpoint not found: {args.warm_start}")
        model.load_state_dict(torch.load(
            args.warm_start, map_location=device, weights_only=True
        ))
        print(f"phase 2: reused quantized shadow weights from {args.warm_start.name}")
    else:
        model.initialize_from_float(teacher)
    probe_indices = train[:min(256, len(train))]
    probe_x = torch.from_numpy(images[probe_indices, None].copy()).float().to(device)
    model.calibrate_biases(probe_x)
    # Weight decay pulled the previous dense codes into only -4..2. For an
    # already tiny INT4 codebook, shrinking weights wastes useful levels.
    optimizer = torch.optim.Adam(model.parameters(), lr=args.lr, weight_decay=0.0)
    scheduler = torch.optim.lr_scheduler.ReduceLROnPlateau(
        optimizer, mode="max", patience=8, factor=0.5
    )
    best = -1.0
    print("phase 2: exact W4A8 quantization-aware fine-tuning")
    print(
        "architecture=binary 100x100x1 -> conv3x3(8,w4/a8) -> pool -> "
        "conv3x3(12,w4/a8) -> pool -> dense(6348,10,w4); "
        f"shifts={model.shift1}/{model.shift2}"
    )
    initial_activations = model.activation_stats(probe_x)
    print("initial activation stats:", initial_activations)
    if initial_activations["a2"]["zero_fraction"] > 0.99:
        raise RuntimeError(
            "second convolution collapsed before training; do not continue with an all-zero feature map"
        )
    if max(
        initial_activations["a1"]["saturation_fraction"],
        initial_activations["a2"]["saturation_fraction"],
    ) > 0.10:
        print("WARNING: more than 10% of an activation layer is saturated; increase its shift")

    with torch.no_grad():
        initial_logit_std = max(float(model(probe_x).std()), 1.0)
    logit_divisor = float(1 << max(0, math.ceil(math.log2(initial_logit_std / 4.0))))
    print(
        f"training-only logit divisor={logit_divisor:g} "
        "(argmax and exported integer hardware are unchanged)"
    )
    teacher.eval()
    for epoch in range(1, args.epochs + 1):
        model.train()
        running = 0.0
        for x, y in train_loader:
            x, y = x.to(device), y.to(device)
            optimizer.zero_grad(set_to_none=True)
            student_logits = model(x)
            with torch.no_grad():
                teacher_logits = teacher(x)
            classification_loss = F.cross_entropy(
                student_logits / logit_divisor, y, weight=class_weights
            )
            distillation_loss = F.smooth_l1_loss(
                normalized_logits(student_logits), normalized_logits(teacher_logits)
            )
            loss = classification_loss + args.kd_weight * distillation_loss
            loss.backward()
            optimizer.step()
            model.clamp_shadows()
            running += float(loss) * len(y)
        pred, truth = infer(model, valid_loader, device)
        accuracy = float((pred == truth).mean())
        scheduler.step(accuracy)
        nonzero = model.quant_stats()
        print(
            f"epoch {epoch:02d}: loss={running/len(train):.4f}, validation={accuracy:.2%}, "
            f"nonzero(w1/w2/wd)={nonzero['w1']:.1%}/{nonzero['w2']:.1%}/{nonzero['wd']:.1%}"
        )
        if accuracy > best:
            best = accuracy
            torch.save(model.state_dict(), args.out / "gesture_qcnn100_w4a8_shadow.pt")

    model.load_state_dict(torch.load(
        args.out / "gesture_qcnn100_w4a8_shadow.pt", map_location=device, weights_only=True
    ))
    torch_pred, _ = infer(model, test_loader, device)
    integer = model.integer_model()
    integer_train_pred = integer_predict_batched(integer, images, train)
    integer_valid_pred = integer_predict_batched(integer, images, valid)
    integer_pred = integer_predict_batched(integer, images, test)
    exact = np.array_equal(torch_pred, integer_pred)
    training_accuracy = float((integer_train_pred == labels[train]).mean())
    validation_accuracy = float((integer_valid_pred == labels[valid]).mean())
    accuracy = float((integer_pred == labels[test]).mean())
    balanced_accuracy = float(balanced_accuracy_score(labels[test], integer_pred))
    final_activations = model.activation_stats(probe_x)
    matrix = confusion_matrix(labels[test], integer_pred, labels=np.arange(10))
    ConfusionMatrixDisplay(matrix, display_labels=CLASS_NAMES).plot(cmap="Blues", values_format="d")
    plt.tight_layout(); plt.savefig(args.out / "confusion_matrix.png", dpi=180); plt.close()
    report = classification_report(
        labels[test], integer_pred, target_names=CLASS_NAMES, digits=4, zero_division=0
    )
    np.savez(
        args.out / "gesture_qcnn100_w4a8.npz", w1=integer.w1, b1=integer.b1,
        w2=integer.w2, b2=integer.b2, wd=integer.wd, bd=integer.bd,
        shift1=integer.shift1, shift2=integer.shift2,
        weight_bits=WEIGHT_BITS, activation_bits=ACTIVATION_BITS,
        activation_max=ACTIVATION_MAX, input_size=INPUT_SIZE, classes=10,
    )
    sample = test[:24]
    np.savez(
        args.out / "rtl_test_vectors.npz",
        images=images[sample],
        labels=labels[sample],
        predictions=integer.predict(images[sample, None]),
    )
    summary = {
        "optimization_round": 2,
        "architecture": (
            "binary 100x100x1 -> conv3x3(8,w4/a8) -> pool2 -> "
            "conv3x3(12,w4/a8) -> pool2 -> dense(6348,10,w4)"
        ),
        "input_contract": "100x100 binary YCrCb skin silhouette, foreground=1 background=0",
        "quantization": {
            "weight_bits": WEIGHT_BITS,
            "activation_bits": ACTIVATION_BITS,
            "activation_range": [0, ACTIVATION_MAX],
            "shift1": integer.shift1,
            "shift2": integer.shift2,
            "activation_target": model.activation_target,
            "rounding": "floor/arithmetic-right-shift",
        },
        "recommended_accumulator_bits": {"conv1": 16, "conv2": 20, "dense": 26},
        "training_only_logit_divisor": logit_divisor,
        "knowledge_distillation_weight": args.kd_weight,
        "teacher_checkpoint_reused": args.teacher_checkpoint is not None,
        "quantized_checkpoint_reused": args.warm_start is not None,
        "final_weight_nonzero_fraction": model.quant_stats(),
        "initial_activation_stats": initial_activations,
        "final_activation_stats": final_activations,
        "classes": CLASS_NAMES,
        "float_validation_accuracy": teacher_best,
        "float_test_accuracy": float_test_accuracy,
        "best_validation_accuracy": best,
        "integer_train_accuracy": training_accuracy,
        "integer_validation_accuracy": validation_accuracy,
        "integer_test_accuracy": accuracy,
        "integer_test_balanced_accuracy": balanced_accuracy,
        "torch_numpy_exact_labels": bool(exact),
        "classification_report": report,
    }
    (args.out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(
        f"integer train={training_accuracy:.2%}; validation={validation_accuracy:.2%}; "
        f"exact W4A8 test={accuracy:.2%}; "
        f"balanced={balanced_accuracy:.2%}; torch/numpy labels exact={exact}"
    )
    print("final activation stats:", final_activations)
    print(report)


if __name__ == "__main__":
    main()
