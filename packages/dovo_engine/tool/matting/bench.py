"""Runs the edge model on the cut-out bench's cases (scripts/cutout_bench, after run.sh), so
score.py can put it beside the platform's matte and the cut-out:

  <mattes>/<case>.model.pam         the model's matte from the platform's
  <mattes>/<case>.model-cutout.pam  the engine's cut-out made from the model's matte instead of
                                    the platform's (text and backdrop handling on top)

The model runs at most LONG pixels on the longer side and its matte is scaled to the case's size.

Usage: python bench.py <weights.pt> <cases dir> <mattes dir> <imagetool binary>
"""

import json
import subprocess
import sys
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F
from PIL import Image

from model import EdgeModel

LONG = 1024


def read_pam(path):
    data = Path(path).read_bytes()
    end = data.index(b"ENDHDR\n") + 7
    head = dict(line.split(" ", 1) for line in data[:end].decode().splitlines()[1:-1])
    w, h, depth = int(head["WIDTH"]), int(head["HEIGHT"]), int(head["DEPTH"])
    return np.frombuffer(data[end:], np.uint8).reshape(h, w, depth)


def write_pam(path, gray):
    h, w = gray.shape
    head = f"P7\nWIDTH {w}\nHEIGHT {h}\nDEPTH 1\nMAXVAL 255\nTUPLTYPE GRAYSCALE\nENDHDR\n".encode()
    Path(path).write_bytes(head + gray.astype(np.uint8).tobytes())


@torch.no_grad()
def refine(model, rgb, rough, device):
    h, w = rough.shape
    scale = min(1.0, LONG / max(h, w))
    sh, sw = round(h * scale), round(w * scale)
    x = torch.from_numpy(rgb.copy()).permute(2, 0, 1).float()[None].to(device) / 255
    r = torch.from_numpy(rough.copy()).float()[None, None].to(device) / 255
    x = F.interpolate(x, size=(sh, sw), mode="area")
    r = F.interpolate(r, size=(sh, sw), mode="area")
    pad = (0, -sw % 32, 0, -sh % 32)
    out = model(F.pad(x, pad, mode="replicate"), F.pad(r, pad, mode="replicate"))[:, :, :sh, :sw]
    out = F.interpolate(out, size=(h, w), mode="bilinear", align_corners=False)
    return (out[0, 0].clamp(0, 1) * 255 + 0.5).byte().cpu().numpy()


def main():
    weights, cases, mattes, tool = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4]
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    model = EdgeModel().to(device).eval()
    model.load_state_dict(torch.load(weights, map_location=device))
    for c in json.loads((cases / "cases.json").read_text()):
        name = c["case"]
        rgb = np.asarray(Image.open(cases / f"{name}.png").convert("RGB"))
        rough = read_pam(mattes / f"{name}.subject.pam")[..., 0]
        write_pam(mattes / f"{name}.model.pam", refine(model, rgb, rough, device))
        keep = ["keep-text"] if c["keep_text"] else []
        subprocess.run(
            [tool, "cutout", mattes / f"{name}.pam", mattes / f"{name}.model.pam", mattes / f"{name}.text.pam",
             mattes / f"{name}.model-cutout.pam", *keep],
            check=True, capture_output=True,
        )


if __name__ == "__main__":
    main()
