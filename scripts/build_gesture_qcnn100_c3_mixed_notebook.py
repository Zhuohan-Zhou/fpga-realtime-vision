"""Build the self-contained Colab notebook from the checked-in trainer."""

import json
from pathlib import Path


root = Path(__file__).resolve().parents[1]
trainer = root / "scripts/train_gesture_qcnn100_c3_mixed_colab.py"
output = root / "gesture_qcnn100_c3_mixed_colab.ipynb"
source = trainer.read_text(encoding="utf-8")
source = source.replace('\nif __name__ == "__main__":\n    main()\n', "\n")


def cell(cell_type, text):
    result = {"cell_type": cell_type, "metadata": {}, "source": text.splitlines(True)}
    if cell_type == "code":
        result.update({"execution_count": None, "outputs": []})
    return result


notebook = {
    "nbformat": 4,
    "nbformat_minor": 5,
    "metadata": {
        "colab": {"name": output.name, "provenance": []},
        "kernelspec": {"display_name": "Python 3", "name": "python3"},
        "accelerator": "GPU",
    },
    "cells": [
        cell(
            "markdown",
            "# Gesture CNN round 3: normalized input + mixed precision + Conv3\n\n"
            "This notebook is self-contained: use **Runtime → Change runtime type → T4 GPU**, "
            "then **Run all**. No `.py`, `.pt`, or `.npz` upload is required.\n\n"
            "Pipeline: YCrCb binary mask → integer bbox normalization with 12% padding → "
            "100×100 → Conv8(W8/A8) → Conv12(W8/A8) → Conv16(W8/A8) → Dense(W4). "
            "Classes 2/4/8/9 receive a modest loss weight and camera-like binary morphology "
            "augmentation.\n",
        ),
        cell(
            "code",
            "!nvidia-smi\n"
            "!pip -q install opencv-python-headless scikit-learn matplotlib\n",
        ),
        cell("code", source),
        cell(
            "code",
            "OUT_DIR = '/content/gesture_qcnn100_c3_mixed_results'\n"
            "main([\n"
            "    '--out', OUT_DIR,\n"
            "    '--float-epochs', '60',\n"
            "    '--epochs', '120',\n"
            "    '--batch', '64',\n"
            "    '--lr', '0.001',\n"
            "    '--kd-weight', '0.25',\n"
            "    '--hard-class-weight', '1.20',\n"
            "])\n",
        ),
        cell(
            "code",
            "from IPython.display import Image, display\n"
            "display(Image(OUT_DIR + '/normalized_binary_preview.png'))\n"
            "display(Image(OUT_DIR + '/confusion_matrix.png'))\n"
            "print(open(OUT_DIR + '/summary.json', encoding='utf-8').read())\n",
        ),
        cell(
            "code",
            "from google.colab import files\n"
            "!cd /content && zip -qr gesture_qcnn100_c3_mixed_results.zip gesture_qcnn100_c3_mixed_results\n"
            "files.download('/content/gesture_qcnn100_c3_mixed_results.zip')\n",
        ),
    ],
}

output.write_text(json.dumps(notebook, indent=1), encoding="utf-8")
print(output)
