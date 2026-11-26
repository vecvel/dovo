# Generates the tables of Dovo's own DTS-UHD decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a):
# apple/DtsUhdTables.swift.
#
# Every table is parsed from the ETSI TS 103 491 V1.2.1 text (`pdftotext -layout`); nothing is
# typed by hand. Fixed-point tables are converted the way the standard's FixedPoint class does it
# (floor(value * 2^precision + 0.5)). Two derivations, both noted in the output:
# - log_band_size is round(log2(bandsize) * 16) / 16. The printed 48 kHz row is exactly that; the
#   printed 44.1 kHz row is shifted against its own band sizes (a print error).
# - The interpolation filter is printed as its first half (512 of 1 024 symmetric taps).
#
#   python3 -I gen_dts_uhd_tables.py spec.txt ../../apple
import base64
import math
import re
import struct
import sys

def engine_file(root, name):
    """Where the engine keeps [name] under the source root [root] (its domain folder), or [root]."""
    import glob as _glob, os as _os
    hits = _glob.glob(_os.path.join(root, "**", name), recursive=True)
    return hits[0] if hits else _os.path.join(root, name)

spec_path, out_dir = sys.argv[1:3]
text = open(spec_path, encoding="utf-8").read()
# Page headers and footers are not table content.
lines = [l for l in text.split("\n") if "ETSI" not in l and l.strip() not in ("Syntax", "Syntax  Reference")]
body = "\n".join(lines)


def block(start, occurrence=-1):
    """The text between `start` and the matching closing brace of the first `{` after it."""
    positions = [m.start() for m in re.finditer(re.escape(start), body)]
    if not positions:
        raise SystemExit("not found: " + start)
    i = body.index("{", positions[occurrence])
    depth = 0
    for j in range(i, len(body)):
        if body[j] == "{":
            depth += 1
        elif body[j] == "}":
            depth -= 1
            if depth == 0:
                return body[i + 1:j]
    raise SystemExit("unterminated: " + start)


def numbers(chunk):
    chunk = re.sub(r"//[^\n]*", "", chunk)
    return [float(x) for x in re.findall(r"[-+]?\d+\.?\d*(?:e[-+]?\d+)?", chunk)]


def ints(chunk):
    return [int(v) for v in numbers(chunk)]


def fixed(values, precision):
    return [int(math.floor(v * (1 << precision) + 0.5)) for v in values]


def expect(name, values, count):
    if len(values) != count:
        raise SystemExit("%s: %d values, expected %d" % (name, len(values), count))
    return values


def swift_ints(name, doc, values, kind="Int32", per_line=16):
    rows = [", ".join(str(v) for v in values[i:i + per_line]) for i in range(0, len(values), per_line)]
    return "  /// %s\n  static let %s: [%s] = [\n    %s,\n  ]\n" % (doc, name, kind, ",\n    ".join(rows), )


def swift_floats(name, doc, values, per_line=8):
    rows = [", ".join(repr(float(v)) for v in values[i:i + per_line]) for i in range(0, len(values), per_line)]
    return "  /// %s\n  static let %s: [Float] = [\n    %s,\n  ]\n" % (doc, name, ",\n    ".join(rows))


def swift_b64(name, doc, fmt, kind, values):
    data = base64.b64encode(struct.pack("<%d%s" % (len(values), fmt), *values)).decode()
    return '  /// %s\n  static let %s: [%s] = decode("%s")\n' % (doc, name, kind, data)


out = []

# 5.2.2.1 / 7.8.11.14: scale factors (Q15), channel layouts.
scale = expect("scale", ints(block("const uint unScaleFactorsTable[] =")), 61)
layouts = numbers(body[body.rindex("Table 7-27: unChMask_Index_Table"):body.rindex("7.8.11.14.2 m_uint32ChActivityMask")])
masks = [int(x, 16) for x in re.findall(r"0x[0-9A-Fa-f]{8}",
                                        body[body.rindex("Table 7-27: unChMask_Index_Table"):
                                             body.rindex("7.8.11.14.2 m_uint32ChActivityMask")])]
expect("layout masks", masks, 14)
per_bit = expect("channels per bit", ints(block("const uchar ucNumChPerChMaskBit_Table[] =")), 20)
lam = expect("lambda", numbers(block("float m_rExpWinLambdaTable[32] =")), 32)
# 5.2.2.2 / 5.2.2.4 to 5.2.2.6 and Table 7-15: loudness and DRC parameters.
loudness = expect("loudness", numbers(block("const float rLongTermLoudnessMeasure_Table[] =")), 64)
attack = expect("attack", numbers(block("const float rDRCFastAttackTable[] =")), 64)
# Print error: the fast attack table rises monotonically ... 17, 18, "9", 20, 21 ...; entry 57 is 19.
if attack[57] == 9.0 and attack[56] == 18.0 and attack[58] == 20.0:
    attack[57] = 19.0
if any(b < a for a, b in zip(attack, attack[1:])):
    raise SystemExit("fast attack table is not monotonic")
release = expect("release", numbers(block("const float rDRCFastReleaseTable[] =")), 64)
threshold = expect("threshold", numbers(block("const float rDRCSlow2FastThrshld_Table[] =")), 64)
drc_alphabets = [expect(n, numbers(block("const float " + n + "[%d] =" % c)), c) for n, c in [
    ("rDrcDwnwCurveNullEnd_Table", 7), ("rDrcDwnwCurveRatio1_Table", 3), ("rDrcDwnwCurveRatio2_Table", 4),
    ("rDrcDwnwCurveKnee_Table", 3), ("rDrcUpwCurveNullEnd_Table", 5), ("rDrcUpwCurveRatio1_Table", 3),
    ("rDrcUpwCurveKnee_Table", 6)]]

# 8.4.1: 2^(i/128) in Q9.
exponential = expect("exponential", ints(block("const uint EXPONENTIAL_TABLE[] =")), 128)

# 9.9.13.10: allocation slopes (BAFP, Q10).
bafactor = fixed(expect("BAFACTOR", numbers(block("const BAFP BAFACTOR[21] =")), 21), 10)


def bands(name):
    v = numbers(block("const BandsConfig " + name + " ="))
    expect(name, v, 3 + 23 + 22 * 6)
    count, largest, narrow = int(v[0]), int(v[1]), int(v[2])
    v = v[3:]
    boundaries = [int(x) for x in v[:23]]; v = v[23:]
    sizes = [int(x) for x in v[:22]]; v = v[22:]
    printed_logs = v[:22]; v = v[22:]
    offsets = v[:22]; v = v[22:]
    amax = [int(x) for x in v[:22]]; v = v[22:]
    amin = [int(x) for x in v[:22]]; v = v[22:]
    refine = v[:22]
    for i in range(22):
        if boundaries[i + 1] - boundaries[i] != sizes[i]:
            raise SystemExit("%s: band %d size mismatch" % (name, i))
    logs = [int(round(math.log2(s) * 16)) for s in sizes]
    differs = [i for i in range(22) if logs[i] != int(round(printed_logs[i] * 16))]
    return dict(narrow=narrow, boundaries=boundaries, sizes=sizes, logs=logs, offsets=fixed(offsets, 10),
                amax=amax, amin=amin, refine=fixed(refine, 10), differs=differs)


b48 = bands("BANDS_CONFIG_48KHZ")
b44 = bands("BANDS_CONFIG_44P1KHZ")
if b48["differs"]:
    raise SystemExit("48 kHz log_band_size does not follow log2(bandsize): %s" % b48["differs"])

# 10.3.1: long term synthesis filters.
lts = expect("LTS", numbers(block("float LTS_FILTER_CODEBOOK[29[3] =")), 87)

# 10.4.2: lognorm Golomb parameters, by [predictive=0 / sync=1][long=0 / short=1][band].
golomb_names = re.findall(r"&golomb_params_(\d+)_(\d+)_(\d+)", block("const GolombCodeParams LOGNORM_GOLOMBS_PARAMS"))
expect("golomb", golomb_names, 88)
golomb = [int(x) for triple in golomb_names for x in triple]

f_pred = fixed(expect("F", numbers(block("const LNFP F_PREDICTOR_TABLE[NUM_PRED_SETS][NUM_ACE_BANDS] =")), 44), 10)
b_pred = fixed(expect("B", numbers(block("const LNFP B_PREDICTOR_TABLE[NUM_PRED_SETS][NUM_ACE_BANDS] =")), 44), 10)
boost = fixed(expect("boost", numbers(block("LNFP LOGNORM_REFINEMENT_BOOST_TABLE[NUM_ACE_BANDS] =")), 22), 10)

# 10.7: vector quantizer.
max_bits = expect("MAX_BITS_FOR_N", ints(block("const uint MAX_BITS_FOR_N[MAX_BAND_SIZE - 1] =")), 207)
max_k = expect("MAX_K_FOR_N", ints(block("const uint MAX_K_FOR_N[MAX_BAND_SIZE] =")), 208)
k_est = ints(block("const uint K_ESTIMATION_COEFFICIENTS[] ="))
if len(k_est) % 2 or len(k_est) // 2 < 200:
    raise SystemExit("K estimation: %d values" % len(k_est))
beta_rows = []
beta_chunk = block("int BETA_DEQUANT_TABLE[MAX_QUANT_LEVEL/2][MAX_QUANT_LEVEL+1] =")
for m in re.finditer(r"\{\s*//\s*quantization_level=\s*(\d+)([^}]*)\}", beta_chunk):
    q = int(m.group(1))
    row = ints(m.group(2))
    if len(row) != q // 2 + 1:
        raise SystemExit("beta row %d: %d values" % (q, len(row)))
    beta_rows.append(row)
expect("beta rows", beta_rows, 128)
beta = [v for row in beta_rows for v in row]

# 10.8.1: LFE interpolation filter (first half printed; the filter is symmetric).
half = expect("interpolation", numbers(block("const float INTERPOLATION_FILTER_TABLE[512] =")), 512)
interp = half + half[::-1]


def band_config(name, doc, b):
    return ("  /// %s\n  static let %s = DtsUhdBands(\n    narrowBands: %d,\n    boundaries: %s,\n    sizes: %s,\n"
            "    logSizes: %s,\n    lognormOffsets: %s,\n    allocMax: %s,\n    allocMin: %s,\n    refinementDelta: %s)\n"
            % (doc, name, b["narrow"], b["boundaries"], b["sizes"], b["logs"], b["offsets"], b["amax"], b["amin"],
               b["refine"]))


out.append("""// OWNER: NAT-05
// GENERATED by tool/native_codecs/gen_dts_uhd_tables.py — do not edit by hand.
//
// The tables of Dovo's own DTS-UHD decoder, parsed from ETSI TS 103 491 V1.2.1: metadata scale
// factors and channel layouts (clauses 5 and 7) and the ACE codec tables (clause 10). Fixed-point
// values are the raw data of the standard's FixedPoint types (LNFP / BAFP Q10, LBFP Q4).
// log_band_size is round(log2(bandsize) · 16) for both rates (the printed 44.1 kHz row is shifted
// against its band sizes at bands %s); the interpolation filter is the printed half, mirrored.

import Foundation


/// One sampling rate's band configuration (Table 10-3).
struct DtsUhdBands {
  let narrowBands: Int
  let boundaries: [Int]
  let sizes: [Int]
  /// log2 of the band size, LBFP (Q4).
  let logSizes: [Int]
  /// Lognorm offsets, LNFP (Q10).
  let lognormOffsets: [Int]
  let allocMax: [Int]
  let allocMin: [Int]
  /// Refinement deltas, LNFP (Q10).
  let refinementDelta: [Int]
}

enum DtsUhdTables {""" % b44["differs"])
out.append(swift_ints("scaleFactors", "5.2.2.1: scale factors (Q15), by 6-bit index.", scale))
out.append(swift_ints("layoutMasks", "Table 7-27: channel activity masks by layout index 0–13.", masks, "UInt32", 7))
out.append(swift_ints("channelsPerMaskBit", "Table 7-29: speakers per channel activity mask bit.", per_bit, "Int"))
out.append(swift_floats("expWindowLambda", "5.2.2.7: exponential window smoothing lambda.", lam))
out.append(swift_floats("longTermLoudness", "5.2.2.2: long term loudness measure (dB), by 6-bit index.", loudness))
out.append(swift_floats("drcFastAttack", "5.2.2.4: DRC fast attack smoothing constant, by 6-bit index (entry 57 "
                        "printed as 9, corrected to 19).", attack))
out.append(swift_floats("drcFastRelease", "5.2.2.5: DRC fast release smoothing constant, by 6-bit index.", release))
out.append(swift_floats("drcSlowToFast", "5.2.2.6: DRC slow to fast threshold (power), by 6-bit index.", threshold))
out.append(swift_floats("drcCurveAlphabets", "Table 7-15: DRC curve parameter alphabets, concatenated in code order "
                        "(down null end, ratio 1, ratio 2, knee; up null end, ratio, knee).",
                        [v for a in drc_alphabets for v in a]))
out.append(swift_ints("drcCurveAlphabetSizes", "Table 7-15: sizes of the DRC curve parameter alphabets.",
                      [len(a) for a in drc_alphabets], "Int"))
out.append(swift_ints("exponential", "8.4.1: 2^(i/128) in Q9.", exponential, "Int"))
out.append(swift_ints("allocationSlope", "Table 9-62: BAFACTOR (Q10), by allocation model parameter.", bafactor, "Int"))
out.append(band_config("bands48", "Table 10-4: 48 kHz.", b48))
out.append(band_config("bands44", "Table 10-5: 44.1 kHz.", b44))
out.append(swift_floats("ltsCodebook", "Table 10-6: long term synthesis filters, 29 × 3.", lts, 6))
out.append(swift_ints("lognormGolomb", "Table 10-8: (alpha, k, limit) by [sync][short][band].", golomb, "Int", 12))
out.append(swift_ints("forwardPredictor", "Table 10-9: frame prediction (Q10), by [sync][band].", f_pred, "Int", 11))
out.append(swift_ints("bandPredictor", "Table 10-10: band prediction (Q10), by [sync][band].", b_pred, "Int", 11))
out.append(swift_ints("refinementBoost", "Table 10-11: lognorm refinement boost (Q10).", boost, "Int", 11))
out.append(swift_ints("maxBitsForN", "Table 10-16: maximum bits by N − 2.", max_bits, "Int"))
out.append(swift_ints("maxKForN", "Table 10-17: maximum K by N − 1.", max_k, "Int"))
out.append(swift_ints("kEstimation", "Table 10-18: K estimation (c0, c1) by N − 2.", k_est, "Int"))
out.append(swift_b64("betaDequant", "Table 10-19: beta (Q11); row q/2 − 1 holds q/2 + 1 entries.", "h", "Int16", beta))
out.append(swift_b64("lfeInterpolation", "Table 10-20: LFE interpolation filter, 1 024 taps.", "f", "Float", interp))
out.append("""  private static func decode<T>(_ base64: String) -> [T] {
    guard let data = Data(base64Encoded: base64) else { return [] }
    return data.withUnsafeBytes { raw in
      (0..<(data.count / MemoryLayout<T>.size)).map { raw.loadUnaligned(fromByteOffset: $0 * MemoryLayout<T>.size, as: T.self) }
    }
  }
}
""")
open(engine_file(out_dir, "DtsUhdTables.swift"), "w").write("\n".join(out))
print("DtsUhdTables.swift written: K pairs", len(k_est) // 2, "beta", len(beta), "44.1 log rows corrected", b44["differs"])
