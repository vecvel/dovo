# Generates the normative number tables of Dovo's own Opus decoder (RFC 6716 with the RFC 8251
# updates): core/dovo_core/src/decoders/audio/opus/tables.rs.
#
# The tables are the ones the RFC's normative reference source defines (its SILK codebooks and
# inverse CDFs, the CELT band layout, allocation and probability tables, the 48 kHz mode's window,
# transform twiddles and pulse cache). They are read from that source's release tarball (unpacked;
# release 1.5.2 reproduces the committed file) and written as Rust arrays under Dovo's own names;
# they are credited on the app's Licences screen. Everything else (the decoders themselves) is
# Dovo's own code.
#
#   python3 -I gen_opus_tables.py <unpacked release source folder> ../../core/dovo_core/src/decoders/audio/opus/tables.rs
import os
import re
import sys

src, out_path = sys.argv[1:3]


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


S = "silk/"
C = "celt/"
parts = []


def add(name, path, cname, kind, expect, transform=None):
    values = table(path, cname)
    if transform:
        values = transform(values)
    if len(values) != expect:
        raise ValueError(f"{cname}: {len(values)} values, expected {expect}")
    per_line, fmt, close = (6, lambda v: repr(float(v)), "];") if kind == "f32" else (16, lambda v: str(int(v)), "  ];")
    rows = "".join("    " + ", ".join(fmt(v) for v in values[i:i + per_line]) + ",\n"
                   for i in range(0, len(values), per_line))
    parts.append(f"pub const {name}: &[{kind}] = &[\n{rows}{close}\n")


# SILK: side information.
add("SILK_TYPE_OFFSET_VAD", S + "tables_other.c", "silk_type_offset_VAD_iCDF", "u8", 4)
add("SILK_TYPE_OFFSET_NO_VAD", S + "tables_other.c", "silk_type_offset_no_VAD_iCDF", "u8", 2)
add("SILK_GAIN_MSB", S + "tables_gain.c", "silk_gain_iCDF", "u8", 24)
add("SILK_DELTA_GAIN", S + "tables_gain.c", "silk_delta_gain_iCDF", "u8", 41)
for n in (3, 4, 5, 6, 8):
    add(f"SILK_UNIFORM_{n}", S + "tables_other.c", f"silk_uniform{n}_iCDF", "u8", n)
add("SILK_LBRR_FLAGS_2", S + "tables_other.c", "silk_LBRR_flags_2_iCDF", "u8", 3)
add("SILK_LBRR_FLAGS_3", S + "tables_other.c", "silk_LBRR_flags_3_iCDF", "u8", 7)
add("SILK_QUANT_OFFSETS", S + "tables_other.c", "silk_Quantization_Offsets_Q10", "i32", 4)
add("SILK_LTP_SCALES", S + "tables_other.c", "silk_LTPScales_table_Q14", "i32", 3)
add("SILK_LTP_SCALE_ICDF", S + "tables_other.c", "silk_LTPscale_iCDF", "u8", 3)
add("SILK_INTERPOLATION", S + "tables_other.c", "silk_NLSF_interpolation_factor_iCDF", "u8", 5)
add("SILK_NLSF_EXTENSION", S + "tables_other.c", "silk_NLSF_EXT_iCDF", "u8", 7)
add("SILK_STEREO_QUANT", S + "tables_other.c", "silk_stereo_pred_quant_Q13", "i32", 16)
add("SILK_STEREO_JOINT", S + "tables_other.c", "silk_stereo_pred_joint_iCDF", "u8", 25)
add("SILK_STEREO_MID_ONLY", S + "tables_other.c", "silk_stereo_only_code_mid_iCDF", "u8", 2)
add("SILK_LSB_ICDF", S + "tables_other.c", "silk_lsb_iCDF", "u8", 2)

# SILK: LSF codebooks (narrow/medium band: order 10; wide band: order 16).
for tag, src_tag, wght, order in (("NB", "NB_MB", "silk_NLSF_CB1_Wght_Q9", 10),
                                  ("WB", "WB", "silk_NLSF_CB1_WB_Wght_Q9", 16)):
    path = S + f"tables_NLSF_CB_{src_tag}.c"
    add(f"SILK_LSF_{tag}_STAGE_1", path, f"silk_NLSF_CB1_{src_tag}_Q8", "i32", 32 * order)
    add(f"SILK_LSF_{tag}_WEIGHTS", path, wght, "i32", 32 * order)
    add(f"SILK_LSF_{tag}_STAGE_1_ICDF", path, f"silk_NLSF_CB1_iCDF_{src_tag}", "u8", 64)
    add(f"SILK_LSF_{tag}_SELECT", path, f"silk_NLSF_CB2_SELECT_{src_tag}", "u8", 32 * order // 2)
    add(f"SILK_LSF_{tag}_STAGE_2_ICDF", path, f"silk_NLSF_CB2_iCDF_{src_tag}", "u8", 72)
    add(f"SILK_LSF_{tag}_PREDICTOR", path, f"silk_NLSF_PRED_{src_tag}_Q8", "i32", 2 * (order - 1))
    add(f"SILK_LSF_{tag}_MIN_SPACING", path, f"silk_NLSF_DELTA_MIN_{src_tag}_Q15", "i32", order + 1)
add("SILK_LSF_COSINE", S + "table_LSF_cos.c", "silk_LSFCosTab_FIX_Q12", "i32", 129)

# SILK: pitch and long-term prediction.
add("SILK_PITCH_LAG_HIGH", S + "tables_pitch_lag.c", "silk_pitch_lag_iCDF", "u8", 32)
add("SILK_PITCH_DELTA", S + "tables_pitch_lag.c", "silk_pitch_delta_iCDF", "u8", 21)
add("SILK_CONTOUR_WIDE_20", S + "tables_pitch_lag.c", "silk_pitch_contour_iCDF", "u8", 34)
add("SILK_CONTOUR_NARROW_20", S + "tables_pitch_lag.c", "silk_pitch_contour_NB_iCDF", "u8", 11)
add("SILK_CONTOUR_WIDE_10", S + "tables_pitch_lag.c", "silk_pitch_contour_10_ms_iCDF", "u8", 12)
add("SILK_CONTOUR_NARROW_10", S + "tables_pitch_lag.c", "silk_pitch_contour_10_ms_NB_iCDF", "u8", 3)
add("SILK_LAGS_NARROW_20", S + "pitch_est_tables.c", "silk_CB_lags_stage2", "i32", 44)
add("SILK_LAGS_NARROW_10", S + "pitch_est_tables.c", "silk_CB_lags_stage2_10_ms", "i32", 6)
add("SILK_LAGS_WIDE_20", S + "pitch_est_tables.c", "silk_CB_lags_stage3", "i32", 136)
add("SILK_LAGS_WIDE_10", S + "pitch_est_tables.c", "silk_CB_lags_stage3_10_ms", "i32", 24)
add("SILK_LTP_PERIODICITY", S + "tables_LTP.c", "silk_LTP_per_index_iCDF", "u8", 3)
for k, n in ((0, 8), (1, 16), (2, 32)):
    add(f"SILK_LTP_GAIN_{k}", S + "tables_LTP.c", f"silk_LTP_gain_iCDF_{k}", "u8", n)
    add(f"SILK_LTP_FILTERS_{k}", S + "tables_LTP.c", f"silk_LTP_gain_vq_{k}", "i32", 5 * n)

# SILK: excitation.
add("SILK_RATE_LEVELS", S + "tables_pulses_per_block.c", "silk_rate_levels_iCDF", "u8", 18)
add("SILK_PULSE_COUNTS", S + "tables_pulses_per_block.c", "silk_pulses_per_block_iCDF", "u8", 180)
for k in range(4):
    add(f"SILK_SHELL_{k}", S + "tables_pulses_per_block.c", f"silk_shell_code_table{k}", "u8", 152)
add("SILK_SHELL_OFFSETS", S + "tables_pulses_per_block.c", "silk_shell_code_table_offsets", "i32", 17)
add("SILK_SIGNS", S + "tables_pulses_per_block.c", "silk_sign_iCDF", "u8", 42)

# SILK: resampler to 48 kHz.
add("SILK_UPSAMPLE_FIR", S + "resampler_rom.c", "silk_resampler_frac_FIR_12", "i32", 48)
add("SILK_ALLPASS_EVEN", S + "resampler_rom.h", "silk_resampler_up2_hq_0", "i32", 3)
add("SILK_ALLPASS_ODD", S + "resampler_rom.h", "silk_resampler_up2_hq_1", "i32", 3)

# CELT.
add("CELT_BANDS", C + "modes.c", "eband5ms", "i32", 22)
add("CELT_ALLOCATION", C + "modes.c", "band_allocation", "i32", 231)
add("CELT_LOG_N", C + "static_modes_float.h", "logN400", "i32", 21)
add("CELT_CACHE_INDEX", C + "static_modes_float.h", "cache_index50", "i32", 105)
add("CELT_CACHE_BITS", C + "static_modes_float.h", "cache_bits50", "u8", 392)
add("CELT_CACHE_CAPS", C + "static_modes_float.h", "cache_caps50", "u8", 168)
add("CELT_ENERGY_MODEL", C + "quant_bands.c", "e_prob_model", "i32", 336)
# Mean band energies in log2 units (the source's Q4 values / 16).
add("CELT_MEANS", C + "quant_bands.c", "eMeans", "f32", 25, transform=lambda v: [x / 16 for x in v])
add("CELT_TF_SELECT", C + "celt.c", "tf_select_table", "i32", 32)
add("CELT_WINDOW", C + "static_modes_float.h", "window120", "f32", 120)
add("CELT_FFT_TWIDDLES", C + "static_modes_float.h", "fft_twiddles48000_960", "f32", 960)
add("CELT_MDCT_TWIDDLES", C + "static_modes_float.h", "mdct_twiddles960", "f32", 1800)
for n in (480, 240, 120, 60):
    add(f"CELT_BIT_REVERSE_{n}", C + "static_modes_float.h", f"fft_bitrev{n}", "i32", n)

header = """//! Normative Opus (RFC 6716 / RFC 8251) tables.
//! Generated by tool/native_codecs/gen_opus_tables.py; do not edit.
#![allow(clippy::approx_constant)]

"""
with open(out_path, "w", encoding="utf-8") as f:
    f.write(header + "".join(parts))
