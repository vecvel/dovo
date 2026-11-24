# Generates ios/Classes/Native/DtsTables.swift for Dovo's own DTS core decoder
# (docs/v1.2/player/NATIVE_ENGINE.md, step 3a) from the text of ETSI TS 102 114 V1.6.1
# (`pdftotext -layout`) and, for the two vector codebooks the standard does not print (ADPCM
# coefficients, high-frequency subbands), from FFmpeg's libavcodec/dcadata.c (numbers only).
#
#   python3 -I gen_dts_tables.py spec.txt dcadata.c ../../ios/Classes/Native/DtsTables.swift
import base64
import re
import struct
import sys

spec_path, dca_path, out_path = sys.argv[1:4]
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


def index_value_pairs(body, columns_per_row, value_parse=float):
    """Rows of `index value [extra]` groups; returns {index: value}."""
    out = {}
    for row in body:
        tokens = re.split(r"\s{2,}", row.strip())
        tokens = [t for t in tokens if t]
        if not tokens or not re.match(r"^\d+$", tokens[0]):
            continue
        i = 0
        while i + 1 < len(tokens):
            if re.match(r"^\d+$", tokens[i]) and re.match(r"^-?[\d ,]+(e-?\d+)?$|^invalid$", tokens[i + 1]):
                if tokens[i + 1] != "invalid":
                    out[int(tokens[i])] = value_parse(tokens[i + 1])
                else:
                    out[int(tokens[i])] = 0
                i += columns_per_row
            else:
                i += 1
    return out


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


def joint_scales():
    body = section("D.3", "D.4")
    values = {}
    for row in body:
        tokens = [t for t in re.split(r"\s+", row.strip()) if t]
        for g in range(0, len(tokens) - 1, 2):
            if re.match(r"^\d+$", tokens[g]) and re.match(r"^[\d,]+$", tokens[g + 1]):
                values[int(tokens[g])] = number(tokens[g + 1])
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


def fir_tables():
    body = section("D.8", "D.9")
    cols = [{}, {}, {}, {}]
    for row in body:
        tokens = row.split()
        if len(tokens) == 5 and re.match(r"^\d+$", tokens[0]):
            for c in range(4):
                cols[c][int(tokens[0])] = number(tokens[c + 1])
    return [[col[i] for i in range(512)] for col in cols]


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


def c_array(name, rows_expected):
    text = open(dca_path, encoding="utf-8").read()
    start = text.index(name)
    body = text[text.index("{", start):text.index("};", start)]
    values = [int(v) for v in re.findall(r"-?\d+", body)]
    assert len(values) == rows_expected, (name, len(values))
    return values


scale6 = scale_table("D.1.1", "D.1.2", 64)
scale7 = scale_table("D.1.2", "D.2", 128)
lossy = step_table("D.2.1", "D.2.2")
lossless = step_table("D.2.2", "D.3")
joint = joint_scales()
huff = huffman_tables()
perfect, nonperfect, lfe64, lfe128 = fir_tables()
dmix, invdmix = downmix_tables()
adpcm = c_array("ff_dca_adpcm_vb", 4096 * 4)
hfvq = c_array("ff_dca_high_freq_vq)[1024][32]", 1024 * 32)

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


def swift_ints(values, per_line=16):
    return ",\n".join("    " + ", ".join(str(v) for v in values[i:i + per_line]) for i in range(0, len(values), per_line))


def swift_floats(values, per_line=6):
    return ",\n".join("    " + ", ".join(repr(float(v)) for v in values[i:i + per_line]) for i in range(0, len(values), per_line))


def b64(fmt, values):
    return base64.b64encode(struct.pack("<%d%s" % (len(values), fmt), *values)).decode()


out = []
out.append("""// OWNER: NAT-05
// GENERATED by tool/native_codecs/gen_dts_tables.py — do not edit by hand.
//
// The tables of Dovo's own DTS core decoder: scale factors, quantization step sizes, joint
// intensity scales, every Huffman codebook and the 32-band / LFE interpolation filters, all from
// ETSI TS 102 114 V1.6.1 Annex D; the ADPCM and high-frequency vector codebooks, which the standard
// does not print, from FFmpeg's libavcodec/dcadata.c (LGPL 2.1+, numbers only; credited on the
// Licences screen).

import Foundation

enum DtsTables {""")
out.append("  /// D.1.1: 6-bit scale factor quantization (index 63 invalid).\n  static let scale6: [Int32] = [\n" + swift_ints(scale6) + ",\n  ]\n")
out.append("  /// D.1.2: 7-bit scale factor quantization.\n  static let scale7: [Int32] = [\n" + swift_ints(scale7) + ",\n  ]\n")
out.append("  /// D.2.1: lossy step sizes × 2^22, by ABITS.\n  static let stepLossy: [Int32] = [\n" + swift_ints(lossy) + ",\n  ]\n")
out.append("  /// D.2.2: lossless step sizes × 2^22, by ABITS.\n  static let stepLossless: [Int32] = [\n" + swift_ints(lossless) + ",\n  ]\n")
out.append("  /// D.3: joint intensity scale factors.\n  static let jointScale: [Float] = [\n" + swift_floats(joint) + ",\n  ]\n")
out.append("  /// D.8: 32-band interpolation FIR, perfect reconstruction.\n  static let qmfPerfect: [Float] = [\n" + swift_floats(perfect) + ",\n  ]\n")
out.append("  /// D.8: 32-band interpolation FIR, non-perfect reconstruction.\n  static let qmfNonPerfect: [Float] = [\n" + swift_floats(nonperfect) + ",\n  ]\n")
out.append("  /// D.8: LFE interpolation FIR, 64×.\n  static let lfe64: [Float] = [\n" + swift_floats(lfe64) + ",\n  ]\n")
out.append("  /// D.8: LFE interpolation FIR, 128×.\n  static let lfe128: [Float] = [\n" + swift_floats(lfe128) + ",\n  ]\n")
out.append("  /// D.11: downmix coefficient magnitudes (Q15), by DmixTblIndex.\n  static let downmix: [Int32] = [\n" + swift_ints(dmix) + ",\n  ]\n")
out.append("  /// D.11: inverse downmix scales (Q16), by DmixTblIndex − 40.\n  static let inverseDownmix: [Int32] = [\n" + swift_ints(invdmix) + ",\n  ]\n")
out.append("  /// D.5: Huffman codebooks by name, each entry (value, length, code).")
out.append("  static let huffman: [String: [(value: Int32, length: Int, code: UInt32)]] = [")
for name in sorted(huff):
    entries = ", ".join("(%d, %d, %d)" % e for e in huff[name])
    out.append('    "%s": [%s],' % (name, entries))
out.append("  ]\n")
out.append('  /// D.10.1: ADPCM prediction coefficient vectors (4 096 × 4, value / 2^13), Int16 little-endian.\n  static let adpcmVQ: [Int16] = decode("%s")\n' % b64("h", adpcm))
out.append('  /// D.10.2: high-frequency subband vectors (1 024 × 32), Int8.\n  static let highFreqVQ: [Int8] = decode("%s")\n' % b64("b", hfvq))
out.append("""  private static func decode<T: FixedWidthInteger>(_ base64: String) -> [T] {
    guard let data = Data(base64Encoded: base64) else { return [] }
    return data.withUnsafeBytes { raw in
      (0..<(data.count / MemoryLayout<T>.size)).map { T(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * MemoryLayout<T>.size, as: T.self)) }
    }
  }
}
""")
open(out_path, "w").write("\n".join(out))
print("tables:", {"scale6": len(scale6), "scale7": len(scale7), "lossy": len(lossy), "lossless": len(lossless),
                  "joint": len(joint), "huffman": len(huff), "fir": len(perfect), "adpcm": len(adpcm), "hfvq": len(hfvq)})
print("huffman tables:", sorted(huff))
