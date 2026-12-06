//! GSUB: single, multiple, alternate, ligature, context, chained context and reverse chaining
//! single substitution (extension subtables are resolved when the table is parsed).

use super::apply::{Applier, Follower, MAX_CONTEXT, Seq, array};
use super::buffer::{Buffer, GlyphInfo, flag};
use super::gdef::class;
use super::layout::{Lookup, Subtable, offset16, u16_};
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
                let set = offset16(d, 6 + ci * 2)?;
                let follower = self.follower(lookup, pos, e.mask);
                for l in 0..u16_(set, 0)? as usize {
                    let Some(lig) = offset16(set, 2 + l * 2) else { continue };
                    let (Some(glyph), Some(count)) = (u16_(lig, 0), u16_(lig, 2)) else { continue };
                    let Some(components) = array(lig, 4, (count as usize).saturating_sub(1)) else { continue };
                    if count == 0 {
                        continue;
                    }
                    // Most ligatures of a set differ in their second glyph: reject those at once.
                    let rejected = match follower {
                        _ if count == 1 => false,
                        Follower::None => true,
                        Follower::Glyph(g) => u16_(components, 0) != Some(g),
                        Follower::Any => false,
                    };
                    if rejected {
                        continue;
                    }
                    let mut at = [0usize; MAX_CONTEXT];
                    let Some(n) = self.match_input(lookup, pos, Seq::Glyphs(components), e.mask, &mut at) else { continue };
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
                if !self.match_backtrack(lookup, pos, Seq::Coverages(d, backtrack)) || !self.match_lookahead(lookup, pos, Seq::Coverages(d, lookahead)) {
                    return None;
                }
                self.replace(pos, glyph);
                Some(pos)
            }
            _ => None,
        }
    }

    fn replace(&mut self, pos: usize, glyph: u16) {
        self.buf.digest.add(glyph);
        let g = &mut self.buf.info[pos];
        g.glyph = glyph;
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
        let digest = &mut self.buf.digest;
        let new = glyphs.as_chunks::<2>().0.iter().enumerate().map(|(i, &c)| {
            let mut g = GlyphInfo { glyph: u16::from_be_bytes(c), ..src };
            g.flags |= flag::MULTIPLIED;
            if src.lig_id == 0 {
                g.lig_comp = i as u8;
            }
            digest.add(g.glyph);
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
        self.buf.digest.add(glyph);
        let g = &mut self.buf.info[first];
        g.glyph = glyph;
        g.cluster = cluster;
        g.lig_id = id;
        g.lig_comp = 0;
        g.lig_count = at.len().min(255) as u8;
        g.flags &= !(flag::IGNORABLE | flag::NON_JOINER);
        Buffer::classify(g, self.gdef, Some(class::LIGATURE));
    }
}
