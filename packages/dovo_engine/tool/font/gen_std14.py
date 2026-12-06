#!/usr/bin/env python3
"""Writes the metrics of PDF's standard 14 fonts as Rust.

    gen_std14.py <Core14_AFMs.zip> [<output>]

The input is Adobe's Core 14 AFM files (Core14_AFMs.zip, as Adobe published it on its developer
site, SHA-256 below), in the Adobe Font Metrics format 4.1 of Adobe Technical Note #5004. From each
file come the global metrics, every glyph's code in the font's built-in encoding, width and
bounding box, and the kerning pairs. The data is kept small: one table of glyph names shared by all
fonts, one glyph set shared by the twelve Latin fonts, and widths and kerning tables written once
when fonts share them (an oblique and its upright have the same widths and kerning). The output
defaults to font/src/std14/data.rs in the core.
"""

import hashlib
import pathlib
import sys
import zipfile

SHA256 = "8c892c3c49553cfd2d2a27c4495b4bb12e2875115be7fd127ed3876df19d8654"
FONTS = [
    "Courier",
    "Courier-Bold",
    "Courier-Oblique",
    "Courier-BoldOblique",
    "Helvetica",
    "Helvetica-Bold",
    "Helvetica-Oblique",
    "Helvetica-BoldOblique",
    "Times-Roman",
    "Times-Bold",
    "Times-Italic",
    "Times-BoldItalic",
    "Symbol",
    "ZapfDingbats",
]
WEIGHTS = {"Medium": 400, "Roman": 400, "Bold": 700}
WIDTH = 99


def fail(message: str):
    raise SystemExit(f"gen_std14: {message}")


def parse(name: str, text: str) -> dict:
    """The parts of an AFM file the tables need."""
    font = {"glyphs": {}, "kerning": []}
    section = None
    for line in text.splitlines():
        key, _, value = line.strip().partition(" ")
        if key in ("StartCharMetrics", "StartKernPairs"):
            section = key
            font[key] = int(value)
        elif key in ("EndCharMetrics", "EndKernPairs"):
            section = None
        elif section == "StartCharMetrics":
            fields = {}
            for item in line.split(";"):
                k, _, v = item.strip().partition(" ")
                if k:
                    fields.setdefault(k, v)
            glyph = fields["N"]
            if glyph in font["glyphs"]:
                fail(f"{name}: glyph {glyph} twice")
            font["glyphs"][glyph] = (int(fields["C"]), int(fields["WX"]), [int(x) for x in fields["B"].split()])
        elif section == "StartKernPairs" and key == "KPX":
            left, right, value = value.split()
            font["kerning"].append((left, right, int(value)))
        elif section is None and key and key != "Comment":
            font.setdefault(key, value.strip())
    if font["FontName"] != name:
        fail(f"{name}: FontName is {font['FontName']}")
    if len(font["glyphs"]) != font["StartCharMetrics"]:
        fail(f"{name}: {len(font['glyphs'])} glyphs, the file says {font['StartCharMetrics']}")
    if len(font["kerning"]) != font.get("StartKernPairs", 0):
        fail(f"{name}: {len(font['kerning'])} kerning pairs, the file says {font['StartKernPairs']}")
    return font


def wrap(items: list, indent: str = "    ") -> str:
    lines, line = [], indent
    for item in items:
        piece = item + ","
        if line.strip() and len(line) + 1 + len(piece) > WIDTH:
            lines.append(line)
            line = indent
        line += (" " if line.strip() else "") + piece
    lines.append(line)
    return "\n".join(lines)


class Tables:
    """Rust constants, each written once however many fonts use it."""

    def __init__(self):
        self.out = []
        self.seen = {}

    def add(self, prefix: str, rust_type: str, items: list, doc: str) -> str:
        key = (prefix, rust_type, tuple(items))
        if key in self.seen:
            return self.seen[key]
        name = f"{prefix}_{sum(1 for v in self.seen.values() if v.startswith(prefix + '_'))}"
        self.seen[key] = name
        self.out.append(f"/// {doc}\nconst {name}: [{rust_type}; {len(items)}] = [\n{wrap(items)}\n];\n")
        return name


def rust(fonts: dict) -> str:
    names = sorted({g for f in fonts.values() for g in f["glyphs"]}, key=lambda n: n.encode("ascii"))
    if sum(len(n) for n in names) > 0xFFFF or len(names) > 0xFFFF:
        fail("too many names")
    index = {n: i for i, n in enumerate(names)}
    blob = "".join(names)
    step = WIDTH - 1
    text = '"\\\n' + "\\\n".join(blob[i : i + step] for i in range(0, len(blob), step)) + '"'
    ends, at = [], 0
    for n in names:
        at += len(n)
        ends.append(str(at))

    tables = Tables()
    sets = {}
    entries = []
    for font_name in FONTS:
        f = fonts[font_name]
        order = sorted(f["glyphs"], key=lambda n: n.encode("ascii"))
        position = {n: i for i, n in enumerate(order)}
        codes = [f["glyphs"][n][0] for n in order]
        if any(c == 0 or c > 255 or c < -1 for c in codes):
            fail(f"{font_name}: a code is 0 or outside -1..255")
        encoded = [c for c in codes if c > 0]
        if len(set(encoded)) != len(encoded):
            fail(f"{font_name}: a code names two glyphs")
        key = (tuple(order), tuple(codes))
        if key not in sets:
            by_code = ["0xFFFF"] * 256
            for i, c in enumerate(codes):
                if c > 0:
                    by_code[c] = str(i)
            k = len(sets)
            glyphs = tables.add("GLYPH_NAMES", "u16", [str(index[n]) for n in order], "Name indexes, in name order.")
            code_table = tables.add(
                "CODES", "u8", [str(max(c, 0)) for c in codes], "Built-in codes, 0 for unencoded glyphs."
            )
            code_index = tables.add("BY_CODE", "u16", by_code, "The glyph for each code, 0xFFFF for none.")
            sets[key] = f"SET_{k}"
            tables.out.append(
                f"static SET_{k}: GlyphSet = GlyphSet {{\n    names: &{glyphs},\n    codes: &{code_table},\n"
                f"    by_code: &{code_index},\n}};\n"
            )
        widths = tables.add("WIDTHS", "u16", [str(f["glyphs"][n][1]) for n in order], "Advance widths.")
        boxes = tables.add(
            "BOXES",
            "i16",
            [str(v) for n in order for v in f["glyphs"][n][2]],
            "Bounding boxes (left, bottom, right, top), four numbers per glyph.",
        )

        pairs = {}
        for left, right, value in f["kerning"]:
            if left not in position or right not in position:
                fail(f"{font_name}: kerning names a missing glyph ({left}, {right})")
            if (position[left], position[right]) in pairs:
                fail(f"{font_name}: kerning pair {left} {right} twice")
            pairs[(position[left], position[right])] = value
        if pairs:
            ordered = sorted(pairs)
            starts, i = [], 0
            for g in range(len(order) + 1):
                while i < len(ordered) and ordered[i][0] < g:
                    i += 1
                starts.append(str(i))
            rights = sorted({r for _, r in ordered})
            if len(rights) > 256:
                fail(f"{font_name}: more right glyphs than a byte indexes")
            slot = {r: k for k, r in enumerate(rights)}
            kern = (
                "&" + tables.add("KERN_STARTS", "u16", starts, "Where each left glyph's pairs start."),
                "&" + tables.add("KERN_RIGHT_GLYPHS", "u16", [str(r) for r in rights], "The glyphs kerned on the right."),
                "&" + tables.add(
                    "KERN_RIGHT", "u8", [str(slot[r]) for _, r in ordered], "Right glyphs by slot, ascending per left glyph."
                ),
                "&" + tables.add("KERN_VALUE", "i16", [str(pairs[p]) for p in ordered], "Kerning values."),
            )
        else:
            kern = ("&[]", "&[]", "&[]", "&[]")

        bbox = [int(x) for x in f["FontBBox"].split()]
        weight = WEIGHTS.get(f["Weight"]) or fail(f"{font_name}: weight {f['Weight']}")
        angle = float(f["ItalicAngle"])
        entries.append(
            f"""    Std14Font {{
        name: "{font_name}",
        family: "{f['FamilyName']}",
        weight: {weight},
        italic_angle: {angle!r},
        fixed_pitch: {f['IsFixedPitch']},
        bbox: [{', '.join(map(str, bbox))}],
        cap_height: {int(f.get('CapHeight', 0))},
        x_height: {int(f.get('XHeight', 0))},
        ascender: {int(f.get('Ascender', 0))},
        descender: {int(f.get('Descender', 0))},
        underline_position: {int(f['UnderlinePosition'])},
        underline_thickness: {int(f['UnderlineThickness'])},
        stem_v: {int(f['StdVW'])},
        stem_h: {int(f['StdHW'])},
        glyphs: &{sets[key]},
        widths: &{widths},
        boxes: &{boxes},
        kern_starts: {kern[0]},
        kern_right_glyphs: {kern[1]},
        kern_right: {kern[2]},
        kern_value: {kern[3]},
    }},"""
        )

    body = "\n".join(tables.out)
    return f"""//! Metrics of PDF's standard 14 fonts, from Adobe's Core 14 AFM files (AFM 4.1). Cap height, x
//! height, ascender and descender are 0 where the file gives none (Symbol, ZapfDingbats).
//! Generated by tool/font/gen_std14.py; do not edit.

use super::{{GlyphSet, Std14Font}};

/// Every font's glyph names in byte order, end to end.
pub(super) const NAMES_TEXT: &str = {text};

/// Where each name ends in [`NAMES_TEXT`].
pub(super) const NAME_ENDS: [u16; {len(names)}] = [
{wrap(ends)}
];

/// The Courier, Helvetica and Times families, then Symbol and ZapfDingbats.
pub(super) static FONTS: [Std14Font; {len(FONTS)}] = [
{chr(10).join(entries)}
];

{body}"""


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print(__doc__, file=sys.stderr)
        return 2
    data = pathlib.Path(sys.argv[1]).read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if digest != SHA256:
        print(f"SHA-256: got {digest}, want {SHA256}", file=sys.stderr)
        return 1
    out = (
        pathlib.Path(sys.argv[2])
        if len(sys.argv) == 3
        else pathlib.Path(__file__).resolve().parents[2] / "core/font/src/std14/data.rs"
    )
    with zipfile.ZipFile(pathlib.Path(sys.argv[1])) as z:
        fonts = {n: parse(n, z.read(f"{n}.afm").decode("latin-1")) for n in FONTS}
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(rust(fonts), encoding="ascii")
    print(f"wrote {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
