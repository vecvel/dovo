#!/usr/bin/env python3
"""Reader parity: every file's complete reader output (the harness's `readdump` mode) against a
recorded baseline, so a reader rewritten in the core is checked field for field, packet for
packet and seek for seek against the one it replaces.

    parity.py record  --harness <binary> --media <folder> --out <baseline folder> [--jobs 3] [--only text]
    parity.py compare --harness <binary> --media <folder> --baseline <folder> [--jobs 3] [--only text]
                      [--container mkv,mp4] [--diffs <folder>]

`record` writes one gzipped dump per file (and index.json with each dump's digest and exit code);
`compare` dumps every file again and reports each whose dump differs, with the first differing
lines (whole diffs in --diffs). --container limits compare to files whose baseline container is
in the list. The media is untrusted: it is only ever handed to the harness.
"""
import argparse
import concurrent.futures
import difflib
import gzip
import hashlib
import json
import os
import re
import subprocess
import sys

SKIP_NAMES = ("md5sum", "MANIFEST.txt")

# The Swift readers flush their tracks' last packets in dictionary order, which changes from run to
# run: these files' dumps compare as sets of lines (the packets must all be there, in any order).
_FLUSH = "the Swift reader flushed its tracks' last packets in dictionary order (random per run)"
UNORDERED = {
    "fate-suite/ac3/mp3ac325-4864-small.ts": _FLUSH,
    "fate-suite/h264/h264_intra_first-small.ts": _FLUSH,
    "fate-suite/mpeg2/dvd_still_frame.vob": _FLUSH,
    "fate-suite/mpeg2/t.mpg": _FLUSH,
    "fate-suite/mpegts/pmtchange.ts": _FLUSH,
    "samples-ffmpeg/step3/divx4.avi": _FLUSH,
    "seeds/h264_ac3.m2ts": _FLUSH,
}
# Fields the Swift reader chose between tied candidates at random (dictionary order): the value is
# replaced on both sides before comparing.
NORMALIZE = {
    "fate-suite/mov/vfr-7-12-1-sequence.mp4": [(r"frame=(7000000000|12000000000) ", "frame=* ")],
    # Three frame steps tie; the core now takes the shortest every run.
    "video/qtrle/apple-animation-variable-fps-bug.mov": [(r"frame=\d+ ", "frame=* ")],
}
SKIP_SUFFIXES = (".txt", ".md5", ".idx", ".ifo")


def media_files(args):
    files = []
    for root, _, names in os.walk(args.media):
        for name in sorted(names):
            path = os.path.join(root, name)
            if name in SKIP_NAMES or name.endswith(SKIP_SUFFIXES) or "/fuzz/" in path + "/":
                continue
            if args.only in path:
                files.append(path)
    return sorted(files)


def dump(args, path):
    cmd = [args.harness, "readdump", path, "--seconds", str(args.seconds), "--mb", str(args.mb)]
    try:
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, timeout=args.seconds + 30)
        code, out = r.returncode, r.stdout
    except subprocess.TimeoutExpired as e:
        code, out = 98, e.stdout or b""
    # A crash or limit: the exit code is part of the output (a reader that traps on a file both
    # times still matches; one that traps only once doesn't).
    return code, out + (f"exit {code}\n".encode() if code != 0 else b"")


def key(args, path):
    return os.path.relpath(path, args.media)


def record(args):
    files = media_files(args)
    os.makedirs(args.out, exist_ok=True)
    index = {}

    def one(path):
        code, out = dump(args, path)
        rel = key(args, path)
        target = os.path.join(args.out, rel + ".dump.gz")
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with gzip.open(target, "wb", compresslevel=6) as f:
            f.write(out)
        first = out.split(b"\n", 1)[0].decode("utf-8", "replace")
        return rel, {"sha": hashlib.sha256(out).hexdigest(), "code": code, "head": first[:80]}

    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for i, (rel, entry) in enumerate(pool.map(one, files)):
            index[rel] = entry
            if entry["code"] != 0:
                print(f"[{i + 1}/{len(files)}] exit {entry['code']} {rel}", flush=True)
    with open(os.path.join(args.out, "index.json"), "w") as f:
        json.dump(index, f, indent=1, sort_keys=True)
    print(f"recorded {len(index)} files", file=sys.stderr)


def container_of(head):
    if head.startswith("container="):
        return head.split()[0].split("=", 1)[1]
    return head.split()[0] if head else ""


def compare(args):
    with open(os.path.join(args.baseline, "index.json")) as f:
        index = json.load(f)
    wanted = set(args.container.split(",")) if args.container else None
    files = [p for p in media_files(args) if key(args, p) in index]
    if wanted:
        files = [p for p in files if container_of(index[key(args, p)]["head"]) in wanted]
    if args.diffs:
        os.makedirs(args.diffs, exist_ok=True)

    def one(path):
        rel = key(args, path)
        code, out = dump(args, path)
        if hashlib.sha256(out).hexdigest() == index[rel]["sha"]:
            return rel, None
        with gzip.open(os.path.join(args.baseline, rel + ".dump.gz"), "rb") as f:
            base = f.read().decode("utf-8", "replace").splitlines()
        mine = out.decode("utf-8", "replace").splitlines()
        for pattern, replacement in NORMALIZE.get(rel, []):
            base = [re.sub(pattern, replacement, l) for l in base]
            mine = [re.sub(pattern, replacement, l) for l in mine]
        if base == mine or (rel in UNORDERED and sorted(base) == sorted(mine)):
            return rel, None
        diff = list(difflib.unified_diff(base, mine, "baseline", "now", n=1, lineterm=""))
        if args.diffs:
            with open(os.path.join(args.diffs, rel.replace(os.sep, "__") + ".diff"), "w") as f:
                f.write("\n".join(diff) + "\n")
        return rel, diff

    same = differ = 0
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for rel, diff in pool.map(one, files):
            if diff is None:
                same += 1
                continue
            differ += 1
            print(f"DIFFERS {rel}")
            for line in diff[2:14]:
                print("   " + line[:200])
    print(f"parity: {len(files)} files, {same} identical, {differ} differ")
    return differ == 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("action", choices=["record", "compare"])
    ap.add_argument("--harness", required=True)
    ap.add_argument("--media", required=True)
    ap.add_argument("--out")
    ap.add_argument("--baseline")
    ap.add_argument("--container", default="")
    ap.add_argument("--diffs")
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--seconds", type=int, default=120)
    ap.add_argument("--mb", type=int, default=1024)
    ap.add_argument("--only", default="")
    args = ap.parse_args()
    if args.action == "record":
        record(args)
    else:
        sys.exit(0 if compare(args) else 1)


if __name__ == "__main__":
    main()
