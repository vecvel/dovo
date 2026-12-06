#!/usr/bin/env python3
"""Writes the predefined CJK CMaps and the character collections' Unicode maps as one binary table.

    gen_cmaps.py <cmap-resources> <mapping-resources-pdf> [<output>]

Inputs are Adobe's CMap resources (github.com/adobe-type-tools/cmap-resources: the Adobe-*/CMap
folders) and its PDF mapping resources (github.com/adobe-type-tools/mapping-resources-pdf: the
pdf2unicode folder with the Adobe-<ordering>-UCS2 CMaps). The output defaults to
core/pdf/data/cmaps.bin; core/pdf/src/cmap.rs reads it in place.

The CMaps are those of ISO 32000-2 section 9.7.5.2 ("Predefined CJK CMap names") except Identity
and the Uni* ones, which the reader handles without a table, plus the -V twins the resources add
(90pv-RKSJ-V, KSCpc-EUC-V). A `usecmap` stays a reference to the used CMap; its codespace ranges,
writing mode and notdef mappings are copied in. Overlapping definitions are resolved here (the later
one wins) and touching runs are joined, so every list is sorted and disjoint.

Layout, all integers big-endian. A section is an offset from the start of the file (u32) and a
count (u16).

    header      "DVCM", version u8 = 1, reserved u8, CMap count u16, collection count u16
    CMaps       name (section of bytes), flags u8 (bit 0: vertical), used CMap u16 (0xFFFF: none),
                codespace ranges (section), notdef runs (section), then for code lengths 1 to 4 the
                CID runs (section); sorted by name
    collections name (section of bytes: the ordering, Japan1 ...), Unicode per CID (section of
                u16), exceptions (section), text pool (section of bytes)

    codespace range  length u8, low [u8; 4], high [u8; 4]
    notdef run       length u8, low u32, high u32, CID u16
    CID run          low and high codes (`length` bytes each), CID of the low code u16
    exception        CID u16, offset of its text in the pool u16; its text ends where the next
                     exception's starts (the last one's at the end of the pool)

A collection's u16 per CID is the BMP code point of a CID that maps to one; 0 maps nothing, and a
value in D800-DFFF sends the lookup to the exceptions (text that is more than one BMP code point,
kept as UTF-8). Every CID the Unicode CMap leaves out and the collection's Unicode CMaps map (the
UTF32 column of cid2code.txt, for the supplements newer than the Unicode CMap) takes its first
horizontal value from there.
"""

import pathlib
import re
import struct
import sys

# ISO 32000-2 Table 116 without Identity and Uni*, by character collection.
CMAPS = {
    "GB1": ["GB-EUC-H", "GB-EUC-V", "GBpc-EUC-H", "GBpc-EUC-V", "GBK-EUC-H", "GBK-EUC-V", "GBKp-EUC-H", "GBKp-EUC-V",
            "GBK2K-H", "GBK2K-V"],
    "CNS1": ["B5pc-H", "B5pc-V", "HKscs-B5-H", "HKscs-B5-V", "ETen-B5-H", "ETen-B5-V", "ETenms-B5-H", "ETenms-B5-V",
             "CNS-EUC-H", "CNS-EUC-V"],
    "Japan1": ["83pv-RKSJ-H", "90ms-RKSJ-H", "90ms-RKSJ-V", "90msp-RKSJ-H", "90msp-RKSJ-V", "90pv-RKSJ-H", "90pv-RKSJ-V",
               "Add-RKSJ-H", "Add-RKSJ-V", "EUC-H", "EUC-V", "Ext-RKSJ-H", "Ext-RKSJ-V", "H", "V"],
    "Korea1": ["KSC-EUC-H", "KSC-EUC-V", "KSCms-UHC-H", "KSCms-UHC-V", "KSCms-UHC-HW-H", "KSCms-UHC-HW-V", "KSCpc-EUC-H",
               "KSCpc-EUC-V"],
}
# The cid2code.txt column holding each collection's UTF-32 Unicode CMap.
UTF32_COLUMN = {"GB1": "UniGB-UTF32", "CNS1": "UniCNS-UTF32", "Japan1": "UniJIS-UTF32", "Korea1": "UniKS-UTF32"}

TOKEN = re.compile(rb"%[^\r\n]*|<([0-9A-Fa-f\s]*)>|/([^\s/<>\[\]{}()%]+)|(-?\d+)(?![^\s/<>\[\]{}()%])|\([^)]*\)|[\[\]{}]|[^\s/<>\[\]{}()%]+")


def tokens(data: bytes):
    """(kind, value): hex strings as bytes, names and keywords as str, integers as int."""
    for m in TOKEN.finditer(data):
        t = m.group(0)
        if t.startswith(b"%") or t.startswith(b"("):
            continue
        if m.group(1) is not None:
            yield "hex", bytes.fromhex(m.group(1).decode())
        elif m.group(2) is not None:
            yield "name", m.group(2).decode()
        elif m.group(3) is not None:
            yield "int", int(m.group(3))
        else:
            yield "kw", t.decode()


class Runs:
    """Disjoint runs (lo, hi, value) of one code length, later definitions win."""

    def __init__(self):
        self.runs = []

    def paint(self, lo, hi, value):
        out = []
        for r in self.runs:
            rlo, rhi, rv = r
            if rhi < lo or rlo > hi:
                out.append(r)
                continue
            if rlo < lo:
                out.append((rlo, lo - 1, rv))
            if rhi > hi:
                out.append((hi + 1, rhi, rv + (hi + 1 - rlo)))
        out.append((lo, hi, value))
        out.sort()
        self.runs = out

    def joined(self, step=1):
        """Touching runs whose values continue (step 1) or are equal (step 0) as one."""
        out = []
        for lo, hi, v in self.runs:
            if out and out[-1][1] + 1 == lo and out[-1][2] + step * (lo - out[-1][0]) == v:
                out[-1] = (out[-1][0], hi, out[-1][2])
            else:
                out.append((lo, hi, v))
        return out


class CMapFile:
    def __init__(self, path: pathlib.Path):
        self.name = path.name
        self.uses = None
        self.vertical = None
        self.codespace = []
        self.cid = {n: Runs() for n in range(1, 5)}
        self.notdef = {n: Runs() for n in range(1, 5)}
        toks = list(tokens(path.read_bytes()))
        block = None
        ops = []
        for i, (kind, value) in enumerate(toks):
            if kind == "kw" and value == "usecmap":
                assert toks[i - 1][0] == "name"
                self.uses = toks[i - 1][1]
            elif kind == "name" and value == "WMode":
                self.vertical = toks[i + 1] == ("int", 1)
            elif kind == "kw" and value.startswith("begin") and value in BLOCKS:
                block, ops = value, []
            elif kind == "kw" and block and value == "end" + block[5:]:
                assert not ops, (path, block)
                block = None
            elif block:
                ops.append(value)
                if len(ops) == BLOCKS[block]:
                    self.entry(block, ops)
                    ops = []
        assert block is None, path

    def entry(self, block, ops):
        if block == "begincodespacerange":
            lo, hi = ops
            assert len(lo) == len(hi) and 1 <= len(lo) <= 4
            self.codespace.append((len(lo), lo, hi))
            return
        if block in ("begincidchar", "beginnotdefchar"):
            src, cid = ops
            lo = hi = src
        else:
            lo, hi, cid = ops
        assert len(lo) == len(hi) and 1 <= len(lo) <= 4 and 0 <= cid < 0x10000
        lo_v, hi_v = int.from_bytes(lo, "big"), int.from_bytes(hi, "big")
        assert lo_v <= hi_v
        layer = self.cid if block in ("begincidchar", "begincidrange") else self.notdef
        layer[len(lo)].paint(lo_v, hi_v, cid)


BLOCKS = {"begincodespacerange": 2, "begincidchar": 2, "begincidrange": 3, "beginnotdefchar": 2, "beginnotdefrange": 3}


def find_cmap(root: pathlib.Path, name: str) -> pathlib.Path:
    found = [p for p in root.glob(f"Adobe-*/CMap/{name}") if p.is_file()]
    assert len(found) == 1, (name, found)
    return found[0]


def resolved(files, name):
    """The codespace ranges, writing mode and notdef runs of a CMap with those of the CMaps it uses."""
    chain = []
    while name is not None:
        f = files[name]
        chain.append(f)
        name = f.uses
        assert len(chain) <= 4
    codespace = []
    vertical = False
    notdef = {n: Runs() for n in range(1, 5)}
    for f in reversed(chain):
        for r in f.codespace:
            if r not in codespace:
                codespace.append(r)
        if f.vertical is not None:
            vertical = f.vertical
        for n in range(1, 5):
            for lo, hi, v in f.notdef[n].runs:
                notdef[n].paint(lo, hi, v)
    codespace.sort(key=lambda r: r[0])
    return codespace, vertical, notdef


def unicode_cmap(path: pathlib.Path):
    """CID -> text of a CID-keyed ToUnicode CMap (bfchar and bfrange, two-byte CIDs)."""
    out = {}
    toks = [v for _, v in tokens(path.read_bytes())]
    block = None
    ops = []
    for v in toks:
        if v in ("beginbfchar", "beginbfrange"):
            block, ops = v, []
        elif v in ("endbfchar", "endbfrange"):
            assert not ops
            block = None
        elif block:
            ops.append(v)
            if block == "beginbfchar" and len(ops) == 2:
                out[int.from_bytes(ops[0], "big")] = ops[1].decode("utf-16-be")
                ops = []
            elif block == "beginbfrange" and len(ops) == 3:
                lo, hi, dst = int.from_bytes(ops[0], "big"), int.from_bytes(ops[1], "big"), ops[2]
                base = dst.decode("utf-16-be")
                for cid in range(lo, hi + 1):
                    out[cid] = base[:-1] + chr(ord(base[-1]) + cid - lo)
                ops = []
    return out


def cid2code_utf32(path: pathlib.Path, column: str):
    """CID -> first horizontal value of the column (UTF-32 hex, `v` marks vertical forms)."""
    out = {}
    header = None
    for line in path.read_text(encoding="ascii").splitlines():
        if line.startswith("#") or not line.strip():
            continue
        cells = line.split("\t")
        if header is None:
            header = cells
            col = header.index(column)
            continue
        cell = cells[col]
        if cell == "*":
            continue
        values = [c for c in cell.split(",") if not c.endswith("v")]
        if values:
            out[int(cells[0])] = chr(int(values[0], 16))
    return out


def section(off, n):
    assert 0 <= off < 1 << 32 and 0 <= n < 1 << 16, (off, n)
    return struct.pack(">IH", off, n)


def build(cmap_root: pathlib.Path, unicode_root: pathlib.Path) -> bytes:
    names = sorted(n for ns in CMAPS.values() for n in ns)
    files = {}
    todo = list(names)
    while todo:
        n = todo.pop()
        if n in files:
            continue
        files[n] = CMapFile(find_cmap(cmap_root, n))
        if files[n].uses:
            todo.append(files[n].uses)
    names = sorted(files)  # a used CMap outside the table is stored too
    index = {n: i for i, n in enumerate(names)}

    colls = sorted(CMAPS)
    dir_size = 10 + len(names) * (6 + 1 + 2 + 6 * 6) + len(colls) * 4 * 6
    body = bytearray()

    def put(data: bytes) -> int:
        off = dir_size + len(body)
        body.extend(data)
        return off

    cmap_dir = bytearray()
    stats = {}
    for n in names:
        f = files[n]
        codespace, vertical, notdef = resolved(files, n)
        name_sec = section(put(n.encode()), len(n))
        cs = b"".join(struct.pack(">B", ln) + lo.ljust(4, b"\0") + hi.ljust(4, b"\0") for ln, lo, hi in codespace)
        cs_sec = section(put(cs), len(codespace))
        nd_runs = [(ln, r) for ln in range(1, 5) for r in notdef[ln].joined(step=0)]
        nd = b"".join(struct.pack(">BIIH", ln, lo, hi, v) for ln, (lo, hi, v) in nd_runs)
        nd_sec = section(put(nd), len(nd_runs))
        run_secs = b""
        for ln in range(1, 5):
            runs = f.cid[ln].joined()
            data = b"".join(lo.to_bytes(ln, "big") + hi.to_bytes(ln, "big") + struct.pack(">H", v) for lo, hi, v in runs)
            run_secs += section(put(data), len(runs))
            stats[n] = stats.get(n, 0) + len(data)
        parent = index[f.uses] if f.uses else 0xFFFF
        cmap_dir += name_sec + struct.pack(">BH", 1 if vertical else 0, parent) + cs_sec + nd_sec + run_secs

    coll_dir = bytearray()
    for c in colls:
        text = unicode_cmap(unicode_root / f"Adobe-{c}-UCS2")
        cid2code = next(cmap_root.glob(f"Adobe-{c}-*/cid2code.txt"))
        filled = 0
        for cid, t in cid2code_utf32(cid2code, UTF32_COLUMN[c]).items():
            if cid not in text:
                text[cid] = t
                filled += 1
        count = max(text) + 1
        dense = bytearray(2 * count)
        exc, pool = bytearray(), bytearray()
        for cid in sorted(text):
            t = text[cid]
            if len(t) == 1 and ord(t) < 0x10000 and not 0xD800 <= ord(t) <= 0xDFFF and ord(t) != 0:
                struct.pack_into(">H", dense, 2 * cid, ord(t))
            else:
                struct.pack_into(">H", dense, 2 * cid, 0xD800)
                exc += struct.pack(">HH", cid, len(pool))
                pool += t.encode()
        assert len(pool) < 1 << 16
        coll_dir += section(put(c.encode()), len(c))
        coll_dir += section(put(bytes(dense)), count)
        coll_dir += section(put(bytes(exc)), len(exc) // 4)
        coll_dir += section(put(bytes(pool)), len(pool))
        print(f"{c}: {count} CIDs, {len(exc) // 4} exceptions, pool {len(pool)} B, {filled} filled from cid2code",
              file=sys.stderr)

    header = b"DVCM" + struct.pack(">BBHH", 1, 0, len(names), len(colls))
    out = header + cmap_dir + coll_dir
    assert len(out) == dir_size, (len(out), dir_size)
    for n in names:
        print(f"{n}: {stats[n]} B of CID runs", file=sys.stderr)
    return bytes(out + body)


def main() -> int:
    if len(sys.argv) not in (3, 4):
        print(__doc__, file=sys.stderr)
        return 2
    out = (
        pathlib.Path(sys.argv[3])
        if len(sys.argv) == 4
        else pathlib.Path(__file__).resolve().parents[2] / "core/pdf/data/cmaps.bin"
    )
    data = build(pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]) / "pdf2unicode")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(data)
    print(f"wrote {out} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
