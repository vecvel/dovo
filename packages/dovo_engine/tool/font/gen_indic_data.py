#!/usr/bin/env python3
"""Writes the character data of the Indic shaping model as Rust.

    gen_indic_data.py <ucd folder> [<core folder>]

The input is the Unicode Character Database 17.0.0 (https://www.unicode.org/Public/17.0.0/ucd/):
IndicSyllabicCategory.txt, IndicPositionalCategory.txt and UnicodeData.txt, pinned by the SHA-256s
below. One file comes out, font/src/shape/indic_data.rs in the core (the second argument, default:
this repository's core):

    INDIC          every character the model gives a category or position, as runs of
                   `start << 8 | index` into INDIC_PROPERTIES: (category, position). Categories and
                   positions are the constants of shape/indic.rs.
    SPACING_MARKS  general category Mc (with char_data's Mn and Me: the marks normalization
                   composes).
    NOT_WORD       general categories Cc, N*, P*, S* and Z*: after these a pre-base matra starts a
                   word and takes the 'init' form.

How Indic categories come from the UCD properties (the OpenType script development specifications
for Devanagari, Bengali, Gurmukhi, Gujarati, Oriya, Tamil, Telugu, Kannada and Malayalam):

- Only the characters of the nine scripts' blocks, the Vedic and Devanagari extensions, Latin, the
  general punctuation and super/subscript blocks, NO-BREAK SPACE and DOTTED CIRCLE take part; the
  rest are X.
- Syllabic categories map to the model's classes (SYLLABIC below); a Bindu or Visarga with no
  position is a post-syllable modifier (SMPst). The letter Ra of each script is its own class (it
  forms reph and pre-base/below-base forms), and a few characters behave as another class
  (OVERRIDES).
- Positions: consonants and placeholders sit at the base; matras by script, from the side of the
  base the vowel sign is drawn on (matra_position); syllable modifiers, Vedic signs and symbols
  after everything; halants and register shifters where the UCD draws them; other classes have
  none.
"""

import hashlib
import pathlib
import sys

SHA256 = {
    "IndicSyllabicCategory.txt": "3fc122f4cf58b0c19268d5f810263b04ab4e1e67743386ec0e0ada9c76aec5be",
    "IndicPositionalCategory.txt": "68cedc29a7e57f984d90fe2c7712f2e6d0c717e253db219607daea8997d6c480",
    "UnicodeData.txt": "2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c",
}
WIDTH = 99

# Model classes and positions, numbered as in shape/indic.rs.
CATEGORIES = ["X", "C", "V", "N", "H", "ZWNJ", "ZWJ", "M", "SM", "A", "PLACEHOLDER", "DOTTEDCIRCLE",
              "RS", "MPst", "Repha", "Ra", "CM", "Symbol", "CS", "SMPst"]
POSITIONS = ["START", "RA_TO_BECOME_REPH", "PRE_M", "PRE_C", "BASE_C", "AFTER_MAIN", "ABOVE_C",
             "BEFORE_SUB", "BELOW_C", "AFTER_SUB", "BEFORE_POST", "POST_C", "AFTER_POST", "SMVD", "END"]

BLOCKS = {
    "Latin": (0x0000, 0x00FF),
    "Devanagari": (0x0900, 0x097F),
    "Bengali": (0x0980, 0x09FF),
    "Gurmukhi": (0x0A00, 0x0A7F),
    "Gujarati": (0x0A80, 0x0AFF),
    "Oriya": (0x0B00, 0x0B7F),
    "Tamil": (0x0B80, 0x0BFF),
    "Telugu": (0x0C00, 0x0C7F),
    "Kannada": (0x0C80, 0x0CFF),
    "Malayalam": (0x0D00, 0x0D7F),
    "Vedic": (0x1CD0, 0x1CFF),
    "Punctuation": (0x2000, 0x209F),
    "Devanagari Extended": (0xA8E0, 0xA8FF),
    "Devanagari Extended-A": (0x11B00, 0x11B5F),
}
SINGLES = {0x00A0, 0x25CC}

SYLLABIC = {
    "Other": "X",
    "Avagraha": "Symbol",
    "Bindu": "SM",
    "Brahmi_Joining_Number": "PLACEHOLDER",
    "Cantillation_Mark": "A",
    "Consonant": "C",
    "Consonant_Dead": "C",
    "Consonant_Final": "CM",
    "Consonant_Head_Letter": "C",
    "Consonant_Initial_Postfixed": "C",
    "Consonant_Killer": "M",
    "Consonant_Medial": "CM",
    "Consonant_Placeholder": "PLACEHOLDER",
    "Consonant_Preceding_Repha": "Repha",
    "Consonant_Prefixed": "X",
    "Consonant_Subjoined": "CM",
    "Consonant_Succeeding_Repha": "CM",
    "Consonant_With_Stacker": "CS",
    "Gemination_Mark": "SM",
    "Invisible_Stacker": "H",
    "Joiner": "ZWJ",
    "Modifying_Letter": "X",
    "Non_Joiner": "ZWNJ",
    "Nukta": "N",
    "Number": "PLACEHOLDER",
    "Number_Joiner": "PLACEHOLDER",
    "Pure_Killer": "M",
    "Register_Shifter": "RS",
    "Syllable_Modifier": "SM",
    "Tone_Letter": "X",
    "Tone_Mark": "N",
    "Virama": "H",
    "Visarga": "SM",
    "Vowel": "V",
    "Vowel_Dependent": "M",
    "Vowel_Independent": "V",
}

POSITIONAL = {
    "Not_Applicable": "END",
    "Left": "PRE_C",
    "Top": "ABOVE_C",
    "Bottom": "BELOW_C",
    "Right": "POST_C",
    # A split vowel sign counts where its last part goes.
    "Bottom_And_Right": "POST_C",
    "Left_And_Right": "POST_C",
    "Top_And_Bottom": "BELOW_C",
    "Top_And_Bottom_And_Left": "BELOW_C",
    "Top_And_Bottom_And_Right": "POST_C",
    "Top_And_Left": "ABOVE_C",
    "Top_And_Left_And_Right": "POST_C",
    "Top_And_Right": "POST_C",
    "Overstruck": "AFTER_MAIN",
    "Visual_order_left": "PRE_M",
}

OVERRIDES = {
    # The letter Ra of each script.
    0x0930: "Ra", 0x09B0: "Ra", 0x09F0: "Ra", 0x0A30: "Ra", 0x0AB0: "Ra", 0x0B30: "Ra",
    0x0BB0: "Ra", 0x0C30: "Ra", 0x0CB0: "Ra", 0x0D30: "Ra",
    # Placeholders the script development specifications name.
    0x2015: "PLACEHOLDER", 0x2022: "PLACEHOLDER", 0x25FB: "PLACEHOLDER", 0x25FC: "PLACEHOLDER",
    0x25FD: "PLACEHOLDER", 0x25FE: "PLACEHOLDER",
    0x25CC: "DOTTEDCIRCLE",
    # Devanagari grave and acute accents behave as bindus.
    0x0953: "SM", 0x0954: "SM",
    # Gurmukhi: vowel sign II may follow a bindi; Iri and Ura take vowel signs as consonants do;
    # Udaat attaches as a below-base matra.
    0x0A40: "MPst", 0x0A72: "C", 0x0A73: "C", 0x0A51: "M",
    # Vedic signs that follow a visarga or nasalization mark: tone marks.
    0x1CE2: "A", 0x1CE3: "A", 0x1CE4: "A", 0x1CE5: "A", 0x1CE6: "A", 0x1CE7: "A", 0x1CE8: "A",
    0x1CED: "A",
    # Spacing Vedic signs that carry marks the way avagraha does.
    0xA8F2: "Symbol", 0xA8F3: "Symbol", 0xA8F4: "Symbol", 0xA8F5: "Symbol", 0xA8F6: "Symbol",
    0xA8F7: "Symbol", 0x1CE9: "Symbol", 0x1CEA: "Symbol", 0x1CEB: "Symbol", 0x1CEC: "Symbol",
    0x1CEE: "Symbol", 0x1CEF: "Symbol", 0x1CF0: "Symbol", 0x1CF1: "Symbol",
    # Grantha signs Tamil text uses.
    0x11301: "SM", 0x11302: "SM", 0x11303: "SM", 0x1133B: "N", 0x1133C: "N",
    # Gujarati Shadda and Oriya sign Overline act as nuktas.
    0x0AFB: "N", 0x0B55: "N",
    # Letters that stand as bases.
    0x09FC: "PLACEHOLDER", 0x0C80: "PLACEHOLDER", 0x0D04: "PLACEHOLDER",
}
POSITION_OVERRIDES = {
    0x0A51: "BELOW_C",
    0x0B01: "BEFORE_SUB",  # Oriya candrabindu: before subjoined forms
}

CONSONANTS = {"C", "CS", "Ra", "CM", "V", "PLACEHOLDER", "DOTTEDCIRCLE"}
MATRAS = {"M", "MPst"}
AFTER_ALL = {"SM", "SMPst", "A", "Symbol"}
POSITIONED = {"CM", "SM", "RS", "H", "M", "MPst"}


def fail(message: str):
    raise SystemExit(f"gen_indic_data: {message}")


def matra_position(cp: int, drawn: str, block: str) -> str:
    """Where a matra is reordered to, by the side of the base it is drawn on."""
    if drawn == "PRE_C":
        return "PRE_M"
    if drawn == "POST_C":
        if block == "Devanagari":
            return "AFTER_SUB"
        if block in ("Bengali", "Gurmukhi", "Gujarati", "Oriya", "Tamil", "Malayalam"):
            return "AFTER_POST"
        if block == "Telugu":
            return "BEFORE_SUB" if cp <= 0x0C42 else "AFTER_SUB"
        if block == "Kannada":
            return "BEFORE_SUB" if cp < 0x0CC3 or cp > 0x0CD6 else "AFTER_SUB"
        return "AFTER_SUB"
    if drawn == "ABOVE_C":
        return {"Gurmukhi": "AFTER_POST", "Oriya": "AFTER_MAIN", "Telugu": "BEFORE_SUB",
                "Kannada": "BEFORE_SUB"}.get(block, "AFTER_SUB")
    if drawn == "BELOW_C":
        return {"Gurmukhi": "AFTER_POST", "Gujarati": "AFTER_POST", "Tamil": "AFTER_POST",
                "Telugu": "BEFORE_SUB", "Kannada": "BEFORE_SUB",
                "Malayalam": "AFTER_POST"}.get(block, "AFTER_SUB")
    fail(f"matra U+{cp:04X} has no side ({drawn})")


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


def block_of(cp: int):
    for name, (a, b) in BLOCKS.items():
        if a <= cp <= b:
            return name
    return None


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
    if len(sys.argv) < 2:
        fail(__doc__)
    ucd = pathlib.Path(sys.argv[1])
    core = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else pathlib.Path(__file__).resolve().parents[2] / "core"
    out = core / "font" / "src" / "shape"

    syllabic = {}
    for row in read(ucd, "IndicSyllabicCategory.txt"):
        for cp in code_range(row[0]):
            syllabic[cp] = row[1]
    positional = {}
    for row in read(ucd, "IndicPositionalCategory.txt"):
        for cp in code_range(row[0]):
            positional[cp] = row[1]

    data = {}
    for cp in set(syllabic) | set(positional):
        if cp not in SINGLES and block_of(cp) is None:
            continue
        cat = SYLLABIC[syllabic.get(cp, "Other")]
        drawn = POSITIONAL[positional.get(cp, "Not_Applicable")]
        if cat == "SM" and drawn == "END":
            cat = "SMPst"
        data[cp] = [cat, drawn]
    for cp, cat in OVERRIDES.items():
        data.setdefault(cp, ["X", POSITIONAL[positional.get(cp, "Not_Applicable")]])[0] = cat

    for cp, d in data.items():
        cat, drawn = d
        if cat not in POSITIONED:
            drawn = "END"
        if cat in CONSONANTS:
            d[1] = "BASE_C"
        elif cat in MATRAS:
            d[1] = matra_position(cp, drawn, block_of(cp))
        elif cat in AFTER_ALL:
            d[1] = "SMVD"
        else:
            d[1] = drawn
    for cp, pos in POSITION_OVERRIDES.items():
        data[cp][1] = pos

    kinds = {cp: (CATEGORIES.index(c), POSITIONS.index(p)) for cp, (c, p) in data.items()}
    kinds = {cp: k for cp, k in kinds.items() if k != (0, POSITIONS.index("END"))}
    pairs = sorted(set(kinds.values()))
    index = {p: i for i, p in enumerate(pairs)}
    indic = merge({cp: index[k] for cp, k in kinds.items()})

    general = {}
    first = None
    for row in read(ucd, "UnicodeData.txt"):
        cp, name, gc = int(row[0], 16), row[1], row[2]
        if name.endswith(", First>"):
            first = cp
            continue
        for c in range(first, cp + 1) if name.endswith(", Last>") else (cp,):
            general[c] = gc
    spacing = merge({cp: 1 for cp, gc in general.items() if gc == "Mc"})
    not_word = merge({cp: 1 for cp, gc in general.items() if gc == "Cc" or gc[0] in "NPSZ"})

    rs = (
        "//! Character data of the Indic shaping model (UCD 17.0.0 IndicSyllabicCategory.txt,\n"
        "//! IndicPositionalCategory.txt and UnicodeData.txt).\n"
        "//! Generated by tool/font/gen_indic_data.py; do not edit.\n\n"
        "/// (category, position) pairs the runs of [`INDIC`] index.\n"
        f"pub(super) static INDIC_PROPERTIES: [(u8, u8); {len(pairs)}] = [\n"
        f"{wrap([f'({c}, {p})' for c, p in pairs])}\n];\n\n"
        + range_table("INDIC", "Characters with an Indic category or position", indic, True)
        + "\n"
        + range_table("SPACING_MARKS", "Spacing marks (Mc)", spacing, False)
        + "\n"
        + range_table("NOT_WORD", "Controls, numbers, punctuation, symbols and separators", not_word, False)
    )
    (out / "indic_data.rs").write_text(rs, encoding="utf-8")
    print(f"{len(kinds)} Indic characters in {len(indic)} runs of {len(pairs)} kinds, "
          f"{len(spacing)} spacing mark runs, {len(not_word)} non-word runs")


main()
