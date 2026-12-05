//! WebP lossless (VP8L) decoding, from the format's specification (RFC 9649).
//!
//! A lossless stream is an ARGB image coded with prefix codes, LZ77 back-references and a
//! colour cache, after up to four transforms (predictor, cross-colour, subtract-green, colour
//! indexing) that the decoder undoes in reverse order. Each transform's side information, the
//! map of which prefix codes apply where ("meta codes") and the colour table are themselves
//! images coded the same way.
//!
//! Where the specification leaves damaged data open, the format's reference decoder is followed:
//! a stream that reads past its end fails (but a lossless alpha plane coded only through a colour
//! table may end inside its last code, see [`Stream::lenient_end`]), and predictor modes 14 and
//! 15 predict black, as mode 0.

use crate::formats::Error;

/// First byte of a lossless bitstream.
const SIGNATURE: u8 = 0x2f;
const LITERALS: usize = 256;
const LENGTH_CODES: usize = 24;
const DISTANCE_CODES: usize = 40;
const MAX_CACHE_BITS: u32 = 11;
const MAX_CODE_LENGTH: usize = 15;
/// Bits the first level of a prefix-code table looks up.
const ROOT_BITS: u32 = 8;

/// The order code lengths of the code-length code are stored in.
const CODE_LENGTH_ORDER: [usize; 19] = [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

/// Distance codes 1 to 120 as (x, y) offsets: x pixels to the left (negative: right), y rows up
/// (RFC 9649 section 4.2.2, figure 20).
#[rustfmt::skip]
const DISTANCE_MAP: [(i8, i8); 120] = [
    (0, 1), (1, 0), (1, 1), (-1, 1), (0, 2), (2, 0), (1, 2), (-1, 2), (2, 1), (-2, 1), (2, 2), (-2, 2), (0, 3), (3, 0),
    (1, 3), (-1, 3), (3, 1), (-3, 1), (2, 3), (-2, 3), (3, 2), (-3, 2), (0, 4), (4, 0), (1, 4), (-1, 4), (4, 1), (-4, 1),
    (3, 3), (-3, 3), (2, 4), (-2, 4), (4, 2), (-4, 2), (0, 5), (3, 4), (-3, 4), (4, 3), (-4, 3), (5, 0), (1, 5), (-1, 5),
    (5, 1), (-5, 1), (2, 5), (-2, 5), (5, 2), (-5, 2), (4, 4), (-4, 4), (3, 5), (-3, 5), (5, 3), (-5, 3), (0, 6), (6, 0),
    (1, 6), (-1, 6), (6, 1), (-6, 1), (2, 6), (-2, 6), (6, 2), (-6, 2), (4, 5), (-4, 5), (5, 4), (-5, 4), (3, 6), (-3, 6),
    (6, 3), (-6, 3), (0, 7), (7, 0), (1, 7), (-1, 7), (5, 5), (-5, 5), (7, 1), (-7, 1), (4, 6), (-4, 6), (6, 4), (-6, 4),
    (2, 7), (-2, 7), (7, 2), (-7, 2), (3, 7), (-3, 7), (7, 3), (-7, 3), (5, 6), (-5, 6), (6, 5), (-6, 5), (8, 0), (4, 7),
    (-4, 7), (7, 4), (-7, 4), (8, 1), (8, 2), (6, 6), (-6, 6), (8, 3), (5, 7), (-5, 7), (7, 5), (-7, 5), (8, 4), (6, 7),
    (-6, 7), (7, 6), (-7, 6), (8, 5), (7, 7), (-7, 7), (8, 6), (8, 7),
];

/// A lossless stream's header: picture size and whether the encoder says alpha is used.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Header {
    pub width: usize,
    pub height: usize,
    pub alpha: bool,
}

/// Reads the 5-byte header (signature, 14-bit width and height less one, alpha hint, version 0).
pub(crate) fn header(data: &[u8]) -> Option<Header> {
    if data.len() < 5 || data[0] != SIGNATURE || data[4] >> 5 != 0 {
        return None;
    }
    let v = u32::from_le_bytes([data[1], data[2], data[3], data[4]]);
    Some(Header { width: (v & 0x3fff) as usize + 1, height: ((v >> 14) & 0x3fff) as usize + 1, alpha: (v >> 28) & 1 == 1 })
}

/// Least-significant-bit-first reader over a 64-bit window that holds the 8 bytes before `pos`.
///
/// Past the end the window stops moving: a stream has read past its end once `used` passes 64
/// with every byte in the window (streams under 8 bytes get a window padded with zeros), and
/// reads by `read` then return 0. The window and these rules are the reference decoder's, so a
/// damaged stream that ends inside a code decodes the same here.
struct Bits<'a> {
    data: &'a [u8],
    window: u64,
    pos: usize,
    used: u32,
    eos: bool,
}

impl<'a> Bits<'a> {
    fn new(data: &'a [u8]) -> Bits<'a> {
        let n = data.len().min(8);
        let window = data[..n].iter().rev().fold(0u64, |w, &b| (w << 8) | b as u64);
        Bits { data, window, pos: n, used: 0, eos: false }
    }

    #[inline(always)]
    fn peek(&self) -> u32 {
        (self.window >> (self.used & 63)) as u32
    }

    #[inline(always)]
    fn skip(&mut self, n: u32) {
        self.used += n;
    }

    /// Whether the reads so far took bits past the end (the flag, or the window passed).
    #[inline(always)]
    fn past_end(&self) -> bool {
        self.eos || (self.pos == self.data.len() && self.used > 64)
    }

    fn set_eos(&mut self) {
        self.eos = true;
        self.used = 0;
    }

    fn shift_bytes(&mut self) {
        while self.used >= 8 && self.pos < self.data.len() {
            self.window = (self.window >> 8) | (self.data[self.pos] as u64) << 56;
            self.pos += 1;
            self.used -= 8;
        }
        if self.past_end() {
            self.set_eos();
        }
    }

    /// Makes at least 32 bits ready to peek.
    #[inline(always)]
    fn fill(&mut self) {
        if self.used >= 32 {
            if self.pos + 8 < self.data.len() {
                let w = u32::from_le_bytes([self.data[self.pos], self.data[self.pos + 1], self.data[self.pos + 2], self.data[self.pos + 3]]);
                self.window = (self.window >> 32) | (w as u64) << 32;
                self.pos += 4;
                self.used -= 32;
            } else {
                self.shift_bytes();
            }
        }
    }

    /// `n` (at most 24) bits as a number, the first bit lowest.
    fn read(&mut self, n: u32) -> u32 {
        if self.eos || n > 24 {
            self.set_eos();
            return 0;
        }
        let v = self.peek() & ((1u32 << n) - 1);
        self.used += n;
        self.shift_bytes();
        v
    }

    /// A symbol of the prefix code whose table starts at `t[0]`.
    #[inline(always)]
    fn symbol(&mut self, t: &[u32]) -> u32 {
        let e = t[(self.peek() & 0xff) as usize];
        let len = e >> 16;
        if len <= ROOT_BITS {
            self.skip(len);
            return e & 0xffff;
        }
        self.skip(ROOT_BITS);
        let sub = (e & 0xffff) as usize + (self.peek() & ((1 << (len - ROOT_BITS)) - 1)) as usize;
        let e = t[sub];
        self.skip(e >> 16);
        e & 0xffff
    }
}

/// Counts of each code length (index 0 unused) and whether the lengths make a usable code: one
/// symbol (decoded from no bits) or a complete prefix code.
fn length_counts(lengths: &[u8]) -> Option<[u32; MAX_CODE_LENGTH + 1]> {
    let mut count = [0u32; MAX_CODE_LENGTH + 1];
    for &l in lengths {
        count[l as usize] += 1;
    }
    let used: u32 = count[1..].iter().sum();
    let kraft: u64 = (1..=MAX_CODE_LENGTH).map(|l| (count[l] as u64) << (MAX_CODE_LENGTH - l)).sum();
    (used == 1 || (used > 1 && kraft == 1 << MAX_CODE_LENGTH)).then_some(count)
}

/// Appends the decoding table of a code with these lengths to `out` (validated by
/// [`length_counts`]): 256 first-level entries for the low 8 bits, then second-level tables for
/// longer codes. An entry is `value | length << 16`; a first-level entry whose length is over 8
/// points at a second-level table (its value is the table's offset from the first entry, its
/// length 8 plus the bits the table looks up).
fn build_table(lengths: &[u8], count: &[u32; MAX_CODE_LENGTH + 1], out: &mut Vec<u32>) {
    let base = out.len();
    let root = 1usize << ROOT_BITS;
    if count[1..].iter().sum::<u32>() == 1 {
        let symbol = lengths.iter().position(|&l| l != 0).unwrap_or(0) as u32;
        out.resize(base + root, symbol);
        return;
    }
    out.resize(base + root, 0);
    // Symbols sorted by length, then value: canonical codes are handed out in that order.
    let mut start = [0usize; MAX_CODE_LENGTH + 2];
    for l in 1..=MAX_CODE_LENGTH {
        start[l + 1] = start[l] + count[l] as usize;
    }
    let mut sorted = vec![0u16; start[MAX_CODE_LENGTH + 1]];
    let mut next = start;
    for (s, &l) in lengths.iter().enumerate() {
        if l != 0 {
            sorted[next[l as usize]] = s as u16;
            next[l as usize] += 1;
        }
    }
    let mut code = 0u32; // canonical code of the current symbol, first bit highest
    let mut left = *count; // codes of each length not placed yet
    let mut sub_root = usize::MAX; // first-level slot of the second-level table being filled
    let mut sub_start = 0usize;
    let mut sub_bits = 0u32;
    let mut i = 0;
    for len in 1..=MAX_CODE_LENGTH as u32 {
        for _ in 0..count[len as usize] {
            let symbol = sorted[i] as u32;
            i += 1;
            let rev = code.reverse_bits() >> (32 - len);
            if len <= ROOT_BITS {
                let mut k = rev as usize;
                while k < root {
                    out[base + k] = symbol | len << 16;
                    k += 1 << len;
                }
            } else {
                let slot = (rev & 0xff) as usize;
                if slot != sub_root {
                    // A new second-level table: the codes under this prefix come next in canonical
                    // order, so it is as deep as it takes for the codes left to fill it.
                    let mut bits = len - ROOT_BITS;
                    let mut room = 1i64 << bits;
                    let mut l = len as usize;
                    while l < MAX_CODE_LENGTH {
                        room -= left[l] as i64;
                        if room <= 0 {
                            break;
                        }
                        l += 1;
                        bits += 1;
                        room <<= 1;
                    }
                    sub_root = slot;
                    sub_start = out.len();
                    sub_bits = bits;
                    out.resize(sub_start + (1 << bits), 0);
                    out[base + slot] = (sub_start - base) as u32 | (ROOT_BITS + bits) << 16;
                }
                let step = 1usize << (len - ROOT_BITS);
                let mut k = (rev >> ROOT_BITS) as usize;
                while k < 1 << sub_bits {
                    out[sub_start + k] = symbol | (len - ROOT_BITS) << 16;
                    k += step;
                }
            }
            left[len as usize] -= 1;
            code += 1;
        }
        code <<= 1;
    }
}

/// One meta code's five prefix codes (green + lengths + cache, red, blue, alpha, distance) as
/// offsets into the shared table store.
#[derive(Clone, Copy, Debug, Default)]
struct Group {
    tables: [usize; 5],
    /// Red, blue and alpha are each one symbol: a literal is this ARGB with green filled in.
    literal: Option<u32>,
}

/// The prefix codes of one coded image.
struct Codes {
    tables: Vec<u32>,
    groups: Vec<Group>,
    /// Red, blue and alpha are one symbol each in every group the reference decoder keeps: the
    /// ones the entropy image uses when it numbers over 1000 or over the image's pixels, else
    /// every group up to the highest it numbers.
    single_rba: bool,
    /// The entropy image (group index of each tile), its width in tiles and the tile size bits.
    meta: Option<(Vec<u32>, usize, u32)>,
    cache_bits: u32,
}

impl Codes {
    #[inline(always)]
    fn group_at(&self, x: usize, y: usize) -> &Group {
        match &self.meta {
            Some((map, tiles, bits)) => &self.groups[map[(y >> bits) * tiles + (x >> bits)] as usize],
            None => &self.groups[0],
        }
    }

    /// Bits of `x` that are 0 at the start of each tile.
    fn tile_mask(&self) -> usize {
        self.meta.as_ref().map_or(usize::MAX, |m| (1 << m.2) - 1)
    }
}

/// A transform, in the order the stream lists it; decoding undoes them in reverse.
enum Transform {
    /// Per-tile prediction modes (green of each tile's pixel), for an image `width` wide.
    Predictor {
        bits: u32,
        width: usize,
        modes: Vec<u32>,
    },
    /// Per-tile multipliers (blue: green to red, green: green to blue, red: red to blue).
    CrossColour {
        bits: u32,
        width: usize,
        data: Vec<u32>,
    },
    SubtractGreen {
        width: usize,
    },
    /// Colour table (256 entries, the ones past the table transparent black); `bits` is how many
    /// pixels each coded pixel packs (as a shift), `width` the width they unpack to.
    ColourIndex {
        bits: u32,
        width: usize,
        table: Box<[u32; 256]>,
    },
}

/// How a stream is decoded.
pub(crate) struct Stream {
    /// Bytes of the largest table store and coded image allowed.
    pub max_bytes: u64,
    /// An alpha plane coded through a colour table alone, with one symbol each for red, blue and
    /// alpha and no colour cache, may read past its end in its last code (the reference decoder
    /// takes the plane when every pixel was reached).
    pub lenient_end: bool,
}

/// Decodes the lossless picture in a VP8L chunk (header included), calling `f(y, argb)` with each
/// row of final pixels in order until it returns false. On damage, the rows decoded before it
/// have been given.
pub(crate) fn decode(data: &[u8], max_bytes: u64, f: impl FnMut(usize, &[u32]) -> bool) -> Result<(), Error> {
    let mut bits = Bits::new(data);
    let h = header(data).ok_or(Error::Invalid("not a lossless WebP stream"))?;
    bits.read(8);
    bits.read(14);
    bits.read(14);
    bits.read(1);
    bits.read(3);
    decode_image(&mut bits, h.width, h.height, &Stream { max_bytes, lenient_end: false }, f)
}

/// Decodes the lossless stream of an alpha plane (no header), as `decode` does: the plane is the
/// green channel.
pub(crate) fn decode_alpha(data: &[u8], width: usize, height: usize, max_bytes: u64, f: impl FnMut(usize, &[u32]) -> bool) -> Result<(), Error> {
    let mut bits = Bits::new(data);
    decode_image(&mut bits, width, height, &Stream { max_bytes, lenient_end: true }, f)
}

/// Coded pixels from this many on are entropy-decoded on a thread of their own while the
/// transforms are undone on the caller's, rows passing between them in batches.
const PIPELINE_PIXELS: usize = 1 << 20;
/// Coded pixels a batch holds at least.
const BATCH_PIXELS: usize = 1 << 16;

fn decode_image(bits: &mut Bits<'_>, width: usize, height: usize, stream: &Stream, mut f: impl FnMut(usize, &[u32]) -> bool) -> Result<(), Error> {
    let mut transforms = Vec::new();
    let mut seen = 0u32;
    let mut coded_width = width;
    while bits.read(1) == 1 {
        let kind = bits.read(2);
        if seen & (1 << kind) != 0 {
            return Err(Error::Invalid("lossless transform repeated"));
        }
        seen |= 1 << kind;
        let t = match kind {
            0 | 1 => {
                let b = bits.read(3) + 2;
                let data = sub_image(bits, coded_width.div_ceil(1 << b), height.div_ceil(1 << b), stream)?;
                if kind == 0 {
                    Transform::Predictor { bits: b, width: coded_width, modes: data }
                } else {
                    Transform::CrossColour { bits: b, width: coded_width, data }
                }
            }
            2 => Transform::SubtractGreen { width: coded_width },
            _ => {
                let colours = bits.read(8) as usize + 1;
                let b = match colours {
                    17.. => 0,
                    5.. => 1,
                    3.. => 2,
                    _ => 3,
                };
                let coded = sub_image(bits, colours, 1, stream)?;
                let mut table = Box::new([0u32; 256]);
                let mut prev = 0u32;
                for (t, &c) in table.iter_mut().zip(&coded) {
                    prev = add_pixels(c, prev);
                    *t = prev;
                }
                let t = Transform::ColourIndex { bits: b, width: coded_width, table };
                coded_width = coded_width.div_ceil(1 << b);
                t
            }
        };
        transforms.push(t);
    }
    let cache_bits = read_cache_bits(bits)?;
    let codes = read_codes(bits, coded_width, height, cache_bits, true, stream)?;
    if 4 * coded_width as u64 * height as u64 > stream.max_bytes {
        return Err(Error::TooLarge(dovo_base::pixels::PictureError::Memory));
    }
    let lenient = stream.lenient_end && transforms.len() == 1 && matches!(transforms[0], Transform::ColourIndex { .. }) && cache_bits == 0 && codes.single_rba;
    let mut undo = Undo::new(width, &transforms);
    let pixels = coded_width * height;
    let batch_rows = BATCH_PIXELS.div_ceil(coded_width);
    if pixels < PIPELINE_PIXELS || dovo_base::threads::cores() < 2 {
        let mut out = vec![0u32; pixels];
        let mut y = 0;
        return decode_pixels(bits, coded_width, &codes, &mut out, lenient, batch_rows, |rows| {
            for row in rows.chunks_exact(coded_width) {
                if !undo.row(y, row, 0, &mut f) {
                    return false;
                }
                y += 1;
            }
            true
        })
        .map_err(|e| e.1);
    }
    std::thread::scope(|scope| {
        let (full, batches) = std::sync::mpsc::sync_channel::<Vec<u32>>(4);
        let (back, empties) = std::sync::mpsc::channel::<Vec<u32>>();
        let (codes, transforms) = (&codes, &transforms);
        // The entropy thread also undoes the transforms that work pixel by pixel, the caller's
        // thread the rest (the predictor goes row after row).
        let skip = undo.pixelwise();
        let entropy = scope.spawn(move || {
            let mut out = vec![0u32; pixels];
            let mut y = 0;
            decode_pixels(bits, coded_width, codes, &mut out, lenient, batch_rows, |rows| {
                let mut batch = empties.try_recv().unwrap_or_default();
                batch.clear();
                batch.extend_from_slice(rows);
                for row in batch.chunks_exact_mut(coded_width) {
                    undo_pixelwise(transforms, y, row);
                    y += 1;
                }
                // The caller's thread hangs up when it is told to stop.
                full.send(batch).is_ok()
            })
            .map_err(|e| e.1)
        });
        let mut y = 0;
        'batches: for batch in batches {
            for row in batch.chunks_exact(coded_width) {
                if !undo.row(y, row, skip, &mut f) {
                    break 'batches;
                }
                y += 1;
            }
            let _ = back.send(batch);
        }
        entropy.join().unwrap_or(Err(Error::Invalid("lossless stream")))
    })
}

fn read_cache_bits(bits: &mut Bits<'_>) -> Result<u32, Error> {
    if bits.read(1) == 0 {
        return Ok(0);
    }
    let b = bits.read(4);
    if (1..=MAX_CACHE_BITS).contains(&b) { Ok(b) } else { Err(Error::Invalid("lossless colour cache size")) }
}

/// A transform's data, the colour table or the entropy image: an image with no transforms, its
/// own colour cache and one group of codes.
fn sub_image(bits: &mut Bits<'_>, width: usize, height: usize, stream: &Stream) -> Result<Vec<u32>, Error> {
    let cache_bits = read_cache_bits(bits)?;
    let codes = read_codes(bits, width, height, cache_bits, false, stream)?;
    let mut pixels = vec![0u32; width * height];
    decode_pixels(bits, width, &codes, &mut pixels, false, height, |_| true).map_err(|e| e.1)?;
    Ok(pixels)
}

/// Reads the prefix codes of an image `width` × `height` (and its entropy image when `meta` and
/// the stream has one).
fn read_codes(bits: &mut Bits<'_>, width: usize, height: usize, cache_bits: u32, meta: bool, stream: &Stream) -> Result<Codes, Error> {
    let mut map = None;
    let mut count = 1usize;
    if meta && bits.read(1) == 1 {
        let b = bits.read(3) + 2;
        let tiles = width.div_ceil(1 << b);
        let mut image = sub_image(bits, tiles, height.div_ceil(1 << b), stream)?;
        for p in &mut image {
            *p = (*p >> 8) & 0xffff;
            count = count.max(*p as usize + 1);
        }
        map = Some((image, tiles, b));
    }
    if bits.eos {
        return Err(Error::Truncated);
    }
    // Groups the entropy image uses get tables, numbered in order of first use; the others are
    // read and checked only.
    let mut slot = vec![u32::MAX; count];
    let mut used = 0u32;
    match &mut map {
        Some((image, _, _)) => {
            for p in image.iter_mut() {
                let s = &mut slot[*p as usize];
                if *s == u32::MAX {
                    *s = used;
                    used += 1;
                }
                *p = *s;
            }
        }
        None => {
            slot[0] = 0;
            used = 1;
        }
    }
    let green = LITERALS + LENGTH_CODES + if cache_bits > 0 { 1 << cache_bits } else { 0 };
    let sizes = [green, 256, 256, 256, DISTANCE_CODES];
    let mut lengths = vec![0u8; green];
    let mut tables = Vec::new();
    let mut groups = vec![Group::default(); used as usize];
    let (mut all_single, mut used_single) = (true, true);
    for &s in &slot {
        let mut group = Group::default();
        let mut single = [None; 5];
        for (j, &size) in sizes.iter().enumerate() {
            let count = read_code(bits, &mut lengths[..size])?;
            if count[1..].iter().sum::<u32>() == 1 {
                single[j] = lengths[..size].iter().position(|&l| l != 0).map(|v| v as u32);
            }
            if s != u32::MAX {
                group.tables[j] = tables.len();
                build_table(&lengths[..size], &count, &mut tables);
                if 4 * tables.len() as u64 > stream.max_bytes {
                    return Err(Error::TooLarge(dovo_base::pixels::PictureError::Memory));
                }
            }
        }
        let rba = match (single[1], single[2], single[3]) {
            (Some(r), Some(b), Some(a)) => Some(a << 24 | r << 16 | b),
            _ => None,
        };
        all_single &= rba.is_some();
        if s != u32::MAX {
            used_single &= rba.is_some();
            group.literal = rba;
            groups[s as usize] = group;
        }
    }
    let single_rba = if count > 1000 || count > width * height { used_single } else { all_single };
    Ok(Codes { tables, groups, single_rba, meta: map, cache_bits })
}

/// Reads one prefix code's lengths into `lengths` (its alphabet), checking they make a code.
fn read_code(bits: &mut Bits<'_>, lengths: &mut [u8]) -> Result<[u32; MAX_CODE_LENGTH + 1], Error> {
    lengths.fill(0);
    let bad = Error::Invalid("lossless prefix code");
    if bits.read(1) == 1 {
        // One or two symbols, each one bit long; symbols past the alphabet are left out.
        let two = bits.read(1) == 1;
        let first_bits = if bits.read(1) == 0 { 1 } else { 8 };
        let first = bits.read(first_bits) as usize;
        if let Some(l) = lengths.get_mut(first) {
            *l = 1;
        }
        if two {
            let second = bits.read(8) as usize;
            if let Some(l) = lengths.get_mut(second) {
                *l = 1;
            }
        }
    } else {
        let mut cl = [0u8; 19];
        let n = bits.read(4) as usize + 4;
        for &at in &CODE_LENGTH_ORDER[..n] {
            cl[at] = bits.read(3) as u8;
        }
        read_lengths(bits, &cl, lengths)?;
    }
    if bits.eos {
        return Err(bad);
    }
    length_counts(lengths).ok_or(bad)
}

/// Reads code lengths coded with the code-length code `cl`.
fn read_lengths(bits: &mut Bits<'_>, cl: &[u8; 19], lengths: &mut [u8]) -> Result<(), Error> {
    let bad = Error::Invalid("lossless code lengths");
    let count = length_counts(cl).ok_or(bad)?;
    let mut table = Vec::with_capacity(256);
    build_table(cl, &count, &mut table);
    let n = lengths.len();
    let mut max = if bits.read(1) == 1 {
        let nbits = 2 + 2 * bits.read(3);
        let m = 2 + bits.read(nbits) as usize;
        if m > n {
            return Err(bad);
        }
        m
    } else {
        n
    };
    let mut prev = 8u8;
    let mut i = 0;
    while i < n {
        if max == 0 {
            break;
        }
        max -= 1;
        bits.fill();
        let c = bits.symbol(&table) as u8;
        if c < 16 {
            lengths[i] = c;
            i += 1;
            if c != 0 {
                prev = c;
            }
        } else {
            let (extra, offset, value) = match c {
                16 => (2, 3, prev),
                17 => (3, 3, 0),
                _ => (7, 11, 0),
            };
            let repeat = bits.read(extra) as usize + offset;
            if i + repeat > n {
                return Err(bad);
            }
            lengths[i..i + repeat].fill(value);
            i += repeat;
        }
    }
    Ok(())
}

/// A length or distance from its prefix symbol and extra bits.
#[inline(always)]
fn prefix_value(bits: &mut Bits<'_>, symbol: u32) -> usize {
    if symbol < 4 {
        return symbol as usize + 1;
    }
    let extra = (symbol - 2) >> 1;
    let offset = (2 + (symbol & 1)) << extra;
    (offset + bits.read(extra) + 1) as usize
}

/// The distance in pixels of distance code `code` in an image `width` wide.
#[inline(always)]
fn distance(code: usize, width: usize) -> usize {
    if code > DISTANCE_MAP.len() {
        return code - DISTANCE_MAP.len();
    }
    let (x, y) = DISTANCE_MAP[code - 1];
    let d = y as isize * width as isize + x as isize;
    d.max(1) as usize
}

#[inline(always)]
fn cache_key(argb: u32, bits: u32) -> usize {
    (argb.wrapping_mul(0x1e35a7bd) >> (32 - bits)) as usize
}

/// Decodes the coded pixels of an image `width` wide into `out`, giving `rows` the rows complete
/// so far each time `batch` more are, and the last ones at the end, until it returns false. On
/// damage, returns how many pixels were decoded and the error (the complete rows before it given).
fn decode_pixels(
    bits: &mut Bits<'_>,
    width: usize,
    codes: &Codes,
    out: &mut [u32],
    lenient: bool,
    batch: usize,
    mut rows: impl FnMut(&[u32]) -> bool,
) -> Result<(), (usize, Error)> {
    let mut given = 0;
    let result = decode_pixels_into(bits, width, codes, out, lenient, batch, &mut rows, &mut given);
    let done = match result {
        Ok(false) => return Ok(()),
        Ok(true) => out.len(),
        Err((pos, _)) => pos,
    };
    rows(&out[given * width..done / width * width]);
    result.map(|_| ())
}

#[allow(clippy::too_many_arguments)]
fn decode_pixels_into(
    bits: &mut Bits<'_>,
    width: usize,
    codes: &Codes,
    out: &mut [u32],
    lenient: bool,
    batch: usize,
    rows: &mut impl FnMut(&[u32]) -> bool,
    given: &mut usize,
) -> Result<bool, (usize, Error)> {
    let end = out.len();
    let mask = codes.tile_mask();
    let cache_bits = codes.cache_bits;
    let mut cache = vec![0u32; if cache_bits > 0 { 1 << cache_bits } else { 0 }];
    let cache_start = (LITERALS + LENGTH_CODES) as u32;
    let t = &codes.tables[..];
    let (mut pos, mut col, mut row) = (0usize, 0usize, 0usize);
    let mut cached = 0usize; // pixels inserted into the colour cache so far
    let mut group = codes.group_at(0, 0);
    while pos < end {
        if lenient && bits.eos {
            break;
        }
        if row >= *given + batch {
            if !rows(&out[*given * width..row * width]) {
                return Ok(false);
            }
            *given = row;
        }
        if col & mask == 0 {
            group = codes.group_at(col, row);
        }
        bits.fill();
        let code = bits.symbol(&t[group.tables[0]..]);
        if code < LITERALS as u32 {
            out[pos] = match group.literal {
                Some(arb) => arb | code << 8,
                None => {
                    let r = bits.symbol(&t[group.tables[1]..]);
                    bits.fill();
                    let b = bits.symbol(&t[group.tables[2]..]);
                    let a = bits.symbol(&t[group.tables[3]..]);
                    a << 24 | r << 16 | code << 8 | b
                }
            };
            if !lenient && bits.past_end() {
                break;
            }
            pos += 1;
            col += 1;
            if col == width {
                col = 0;
                row += 1;
                if cache_bits > 0 {
                    for &p in &out[cached..pos] {
                        cache[cache_key(p, cache_bits)] = p;
                    }
                    cached = pos;
                }
            }
        } else if code < cache_start {
            let length = prefix_value(bits, code - LITERALS as u32);
            let dist_symbol = bits.symbol(&t[group.tables[4]..]);
            bits.fill();
            let dist = distance(prefix_value(bits, dist_symbol), width);
            if !lenient && bits.past_end() {
                break;
            }
            if pos < dist || end - pos < length {
                return Err((pos, Error::Invalid("lossless back-reference out of the image")));
            }
            if dist >= length {
                out.copy_within(pos - dist..pos - dist + length, pos);
            } else {
                for i in pos..pos + length {
                    out[i] = out[i - dist];
                }
            }
            pos += length;
            col += length;
            while col >= width {
                col -= width;
                row += 1;
            }
            if col & mask != 0 {
                group = codes.group_at(col, row);
            }
            if cache_bits > 0 {
                for &p in &out[cached..pos] {
                    cache[cache_key(p, cache_bits)] = p;
                }
                cached = pos;
            }
        } else {
            // Colour cache (the alphabet holds no other symbols).
            for &p in &out[cached..pos] {
                cache[cache_key(p, cache_bits)] = p;
            }
            cached = pos;
            out[pos] = cache[(code - cache_start) as usize];
            if !lenient && bits.past_end() {
                break;
            }
            pos += 1;
            col += 1;
            if col == width {
                col = 0;
                row += 1;
                for &p in &out[cached..pos] {
                    cache[cache_key(p, cache_bits)] = p;
                }
                cached = pos;
            }
        }
        if lenient {
            bits.eos = bits.past_end();
        }
    }
    let eos = bits.past_end();
    if eos && (!lenient || pos < end) {
        return Err((pos.min(end), Error::Truncated));
    }
    Ok(true)
}

/// Adds two pixels channel by channel, modulo 256.
#[inline(always)]
fn add_pixels(a: u32, b: u32) -> u32 {
    let ag = (a & 0xff00ff00).wrapping_add(b & 0xff00ff00);
    let rb = (a & 0x00ff00ff).wrapping_add(b & 0x00ff00ff);
    (ag & 0xff00ff00) | (rb & 0x00ff00ff)
}

#[inline(always)]
fn average2(a: u32, b: u32) -> u32 {
    (((a ^ b) & 0xfefefefe) >> 1) + (a & b)
}

#[inline(always)]
fn channel(p: u32, shift: u32) -> i32 {
    ((p >> shift) & 0xff) as i32
}

/// The sum over the channels of |a - b|.
#[inline(always)]
fn distance_sum(a: u32, b: u32) -> i32 {
    (channel(a, 0) - channel(b, 0)).abs()
        + (channel(a, 8) - channel(b, 8)).abs()
        + (channel(a, 16) - channel(b, 16)).abs()
        + (channel(a, 24) - channel(b, 24)).abs()
}

/// Left or top, whichever is nearer (in the sum of channel differences) to left + top - top-left.
#[inline(always)]
fn select(l: u32, t: u32, tl: u32) -> u32 {
    // The estimate's distance to left is the sum of |top - top-left|, to top that of |left - top-left|.
    // Without a branch: the choice follows the picture, so it would mispredict often.
    let pick_left = ((distance_sum(t, tl) - distance_sum(l, tl)) >> 31) as u32;
    (l & pick_left) | (t & !pick_left)
}

#[inline(always)]
fn clamp_add_subtract_full(a: u32, b: u32, c: u32) -> u32 {
    let ch = |s: u32| ((channel(a, s) + channel(b, s) - channel(c, s)).clamp(0, 255) as u32) << s;
    ch(0) | ch(8) | ch(16) | ch(24)
}

#[inline(always)]
fn clamp_add_subtract_half(a: u32, b: u32) -> u32 {
    let ch = |s: u32| {
        let x = channel(a, s);
        ((x + (x - channel(b, s)) / 2).clamp(0, 255) as u32) << s
    };
    ch(0) | ch(8) | ch(16) | ch(24)
}

/// Undoes one predictor on pixels `from..to` of `row` (`from` at least 1): each adds
/// `predict(left, top, top-right, top-left)`. The row's last pixel takes the row's first as its
/// top-right.
#[inline(always)]
fn run(row: &mut [u32], top: &[u32], from: usize, to: usize, predict: impl Fn(u32, u32, u32, u32) -> u32) {
    let width = row.len();
    let top = &top[..width];
    let inner = to.min(width - 1);
    let mut left = row[from - 1];
    for i in from..inner {
        left = add_pixels(row[i], predict(left, top[i], top[i + 1], top[i - 1]));
        row[i] = left;
    }
    if inner < to {
        row[inner] = add_pixels(row[inner], predict(left, top[inner], row[0], top[inner - 1]));
    }
}

/// Undoes the predictor transform on one row in place; `top` is the previous row as the
/// predictor left it (None on the first row).
fn unpredict(row: &mut [u32], top: Option<&[u32]>, y: usize, bits: u32, modes: &[u32]) {
    let width = row.len();
    let Some(top) = top else {
        row[0] = add_pixels(row[0], 0xff000000);
        for x in 1..width {
            row[x] = add_pixels(row[x], row[x - 1]);
        }
        return;
    };
    row[0] = add_pixels(row[0], top[0]);
    let tiles = width.div_ceil(1 << bits);
    let modes = &modes[(y >> bits) * tiles..];
    let mut x = 1;
    while x < width {
        let mode = (modes[x >> bits] >> 8) & 0xf;
        let end = (((x >> bits) + 1) << bits).min(width);
        // One loop per mode, so the mode isn't decided again at each pixel.
        match mode {
            1 => run(row, top, x, end, |l, _, _, _| l),
            2 => row[x..end].iter_mut().zip(&top[x..end]).for_each(|(p, &t)| *p = add_pixels(*p, t)),
            3 => run(row, top, x, end, |_, _, tr, _| tr),
            4 => row[x..end].iter_mut().zip(&top[x - 1..end - 1]).for_each(|(p, &tl)| *p = add_pixels(*p, tl)),
            5 => run(row, top, x, end, |l, t, tr, _| average2(average2(l, tr), t)),
            6 => run(row, top, x, end, |l, _, _, tl| average2(l, tl)),
            7 => run(row, top, x, end, |l, t, _, _| average2(l, t)),
            8 => row[x..end].iter_mut().zip(top[x - 1..end].windows(2)).for_each(|(p, w)| *p = add_pixels(*p, average2(w[0], w[1]))),
            9 => run(row, top, x, end, |_, t, tr, _| average2(t, tr)),
            10 => run(row, top, x, end, |l, t, tr, tl| average2(average2(l, tl), average2(t, tr))),
            11 => run(row, top, x, end, |l, t, _, tl| select(l, t, tl)),
            12 => run(row, top, x, end, |l, t, _, tl| clamp_add_subtract_full(l, t, tl)),
            13 => run(row, top, x, end, |l, t, _, tl| clamp_add_subtract_half(average2(l, t), tl)),
            // 0, and 14 and 15 (which predict black as the reference decoder does).
            _ => row[x..end].iter_mut().for_each(|p| *p = add_pixels(*p, 0xff000000)),
        }
        x = end;
    }
}

#[inline(always)]
fn colour_delta(t: u32, c: u32) -> i32 {
    ((t as u8 as i8 as i32) * (c as u8 as i8 as i32)) >> 5
}

fn uncross_colour(row: &mut [u32], y: usize, bits: u32, data: &[u32]) {
    let tiles = row.len().div_ceil(1 << bits);
    let data = &data[(y >> bits) * tiles..];
    for (x, p) in row.iter_mut().enumerate() {
        let m = data[x >> bits];
        let (g2r, g2b, r2b) = (m & 0xff, (m >> 8) & 0xff, (m >> 16) & 0xff);
        let argb = *p;
        let green = (argb >> 8) & 0xff;
        let red = (((argb >> 16) & 0xff) as i32 + colour_delta(g2r, green)) & 0xff;
        let blue = ((argb & 0xff) as i32 + colour_delta(g2b, green) + colour_delta(r2b, red as u32)) & 0xff;
        *p = (argb & 0xff00ff00) | (red as u32) << 16 | blue as u32;
    }
}

fn add_green(row: &mut [u32]) {
    for p in row {
        let g = (*p >> 8) & 0xff;
        let rb = ((*p & 0x00ff00ff) + (g << 16 | g)) & 0x00ff00ff;
        *p = (*p & 0xff00ff00) | rb;
    }
}

/// Replaces colour indices (in green, packed `1 << bits` to a coded pixel, lowest bits first)
/// by the colours, in place: `row` holds the coded pixels at its start and is `width` long.
fn unindex(row: &mut [u32], bits: u32, table: &[u32; 256]) {
    if bits == 0 {
        for p in row {
            *p = table[((*p >> 8) & 0xff) as usize];
        }
        return;
    }
    let per = 8 >> bits; // bits per index
    let mask = (1u32 << per) - 1;
    let low = (1usize << bits) - 1;
    for x in (0..row.len()).rev() {
        let packed = (row[x >> bits] >> 8) & 0xff;
        row[x] = table[((packed >> ((x & low) as u32 * per)) & mask) as usize];
    }
}

/// Undoes the transforms row by row.
struct Undo<'a> {
    transforms: &'a [Transform],
    row: Vec<u32>,
    /// The previous row as the predictor left it.
    top: Vec<u32>,
}

/// Undoes the transforms that come before any predictor or colour table on a row of coded
/// pixels in place: each pixel on its own, at the coded width.
fn undo_pixelwise(transforms: &[Transform], y: usize, row: &mut [u32]) {
    for t in transforms.iter().rev() {
        match t {
            Transform::CrossColour { bits, data, .. } => uncross_colour(row, y, *bits, data),
            Transform::SubtractGreen { .. } => add_green(row),
            _ => break,
        }
    }
}

impl<'a> Undo<'a> {
    fn new(width: usize, transforms: &'a [Transform]) -> Self {
        Undo { transforms, row: vec![0; width], top: Vec::new() }
    }

    /// How many of the transforms (last first) `undo_pixelwise` undoes.
    fn pixelwise(&self) -> usize {
        self.transforms.iter().rev().take_while(|t| matches!(t, Transform::CrossColour { .. } | Transform::SubtractGreen { .. })).count()
    }

    /// Undoes the transforms on coded row `y`, but the last `skip` (undone already), calling `f`
    /// with the final ARGB pixels; returns what `f` does (whether to go on).
    fn row(&mut self, y: usize, coded: &[u32], skip: usize, f: &mut impl FnMut(usize, &[u32]) -> bool) -> bool {
        let row = &mut self.row;
        row[..coded.len()].copy_from_slice(coded);
        for t in self.transforms.iter().rev().skip(skip) {
            match t {
                Transform::Predictor { bits, width, modes } => {
                    unpredict(&mut row[..*width], (y > 0).then_some(&self.top[..]), y, *bits, modes);
                    self.top.clear();
                    self.top.extend_from_slice(&row[..*width]);
                }
                Transform::CrossColour { bits, width, data } => uncross_colour(&mut row[..*width], y, *bits, data),
                Transform::SubtractGreen { width } => add_green(&mut row[..*width]),
                Transform::ColourIndex { bits, width, table } => unindex(&mut row[..*width], *bits, table),
            }
        }
        f(y, row)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Writes bits first bit lowest.
    #[derive(Default)]
    struct Writer {
        out: Vec<u8>,
        acc: u64,
        n: u32,
    }

    impl Writer {
        fn put(&mut self, v: u32, n: u32) {
            self.acc |= (v as u64) << self.n;
            self.n += n;
            while self.n >= 8 {
                self.out.push(self.acc as u8);
                self.acc >>= 8;
                self.n -= 8;
            }
        }
        fn finish(mut self) -> Vec<u8> {
            if self.n > 0 {
                self.out.push(self.acc as u8);
            }
            self.out
        }
    }

    #[test]
    fn tables_decode_canonical_codes() {
        // Lengths 1, 2, 3, 3 (codes 0, 10, 110, 111) and a 12-bit-deep code for the second level.
        let lengths = [1u8, 2, 3, 3];
        let count = length_counts(&lengths).unwrap();
        let mut t = Vec::new();
        build_table(&lengths, &count, &mut t);
        let mut w = Writer::default();
        for (code, len) in [(0b0, 1), (0b01, 2), (0b011, 3), (0b111, 3), (0b0, 1)] {
            w.put(code, len);
        }
        let data = w.finish();
        let mut b = Bits::new(&data);
        let got: Vec<u32> = (0..5).map(|_| b.symbol(&t)).collect();
        assert_eq!(got, [0, 1, 2, 3, 0]);

        // 1 + 2 + ... + 14 + 15 + 15: second-level tables.
        let mut lengths: Vec<u8> = (1..=15).collect();
        lengths.push(15);
        let count = length_counts(&lengths).unwrap();
        let mut t = Vec::new();
        build_table(&lengths, &count, &mut t);
        for s in 0..16u32 {
            let len = lengths[s as usize] as u32;
            // The canonical code of symbol s is s ones then a zero; the last symbol's is 15 ones.
            let mut w = Writer::default();
            for i in 0..len {
                w.put((s == 15 || i < s) as u32, 1);
            }
            let data = w.finish();
            let mut b = Bits::new(&data);
            assert_eq!(b.symbol(&t), s, "symbol {s}");
            assert_eq!(b.used, len);
        }
    }

    #[test]
    fn code_validity() {
        assert!(length_counts(&[0, 0, 0]).is_none());
        assert!(length_counts(&[0, 5, 0]).is_some());
        assert!(length_counts(&[1, 1, 1]).is_none());
        assert!(length_counts(&[1, 2, 0]).is_none());
        assert!(length_counts(&[1, 2, 2]).is_some());
    }

    #[test]
    fn predictors_follow_the_specification() {
        let (l, t, tl) = (0x10203040, 0x20304050, 0x18283848);
        assert_eq!(average2(0x00ff0001, 0x00010003), 0x00800002);
        assert_eq!(clamp_add_subtract_full(0xff000000, 0x10000000, 0x20000000), 0xef000000);
        assert_eq!(clamp_add_subtract_full(0x00000010, 0x00000010, 0x00000030), 0);
        // (a + (a - b) / 2) truncates toward zero: 9 + (9 - 12) / 2 = 8.
        assert_eq!(clamp_add_subtract_half(9, 12), 8);
        assert_eq!(select(l, t, tl), t);
        // Each mode over a row, against the specification's prediction pixel by pixel (the
        // last pixel's top-right is the row's first pixel; 14 and 15 predict black).
        let top = [0x01020304u32, 0x80706050, 0xfffefdfc, 0x10203040, 0x7f7f7f7f, 0x00ff00ff];
        let coded = [0x05060708u32, 0x11223344, 0xf0e0d0c0, 0x01010101, 0x99887766, 0x80808080];
        for mode in 0..16u32 {
            let mut row = coded;
            unpredict(&mut row, Some(&top), 0, 3, &[mode << 8]);
            let mut want = coded;
            want[0] = add_pixels(coded[0], top[0]);
            for i in 1..6 {
                let (l, t, tl) = (want[i - 1], top[i], top[i - 1]);
                let tr = if i < 5 { top[i + 1] } else { want[0] };
                let p = match mode {
                    1 => l,
                    2 => t,
                    3 => tr,
                    4 => tl,
                    5 => average2(average2(l, tr), t),
                    6 => average2(l, tl),
                    7 => average2(l, t),
                    8 => average2(tl, t),
                    9 => average2(t, tr),
                    10 => average2(average2(l, tl), average2(t, tr)),
                    11 => select(l, t, tl),
                    12 => clamp_add_subtract_full(l, t, tl),
                    13 => clamp_add_subtract_half(average2(l, t), tl),
                    _ => 0xff000000,
                };
                want[i] = add_pixels(coded[i], p);
            }
            assert_eq!(row, want, "mode {mode}");
        }
        assert_eq!(distance(1, 100), 100);
        assert_eq!(distance(2, 100), 1);
        assert_eq!(distance(4, 1), 1);
        assert_eq!(distance(121, 100), 1);
    }

    #[test]
    fn colour_index_unpacks_low_bits_first() {
        let mut table = [0u32; 256];
        table[1] = 0xffffffff;
        let mut row = vec![0u32; 10];
        row[0] = 0b0110_0101 << 8;
        row[1] = 0b10 << 8;
        unindex(&mut row, 3, &table);
        assert_eq!(row.iter().map(|&p| (p != 0) as u8).collect::<Vec<_>>(), [1, 0, 1, 0, 0, 1, 1, 0, 0, 1]);
    }

    #[test]
    fn reading_past_the_end() {
        let data = [0xffu8; 10];
        let mut b = Bits::new(&data);
        for _ in 0..10 {
            assert_eq!(b.read(8), 0xff);
        }
        assert!(!b.past_end());
        b.read(1);
        assert!(b.past_end());
        // A short stream reads zeros up to 64 bits.
        let mut b = Bits::new(&[1]);
        assert_eq!(b.read(16), 1);
        assert_eq!(b.read(24), 0);
        assert_eq!(b.read(24), 0);
        assert!(!b.past_end());
        b.read(1);
        assert!(b.past_end());
    }
}
