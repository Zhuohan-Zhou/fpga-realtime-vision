"""Validate the deployed gesture C3 integer model and its RTL exports.

The checks are intentionally independent of PyTorch:
  * recompute logits with explicit INT32 convolution accumulation;
  * compare the 24 saved regression vectors with the corrected reference;
  * decode both MIF files and compare every packed weight with the NPZ model;
  * compare every generated bias-ROM entry with the NPZ model;
  * optionally rebuild the original dataset preprocessing and evaluate the
    saved train/validation/test split without retraining.

Use --emit-rtl-vectors to create the memory files consumed by the multi-vector
RTL testbench.  Generated simulation files belong under simulation/ and are
not source artifacts.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import re
from pathlib import Path

import numpy as np


ROOT = Path(__file__).resolve().parents[1]
SEED = 20260804
INPUT_SIZE = 100
PADDING_PERCENT = 12
SKIN_CR_MIN, SKIN_CR_MAX = 133, 173
SKIN_CB_MIN, SKIN_CB_MAX = 77, 127
ACTIVATION_MAX = 255


def display_path(path: Path) -> str:
    try:
        return path.resolve().relative_to(ROOT.resolve()).as_posix()
    except ValueError:
        return str(path)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def conv3_int(values: np.ndarray, weights: np.ndarray) -> np.ndarray:
    """Valid convolution with an explicit INT32 contraction on both operands."""
    windows = np.lib.stride_tricks.sliding_window_view(
        values, (3, 3), axis=(2, 3)
    ).astype(np.int32, copy=False)
    weights = weights.astype(np.int32, copy=False)
    return np.einsum(
        "nchwkl,ockl->nohw",
        windows,
        weights,
        dtype=np.int32,
        optimize=True,
    )


def pool2(values: np.ndarray) -> np.ndarray:
    height = (values.shape[2] // 2) * 2
    width = (values.shape[3] // 2) * 2
    return values[:, :, :height, :width].reshape(
        values.shape[0], values.shape[1], height // 2, 2, width // 2, 2
    ).max((3, 5))


def integer_logits(model: dict[str, np.ndarray], images: np.ndarray) -> np.ndarray:
    values = images[:, None].astype(np.int32)
    for layer, shift in zip((1, 2, 3), model["shifts"]):
        values = np.clip(
            (
                conv3_int(values, model[f"w{layer}"])
                + model[f"b{layer}"][None, :, None, None].astype(np.int32)
            )
            >> int(shift),
            0,
            ACTIVATION_MAX,
        ).astype(np.int32)
        values = pool2(values)
    flat = values.reshape(len(values), -1).astype(np.int32)
    return flat @ model["wd"].astype(np.int32) + model["bd"].astype(np.int32)


def predict_batched(
    model: dict[str, np.ndarray], images: np.ndarray, indices: np.ndarray, batch: int
) -> np.ndarray:
    predictions: list[np.ndarray] = []
    for start in range(0, len(indices), batch):
        chosen = indices[start : start + batch]
        predictions.append(integer_logits(model, images[chosen]).argmax(1))
    return np.concatenate(predictions) if predictions else np.empty(0, dtype=np.int64)


def read_mif_words(path: Path, depth: int) -> list[int]:
    words: dict[int, int] = {}
    pattern = re.compile(r"^\s*([0-9A-Fa-f]+)\s*:\s*([0-9A-Fa-f]+)\s*;")
    range_pattern = re.compile(
        r"^\s*\[([0-9A-Fa-f]+)\.\.([0-9A-Fa-f]+)\]\s*:\s*([0-9A-Fa-f]+)\s*;"
    )
    for line in path.read_text(encoding="ascii").splitlines():
        match = pattern.match(line)
        if match:
            words[int(match.group(1), 16)] = int(match.group(2), 16)
            continue
        match = range_pattern.match(line)
        if match:
            first, last, value = (int(match.group(index), 16) for index in (1, 2, 3))
            for address in range(first, last + 1):
                words[address] = value
    missing = sorted(set(range(depth)) - set(words))
    if missing:
        raise ValueError(f"{path}: {len(missing)} explicit MIF words are missing")
    return [words[address] for address in range(depth)]


def signed(code: int, bits: int) -> int:
    return code - (1 << bits) if code & (1 << (bits - 1)) else code


def validate_weight_mifs(
    model: dict[str, np.ndarray], conv_mif: Path, dense_mif: Path
) -> dict[str, object]:
    conv_words = read_mif_words(conv_mif, 1536)
    conv_codes = [
        signed((word >> shift) & 0xFF, 8)
        for word in conv_words
        for shift in (0, 8)
    ]
    expected_conv = np.concatenate(
        [model["w1"].reshape(-1), model["w2"].reshape(-1), model["w3"].reshape(-1)]
    ).astype(np.int16)
    actual_conv = np.asarray(conv_codes[: len(expected_conv)], dtype=np.int16)

    dense_words = read_mif_words(dense_mif, 4096)
    dense_codes = [
        signed((word >> shift) & 0xF, 4)
        for word in dense_words
        for shift in (0, 4, 8, 12)
    ]
    expected_dense = model["wd"].reshape(-1).astype(np.int16)
    actual_dense = np.asarray(dense_codes[: len(expected_dense)], dtype=np.int16)

    conv_mismatches = int(np.count_nonzero(actual_conv != expected_conv))
    dense_mismatches = int(np.count_nonzero(actual_dense != expected_dense))
    return {
        "conv_values": int(len(expected_conv)),
        "conv_mismatches": conv_mismatches,
        "dense_values": int(len(expected_dense)),
        "dense_mismatches": dense_mismatches,
        "pass": conv_mismatches == 0 and dense_mismatches == 0,
    }


def validate_bias_rom(model: dict[str, np.ndarray], path: Path) -> dict[str, object]:
    pattern = re.compile(
        r"6'h([0-9A-Fa-f]{2}):\s*bias_q\s*=\s*(-?)32'sd(\d+)"
    )
    actual: dict[tuple[int, int], int] = {}
    for match in pattern.finditer(path.read_text(encoding="utf-8")):
        key = int(match.group(1), 16)
        value = int(match.group(3)) * (-1 if match.group(2) else 1)
        actual[(key >> 4, key & 0xF)] = value

    expected: dict[tuple[int, int], int] = {}
    for stage, name in enumerate(("b1", "b2", "b3"), start=1):
        for channel, value in enumerate(model[name].astype(np.int64)):
            expected[(stage, channel)] = int(value)

    mismatches = [
        {"stage": stage, "channel": channel, "expected": value, "actual": actual.get(key)}
        for key, value in expected.items()
        for stage, channel in (key,)
        if actual.get(key) != value
    ]
    return {
        "entries": len(expected),
        "mismatches": mismatches,
        "unexpected_entries": sorted(
            f"{stage}:{channel}" for stage, channel in set(actual) - set(expected)
        ),
        "pass": not mismatches and set(actual) == set(expected),
    }


def validate_saved_vectors(
    model: dict[str, np.ndarray], source_path: Path, corrected_path: Path
) -> tuple[dict[str, object], np.ndarray, np.ndarray, np.ndarray]:
    source = np.load(source_path)
    corrected = np.load(corrected_path)
    images = source["images"].astype(np.uint8)
    labels = source["labels"].astype(np.int64)
    logits = integer_logits(model, images)
    predictions = logits.argmax(1)

    same_inputs = np.array_equal(images, corrected["images"])
    same_labels = np.array_equal(labels, corrected["labels"])
    prediction_mismatches = int(
        np.count_nonzero(predictions != corrected["predictions"])
    )
    logit_mismatches = int(np.count_nonzero(logits != corrected["logits"]))
    result = {
        "count": int(len(images)),
        "accuracy": float((predictions == labels).mean()),
        "correct": int(np.count_nonzero(predictions == labels)),
        "same_inputs_as_corrected_archive": bool(same_inputs),
        "same_labels_as_corrected_archive": bool(same_labels),
        "prediction_mismatches": prediction_mismatches,
        "logit_element_mismatches": logit_mismatches,
        "predictions": predictions.tolist(),
        "labels": labels.tolist(),
        "pass": bool(
            same_inputs
            and same_labels
            and prediction_mismatches == 0
            and logit_mismatches == 0
        ),
    }
    return result, images, labels, predictions


def normalize_binary_mask(mask: np.ndarray, cv2_module) -> np.ndarray:
    mask = (mask != 0).astype(np.uint8)
    ys, xs = np.nonzero(mask)
    if len(xs) < 16:
        return np.zeros((INPUT_SIZE, INPUT_SIZE), dtype=np.uint8)
    xmin, xmax = int(xs.min()), int(xs.max())
    ymin, ymax = int(ys.min()), int(ys.max())
    width, height = xmax - xmin + 1, ymax - ymin + 1
    span = max(width, height)
    pad = (span * PADDING_PERCENT + 99) // 100
    side = span + 2 * pad
    canvas = np.zeros((side, side), dtype=np.uint8)
    dst_x = pad + (span - width) // 2
    dst_y = pad + (span - height) // 2
    canvas[dst_y : dst_y + height, dst_x : dst_x + width] = mask[
        ymin : ymax + 1, xmin : xmax + 1
    ]
    return cv2_module.resize(
        canvas, (INPUT_SIZE, INPUT_SIZE), interpolation=cv2_module.INTER_NEAREST
    )


def load_dataset(root: Path) -> tuple[np.ndarray, np.ndarray]:
    try:
        import cv2
    except ImportError as error:
        raise RuntimeError(
            "OpenCV is required only for --dataset validation; install opencv-python-headless"
        ) from error

    dataset = root / "Dataset" if (root / "Dataset").is_dir() else root
    selected: list[tuple[Path, int]] = []
    for label in range(10):
        label_dir = dataset / str(label)
        paths = sorted(
            path
            for path in label_dir.iterdir()
            if path.suffix.lower() in {".jpg", ".jpeg", ".png", ".bmp"}
        )
        if not paths:
            raise RuntimeError(f"no images found in {label_dir}")
        selected.extend((path, label) for path in paths)
    random.Random(SEED).shuffle(selected)

    images: list[np.ndarray] = []
    labels: list[int] = []
    for path, label in selected:
        bgr = cv2.imread(str(path), cv2.IMREAD_COLOR)
        if bgr is None:
            raise RuntimeError(f"cannot read {path}")
        ycrcb = cv2.cvtColor(bgr, cv2.COLOR_BGR2YCrCb)
        cr, cb = ycrcb[:, :, 1], ycrcb[:, :, 2]
        mask = (
            (cr >= SKIN_CR_MIN)
            & (cr <= SKIN_CR_MAX)
            & (cb >= SKIN_CB_MIN)
            & (cb <= SKIN_CB_MAX)
        )
        images.append(normalize_binary_mask(mask, cv2))
        labels.append(label)
    return np.stack(images), np.asarray(labels, dtype=np.int64)


def metrics(labels: np.ndarray, predictions: np.ndarray) -> dict[str, object]:
    matrix = np.zeros((10, 10), dtype=np.int64)
    np.add.at(matrix, (labels, predictions), 1)
    totals = matrix.sum(1)
    per_class = [
        float(matrix[index, index] / totals[index]) if totals[index] else None
        for index in range(10)
    ]
    return {
        "count": int(len(labels)),
        "correct": int(np.count_nonzero(labels == predictions)),
        "accuracy": float((labels == predictions).mean()),
        "balanced_accuracy": float(np.mean([value for value in per_class if value is not None])),
        "per_class_accuracy": per_class,
        "prediction_histogram": np.bincount(predictions, minlength=10).tolist(),
        "confusion_matrix": matrix.tolist(),
    }


def validate_dataset(
    model: dict[str, np.ndarray], dataset: Path, splits_path: Path, batch: int
) -> dict[str, object]:
    import cv2

    images, labels = load_dataset(dataset)
    splits = np.load(splits_path)
    result: dict[str, object] = {
        "sample_count": int(len(images)),
        "preprocess": "OpenCV YCrCb skin mask + integer bbox/pad + nearest 100x100",
        "opencv_version": cv2.__version__,
        "accumulator_dtype": "int32",
        "splits": {},
    }
    for name in ("train", "valid", "test"):
        indices = splits[name].astype(np.int64)
        if len(indices) and int(indices.max()) >= len(images):
            raise RuntimeError(f"{name} split index exceeds the {len(images)} loaded samples")
        predictions = predict_batched(model, images, indices, batch)
        result["splits"][name] = metrics(labels[indices], predictions)
    return result


def emit_rtl_vectors(
    directory: Path, images: np.ndarray, labels: np.ndarray, predictions: np.ndarray
) -> dict[str, str]:
    directory.mkdir(parents=True, exist_ok=True)
    image_path = directory / "images.mem"
    expected_path = directory / "expected.mem"
    label_path = directory / "labels.mem"
    image_path.write_text(
        "\n".join(str(int(bit)) for bit in images.reshape(-1)) + "\n",
        encoding="ascii",
    )
    expected_path.write_text(
        "\n".join(f"{int(value):x}" for value in predictions) + "\n",
        encoding="ascii",
    )
    label_path.write_text(
        "\n".join(f"{int(value):x}" for value in labels) + "\n",
        encoding="ascii",
    )
    return {
        "images": display_path(image_path),
        "expected": display_path(expected_path),
        "labels": display_path(label_path),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--model",
        type=Path,
        default=ROOT / "gesture_qcnn100_c3_mixed_results/gesture_qcnn100_c3_mixed.npz",
    )
    parser.add_argument(
        "--vectors",
        type=Path,
        default=ROOT / "gesture_qcnn100_c3_mixed_results/rtl_test_vectors.npz",
    )
    parser.add_argument(
        "--corrected-vectors",
        type=Path,
        default=ROOT / "rtl/vision/qcnn100_c3/qcnn100_c3_corrected_vectors.npz",
    )
    parser.add_argument(
        "--conv-mif",
        type=Path,
        default=ROOT / "rtl/vision/qcnn100_c3/qcnn100_c3_conv_weights.mif",
    )
    parser.add_argument(
        "--dense-mif",
        type=Path,
        default=ROOT / "rtl/vision/qcnn100_c3/qcnn100_c3_dense_weights.mif",
    )
    parser.add_argument(
        "--bias-rom",
        type=Path,
        default=ROOT / "rtl/vision/qcnn100_c3/qcnn100_c3_bias_rom.v",
    )
    parser.add_argument("--dataset", type=Path)
    parser.add_argument(
        "--splits",
        type=Path,
        default=ROOT / "gesture_qcnn100_c3_mixed_results/split_indices.npz",
    )
    parser.add_argument("--batch", type=int, default=24)
    parser.add_argument("--emit-rtl-vectors", type=Path)
    parser.add_argument(
        "--out",
        type=Path,
        default=ROOT / "rtl/vision/qcnn100_c3/qcnn100_c3_validation_report.json",
    )
    args = parser.parse_args()
    if args.batch <= 0:
        parser.error("--batch must be positive")

    model = dict(np.load(args.model))
    weight_result = validate_weight_mifs(model, args.conv_mif, args.dense_mif)
    bias_result = validate_bias_rom(model, args.bias_rom)
    vector_result, images, labels, predictions = validate_saved_vectors(
        model, args.vectors, args.corrected_vectors
    )

    report: dict[str, object] = {
        "model": display_path(args.model),
        "model_sha256": sha256(args.model),
        "legacy_summary_warning": (
            "The original summary.json integer metrics are invalid because its NumPy "
            "evaluation overflowed an optimized INT16 convolution. Use this report's "
            "explicit-INT32 results instead."
        ),
        "integer_contract": {
            "input": "100x100 binary skin silhouette",
            "conv_accumulator": "int32",
            "activation": "floor arithmetic shift then clamp to uint8",
            "shifts": model["shifts"].astype(int).tolist(),
            "dense_accumulator": "int32",
        },
        "weight_mif_check": weight_result,
        "bias_rom_check": bias_result,
        "saved_vector_check": vector_result,
    }
    if args.dataset:
        report["full_dataset_integer_evaluation"] = validate_dataset(
            model, args.dataset, args.splits, args.batch
        )
    if args.emit_rtl_vectors:
        report["rtl_vector_files"] = emit_rtl_vectors(
            args.emit_rtl_vectors, images, labels, predictions
        )

    report["status"] = (
        "PASS"
        if weight_result["pass"] and bias_result["pass"] and vector_result["pass"]
        else "FAIL"
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    print(f"weight MIFs: {'PASS' if weight_result['pass'] else 'FAIL'}")
    print(f"bias ROM: {'PASS' if bias_result['pass'] else 'FAIL'}")
    print(
        "saved vectors: "
        f"{vector_result['correct']}/{vector_result['count']} labels correct, "
        f"reference mismatches={vector_result['prediction_mismatches']}"
    )
    if args.dataset:
        for name, value in report["full_dataset_integer_evaluation"]["splits"].items():
            print(f"{name}: {value['correct']}/{value['count']} = {value['accuracy']:.2%}")
    print(f"validation report: {args.out}")
    if report["status"] != "PASS":
        raise SystemExit(1)


if __name__ == "__main__":
    main()
