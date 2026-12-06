#!/usr/bin/env bash
# Trains the edge model on a Kaggle GPU: uploads the prepared pictures (once per set) and this
# folder's code as private datasets of the signed-in account, runs kaggle_run.py there with the
# backdrop photos that kaggle_backdrops.py saved in the account's dovo-edge-backdrops notebook, and
# when it is done fetches the weights into <out dir>.
#
# Usage: tool/matting/kaggle.sh <work dir> <set name> <steps> <out dir> [--upload-pictures]
#   Needs the Kaggle command line (and its Python package) on PATH, signed in through ~/.kaggle.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$1" set="$2" steps="$3" out="$4"
user="$(python3 -W ignore -c 'from kaggle.api.kaggle_api_extended import KaggleApi; a=KaggleApi(); a.authenticate(); print(a.get_config_value("username"))')"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

publish() { # <folder> <slug> <title>
  cat > "$1/dataset-metadata.json" <<JSON
{"title": "$3", "id": "$user/$2", "licenses": [{"name": "other"}]}
JSON
  if kaggle datasets status "$user/$2" >/dev/null 2>&1; then
    kaggle datasets version -p "$1" -m "update" -q
  else
    kaggle datasets create -p "$1" -q
  fi
}

if [[ "${5:-}" == "--upload-pictures" ]]; then
  mkdir "$stage/pictures"
  (cd "$work" && zip -q -r -0 "$stage/pictures/$set.zip" . -x pictures.txt)
  publish "$stage/pictures" "dovo-edge-$set" "dovo edge $set"
fi

mkdir "$stage/code"
cp "$here/model.py" "$here/train.py" "$stage/code/"
publish "$stage/code" "dovo-edge-code" "dovo edge code"

mkdir "$stage/kernel"
sed "s/^STEPS = .*/STEPS = $steps/" "$here/kaggle_run.py" > "$stage/kernel/kaggle_run.py"
cat > "$stage/kernel/kernel-metadata.json" <<JSON
{"id": "$user/dovo-edge-train", "title": "dovo-edge-train", "code_file": "kaggle_run.py",
 "language": "python", "kernel_type": "script", "is_private": true, "enable_gpu": true,
 "machine_shape": "NvidiaTeslaT4",
 "enable_internet": false, "dataset_sources": ["$user/dovo-edge-$set", "$user/dovo-edge-code"],
 "competition_sources": [], "kernel_sources": ["$user/dovo-edge-backdrops"]}
JSON
# A new dataset version is processed before a notebook can mount it; a big one takes minutes.
for slug in "dovo-edge-$set" dovo-edge-code; do
  until kaggle datasets status "$user/$slug" 2>&1 | grep -qi '^ready'; do sleep 30; done
done
kaggle kernels push -p "$stage/kernel" --accelerator NvidiaTeslaT4
while :; do
  sleep 120
  state="$(kaggle kernels status "$user/dovo-edge-train" 2>&1)"
  echo "$(date +%H:%M) $state"
  case "$(tr '[:upper:]' '[:lower:]' <<< "$state")" in *complete* | *error* | *cancel*) break ;; esac
done
mkdir -p "$out"
kaggle kernels output "$user/dovo-edge-train" -p "$out" -q
kaggle kernels logs "$user/dovo-edge-train" | grep -oE '"data":"[^"]*(GPU|check|training pictures)[^"]*"' | tail -8 || true
