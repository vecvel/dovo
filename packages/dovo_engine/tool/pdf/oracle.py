#!/usr/bin/env python3
"""The PDF object layer and content interpreter against PDFKit and a reference PDF library:
damaged files, which files open, written files, page text, speed and memory.

    oracle.py damage <list> <out-dir>
        Damaged copies of the good PDFs listed (one path a line), named `<index>--<kind>.pdf`:
        cut at 50, 90 and 99 %; every offset shifted; startxref pointing nowhere; no
        cross-reference sections; no endobj; stream lengths too long and too short; bytes flipped
        in the first object stream; 12 random bytes changed. The same list gives the same files.

    oracle.py opens <scan-dir> --ref <reference> --kit <pdfkit_oracle>
        After `pdfcheck scan <dir> <passwords> <scan-dir> --keep`: who opens what (a file opens
        when it shows at least one page) and, for every file we wrote, whether PDFKit opens it
        with the pages we read from its original (the incremental one with page 1 turned 90
        degrees more) and whether the reference's structure check passes.

    oracle.py bench <corpus> --ours <pdfcheck> --ref <reference> --kit <pdfkit_oracle> [--runs 5]
        Median wall time, the time each tool reports for its own work, and peak memory of each
        stage, one process a run: open and read the first page; every page's boxes; every
        object reachable from the catalog; a full save. Files are found by name under <corpus>
        (the PDF test media folder).

    oracle.py text <text-dir> --kit <pdfkit_oracle>
        After `pdfcheck text <dir> <passwords.tsv> <text-dir> made-damaged`: every page's text
        against PDFKit's, white space ignored, in order and as a set of characters (reading
        order is layout's, not the interpreter's); pages where only one side finds text, or
        PDFKit's is garbage; time per page.

`pdfcheck` is core/pdf/examples/pdfcheck.rs (cargo build --release -p dovo_pdf --example
pdfcheck), `pdfkit_oracle` is pdfkit_oracle.swift here (swiftc -O -o pdfkit_oracle
pdfkit_oracle.swift); the reference is a command-line PDF tool built from source outside the repo.
Oracles are only ever run, never part of the app.
"""
import argparse
import collections
import difflib
import json
import os
import random
import re
import statistics
import subprocess
import sys
import time
import unicodedata


def damage(args):
    files = [l.strip() for l in open(args.list) if l.strip()]
    os.makedirs(args.out, exist_ok=True)

    def save(i, kind, data):
        with open(os.path.join(args.out, f"{i:03d}--{kind}.pdf"), "wb") as f:
            f.write(data)

    for i, path in enumerate(files):
        d = open(path, "rb").read()
        rnd = random.Random(i)
        for frac in (0.5, 0.9, 0.99):
            save(i, f"truncated{int(frac * 100)}", d[: int(len(d) * frac)])
        nl = d.find(b"\n") + 1
        save(i, "shifted", d[:nl] + b"%" + b"x" * 137 + b"\n" + d[nl:])
        save(i, "bad-startxref", re.sub(rb"startxref\s+\d+", b"startxref\n999999999", d))
        no_xref = re.sub(rb"\nxref\s", b"\nxxxx ", d).replace(b"/Type/XRef", b"/Type/Xxxx").replace(b"/Type /XRef", b"/Type /Xxxx")
        save(i, "no-xref", no_xref)
        save(i, "no-endobj", d.replace(b"endobj", b"      "))
        save(i, "long-lengths", re.sub(rb"/Length (\d+)", lambda m: b"/Length " + str(int(m.group(1)) + 50).encode(), d))
        save(i, "short-lengths", re.sub(rb"/Length (\d+)", lambda m: b"/Length " + str(int(m.group(1)) // 2).encode(), d))
        m = re.search(rb"/ObjStm.*?stream\r?\n", d, re.S)
        if m:
            b = bytearray(d)
            for k in range(8):
                j = m.end() + 20 + k * 13
                if j < len(b):
                    b[j] ^= 0x5A
            save(i, "objstm-flipped", bytes(b))
        b = bytearray(d)
        for _ in range(12):
            j = rnd.randrange(len(b))
            b[j] = rnd.randrange(256)
        save(i, "flipped", bytes(b))


def run(cmd, timeout):
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout)


def opens(args):
    rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.scan, "oracle-in.tsv"))]
    ours = {f[0]: f for f in (l.rstrip("\n").split("\t") for l in open(os.path.join(args.scan, "ours.tsv")))}
    kit_out = os.path.join(args.scan, "kit.tsv")
    subprocess.run([args.kit, "pages", os.path.join(args.scan, "oracle-in.tsv"), kit_out], check=True, stderr=subprocess.DEVNULL)
    kit = {f[0]: f for f in (l.rstrip("\n").split("\t") for l in open(kit_out))}
    password = lambda pw: [f"--password={pw}"] if pw else []

    def ref_pages(path, pw):
        r = run([args.ref, "--show-npages", *password(pw), path], 120)
        try:
            return int(r.stdout.split()[-1]) if r.returncode in (0, 3) else 0
        except (IndexError, ValueError):
            return 0

    counts, notes = collections.Counter(), []
    for key, path, pw in rows:
        orig, _, kind = key.rpartition("#")
        if kind in ("inc", "full", "aes"):
            o, k = ours.get(orig), kit.get(key)
            if not k or k[1] != "ok":
                counts["written: PDFKit fails"] += 1
                notes.append(f"PDFKit fails on {key}: {k[1] if k else '?'}")
            elif o and len(o) > 4 and o[1] == "ok":
                want = o[4:]
                if kind == "inc" and len(want) > 1:
                    boxes, rot = want[1].rsplit(";", 1)
                    want = [want[0], f"{boxes};{(int(rot) + 90) % 360}"] + want[2:]
                got = k[2:]
                numbers = lambda p: [float(x) for x in p.replace(";", ",").split(",")]
                same = want[0] == got[0] and len(want) == len(got)
                same = same and all(abs(x - y) <= 0.011 for p, q in zip(want[1:], got[1:]) for x, y in zip(numbers(p), numbers(q)))
                counts["written: PDFKit shows the same pages" if same else "written: PDFKit shows other pages"] += 1
                if not same:
                    notes.append(f"pages differ in PDFKit: {key}: ours {want[0]} / PDFKit {got[0]}")
            r = run([args.ref, "--check", *password(pw), path], 300)
            counts[f"written: reference check exit {r.returncode}"] += 1
            if r.returncode == 2:
                lines = [l for l in (r.stdout + r.stderr).splitlines() if l.startswith(("ERROR", "WARNING")) or "error" in l]
                notes.append(f"reference check fails on {key}: {(lines or ['?'])[0].replace(path, '<file>')[:150]}")
            continue
        o, k = ours.get(key), kit.get(key)
        we = bool(o) and len(o) > 4 and o[1].split(" ")[0] not in ("open-error", "PANIC", "TIMEOUT", "pages-error") and o[4].isdigit() and int(o[4]) > 0
        they = bool(k) and k[1] == "ok" and int(k[2]) > 0
        ref = ref_pages(path, pw) > 0
        counts[f"ours {'opens' if we else 'fails'} / PDFKit {'opens' if they else 'fails'}"] += 1
        counts[f"ours {'opens' if we else 'fails'} / reference {'opens' if ref else 'fails'}"] += 1
        if they and not we:
            notes.append(f"PDFKit opens, we fail: {key}: {o[1] if o else '?'}")
        if ref and not we:
            notes.append(f"reference opens, we fail: {key}")
        if we and o[1] != "ok":
            notes.append(f"opened, but a check failed: {key}: {o[1][:200]}")
    for k, v in sorted(counts.items()):
        print(f"{v:6}  {k}")
    for n in notes:
        print(" ", n)


BENCH = [
    ("small (PDF 2.0, 1 page)", "Simple PDF 2.0 file.pdf"),
    ("12 incremental updates", "comments.pdf"),
    ("form, 7 updates", "prefilled_f1040.pdf"),
    ("linearized", "freeculture.pdf"),
    ("linearized, object streams, 6 updates", "issue3188.pdf"),
    ("object streams (XFA form)", "xfa_filled_imm1344e.pdf"),
    ("733 pages, linearized, object streams", "NIST.SP.800-53Ar5.pdf"),
    ("756 pages, encrypted (RC4), classic table", "PDF32000_2008.pdf"),
    ("1310 pages, linearized, object streams", "pdfreference1.7old.pdf"),
    ("5364 pages, linearized, object streams", "325462-093-sdm-vol-1-2abcd-3abcd-4.pdf"),
]


def bench(args):
    def once(cmd):
        start = time.perf_counter()
        r = subprocess.run(["/usr/bin/time", "-l", *cmd], capture_output=True, text=True, errors="replace")
        wall = (time.perf_counter() - start) * 1e3
        if r.returncode not in (0, 3):  # 3: the reference finished, with warnings
            return None
        peak = re.search(r"(\d+)\s+peak memory footprint", r.stderr)
        last = r.stdout.strip().splitlines()[-1].split("\t") if "\t" in r.stdout else []
        inner = float(last[2]) if len(last) > 2 else wall
        return wall, inner, int(peak.group(1)) / 2**20 if peak else float("nan")

    def median(cmd):
        runs = [once(cmd) for _ in range(args.runs)]
        if any(r is None for r in runs):
            return None
        return [statistics.median(r[i] for r in runs) for i in range(3)]

    stages = {
        "ours": lambda f: {s: [args.ours, "bench", s, f] for s in ("first", "walk", "all", "save")},
        "PDFKit": lambda f: {s: [args.kit, "bench", s, f] for s in ("first", "walk", "all")},
        "reference": lambda f: {
            "walk": [args.ref, "--show-npages", f],
            "save": [args.ref, "--stream-data=preserve", "--object-streams=preserve", f, "/dev/null"],
        },
    }
    found = {}
    for root, dirs, names in os.walk(args.corpus):
        dirs.sort()
        for n in names:
            found.setdefault(n, os.path.join(root, n))
    out = []
    for label, name in BENCH:
        f = found[name]
        row = {"file": label, "MB": os.path.getsize(f) / 2**20}
        for tool, cmds in stages.items():
            for stage, cmd in cmds(f).items():
                row[f"{tool} {stage}"] = median(cmd)
        out.append(row)
        print(json.dumps(row), flush=True)
    cell = lambda v: "fails" if v is None else f"{v[1]:.1f} ms / {v[2]:.1f} MB"
    keys = [k for k in out[0] if k not in ("file", "MB")]
    print("| file | MB | " + " | ".join(keys) + " |")
    print("|---" * (len(keys) + 2) + "|")
    for r in out:
        print(f"| {r['file']} | {r['MB']:.1f} | " + " | ".join(cell(r[k]) for k in keys) + " |")


def no_unicode(a, b, f, alt):
    """Our U+FFFD glyphs account for the difference: PDFKit has a guess from the code, or nothing,
    in their place."""
    gaps = a.count("\ufffd")
    ca, cb = collections.Counter(a.replace("\ufffd", "")), collections.Counter(b)
    return gaps > 0 and not (ca - cb) and sum((cb - ca).values()) <= gaps


def doubled(a, b, f, alt):
    """PDFKit's text is ours with single glyphs left out, each one next to a copy of itself in ours
    (PDFKit merges a glyph painted beside or over the same glyph, as in "Full" or "66" set tight in
    table cells)."""
    ca, cb = collections.Counter(a), collections.Counter(b)
    gone = ca - cb
    if cb - ca or not gone or sum(gone.values()) > 40:
        return False
    pairs = collections.Counter(x for x, y in zip(a, a[1:]) if x == y)
    return all(pairs[c] >= k for c, k in gone.items())


def figures(a, b, f, alt):
    """PDFKit's text lies between ours and ours without figures: it left out the text of some
    figures (marked content tagged Figure), at times with U+FFFC in its place."""
    ca, cb, cf = collections.Counter(a), collections.Counter(b), collections.Counter(f)
    return ca != cf and not (cb - ca) and not (cf - cb)


def actual_text(a, b, f, alt):
    """Ours has the replacement text (ActualText) the file gives for some glyphs; PDFKit has the
    glyphs' own text in its place."""
    ca, cb, calt = collections.Counter(a), collections.Counter(b), collections.Counter(alt)
    return bool(alt) and not (ca - calt - cb)


def kit_unmapped(a, b, f, alt):
    """PDFKit has U+FFFD where ours maps the glyphs (by their names in the encoding)."""
    ca, cb = collections.Counter(a), collections.Counter(b)
    gaps = cb.pop("\ufffd", 0)
    return gaps > 0 and not (cb - ca) and sum((ca - cb).values()) <= gaps


# Known classes of difference, tried in turn on our text, PDFKit's and ours without figures: each
# either undoes its difference (giving the three anew, kept for the next) or tests for it. The
# first that makes the two equal as characters, or whose test holds, names the page's class.
EXPLAIN = [
    # PDFKit puts an object replacement character where an image or annotation is.
    ("PDFKit marks images with U+FFFC", lambda a, b, f, alt: (a, b.replace("\ufffc", ""), f)),
    # Zero-width and other format characters (U+200B, U+200D, U+FEFF) PDFKit leaves out.
    ("zero-width characters PDFKit leaves out",
     lambda a, b, f, alt: tuple("".join(c for c in t if unicodedata.category(c) != "Cf") for t in (a, b, f))),
    # A glyph nothing maps: we give U+FFFD (or nothing, for a space-like glyph), PDFKit a control
    # character.
    ("no Unicode: ours U+FFFD or nothing, PDFKit a control character",
     lambda a, b, f, alt: (a, "".join(("\ufffd" if "\ufffd" in a else "") if unicodedata.category(c) == "Cc" else c for c in b), f)),
    ("PDFKit leaves out text in figures", figures),
    ("equal after compatibility normalisation", lambda a, b, f, alt: tuple(unicodedata.normalize("NFKC", t) for t in (a, b, f))),
    ("no Unicode: ours U+FFFD, PDFKit a guess from the code or nothing", no_unicode),
    ("PDFKit merges a glyph with the same glyph next to it", doubled),
    ("PDFKit gives the glyphs, ours the replacement text (ActualText)", actual_text),
    ("PDFKit has U+FFFD where ours maps the glyph names", kit_unmapped),
]


def readable(t):
    """The share of characters that are letters, digits, punctuation or symbols."""
    if not t:
        return 0.0
    good = sum(1 for c in t if unicodedata.category(c)[0] in "LNPS" and c != "\ufffd")
    return good / len(t)


def kit_text(kit, d):
    """PDFKit's text of every file not yet read, restarted past a file that stalls it (two
    minutes without a result: PDFKit has no limits of its own, and some damaged files hang it)."""
    rows = [l for l in open(os.path.join(d, "oracle-in.tsv")) if l.strip()]
    out = os.path.join(d, "kit-text.tsv")
    done = lambda: sum(1 for _ in open(out)) if os.path.exists(out) else 0
    rest = os.path.join(d, "kit-rest.tsv")
    while done() < len(rows):
        start = done()
        with open(rest, "w") as f:
            f.writelines(rows[start:])
        proc = subprocess.Popen([kit, "text", rest, d], stderr=subprocess.DEVNULL)
        last, seen = time.time(), start
        while proc.poll() is None:
            time.sleep(1)
            now = done()
            if now != seen:
                last, seen = time.time(), now
            elif time.time() - last > 120:
                proc.kill()
                proc.wait()
                with open(out, "a") as f:
                    f.write(rows[now].split("\t")[0] + "\tTIMEOUT\n")
                break
        else:
            if done() == start:
                with open(out, "a") as f:
                    f.write(rows[start].split("\t")[0] + "\tCRASH\n")
    if os.path.exists(rest):
        os.remove(rest)


def text(args):
    d = args.dir
    kit_text(args.kit, d)
    load = lambda name: {f[0]: f for f in (l.rstrip("\n").split("\t") for l in open(os.path.join(d, name)))}
    ours, kit, files = load("ours-text.tsv"), load("kit-text.tsv"), load("oracle-in.tsv")
    counts, lists = collections.Counter(), collections.defaultdict(list)
    ms_ours = ms_kit = pages_timed = 0.0
    ratios = []
    white = re.compile(r"\s+")
    for n, f in files.items():
        o, k = ours.get(n), kit.get(n)
        if not o or o[1] != "ok":
            counts["file: ours fails" + ("" if k and k[1] == "ok" else ", PDFKit fails too")] += 1
            if k and k[1] == "ok":
                lists["ours fails, PDFKit reads"].append(f"{f[1]}: {o[1] if o else '?'}")
            continue
        if not k or k[1] != "ok":
            counts["file: PDFKit fails, ours reads"] += 1
            continue
        if o[2] != k[2]:
            counts["file: page counts differ"] += 1
            lists["page counts differ"].append(f"{f[1]}: ours {o[2]} / PDFKit {k[2]}")
            continue
        pages = int(o[2])
        if pages:
            ms_ours += float(o[3])
            ms_kit += float(k[3])
            pages_timed += pages
            ratios.append(float(o[3]) / max(float(k[3]), 1e-3))
        read = lambda *p: open(os.path.join(d, *p), encoding="utf-8", errors="replace").read().split("\f")
        po, pk, pf, pa = read("ours", f"{n}.txt"), read("kit", f"{n}.txt"), read("ours", f"{n}.nofig.txt"), read("ours", f"{n}.alt.txt")
        page = lambda pages, i: white.sub("", pages[i] if i < len(pages) else "")
        # A damaged page PDFKit drops moves the pages after it up one place.
        shifted = set()
        for i in range(pages - 1):
            if page(po, i) != page(pk, i) and page(po, i + 1) == page(pk, i) and page(po, i + 1):
                j = i
                while j + 1 < pages and page(po, j + 1) == page(pk, j):
                    shifted.add(j)
                    j += 1
                shifted.add(j)
                break
        for i in range(pages):
            a, b = page(po, i), page(pk, i)
            where = f"{f[1]} p{i + 1}"
            if a != b and i in shifted:
                cls = "PDFKit drops a damaged page: the pages after it move up"
            elif a == b:
                cls = "both empty" if not a else "equal in order"
            elif collections.Counter(a) == collections.Counter(b):
                cls = "equal as characters (order differs)"
            elif not b:
                cls = "only ours finds text"
            elif not a and not b.replace("\ufffc", ""):
                cls = "PDFKit marks images with U+FFFC"
            elif not a:
                cls = "only PDFKit finds text"
            elif readable(b) < 0.5 and readable(a) >= 0.9:
                cls = "PDFKit garbage, ours readable"
            else:
                na, nb, nf, cls = a, b, page(pf, i), None
                for name, fix in EXPLAIN:
                    got = fix(na, nb, nf, page(pa, i))
                    if isinstance(got, tuple):
                        na, nb, nf = got
                        got = collections.Counter(na) == collections.Counter(nb)
                    if got:
                        cls = name
                        break
                if cls is None:
                    ca, cb = collections.Counter(na), collections.Counter(nb)
                    extra_a, extra_b = ca - cb, cb - ca
                    sim = 1 - (sum(extra_a.values()) + sum(extra_b.values())) / (len(na) + len(nb))
                    cls = "differ: similar (>= 0.98)" if sim >= 0.98 else "differ"
                    top = lambda c: "".join(f"{ch!r}x{v} " for ch, v in c.most_common(6))
                    lists[cls].append(f"{where}: {sim:.3f} ours+ {top(extra_a)}| PDFKit+ {top(extra_b)}")
            counts["page: " + cls] += 1
            if cls in ("only ours finds text", "PDFKit garbage, ours readable", "only PDFKit finds text"):
                sample = (po[i] if cls != "only PDFKit finds text" else pk[i]).strip()[:60].replace("\n", " ")
                lists[cls].append(f"{where}: readable {readable(a):.2f}: {sample!r}")
    total = sum(v for k, v in counts.items() if k.startswith("page: "))
    same = sum(v for k, v in counts.items() if k.startswith("page: ") and ("equal" in k or "both empty" in k))
    for k, v in sorted(counts.items()):
        print(f"{v:7}  {k}")
    if total:
        print(f"pages equal (white space ignored; in order, as characters or after normalisation): {same}/{total} = {100 * same / total:.2f} %")
    recovered = lists["only ours finds text"] + lists["PDFKit garbage, ours readable"]
    good = sum(1 for r in recovered if float(r.split("readable ")[1][:4]) >= 0.9)
    print(f"text where PDFKit has none or garbage: {len(recovered)} pages, {good} readable")
    if pages_timed:
        print(f"time per page: ours {ms_ours / pages_timed:.3f} ms, PDFKit {ms_kit / pages_timed:.3f} ms "
              f"({ms_ours / ms_kit:.3f} of PDFKit's); per-file median ratio {statistics.median(ratios):.3f}")
    for name, items in sorted(lists.items()):
        print(f"\n{name}: {len(items)}")
        for item in items[: args.show]:
            print("  " + item)


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="command", required=True)
    d = sub.add_parser("damage")
    d.add_argument("list")
    d.add_argument("out")
    o = sub.add_parser("opens")
    o.add_argument("scan")
    o.add_argument("--ref", required=True)
    o.add_argument("--kit", required=True)
    b = sub.add_parser("bench")
    b.add_argument("corpus")
    b.add_argument("--ours", required=True)
    b.add_argument("--ref", required=True)
    b.add_argument("--kit", required=True)
    b.add_argument("--runs", type=int, default=5)
    t = sub.add_parser("text")
    t.add_argument("dir")
    t.add_argument("--kit", required=True)
    t.add_argument("--show", type=int, default=40)
    args = p.parse_args()
    {"damage": damage, "opens": opens, "bench": bench, "text": text}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
