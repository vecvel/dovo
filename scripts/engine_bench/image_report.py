#!/usr/bin/env python3
"""Prints the image benchmark's results (apple/Bench/ImageBench.swift): per case the first and
median time, the peak memory and how much it grew, and the output (a saved file as the engine reads
it back).

Usage: image_report.py <done.json>
"""
import json
import sys

run = json.load(open(sys.argv[1]))
print(f"{run['device']}  {run['system']}  started {run['started']}  heat: {run['thermalAtStart']} -> {run['thermalAtEnd']}")
print()
header = f"{'case':48} {'first':>8} {'median':>8} {'peak MB':>8} {'+MB':>6}  output"
print(header)
print('-' * len(header))
for c in run['cases']:
    if c.get('error'):
        print(f"{c['name']:48} FAILED {c['error']}")
        continue
    grew = c['peakMemoryMB'] - c['startMemoryMB']
    size = c['outputSize']
    if c['outputBytes'] and ' ' in size:
        size += f", {c['outputBytes'] / 1e6:.1f} MB"
    print(f"{c['name']:48} {c['firstSeconds'] * 1000:7.0f}ms {c['medianSeconds'] * 1000:7.0f}ms {c['peakMemoryMB']:8.0f} {grew:6.0f}  {size}")
