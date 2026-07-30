"""One-click VS Code training and deployment for the 56x56 INT4 FPGA CNN.

Run this file with VS Code's ``Run Python File`` command, or from the project
root with ``python scripts/run_qcnn56_vscode.py``.  It will:

1. download standard MNIST and the transformed AffNIST batches when absent;
2. train on native, centred MNIST for 30 epochs;
3. fine-tune on one full AffNIST pass (translation/rotation/scale/shear);
4. select the best model by independent AffNIST validation accuracy;
5. report standard MNIST and transformed AffNIST test accuracy;
6. prove integer export equivalence and install the MIF that Quartus reads.

The FPGA architecture is intentionally unchanged.  Only the exported INT4
weights change, so the deployed MIF keeps its existing 4608 x 16-bit format.
"""

from __future__ import annotations

import importlib
import subprocess
import sys
from pathlib import Path
from shutil import copy2, disk_usage
from urllib.request import urlretrieve
from zipfile import ZipFile

import numpy as np

from qcnn_int4 import (
    QatTrainer,
    accuracy,
    hardware_coverage_from_mnist,
    load_mnist_coverage,
    resize_nearest,
)


# These are deliberately ordinary Python constants: change them here before a
# run if a different training budget is wanted.  One AffNIST pass already has
# roughly 1.6 million transformed training cases, about 32 MNIST epochs.
SEED = 20260729
MNIST_EPOCHS = 30
AFFNIST_PASSES = 1
BATCH_SIZE = 128
MNIST_LR = 0.003
AFFNIST_LR = 0.00075
MNIST_REPLAY_EVERY = 8  # Preserve centred handwriting during AffNIST tuning.

ROOT = Path(__file__).resolve().parents[1]
DATA = ROOT / "data"
MNIST = DATA / "mnist.pkl.gz"
AFFNIST = DATA / "affnist"
AFFNIST_TRAIN_ZIP = AFFNIST / "training_and_validation_batches.zip"
AFFNIST_TEST_ZIP = AFFNIST / "test_batches.zip"
AFFNIST_TRAIN_DIR = AFFNIST / "train_val"
AFFNIST_TEST_DIR = AFFNIST / "test"
MODEL = ROOT / "artifacts" / "qcnn_int4_56_affnist" / "model.npz"
EXPORT_DIR = ROOT / "artifacts" / "qcnn_int4_56_affnist_export"
REPORT = ROOT / "artifacts" / "qcnn_int4_56_affnist" / "training_report.txt"
DEPLOYED_MIF = ROOT / "rtl" / "vision" / "qcnn" / "qcnn_weights.mif"

MNIST_URL = "https://github.com/mnielsen/neural-networks-and-deep-learning/raw/master/data/mnist.pkl.gz"
AFFNIST_TRAIN_URL = (
    "https://www.cs.toronto.edu/~tijmen/affNIST/32x/transformed/"
    "training_and_validation_batches.zip"
)
AFFNIST_TEST_URL = (
    "https://www.cs.toronto.edu/~tijmen/affNIST/32x/transformed/test_batches.zip"
)


def download(url: str, destination: Path) -> None:
    """Fetch a file once, with small console progress messages."""
    if destination.is_file():
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    print(f"downloading: {url}\n       to: {destination}")

    last_percent = -1

    def report(block_count: int, block_size: int, total_size: int) -> None:
        nonlocal last_percent
        if total_size <= 0:
            return
        percent = min(100, block_count * block_size * 100 // total_size)
        if percent // 5 != last_percent // 5:
            print(f"  download {percent}%")
            last_percent = percent

    urlretrieve(url, destination, reporthook=report)


def extract(zip_path: Path, destination: Path) -> None:
    """Extract only once; the presence of a MAT file is the completion mark."""
    if any(destination.rglob("*.mat")):
        return
    print(f"extracting: {zip_path.name}")
    destination.mkdir(parents=True, exist_ok=True)
    with ZipFile(zip_path) as archive:
        archive.extractall(destination)


def ensure_mnist() -> None:
    download(MNIST_URL, MNIST)


def ensure_affnist() -> None:
    # The two archives plus extracted MATLAB batches need several GB.  Fail
    # early with a useful message instead of stopping half-way through unzip.
    if disk_usage(ROOT).free < 6 * 1024 ** 3:
        raise RuntimeError("Need at least 6 GB free disk space for AffNIST download and extraction.")
    download(AFFNIST_TRAIN_URL, AFFNIST_TRAIN_ZIP)
    download(AFFNIST_TEST_URL, AFFNIST_TEST_ZIP)
    extract(AFFNIST_TRAIN_ZIP, AFFNIST_TRAIN_DIR)
    extract(AFFNIST_TEST_ZIP, AFFNIST_TEST_DIR)


def scipy_loadmat():
    """Import SciPy, installing it into the selected VS Code interpreter once."""
    try:
        return importlib.import_module("scipy.io").loadmat
    except ModuleNotFoundError:
        print("SciPy is required to read AffNIST .mat batches; installing scipy...")
        subprocess.check_call([sys.executable, "-m", "pip", "install", "scipy"])
        return importlib.import_module("scipy.io").loadmat


def mat_files(root: Path, split: str) -> list[Path]:
    """Find AffNIST MATLAB batches without relying on one zip layout."""
    all_files = sorted(root.rglob("*.mat"))
    keyword = "validation" if split == "validation" else split
    selected = [path for path in all_files if keyword in str(path).lower()]
    if not selected:
        raise FileNotFoundError(f"No AffNIST {split} .mat batches found below {root}")
    return selected


def mat_arrays(path: Path) -> tuple[np.ndarray, np.ndarray]:
    """Read one official AffNIST batch as (N, 40, 40) uint8 and labels."""
    loadmat = scipy_loadmat()
    raw = loadmat(path, squeeze_me=True, struct_as_record=False)
    record = raw.get("affNISTdata")
    images = getattr(record, "image", None)
    labels = getattr(record, "label_int", None)
    if images is None or labels is None:
        keys = ", ".join(sorted(key for key in raw if not key.startswith("__")))
        raise ValueError(f"Unexpected AffNIST MAT layout in {path}; top-level keys: {keys}")

    images = np.asarray(images)
    labels = np.asarray(labels).reshape(-1).astype(np.int64)
    if images.ndim != 2:
        raise ValueError(f"Expected 2-D AffNIST image matrix in {path}, got {images.shape}")
    if images.shape[0] == 40 * 40:
        images = images.T
    elif images.shape[1] != 40 * 40:
        raise ValueError(f"Expected one 1600-value axis in {path}, got {images.shape}")
    if len(images) != len(labels):
        raise ValueError(f"Image/label count mismatch in {path}: {len(images)} vs {len(labels)}")
    if labels.min() < 0 or labels.max() > 9:
        raise ValueError(f"Unexpected AffNIST labels in {path}: {labels.min()}..{labels.max()}")
    return images.reshape(-1, 40, 40).astype(np.uint8, copy=False), labels


def affnist_features(path: Path) -> tuple[np.ndarray, np.ndarray]:
    """Map AffNIST's 40x40 bright-ink images to the FPGA's 56x56 u4 contract.

    Resizing the whole 40x40 canvas, rather than cropping the glyph, preserves
    AffNIST's intentionally large translations all the way across the 56x56
    FPGA input.  The same 0..15 foreground convention as MNIST is then used.
    """
    images, labels = mat_arrays(path)
    expanded = resize_nearest(images[:, None, :, :].astype(np.float32) / 255.0)
    return hardware_coverage_from_mnist(expanded), labels


def train_batches(
    trainer: QatTrainer,
    features: np.ndarray,
    labels: np.ndarray,
    rng: np.random.Generator,
    lr: float,
) -> tuple[int, int]:
    """Train one shuffled array and return correct predictions/sample count."""
    correct = 0
    count = 0
    order = rng.permutation(len(labels))
    for start in range(0, len(order), BATCH_SIZE):
        index = order[start:start + BATCH_SIZE]
        batch_accuracy = trainer.train_batch(features[index], labels[index], lr)
        batch_count = len(index)
        correct += int(round(batch_accuracy * batch_count))
        count += batch_count
    return correct, count


def replay_mnist(
    trainer: QatTrainer,
    x_train: np.ndarray,
    y_train: np.ndarray,
    rng: np.random.Generator,
    lr: float,
) -> None:
    index = rng.integers(0, len(y_train), size=BATCH_SIZE)
    trainer.train_batch(x_train[index], y_train[index], lr)


def affnist_accuracy(model, files: list[Path]) -> float:
    """Evaluate large AffNIST MAT batches without materialising huge CNN windows.

    An official AffNIST MAT file can contain roughly 10,000 images.  Calling
    ``model.predict`` on that whole array makes NumPy's convolution einsum
    construct multi-gigabyte temporary matrices.  The FPGA-equivalent forward
    path is exactly the same for a 128-image slice, so evaluate in slices.
    """
    correct = 0
    count = 0
    for number, path in enumerate(files, start=1):
        x, y = affnist_features(path)
        file_correct = 0
        for start in range(0, len(y), BATCH_SIZE):
            stop = min(start + BATCH_SIZE, len(y))
            file_correct += int((model.predict(x[start:stop]) == y[start:stop]).sum())
        correct += file_correct
        count += len(y)
        print(
            f"  AffNIST evaluation batch {number}/{len(files)}: {path.name}, "
            f"accuracy={file_correct / len(y):.4%}"
        )
    return correct / count


def train() -> dict[str, float]:
    ensure_mnist()
    ensure_affnist()
    train_files = mat_files(AFFNIST_TRAIN_DIR, "training")
    valid_files = mat_files(AFFNIST_TRAIN_DIR, "validation")
    test_files = mat_files(AFFNIST_TEST_DIR, "test")
    (x_train, y_train), (x_valid, y_valid), (x_test, y_test) = load_mnist_coverage(MNIST)

    rng = np.random.default_rng(SEED + 1)
    trainer = QatTrainer(SEED)
    MODEL.parent.mkdir(parents=True, exist_ok=True)
    print(f"MNIST warm-up: {MNIST_EPOCHS} epochs, {len(y_train)} samples/epoch")
    for epoch in range(1, MNIST_EPOCHS + 1):
        lr = MNIST_LR * (0.5 ** ((epoch - 1) // 10))
        _, count = train_batches(trainer, x_train, y_train, rng, lr)
        valid = accuracy(trainer.quant_model(), x_valid, y_valid)
        print(f"mnist epoch {epoch:02d}/{MNIST_EPOCHS}: lr={lr:.6f}, samples={count}, validation={valid:.4%}")

    best_aff_valid = -1.0
    best_mnist_valid = 0.0
    for pass_number in range(1, AFFNIST_PASSES + 1):
        seen = 0
        for file_number, path in enumerate(rng.permutation(train_files), start=1):
            x_aff, y_aff = affnist_features(path)
            _, count = train_batches(trainer, x_aff, y_aff, rng, AFFNIST_LR)
            seen += count
            if file_number % MNIST_REPLAY_EVERY == 0:
                replay_mnist(trainer, x_train, y_train, rng, AFFNIST_LR)
            print(
                f"affnist pass {pass_number}/{AFFNIST_PASSES}, batch-file {file_number}/{len(train_files)}: "
                f"{path.name}, seen={seen}"
            )

        model = trainer.quant_model()
        mnist_valid = accuracy(model, x_valid, y_valid)
        aff_valid = affnist_accuracy(model, valid_files)
        print(
            f"affnist pass {pass_number}/{AFFNIST_PASSES} complete: "
            f"mnist_validation={mnist_valid:.4%}, affnist_validation={aff_valid:.4%}"
        )
        if aff_valid > best_aff_valid:
            best_aff_valid = aff_valid
            best_mnist_valid = mnist_valid
            trainer.save(MODEL, pass_number, aff_valid)

    saved = np.load(MODEL, allow_pickle=False)
    model = trainer.quant_model().__class__(
        saved["w1"], saved["b1"], saved["w2"], saved["b2"], saved["wd"], saved["bd"],
        int(saved["shift1"]), int(saved["shift2"]),
    )
    mnist_test = accuracy(model, x_test, y_test)
    affnist_test = affnist_accuracy(model, test_files)
    result = {
        "best_mnist_validation": best_mnist_valid,
        "best_affnist_validation": best_aff_valid,
        "held_out_standard_mnist_test": mnist_test,
        "held_out_affnist_test": affnist_test,
    }
    REPORT.write_text("\n".join(f"{key}={value:.6%}" for key, value in result.items()) + "\n", encoding="ascii")
    print(REPORT.read_text(encoding="ascii"), end="")
    return result


def run_export() -> None:
    from export_qcnn_int4 import main as export_main

    sys.argv = [
        "export_qcnn_int4.py", str(MODEL), "--mnist", str(MNIST), "--out", str(EXPORT_DIR),
    ]
    export_main()


def install_fpga_mif() -> None:
    """Replace the MIF used by qcnn_weight_rom.v after export succeeded."""
    exported_mif = EXPORT_DIR / "qcnn_weights.mif"
    if not exported_mif.is_file():
        raise FileNotFoundError("Expected exported MIF is missing: " + str(exported_mif))
    copy2(exported_mif, DEPLOYED_MIF)
    print(f"installed_fpga_mif={DEPLOYED_MIF}")


if __name__ == "__main__":
    train()
    run_export()
    install_fpga_mif()
