//! PDF functions (ISO 32000-2 section 7.10): sampled, exponential, stitching and PostScript
//! calculator functions. Everything is read and checked once, when the function loads (sample
//! tables decoded to floats, calculator programs compiled to a list of operators); evaluating is
//! plain arithmetic within those bounds and never fails.

use crate::document::Document;
use crate::error::{Error, Result};
use crate::lexer::{Lexer, Token};
use crate::object::{Dict, Object, Stream};

/// Most inputs or outputs of one function (DeviceN's 32 colorants, section 8.6.6.5).
const MAX_VALUES: usize = 32;
/// How deep stitching functions may nest.
const MAX_DEPTH: usize = 8;
/// Most sample values a sampled function may hold (16 MB of floats).
const MAX_SAMPLES: usize = 1 << 22;
/// Inputs between two sample points up to which sampled functions interpolate multilinearly
/// (2^n corners); past it, simplex interpolation (n + 1 corners) keeps the cost linear.
const MULTILINEAR: usize = 8;
/// The calculator's operand stack (section 7.10.5.1 asks for at least 100).
const STACK: usize = 100;
/// Most operators in one calculator program, and how deep its procedures may nest.
const MAX_OPS: usize = 1 << 16;
const MAX_NESTING: usize = 64;
/// Most numbers in one array entry (a stitching function's /Bounds and /Encode).
const MAX_ARRAY: usize = 4096;

/// A function of `inputs()` values to `outputs()` values.
#[derive(Clone, Debug)]
pub struct Function {
    /// Each input's interval; inputs are clipped to it.
    domain: Vec<[f32; 2]>,
    /// Each output's interval, when the function has one; outputs are clipped to it.
    range: Option<Vec<[f32; 2]>>,
    outputs: usize,
    kind: Kind,
}

#[derive(Clone, Debug)]
enum Kind {
    Sampled(Sampled),
    Exponential { c0: Vec<f32>, c1: Vec<f32>, n: f32 },
    Stitching { functions: Vec<Function>, bounds: Vec<f32>, encode: Vec<[f32; 2]> },
    Calculator(Vec<Op>),
}

#[derive(Clone, Debug)]
struct Sampled {
    size: Vec<usize>,
    /// Values between neighbouring points along each input.
    stride: Vec<usize>,
    encode: Vec<[f32; 2]>,
    /// The samples, already decoded: `outputs` values per point, the first input varying
    /// fastest.
    samples: Vec<f32>,
}

impl Function {
    /// Loads a function from a dictionary, stream or reference.
    pub fn load(doc: &Document, object: &Object) -> Result<Function> {
        Function::load_at(doc, object, 0)
    }

    fn load_at(doc: &Document, object: &Object, depth: usize) -> Result<Function> {
        if depth > MAX_DEPTH {
            return Err(Error::Limit("functions nested too deep"));
        }
        let object = doc.resolve(object)?;
        let (dict, stream) = match &object {
            Object::Dict(d) => (d, None),
            Object::Stream(s) => (&s.dict, Some(&**s)),
            _ => return Err(Error::Malformed("function is not a dictionary")),
        };
        let domain = intervals(numbers(doc, dict, b"Domain")?.ok_or(Error::Malformed("function without /Domain"))?)?;
        if domain.is_empty() || domain.len() > MAX_VALUES {
            return Err(Error::Malformed("function /Domain"));
        }
        let range = numbers(doc, dict, b"Range")?.map(intervals).transpose()?;
        if range.as_ref().is_some_and(|r| r.len() > MAX_VALUES) {
            return Err(Error::Limit("function outputs"));
        }
        let ranged = || range.clone().filter(|r| !r.is_empty()).ok_or(Error::Malformed("function without /Range"));
        let stream = || stream.ok_or(Error::Malformed("function is not a stream"));
        let (kind, outputs) = match int(doc, dict, b"FunctionType")? {
            Some(0) => {
                let range = ranged()?;
                (Kind::Sampled(sampled(doc, dict, stream()?, &domain, &range)?), range.len())
            }
            Some(2) => {
                if domain.len() != 1 {
                    return Err(Error::Malformed("exponential function with more than one input"));
                }
                let c0 = numbers(doc, dict, b"C0")?.unwrap_or_else(|| vec![0.0]);
                let c1 = numbers(doc, dict, b"C1")?.unwrap_or_else(|| vec![1.0]);
                let n = number(doc, dict, b"N")?.ok_or(Error::Malformed("exponential function without /N"))?;
                if c0.len() != c1.len() || c0.is_empty() || c0.len() > MAX_VALUES {
                    return Err(Error::Malformed("exponential function /C0 and /C1"));
                }
                let outputs = c0.len();
                (Kind::Exponential { c0, c1, n }, outputs)
            }
            Some(3) => stitching(doc, dict, &domain, depth)?,
            Some(4) => {
                let range = ranged()?;
                let program = doc.decode_stream(stream()?)?.data;
                (Kind::Calculator(compile(&program)?), range.len())
            }
            _ => return Err(Error::Unsupported("function type")),
        };
        Ok(Function { domain, range, outputs, kind })
    }

    pub fn inputs(&self) -> usize {
        self.domain.len()
    }

    pub fn outputs(&self) -> usize {
        self.outputs
    }

    /// `input` has at least `inputs()` values, `out` at least `outputs()`; extra are ignored.
    pub fn eval(&self, input: &[f32], out: &mut [f32]) {
        let mut x = [0f32; MAX_VALUES];
        for (i, d) in self.domain.iter().enumerate() {
            x[i] = clip(input.get(i).copied().unwrap_or(0.0), *d);
        }
        let mut y = [0f32; MAX_VALUES];
        let y = &mut y[..self.outputs];
        let x = &x[..self.domain.len()];
        match &self.kind {
            Kind::Sampled(s) => s.eval(&self.domain, x, y),
            Kind::Exponential { c0, c1, n } => {
                let p = x[0].powf(*n);
                // Outside the function's domain (a negative base, zero to a negative power).
                let p = if p.is_finite() { p } else { 0.0 };
                for (i, v) in y.iter_mut().enumerate() {
                    *v = c0[i] + p * (c1[i] - c0[i]);
                }
            }
            Kind::Stitching { functions, bounds, encode } => {
                let [lo, hi] = self.domain[0];
                let x = x[0];
                let mut i = bounds.iter().position(|&b| x < b).unwrap_or(bounds.len());
                // A first subdomain of zero width holds just its point (section 7.10.4).
                if i > 0 && bounds[0] == lo && x <= lo {
                    i = 0;
                }
                let a = if i == 0 { lo } else { bounds[i - 1] };
                let b = bounds.get(i).copied().unwrap_or(hi);
                functions[i].eval(&[interpolate(x, a, b, encode[i])], y);
            }
            Kind::Calculator(ops) => {
                if run(ops, x, y).is_none() {
                    let range = self.range.as_deref().unwrap_or_default();
                    for (v, r) in y.iter_mut().zip(range) {
                        *v = r[0];
                    }
                }
            }
        }
        if let Some(range) = &self.range {
            for (v, r) in y.iter_mut().zip(range) {
                *v = clip(*v, *r);
            }
        }
        for (o, v) in out.iter_mut().zip(y.iter()) {
            *o = *v;
        }
    }
}

/// The `/Function` of a shading or tint transform: one function with n outputs, or an array of
/// n one-output functions.
#[derive(Clone, Debug)]
pub struct Functions(Vec<Function>);

impl Functions {
    pub fn load(doc: &Document, object: &Object) -> Result<Functions> {
        match doc.resolve(object)? {
            Object::Array(a) if a.len() != 1 => {
                if a.is_empty() || a.len() > MAX_VALUES {
                    return Err(Error::Malformed("function array"));
                }
                a.iter().map(|f| Function::load(doc, f)).collect::<Result<_>>().map(Functions)
            }
            Object::Array(a) => Ok(Functions(vec![Function::load(doc, &a[0])?])),
            other => Ok(Functions(vec![Function::load(doc, &other)?])),
        }
    }

    pub fn outputs(&self) -> usize {
        match &self.0[..] {
            [f] => f.outputs(),
            many => many.len(),
        }
    }

    /// Every function sees the same `input`; an array's functions give one output each.
    pub fn eval(&self, input: &[f32], out: &mut [f32]) {
        match &self.0[..] {
            [f] => f.eval(input, out),
            many => {
                for (f, o) in many.iter().zip(out.chunks_mut(1)) {
                    f.eval(input, o);
                }
            }
        }
    }
}

/// `v` within `[lo, hi]`; NaN becomes `lo`.
#[inline]
fn clip(v: f32, [lo, hi]: [f32; 2]) -> f32 {
    v.max(lo).min(hi)
}

/// `x` from `[a, b]` mapped linearly onto `[lo, hi]` (section 7.10.2's Interpolate).
#[inline]
fn interpolate(x: f32, a: f32, b: f32, [lo, hi]: [f32; 2]) -> f32 {
    if b == a { lo } else { lo + (x - a) * (hi - lo) / (b - a) }
}

fn number(doc: &Document, dict: &Dict, key: &[u8]) -> Result<Option<f32>> {
    match dict.get(key) {
        Some(o) => Ok(doc.resolve(o)?.as_f64().map(|v| v as f32).filter(|v| v.is_finite())),
        None => Ok(None),
    }
}

fn int(doc: &Document, dict: &Dict, key: &[u8]) -> Result<Option<i64>> {
    match dict.get(key) {
        Some(o) => Ok(doc.resolve(o)?.as_int()),
        None => Ok(None),
    }
}

/// An array of finite numbers.
fn numbers(doc: &Document, dict: &Dict, key: &[u8]) -> Result<Option<Vec<f32>>> {
    let Some(o) = dict.get(key) else { return Ok(None) };
    let Object::Array(a) = doc.resolve(o)? else { return Err(Error::Malformed("function entry is not an array")) };
    if a.len() > MAX_ARRAY {
        return Err(Error::Limit("function array"));
    }
    let mut v = Vec::with_capacity(a.len());
    for item in &a {
        match doc.resolve(item)?.as_f64() {
            Some(n) if n.is_finite() && (n as f32).is_finite() => v.push(n as f32),
            _ => return Err(Error::Malformed("function array holds a non-number")),
        }
    }
    Ok(Some(v))
}

/// Pairs of numbers, any order.
fn pairs(v: &[f32]) -> Result<Vec<[f32; 2]>> {
    let (pairs, rest) = v.as_chunks::<2>();
    if !rest.is_empty() {
        return Err(Error::Malformed("function array of odd length"));
    }
    Ok(pairs.to_vec())
}

/// Intervals (a Domain or a Range): pairs, each low to high.
fn intervals(v: Vec<f32>) -> Result<Vec<[f32; 2]>> {
    let p = pairs(&v)?;
    if p.iter().any(|[lo, hi]| lo > hi) {
        return Err(Error::Malformed("function interval runs backwards"));
    }
    Ok(p)
}

// ---------------------------------------------------------------------------------------------
// Type 0: sampled

fn sampled(doc: &Document, dict: &Dict, stream: &Stream, domain: &[[f32; 2]], range: &[[f32; 2]]) -> Result<Sampled> {
    let m = domain.len();
    let n = range.len();
    let size = match dict.get(b"Size").map(|o| doc.resolve(o)).transpose()? {
        Some(Object::Array(a)) if a.len() == m => {
            a.iter().map(|o| doc.resolve(o).ok().and_then(|o| o.as_int()).filter(|&s| s >= 1)).collect::<Option<Vec<_>>>()
        }
        _ => None,
    }
    .ok_or(Error::Malformed("sampled function /Size"))?;
    if size.iter().any(|&s| s as u64 > MAX_SAMPLES as u64) {
        return Err(Error::Limit("sampled function size"));
    }
    let size: Vec<usize> = size.into_iter().map(|s| s as usize).collect();
    let bps = match int(doc, dict, b"BitsPerSample")? {
        Some(b @ (1 | 2 | 4 | 8 | 12 | 16 | 24 | 32)) => b as usize,
        _ => return Err(Error::Malformed("sampled function /BitsPerSample")),
    };
    let encode = match numbers(doc, dict, b"Encode")? {
        Some(e) if e.len() == 2 * m => pairs(&e)?,
        Some(_) => return Err(Error::Malformed("sampled function /Encode")),
        None => size.iter().map(|&s| [0.0, (s - 1) as f32]).collect(),
    };
    let decode = match numbers(doc, dict, b"Decode")? {
        Some(d) if d.len() == 2 * n => pairs(&d)?,
        Some(_) => return Err(Error::Malformed("sampled function /Decode")),
        None => range.to_vec(),
    };
    let points = size.iter().try_fold(1usize, |p, &s| p.checked_mul(s));
    let total = points.and_then(|p| p.checked_mul(n)).filter(|&t| t <= MAX_SAMPLES).ok_or(Error::Limit("sampled function size"))?;
    let mut stride = Vec::with_capacity(m);
    let mut step = n;
    for &s in &size {
        stride.push(step);
        step *= s;
    }
    // `/Order 3` (cubic spline) is drawn with the same multilinear interpolation as order 1: the
    // specification lets readers fall back to it, and the difference is a slight smoothing.
    let data = doc.decode_stream(stream)?.data;
    let max = ((1u64 << bps) - 1) as f64;
    // Data cut short reads as zeros past its end.
    let samples = (0..total)
        .map(|i| {
            let [lo, hi] = decode[i % n];
            (lo as f64 + read_bits(&data, i * bps, bps) as f64 * (hi as f64 - lo as f64) / max) as f32
        })
        .collect();
    Ok(Sampled { size, stride, encode, samples })
}

/// The `bits`-bit big-endian value at bit `at` of `data` (zeros past its end).
fn read_bits(data: &[u8], at: usize, bits: usize) -> u32 {
    let (first, last) = (at / 8, (at + bits - 1) / 8);
    let mut v = 0u64;
    for i in first..=last {
        v = (v << 8) | data.get(i).copied().unwrap_or(0) as u64;
    }
    let shift = (last - first + 1) * 8 - at % 8 - bits;
    ((v >> shift) & ((1u64 << bits) - 1)) as u32
}

impl Sampled {
    fn eval(&self, domain: &[[f32; 2]], x: &[f32], y: &mut [f32]) {
        // The point below each input and the fraction towards the next, for inputs between
        // points.
        let mut base = 0;
        let mut between = [(0usize, 0f32); MAX_VALUES];
        let mut k = 0;
        for (i, &v) in x.iter().enumerate() {
            let last = (self.size[i] - 1) as f32;
            let e = clip(interpolate(v, domain[i][0], domain[i][1], self.encode[i]), [0.0, last]);
            let p = (e as usize).min(self.size[i] - 1);
            base += p * self.stride[i];
            let f = e - p as f32;
            if f > 0.0 {
                between[k] = (self.stride[i], f);
                k += 1;
            }
        }
        let s = &self.samples;
        let between = &mut between[..k];
        if k <= MULTILINEAR {
            y.fill(0.0);
            for corner in 0..1usize << k {
                let mut w = 1.0;
                let mut at = base;
                for (j, &(stride, f)) in between.iter().enumerate() {
                    if corner >> j & 1 == 1 {
                        w *= f;
                        at += stride;
                    } else {
                        w *= 1.0 - f;
                    }
                }
                for (c, v) in y.iter_mut().enumerate() {
                    *v += w * s[at + c];
                }
            }
        } else {
            // The simplex holding the point: corners from the point below, stepping along the
            // inputs in falling order of their fractions.
            between.sort_unstable_by(|a, b| b.1.total_cmp(&a.1));
            let mut at = base;
            let mut prev = 1.0;
            y.fill(0.0);
            for &(stride, f) in between.iter() {
                for (c, v) in y.iter_mut().enumerate() {
                    *v += (prev - f) * s[at + c];
                }
                at += stride;
                prev = f;
            }
            for (c, v) in y.iter_mut().enumerate() {
                *v += prev * s[at + c];
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Type 3: stitching

fn stitching(doc: &Document, dict: &Dict, domain: &[[f32; 2]], depth: usize) -> Result<(Kind, usize)> {
    if domain.len() != 1 {
        return Err(Error::Malformed("stitching function with more than one input"));
    }
    let list = match dict.get(b"Functions").map(|o| doc.resolve(o)).transpose()? {
        Some(Object::Array(a)) if !a.is_empty() && a.len() <= 1024 => a,
        _ => return Err(Error::Malformed("stitching function /Functions")),
    };
    let mut functions = Vec::with_capacity(list.len());
    for f in &list {
        functions.push(Function::load_at(doc, f, depth + 1)?);
    }
    let outputs = functions[0].outputs();
    if functions.iter().any(|f| f.outputs() != outputs || f.inputs() != 1) {
        return Err(Error::Malformed("stitched functions differ in inputs or outputs"));
    }
    let bounds = numbers(doc, dict, b"Bounds")?.unwrap_or_default();
    let encode = pairs(&numbers(doc, dict, b"Encode")?.unwrap_or_default())?;
    if bounds.len() + 1 != functions.len() || encode.len() != functions.len() {
        return Err(Error::Malformed("stitching function /Bounds or /Encode"));
    }
    if bounds.windows(2).any(|w| w[0] > w[1]) {
        return Err(Error::Malformed("stitching function /Bounds out of order"));
    }
    Ok((Kind::Stitching { functions, bounds, encode }, outputs))
}

// ---------------------------------------------------------------------------------------------
// Type 4: PostScript calculator

#[derive(Clone, Copy, Debug, PartialEq)]
enum Value {
    Int(i32),
    Real(f64),
    Bool(bool),
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Op {
    Push(Value),
    Abs,
    Add,
    Atan,
    Ceiling,
    Cos,
    Cvi,
    Cvr,
    Div,
    Exp,
    Floor,
    Idiv,
    Ln,
    Log,
    Mod,
    Mul,
    Neg,
    Round,
    Sin,
    Sqrt,
    Sub,
    Truncate,
    And,
    Bitshift,
    Eq,
    Ge,
    Gt,
    Le,
    Lt,
    Ne,
    Not,
    Or,
    Xor,
    Copy,
    Dup,
    Exch,
    Index,
    Pop,
    Roll,
    /// Pops a boolean and, when it is false, goes on at this operator (`if`, `ifelse`).
    JumpUnless(u32),
    /// Goes on at this operator (the end of `ifelse`'s first procedure).
    Jump(u32),
}

fn operator(word: &[u8]) -> Option<Op> {
    Some(match word {
        b"abs" => Op::Abs,
        b"add" => Op::Add,
        b"atan" => Op::Atan,
        b"ceiling" => Op::Ceiling,
        b"cos" => Op::Cos,
        b"cvi" => Op::Cvi,
        b"cvr" => Op::Cvr,
        b"div" => Op::Div,
        b"exp" => Op::Exp,
        b"floor" => Op::Floor,
        b"idiv" => Op::Idiv,
        b"ln" => Op::Ln,
        b"log" => Op::Log,
        b"mod" => Op::Mod,
        b"mul" => Op::Mul,
        b"neg" => Op::Neg,
        b"round" => Op::Round,
        b"sin" => Op::Sin,
        b"sqrt" => Op::Sqrt,
        b"sub" => Op::Sub,
        b"truncate" => Op::Truncate,
        b"and" => Op::And,
        b"bitshift" => Op::Bitshift,
        b"eq" => Op::Eq,
        b"false" => Op::Push(Value::Bool(false)),
        b"ge" => Op::Ge,
        b"gt" => Op::Gt,
        b"le" => Op::Le,
        b"lt" => Op::Lt,
        b"ne" => Op::Ne,
        b"not" => Op::Not,
        b"or" => Op::Or,
        b"true" => Op::Push(Value::Bool(true)),
        b"xor" => Op::Xor,
        b"copy" => Op::Copy,
        b"dup" => Op::Dup,
        b"exch" => Op::Exch,
        b"index" => Op::Index,
        b"pop" => Op::Pop,
        b"roll" => Op::Roll,
        _ => return None,
    })
}

/// A program `{ ... }` as a flat list of operators, its procedures turned into jumps.
fn compile(program: &[u8]) -> Result<Vec<Op>> {
    let mut lexer = Lexer::new(program);
    if lexer.next_token() != Some(Token::BraceOpen) {
        return Err(Error::Malformed("calculator function does not start with {"));
    }
    let mut ops = Vec::new();
    block(&mut lexer, &mut ops, 0)?;
    Ok(ops)
}

/// Operators up to the `}` closing the current procedure.
fn block(lexer: &mut Lexer<'_>, ops: &mut Vec<Op>, depth: usize) -> Result<()> {
    loop {
        if ops.len() >= MAX_OPS {
            return Err(Error::Limit("calculator function too long"));
        }
        match lexer.next_token() {
            Some(Token::BraceClose) => return Ok(()),
            Some(Token::Int(i)) => ops.push(Op::Push(i32::try_from(i).map_or(Value::Real(i as f64), Value::Int))),
            Some(Token::Real(r)) => ops.push(Op::Push(Value::Real(r))),
            Some(Token::Keyword(word)) => ops.push(operator(word).ok_or(Error::Malformed("calculator function operator"))?),
            Some(Token::BraceOpen) => {
                if depth >= MAX_NESTING {
                    return Err(Error::Limit("calculator procedures nested too deep"));
                }
                let test = ops.len();
                ops.push(Op::JumpUnless(0));
                block(lexer, ops, depth + 1)?;
                match lexer.next_token() {
                    Some(Token::Keyword(b"if")) => ops[test] = Op::JumpUnless(ops.len() as u32),
                    Some(Token::BraceOpen) => {
                        let skip = ops.len();
                        ops.push(Op::Jump(0));
                        ops[test] = Op::JumpUnless(ops.len() as u32);
                        block(lexer, ops, depth + 1)?;
                        if lexer.next_token() != Some(Token::Keyword(b"ifelse")) {
                            return Err(Error::Malformed("calculator procedures without ifelse"));
                        }
                        ops[skip] = Op::Jump(ops.len() as u32);
                    }
                    _ => return Err(Error::Malformed("calculator procedure without if")),
                }
            }
            Some(_) => return Err(Error::Malformed("calculator function token")),
            None => return Err(Error::Malformed("calculator function not closed")),
        }
    }
}

struct Stack {
    v: [Value; STACK],
    n: usize,
}

impl Stack {
    #[inline]
    fn push(&mut self, v: Value) -> Option<()> {
        *self.v.get_mut(self.n)? = v;
        self.n += 1;
        Some(())
    }

    #[inline]
    fn pop(&mut self) -> Option<Value> {
        self.n = self.n.checked_sub(1)?;
        Some(self.v[self.n])
    }

    fn num(&mut self) -> Option<f64> {
        match self.pop()? {
            Value::Int(i) => Some(i as f64),
            Value::Real(r) => Some(r),
            Value::Bool(_) => None,
        }
    }

    fn int(&mut self) -> Option<i32> {
        match self.pop()? {
            Value::Int(i) => Some(i),
            _ => None,
        }
    }

    /// A count operand (`copy`, `index`, `roll`): a non-negative integer.
    fn count(&mut self) -> Option<usize> {
        usize::try_from(self.int()?).ok()
    }

    fn real(&mut self, r: f64) -> Option<()> {
        self.push(Value::Real(r.is_finite().then_some(r)?))
    }

    /// Integers stay integers unless the result overflows; anything else is real.
    fn arith(&mut self, int: fn(i32, i32) -> Option<i32>, real: fn(f64, f64) -> f64) -> Option<()> {
        let (b, a) = (self.pop()?, self.pop()?);
        match (a, b) {
            (Value::Int(x), Value::Int(y)) => match int(x, y) {
                Some(r) => self.push(Value::Int(r)),
                None => self.real(real(x as f64, y as f64)),
            },
            (Value::Bool(_), _) | (_, Value::Bool(_)) => None,
            _ => self.real(real(as_num(a), as_num(b))),
        }
    }

    /// Integers stay integers; reals go through `f`.
    fn round(&mut self, f: fn(f64) -> f64) -> Option<()> {
        match self.pop()? {
            Value::Real(r) => self.real(f(r)),
            Value::Int(i) => self.push(Value::Int(i)),
            Value::Bool(_) => None,
        }
    }

    fn compare(&mut self, f: fn(f64, f64) -> bool) -> Option<()> {
        let (b, a) = (self.num()?, self.num()?);
        self.push(Value::Bool(f(a, b)))
    }

    fn logic(&mut self, b: fn(bool, bool) -> bool, i: fn(i32, i32) -> i32) -> Option<()> {
        match (self.pop()?, self.pop()?) {
            (Value::Bool(y), Value::Bool(x)) => self.push(Value::Bool(b(x, y))),
            (Value::Int(y), Value::Int(x)) => self.push(Value::Int(i(x, y))),
            _ => None,
        }
    }
}

fn as_num(v: Value) -> f64 {
    match v {
        Value::Int(i) => i as f64,
        Value::Real(r) => r,
        Value::Bool(b) => b as u8 as f64,
    }
}

/// Runs a program on `x`, the results in `y`; None on any error (a wrong operand type, too few
/// or too many operands, a division by zero, a result out of range).
fn run(ops: &[Op], x: &[f32], y: &mut [f32]) -> Option<()> {
    let mut s = Stack { v: [Value::Int(0); STACK], n: 0 };
    for &v in x {
        s.push(Value::Real(v as f64))?;
    }
    let mut pc = 0;
    while let Some(&op) = ops.get(pc) {
        pc += 1;
        match op {
            Op::Push(v) => s.push(v)?,
            Op::Abs => match s.pop()? {
                Value::Int(i) => s.push(i.checked_abs().map_or(Value::Real((i as f64).abs()), Value::Int))?,
                Value::Real(r) => s.push(Value::Real(r.abs()))?,
                Value::Bool(_) => return None,
            },
            Op::Neg => match s.pop()? {
                Value::Int(i) => s.push(i.checked_neg().map_or(Value::Real(-(i as f64)), Value::Int))?,
                Value::Real(r) => s.push(Value::Real(-r))?,
                Value::Bool(_) => return None,
            },
            Op::Add => s.arith(i32::checked_add, |a, b| a + b)?,
            Op::Sub => s.arith(i32::checked_sub, |a, b| a - b)?,
            Op::Mul => s.arith(i32::checked_mul, |a, b| a * b)?,
            Op::Div => {
                let (b, a) = (s.num()?, s.num()?);
                if b == 0.0 {
                    return None;
                }
                s.real(a / b)?;
            }
            Op::Idiv | Op::Mod => {
                let (b, a) = (s.int()?, s.int()?);
                let r = if op == Op::Idiv { a.checked_div(b) } else { a.checked_rem(b) };
                s.push(Value::Int(r?))?;
            }
            Op::Atan => {
                let (den, num) = (s.num()?, s.num()?);
                if num == 0.0 && den == 0.0 {
                    return None;
                }
                let a = num.atan2(den).to_degrees();
                s.real(if a < 0.0 { a + 360.0 } else { a })?;
            }
            Op::Cos => {
                let a = s.num()?;
                s.real(a.to_radians().cos())?;
            }
            Op::Sin => {
                let a = s.num()?;
                s.real(a.to_radians().sin())?;
            }
            Op::Exp => {
                let (e, b) = (s.num()?, s.num()?);
                s.real(b.powf(e))?;
            }
            Op::Ln | Op::Log => {
                let a = s.num()?;
                if a <= 0.0 {
                    return None;
                }
                s.real(if op == Op::Ln { a.ln() } else { a.log10() })?;
            }
            Op::Sqrt => {
                let a = s.num()?;
                if a < 0.0 {
                    return None;
                }
                s.real(a.sqrt())?;
            }
            Op::Ceiling => s.round(f64::ceil)?,
            Op::Floor => s.round(f64::floor)?,
            Op::Round => s.round(|r| (r + 0.5).floor())?,
            Op::Truncate => s.round(f64::trunc)?,
            Op::Cvi => {
                let t = s.num()?.trunc();
                if !(i32::MIN as f64..=i32::MAX as f64).contains(&t) {
                    return None;
                }
                s.push(Value::Int(t as i32))?;
            }
            Op::Cvr => {
                let r = s.num()?;
                s.real(r)?;
            }
            Op::And => s.logic(|a, b| a & b, |a, b| a & b)?,
            Op::Or => s.logic(|a, b| a | b, |a, b| a | b)?,
            Op::Xor => s.logic(|a, b| a ^ b, |a, b| a ^ b)?,
            Op::Not => match s.pop()? {
                Value::Bool(b) => s.push(Value::Bool(!b))?,
                Value::Int(i) => s.push(Value::Int(!i))?,
                Value::Real(_) => return None,
            },
            Op::Bitshift => {
                let (shift, v) = (s.int()?, s.int()? as u32);
                let r = match shift {
                    0..=31 => v << shift,
                    -31..=-1 => v >> -shift,
                    _ => 0,
                };
                s.push(Value::Int(r as i32))?;
            }
            Op::Eq | Op::Ne => {
                let (b, a) = (s.pop()?, s.pop()?);
                let equal = match (a, b) {
                    (Value::Bool(x), Value::Bool(y)) => x == y,
                    (Value::Bool(_), _) | (_, Value::Bool(_)) => false,
                    _ => as_num(a) == as_num(b),
                };
                s.push(Value::Bool(equal == (op == Op::Eq)))?;
            }
            Op::Ge => s.compare(|a, b| a >= b)?,
            Op::Gt => s.compare(|a, b| a > b)?,
            Op::Le => s.compare(|a, b| a <= b)?,
            Op::Lt => s.compare(|a, b| a < b)?,
            Op::Copy => {
                let n = s.count()?;
                let start = s.n.checked_sub(n)?;
                if s.n + n > STACK {
                    return None;
                }
                s.v.copy_within(start..s.n, s.n);
                s.n += n;
            }
            Op::Dup => {
                let v = s.pop()?;
                s.push(v)?;
                s.push(v)?;
            }
            Op::Exch => {
                let (b, a) = (s.pop()?, s.pop()?);
                s.push(b)?;
                s.push(a)?;
            }
            Op::Index => {
                let n = s.count()?;
                let v = s.v[..s.n].iter().rev().nth(n).copied()?;
                s.push(v)?;
            }
            Op::Pop => {
                s.pop()?;
            }
            Op::Roll => {
                let j = s.int()?;
                let n = s.count()?;
                let start = s.n.checked_sub(n)?;
                if n > 0 {
                    let j = j.rem_euclid(n as i32) as usize;
                    s.v[start..s.n].rotate_right(j);
                }
            }
            Op::JumpUnless(to) => match s.pop()? {
                Value::Bool(true) => {}
                Value::Bool(false) => pc = to as usize,
                _ => return None,
            },
            Op::Jump(to) => pc = to as usize,
        }
    }
    let start = s.n.checked_sub(y.len())?;
    for (o, &v) in y.iter_mut().zip(&s.v[start..s.n]) {
        *o = match v {
            Value::Bool(_) => return None,
            v => as_num(v) as f32,
        };
    }
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::document::tests::file;
    use crate::object::Ref;

    /// A stream object's text.
    fn stream(dict: &str, data: &[u8]) -> Vec<u8> {
        let mut s = format!("<<{dict}/Length {}>>\nstream\n", data.len()).into_bytes();
        s.extend_from_slice(data);
        s.extend_from_slice(b"\nendstream");
        s
    }

    /// A document of these objects (numbered from 1).
    fn doc(objects: &[&[u8]]) -> Document {
        Document::open(file(objects, ""), "").unwrap()
    }

    fn obj(num: u32) -> Object {
        Object::Ref(Ref::new(num, 0))
    }

    /// Object 1 of a document of `objects`, loaded.
    fn load(objects: &[&[u8]]) -> Result<Function> {
        Function::load(&doc(objects), &obj(1))
    }

    fn eval(f: &Function, x: &[f32]) -> Vec<f32> {
        let mut y = vec![0.0; f.outputs()];
        f.eval(x, &mut y);
        y
    }

    fn close(a: &[f32], b: &[f32]) -> bool {
        a.len() == b.len() && a.iter().zip(b).all(|(x, y)| (x - y).abs() < 1e-4)
    }

    /// A calculator function with `inputs` inputs on 0..1 and `outputs` outputs on -1000..1000.
    fn calc(program: &str, inputs: usize, outputs: usize) -> Result<Function> {
        let dict = format!("/FunctionType 4/Domain[{}]/Range[{}]", "0 1 ".repeat(inputs), "-1000 1000 ".repeat(outputs));
        load(&[&stream(&dict, program.as_bytes())])
    }

    fn calc_eval(program: &str, outputs: usize) -> Vec<f32> {
        eval(&calc(program, 1, outputs).unwrap(), &[0.5])
    }

    #[test]
    fn exponential() {
        let f = load(&[b"<</FunctionType 2/Domain[0 1]/C0[0 1]/C1[1 0]/N 2>>"]).unwrap();
        assert_eq!((f.inputs(), f.outputs()), (1, 2));
        assert!(close(&eval(&f, &[0.5]), &[0.25, 0.75]));
        // Inputs are clipped to the domain.
        assert!(close(&eval(&f, &[3.0]), &[1.0, 0.0]));
        assert!(close(&eval(&f, &[f32::NAN]), &[0.0, 1.0]));
        // Defaults C0 [0], C1 [1]; the range clips.
        let f = load(&[b"<</FunctionType 2/Domain[0 4]/N 1/Range[0 2]>>"]).unwrap();
        assert!(close(&eval(&f, &[1.5]), &[1.5]));
        assert!(close(&eval(&f, &[3.0]), &[2.0]));
        // A negative power at zero is outside the function's domain: C0, not infinity.
        let f = load(&[b"<</FunctionType 2/Domain[0 1]/N -1>>"]).unwrap();
        assert!(close(&eval(&f, &[0.0]), &[0.0]));
        for bad in [
            &b"<</FunctionType 2/Domain[0 1]>>"[..],
            b"<</FunctionType 2/Domain[0 1 0 1]/N 1>>",
            b"<</FunctionType 2/Domain[0 1]/C0[0 0]/C1[1]/N 1>>",
        ] {
            assert!(load(&[bad]).is_err());
        }
    }

    #[test]
    fn damaged_dictionaries_fail_to_load() {
        for bad in [
            &b"<</FunctionType 2/N 1>>"[..],
            b"<</FunctionType 2/Domain[0]/N 1>>",
            b"<</FunctionType 2/Domain[1 0]/N 1>>",
            b"<</FunctionType 2/Domain[0 /a]/N 1>>",
            b"<</FunctionType 2/Domain 5/N 1>>",
            b"<</FunctionType 7/Domain[0 1]>>",
            b"<</Domain[0 1]/N 1>>",
            b"(not a function)",
            b"<</FunctionType 0/Domain[0 1]/Range[0 1]/Size[2]/BitsPerSample 8>>",
            b"<</FunctionType 4/Domain[0 1]/Range[0 1]>>",
        ] {
            assert!(load(&[bad]).is_err(), "{}", String::from_utf8_lossy(bad));
        }
        assert!(Function::load(&Document::new(), &Object::Int(3)).is_err());
    }

    #[test]
    fn eval_tolerates_short_slices() {
        let f = load(&[b"<</FunctionType 2/Domain[0 1]/C0[0 1]/C1[1 0]/N 1>>"]).unwrap();
        let mut one = [9.0];
        f.eval(&[], &mut one);
        assert_eq!(one, [0.0]);
        f.eval(&[1.0, 5.0], &mut []);
    }

    #[test]
    fn sampled_one_input() {
        let s = stream("/FunctionType 0/Domain[0 1]/Range[0 1]/Size[3]/BitsPerSample 8", &[0, 128, 255]);
        let f = load(&[&s]).unwrap();
        assert!(close(&eval(&f, &[0.0]), &[0.0]));
        assert!(close(&eval(&f, &[0.25]), &[64.0 / 255.0]));
        assert!(close(&eval(&f, &[0.75]), &[(128.0 + 255.0) / 2.0 / 255.0]));
        assert!(close(&eval(&f, &[1.0]), &[1.0]));
        assert!(close(&eval(&f, &[-1.0]), &[0.0]));
        // Decode runs backwards; Encode picks part of the table.
        let s = stream("/FunctionType 0/Domain[0 1]/Range[0 1]/Decode[1 0]/Encode[1 2]/Size[3]/BitsPerSample 8", &[0, 128, 255]);
        let f = load(&[&s]).unwrap();
        assert!(close(&eval(&f, &[0.0]), &[1.0 - 128.0 / 255.0]));
        assert!(close(&eval(&f, &[1.0]), &[0.0]));
        // Data cut short reads as zeros.
        let s = stream("/FunctionType 0/Domain[0 1]/Range[0 1]/Size[3]/BitsPerSample 8", &[255]);
        let f = load(&[&s]).unwrap();
        assert!(close(&eval(&f, &[0.0]), &[1.0]) && close(&eval(&f, &[1.0]), &[0.0]));
    }

    /// A sampled function of one input reading `samples` (on 0..=2^bits-1) packed at `bits`.
    fn packed(bits: usize, samples: &[u32]) -> Function {
        let mut data = vec![0u8; (samples.len() * bits).div_ceil(8)];
        for (i, &v) in samples.iter().enumerate() {
            for b in 0..bits {
                if v >> (bits - 1 - b) & 1 == 1 {
                    let at = i * bits + b;
                    data[at / 8] |= 0x80 >> (at % 8);
                }
            }
        }
        let dict = format!("/FunctionType 0/Domain[0 1]/Range[0 1]/Size[{}]/BitsPerSample {bits}", samples.len());
        load(&[&stream(&dict, &data)]).unwrap()
    }

    #[test]
    fn every_sample_width() {
        for bits in [1, 2, 4, 8, 12, 16, 24, 32] {
            let max = ((1u64 << bits) - 1) as u32;
            let samples = [max, 0, max / 3, max];
            let f = packed(bits, &samples);
            for (i, &v) in samples.iter().enumerate() {
                let want = v as f64 / max as f64;
                let got = eval(&f, &[i as f32 / 3.0])[0];
                assert!((got as f64 - want).abs() < 1e-4, "{bits} bits, sample {i}: {got} for {want}");
            }
        }
        let s = stream("/FunctionType 0/Domain[0 1]/Range[0 1]/Size[2]/BitsPerSample 3", &[0]);
        assert!(load(&[&s]).is_err());
    }

    #[test]
    fn sampled_two_inputs_interpolate_bilinearly() {
        // Corners (0,0)=0, (1,0)=1, (0,1)=1, (1,1)=0: the first input varies fastest.
        let s = stream("/FunctionType 0/Domain[0 1 0 1]/Range[0 1 0 1]/Size[2 2]/BitsPerSample 8", &[0, 255, 255, 0, 255, 0, 0, 255]);
        let f = load(&[&s]).unwrap();
        assert_eq!((f.inputs(), f.outputs()), (2, 2));
        assert!(close(&eval(&f, &[1.0, 0.0]), &[1.0, 0.0]));
        assert!(close(&eval(&f, &[0.0, 1.0]), &[1.0, 0.0]));
        assert!(close(&eval(&f, &[0.5, 0.5]), &[0.5, 0.5]));
        assert!(close(&eval(&f, &[0.25, 0.0]), &[0.25, 0.75]));
        // A size of one along an input holds that input constant.
        let s = stream("/FunctionType 0/Domain[0 1 0 1]/Range[0 1]/Size[2 1]/BitsPerSample 8", &[0, 255]);
        let f = load(&[&s]).unwrap();
        assert!(close(&eval(&f, &[0.5, 0.7]), &[0.5]));
    }

    #[test]
    fn sampled_many_inputs_interpolate_exactly_for_linear_tables() {
        // f = mean of the inputs, sampled at the corners of a 10-dimensional cube: both the
        // multilinear (up to 8 inputs between points) and simplex paths reproduce it.
        let m = 10;
        let samples: Vec<u8> = (0..1u32 << m).map(|c| (c.count_ones() * 255 / m as u32) as u8).collect();
        let dict = format!("/FunctionType 0/Domain[{}]/Range[0 1]/Size[{}]/BitsPerSample 8", "0 1 ".repeat(m), "2 ".repeat(m));
        let f = load(&[&stream(&dict, &samples)]).unwrap();
        for x in [[0.3f32; 10], [0.1, 0.9, 0.5, 0.2, 0.7, 0.0, 1.0, 0.4, 0.6, 0.8], [0.5, 0.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]] {
            let want = x.iter().sum::<f32>() / m as f32;
            assert!((eval(&f, &x)[0] - want).abs() < 0.01, "{x:?}");
        }
    }

    #[test]
    fn sampled_limits() {
        let huge = stream("/FunctionType 0/Domain[0 1 0 1]/Range[0 1]/Size[65536 65536]/BitsPerSample 8", &[0]);
        assert_eq!(load(&[&huge]).unwrap_err(), Error::Limit("sampled function size"));
        let overflow = stream("/FunctionType 0/Domain[0 1 0 1 0 1]/Range[0 1]/Size[4000000 4000000 4000000]/BitsPerSample 8", &[0]);
        assert!(load(&[&overflow]).is_err());
        for dict in [
            "/FunctionType 0/Domain[0 1]/Range[0 1]/Size[0]/BitsPerSample 8",
            "/FunctionType 0/Domain[0 1]/Range[0 1]/Size[2 2]/BitsPerSample 8",
            "/FunctionType 0/Domain[0 1]/Size[2]/BitsPerSample 8",
            "/FunctionType 0/Domain[0 1]/Range[0 1]/Size[2]/BitsPerSample 8/Encode[0]",
            "/FunctionType 0/Domain[0 1]/Range[0 1]/Size[2]/BitsPerSample 8/Decode[0 1 0 1]",
        ] {
            assert!(load(&[&stream(dict, &[0, 0])]).is_err(), "{dict}");
        }
    }

    #[test]
    fn stitching() {
        let f = load(&[
            b"<</FunctionType 3/Domain[0 1]/Functions[2 0 R 3 0 R]/Bounds[0.5]/Encode[0 1 1 0]>>",
            b"<</FunctionType 2/Domain[0 1]/C0[0]/C1[1]/N 1>>",
            b"<</FunctionType 2/Domain[0 1]/C0[10]/C1[20]/N 1>>",
        ])
        .unwrap();
        assert_eq!((f.inputs(), f.outputs()), (1, 1));
        assert!(close(&eval(&f, &[0.25]), &[0.5]));
        assert!(close(&eval(&f, &[0.5]), &[20.0]));
        assert!(close(&eval(&f, &[0.75]), &[15.0]));
        assert!(close(&eval(&f, &[1.0]), &[10.0]));
        assert!(close(&eval(&f, &[-5.0]), &[0.0]));
        // A first subdomain of zero width: its point belongs to the first function.
        let f = load(&[
            b"<</FunctionType 3/Domain[0 1]/Functions[<</FunctionType 2/Domain[0 1]/C0[7]/C1[7]/N 1>> 2 0 R]/Bounds[0]/Encode[0 1 0 1]>>",
            b"<</FunctionType 2/Domain[0 1]/C0[0]/C1[1]/N 1>>",
        ])
        .unwrap();
        assert!(close(&eval(&f, &[0.0]), &[7.0]));
        assert!(close(&eval(&f, &[0.5]), &[0.5]));
        for bad in [
            &b"<</FunctionType 3/Domain[0 1]/Functions[2 0 R 2 0 R]/Bounds[]/Encode[0 1 0 1]>>"[..],
            b"<</FunctionType 3/Domain[0 1]/Functions[2 0 R 2 0 R]/Bounds[0.5]/Encode[0 1]>>",
            b"<</FunctionType 3/Domain[0 1]/Functions[2 0 R 2 0 R 2 0 R]/Bounds[0.6 0.4]/Encode[0 1 0 1 0 1]>>",
            b"<</FunctionType 3/Domain[0 1]/Functions[]/Bounds[]/Encode[]>>",
            b"<</FunctionType 3/Domain[0 1]/Functions[2 0 R 3 0 R]/Bounds[0.5]/Encode[0 1 0 1]>>",
        ] {
            assert!(
                load(&[bad, b"<</FunctionType 2/Domain[0 1]/N 1>>", b"<</FunctionType 2/Domain[0 1]/C0[0 0]/C1[1 1]/N 1>>"]).is_err(),
                "{}",
                String::from_utf8_lossy(bad)
            );
        }
    }

    #[test]
    fn stitching_cycles_stop_at_the_depth_limit() {
        let err = load(&[b"<</FunctionType 3/Domain[0 1]/Functions[1 0 R]/Bounds[]/Encode[0 1]>>"]).unwrap_err();
        assert_eq!(err, Error::Limit("functions nested too deep"));
    }

    #[test]
    fn calculator_arithmetic() {
        let cases: &[(&str, f32)] = &[
            ("-3 abs", 3.0),
            ("-2.5 abs", 2.5),
            ("1 2 add", 3.0),
            ("0.5 0.25 add", 0.75),
            ("1 1 atan", 45.0),
            ("0 -1 atan", 180.0),
            ("-1 0 atan", 270.0),
            ("1.2 ceiling", 2.0),
            ("-1.2 ceiling", -1.0),
            ("60 cos", 0.5),
            ("3.7 cvi", 3.0),
            ("-3.7 cvi", -3.0),
            ("3 cvr", 3.0),
            ("7 2 div", 3.5),
            ("2 3 exp", 8.0),
            ("9 0.5 exp", 3.0),
            ("-1.5 floor", -2.0),
            ("7 2 idiv", 3.0),
            ("-7 2 idiv", -3.0),
            ("2.718281828 ln", 1.0),
            ("100 log", 2.0),
            ("-7 3 mod", -1.0),
            ("7 3 mod", 1.0),
            ("3 4 mul", 12.0),
            ("0.5 4 mul", 2.0),
            ("5 neg", -5.0),
            ("-2.5 neg", 2.5),
            ("2.5 round", 3.0),
            ("-2.5 round", -2.0),
            ("30 sin", 0.5),
            ("16 sqrt", 4.0),
            ("5 3 sub", 2.0),
            ("-3.7 truncate", -3.0),
            // Integer results that overflow become reals.
            ("2147483647 1 add 2147483647 sub", 1.0),
            ("2147483647 2 mul 4294967296 div", 1.0),
        ];
        for &(program, want) in cases {
            let got = calc_eval(&format!("{{ pop {program} }}"), 1);
            assert!((got[0] - want).abs() < 1e-3 * want.abs().max(1.0), "{program}: {got:?}, want {want}");
        }
    }

    #[test]
    fn calculator_logic_and_conditionals() {
        let cases: &[(&str, f32)] = &[
            ("12 10 and", 8.0),
            ("12 10 or", 14.0),
            ("12 10 xor", 6.0),
            ("5 not", -6.0),
            ("1 3 bitshift", 8.0),
            ("8 -2 bitshift", 2.0),
            ("1 40 bitshift", 0.0),
            ("true false and {1} {0} ifelse", 0.0),
            ("true false or {1} {0} ifelse", 1.0),
            ("true true xor {1} {0} ifelse", 0.0),
            ("false not {1} {0} ifelse", 1.0),
            ("2 2.0 eq {1} {0} ifelse", 1.0),
            ("2 3 eq {1} {0} ifelse", 0.0),
            ("true 1 eq {1} {0} ifelse", 0.0),
            ("true true eq {1} {0} ifelse", 1.0),
            ("2 3 ne {1} {0} ifelse", 1.0),
            ("3 3 ge {1} {0} ifelse", 1.0),
            ("3 3 gt {1} {0} ifelse", 0.0),
            ("2 3 le {1} {0} ifelse", 1.0),
            ("3 2 lt {1} {0} ifelse", 0.0),
            ("5 true {1 add} if", 6.0),
            ("5 false {1 add} if", 5.0),
            ("1 true {true {10} {20} ifelse} {30} ifelse add", 11.0),
            ("1 false {true {10} {20} ifelse} {false {40} if 30} ifelse add", 31.0),
        ];
        for &(program, want) in cases {
            let got = calc_eval(&format!("{{ pop {program} }}"), 1);
            assert!((got[0] - want).abs() < 1e-6, "{program}: {got:?}, want {want}");
        }
        // The input decides.
        let f = calc("{ 0.5 gt { 1 } { 0 } ifelse }", 1, 1).unwrap();
        assert_eq!(eval(&f, &[0.7]), [1.0]);
        assert_eq!(eval(&f, &[0.3]), [0.0]);
    }

    #[test]
    fn calculator_stack_operators() {
        assert_eq!(calc_eval("{ pop 1 2 2 copy }", 4), [1.0, 2.0, 1.0, 2.0]);
        assert_eq!(calc_eval("{ pop 1 2 0 copy }", 2), [1.0, 2.0]);
        assert_eq!(calc_eval("{ dup }", 2), [0.5, 0.5]);
        assert_eq!(calc_eval("{ pop 1 2 exch }", 2), [2.0, 1.0]);
        assert_eq!(calc_eval("{ pop 1 2 3 1 index }", 4), [1.0, 2.0, 3.0, 2.0]);
        assert_eq!(calc_eval("{ pop 1 2 3 0 index }", 4), [1.0, 2.0, 3.0, 3.0]);
        assert_eq!(calc_eval("{ pop 1 2 pop }", 1), [1.0]);
        assert_eq!(calc_eval("{ pop 1 2 3 3 1 roll }", 3), [3.0, 1.0, 2.0]);
        assert_eq!(calc_eval("{ pop 1 2 3 3 -1 roll }", 3), [2.0, 3.0, 1.0]);
        assert_eq!(calc_eval("{ pop 1 2 3 3 4 roll }", 3), [3.0, 1.0, 2.0]);
        assert_eq!(calc_eval("{ pop 1 2 3 0 1 roll }", 3), [1.0, 2.0, 3.0]);
        // Results are the top of the stack; anything under them is left.
        assert_eq!(calc_eval("{ pop 9 1 2 }", 2), [1.0, 2.0]);
        let f = calc("{ dup 3 1 roll mul exch dup mul }", 2, 2).unwrap();
        assert!(close(&eval(&f, &[0.5, 0.25]), &[0.125, 0.0625]));
    }

    #[test]
    fn calculator_errors_give_the_range_minimum() {
        for program in [
            "{ pop 1 0 div }",
            "{ pop 1 0 idiv }",
            "{ pop 1 0 mod }",
            "{ pop -2147483648 -1 idiv }",
            "{ pop 1.5 2 idiv }",
            "{ pop 0 0 atan }",
            "{ pop 0 ln }",
            "{ pop -1 log }",
            "{ pop -1 sqrt }",
            "{ pop 10 400 exp }",
            "{ pop 10 20 exp cvi }",
            "{ pop true 1 add }",
            "{ pop true abs }",
            "{ pop 1.5 not }",
            "{ pop 1 true and }",
            "{ pop true 2 lt }",
            "{ pop pop }",
            "{ pop }",
            "{ pop true }",
            "{ pop 1 { 2 } if }",
            "{ pop 1 5 copy }",
            "{ pop 1 -1 copy }",
            "{ pop 1 5 index }",
            "{ pop 1 2 5 1 roll }",
            "{ pop 1 2 2 1.5 roll }",
            "{ pop 1 2 3 bitshift 1.0 bitshift }",
        ] {
            assert_eq!(eval(&calc(program, 1, 1).unwrap(), &[0.5]), [-1000.0], "{program}");
        }
        // Too deep a stack: 100 values fit (the input and 99 more), 101 don't.
        let fits = format!("{{ {} }}", "dup ".repeat(99));
        assert_eq!(eval(&calc(&fits, 1, 1).unwrap(), &[0.5]), [0.5]);
        let past = format!("{{ {} }}", "dup ".repeat(100));
        assert_eq!(eval(&calc(&past, 1, 1).unwrap(), &[0.5]), [-1000.0]);
        let copy = calc("{ dup 2 copy 4 copy 8 copy 16 copy 32 copy 64 copy }", 1, 1).unwrap();
        assert_eq!(eval(&copy, &[0.5]), [-1000.0]);
        // The result is clipped to the range.
        let f = load(&[&stream("/FunctionType 4/Domain[0 1]/Range[0 1 2 3]", b"{ 5 -5 }")]).unwrap();
        assert_eq!(eval(&f, &[0.0]), [1.0, 2.0]);
        let f = load(&[&stream("/FunctionType 4/Domain[0 1]/Range[0.25 1]", b"{ pop 1 0 div }")]).unwrap();
        assert_eq!(eval(&f, &[0.0]), [0.25]);
    }

    #[test]
    fn calculator_programs_that_do_not_parse() {
        for program in [
            "pop 1",
            "{ pop 1",
            "{ pop 1 frobnicate }",
            "{ pop { 1 } }",
            "{ pop true { 1 } { 2 } if }",
            "{ pop (string) }",
            "{ pop /name }",
            "{ pop [ 1 ] }",
            "",
        ] {
            assert!(calc(program, 1, 1).is_err(), "{program}");
        }
        let deep = format!("{{ {} }}", "true { ".repeat(200));
        assert_eq!(calc(&deep, 1, 1).unwrap_err(), Error::Limit("calculator procedures nested too deep"));
        let long = format!("{{ {} }}", "1 pop ".repeat(MAX_OPS));
        assert_eq!(calc(&long, 1, 1).unwrap_err(), Error::Limit("calculator function too long"));
        // Comments and line breaks are white-space.
        let f = calc("{ % a comment\n pop\r\n 2 }", 1, 1).unwrap();
        assert_eq!(eval(&f, &[0.0]), [2.0]);
    }

    #[test]
    fn function_arrays() {
        let d = doc(&[
            b"[2 0 R 3 0 R 4 0 R]",
            b"<</FunctionType 2/Domain[0 1]/C0[0]/C1[1]/N 1>>",
            b"<</FunctionType 2/Domain[0 1]/C0[1]/C1[0]/N 1>>",
            b"<</FunctionType 2/Domain[0 1]/C0[0.5 9]/C1[0.5 9]/N 1>>",
            b"[2 0 R]",
            b"[]",
            b"<</FunctionType 2/Domain[0 1]/C0[0 0 0]/C1[1 1 1]/N 1>>",
        ]);
        let three = Functions::load(&d, &obj(1)).unwrap();
        assert_eq!(three.outputs(), 3);
        let mut out = [0.0; 3];
        three.eval(&[0.25], &mut out);
        assert_eq!(out, [0.25, 0.75, 0.5]);
        // Fewer outputs than functions: the rest are left out.
        let mut two = [0.0; 2];
        three.eval(&[0.25], &mut two);
        assert_eq!(two, [0.25, 0.75]);
        let one = Functions::load(&d, &obj(5)).unwrap();
        assert_eq!(one.outputs(), 1);
        assert!(Functions::load(&d, &obj(6)).is_err());
        let single = Functions::load(&d, &obj(7)).unwrap();
        assert_eq!(single.outputs(), 3);
        single.eval(&[1.0], &mut out);
        assert_eq!(out, [1.0; 3]);
        assert!(Functions::load(&d, &Object::Null).is_err());
    }
}
