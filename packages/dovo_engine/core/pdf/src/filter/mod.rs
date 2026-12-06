//! Stream filters (ISO 32000-2 section 7.4): a stream's filter chain run in order, with the
//! predictors of Flate and LZW.
//!
//! The picture codings (DCT, JPX, JBIG2, CCITT fax) aren't decoded here: the chain stops before
//! one and hands the picture's coded data and its parameters to the image crate.

pub mod codecs;

use crate::error::{Error, Result};
use crate::object::{Dict, Object};

/// A picture coding the image crate decodes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageCoding {
    /// DCTDecode: JPEG.
    Dct,
    /// JPXDecode: JPEG 2000.
    Jpx,
    /// JBIG2Decode (its `/JBIG2Globals` stream is in the parameters).
    Jbig2,
    /// CCITTFaxDecode: Group 3 or 4 fax.
    CcittFax,
}

/// One filter of a chain: its name (abbreviations of inline images expanded) and parameters.
#[derive(Clone, Debug, PartialEq)]
pub struct Filter {
    pub name: Vec<u8>,
    pub params: Dict,
}

impl Filter {
    pub fn new(name: &[u8], params: Dict) -> Filter {
        Filter { name: full_name(name).to_vec(), params }
    }
}

/// A stream's data after its filters.
#[derive(Clone, Debug, PartialEq)]
pub struct Decoded {
    /// The decoded data; for a picture coding, the coded picture.
    pub data: Vec<u8>,
    /// The picture coding the data is still in, with its parameters.
    pub image: Option<(ImageCoding, Dict)>,
}

/// A filter's full name from the abbreviations inline images use (section 8.9.7, Table 92).
pub fn full_name(name: &[u8]) -> &[u8] {
    match name {
        b"AHx" => b"ASCIIHexDecode",
        b"A85" => b"ASCII85Decode",
        b"LZW" => b"LZWDecode",
        b"Fl" => b"FlateDecode",
        b"RL" => b"RunLengthDecode",
        b"CCF" => b"CCITTFaxDecode",
        b"DCT" => b"DCTDecode",
        other => other,
    }
}

fn image_coding(name: &[u8]) -> Option<ImageCoding> {
    match name {
        b"DCTDecode" => Some(ImageCoding::Dct),
        b"JPXDecode" => Some(ImageCoding::Jpx),
        b"JBIG2Decode" => Some(ImageCoding::Jbig2),
        b"CCITTFaxDecode" => Some(ImageCoding::CcittFax),
        _ => None,
    }
}

/// A stream dictionary's filter chain from `/Filter` and `/DecodeParms` (a name or an array,
/// parameters a dictionary, an array of them or null). `resolve` turns an indirect reference into
/// its object. Data in an external file (`/F`) isn't supported.
pub fn chain(dict: &Dict, resolve: &mut dyn FnMut(&Object) -> Object) -> Result<Vec<Filter>> {
    if dict.contains(b"F") {
        return Err(Error::Unsupported("stream data in an external file"));
    }
    let filters = match dict.get(b"Filter").map(&mut *resolve) {
        None | Some(Object::Null) => return Ok(Vec::new()),
        Some(Object::Name(n)) => vec![Object::Name(n)],
        Some(Object::Array(a)) => a,
        Some(_) => return Err(Error::Malformed("/Filter")),
    };
    if filters.len() > 32 {
        return Err(Error::Limit("filters in a chain"));
    }
    let params = match dict.get(b"DecodeParms").or_else(|| dict.get(b"DP")).map(&mut *resolve) {
        Some(Object::Array(a)) => a,
        Some(Object::Dict(d)) => vec![Object::Dict(d)],
        _ => Vec::new(),
    };
    let mut out = Vec::with_capacity(filters.len());
    for (i, f) in filters.iter().enumerate() {
        let Object::Name(name) = resolve(f) else { return Err(Error::Malformed("/Filter")) };
        let params = match params.get(i).map(&mut *resolve) {
            Some(Object::Dict(d)) => d,
            _ => Dict::new(),
        };
        out.push(Filter::new(name.as_bytes(), params));
    }
    Ok(out)
}

/// Runs `chain` over `data`, each step's output at most `limit` bytes. `Crypt` filters are
/// skipped: the document has decrypted the data already.
pub fn decode(data: &[u8], chain: &[Filter], limit: usize) -> Result<Decoded> {
    let mut cur: Option<Vec<u8>> = None;
    for (i, f) in chain.iter().enumerate() {
        let input = cur.as_deref().unwrap_or(data);
        if let Some(coding) = image_coding(&f.name) {
            if i + 1 != chain.len() {
                return Err(Error::Unsupported("filter after a picture coding"));
            }
            return Ok(Decoded { data: cur.unwrap_or_else(|| data.to_vec()), image: Some((coding, f.params.clone())) });
        }
        let out = match &f.name[..] {
            b"FlateDecode" => predict(codecs::flate(input, limit)?, &f.params, limit)?,
            b"LZWDecode" => {
                let early = f.params.get_int(b"EarlyChange").unwrap_or(1) != 0;
                predict(codecs::lzw(input, early, limit)?, &f.params, limit)?
            }
            b"ASCIIHexDecode" => codecs::ascii_hex(input),
            b"ASCII85Decode" => codecs::ascii85(input),
            b"RunLengthDecode" => codecs::run_length(input, limit)?,
            b"Crypt" => continue,
            _ => return Err(Error::Unsupported("stream filter")),
        };
        cur = Some(out);
    }
    Ok(Decoded { data: cur.unwrap_or_else(|| data.to_vec()), image: None })
}

/// Undoes a Flate or LZW predictor (section 7.4.4.4): TIFF predictor 2 or the PNG filters.
fn predict(data: Vec<u8>, params: &Dict, limit: usize) -> Result<Vec<u8>> {
    let predictor = params.get_int(b"Predictor").unwrap_or(1);
    if predictor <= 1 {
        return Ok(data);
    }
    let colors = params.get_int(b"Colors").unwrap_or(1);
    let bpc = params.get_int(b"BitsPerComponent").unwrap_or(8);
    let columns = params.get_int(b"Columns").unwrap_or(1);
    if !(1..=256).contains(&colors) || !matches!(bpc, 1 | 2 | 4 | 8 | 16) || !(1..=1 << 24).contains(&columns) {
        return Err(Error::Malformed("predictor parameters"));
    }
    let (colors, bpc, columns) = (colors as usize, bpc as usize, columns as usize);
    let row = (colors * bpc * columns).div_ceil(8);
    if row > limit {
        return Err(Error::Limit("predictor row too long"));
    }
    if predictor == 2 {
        let mut out = data;
        for r in out.chunks_mut(row) {
            tiff_row(r, colors, bpc, colors * columns);
        }
        return Ok(out);
    }
    if predictor < 10 {
        return Err(Error::Unsupported("predictor"));
    }
    // PNG: a filter-type byte before every row (section 7.4.4.4, the PNG specification's
    // filters), whatever the predictor value says.
    let bpp = (colors * bpc).div_ceil(8);
    let mut out = Vec::with_capacity(data.len() / (row + 1) * row + row);
    let mut prev = vec![0u8; row];
    for chunk in data.chunks(row + 1) {
        let (kind, src) = (chunk[0], &chunk[1..]);
        let mut cur = vec![0u8; row];
        cur[..src.len()].copy_from_slice(src);
        for i in 0..row {
            let left = if i >= bpp { cur[i - bpp] } else { 0 };
            let up = prev[i];
            let up_left = if i >= bpp { prev[i - bpp] } else { 0 };
            cur[i] = cur[i].wrapping_add(match kind {
                1 => left,
                2 => up,
                3 => ((left as u16 + up as u16) / 2) as u8,
                4 => paeth(left, up, up_left),
                _ => 0,
            });
        }
        out.extend_from_slice(&cur[..src.len()]);
        prev = cur;
    }
    Ok(out)
}

fn paeth(a: u8, b: u8, c: u8) -> u8 {
    let p = a as i16 + b as i16 - c as i16;
    let (pa, pb, pc) = ((p - a as i16).abs(), (p - b as i16).abs(), (p - c as i16).abs());
    if pa <= pb && pa <= pc {
        a
    } else if pb <= pc {
        b
    } else {
        c
    }
}

/// TIFF predictor 2 on one row: each sample is the difference from the same component of the
/// pixel to its left.
fn tiff_row(row: &mut [u8], colors: usize, bpc: usize, samples: usize) {
    match bpc {
        8 => {
            for i in colors..row.len() {
                row[i] = row[i].wrapping_add(row[i - colors]);
            }
        }
        16 => {
            let step = 2 * colors;
            let mut i = step;
            while i + 1 < row.len() {
                let v = u16::from_be_bytes([row[i], row[i + 1]]).wrapping_add(u16::from_be_bytes([row[i - step], row[i - step + 1]]));
                row[i..i + 2].copy_from_slice(&v.to_be_bytes());
                i += 2;
            }
        }
        _ => {
            let samples = samples.min(row.len() * 8 / bpc);
            let mask = (1u16 << bpc) - 1;
            let get = |row: &[u8], s: usize| -> u16 {
                let bit = s * bpc;
                (row[bit / 8] as u16 >> (8 - bpc - bit % 8)) & mask
            };
            for s in colors..samples {
                let v = (get(row, s) + get(row, s - colors)) & mask;
                let bit = s * bpc;
                let shift = 8 - bpc - bit % 8;
                row[bit / 8] = (row[bit / 8] & !((mask as u8) << shift)) | (v as u8) << shift;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::object::Object;

    fn params(p: &[(&[u8], i64)]) -> Dict {
        p.iter().map(|&(k, v)| (k, Object::Int(v))).collect()
    }

    #[test]
    fn chains_and_picture_codings() {
        let text = b"stream data, stream data, stream data".to_vec();
        let z = codecs::flate_encode(&text);
        let hex: Vec<u8> = z.iter().flat_map(|b| format!("{b:02x}").into_bytes()).chain(*b">").collect();
        let chain = [Filter::new(b"AHx", Dict::new()), Filter::new(b"Fl", Dict::new())];
        assert_eq!(chain[1].name, b"FlateDecode");
        let d = decode(&hex, &chain, 1 << 20).unwrap();
        assert_eq!((d.data, d.image), (text.clone(), None));

        let jpeg = b"\xff\xd8\xff\xe0 fake";
        let a85 = b"s8W-!~>";
        let chain = [Filter::new(b"ASCII85Decode", Dict::new()), Filter::new(b"DCTDecode", params(&[(b"ColorTransform", 0)]))];
        let d = decode(a85, &chain, 100).unwrap();
        assert_eq!(d.data, [0xFF, 0xFF, 0xFF, 0xFF]);
        assert_eq!(d.image, Some((ImageCoding::Dct, params(&[(b"ColorTransform", 0)]))));
        assert_eq!(decode(jpeg, &[Filter::new(b"JPXDecode", Dict::new())], 100).unwrap().data, jpeg);
        assert_eq!(decode(jpeg, &[Filter::new(b"JBIG2Decode", Dict::new())], 100).unwrap().image.unwrap().0, ImageCoding::Jbig2);
        assert_eq!(decode(jpeg, &[Filter::new(b"CCF", Dict::new())], 100).unwrap().image.unwrap().0, ImageCoding::CcittFax);
        assert!(decode(jpeg, &[Filter::new(b"DCTDecode", Dict::new()), Filter::new(b"AHx", Dict::new())], 100).is_err());
        assert_eq!(decode(jpeg, &[Filter::new(b"Bogus", Dict::new())], 100), Err(Error::Unsupported("stream filter")));
        assert_eq!(decode(b"x", &[Filter::new(b"Crypt", Dict::new())], 100).unwrap().data, b"x");
        assert_eq!(decode(&[1, b'a', b'b', 128], &[Filter::new(b"RL", Dict::new())], 100).unwrap().data, b"ab");
        assert_eq!(decode(b"7", &[], 100).unwrap().data, b"7");
    }

    #[test]
    fn chain_from_dictionary() {
        use crate::object::{Ref, name};
        let mut none = |o: &Object| o.clone();
        let mut d = Dict::new();
        assert!(chain(&d, &mut none).unwrap().is_empty());
        d.set(b"Filter", name(b"Fl"));
        d.set(b"DecodeParms", Object::Dict(params(&[(b"Predictor", 12)])));
        let c = chain(&d, &mut none).unwrap();
        assert_eq!((c[0].name.as_slice(), c[0].params.get_int(b"Predictor")), (&b"FlateDecode"[..], Some(12)));
        // Arrays with null parameters, and an indirect /Filter array resolved by the caller.
        d.set(b"Filter", Object::Ref(Ref::new(5, 0)));
        d.set(b"DecodeParms", Object::Array(vec![Object::Null, Object::Dict(params(&[(b"Predictor", 2)]))]));
        let mut resolve = |o: &Object| match o {
            Object::Ref(_) => Object::Array(vec![name(b"A85"), name(b"LZW")]),
            o => o.clone(),
        };
        let c = chain(&d, &mut resolve).unwrap();
        assert_eq!(c.len(), 2);
        assert!(c[0].params.is_empty() && c[1].params.get_int(b"Predictor") == Some(2));
        d.set(b"Filter", Object::Int(3));
        assert!(chain(&d, &mut none).is_err());
        d.set(b"Filter", Object::Array(vec![Object::Int(3)]));
        assert!(chain(&d, &mut none).is_err());
        d.set(b"Filter", Object::Array(vec![name(b"Fl"); 40]));
        assert!(chain(&d, &mut none).is_err());
        d.set(b"F", Object::String(b"x.dat".to_vec()));
        assert_eq!(chain(&d, &mut none), Err(Error::Unsupported("stream data in an external file")));
    }

    /// Every PNG filter type and TIFF predictor 2 at each depth, against a direct encoder.
    #[test]
    fn predictors() {
        let (colors, columns) = (3usize, 7usize);
        let pixels: Vec<u8> = (0..(colors * columns * 5) as u32).map(|i| (i * i * 31 % 253) as u8).collect();
        let row = colors * columns;
        // PNG, a different filter on every row.
        let mut coded = Vec::new();
        let mut prev = vec![0u8; row];
        for (r, cur) in pixels.chunks(row).enumerate() {
            let kind = (r % 5) as u8;
            coded.push(kind);
            for i in 0..row {
                let left = if i >= colors { cur[i - colors] } else { 0 };
                let up_left = if i >= colors { prev[i - colors] } else { 0 };
                let pred = match kind {
                    1 => left,
                    2 => prev[i],
                    3 => ((left as u16 + prev[i] as u16) / 2) as u8,
                    4 => paeth(left, prev[i], up_left),
                    _ => 0,
                };
                coded.push(cur[i].wrapping_sub(pred));
            }
            prev = cur.to_vec();
        }
        let p = params(&[(b"Predictor", 15), (b"Colors", colors as i64), (b"Columns", columns as i64)]);
        let chain = [Filter::new(b"FlateDecode", p)];
        assert_eq!(decode(&codecs::flate_encode(&coded), &chain, 1 << 20).unwrap().data, pixels);

        // TIFF at 8 and 16 bits and below a byte.
        for bpc in [1usize, 2, 4, 8, 16] {
            let samples = 9 * colors;
            let row_bytes = (samples * bpc).div_ceil(8);
            let mask = if bpc == 16 { 0xFFFF } else { (1u32 << bpc) - 1 };
            let values: Vec<u32> = (0..samples as u32).map(|i| i.wrapping_mul(2654435761) >> 7 & mask).collect();
            let pack = |vals: &[u32]| {
                let mut out = vec![0u8; row_bytes];
                for (s, &v) in vals.iter().enumerate() {
                    if bpc == 16 {
                        out[2 * s..2 * s + 2].copy_from_slice(&(v as u16).to_be_bytes());
                    } else {
                        let bit = s * bpc;
                        out[bit / 8] |= (v as u8) << (8 - bpc - bit % 8);
                    }
                }
                out
            };
            let diffs: Vec<u32> =
                (0..samples).map(|s| if s < colors { values[s] } else { values[s].wrapping_sub(values[s - colors]) & mask }).collect();
            let p = params(&[(b"Predictor", 2), (b"Colors", colors as i64), (b"Columns", 9), (b"BitsPerComponent", bpc as i64)]);
            let chain = [Filter::new(b"FlateDecode", p)];
            assert_eq!(decode(&codecs::flate_encode(&pack(&diffs)), &chain, 1 << 20).unwrap().data, pack(&values), "bpc {bpc}");
        }

        let bad = [Filter::new(b"FlateDecode", params(&[(b"Predictor", 12), (b"Colors", 0)]))];
        assert!(decode(&codecs::flate_encode(b"x"), &bad, 100).is_err());
        let odd = [Filter::new(b"FlateDecode", params(&[(b"Predictor", 5)]))];
        assert!(decode(&codecs::flate_encode(b"x"), &odd, 100).is_err());
        let long = [Filter::new(b"FlateDecode", params(&[(b"Predictor", 12), (b"Columns", 1000)]))];
        assert!(decode(&codecs::flate_encode(b"x"), &long, 100).is_err());
    }
}
