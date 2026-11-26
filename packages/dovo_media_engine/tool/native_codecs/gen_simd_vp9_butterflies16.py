#!/usr/bin/env python3
"""Writes kernels/dovo_vp9_butterflies16.inc from Vp9Butterflies.swift.

The 8-point 8-bit VP9 inverse transforms (DCT and ADST, 8x8 blocks) on eight 16-bit NEON lanes. Each Swift step is typed: a value is
narrow (16-bit lanes: inputs, sums of narrow values, rounded products) or wide (32-bit lanes: a
product or a sum of products, which the reference holds before rounding). Products widen
(vmull/vmlal), and a rounded wide value narrows with vrshrn, so every wide value is the
reference's 32-bit value and every narrow one equals it whenever it fits in 16 bits.

Interval arithmetic over the steps gives, for every transform, the largest input magnitude for
which every narrow value fits, and the output bound for an input bound. The kernel composes them
(rows, then columns) into one coefficient limit per transform size and type: blocks within it take
the 16-bit path and give the reference's result bit for bit; any other block takes the 32-bit one.

  python3 tool/native_codecs/gen_simd_vp9_butterflies16.py
"""

import os
import re

here = os.path.dirname(os.path.abspath(__file__))
engine = os.path.join(here, "..", "..")
native = os.path.join(engine, "apple")
source = open(os.path.join(native, "Video", "Vp9", "Vp9Butterflies.swift")).read()

func_re = re.compile(r"static func (\w+)<V: SIMD>\(_ t: UnsafeMutablePointer<V>\)")
const_re = re.compile(r"let (\w+) = V\(repeating: (-?\d+)\)$")
input_re = re.compile(r"let (\w+) = t\[(\d+)\]$")
let_re = re.compile(r"let (\w+) = (.+)$")
store_re = re.compile(r"t\[(\d+)\] = (\w+)$")

TOKEN = re.compile(r"\s*(&\+|&-|&\*|&>>|\(|\)|V\.zero|\w+)")


def tokenize(s):
    out, i = [], 0
    while i < len(s):
        m = TOKEN.match(s, i)
        if not m:
            raise SystemExit("cannot read: " + s)
        out.append(m.group(1))
        i = m.end()
    return out


# Expression trees: ("var", name) | ("zero",) | (op, a, b) with op in + - * >>.
def parse(tokens):
    pos = [0]

    def peek():
        return tokens[pos[0]] if pos[0] < len(tokens) else None

    def take():
        pos[0] += 1
        return tokens[pos[0] - 1]

    def primary():
        t = take()
        if t == "(":
            e = shift()
            assert take() == ")"
            return e
        if t == "V.zero":
            return ("zero",)
        return ("var", t)

    def product():
        e = primary()
        while peek() == "&*":
            take()
            e = ("*", e, primary())
        return e

    def sum_():
        e = product()
        while peek() in ("&+", "&-"):
            op = take()
            e = ("+" if op == "&+" else "-", e, product())
        return e

    def shift():
        e = sum_()
        while peek() == "&>>":
            take()
            e = (">>", e, primary())
        return e

    e = shift()
    assert pos[0] == len(tokens), tokens
    return e


functions = []  # (name, consts, inputs, steps, stores)
current = None
for raw in source.splitlines():
    line = raw.strip()
    m = func_re.search(line)
    if m:
        current = {"name": m.group(1), "consts": {}, "inputs": {}, "steps": [], "stores": []}
        continue
    if current is None:
        continue
    if line == "}":
        functions.append(current)
        current = None
        continue
    if not line or line.startswith("@inline") or line.startswith("//"):
        continue
    m = const_re.match(line)
    if m:
        current["consts"][m.group(1)] = int(m.group(2))
        continue
    m = input_re.match(line)
    if m:
        current["inputs"][m.group(1)] = int(m.group(2))
        continue
    m = let_re.match(line)
    if m:
        current["steps"].append((m.group(1), parse(tokenize(m.group(2)))))
        continue
    m = store_re.match(line)
    if m:
        current["stores"].append((int(m.group(1)), m.group(2)))
        continue
    raise SystemExit("unexpected line: " + raw)


def is_round14(e, consts):
    """(sum + r14) >> 14: returns the sum without the rounding term, else None."""
    if e[0] != ">>" or e[2] != ("var", "14"):
        raise SystemExit("unrecognised shift: %r" % (e,))
    inner = e[1]
    if inner[0] == "+" and inner[2][0] == "var" and consts.get(inner[2][1]) == 8192:
        return inner[1]
    raise SystemExit("unrecognised shift: %r" % (e,))


class Fn:
    def __init__(self, f):
        self.f = f
        self.kind = {}  # name -> "n" (narrow) or "w" (wide)
        self.lines = []

    def const(self, e):
        assert e[0] == "var" and e[1] in self.f["consts"], e
        return self.f["consts"][e[1]]

    # Returns (kind, C expression).
    def emit(self, e):
        c = self.f["consts"]
        if e[0] == "var":
            if e[1] in self.f["inputs"]:
                return "n", "t[%d]" % self.f["inputs"][e[1]]
            return self.kind[e[1]], e[1]
        if e[0] == "zero":
            return "n", "vdupq_n_s16(0)"
        if e[0] == ">>":
            inner = is_round14(e, c)
            k, x = self.emit(inner)
            assert k == "w", e
            return "n", "dovo_n14(%s)" % x
        if e[0] == "*":
            k = self.const(e[2])
            a = e[1]
            if a[0] in "+-":
                ka, xa = self.emit(a[1])
                kb, xb = self.emit(a[2])
                assert ka == kb == "n", e
                fn = "dovo_wadd" if a[0] == "+" else "dovo_wsub"
                return "w", "dovo_wmul(%s(%s, %s), %d)" % (fn, xa, xb, k)
            ka, xa = self.emit(a)
            assert ka == "n", e
            return "w", "dovo_wmuln(%s, %d)" % (xa, k)
        if e[0] in "+-":
            ka, xa = self.emit(e[1])
            # a * k ± b * k2 with narrow a, b: a multiply-accumulate.
            if e[2][0] == "*" and ka == "w" and e[2][1][0] == "var":
                kb, xb = self.emit(e[2][1])
                if kb == "n":
                    k = self.const(e[2][2])
                    fn = "dovo_wmla" if e[0] == "+" else "dovo_wmls"
                    return "w", "%s(%s, %s, %d)" % (fn, xa, xb, k)
            kb, xb = self.emit(e[2])
            if e[1] == ("zero",):
                return kb, ("vnegq_s16(%s)" if kb == "n" else "dovo_wneg(%s)") % xb
            assert ka == kb, e
            if ka == "n":
                return "n", "%s(%s, %s)" % ("vaddq_s16" if e[0] == "+" else "vsubq_s16", xa, xb)
            return "w", "%s(%s, %s)" % ("dovo_waddw" if e[0] == "+" else "dovo_wsubw", xa, xb)
        raise SystemExit("cannot emit %r" % (e,))

    def build(self):
        out = ["static inline void dovo_vp9_%s_s16(int16x8_t *t) {" % self.f["name"]]
        for name, e in self.f["steps"]:
            k, x = self.emit(e)
            self.kind[name] = k
            out.append("  const %s %s = %s;" % ("int16x8_t" if k == "n" else "DovoW", name, x))
        for i, name in self.f["stores"]:
            assert self.kind[name] == "n", name
            out.append("  t[%d] = %s;" % (i, name))
        out.append("}")
        return out

    # Every value is an exact linear form of the inputs (the products and sums) plus the error the
    # rounding shifts add, at most 1 each (scaled by what follows). With every input within
    # [-b, b], a value's magnitude is at most |form|_1 * b + error: tight, unlike intervals,
    # because it keeps the correlation between values that share inputs.
    def forms(self):
        if hasattr(self, "_forms"):
            return self._forms
        c = self.f["consts"]
        n = len(self.f["inputs"])
        val = {}

        def ev(e):
            if e[0] == "var":
                if e[1] in self.f["inputs"]:
                    v = [0.0] * n
                    v[self.f["inputs"][e[1]]] = 1.0
                    return v, 0.0
                if e[1] in c:
                    return ("const", c[e[1]])
                if e[1].isdigit():
                    return ("const", int(e[1]))
                return val[e[1]]
            if e[0] == "zero":
                return [0.0] * n, 0.0
            if e[0] == ">>":
                (v, err) = ev(e[1][1])  # (sum + r14) >> 14
                return [x / 16384 for x in v], err / 16384 + 1.0
            a, b = ev(e[1]), ev(e[2])
            if e[0] == "*":
                k = b[1]
                return [x * k for x in a[0]], a[1] * abs(k)
            sign = 1 if e[0] == "+" else -1
            return [x + sign * y for x, y in zip(a[0], b[0])], a[1] + b[1]

        steps = []
        for name, e in self.f["steps"]:
            v, err = ev(e)
            val[name] = (v, err)
            steps.append((self.kind[name], max(abs(x) for x in v), err))
        outs = [(max(abs(x) for x in val[name][0]), val[name][1]) for _, name in self.f["stores"]]
        self._forms = (steps, outs)
        return self._forms

    # With the inputs' absolute sum at most s, a value is at most max|form| * s + error.
    def fits(self, s, n_err=0.0):
        steps, _ = self.forms()
        for kind, linf, err in steps:
            m = linf * s + err + n_err
            if m > (32767 if kind == "n" else 2 ** 31 - 1):
                return False
        return True

    def out_linf_err(self):
        _, outs = self.forms()
        return max(l for l, _ in outs), max(e for _, e in outs)


# Only the 8-point transforms: on 16x16 and 32x32 blocks the 32-bit path is as fast or faster.
fns = [Fn(f) for f in functions if f["name"] in ("idct8", "iadst8")]
body = []
for fn in fns:
    body += fn.build() + [""]
by_name = {fn.f["name"]: fn for fn in fns}


def fits(fn, b):
    return fn.bounds(b)[0]


def largest(pred):
    lo, hi = 0, 32767
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if pred(mid):
            lo = mid
        else:
            hi = mid - 1
    return lo


# One limit per (size, row type, column type) on the block's absolute coefficient sum S. A row's
# values are at most max|form| * S + error; column k's inputs (output k of every row) sum to at most
# max|out form| * S + n * out error, which bounds the column pass the same way.
names = {3: ("idct8", "iadst8")}
limits = {}
for log2, (dct, adst) in names.items():
    n = 1 << log2
    for row_adst in (0, 1):
        for col_adst in (0, 1):
            row = by_name[adst if row_adst else dct]
            col = by_name[adst if col_adst else dct]
            out_linf, out_err = row.out_linf_err()

            def ok(s, row=row, col=col, n=n, out_linf=out_linf, out_err=out_err):
                return row.fits(s) and col.fits(out_linf * s + n * out_err)

            lo, hi = 0, 1 << 20
            while lo < hi:
                mid = (lo + hi + 1) // 2
                if ok(mid):
                    lo = mid
                else:
                    hi = mid - 1
            # Each coefficient must also fit 16 bits on the way in.
            limits[(log2, row_adst, col_adst)] = min(lo, 32767)

head = [
    "// OWNER: NAT-SIMD",
    "//",
    "// Generated by tool/native_codecs/gen_simd_vp9_butterflies16.py from Vp9Butterflies.swift; do not",
    "// edit. The VP9 one-dimensional inverse transforms (VP9 bitstream specification, 8.7.1) for 8-bit",
    "// video on eight 16-bit NEON lanes: products and their sums in 32-bit lanes (DovoW), rounded",
    "// back to 16 bits, step for step as the Swift reference. Exact for coefficients within",
    "// dovo_vp9_s16_limit (an absolute coefficient sum, from each step's exact linear form).",
    "",
    "typedef struct { int32x4_t l, h; } DovoW;",
    "",
    "static inline DovoW dovo_wmuln(int16x8_t a, int16_t k) {",
    "  return (DovoW){vmull_n_s16(vget_low_s16(a), k), vmull_high_n_s16(a, k)};",
    "}",
    "static inline DovoW dovo_wmla(DovoW w, int16x8_t a, int16_t k) {",
    "  return (DovoW){vmlal_n_s16(w.l, vget_low_s16(a), k), vmlal_high_n_s16(w.h, a, k)};",
    "}",
    "static inline DovoW dovo_wmls(DovoW w, int16x8_t a, int16_t k) {",
    "  return (DovoW){vmlsl_n_s16(w.l, vget_low_s16(a), k), vmlsl_high_n_s16(w.h, a, k)};",
    "}",
    "static inline DovoW dovo_wadd(int16x8_t a, int16x8_t b) {",
    "  return (DovoW){vaddl_s16(vget_low_s16(a), vget_low_s16(b)), vaddl_high_s16(a, b)};",
    "}",
    "static inline DovoW dovo_wsub(int16x8_t a, int16x8_t b) {",
    "  return (DovoW){vsubl_s16(vget_low_s16(a), vget_low_s16(b)), vsubl_high_s16(a, b)};",
    "}",
    "static inline DovoW dovo_wmul(DovoW w, int32_t k) { return (DovoW){vmulq_n_s32(w.l, k), vmulq_n_s32(w.h, k)}; }",
    "static inline DovoW dovo_waddw(DovoW a, DovoW b) { return (DovoW){vaddq_s32(a.l, b.l), vaddq_s32(a.h, b.h)}; }",
    "static inline DovoW dovo_wsubw(DovoW a, DovoW b) { return (DovoW){vsubq_s32(a.l, b.l), vsubq_s32(a.h, b.h)}; }",
    "static inline DovoW dovo_wneg(DovoW a) { return (DovoW){vnegq_s32(a.l), vnegq_s32(a.h)}; }",
    "// (w + 8192) >> 14, narrowed.",
    "static inline int16x8_t dovo_n14(DovoW w) { return vcombine_s16(vrshrn_n_s32(w.l, 14), vrshrn_n_s32(w.h, 14)); }",
    "",
]
table = ["// The largest absolute coefficient sum of an 8x8 block exact on 16-bit lanes: [row ADST][column ADST].",
         "static const int32_t dovo_vp9_s16_limit[2][2] = {"]
for log2 in (3,):
    table.append("  {%d, %d}, {%d, %d}," % (limits[(log2, 0, 0)], limits[(log2, 0, 1)], limits[(log2, 1, 0)],
                                         limits[(log2, 1, 1)]))
table.append("};")
table.append("")

with open(os.path.join(engine, "kernels", "dovo_vp9_butterflies16.inc"), "w") as f:
    f.write("\n".join(head + table + body).rstrip() + "\n")
print("limits", limits)
