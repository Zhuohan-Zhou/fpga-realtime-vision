#!/usr/bin/env python
"""Generate synthetic multi-QR test scenes + reference detection results.

Scenes (480x272, binary 0/1):
  scene0: 3 axis-aligned QRs, no noise
  scene1: 2 axis-aligned + 1 rotated 20 deg + 1 rotated 35 deg (4 codes)
  scene2: 3 QRs with mild perspective corners + salt-pepper noise
  scene3: 2 QRs with noise + concentric-ring / grid false-positive bait

Outputs:
  ref/scene{N}.png          visualization
  ref/scene{N}.bin          raw 480x272 binary (byte 0/1 per pixel)
  ref/scene{N}.npz          ground truth + detected quads + rectified bitmaps
"""

import argparse
import json
import os
import sys

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import qr_lib


def save_scene(idx, scene, qrs, out_dir):
    os.makedirs(out_dir, exist_ok=True)
    H, W = scene.shape
    # raw binary, one byte per pixel (matches how an RTL tb would read it)
    scene.tofile(os.path.join(out_dir, f"scene{idx}.bin"))
    # visualization PNG (black=0 -> dark, 1 -> white)
    img = Image.fromarray((1 - scene) * 255).convert("L")
    img.save(os.path.join(out_dir, f"scene{idx}.png"))
    # ground truth finder centers (in scene px)
    gt = []
    for q in qrs:
        if "corners" in q:
            (ax, ay), (bx, by), (cx, cy), (dx, dy) = q["corners"]
            m = qr_lib.qr_matrix(q["data"], version=q.get("version"))
            nm = m.shape[0]
            k = 3.5 / nm
            # corners = (TL, TR, BR, BL); finder centers are 3.5 modules in
            # from each code corner along its two adjacent edges
            tlx = ax + k * (bx - ax) + k * (dx - ax)
            tly = ay + k * (by - ay) + k * (dy - ay)
            trx = bx + k * (ax - bx) + k * (cx - bx)
            try_ = by + k * (ay - by) + k * (cy - by)
            blx = dx + k * (ax - dx) + k * (cx - dx)
            bly = dy + k * (ay - dy) + k * (cy - dy)
            gt.append({
                "data": q["data"],
                "tl": [tlx, tly],
                "tr": [trx, try_],
                "bl": [blx, bly],
            })
        else:
            m = qr_lib.qr_matrix(q["data"], version=q.get("version"))
            c = qr_lib.gt_centers(m, q["pos"], q["mod"], q.get("angle", 0))
            gt.append({
                "data": q["data"],
                "tl": list(c[0]),
                "tr": list(c[1]),
                "bl": list(c[2]),
            })
    with open(os.path.join(out_dir, f"scene{idx}.json"), "w") as f:
        json.dump({"qrs": gt}, f, indent=1)


def main():
    default_out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ref")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out-dir", default=default_out,
                        help="output directory (default: qrcode/ref)")
    args = parser.parse_args()
    out = os.path.abspath(args.out_dir)
    try:
        import qrcode as qrcode_package
        if not hasattr(qrcode_package, "QRCode"):
            raise ImportError("a local namespace named qrcode shadowed the package")
    except ImportError as exc:
        raise SystemExit(
            "Missing Python QR dependency. Install qrcode/requirements.txt "
            f"in the selected interpreter ({exc})."
        ) from exc
    scenes = []

    # scene 0: 3 axis-aligned QRs
    scenes.append([
        dict(data="HELLO-FPGA-0", pos=(10, 10), mod=6),
        dict(data="HELLO-FPGA-1", pos=(170, 90), mod=5),
        dict(data="HELLO-FPGA-2", pos=(320, 8), mod=5),
    ])
    # scene 1: 2 axis-aligned + 2 rotated
    scenes.append([
        dict(data="ROT-0", pos=(8, 8), mod=6),
        dict(data="ROT-1", pos=(307, 27), mod=5, angle=20),
        dict(data="ROT-2", pos=(196, 171), mod=3, angle=35),
    ])
    # scene 2: mild perspective + noise
    scenes.append([
        dict(data="PERSP-0", corners=[(36, 40), (196, 46), (190, 206), (30, 200)]),
        dict(data="PERSP-1", corners=[(260, 80), (420, 70), (430, 230), (270, 240)]),
    ])
    # scene 3: 2 QRs + false-positive bait (rings, grids) + noise
    scenes.append([
        dict(data="BAIT-0", pos=(12, 12), mod=6),
        dict(data="BAIT-1", pos=(250, 110), mod=5, angle=15),
    ])

    for i, qrs in enumerate(scenes):
        scene = qr_lib.make_scene(qrs, noise=0.001 if i >= 2 else 0.0)
        if i == 3:
            # concentric rings (classic 1:1:3:1:1 lookalike), local target
            yy, xx = np.mgrid[0:272, 0:480]
            r = np.sqrt((xx - 60) ** 2 + (yy - 240) ** 2).astype(int)
            scene[(r < 48) & (r % 12 < 3)] = 1
            # checkerboard
            scene[180:250, 400:480] = ((np.indices((70, 80)).sum(0) // 8) % 2)
        save_scene(i, scene, qrs, out)
        print(f"scene{i}: {len(qrs)} codes generated")


if __name__ == "__main__":
    main()
