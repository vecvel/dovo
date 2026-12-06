//! GSUB: single, multiple, alternate, ligature, context, chained context and reverse chaining
//! single substitution (extension subtables are resolved when the table is parsed).

use super::apply::{Applier, MAX_CONTEXT, Seq, array, chained_rule_parts};
use super::buffer::{Buffer, GlyphInfo, flag};
use super::gdef::class;
use super::layout::{ClassDef, Compiled, LayoutTable, Lookup, Subtable, offset16, u16_};
use super::plan::LookupEntry;

impl<'p, 'a> Applier<'p, 'a> {
    /// Applies one GSUB subtable at `pos` (`ci` is the glyph's coverage index).
    pub(super) fn substitute(&mut self, lookup: &Lookup<'a>, e: &LookupEntry, sub: &Subtable<'a>, ci: u16, pos: usize, depth: u8) -> Option<usize> {
        let d = sub.data;
        let ci = ci as usize;
        match sub.kind {
            1 => {
                let glyph = match u16_(d, 0)? {
                    1 => self.buf.info[pos].glyph.wrapping_add(u16_(d, 4)?),
                    2 => {
                        if ci >= u16_(d, 4)? as usize {
                            return None;
                        }
                        u16_(d, 6 + ci * 2)?
                    }
                    _ => return None,
                };
                self.replace(pos, glyph);
                Some(pos + 1)
            }
            2 => {
                if u16_(d, 0)? != 1 || ci >= u16_(d, 4)? as usize {
                    return None;
                }
                let seq = offset16(d, 6 + ci * 2)?;
                let n = u16_(seq, 0)? as usize;
                let glyphs = array(seq, 2, n)?;
                self.multiple(pos, glyphs)
            }
            3 => {
                if u16_(d, 0)? != 1 || ci >= u16_(d, 4)? as usize {
                    return None;
                }
                let set = offset16(d, 6 + ci * 2)?;
                // The feature's value picks the alternate, 1 for the first.
                let value = e.value(self.buf.info[pos].mask) as usize;
                if value == 0 || value > u16_(set, 0)? as usize {
                    return None;
                }
                let glyph = u16_(set, 2 + (value - 1) * 2)?;
                self.replace(pos, glyph);
                Some(pos + 1)
            }
            4 => {
                if u16_(d, 0)? != 1 || ci >= u16_(d, 4)? as usize {
                    return None;
                }
                if let Some(Compiled::Ligatures(sets)) = lookup.compiled(sub) {
                    let set = sets.set(ci)?;
                    let follower = self.follower(lookup, e, pos);
                    for l in set {
                        let lig = sets.get(d, l);
                        if lig.count > 1 && follower.rejects_second(lig.second) {
                            continue;
                        }
                        let mut at = [0usize; MAX_CONTEXT];
                        let Some(n) = self.match_input(lookup, e, pos, Seq::Glyphs(lig.components), &mut at) else { continue };
                        self.ligate(lig.glyph, &at[..n]);
                        return Some(pos + 1);
                    }
                    return None;
                }
                let set = offset16(d, 6 + ci * 2)?;
                let follower = self.follower(lookup, e, pos);
                for l in 0..u16_(set, 0)? as usize {
                    let Some(lig) = offset16(set, 2 + l * 2) else { continue };
                    let (Some(glyph), Some(count)) = (u16_(lig, 0), u16_(lig, 2)) else { continue };
                    let Some(components) = array(lig, 4, (count as usize).saturating_sub(1)) else { continue };
                    if count == 0 {
                        continue;
                    }
                    if follower.rejects(Seq::Glyphs(components), None) {
                        continue;
                    }
                    let mut at = [0usize; MAX_CONTEXT];
                    let Some(n) = self.match_input(lookup, e, pos, Seq::Glyphs(components), &mut at) else { continue };
                    self.ligate(glyph, &at[..n]);
                    return Some(pos + 1);
                }
                None
            }
            5 => self.context(lookup, e, sub, ci as u16, pos, depth),
            6 => self.chained_context(lookup, e, sub, ci as u16, pos, depth),
            8 => {
                // Only from the reverse driver: never nested.
                if depth > 0 || u16_(d, 0)? != 1 {
                    return None;
                }
                let nb = u16_(d, 4)? as usize;
                let backtrack = array(d, 6, nb)?;
                let at = 6 + nb * 2;
                let na = u16_(d, at)? as usize;
                let lookahead = array(d, at + 2, na)?;
                let at = at + 2 + na * 2;
                if ci >= u16_(d, at)? as usize {
                    return None;
                }
                let glyph = u16_(d, at + 2 + ci * 2)?;
                if !self.match_backtrack(lookup, e, pos, Seq::Coverages(d, backtrack)) || !self.match_lookahead(lookup, e, pos, pos, Seq::Coverages(d, lookahead)) {
                    return None;
                }
                self.replace(pos, glyph);
                Some(pos)
            }
            _ => None,
        }
    }

    fn replace(&mut self, pos: usize, glyph: u16) {
        self.buf.glyphs.add(glyph);
        let g = &mut self.buf.info[pos];
        g.glyph = glyph;
        g.flags |= flag::SUBSTITUTED;
        Buffer::classify(g, self.gdef, None);
    }

    fn multiple(&mut self, pos: usize, glyphs: &[u8]) -> Option<usize> {
        let n = glyphs.len() / 2;
        match n {
            0 => {
                // An empty sequence deletes the glyph.
                self.buf.info.remove(pos);
                return Some(pos);
            }
            1 => {
                self.replace(pos, u16::from_be_bytes([glyphs[0], glyphs[1]]));
                return Some(pos + 1);
            }
            _ => {}
        }
        if self.buf.len() + n - 1 > self.buf.max_len {
            return None;
        }
        let src = self.buf.info[pos];
        let set = &mut self.buf.glyphs;
        let new = glyphs.as_chunks::<2>().0.iter().enumerate().map(|(i, &c)| {
            let mut g = GlyphInfo { glyph: u16::from_be_bytes(c), ..src };
            g.flags |= flag::SUBSTITUTED | flag::MULTIPLIED;
            if src.lig_id == 0 {
                g.lig_comp = i as u8;
            }
            set.add(g.glyph);
            Buffer::classify(&mut g, self.gdef, Some(src.class));
            g
        });
        self.buf.info.splice(pos..pos + 1, new);
        Some(pos + n)
    }

    /// Replaces the glyphs at `at` with a ligature. Marks the lookup skipped between components
    /// stay, after the ligature, remembering which component they followed.
    fn ligate(&mut self, glyph: u16, at: &[usize]) {
        let first = at[0];
        if at.len() == 1 {
            self.replace(first, glyph);
            return;
        }
        let last = at[at.len() - 1];
        let id = self.buf.new_lig_id();
        let mut component = 1u8;
        let mut next = 1;
        let mut cluster = self.buf.info[first].cluster;
        for i in first + 1..=last {
            if next < at.len() && at[next] == i {
                component = component.saturating_add(1);
                next += 1;
                cluster = cluster.min(self.buf.info[i].cluster);
            } else {
                let m = &mut self.buf.info[i];
                m.lig_id = id;
                m.lig_comp = component;
            }
        }
        for &i in at[1..].iter().rev() {
            self.buf.info.remove(i);
        }
        self.buf.glyphs.add(glyph);
        let g = &mut self.buf.info[first];
        g.glyph = glyph;
        g.cluster = cluster;
        g.lig_id = id;
        g.lig_comp = 0;
        g.lig_count = at.len().min(255) as u8;
        g.flags &= !(flag::IGNORABLE | flag::NON_JOINER | flag::MULTIPLIED);
        g.flags |= flag::SUBSTITUTED | flag::LIGATED;
        Buffer::classify(g, self.gdef, Some(class::LIGATURE));
    }
}

/// Whether GSUB lookup `index` would substitute the glyph sequence `glyphs` on its own: a
/// subtable takes the whole sequence as its input. With `zero_context`, chained rules that need
/// glyphs before or after don't count. Shaping models use this to ask what forms a font has.
pub(super) fn would_substitute(table: &LayoutTable, index: u16, glyphs: &[u16], zero_context: bool) -> bool {
    let Some(lookup) = table.lookup(index) else { return false };
    let Some(&first) = glyphs.first() else { return false };
    if glyphs.len() > MAX_CONTEXT || !lookup.may_start(first) {
        return false;
    }
    lookup.subtables.iter().any(|sub| would_apply(sub, glyphs, zero_context).unwrap_or(false))
}

fn would_apply(sub: &Subtable, glyphs: &[u16], zero_context: bool) -> Option<bool> {
    let d = sub.data;
    let first = glyphs[0];
    let rest = &glyphs[1..];
    let input_is = |input: Seq| input.len() == rest.len() && rest.iter().enumerate().all(|(k, &g)| input.matches(k, g));
    let format = u16_(d, 0)?;
    match sub.kind {
        1..=3 | 8 => Some(glyphs.len() == 1 && sub.coverage.get(first).is_some()),
        4 => {
            let ci = sub.coverage.get(first)? as usize;
            if format != 1 || ci >= u16_(d, 4)? as usize {
                return Some(false);
            }
            let set = offset16(d, 6 + ci * 2)?;
            Some((0..u16_(set, 0)? as usize).any(|l| {
                let Some(lig) = offset16(set, 2 + l * 2) else { return false };
                let count = u16_(lig, 2).unwrap_or(0) as usize;
                count == glyphs.len() && array(lig, 4, count - 1).is_some_and(|c| input_is(Seq::Glyphs(c)))
            }))
        }
        5 | 6 if format == 3 => {
            if sub.kind == 5 {
                let count = u16_(d, 2)? as usize;
                return Some(count == glyphs.len() && input_is(Seq::Coverages(d, array(d, 8, count.saturating_sub(1))?)));
            }
            let nb = u16_(d, 2)? as usize;
            let ni = u16_(d, 4 + nb * 2)? as usize;
            let na = u16_(d, 6 + nb * 2 + ni * 2)? as usize;
            let context_ok = !zero_context || (nb == 0 && na == 0);
            Some(context_ok && ni == glyphs.len() && input_is(Seq::Coverages(d, array(d, 6 + nb * 2 + 2, ni.saturating_sub(1))?)))
        }
        5 | 6 => {
            let chained = sub.kind == 6;
            // Format 1 picks the rule set by coverage, format 2 by class (without coverage).
            let (classes, sets_at) = match (format, chained) {
                (1, _) => (None, 6),
                (2, false) => (Some(ClassDef::at(d, 4)), 8),
                (2, true) => (Some(ClassDef::at(d, 6)), 12),
                _ => return Some(false),
            };
            let set_index = match classes {
                Some(c) => c.get(first) as usize,
                None => sub.coverage.get(first)? as usize,
            };
            if set_index >= u16_(d, sets_at - 2)? as usize {
                return Some(false);
            }
            let set = offset16(d, sets_at + set_index * 2)?;
            let seq = |a| match classes {
                Some(c) => Seq::Classes(c, a),
                None => Seq::Glyphs(a),
            };
            Some((0..u16_(set, 0)? as usize).any(|r| {
                let Some(rule) = offset16(set, 2 + r * 2) else { return false };
                if chained {
                    let Some(parts) = chained_rule_parts(rule) else { return false };
                    let context_ok = !zero_context || (parts.backtrack.is_empty() && parts.lookahead.is_empty());
                    context_ok && input_is(seq(parts.input))
                } else {
                    let count = u16_(rule, 0).unwrap_or(0) as usize;
                    count > 0 && array(rule, 4, count - 1).is_some_and(|a| input_is(seq(a)))
                }
            }))
        }
        _ => Some(false),
    }
}
