#!/usr/bin/env python3
"""Drawing engine against CoreGraphics and an exact reference: coverage of fills, strokes and clips,
and a busy page's time.

    oracle.py compare --tool <drawtool> --cg <cg_oracle> [--out <dir>]
        Renders every scene below with both, and works out its exact coverage (exact.py). Ours
        is rendered twice: with curves flattened within 0.001 px, which tests the geometry, and
        at the engine's default tolerance (0.05 px). A scene passes when
          - fine, every pixel is within 1/255 of exact (1.5 with the reference's own rounding);
          - at the default, every pixel is within the flattening bound (0.05 px, 13/255) of exact;
          - fine, every pixel is within 1/255 of CoreGraphics, or CoreGraphics is the one wrong:
            further from exact than ours.
        The last columns count the pixels more than 1/255 from CoreGraphics and how far
        CoreGraphics is from exact; the notes say why it differs. Writes a failing scene's
        renderings to --out and exits non-zero when any scene fails.

    oracle.py time --tool <drawtool> --cg <cg_oracle>
        Times every scene with both (drawn onto a cleared page and made 8-bit RGBA), the two
        interleaved over 5 rounds, and how many times as long ours takes (medians).

    oracle.py bench --tool <drawtool> --cg <cg_oracle> [--cores N] [--stages <drawtool>] [--json <file>]
                    [--simulator <udid>]
        The bench pages (drawtool page: busy, text, lines, paint, transparency; A4 at 150 dpi),
        ours whole on one thread, in bands of 64 rows on one thread and on every core, and
        CoreGraphics, interleaved over 5 rounds: median and spread, the first drawing (cold), and
        ours' allocations and heap in a warm drawing. Bands must give the whole page's bytes. The
        text page is set in --font (default the test media's Lato Regular).
        Then the small scenes as `time` does. --stages names a drawtool built with the
        `stage-times` feature, for where the time goes; --json keeps every number. --simulator runs
        both in that booted iOS simulator (xcrun simctl spawn; tools built for it).

    oracle.py scenes <dir>
        Writes the small scenes into dir (the device bench's, scripts/engine_bench/run.sh --draw).

`drawtool` is core/draw/examples/drawtool.rs (cargo build --release -p dovo_draw --example
drawtool --features script); `cg_oracle` is cg_oracle.swift here (see its first lines). Needs numpy.
The oracle is only ever run, never part of the app.
"""
import argparse
import json
import math
import os
import subprocess
import sys
import tempfile

import numpy as np

import exact


def circle(cx, cy, r):
    k = 0.5522847498 * r
    return (f"m {cx + r} {cy}\nc {cx + r} {cy + k} {cx + k} {cy + r} {cx} {cy + r}\n"
            f"c {cx - k} {cy + r} {cx - r} {cy + k} {cx - r} {cy}\n"
            f"c {cx - r} {cy - k} {cx - k} {cy - r} {cx} {cy - r}\n"
            f"c {cx + k} {cy - r} {cx + r} {cy - k} {cx + r} {cy}\nz\n")


def star(cx, cy, r, n=5):
    pts = [(cx + r * math.sin(i * 2 % n * 2 * math.pi / n), cy - r * math.cos(i * 2 % n * 2 * math.pi / n)) for i in range(n)]
    return f"m {pts[0][0]} {pts[0][1]}\n" + "".join(f"l {x} {y}\n" for x, y in pts[1:]) + "z\n"


ZIGZAG = "m 12.3 20.6\nl 30.1 60.2\nl 45.7 18.9\nl 62.2 70.4\nl 80.9 25.3\n"
CURVE = "m 10.5 70.25\nc 20 5 60 110 90.5 30.75\nq 60 10 40 40\n"
ROT = "ctm 0.9659 0.2588 -0.2588 0.9659 18.3 -9.1"
SKEW = "ctm 1.2 0.1 0.45 0.8 -4.6 6.2"

# Where CoreGraphics is not exact (each measured against exact.py on these scenes):
CG_EDGES = "CG's edge coverage is approximate: up to 5/255 off on straight edges"
CG_CURVES = "CG flattens curves more coarsely: up to 20/255 off"
CG_THIN = "CG under-covers strokes under 2 px: half of their area or less"
CG_DASH = "CG measures dashes along its coarse chords: dash ends drift up to 0.4 px"
CG_HAIR = "CG draws nothing at width 0; drawn here as its 1 px device pen, which it under-covers"

# (name, scene, note on CoreGraphics), the notes set below
SCENES = []


def scene(name, body):
    SCENES.append((name, "size 100 100\n" + body))


scene("rect_off_grid", "m 10.3 12.7\nl 80.6 12.7\nl 80.6 70.15\nl 10.3 70.15\nz\nfill nonzero\n")
scene("triangle_thin", "m 5.5 5.25\nl 94.75 40.5\nl 6.25 9.5\nz\nfill nonzero\n")
scene("star_nonzero", star(50.4, 50.3, 44) + "fill nonzero\n")
scene("star_evenodd", star(50.4, 50.3, 44) + "fill evenodd\n")
scene("circle_curves", circle(50.3, 49.6, 37.2) + "fill nonzero\n")
scene("small_circle", circle(20.5, 20.25, 2.3) + "fill nonzero\n")
scene("rings_evenodd", circle(50, 50, 40) + circle(50, 50, 25.5) + circle(50, 50, 10.2) + "fill evenodd\n")
scene("cubic_loop", "m 10 80\nc 120 -30 -20 -30 90 80\nz\nfill nonzero\n")
scene("quads", "m 10 90\nq 50 -60 90 90\nq 50 40 10 90\nz\nfill evenodd\n")
scene("rotated_fill", ROT + "\n" + circle(45, 45, 30) + star(45, 45, 20) + "fill evenodd\n")
scene("skewed_fill", SKEW + "\nm 10 10\nl 70 15\nl 60 70\nl 15 60\nz\nfill nonzero\n")
for cap in ("butt", "round", "square"):
    for join in ("miter", "round", "bevel"):
        scene(f"stroke_{cap}_{join}", ZIGZAG + f"stroke 7.5 {cap} {join} 10\n")
scene("stroke_miter_limit_cut", "m 10 80\nl 50 20\nl 90 80\nstroke 8 butt miter 1.5\n")
scene("stroke_miter_limit_kept", "m 10 80\nl 50 20\nl 90 80\nstroke 8 butt miter 4\n")
scene("stroke_closed", "m 20.5 20.5\nl 80.25 25\nl 70 80.5\nl 25 75\nz\nstroke 6 butt miter 10\n")
scene("stroke_curve", CURVE + "stroke 5 round round 10\n")
scene("stroke_circle", circle(50.2, 50.4, 30) + "stroke 9 butt miter 10\n")
scene("stroke_thin", ZIGZAG + "stroke 0.5 butt miter 10\n")
scene("stroke_one", ZIGZAG + "stroke 1 round round 10\n")
scene("stroke_wide", "m 20 50\nl 80 52\nstroke 30 round round 10\n")
scene("stroke_rotated", ROT + "\n" + ZIGZAG + "stroke 5 square bevel 10\n")
scene("stroke_skewed", SKEW + "\n" + CURVE + "stroke 4 butt round 10\n")
scene("dash_butt", ZIGZAG + "stroke 4 butt miter 10 0 9 4\n")
scene("dash_round_phase", ZIGZAG + "stroke 4 round round 10 5.5 9 4 2 4\n")
scene("dash_closed", circle(50, 50, 35) + "stroke 5 butt miter 10 3 12 6\n")
scene("dash_odd_array", "m 10 50\nl 90 50\nstroke 6 square miter 10 0 7\n")
scene("hairline", ZIGZAG + "stroke 0 butt miter 10\n")
scene("hairline_rotated", ROT + "\n" + CURVE + "stroke 0 butt miter 10\n")
scene("clip_rect_fill", "m 20.5 20.5\nl 79.5 20.5\nl 79.5 79.5\nl 20.5 79.5\nz\nclip nonzero\n" + circle(50, 50, 45) + "fill nonzero\n")
scene("clip_nested", circle(40, 50, 35) + "clip nonzero\n" + circle(60, 50, 35) + "clip nonzero\n"
      "m 0 0\nl 100 0\nl 100 100\nl 0 100\nz\nfill nonzero\n")
scene("clip_evenodd_stroke", star(50, 50, 45) + "clip evenodd\n" + ZIGZAG + "stroke 10 round round 10\n")
scene("clip_pop", circle(30, 30, 20) + "clip nonzero\nunclip\n" + circle(60, 60, 30) + "fill nonzero\n")

NOTES = {CG_EDGES: "triangle_thin star_nonzero star_evenodd skewed_fill stroke_butt_miter stroke_butt_bevel "
                   "stroke_square_miter stroke_square_bevel stroke_miter_limit_cut stroke_miter_limit_kept "
                   "stroke_closed stroke_rotated",
         CG_CURVES: "circle_curves small_circle rings_evenodd cubic_loop quads rotated_fill stroke_butt_round "
                    "stroke_round_miter stroke_round_round stroke_round_bevel stroke_square_round stroke_curve "
                    "stroke_circle stroke_wide stroke_skewed dash_round_phase clip_nested clip_evenodd_stroke clip_pop",
         CG_THIN: "stroke_thin stroke_one",
         CG_DASH: "dash_closed",
         CG_HAIR: "hairline hairline_rotated"}
SCENES = [(name, body, next((n for n, names in NOTES.items() if name in names.split()), "")) for name, body in SCENES]


def read_pam(path):
    data = open(path, "rb").read()
    head, _, body = data.partition(b"ENDHDR\n")
    fields = dict(line.split(b" ", 1) for line in head.split(b"\n")[1:] if b" " in line)
    w, h = int(fields[b"WIDTH"]), int(fields[b"HEIGHT"])
    return w, h, body[3::4]


FINE = 0.001
DEFAULT = 0.05
EXACT_BOUND = 1.5  # 1/255, and half of that for the reference's own rounding
FLAT_BOUND = DEFAULT * 255 + 1


def coverage(path):
    w, h, a = read_pam(path)
    return np.frombuffer(a, dtype=np.uint8).reshape(h, w).astype(float)


def compare(args):
    out = args.out or tempfile.mkdtemp(prefix="draw-oracle-")
    os.makedirs(out, exist_ok=True)
    failed = 0
    print(f"{'scene':24} {'fine':>5} {'0.05':>6} {'cg':>7} {'>1 cg':>6}  result")
    with tempfile.TemporaryDirectory() as tmp:
        for name, body, note in SCENES:
            src = os.path.join(tmp, name + ".txt")
            open(src, "w").write(body)
            files = {k: os.path.join(tmp, f"{name}.{k}.pam") for k in ("fine", "ours", "cg")}
            subprocess.run([args.tool, "render", src, files["fine"], str(FINE)], check=True)
            subprocess.run([args.tool, "render", src, files["ours"]], check=True)
            subprocess.run([args.cg, "render", src, files["cg"]], check=True)
            fine, ours, cg = (coverage(files[k]) for k in ("fine", "ours", "cg"))
            ref = exact.Scene(body).coverage() * 255
            fine_err, ours_err, cg_err = abs(fine - ref), abs(ours - ref), abs(cg - ref)
            apart = abs(fine - cg) > 1
            ok = fine_err.max() <= EXACT_BOUND and ours_err.max() <= FLAT_BOUND and not (apart & (cg_err <= fine_err)).any()
            failed += not ok
            print(f"{name:24} {fine_err.max():5.2f} {ours_err.max():6.2f} {cg_err.max():7.2f} {apart.sum():6}  "
                  + ("ok" if ok else "FAIL") + (f"  ({note})" if note else ""))
            if not ok:
                for f in files.values():
                    os.replace(f, os.path.join(out, os.path.basename(f)))
                open(os.path.join(out, name + ".txt"), "w").write(body)
    print(f"columns: most off exact (1/255) fine and at the default tolerance, CoreGraphics most off exact, "
          f"pixels more than 1/255 from CoreGraphics")
    if failed:
        print(f"{failed} scene(s) failed; renderings in {out}")
    return 1 if failed else 0


ROUNDS = 5


SPAWN = []


def run(cmd):
    return subprocess.run(SPAWN + cmd, check=True, capture_output=True, text=True).stdout


def spread(v):
    """The median and how far the runs spread around it, in per cent."""
    m = sorted(v)[len(v) // 2]
    return m, 100 * (max(v) - min(v)) / m if m else 0


def machine():
    swap = subprocess.run(["sysctl", "-n", "vm.swapusage"], capture_output=True, text=True).stdout.split("used = ")[1].split()[0]
    return f"load {os.getloadavg()[0]:.1f}, swap used {swap}"


def small(args):
    """The small scenes, ours and CoreGraphics interleaved: {name: (ours µs, CG µs)}."""
    with tempfile.TemporaryDirectory() as tmp:
        files = []
        for name, body, *_ in SCENES:
            files.append((name, os.path.join(tmp, name + ".txt")))
            open(files[-1][1], "w").write(body)
        times = {name: ([], []) for name, _ in files}
        for _ in range(ROUNDS):
            for name, scene in files:
                times[name][0].append(float(run([args.tool, "time", scene, "400"])))
                times[name][1].append(float(run([args.cg, "time", scene, "400"])))
    return {name: (spread(o)[0], spread(c)[0]) for name, (o, c) in times.items()}


def print_small(times):
    print(f"{'scene':24} {'ours µs':>9} {'CG µs':>9} {'ours/CG':>8}")
    total = [0.0, 0.0]
    for name, (ours, cg) in times.items():
        total[0] += ours
        total[1] += cg
        print(f"{name:24} {ours:9.2f} {cg:9.2f} {ours / cg:8.2f}{'  slower' if ours > cg else ''}")
    print(f"{'all':24} {total[0]:9.2f} {total[1]:9.2f} {total[0] / total[1]:8.2f}")
    print(f"{sum(o <= c for o, c in times.values())} of {len(times)} scene(s) at or under CoreGraphics")


def timing(args):
    print(machine())
    print_small(small(args))
    return 0


PAGES = ["busy", "text", "lines", "paint", "transparency"]


def bench(args):
    cores = args.cores or os.cpu_count() or 1
    runs = [("whole", [args.tool, "bench", None, "0"]), ("bands", [args.tool, "bench", None, "1"]),
            (f"{cores} threads", [args.tool, "bench", None, str(cores)]), ("CG", [args.cg, "bench", None])]
    out = {"machine_start": machine(), "pages": {}}
    print(out["machine_start"])
    with tempfile.TemporaryDirectory() as tmp:
        run([args.tool, "page", "all", tmp, args.font])
        results = {page: {how: [] for how, _ in runs} for page in PAGES}
        for _ in range(ROUNDS):
            for page in PAGES:
                for how, cmd in runs:
                    results[page][how].append(json.loads(run([w or os.path.join(tmp, page + ".txt") for w in cmd])))
        stages = {page: json.loads(run([args.stages, "bench", os.path.join(tmp, page + ".txt"), "0", "1"])).get("stages_ms", {})
                  for page in PAGES} if args.stages else {}
    print(f"\n{'page':13} " + " ".join(f"{how + ' ms':>16}" for how, _ in runs) + f" {'whole/CG':>8} {'cold':>15} {'alloc':>6} {'heap MB':>8}  bands")
    for page in PAGES:
        r = results[page]
        row = {how: spread([x["ms"] for x in r[how]]) for how, _ in runs}
        cold = {how: spread([x["cold_ms"] for x in r[how]])[0] for how in ("whole", "CG")}
        same = all(x["hash"] == r["whole"][0]["hash"] for how in ("whole", "bands", f"{cores} threads") for x in r[how])
        whole = r["whole"][-1]
        cells = " ".join(f"{m:9.2f} ±{s:4.1f}%" for m, s in row.values())
        print(f"{page:13} {cells} {row['whole'][0] / row['CG'][0]:8.2f} {cold['whole']:7.1f}/{cold['CG']:<7.1f} "
              f"{whole['allocations']:6} {whole['heap_mb']:8.2f}  {'same' if same else 'DIFFER'}")
        out["pages"][page] = {"runs": r, "median_ms": {how: m for how, (m, _) in row.items()}, "cold_ms": cold, "bands_equal": same,
                              "stages_ms": stages.get(page, {})}
    if stages:
        names = list(next(iter(stages.values())).keys())
        print(f"\n{'stages ms':13} " + " ".join(f"{n:>9}" for n in names))
        for page in PAGES:
            print(f"{page:13} " + " ".join(f"{stages[page].get(n, 0):9.2f}" for n in names))
    print()
    out["small"] = small(args)
    print_small(out["small"])
    out["machine_end"] = machine()
    print(out["machine_end"])
    if args.json:
        json.dump(out, open(args.json, "w"), indent=1)
    return 0 if all(p["bands_equal"] for p in out["pages"].values()) else 1


def scenes(args):
    os.makedirs(args.dir, exist_ok=True)
    for name, body, *_ in SCENES:
        open(os.path.join(args.dir, name + ".txt"), "w").write(body)
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("mode", choices=["compare", "time", "bench", "scenes"])
    p.add_argument("dir", nargs="?")
    p.add_argument("--tool")
    p.add_argument("--cg")
    p.add_argument("--out")
    p.add_argument("--cores", type=int)
    p.add_argument("--stages")
    p.add_argument("--json")
    p.add_argument("--simulator")
    p.add_argument("--font", default=os.path.expanduser("~/Desktop/vecvel/dovo-test-media/fonts/google/Lato-Regular.ttf"))
    args = p.parse_args()
    if (args.mode == "scenes") != bool(args.dir) or (args.mode != "scenes" and not (args.tool and args.cg)):
        p.error("scenes takes a folder; the others --tool and --cg")
    if args.simulator:
        SPAWN[:] = ["xcrun", "simctl", "spawn", args.simulator]
    sys.exit({"compare": compare, "time": timing, "bench": bench, "scenes": scenes}[args.mode](args))


if __name__ == "__main__":
    main()
