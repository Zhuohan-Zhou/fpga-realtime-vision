# Gesture C3 integer/RTL validation

The deployed network is a 100x100 binary-mask classifier with three INT8
convolutions, UINT8 activations and an INT4 dense layer.  Do not use the
`integer_*` values in the original training `summary.json` as release evidence:
that report was produced before the NumPy convolution operands were forced to
INT32, so Conv2/Conv3 overflowed an optimized INT16 contraction and almost every
sample was reported as class 1.

## Independent integer and export validation

Run from the repository root:

```powershell
python scripts/validate_gesture_qcnn100_c3.py `
  --dataset path/to/Sign-Language-Digits-Dataset `
  --emit-rtl-vectors simulation/gesture_c3_validation
```

The validator:

1. executes every convolution with explicit INT32 operands and accumulation;
2. checks the saved 24-vector corrected reference bit-for-bit;
3. decodes every packed INT8/INT4 value in both MIF files and compares it with
   the deployed NPZ model;
4. compares every generated bias-ROM entry with the model;
5. optionally rebuilds the original deterministic dataset split and reports
   train/validation/test confusion matrices and per-class accuracy;
6. emits the memory files used by the RTL regression testbench.

The generated report is `qcnn100_c3_validation_report.json`.  A PASS means the
saved integer model and generated ROM files agree; it does not by itself prove
the live camera preprocessing or FPGA silicon.

Current checked results (2026-08-17):

- complete deterministic split: train 1211/1319 (91.81%), validation 301/330
  (91.21%), test 376/413 (91.04%);
- 2664 convolution weights and 16000 dense weights: zero MIF mismatches;
- 36 convolution biases: zero generated-ROM mismatches;
- corrected saved-vector reference: 22/24 labels correct and zero regenerated
  logit/prediction mismatches.

## RTL regression

Compile these sources with the Quartus/Questa `altera_mf` simulation library:

```text
rtl/vision/qcnn100_c3/qcnn100_c3_bias_rom.v
rtl/vision/qcnn100_c3/qcnn100_c3_weight_roms.v
rtl/vision/qcnn100_c3/qcnn100_c3_mixed_core.v
tb/tb_qcnn100_c3_mixed_core.v
```

Run with `+VECTOR_COUNT=1` for a smoke test or `+VECTOR_COUNT=24` for the full
saved-vector regression.  Optional `IMAGE_MEM`, `EXPECTED_MEM` and `LABEL_MEM`
plusargs override the default files under `simulation/gesture_c3_validation`.

The RTL pass criterion is exact agreement with the corrected integer reference,
not agreement with the ground-truth label.  Two of the 24 saved samples are
legitimate model errors; reproducing those same errors in RTL is evidence that
the hardware arithmetic is faithful.

The updated RTL sources and testbench compile in Questa 2025.2 with zero errors
and zero warnings.  The 24-vector simulation itself is still pending because
the current machine could not check out a Questa `SALT_LICENSE_SERVER` license;
do not describe the RTL regression as passed until `run -all` completes.

## Remaining hardware closure

After RTL regression passes, capture the normalized 10000-bit feature stream at
`qcnn_start` with SignalTap.  Compare that exact mask with the Python integer
model before changing thresholds or retraining.  This separates camera/ROI
errors from classifier and RTL errors.
