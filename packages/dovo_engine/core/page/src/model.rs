//! The page: one arena of flat arrays, immutable once built.
//!
//! Items are in paint order. Nesting is never a tree: a clip is an item that pushes and one that
//! pops, a form or a Type 3 glyph is a list of its own placed by an item, marked content is a
//! range of items. Coordinates are user space (`f32`), with the matrix that places them beside
//! them (`f64`), so an editor can move an item without loss. Resources (fonts, colour spaces,
//! images, shadings) are opaque ids the format's reader gives out and resolves.

use std::ops::Range;

pub use dovo_draw::Transform as Matrix;

/// An index into [`Page::lists`].
pub type ListId = u32;

/// What an item is; its `index` points into the table its kind names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum ItemKind {
    /// [`Page::runs`].
    Text,
    /// [`Page::paths`], filled and/or stroked.
    Path,
    /// [`Page::images`].
    Image,
    /// [`Page::shadings`]: a shading painted over the clip (`sh`).
    Shading,
    /// [`Page::paths`]: the clip intersected with the path until the matching [`ItemKind::PopClip`].
    ClipPath,
    /// [`Page::clip_runs`]: the clip intersected with the outlines of the text runs listed there.
    ClipText,
    /// `index` clips pushed earlier in this list end.
    PopClip,
    /// [`Page::placed`]: a list painted with a matrix.
    Place,
}

/// One thing painted, or a change of the clip, in paint order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Item {
    pub kind: ItemKind,
    pub index: u32,
    /// [`Page::states`].
    pub state: u32,
}

/// How a path is filled.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum FillRule {
    NonZero,
    EvenOdd,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Cap {
    Butt,
    Round,
    Square,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Join {
    Miter,
    Round,
    Bevel,
}

/// The separable and non-separable blend modes (ISO 32000-2 §11.3.5).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u8)]
pub enum Blend {
    #[default]
    Normal,
    Multiply,
    Screen,
    Overlay,
    Darken,
    Lighten,
    ColorDodge,
    ColorBurn,
    HardLight,
    SoftLight,
    Difference,
    Exclusion,
    Hue,
    Saturation,
    Color,
    Luminosity,
}

/// A colour as the source gave it: a colour space (an opaque resource id) and its components in
/// [`Page::values`]; a pattern paint names the pattern too.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Paint {
    pub space: u32,
    pub components: Range<u32>,
    pub pattern: Option<u32>,
}

/// The graphics state an item is painted with. Interned: consecutive items share one.
#[derive(Clone, Debug, PartialEq)]
pub struct State {
    /// User space to the space of the list the item is in (the page, or a placed list's own).
    pub ctm: Matrix,
    pub fill: Paint,
    pub stroke: Paint,
    pub line_width: f32,
    pub cap: Cap,
    pub join: Join,
    pub miter_limit: f32,
    /// Dash lengths in [`Page::values`], empty for a solid line, and the phase.
    pub dash: Range<u32>,
    pub dash_phase: f32,
    pub blend: Blend,
    pub fill_alpha: f32,
    pub stroke_alpha: f32,
    /// [`Page::masks`].
    pub soft_mask: Option<u32>,
    /// The source's rendering intent, an opaque id.
    pub intent: u8,
    pub fill_overprint: bool,
    pub stroke_overprint: bool,
    pub flatness: f32,
}

impl Default for State {
    fn default() -> State {
        State {
            ctm: Matrix::IDENTITY,
            fill: Paint::default(),
            stroke: Paint::default(),
            line_width: 1.0,
            cap: Cap::Butt,
            join: Join::Miter,
            miter_limit: 10.0,
            dash: 0..0,
            dash_phase: 0.0,
            blend: Blend::Normal,
            fill_alpha: 1.0,
            stroke_alpha: 1.0,
            soft_mask: None,
            intent: 0,
            fill_overprint: false,
            stroke_overprint: false,
            flatness: 1.0,
        }
    }
}

/// How a run's glyphs are painted (ISO 32000-2 §9.3.6).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u8)]
pub enum RenderMode {
    #[default]
    Fill,
    Stroke,
    FillStroke,
    Invisible,
    FillClip,
    StrokeClip,
    FillStrokeClip,
    Clip,
}

impl RenderMode {
    pub fn from_code(code: i64) -> Option<RenderMode> {
        use RenderMode::*;
        Some(match code {
            0 => Fill,
            1 => Stroke,
            2 => FillStroke,
            3 => Invisible,
            4 => FillClip,
            5 => StrokeClip,
            6 => FillStrokeClip,
            7 => Clip,
            _ => return None,
        })
    }

    pub fn fills(self) -> bool {
        matches!(self, RenderMode::Fill | RenderMode::FillStroke | RenderMode::FillClip | RenderMode::FillStrokeClip)
    }

    pub fn strokes(self) -> bool {
        matches!(self, RenderMode::Stroke | RenderMode::FillStroke | RenderMode::StrokeClip | RenderMode::FillStrokeClip)
    }

    /// Whether the glyphs are added to the clip at the end of the text object.
    pub fn clips(self) -> bool {
        self as u8 >= 4
    }
}

/// One text-showing operation: the glyphs of a string, set with one font and state.
#[derive(Clone, Debug, PartialEq)]
pub struct TextRun {
    /// The font, an opaque resource id.
    pub font: u32,
    pub size: f32,
    /// Text space to user space at the start of the run (the text matrix times the CTM).
    pub matrix: Matrix,
    pub render: RenderMode,
    pub char_spacing: f32,
    pub word_spacing: f32,
    /// Horizontal scaling, 1 = 100 %.
    pub h_scale: f32,
    pub rise: f32,
    /// Vertical writing.
    pub vertical: bool,
    /// [`Page::glyphs`].
    pub glyphs: Range<u32>,
}

/// How a glyph's Unicode was found (design §5.3), most certain first.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum How {
    /// The replacement text of the enclosing marked content.
    ActualText,
    /// The font's Unicode map.
    ToUnicode,
    /// The encoding: glyph names, predefined CMaps, the character collection's map.
    Encoding,
    /// The embedded font's own character map, read backwards.
    FontCmap,
    /// The glyph's outline matched against a known font.
    Recovered,
    /// Nothing: the glyph keeps its place with U+FFFD.
    #[default]
    None,
}

/// Glyphs as a structure of arrays, 24 bytes a glyph. Positions and advances are in the run's
/// text space units (font size, horizontal scaling and spacing applied): a glyph is drawn with
/// `[size·h_scale 0 0 size x y+rise]` times the run's matrix, and its advance (the glyph's own
/// width, without spacing) runs along x, or along y in vertical writing.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Glyphs {
    /// The font's glyph id.
    pub id: Vec<u16>,
    pub x: Vec<f32>,
    pub y: Vec<f32>,
    pub advance: Vec<f32>,
    /// Where the glyph's Unicode starts in [`Page::text`]; it runs to the next glyph's start.
    pub text_start: Vec<u32>,
    /// The bytes of the glyph's code in its string operand, in the item's source stream.
    pub source_start: Vec<u32>,
    pub source_len: Vec<u8>,
    pub how: Vec<How>,
}

impl Glyphs {
    pub fn len(&self) -> usize {
        self.id.len()
    }

    pub fn is_empty(&self) -> bool {
        self.id.is_empty()
    }
}

/// A path segment.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Verb {
    /// One point.
    Move,
    /// One point.
    Line,
    /// Three points: two controls and the end.
    Cubic,
    Close,
}

impl Verb {
    pub fn points(self) -> usize {
        match self {
            Verb::Move | Verb::Line => 1,
            Verb::Cubic => 3,
            Verb::Close => 0,
        }
    }
}

/// A path in user space: its verbs and points in the page's tables, and how it is painted.
#[derive(Clone, Debug, PartialEq)]
pub struct PathRec {
    /// [`Page::verbs`].
    pub verbs: Range<u32>,
    /// [`Page::points`], two values a point.
    pub points: Range<u32>,
    /// Filled, and by which rule (a clip path's rule).
    pub fill: Option<FillRule>,
    pub stroke: bool,
}

/// Where an image's data is.
#[derive(Clone, Debug, PartialEq)]
pub enum ImageData {
    /// An image object, by its opaque resource id.
    Resource(u32),
    /// An inline image: its parameters and data copied into [`Page::bytes`], as the format wrote
    /// them.
    Inline { params: Range<u32>, data: Range<u32> },
}

/// An image painted into the unit square of its state's CTM.
#[derive(Clone, Debug, PartialEq)]
pub struct ImageRec {
    pub data: ImageData,
    /// A stencil mask painted with the fill paint.
    pub stencil: bool,
    pub interpolate: bool,
}

/// A shading painted over the current clip, by its opaque resource id.
#[derive(Clone, Debug, PartialEq)]
pub struct ShadingRec {
    pub shading: u32,
}

/// Transparency group attributes of a placed list.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct GroupAttrs {
    pub isolated: bool,
    pub knockout: bool,
    /// The group's colour space, an opaque resource id.
    pub space: Option<u32>,
}

/// What a placed list is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum PlacedKind {
    /// A form: its content in its own coordinates.
    Form,
    /// A Type 3 glyph's procedure.
    Glyph,
    /// A tiling pattern's cell.
    Pattern,
}

/// A list painted with a matrix: a form or a Type 3 glyph used one or many times is read once
/// and placed each time.
#[derive(Clone, Debug, PartialEq)]
pub struct Placed {
    pub kind: PlacedKind,
    pub list: ListId,
    /// The list's space to the space of the list the placing item is in.
    pub matrix: Matrix,
    /// A clip in the list's own space (a form's bounding box).
    pub bbox: Option<[f32; 4]>,
    pub group: Option<GroupAttrs>,
    /// The source object, an opaque id (a form's object).
    pub object: u64,
}

/// A soft mask (ISO 32000-2 §11.6.5.2): its group's list, how it becomes a mask.
#[derive(Clone, Debug, PartialEq)]
pub struct MaskRec {
    pub list: ListId,
    pub matrix: Matrix,
    /// Luminosity (with this backdrop in the group's colour space, [`Page::values`]) or alpha.
    pub luminosity: bool,
    pub backdrop: Range<u32>,
    /// A transfer function, an opaque resource id.
    pub transfer: Option<u32>,
    pub group: GroupAttrs,
}

/// A marked-content sequence: the items of one list it covers.
#[derive(Clone, Debug, PartialEq)]
pub struct Mark {
    pub tag: Box<str>,
    pub list: ListId,
    /// Positions within the list.
    pub items: Range<u32>,
    /// The marked-content identifier that links it to the structure tree.
    pub mcid: Option<i32>,
    /// The replacement text (`ActualText`).
    pub actual_text: Option<Box<str>>,
    /// The properties, an opaque resource id.
    pub properties: Option<u32>,
    /// The enclosing mark.
    pub parent: Option<u32>,
}

/// What kind of source stream a range points into.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum SourceKind {
    /// One part of the page's content (`id` is its index).
    Content,
    Form,
    Glyph,
    Pattern,
}

/// A decoded stream that source ranges point into: `id` is the format's opaque id for it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct SourceStream {
    pub kind: SourceKind,
    pub id: u64,
}

/// The bytes of the operators that made an item, in [`Page::sources`]`[stream]`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Source {
    pub stream: u32,
    pub start: u32,
    pub end: u32,
}

/// What went wrong while reading a page; the page goes on without the item.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ProblemKind {
    /// An operator with the wrong number or kind of operands, skipped.
    Operands,
    /// An operator nobody defines, outside a compatibility section, skipped.
    UnknownOperator,
    /// Bytes that are no token, skipped to the next operator.
    Garbage,
    /// `q`/`Q`, `BT`/`ET` or marked content not balanced.
    Unbalanced,
    /// A font, image, colour space, shading, pattern, form or graphics state the page names
    /// but doesn't have, or that can't be read.
    Resource,
    /// A form, Type 3 glyph or pattern drawing itself, or nested too deep.
    Recursion,
    /// A page-reading limit reached: the page ends there.
    Limit,
    /// A content stream that couldn't be read.
    Stream,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Problem {
    pub kind: ProblemKind,
    pub detail: &'static str,
    pub source: Source,
}

/// A page's model.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Page {
    /// Every item of every list; [`Page::lists`] gives each list's range.
    pub items: Vec<Item>,
    /// The bytes that made each item (empty when the reader wasn't asked for sources).
    pub item_sources: Vec<Source>,
    /// Ranges of [`Page::items`]: the page's own list is [`Page::main`], the others are placed.
    pub lists: Vec<Range<u32>>,
    pub main: ListId,
    pub states: Vec<State>,
    pub runs: Vec<TextRun>,
    pub glyphs: Glyphs,
    /// Every glyph's Unicode, back to back.
    pub text: String,
    pub verbs: Vec<Verb>,
    pub points: Vec<f32>,
    pub paths: Vec<PathRec>,
    pub clip_runs: Vec<u32>,
    pub images: Vec<ImageRec>,
    pub shadings: Vec<ShadingRec>,
    pub placed: Vec<Placed>,
    pub masks: Vec<MaskRec>,
    pub marks: Vec<Mark>,
    /// Numbers that items share: colour components, dash arrays.
    pub values: Vec<f32>,
    /// Inline images' parameters and data.
    pub bytes: Vec<u8>,
    pub problems: Vec<Problem>,
    pub sources: Vec<SourceStream>,
    /// The page's own transparency group, when it has one.
    pub group: Option<GroupAttrs>,
}

impl Page {
    /// The items of a list.
    pub fn list(&self, list: ListId) -> &[Item] {
        match self.lists.get(list as usize) {
            Some(r) => &self.items[r.start as usize..r.end as usize],
            None => &[],
        }
    }

    /// Glyph `i`'s Unicode.
    pub fn glyph_text(&self, i: usize) -> &str {
        let start = self.glyphs.text_start[i] as usize;
        let end = self.glyphs.text_start.get(i + 1).map_or(self.text.len(), |&e| e as usize);
        &self.text[start..end]
    }

    /// The source of item `i` of [`Page::items`], when sources were kept.
    pub fn item_source(&self, i: usize) -> Option<Source> {
        self.item_sources.get(i).copied()
    }

    /// The bytes the model's arrays hold (vectors' lengths, not their spare capacity).
    pub fn bytes_used(&self) -> usize {
        use std::mem::size_of;
        let g = &self.glyphs;
        self.items.len() * size_of::<Item>()
            + self.item_sources.len() * size_of::<Source>()
            + self.lists.len() * size_of::<Range<u32>>()
            + self.states.len() * size_of::<State>()
            + self.runs.len() * size_of::<TextRun>()
            + g.len() * GLYPH_BYTES
            + self.text.len()
            + self.verbs.len()
            + self.points.len() * 4
            + self.paths.len() * size_of::<PathRec>()
            + self.clip_runs.len() * 4
            + self.images.len() * size_of::<ImageRec>()
            + self.shadings.len() * size_of::<ShadingRec>()
            + self.placed.len() * size_of::<Placed>()
            + self.masks.len() * size_of::<MaskRec>()
            + self.marks.iter().map(|m| size_of::<Mark>() + m.tag.len() + m.actual_text.as_ref().map_or(0, |t| t.len())).sum::<usize>()
            + self.values.len() * 4
            + self.bytes.len()
            + self.problems.len() * size_of::<Problem>()
            + self.sources.len() * size_of::<SourceStream>()
    }
}

/// What one glyph costs in [`Glyphs`].
pub const GLYPH_BYTES: usize = 2 + 4 + 4 + 4 + 4 + 4 + 1 + 1;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes() {
        assert_eq!(std::mem::size_of::<Item>(), 12);
        assert_eq!(GLYPH_BYTES, 24);
        assert!(RenderMode::from_code(7).unwrap().clips() && !RenderMode::Invisible.clips());
        assert!(RenderMode::FillStrokeClip.fills() && RenderMode::FillStrokeClip.strokes());
        assert_eq!(RenderMode::from_code(8), None);
        assert_eq!(Verb::Cubic.points(), 3);
    }

    #[test]
    fn page_accessors() {
        let mut p = Page { text: "abc".into(), ..Page::default() };
        p.glyphs.text_start = vec![0, 2];
        p.glyphs.id = vec![1, 2];
        assert_eq!((p.glyph_text(0), p.glyph_text(1)), ("ab", "c"));
        p.items.push(Item { kind: ItemKind::Text, index: 0, state: 0 });
        p.lists.push(0..1);
        assert_eq!(p.list(0).len(), 1);
        assert!(p.list(5).is_empty());
        assert_eq!(p.item_source(0), None);
        assert!(p.bytes_used() >= 3 + 2 * GLYPH_BYTES);
    }
}
