"""Builds the cut-out test cases from a matting set.

The set is a folder of photos with their true mattes: <name>.png and <name>.alpha.png (gray, 255
on the subject), and optionally <name>.fg.png, the subject's own colours without the backdrop
showing through; where that is missing it is estimated from the photo and the true matte. Each
photo gives, at most 2 MP:

  photo      the photo as taken
  plain      the subject on a plain studio backdrop with shading and a soft shadow
  text       the plain picture with a headline and an outlined caption beside the subject, cut
             out with keep-text; the truth includes the letters
  text-drop  the same picture cut out without keep-text; the truth is the subject alone

Writes <out>/<case>.png, <out>/<case>.alpha.png, <out>/<case>.fg.png (the subject's colours) and
<out>/cases.json.

Usage: python3 make_set.py <set dir> <out dir>
"""

import json
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

MAX_PIXELS = 2_000_000
FONT = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
BACKDROPS = [(246, 246, 244), (238, 229, 212), (221, 223, 226), (196, 216, 234), (236, 214, 216)]
HEADLINES = ["NEW SEASON", "BEST SELLER", "JUST IN", "LIMITED EDITION", "SPRING SALE"]
CAPTIONS = ["Best friend", "50% off", "Made by hand", "Now in store", "Free delivery"]


def fit(image, resample):
    w, h = image.size
    scale = min(1.0, (MAX_PIXELS / (w * h)) ** 0.5)
    return image if scale == 1.0 else image.resize((round(w * scale), round(h * scale)), resample)


def box_mean(a, r):
    """Mean over a (2r+1)-square window, the window cut at the picture's edges."""
    out = a.astype(np.float64)
    for axis in (0, 1):
        n = out.shape[axis]
        c = np.cumsum(out, axis=axis)
        c = np.concatenate([np.zeros_like(np.take(c, [0], axis=axis)), c], axis=axis)
        hi = np.minimum(np.arange(n) + r + 1, n)
        lo = np.maximum(np.arange(n) - r, 0)
        shape = [1] * out.ndim
        shape[axis] = n
        out = (np.take(c, hi, axis=axis) - np.take(c, lo, axis=axis)) / (hi - lo).reshape(shape)
    return out


def foreground(photo, alpha):
    """The subject's own colours: the colour of the subject nearby, weighted by the matte, then
    corrected so that the subject over the backdrop's nearby colour gives the photo back. Done
    coarse, then fine."""
    a = alpha.astype(np.float64)
    out = np.empty(photo.shape, np.float32)
    # A channel at a time: the same result in a third of the memory.
    for c in range(photo.shape[2]):
        f = photo[..., c].astype(np.float64)
        b = f.copy()
        for r in (90, 6):
            f_mean = box_mean(a * f, r) / np.maximum(box_mean(a, r), 1e-6)
            b_mean = box_mean((1 - a) * b, r) / np.maximum(box_mean(1 - a, r), 1e-6)
            rest = photo[..., c] - a * f_mean - (1 - a) * b_mean
            f = np.clip(f_mean + a * rest, 0, 255)
            b = np.clip(b_mean + (1 - a) * rest, 0, 255)
        out[..., c] = f
    return out


def backdrop(w, h, colour, alpha, rng):
    """A plain backdrop, lit from the top and darker toward its corners, with the subject's soft
    shadow under it."""
    y, x = np.mgrid[0:h, 0:w].astype(np.float32)
    light = 1.0 - 0.06 * (y / h) - 0.05 * (((x - w / 2) / w) ** 2 + ((y - h / 2) / h) ** 2)
    out = np.array(colour, np.float32)[None, None, :] * light[..., None]
    rows = np.nonzero(alpha.max(axis=1) > 0.5)[0]
    cols = np.nonzero(alpha.max(axis=0) > 0.5)[0]
    if rows.size and cols.size:
        shadow = Image.new("L", (w, h), 0)
        bottom, left, right = rows[-1], cols[0], cols[-1]
        reach = (right - left) * rng.uniform(0.35, 0.5)
        centre = (left + right) / 2 + rng.uniform(-0.1, 0.1) * (right - left)
        ImageDraw.Draw(shadow).ellipse(
            [centre - reach, bottom - 0.04 * h, centre + reach, bottom + 0.03 * h], fill=int(rng.uniform(60, 110))
        )
        shadow = np.asarray(shadow.filter(ImageFilter.GaussianBlur(0.025 * max(w, h))), np.float32) / 255
        out *= 1.0 - 0.45 * shadow[..., None]
    return out


def text_layer(w, h, alpha, rng, index):
    """Ink (0..1) of a dark headline above the subject and an outlined white caption across its
    lower part, and the colour of each pixel of it."""
    ink = Image.new("L", (w, h), 0)
    colour = Image.new("RGB", (w, h), (0, 0, 0))
    rows = np.nonzero(alpha.max(axis=1) > 0.5)[0]
    top = rows[0] if rows.size else h // 3
    size = max(18, w // 14)
    headline = ImageFont.truetype(FONT, size)
    text = HEADLINES[index % len(HEADLINES)]
    tw = ImageDraw.Draw(ink).textlength(text, font=headline)
    hy = max(4, top - size - rng.integers(0, size // 2 + 1))
    hx = (w - tw) / 2
    ImageDraw.Draw(ink).text((hx, hy), text, font=headline, fill=255)
    ImageDraw.Draw(colour).text((hx, hy), text, font=headline, fill=(24, 24, 28))
    caption = ImageFont.truetype(FONT, int(size * 0.9))
    text = CAPTIONS[index % len(CAPTIONS)]
    stroke = max(2, size // 12)
    tw = ImageDraw.Draw(ink).textlength(text, font=caption)
    cy = min(h - size - 4, int(h * rng.uniform(0.62, 0.78)))
    cx = (w - tw) / 2
    ImageDraw.Draw(ink).text((cx, cy), text, font=caption, fill=255, stroke_width=stroke, stroke_fill=255)
    ImageDraw.Draw(colour).text((cx, cy), text, font=caption, fill=(255, 255, 255), stroke_width=stroke, stroke_fill=(0, 0, 0))
    return np.asarray(ink, np.float32) / 255, np.asarray(colour, np.float32)


def save(out, case, picture, alpha, fg, cases, kind, keep_text):
    Image.fromarray(np.clip(picture + 0.5, 0, 255).astype(np.uint8)).save(out / f"{case}.png")
    Image.fromarray(np.clip(alpha * 255 + 0.5, 0, 255).astype(np.uint8)).save(out / f"{case}.alpha.png")
    Image.fromarray(np.clip(fg + 0.5, 0, 255).astype(np.uint8)).save(out / f"{case}.fg.png")
    cases.append({"case": case, "kind": kind, "keep_text": keep_text})


def main():
    source, out = Path(sys.argv[1]), Path(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    cases = []
    names = sorted(p.name[: -len(".alpha.png")] for p in source.glob("*.alpha.png"))
    for index, name in enumerate(names):
        rng = np.random.default_rng(index)
        photo = fit(Image.open(source / f"{name}.png").convert("RGB"), Image.LANCZOS)
        w, h = photo.size
        alpha = np.asarray(Image.open(source / f"{name}.alpha.png").convert("L").resize((w, h), Image.LANCZOS), np.float32) / 255
        fg_path = source / f"{name}.fg.png"
        photo = np.asarray(photo, np.float32)
        if fg_path.exists():
            fg = np.asarray(Image.open(fg_path).convert("RGB").resize((w, h), Image.LANCZOS), np.float32)
        else:
            fg = foreground(photo, alpha)
        save(out, f"photo-{name}", photo, alpha, fg, cases, "photo", False)
        back = backdrop(w, h, BACKDROPS[index % len(BACKDROPS)], alpha, rng)
        plain = fg * alpha[..., None] + back * (1 - alpha[..., None])
        save(out, f"plain-{name}", plain, alpha, fg, cases, "plain", False)
        ink, colour = text_layer(w, h, alpha, rng, index)
        lettered = colour * ink[..., None] + plain * (1 - ink[..., None])
        truth = np.maximum(alpha, ink)
        letters_fg = colour * ink[..., None] + fg * (1 - ink[..., None])
        save(out, f"text-{name}", lettered, truth, letters_fg, cases, "text", True)
        save(out, f"text-drop-{name}", lettered, alpha, letters_fg, cases, "text-drop", False)
    (out / "cases.json").write_text(json.dumps(cases, indent=1))
    print(f"{len(cases)} cases from {len(names)} photos")


if __name__ == "__main__":
    main()
