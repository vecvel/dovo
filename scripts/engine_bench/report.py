#!/usr/bin/env python3
"""Prints the iPhone benchmark's results: per file the speed against real time, where the time
went and the peak memory, then what falls short.

A file falls short when it decodes slower than 1.5x real time (the room the player needs beside
the display, the audio and the rest of the app) or takes more than 300 MB of memory.

Usage: report.py <results.json> [--all]
"""
import json
import sys

MIN_SPEED = 1.5
MAX_MEMORY_MB = 300

run = json.load(open(sys.argv[1]))
show_all = '--all' in sys.argv
files = run['files']
print(f"{run['device']}  {run['system']}  started {run['started']}  heat at start: {run['thermalAtStart']}")
print()


def speed(f):
    return f['mediaSeconds'] / f['wallSeconds'] if f['wallSeconds'] > 0 else float('inf')


def describe(f):
    video = f"{f.get('video', '-')}{' ' + f['videoSize'] if f.get('videoSize') else ''} ({f['videoDecoder']})"
    audio = f"{f.get('audio', '-')} ({f['audioDecoder']})"
    return video, audio


short = []
header = f"{'file':44} {'speed':>8} {'media':>7} {'read':>6} {'video':>6} {'audio':>6} {'MB':>5}  heat     codecs"
print(header)
print('-' * len(header))
for f in files:
    s = speed(f)
    problems = []
    if f.get('note'):
        problems.append(f['note'])
    if f['mediaSeconds'] >= 1 and s < MIN_SPEED and (f['videoDecoder'] == 'engine' or f['audioDecoder'] == 'engine'):
        problems.append(f'{s:.1f}x real time')
    if f['peakMemoryMB'] > MAX_MEMORY_MB:
        problems.append(f"{f['peakMemoryMB']:.0f} MB")
    if problems:
        short.append((f, problems))
    if show_all or problems:
        video, audio = describe(f)
        speed_text = f'{s:7.1f}x' if s != float('inf') else '      -'
        print(f"{f['path'][-44:]:44} {speed_text} {f['mediaSeconds']:6.1f}s {f['readSeconds']:5.2f}s "
              f"{f['videoSeconds']:5.2f}s {f['audioSeconds']:5.2f}s {f['peakMemoryMB']:5.0f}  {f['thermal']:8} {video} / {audio}")

engine = [f for f in files if (f['videoDecoder'] == 'engine' or f['audioDecoder'] == 'engine') and f['mediaSeconds'] >= 1]
slowest = sorted(engine, key=speed)[:10]
print()
print(f"{len(files)} files, {len(engine)} through the engine's own decoders; "
      f"peak memory {max((f['peakMemoryMB'] for f in files), default=0):.0f} MB; "
      f"heat at the end: {files[-1]['thermal'] if files else '-'}")
print('slowest through the engine:')
for f in slowest:
    video, audio = describe(f)
    print(f"  {speed(f):6.1f}x  {f['path'][-50:]}  {video} / {audio}")
print()
print(f"{len(short)} short of the bar (under {MIN_SPEED}x real time or over {MAX_MEMORY_MB} MB)" if short else "every file clears the bar")
