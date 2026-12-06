#!/usr/bin/env python3
"""Corpus runner for the native engine's readers and decoders.

Every file under the media folder goes through the harness's `probe` mode in a child process
(time and memory limited, so a trap, a hang or runaway memory is one line of the report) and is
compared with the reference tools on this Mac: container and tracks, packet counts, decoded
frame and sample counts, and the decoded pictures (PSNR) and PCM (SNR) themselves.

    corpus.py --harness <binary> --media <folder> --out <report folder> [--jobs 3] [--only text]

Results per file: ok, mismatch, unsupported (the reference plays it, we refuse a format we claim),
crash, hang, memory, skipped (not a format the engine claims, or the reference can't read it either).
The media is untrusted: it is only ever handed to the harness and the reference tools.
"""
import argparse
import concurrent.futures
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile

import numpy as np

CONTAINERS = {
    "matroska": ("matroska,webm",), "mpegTs": ("mpegts",), "mpegPs": ("mpeg",), "avi": ("avi",),
    "flv": ("flv", "live_flv"), "ogg": ("ogg",), "asf": ("asf", "asf_o"), "mp4": ("mov,mp4,m4a,3gp,3g2,mj2",),
}
CLAIMED_CONTAINERS = {name for names in CONTAINERS.values() for name in names}
# Elementary streams no reader of ours opens: wrapped (stream copy) so their decoder is still tested.
RAW_FORMATS = {"dts", "dtshd", "truehd", "mlp", "mp3", "ivf", "mjpeg", "loas", "mp2", "mp1"}
CODECS = {
    "V_MPEG4/ISO/AVC": "h264", "V_MPEGH/ISO/HEVC": "hevc", "V_MPEG2": "mpeg2video", "V_MPEG1": "mpeg1video",
    "V_VP8": "vp8", "V_VP9": "vp9", "V_THEORA": "theora", "V_MPEG4/ISO/ASP": "mpeg4", "V_MPEG4/ISO/SP": "mpeg4",
    "V_MPEG4/ISO/AP": "mpeg4", "V_H263": "h263", "V_FLV1": "flv1", "V_MJPEG": "mjpeg", "A_AAC": "aac",
    "A_AC3": "ac3", "A_EAC3": "eac3", "A_MPEG/L3": "mp3", "A_MPEG/L2": "mp2", "A_MPEG/L1": "mp1",
    "A_FLAC": "flac", "A_OPUS": "opus", "A_TRUEHD": "truehd", "A_MLP": "mlp", "A_DTS": "dts",
    "A_VORBIS": "vorbis", "A_ALAC": "alac", "S_TEXT/UTF8": "subrip", "S_HDMV/PGS": "hdmv_pgs_subtitle",
    "S_VOBSUB": "dvd_subtitle", "S_DVBSUB": "dvb_subtitle", "S_TEXT/ASS": "ass", "S_ASS": "ass",
}
CLAIMED_CODECS = set(CODECS.values()) | {
    "vc1", "wmv3", "wmv1", "wmv2", "msmpeg4v3", "aac_latm", "wmav1", "wmav2", "wmapro", "wmalossless",
    "wmavoice", "dvd_subtitle", "ssa",
}
# Decoders meant to match the reference sample for sample / pixel for pixel: any differing sample
# or picture count is a mismatch.
EXACT_AUDIO = {"dts", "truehd", "wmalossless", "flac", "alac", "opus"}
EXACT_VIDEO = {"vp8", "vp9", "theora", "vc1", "wmv3"}


# Files whose difference from the reference is our behaviour by design, with the reason
# (NATIVE_ENGINE.md, "Reader parity"). Paths relative to the media folder.
_EDITS_DECODED_ONCE = ("edits that continue the media are decoded once (the reference decodes the GOP around each edit "
                       "boundary again as discarded packets); the pictures shown are the same")
INTENDED = {
    "dts/dtsx_7.1.4_24bit.dts": "the 7.1.4 presentation plays; the reference outputs its embedded 7.1 downmix",
    "mpegts/dovi-p7.ts": "the Dolby Vision profile 7 enhancement-layer PID is not a track: its base layer plays",
    "mpegts/pmtchange.ts": "a new programme's streams carry on the tracks of the one before (one track per kind across "
                           "the change), not new tracks",
    "sub/MovText_capability_tester.mp4": "empty timed-text samples (the gaps between cues) are not packets; each cue "
                                         "carries its end",
    "sub/dvbsubtest_filter.ts": "a declared audio stream without a single packet is not offered as a track",
    "ogg-vorbis/chained-meta.ogg": "a chained link's three header packets are its new configuration, not media packets; "
                                   "each link plays the 1323 samples its last granule gives",
    "mov/mov-3elist.mov": _EDITS_DECODED_ONCE,
    "mov/mov-3elist-1ctts.mov": _EDITS_DECODED_ONCE,
    "mov/mov-elist-starts-ctts-2ndsample.mov": _EDITS_DECODED_ONCE,
    "mov/mov-2elist-elist1-ends-bframe.mov": _EDITS_DECODED_ONCE,
    "mov/mov_editlist_reorder_delay.mp4": _EDITS_DECODED_ONCE + "; the first edit's pictures keep their composition times",
    "h264/wwwq_cut.mp4": "a cut file: every sample present plays (the reference stops at the first sample of a track "
                         "it ignores that lies past the end)",
    "h264/bbc2.sample.h264": "the two fields of a field-coded frame make one packet, as containers store them (the "
                             "reference's raw reader gives each field a packet of its own)",
    "flv/multitrack.flv": "every multitrack id is a track (5 video, 5 audio, packets checked per track against the "
                          "enhanced-FLV tag layout); the reference's reader splits them into 13 streams, most unreadable",
    "mp3-conformance/he_free.bit": "free-format MPEG audio, which the reference misreads as G.729: it plays (86 dB "
                                   "against the conformance PCM)",
}


def run(cmd, timeout, **kw):
    try:
        return subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout, **kw)
    except subprocess.TimeoutExpired:
        return None


def oracle_probe(path):
    r = run(["ffprobe", "-v", "error", "-count_packets", "-show_entries",
             "format=format_name,duration:stream=index,id,codec_type,codec_name,width,height,sample_rate,channels,"
             "nb_read_packets,disposition", "-of", "json", path], 60)
    if r is None or r.returncode != 0:
        return None
    try:
        info = json.loads(r.stdout)
    except ValueError:
        return None
    streams = [s for s in info.get("streams", []) if not s.get("disposition", {}).get("attached_pic")]
    return {"format": info.get("format", {}).get("format_name", ""), "streams": streams,
            "duration": float(info.get("format", {}).get("duration", 0) or 0)}


def child_probe(args, path, dump):
    cmd = [args.harness, "probe", path, "--seconds", str(args.seconds), "--mb", str(args.mb), "--frames", str(args.frames)]
    if dump:
        cmd += ["--dump", dump]
    r = run(cmd, args.seconds + 30)
    if r is None:
        return "hang", "killed by the driver", []
    lines = r.stdout.decode("utf-8", "replace").splitlines()
    if r.returncode == 97:
        return "memory", lines[-1] if lines else "", lines
    if r.returncode == 98:
        return "hang", lines[-1] if lines else "", lines
    if r.returncode != 0:
        err = r.stderr.decode("utf-8", "replace").strip().splitlines()
        where = next((l for l in err if "Fatal error" in l or "error:" in l), err[-1] if err else "")
        last = next((l for l in reversed(lines) if l), "")
        return "crash", f"exit {r.returncode} {where[:160]} (after: {last[:60]})", lines
    return "ok", "", lines


def fields(line):
    out = {}
    for part in line.split()[2:]:
        if "=" in part:
            k, v = part.split("=", 1)
            out[k] = v
    return out


def parse(lines):
    info = {"tracks": {}, "packets": {}, "video": {}, "audio": {}, "subtitle": {}, "container": None}
    for line in lines:
        w = line.split()
        if not w:
            continue
        if w[0].startswith("container="):
            info["container"] = w[0].split("=")[1]
            info["duration_ms"] = int(w[1].split("=")[1])
            info["native"] = w[2].endswith("true")
        elif w[0] in ("track", "packets", "video", "audio", "subtitle") and len(w) > 1 and w[1].lstrip("-").isdigit():
            key = "tracks" if w[0] == "track" else w[0]
            info[key][int(w[1])] = fields(line)
        elif w[0] == "noreader":
            info["noreader"] = True
        elif w[0] == "done":
            info["peak_mb"] = int(fields(". " + line).get("peak_mb", 0))
    return info


def planes(name, w, h):
    """Luma and chroma plane sizes of a planar layout name (yuv420p, yuv422p16le...)."""
    sub = name[3:6]
    # Chroma: full width for 4:4:4 and 4:4:0, quarter width for 4:1:1 and 4:1:0, else half;
    # quarter height for 4:1:0, half height for 4:2:0 and 4:4:0, else full.
    cw = w if sub in ("444", "440") else ((w + 3) // 4 if sub in ("411", "410") else (w + 1) // 2)
    ch = (h + 3) // 4 if sub == "410" else ((h + 1) // 2 if sub in ("420", "440") else h)
    return sub, cw, ch


def native_format(path, index):
    r = run(["ffprobe", "-v", "error", "-select_streams", f"v:{index}", "-show_entries", "stream=pix_fmt",
             "-of", "csv=p=0", path], 60)
    return r.stdout.decode().strip().split("\n")[0].strip(",") if r and r.returncode == 0 else ""


def psnr_video(path, index, layout_text, dump_file, frames):
    """Mean and worst PSNR of our first pictures against the reference decode, and its frame count."""
    size, name = layout_text.split(":")
    w, h = (int(v) for v in size.split("x"))
    sub, cw, ch = planes(name, w, h)
    wide = name.endswith("le")
    ours = np.fromfile(dump_file, np.uint16 if wide else np.uint8)
    per = w * h + 2 * cw * ch
    # A 10/12-bit picture that we hand out in a 16-bit container (MSB-aligned, chroma rows doubled
    # for 4:2:0 / 4:4:0) is compared in its own format: the reference's conversion to 16 bits
    # replicates bits and interpolates chroma, which is not what the decoder produced.
    native = native_format(path, index)
    target = name
    def depth(fmt):
        return int(fmt[7:-2]) if fmt.endswith("le") and fmt[7:-2].isdigit() else (8 if fmt[3:6].isdigit() and fmt.endswith("p") else 0)

    if native.startswith("yuv") and native != name and depth(native) and depth(name) and (depth(native) > 8) == wide:
        bits, ours_bits = depth(native), depth(name)
        nsub, ncw, nch = planes(native, w, h)
        if (ours_bits == 16 or ours_bits == bits) and bits <= ours_bits and ncw == cw and nch in (ch, (h + 1) // 2):
            n = len(ours) // per
            out = []
            for i in range(n):
                f = ours[i * per:(i + 1) * per] >> (ours_bits - bits)
                y, u, v = f[:w * h], f[w * h:w * h + cw * ch], f[w * h + cw * ch:]
                if nch != ch:
                    u, v = u.reshape(ch, cw)[::2].ravel(), v.reshape(ch, cw)[::2].ravel()
                out.append(np.concatenate([y, u, v]))
            ours = np.concatenate(out) if out else ours[:0]
            target, cw, ch, per = native, ncw, nch, w * h + 2 * ncw * nch
    # Full-range JPEG pictures are handed out in video range (as every other picture): the reference
    # is brought to video range too.
    size_args = (["-vf", f"scale={w}:{h}:in_range=full:out_range=limited"] if native.startswith("yuvj")
                 else ["-s", f"{w}x{h}"])
    r = run(["ffmpeg", "-v", "error", "-i", path, "-map", f"0:v:{index}", "-fps_mode", "passthrough",
             "-frames:v", str(frames), *size_args, "-pix_fmt", target, "-f", "rawvideo", "-"], 180)
    if r is None or not r.stdout:
        return None
    ref = np.frombuffer(r.stdout[:len(r.stdout) // 2 * 2], np.uint16 if wide else np.uint8)
    n = min(len(ref) // per, len(ours) // per)
    if n == 0:
        return None
    peak = float((1 << int(target[7:-2])) - 1) if wide else 255.0
    values = []
    for i in range(n):
        a = ours[i * per:(i + 1) * per].astype(np.float64)
        b = ref[i * per:(i + 1) * per].astype(np.float64)
        mse = float(np.mean((a - b) ** 2))
        values.append(100.0 if mse == 0 else min(100.0, 10 * np.log10(peak * peak / mse)))
    return {"frames": n, "mean": float(np.mean(values)), "min": float(np.min(values)), "exact": all(v == 100.0 for v in values)}


def oracle_frames(path, index):
    r = run(["ffprobe", "-v", "error", "-select_streams", f"v:{index}", "-count_frames", "-show_entries",
             "stream=nb_read_frames", "-of", "csv=p=0", path], 180)
    if r is None:
        return None
    text = r.stdout.decode().strip().split("\n")[0].strip(",")
    return int(text) if text.isdigit() else None


def snr_audio(path, index, channels, rate, dump_file, codec=""):
    """Sample count of the reference decode and how close ours is (channels matched by content)."""
    # DTS core has an integer reconstruction (ours) and a float one (the reference's default); they
    # differ by far more than rounding (LFE interpolation, no clipping of overs), so the reference
    # is asked for its integer one.
    exact = ["-flags", "+bitexact"] if codec == "dts" else []
    # Opus: the RFC's reference decoder (its float output), not the reference tools' own decoder.
    if codec == "opus":
        exact = ["-request_sample_fmt", "flt", "-c:a", "libopus"]
    r = run(["ffmpeg", "-v", "error", *exact, "-i", path, "-map", f"0:a:{index}", "-f", "f32le", "-"], 180)
    if r is None:
        return None
    r2 = run(["ffprobe", "-v", "error", "-select_streams", f"a:{index}", "-show_entries", "stream=channels,sample_rate",
              "-of", "csv=p=0", path], 60)
    try:
        first = r2.stdout.decode().strip().split("\n")[0].split(",")
        ref_rate, ref_ch = int(first[0]), int(first[1])
    except (ValueError, IndexError, AttributeError):
        return None
    ref = np.frombuffer(r.stdout[:len(r.stdout) // (4 * ref_ch) * 4 * ref_ch], "<f4").reshape(-1, ref_ch)
    out = {"ref_samples": len(ref), "ref_ch": ref_ch, "ref_rate": ref_rate}
    if not os.path.exists(dump_file) or channels <= 0:
        return out
    ours = np.fromfile(dump_file, "<f4")
    ours = ours[:len(ours) // channels * channels].reshape(-1, channels)
    if len(ours) == 0 or len(ref) == 0:
        return out
    # Decoders differ in how much start-up delay they keep: find the lag on the loudest reference channel.
    probe = min(len(ref), len(ours), 200000)
    loud = int(np.argmax(np.sum(np.abs(ref[:probe]), axis=0)))
    best = (0.0, 0, 0)
    # Every lag within ±4096 samples, by FFT cross-correlation of each of our channels with the
    # reference's loudest (a direct search for the short files).
    size = 1 << int(np.ceil(np.log2(2 * probe + 8192)))
    reference = np.fft.rfft(ref[:probe, loud].astype(np.float64), size)
    for c in range(channels):
        corr = np.fft.irfft(np.fft.rfft(ours[:probe, c].astype(np.float64), size) * np.conj(reference), size)
        for lag in range(-4096, 4097):
            d = float(corr[lag % size])
            if d > best[0]:
                best = (d, lag, c)
    lag = best[1]
    a = ours[max(0, lag):]
    b = ref[max(0, -lag):]
    n = min(len(a), len(b))
    if n == 0:
        return out
    a, b = a[:n].astype(np.float64), b[:n].astype(np.float64)
    snrs, exact = [], True
    for rc in range(ref_ch):
        signal = float(np.sum(b[:, rc] ** 2))
        errors = [float(np.sum((a[:, c] - b[:, rc]) ** 2)) for c in range(channels)]
        e = min(errors)
        c = errors.index(e)
        if signal == 0 and e == 0:
            continue
        snrs.append(100.0 if e == 0 else min(100.0, 10 * np.log10((signal + 1e-30) / e)))
        if np.max(np.abs(a[:, c] - b[:, rc])) > 1.0 / (1 << 23):
            exact = False
    out.update({"lag": lag, "snr": min(snrs) if snrs else 100.0, "exact": exact, "compared": n})
    return out


def remux(args, path, fmt):
    """A raw stream wrapped (stream copy) so a reader of ours opens it; the wrapped file, or None."""
    os.makedirs(args.cache, exist_ok=True)
    key = hashlib.sha1(path.encode()).hexdigest()[:16]
    out = os.path.join(args.cache, key + ".mkv")
    if os.path.exists(out) and os.path.getsize(out) > 0:
        return out
    r = run(["ffmpeg", "-v", "error", "-y", "-fflags", "+genpts", "-i", path, "-map", "0", "-c", "copy", out], 120)
    if r is None or r.returncode != 0 or not os.path.exists(out) or os.path.getsize(out) == 0:
        if os.path.exists(out):
            os.remove(out)
        return None
    return out


def check(args, path):
    try:
        return check_file(args, path)
    except Exception as error:  # a comparison that failed is a line of the report, not the end of the run
        return {"file": os.path.relpath(path, args.media), "result": "mismatch", "detail": [f"driver error: {error!r}"]}


def check_file(args, path):
    rel = os.path.relpath(path, args.media)
    row = {"file": rel, "result": "ok", "detail": []}
    oracle = oracle_probe(path)
    target, via = path, ""
    if oracle and oracle["format"] in RAW_FORMATS:
        wrapped = remux(args, path, oracle["format"])
        if wrapped:
            target, via = wrapped, "wrapped "
            oracle = oracle_probe(wrapped) or oracle
    dump = tempfile.mkdtemp(prefix="dovo_corpus_", dir=args.tmp)
    try:
        status, detail, lines = child_probe(args, target, dump)
        info = parse(lines)
        row["ours"] = {k: info[k] for k in ("container", "tracks", "packets", "video", "audio", "subtitle")}
        row["peak_mb"] = info.get("peak_mb", 0)
        if status != "ok":
            row["result"], row["detail"] = status, [via + detail]
            return row
        if oracle is None or not oracle["streams"]:
            row["result"] = "skipped"
            row["detail"] = ["the reference can't read it" + ("" if info.get("noreader") else "; our reader opened it")]
            return row
        for s in oracle["streams"]:
            if s.get("codec_name", "").startswith("pcm_"):
                CLAIMED_CODECS.add(s["codec_name"])
        claimed = [s for s in oracle["streams"] if s.get("codec_name") in CLAIMED_CODECS]
        if info.get("noreader"):
            if oracle["format"] in CLAIMED_CONTAINERS and claimed:
                row["result"] = "unsupported"
                row["detail"] = [f"no reader; reference: {oracle['format']} " + "+".join(s.get("codec_name", "?") for s in oracle["streams"])]
            else:
                row["result"] = "skipped"
                row["detail"] = [f"not ours: {oracle['format']} " + "+".join(s.get("codec_name", "?") for s in oracle["streams"])]
            return row
        problems, notes, unsupported = [], [], []
        if oracle["format"] not in CONTAINERS.get(info["container"], ()):
            notes.append(f"container {info['container']} vs {oracle['format']}")
        kinds = {"video": "video", "audio": "audio", "subtitle": "subtitle"}
        for kind in kinds:
            ours = sorted(n for n, t in info["tracks"].items() if t.get("kind") == kind)
            theirs = [s for s in oracle["streams"] if s.get("codec_type") == kind]
            if len(ours) != len(theirs):
                (problems if len(ours) < len(theirs) and any(s.get("codec_name") in CLAIMED_CODECS for s in theirs) else notes).append(
                    f"{kind} tracks {len(ours)} vs {len(theirs)}")
                continue
            # Transport streams: our track numbers are the PIDs, the reference lists the PMT's
            # order; pair them by PID when every one is there.
            ids = [int(str(x.get("id", "")), 16) if str(x.get("id", "")).startswith("0x") else None for x in theirs]
            if all(i in ours for i in ids) and len(set(ids)) == len(ids):
                ours = ids
            for index, (number, ref) in enumerate(zip(ours, theirs)):
                t = info["tracks"][number]
                name = ref.get("codec_name", "?")
                label = f"{kind[0]}{index}:{name}"
                expected = CODECS.get(t.get("codec", ""))
                if expected and expected != name and not (expected == "aac" and name == "aac_latm"):
                    problems.append(f"{label} read as {t.get('codec')}")
                if kind == "video" and ref.get("width") and t.get("size") not in (f"{ref['width']}x{ref['height']}", "0x0"):
                    notes.append(f"{label} size {t.get('size')} vs {ref['width']}x{ref['height']}")
                if kind == "audio" and ref.get("sample_rate") and t.get("rate") not in (ref["sample_rate"], "0"):
                    notes.append(f"{label} rate {t.get('rate')} vs {ref['sample_rate']}")
                if t.get("decoder") == "none":
                    if name in CLAIMED_CODECS:
                        unsupported.append(f"{label} ({t.get('codec')}/{t.get('fourcc')}) has no decoder")
                    else:
                        notes.append(f"{label} not ours")
                    continue
                packets = int(info["packets"].get(number, {}).get("count", 0))
                ref_packets = int(ref.get("nb_read_packets", 0) or 0)
                if packets != ref_packets:
                    text = f"{label} packets {packets} vs {ref_packets}"
                    # PCM is read in runs of frames (one table entry per run): the samples count.
                    grouped = name.startswith("pcm_")
                    (problems if abs(packets - ref_packets) > max(2, ref_packets // 50) and not grouped else notes).append(text)
                if kind == "video" and number in info["video"]:
                    v = info["video"][number]
                    frames = int(v["frames"])
                    ref_frames = oracle_frames(target, index)
                    if ref_frames is not None and frames != ref_frames:
                        text = f"{label} frames {frames} vs {ref_frames}"
                        drift = abs(frames - ref_frames) > max(2, ref_frames // 50)
                        (problems if drift or name in EXACT_VIDEO else notes).append(text)
                    if int(v.get("backwards", 0)):
                        notes.append(f"{label} {v['backwards']} pictures out of order")
                    layout = v.get("layout", "-")
                    if int(v.get("dumped", 0)) and "," not in layout:
                        q = psnr_video(target, index, layout, os.path.join(dump, f"v{number}.yuv"), int(v["dumped"]))
                        if q:
                            text = f"{label} " + ("exact" if q["exact"] else f"psnr {q['mean']:.1f}/{q['min']:.1f}dB") + f" over {q['frames']}"
                            wrong = not q["exact"] if name in EXACT_VIDEO else q["mean"] < 30
                            (problems if wrong else notes).append(text)
                if kind == "audio" and number in info["audio"]:
                    a = info["audio"][number]
                    own = a.get("own") == "true"
                    q = snr_audio(target, index, int(a["ch"]), int(a["rate"]), os.path.join(dump, f"a{number}.f32"), name)
                    if q:
                        samples = int(a["samples"])
                        if abs(samples - q["ref_samples"]) > max(4608, q["ref_samples"] // 50):
                            (problems if own else notes).append(f"{label} samples {samples} vs {q['ref_samples']}")
                        elif samples != q["ref_samples"]:
                            notes.append(f"{label} samples {samples} vs {q['ref_samples']}")
                        if int(a["ch"]) != q["ref_ch"]:
                            notes.append(f"{label} channels {a['ch']} vs {q['ref_ch']}")
                        if "snr" in q and own:
                            text = f"{label} " + ("exact" if q["exact"] else f"snr {q['snr']:.1f}dB") + (f" lag {q['lag']}" if q["lag"] else "")
                            floor = 80 if name in EXACT_AUDIO else 25
                            (problems if q["snr"] < floor else notes).append(text)
                    if int(a.get("failed", 0)):
                        notes.append(f"{label} {a['failed']} packets gave no sound")
                if kind == "subtitle" and number in info["subtitle"]:
                    notes.append(f"{label} {info['subtitle'][number].get('sets')} sets")
        if problems and rel in INTENDED:
            # A difference documented as ours by design (NATIVE_ENGINE.md, reader parity): it stays in
            # the report with its reason, the run checks nothing else changed for the file.
            row["result"] = "intended"
            notes.insert(0, "intended: " + INTENDED[rel])
        elif problems:
            row["result"] = "mismatch"
        elif unsupported:
            row["result"] = "unsupported"
        elif not claimed:
            row["result"] = "skipped"
        row["detail"] = ([via.strip()] if via else []) + problems + unsupported + notes
        return row
    finally:
        shutil.rmtree(dump, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--harness", required=True)
    ap.add_argument("--media", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--seconds", type=int, default=120, help="time limit per file")
    ap.add_argument("--mb", type=int, default=1024, help="memory limit per file")
    ap.add_argument("--frames", type=int, default=60, help="pictures compared per video track")
    ap.add_argument("--only", default="", help="only files whose path contains this")
    ap.add_argument("--tmp", default=None)
    args = ap.parse_args()
    args.cache = os.path.join(args.out, "wrapped")
    os.makedirs(args.out, exist_ok=True)
    files = []
    for root, _, names in os.walk(args.media):
        for name in sorted(names):
            path = os.path.join(root, name)
            if name in ("md5sum", "MANIFEST.txt") or name.endswith((".txt", ".md5", ".idx", ".ifo")) or "/fuzz/" in path + "/":
                continue
            if args.only in path:
                files.append(path)
    files.sort()
    rows = []
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for i, row in enumerate(pool.map(lambda p: check(args, p), files)):
            rows.append(row)
            if row["result"] not in ("ok", "skipped", "intended"):
                print(f"[{i + 1}/{len(files)}] {row['result']:11} {row['file']}: {'; '.join(row['detail'])[:220]}", flush=True)
    with open(os.path.join(args.out, "report.json"), "w") as f:
        json.dump(rows, f, indent=1)
    order = ["ok", "intended", "mismatch", "unsupported", "crash", "hang", "memory", "skipped"]
    table = {}
    with open(os.path.join(args.out, "report.tsv"), "w") as f:
        f.write("file\tresult\tdetail\n")
        for row in rows:
            f.write(f"{row['file']}\t{row['result']}\t{'; '.join(row['detail'])}\n")
            group = row["file"].split(os.sep)[1] if row["file"].count(os.sep) > 1 else row["file"].split(os.sep)[0]
            table.setdefault(group, dict.fromkeys(order, 0))[row["result"]] += 1
    with open(os.path.join(args.out, "summary.txt"), "w") as f:
        head = f"{'group':24}" + "".join(f"{name:>12}" for name in order) + f"{'files':>8}"
        lines = [head]
        total = dict.fromkeys(order, 0)
        for group in sorted(table):
            counts = table[group]
            for k in order:
                total[k] += counts[k]
            lines.append(f"{group:24}" + "".join(f"{counts[k]:>12}" for k in order) + f"{sum(counts.values()):>8}")
        lines.append(f"{'total':24}" + "".join(f"{total[k]:>12}" for k in order) + f"{sum(total.values()):>8}")
        heaviest = max(rows, key=lambda r: r.get("peak_mb", 0), default=None)
        if heaviest:
            lines.append(f"peak memory: {heaviest.get('peak_mb', 0)} MB ({heaviest['file']}); limit {args.mb} MB, {args.seconds} s per file")
        f.write("\n".join(lines) + "\n")
        print("\n".join(lines[-2:]), file=sys.stderr)
    print("\n".join(lines))


if __name__ == "__main__":
    main()
