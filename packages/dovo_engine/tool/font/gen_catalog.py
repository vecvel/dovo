#!/usr/bin/env python3
"""Writes the font catalog of downloadable Google Fonts families (format: font/src/catalog.rs).

    gen_catalog.py <google/fonts checkout> [<output>]

The input is a checkout of Google's official font repository, https://github.com/google/fonts;
only the families listed below are needed, so a sparse one is enough:

    git clone --depth 1 --filter=blob:none --sparse https://github.com/google/fonts.git
    git -C fonts sparse-checkout set ofl/arimo ofl/tinos …   (FAMILIES below)

Each family's METADATA.pb gives its files and its category (serif, sans, monospace, display,
handwriting), which becomes the catalog class; every face's names, style, axes and metrics come
from the font file itself, read by the font engine (the catalog_entry example), so the catalog
describes exactly what the engine will load. The families are the ones a document most often
needs in place of a font it doesn't embed: metric-compatible stand-ins for the common Office and
PDF fonts (Arial, Helvetica, Times, Courier, Calibri, Cambria, Georgia), and broad defaults.
The output defaults to font/data/google_fonts.catalog in the core.
"""

import pathlib
import re
import subprocess
import sys

FAMILIES = [
    "ofl/arimo",  # Arial, Helvetica
    "ofl/tinos",  # Times New Roman, Times
    "ofl/cousine",  # Courier New, Courier
    "ofl/carlito",  # Calibri
    "ofl/caladea",  # Cambria
    "ofl/gelasio",  # Georgia
    "ofl/notosans",
    "ofl/notoserif",
    "ofl/notosansmono",
    "ofl/roboto",
    "ofl/opensans",
    "ofl/lato",
    "ofl/sourcesans3",
    "ofl/sourceserif4",
]

CLASSES = {
    "SANS_SERIF": "sans",
    "SERIF": "serif",
    "MONOSPACE": "mono",
    "DISPLAY": "display",
    "HANDWRITING": "script",
}

CORE = pathlib.Path(__file__).resolve().parents[2] / "core"


def metadata(path):
    """The category and font file names of a METADATA.pb (protocol buffer text format)."""
    text = path.read_text(encoding="utf-8")
    category = re.search(r'^category:\s*"([A-Z_]+)"', text, re.M)
    files = re.findall(r'^\s*filename:\s*"([^"]+)"', text, re.M)
    return (category.group(1) if category else None), files


def main():
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    repo = pathlib.Path(sys.argv[1])
    out = pathlib.Path(sys.argv[2]) if len(sys.argv) == 3 else CORE / "font/data/google_fonts.catalog"
    subprocess.run(
        ["cargo", "build", "--release", "-q", "-p", "dovo_font", "--example", "catalog_entry"],
        cwd=CORE,
        check=True,
    )
    tool = CORE / "target/release/examples/catalog_entry"
    lines = []
    for family in FAMILIES:
        meta = repo / family / "METADATA.pb"
        if not meta.exists():
            sys.exit(f"{meta} is missing: check the family out")
        category, files = metadata(meta)
        if not files:
            sys.exit(f"{meta} lists no fonts")
        args = [CLASSES.get(category, "-")]
        for f in files:
            args += [f"{family}/{f}", str(repo / family / f)]
        run = subprocess.run([str(tool), *args], capture_output=True, text=True, check=True)
        lines += run.stdout.splitlines()
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("dovo-font-catalog 1\n" + "".join(l + "\n" for l in lines), encoding="utf-8")
    print(f"{out}: {len(lines)} faces from {len(FAMILIES)} families")


if __name__ == "__main__":
    main()
