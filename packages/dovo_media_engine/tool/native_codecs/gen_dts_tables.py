# Writes the tables of Dovo's own DTS decoder: core/dovo_core/src/decoders/audio/dts/tables.rs.
#
# Everything the ETSI TS 102 114 V1.6.1 text prints (`pdftotext -layout`) is parsed from it; the
# DCT matrices are computed. The reference number tables the standard does not print (vector
# codebooks, integer filter windows and modulation constants, joint scales, the XLL band assembly
# lattice) come from a JSON file of plain numbers; they are listed on the app's Licences screen.
#
#   python3 -I gen_dts_tables.py spec.txt reference-tables.json ../../core/dovo_core/src/decoders/audio/dts/tables.rs
import json
import math
import re
import sys

spec_path, reference_path, out_path = sys.argv[1:4]
reference = json.load(open(reference_path))
lines = open(spec_path, encoding="utf-8").read().split("\n")


def section(title, next_title):
    """The body lines of an Annex D section (the last occurrence: the first is the contents)."""
    starts = [i for i, l in enumerate(lines) if re.match(r"^" + re.escape(title) + r"\s", l)]
    ends = [i for i, l in enumerate(lines) if re.match(r"^" + re.escape(next_title) + r"\s", l)]
    s = starts[-1]
    e = min(i for i in ends if i > s)
    # Page headers and footers ("ETSI TS 102 114 V1.6.1 (2019-08)", "ETSI") are not table rows.
    return [l for l in lines[s + 1:e] if "ETSI" not in l]


def number(token):
    return float(token.replace(" ", "").replace(",", "."))


def scale_table(title, next_title, count):
    body = section(title, next_title)
    values = {}
    for row in body:
        tokens = [t for t in re.split(r"\s{2,}", row.strip()) if t]
        # index, level, dB groups
        for g in range(0, len(tokens) - 1, 3):
            if re.match(r"^\d+$", tokens[g]):
                v = tokens[g + 1]
                values[int(tokens[g])] = 0 if v == "invalid" else int(v.replace(" ", ""))
    assert len(values) >= count, (title, len(values))
    return [values[i] for i in range(count)]


def step_table(title, next_title):
    body = section(title, next_title)
    values = {}
    for row in body:
        tokens = [t for t in re.split(r"\s{2,}", row.strip()) if t]
        if len(tokens) >= 2 and re.match(r"^\d+$", tokens[0]) and re.match(r"^\d+$", tokens[1].replace(" ", "")):
            values[int(tokens[0])] = int(tokens[1].replace(" ", ""))
    return [values[i] for i in range(max(values) + 1)]


def huffman_tables():
    """Every `Table <name>` in D.5 as [(value, length, code)]. Headings may sit on one or several
    lines with tables printed side by side; each data triplet goes to the table whose heading is
    nearest its column on the page. A table alone under its heading takes every triplet (the
    129-level tables wrap over three columns)."""
    body = section("D.5", "D.6")
    tables = {}
    heads = []          # [(name, column)]
    data_since = True   # data rows seen since the last heading line
    for row in body:
        found = [(m.group(1), m.start()) for m in re.finditer(r"Table ([A-G]?S?[A-G]?\d+)\b", row)]
        if found:
            if data_since:
                heads = []
            heads += found
            data_since = False
            for n, _ in found:
                tables[n] = []
            continue
        if not heads:
            continue
        cells = [(m.group(0), m.start()) for m in re.finditer(r"\S+(?: \S+)*", row)]
        if not cells or not re.match(r"^-?\d+$", cells[0][0]):
            continue
        data_since = True
        k = 0
        while k + 2 < len(cells):
            try:
                t = (int(cells[k][0]), int(cells[k + 1][0]), int(cells[k + 2][0].replace(" ", "")))
            except ValueError:
                break
            if len(heads) == 1:
                tables[heads[0][0]].append(t)
            else:
                column = cells[k][1]
                name = min(heads, key=lambda h: abs(h[1] - column))[0]
                tables[name].append(t)
            k += 3
    return tables


def lfe128_table():
    """D.8, last column: the LFE 128x interpolation filter (512 taps)."""
    col = {}
    for row in section("D.8", "D.9"):
        tokens = row.split()
        if len(tokens) == 5 and re.match(r"^\d+$", tokens[0]):
            col[int(tokens[0])] = number(tokens[4])
    return [col[i] for i in range(512)]


def downmix_tables():
    """D.11: DmixTable (241 entries, Q15) and InvDmixTbl (201 entries, Q16) by index."""
    body = section("D.11", "Annex E") if any(l.startswith("Annex E") for l in lines) else section("D.11", "History")
    dmix, inv = {}, {}
    for row in body:
        tokens = row.split()
        if len(tokens) >= 4 and re.match(r"^\d+$", tokens[0]) and re.match(r"^\d+$", tokens[3]):
            dmix[int(tokens[0])] = int(tokens[3])
            if len(tokens) >= 6 and re.match(r"^\d+$", tokens[4]):
                inv[int(tokens[4])] = int("".join(tokens[5:]))
    return [dmix[i] for i in range(241)], [inv[i] for i in range(201)]


scale6 = scale_table("D.1.1", "D.1.2", 64)
scale7 = scale_table("D.1.2", "D.2", 128)
lossy = step_table("D.2.1", "D.2.2")
lossless = step_table("D.2.2", "D.3")
huff = huffman_tables()
lfe128 = lfe128_table()
dmix, invdmix = downmix_tables()


def ref(name, count):
    values = reference[name]
    assert len(values) == count, (name, len(values))
    return values


adpcm = ref("adpcmVQ", 4096 * 4)
hfvq = ref("highFreqVQ", 1024 * 32)
qmf_perfect_fixed = ref("qmfPerfectFixed", 512)
qmf_nonperfect_fixed = ref("qmfNonPerfectFixed", 512)
qmf64_fixed = ref("qmf64Fixed", 1024)
lfe_fixed = ref("lfeFixed", 256)
joint_q17 = ref("jointScaleQ17", 129)
lfe_upsample = ref("lfeUpsample", 2)
xll_band_assembly = ref("xllBandAssembly", 20)
modulation = {n: ref(n, c) for n, c in [("modulation32a", 16), ("modulation32b", 8), ("modulation32c", 32),
                                        ("modulation64a", 32), ("modulation64b", 16), ("modulation64c", 64)]}

# The LFE 128× interpolation filter (LFF = 1) for the integer core, derived from D.8 the way the
# 64× integer filter relates to its floating-point table: the coefficients in Q23
# (floor(c · 2^23 + 0.5)), laid out by output phase and tap (phase j < 64, tap k < 4 at
# j · 4 + k = D.8 entry j + 128 · k). D.8 is symmetric (entry i = entry 511 − i), so these 256 also
# give the upper 64 phases (entry 255 − j · 4 − k), exactly like the 64× table.
assert all(lfe128[i] == lfe128[511 - i] for i in range(512))
lfe128_fixed = [int(math.floor(lfe128[j + 128 * k] * (1 << 23) + 0.5)) for j in range(64) for k in range(4)]
assert abs(sum(lfe128_fixed) * 2 / (1 << 23) - 128) < 1e-3

# The DCT matrices of the integer synthesis (cosines in Q23).
Q23 = 1 << 23
dct_a = [int(math.floor(math.cos((2 * i + 1) * (2 * j + 1) * math.pi / 32) * Q23 + 0.5)) for i in range(8) for j in range(8)]
dct_b = [int(math.floor(math.cos((2 * i + 1) * (j + 1) * math.pi / 16) * Q23 + 0.5)) for i in range(8) for j in range(7)]

# Print errors in V1.6.1, corrected from the same tables in ETSI TS 102 114 V1.2.1 (2002-12):
# D65 lost its last four rows at a page break, and D129 prints level -37 as "37".
if len(huff["D65"]) == 61:
    huff["D65"] += [(31, 15, 28851), (-31, 15, 28850), (32, 15, 28849), (-32, 15, 28848)]
huff["D129"] = [(-37, 11, 1581) if e == (37, 11, 1581) else e for e in huff["D129"]]

# Sanity checks against values quoted in the text.
assert scale6[0] == 1 and scale6[62] == 8317638 and adpcm[0] == 9928
assert dmix[0] == 33 and dmix[240] == 32768 and len(invdmix) == 201
assert lossy[1] == 6710886 and lossless[1] == 4194304
assert len(huff["A12"]) == 12 and len(huff["SA129"]) == 129 and len(huff["G129"]) == 129, {k: len(v) for k, v in huff.items()}
for name, entries in huff.items():
    # Each codebook must be a complete prefix code (Kraft sum 1).
    kraft = sum(2.0 ** -ln for _, ln, _ in entries)
    assert abs(kraft - 1.0) < 1e-9, (name, kraft)
    values = [v for v, _, _ in entries]
    assert len(set(values)) == len(values), (name, "duplicate level")
    codes = sorted(format(c, "0%db" % ln) for _, ln, c in entries)
    assert all(not b.startswith(a) for a, b in zip(codes, codes[1:])), (name, "not prefix-free")


def rust_ints(name, kind, values, static=False):
    rows = ["    " + ", ".join(str(v) for v in values[i:i + 16]) + ",\n" for i in range(0, len(values), 16)]
    return "pub %s %s: [%s; %d] = [\n%s];\n" % ("static" if static else "const", name, kind, len(values), "".join(rows))


def huff_entry(e):
    return "HuffEntry { value: %d, length: %d, code: %d }" % e


out = ["//! Tables for DTS Core, XLL Lossless, and DTS-UHD ADPCM/VQ.\n"
       "//! Generated by tool/native_codecs/gen_dts_tables.py; do not edit.\n"]
for name, values in [("SCALE6", scale6), ("SCALE7", scale7), ("STEP_LOSSY", lossy), ("STEP_LOSSLESS", lossless),
                     ("JOINT_SCALE", joint_q17), ("DOWNMIX", dmix), ("INVERSE_DOWNMIX", invdmix), ("DCT_A", dct_a),
                     ("DCT_B", dct_b)] + [(n.upper(), v) for n, v in modulation.items()] + [
                     ("QMF_PERFECT", qmf_perfect_fixed), ("QMF_NON_PERFECT", qmf_nonperfect_fixed),
                     ("QMF64", qmf64_fixed), ("LFE", lfe_fixed), ("LFE_UPSAMPLE", lfe_upsample),
                     ("XLL_BAND_ASSEMBLY", xll_band_assembly), ("LFE128", lfe128_fixed)]:
    out.append(rust_ints(name, "i32", values))
out.append(rust_ints("ADPCM_VQ", "i16", adpcm, static=True))
out.append(rust_ints("HIGH_FREQ_VQ", "i16", hfvq, static=True))
out.append("#[derive(Clone, Copy)]\npub struct HuffEntry {\n    pub value: i32,\n    pub length: u8,\n    pub code: u32,\n}\n")
for name in sorted(huff):
    e = huff[name]
    rows = ["    " + ", ".join(huff_entry(x) for x in e[i:i + 6]) + ",\n" for i in range(0, len(e), 6)]
    out.append("const HUFF_%s: [HuffEntry; %d] = [\n%s];\n" % (name, len(e), "".join(rows)))
out.append("pub fn huffman_table(name: &str) -> Option<&'static [HuffEntry]> {\n    match name {\n"
           + "".join('        "%s" => Some(&HUFF_%s),\n' % (n, n) for n in sorted(huff))
           + "        _ => None,\n    }\n}\n")
open(out_path, "w").write("\n".join(out))
print("tables written:", len(huff), "Huffman books")
