#!/usr/bin/env python3
"""Writes the joining data of the Arabic shaping model as Rust.

    gen_arabic_data.py <ucd folder> [<core folder>]

The input is the Unicode Character Database 17.0.0 (https://www.unicode.org/Public/17.0.0/ucd/):
ArabicShaping.txt and UnicodeData.txt, pinned by the SHA-256s below. One file comes out, under
font/src/shape/ in the core (the second argument, default: this repository's core):

    arabic_data.rs  the joining class of every character that joins or is transparent to joining:
                    its Joining_Type (ArabicShaping.txt; Join_Causing counts as Dual_Joining, as it
                    joins on both sides), except that the Syriac joining groups Alaph and Dalath Rish
                    get classes of their own, since they pick the final forms fin2 and fin3.
                    Characters the file leaves out are Transparent when their general category is
                    Mn, Me or Cf and Non_Joining otherwise (the file's own rule); Non_Joining
                    characters are left out of the table.
                    And the characters that end the stretch of a word 'stch' fills: letters with
                    case, punctuation, separators, controls and format characters (general
                    categories Lu, Ll, Lt, P*, Z*, Cc, Cf, Cs); every other character, unassigned
                    ones included, belongs to the word.

Ranges are written as start arrays (`start << 8 | class`) beside end arrays, so a lookup is one
bisection.
"""

import hashlib
import pathlib
import sys

SHA256 = {
    "ArabicShaping.txt": "39afa01e680e27d0fd10b67a9b27be13fbaa3d0efecfb5be45991de9a0d267d0",
    "UnicodeData.txt": "2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c",
}

# The classes, as `arabic::Joining` numbers them.
NON_JOINING, LEFT, RIGHT, DUAL, ALAPH, DALATH_RISH, TRANSPARENT = range(7)
TYPES = {"U": NON_JOINING, "L": LEFT, "R": RIGHT, "D": DUAL, "C": DUAL, "T": TRANSPARENT}
NOT_WORD = {"Lu", "Ll", "Lt", "Pc", "Pd", "Ps", "Pe", "Pi", "Pf", "Po", "Zs", "Zl", "Zp", "Cc", "Cf", "Cs"}
WIDTH = 99


def fail(message: str):
    raise SystemExit(f"gen_arabic_data: {message}")


def read(folder: pathlib.Path, name: str) -> list:
    data = (folder / name).read_bytes()
    if hashlib.sha256(data).hexdigest() != SHA256[name]:
        fail(f"{name} is not the pinned 17.0.0 file")
    rows = []
    for line in data.decode("utf-8").splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            rows.append([f.strip() for f in line.split(";")])
    return rows


def merge(points: dict) -> list:
    """Code point -> value into sorted (start, end, value) runs."""
    runs = []
    for cp in sorted(points):
        v = points[cp]
        if runs and runs[-1][1] == cp - 1 and runs[-1][2] == v:
            runs[-1][1] = cp
        else:
            runs.append([cp, cp, v])
    return runs


def wrap(items: list, indent: str = "    ") -> str:
    lines, line = [], indent
    for item in items:
        piece = item + ","
        if len(line) + len(piece) + 1 > WIDTH and line.strip():
            lines.append(line.rstrip())
            line = indent
        line += piece + " "
    if line.strip():
        lines.append(line.rstrip())
    return "\n".join(lines)


def main():
    if len(sys.argv) not in (2, 3):
        fail("usage: gen_arabic_data.py <ucd folder> [<core folder>]")
    ucd = pathlib.Path(sys.argv[1])
    core = pathlib.Path(sys.argv[2]) if len(sys.argv) == 3 else pathlib.Path(__file__).resolve().parents[2] / "core"
    out = core / "font" / "src" / "shape"
    if not out.is_dir():
        fail(f"{out} is not the shaper's folder")

    joining, not_word = {}, {}
    rows = read(ucd, "UnicodeData.txt")
    for i, row in enumerate(rows):
        first, name, category = int(row[0], 16), row[1], row[2]
        if name.endswith(", Last>"):
            continue
        last = int(rows[i + 1][0], 16) if name.endswith(", First>") else first
        if category in NOT_WORD:
            for cp in range(first, last + 1):
                not_word[cp] = 1
        if category not in ("Mn", "Me", "Cf"):
            continue
        if last != first:
            fail(f"a range of {category} characters at {first:04X}")
        joining[first] = TRANSPARENT
    for row in read(ucd, "ArabicShaping.txt"):
        cp, kind, group = int(row[0], 16), row[2], row[3]
        if kind not in TYPES:
            fail(f"joining type {kind} of {cp:04X}")
        value = TYPES[kind]
        if group == "ALAPH":
            value = ALAPH
        elif group == "DALATH RISH":
            value = DALATH_RISH
        joining[cp] = value
    joining = {cp: v for cp, v in joining.items() if v != NON_JOINING}
    runs = merge(joining)

    keys = [f"0x{s << 8 | v:X}" for s, _, v in runs]
    ends = [f"0x{e:X}" for _, e, _ in runs]
    breaks = merge(not_word)
    rs = (
        "//! Joining classes for the Arabic shaping model (UCD 17.0.0 ArabicShaping.txt and\n"
        "//! UnicodeData.txt).\n"
        "//! Generated by tool/font/gen_arabic_data.py; do not edit.\n\n"
        "/// Characters that join or are transparent to joining: `start << 8 | class` (the numbering of\n"
        "/// `arabic::Joining`), sorted; [`JOINING_END`] holds each run's last code point.\n"
        f"pub(super) static JOINING: [u32; {len(runs)}] = [\n{wrap(keys)}\n];\n"
        f"pub(super) static JOINING_END: [u32; {len(runs)}] = [\n{wrap(ends)}\n];\n\n"
        "/// Characters that end a word for 'stch' (cased letters, punctuation, separators, controls,\n"
        "/// format characters): first code points, sorted; [`NOT_WORD_END`] holds each run's last.\n"
        f"pub(super) static NOT_WORD: [u32; {len(breaks)}] = [\n{wrap([f'0x{a:X}' for a, _, _ in breaks])}\n];\n"
        f"pub(super) static NOT_WORD_END: [u32; {len(breaks)}] = [\n{wrap([f'0x{b:X}' for _, b, _ in breaks])}\n];\n"
    )
    (out / "arabic_data.rs").write_text(rs, encoding="utf-8")
    print(f"{len(joining)} joining or transparent characters in {len(runs)} runs, {len(breaks)} word-break runs")


main()
