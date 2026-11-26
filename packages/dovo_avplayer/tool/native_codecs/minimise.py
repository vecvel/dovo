#!/usr/bin/env python3
"""Shrinks a damaged file that ends the harness (a fuzz finding) to a small one that still does.

    minimise.py --harness <binary> <input> <output> [--kind trap|memory|hang] [--seconds 10]
                [--mb 768] [--budget 600]

The input is a saved reader input (name.<ext>.bin) or decoder packet bundle (.dvpk), as fuzz.py
writes them. The harness's `replay` mode runs each candidate in a child process; a candidate
counts when the child traps
(any exit but 0, 97 memory and 98 time), or with --kind memory / hang when it passes its memory
limit (97) / time limit (98). Steps, each kept only while the input still does so: the
shortest prefix, runs of bytes zeroed (largest first; offsets stay valid), then chunks cut out
(halving down to one byte); for a bundle, packets left out one by one. Use it with a build that
still has the bug; the result goes gzipped
into tool/native_codecs/regress/ and must replay cleanly with the fixed build (regress.sh).
"""
import argparse
import os
import struct
import subprocess
import sys
import tempfile

MAGIC = b"DVPK1\n"


def split_bundle(data):
    """A packet bundle as (its header up to the packet count, [each packet's bytes])."""
    at = len(MAGIC) + 4
    for _ in range(2):  # codec id, configuration
        at += 4 + struct.unpack_from("<I", data, at)[0]
    at += 4 * 6 + 8  # configuration flag, width, height, rate, channels, bits, duration
    count = struct.unpack_from("<I", data, at)[0]
    head, at = data[:at], at + 4
    packets = []
    for _ in range(count):
        size = 12 + struct.unpack_from("<I", data, at + 12)[0] + 4
        packets.append(data[at:at + size])
        at += size
    return head, packets


def join_bundle(head, packets):
    return head + struct.pack("<I", len(packets)) + b"".join(packets)


def traps(args, data, ext):
    bundle = data.startswith(MAGIC)
    with tempfile.NamedTemporaryFile(suffix=".dvpk" if bundle else f".{ext}.bin", dir=args.tmp, delete=False) as f:
        f.write(data)
        path = f.name
    try:
        r = subprocess.run([args.harness, "replay", "decoder" if bundle else "reader", path, "--seconds", str(args.seconds),
                            "--mb", str(args.mb)],
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=args.seconds * 3 + 10)
        if args.kind == "memory":
            return r.returncode == 97
        if args.kind == "hang":
            return r.returncode == 98
        return r.returncode not in (0, 97, 98)
    except subprocess.TimeoutExpired:
        return False
    finally:
        os.remove(path)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--harness", required=True)
    ap.add_argument("input")
    ap.add_argument("output")
    ap.add_argument("--seconds", type=int, default=10)
    ap.add_argument("--budget", type=int, default=600, help="most candidates tried")
    ap.add_argument("--tmp", default=None)
    ap.add_argument("--kind", default="trap", choices=["trap", "memory", "hang"], help="what the input must keep doing")
    ap.add_argument("--mb", type=int, default=768, help="memory limit of the child (the fuzzer's)")
    args = ap.parse_args()
    name = os.path.basename(args.input)
    ext = name[:-4].rsplit(".", 1)[-1] if name.endswith(".bin") else name.rsplit(".", 1)[-1]
    data = open(args.input, "rb").read()
    tries = 0

    def check(candidate):
        nonlocal tries
        tries += 1
        return traps(args, candidate, ext)

    if not check(data):
        sys.exit(f"{name}: does not trap with this harness")
    if data.startswith(MAGIC):
        # A bundle: packets left out, last first, while it still does what it did.
        head, packets = split_bundle(data)
        k = len(packets) - 1
        while k >= 0 and tries < args.budget:
            candidate = packets[:k] + packets[k + 1:]
            if candidate and check(join_bundle(head, candidate)):
                packets = candidate
            k -= 1
        data = join_bundle(head, packets)
        open(args.output, "wb").write(data)
        print(f"{name}: {os.path.getsize(args.input)} -> {len(data)} bytes ({len(packets)} packets) in {tries} runs")
        return
    # The shortest prefix that still traps.
    lo, hi = 0, len(data)
    while hi - lo > 1 and tries < args.budget:
        mid = (lo + hi) // 2
        if check(data[:mid]):
            hi = mid
        else:
            lo = mid
    data = data[:hi]
    # Runs of bytes zeroed, largest first: keeps every offset in the file valid (containers that
    # point into themselves stop trapping when bytes move) and the zeros compress away.
    run = 1 << max(2, (len(data) // 8).bit_length() - 1)
    while run >= 4 and tries < args.budget:
        for at in range(0, len(data), run):
            if tries >= args.budget:
                break
            if any(data[at:at + run]):
                candidate = data[:at] + bytes(len(data[at:at + run])) + data[at + run:]
                if check(candidate):
                    data = candidate
        run //= 4
    # Chunks cut out, largest first.
    chunk = max(1, len(data) // 4)
    while chunk >= 1 and tries < args.budget:
        at = 0
        while at < len(data) and tries < args.budget:
            candidate = data[:at] + data[at + chunk:]
            if candidate and check(candidate):
                data = candidate
            else:
                at += chunk
        chunk //= 2
    open(args.output, "wb").write(data)
    print(f"{name}: {os.path.getsize(args.input)} -> {len(data)} bytes in {tries} runs")


if __name__ == "__main__":
    main()
