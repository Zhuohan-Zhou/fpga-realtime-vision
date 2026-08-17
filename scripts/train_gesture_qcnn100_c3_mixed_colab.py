"""Self-contained Colab training for the normalized 100x100 gesture CNN.

Hardware-oriented contract:
  YCrCb binary mask -> bbox normalize/pad/nearest resize -> 100x100x1 ->
  conv3x3(8,W8/A8) -> pool2 -> conv3x3(12,W8/A8) -> pool2 ->
  conv3x3(16,W8/A8) -> pool2 -> dense(1600,10,W4).

The script trains a floating teacher first, then performs exact integer QAT and
exports an NPZ plus RTL vectors.  It is also embedded verbatim in the matching
notebook, so the notebook requires no local file upload.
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
    ConfusionMatrixDisplay,
    balanced_accuracy_score,
    classification_report,
    confusion_matrix,
)
from sklearn.model_selection import train_test_split
from torch import nn
from torch.utils.data import DataLoader, Dataset


SEED = 20260804
CLASS_NAMES = [str(i) for i in range(10)]
HARD_CLASSES = (2, 4, 8, 9)
INPUT_SIZE = 100
NORMALIZE_PADDING_PERCENT = 12
SKIN_CR_MIN, SKIN_CR_MAX = 133, 173
SKIN_CB_MIN, SKIN_CB_MAX = 77, 127

C1_CHANNELS, C2_CHANNELS, C3_CHANNELS = 8, 12, 16
C1_SIZE = INPUT_SIZE - 2
P1_SIZE = C1_SIZE // 2
C2_SIZE = P1_SIZE - 2
P2_SIZE = C2_SIZE // 2
C3_SIZE = P2_SIZE - 2
P3_SIZE = C3_SIZE // 2
FLAT_SIZE = C3_CHANNELS * P3_SIZE * P3_SIZE

CONV_WEIGHT_BITS = 8
DENSE_WEIGHT_BITS = 4
ACTIVATION_BITS = 8
ACTIVATION_MAX = (1 << ACTIVATION_BITS) - 1
CONV_MIN, CONV_MAX = -(1 << (CONV_WEIGHT_BITS - 1)), (1 << (CONV_WEIGHT_BITS - 1)) - 1
DENSE_MIN, DENSE_MAX = -(1 << (DENSE_WEIGHT_BITS - 1)), (1 << (DENSE_WEIGHT_BITS - 1)) - 1
BIAS_MIN, BIAS_MAX = -(1 << 30), (1 << 30) - 1
ACTIVATION_TARGET = 128


def seed_all() -> None:
    random.seed(SEED)
    np.random.seed(SEED)
    torch.manual_seed(SEED)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(SEED)


def ensure_dataset(root: Path) -> Path:
    dataset = root / "Dataset"
    if not dataset.is_dir():
        subprocess.run(
            [
                "git",
                "clone",
                "--depth",
                "1",
                "https://github.com/ardamavi/Sign-Language-Digits-Dataset.git",
                str(root),
            ],
            check=True,
        )
    return dataset


def normalize_binary_mask(mask: np.ndarray) -> np.ndarray:
    """FPGA-reproducible bbox normalization using integer geometry only."""
    mask = (mask != 0).astype(np.uint8)
    ys, xs = np.nonzero(mask)
    if len(xs) < 16:
        return np.zeros((INPUT_SIZE, INPUT_SIZE), dtype=np.uint8)

    xmin, xmax = int(xs.min()), int(xs.max())
    ymin, ymax = int(ys.min()), int(ys.max())
    width, height = xmax - xmin + 1, ymax - ymin + 1
    span = max(width, height)
    # ceil(span * 12 / 100), expressed exactly as integer hardware arithmetic.
    pad = (span * NORMALIZE_PADDING_PERCENT + 99) // 100
    side = span + 2 * pad
    canvas = np.zeros((side, side), dtype=np.uint8)
    dst_x = pad + (span - width) // 2
    dst_y = pad + (span - height) // 2
    canvas[dst_y:dst_y + height, dst_x:dst_x + width] = mask[ymin:ymax + 1, xmin:xmax + 1]
    return cv2.resize(canvas, (INPUT_SIZE, INPUT_SIZE), interpolation=cv2.INTER_NEAREST)


def preprocess(path: Path) -> np.ndarray:
    bgr = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if bgr is None:
        raise ValueError(f"cannot read {path}")
    ycrcb = cv2.cvtColor(bgr, cv2.COLOR_BGR2YCrCb)
    cr, cb = ycrcb[:, :, 1], ycrcb[:, :, 2]
    mask = (
        (cr >= SKIN_CR_MIN)
        & (cr <= SKIN_CR_MAX)
        & (cb >= SKIN_CB_MIN)
        & (cb <= SKIN_CB_MAX)
    ).astype(np.uint8)
    return normalize_binary_mask(mask)


def load_samples(dataset: Path) -> tuple[np.ndarray, np.ndarray]:
    selected = []
    for label in range(10):
        paths = sorted(
            path
            for path in (dataset / str(label)).iterdir()
            if path.suffix.lower() in {".jpg", ".jpeg", ".png", ".bmp"}
        )
        if not paths:
            raise RuntimeError(f"no images in {dataset / str(label)}")
        selected.extend((path, label) for path in paths)
    random.Random(SEED).shuffle(selected)
    images = np.stack([preprocess(path) for path, _ in selected])
    labels = np.asarray([label for _, label in selected], dtype=np.int64)
    return images, labels


def conv3_int(x: np.ndarray, weights: np.ndarray) -> np.ndarray:
    # NumPy's optimized einsum may otherwise select an INT16 accumulation
    # kernel even when dtype=int32 is requested. Conv2/Conv3 legitimately
    # exceed 32767, so cast both operands before the contraction.
    windows = np.lib.stride_tricks.sliding_window_view(
        x, (3, 3), axis=(2, 3)
    ).astype(np.int32, copy=False)
    weights = weights.astype(np.int32, copy=False)
    return np.einsum(
        "nchwkl,ockl->nohw", windows, weights, dtype=np.int32, optimize=True
    )


def pool2_int(x: np.ndarray) -> np.ndarray:
    height, width = (x.shape[2] // 2) * 2, (x.shape[3] // 2) * 2
    return x[:, :, :height, :width].reshape(
        x.shape[0], x.shape[1], height // 2, 2, width // 2, 2
    ).max(axis=(3, 5))


class MixedIntegerModel:
    """Exact NumPy reference for W8/W8/W8 convolution and W4 dense."""

    def __init__(self, weights, biases, dense_weight, dense_bias, shifts):
        self.weights = weights
        self.biases = biases
        self.dense_weight = dense_weight
        self.dense_bias = dense_bias
        self.shifts = tuple(int(value) for value in shifts)

    @staticmethod
    def requantize(accumulator, bias, shift):
        value = (accumulator + bias[None, :, None, None]) >> shift
        return np.clip(value, 0, ACTIVATION_MAX).astype(np.int16)

    def integer_logits(self, x):
        value = x.astype(np.int16)
        for weight, bias, shift in zip(self.weights, self.biases, self.shifts):
            value = self.requantize(
                conv3_int(value, weight.astype(np.int16)), bias, shift
            )
            value = pool2_int(value)
        flat = value.reshape(len(value), -1).astype(np.int32)
        return flat @ self.dense_weight.astype(np.int32) + self.dense_bias.astype(np.int32)

    def predict(self, x):
        return self.integer_logits(x).argmax(axis=1)


def ste_round_clamp(value: torch.Tensor, low: int, high: int) -> torch.Tensor:
    quantized = torch.clamp(torch.round(value), low, high)
    return value + (quantized - value).detach()


def requantize(value: torch.Tensor, shift: int) -> torch.Tensor:
    scaled = value / float(1 << shift)
    floored = scaled + (torch.floor(scaled) - scaled).detach()
    return torch.clamp(floored, 0.0, float(ACTIVATION_MAX))


def select_shift(accumulator: torch.Tensor, target: int = ACTIVATION_TARGET) -> int:
    """Choose one hardware shift with <=~0.2% calibration-tail clipping."""
    channel_mean = accumulator.mean((0, 2, 3), keepdim=True)
    centered = accumulator - channel_mean
    # Sample every fourth spatial value to keep calibration memory bounded.
    sampled = centered[:, :, ::2, ::2].permute(1, 0, 2, 3).reshape(centered.shape[1], -1)
    low = torch.quantile(sampled.float(), 0.001, dim=1).min().item()
    high = torch.quantile(sampled.float(), 0.999, dim=1).max().item()
    available_low = max(target - 4, 1)
    available_high = max(ACTIVATION_MAX - target - 4, 1)
    required_scale = max((-low) / available_low, high / available_high, 1.0)
    return max(0, int(math.ceil(math.log2(required_scale))))


def quantized_start(shape, low, high, zero_probability=0.2):
    magnitude = min(8.0, float(high))
    code = torch.where(torch.rand(shape) < 0.5, -torch.ones(shape), torch.ones(shape))
    code[torch.rand(shape) < zero_probability] = 0.0
    return code * magnitude + (torch.rand(shape) - 0.5) * 0.3


class MixedGestureQCNN(nn.Module):
    def __init__(self):
        super().__init__()
        self.w1 = nn.Parameter(quantized_start((8, 1, 3, 3), CONV_MIN, CONV_MAX, 0.10))
        self.w2 = nn.Parameter(quantized_start((12, 8, 3, 3), CONV_MIN, CONV_MAX, 0.15))
        self.w3 = nn.Parameter(quantized_start((16, 12, 3, 3), CONV_MIN, CONV_MAX, 0.15))
        self.wd = nn.Parameter(quantized_start((10, FLAT_SIZE), DENSE_MIN, DENSE_MAX, 0.30))
        self.b1 = nn.Parameter(torch.zeros(8))
        self.b2 = nn.Parameter(torch.zeros(12))
        self.b3 = nn.Parameter(torch.zeros(16))
        self.bd = nn.Parameter(torch.zeros(10))
        self.shifts = [0, 0, 0]

    @staticmethod
    def scale_to_codes(source: torch.Tensor, peak: float) -> torch.Tensor:
        return source.detach() * (peak / max(float(source.detach().abs().max()), 1e-9))

    @torch.no_grad()
    def initialize_from_float(self, teacher):
        self.w1.copy_(self.scale_to_codes(teacher.conv1.weight, float(CONV_MAX)))
        self.w2.copy_(self.scale_to_codes(teacher.conv2.weight, float(CONV_MAX)))
        self.w3.copy_(self.scale_to_codes(teacher.conv3.weight, float(CONV_MAX)))
        self.wd.copy_(self.scale_to_codes(teacher.fc.weight, float(DENSE_MAX)))

    @torch.no_grad()
    def calibrate_shifts_and_biases(self, x):
        value = x
        for index, (weight_parameter, bias_parameter) in enumerate(
            ((self.w1, self.b1), (self.w2, self.b2), (self.w3, self.b3))
        ):
            weight = torch.clamp(torch.round(weight_parameter), CONV_MIN, CONV_MAX)
            accumulator = F.conv2d(value, weight, None)
            shift = select_shift(accumulator)
            mean = accumulator.mean((0, 2, 3))
            bias_parameter.copy_(torch.round(ACTIVATION_TARGET * (1 << shift) - mean))
            self.shifts[index] = shift
            value = requantize(F.conv2d(value, weight, torch.round(bias_parameter)), shift)
            value = F.max_pool2d(value, 2)
        self.bd.zero_()

    def quantized(self):
        return (
            ste_round_clamp(self.w1, CONV_MIN, CONV_MAX),
            ste_round_clamp(self.b1, BIAS_MIN, BIAS_MAX),
            ste_round_clamp(self.w2, CONV_MIN, CONV_MAX),
            ste_round_clamp(self.b2, BIAS_MIN, BIAS_MAX),
            ste_round_clamp(self.w3, CONV_MIN, CONV_MAX),
            ste_round_clamp(self.b3, BIAS_MIN, BIAS_MAX),
            ste_round_clamp(self.wd, DENSE_MIN, DENSE_MAX),
            ste_round_clamp(self.bd, BIAS_MIN, BIAS_MAX),
        )

    def forward(self, x):
        w1, b1, w2, b2, w3, b3, wd, bd = self.quantized()
        x = F.max_pool2d(requantize(F.conv2d(x, w1, b1), self.shifts[0]), 2)
        x = F.max_pool2d(requantize(F.conv2d(x, w2, b2), self.shifts[1]), 2)
        x = F.max_pool2d(requantize(F.conv2d(x, w3, b3), self.shifts[2]), 2)
        return F.linear(torch.flatten(x, 1), wd, bd)

    @torch.no_grad()
    def clamp_shadows(self):
        self.w1.clamp_(CONV_MIN, CONV_MAX)
        self.w2.clamp_(CONV_MIN, CONV_MAX)
        self.w3.clamp_(CONV_MIN, CONV_MAX)
        self.wd.clamp_(DENSE_MIN, DENSE_MAX)

    @torch.no_grad()
    def integer_model(self) -> MixedIntegerModel:
        def export(parameter, low, high, dtype):
            return torch.clamp(torch.round(parameter.detach().cpu()), low, high).to(dtype).numpy()

        return MixedIntegerModel(
            weights=[
                export(self.w1, CONV_MIN, CONV_MAX, torch.int8),
                export(self.w2, CONV_MIN, CONV_MAX, torch.int8),
                export(self.w3, CONV_MIN, CONV_MAX, torch.int8),
            ],
            biases=[
                export(self.b1, BIAS_MIN, BIAS_MAX, torch.int32),
                export(self.b2, BIAS_MIN, BIAS_MAX, torch.int32),
                export(self.b3, BIAS_MIN, BIAS_MAX, torch.int32),
            ],
            dense_weight=export(self.wd, DENSE_MIN, DENSE_MAX, torch.int8).T,
            dense_bias=export(self.bd, BIAS_MIN, BIAS_MAX, torch.int32),
            shifts=self.shifts,
        )

    @torch.no_grad()
    def quant_stats(self):
        result = {}
        for name, low, high in (
            ("w1", CONV_MIN, CONV_MAX),
            ("w2", CONV_MIN, CONV_MAX),
            ("w3", CONV_MIN, CONV_MAX),
            ("wd", DENSE_MIN, DENSE_MAX),
        ):
            value = torch.clamp(torch.round(getattr(self, name)), low, high)
            result[name] = {
                "nonzero_fraction": float((value != 0).float().mean()),
                "min": int(value.min()),
                "max": int(value.max()),
            }
        return result

    @torch.no_grad()
    def activation_stats(self, x):
        w1, b1, w2, b2, w3, b3, _, _ = self.quantized()
        values = []
        x = requantize(F.conv2d(x, w1, b1), self.shifts[0]); values.append(x)
        x = F.max_pool2d(x, 2)
        x = requantize(F.conv2d(x, w2, b2), self.shifts[1]); values.append(x)
        x = F.max_pool2d(x, 2)
        x = requantize(F.conv2d(x, w3, b3), self.shifts[2]); values.append(x)

        def describe(value):
            return {
                "zero_fraction": float((value == 0).float().mean()),
                "saturation_fraction": float((value == ACTIVATION_MAX).float().mean()),
                "mean": float(value.mean()),
                "std": float(value.std()),
                "min": float(value.min()),
                "max": float(value.max()),
            }

        return {f"a{index + 1}": describe(value) for index, value in enumerate(values)}


class FloatGestureCNN(nn.Module):
    def __init__(self):
        super().__init__()
        self.conv1 = nn.Conv2d(1, 8, 3)
        self.conv2 = nn.Conv2d(8, 12, 3)
        self.conv3 = nn.Conv2d(12, 16, 3)
        self.fc = nn.Linear(FLAT_SIZE, 10)

    def forward(self, x):
        x = F.max_pool2d(F.relu(self.conv1(x)), 2)
        x = F.max_pool2d(F.relu(self.conv2(x)), 2)
        x = F.max_pool2d(F.relu(self.conv3(x)), 2)
        return self.fc(torch.flatten(x, 1))


class GestureDataset(Dataset):
    def __init__(self, images, labels, indices, augment=False):
        self.images = images
        self.labels = labels
        self.indices = np.asarray(indices)
        self.augment = augment

    def __len__(self):
        return len(self.indices)

    def __getitem__(self, item):
        index = int(self.indices[item])
        image = self.images[index].copy()
        if self.augment:
            matrix = cv2.getRotationMatrix2D(
                (49.5, 49.5), random.uniform(-13.0, 13.0), random.uniform(0.86, 1.14)
            )
            matrix[:, 2] += (random.randint(-8, 8), random.randint(-8, 8))
            image = cv2.warpAffine(
                image,
                matrix,
                (INPUT_SIZE, INPUT_SIZE),
                flags=cv2.INTER_NEAREST,
                borderMode=cv2.BORDER_CONSTANT,
                borderValue=0,
            )
            morphology = random.random()
            if morphology < 0.10:
                image = cv2.erode(image, np.ones((3, 3), np.uint8), iterations=1)
            elif morphology < 0.20:
                image = cv2.dilate(image, np.ones((3, 3), np.uint8), iterations=1)
        return torch.from_numpy(image).float().unsqueeze(0), int(self.labels[index])


def make_loader(images, labels, indices, batch, shuffle=False, augment=False):
    return DataLoader(
        GestureDataset(images, labels, indices, augment=augment),
        batch_size=batch,
        shuffle=shuffle,
        num_workers=2,
        pin_memory=torch.cuda.is_available(),
    )


@torch.no_grad()
def infer(model, data_loader, device):
    model.eval()
    predictions, truth = [], []
    for x, y in data_loader:
        predictions.append(model(x.to(device, non_blocking=True)).argmax(1).cpu().numpy())
        truth.append(y.numpy())
    return np.concatenate(predictions), np.concatenate(truth)


def normalized_logits(logits):
    centered = logits - logits.mean(dim=1, keepdim=True)
    return centered / (centered.std(dim=1, keepdim=True, unbiased=False) + 1e-5)


def integer_predict_batched(model, images, indices, batch_size=64):
    indices = np.asarray(indices)
    predictions = []
    for start in range(0, len(indices), batch_size):
        chosen = indices[start:start + batch_size]
        predictions.append(model.predict(images[chosen, None]))
    return np.concatenate(predictions)


def save_preview(images, labels, path):
    fig, axes = plt.subplots(2, 10, figsize=(18, 4))
    for label in range(10):
        for row, index in enumerate(np.flatnonzero(labels == label)[:2]):
            axes[row, label].imshow(images[index], cmap="gray", vmin=0, vmax=1)
            axes[row, label].set_title(str(label))
            axes[row, label].axis("off")
    fig.tight_layout()
    fig.savefig(path, dpi=160)
    plt.close(fig)


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--dataset", type=Path, default=Path("/content/Sign-Language-Digits-Dataset"))
    parser.add_argument("--out", type=Path, default=Path("/content/gesture_qcnn100_c3_mixed_results"))
    parser.add_argument("--float-epochs", type=int, default=60)
    parser.add_argument("--epochs", type=int, default=120)
    parser.add_argument("--batch", type=int, default=64)
    parser.add_argument("--lr", type=float, default=0.001)
    parser.add_argument("--kd-weight", type=float, default=0.25)
    parser.add_argument("--hard-class-weight", type=float, default=1.20)
    args = parser.parse_args(argv)

    seed_all()
    args.out.mkdir(parents=True, exist_ok=True)
    images, labels = load_samples(ensure_dataset(args.dataset))
    save_preview(images, labels, args.out / "normalized_binary_preview.png")

    indices = np.arange(len(labels))
    train, test = train_test_split(
        indices, test_size=0.20, random_state=SEED, stratify=labels
    )
    train, valid = train_test_split(
        train, test_size=0.20, random_state=SEED, stratify=labels[train]
    )
    np.savez(args.out / "split_indices.npz", train=train, valid=valid, test=test)

    train_loader = make_loader(images, labels, train, args.batch, shuffle=True, augment=True)
    valid_loader = make_loader(images, labels, valid, 256)
    test_loader = make_loader(images, labels, test, 256)
    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    print(f"device={device}; samples={len(labels)}; split={len(train)}/{len(valid)}/{len(test)}")

    counts = np.bincount(labels[train], minlength=10)
    class_weights = len(train) / (10.0 * counts.astype(np.float32))
    class_weights[list(HARD_CLASSES)] *= args.hard_class_weight
    class_weights = torch.tensor(class_weights, dtype=torch.float32, device=device)
    print("class weights:", class_weights.cpu().numpy().round(3).tolist())

    teacher = FloatGestureCNN().to(device)
    teacher_path = args.out / "gesture_c3_float_teacher.pt"
    teacher_optimizer = torch.optim.AdamW(teacher.parameters(), lr=0.001, weight_decay=1e-4)
    teacher_scheduler = torch.optim.lr_scheduler.ReduceLROnPlateau(
        teacher_optimizer, mode="max", patience=7, factor=0.5
    )
    teacher_best = -1.0
    print("phase 1: normalized-input three-convolution floating teacher")
    for epoch in range(1, args.float_epochs + 1):
        teacher.train()
        running = 0.0
        for x, y in train_loader:
            x, y = x.to(device, non_blocking=True), y.to(device, non_blocking=True)
            teacher_optimizer.zero_grad(set_to_none=True)
            loss = F.cross_entropy(teacher(x), y, weight=class_weights, label_smoothing=0.03)
            loss.backward()
            teacher_optimizer.step()
            running += float(loss) * len(y)
        prediction, truth = infer(teacher, valid_loader, device)
        accuracy = float((prediction == truth).mean())
        teacher_scheduler.step(accuracy)
        print(f"float epoch {epoch:03d}: loss={running/len(train):.4f}, validation={accuracy:.2%}")
        if accuracy > teacher_best:
            teacher_best = accuracy
            torch.save(teacher.state_dict(), teacher_path)

    teacher.load_state_dict(torch.load(teacher_path, map_location=device, weights_only=True))
    float_prediction, float_truth = infer(teacher, test_loader, device)
    float_test_accuracy = float((float_prediction == float_truth).mean())
    print(f"float ceiling: validation={teacher_best:.2%}, test={float_test_accuracy:.2%}")

    model = MixedGestureQCNN().to(device)
    model.initialize_from_float(teacher)
    probe_indices = train[:min(192, len(train))]
    probe_x = torch.from_numpy(images[probe_indices, None].copy()).float().to(device)
    model.calibrate_shifts_and_biases(probe_x)
    initial_activations = model.activation_stats(probe_x)
    print("automatically selected shifts:", model.shifts)
    print("initial activation stats:", initial_activations)

    optimizer = torch.optim.Adam(model.parameters(), lr=args.lr, weight_decay=0.0)
    scheduler = torch.optim.lr_scheduler.ReduceLROnPlateau(
        optimizer, mode="max", patience=9, factor=0.5
    )
    with torch.no_grad():
        initial_logit_std = max(float(model(probe_x).std()), 1.0)
    logit_divisor = float(1 << max(0, math.ceil(math.log2(initial_logit_std / 4.0))))
    print(f"phase 2: exact mixed QAT; training-only logit divisor={logit_divisor:g}")
    print(
        "architecture=100x100 binary -> C8(W8/A8) -> P -> C12(W8/A8) -> P -> "
        "C16(W8/A8) -> P -> Dense1600x10(W4)"
    )

    shadow_path = args.out / "gesture_qcnn100_c3_mixed_shadow.pt"
    best = -1.0
    teacher.eval()
    for epoch in range(1, args.epochs + 1):
        model.train()
        running = 0.0
        for x, y in train_loader:
            x, y = x.to(device, non_blocking=True), y.to(device, non_blocking=True)
            optimizer.zero_grad(set_to_none=True)
            student_logits = model(x)
            with torch.no_grad():
                teacher_logits = teacher(x)
            classification_loss = F.cross_entropy(
                student_logits / logit_divisor,
                y,
                weight=class_weights,
                label_smoothing=0.02,
            )
            distillation_loss = F.smooth_l1_loss(
                normalized_logits(student_logits), normalized_logits(teacher_logits)
            )
            loss = classification_loss + args.kd_weight * distillation_loss
            loss.backward()
            optimizer.step()
            model.clamp_shadows()
            running += float(loss) * len(y)

        prediction, truth = infer(model, valid_loader, device)
        accuracy = float((prediction == truth).mean())
        scheduler.step(accuracy)
        print(
            f"QAT epoch {epoch:03d}: loss={running/len(train):.4f}, "
            f"validation={accuracy:.2%}"
        )
        if accuracy > best:
            best = accuracy
            torch.save(
                {"state_dict": model.state_dict(), "shifts": model.shifts}, shadow_path
            )

    checkpoint = torch.load(shadow_path, map_location=device, weights_only=True)
    model.load_state_dict(checkpoint["state_dict"])
    model.shifts = [int(value) for value in checkpoint["shifts"]]
    torch_prediction, _ = infer(model, test_loader, device)
    integer = model.integer_model()
    integer_train = integer_predict_batched(integer, images, train)
    integer_valid = integer_predict_batched(integer, images, valid)
    integer_test = integer_predict_batched(integer, images, test)
    exact = np.array_equal(torch_prediction, integer_test)
    if not exact:
        mismatch_count = int(np.count_nonzero(torch_prediction != integer_test))
        raise RuntimeError(
            "QAT/NumPy integer predictions diverged on "
            f"{mismatch_count}/{len(integer_test)} test samples; refusing to export stale RTL artifacts"
        )

    train_accuracy = float((integer_train == labels[train]).mean())
    valid_accuracy = float((integer_valid == labels[valid]).mean())
    test_accuracy = float((integer_test == labels[test]).mean())
    balanced_accuracy = float(balanced_accuracy_score(labels[test], integer_test))
    matrix = confusion_matrix(labels[test], integer_test, labels=np.arange(10))
    ConfusionMatrixDisplay(matrix, display_labels=CLASS_NAMES).plot(
        cmap="Blues", values_format="d"
    )
    plt.tight_layout()
    plt.savefig(args.out / "confusion_matrix.png", dpi=180)
    plt.close()
    report = classification_report(
        labels[test], integer_test, target_names=CLASS_NAMES, digits=4, zero_division=0
    )

    np.savez(
        args.out / "gesture_qcnn100_c3_mixed.npz",
        w1=integer.weights[0], b1=integer.biases[0],
        w2=integer.weights[1], b2=integer.biases[1],
        w3=integer.weights[2], b3=integer.biases[2],
        wd=integer.dense_weight, bd=integer.dense_bias,
        shifts=np.asarray(integer.shifts, dtype=np.int32),
        conv_weight_bits=CONV_WEIGHT_BITS,
        dense_weight_bits=DENSE_WEIGHT_BITS,
        activation_bits=ACTIVATION_BITS,
        input_size=INPUT_SIZE,
        normalization_padding_percent=NORMALIZE_PADDING_PERCENT,
        classes=10,
    )
    sample = test[:24]
    np.savez(
        args.out / "rtl_test_vectors.npz",
        images=images[sample],
        labels=labels[sample],
        predictions=integer.predict(images[sample, None]),
        logits=integer.integer_logits(images[sample, None]),
    )

    final_activations = model.activation_stats(probe_x)
    summary = {
        "optimization_round": 3,
        "architecture": (
            "normalized binary 100x100x1 -> conv3x3(8,W8/A8) -> pool2 -> "
            "conv3x3(12,W8/A8) -> pool2 -> conv3x3(16,W8/A8) -> pool2 -> "
            "dense(1600,10,W4)"
        ),
        "input_contract": {
            "mask": "YCrCb skin silhouette, foreground=1 background=0",
            "bbox": "all foreground pixels",
            "padding_percent": NORMALIZE_PADDING_PERCENT,
            "square_rule": "center bbox in max(width,height)+2*ceil(span*padding/100)",
            "resize": "nearest-neighbor to 100x100",
        },
        "quantization": {
            "conv_weight_bits": CONV_WEIGHT_BITS,
            "dense_weight_bits": DENSE_WEIGHT_BITS,
            "activation_bits": ACTIVATION_BITS,
            "activation_range": [0, ACTIVATION_MAX],
            "shifts": integer.shifts,
            "rounding": "floor/arithmetic-right-shift",
        },
        "feature_shapes": {
            "pool1": [8, P1_SIZE, P1_SIZE],
            "pool2": [12, P2_SIZE, P2_SIZE],
            "pool3": [16, P3_SIZE, P3_SIZE],
            "dense_input": FLAT_SIZE,
        },
        "hard_classes": list(HARD_CLASSES),
        "hard_class_weight": args.hard_class_weight,
        "training_only_logit_divisor": logit_divisor,
        "knowledge_distillation_weight": args.kd_weight,
        "weight_stats": model.quant_stats(),
        "initial_activation_stats": initial_activations,
        "final_activation_stats": final_activations,
        "float_validation_accuracy": teacher_best,
        "float_test_accuracy": float_test_accuracy,
        "best_qat_validation_accuracy": best,
        "integer_train_accuracy": train_accuracy,
        "integer_validation_accuracy": valid_accuracy,
        "integer_test_accuracy": test_accuracy,
        "integer_test_balanced_accuracy": balanced_accuracy,
        "torch_numpy_exact_labels": bool(exact),
        "classification_report": report,
    }
    (args.out / "summary.json").write_text(
        json.dumps(summary, indent=2), encoding="utf-8"
    )
    print(
        f"integer train={train_accuracy:.2%}; validation={valid_accuracy:.2%}; "
        f"test={test_accuracy:.2%}; balanced={balanced_accuracy:.2%}; "
        f"torch/numpy exact={exact}"
    )
    print("final activation stats:", final_activations)
    print(report)


if __name__ == "__main__":
    main()
