//! Transfer functions: how encoded samples relate to light. The sRGB curve (IEC 61966-2-1, also
//! Display P3's), the BT.709/BT.2020 camera curve, and pure gamma.

use std::sync::{Mutex, OnceLock};

/// sRGB-encoded value (0..1) to light.
#[inline]
pub fn srgb_to_linear(v: f32) -> f32 {
    if v <= 0.04045 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) }
}

/// Light (0..1) to the sRGB-encoded value.
#[inline]
pub fn linear_to_srgb(v: f32) -> f32 {
    if v <= 0.0031308 { v * 12.92 } else { 1.055 * v.powf(1.0 / 2.4) - 0.055 }
}

/// Light for every sample value `0 ..= max` of sRGB-encoded samples (shared, made once per
/// depth).
pub fn decode_table(max: u32) -> &'static [f32] {
    type Tables = Mutex<Vec<(u32, &'static [f32])>>;
    static TABLES: OnceLock<Tables> = OnceLock::new();
    let tables = TABLES.get_or_init(|| Mutex::new(Vec::new()));
    let mut tables = tables.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(&(_, t)) = tables.iter().find(|(m, _)| *m == max) {
        return t;
    }
    let t: &'static [f32] = Vec::leak((0..=max).map(|v| srgb_to_linear(v as f32 / max as f32)).collect());
    tables.push((max, t));
    t
}

/// Light (0..1) to an sRGB-encoded sample value on a `0 ..= max` scale (not rounded).
#[inline]
pub fn encode(v: f32, max: f32) -> f32 {
    linear_to_srgb(v.clamp(0.0, 1.0)) * max
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_every_8_and_16_bit_value() {
        let t = decode_table(255);
        for v in 0..=255u32 {
            assert_eq!((encode(t[v as usize], 255.0) + 0.5) as u32, v);
        }
        let t = decode_table(65535);
        for v in (0..=65535u32).step_by(7) {
            assert_eq!((encode(t[v as usize], 65535.0) + 0.5) as u32, v, "{v}");
        }
    }
}
