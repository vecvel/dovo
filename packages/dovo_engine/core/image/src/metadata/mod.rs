//! What a picture file says about the picture besides its pixels: EXIF (camera, time, place,
//! orientation), XMP, and the ICC colour profile. Readers fill [`Metadata`]; writers take it back
//! with a [`Keep`] choice, so a saved file can carry everything, everything but where the picture
//! was taken, or only its colour profile.

pub mod exif;
pub mod icc;
pub mod xmp;

/// How the stored pixels are turned to be seen upright (EXIF orientation 1-8).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Orientation {
    #[default]
    Normal = 1,
    FlipHorizontal = 2,
    Rotate180 = 3,
    FlipVertical = 4,
    /// Mirrored along the top-left to bottom-right diagonal.
    Transpose = 5,
    Rotate90 = 6,
    /// Mirrored along the top-right to bottom-left diagonal.
    Transverse = 7,
    Rotate270 = 8,
}

impl Orientation {
    pub fn from_exif(v: u16) -> Option<Orientation> {
        Some(match v {
            1 => Orientation::Normal,
            2 => Orientation::FlipHorizontal,
            3 => Orientation::Rotate180,
            4 => Orientation::FlipVertical,
            5 => Orientation::Transpose,
            6 => Orientation::Rotate90,
            7 => Orientation::Transverse,
            8 => Orientation::Rotate270,
            _ => return None,
        })
    }

    /// Whether showing the picture upright swaps its width and height.
    pub fn swaps_sides(self) -> bool {
        matches!(self, Orientation::Transpose | Orientation::Rotate90 | Orientation::Transverse | Orientation::Rotate270)
    }
}

/// A picture file's metadata, as stored.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Metadata {
    /// The EXIF block: a TIFF structure (byte order mark onward).
    pub exif: Option<Vec<u8>>,
    /// The XMP packet (UTF-8 XML).
    pub xmp: Option<Vec<u8>>,
    /// The ICC profile.
    pub icc: Option<Vec<u8>>,
    /// From the EXIF block (Normal when there is none).
    pub orientation: Orientation,
}

/// What a saved file keeps of the metadata.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Keep {
    /// Everything.
    All,
    /// Everything but where the picture was taken: EXIF without its GPS block and maker notes
    /// (cameras hide positions there), XMP without location properties.
    NoLocation,
    /// Only the colour profile (needed to show the colours right).
    ColourOnly,
}

impl Metadata {
    /// Reads the orientation from the EXIF block.
    pub fn with_exif(mut self, exif: Vec<u8>) -> Metadata {
        self.orientation = exif::orientation(&exif).unwrap_or_default();
        self.exif = Some(exif);
        self
    }

    /// The metadata a file saved with `keep` carries.
    pub fn kept(&self, keep: Keep) -> Metadata {
        match keep {
            Keep::All => self.clone(),
            Keep::NoLocation => Metadata {
                exif: self.exif.as_deref().and_then(exif::without_location),
                xmp: self.xmp.as_deref().map(xmp::without_location),
                icc: self.icc.clone(),
                orientation: self.orientation,
            },
            Keep::ColourOnly => Metadata { exif: None, xmp: None, icc: self.icc.clone(), orientation: Orientation::Normal },
        }
    }
}
