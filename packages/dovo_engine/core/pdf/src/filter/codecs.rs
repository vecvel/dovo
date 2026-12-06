//! The general-purpose decoders of ISO 32000-2 section 7.4: Flate (and the encoder the writer
//! uses), LZW, ASCIIHex, ASCII85 and RunLength. Each stops at the output limit and gives what it
//! decoded before damage: a renderer shows the part of a page that survived.

use dovo_base::compress::deflate::deflate_zlib;
use dovo_base::compress::inflate::{Framing, Inflater};

use crate::error::{Error, Result};
use crate::lexer::{hex_value, is_white};

/// FlateDecode: a zlib stream (section 7.4.4). A header whose check bits are wrong, a missing
/// header and a damaged tail are accepted; the output decoded before damage is kept.
pub fn flate(data: &[u8], limit: usize) -> Result<Vec<u8>> {
    let raw = if data.len() >= 2 && data[0] & 0x0F == 8 && data[0] >> 4 <= 7 { &data[2..] } else { data };
    let mut inf = Inflater::new(raw, Framing::Raw, limit as u64 + 1);
    let mut out = Vec::new();
    // Sized to what the data likely holds: most streams in a file are small, and a large first
    // piece would be cleared for nothing each time.
    let mut chunk = vec![0u8; raw.len().saturating_mul(4).clamp(1024, 64 * 1024)];
    loop {
        match inf.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if out.len() + n > limit {
                    return Err(Error::Limit("decoded stream too large"));
                }
                out.extend_from_slice(&chunk[..n]);
            }
            Err(dovo_base::compress::inflate::InflateError::TooLarge) => return Err(Error::Limit("decoded stream too large")),
            Err(_) => {
                if out.is_empty() && !data.is_empty() {
                    return Err(Error::Malformed("flate data"));
                }
                break;
            }
        }
    }
    Ok(out)
}

/// FlateDecode's encoder: zlib framing at the default level.
pub fn flate_encode(data: &[u8]) -> Vec<u8> {
    deflate_zlib(data, 6)
}

/// LZWDecode (section 7.4.4.2): codes of 9 to 12 bits, 256 clears the table, 257 ends the data.
/// With `early_change` (the default) the code width grows one code early.
pub fn lzw(data: &[u8], early_change: bool, limit: usize) -> Result<Vec<u8>> {
    // Each table entry is its prefix code and its last byte; strings are rebuilt backwards.
    let mut prefix = [0u16; 4096];
    let mut last = [0u8; 4096];
    let mut first = [0u8; 4096];
    let mut length = [0u16; 4096];
    for i in 0..256 {
        last[i] = i as u8;
        first[i] = i as u8;
        length[i] = 1;
    }
    let mut next = 258usize;
    let mut width = 9u32;
    let mut prev: Option<usize> = None;
    let mut out = Vec::new();
    let (mut buf, mut bits, mut pos) = (0u32, 0u32, 0usize);
    loop {
        while bits < width {
            let Some(&b) = data.get(pos) else { return Ok(out) };
            buf = buf << 8 | b as u32;
            bits += 8;
            pos += 1;
        }
        let code = ((buf >> (bits - width)) & ((1 << width) - 1)) as usize;
        bits -= width;
        buf &= (1u32 << bits).wrapping_sub(1);
        match code {
            256 => {
                next = 258;
                width = 9;
                prev = None;
                continue;
            }
            257 => return Ok(out),
            _ => {}
        }
        let (string_code, extra) = if code < next && !(256..258).contains(&code) {
            (code, None)
        } else if code == next
            && let Some(p) = prev
        {
            // The code being defined: the previous string plus its own first byte.
            (p, Some(first[p]))
        } else {
            // A code the table doesn't hold yet: damaged data.
            return Ok(out);
        };
        let n = length[string_code] as usize;
        if out.len() + n + extra.is_some() as usize > limit {
            return Err(Error::Limit("decoded stream too large"));
        }
        let start = out.len();
        out.resize(start + n, 0);
        let mut c = string_code;
        for i in (0..n).rev() {
            out[start + i] = last[c];
            c = prefix[c] as usize;
        }
        if let Some(b) = extra {
            out.push(b);
        }
        if let Some(p) = prev
            && next < 4096
        {
            prefix[next] = p as u16;
            last[next] = out[start];
            first[next] = first[p];
            length[next] = length[p].saturating_add(1);
            next += 1;
        }
        prev = Some(code);
        let grow = next + early_change as usize;
        width = if grow >= 2048 {
            12
        } else if grow >= 1024 {
            11
        } else if grow >= 512 {
            10
        } else {
            9
        };
    }
}

/// ASCIIHexDecode (section 7.4.2): pairs of hex digits up to `>`; white-space is ignored, an odd
/// last digit is followed by 0. Any other character is damage: decoding stops there.
pub fn ascii_hex(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() / 2);
    let mut high: Option<u8> = None;
    for &b in data {
        if b == b'>' {
            break;
        }
        if is_white(b) {
            continue;
        }
        let Some(v) = hex_value(b) else { break };
        match high.take() {
            Some(h) => out.push(h << 4 | v),
            None => high = Some(v),
        }
    }
    if let Some(h) = high {
        out.push(h << 4);
    }
    out
}

/// ASCII85Decode (section 7.4.3): groups of five characters `!`..`u` for four bytes, `z` for
/// four zeros, up to `~>`. A final group of n characters gives n - 1 bytes. A leading `<~` is
/// accepted; a character outside the alphabet ends the data.
pub fn ascii85(data: &[u8]) -> Vec<u8> {
    let data = data.strip_prefix(b"<~").unwrap_or(data);
    let mut out = Vec::with_capacity(data.len() / 5 * 4 + 4);
    let mut group = [0u8; 5];
    let mut n = 0;
    for &b in data {
        match b {
            b'!'..=b'u' => {
                group[n] = b - b'!';
                n += 1;
                if n == 5 {
                    let v = group.iter().fold(0u64, |v, &d| v * 85 + d as u64);
                    out.extend_from_slice(&(v as u32).to_be_bytes());
                    n = 0;
                }
            }
            b'z' if n == 0 => out.extend_from_slice(&[0; 4]),
            _ if is_white(b) => {}
            _ => break, // `~` of `~>`, or damage
        }
    }
    if n > 1 {
        for d in group.iter_mut().skip(n) {
            *d = 84;
        }
        let v = group.iter().fold(0u64, |v, &d| v * 85 + d as u64);
        out.extend_from_slice(&(v as u32).to_be_bytes()[..n - 1]);
    }
    out
}

/// RunLengthDecode (section 7.4.5): a length byte 0..127 copies the next length + 1 bytes,
/// 129..255 repeats the next byte 257 - length times, 128 ends the data.
pub fn run_length(data: &[u8], limit: usize) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut i = 0;
    while let Some(&len) = data.get(i) {
        i += 1;
        let added = match len {
            128 => break,
            0..=127 => {
                let n = (len as usize + 1).min(data.len() - i);
                out.extend_from_slice(&data[i..i + n]);
                i += n;
                n
            }
            _ => {
                let Some(&b) = data.get(i) else { break };
                i += 1;
                let n = 257 - len as usize;
                out.resize(out.len() + n, b);
                n
            }
        };
        if out.len() > limit {
            return Err(Error::Limit("decoded stream too large"));
        }
        let _ = added;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn flate_round_trip_and_damage() {
        let text: Vec<u8> = (0..10_000u32).map(|i| (i * 7 % 251) as u8).collect();
        let z = flate_encode(&text);
        assert_eq!(flate(&z, 1 << 20).unwrap(), text);
        // A wrong header check and a lost trailer still decode.
        let mut bad = z.clone();
        bad[1] ^= 1;
        bad.truncate(bad.len() - 4);
        assert_eq!(flate(&bad, 1 << 20).unwrap(), text);
        // A truncated stream gives what came before the cut.
        let cut = flate(&z[..z.len() / 2], 1 << 20).unwrap();
        assert!(!cut.is_empty() && text.starts_with(&cut));
        // A raw deflate stream with no header.
        let raw = dovo_base::compress::deflate::deflate(&text, 6);
        assert_eq!(flate(&raw, 1 << 20).unwrap(), text);
        assert_eq!(flate(&z, 100), Err(Error::Limit("decoded stream too large")));
        assert!(flate(b"\xff\xff\xff", 100).is_err());
        assert_eq!(flate(b"", 100).unwrap(), b"");
    }

    /// The example of section 7.4.4.2: "-----A---B" coded with early change.
    #[test]
    fn lzw_example() {
        let coded = [0x80, 0x0B, 0x60, 0x50, 0x22, 0x0C, 0x0C, 0x85, 0x01];
        assert_eq!(lzw(&coded, true, 1000).unwrap(), b"-----A---B");
    }

    /// Codes written by a plain LZW coder (both widths of early change) decode back.
    #[test]
    fn lzw_round_trip() {
        fn encode(data: &[u8], early: bool) -> Vec<u8> {
            use std::collections::HashMap;
            let mut table: HashMap<Vec<u8>, u16> = (0..256u16).map(|i| (vec![i as u8], i)).collect();
            let mut next = 258u32;
            let mut out = Vec::new();
            let (mut acc, mut nbits) = (0u64, 0u32);
            let width = |n: u32| -> u32 {
                let g = n + early as u32;
                if g >= 2048 {
                    12
                } else if g >= 1024 {
                    11
                } else if g >= 512 {
                    10
                } else {
                    9
                }
            };
            let mut put = |code: u32, w: u32, out: &mut Vec<u8>| {
                acc = acc << w | code as u64;
                nbits += w;
                while nbits >= 8 {
                    out.push((acc >> (nbits - 8)) as u8);
                    nbits -= 8;
                }
            };
            put(256, 9, &mut out);
            let mut w: Vec<u8> = Vec::new();
            for &c in data {
                let mut wc = w.clone();
                wc.push(c);
                if table.contains_key(&wc) {
                    w = wc;
                } else {
                    put(table[&w] as u32, width(next - 1), &mut out);
                    if next < 4096 {
                        table.insert(wc, next as u16);
                        next += 1;
                    }
                    if next >= 4095 {
                        put(256, width(next - 1), &mut out);
                        table.retain(|k, _| k.len() == 1);
                        next = 258;
                    }
                    w = vec![c];
                }
            }
            if !w.is_empty() {
                put(table[&w] as u32, width(next - 1), &mut out);
                next += 1;
            }
            put(257, width(next - 1), &mut out);
            put(0, 7, &mut out);
            out
        }
        let text: Vec<u8> = (0..30_000u32).map(|i| b"abracadabra arbadacarba "[(i * i % 23) as usize]).collect();
        for early in [true, false] {
            assert_eq!(lzw(&encode(&text, early), early, 1 << 20).unwrap(), text, "early {early}");
        }
        assert_eq!(lzw(&encode(&text, true), true, 100), Err(Error::Limit("decoded stream too large")));
        // An undefined code ends the data.
        assert_eq!(lzw(&[0xFF, 0xFF], true, 100).unwrap(), b"");
    }

    #[test]
    fn ascii_filters() {
        assert_eq!(ascii_hex(b"48 65 6c6C6f>junk"), b"Hello");
        assert_eq!(ascii_hex(b"4865 7"), b"Hep");
        assert_eq!(ascii_hex(b"48xx"), b"H");
        assert_eq!(ascii85(b"87cURD]i,\"Ebo80~>"), b"Hello World!");
        assert_eq!(ascii85(b"<~87cURD]i,\"Ebo80~>"), b"Hello World!");
        assert_eq!(ascii85(b"z!!*-'~>"), [0, 0, 0, 0, 0, 1, 2, 3]);
        assert_eq!(ascii85(b"87cU RD]i\n,\"Eb o8"), b"Hello World");
        assert_eq!(ascii85(b""), b"");
        // Every length of a final group.
        for len in 0..12 {
            let bytes: Vec<u8> = (0..len as u8).map(|b| b.wrapping_mul(97).wrapping_add(13)).collect();
            let mut text = Vec::new();
            for chunk in bytes.chunks(4) {
                let mut g = [0u8; 4];
                g[..chunk.len()].copy_from_slice(chunk);
                let mut v = u32::from_be_bytes(g) as u64;
                let mut digits = [0u8; 5];
                for d in digits.iter_mut().rev() {
                    *d = (v % 85) as u8 + b'!';
                    v /= 85;
                }
                text.extend_from_slice(&digits[..chunk.len() + 1]);
            }
            text.extend_from_slice(b"~>");
            assert_eq!(ascii85(&text), bytes, "{len}");
        }
    }

    #[test]
    fn run_length_runs() {
        assert_eq!(run_length(&[2, b'a', b'b', b'c', 254, b'x', 128, 0, b'q'], 100).unwrap(), b"abcxxx");
        assert_eq!(run_length(&[5, b'a'], 100).unwrap(), b"a");
        assert_eq!(run_length(&[200], 100).unwrap(), b"");
        assert!(run_length(&[129, 0, 129, 0], 200).is_err());
    }
}
