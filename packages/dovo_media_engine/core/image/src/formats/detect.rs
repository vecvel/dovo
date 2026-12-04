//! The format of an image file from its first bytes (never its name).
//!
//! Give it the start of the file: [`SNIFF_BYTES`] is enough for every format (SVG text may put its
//! `<svg` element after a long prologue; the first 4 KB are searched).

/// Bytes [`detect`] looks at, at most.
pub const SNIFF_BYTES: usize = 4096;

/// Image file formats the engine tells apart.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ImageFormat {
    Jpeg,
    Png,
    /// PNG with an animation control chunk before its picture data.
    Apng,
    Gif,
    WebP,
    Bmp,
    Tiff,
    /// Windows icon (and cursor) files.
    Ico,
    /// HEIF stills: HEVC-coded (HEIC) and other HEIF brands.
    Heif,
    Avif,
    JpegXl,
    /// Photoshop documents (PSD) and large documents (PSB).
    Psd,
    Tga,
    Svg,
}

/// The format of the file starting with `head`, or None.
pub fn detect(head: &[u8]) -> Option<ImageFormat> {
    let starts = |magic: &[u8]| head.starts_with(magic);
    if starts(&[0xFF, 0xD8, 0xFF]) {
        return Some(ImageFormat::Jpeg);
    }
    if starts(b"\x89PNG\r\n\x1a\n") {
        return Some(if png_has_animation(head) { ImageFormat::Apng } else { ImageFormat::Png });
    }
    if starts(b"GIF87a") || starts(b"GIF89a") {
        return Some(ImageFormat::Gif);
    }
    if head.len() >= 16 && starts(b"RIFF") && &head[8..12] == b"WEBP" && matches!(&head[12..16], b"VP8 " | b"VP8L" | b"VP8X") {
        return Some(ImageFormat::WebP);
    }
    if starts(b"II*\0") || starts(b"MM\0*") || starts(b"II+\0") || starts(b"MM\0+") {
        return Some(ImageFormat::Tiff);
    }
    if starts(&[0xFF, 0x0A]) || starts(b"\0\0\0\x0cJXL \r\n\x87\n") {
        return Some(ImageFormat::JpegXl);
    }
    if head.len() >= 6 && starts(b"8BPS") && matches!(u16::from_be_bytes([head[4], head[5]]), 1 | 2) {
        return Some(ImageFormat::Psd);
    }
    if let Some(f) = heif_brand(head) {
        return Some(f);
    }
    if is_bmp(head) {
        return Some(ImageFormat::Bmp);
    }
    if is_ico(head) {
        return Some(ImageFormat::Ico);
    }
    if is_svg(head) {
        return Some(ImageFormat::Svg);
    }
    if is_tga(head) {
        return Some(ImageFormat::Tga);
    }
    None
}

/// Whether a PNG's chunks reach an animation control chunk (acTL) before the first IDAT.
fn png_has_animation(head: &[u8]) -> bool {
    let mut at = 8;
    while at + 8 <= head.len() {
        let len = u32::from_be_bytes([head[at], head[at + 1], head[at + 2], head[at + 3]]) as usize;
        match &head[at + 4..at + 8] {
            b"acTL" => return true,
            b"IDAT" | b"IEND" => return false,
            _ => {}
        }
        at = match at.checked_add(12).and_then(|a| a.checked_add(len)) {
            Some(a) => a,
            None => return false,
        };
    }
    false
}

/// HEIF and AVIF: an ISO base media `ftyp` box whose major or compatible brands name a still
/// image (or image sequence) format.
fn heif_brand(head: &[u8]) -> Option<ImageFormat> {
    if head.len() < 16 || &head[4..8] != b"ftyp" {
        return None;
    }
    let size = (u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as usize).clamp(16, head.len());
    let brands = std::iter::once(&head[8..12]).chain(head[16..size].as_chunks::<4>().0.iter().map(|b| &b[..]));
    let mut found = None;
    for b in brands {
        match b {
            b"avif" | b"avis" => return Some(ImageFormat::Avif),
            b"heic" | b"heix" | b"hevc" | b"hevx" | b"heim" | b"heis" | b"hevm" | b"hevs" | b"mif1" | b"msf1" => {
                found = Some(ImageFormat::Heif)
            }
            _ => {}
        }
    }
    found
}

fn is_bmp(head: &[u8]) -> bool {
    if head.len() < 18 || !head.starts_with(b"BM") {
        return false;
    }
    let header = u32::from_le_bytes([head[14], head[15], head[16], head[17]]);
    matches!(header, 12 | 16 | 40 | 52 | 56 | 64 | 108 | 124)
}

fn is_ico(head: &[u8]) -> bool {
    if head.len() < 22 || head[0] != 0 || head[1] != 0 || !matches!(head[2], 1 | 2) || head[3] != 0 {
        return false;
    }
    let count = u16::from_le_bytes([head[4], head[5]]);
    // First entry: reserved byte 0, a plausible size and data after the directory.
    let size = u32::from_le_bytes([head[14], head[15], head[16], head[17]]);
    let offset = u32::from_le_bytes([head[18], head[19], head[20], head[21]]);
    count > 0 && head[9] == 0 && size > 0 && offset >= 6 + 16 * count as u32
}

fn is_svg(head: &[u8]) -> bool {
    let text = &head[..head.len().min(SNIFF_BYTES)];
    let text = text.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(text);
    let first = text.iter().position(|b| !b.is_ascii_whitespace()).unwrap_or(text.len());
    let text = &text[first..];
    if !text.starts_with(b"<") {
        return false;
    }
    // An `<svg` element, after at most an XML declaration, comments and a doctype.
    text.windows(4).any(|w| w.eq_ignore_ascii_case(b"<svg"))
}

/// TGA has no signature: its header fields must all be plausible.
fn is_tga(head: &[u8]) -> bool {
    if head.len() < 18 {
        return false;
    }
    let colour_map = head[1];
    let kind = head[2];
    let map_bits = head[7];
    let width = u16::from_le_bytes([head[12], head[13]]);
    let height = u16::from_le_bytes([head[14], head[15]]);
    let depth = head[16];
    let descriptor = head[17];
    let kind_ok = matches!(kind, 1 | 2 | 3 | 9 | 10 | 11);
    let map_ok = match colour_map {
        0 => true,
        1 => matches!(map_bits, 15 | 16 | 24 | 32),
        _ => false,
    };
    let depth_ok = match kind {
        1 | 9 => colour_map == 1 && matches!(depth, 8 | 16),
        3 | 11 => matches!(depth, 8 | 16),
        _ => matches!(depth, 15 | 16 | 24 | 32),
    };
    kind_ok && map_ok && depth_ok && width > 0 && height > 0 && descriptor & 0xC0 == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ftyp(major: &[u8; 4], compat: &[&[u8; 4]]) -> Vec<u8> {
        let mut v = Vec::new();
        v.extend_from_slice(&((16 + 4 * compat.len()) as u32).to_be_bytes());
        v.extend_from_slice(b"ftyp");
        v.extend_from_slice(major);
        v.extend_from_slice(&[0, 0, 0, 0]);
        for c in compat {
            v.extend_from_slice(*c);
        }
        v
    }

    #[test]
    fn every_format() {
        let png = |chunks: &[&[u8; 4]]| {
            let mut v = b"\x89PNG\r\n\x1a\n".to_vec();
            for c in chunks {
                v.extend_from_slice(&[0, 0, 0, 0]);
                v.extend_from_slice(*c);
                v.extend_from_slice(&[0; 4]);
            }
            v
        };
        let cases: Vec<(Vec<u8>, Option<ImageFormat>)> = vec![
            (vec![0xFF, 0xD8, 0xFF, 0xE0], Some(ImageFormat::Jpeg)),
            (png(&[b"IHDR", b"IDAT"]), Some(ImageFormat::Png)),
            (png(&[b"IHDR", b"acTL", b"IDAT"]), Some(ImageFormat::Apng)),
            (png(&[b"IHDR", b"IDAT", b"acTL"]), Some(ImageFormat::Png)),
            (b"GIF89a\x01\x00".to_vec(), Some(ImageFormat::Gif)),
            (b"GIF87a".to_vec(), Some(ImageFormat::Gif)),
            (b"RIFF\0\0\0\0WEBPVP8L".to_vec(), Some(ImageFormat::WebP)),
            (b"RIFF\0\0\0\0WAVEfmt ".to_vec(), None),
            (b"II*\0\x08\0\0\0".to_vec(), Some(ImageFormat::Tiff)),
            (b"MM\0*\0\0\0\x08".to_vec(), Some(ImageFormat::Tiff)),
            (vec![0xFF, 0x0A, 0xFA], Some(ImageFormat::JpegXl)),
            (b"\0\0\0\x0cJXL \r\n\x87\n".to_vec(), Some(ImageFormat::JpegXl)),
            (b"8BPS\0\x01".to_vec(), Some(ImageFormat::Psd)),
            (b"8BPS\0\x03".to_vec(), None),
            (ftyp(b"heic", &[b"mif1", b"heic"]), Some(ImageFormat::Heif)),
            (ftyp(b"mif1", &[b"mif1", b"avif"]), Some(ImageFormat::Avif)),
            (ftyp(b"avis", &[]), Some(ImageFormat::Avif)),
            (ftyp(b"isom", &[b"mp41"]), None),
            (b"BM\0\0\0\0\0\0\0\0\x36\0\0\0\x28\0\0\0".to_vec(), Some(ImageFormat::Bmp)),
            (b"BM\0\0\0\0\0\0\0\0\x36\0\0\0\x99\0\0\0".to_vec(), None),
            (
                [&[0u8, 0, 1, 0, 1, 0, 16, 16, 0, 0, 1, 0, 32, 0][..], &40u32.to_le_bytes(), &22u32.to_le_bytes()].concat(),
                Some(ImageFormat::Ico),
            ),
            (b"\xEF\xBB\xBF  <?xml version=\"1.0\"?>\n<!-- x -->\n<svg xmlns=\"\">".to_vec(), Some(ImageFormat::Svg)),
            (b"<html><body></body></html>".to_vec(), None),
            (vec![0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 4, 0, 32, 8], Some(ImageFormat::Tga)),
            (vec![0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 4, 0, 33, 8], None),
            (vec![], None),
        ];
        for (bytes, want) in cases {
            assert_eq!(detect(&bytes), want, "{:02x?}", &bytes[..bytes.len().min(16)]);
        }
    }
}
