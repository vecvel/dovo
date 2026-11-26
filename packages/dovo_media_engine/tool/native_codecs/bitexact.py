#!/usr/bin/env python3
"""DTS / TrueHD bit-exact gate: the harness's decode of each test stream against the reference
binary's integer decode, channels matched by content. Prints the share of identical samples per
reference channel (100 % everywhere is the pass mark, except where a line says otherwise).

    bitexact.py --harness <binary> --media <fate-suite folder>
"""
import argparse
import os
import subprocess
import tempfile

import numpy as np


def reference(path, fmt, extra=()):
    r = subprocess.run(["ffmpeg", "-v", "error", *extra, "-i", path, "-map", "0:a:0", "-f", fmt, "-"], capture_output=True)
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries", "stream=channels",
                            "-of", "csv=p=0", path], capture_output=True).stdout.decode().split()
    return r.stdout, int(probe[0].strip(",")) if probe else 0


def compare(name, ours, theirs, ch_ours, ch_ref):
    if ch_ours == 0 or ch_ref == 0:
        print(f"{name}: no channels (ours {ch_ours}, reference {ch_ref})")
        return
    n = min(len(ours) // ch_ours, len(theirs) // ch_ref)
    if n == 0:
        print(f"{name}: nothing to compare")
        return
    a = ours[:n * ch_ours].reshape(n, ch_ours)
    b = theirs[:n * ch_ref].reshape(n, ch_ref)
    shares = []
    for rc in range(ch_ref):
        same = max(np.mean(a[:, c] == b[:, rc]) for c in range(ch_ours))
        shares.append(f"{100 * same:.2f}%")
    print(f"{name}: frames ours {len(ours) // ch_ours} reference {len(theirs) // ch_ref}; identical: {' '.join(shares)}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--harness", required=True)
    ap.add_argument("--media", required=True)
    args = ap.parse_args()
    tmp = tempfile.mkdtemp()
    suite = os.path.join(args.media, "dts", "dcadec-suite")
    dts = ["dts/dts_es.dts", "dts/master_audio_7.1_24bit.dts", "dts/dtsx_7.1.4_24bit.dts"]
    if os.path.isdir(suite):
        dts += [f"dts/dcadec-suite/{n}" for n in sorted(os.listdir(suite)) if n.endswith(".dtshd")]
    for rel in dts:
        path = os.path.join(args.media, rel)
        if not os.path.exists(path):
            continue
        raw = path
        if path.endswith(".dtshd"):
            # The harness reads bare frames: the file's DTS-HD chunks are stripped first.
            raw = os.path.join(tmp, os.path.basename(path) + ".dts")
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", path, "-c", "copy", "-f", "dts", raw])
        out = os.path.join(tmp, "o.f32")
        r = subprocess.run([args.harness, "dtspcm", raw, out, "hd"], capture_output=True)
        lines = r.stdout.decode().strip().splitlines()
        info = lines[-1] if lines else r.stderr.decode()[-200:]
        try:
            channels = int(info.split("channels=")[1].split()[0])
        except (IndexError, ValueError):
            print(f"{rel}: harness failed: {info}")
            continue
        theirs, ref_channels = reference(path, "f32le", ("-flags", "+bitexact"))
        compare(rel, np.fromfile(out, "<f4"), np.frombuffer(theirs, "<f4"), channels, ref_channels)
    for rel in ["truehd/atmos.thd", "truehd/spdifenc-branch-padding.thd", "truehd/ticket-1726-monocut.thd"]:
        path = os.path.join(args.media, rel)
        if not os.path.exists(path):
            continue
        out = os.path.join(tmp, "o.s32")
        r = subprocess.run([args.harness, "thdpcm", path, out], capture_output=True)
        lines = r.stdout.decode().strip().splitlines()
        info = lines[-1] if lines else r.stderr.decode()[-200:]
        try:
            channels = int(info.split("channels=")[1].split()[0])
        except (IndexError, ValueError):
            print(f"{rel}: harness failed: {info}")
            continue
        theirs, ref_channels = reference(path, "s32le")
        compare(rel, np.fromfile(out, "<i4"), np.frombuffer(theirs, "<i4"), channels, ref_channels)


if __name__ == "__main__":
    main()
