"""Scores cut-out mattes against the true ones.

For each case in <cases>/cases.json, compares mattes with the truth (<cases>/<case>.alpha.png): the
platform's (<out>/<case>.subject.pam), the cut-out's (<out>/<case>.cutout.pam) and any others
named as <suffix>=<label> (<out>/<case>.<suffix>.pam):

  SAD     sum of absolute differences, in thousands of whole pixels
  MSE     mean squared difference, x1000
  edge    mean squared difference within 8 px of the truth's partly see-through pixels, x1000
  grad    difference of the mattes' gradients (Gaussian derivative, sigma 1.4), in thousands
  miss    share (%) of the subject (truth over half) the matte leaves out
  extra   area (% of the subject's) the matte takes in that isn't the subject
  colour  RMS colour error (0..255) of the cut-out laid on a new backdrop, against the true
          subject's colours on it, within the edge band: what the backdrop's colour left in
          see-through parts adds

Prints a table per kind of case (mean over its cases) and the cases the cut-out does worst on.
Writes every number to <out>/scores.csv.

Usage: python3 score.py <cases dir> <out dir> [<suffix>=<label>...]
"""

import csv
import json
import sys
from pathlib import Path

import numpy as np
from PIL import Image

NEW_BACKDROP = np.array([0, 170, 80], np.float32)
METRICS = ["SAD", "MSE", "edge", "grad", "miss", "extra", "colour"]


def read_pam(path):
    data = Path(path).read_bytes()
    end = data.index(b"ENDHDR\n") + 7
    head = dict(line.split(" ", 1) for line in data[:end].decode().splitlines()[1:-1])
    w, h, depth = int(head["WIDTH"]), int(head["HEIGHT"]), int(head["DEPTH"])
    return np.frombuffer(data[end:], np.uint8).reshape(h, w, depth)


def shift_sum(a, kernel, axis):
    r = len(kernel) // 2
    padded = np.pad(a, [(r, r) if i == axis else (0, 0) for i in range(a.ndim)], mode="edge")
    n = a.shape[axis]
    return sum(k * np.take(padded, np.arange(i, i + n), axis=axis) for i, k in enumerate(kernel))


def gradient(a, sigma=1.4):
    x = np.arange(-int(3 * sigma + 0.5), int(3 * sigma + 0.5) + 1, dtype=np.float32)
    g = np.exp(-x * x / (2 * sigma * sigma))
    g /= g.sum()
    d = -x * g / (sigma * sigma)
    d /= np.abs(d).sum() / 2
    gx = shift_sum(shift_sum(a, d, 1), g, 0)
    gy = shift_sum(shift_sum(a, g, 1), d, 0)
    return np.hypot(gx, gy)


def near(mask, r):
    out = mask.copy()
    for axis in (0, 1):
        grown = out.copy()
        for s in range(1, r + 1):
            grown |= np.roll(out, s, axis=axis) | np.roll(out, -s, axis=axis)
        out = grown
    return out


def score(matte, truth, picture, fg):
    a, t = matte.astype(np.float32) / 255, truth.astype(np.float32) / 255
    band = near((t > 0.02) & (t < 0.98), 8)
    if not band.any():
        band = near(t > 0.5, 2) & ~near(t <= 0.5, 2) | near(t <= 0.5, 2) & ~near(t > 0.5, 2)
    subject = max(1, int((t > 0.5).sum()))
    ours = picture * a[..., None] + NEW_BACKDROP * (1 - a[..., None])
    true = fg * t[..., None] + NEW_BACKDROP * (1 - t[..., None])
    return {
        "SAD": float(np.abs(a - t).sum() / 1000),
        "MSE": float(((a - t) ** 2).mean() * 1000),
        "edge": float(((a - t)[band] ** 2).mean() * 1000) if band.any() else 0.0,
        "grad": float(((gradient(a) - gradient(t)) ** 2).sum() / 1000),
        "miss": 100 * float(((t > 0.5) & (a <= 0.5)).sum()) / subject,
        "extra": 100 * float(((t <= 0.5) & (a > 0.5)).sum()) / subject,
        "colour": float(np.sqrt(((ours - true)[band] ** 2).mean())) if band.any() else 0.0,
    }


def main():
    cases_dir, out = Path(sys.argv[1]), Path(sys.argv[2])
    sources = [("platform", "subject"), ("cut-out", "cutout")]
    sources += [tuple(reversed(a.split("=", 1))) for a in sys.argv[3:]]
    cases = json.loads((cases_dir / "cases.json").read_text())
    rows = []
    for c in cases:
        name = c["case"]
        truth = np.asarray(Image.open(cases_dir / f"{name}.alpha.png").convert("L"))
        picture = np.asarray(Image.open(cases_dir / f"{name}.png").convert("RGB"), np.float32)
        fg = np.asarray(Image.open(cases_dir / f"{name}.fg.png").convert("RGB"), np.float32)
        for source, suffix in sources:
            matte = read_pam(out / f"{name}.{suffix}.pam")[..., 0]
            rows.append({"case": name, "kind": c["kind"], "matte": source, **score(matte, truth, picture, fg)})
    with open(out / "scores.csv", "w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=["case", "kind", "matte", *METRICS])
        writer.writeheader()
        writer.writerows(rows)
    kinds = list(dict.fromkeys(c["kind"] for c in cases))
    print(f"{'kind':<10} {'matte':<12} {'cases':>5} " + " ".join(f"{m:>7}" for m in METRICS))
    for kind in kinds + ["all"]:
        for source, _ in sources:
            pick = [r for r in rows if (kind == "all" or r["kind"] == kind) and r["matte"] == source]
            means = [np.mean([r[m] for r in pick]) for m in METRICS]
            print(f"{kind:<10} {source:<12} {len(pick):>5} " + " ".join(f"{v:>7.2f}" for v in means))
    print("\nworst cut-outs by SAD:")
    worst = sorted((r for r in rows if r["matte"] == "cut-out"), key=lambda r: -r["SAD"])[:8]
    for r in worst:
        base = next(p for p in rows if p["case"] == r["case"] and p["matte"] == "platform")
        print(f"  {r['case']:<24} SAD {r['SAD']:7.2f} (platform {base['SAD']:7.2f})  miss {r['miss']:5.1f}%  extra {r['extra']:5.1f}%")


if __name__ == "__main__":
    main()
