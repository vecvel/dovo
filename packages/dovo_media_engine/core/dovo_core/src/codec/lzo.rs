//! LZO1X decompression (Matroska ContentCompAlgo 2).

/// Decompresses `input` up to `limit` bytes, or None on damaged or oversized input.
pub fn decompress(input: &[u8], limit: usize) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(limit.min(input.len().saturating_mul(3)));
    let mut ip = 0usize;
    // Literals that followed the last instruction (0–3, or 4 for a run of four or more).
    let mut state = 0usize;

    let byte = |ip: &mut usize| -> Option<usize> {
        if *ip >= input.len() {
            return None;
        }
        let v = input[*ip] as usize;
        *ip += 1;
        Some(v)
    };
    let extended = |ip: &mut usize, base: usize| -> Option<usize> {
        let mut n = 0usize;
        while *ip < input.len() && input[*ip] == 0 {
            n += 255;
            *ip += 1;
            if n >= limit {
                return None;
            }
        }
        let last = byte(ip)?;
        Some(n + base + last)
    };
    let literals = |ip: &mut usize, out: &mut Vec<u8>, n: usize| -> bool {
        if *ip + n > input.len() || out.len() + n > limit {
            return false;
        }
        out.extend_from_slice(&input[*ip..*ip + n]);
        *ip += n;
        true
    };
    let copy = |out: &mut Vec<u8>, distance: usize, length: usize| -> bool {
        if distance < 1 || distance > out.len() || out.len() + length > limit {
            return false;
        }
        let start = out.len() - distance;
        for k in 0..length {
            let b = out[start + k];
            out.push(b);
        }
        true
    };

    let first = byte(&mut ip)?;
    if first > 17 {
        let n = first - 17;
        if !literals(&mut ip, &mut out, n) {
            return None;
        }
        state = if n < 4 { n } else { 4 };
    } else {
        ip = 0;
    }

    loop {
        let t = byte(&mut ip)?;
        let trailing;
        if t >= 64 {
            let next = byte(&mut ip)?;
            if !copy(&mut out, 1 + ((t >> 2) & 7) + (next << 3), (t >> 5) + 1) {
                return None;
            }
            trailing = t & 3;
        } else if t >= 32 {
            let mut length = t & 31;
            if length == 0 {
                length = extended(&mut ip, 31)?;
            }
            let lo = byte(&mut ip)?;
            let hi = byte(&mut ip)?;
            let d = lo | (hi << 8);
            if !copy(&mut out, 1 + (d >> 2), length + 2) {
                return None;
            }
            trailing = d & 3;
        } else if t >= 16 {
            let mut length = t & 7;
            if length == 0 {
                length = extended(&mut ip, 7)?;
            }
            let lo = byte(&mut ip)?;
            let hi = byte(&mut ip)?;
            let d = lo | (hi << 8);
            let distance = ((t & 8) << 11) + (d >> 2);
            if distance == 0 {
                return Some(out);
            }
            if !copy(&mut out, distance + 16384, length + 2) {
                return None;
            }
            trailing = d & 3;
        } else if state == 0 {
            let mut length = t;
            if length == 0 {
                length = extended(&mut ip, 15)?;
            }
            if !literals(&mut ip, &mut out, length + 3) {
                return None;
            }
            state = 4;
            continue;
        } else {
            let next = byte(&mut ip)?;
            let dist = if state == 4 { 2049 + (t >> 2) + (next << 2) } else { 1 + (t >> 2) + (next << 2) };
            let len = if state == 4 { 3 } else { 2 };
            if !copy(&mut out, dist, len) {
                return None;
            }
            trailing = t & 3;
        }
        if !literals(&mut ip, &mut out, trailing) {
            return None;
        }
        state = trailing;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn literal_and_eof() {
        // first = 22 (5 literals: 22-17), then 0x11 0x00 0x00 (EOF marker: t=17, distance=0)
        let input = [22, b'h', b'e', b'l', b'l', b'o', 0x11, 0x00, 0x00];
        assert_eq!(decompress(&input, 1024).unwrap(), b"hello");
    }

    #[test]
    fn rejects_short_or_oob() {
        assert!(decompress(&[], 1024).is_none());
        assert!(decompress(&[25, b'a'], 1024).is_none());
    }
}
