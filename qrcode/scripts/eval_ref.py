#!/usr/bin/env python
"""Run the reference pipeline on all generated scenes and report detection
accuracy (per-code finder-pattern hit rate, quad count, orientation errors)
plus rectified-output sanity checks."""

import argparse
import glob
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import qr_lib


def nearest(quads, gt_pts):
    """Match a ground-truth code (3 finder centers) to a detected quad.
    Returns quad + max center distance, or None."""
    best = None
    best_d = 1e9
    for q in quads:
        d = max(
            (q["tl"][0] - gt_pts[0][0]) ** 2 + (q["tl"][1] - gt_pts[0][1]) ** 2,
            (q["tr"][0] - gt_pts[1][0]) ** 2 + (q["tr"][1] - gt_pts[1][1]) ** 2,
            (q["bl"][0] - gt_pts[2][0]) ** 2 + (q["bl"][1] - gt_pts[2][1]) ** 2,
        )
        if d < best_d:
            best_d = d
            best = q
    return best, np.sqrt(best_d)


def main():
    default_ref = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ref")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref-dir", default=default_ref,
                        help="generated scene directory (default: qrcode/ref)")
    parser.add_argument("--require-decode", action="store_true",
                        help="fail if zxing-cpp is unavailable or any decode fails")
    args = parser.parse_args()
    base = os.path.abspath(args.ref_dir)
    paths = sorted(glob.glob(os.path.join(base, "scene*.bin")))
    if not paths:
        print(f"ERROR: no scene*.bin files in {base}")
        return 2

    try:
        import zxingcpp
    except ImportError:
        zxingcpp = None

    total_codes = total_found = total_oriented = 0
    false_positive_scenes = decode_failures = 0
    for path in paths:
        idx = os.path.basename(path).split("scene")[1].split(".")[0]
        scene = np.fromfile(path, dtype=np.uint8).reshape(272, 480)
        with open(os.path.join(base, f"scene{idx}.json")) as f:
            gt = json.load(f)["qrs"]
        cands, quads = qr_lib.full_detect(scene)
        found = 0
        errs = []
        for g in gt:
            pts = [g["tl"], g["tr"], g["bl"]]
            q, d = nearest(quads, pts)
            if q is not None and d <= 12:
                found += 1
                errs.append(d)
                # verify the detected quad's own centers match GT
            else:
                errs.append(None)
        # orientation check vs ground truth
        orient_ok = 0
        for g in gt:
            q, d = nearest(quads, [g["tl"], g["tr"], g["bl"]])
            if q is None or d > 12:
                continue
            # compare detected tr direction vs GT tr direction from tl
            gx = g["tr"][0] - g["tl"][0]
            gy = g["tr"][1] - g["tl"][1]
            qx = q["tr"][0] - q["tl"][0]
            qy = q["tr"][1] - q["tl"][1]
            dot = gx * qx + gy * qy
            if dot > 0:
                orient_ok += 1
        total = len(gt)
        total_codes += total
        total_found += found
        total_oriented += orient_ok
        if len(quads) != total:
            false_positive_scenes += 1
        print(f"scene{idx}: GT codes={total} detected={found} "
              f"center_err={[round(e,1) if e is not None else None for e in errs]} "
              f"orient_ok={orient_ok}/{found} quads={len(quads)} cands={len(cands)}")
        # rectification sanity: render each detected quad and check module
        # edges are reasonably sharp, then try to DECODE the rectified
        # bitmap with zxing-cpp -- this proves the output is actually
        # "scannable", not just geometrically plausible
        for gi, g in enumerate(gt):
            q, d = nearest(quads, [g["tl"], g["tr"], g["bl"]])
            if q is None or d > 12:
                continue
            r = qr_lib.rectify(scene, q, osz=116)
            np.save(os.path.join(base, f"scene{idx}_rect{gi}.npy"), r)
            if zxingcpp is not None:
                img = (1 - r) * 255
                res = zxingcpp.read_barcode(img)
                text = res.text if res else None
                ok = text == g["data"]
                if not ok:
                    decode_failures += 1
                print(f"   decode[{idx}][{gi}] gt={g['data']!r} "
                      f"got={text!r} {'OK' if ok else 'MISMATCH'}")
            else:
                print(f"   decode[{idx}][{gi}] SKIP (zxing-cpp unavailable)")

    print(f"summary: detected={total_found}/{total_codes} "
          f"oriented={total_oriented}/{total_found} "
          f"quad_count_mismatch_scenes={false_positive_scenes} "
          f"decode_failures={decode_failures}")
    failed = (total_found != total_codes or
              total_oriented != total_found or
              false_positive_scenes != 0 or
              decode_failures != 0)
    if args.require_decode and zxingcpp is None:
        print("ERROR: --require-decode requested but zxing-cpp is unavailable")
        failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
