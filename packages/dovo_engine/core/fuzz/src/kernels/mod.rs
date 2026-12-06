//! Twin checks of the C kernels (`../../kernels/av`, `../../kernels/base`, `../../kernels/draw`, `../../kernels/image`): each `kernel_*` target
//! runs a kernel and its plain Rust twin on the same fuzzed arguments and buffers and fails on any
//! difference in what they write. The twins are written from the specifications and the kernels'
//! documented contracts in safe, sample-at-a-time Rust, so they share no code with the C they
//! check.
//!
//! Buffers hold exactly the samples a kernel may read or write (its block plus the margins its
//! filter taps reach), each in its own allocation, so the address sanitizer reports any access
//! past them. Arguments stay inside the ranges the decoders pass (documented with each target);
//! inside those ranges every value, including the extremes, is fair game.

mod audio;
mod canvas;
mod compose;
mod crc;
mod edge;
mod jpeg;
mod mc;
mod transform;
mod vp9;

/// One kernel target's check of one call.
pub type Check = fn(&mut Input);

/// The kernel targets: name and the check it runs.
pub const KERNEL_TARGETS: &[(&str, Check)] = &[
    ("kernel_transform", transform::check),
    ("kernel_edge_filter", edge::check),
    ("kernel_mc", mc::check),
    ("kernel_vp9_itx", vp9::check_itx),
    ("kernel_vp9_filter", vp9::check_filter),
    ("kernel_audio", audio::check),
    ("kernel_crc32", crc::check),
    ("kernel_jpeg", jpeg::check),
    ("kernel_compose", compose::check),
    ("kernel_canvas", canvas::check),
];

/// Runs one input of kernel target `name`: a series of kernel calls until the input runs out.
pub fn fuzz_kernel(name: &str, data: &[u8]) {
    let (_, check) = KERNEL_TARGETS.iter().find(|(n, _)| *n == name).expect("kernel target listed");
    let mut input = Input::new(data);
    for _ in 0..64 {
        if input.done() {
            break;
        }
        check(&mut input);
    }
}

/// Fuzzer bytes read as arguments and sample values; past the end every read is zero.
pub struct Input<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Input<'a> {
    pub fn new(data: &'a [u8]) -> Input<'a> {
        Input { data, pos: 0 }
    }
    pub fn done(&self) -> bool {
        self.pos >= self.data.len()
    }
    pub fn u8(&mut self) -> u8 {
        let b = self.data.get(self.pos).copied().unwrap_or(0);
        self.pos += 1;
        b
    }
    pub fn u16(&mut self) -> u16 {
        u16::from_le_bytes([self.u8(), self.u8()])
    }
    pub fn u32(&mut self) -> u32 {
        u32::from_le_bytes([self.u8(), self.u8(), self.u8(), self.u8()])
    }
    /// True about one time in `n`.
    pub fn one_in(&mut self, n: u8) -> bool {
        self.u8().is_multiple_of(n)
    }
    pub fn bool(&mut self) -> bool {
        self.u8() & 1 != 0
    }
    /// A value in lo..=hi.
    pub fn range(&mut self, lo: i64, hi: i64) -> i64 {
        let span = (hi - lo + 1) as u64;
        let v = if span <= 256 {
            self.u8() as u64
        } else if span <= 65536 {
            self.u16() as u64
        } else {
            ((self.u32() as u64) << 32) | self.u32() as u64
        };
        lo + (v % span) as i64
    }
    /// A value in lo..=hi, often one of the ends or next to them (edge and saturation cases).
    pub fn edgy(&mut self, lo: i64, hi: i64) -> i64 {
        match self.u8() % 8 {
            0 => lo,
            1 => hi,
            2 => (lo + 1).min(hi),
            3 => (hi - 1).max(lo),
            4 => 0.clamp(lo, hi),
            _ => self.range(lo, hi),
        }
    }
    /// One of `choices`.
    pub fn pick<T: Copy>(&mut self, choices: &[T]) -> T {
        choices[self.u8() as usize % choices.len()]
    }
}

/// How far a kernel may reach around its block: samples left of, above, right of and below it.
#[derive(Clone, Copy, Default)]
pub struct Margin {
    pub left: usize,
    pub top: usize,
    pub right: usize,
    pub bottom: usize,
}

impl Margin {
    pub const NONE: Margin = Margin { left: 0, top: 0, right: 0, bottom: 0 };
}

/// A w x h block with its margins in one tight allocation: rows `stride` apart, the last row
/// ending at the block's right margin.
#[derive(Clone)]
pub struct Plane<T> {
    pub data: Vec<T>,
    pub origin: usize,
    pub stride: usize,
}

impl<T: Copy> Plane<T> {
    /// Samples from `sample`, rows padded by up to 7 unused samples (strides wider than the
    /// area, as pictures have).
    pub fn new(input: &mut Input, w: usize, h: usize, m: Margin, mut sample: impl FnMut(&mut Input) -> T) -> Self {
        let span = m.left + w + m.right;
        let rows = m.top + h + m.bottom;
        let stride = span + input.range(0, 7) as usize;
        let len = if rows == 0 || span == 0 { 0 } else { (rows - 1) * stride + span };
        let data = (0..len).map(|_| sample(input)).collect();
        Plane { data, origin: m.top * stride + m.left, stride }
    }

    pub fn ptr(&mut self) -> *mut T {
        self.data.as_mut_ptr().wrapping_add(self.origin)
    }

    /// The index of sample (x, y) of the block (negative into the margins).
    pub fn at(&self, x: isize, y: isize) -> usize {
        (self.origin as isize + y * self.stride as isize + x) as usize
    }
}

/// Fails with the first difference between what the kernel and its twin wrote.
pub fn same<T: PartialEq + std::fmt::Debug>(what: &str, kernel: &[T], twin: &[T]) {
    assert_eq!(kernel.len(), twin.len(), "{what}: lengths differ");
    if let Some(i) = kernel.iter().zip(twin).position(|(a, b)| a != b) {
        panic!("{what}: differs at {i}: kernel {:?}, twin {:?}", kernel[i], twin[i]);
    }
}

pub fn clamp_u8(v: i32) -> u8 {
    v.clamp(0, 255) as u8
}

#[cfg(test)]
mod tests {
    /// The committed kernel seeds (among them the inputs of every fixed finding) replay clean:
    /// here without sanitizers, in the fuzz runs with them.
    #[test]
    fn committed_kernel_seeds_replay() {
        let seeds = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("seeds");
        for (name, _) in super::KERNEL_TARGETS {
            let Ok(dir) = std::fs::read_dir(seeds.join(name)) else { continue };
            for file in dir {
                super::fuzz_kernel(name, &std::fs::read(file.unwrap().path()).unwrap());
            }
        }
    }
}
