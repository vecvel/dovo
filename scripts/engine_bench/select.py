#!/usr/bin/env python3
"""Picks the iPhone benchmark's test set: about two files per container, video codec and audio
codec from the test media, the biggest pictures and the longest files first.

Reads the reader baseline (one dump per file: container, duration and tracks), writes the chosen
paths (relative to the test media), one per line.

Usage: select.py <test media> <baseline> <out.txt> [per group, default 2]
"""
import gzip
import json
import os
import re
import sys

media, baseline, out = sys.argv[1], sys.argv[2], sys.argv[3]
per_group = int(sys.argv[4]) if len(sys.argv) > 4 else 2

index = json.load(open(os.path.join(baseline, 'index.json')))
track_line = re.compile(r'^track number=\S+ kind=(\d) codec="([^"]*)".*? size=(\d+)x(\d+)')
files = []
for path, entry in index.items():
    head = entry.get('head', '')
    if not head.startswith('container='):
        continue
    container = head.split()[0].split('=', 1)[1]
    duration = int((re.search(r'duration=(\d+)', head) or [0, '0'])[1])
    full = os.path.join(media, path)
    dump = os.path.join(baseline, path + '.dump.gz')
    if not os.path.isfile(full) or not os.path.isfile(dump):
        continue
    video = audio = None
    pixels = 0
    with gzip.open(dump, 'rt', errors='replace') as lines:
        for n, line in enumerate(lines):
            if n > 64 or line.startswith('P '):
                break
            m = track_line.match(line)
            if not m:
                continue
            kind, codec, w, h = int(m[1]), m[2], int(m[3]), int(m[4])
            if kind == 1 and video is None:
                video, pixels = codec, w * h
            elif kind == 2 and audio is None:
                audio = codec
    files.append({'path': path, 'container': container, 'video': video, 'audio': audio,
                  'pixels': pixels, 'duration': duration, 'bytes': os.path.getsize(full)})

chosen = []
seen = set()


def pick(key, rank):
    groups = {}
    for f in files:
        value = f[key]
        if value:
            groups.setdefault(value, []).append(f)
    for value in sorted(groups):
        for f in sorted(groups[value], key=rank)[:per_group]:
            if f['path'] not in seen:
                seen.add(f['path'])
                chosen.append(f)


# Files over 300 MB stay on the Mac: a few minutes of each format show its speed.
files = [f for f in files if f['bytes'] <= 300 * 1024 * 1024]
pick('video', lambda f: (-f['pixels'], -f['duration']))
pick('audio', lambda f: -f['duration'])
pick('container', lambda f: (-f['pixels'], -f['duration']))
# Media added after the baseline (newer decoders: ATRAC3, CineForm, generated clips): two per
# folder and extension, the largest first.
playable = {'.at3', '.oma', '.aa3', '.rm', '.mov', '.avi', '.webm', '.mkv', '.mp4', '.wav', '.flac',
            '.wv', '.ape', '.tta', '.mpc', '.amr', '.awb', '.dsf', '.dff', '.bik', '.smk'}
extra = {}
for top in sorted(os.listdir(media)):
    if top in ('tools', 'refs', 'seeds') or not os.path.isdir(os.path.join(media, top)):
        continue
    for dirpath, _, names in os.walk(os.path.join(media, top)):
        for name in names:
            rel = os.path.relpath(os.path.join(dirpath, name), media)
            ext = os.path.splitext(name)[1].lower()
            if rel in index or ext not in playable or '/src/' in rel:
                continue
            size = os.path.getsize(os.path.join(dirpath, name))
            if size <= 300 * 1024 * 1024:
                extra.setdefault((os.path.dirname(rel), ext), []).append((size, rel))
for key in sorted(extra):
    for size, rel in sorted(extra[key], reverse=True)[:per_group]:
        if rel not in seen:
            seen.add(rel)
            chosen.append({'path': rel, 'video': None, 'audio': None, 'container': key[1], 'bytes': size})

with open(out, 'w') as handle:
    for f in chosen:
        handle.write(f['path'] + '\n')
total = sum(f['bytes'] for f in chosen)
print(f'{len(chosen)} files, {total / 1048576:.0f} MB, '
      f'{len({f["video"] for f in chosen if f["video"]})} video codecs, '
      f'{len({f["audio"] for f in chosen if f["audio"]})} audio codecs, '
      f'{len({f["container"] for f in chosen})} containers')
