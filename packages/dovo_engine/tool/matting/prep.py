"""Prepares the edge model's training and test pictures.

Reads a list of collections (a JSON file kept with the data, not in the repository):

  [{"name": "people", "photos": "<dir>", "mattes": "<dir>", "fg": "<dir, optional>",
    "role": "train" | "test" | "backdrops", "limit": <optional count>}, ...]

Photos and mattes pair by file name without extension; "fg" holds the subject's own colours
where a collection has them. Backdrop collections are photos with nothing in front, to lay
subjects on.

For each photo it writes, at most LONG pixels on the longer side, <work>/<id>.jpg and
<id>.alpha.png, and for training photos the subject's own colours, <id>.fg.jpg (estimated from the
photo and its matte where the collection has none), so training can lay it on other backdrops.
Each training subject is also laid COMPOSITES times on a new backdrop here (a plain studio
backdrop with shading and a soft shadow, or a backdrop photo). Then the platform's rough matte of
every picture (rough_masks) goes to <work>/rough/<id>.png, and the list to <work>/index.json.
Pictures already written are kept, so a run can be repeated as collections arrive.

Usage: python prep.py <collections.json> <work dir> <rough_masks binary> [processes, default 1]
"""

import json
import subprocess
import sys
import zlib
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "scripts" / "cutout_bench"))
from make_set import foreground  # noqa: E402

LONG = 1024
COMPOSITES = 2
PICTURES = (".jpg", ".jpeg", ".png")


def stems(folder):
    return {p.stem: p for p in Path(folder).iterdir() if p.suffix.lower() in PICTURES}


def fit(image, long=LONG):
    scale = min(1.0, long / max(image.size))
    if scale == 1.0:
        return image
    return image.resize((max(1, round(image.width * scale)), max(1, round(image.height * scale))), Image.LANCZOS)


def studio(w, h, rng):
    """A plain backdrop, lit from one side, its colour light, dark or tinted."""
    kind = rng.random()
    if kind < 0.5:
        colour = rng.uniform(215, 252, 3)
    elif kind < 0.7:
        colour = rng.uniform(20, 70, 3)
    else:
        colour = rng.uniform(90, 240, 3)
    y, x = np.mgrid[0:h, 0:w].astype(np.float32)
    angle = rng.uniform(0, 2 * np.pi)
    ramp = (np.cos(angle) * x / w + np.sin(angle) * y / h) * rng.uniform(0, 0.12)
    vignette = rng.uniform(0, 0.12) * (((x - w / 2) / w) ** 2 + ((y - h / 2) / h) ** 2)
    out = colour[None, None, :] * (1 - ramp - vignette)[..., None]
    return np.clip(out + rng.normal(0, rng.uniform(0, 2.5), out.shape), 0, 255).astype(np.float32)


def shadow(back, alpha, rng):
    """A soft contact shadow under the subject."""
    h, w = alpha.shape
    rows = np.nonzero(alpha.max(axis=1) > 0.5)[0]
    cols = np.nonzero(alpha.max(axis=0) > 0.5)[0]
    if not rows.size or rows[-1] < h * 0.6:
        return back
    mask = Image.new("L", (w, h), 0)
    reach = (cols[-1] - cols[0]) * rng.uniform(0.3, 0.55)
    centre = (cols[0] + cols[-1]) / 2
    bottom = rows[-1]
    ImageDraw.Draw(mask).ellipse([centre - reach, bottom - 0.05 * h, centre + reach, bottom + 0.03 * h], fill=255)
    mask = np.asarray(mask.filter(ImageFilter.GaussianBlur(rng.uniform(0.01, 0.04) * max(w, h))), np.float32) / 255
    return back * (1 - rng.uniform(0.15, 0.5) * mask[..., None])


def place(fg, alpha, w, h, rng):
    """The subject scaled to fill most of a w x h frame, at a random place inside it."""
    scale = rng.uniform(0.6, 0.95) * min(w / fg.width, h / fg.height)
    size = (max(1, round(fg.width * scale)), max(1, round(fg.height * scale)))
    fg, alpha = fg.resize(size, Image.LANCZOS), alpha.resize(size, Image.LANCZOS)
    x = int(rng.uniform(0, w - size[0] + 1))
    y = int(rng.uniform(0, h - size[1] + 1)) if rng.random() < 0.5 else h - size[1]
    big_fg = Image.new("RGB", (w, h))
    big_alpha = Image.new("L", (w, h))
    big_fg.paste(fg, (x, y))
    big_alpha.paste(alpha, (x, y))
    return np.asarray(big_fg, np.float32), np.asarray(big_alpha, np.float32) / 255


def one(job):
    sid, photo, matte, fg, train, work, backdrops, seed = job
    ids = [sid] + ([f"{sid}-on{k}" for k in range(COMPOSITES)] if train else [])
    if all((work / f"{i}.alpha.png").exists() for i in ids):
        return ids
    rng = np.random.default_rng(seed)
    out = []
    picture = Image.open(photo)
    # JPEGs decode straight at a smaller scale, which keeps big photos from filling memory.
    picture.draft("RGB", (LONG, LONG))
    picture = fit(picture.convert("RGB"))
    alpha = Image.open(matte).convert("L").resize(picture.size, Image.LANCZOS)
    picture.save(work / f"{sid}.jpg", quality=94)
    alpha.save(work / f"{sid}.alpha.png")
    out.append(sid)
    if not train:
        return out
    if fg is None:
        colours = Image.fromarray(np.clip(foreground(np.asarray(picture, np.float32), np.asarray(alpha, np.float32) / 255) + 0.5, 0, 255).astype(np.uint8))
    else:
        colours = fit(Image.open(fg).convert("RGB")).resize(picture.size, Image.LANCZOS)
    colours.save(work / f"{sid}.fg.jpg", quality=94)
    rows = np.nonzero(np.asarray(alpha).max(axis=1) > 127)[0]
    cols = np.nonzero(np.asarray(alpha).max(axis=0) > 127)[0]
    if not rows.size:
        return out
    box = (cols[0], rows[0], cols[-1] + 1, rows[-1] + 1)
    colours, alpha = colours.crop(box), alpha.crop(box)
    for k in range(COMPOSITES):
        long = int(rng.uniform(640, LONG))
        aspect = rng.uniform(0.6, 1.6)
        w, h = (long, int(long / aspect)) if aspect > 1 else (int(long * aspect), long)
        f, a = place(colours, alpha, w, h, rng)
        if backdrops and rng.random() < 0.5:
            back = fit(Image.open(backdrops[int(rng.integers(len(backdrops)))]).convert("RGB"), int(max(w, h) * 1.2))
            back = back.resize((max(w, back.width), max(h, back.height)))
            x, y = int(rng.integers(back.width - w + 1)), int(rng.integers(back.height - h + 1))
            back = np.asarray(back.crop((x, y, x + w, y + h)), np.float32)
        else:
            back = shadow(studio(w, h, rng), a, rng)
        laid = f * a[..., None] + back * (1 - a[..., None])
        cid = f"{sid}-on{k}"
        Image.fromarray(np.clip(laid + 0.5, 0, 255).astype(np.uint8)).save(work / f"{cid}.jpg", quality=94)
        Image.fromarray(np.clip(a * 255 + 0.5, 0, 255).astype(np.uint8)).save(work / f"{cid}.alpha.png")
        out.append(cid)
    return out


def main():
    collections = json.loads(Path(sys.argv[1]).read_text())
    work, rough_masks = Path(sys.argv[2]), sys.argv[3]
    processes = int(sys.argv[4]) if len(sys.argv) > 4 else 1
    work.mkdir(parents=True, exist_ok=True)
    backdrops = [str(p) for c in collections if c["role"] == "backdrops" for p in stems(c["photos"]).values()]
    jobs, roles = [], {}
    for c in collections:
        if c["role"] == "backdrops":
            continue
        photos, mattes = stems(c["photos"]), stems(c["mattes"])
        fgs = stems(c["fg"]) if c.get("fg") else {}
        names = sorted(set(photos) & set(mattes))[: c.get("limit")]
        for i, name in enumerate(names):
            sid = f"{c['name']}-{name}"
            train = c["role"] == "train"
            jobs.append((sid, photos[name], mattes[name], fgs.get(name) if train else None, train, work, backdrops, zlib.crc32(sid.encode())))
            roles[sid] = (c["role"], c["name"])
    index = []
    with ProcessPoolExecutor(processes) as pool:
        for n, ids in enumerate(pool.map(one, jobs, chunksize=8)):
            role, name = roles[ids[0]]
            index += [{"id": i, "role": role, "collection": name, "laid": i != ids[0]} for i in ids]
            if n % 500 == 0:
                print(f"{n}/{len(jobs)}", flush=True)
    (work / "pictures.txt").write_text("".join(f"{work / (e['id'] + '.jpg')}\n" for e in index))
    subprocess.run([rough_masks, str(work / "rough"), str(work / "pictures.txt")], check=True)
    (work / "index.json").write_text(json.dumps(index))
    print(len(index), "pictures")


if __name__ == "__main__":
    main()
