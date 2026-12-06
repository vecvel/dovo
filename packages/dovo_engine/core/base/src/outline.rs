//! Vector outlines passed from whoever reads them (a font's glyphs, a PDF path) to whoever draws
//! or measures them, so neither side depends on the other.

/// Receives one outline as a sequence of contours. Each contour starts with `move_to` and ends
/// with `close`; curves continue from the current point. Coordinates are in the producer's units
/// (font units for glyphs) after any transform the caller asked the producer to apply.
pub trait OutlineSink {
    /// Starts a new contour at (x, y).
    fn move_to(&mut self, x: f32, y: f32);
    /// A straight segment to (x, y).
    fn line_to(&mut self, x: f32, y: f32);
    /// A quadratic Bézier segment with control point (x1, y1), ending at (x, y).
    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32);
    /// A cubic Bézier segment with control points (x1, y1) and (x2, y2), ending at (x, y).
    fn cubic_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32);
    /// Closes the current contour back to its start.
    fn close(&mut self);
}
