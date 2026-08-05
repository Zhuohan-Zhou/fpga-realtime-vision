# qr_lib.py -- Python reference model for the ultra-low-cost FPGA QR pipeline.
#
# This mirrors, bit-for-bit where it matters, the RTL in ../rtl:
#   qr_finder_detect  : streaming run-length 1:1:3:1:1 detection
#   qr_finder_track   : cross-row candidate tracking (vertical coherence)
#   qr_verify_group   : merge, vertical verify, right-isosceles grouping,
#                       4th corner, anti-mirror timing check
#   qr_rectify        : incremental fixed-point bilinear mapping + 2x2 majority
#
# It is used to (a) validate the algorithm on synthetic multi-QR scenes,
# (b) quantify false-positive / false-negative rates, (c) later cross-check
# the RTL simulation outputs bit-for-bit.

import math
import numpy as np


# --------------------------------------------------------------------------
# 1. Binarization + streaming run-length finder detection (mirrors RTL)
# --------------------------------------------------------------------------

class StreamDetector:
    """Per-row streaming 1:1:3:1:1 detector. Feed binarized pixels (0/1)."""

    def __init__(self, min_run=2):
        self.min_run = min_run
        self.hist = []          # list of (color, length), oldest first, max 5
        self.hist_start = []    # absolute x where each hist run started
        self.prev_color = None
        self.run_len = 0
        self.run_start = 0      # absolute x where the current run started
        self.x = -1
        self.matches = []       # (center_x, half_width) for the current row

    def _check_window(self):
        # window: newest run is last. Pattern order: r4=oldest dark,
        # r3 light, r2 dark center, r1 light, r0 newest dark.
        c = [e[0] for e in self.hist]
        w = [e[1] for e in self.hist]
        if c != [1, 0, 1, 0, 1]:
            return
        if min(w) < self.min_run:
            return
        r4, r3, r2, r1, r0 = w
        a = max(r4, r0)
        # center ~3x outer, tolerance [2x, 6x] (antialiasing shrinks thin
        # rings on skewed/small patterns; later filters reject junk)
        if not (r2 >= (r4 << 1) and r2 <= (r4 * 6)):
            return
        if not (r2 >= (r0 << 1) and r2 <= (r0 * 6)):
            return
        # outer pair close
        if abs(r4 - r0) > a:
            return
        # white rings close to outer dark rings
        if abs(r3 - r4) > a or abs(r1 - r0) > a:
            return
        # center of run r2 (index 2) = cumulative before it + half its length
        s4 = self.hist_start[0]
        cx = s4 + w[0] + w[1] + w[2] // 2
        self.matches.append((cx, sum(w) // 2))

    def step(self, color):
        self.x += 1
        if color == self.prev_color:
            self.run_len += 1
        else:
            if self.prev_color is not None:
                self.hist.append((self.prev_color, self.run_len))
                self.hist_start.append(self.run_start)
                if len(self.hist) > 5:
                    self.hist.pop(0)
                    self.hist_start.pop(0)
                self._check_window()
            self.prev_color = color
            self.run_len = 1
            self.run_start = self.x

    def end_row(self):
        # flush the final run without window check (RTL does the same)
        self.hist = []
        self.hist_start = []
        self.prev_color = None
        self.run_len = 0
        self.run_start = 0
        self.x = -1
        self.matches = []


# --------------------------------------------------------------------------
# 2. Candidate tracking (mirrors qr_finder_track)
# --------------------------------------------------------------------------

class Cand:
    __slots__ = ("px", "pw", "first_y", "last_y", "missed", "cnt", "row_has")

    def __init__(self, x, w, y):
        self.px = x
        self.pw = w
        self.first_y = y
        self.last_y = y
        self.missed = 0
        self.cnt = 1
        self.row_has = False


class Tracker:
    def __init__(self, max_cands=8, max_miss=4, min_rows=6):
        self.max_cands = max_cands
        self.max_miss = max_miss
        self.min_rows = min_rows
        self.cands = []
        self.closed = []        # list of (x, y, w)

    def new_row(self):
        for c in self.cands:
            c.missed += 1
            c.row_has = False
        # close candidates that have been missed too long
        keep = []
        for c in self.cands:
            if c.missed > self.max_miss:
                self._maybe_close(c)
            else:
                keep.append(c)
        self.cands = keep

    def _maybe_close(self, c):
        h = c.last_y - c.first_y + 1
        # h is the number of rows that matched, not the pattern height
        # (antialiasing/skew lets only the center rows pass the ratio check).
        # Squareness is enforced later by the vertical 1:1:3:1:1 verification.
        if c.cnt >= self.min_rows and h <= 4 * c.pw:
            self.closed.append((c.px, (c.first_y + c.last_y) // 2, c.pw))

    def add_match(self, x, w, y):
        best = None
        best_d = 1 << 30
        for c in self.cands:
            if c.row_has:
                continue
            tol = max(4, c.pw // 4)
            d = abs(x - c.px)
            if d <= tol and abs(w - c.pw) <= c.pw // 2 + 1:
                if d < best_d:
                    best, best_d = c, d
        if best is not None:
            best.px = (best.px + x) // 2
            best.pw = (best.pw + w) // 2
            best.missed = 0
            best.cnt += 1
            best.last_y = y
            best.row_has = True
        elif len(self.cands) < self.max_cands:
            self.cands.append(Cand(x, w, y))

    def end_frame(self):
        for c in self.cands:
            self._maybe_close(c)
        self.cands = []
        out = self.closed
        self.closed = []
        return out


# --------------------------------------------------------------------------
# 3. Post-frame: merge, vertical verify, group, 4th corner, anti-mirror
# --------------------------------------------------------------------------

def merge_candidates(cands):
    merged = []
    cands = cands[:]
    while cands:
        base = cands.pop(0)
        i = 0
        while i < len(cands):
            c = cands[i]
            if abs(c[0] - base[0]) <= max(base[2], c[2]) // 2 and \
               abs(c[1] - base[1]) <= max(base[2], c[2]) // 2:
                base = ((base[0] + c[0]) // 2, (base[1] + c[1]) // 2,
                        (base[2] + c[2]) // 2)
                cands.pop(i)
            else:
                i += 1
        merged.append(base)
    return merged


def ratio_ok(w):
    r4, r3, r2, r1, r0 = w
    if min(w) < 2:
        return False
    a = max(r4, r0)
    if not (r2 >= r4 * 2 and r2 <= r4 * 6):
        return False
    if not (r2 >= r0 * 2 and r2 <= r0 * 6):
        return False
    if abs(r4 - r0) > a:
        return False
    if abs(r3 - r4) > a or abs(r1 - r0) > a:
        return False
    return True


def vertical_verify(frame, cx, cy, w):
    """Verify a finder-pattern candidate by run-length checking its column.
    Returns (True, refined_center_y) on success -- the refined center comes
    from the vertical run pattern itself, which is much more accurate than the
    tracker's few-row midpoint for skewed codes."""
    H, W = frame.shape
    y0, y1 = max(0, cy - 2 * w), min(H - 1, cy + 2 * w)
    col = [int(frame[y, cx]) for y in range(y0, y1 + 1)]
    runs = []
    cur, n = col[0], 1
    for v in col[1:]:
        if v == cur:
            n += 1
        else:
            runs.append((cur, n))
            cur, n = v, 1
    runs.append((cur, n))
    cum = 0                     # absolute offset of the window's oldest run
    for i in range(4, len(runs)):
        if i > 4:
            cum += runs[i - 5][1]
        c = [runs[j][0] for j in range(i - 4, i + 1)]
        w5 = [runs[j][1] for j in range(i - 4, i + 1)]
        # vertical crossings of a skewed finder compress one outer ring; use
        # the average of the two outer rings (mirrors what the RTL does)
        if c == [1, 0, 1, 0, 1] and ratio_ok_avg(w5):
            center_y = cum + w5[0] + w5[1] + w5[2] // 2
            if abs(y0 + center_y - cy) <= w // 4 + 1:
                return True, y0 + center_y
    return False, cy


def ratio_ok_avg(w):
    """Vertical-check variant: compare the center run against the AVERAGE of
    the two outer rings, with a wider [2x, 8x] band. Perspective/skew
    compresses one outer ring far more than the other, so per-side compares
    would reject real finder patterns."""
    r4, r3, r2, r1, r0 = w
    if min(w) < 2:
        return False
    a = (r4 + r0 + 1) // 2
    if not (r2 >= a * 2 and r2 <= a * 8):
        return False
    if abs(r4 - r0) > 2 * a:
        return False
    if abs(r3 - a) > a or abs(r1 - a) > a:
        return False
    return True


def group_quads(cands, frame=None, max_quads=4):
    quads = []
    n = len(cands)
    for i in range(n):
        for j in range(i + 1, n):
            for k in range(j + 1, n):
                pts = [cands[i], cands[j], cands[k]]
                wmax = max(p[2] for p in pts)
                wmin = min(p[2] for p in pts)
                if wmax > 2 * wmin + 1:
                    continue
                d = {}
                for (a, b) in ((0, 1), (0, 2), (1, 2)):
                    dx = pts[a][0] - pts[b][0]
                    dy = pts[a][1] - pts[b][1]
                    d[(a, b)] = dx * dx + dy * dy
                s = sorted((d[(0, 1)], d[(0, 2)], d[(1, 2)]))
                a2, b2, c2 = s
                if abs(a2 - b2) > a2 // 4:
                    continue
                if abs(c2 - 2 * a2) > a2 // 2:
                    continue
                # the two short sides share the right-angle vertex
                short = [p for p in ((0, 1), (0, 2), (1, 2))
                         if d[p] <= a2 + a2 // 4]
                if len(short) != 2:
                    continue
                common = set(short[0]) & set(short[1])
                if len(common) != 1:
                    continue
                tl_i = common.pop()
                others = (set(short[0]) | set(short[1])) - {tl_i}
                tr_i, bl_i = tuple(others)
                tl = (pts[tl_i][0], pts[tl_i][1])
                tr = (pts[tr_i][0], pts[tr_i][1])
                bl = (pts[bl_i][0], pts[bl_i][1])
                br = (tr[0] + bl[0] - tl[0], tr[1] + bl[1] - tl[1])
                # in-frame sanity (finder centers + 4th corner)
                pts4 = [tl, tr, bl, br]
                if any(not (-20 <= p[0] <= 500 and -20 <= p[1] <= 292)
                       for p in pts4):
                    continue
                # BR quiet-zone check: 4 modules of white beyond the code
                # corner in both directions (code corner = BR + 3.5 mod)
                if frame is not None and not _br_quiet_ok(frame, tl, tr, bl, br,
                                                          wmax):
                    continue
                quads.append(dict(tl=tl, tr=tr, bl=bl, br=br, w=wmax,
                                  idx=([i, j, k][tl_i], [i, j, k][tr_i],
                                       [i, j, k][bl_i])))
    # sort by area desc, drop overlaps, cap at max_quads
    def area(q):
        dx = q["tr"][0] - q["tl"][0]
        dy = q["tr"][1] - q["tl"][1]
        return dx * dx + dy * dy
    quads.sort(key=area, reverse=True)
    sel = []
    sel_idx = []
    for q in quads:
        cx = (q["tl"][0] + q["br"][0]) // 2
        cy = (q["tl"][1] + q["br"][1]) // 2
        r = int(math.sqrt(area(q))) // 2
        if any(abs(cx - o[0]) < r and abs(cy - o[1]) < r for o in sel):
            continue
        if any(set(q["idx"]) & set(o) for o in sel_idx):
            continue
        sel.append((cx, cy))
        sel_idx.append(set(q["idx"]))
        if len(sel) >= max_quads:
            break
    return quads[:len(sel)]


def _br_quiet_ok(frame, tl, tr, bl, br, w):
    H, W = frame.shape
    tl = np.array(tl, dtype=float)
    tr = np.array(tr, dtype=float)
    bl = np.array(bl, dtype=float)
    br = np.array(br, dtype=float)
    mod = w / 3.5
    ux = (tr - tl) / max(1e-6, math.sqrt((tr[0] - tl[0]) ** 2 +
                                         (tr[1] - tl[1]) ** 2))
    uy = (bl - tl) / max(1e-6, math.sqrt((bl[0] - tl[0]) ** 2 +
                                         (bl[1] - tl[1]) ** 2))
    # code corner is 3.5 modules past the finder center; quiet extends 4 more.
    # Sample the inner quiet band (1.5..3.5 modules past the corner); out-of-
    # frame samples count as non-white (reject clipped/absurd quads).
    white = 0
    total = 0
    for k in (5.0, 6.0, 7.0):
        for axis in (ux, uy):
            p = br + axis * (k * mod)
            xi, yi = int(round(p[0])), int(round(p[1]))
            if not (0 <= xi < W and 0 <= yi < H):
                total += 1
                continue
            total += 1
            if int(frame[yi, xi]) == 0:
                white += 1
    return white * 2 >= total


def timing_orientation(frame, q, w):
    """Sample the timing row/column 3 modules from the TL finder center.
    True = assignment (tr, bl) is code-correct; False = transposed."""
    tl = np.array(q["tl"], dtype=float)
    tr = np.array(q["tr"], dtype=float)
    bl = np.array(q["bl"], dtype=float)
    # module size along each quad axis: finder centers are 14 modules apart
    # for v1 (N=21); using the leg length is more accurate than the horizontal
    # scan width when the code is rotated/skewed
    lux = math.sqrt((tr[0] - tl[0]) ** 2 + (tr[1] - tl[1]) ** 2)
    luy = math.sqrt((bl[0] - tl[0]) ** 2 + (bl[1] - tl[1]) ** 2)
    mod_x = lux / 14.0
    mod_y = luy / 14.0
    ux = (tr - tl) / max(1e-6, lux)
    uy = (bl - tl) / max(1e-6, luy)
    H, W = frame.shape

    def sample_line(base, axis, pitch, nmods=7, start=5):
        vals = []
        for k in range(start, start + nmods):
            p = base + axis * (k + 0.0) * pitch
            xi, yi = int(round(p[0])), int(round(p[1]))
            if 0 <= xi < W and 0 <= yi < H:
                vals.append(int(frame[yi, xi]))
        return vals

    hrow = sample_line(tl + uy * (3.0 * mod_y), ux, mod_x)
    vcol = sample_line(tl + ux * (3.0 * mod_x), uy, mod_y)

    def eq_pairs(v):
        return sum(1 for a, b in zip(v, v[1:]) if a == b)

    h_eq, v_eq = eq_pairs(hrow), eq_pairs(vcol)
    if h_eq == 0 and v_eq == 0:
        return True
    if h_eq == 0 and v_eq > 0:
        return True
    if v_eq == 0 and h_eq > 0:
        return False
    return h_eq <= v_eq


def full_detect(frame, min_run=2, min_rows=6, max_quads=4,
                vertical=True, orientation=True):
    H, W = frame.shape
    det = StreamDetector(min_run=min_run)
    trk = Tracker(min_rows=min_rows)
    for y in range(H):
        trk.new_row()
        for x in range(W):
            det.step(int(frame[y, x]))
        for (mx, mw) in det.matches:
            trk.add_match(mx, mw, y)
        det.end_row()
    cands = trk.end_frame()
    cands = merge_candidates(cands)
    if vertical:
        refined = []
        for c in cands:
            ok, rcy = vertical_verify(frame, c[0], c[1], c[2])
            if ok:
                refined.append((c[0], rcy, c[2]))
        cands = refined
    quads = group_quads(cands, frame=frame, max_quads=max_quads)
    if orientation:
        for q in quads:
            if not timing_orientation(frame, q, q["w"]):
                q["tr"], q["bl"] = q["bl"], q["tr"]
    return cands, quads


# --------------------------------------------------------------------------
# 4. Rectification (incremental fixed-point bilinear + 2x2 majority)
# --------------------------------------------------------------------------

def rectify(frame, q, osz=128, quiet=4):
    H, W = frame.shape
    tl = np.array(q["tl"], dtype=float)
    tr = np.array(q["tr"], dtype=float)
    bl = np.array(q["bl"], dtype=float)
    w7 = 2.0 * q["w"]                    # full finder width = 7 modules
    mod = w7 / 7.0
    # leg lengths in modules = |TR-TL|/mod = N-7 (14 for v1)
    n_leg_x = math.sqrt((tr[0] - tl[0]) ** 2 + (tr[1] - tl[1]) ** 2) / mod
    n_leg_y = math.sqrt((bl[0] - tl[0]) ** 2 + (bl[1] - tl[1]) ** 2) / mod
    n_code = (n_leg_x + n_leg_y) / 2.0 + 7.0   # full code width in modules
    span = n_code + 2 * quiet            # modules covered by output
    scale = span / float(osz)
    # direction vectors in PIXELS PER MODULE (leg length = N-7 = 14 modules
    # for v1); dividing by `mod` instead would stretch the mapping by ~14x
    ux = (tr - tl) / max(1e-6, n_leg_x)
    uy = (bl - tl) / max(1e-6, n_leg_y)
    out = np.zeros((osz, osz), dtype=np.uint8)
    for oy in range(osz):
        t = (oy + 0.5) * scale - quiet - 3.5
        ax = tl[0] + uy[0] * t
        ay = tl[1] + uy[1] * t
        bx = tr[0] + uy[0] * t
        by = tr[1] + uy[1] * t
        for ox in range(osz):
            s = (ox + 0.5) * scale - quiet - 3.5
            sx = ax + ux[0] * s
            sy = ay + ux[1] * s
            xi = int(math.floor(sx))
            yi = int(math.floor(sy))
            v = 0
            for (dy, dx) in ((0, 0), (0, 1), (1, 0), (1, 1)):
                if 0 <= xi + dx < W and 0 <= yi + dy < H:
                    v += int(frame[yi + dy, xi + dx])
            out[oy, ox] = 1 if v >= 2 else 0
    return out


# --------------------------------------------------------------------------
# 5. Scene generation helpers
# --------------------------------------------------------------------------

def qr_matrix(data, version=None, ec="M"):
    import qrcode
    from qrcode.constants import ERROR_CORRECT_L, ERROR_CORRECT_M, ERROR_CORRECT_Q, ERROR_CORRECT_H
    ec_map = {"L": ERROR_CORRECT_L, "M": ERROR_CORRECT_M,
              "Q": ERROR_CORRECT_Q, "H": ERROR_CORRECT_H}
    q = qrcode.QRCode(version=version, error_correction=ec_map[ec],
                      box_size=1, border=0)
    q.add_data(data)
    q.make(fit=True)
    return np.array(q.get_matrix(), dtype=np.uint8)


def render_qr_affine(scene, m, pos, mod_px, angle_deg=0, quiet=4):
    n = m.shape[0] + 2 * quiet
    grid = np.zeros((n, n), dtype=np.float64)
    grid[quiet:quiet + m.shape[0], quiet:quiet + m.shape[1]] = m
    H, W = scene.shape
    cx = (n - 1) / 2.0
    a = math.radians(angle_deg)
    ca, sa = math.cos(a), math.sin(a)
    x0, y0 = pos
    x1 = min(W, x0 + int(n * mod_px) + 1)
    y1 = min(H, y0 + int(n * mod_px) + 1)
    for y in range(max(0, y0), y1):
        for x in range(max(0, x0), x1):
            xu = (x - x0) / mod_px - cx
            yu = (y - y0) / mod_px - cx
            u = ca * xu + sa * yu + cx
            v = -sa * xu + ca * yu + cx
            if 0 <= u < n - 1 and 0 <= v < n - 1:
                u0, v0 = int(u), int(v)
                fu, fv = u - u0, v - v0
                val = ((1 - fv) * ((1 - fu) * grid[v0, u0] + fu * grid[v0, u0 + 1]) +
                       fv * ((1 - fu) * grid[v0 + 1, u0] + fu * grid[v0 + 1, u0 + 1]))
                if val > 0.5:
                    scene[y, x] = 1


def render_qr_homography(scene, m, corners, quiet=4):
    """Render QR (with quiet zone) into `corners` (code TL,TR,BR,BL) using the
    same bilinear forward map as qr_rectify.v: param (s,t) in [0,1] maps to
    P = (1-t)((1-s)A + sB) + t((1-s)D + sC). For each scene pixel inside the
    bounding box the inverse (s,t) is found by fixed-point iteration."""
    n = m.shape[0] + 2 * quiet
    grid = np.zeros((n, n), dtype=np.float64)
    grid[quiet:quiet + m.shape[0], quiet:quiet + m.shape[1]] = m
    (ax, ay), (bx, by), (cx, cy), (dx, dy) = corners
    H, W = scene.shape
    x0 = int(min(ax, bx, cx, dx)); x1 = int(max(ax, bx, cx, dx))
    y0 = int(min(ay, by, cy, dy)); y1 = int(max(ay, by, cy, dy))
    # affine part: P(s,t) = A + s*(B-A) + t*(D-A)  (exact for parallelograms,
    # a fine approximation of the bilinear map for mild perspective)
    dxs = bx - ax
    dxt = dx - ax
    dys = by - ay
    dyt = dy - ay
    det = dxs * dyt - dxt * dys
    for yi in range(max(0, y0), min(H, y1 + 1)):
        yf = float(yi)
        for xi in range(max(0, x0), min(W, x1 + 1)):
            xf = float(xi)
            ex = xf - ax
            ey = yf - ay
            s = (ex * dyt - ey * dxt) / det
            t = (ey * dxs - ex * dys) / det
            if s <= 0 or t <= 0 or s >= 1 or t >= 1:
                continue
            u = quiet + s * m.shape[0]
            v = quiet + t * m.shape[0]
            u0 = min(int(u), n - 2)
            v0 = min(int(v), n - 2)
            fu = u - u0
            fv = v - v0
            val = ((1 - fv) * ((1 - fu) * grid[v0, u0] + fu * grid[v0, u0 + 1]) +
                   fv * ((1 - fu) * grid[v0 + 1, u0] + fu * grid[v0 + 1, u0 + 1]))
            if val > 0.5:
                scene[yi, xi] = 1


def make_scene(qrs, W=480, H=272, noise=0.002, seed=12345):
    rng = np.random.default_rng(seed)
    scene = np.zeros((H, W), dtype=np.uint8)
    for q in qrs:
        m = qr_matrix(q["data"], version=q.get("version"))
        if "corners" in q:
            render_qr_homography(scene, m, q["corners"])
        else:
            render_qr_affine(scene, m, q["pos"], q["mod"],
                             angle_deg=q.get("angle", 0))
    if noise > 0:
        n = int(H * W * noise)
        xs = rng.integers(0, W, n)
        ys = rng.integers(0, H, n)
        scene[ys, xs] = 1 - scene[ys, xs]
    return scene


def gt_centers(m, pos, mod_px, angle_deg=0):
    n = m.shape[0] + 8
    quiet = 4
    cx = (n - 1) / 2.0
    a = math.radians(angle_deg)
    ca, sa = math.cos(a), math.sin(a)
    out = []
    q = quiet + 3.5
    for (u, v) in ((q, q), (m.shape[0] + quiet - 3.5, q),
                   (q, m.shape[0] + quiet - 3.5)):
        dx = (u - cx) * mod_px
        dy = (v - cx) * mod_px
        x = pos[0] + ca * dx - sa * dy + cx * mod_px
        y = pos[1] + sa * dx + ca * dy + cx * mod_px
        out.append((x, y))
    return out
