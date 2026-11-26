#!/usr/bin/env python3
"""Mutation fuzzer for the native engine's readers and decoders.

Each seed file is damaged many times over (byte and bit flips, truncation, corrupted length
fields, duplicated / removed / overwritten chunks) by the harness's `fuzz` mode, which runs the
mutations in one child process and names each before it runs. When the child dies, hangs or
passes its memory limit, the driver saves that input (`mutate` writes it again from the seed, the
iteration and the generator seed) and starts the next child after it.

    fuzz.py --harness <binary> --seeds <folder> --out <folder> [--mode reader|decoder|both]
            [--budget 3000] [--rng 1] [--jobs 3] [--seconds 10] [--mb 768]

`reader`: the damaged file through its reader, the first packets of each track through the
decoders, then seeks. `decoder`: the seed's packets and codec configuration damaged and fed
straight to each of our decoders. Saved inputs replay with the harness's `replay` mode. Once
fixed, a finding goes into regress/ (reader inputs shrunk with minimise.py; gzipped), which
regress.sh replays.
"""
import argparse
import concurrent.futures
import os
import re
import subprocess
import sys
import threading

lock = threading.Lock()


def signature(args, mode, saved):
    """The innermost frames of ours in the crash, to tell findings apart."""
    try:
        r = subprocess.run(["lldb", "-b", "-o", "run", "-o", "bt 30", "--", args.symbols or args.harness, "replay", mode, saved,
                            "--seconds", str(args.seconds), "--mb", str(args.mb)],
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
    except subprocess.TimeoutExpired:
        return "?"
    frames = []
    for line in r.stdout.decode("utf-8", "replace").splitlines():
        m = re.search(r"frame #\d+: \S+ \S+`(.+?)( \+ \d+)?( at .*)?$", line)
        if not m:
            continue
        name = m.group(1)
        if any(skip in name for skip in ("Swift.", "swift_", "__asan", "closure #1 in closure", "specialized Array", "specialized Data",
                                         "_assertionFailure", "_fatalError", "merged ", "protocol witness", "$ss", "libsystem",
                                         "__pthread", "abort", "raise", "Foundation.", "__DataStorage", "main", "robust")):
            continue
        name = re.sub(r"\(.*", "", name).replace("generic specialization ", "").replace("specialized ", "")
        at = re.search(r" at (\S+\.swift:\d+)", line)
        frames.append(name.strip() + (f" ({at.group(1)})" if at else ""))
        if len(frames) == 3:
            break
    return " < ".join(frames) or "?"


def fuzz_seed(args, mode, seed):
    name = os.path.basename(seed)
    out_dir = os.path.join(args.out, mode, name)
    findings = []
    seen = {}
    at, end = args.first, args.first + args.budget
    ran = 0
    while at < end:
        cmd = [args.harness, "fuzz", mode, seed, str(at), str(end - at), str(args.rng), "--seconds", str(args.seconds),
               "--mb", str(args.mb), "--decode", str(args.decode)]
        child = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            # The child ends itself on a hang; the driver's limit is only a backstop.
            stdout, stderr = child.communicate(timeout=args.seconds * 4 + (end - at) * args.seconds)
        except subprocess.TimeoutExpired:
            child.kill()
            stdout, stderr = child.communicate()
        lines = stdout.decode("utf-8", "replace").splitlines()
        last = None
        for line in lines:
            if line.startswith("i "):
                last = int(line[2:])
        if child.returncode == 0:
            ran += end - at
            break
        if last is None:
            findings.append((name, mode, "setup", -1, (stderr.decode("utf-8", "replace").strip().splitlines() or ["no decodable track"])[-1][:200], ""))
            break
        ran += last - at + 1
        kind = {97: "memory", 98: "hang"}.get(child.returncode, "crash")
        err = stderr.decode("utf-8", "replace")
        message = next((l for l in err.splitlines() if "Fatal error" in l or "ERROR: AddressSanitizer" in l), "")
        message = re.sub(r"0x[0-9a-f]+", "", message)[:160] or (lines[-1] if kind != "crash" else f"exit {child.returncode}")
        os.makedirs(out_dir, exist_ok=True)
        ext = ".dvpk" if mode == "decoder" else "." + name.rsplit(".", 1)[-1] + ".bin"
        saved = os.path.join(out_dir, f"{kind}-{args.rng}-{last}{ext}")
        subprocess.run([args.harness, "mutate", mode, seed, str(last), "1", str(args.rng), saved], stdin=subprocess.DEVNULL,
                       capture_output=True, timeout=120)
        # The debugger costs seconds: only a seed's first crashes are located.
        located = sum(1 for f in findings if f[2] == "crash")
        where = signature(args, mode, saved) if kind == "crash" and args.signatures and located < args.locate else ""
        key = (kind, message if kind == "crash" else "", where)
        seen[key] = seen.get(key, 0) + 1
        if seen[key] > args.keep:
            # Enough inputs of this kind are kept; the count still goes in the table.
            if os.path.exists(saved):
                os.remove(saved)
            saved = ""
        findings.append((name, mode, kind, last, message, where, saved))
        with lock:
            if seen[key] == 1:
                print(f"{mode:7} {name}: {kind} at {last}: {message} [{where}]", flush=True)
        at = last + 1
    return name, mode, ran, findings


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--harness", required=True)
    ap.add_argument("--symbols", default="", help="a build of the harness to take crash locations from (default: --harness)")
    ap.add_argument("--seeds", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--mode", default="both", choices=["reader", "decoder", "both"])
    ap.add_argument("--budget", type=int, default=3000, help="mutations per seed and mode")
    ap.add_argument("--first", type=int, default=0)
    ap.add_argument("--rng", type=int, default=1)
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--seconds", type=int, default=10, help="time limit per mutation")
    ap.add_argument("--mb", type=int, default=768, help="memory limit of the child")
    ap.add_argument("--decode", type=int, default=24, help="packets per track a reader run decodes")
    ap.add_argument("--keep", type=int, default=2, help="inputs kept per distinct finding")
    ap.add_argument("--no-signatures", dest="signatures", action="store_false")
    ap.add_argument("--locate", type=int, default=6, help="crashes per seed located with the debugger")
    ap.add_argument("--only", default="")
    args = ap.parse_args()
    seeds = sorted(os.path.join(root, n) for root, _, names in os.walk(args.seeds) for n in names
                   if not n.startswith(".") and args.only in os.path.join(root, n))
    modes = ["reader", "decoder"] if args.mode == "both" else [args.mode]
    jobs = [(m, s) for m in modes for s in seeds]
    os.makedirs(args.out, exist_ok=True)
    total, rows, table = 0, [], []
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for name, mode, ran, findings in pool.map(lambda j: fuzz_seed(args, j[0], j[1]), jobs):
            total += ran
            rows += findings
            kinds = {}
            for f in findings:
                kinds[f[2]] = kinds.get(f[2], 0) + 1
            distinct = len({(f[2], f[4] if f[2] == "crash" else "", f[5]) for f in findings})
            table.append(f"{mode:8}{name:40}{ran:>8}{kinds.get('crash', 0):>7}{kinds.get('hang', 0):>6}{kinds.get('memory', 0):>8}{distinct:>10}"
                         + ("  (no decodable track)" if kinds.get("setup") else ""))
    tag = f"{args.mode}-rng{args.rng}-{args.first}"
    with open(os.path.join(args.out, f"findings-{tag}.tsv"), "w") as f:
        f.write("seed\tmode\tkind\titeration\tmessage\twhere\tsaved\n")
        for row in rows:
            f.write("\t".join(str(v) for v in row) + "\n")
    head = f"{'mode':8}{'seed':40}{'ran':>8}{'crash':>7}{'hang':>6}{'memory':>8}{'distinct':>10}"
    text = "\n".join([head] + table + [f"total mutations run: {total}; findings: {sum(1 for r in rows if r[2] != 'setup')}"])
    with open(os.path.join(args.out, f"summary-{tag}.txt"), "w") as f:
        f.write(text + "\n")
    print(text)
    sys.exit(0)


if __name__ == "__main__":
    main()
