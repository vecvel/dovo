//! A TrueType or OpenType font (one font of a file or collection): its tables parsed and checked
//! once, then glyph lookup, metrics, outlines and variations on demand.

use crate::error::{Error, Result};
use crate::glyf::{Glyf, PhantomMetrics};
use crate::parse::Tag;
use crate::sfnt::Directory;
use crate::tables::cmap::Cmap;
use crate::tables::head::{Head, LineMetrics, num_glyphs};
use crate::tables::hmtx::Metrics;
use crate::tables::name::Name;
use crate::tables::os2::Os2;
use crate::tables::post::Post;
use crate::var::gvar::Gvar;
use crate::var::{Avar, Axis, Fvar, MetricsVariations, Mvar, NamedInstance};
use dovo_base::outline::OutlineSink;

pub mod tag {
    use crate::parse::Tag;
    pub const AVAR: Tag = Tag(*b"avar");
    pub const CFF: Tag = Tag(*b"CFF ");
    pub const CFF2: Tag = Tag(*b"CFF2");
    pub const CMAP: Tag = Tag(*b"cmap");
    pub const FVAR: Tag = Tag(*b"fvar");
    pub const GDEF: Tag = Tag(*b"GDEF");
    pub const GLYF: Tag = Tag(*b"glyf");
    pub const GPOS: Tag = Tag(*b"GPOS");
    pub const GSUB: Tag = Tag(*b"GSUB");
    pub const GVAR: Tag = Tag(*b"gvar");
    pub const HEAD: Tag = Tag(*b"head");
    pub const HHEA: Tag = Tag(*b"hhea");
    pub const HMTX: Tag = Tag(*b"hmtx");
    pub const HVAR: Tag = Tag(*b"HVAR");
    pub const LOCA: Tag = Tag(*b"loca");
    pub const MAXP: Tag = Tag(*b"maxp");
    pub const MVAR: Tag = Tag(*b"MVAR");
    pub const NAME: Tag = Tag(*b"name");
    pub const OS2: Tag = Tag(*b"OS/2");
    pub const POST: Tag = Tag(*b"post");
    pub const VHEA: Tag = Tag(*b"vhea");
    pub const VMTX: Tag = Tag(*b"vmtx");
    pub const VVAR: Tag = Tag(*b"VVAR");
}

/// Where a font's glyph outlines come from.
#[derive(Clone, Debug)]
pub enum Outlines<'a> {
    /// No outline table (a bitmap-only or broken font): glyphs have metrics only.
    None,
    Glyf(Glyf<'a>),
    /// `CFF ` or `CFF2`.
    Cff(Box<crate::cff::Cff<'a>>),
}

#[derive(Clone, Debug)]
pub struct Font<'a> {
    dir: Directory<'a>,
    pub head: Head,
    num_glyphs: u16,
    pub hhea: Option<LineMetrics>,
    hmtx: Option<Metrics<'a>>,
    pub vhea: Option<LineMetrics>,
    vmtx: Option<Metrics<'a>>,
    pub os2: Option<Os2>,
    pub post: Option<Post<'a>>,
    cmap: Cmap<'a>,
    names: Name<'a>,
    outlines: Outlines<'a>,
    fvar: Option<Fvar>,
    avar: Option<Avar<'a>>,
    gvar: Option<Gvar<'a>>,
    hvar: Option<MetricsVariations<'a>>,
    vvar: Option<MetricsVariations<'a>>,
    mvar: Option<Mvar<'a>>,
}

impl<'a> Font<'a> {
    /// Font `index` of an sfnt file or collection (WOFF and WOFF2 go through
    /// [`crate::container::decode`] first).
    pub fn parse(data: &'a [u8], index: u32) -> Result<Font<'a>> {
        let dir = Directory::parse(data, index)?;
        let head = Head::parse(dir.table(tag::HEAD).ok_or(Error::Malformed("no head table"))?)?;
        let maxp = dir.table(tag::MAXP).ok_or(Error::Malformed("no maxp table"))?;
        let num_glyphs = num_glyphs(maxp)?;
        if num_glyphs == 0 {
            return Err(Error::Malformed("no glyphs"));
        }
        // Optional tables: a damaged one is dropped, not fatal, so the rest of the font works.
        let hhea = dir.table(tag::HHEA).and_then(|t| LineMetrics::parse(t).ok());
        let hmtx = match (hhea, dir.table(tag::HMTX)) {
            (Some(h), Some(t)) => Metrics::parse(t, h.num_long_metrics, num_glyphs).ok(),
            _ => None,
        };
        let vhea = dir.table(tag::VHEA).and_then(|t| LineMetrics::parse(t).ok());
        let vmtx = match (vhea, dir.table(tag::VMTX)) {
            (Some(h), Some(t)) => Metrics::parse(t, h.num_long_metrics, num_glyphs).ok(),
            _ => None,
        };
        let os2 = dir.table(tag::OS2).and_then(|t| Os2::parse(t).ok());
        let post = dir.table(tag::POST).and_then(|t| Post::parse(t).ok());
        let cmap = dir.table(tag::CMAP).and_then(|t| Cmap::parse(t).ok()).unwrap_or_default();
        let names = dir.table(tag::NAME).and_then(|t| Name::parse(t).ok()).unwrap_or_default();

        let fvar = dir.table(tag::FVAR).and_then(|t| Fvar::parse(t).ok()).filter(|f| !f.axes.is_empty());
        let axes = fvar.as_ref().map_or(0, |f| f.axes.len());
        let (avar, gvar, hvar, vvar, mvar) = if axes > 0 {
            (
                dir.table(tag::AVAR).and_then(|t| Avar::parse(t, axes).ok()),
                dir.table(tag::GVAR).and_then(|t| Gvar::parse(t, axes).ok()),
                dir.table(tag::HVAR).and_then(|t| MetricsVariations::parse(t).ok()),
                dir.table(tag::VVAR).and_then(|t| MetricsVariations::parse(t).ok()),
                dir.table(tag::MVAR).and_then(|t| Mvar::parse(t).ok()),
            )
        } else {
            (None, None, None, None, None)
        };

        let outlines = if let (Some(loca), Some(glyf)) = (dir.table(tag::LOCA), dir.table(tag::GLYF)) {
            Outlines::Glyf(Glyf::parse(loca, glyf, head.index_to_loc_format, num_glyphs)?)
        } else if let Some(t) = dir.table(tag::CFF2) {
            Outlines::Cff(Box::new(crate::cff::Cff::parse_cff2(t)?))
        } else if let Some(t) = dir.table(tag::CFF) {
            Outlines::Cff(Box::new(crate::cff::Cff::parse(t)?))
        } else {
            Outlines::None
        };
        Ok(Font {
            dir,
            head,
            num_glyphs,
            hhea,
            hmtx,
            vhea,
            vmtx,
            os2,
            post,
            cmap,
            names,
            outlines,
            fvar,
            avar,
            gvar,
            hvar,
            vvar,
            mvar,
        })
    }

    /// The raw bytes of a table.
    pub fn table(&self, tag: Tag) -> Option<&'a [u8]> {
        self.dir.table(tag)
    }

    pub fn directory(&self) -> &Directory<'a> {
        &self.dir
    }

    pub fn num_glyphs(&self) -> u16 {
        self.num_glyphs
    }

    pub fn units_per_em(&self) -> u16 {
        self.head.units_per_em
    }

    pub fn cmap(&self) -> &Cmap<'a> {
        &self.cmap
    }

    pub fn outlines(&self) -> &Outlines<'a> {
        &self.outlines
    }

    /// The glyph for a character, if the font maps it to one that exists.
    pub fn glyph(&self, c: char) -> Option<u16> {
        self.cmap.glyph(c as u32).filter(|&g| g < self.num_glyphs)
    }

    /// A name from the `name` table (see [`crate::tables::name`] for the ids).
    pub fn name(&self, id: u16) -> Option<String> {
        self.names.get(id)
    }

    pub fn names(&self) -> &Name<'a> {
        &self.names
    }

    /// The glyph's PostScript name, from `post` or the CFF charset.
    pub fn glyph_name(&self, glyph: u16) -> Option<String> {
        if let Some(n) = self.post.as_ref().and_then(|p| p.glyph_name(glyph)) {
            return Some(n.to_string());
        }
        match &self.outlines {
            Outlines::Cff(c) => c.glyph_name(glyph).map(str::to_string),
            _ => None,
        }
    }

    // Variations.

    pub fn axes(&self) -> &[Axis] {
        self.fvar.as_ref().map_or(&[], |f| &f.axes)
    }

    pub fn named_instances(&self) -> &[NamedInstance] {
        self.fvar.as_ref().map_or(&[], |f| &f.instances)
    }

    pub fn is_variable(&self) -> bool {
        self.fvar.is_some()
    }

    /// Normalized coordinates for user-space axis values; axes not given stay at their default.
    /// Empty for a font without variations.
    pub fn coords(&self, values: &[(Tag, f32)]) -> Vec<i16> {
        let axes = self.axes();
        if axes.is_empty() {
            return Vec::new();
        }
        let mut c: Vec<i16> = axes
            .iter()
            .map(|a| values.iter().rev().find(|v| v.0 == a.tag).map_or(0, |v| crate::var::normalize(a, v.1)))
            .collect();
        if let Some(avar) = &self.avar {
            avar.apply(&mut c);
        }
        c
    }

    /// Normalized coordinates of a named instance.
    pub fn instance_coords(&self, instance: usize) -> Option<Vec<i16>> {
        let inst = self.named_instances().get(instance)?;
        let values: Vec<(Tag, f32)> = self.axes().iter().zip(&inst.coordinates).map(|(a, &v)| (a.tag, v)).collect();
        Some(self.coords(&values))
    }

    pub(crate) fn gvar(&self) -> Option<&Gvar<'a>> {
        self.gvar.as_ref()
    }

    pub(crate) fn mvar_delta(&self, tag: Tag, coords: &[i16]) -> f32 {
        self.mvar.as_ref().map_or(0.0, |m| m.delta(tag, coords))
    }

    // Glyph metrics.

    fn varies(coords: &[i16]) -> bool {
        coords.iter().any(|&c| c != 0)
    }

    /// The horizontal advance in font units at `coords`.
    pub fn advance(&self, glyph: u16, coords: &[i16]) -> Result<f32> {
        if glyph >= self.num_glyphs {
            return Err(Error::NoGlyph);
        }
        let base = match &self.hmtx {
            Some(m) => m.advance(glyph) as f32,
            // A bare CFF table inside an sfnt without hmtx: the charstring's own width.
            None => match &self.outlines {
                Outlines::Cff(c) => c.width(glyph)?,
                _ => 0.0,
            },
        };
        if !Self::varies(coords) {
            return Ok(base);
        }
        if let Some(h) = &self.hvar {
            return Ok(base + h.advance_delta(glyph, coords));
        }
        if let (Outlines::Glyf(g), Some(_)) = (&self.outlines, &self.gvar) {
            let p = g.points(glyph, coords, self.gvar.as_ref(), &|g| self.phantom_metrics(g))?;
            return Ok(p.phantom[1].0 - p.phantom[0].0);
        }
        Ok(base)
    }

    /// The left side bearing in font units at the default instance (`hmtx`).
    pub fn side_bearing(&self, glyph: u16) -> i16 {
        self.hmtx.as_ref().map_or(0, |m| m.side_bearing(glyph))
    }

    /// The vertical advance in font units at `coords`: `vmtx`, else the line height of `hhea`.
    pub fn vertical_advance(&self, glyph: u16, coords: &[i16]) -> Result<f32> {
        if glyph >= self.num_glyphs {
            return Err(Error::NoGlyph);
        }
        let Some(m) = &self.vmtx else {
            let h = self.hhea.unwrap_or_default();
            return Ok((h.ascender as f32 - h.descender as f32).max(self.head.units_per_em as f32));
        };
        let base = m.advance(glyph) as f32;
        if Self::varies(coords) {
            if let Some(v) = &self.vvar {
                return Ok(base + v.advance_delta(glyph, coords));
            }
            if let (Outlines::Glyf(g), Some(_)) = (&self.outlines, &self.gvar) {
                let p = g.points(glyph, coords, self.gvar.as_ref(), &|g| self.phantom_metrics(g))?;
                return Ok(p.phantom[2].1 - p.phantom[3].1);
            }
        }
        Ok(base)
    }

    fn phantom_metrics(&self, glyph: u16) -> PhantomMetrics {
        let (advance, side_bearing) = match &self.hmtx {
            Some(m) => (m.advance(glyph) as f32, m.side_bearing(glyph) as f32),
            None => (0.0, 0.0),
        };
        let (vertical_advance, top_bearing) = match &self.vmtx {
            Some(m) => (m.advance(glyph) as f32, m.side_bearing(glyph) as f32),
            None => {
                let h = self.hhea.unwrap_or_default();
                let height = h.ascender as f32 - h.descender as f32;
                // Without vmtx the vertical origin sits at the ascender.
                let y_max = match &self.outlines {
                    Outlines::Glyf(g) => g.header_box(glyph).ok().flatten().map_or(0.0, |b| b[3] as f32),
                    _ => 0.0,
                };
                (height, h.ascender as f32 - y_max)
            }
        };
        PhantomMetrics { advance, side_bearing, vertical_advance, top_bearing }
    }

    /// Point `index` of a `glyf` glyph (components and variations applied), in font units: the
    /// control points AAT positioning names. `None` for other outlines or a point the glyph lacks.
    pub(crate) fn contour_point(&self, glyph: u16, index: u16, coords: &[i16]) -> Option<(f32, f32)> {
        let Outlines::Glyf(g) = &self.outlines else { return None };
        if glyph >= self.num_glyphs {
            return None;
        }
        let points = g.points(glyph, coords, self.gvar.as_ref(), &|g| self.phantom_metrics(g)).ok()?;
        points.points.get(index as usize).copied()
    }

    /// Draws the glyph's outline into `sink` in font units (y up, origin at the glyph origin).
    pub fn outline(&self, glyph: u16, coords: &[i16], sink: &mut dyn OutlineSink) -> Result<()> {
        if glyph >= self.num_glyphs {
            return Err(Error::NoGlyph);
        }
        match &self.outlines {
            Outlines::None => Ok(()),
            Outlines::Glyf(g) => {
                g.outline(glyph, coords, self.gvar.as_ref(), &|g| self.phantom_metrics(g), sink)?;
                Ok(())
            }
            Outlines::Cff(c) => c.outline(glyph, coords, sink).map(|_| ()),
        }
    }
}
