# Generates the normative number tables of Dovo's own Opus decoder (RFC 6716 with the RFC 8251
# updates; docs/v1.2/player/NATIVE_ENGINE.md, step 3): apple/OpusTables.swift.
#
# The tables are the ones the RFC's normative reference source defines (its SILK codebooks and
# inverse CDFs, the CELT band layout, allocation and probability tables, the 48 kHz mode's window,
# transform twiddles and pulse cache). They are read from that source's release tarball (unpacked)
# and written as Swift arrays under Dovo's own names; they are credited on the app's Licences screen.
# Everything else (the decoders themselves) is Dovo's own code.
#
#   python3 -I gen_opus_tables.py <unpacked release source folder> ../../apple
import os
import re
import sys

def engine_file(root, name):
    """Where the engine keeps [name] under the source root [root] (its domain folder), or [root]."""
    import glob as _glob, os as _os
    hits = _glob.glob(_os.path.join(root, "**", name), recursive=True)
    return hits[0] if hits else _os.path.join(root, name)


src, out_dir = sys.argv[1:3]


def read(*parts):
    with open(os.path.join(src, *parts), encoding="utf-8") as f:
        text = f.read()
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    return re.sub(r"//[^\n]*", " ", text)


SOURCES = {}


def source(path):
    if path not in SOURCES:
        SOURCES[path] = read(*path.split("/"))
    return SOURCES[path]


DEFINES = dict(re.findall(r"#define\s+(\w+)\s+(-?\d+)\b", read("silk", "define.h")))


def numbers(body):
    values = []
    for token in re.split(r"[,{}]", body):
        token = DEFINES.get(token.strip(), token.strip())
        if not token:
            continue
        expr = token.rstrip("fF")
        if not re.fullmatch(r"[-+0-9.eE() *x/]+", expr):
            raise ValueError(f"unexpected token {token!r}")
        values.append(eval(expr, {"__builtins__": {}}))  # digits and operators only (checked above)
    return values


def table(path, name):
    text = source(path)
    m = re.search(r"\b" + re.escape(name) + r"\s*(\[[^=]*\])?\s*=\s*\{", text)
    if not m:
        raise KeyError(f"{name} not in {path}")
    depth, i = 1, m.end()
    while depth:
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        i += 1
    return numbers(text[m.end():i - 1])


def fmt(v, kind):
    if kind == "Float":
        s = repr(float(v))
        return s
    return str(int(v))


def array(name, values, kind, doc, per_line=16):
    if kind == "Float":
        per_line = 6
    rows = [", ".join(fmt(v, kind) for v in values[i:i + per_line]) for i in range(0, len(values), per_line)]
    body = "".join(f"    {r},\n" for r in rows)
    return f"  /// {doc}\n  static let {name}: [{kind}] = [\n{body}  ]\n"


S = "silk/"
C = "celt/"
parts = []


def add(name, path, cname, kind, doc, expect=None, transform=None):
    values = table(path, cname)
    if transform:
        values = transform(values)
    if expect is not None and len(values) != expect:
        raise ValueError(f"{cname}: {len(values)} values, expected {expect}")
    parts.append(array(name, values, kind, doc))


# SILK: side information.
add("silkTypeOffsetVad", S + "tables_other.c", "silk_type_offset_VAD_iCDF", "UInt8", "Signal type and quantiser offset, active frames (inverse CDF).", 4)
add("silkTypeOffsetNoVad", S + "tables_other.c", "silk_type_offset_no_VAD_iCDF", "UInt8", "Signal type and quantiser offset, inactive frames.", 2)
add("silkGainMsb", S + "tables_gain.c", "silk_gain_iCDF", "UInt8", "First-subframe gain, top 3 bits, per signal type (3 × 8).", 24)
add("silkDeltaGain", S + "tables_gain.c", "silk_delta_gain_iCDF", "UInt8", "Gain deltas.", 41)
add("silkUniform3", S + "tables_other.c", "silk_uniform3_iCDF", "UInt8", "Uniform over 3.", 3)
add("silkUniform4", S + "tables_other.c", "silk_uniform4_iCDF", "UInt8", "Uniform over 4.", 4)
add("silkUniform5", S + "tables_other.c", "silk_uniform5_iCDF", "UInt8", "Uniform over 5.", 5)
add("silkUniform6", S + "tables_other.c", "silk_uniform6_iCDF", "UInt8", "Uniform over 6.", 6)
add("silkUniform8", S + "tables_other.c", "silk_uniform8_iCDF", "UInt8", "Uniform over 8.", 8)
add("silkLbrrFlags2", S + "tables_other.c", "silk_LBRR_flags_2_iCDF", "UInt8", "Redundancy flags of a 40 ms packet.", 3)
add("silkLbrrFlags3", S + "tables_other.c", "silk_LBRR_flags_3_iCDF", "UInt8", "Redundancy flags of a 60 ms packet.", 7)
add("silkQuantOffsets", S + "tables_other.c", "silk_Quantization_Offsets_Q10", "Int32", "Excitation quantiser offsets, Q10 (signal type / 2, offset type).", 4)
add("silkLtpScales", S + "tables_other.c", "silk_LTPScales_table_Q14", "Int32", "Long-term prediction scaling, Q14.", 3)
add("silkLtpScaleIcdf", S + "tables_other.c", "silk_LTPscale_iCDF", "UInt8", "Long-term prediction scaling index.", 3)
add("silkInterpolation", S + "tables_other.c", "silk_NLSF_interpolation_factor_iCDF", "UInt8", "LSF interpolation factor.", 5)
add("silkNlsfExtension", S + "tables_other.c", "silk_NLSF_EXT_iCDF", "UInt8", "LSF residual extension.", 7)
add("silkStereoQuant", S + "tables_other.c", "silk_stereo_pred_quant_Q13", "Int32", "Stereo predictor levels, Q13.", 16)
add("silkStereoJoint", S + "tables_other.c", "silk_stereo_pred_joint_iCDF", "UInt8", "Stereo predictor, joint index.", 25)
add("silkStereoMidOnly", S + "tables_other.c", "silk_stereo_only_code_mid_iCDF", "UInt8", "Mid-only flag.", 2)
add("silkLsbIcdf", S + "tables_other.c", "silk_lsb_iCDF", "UInt8", "Excitation low bits.", 2)

# SILK: LSF codebooks (narrow/medium band: order 10; wide band: order 16).
for tag, cb1, wght, icdf, sel, cb2, pred, dmin, order in (
        ("Nb", "silk_NLSF_CB1_NB_MB_Q8", "silk_NLSF_CB1_Wght_Q9", "silk_NLSF_CB1_iCDF_NB_MB", "silk_NLSF_CB2_SELECT_NB_MB",
         "silk_NLSF_CB2_iCDF_NB_MB", "silk_NLSF_PRED_NB_MB_Q8", "silk_NLSF_DELTA_MIN_NB_MB_Q15", 10),
        ("Wb", "silk_NLSF_CB1_WB_Q8", "silk_NLSF_CB1_WB_Wght_Q9", "silk_NLSF_CB1_iCDF_WB", "silk_NLSF_CB2_SELECT_WB",
         "silk_NLSF_CB2_iCDF_WB", "silk_NLSF_PRED_WB_Q8", "silk_NLSF_DELTA_MIN_WB_Q15", 16)):
    path = S + ("tables_NLSF_CB_NB_MB.c" if tag == "Nb" else "tables_NLSF_CB_WB.c")
    add(f"silkLsf{tag}Stage1", path, cb1, "Int32", f"LSF first-stage vectors, Q8 (32 × {order}).", 32 * order)
    add(f"silkLsf{tag}Weights", path, wght, "Int32", f"LSF first-stage weights, Q9 (32 × {order}).", 32 * order)
    add(f"silkLsf{tag}Stage1Icdf", path, icdf, "UInt8", "LSF first-stage index, per voiced / unvoiced (2 × 32).", 64)
    add(f"silkLsf{tag}Select", path, sel, "UInt8", "LSF second-stage table and predictor selectors.", 32 * order // 2)
    add(f"silkLsf{tag}Stage2Icdf", path, cb2, "UInt8", "LSF second-stage residuals (8 tables of 9).", 72)
    add(f"silkLsf{tag}Predictor", path, pred, "Int32", "LSF backward predictors, Q8.", 2 * (order - 1))
    add(f"silkLsf{tag}MinSpacing", path, dmin, "Int32", "Minimum LSF spacing, Q15.", order + 1)
add("silkLsfCosine", S + "table_LSF_cos.c", "silk_LSFCosTab_FIX_Q12", "Int32", "2·cos(π·x) at 129 points, Q12.", 129)

# SILK: pitch and long-term prediction.
add("silkPitchLagHigh", S + "tables_pitch_lag.c", "silk_pitch_lag_iCDF", "UInt8", "Absolute pitch lag, high part.", 32)
add("silkPitchDelta", S + "tables_pitch_lag.c", "silk_pitch_delta_iCDF", "UInt8", "Relative pitch lag.", 21)
add("silkContourWide20", S + "tables_pitch_lag.c", "silk_pitch_contour_iCDF", "UInt8", "Pitch contour, 20 ms, 12 / 16 kHz.", 34)
add("silkContourNarrow20", S + "tables_pitch_lag.c", "silk_pitch_contour_NB_iCDF", "UInt8", "Pitch contour, 20 ms, 8 kHz.", 11)
add("silkContourWide10", S + "tables_pitch_lag.c", "silk_pitch_contour_10_ms_iCDF", "UInt8", "Pitch contour, 10 ms, 12 / 16 kHz.", 12)
add("silkContourNarrow10", S + "tables_pitch_lag.c", "silk_pitch_contour_10_ms_NB_iCDF", "UInt8", "Pitch contour, 10 ms, 8 kHz.", 3)
add("silkLagsNarrow20", S + "pitch_est_tables.c", "silk_CB_lags_stage2", "Int32", "Pitch contour offsets, 20 ms, 8 kHz (4 × 11).", 44)
add("silkLagsNarrow10", S + "pitch_est_tables.c", "silk_CB_lags_stage2_10_ms", "Int32", "Pitch contour offsets, 10 ms, 8 kHz (2 × 3).", 6)
add("silkLagsWide20", S + "pitch_est_tables.c", "silk_CB_lags_stage3", "Int32", "Pitch contour offsets, 20 ms (4 × 34).", 136)
add("silkLagsWide10", S + "pitch_est_tables.c", "silk_CB_lags_stage3_10_ms", "Int32", "Pitch contour offsets, 10 ms (2 × 12).", 24)
add("silkLtpPeriodicity", S + "tables_LTP.c", "silk_LTP_per_index_iCDF", "UInt8", "Periodicity index.", 3)
for k, n in ((0, 8), (1, 16), (2, 32)):
    add(f"silkLtpGain{k}", S + "tables_LTP.c", f"silk_LTP_gain_iCDF_{k}", "UInt8", f"LTP filter index, codebook {k}.", n)
    add(f"silkLtpFilters{k}", S + "tables_LTP.c", f"silk_LTP_gain_vq_{k}", "Int32", f"LTP filters, codebook {k}, Q7 ({n} × 5).", 5 * n)

# SILK: excitation.
add("silkRateLevels", S + "tables_pulses_per_block.c", "silk_rate_levels_iCDF", "UInt8", "Rate level, per unvoiced / voiced (2 × 9).", 18)
add("silkPulseCounts", S + "tables_pulses_per_block.c", "silk_pulses_per_block_iCDF", "UInt8", "Pulses per 16-sample block, per rate level (10 × 18).", 180)
for k in range(4):
    add(f"silkShell{k}", S + "tables_pulses_per_block.c", f"silk_shell_code_table{k}", "UInt8", f"Pulse split tables, level {k}.", 152)
add("silkShellOffsets", S + "tables_pulses_per_block.c", "silk_shell_code_table_offsets", "Int32", "Start of each pulse count's split table.", 17)
add("silkSigns", S + "tables_pulses_per_block.c", "silk_sign_iCDF", "UInt8", "Excitation signs (6 × 7).", 42)

# SILK: resampler to 48 kHz.
add("silkUpsampleFir", S + "resampler_rom.c", "silk_resampler_frac_FIR_12", "Int32", "Fractional interpolation filter (12 phases × 4 taps, symmetric).", 48)
add("silkAllpassEven", S + "resampler_rom.h", "silk_resampler_up2_hq_0", "Int32", "Two-times upsampler, even all-pass coefficients.", 3)
add("silkAllpassOdd", S + "resampler_rom.h", "silk_resampler_up2_hq_1", "Int32", "Two-times upsampler, odd all-pass coefficients.", 3)

# CELT.
add("celtBands", C + "modes.c", "eband5ms", "Int32", "Band edges in 2.5 ms bins (21 bands).", 22)
add("celtAllocation", C + "modes.c", "band_allocation", "Int32", "Static allocation vectors, 1/32 bit per sample (11 × 21).", 231)
add("celtLogN", C + "static_modes_float.h", "logN400", "Int32", "log2 of each band's width, Q3.", 21)
add("celtCacheIndex", C + "static_modes_float.h", "cache_index50", "Int32", "Pulse cache start per (LM + 1, band).", 105)
add("celtCacheBits", C + "static_modes_float.h", "cache_bits50", "UInt8", "Pulse cache: bits for each pulse count.", 392)
add("celtCacheCaps", C + "static_modes_float.h", "cache_caps50", "UInt8", "Band capacities per (LM, channels, band).", 168)
add("celtEnergyModel", C + "quant_bands.c", "e_prob_model", "Int32", "Coarse energy Laplace models: per LM, inter / intra, band pairs of (p0, decay).", 336)
add("celtMeans", C + "quant_bands.c", "eMeans", "Float", "Mean band energies (log2 units; the source's Q4 values / 16).", 25,
    transform=lambda v: [x / 16 for x in v])
add("celtTfSelect", C + "celt.c", "tf_select_table", "Int32", "Time-frequency resolution changes (4 × 8).", 32)
add("celtWindow", C + "static_modes_float.h", "window120", "Float", "Overlap window (120 samples).", 120)
add("celtFftTwiddles", C + "static_modes_float.h", "fft_twiddles48000_960", "Float", "FFT twiddles of the 480-point transform (re, im pairs).", 960)
add("celtMdctTwiddles", C + "static_modes_float.h", "mdct_twiddles960", "Float", "Inverse MDCT rotations, all four sizes.", 1800)
for n in (480, 240, 120, 60):
    add(f"celtBitReverse{n}", C + "static_modes_float.h", f"fft_bitrev{n}", "Int32", f"FFT input order, {n} points.", n)

header = """// OWNER: NAT-09
//
// Generated by tool/native_codecs/gen_opus_tables.py: the normative number tables of Dovo's own Opus
// decoder (RFC 6716, RFC 8251). Do not edit by hand.

enum OpusTables {
"""
with open(engine_file(out_dir, "OpusTables.swift"), "w", encoding="utf-8") as f:
    f.write(header + "\n".join(parts) + "}\n")
print(f"wrote {len(parts)} tables")
