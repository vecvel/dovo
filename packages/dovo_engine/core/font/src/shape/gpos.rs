//! GPOS: single, pair, cursive, mark-to-base, mark-to-ligature, mark-to-mark, context and
//! chained context positioning; value records and anchors with their variation deltas; then the
//! old `kern` table fallback and the resolution of attachments into final offsets.

use super::apply::{Applier, ignores};
use super::buffer::{Attach, Buffer, GlyphPos, flag};
use super::gdef::class;
use super::layout::{ClassDef, Coverage, Lookup, Subtable, device_delta, i16_, lookup_flag, offset16, u16_};
use super::plan::LookupEntry;
use crate::font::Font;

/// A value record's adjustments: x and y placement, x and y advance.
type Value = [f32; 4];

impl<'p, 'a> Applier<'p, 'a> {
    /// Applies one GPOS subtable at `pos` (`ci` is the glyph's coverage index).
    pub(super) fn position(&mut self, lookup: &Lookup<'a>, e: &LookupEntry, sub: &Subtable<'a>, ci: u16, pos: usize, depth: u8) -> Option<usize> {
        let d = sub.data;
        let ci = ci as usize;
        match sub.kind {
            1 => {
                let format = u16_(d, 4)?;
                let v = match u16_(d, 0)? {
                    1 => self.value(d, 6, format)?,
                    2 => {
                        if ci >= u16_(d, 6)? as usize {
                            return None;
                        }
                        self.value(d, 8 + ci * value_size(format), format)?
                    }
                    _ => return None,
                };
                self.adjust(pos, v);
                Some(pos + 1)
            }
            2 => self.pair(lookup, e, d, ci, pos),
            3 => self.cursive(lookup, e, d, ci, pos),
            4 | 5 => self.mark_to_base(d, ci, pos, sub.kind == 5),
            6 => self.mark_to_mark(lookup, d, ci, pos),
            7 => self.context(lookup, e, sub, ci as u16, pos, depth),
            8 => self.chained_context(lookup, e, sub, ci as u16, pos, depth),
            _ => None,
        }
    }

    /// A value record at `at` in `base` (device offsets are from `base`).
    fn value(&self, base: &[u8], at: usize, format: u16) -> Option<Value> {
        let mut v = [0f32; 4];
        let mut field = at;
        for (i, out) in v.iter_mut().enumerate() {
            if format & (1 << i) != 0 {
                *out = i16_(base, field)? as f32;
                field += 2;
            }
        }
        let store = self.gdef.store.as_ref();
        for (i, out) in v.iter_mut().enumerate() {
            if format & (0x10 << i) != 0 {
                *out += device_delta(base, field, self.coords, store);
                field += 2;
            }
        }
        Some(v)
    }

    /// Horizontal text: the y advance adjustment belongs to vertical layout and is not applied.
    fn adjust(&mut self, i: usize, v: Value) {
        let p = &mut self.buf.pos[i];
        p.x_offset += v[0];
        p.y_offset += v[1];
        p.x_advance += v[2];
    }

    fn anchor(&self, data: &[u8]) -> Option<(f32, f32)> {
        let format = u16_(data, 0)?;
        let (mut x, mut y) = (i16_(data, 2)? as f32, i16_(data, 4)? as f32);
        // Format 2's contour point only moves the anchor under hinting.
        if format == 3 {
            let store = self.gdef.store.as_ref();
            x += device_delta(data, 6, self.coords, store);
            y += device_delta(data, 8, self.coords, store);
        } else if format != 1 && format != 2 {
            return None;
        }
        Some((x, y))
    }

    fn pair(&mut self, lookup: &Lookup, e: &LookupEntry, d: &[u8], ci: usize, pos: usize) -> Option<usize> {
        let (f1, f2) = (u16_(d, 4)?, u16_(d, 6)?);
        let (s1, s2) = (value_size(f1), value_size(f2));
        let j = self.next_glyph(lookup, e, pos)?;
        let second = self.buf.info[j].glyph;
        let (v1, v2) = match u16_(d, 0)? {
            1 => {
                if ci >= u16_(d, 8)? as usize {
                    return None;
                }
                let set = offset16(d, 10 + ci * 2)?;
                let n = u16_(set, 0)? as usize;
                let rec = 2 + s1 + s2;
                // Records are sorted by second glyph.
                let (mut lo, mut hi) = (0usize, n);
                let found = loop {
                    if lo >= hi {
                        return None;
                    }
                    let mid = (lo + hi) / 2;
                    let at = 2 + mid * rec;
                    match u16_(set, at)?.cmp(&second) {
                        std::cmp::Ordering::Less => lo = mid + 1,
                        std::cmp::Ordering::Greater => hi = mid,
                        std::cmp::Ordering::Equal => break at + 2,
                    }
                };
                // Device offsets in pair value records are from the pair set.
                (self.value(set, found, f1)?, self.value(set, found + s1, f2)?)
            }
            2 => {
                let c1 = ClassDef::at(d, 8).get(self.buf.info[pos].glyph) as usize;
                let c2 = ClassDef::at(d, 10).get(second) as usize;
                let (n1, n2) = (u16_(d, 12)? as usize, u16_(d, 14)? as usize);
                if c1 >= n1 || c2 >= n2 {
                    return None;
                }
                let at = 16 + (c1 * n2 + c2) * (s1 + s2);
                (self.value(d, at, f1)?, self.value(d, at + s1, f2)?)
            }
            _ => return None,
        };
        self.adjust(pos, v1);
        self.adjust(j, v2);
        // With no value for the second glyph, it can start the next pair.
        Some(if f2 == 0 { j } else { j + 1 })
    }

    fn cursive(&mut self, lookup: &Lookup, e: &LookupEntry, d: &[u8], ci: usize, pos: usize) -> Option<usize> {
        if u16_(d, 0)? != 1 {
            return None;
        }
        let n = u16_(d, 4)? as usize;
        if ci >= n {
            return None;
        }
        let exit = self.anchor(offset16(d, 6 + ci * 4 + 2)?)?;
        let j = self.next_glyph(lookup, e, pos)?;
        let cj = Coverage::at(d, 2)?.get(self.buf.info[j].glyph)? as usize;
        if cj >= n {
            return None;
        }
        let entry = self.anchor(offset16(d, 6 + cj * 4)?)?;
        // The exit of `pos` meets the entry of `j`: along the line through the advance of the
        // glyph on the left, across it through an attachment chain.
        if self.rtl {
            self.buf.pos[j].x_advance = entry.0 - exit.0;
        } else {
            self.buf.pos[pos].x_advance = exit.0 - entry.0;
        }
        // Without the right-to-left flag the first glyph stays on the baseline and the next one
        // hangs from it; with it, the last glyph does.
        let (child, parent, dy) = if lookup.flag & lookup_flag::RIGHT_TO_LEFT != 0 {
            (pos, j, entry.1 - exit.1)
        } else {
            (j, pos, exit.1 - entry.1)
        };
        // Never close a cycle: a parent already hanging from the child is detached first.
        if self.buf.pos[parent].attach == Attach::Cursive(child as u32) {
            self.buf.pos[parent].attach = Attach::None;
            self.buf.pos[parent].y_offset = 0.0;
        }
        let c = &mut self.buf.pos[child];
        c.attach = Attach::Cursive(parent as u32);
        c.y_offset = dy;
        Some(pos + 1)
    }

    /// The closest glyph before `pos` that isn't a mark (nor a default ignorable).
    fn preceding_base(&mut self, pos: usize) -> Option<usize> {
        let mut j = pos;
        while j > 0 {
            j -= 1;
            let g = &self.buf.info[j];
            if g.class != class::MARK && g.flags & flag::IGNORABLE == 0 {
                return Some(j);
            }
        }
        None
    }

    /// Mark-to-base (type 4) and mark-to-ligature (type 5): the same header, then a base array
    /// or a ligature array.
    fn mark_to_base(&mut self, d: &[u8], mi: usize, pos: usize, ligature: bool) -> Option<usize> {
        if u16_(d, 0)? != 1 {
            return None;
        }
        let j = self.preceding_base(pos)?;
        let bi = Coverage::at(d, 4)?.get(self.buf.info[j].glyph)? as usize;
        let classes = u16_(d, 6)? as usize;
        let marks = offset16(d, 8)?;
        let (class, mark_anchor) = mark_record(marks, mi)?;
        if class >= classes {
            return None;
        }
        let bases = offset16(d, 10)?;
        if bi >= u16_(bases, 0)? as usize {
            return None;
        }
        let base_anchor = if ligature {
            let attach = offset16(bases, 2 + bi * 2)?;
            let count = u16_(attach, 0)? as usize;
            if count == 0 {
                return None;
            }
            let (m, l) = (&self.buf.info[pos], &self.buf.info[j]);
            let component = if m.lig_id != 0 && m.lig_id == l.lig_id && m.lig_comp > 0 {
                (m.lig_comp as usize).min(count) - 1
            } else {
                count - 1
            };
            offset16(attach, 2 + (component * classes + class) * 2)?
        } else {
            offset16(bases, 2 + (bi * classes + class) * 2)?
        };
        self.attach_mark(pos, j, self.anchor(base_anchor)?, self.anchor(mark_anchor)?);
        Some(pos + 1)
    }

    fn mark_to_mark(&mut self, lookup: &Lookup, d: &[u8], mi: usize, pos: usize) -> Option<usize> {
        if u16_(d, 0)? != 1 {
            return None;
        }
        // The previous glyph the lookup doesn't skip must be a mark on the same base or the same
        // ligature component.
        let mut j = pos;
        let j = loop {
            if j == 0 {
                return None;
            }
            j -= 1;
            let g = &self.buf.info[j];
            if ignores(g, lookup.flag, lookup.filter) || g.flags & flag::IGNORABLE != 0 {
                continue;
            }
            break j;
        };
        let (m1, m2) = (&self.buf.info[pos], &self.buf.info[j]);
        if m2.class != class::MARK {
            return None;
        }
        let same = if m1.lig_id == m2.lig_id {
            m1.lig_id == 0 || m1.lig_comp == m2.lig_comp
        } else {
            // One of them is itself a ligature of marks.
            (m1.lig_id > 0 && m1.lig_comp == 0) || (m2.lig_id > 0 && m2.lig_comp == 0)
        };
        if !same {
            return None;
        }
        let bi = Coverage::at(d, 4)?.get(m2.glyph)? as usize;
        let classes = u16_(d, 6)? as usize;
        let (class, mark_anchor) = mark_record(offset16(d, 8)?, mi)?;
        let marks2 = offset16(d, 10)?;
        if class >= classes || bi >= u16_(marks2, 0)? as usize {
            return None;
        }
        let base_anchor = offset16(marks2, 2 + (bi * classes + class) * 2)?;
        self.attach_mark(pos, j, self.anchor(base_anchor)?, self.anchor(mark_anchor)?);
        Some(pos + 1)
    }

    fn attach_mark(&mut self, mark: usize, base: usize, base_anchor: (f32, f32), mark_anchor: (f32, f32)) {
        let p = &mut self.buf.pos[mark];
        p.x_offset = base_anchor.0 - mark_anchor.0;
        p.y_offset = base_anchor.1 - mark_anchor.1;
        p.attach = Attach::Mark(base as u32);
    }
}

fn value_size(format: u16) -> usize {
    (format & 0xFF).count_ones() as usize * 2
}

/// A mark array record: (class, anchor table).
fn mark_record(marks: &[u8], index: usize) -> Option<(usize, &[u8])> {
    if index >= u16_(marks, 0)? as usize {
        return None;
    }
    let at = 2 + index * 4;
    Some((u16_(marks, at)? as usize, offset16(marks, at + 2)?))
}

/// Pair kerning from the old `kern` table, between neighbouring glyphs that aren't marks, where
/// both carry the 'kern' feature bits. The table's pairs are in visual order (left, right).
pub(super) fn kern_table(font: &Font, buf: &mut Buffer, mask: u32, rtl: bool) {
    let mut prev: Option<usize> = None;
    for i in 0..buf.len() {
        let g = &buf.info[i];
        if g.class == class::MARK || g.flags & flag::IGNORABLE != 0 {
            continue;
        }
        if let Some(p) = prev
            && buf.info[p].mask & mask != 0
            && g.mask & mask != 0
        {
            let (left, right) = if rtl { (i, p) } else { (p, i) };
            let k = font.kern_pair(buf.info[left].glyph, buf.info[right].glyph);
            buf.pos[left].x_advance += k as f32;
        }
        prev = Some(i);
    }
}

/// GDEF marks take no room along the line; with `hang`, a mark's offset moves back by the
/// advance it loses, so it stays where it was drawn.
pub(super) fn zero_mark_advances(buf: &mut Buffer, hang: bool) {
    for (g, p) in buf.info.iter().zip(buf.pos.iter_mut()) {
        if g.class == class::MARK {
            if hang {
                p.x_offset -= p.x_advance;
                p.y_offset -= p.y_advance;
            }
            p.x_advance = 0.0;
            p.y_advance = 0.0;
        }
    }
}

/// Turns attachments into final offsets: a mark moves with the glyph it sits on (minus the
/// advances between them, so it lands on that glyph's origin), a cursive child with its parent's
/// cross-stream offset. Parents resolve before children; a chain that loops is cut.
pub(super) fn resolve_attachments(pos: &mut [GlyphPos], rtl: bool) {
    let n = pos.len();
    if pos.iter().all(|p| p.attach == Attach::None) {
        return;
    }
    // Prefix sums of advances: the pen position of each glyph in logical order.
    let mut pen = Vec::with_capacity(n + 1);
    let mut x = 0f32;
    for p in pos.iter() {
        pen.push(x);
        x += p.x_advance;
    }
    pen.push(x);
    // 0 unresolved, 1 in progress, 2 done.
    let mut state = vec![0u8; n];
    let mut stack: Vec<usize> = Vec::new();
    for start in 0..n {
        let mut i = start;
        while state[i] == 0 {
            state[i] = 1;
            stack.push(i);
            match pos[i].attach {
                Attach::Mark(p) | Attach::Cursive(p) if (p as usize) < n && p as usize != i => {
                    let p = p as usize;
                    if state[p] == 1 {
                        pos[i].attach = Attach::None; // a loop
                        break;
                    }
                    i = p;
                }
                _ => break,
            }
        }
        while let Some(i) = stack.pop() {
            match pos[i].attach {
                Attach::Mark(p) if (p as usize) < n => {
                    let p = p as usize;
                    pos[i].x_offset += pos[p].x_offset;
                    pos[i].y_offset += pos[p].y_offset;
                    // Logical order runs left to right in LTR and right to left in RTL.
                    if rtl {
                        if p < i {
                            pos[i].x_offset += pen[i + 1] - pen[p + 1];
                        } else {
                            pos[i].x_offset -= pen[p + 1] - pen[i + 1];
                        }
                    } else if p < i {
                        pos[i].x_offset -= pen[i] - pen[p];
                    } else {
                        pos[i].x_offset += pen[p] - pen[i];
                    }
                }
                Attach::Cursive(p) if (p as usize) < n => {
                    let p = p as usize;
                    pos[i].y_offset += pos[p].y_offset;
                }
                _ => {}
            }
            state[i] = 2;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mark_offsets_follow_their_base() {
        // base (advance 500), mark on it, mark on that mark.
        let mut pos = vec![
            GlyphPos { x_advance: 500.0, x_offset: 10.0, y_offset: 5.0, ..Default::default() },
            GlyphPos { x_offset: 200.0, y_offset: 600.0, attach: Attach::Mark(0), ..Default::default() },
            GlyphPos { x_offset: 0.0, y_offset: 150.0, attach: Attach::Mark(1), ..Default::default() },
        ];
        resolve_attachments(&mut pos, false);
        assert_eq!((pos[1].x_offset, pos[1].y_offset), (210.0 - 500.0, 605.0));
        assert_eq!((pos[2].x_offset, pos[2].y_offset), (210.0 - 500.0, 755.0));
        // Right to left: the mark's pen sits at the base's origin already (zero advance).
        let mut pos = vec![
            GlyphPos { x_advance: 500.0, ..Default::default() },
            GlyphPos { x_offset: 200.0, attach: Attach::Mark(0), ..Default::default() },
        ];
        resolve_attachments(&mut pos, true);
        assert_eq!(pos[1].x_offset, 200.0);
    }

    #[test]
    fn attachment_loops_are_cut() {
        let mut pos = vec![
            GlyphPos { y_offset: 1.0, attach: Attach::Cursive(1), ..Default::default() },
            GlyphPos { y_offset: 2.0, attach: Attach::Cursive(0), ..Default::default() },
        ];
        resolve_attachments(&mut pos, false);
        assert!(pos.iter().all(|p| p.y_offset.is_finite()));
    }
}
