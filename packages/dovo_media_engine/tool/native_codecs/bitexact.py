#!/usr/bin/env python3
"""Audio reference decodes and the DTS / TrueHD end-to-end bit-exact gate.

    bitexact.py refs --media <test-media folder> [--force] [--only <text>] [--decoder <binary>]
                     [--noise-free-decoder <binary>]
        Writes the reference decodes the core's `cargo test` reference cases read
        (DOVO_TEST_MEDIA=<folder> cargo test): refs/<file>.<s32|f32> beside a .layout file naming
        the channels in order. Lossless streams decode to the same integers in every correct decoder,
        so any decoder that passes its own conformance suite serves; lossy streams without a stored
        reference decode are written as float. --only limits the run to streams whose path contains
        the text; --decoder names the comparison decoder binary (default: the one on the PATH).
        Streams with noise fill (random signs the bitstream leaves to the decoder) also get
        refs/<file>.noise-free.f32, the coded spectrum alone, from a comparison decoder built with its
        noise fill silenced (tools/build-noise-free-decoder.sh in the media folder; its version reads
        "noise-free"), named by --noise-free-decoder.

    bitexact.py gate --harness <binary> --media <test-media folder>
        Runs the harness's decode of each DTS / TrueHD stream through the platform layer and compares
        it with the reference decode: channels matched by speaker label, frame counts equal, every
        sample identical. Exits non-zero on any mismatch.
"""
import argparse
import os
import subprocess
import sys
import tempfile

import numpy as np

# (stream, reference sample format). Lossless and fixed-point streams decode to s32 (24 bits and
# fewer sit in the top bits), lossy ones to f32.
REFERENCES = [
    ("fate-suite/truehd/atmos.thd", "s32"),
    ("fate-suite/truehd/ticket-1726-monocut.thd", "s32"),
    ("fate-suite/lossless-audio/truehd_5.1.raw", "s32"),
    ("fate-suite/lossless-audio/luckynight-partial.mlp", "s32"),
    ("fate-suite/dts/master_audio_7.1_24bit.dts", "s32"),
    ("fate-suite/dts/dts_es.dts", "s32"),
    *[(f"fate-suite/dts/dcadec-suite/{n}", "s32") for n in [
        "xll_51_16_192_768_0.dtshd", "xll_51_16_192_768_1.dtshd", "xll_51_24_48_768.dtshd",
        "xll_51_24_48_none.dtshd", "xll_71_24_48_768_0.dtshd", "xll_71_24_48_768_1.dtshd",
        "xll_71_24_96_768.dtshd", "xll_x96_51_24_96_1509.dtshd", "xll_xch_61_24_48_768.dtshd"]],
    ("fate-suite/lossless-audio/luckynight-partial.wma", "s32"),
    ("fate-suite/lossless-audio/master_audio_2.0_24bit.wma", "s32"),
    ("fate-suite/lossless-audio/g2_24bit.wma", "s32"),
    ("fate-suite/lossless-audio/Mega_Weird_Audio_Test_24bit.wma", "s32"),
    ("audio/tta/inside.tta", "s32"),
    ("audio/tta/luckynight-partial.tta", "s32"),
    ("real/ra3.ra", "s32"),
    ("seeds/wmv1_wmav1.asf", "f32"),
    *[(f"fate-suite/wmavoice/streaming_CBR-{rate}.wma", "f32") for rate in ["7K", "11K", "19K"]],
    ("seeds/wmv2_wmav2.wmv", "f32"),
    ("fate-suite/wmapro/Beethovens_9th-1_small.wma", "f32"),
    ("fate-suite/wmapro/latin_192_mulitchannel_cut.wma", "f32"),
    ("real/mc_sich_at3_132_small.wav", "f32"),
    ("audio/musepack/inside-mp7.mpc", "f32"),
    ("audio/musepack/inside-mp8.mpc", "f32"),
]
for name in ["luckynight-mac380-c2000", "luckynight-mac392b2-c4000", "luckynight-mac399-c2000",
             "sh3-mac397-c2000", "ticket1675-mac399-c5000", "NoLegacy-cut"]:
    REFERENCES.append((f"audio/ape/{name}.ape", "s32"))
for name in ["16bit-partial", "24bit-partial", "32bit_int-partial", "8bit-partial", "12bit-partial",
             "4.0_16-bit", "4.0_24-bit", "false_stereo", "zero_lsbs", "fast-partial", "high-partial",
             "vhigh-partial", "panslab_sample_5.1_16bit-partial", "panslab_sample_7.1_16bit-partial",
             "eva_2.22_6.1_16bit-partial", "mono_float-partial", "32bit_float-partial"]:
    REFERENCES.append((f"audio/wavpack/{name}.wv", "f32" if "float" in name else "s32"))
# ATRAC3 clips encoded from synthetic signals (tools/make-atrac3-clips.sh in the media folder).
for name in ["mono_052.at3", "mono_066.at3", "stereo_diff_066_js.at3", "stereo_diff_105.at3",
             "stereo_diff_132.at3", "stereo_pan_066_js.at3", "stereo_same_066_js.at3",
             "stereo_diff_066_js.rm", "stereo_diff_094_js.rm", "stereo_diff_105.rm", "stereo_diff_132.rm",
             "stereo_diff_146.rm", "stereo_same_132.rm", "stereo_diff_066_js.oma", "stereo_diff_132.oma",
             "stereo_pan_066_js.oma"]:
    REFERENCES.append((f"atrac3/{name}", "f32"))

# Streams whose reference decode needs a newer comparison decoder than the rest: ATRAC3 from release
# 8.1 on (earlier releases leave out the last coded subband when it starts on a band edge).
NEWER_DECODER = {("atrac3/", "real/mc_sich_at3_"): (8, 1)}

# Streams whose noise-filled coefficients carry decoder-chosen random signs: their coded part is
# compared through a noise-free reference decode (see --noise-free-decoder).
NOISE_FREE = ["real/ra_cook.rm"]

DTS_GATE = ["fate-suite/dts/dts_es.dts", "fate-suite/dts/master_audio_7.1_24bit.dts"] + [
    r for r, _ in REFERENCES if r.startswith("fate-suite/dts/dcadec-suite/")]
TRUEHD_GATE = [r for r, _ in REFERENCES if r.startswith("fate-suite/truehd/")]

# Channel names of the reference decoder's layouts, and the speaker labels the core uses for them.
LABELS = {"FL": 1, "FR": 2, "FC": 3, "LFE": 4, "SL": 5, "SR": 6, "FLC": 7, "FRC": 8, "BC": 9,
          "TC": 12, "TFL": 13, "TFC": 14, "TFR": 15, "TBL": 16, "TBC": 17, "TBR": 18, "BL": 33,
          "BR": 34, "WL": 35, "WR": 36, "LFE2": 37}


def layout_names(path):
    """The channel names of the reference decode of `path`, in order."""
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries",
                          "stream=channels,channel_layout", "-of", "default=nw=1", path],
                         capture_output=True, text=True).stdout
    fields = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    channels = int(fields.get("channels", "0"))
    layout = fields.get("channel_layout", "")
    if channels == 1:
        return ["FC"]
    if layout in ("", "unknown") and channels == 2:
        return ["FL", "FR"]
    r = subprocess.run(["ffmpeg", "-hide_banner", "-layouts"], capture_output=True, text=True).stdout
    for line in r.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0] == layout:
            return parts[1].split("+")
    raise SystemExit(f"{path}: unknown layout {layout!r} ({channels} channels)")


def labels(names):
    """Speaker labels for reference channel names; without side channels the back pair is the
    surround pair."""
    side = "SL" in names or "SR" in names
    out = []
    for n in names:
        if not side and n in ("BL", "BR"):
            n = "SL" if n == "BL" else "SR"
        out.append(LABELS[n])
    return out


# Vorbis streams decoded by the reference decoder library (libvorbisfile), in float.
VORBIS = [f"fate-suite/vorbis/{n}.ogg" for n in [
    "1.0-test_small", "1.0.1-test_small", "6", "beta3-test_small", "beta4-test_small", "chain-test1_small",
    "highrate-test_small", "lsp-test2_small", "lsp-test3_small", "lsp-test4_small", "lsp-test_small",
    "mono_small", "moog_small", "rc1-test_small", "rc2-test2_small", "rc2-test_small", "rc3-test_small",
    "sleepzor_small", "test-short2_small"]]

VORBIS_ORACLE = r"""
#include <stdio.h>
#include <vorbis/vorbisfile.h>
int main(int argc, char **argv) {
  OggVorbis_File vf;
  if (argc < 3 || ov_fopen(argv[1], &vf) < 0) return 1;
  FILE *out = fopen(argv[2], "wb");
  int section = -1;
  for (;;) {
    float **pcm;
    long n = ov_read_float(&vf, &pcm, 4096, &section);
    if (n == 0) break;
    if (n < 0) continue;
    int channels = ov_info(&vf, section)->channels;
    for (long i = 0; i < n; i++)
      for (int c = 0; c < channels; c++) fwrite(&pcm[c][i], 4, 1, out);
  }
  fclose(out);
  ov_clear(&vf);
  return 0;
}
"""


def vorbis_oracle(tmp):
    """Builds the reference Vorbis decode tool against the installed libvorbisfile."""
    src = os.path.join(tmp, "vorbisref.c")
    exe = os.path.join(tmp, "vorbisref")
    with open(src, "w") as f:
        f.write(VORBIS_ORACLE)
    prefix = subprocess.run(["brew", "--prefix"], capture_output=True, text=True).stdout.strip() or "/usr/local"
    subprocess.run(["cc", "-O2", f"-I{prefix}/include", src, f"-L{prefix}/lib", "-lvorbisfile", "-lvorbis",
                    "-logg", "-o", exe], check=True)
    return exe


def decoder_version(decoder):
    """The comparison decoder's release as a tuple; development builds count as newest."""
    words = subprocess.run([decoder, "-version"], capture_output=True, text=True).stdout.split()
    version = words[2] if len(words) > 2 else ""
    try:
        return tuple(int(p) for p in version.split("-")[0].split("."))
    except ValueError:
        return (999,)


def write_noise_free_refs(media, force, only, decoder):
    words = subprocess.run([decoder, "-version"], capture_output=True, text=True).stdout.split()
    if len(words) < 3 or "noise-free" not in words[2]:
        raise SystemExit(f"{decoder}: not a noise-free build (tools/build-noise-free-decoder.sh)")
    for rel in NOISE_FREE:
        if only and only not in rel:
            continue
        src = os.path.join(media, rel)
        dst = os.path.join(media, "refs", rel + ".noise-free.f32")
        if os.path.exists(dst) and not force:
            continue
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        subprocess.run([decoder, "-v", "error", "-y", "-flags", "+bitexact", "-i", src, "-map", "0:a:0",
                        "-f", "f32le", dst], check=True)
        with open(dst[: -len("f32")] + "layout", "w") as f:
            f.write(" ".join(layout_names(src)) + "\n")
        print(f"{rel}: wrote {os.path.getsize(dst)} bytes (noise-free)")


def write_refs(media, force, only, decoder):
    oracle = None
    version = decoder_version(decoder)
    for rel in VORBIS:
        if only and only not in rel:
            continue
        src = os.path.join(media, rel)
        dst = os.path.join(media, "refs", rel + ".f32")
        if not os.path.exists(src) or (os.path.exists(dst) and not force):
            continue
        oracle = oracle or vorbis_oracle(tempfile.mkdtemp())
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        subprocess.run([oracle, src, dst], check=True)
        names = layout_names(src)
        if len(names) == 6:
            names = ["FL", "FC", "FR", "BL", "BR", "LFE"]  # the Vorbis I 5.1 order
        with open(dst[:-3] + "layout", "w") as f:
            f.write(" ".join(names) + "\n")
        print(f"{rel}: wrote {os.path.getsize(dst)} bytes")
    for rel, fmt in REFERENCES:
        if only and only not in rel:
            continue
        src = os.path.join(media, rel)
        if not os.path.exists(src):
            print(f"{rel}: missing", file=sys.stderr)
            continue
        dst = os.path.join(media, "refs", rel + "." + fmt)
        if os.path.exists(dst) and not force:
            continue
        needed = next((v for prefixes, v in NEWER_DECODER.items() if rel.startswith(prefixes)), ())
        if version < needed:
            print(f"{rel}: needs comparison decoder {'.'.join(map(str, needed))} or later (--decoder)",
                  file=sys.stderr)
            continue
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        subprocess.run([decoder, "-v", "error", "-y", "-flags", "+bitexact", "-i", src, "-map", "0:a:0",
                        "-f", fmt + "le", dst], check=True)
        with open(dst[: -len(fmt)] + "layout", "w") as f:
            f.write(" ".join(layout_names(src)) + "\n")
        print(f"{rel}: wrote {os.path.getsize(dst)} bytes")


def reference(media, rel, fmt):
    path = os.path.join(media, "refs", rel + "." + fmt)
    names = open(path[: -len(fmt)] + "layout").read().split()
    data = np.fromfile(path, "<i4" if fmt == "s32" else "<f4")
    return data.reshape(-1, len(names)), labels(names)


def compare(name, ours, our_labels, theirs, their_labels):
    """True when every reference channel's samples equal those of our channel with its label."""
    if sorted(our_labels) != sorted(their_labels):
        print(f"{name}: FAIL speakers ours {our_labels} reference {their_labels}")
        return False
    if len(ours) != len(theirs):
        print(f"{name}: FAIL frames ours {len(ours)} reference {len(theirs)}")
        return False
    bad = []
    for rc, label in enumerate(their_labels):
        oc = our_labels.index(label)
        diff = np.count_nonzero(ours[:, oc] != theirs[:, rc])
        if diff:
            bad.append(f"speaker {label}: {diff} samples differ")
    if bad:
        print(f"{name}: FAIL " + "; ".join(bad))
        return False
    print(f"{name}: ok, {len(ours)} frames bit-exact")
    return True


def harness(binary, command, path, out):
    r = subprocess.run([binary, command, path, out], capture_output=True)
    lines = r.stdout.decode().strip().splitlines()
    info = lines[-1] if lines else r.stderr.decode()[-200:]
    fields = dict(f.split("=", 1) for f in info.split() if "=" in f)
    if "channels" not in fields or "speakers" not in fields:
        return None, None, info
    return int(fields["channels"]), [int(s) for s in fields["speakers"].split(",") if s], info


def gate(binary, media):
    tmp = tempfile.mkdtemp()
    ok = True
    for rel in DTS_GATE + TRUEHD_GATE:
        path = os.path.join(media, rel)
        if not os.path.exists(path):
            print(f"{rel}: FAIL missing")
            ok = False
            continue
        raw = path
        if path.endswith(".dtshd"):
            # The harness reads bare frames: the file's DTS-HD chunks are stripped first.
            raw = os.path.join(tmp, os.path.basename(path) + ".dts")
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", path, "-c", "copy", "-f", "dts", raw], check=True)
        out = os.path.join(tmp, "out.pcm")
        is_dts = rel in DTS_GATE
        channels, speakers, info = harness(binary, "dtspcm" if is_dts else "thdpcm", raw, out)
        if channels is None:
            print(f"{rel}: FAIL harness: {info}")
            ok = False
            continue
        if is_dts:
            ours = np.rint(np.fromfile(out, "<f4").astype(np.float64) * 2 ** 31).astype(np.int64)
        else:
            ours = np.fromfile(out, "<i4").astype(np.int64)
        theirs, their_labels = reference(media, rel, "s32")
        ok &= compare(rel, ours.reshape(-1, channels), speakers, theirs.astype(np.int64), their_labels)
    return ok


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="command", required=True)
    r = sub.add_parser("refs")
    r.add_argument("--media", required=True)
    r.add_argument("--force", action="store_true")
    r.add_argument("--only")
    r.add_argument("--decoder", default="ffmpeg")
    r.add_argument("--noise-free-decoder")
    g = sub.add_parser("gate")
    g.add_argument("--harness", required=True)
    g.add_argument("--media", required=True)
    args = ap.parse_args()
    if args.command == "refs":
        write_refs(args.media, args.force, args.only, args.decoder)
        if args.noise_free_decoder:
            write_noise_free_refs(args.media, args.force, args.only, args.noise_free_decoder)
        elif any(not args.only or args.only in rel for rel in NOISE_FREE):
            print("noise-free references skipped: no --noise-free-decoder", file=sys.stderr)
    elif not gate(args.harness, args.media):
        sys.exit(1)


if __name__ == "__main__":
    main()
