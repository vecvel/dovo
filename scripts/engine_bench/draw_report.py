#!/usr/bin/env python3
"""Prints the drawing benchmark's results (apple/Bench/DrawBench.swift): per bench page the core
whole on one thread, in bands on one thread and on every core, and CoreGraphics (median ms and
spread over the rounds, the first drawing), whether the bands gave the whole page's bytes; then the
small scenes against CoreGraphics.

Usage: draw_report.py <done.json>
"""
import json
import sys

run = json.load(open(sys.argv[1]))
print(f"{run['device']}  {run['system']}  {run['cores']} cores  started {run['started']}  heat: {run['thermalAtStart']} -> {run['thermalAtEnd']}")
print()
kinds = [("whole", "whole ms"), ("bands", "bands ms"), ("threads", f"{run['cores']} threads ms"), ("cg", "CG ms")]
print(f"{'page':13} " + " ".join(f"{label:>16}" for _, label in kinds) + f" {'whole/CG':>8} {'cold ours/CG':>14}  bands")
for p in run["pages"]:
    if p.get("error"):
        print(f"{p['name']:13} FAILED {p['error']}")
        continue
    cells = " ".join(f"{p[k]['medianMs']:9.2f} ±{p[k]['spreadPercent']:4.1f}%" for k, _ in kinds)
    print(f"{p['name']:13} {cells} {p['whole']['medianMs'] / p['cg']['medianMs']:8.2f} "
          f"{p['whole']['coldMs']:6.1f}/{p['cg']['coldMs']:<7.1f}  {'same' if p['bandsEqual'] else 'DIFFER'}")
print()
print(f"{'scene':24} {'ours µs':>9} {'CG µs':>9} {'ours/CG':>8}")
total = [0.0, 0.0]
for s in run["scenes"]:
    total[0] += s["oursMicros"]
    total[1] += s["cgMicros"]
    print(f"{s['name']:24} {s['oursMicros']:9.2f} {s['cgMicros']:9.2f} {s['oursMicros'] / s['cgMicros']:8.2f}")
if run["scenes"]:
    print(f"{'all':24} {total[0]:9.2f} {total[1]:9.2f} {total[0] / total[1]:8.2f}")
    print(f"{sum(s['oursMicros'] <= s['cgMicros'] for s in run['scenes'])} of {len(run['scenes'])} scene(s) at or under CoreGraphics")
