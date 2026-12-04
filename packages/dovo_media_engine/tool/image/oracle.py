#!/usr/bin/env python3
"""Image engine against the reference tools: compression sizes and speeds, decode equality.

    oracle.py deflate --tool <imagetool> --ref <reference compressor tool> --files <file>... \
        [--levels 1,6,9]
        For every file and level: the reference's and our zlib stream size and best-of-5 time,
        whether the reference inflates our stream to the input (and we inflate its stream), and
        both inflate times. Exits non-zero when any stream doesn't round-trip.

    oracle.py decode --tool <imagetool> --ref <reference decode tool> --files <file>...
        Decodes every file with both to PAM and compares the samples. Each file is identical,
        rejected by both, damaged (we decode part of a file the reference rejects), or DIFFERS /
        ours-rejected (failures, listed). Exits non-zero on any failure.

    oracle.py png-size --tool <imagetool> --ref <reference PNG tool> --files <file>...
        Re-encodes every picture (decoded by the reference) with both writers: the reference at
        zlib levels 6 and 9 with its adaptive filters, ours at default and best effort; checks
        that both files decode to the same samples, and prints sizes and times.

`imagetool` is core/image/examples/imagetool.rs (cargo build --release -p dovo_image --example
imagetool). The reference tools are built from their official sources outside the repo (see the
README in the test-media folder's image/ directory); they are only ever run, never linked.
"""
import argparse
import os
import subprocess
import sys
import tempfile


def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)


def deflate(args):
    levels = [int(x) for x in args.levels.split(",")]
    failed = 0
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        ours_z = os.path.join(tmp, "ours.z")
        ref_z = os.path.join(tmp, "ref.z")
        for path in args.files:
            size = os.path.getsize(path)
            for level in levels:
                ref_level = min(level, 9)
                r = run([args.ref, "deflate", path, str(ref_level), ref_z]).stdout.split()
                o = run([args.tool, "deflate", path, str(level), ours_z]).stdout.split()
                ref_ok = run([args.ref, "inflate", ours_z, path]).returncode == 0
                ours_ok = run([args.tool, "inflate", ref_z, path]).returncode == 0
                ref_inf = run([args.ref, "time-inflate", ours_z, str(size)]).stdout.strip()
                ours_inf = run([args.tool, "inflate", ours_z]).stdout.strip()
                if not (ref_ok and ours_ok):
                    failed += 1
                rows.append((os.path.basename(path), size, level, int(r[0]), float(r[1]), int(o[0]), float(o[1]),
                             ref_ok and ours_ok, float(ref_inf), float(ours_inf)))
    print("| file | bytes | level | reference bytes | ours bytes | size | reference ms | ours ms | inflate ref ms | inflate ours ms | round trip |")
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|")
    for f, size, level, rs, rt, os_, ot, ok, ri, oi in rows:
        print(f"| {f} | {size} | {level} | {rs} | {os_} | {100.0 * (os_ - rs) / rs:+.2f}% | {rt:.1f} | {ot:.1f} | {ri:.1f} | {oi:.1f} | {'ok' if ok else 'FAILED'} |")
    for level in levels:
        sel = [r for r in rows if r[2] == level]
        rs, os_ = sum(r[3] for r in sel), sum(r[5] for r in sel)
        rt, ot = sum(r[4] for r in sel), sum(r[6] for r in sel)
        ri, oi = sum(r[8] for r in sel), sum(r[9] for r in sel)
        print(f"| **all** | | {level} | {rs} | {os_} | {100.0 * (os_ - rs) / rs:+.2f}% | {rt:.1f} | {ot:.1f} | {ri:.1f} | {oi:.1f} | |")
    return 1 if failed else 0


def decode(args):
    counts = {"identical": 0, "rejected by both": 0, "damaged": 0, "DIFFERS": 0, "ours rejected": 0}
    failures = []
    with tempfile.TemporaryDirectory() as tmp:
        ref_pam, ours_pam = os.path.join(tmp, "ref.pam"), os.path.join(tmp, "ours.pam")
        for path in args.files:
            for f in (ref_pam, ours_pam, ref_pam + ".txt", ours_pam + ".txt"):
                if os.path.exists(f):
                    os.remove(f)
            r = run([args.ref, "decode", path, ref_pam]).returncode
            o = run([args.tool, "decode", path, ours_pam])
            name = os.path.basename(path)
            if r != 0:
                if o.returncode == 0:
                    counts["DIFFERS"] += 1
                    failures.append(f"{name}: the reference rejects it, we read it without damage")
                else:
                    counts["rejected by both" if o.returncode == 1 else "damaged"] += 1
                continue
            if o.returncode not in (0, 3):
                counts["ours rejected"] += 1
                failures.append(f"{name}: {o.stderr.strip()}")
                continue
            with open(ref_pam, "rb") as a, open(ours_pam, "rb") as b:
                same = a.read() == b.read()
            # Frame lists (animated formats) too.
            if os.path.exists(ref_pam + ".txt"):
                with open(ref_pam + ".txt") as a, open(ours_pam + ".txt") as b:
                    same = same and a.read() == b.read()
            if same and o.returncode == 0:
                counts["identical"] += 1
            else:
                counts["DIFFERS"] += 1
                failures.append(f"{name}: {'samples differ' if not same else 'reported damage'}")
    for f in failures:
        print(f)
    print(", ".join(f"{v} {k}" for k, v in counts.items()) + f" ({len(args.files)} files)")
    return 1 if failures else 0


def png_size(args):
    rows = []
    failed = 0
    with tempfile.TemporaryDirectory() as tmp:
        pam = os.path.join(tmp, "in.pam")
        for path in args.files:
            if run([args.ref, "decode", path, pam]).returncode != 0:
                continue
            row = [os.path.basename(path), os.path.getsize(pam)]
            for tool, mode in ((args.ref, "6"), (args.ref, "9"), (args.tool, "default"), (args.tool, "best")):
                out = os.path.join(tmp, f"out-{mode}.png")
                r = run([tool, "png-encode" if tool == args.tool else "encode", pam, out, mode])
                size, ms = r.stdout.split()
                back = os.path.join(tmp, "back.pam")
                ok = run([args.ref, "decode", out, back]).returncode == 0 and same_pixels(pam, back)
                if not ok:
                    failed += 1
                row += [int(size), float(ms), ok]
            rows.append(row)
    print("| file | raw bytes | reference L6 | ms | reference L9 | ms | ours default | ms | ours best | ms | vs L6 | best vs L9 | round trip |")
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|")
    tot = [0] * 8
    for r in rows:
        name, raw, s6, t6, k6, s9, t9, k9, sd, td, kd, sb, tb, kb = r
        for i, v in enumerate((s6, t6, s9, t9, sd, td, sb, tb)):
            tot[i] += v
        ok = "ok" if all((k6, k9, kd, kb)) else "FAILED"
        print(f"| {name} | {raw} | {s6} | {t6:.1f} | {s9} | {t9:.1f} | {sd} | {td:.1f} | {sb} | {tb:.1f} | {100.0 * (sd - s6) / s6:+.2f}% | {100.0 * (sb - s9) / s9:+.2f}% | {ok} |")
    s6, t6, s9, t9, sd, td, sb, tb = tot
    if rows:
        print(f"| **all** | | {s6} | {t6:.1f} | {s9} | {t9:.1f} | {sd} | {td:.1f} | {sb} | {tb:.1f} | {100.0 * (sd - s6) / s6:+.2f}% | {100.0 * (sb - s9) / s9:+.2f}% | |")
    return 1 if failed else 0


def same_pixels(a, b):
    """Two PAM files hold the same pixels, with alpha dropped when opaque and gray widened."""
    def load(p):
        with open(p, "rb") as f:
            data = f.read()
        end = data.index(b"ENDHDR\n") + 7
        head = dict(line.split(" ", 1) for line in data[:end].decode().splitlines()[1:-1])
        w, h, d, m = (int(head[k]) for k in ("WIDTH", "HEIGHT", "DEPTH", "MAXVAL"))
        size = 2 if m > 255 else 1
        body = data[end:]
        px = []
        for i in range(w * h):
            s = [int.from_bytes(body[(i * d + c) * size:(i * d + c + 1) * size], "big") for c in range(d)]
            if d <= 2:
                s = [s[0], s[0], s[0]] + s[1:]
            if len(s) == 3:
                s.append(m)
            if m <= 255:
                s = [v * 257 for v in s]
            px.append(tuple(s))
        return w, h, px
    return load(a) == load(b)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("deflate")
    d.add_argument("--tool", required=True)
    d.add_argument("--ref", required=True)
    d.add_argument("--levels", default="1,6,9")
    d.add_argument("--files", nargs="+", required=True)
    for name in ("decode", "png-size"):
        c = sub.add_parser(name)
        c.add_argument("--tool", required=True)
        c.add_argument("--ref", required=True)
        c.add_argument("--files", nargs="+", required=True)
    args = p.parse_args()
    sys.exit({"deflate": deflate, "decode": decode, "png-size": png_size}[args.cmd](args))


if __name__ == "__main__":
    main()
