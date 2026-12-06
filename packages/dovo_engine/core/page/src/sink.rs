//! What an interpreter calls as it reads a page: one sink trait, so one interpreter feeds the
//! model builder, text extraction and anything else, and skips the work no sink asked for.
//!
//! Everything passed borrows from the interpreter; a sink copies what it keeps.

use crate::model::{Blend, Cap, FillRule, GroupAttrs, How, Join, Matrix, PlacedKind, Problem, RenderMode, Source, SourceStream, Verb};

/// What a sink wants. The interpreter doesn't build what nobody asked for: with only `TEXT` it
/// builds no paths, resolves no colour and opens no image or shading.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Wants(u8);

impl Wants {
    pub const NONE: Wants = Wants(0);
    pub const TEXT: Wants = Wants(1);
    pub const PATHS: Wants = Wants(2);
    pub const IMAGES: Wants = Wants(4);
    pub const SHADINGS: Wants = Wants(8);
    /// Marked content and its structure links.
    pub const STRUCTURE: Wants = Wants(16);
    /// Source byte ranges of items and glyphs.
    pub const SOURCE: Wants = Wants(32);
    /// Colours, line styles and the rest of the graphics state of each item.
    pub const STYLE: Wants = Wants(64);
    pub const ALL: Wants = Wants(127);

    pub fn has(self, other: Wants) -> bool {
        self.0 & other.0 == other.0
    }

    pub fn any(self, other: Wants) -> bool {
        self.0 & other.0 != 0
    }
}

impl std::ops::BitOr for Wants {
    type Output = Wants;

    fn bitor(self, o: Wants) -> Wants {
        Wants(self.0 | o.0)
    }
}

/// A colour as the source gives it.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct PaintRef<'a> {
    pub space: u32,
    pub components: &'a [f32],
    pub pattern: Option<u32>,
}

/// The graphics state an item comes with. `version` changes whenever anything in it changes, so a
/// sink can keep one copy for every item painted with the same state.
#[derive(Clone, Copy, Debug)]
pub struct StateRef<'a> {
    pub version: u64,
    pub ctm: Matrix,
    pub fill: PaintRef<'a>,
    pub stroke: PaintRef<'a>,
    pub line_width: f32,
    pub cap: Cap,
    pub join: Join,
    pub miter_limit: f32,
    pub dash: &'a [f32],
    pub dash_phase: f32,
    pub blend: Blend,
    pub fill_alpha: f32,
    pub stroke_alpha: f32,
    pub soft_mask: Option<u32>,
    pub intent: u8,
    pub fill_overprint: bool,
    pub stroke_overprint: bool,
    pub flatness: f32,
}

/// One glyph of a run.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct GlyphRef<'a> {
    pub id: u16,
    /// Origin and advance in the run's text space (see [`crate::model::Glyphs`]).
    pub x: f32,
    pub y: f32,
    pub advance: f32,
    pub text: &'a str,
    pub how: How,
    /// The bytes of its code in the string operand.
    pub source_start: u32,
    pub source_len: u8,
}

/// The glyphs one text-showing operator sets.
#[derive(Clone, Copy, Debug)]
pub struct TextRunRef<'a> {
    pub state: &'a StateRef<'a>,
    pub font: u32,
    pub size: f32,
    pub matrix: Matrix,
    pub render: RenderMode,
    pub char_spacing: f32,
    pub word_spacing: f32,
    pub h_scale: f32,
    pub rise: f32,
    pub vertical: bool,
    pub glyphs: &'a [GlyphRef<'a>],
    pub source: Source,
}

/// A path painted (filled, stroked or both), in user space.
#[derive(Clone, Copy, Debug)]
pub struct PathRef<'a> {
    pub state: &'a StateRef<'a>,
    pub verbs: &'a [Verb],
    /// Two values a point.
    pub points: &'a [f32],
    pub fill: Option<FillRule>,
    pub stroke: bool,
    pub source: Source,
}

/// An image's data as the interpreter has it.
#[derive(Clone, Copy, Debug)]
pub enum ImageDataRef<'a> {
    Resource(u32),
    Inline { params: &'a [u8], data: &'a [u8] },
}

#[derive(Clone, Copy, Debug)]
pub struct ImageRef<'a> {
    pub state: &'a StateRef<'a>,
    pub data: ImageDataRef<'a>,
    pub stencil: bool,
    pub interpolate: bool,
    pub source: Source,
}

#[derive(Clone, Copy, Debug)]
pub struct ShadingRef<'a> {
    pub state: &'a StateRef<'a>,
    pub shading: u32,
    pub source: Source,
}

/// A change of the clip.
#[derive(Clone, Copy, Debug)]
pub enum ClipChange<'a> {
    /// Intersect with a path (in the state's user space).
    Path { state: &'a StateRef<'a>, verbs: &'a [Verb], points: &'a [f32], rule: FillRule, source: Source },
    /// Intersect with the outlines of the text runs shown in a clipping render mode since the
    /// text object began.
    Text { state: &'a StateRef<'a>, source: Source },
    /// The last `n` clips end.
    Pop(u32),
}

/// A list placed with a matrix: a form, a Type 3 glyph, a pattern cell.
#[derive(Clone, Copy, Debug)]
pub struct PlaceRef<'a> {
    /// The state the placing item has (its CTM places the list).
    pub state: &'a StateRef<'a>,
    pub kind: PlacedKind,
    /// The same key means the same list: the interpreter gives one key to one object read with
    /// one inherited state.
    pub key: u64,
    /// The source object, an opaque id.
    pub object: u64,
    /// The list's space to the placing item's user space.
    pub matrix: Matrix,
    pub bbox: Option<[f32; 4]>,
    pub group: Option<GroupAttrs>,
    pub source: Source,
}

#[derive(Clone, Copy, Debug)]
pub enum GroupEdge<'a> {
    /// A placed list begins: what follows until [`GroupEdge::End`] is its content, in its own
    /// space.
    Begin(&'a PlaceRef<'a>),
    End,
}

#[derive(Clone, Copy, Debug)]
pub enum MarkedEdge<'a> {
    Begin { tag: &'a [u8], mcid: Option<i32>, actual_text: Option<&'a str>, properties: Option<u32> },
    End,
}

/// Receives a page as an interpreter reads it.
pub trait Sink {
    fn wants(&self) -> Wants;

    /// Registers a stream source ranges point into; returns the index sources use for it.
    fn stream(&mut self, stream: SourceStream) -> u32;

    fn text(&mut self, run: &TextRunRef<'_>);

    fn path(&mut self, path: &PathRef<'_>) {
        let _ = path;
    }

    fn image(&mut self, image: &ImageRef<'_>) {
        let _ = image;
    }

    fn shading(&mut self, shading: &ShadingRef<'_>) {
        let _ = shading;
    }

    fn clip(&mut self, clip: ClipChange<'_>) {
        let _ = clip;
    }

    /// Whether the sink already holds the list `place.key` names; if so it places it again and
    /// the interpreter doesn't read it a second time.
    fn reuse(&mut self, place: &PlaceRef<'_>) -> bool {
        let _ = place;
        false
    }

    fn group(&mut self, edge: GroupEdge<'_>);

    fn marked(&mut self, edge: MarkedEdge<'_>) {
        let _ = edge;
    }

    fn problem(&mut self, problem: Problem);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wants() {
        let w = Wants::TEXT | Wants::SOURCE;
        assert!(w.has(Wants::TEXT) && w.has(Wants::SOURCE) && !w.has(Wants::PATHS));
        assert!(w.any(Wants::PATHS | Wants::TEXT) && !w.any(Wants::IMAGES));
        assert!(Wants::ALL.has(w) && !Wants::NONE.any(Wants::ALL));
    }
}
