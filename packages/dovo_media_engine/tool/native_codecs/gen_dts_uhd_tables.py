# Writes the tables of Dovo's own DTS-UHD decoder: core/dovo_core/src/decoders/audio/dts/uhd_tables.rs.
#
# Every table is parsed from the ETSI TS 103 491 V1.2.1 text (`pdftotext -layout`); nothing is
# typed by hand. Fixed-point tables are converted the way the standard's FixedPoint class does it
# (floor(value * 2^precision + 0.5)): LNFP / BAFP Q10, LBFP Q4. Corrections and derivations:
# - log_band_size is round(log2(bandsize) * 16) / 16. The printed 48 kHz row is exactly that; the
#   printed 44.1 kHz row is shifted against its own band sizes (a print error).
# - The DRC fast attack table prints entry 57 as 9; the table rises monotonically, so it is 19.
# - The interpolation filter is printed as its first half (512 of 1 024 symmetric taps); the
#   taps are stored as single-precision floats.
#
#   python3 -I gen_dts_uhd_tables.py spec.txt ../../core/dovo_core/src/decoders/audio/dts/uhd_tables.rs
import math
import re
import struct
import sys

spec_path, out_path = sys.argv[1:3]
text = open(spec_path, encoding="utf-8").read()
# Page headers and footers are not table content.
lines = [l for l in text.split("\n") if "ETSI" not in l and l.strip() not in ("Syntax", "Syntax  Reference")]
body = "\n".join(lines)


def block(start):
    """The text between the last `start` and the matching closing brace of the first `{` after it."""
    if start not in body:
        raise SystemExit("not found: " + start)
    i = body.index("{", body.rindex(start))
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


# 5.2.2.1 / 7.8.11.14: scale factors (Q15), channel layouts.
scale = expect("scale", ints(block("const uint unScaleFactorsTable[] =")), 61)
masks = [int(x, 16) for x in re.findall(r"0x[0-9A-Fa-f]{8}", body[body.rindex("Table 7-27: unChMask_Index_Table"):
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


def rust_array(name, kind, values, per_line=16, text=str, static=False):
    rows = ["    " + ", ".join(text(v) for v in values[i:i + per_line]) + ",\n" for i in range(0, len(values), per_line)]
    return "pub %s %s: [%s; %d] = [\n%s];\n" % ("static" if static else "const", name, kind, len(values), "".join(rows))


def rust_floats(name, values):
    return rust_array(name, "f32", values, 8, lambda v: repr(float(v)))


def band_config(name, b):
    return ("pub const %s: DtsUhdBands = DtsUhdBands {\n    narrow_bands: %d,\n    boundaries: %s,\n    sizes: %s,\n"
            "    log_sizes: %s,\n    lognorm_offsets: %s,\n    alloc_max: %s,\n    alloc_min: %s,\n"
            "    refinement_delta: %s,\n};\n"
            % (name, b["narrow"], b["boundaries"], b["sizes"], b["logs"], b["offsets"], b["amax"], b["amin"],
               b["refine"]))


# The filter taps as single-precision floats.
interp = [struct.unpack("<f", struct.pack("<f", v))[0] for v in interp]
out = ["""//! Tables for DTS-UHD metadata and ACE decoder.
//! Generated by tool/native_codecs/gen_dts_uhd_tables.py; do not edit.

#[derive(Clone, Copy)]
pub struct DtsUhdBands {
    pub narrow_bands: usize,
    pub boundaries: [usize; 23],
    pub sizes: [usize; 22],
    pub log_sizes: [i32; 22],
    pub lognorm_offsets: [i32; 22],
    pub alloc_max: [i32; 22],
    pub alloc_min: [i32; 22],
    pub refinement_delta: [i32; 22],
}
""",
       band_config("BANDS_48", b48),
       band_config("BANDS_44", b44),
       rust_array("SCALE_FACTORS", "i32", scale),
       rust_array("LAYOUT_MASKS", "u32", masks),
       rust_array("CHANNELS_PER_MASK_BIT", "i32", per_bit),
       rust_floats("EXP_WINDOW_LAMBDA", lam),
       rust_floats("LONG_TERM_LOUDNESS", loudness),
       rust_floats("DRC_FAST_ATTACK", attack),
       rust_floats("DRC_FAST_RELEASE", release),
       rust_floats("DRC_SLOW_TO_FAST", threshold),
       rust_floats("DRC_CURVE_ALPHABETS", [v for a in drc_alphabets for v in a]),
       rust_array("DRC_CURVE_ALPHABET_SIZES", "usize", [len(a) for a in drc_alphabets]),
       rust_array("EXPONENTIAL", "i32", exponential),
       rust_array("ALLOCATION_SLOPE", "i32", bafactor),
       rust_floats("LTS_CODEBOOK", lts),
       rust_array("LOGNORM_GOLOMB", "i32", golomb),
       rust_array("FORWARD_PREDICTOR", "i32", f_pred),
       rust_array("BAND_PREDICTOR", "i32", b_pred),
       rust_array("REFINEMENT_BOOST", "i32", boost),
       rust_array("MAX_BITS_FOR_N", "usize", max_bits),
       rust_array("MAX_K_FOR_N", "usize", max_k),
       rust_array("K_ESTIMATION", "i32", k_est),
       rust_array("BETA_DEQUANT", "i16", beta, static=True),
       rust_floats("LFE_INTERPOLATION", interp)]
open(out_path, "w").write("\n".join(out) + "\n")
print("uhd_tables.rs written: K pairs", len(k_est) // 2, "beta", len(beta), "44.1 log rows corrected", b44["differs"])
