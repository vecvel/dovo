//! Opus TOC & packet framing parser (RFC 6716 §3.2 and Appendix B) for counting 48 kHz samples
//! per packet in containers such as MPEG-TS.

/// 48 kHz samples per frame of an Opus TOC byte (RFC 6716 §3.1).
pub fn samples_per_frame(toc: u8) -> i64 {
    if toc & 0x80 != 0 {
        (48000 << ((toc >> 3) & 3)) / 400
    } else if toc & 0x60 == 0x60 {
        if toc & 0x08 != 0 { 960 } else { 480 }
    } else {
        let size = (toc >> 3) & 3;
        if size == 3 { 2880 } else { (48000 << size) / 100 }
    }
}

/// Validates an Opus packet (`self_delimited = false` for standard container packets) and returns
/// `(sample_count_48k, consumed_bytes)` when well-formed, matching `OpusDecoder.Packet.init?`.
pub fn parse_packet(p: &[u8], self_delimited: bool) -> Option<(i64, usize)> {
    if p.is_empty() {
        return None;
    }
    let toc = p[0];
    let mut pos = 1usize;
    let mut len = p.len() as isize - 1;
    let mut last_size = len;
    let mut sizes: Vec<isize> = Vec::new();
    let mut cbr = false;
    let mut padding = 0isize;

    let read_size = |pos: &mut usize, len: &mut isize| -> Option<isize> {
        if *len < 1 {
            return None;
        }
        let b0 = p[*pos];
        if b0 < 252 {
            *pos += 1;
            *len -= 1;
            Some(b0 as isize)
        } else {
            if *len < 2 {
                return None;
            }
            let v = b0 as isize + 4 * p[*pos + 1] as isize;
            *pos += 2;
            *len -= 2;
            Some(v)
        }
    };

    let frame_samples = samples_per_frame(toc);
    let frame_count: usize;
    match toc & 3 {
        0 => frame_count = 1,
        1 => {
            frame_count = 2;
            cbr = true;
            if !self_delimited {
                if (len & 1) != 0 {
                    return None;
                }
                last_size = len / 2;
                sizes = vec![last_size];
            }
        }
        2 => {
            frame_count = 2;
            let first = read_size(&mut pos, &mut len)?;
            if first > len {
                return None;
            }
            sizes = vec![first];
            last_size = len - first;
        }
        _ => {
            if len < 1 {
                return None;
            }
            let header = p[pos];
            pos += 1;
            len -= 1;
            frame_count = (header & 0x3F) as usize;
            if frame_count == 0 || frame_samples * frame_count as i64 > 5760 {
                return None;
            }
            if header & 0x40 != 0 {
                loop {
                    if len <= 0 {
                        return None;
                    }
                    let v = p[pos] as isize;
                    pos += 1;
                    len -= 1;
                    let t = if v == 255 { 254 } else { v };
                    len -= t;
                    padding += t;
                    if v != 255 {
                        break;
                    }
                }
            }
            if len < 0 {
                return None;
            }
            cbr = (header & 0x80) == 0;
            if !cbr {
                last_size = len;
                for _ in 0..(frame_count - 1) {
                    let before = len;
                    let s = read_size(&mut pos, &mut len)?;
                    if s > len {
                        return None;
                    }
                    sizes.push(s);
                    last_size -= (before - len) + s;
                }
                if last_size < 0 {
                    return None;
                }
            } else if !self_delimited {
                last_size = len / frame_count as isize;
                if last_size * frame_count as isize != len {
                    return None;
                }
                sizes = vec![last_size; frame_count - 1];
            }
        }
    }

    if self_delimited {
        let before = len;
        let s = read_size(&mut pos, &mut len)?;
        if s > len {
            return None;
        }
        let bytes = before - len;
        if cbr {
            if s * frame_count as isize > len {
                return None;
            }
            sizes = vec![s; frame_count];
        } else {
            if bytes + s > last_size {
                return None;
            }
            sizes.push(s);
        }
    } else {
        if last_size > 1275 {
            return None;
        }
        sizes.push(last_size);
    }

    if sizes.len() != frame_count {
        return None;
    }
    let mut at = pos as isize;
    for &s in &sizes {
        if !(0..=1275).contains(&s) {
            return None;
        }
        at += s;
    }
    if at > p.len() as isize {
        return None;
    }
    let consumed = (p.len() as isize).min(at + padding) as usize;
    Some((frame_count as i64 * frame_samples, consumed))
}
