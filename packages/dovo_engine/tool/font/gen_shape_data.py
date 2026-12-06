#!/usr/bin/env python3
"""Writes the Unicode character data the shaper needs as Rust.

    gen_shape_data.py <ucd folder> [<core folder>]

The input is the Unicode Character Database 17.0.0 (https://www.unicode.org/Public/17.0.0/ucd/):
Scripts.txt, PropertyValueAliases.txt, UnicodeData.txt, BidiMirroring.txt,
DerivedCoreProperties.txt and CompositionExclusions.txt, pinned by the SHA-256s below. Two files come out, under
font/src/shape/ in the core (the second argument, default: this repository's core):

    script_data.rs  the script of every character that has one (Common, Inherited and unassigned
                    characters are left out: they never decide a run's script), each script's
                    OpenType tags (newest shaping model first) and its direction. A script runs
                    right to left when most of its letters have bidi class R or AL.
    char_data.rs    nonspacing marks (general category Mn and Me), default ignorable code points,
                    bidi mirroring (every Bidi_Mirrored character with its mirror, or none), and
                    canonical normalization: combining classes, one-step canonical decompositions,
                    and the primary composites (pairs that compose, Full_Composition_Exclusion
                    left out). Hangul syllables are composed and decomposed arithmetically.

Ranges are written as start arrays (scripts: `start << 8 | script`) beside end arrays, so a lookup
is one bisection.
"""

import hashlib
import pathlib
import sys

SHA256 = {
    "Scripts.txt": "9f5e50d3abaee7d6ce09480f325c706f485ae3240912527e651954d2d6b035bf",
    "PropertyValueAliases.txt": "64e9a5f76f7a1e8b5a47d6a1f9a26522a251208f5276bdfa1559dac7cf2e827a",
    "UnicodeData.txt": "2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c",
    "BidiMirroring.txt": "a2f16fb873ab4fcdf3221cb1a8a85a134ddd6ed03603181823ff5206af3741ce",
    "DerivedCoreProperties.txt": "24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08",
    "CompositionExclusions.txt": "2f239196ef3b5b61db5cc476e9bd80f534d15aa1b74e1be1dea5d042a344c85f",
}

# OpenType script tags that are not the ISO 15924 code in lower case (OpenType "Script tags"
# registry). Scripts with a second shaping model list the newer tag first.
TAGS = {
    "Beng": ["bng2", "beng"],
    "Deva": ["dev2", "deva"],
    "Gujr": ["gjr2", "gujr"],
    "Guru": ["gur2", "guru"],
    "Knda": ["knd2", "knda"],
    "Mlym": ["mlm2", "mlym"],
    "Orya": ["ory2", "orya"],
    "Taml": ["tml2", "taml"],
    "Telu": ["tel2", "telu"],
    "Mymr": ["mym2", "mymr"],
    "Hira": ["kana"],
    "Kana": ["kana"],
    "Laoo": ["lao "],
    "Yiii": ["yi  "],
    "Nkoo": ["nko "],
    "Vaii": ["vai "],
}
NOT_STRONG = {"Common", "Inherited", "Unknown"}
WIDTH = 99


def fail(message: str):
    raise SystemExit(f"gen_shape_data: {message}")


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


def code_range(field: str) -> range:
    if ".." in field:
        a, b = field.split("..")
        return range(int(a, 16), int(b, 16) + 1)
    return range(int(field, 16), int(field, 16) + 1)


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


def range_table(name: str, doc: str, runs: list, valued: bool) -> str:
    keys = [f"0x{s << 8 | v:X}" if valued else f"0x{s:X}" for s, _, v in runs]
    ends = [f"0x{e:X}" for _, e, _ in runs]
    start = "`start << 8 | value`" if valued else "first code points"
    return (
        f"/// {doc}: {start}, sorted; [`{name}_END`] holds each run's last code point.\n"
        f"pub(super) static {name}: [u32; {len(runs)}] = [\n{wrap(keys)}\n];\n"
        f"pub(super) static {name}_END: [u32; {len(runs)}] = [\n{wrap(ends)}\n];\n"
    )


def main():
    if len(sys.argv) not in (2, 3):
        fail("usage: gen_shape_data.py <ucd folder> [<core folder>]")
    ucd = pathlib.Path(sys.argv[1])
    core = pathlib.Path(sys.argv[2]) if len(sys.argv) == 3 else pathlib.Path(__file__).resolve().parents[2] / "core"
    out = core / "font" / "src" / "shape"
    if not out.is_dir():
        fail(f"{out} is not the shaper's folder")

    long_to_iso = {}
    for row in read(ucd, "PropertyValueAliases.txt"):
        if row[0] == "sc":
            long_to_iso[row[2]] = row[1]

    unicode_data = read(ucd, "UnicodeData.txt")
    category, bidi, ccc, decomposition = {}, {}, {}, {}
    for row in unicode_data:
        cp = int(row[0], 16)
        category[cp] = row[2]
        bidi[cp] = row[4]
        if row[3] != "0":
            ccc[cp] = int(row[3])
        if row[5] and not row[5].startswith("<"):
            parts = [int(x, 16) for x in row[5].split()]
            if len(parts) > 2:
                fail(f"canonical decomposition of {cp:04X} longer than two")
            decomposition[cp] = parts + [0] * (2 - len(parts))

    script_points = {}
    for row in read(ucd, "Scripts.txt"):
        if row[1] in NOT_STRONG:
            continue
        if row[1] not in long_to_iso:
            fail(f"script {row[1]} has no ISO 15924 code")
        for cp in code_range(row[0]):
            script_points[cp] = long_to_iso[row[1]]
    scripts = sorted(set(script_points.values()))
    if len(scripts) > 255:
        fail("too many scripts for a byte")
    index = {s: i for i, s in enumerate(scripts)}

    entries = []
    for s in scripts:
        tags = TAGS.get(s, [s.lower()])
        letters = [cp for cp, v in script_points.items() if v == s and category.get(cp, "").startswith("L")]
        rtl = sum(1 for cp in letters if bidi.get(cp) in ("R", "AL")) * 2 > len(letters)
        tag_list = ", ".join(f'Tag(*b"{t}")' for t in tags)
        entries.append(f'    Script {{ iso: *b"{s}", tags: &[{tag_list}], rtl: {"true" if rtl else "false"} }},')

    runs = merge({cp: index[s] for cp, s in script_points.items()})
    script_rs = (
        "//! Unicode scripts (UCD 17.0.0 Scripts.txt and PropertyValueAliases.txt) with their OpenType\n"
        "//! tags and directions.\n"
        "//! Generated by tool/font/gen_shape_data.py; do not edit.\n\n"
        "use super::script::Script;\n"
        "use crate::parse::Tag;\n\n"
        f"pub(super) static SCRIPTS: [Script; {len(scripts)}] = [\n" + "\n".join(entries) + "\n];\n\n"
        + range_table("SCRIPT_RANGES", "Characters with a script; the value indexes [`SCRIPTS`]", runs, True)
    )
    (out / "script_data.rs").write_text(script_rs, encoding="utf-8")

    marks = merge({cp: 1 for cp, c in category.items() if c in ("Mn", "Me")})
    ignorable = {}
    for row in read(ucd, "DerivedCoreProperties.txt"):
        if row[1] == "Default_Ignorable_Code_Point":
            for cp in code_range(row[0]):
                ignorable[cp] = 1
    ignorable = merge(ignorable)
    mirror_of = {int(r[0], 16): int(r[1], 16) for r in read(ucd, "BidiMirroring.txt")}
    mirrored = sorted(int(r[0], 16) for r in unicode_data if r[9] == "Y")
    if any(cp not in set(mirrored) for cp in mirror_of):
        fail("a mirroring pair for a character that is not Bidi_Mirrored")
    pairs = [f"(0x{cp:04X}, 0x{mirror_of.get(cp, 0):04X})" for cp in mirrored]

    excluded = {int(r[0], 16) for r in read(ucd, "CompositionExclusions.txt")}
    composites = sorted(
        (a, b, cp)
        for cp, (a, b) in decomposition.items()
        if b != 0 and cp not in excluded and a not in ccc and cp not in ccc
    )
    if any(max(v) > 0xFFFFF for v in [[a, b, c] for a, b, c in composites]):
        fail("a composite past U+FFFFF")
    decompositions = [f"(0x{cp:04X}, 0x{a:04X}, 0x{b:04X})" for cp, (a, b) in sorted(decomposition.items())]
    compositions = [f"(0x{a:04X}, 0x{b:04X}, 0x{cp:04X})" for a, b, cp in composites]

    char_rs = (
        "//! Character properties the shaper needs (UCD 17.0.0 UnicodeData.txt, BidiMirroring.txt and\n"
        "//! DerivedCoreProperties.txt).\n"
        "//! Generated by tool/font/gen_shape_data.py; do not edit.\n\n"
        + range_table("MARKS", "Nonspacing and enclosing marks (Mn, Me)", marks, False)
        + "\n"
        + range_table("IGNORABLES", "Default ignorable code points", ignorable, False)
        + "\n/// Every Bidi_Mirrored character and its mirror (0 when it has none), sorted.\n"
        f"pub(super) static MIRRORS: [(u32, u32); {len(pairs)}] = [\n{wrap(pairs)}\n];\n\n"
        + range_table("COMBINING_CLASSES", "Canonical combining classes other than 0",
                      merge(ccc), True)
        + "\n/// Canonical decompositions, one step: (character, first, second or 0), sorted.\n"
        f"pub(super) static DECOMPOSITIONS: [(u32, u32, u32); {len(decompositions)}] = [\n"
        f"{wrap(decompositions)}\n];\n"
        + "\n/// Primary composites: (first, second, composite), sorted by (first, second).\n"
        f"pub(super) static COMPOSITIONS: [(u32, u32, u32); {len(compositions)}] = [\n"
        f"{wrap(compositions)}\n];\n"
    )
    (out / "char_data.rs").write_text(char_rs, encoding="utf-8")
    print(f"{len(scripts)} scripts in {len(runs)} runs, {len(marks)} mark runs, "
          f"{len(ignorable)} ignorable runs, {len(pairs)} mirrored characters, "
          f"{len(decompositions)} decompositions, {len(compositions)} compositions")


main()
