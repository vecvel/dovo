//! EXIF blocks: a TIFF structure of tag directories (IFDs).
//!
//! The block is read into its directories (the main one, its EXIF, GPS and interoperability
//! sub-directories, and the thumbnail directory with its JPEG), so it can be written back with
//! directories or tags left out: every offset is recomputed. Offsets inside maker notes can't be
//! (their layout is the camera maker's), which is one more reason [`without_location`] leaves
//! maker notes out.

const ORIENTATION: u16 = 0x0112;
const EXIF_IFD: u16 = 0x8769;
const GPS_IFD: u16 = 0x8825;
const INTEROP_IFD: u16 = 0xA005;
const MAKER_NOTE: u16 = 0x927C;
const THUMB_OFFSET: u16 = 0x0201;
const THUMB_LENGTH: u16 = 0x0202;
/// Tags holding offsets this module doesn't follow; a rebuilt block leaves them out.
const UNFOLLOWED_OFFSETS: [u16; 5] = [0x0111, 0x0117, 0x0144, 0x0145, 0x014A];
/// Directories followed, at most (a damaged block can't make reading loop).
const MAX_IFDS: usize = 16;
const MAX_ENTRIES: usize = 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
struct Entry {
    tag: u16,
    kind: u16,
    count: u32,
    /// The value's bytes in the block's byte order (sub-directory pointers: empty).
    data: Vec<u8>,
    sub: Option<Box<Ifd>>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Ifd {
    entries: Vec<Entry>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Block {
    big_endian: bool,
    main: Ifd,
    /// The thumbnail directory and its JPEG.
    thumbnail: Option<(Ifd, Vec<u8>)>,
}

fn type_size(kind: u16) -> Option<usize> {
    Some(match kind {
        1 | 2 | 6 | 7 => 1,
        3 | 8 => 2,
        4 | 9 | 11 | 13 => 4,
        5 | 10 | 12 => 8,
        _ => return None,
    })
}

struct Reader<'a> {
    b: &'a [u8],
    be: bool,
    ifds: usize,
}

impl Reader<'_> {
    fn u16(&self, at: usize) -> Option<u16> {
        let s = self.b.get(at..at + 2)?;
        Some(if self.be { u16::from_be_bytes([s[0], s[1]]) } else { u16::from_le_bytes([s[0], s[1]]) })
    }

    fn u32(&self, at: usize) -> Option<u32> {
        let s = self.b.get(at..at + 4)?;
        let a = [s[0], s[1], s[2], s[3]];
        Some(if self.be { u32::from_be_bytes(a) } else { u32::from_le_bytes(a) })
    }

    /// The directory at `at` and the offset of the next one (0 for none).
    fn ifd(&mut self, at: usize, depth: usize) -> Option<(Ifd, u32)> {
        self.ifds += 1;
        if self.ifds > MAX_IFDS || depth > 3 {
            return None;
        }
        let count = self.u16(at)? as usize;
        if count > MAX_ENTRIES {
            return None;
        }
        let mut ifd = Ifd::default();
        for i in 0..count {
            let e = at + 2 + 12 * i;
            let tag = self.u16(e)?;
            let kind = self.u16(e + 2)?;
            let n = self.u32(e + 4)?;
            let Some(size) = type_size(kind) else { continue };
            let len = (n as usize).checked_mul(size)?;
            if matches!(tag, EXIF_IFD | GPS_IFD | INTEROP_IFD) {
                let off = self.u32(e + 8)? as usize;
                let Some((sub, _)) = self.ifd(off, depth + 1) else { continue };
                ifd.entries.push(Entry { tag, kind: 4, count: 1, data: Vec::new(), sub: Some(Box::new(sub)) });
                continue;
            }
            let data = if len <= 4 {
                self.b.get(e + 8..e + 8 + len)?.to_vec()
            } else {
                let off = self.u32(e + 8)? as usize;
                match self.b.get(off..off.checked_add(len)?) {
                    Some(d) => d.to_vec(),
                    // A value past the end: skip the tag, keep the rest.
                    None => continue,
                }
            };
            ifd.entries.push(Entry { tag, kind, count: n, data, sub: None });
        }
        let next = self.u32(at + 2 + 12 * count).unwrap_or(0);
        Some((ifd, next))
    }
}

fn parse(b: &[u8]) -> Option<Block> {
    let be = match b.get(0..2)? {
        b"II" => false,
        b"MM" => true,
        _ => return None,
    };
    let mut r = Reader { b, be, ifds: 0 };
    if r.u16(2)? != 42 {
        return None;
    }
    let first = r.u32(4)? as usize;
    let (main, next) = r.ifd(first, 0)?;
    let mut thumbnail = None;
    if next != 0
        && let Some((thumb, _)) = r.ifd(next as usize, 0)
    {
        let value = |tag| thumb.entries.iter().find(|e| e.tag == tag).and_then(|e| entry_u32(e, be));
        if let (Some(off), Some(len)) = (value(THUMB_OFFSET), value(THUMB_LENGTH))
            && let Some(jpeg) = b.get(off as usize..(off as usize).checked_add(len as usize)?)
        {
            thumbnail = Some((thumb, jpeg.to_vec()));
        }
    }
    Some(Block { big_endian: be, main, thumbnail })
}

fn entry_u32(e: &Entry, be: bool) -> Option<u32> {
    match (e.kind, e.data.len()) {
        (3, 2..) => Some(if be { u16::from_be_bytes([e.data[0], e.data[1]]) } else { u16::from_le_bytes([e.data[0], e.data[1]]) } as u32),
        (4, 4..) => {
            let a = [e.data[0], e.data[1], e.data[2], e.data[3]];
            Some(if be { u32::from_be_bytes(a) } else { u32::from_le_bytes(a) })
        }
        _ => None,
    }
}

struct Writer {
    out: Vec<u8>,
    be: bool,
}

impl Writer {
    fn u16(&mut self, v: u16) {
        self.out.extend_from_slice(&if self.be { v.to_be_bytes() } else { v.to_le_bytes() });
    }

    fn u32(&mut self, v: u32) {
        self.out.extend_from_slice(&if self.be { v.to_be_bytes() } else { v.to_le_bytes() });
    }

    fn put_u32(&mut self, at: usize, v: u32) {
        let b = if self.be { v.to_be_bytes() } else { v.to_le_bytes() };
        self.out[at..at + 4].copy_from_slice(&b);
    }

    /// Writes `ifd` at the end (word aligned) and returns its offset and where its next-directory
    /// offset goes. Sub-directories and long values follow it.
    fn ifd(&mut self, ifd: &Ifd, thumb_jpeg: Option<&[u8]>) -> (u32, usize) {
        if self.out.len() % 2 == 1 {
            self.out.push(0);
        }
        let start = self.out.len();
        let mut entries: Vec<&Entry> = ifd.entries.iter().collect();
        entries.sort_by_key(|e| e.tag);
        self.u16(entries.len() as u16);
        let mut fixups = Vec::new();
        for e in &entries {
            self.u16(e.tag);
            self.u16(e.kind);
            self.u32(e.count);
            let slot = self.out.len();
            if e.sub.is_some() || e.tag == THUMB_OFFSET || e.data.len() > 4 {
                self.u32(0);
                fixups.push((slot, *e));
            } else {
                let mut v = e.data.clone();
                v.resize(4, 0);
                self.out.extend_from_slice(&v);
            }
        }
        let next_slot = self.out.len();
        self.u32(0);
        for (slot, e) in fixups {
            if self.out.len() % 2 == 1 {
                self.out.push(0);
            }
            let at = if let Some(sub) = &e.sub {
                self.ifd(sub, None).0
            } else if e.tag == THUMB_OFFSET {
                let at = self.out.len() as u32;
                self.out.extend_from_slice(thumb_jpeg.unwrap_or(&[]));
                at
            } else {
                let at = self.out.len() as u32;
                self.out.extend_from_slice(&e.data);
                at
            };
            self.put_u32(slot, at);
        }
        (start as u32, next_slot)
    }
}

fn write(block: &Block) -> Vec<u8> {
    let mut w = Writer { out: Vec::new(), be: block.big_endian };
    w.out.extend_from_slice(if block.big_endian { b"MM" } else { b"II" });
    w.u16(42);
    w.u32(8);
    let (_, next_slot) = w.ifd(&block.main, None);
    if let Some((thumb, jpeg)) = &block.thumbnail {
        let mut thumb = thumb.clone();
        for e in &mut thumb.entries {
            if e.tag == THUMB_LENGTH {
                e.kind = 4;
                e.count = 1;
                e.data = if block.big_endian { (jpeg.len() as u32).to_be_bytes() } else { (jpeg.len() as u32).to_le_bytes() }.to_vec();
            }
        }
        let (at, _) = w.ifd(&thumb, Some(jpeg));
        w.put_u32(next_slot, at);
    }
    w.out
}

fn retain(ifd: &mut Ifd, keep: &impl Fn(u16) -> bool) {
    ifd.entries.retain(|e| keep(e.tag) && !UNFOLLOWED_OFFSETS.contains(&e.tag));
    for e in &mut ifd.entries {
        if let Some(sub) = e.sub.as_mut() {
            retain(sub, keep);
        }
    }
}

/// The orientation tag of the main directory.
pub fn orientation(exif: &[u8]) -> Option<super::Orientation> {
    let block = parse(exif)?;
    let e = block.main.entries.iter().find(|e| e.tag == ORIENTATION)?;
    super::Orientation::from_exif(entry_u32(e, block.big_endian)? as u16)
}

/// The block without its GPS directory and maker notes, every offset rebuilt; None when it can't
/// be read (a block that can't be read can't be cleaned, so it isn't kept).
pub fn without_location(exif: &[u8]) -> Option<Vec<u8>> {
    let mut block = parse(exif)?;
    let keep = |tag: u16| tag != GPS_IFD && tag != MAKER_NOTE;
    retain(&mut block.main, &keep);
    if let Some((thumb, _)) = block.thumbnail.as_mut() {
        retain(thumb, &keep);
    }
    Some(write(&block))
}

/// The block with its orientation set to `o` (added when missing), offsets rebuilt.
pub fn with_orientation(exif: &[u8], o: super::Orientation) -> Option<Vec<u8>> {
    let mut block = parse(exif)?;
    set_orientation(&mut block, o);
    Some(write(&block))
}

fn set_orientation(block: &mut Block, o: super::Orientation) {
    let v = o as u16;
    let data = if block.big_endian { v.to_be_bytes() } else { v.to_le_bytes() }.to_vec();
    block.main.entries.retain(|e| e.tag != ORIENTATION);
    block.main.entries.push(Entry { tag: ORIENTATION, kind: 3, count: 1, data, sub: None });
}

/// A block holding only an orientation tag.
pub fn only_orientation(o: super::Orientation) -> Vec<u8> {
    let mut block = Block { big_endian: false, main: Ifd::default(), thumbnail: None };
    set_orientation(&mut block, o);
    write(&block)
}

/// Whether the block holds a GPS directory.
pub fn has_location(exif: &[u8]) -> bool {
    parse(exif).is_some_and(|b| b.main.entries.iter().any(|e| e.tag == GPS_IFD))
}

#[cfg(test)]
mod tests {
    use super::super::Orientation;
    use super::*;

    /// A camera-like block: orientation, a long text, an EXIF directory with a maker note, a GPS
    /// directory, and a thumbnail.
    fn sample(be: bool) -> Vec<u8> {
        let e = |tag: u16, kind: u16, count: u32, data: &[u8]| Entry { tag, kind, count, data: data.to_vec(), sub: None };
        let short = |v: u16| if be { v.to_be_bytes() } else { v.to_le_bytes() };
        let gps = Ifd { entries: vec![e(0x0001, 2, 2, b"N\0"), e(0x0002, 5, 3, &[1u8; 24])] };
        let exif = Ifd { entries: vec![e(0x9003, 2, 20, b"2026:12:04 10:00:00\0"), e(MAKER_NOTE, 7, 12, b"maker secret")] };
        let main = Ifd {
            entries: vec![
                e(0x010F, 2, 8, b"Camera!\0"),
                e(ORIENTATION, 3, 1, &short(6)),
                Entry { tag: EXIF_IFD, kind: 4, count: 1, data: vec![], sub: Some(Box::new(exif)) },
                Entry { tag: GPS_IFD, kind: 4, count: 1, data: vec![], sub: Some(Box::new(gps)) },
            ],
        };
        let thumb = Ifd { entries: vec![e(THUMB_OFFSET, 4, 1, &[0; 4]), e(THUMB_LENGTH, 4, 1, &[0; 4])] };
        write(&Block { big_endian: be, main, thumbnail: Some((thumb, vec![0xFF, 0xD8, 0xFF, 0xD9])) })
    }

    #[test]
    fn reads_and_strips() {
        for be in [false, true] {
            let block = sample(be);
            assert_eq!(orientation(&block), Some(Orientation::Rotate90));
            assert!(has_location(&block));
            let parsed = parse(&block).unwrap();
            assert_eq!(parsed.thumbnail.as_ref().unwrap().1, vec![0xFF, 0xD8, 0xFF, 0xD9]);
            // Written back unchanged.
            assert_eq!(write(&parsed), block);

            let clean = without_location(&block).unwrap();
            assert!(!has_location(&clean));
            assert!(!clean.windows(12).any(|w| w == b"maker secret"));
            assert!(clean.windows(7).any(|w| w == b"Camera!"));
            assert!(clean.windows(19).any(|w| w == b"2026:12:04 10:00:00"));
            assert_eq!(orientation(&clean), Some(Orientation::Rotate90));
            assert_eq!(parse(&clean).unwrap().thumbnail.unwrap().1, vec![0xFF, 0xD8, 0xFF, 0xD9]);

            let upright = with_orientation(&block, Orientation::Normal).unwrap();
            assert_eq!(orientation(&upright), Some(Orientation::Normal));
        }
        assert_eq!(orientation(&only_orientation(Orientation::Rotate270)), Some(Orientation::Rotate270));
    }

    #[test]
    fn damaged_blocks() {
        let block = sample(false);
        for cut in 0..block.len() {
            let _ = orientation(&block[..cut]);
            let _ = without_location(&block[..cut]);
        }
        // A directory pointing at itself.
        let mut looped = b"II*\0\x08\0\0\0\x01\0".to_vec();
        looped.extend_from_slice(&0x8769u16.to_le_bytes());
        looped.extend_from_slice(&4u16.to_le_bytes());
        looped.extend_from_slice(&1u32.to_le_bytes());
        looped.extend_from_slice(&8u32.to_le_bytes());
        looped.extend_from_slice(&8u32.to_le_bytes());
        assert!(without_location(&looped).is_some() || without_location(&looped).is_none());
        assert_eq!(orientation(b"XX*\0"), None);
    }
}
