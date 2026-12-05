//! ICC colour profiles: the header fields a reader or writer needs to decide whether a profile
//! fits a picture. Profiles are passed through as they are; nothing here changes them.

/// The colour space a profile describes the picture data in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ColourSpace {
    Rgb,
    Gray,
    Cmyk,
    YCbCr,
    Lab,
    Other([u8; 4]),
}

/// A profile's header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Header {
    /// The size the header gives (the profile's length).
    pub size: u32,
    /// Major and minor version.
    pub version: (u8, u8),
    /// The device class signature (`mntr`, `scnr`, `prtr`, `spac` and so on).
    pub class: [u8; 4],
    pub colour_space: ColourSpace,
}

impl Header {
    /// Whether the profile can describe pictures with `channels` colour channels (alpha aside).
    pub fn fits(&self, channels: usize) -> bool {
        matches!(
            (self.colour_space, channels),
            (ColourSpace::Gray, 1) | (ColourSpace::Rgb | ColourSpace::YCbCr | ColourSpace::Lab, 3) | (ColourSpace::Cmyk, 4)
        )
    }
}

/// The header of a profile, or None when `icc` isn't one (too short, no `acsp` signature, or a
/// size larger than the data).
pub fn header(icc: &[u8]) -> Option<Header> {
    if icc.len() < 128 || &icc[36..40] != b"acsp" {
        return None;
    }
    let size = u32::from_be_bytes([icc[0], icc[1], icc[2], icc[3]]);
    if size < 128 || size as usize > icc.len() {
        return None;
    }
    let sig = |at: usize| [icc[at], icc[at + 1], icc[at + 2], icc[at + 3]];
    let colour_space = match &sig(16) {
        b"RGB " => ColourSpace::Rgb,
        b"GRAY" => ColourSpace::Gray,
        b"CMYK" => ColourSpace::Cmyk,
        b"YCbr" => ColourSpace::YCbCr,
        b"Lab " => ColourSpace::Lab,
        s => ColourSpace::Other(*s),
    };
    Some(Header { size, version: (icc[8], icc[9] >> 4), class: sig(12), colour_space })
}

#[cfg(test)]
pub(crate) fn sample(space: &[u8; 4]) -> Vec<u8> {
    let mut p = vec![0u8; 132];
    p[0..4].copy_from_slice(&132u32.to_be_bytes());
    p[8] = 4;
    p[9] = 0x30;
    p[12..16].copy_from_slice(b"mntr");
    p[16..20].copy_from_slice(space);
    p[20..24].copy_from_slice(b"XYZ ");
    p[36..40].copy_from_slice(b"acsp");
    p
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn headers() {
        let h = header(&sample(b"RGB ")).unwrap();
        assert_eq!((h.size, h.version, &h.class, h.colour_space), (132, (4, 3), b"mntr", ColourSpace::Rgb));
        assert!(h.fits(3) && !h.fits(1));
        assert!(header(&sample(b"GRAY")).unwrap().fits(1));
        assert_eq!(header(&sample(b"XYZ ")).unwrap().colour_space, ColourSpace::Other(*b"XYZ "));
        let mut long = sample(b"RGB ");
        long[3] = 200;
        assert_eq!(header(&long), None);
        assert_eq!(header(&[0; 64]), None);
    }
}

/// The profile's description (its `desc` tag, ICC v2 text or v4 localised text), for showing.
pub fn description(icc: &[u8]) -> Option<String> {
    let be32 = |at: usize| icc.get(at..at + 4).map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize);
    let count = be32(128)?.min(256);
    let (offset, size) = (0..count).find_map(|i| {
        let at = 132 + 12 * i;
        (icc.get(at..at + 4)? == b"desc").then(|| Some((be32(at + 4)?, be32(at + 8)?)))?
    })?;
    let tag = icc.get(offset..offset.checked_add(size)?)?;
    let text = match tag.get(..4)? {
        b"desc" => {
            let n = u32::from_be_bytes(tag.get(8..12)?.try_into().ok()?) as usize;
            let ascii = tag.get(12..12usize.checked_add(n)?)?;
            String::from_utf8_lossy(ascii.split(|&b| b == 0).next()?).into_owned()
        }
        b"mluc" => {
            // The first record: UTF-16BE text.
            let len = u32::from_be_bytes(tag.get(20..24)?.try_into().ok()?) as usize;
            let off = u32::from_be_bytes(tag.get(24..28)?.try_into().ok()?) as usize;
            let units: Vec<u16> = tag.get(off..off.checked_add(len)?)?.as_chunks::<2>().0.iter().map(|&c| u16::from_be_bytes(c)).collect();
            String::from_utf16_lossy(&units)
        }
        _ => return None,
    };
    let text = text.trim_matches(char::from(0)).trim().to_string();
    (!text.is_empty()).then_some(text)
}

#[cfg(test)]
mod description_tests {
    #[test]
    fn reads_the_description_of_our_own_profiles() {
        use crate::color::Space;
        for s in [Space::Srgb, Space::DisplayP3, Space::GraySrgb] {
            assert_eq!(super::description(&s.icc()).as_deref(), Some(s.name()));
        }
        assert_eq!(super::description(b"short"), None);
    }
}
