use super::bits::Vc1BitReader;
use super::picture::{Vc1Frame, Vc1Plane};

#[derive(Clone, Copy, Debug)]
pub struct Vc1SpriteTransform {
    pub x_scale: i64,
    pub rotation1: i64,
    pub x_offset: i64,
    pub rotation2: i64,
    pub y_scale: i64,
    pub y_offset: i64,
    pub alpha: i64,
}

impl Default for Vc1SpriteTransform {
    fn default() -> Self {
        Self {
            x_scale: 1 << 16,
            rotation1: 0,
            x_offset: 0,
            rotation2: 0,
            y_scale: 1 << 16,
            y_offset: 0,
            alpha: 1 << 16,
        }
    }
}

pub struct Vc1Sprites;

impl Vc1Sprites {
    #[inline]
    fn fixed(bits: &mut Vc1BitReader<'_>) -> i64 {
        ((bits.read(30) as i64) - (1i64 << 29)) << 1
    }

    fn transform(bits: &mut Vc1BitReader<'_>) -> Vc1SpriteTransform {
        let mut t = Vc1SpriteTransform::default();
        match bits.read(2) {
            0 => {
                t.x_offset = Self::fixed(bits);
            }
            1 => {
                t.x_scale = Self::fixed(bits);
                t.y_scale = t.x_scale;
                t.x_offset = Self::fixed(bits);
            }
            2 => {
                t.x_scale = Self::fixed(bits);
                t.x_offset = Self::fixed(bits);
                t.y_scale = Self::fixed(bits);
            }
            _ => {
                t.x_scale = Self::fixed(bits);
                t.rotation1 = Self::fixed(bits);
                t.x_offset = Self::fixed(bits);
                t.rotation2 = Self::fixed(bits);
                t.y_scale = Self::fixed(bits);
            }
        }
        t.y_offset = Self::fixed(bits);
        t.alpha = if bits.flag() {
            Self::fixed(bits)
        } else {
            1 << 16
        };
        t
    }

    pub fn parse(bits: &mut Vc1BitReader<'_>, two_sprites: bool) -> Option<Vec<Vc1SpriteTransform>> {
        let mut out = vec![Self::transform(bits)];
        if two_sprites {
            out.push(Self::transform(bits));
        }
        bits.skip(2);
        if bits.read(30) != 0 {
            let count = bits.read(4);
            match count {
                7 => {
                    let _ = Self::transform(bits);
                }
                14 => {
                    let _ = Self::transform(bits);
                    let _ = Self::transform(bits);
                }
                _ => bits.skip(30 * count),
            }
            let count2 = bits.read(16);
            if !(0..=10).contains(&count2) {
                return None;
            }
            bits.skip(30 * count2);
        }
        bits.skip(1);
        if bits.bits_left() < -64 {
            return None;
        }
        Some(out)
    }

    pub fn draw(
        output: &mut Vc1Frame,
        width: usize,
        height: usize,
        sprites: &[&Vc1Frame],
        sprite_width: usize,
        sprite_height: usize,
        transforms: &[Vc1SpriteTransform],
    ) {
        let count = sprites.len().min(transforms.len());
        if count == 0 || width == 0 || height == 0 {
            return;
        }
        if transforms[..count]
            .iter()
            .any(|t| t.rotation1 != 0 || t.rotation2 != 0)
        {
            Self::draw_affine(
                output,
                width,
                height,
                &sprites[..count],
                sprite_width,
                sprite_height,
                &transforms[..count],
            );
            return;
        }
        let mut x_off = [0i64; 2];
        let mut x_adv = [0i64; 2];
        let mut y_off = [0i64; 2];
        let mut y_adv = [0i64; 2];
        let sw = sprite_width as i64;
        let sh = sprite_height as i64;
        let wi = width as i64;
        let hi = height as i64;
        for i in 0..count {
            let t = transforms[i];
            x_off[i] = t.x_offset.clamp(0, (sw - 1) << 16);
            x_adv[i] = t.x_scale;
            if x_adv[i] != (1 << 16) || (sw << 16) - (wi << 16) - x_off[i] != 0 {
                let max_x = ((sw << 16) - x_off[i] - 1) / wi;
                x_adv[i] = x_adv[i].clamp(0, max_x.max(0));
            }
            y_off[i] = t.y_offset.clamp(0, (sh - 1) << 16);
            let max_y = ((sh << 16) - y_off[i]) / hi;
            y_adv[i] = t.y_scale.clamp(0, max_y.max(0));
        }
        let alpha = if count > 1 {
            transforms[1].alpha.clamp(0, 0xFFFF)
        } else {
            0
        };
        let mut row_a = [vec![0u8; width + 1], vec![0u8; width + 1]];
        let mut row_b = [vec![0u8; width + 1], vec![0u8; width + 1]];

        for plane_idx in 0..3 {
            let shift = if plane_idx == 0 { 0 } else { 1 };
            let w = width >> shift;
            let h = height >> shift;
            let last_line = ((sprite_height >> shift) as i64) - 1;
            let last_col = ((sprite_width >> shift) as i64) - 1;
            if last_line < 0 || last_col < 0 {
                continue;
            }
            let out = output.plane_mut(plane_idx);
            let src0 = sprites[0].plane(plane_idx);
            let src1 = if count > 1 {
                Some(sprites[1].plane(plane_idx))
            } else {
                None
            };

            for row in 0..h {
                let mut sub = [0i64; 2];
                let mut line_off = [0usize; 2];
                let mut next_off = [0usize; 2];
                let mut use_resampled = [false; 2];
                for s in 0..count {
                    let src: &Vc1Plane = if s == 0 { src0 } else { src1.unwrap() };
                    let y = y_off[s] + y_adv[s] * (row as i64);
                    let line = (y >> 16).min(last_line) as usize;
                    let next = (line as i64 + 1).min(last_line) as usize;
                    sub[s] = y & 0xFFFF;
                    if (x_off[s] & 0xFFFF) == 0 && x_adv[s] == (1 << 16) {
                        let col = (x_off[s] >> 16) as usize;
                        line_off[s] = src.origin + line * src.stride + col;
                        next_off[s] = src.origin + next * src.stride + col;
                        use_resampled[s] = false;
                    } else {
                        let lo = src.origin + line * src.stride;
                        let no = src.origin + next * src.stride;
                        Self::resample_line(
                            &src.storage[lo..],
                            &mut row_a[s],
                            x_off[s],
                            x_adv[s],
                            w,
                            last_col,
                        );
                        Self::resample_line(
                            &src.storage[no..],
                            &mut row_b[s],
                            x_off[s],
                            x_adv[s],
                            w,
                            last_col,
                        );
                        use_resampled[s] = true;
                    }
                }
                let dst_off = out.origin + row * out.stride;
                let sample = |s: usize, is_bot: bool, x: usize| -> u8 {
                    if use_resampled[s] {
                        if is_bot { row_b[s][x] } else { row_a[s][x] }
                    } else {
                        let src = if s == 0 { src0 } else { src1.unwrap() };
                        let off = if is_bot { next_off[s] } else { line_off[s] };
                        src.storage[off + x]
                    }
                };
                if count == 1 {
                    for x in 0..w {
                        let v = Self::lerp(sample(0, false, x), sample(0, true, x), sub[0]);
                        out.storage[dst_off + x] = v as u8;
                    }
                } else if sub[0] != 0 || sub[1] == 0 {
                    for x in 0..w {
                        let a = Self::lerp(sample(0, false, x), sample(0, true, x), sub[0]);
                        let b = Self::lerp(sample(1, false, x), sample(1, true, x), sub[1]);
                        out.storage[dst_off + x] = (a + (((b - a) * alpha) >> 16)) as u8;
                    }
                } else {
                    let inverse = (1 << 16) - 1 - alpha;
                    for x in 0..w {
                        let b = Self::lerp(sample(1, false, x), sample(1, true, x), sub[1]);
                        let a = sample(0, false, x) as i64;
                        out.storage[dst_off + x] = (b + (((a - b) * inverse) >> 16)) as u8;
                    }
                }
            }
            if plane_idx == 0 {
                for s in 0..count {
                    x_off[s] >>= 1;
                    y_off[s] >>= 1;
                }
            }
        }
    }

    fn draw_affine(
        output: &mut Vc1Frame,
        width: usize,
        height: usize,
        sprites: &[&Vc1Frame],
        sprite_width: usize,
        sprite_height: usize,
        transforms: &[Vc1SpriteTransform],
    ) {
        let alpha = if sprites.len() > 1 {
            transforms[1].alpha.clamp(0, 0xFFFF)
        } else {
            0
        };
        for plane_idx in 0..3 {
            let shift = if plane_idx == 0 { 0 } else { 1 };
            let w = width >> shift;
            let h = height >> shift;
            let max_x = ((sprite_width >> shift) as i64) - 1;
            let max_y = ((sprite_height >> shift) as i64) - 1;
            if max_x < 0 || max_y < 0 {
                continue;
            }
            let out = output.plane_mut(plane_idx);
            for row in 0..h {
                let dst_off = out.origin + row * out.stride;
                let ry = row as i64;
                for x in 0..w {
                    let rx = x as i64;
                    let mut value = 0i64;
                    for (i, t) in transforms.iter().enumerate() {
                        let sx = t.x_scale * rx + t.rotation1 * ry + (t.x_offset >> shift);
                        let sy = t.rotation2 * rx + t.y_scale * ry + (t.y_offset >> shift);
                        let cx = sx.clamp(0, max_x << 16);
                        let cy = sy.clamp(0, max_y << 16);
                        let x0 = cx >> 16;
                        let y0 = cy >> 16;
                        let x1 = (x0 + 1).min(max_x) as usize;
                        let y1 = (y0 + 1).min(max_y) as usize;
                        let fx = cx & 0xFFFF;
                        let fy = cy & 0xFFFF;
                        let src = sprites[i].plane(plane_idx);
                        let r0 = src.origin + (y0 as usize) * src.stride;
                        let r1 = src.origin + y1 * src.stride;
                        let x0u = x0 as usize;
                        let top = Self::lerp(src.storage[r0 + x0u], src.storage[r0 + x1], fx);
                        let bottom = Self::lerp(src.storage[r1 + x0u], src.storage[r1 + x1], fx);
                        let sample = top + (((bottom - top) * fy) >> 16);
                        value = if i == 0 {
                            sample
                        } else {
                            value + (((sample - value) * alpha) >> 16)
                        };
                    }
                    out.storage[dst_off + x] = value.clamp(0, 255) as u8;
                }
            }
        }
    }

    #[inline]
    fn lerp(a: u8, b: u8, phase: i64) -> i64 {
        let x = a as i64;
        if phase == 0 {
            x
        } else {
            x + ((((b as i64) - x) * phase) >> 16)
        }
    }

    #[inline]
    fn resample_line(
        src: &[u8],
        dst: &mut [u8],
        offset: i64,
        advance: i64,
        count: usize,
        last: i64,
    ) {
        let mut o = offset;
        for slot in dst.iter_mut().take(count) {
            let k = (o >> 16).min(last) as usize;
            let k1 = ((k as i64) + 1).min(last) as usize;
            let a = src[k] as i64;
            let b = src[k1] as i64;
            *slot = (a + (((b - a) * (o & 0xFFFF)) >> 16)) as u8;
            o += advance;
        }
    }
}
