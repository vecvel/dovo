#!/usr/bin/env python3
"""Writes CFF's predefined data (standard strings, encodings and charsets) as Rust.

    gen_cff_tables.py <5176.CFF.pdf> [<output>]

The input is Adobe Technical Note #5176, "The Compact Font Format Specification" (4 December 2003),
as Adobe served it unencrypted from its developer site (SHA-256 below). The tables come from
Appendix A (standard strings), Appendix B (predefined encodings) and Appendix C (predefined
charsets): the page tree is walked, content streams are inflated, and each text object of a table
is one row whose cells are told apart by the space between glyphs. The rows are checked against
each other (every encoding and charset row names the string its SID has in Appendix A, ISOAdobe is
SIDs 1 to 228 in order) and against the counts the specification states. The output defaults to
font/src/cff/predefined.rs in the core.
"""

import hashlib
import pathlib
import re
import sys
import zlib

SHA256 = "bb71c877c335ca0f0454ecf570948b02ffcdd9c5961e34ce2335b669801dbf02"
STANDARD_STRINGS = 391
ISO_ADOBE_LAST = 228
STANDARD_ENCODING_ASSIGNED = 149
EXPERT_CHARSET_GLYPHS = 166
EXPERT_SUBSET_GLYPHS = 87
NAME = re.compile(r"^[A-Za-z0-9.]+$")


# PDF reading: just enough of the file structure for this document.


def objects(data: bytes) -> dict:
    """Object number to the offset after `N 0 obj`, or to the bytes of an object in a stream."""
    table = {}
    for m in re.finditer(rb"(?<![0-9])(\d+) 0 obj\b", data):
        table.setdefault(int(m.group(1)), m.end())
    for n in list(table):
        head, at = body(data, table, n)
        if at is not None and re.search(rb"/Type\s*/ObjStm", head):
            packed = stream(data, table, n)
            count = int(re.search(rb"/N\s+(\d+)", head).group(1))
            first = int(re.search(rb"/First\s+(\d+)", head).group(1))
            pairs = [int(x) for x in packed[:first].split()]
            for i in range(count):
                end = pairs[2 * i + 3] if i + 1 < count else len(packed) - first
                table[pairs[2 * i]] = packed[first + pairs[2 * i + 1] : first + end]
    return table


def body(data: bytes, table: dict, n: int):
    """An object's dictionary text and, for a stream, the offset of the `stream` keyword."""
    start = table[n]
    if isinstance(start, bytes):
        return start, None
    text = data[start : data.index(b"endobj", start)]
    s = text.find(b"stream")
    if s >= 0 and b">>" in text[:s]:
        return text[:s], start + s
    return text, None


def stream(data: bytes, table: dict, n: int) -> bytes:
    head, at = body(data, table, n)
    length = re.search(rb"/Length\s+(\d+ 0 R|\d+)", head).group(1)
    if length.endswith(b"R"):
        length = body(data, table, int(length.split()[0]))[0]
    start = at + len(b"stream")
    start += 2 if data[start : start + 2] == b"\r\n" else 1
    raw = data[start : start + int(length.strip())]
    return zlib.decompress(raw) if b"/FlateDecode" in head else raw


def page_contents(data: bytes, table: dict) -> list:
    """Each page's content, in page order."""
    root = int(re.findall(rb"/Root (\d+) 0 R", data)[0])
    pages = []

    def walk(n):
        node = body(data, table, n)[0]
        if re.search(rb"/Type\s*/Pages\b", node):
            for kid in re.findall(rb"(\d+) 0 R", re.search(rb"/Kids\s*\[([^\]]*)\]", node).group(1)):
                walk(int(kid))
        else:
            refs = re.search(rb"/Contents\s*(\[[^\]]*\]|\d+ 0 R)", node).group(1)
            pages.append(b"".join(stream(data, table, int(r)) for r in re.findall(rb"(\d+) 0 R", refs)))

    walk(int(re.search(rb"/Pages (\d+) 0 R", body(data, table, root)[0]).group(1)))
    return pages


TOKEN = re.compile(
    rb"\((?:\\.|[^\\)])*\)|\[|\]|-?\d*\.?\d+|/[^\s/\[\]()<>]+|[A-Za-z'\"*]+|<<|>>|<[0-9A-Fa-f\s]*>", re.S
)


def literal(token: bytes) -> str:
    return re.sub(rb"\\(.)", lambda m: m.group(1), token[1:-1], flags=re.S).decode("latin-1")


def rows(content: bytes, threshold: float = 0.3) -> list:
    """Text objects as lists of cells. Glyph widths cancel out of the space between two glyphs drawn
    by one string or array: it is Tc (plus Tw after a space) less the array's adjustment. A cell
    ends where that space is wider than `threshold` em or where the text position is set anew."""
    result, cells, cur, pending = [], None, "", 0.0
    tc = tw = 0.0
    size = 1.0
    saved, operands, array = [], [], None

    def flush():
        nonlocal cur
        if cur.strip():
            cells.append(cur.strip())
        cur = ""

    def show(text):
        nonlocal cur, pending
        for ch in text:
            if cur and pending > threshold * size:
                flush()
            cur += ch
            pending = tc + (tw if ch == " " else 0.0)

    for t in TOKEN.findall(content):
        if t == b"[":
            array = []
        elif t == b"]":
            operands.append(array)
            array = None
        elif array is not None:
            array.append(t)
        elif not (t[:1].isalpha() or t in (b"'", b'"')):
            operands.append(t)
        else:
            if t == b"q":
                saved.append((tc, tw, size))
            elif t == b"Q" and saved:
                tc, tw, size = saved.pop()
            elif t == b"Tc":
                tc = float(operands[-1])
            elif t == b"Tw":
                tw = float(operands[-1])
            elif t == b"Tf":
                size = float(operands[-1])
            elif t == b"BT":
                cells, cur, pending = [], "", 0.0
            elif t == b"ET" and cells is not None:
                flush()
                result.append(cells)
                cells = None
            elif cells is not None and t in (b"Td", b"TD", b"T*", b"Tm"):
                flush()
                pending = 0.0
            elif cells is not None and t == b"Tj":
                show(literal(operands[-1]))
            elif cells is not None and t == b"TJ":
                for e in operands[-1]:
                    if e.startswith(b"("):
                        show(literal(e))
                    else:
                        pending -= float(e) / 1000.0 * size
            operands = []
    return result


# The tables.


def sections(pages: list) -> dict:
    """Table rows of the appendices, keyed by the table title that precedes them."""
    titles = {
        "Standard Strings": "strings",
        "Standard Encoding": "standard_encoding",
        "ExpertEncoding": "expert_encoding",
        "ISOAdobe": "iso_adobe",
        "Expert": "expert_charset",
        "Expert Subset": "expert_subset",
    }
    tables = {key: [] for key in titles.values()}
    current, previous = None, []
    for content in pages:
        for cells in rows(content):
            # A table's heading is its title and the column legend in parentheses, on one line or
            # two; the contents pages carry the titles without legends.
            legend = len(cells) in (1, 2) and cells[-1].startswith("(")
            if legend and len(cells) == 2 and cells[0] in titles:
                current = titles[cells[0]]
            elif legend and len(cells) == 1 and len(previous) == 1 and previous[0] in titles:
                current = titles[previous[0]]
            elif cells == ["Appendix D"] and current:
                return tables
            elif current and len(cells) == columns(current) and all(c.isdigit() for c in cells[:-1]):
                if NAME.match(cells[-1]):
                    tables[current].append(cells)
            previous = cells
    return tables


def columns(table: str) -> int:
    """Code, SID and name for an encoding; SID and name otherwise."""
    return 3 if table.endswith("encoding") else 2


def fail(message: str):
    raise SystemExit(f"gen_cff_tables: {message}")


def extract(data: bytes) -> dict:
    if b"/Encrypt" in data:
        fail("this copy is encrypted; use the unencrypted one from Adobe's developer site")
    t = sections(page_contents(data, objects(data)))

    strings = {}
    for sid, name in t["strings"]:
        if int(sid) in strings:
            fail(f"SID {sid} twice")
        strings[int(sid)] = name
    if sorted(strings) != list(range(STANDARD_STRINGS)):
        fail(f"standard strings: {len(strings)} SIDs, want 0..{STANDARD_STRINGS - 1}")
    names = [strings[i] for i in range(STANDARD_STRINGS)]
    if len(set(names)) != STANDARD_STRINGS:
        fail("a standard string appears twice")

    def encoding(rows_):
        codes = {}
        for code, sid, name in rows_:
            code, sid = int(code), int(sid)
            if names[sid] != name:
                fail(f"code {code}: SID {sid} is {names[sid]}, the row says {name}")
            if code in codes or code > 255:
                fail(f"code {code} repeated or out of range")
            codes[code] = sid
        if sorted(codes) != list(range(256)):
            fail(f"an encoding has {len(codes)} codes, want 256")
        return [codes[c] for c in range(256)]

    def charset(rows_):
        sids = [0]
        for sid, name in rows_:
            if names[int(sid)] != name:
                fail(f"charset SID {sid} is {names[int(sid)]}, the row says {name}")
            sids.append(int(sid))
        return sids

    standard = encoding(t["standard_encoding"])
    expert = encoding(t["expert_encoding"])
    iso_adobe = charset(t["iso_adobe"])
    expert_charset = charset(t["expert_charset"])
    expert_subset = charset(t["expert_subset"])
    checks = [
        ("Standard Encoding assigned codes", sum(1 for s in standard if s), STANDARD_ENCODING_ASSIGNED),
        ("ISOAdobe", iso_adobe, list(range(ISO_ADOBE_LAST + 1))),
        ("Expert charset glyphs", len(expert_charset), EXPERT_CHARSET_GLYPHS),
        ("Expert Subset glyphs", len(expert_subset), EXPERT_SUBSET_GLYPHS),
        ("Expert Subset within Expert", set(expert_subset) <= set(expert_charset), True),
        ("Expert Encoding within Expert charset", set(expert) <= set(expert_charset), True),
    ]
    for what, got, want in checks:
        if got != want:
            fail(f"{what}: got {got!r}, want {want!r}")
    return {
        "names": names,
        "standard": standard,
        "expert": expert,
        "expert_charset": expert_charset,
        "expert_subset": expert_subset,
    }


# Rust output.


def wrap(items: list, indent: str = "    ", width: int = 99) -> str:
    lines, line = [], indent
    for item in items:
        piece = item + ","
        if line.strip() and len(line) + 1 + len(piece) > width:
            lines.append(line)
            line = indent
        line += (" " if line.strip() else "") + piece
    lines.append(line)
    return "\n".join(lines)


def rust(t: dict) -> str:
    names = t["names"]
    by_name = sorted(range(len(names)), key=lambda sid: names[sid].encode("ascii"))
    return f"""//! CFF's predefined data: the standard strings (SIDs 0 to 390), the Standard and Expert
//! encodings and the Expert and Expert Subset charsets (Adobe Technical Note #5176, Appendices A
//! to C). The ISOAdobe charset is GID n = SID n for GIDs 0 to 228 and needs no table.
//! Generated by tool/font/gen_cff_tables.py; do not edit.

/// The standard strings, indexed by SID; a font's own strings start at SID 391.
#[rustfmt::skip]
pub const STANDARD_STRINGS: [&str; {len(names)}] = [
{wrap(['"' + n + '"' for n in names])}
];

/// Standard Encoding: the SID for each code, 0 where the code is unassigned.
pub const STANDARD_ENCODING: [u16; 256] = [
{wrap([str(s) for s in t["standard"]])}
];

/// Expert Encoding: the SID for each code, 0 where the code is unassigned.
pub const EXPERT_ENCODING: [u16; 256] = [
{wrap([str(s) for s in t["expert"]])}
];

/// The Expert charset: the SID for each GID, starting with .notdef.
pub const EXPERT_CHARSET: [u16; {len(t["expert_charset"])}] = [
{wrap([str(s) for s in t["expert_charset"]])}
];

/// The Expert Subset charset: the SID for each GID, starting with .notdef.
pub const EXPERT_SUBSET_CHARSET: [u16; {len(t["expert_subset"])}] = [
{wrap([str(s) for s in t["expert_subset"]])}
];

/// The SIDs of the standard strings in byte order of the strings.
const SIDS_BY_NAME: [u16; {len(names)}] = [
{wrap([str(s) for s in by_name])}
];

/// The SID of a standard string.
pub fn sid_for_name(name: &str) -> Option<u16> {{
    SIDS_BY_NAME
        .binary_search_by(|&sid| STANDARD_STRINGS[sid as usize].cmp(name))
        .ok()
        .map(|i| SIDS_BY_NAME[i])
}}

#[cfg(test)]
mod tests {{
    use super::*;

    #[test]
    fn strings_match_the_specification() {{
        assert_eq!(STANDARD_STRINGS[0], ".notdef");
        assert_eq!(STANDARD_STRINGS[8], "quoteright");
        assert_eq!(STANDARD_STRINGS[379], "001.000");
        assert_eq!(STANDARD_STRINGS[390], "Semibold");
        assert_eq!(sid_for_name("001.000"), Some(379));
    }}

    #[test]
    fn every_standard_string_is_found_by_name() {{
        for (sid, name) in STANDARD_STRINGS.iter().enumerate() {{
            assert_eq!(sid_for_name(name), Some(sid as u16));
        }}
        assert_eq!(sid_for_name("uni20AC"), None);
        assert_eq!(sid_for_name(""), None);
    }}

    // Spot checks against the tables as printed in the specification.
    #[test]
    fn encodings_match_the_specification() {{
        let assigned = STANDARD_ENCODING.iter().filter(|&&sid| sid != 0).count();
        assert_eq!(assigned, 149);
        assert_eq!(STANDARD_ENCODING[0x27], 8);
        assert_eq!(STANDARD_ENCODING[0xFB], 149);
        assert_eq!(STANDARD_ENCODING[0xFF], 0);
        assert_eq!(EXPERT_ENCODING[0x3E], 251);
        assert_eq!(EXPERT_ENCODING[0x7C], 301);
        assert_eq!(EXPERT_ENCODING[0xFF], 378);
    }}

    #[test]
    fn charsets_match_the_specification() {{
        assert_eq!(&EXPERT_CHARSET[..4], &[0, 1, 229, 230]);
        assert_eq!(EXPERT_CHARSET[15], 99);
        assert_eq!(EXPERT_CHARSET[165], 378);
        assert_eq!(&EXPERT_SUBSET_CHARSET[..4], &[0, 1, 231, 232]);
        assert_eq!(EXPERT_SUBSET_CHARSET[86], 346);
    }}
}}
"""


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
        else pathlib.Path(__file__).resolve().parents[2] / "core/font/src/cff/predefined.rs"
    )
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(rust(extract(data)), encoding="ascii")
    print(f"wrote {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
