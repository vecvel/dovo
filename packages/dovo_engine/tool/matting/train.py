"""Trains the edge model on the pictures prep.py made.

Each step takes CROP-square pieces of training pictures, most of them centred on the subject's
edge, flipped and with their colours varied, with the platform's rough matte (or, now and then,
one made from the true matte by thresholding, growing or shrinking and blurring it, so the model
doesn't lean on one platform's habits). The loss is the difference from the true matte, counted
more near the subject's edge, at several scales and in its gradient.

Given a folder of backdrop photos, a share (LAY) of the pieces is a training subject laid on one
of them at a random size and place instead, with a rough matte made from the true one.

Every CHECK steps it saves <out>/last.pt and scores the test pictures (mean absolute difference x
1000, the rough matte's beside it); the best goes to <out>/best.pt.

Usage: python train.py <work dir> <out dir> [steps] [backdrops dir]
"""

import json
import math
import os
import random
import sys
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F
from PIL import Image
from torch.utils.data import DataLoader, Dataset

from model import EdgeModel

CROP = 448
BATCH = 8
CHECK = 2000
EDGE_WEIGHT = 4.0
OWN_ROUGH = 0.2
LAY = 0.3


def load(work, sid):
    rgb = np.asarray(Image.open(work / f"{sid}.jpg").convert("RGB"))
    alpha = np.asarray(Image.open(work / f"{sid}.alpha.png").convert("L"))
    rough = np.asarray(Image.open(work / "rough" / f"{sid}.png").convert("L"))
    return rgb, alpha, rough


def made_rough(alpha):
    """A rough matte made from the true one: cut at a level, grown or shrunk, blurred."""
    t = torch.from_numpy(alpha).float()[None, None] / 255
    m = (t > random.uniform(0.2, 0.8)).float()
    k = random.choice([1, 3, 5, 9, 15])
    if k > 1:
        m = F.max_pool2d(m, k, 1, k // 2) if random.random() < 0.5 else -F.max_pool2d(-m, k, 1, k // 2)
    small = F.interpolate(m, scale_factor=random.choice([0.125, 0.25, 0.5]), mode="area")
    m = F.interpolate(small, size=m.shape[2:], mode="bilinear", align_corners=False)
    return (m[0, 0] * 255).byte().numpy()


def laid(work, sid, backdrop):
    """The subject of picture `sid` on the backdrop photo, scaled to fill most of it, somewhere in
    it (often standing on its bottom edge)."""
    colours = Image.open(work / f"{sid}.fg.jpg").convert("RGB")
    alpha = Image.open(work / f"{sid}.alpha.png").convert("L")
    box = alpha.point(lambda v: 255 if v > 127 else 0).getbbox()
    back = Image.open(backdrop).convert("RGB")
    if box is None:
        return None
    colours, alpha = colours.crop(box), alpha.crop(box)
    w, h = back.size
    scale = random.uniform(0.5, 0.95) * min(w / colours.width, h / colours.height)
    size = (max(1, round(colours.width * scale)), max(1, round(colours.height * scale)))
    colours, alpha = colours.resize(size, Image.BILINEAR), alpha.resize(size, Image.BILINEAR)
    x = random.randint(0, w - size[0])
    y = random.randint(0, h - size[1]) if random.random() < 0.5 else h - size[1]
    back.paste(colours, (x, y), alpha)
    whole = Image.new("L", (w, h))
    whole.paste(alpha, (x, y))
    alpha = np.asarray(whole)
    return np.asarray(back), alpha, made_rough(alpha)


class Pictures(Dataset):
    def __init__(self, work, ids, subjects, backdrops, length):
        self.work, self.ids, self.subjects, self.backdrops, self.length = work, ids, subjects, backdrops, length

    def __len__(self):
        return self.length

    def __getitem__(self, i):
        made = None
        if self.backdrops and self.subjects and random.random() < LAY:
            made = laid(self.work, random.choice(self.subjects), random.choice(self.backdrops))
        if made is not None:
            rgb, alpha, rough = made
        else:
            rgb, alpha, rough = load(self.work, random.choice(self.ids))
            if random.random() < OWN_ROUGH:
                rough = made_rough(alpha)
        h, w = alpha.shape
        # The piece of the picture that becomes the crop: CROP / scale pixels square, scale such
        # that the crop shows between half and all of the picture's shorter side's detail.
        scale = random.uniform(max(CROP / min(h, w), 0.5), max(CROP / min(h, w), 1.0))
        side = min(round(CROP / scale), h, w)
        edge = np.argwhere((alpha[::4, ::4] > 12) & (alpha[::4, ::4] < 243)) * 4
        if len(edge) and random.random() < 0.8:
            cy, cx = edge[random.randrange(len(edge))]
        else:
            cy, cx = random.randrange(h), random.randrange(w)
        y = min(max(0, cy - side // 2), h - side)
        x = min(max(0, cx - side // 2), w - side)
        flip = random.random() < 0.5

        def cut(a, resample):
            piece = Image.fromarray(np.ascontiguousarray(a[y : y + side, x : x + side]))
            piece = piece.resize((CROP, CROP), resample)
            return np.asarray(piece.transpose(Image.FLIP_LEFT_RIGHT) if flip else piece)

        rgb, alpha, rough = cut(rgb, Image.BILINEAR), cut(alpha, Image.BILINEAR), cut(rough, Image.BILINEAR)
        rgb = torch.from_numpy(rgb.copy()).permute(2, 0, 1).float() / 255
        rgb = rgb * random.uniform(0.75, 1.25) + random.uniform(-0.08, 0.08)
        grey = rgb.mean(0, keepdim=True)
        rgb = (grey + (rgb - grey) * random.uniform(0.6, 1.4)).clamp(0, 1)
        as_t = lambda a: torch.from_numpy(a.copy()).float()[None] / 255
        return rgb, as_t(rough), as_t(alpha)


def blur_down(x):
    k = torch.tensor([1.0, 4.0, 6.0, 4.0, 1.0], device=x.device) / 16
    k = (k[:, None] * k[None, :])[None, None]
    return F.conv2d(F.pad(x, (2, 2, 2, 2), mode="reflect"), k)[:, :, ::2, ::2]


def loss_of(pred, truth):
    unsure = ((truth > 0.02) & (truth < 0.98)).float()
    edge = F.max_pool2d(unsure, 15, 1, 7)
    weight = 1 + EDGE_WEIGHT * edge
    total = (weight * (pred - truth).abs()).sum() / weight.sum()
    p, t = pred, truth
    for _ in range(4):
        dp, dt = blur_down(p), blur_down(t)
        up = lambda d, like: F.interpolate(d, size=like.shape[2:], mode="bilinear", align_corners=False)
        total = total + ((p - up(dp, p)) - (t - up(dt, t))).abs().mean()
        p, t = dp, dt
    sobel = torch.tensor([[-1.0, 0, 1], [-2, 0, 2], [-1, 0, 1]], device=pred.device)[None, None] / 4
    for k in (sobel, sobel.transpose(2, 3)):
        total = total + 0.5 * (F.conv2d(pred, k, padding=1) - F.conv2d(truth, k, padding=1)).abs().mean()
    return total


def padded(x):
    h, w = x.shape[2:]
    return F.pad(x, (0, -w % 32, 0, -h % 32), mode="replicate"), h, w


@torch.no_grad()
def score(model, work, ids, device):
    model.eval()
    ours = rough_sad = 0.0
    for sid in ids:
        rgb, alpha, rough = load(work, sid)
        x = torch.from_numpy(rgb.copy()).permute(2, 0, 1).float()[None].to(device) / 255
        r = torch.from_numpy(rough.copy()).float()[None, None].to(device) / 255
        (xp, h, w), (rp, _, _) = padded(x), padded(r)
        pred = model(xp, rp)[0, 0, :h, :w].cpu().numpy()
        t = alpha / 255.0
        ours += np.abs(pred - t).mean() * 1000
        rough_sad += np.abs(rough / 255.0 - t).mean() * 1000
    model.train()
    return ours / len(ids), rough_sad / len(ids)


def main():
    work, out = Path(sys.argv[1]), Path(sys.argv[2])
    steps = int(sys.argv[3]) if len(sys.argv) > 3 else 40000
    backdrops = sorted(str(p) for p in Path(sys.argv[4]).rglob("*.jpg")) if len(sys.argv) > 4 else []
    out.mkdir(parents=True, exist_ok=True)
    index = json.loads((work / "index.json").read_text())
    train = [e["id"] for e in index if e["role"] == "train"]
    subjects = [e["id"] for e in index if e["role"] == "train" and not e["laid"] and (work / f"{e['id']}.fg.jpg").exists()]
    test = [e["id"] for e in index if e["role"] == "test"]
    test = test[:: max(1, len(test) // 120)]
    if torch.cuda.is_available():
        device = torch.device("cuda")
    else:
        device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    model = EdgeModel().to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=2e-3, weight_decay=1e-4)
    start, best = 0, math.inf
    if (out / "last.pt").exists():
        saved = torch.load(out / "last.pt", map_location=device)
        model.load_state_dict(saved["model"])
        opt.load_state_dict(saved["opt"])
        start, best = saved["step"], saved["best"]
    pictures = Pictures(work, train, subjects, backdrops, (steps - start) * BATCH)
    data = DataLoader(pictures, BATCH, num_workers=min(8, os.cpu_count() or 4), persistent_workers=True, pin_memory=device.type == "cuda")
    half = device.type == "cuda"
    scaler = torch.amp.GradScaler("cuda", enabled=half)
    print(f"{len(train)} training pictures ({len(subjects)} subjects to lay on {len(backdrops)} backdrops), {len(test)} test, from step {start}", flush=True)
    t0, running = time.time(), 0.0
    for step, (rgb, rough, alpha) in enumerate(data, start + 1):
        lr = 2e-3 * min(1.0, step / 500) * 0.5 * (1 + math.cos(math.pi * step / steps))
        for g in opt.param_groups:
            g["lr"] = lr
        rgb, rough, alpha = rgb.to(device, non_blocking=True), rough.to(device, non_blocking=True), alpha.to(device, non_blocking=True)
        with torch.autocast(device.type, dtype=torch.float16, enabled=half):
            pred = model(rgb, rough)
        loss = loss_of(pred.float(), alpha)
        opt.zero_grad(set_to_none=True)
        scaler.scale(loss).backward()
        scaler.step(opt)
        scaler.update()
        running += loss.item()
        if step % 100 == 0:
            print(f"step {step} loss {running / 100:.4f} lr {lr:.2e} {(time.time() - t0) / 100:.2f}s/step", flush=True)
            running, t0 = 0.0, time.time()
        if step % CHECK == 0 or step == steps:
            ours, rough_sad = score(model, work, test, device)
            print(f"check {step}: test error {ours:.2f} (rough matte {rough_sad:.2f})", flush=True)
            if ours < best:
                best = ours
                torch.save(model.state_dict(), out / "best.pt")
            torch.save({"model": model.state_dict(), "opt": opt.state_dict(), "step": step, "best": best}, out / "last.pt")
        if step >= steps:
            break
    # The loader's workers wait for more work; leave without them.
    os._exit(0)


if __name__ == "__main__":
    main()
