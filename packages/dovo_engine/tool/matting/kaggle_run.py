"""Runs train.py on a Kaggle GPU notebook. The prepared pictures and this folder's code arrive as
two private datasets, and backdrop photos (a "backdrops" folder) as another notebook's output,
found wherever Kaggle mounts them; the weights go to /kaggle/working/out. Steps come from STEPS
below, set by kaggle.sh before upload."""

import subprocess
import sys
from pathlib import Path

STEPS = 40000

code = next(Path("/kaggle/input").rglob("train.py")).parent
work = next(Path("/kaggle/input").rglob("index.json")).parent
import torch

print("code", code, "pictures", work, "GPU", torch.cuda.get_device_name(0) if torch.cuda.is_available() else "none", flush=True)
backdrops = [str(d) for d in Path("/kaggle/input").rglob("backdrops") if d.is_dir()][:1]
subprocess.run([sys.executable, "-W", "ignore", str(code / "train.py"), str(work), "/kaggle/working/out", str(STEPS), *backdrops], cwd=code, check=True)
