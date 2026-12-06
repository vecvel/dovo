//! Big-endian reads with every offset checked, the fixed-point types fonts use, and table tags.

use crate::error::{Error, Result};

/// A cursor over font data. Reads past the end return `Error::Truncated` and leave the cursor
/// where it was.
#[derive(Clone, Copy, Debug)]
pub struct Reader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    pub fn new(data: &'a [u8]) -> Reader<'a> {
        Reader { data, pos: 0 }
    }

    /// A cursor at `offset` into `data`, which must not lie past its end.
    pub fn at(data: &'a [u8], offset: usize) -> Result<Reader<'a>> {
        if offset > data.len() {
            return Err(Error::Truncated);
        }
        Ok(Reader { data, pos: offset })
    }

    pub fn pos(&self) -> usize {
        self.pos
    }

    pub fn data(&self) -> &'a [u8] {
        self.data
    }

    pub fn remaining(&self) -> usize {
        self.data.len() - self.pos
    }

    pub fn is_empty(&self) -> bool {
        self.pos >= self.data.len()
    }

    pub fn skip(&mut self, n: usize) -> Result<()> {
        if n > self.remaining() {
            return Err(Error::Truncated);
        }
        self.pos += n;
        Ok(())
    }

    pub fn bytes(&mut self, n: usize) -> Result<&'a [u8]> {
        if n > self.remaining() {
            return Err(Error::Truncated);
        }
        let s = &self.data[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }

    #[inline]
    fn array<const N: usize>(&mut self) -> Result<[u8; N]> {
        let b = self.bytes(N)?;
        let mut a = [0u8; N];
        a.copy_from_slice(b);
        Ok(a)
    }

    pub fn u8(&mut self) -> Result<u8> {
        Ok(self.array::<1>()?[0])
    }
    pub fn i8(&mut self) -> Result<i8> {
        Ok(self.u8()? as i8)
    }
    pub fn u16(&mut self) -> Result<u16> {
        Ok(u16::from_be_bytes(self.array()?))
    }
    pub fn i16(&mut self) -> Result<i16> {
        Ok(i16::from_be_bytes(self.array()?))
    }
    pub fn u24(&mut self) -> Result<u32> {
        let b: [u8; 3] = self.array()?;
        Ok(u32::from_be_bytes([0, b[0], b[1], b[2]]))
    }
    pub fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_be_bytes(self.array()?))
    }
    pub fn i32(&mut self) -> Result<i32> {
        Ok(i32::from_be_bytes(self.array()?))
    }
    pub fn tag(&mut self) -> Result<Tag> {
        Ok(Tag(self.array()?))
    }
    /// A 16.16 fixed-point number.
    pub fn fixed(&mut self) -> Result<f32> {
        Ok(self.i32()? as f32 / 65536.0)
    }
    /// A 2.14 fixed-point number, kept in its raw units.
    pub fn f2dot14(&mut self) -> Result<i16> {
        self.i16()
    }
    /// An offset of `size` bytes (1 to 4).
    pub fn offset(&mut self, size: u8) -> Result<u32> {
        match size {
            1 => Ok(self.u8()? as u32),
            2 => Ok(self.u16()? as u32),
            3 => self.u24(),
            4 => self.u32(),
            _ => Err(Error::Malformed("offset size")),
        }
    }
}

/// `len` bytes at `offset` in `data`.
pub fn slice(data: &[u8], offset: usize, len: usize) -> Result<&[u8]> {
    let end = offset.checked_add(len).ok_or(Error::Truncated)?;
    data.get(offset..end).ok_or(Error::Truncated)
}

/// Everything from `offset` to the end of `data`.
pub fn tail(data: &[u8], offset: usize) -> Result<&[u8]> {
    data.get(offset..).ok_or(Error::Truncated)
}

#[inline]
pub fn u16_at(data: &[u8], offset: usize) -> Result<u16> {
    Ok(u16::from_be_bytes(slice(data, offset, 2)?.try_into().unwrap_or([0; 2])))
}
#[inline]
pub fn i16_at(data: &[u8], offset: usize) -> Result<i16> {
    Ok(u16_at(data, offset)? as i16)
}
#[inline]
pub fn u32_at(data: &[u8], offset: usize) -> Result<u32> {
    Ok(u32::from_be_bytes(slice(data, offset, 4)?.try_into().unwrap_or([0; 4])))
}

/// A table or feature tag: four ASCII bytes.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
pub struct Tag(pub [u8; 4]);

impl Tag {
    pub const fn new(s: &[u8; 4]) -> Tag {
        Tag(*s)
    }
    pub fn to_u32(self) -> u32 {
        u32::from_be_bytes(self.0)
    }
    /// Parses up to four characters, padding with spaces as tags are.
    pub fn from_str_lossy(s: &str) -> Tag {
        let mut t = *b"    ";
        for (d, b) in t.iter_mut().zip(s.bytes()) {
            *d = b;
        }
        Tag(t)
    }
}

impl std::fmt::Debug for Tag {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "'{}'", String::from_utf8_lossy(&self.0))
    }
}

impl std::fmt::Display for Tag {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", String::from_utf8_lossy(&self.0))
    }
}

/// A 2.14 value in raw units as a float.
#[inline]
pub fn f2dot14_to_f32(v: i16) -> f32 {
    v as f32 / 16384.0
}
