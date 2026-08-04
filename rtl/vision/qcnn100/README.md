# 100x100 W4A8 gesture CNN

This directory contains the FPGA export of
`artifacts/gesture_qcnn100_results/gesture_qcnn100_w4a8.npz`.

Input contract:

- centered 224x224 camera ROI;
- endpoint-aligned sampling to 100x100;
- one-bit YCrCb skin mask, foreground=1 and background=0;
- inclusive thresholds: Cr 133..173 and Cb 77..127.

The LCD replaces the ROI with the live black/white mask. If the hand is not a
clean white silhouette on black, classification accuracy is not meaningful;
adjust the four threshold parameters in `roi_binary_100x100.v` first.

The six-digit display uses three positions:

- left: top-1 digit;
- middle: runner-up digit;
- right: confidence level 0..9 (diagnostic scale, not a probability).

The decimal point on the left flashes while inference is busy and remains lit
when the winner/runner-up margin is below the acceptance threshold.

The first implementation is intentionally serial and processes one image in
roughly 0.75 seconds at the 9 MHz LCD clock. A complete Quartus 25.1 fit of the
camera pipeline uses 3178/10320 logic elements and 292936/423936 memory bits;
all embedded multipliers remain free. A later version can trade those
multipliers and more control logic for throughput.

Regenerate and verify the export with:

```powershell
python scripts/export_gesture_qcnn100_w4a8.py
python scripts/verify_gesture_qcnn100_export.py
```
