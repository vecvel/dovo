//! The alpha plane of a lossy WebP picture (the ALPH chunk, RFC 9649 section 2.7.1.2).
//!
//! One header byte (compression, filter, pre-processing and reserved bits), then the plane:
//! raw bytes, or a lossless stream whose green channel is the plane. Filtered planes store each
//! value as the difference from a prediction (left, above, or left + above - above-left,
//! clamped); the first row predicts from the left and the first column from above.

use super::lossless;
use crate::formats::Error;

/// The unfiltered row `out` from coded `row` and the row above (None on the first row).
fn unfilter(filter: u8, prev: Option<&[u8]>, row: &[u8], out: &mut [u8]) {
    let horizontal = |first: u8, row: &[u8], out: &mut [u8]| {
        let mut pred = first;
        for (o, &d) in out.iter_mut().zip(row) {
            pred = pred.wrapping_add(d);
            *o = pred;
        }
    };
    match (filter, prev) {
        (0, _) => out.copy_from_slice(row),
        (_, None) => horizontal(0, row, out),
        (1, Some(prev)) => horizontal(prev[0], row, out),
        (2, Some(prev)) => {
            for ((o, &d), &p) in out.iter_mut().zip(row).zip(prev) {
                *o = p.wrapping_add(d);
            }
        }
        (_, Some(prev)) => {
            let (mut left, mut top_left) = (prev[0], prev[0]);
            for ((o, &d), &top) in out.iter_mut().zip(row).zip(prev) {
                let pred = (left as i32 + top as i32 - top_left as i32).clamp(0, 255) as u8;
                left = d.wrapping_add(pred);
                top_left = top;
                *o = left;
            }
        }
    }
}

/// Decodes the plane of a `width` × `height` picture from an ALPH chunk's payload into `plane`
/// (filled with 255 beforehand: rows a damaged chunk doesn't reach stay opaque).
pub(crate) fn decode(chunk: &[u8], width: usize, height: usize, max_bytes: u64, plane: &mut [u8]) -> Result<(), Error> {
    let bad = Error::Invalid("alpha chunk header");
    let (&head, data) = chunk.split_first().ok_or(Error::Truncated)?;
    if data.is_empty() {
        return Err(Error::Truncated);
    }
    let (method, filter, levels, reserved) = (head & 3, (head >> 2) & 3, (head >> 4) & 3, head >> 6);
    if method > 1 || levels > 1 || reserved != 0 {
        return Err(bad);
    }
    let mut row = vec![0u8; width];
    if method == 0 {
        let rows = (data.len() / width).min(height);
        for y in 0..rows {
            let (done, rest) = plane.split_at_mut(y * width);
            let prev = (y > 0).then(|| &done[(y - 1) * width..]);
            unfilter(filter, prev, &data[y * width..(y + 1) * width], &mut rest[..width]);
        }
        return if rows < height { Err(Error::Truncated) } else { Ok(()) };
    }
    lossless::decode_alpha(data, width, height, max_bytes, |y, argb| {
        for (r, &p) in row.iter_mut().zip(argb) {
            *r = (p >> 8) as u8;
        }
        let (done, rest) = plane.split_at_mut(y * width);
        let prev = (y > 0).then(|| &done[(y - 1) * width..]);
        unfilter(filter, prev, &row, &mut rest[..width]);
        true
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filters_predict_as_specified() {
        let coded = [10u8, 1, 2, 250, 3, 4];
        for (filter, want) in [(0u8, [10u8, 1, 2, 250, 3, 4]), (1, [10, 11, 13, 4, 7, 11]), (2, [10, 11, 13, 4, 14, 17]), (3, [10, 11, 13, 4, 8, 14])] {
            let mut plane = vec![0u8; 6];
            decode(&[[0, 4, 8, 12][filter as usize]].iter().chain(&coded).copied().collect::<Vec<_>>(), 3, 2, 1 << 20, &mut plane).unwrap();
            assert_eq!(plane, want, "filter {filter}");
        }
        let mut plane = vec![0u8; 6];
        assert_eq!(decode(&[0, 1, 2, 3], 3, 2, 1 << 20, &mut plane), Err(Error::Truncated));
        assert_eq!(decode(&[0x40, 1, 2, 3, 4, 5, 6], 3, 2, 1 << 20, &mut plane), Err(Error::Invalid("alpha chunk header")));
    }
}
