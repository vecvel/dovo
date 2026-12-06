"""Saves backdrop photos (nothing in front) for training, at most 1024 px on the longer side, into
/kaggle/working/backdrops: run as a private Kaggle notebook named dovo-edge-backdrops, with
internet, whose output train.py's notebook mounts. FOLDER is the set's shared folder."""
import subprocess, sys, json, os, concurrent.futures as cf
subprocess.run([sys.executable, "-m", "pip", "install", "-q", "-U", "gdown"], check=True)
import gdown
from PIL import Image
FOLDER = "https://drive.google.com/drive/folders/1ZBaMJxZtUNHIuGj8D8v3B9Adn8dbHwSS"
out = "/kaggle/working/backdrops"
os.makedirs(out, exist_ok=True)
got = subprocess.run([sys.executable, "-m", "gdown", "--json", FOLDER], capture_output=True, text=True)
print(got.stderr[-2000:], flush=True)
listing = got.stdout
files = [f for f in json.loads(listing) if f["path"].lower().endswith((".jpg", ".jpeg", ".png")) and f["path"].startswith("train")]
print(len(files), "backdrops listed", flush=True)
def get(f):
    name = os.path.join(out, os.path.splitext(os.path.basename(f["path"]))[0] + ".jpg")
    if os.path.exists(name):
        return 1
    for _ in range(4):
        try:
            tmp = name + ".part"
            if gdown.download(f["url"], tmp, quiet=True):
                im = Image.open(tmp).convert("RGB")
                im.thumbnail((1024, 1024))
                im.save(name, quality=90)
                os.remove(tmp)
                return 1
        except Exception:
            pass
    return 0
done = 0
with cf.ThreadPoolExecutor(16) as pool:
    for n, ok in enumerate(pool.map(get, files), 1):
        done += ok
        if n % 1000 == 0:
            print(n, "tried,", done, "saved", flush=True)
print("saved", done, "of", len(files))
