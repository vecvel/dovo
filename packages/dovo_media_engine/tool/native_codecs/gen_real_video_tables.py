# Generates the tables of Dovo's own RealVideo 1.0–4.0 decoders (docs/v1.2/player/NATIVE_ENGINE.md,
# RealMedia): core/dovo_core/src/decoders/video/real/tables.rs.
#
# RealVideo 1.0 and 2.0 are H.263 with their own picture headers. Beside the baseline H.263 tables
# they use parts of H.263 version 2: the advanced intra coding table (Annex I), the B-picture
# macroblock types (Annex O), modified quantisation (Annex T), the deblocking filter strengths
# (Annex J) and the slice address lengths (Annex K); RealVideo 1.0 adds its own intra DC difference
# code, whose codes follow from the lengths in order.
#
# RealVideo 3.0 and 4.0 have no published specification; their numbers are the code lengths of the
# coded-block-pattern, coefficient-pattern and coefficient tables of every quantiser set, the
# quantiser and filter tables, the RealVideo 4.0 intra mode and macroblock type codes, the standard
# picture sizes and the deblocking dither. The length tables are byte strings of one letter per code
# length (a = 0: a symbol without a code, b = 1, ...); the codes follow from the lengths.
#
# The numbers come from two JSON files of plain numbers; they are listed on the app's Licences screen.
#
#   python3 -I gen_real_video_tables.py real-video12-tables.json real-video34-tables.json \
#       ../../core/dovo_core/src/decoders/video/real/tables.rs
import json
import sys

rv12_path, rv34_path, out_path = sys.argv[1:4]
t = json.load(open(rv12_path))
u = json.load(open(rv34_path))
items = []


def emit(name, kind, values, per_line):
    lines = [f"pub const {name}: &[{kind}] = &["]
    for i in range(0, len(values), per_line):
        lines.append("    " + ", ".join(str(v) for v in values[i:i + per_line]) + ",")
    items.append("\n".join(lines + ["];"]))


def emit_codes(name, codes, code_line=32, length_line=32):
    emit(name + "_CODES", "u32", [c for c, _ in codes], code_line)
    emit(name + "_LENGTHS", "u8", [n for _, n in codes], length_line)


def emit_lengths(name, values, count):
    # [count] tables of len(values) / count lengths each, one letter per length.
    assert all(0 <= v <= 25 for v in values) and len(values) % count == 0, name
    size = len(values) // count
    lines = [f"pub const {name}: &[&[u8]] = &["]
    for k in range(count):
        text = "".join(chr(97 + v) for v in values[k * size:(k + 1) * size])
        if len(text) <= 96:
            lines.append(f'    b"{text}",')
            continue
        lines.append("    concat!(")
        lines += [f'        "{text[i:i + 96]}",' for i in range(0, len(text), 96)]
        lines.append("    ).as_bytes(),")
    items.append("\n".join(lines + ["];"]))


# RealVideo 1.0 / 2.0: advanced intra coding (symbols 58… end a block; the last code is the escape).
assert len(t["aic_codes"]) == 103 and len(t["aic_run"]) == 102 and len(t["aic_level"]) == 102
emit_codes("RV12_INTRA", t["aic_codes"], 12, 24)
emit("RV12_INTRA_RUN", "u8", t["aic_run"], 32)
emit("RV12_INTRA_LEVEL", "u8", t["aic_level"], 32)
items.append("pub const RV12_INTRA_LAST_START: usize = 58;")
# B pictures: macroblock type and chroma pattern.
emit_codes("RV12_B_TYPE", t["b_type_codes"])
emit_codes("RV12_B_CHROMA", t["b_cbpc_codes"])
# Quantisers: modified step (bit 0 / 1, by quantiser), chroma quantiser; deblocking strength.
emit("RV12_MODIFIED_QUANT_DOWN", "u8", t["modified_quant"][:32], 32)
emit("RV12_MODIFIED_QUANT_UP", "u8", t["modified_quant"][32:], 32)
emit("RV12_CHROMA_QUANT", "u8", t["chroma_qscale"], 32)
emit("RV12_FILTER_STRENGTH", "u8", t["loop_strength"], 32)
# Slice address width by picture size (macroblock count limits).
emit("RV12_ADDRESS_LIMIT", "u16", t["mba_max"], 32)
emit("RV12_ADDRESS_BITS", "u8", t["mba_length"], 32)


# RealVideo 1.0 intra DC differences (symbol mod 256): each run entry (first, extra) stands for the
# symbols first, first - 1, …, first - extra; chroma leaves out the last two runs.
def symbols(runs):
    return [(first - k) & 0xFF for first, extra in runs for k in range(extra + 1)]


def lengths(counts):
    return [i + 2 for i, n in enumerate(counts) for _ in range(n)]


luma_symbols, chroma_symbols = symbols(t["dc_symbol_runs"]), symbols(t["dc_symbol_runs"][:-2])
luma, chroma = lengths(t["dc_luma_length_counts"]), lengths(t["dc_chroma_length_counts"])
assert len(luma) == len(luma_symbols) and len(chroma) == len(chroma_symbols)
emit("RV12_DC_LUMA_SYMBOLS", "u8", luma_symbols, 32)
emit("RV12_DC_LUMA_LENGTHS", "u8", luma, 32)
emit("RV12_DC_CHROMA_SYMBOLS", "u8", chroma_symbols, 32)
emit("RV12_DC_CHROMA_LENGTHS", "u8", chroma, 32)

# RealVideo 3.0 / 4.0: code lengths per quantiser set (intra sets: 5, inter sets: 7).
for key, name, count in [
    ("intra_cbppat", "INTRA_PATTERN", 10), ("intra_cbp", "INTRA_CBP", 40),
    ("intra_firstpat", "INTRA_FIRST", 20), ("intra_secondpat", "INTRA_SECOND", 10),
    ("intra_thirdpat", "INTRA_THIRD", 10), ("intra_coeff", "INTRA_COEFFICIENT", 5),
    ("inter_cbppat", "INTER_PATTERN", 7), ("inter_cbp", "INTER_CBP", 28),
    ("inter_firstpat", "INTER_FIRST", 14), ("inter_secondpat", "INTER_SECOND", 14),
    ("inter_thirdpat", "INTER_THIRD", 14), ("inter_coeff", "INTER_COEFFICIENT", 7),
]:
    emit_lengths(f"RV34_{name}_LENGTHS", u[key], count)

# Quantisers, RealVideo 3.0 intra modes and deblocking, RealVideo 4.0 picture sizes, intra modes
# ((symbol, length) in code order; 90 single-mode tables of nine pairs, every tenth unused),
# macroblock types ((type, length) in code order; type 255 is the quantiser escape) and deblocking.
for key, name, kind in [
    ("cbp_code", "RV34_CBP_CODE", "u8"), ("chroma_quant", "RV34_CHROMA_QUANT", "u8"),
    ("qscale", "RV34_QUANT_SCALE", "i32"), ("quant_to_vlc", "RV34_QUANT_TO_SET", "u8"),
    ("rv30_luma_dc_quant", "RV30_LUMA_DC_QUANT", "u8"), ("rv40_luma_dc_quant", "RV40_LUMA_DC_QUANT", "u8"),
    ("rv30_itype_code", "RV30_MODE_CODE", "u8"), ("rv30_itype_from_context", "RV30_MODE_FROM_CONTEXT", "u8"),
    ("rv30_filter_limit", "RV30_FILTER_LIMIT", "u8"),
    ("rv40_widths", "RV40_WIDTHS", "i32"), ("rv40_heights", "RV40_HEIGHTS", "i32"),
    ("rv40_aic_patterns", "RV40_MODE_PATTERNS", "i32"), ("rv40_aic_top", "RV40_TOP_MODES", "u8"),
    ("rv40_aic_mode2_syms", "RV40_PAIR_SYMBOLS", "u8"), ("rv40_aic_mode2_bits", "RV40_PAIR_LENGTHS", "u8"),
    ("rv40_aic_mode1", "RV40_SINGLE_MODES", "u8"),
    ("rv40_ptype", "RV40_P_TYPES", "u8"), ("rv40_ptype_context", "RV40_P_TYPE_CONTEXT", "u8"),
    ("rv40_btype", "RV40_B_TYPES", "u8"), ("rv40_btype_context", "RV40_B_TYPE_CONTEXT", "u8"),
    ("rv40_alpha", "RV40_ALPHA", "i32"), ("rv40_beta", "RV40_BETA", "i32"), ("rv40_clip", "RV40_CLIP", "i32"),
    ("rv40_dither_l", "RV40_DITHER_LEFT", "i32"), ("rv40_dither_r", "RV40_DITHER_RIGHT", "i32"),
    ("rv40_bias", "RV40_CHROMA_BIAS", "i32"),
]:
    emit(name, kind, u[key], 24)

header = [
    "//! Static code and quantisation tables for RealVideo 1.0–4.0 decoders.",
    "//! Generated by tool/native_codecs/gen_real_video_tables.py; do not edit.",
]
open(out_path, "w").write("\n".join(header) + "\n\n" + "\n\n".join(items) + "\n")
print(out_path, "written")
