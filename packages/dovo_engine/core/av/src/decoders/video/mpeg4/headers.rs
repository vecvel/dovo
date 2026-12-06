//! Headers for ISO/IEC 14496-2 (VOL, VOP, sprite trajectories, complexity estimation),
//! ITU-T H.263 (baseline, PLUSPTYPE version 2, I263), Flash H.263, and encoder identity / quirks.

use std::collections::HashSet;

use crate::decoders::video::VideoColour;
use crate::decoders::video::mpeg4::bits::M4vBitReader;
use crate::decoders::video::mpeg4::tables::{
    DEFAULT_INTER_MATRIX, DEFAULT_INTRA_MATRIX, M4vTables, ZIGZAG,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VopType {
    I = 0,
    P = 1,
    B = 2,
    S = 3,
}

impl VopType {
    pub fn from_raw(v: i32) -> Option<Self> {
        match v {
            0 => Some(Self::I),
            1 => Some(Self::P),
            2 => Some(Self::B),
            3 => Some(Self::S),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum SpriteMode {
    #[default]
    None = 0,
    StaticSprite = 1,
    Gmc = 2,
}

#[derive(Clone, Debug, Default)]
pub struct Complexity {
    pub method: i32,
    pub shape: [bool; 6],
    pub intra_blocks: bool,
    pub inter_blocks: bool,
    pub inter4v_blocks: bool,
    pub not_coded_blocks: bool,
    pub dct_coefs: bool,
    pub dct_lines: bool,
    pub vlc_symbols: bool,
    pub vlc_bits: bool,
    pub apm: bool,
    pub npm: bool,
    pub interpolate_mc_q: bool,
    pub forw_back_mc_q: bool,
    pub halfpel2: bool,
    pub halfpel4: bool,
    pub sadct: bool,
    pub quarterpel: bool,
}

/// Video object layer (14496-2 section 6.2.3), or the fixed layer an H.263 picture implies.
#[derive(Clone, Debug)]
pub struct Vol {
    pub verid: i32,
    pub object_type: i32,
    pub par_width: i32,
    pub par_height: i32,
    pub low_delay: bool,
    pub control_parameters: bool,
    pub shape: i32,
    pub time_resolution: i32,
    pub time_increment_bits: usize,
    pub fixed_rate: bool,
    pub fixed_increment: i32,
    pub width: usize,
    pub height: usize,
    pub interlaced: bool,
    pub sprite: SpriteMode,
    pub warping_points: usize,
    pub warping_accuracy: usize,
    pub brightness_change: bool,
    pub quant_precision: usize,
    pub bits_per_pixel: i32,
    pub mpeg_quant: bool,
    pub intra_matrix: [u8; 64],
    pub inter_matrix: [u8; 64],
    pub quarter_sample: bool,
    pub complexity: Option<Complexity>,
    pub resync_markers: bool,
    pub data_partitioned: bool,
    pub reversible_vlc: bool,
    pub newpred: bool,
    pub reduced_resolution: bool,
    pub scalable: bool,
    pub colour: VideoColour,
}

impl Default for Vol {
    fn default() -> Self {
        Self {
            verid: 1,
            object_type: 1,
            par_width: 1,
            par_height: 1,
            low_delay: false,
            control_parameters: false,
            shape: 0,
            time_resolution: 0,
            time_increment_bits: 1,
            fixed_rate: false,
            fixed_increment: 0,
            width: 0,
            height: 0,
            interlaced: false,
            sprite: SpriteMode::None,
            warping_points: 0,
            warping_accuracy: 0,
            brightness_change: false,
            quant_precision: 5,
            bits_per_pixel: 8,
            mpeg_quant: false,
            intra_matrix: DEFAULT_INTRA_MATRIX,
            inter_matrix: DEFAULT_INTER_MATRIX,
            quarter_sample: false,
            complexity: None,
            resync_markers: false,
            data_partitioned: false,
            reversible_vlc: false,
            newpred: false,
            reduced_resolution: false,
            scalable: false,
            colour: VideoColour::default(),
        }
    }
}

impl Vol {
    pub fn short_header(width: usize, height: usize) -> Self {
        Self {
            width,
            height,
            low_delay: true,
            time_resolution: 30000,
            time_increment_bits: 15,
            ..Default::default()
        }
    }

    pub fn is_supported(&self) -> bool {
        self.shape == 0
            && self.sprite != SpriteMode::StaticSprite
            && !self.scalable
            && self.bits_per_pixel == 8
            && self.width > 0
            && self.height > 0
            && self.width <= 4096
            && self.height <= 4096
    }

    pub fn parse(r: &mut M4vBitReader<'_>, visual_verid: i32) -> Option<Self> {
        let mut v = Self {
            verid: visual_verid,
            ..Default::default()
        };
        r.skip(1); // random_accessible_vol
        v.object_type = r.read(8);
        if r.flag() {
            v.verid = r.read(4);
            r.skip(3);
        }
        let aspect = r.read(4);
        match aspect {
            2 => (v.par_width, v.par_height) = (12, 11),
            3 => (v.par_width, v.par_height) = (10, 11),
            4 => (v.par_width, v.par_height) = (16, 11),
            5 => (v.par_width, v.par_height) = (40, 33),
            15 => {
                v.par_width = r.read(8).max(1);
                v.par_height = r.read(8).max(1);
            }
            _ => {}
        }
        if r.flag() {
            v.control_parameters = true;
            r.skip(2);
            v.low_delay = r.flag();
            if r.flag() {
                r.skip(15 + 1 + 15 + 1 + 15 + 1 + 3 + 11 + 1 + 15 + 1);
            }
        }
        v.shape = r.read(2);
        if v.shape == 3 && v.verid != 1 {
            r.skip(4);
        }
        r.marker();
        v.time_resolution = r.read(16);
        r.marker();
        let mut bits = 1usize;
        while (1i32 << bits) < v.time_resolution && bits < 16 {
            bits += 1;
        }
        v.time_increment_bits = bits;
        v.fixed_rate = r.flag();
        if v.fixed_rate {
            v.fixed_increment = r.read(bits);
        }
        if v.shape == 2 {
            return Some(v);
        }
        if v.shape == 0 {
            r.marker();
            v.width = r.read(13) as usize;
            r.marker();
            v.height = r.read(13) as usize;
            r.marker();
        }
        v.interlaced = r.flag();
        r.skip(1); // obmc_disable
        v.sprite = match r.read(if v.verid == 1 { 1 } else { 2 }) {
            1 => SpriteMode::StaticSprite,
            2 => SpriteMode::Gmc,
            _ => SpriteMode::None,
        };
        if v.sprite != SpriteMode::None {
            if v.sprite != SpriteMode::Gmc {
                r.skip(13 + 1 + 13 + 1 + 13 + 1 + 13 + 1);
            }
            v.warping_points = r.read(6) as usize;
            v.warping_accuracy = r.read(2) as usize;
            v.brightness_change = r.flag();
            if v.sprite != SpriteMode::Gmc {
                r.skip(1);
            }
        }
        if v.verid != 1 && v.shape != 0 {
            r.skip(1);
        }
        if r.flag() {
            v.quant_precision = r.read(4) as usize;
            v.bits_per_pixel = r.read(4);
        }
        if v.shape == 3 {
            r.skip(3);
        }
        v.mpeg_quant = r.flag();
        if v.mpeg_quant {
            if r.flag() {
                v.intra_matrix = read_matrix(r, DEFAULT_INTRA_MATRIX);
            }
            if r.flag() {
                v.inter_matrix = read_matrix(r, DEFAULT_INTER_MATRIX);
            }
            if v.shape == 3 {
                return None;
            }
        }
        if v.verid != 1 {
            v.quarter_sample = r.flag();
        }
        if !r.flag() {
            v.complexity = Some(read_complexity(r));
        }
        v.resync_markers = !r.flag();
        v.data_partitioned = r.flag();
        if v.data_partitioned {
            v.reversible_vlc = r.flag();
        }
        if v.verid != 1 {
            v.newpred = r.flag();
            if v.newpred {
                r.skip(3);
            }
            v.reduced_resolution = r.flag();
        }
        v.scalable = r.flag();
        if r.overrun() { None } else { Some(v) }
    }

    pub fn skip_complexity(&self, r: &mut M4vBitReader<'_>, vop_type: VopType) {
        let Some(c) = &self.complexity else { return };
        if c.method != 0 {
            return;
        }
        match vop_type {
            VopType::I => {
                for &f in c.shape.iter().chain([
                    &c.intra_blocks,
                    &c.not_coded_blocks,
                    &c.dct_coefs,
                    &c.dct_lines,
                    &c.vlc_symbols,
                ]) {
                    if f {
                        r.skip(8);
                    }
                }
                if c.vlc_bits {
                    r.skip(4);
                }
                if c.sadct {
                    r.skip(8);
                }
            }
            VopType::P | VopType::B => {
                for &f in c.shape.iter().chain([
                    &c.intra_blocks,
                    &c.not_coded_blocks,
                    &c.dct_coefs,
                    &c.dct_lines,
                    &c.vlc_symbols,
                ]) {
                    if f {
                        r.skip(8);
                    }
                }
                if c.vlc_bits {
                    r.skip(4);
                }
                let motion = [
                    c.inter_blocks,
                    c.inter4v_blocks,
                    c.apm,
                    c.npm,
                    c.forw_back_mc_q,
                    c.halfpel2,
                    c.halfpel4,
                    vop_type == VopType::B && c.interpolate_mc_q,
                    c.sadct,
                    c.quarterpel,
                ];
                for f in motion {
                    if f {
                        r.skip(8);
                    }
                }
            }
            VopType::S => {
                if self.sprite != SpriteMode::StaticSprite {
                    return;
                }
                for f in [
                    c.intra_blocks,
                    c.not_coded_blocks,
                    c.dct_coefs,
                    c.dct_lines,
                    c.vlc_symbols,
                ] {
                    if f {
                        r.skip(8);
                    }
                }
                if c.vlc_bits {
                    r.skip(4);
                }
                for f in [
                    c.inter_blocks,
                    c.inter4v_blocks,
                    c.apm,
                    c.npm,
                    c.forw_back_mc_q,
                    c.halfpel2,
                    c.halfpel4,
                    c.interpolate_mc_q,
                ] {
                    if f {
                        r.skip(8);
                    }
                }
            }
        }
    }

    pub fn macroblock_number_bits(count: usize) -> usize {
        let mut bits = 1usize;
        while (1usize << bits) < count {
            bits += 1;
        }
        bits
    }
}

fn read_matrix(r: &mut M4vBitReader<'_>, fallback: [u8; 64]) -> [u8; 64] {
    let mut m = fallback;
    let mut last = 0u8;
    for i in 0..64 {
        let value = r.read(8) as u8;
        if value == 0 {
            for j in i..64 {
                m[ZIGZAG[j] as usize] = last;
            }
            break;
        }
        last = value;
        m[ZIGZAG[i] as usize] = value;
    }
    m
}

fn read_complexity(r: &mut M4vBitReader<'_>) -> Complexity {
    let mut c = Complexity {
        method: r.read(2),
        ..Default::default()
    };
    if c.method < 2 {
        if !r.flag() {
            for s in &mut c.shape {
                *s = r.flag();
            }
        }
        if !r.flag() {
            c.intra_blocks = r.flag();
            c.inter_blocks = r.flag();
            c.inter4v_blocks = r.flag();
            c.not_coded_blocks = r.flag();
        }
        r.marker();
        if !r.flag() {
            c.dct_coefs = r.flag();
            c.dct_lines = r.flag();
            c.vlc_symbols = r.flag();
            c.vlc_bits = r.flag();
        }
        if !r.flag() {
            c.apm = r.flag();
            c.npm = r.flag();
            c.interpolate_mc_q = r.flag();
            c.forw_back_mc_q = r.flag();
            c.halfpel2 = r.flag();
            c.halfpel4 = r.flag();
        }
        r.marker();
        if c.method == 1 && !r.flag() {
            c.sadct = r.flag();
            c.quarterpel = r.flag();
        }
    }
    c
}

#[derive(Clone, Copy, Debug, Default)]
pub struct H263Options {
    pub plus: bool,
    pub long_vectors: bool,
    pub umv_plus: bool,
    pub advanced_prediction: bool,
    pub pb_frame: i32,
    pub advanced_intra: bool,
    pub deblocking: bool,
    pub slice_structured: bool,
    pub alternative_inter_vlc: bool,
    pub modified_quant: bool,
    pub custom_pcf: bool,
}

#[derive(Clone, Debug, Default)]
pub struct H263State {
    pub options: H263Options,
    pub width: usize,
    pub height: usize,
    pub no_rounding: bool,
}

impl H263State {
    pub fn address_bits(macroblocks: usize) -> usize {
        const LIMITS: [usize; 6] = [47, 98, 395, 1583, 6335, 9215];
        const BITS: [usize; 6] = [6, 7, 9, 11, 13, 14];
        for i in 0..LIMITS.len() {
            if macroblocks.saturating_sub(1) <= LIMITS[i] {
                return BITS[i];
            }
        }
        BITS[BITS.len() - 1]
    }
}

#[derive(Clone, Debug)]
pub struct Vop {
    pub vop_type: VopType,
    pub modulo_time_base: i64,
    pub time_increment: i64,
    pub coded: bool,
    pub rounding: i32,
    pub intra_dc_threshold: usize,
    pub top_field_first: bool,
    pub alternate_vertical_scan: bool,
    pub warp: Vec<(i32, i32)>,
    pub quant: i32,
    pub fcode_forward: usize,
    pub fcode_backward: usize,
    pub reduced_resolution: bool,
    pub gob_rows: usize,
    pub h263: H263Options,
    pub flash_version: i32,
    pub droppable: bool,
}

impl Default for Vop {
    fn default() -> Self {
        Self {
            vop_type: VopType::I,
            modulo_time_base: 0,
            time_increment: 0,
            coded: true,
            rounding: 0,
            intra_dc_threshold: 0,
            top_field_first: true,
            alternate_vertical_scan: false,
            warp: Vec::new(),
            quant: 1,
            fcode_forward: 1,
            fcode_backward: 1,
            reduced_resolution: false,
            gob_rows: 0,
            h263: H263Options::default(),
            flash_version: -1,
            droppable: false,
        }
    }
}

impl Vop {
    pub fn parse(r: &mut M4vBitReader<'_>, vol: &Vol, legacy_trajectory: bool) -> Option<Self> {
        let mut v = Self {
            vop_type: VopType::from_raw(r.read(2))?,
            ..Default::default()
        };
        while r.flag() {
            v.modulo_time_base += 1;
            if r.overrun() {
                return None;
            }
        }
        r.marker();
        v.time_increment = r.read(vol.time_increment_bits) as i64;
        r.marker();
        v.coded = r.flag();
        if !v.coded {
            return Some(v);
        }
        if vol.newpred {
            let bits = (vol.time_increment_bits + 3).min(15);
            r.skip(bits as isize);
            if r.flag() {
                r.skip(bits as isize);
            }
            r.marker();
        }
        if v.vop_type == VopType::P || (v.vop_type == VopType::S && vol.sprite == SpriteMode::Gmc) {
            v.rounding = r.read(1);
        }
        if vol.reduced_resolution && (v.vop_type == VopType::P || v.vop_type == VopType::I) {
            v.reduced_resolution = r.flag();
        }
        vol.skip_complexity(r, v.vop_type);
        v.intra_dc_threshold = r.read(3) as usize;
        if vol.interlaced {
            v.top_field_first = r.flag();
            v.alternate_vertical_scan = r.flag();
        }
        if v.vop_type == VopType::S && vol.sprite != SpriteMode::None {
            if vol.warping_points > 0 {
                v.warp = Self::read_trajectory(r, vol.warping_points, legacy_trajectory);
            }
            if vol.brightness_change {
                return None;
            }
        }
        v.quant = r.read(vol.quant_precision);
        if v.quant <= 0 {
            return None;
        }
        if v.vop_type != VopType::I {
            v.fcode_forward = r.read(3) as usize;
        }
        if v.vop_type == VopType::B {
            v.fcode_backward = r.read(3) as usize;
        }
        if v.fcode_forward == 0 || v.fcode_backward == 0 || r.overrun() {
            return None;
        }
        Some(v)
    }

    pub fn plausible_time_bits(reader: M4vBitReader<'_>, vol: &Vol) -> HashSet<usize> {
        let mut found = HashSet::new();
        for width in 1..=16usize {
            let mut r = reader;
            let Some(vop_type) = VopType::from_raw(r.read(2)) else {
                return HashSet::new();
            };
            while r.flag() {
                if r.overrun() {
                    return HashSet::new();
                }
            }
            if r.read(1) != 1 {
                return HashSet::new();
            }
            r.skip(width as isize);
            if r.read(1) != 1 {
                continue;
            }
            if !r.flag() {
                if vop_type != VopType::I {
                    found.insert(width);
                }
                continue;
            }
            if vop_type == VopType::P || (vop_type == VopType::S && vol.sprite == SpriteMode::Gmc) {
                r.skip(1);
            }
            if vol.reduced_resolution && (vop_type == VopType::P || vop_type == VopType::I) {
                r.skip(1);
            }
            r.skip(3); // intra_dc_vlc_thr
            if vol.interlaced {
                r.skip(2);
            }
            if vop_type == VopType::S && vol.sprite != SpriteMode::None {
                found.insert(width);
                continue;
            }
            if r.read(vol.quant_precision) != 0 && !r.overrun() {
                found.insert(width);
            }
        }
        found
    }

    pub fn read_trajectory(
        r: &mut M4vBitReader<'_>,
        points: usize,
        legacy: bool,
    ) -> Vec<(i32, i32)> {
        let sprite_length = &M4vTables::get().sprite_length;
        let mut component = |marker: bool| -> i32 {
            let length = r.vlc(sprite_length).unwrap_or(0).max(0) as usize;
            let mut value = 0i32;
            if length > 0 {
                let code = r.read(length);
                value = if (code >> (length - 1)) == 0 {
                    code - (1 << length) + 1
                } else {
                    code
                };
            }
            if marker {
                r.marker();
            }
            value
        };
        let mut out = Vec::with_capacity(points.min(4));
        for _ in 0..points.min(4) {
            let du = component(!legacy);
            let dv = component(true);
            out.push((du, dv));
        }
        out
    }

    pub fn parse_h263(
        r: &mut M4vBitReader<'_>,
        state: &mut H263State,
        i263: bool,
    ) -> Option<(Self, usize, usize)> {
        const SOURCE_FORMATS: [(usize, usize); 6] = [
            (0, 0),
            (128, 96),
            (176, 144),
            (352, 288),
            (704, 576),
            (1408, 1152),
        ];
        if r.read(22) != 0x20 {
            return None;
        }
        let mut v = Self {
            time_increment: r.read(8) as i64,
            ..Default::default()
        };
        if !r.flag() || r.flag() {
            return None;
        }
        r.skip(3);
        let mut format = r.read(3) as usize;
        let mut o = state.options;
        if i263 {
            if format == 0 || format == 6 {
                return None;
            }
            o.plus = false;
            v.vop_type = if r.flag() { VopType::P } else { VopType::I };
            o.long_vectors = r.flag();
            if r.flag() {
                return None;
            }
            o.advanced_prediction = r.flag();
            o.pb_frame = r.read(1);
            if format < 6 {
                (state.width, state.height) = SOURCE_FORMATS[format];
            } else {
                format = r.read(3) as usize;
                if format == 0 || format == 7 {
                    return None;
                }
                r.skip(2);
                o.deblocking = r.flag();
                r.skip(1);
                if r.flag() {
                    o.pb_frame = 2;
                }
                r.skip(5);
                r.skip(5);
            }
            if format == 6 {
                let aspect = r.read(4);
                r.skip(9 + 1 + 9);
                if aspect == 15 {
                    r.skip(16);
                }
            }
            v.quant = r.read(5);
            r.skip(1);
            if o.pb_frame != 0 {
                r.skip(3 + 2);
            }
        } else if format != 7 && format != 6 {
            if format < 1 {
                return None;
            }
            o.plus = false;
            (state.width, state.height) = SOURCE_FORMATS[format];
            v.vop_type = if r.flag() { VopType::P } else { VopType::I };
            o.long_vectors = r.flag();
            if r.flag() {
                return None;
            }
            o.advanced_prediction = r.flag();
            o.pb_frame = r.read(1);
            v.quant = r.read(5);
            r.skip(1);
        } else {
            o.plus = true;
            let ufep = r.read(3);
            if ufep > 1 {
                return None;
            }
            if ufep == 1 {
                format = r.read(3) as usize;
                o.custom_pcf = r.flag();
                o.umv_plus = r.flag();
                if r.flag() {
                    return None;
                }
                o.advanced_prediction = r.flag();
                o.advanced_intra = r.flag();
                o.deblocking = r.flag();
                o.slice_structured = r.flag();
                r.skip(2);
                o.alternative_inter_vlc = r.flag();
                o.modified_quant = r.flag();
                r.skip(1 + 3);
            }
            match r.read(3) {
                0 | 7 => v.vop_type = VopType::I,
                1 => v.vop_type = VopType::P,
                2 => {
                    v.vop_type = VopType::P;
                    o.pb_frame = 3;
                }
                _ => return None,
            }
            r.skip(2);
            state.no_rounding = r.flag();
            r.skip(4);
            if ufep == 1 {
                if format == 6 {
                    let aspect = r.read(4);
                    state.width = (r.read(9) as usize + 1) * 4;
                    r.marker();
                    state.height = r.read(9) as usize * 4;
                    if aspect == 15 {
                        r.skip(16);
                    }
                } else {
                    if !(1..=5).contains(&format) {
                        return None;
                    }
                    (state.width, state.height) = SOURCE_FORMATS[format];
                }
                if o.custom_pcf {
                    r.skip(1 + 7);
                }
            }
            if o.custom_pcf {
                r.skip(2);
            }
            if ufep == 1 {
                if o.umv_plus && !r.flag() {
                    r.skip(1);
                }
                if o.slice_structured {
                    r.skip(2);
                }
            }
            v.quant = r.read(5);
        }
        if state.width == 0 || state.height == 0 {
            return None;
        }
        if o.pb_frame != 0 && !i263 {
            r.skip(3);
            if o.custom_pcf {
                r.skip(2);
            }
            r.skip(2);
        }
        while r.flag() {
            r.skip(8);
            if r.overrun() {
                return None;
            }
        }
        if o.slice_structured {
            r.marker();
            let mb_count = state.width.div_ceil(16) * state.height.div_ceil(16);
            r.skip(H263State::address_bits(mb_count) as isize);
            r.marker();
        }
        if v.quant <= 0 || r.overrun() {
            return None;
        }
        state.options = o;
        v.h263 = o;
        v.rounding = if state.no_rounding { 1 } else { 0 };
        v.gob_rows = if state.height <= 400 {
            1
        } else if state.height <= 800 {
            2
        } else {
            4
        };
        Some((v, state.width, state.height))
    }

    pub fn parse_flash(r: &mut M4vBitReader<'_>) -> Option<(Self, usize, usize)> {
        if r.read(17) != 1 {
            return None;
        }
        let version = r.read(5);
        if version > 1 {
            return None;
        }
        let mut v = Self {
            flash_version: version,
            time_increment: r.read(8) as i64,
            ..Default::default()
        };
        let (width, height) = match r.read(3) {
            0 => (r.read(8) as usize, r.read(8) as usize),
            1 => (r.read(16) as usize, r.read(16) as usize),
            2 => (352, 288),
            3 => (176, 144),
            4 => (128, 96),
            5 => (320, 240),
            6 => (160, 120),
            _ => return None,
        };
        match r.read(2) {
            0 => v.vop_type = VopType::I,
            1 => v.vop_type = VopType::P,
            2 => {
                v.vop_type = VopType::P;
                v.droppable = true;
            }
            _ => return None,
        }
        r.skip(1); // deblocking hint
        v.quant = r.read(5);
        while r.flag() {
            r.skip(8);
            if r.overrun() {
                return None;
            }
        }
        if width == 0 || height == 0 || v.quant <= 0 {
            return None;
        }
        Some((v, width, height))
    }
}

/// Encoder family identification from user_data or FourCC.
#[derive(Clone, Debug)]
pub struct EncoderIdentity {
    pub commercial_version: i32,
    pub commercial_build: i32,
    pub open_build: i32,
    pub library_build: i32,
    pub packed: bool,
}

impl Default for EncoderIdentity {
    fn default() -> Self {
        Self {
            commercial_version: -1,
            commercial_build: -1,
            open_build: -1,
            library_build: -1,
            packed: false,
        }
    }
}

impl EncoderIdentity {
    pub fn is_legacy_gmc_build(&self) -> bool {
        self.commercial_version == 500 && self.commercial_build == 413
    }

    pub fn read(&mut self, text: &[u8]) {
        let mut s = Scanner::new(text);
        if s.literal(b"DivX")
            && let Some(version) = s.integer()
            && (s.literal(b"Build") || s.literal(b"b"))
            && let Some(build) = s.integer()
        {
            self.commercial_version = version;
            self.commercial_build = build;
            self.packed = s.next() == Some(b'p');
        }
        let mut library: Option<i32> = None;
        let mut s = Scanner::new(text);
        if s.literal(b"FFmpe")
            && s.skip_until(b'b')
            && let Some(build) = s.integer()
        {
            library = Some(build);
        }
        let mut s = Scanner::new(text);
        if library.is_none()
            && s.literal(b"FFmpeg v")
            && s.integer().is_some()
            && s.literal(b".")
            && s.integer().is_some()
            && s.literal(b".")
            && s.integer().is_some()
            && s.literal(b" / libavcodec build: ")
            && let Some(build) = s.integer()
        {
            library = Some(build);
        }
        let mut s = Scanner::new(text);
        if library.is_none()
            && s.literal(b"Lavc")
            && let Some(a) = s.integer()
            && s.literal(b".")
            && let Some(b) = s.integer()
            && s.literal(b".")
            && let Some(c) = s.integer()
        {
            library = Some(((a & 0xFF) << 16) | ((b & 0xFF) << 8) | (c & 0xFF));
        }
        if library.is_none() && text == b"ffmpeg" {
            library = Some(4600);
        }
        if let Some(lib) = library {
            self.library_build = lib;
        }
        let mut s = Scanner::new(text);
        if s.literal(b"XviD")
            && let Some(build) = s.integer()
        {
            self.open_build = build;
        }
    }

    pub fn apply(&mut self, four_cc: Option<&str>, vol: &Vol) {
        if self.open_build < 0
            && self.commercial_version < 0
            && self.library_build < 0
            && let Some(tag) = four_cc
        {
            if matches!(tag, "XVID" | "XVIX" | "RMP4" | "ZMP4" | "SIPP") {
                self.open_build = 0;
            } else if tag == "DIVX" && vol.object_type == 0 && !vol.control_parameters {
                self.commercial_version = 400;
            }
        }
        if self.open_build >= 0 && self.commercial_version >= 0 {
            self.commercial_version = -1;
            self.commercial_build = -1;
        }
    }
}

struct Scanner<'a> {
    b: &'a [u8],
    i: usize,
}

impl<'a> Scanner<'a> {
    fn new(b: &'a [u8]) -> Self {
        Self { b, i: 0 }
    }

    fn literal(&mut self, text: &[u8]) -> bool {
        if self.i + text.len() <= self.b.len() && &self.b[self.i..self.i + text.len()] == text {
            self.i += text.len();
            true
        } else {
            false
        }
    }

    fn integer(&mut self) -> Option<i32> {
        let mut j = self.i;
        while j < self.b.len() && self.b[j] == b' ' {
            j += 1;
        }
        let mut negative = false;
        if j < self.b.len() && (self.b[j] == b'-' || self.b[j] == b'+') {
            negative = self.b[j] == b'-';
            j += 1;
        }
        let mut v: i64 = 0;
        let mut digits = 0;
        while j < self.b.len() && self.b[j].is_ascii_digit() && digits < 10 {
            v = v * 10 + (self.b[j] - b'0') as i64;
            j += 1;
            digits += 1;
        }
        if digits == 0 {
            return None;
        }
        self.i = j;
        Some((if negative { -v } else { v }) as i32)
    }

    fn skip_until(&mut self, byte: u8) -> bool {
        let mut j = self.i;
        while j < self.b.len() && self.b[j] != byte {
            j += 1;
        }
        if j > self.i && j < self.b.len() {
            self.i = j + 1;
            true
        } else {
            false
        }
    }

    fn next(&mut self) -> Option<u8> {
        if self.i < self.b.len() {
            let b = self.b[self.i];
            self.i += 1;
            Some(b)
        } else {
            None
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Quirks {
    pub field_chroma_floor: bool,
    pub qpel_chroma: i32,
    pub display_edges: bool,
    pub dc_no_clip: bool,
    pub encoder_idct: bool,
    pub legacy_gmc: bool,
}

impl Quirks {
    pub fn from_encoder(e: &EncoderIdentity) -> Self {
        let below = |v: i32, limit: i32| v >= 0 && v < limit;
        let mut q = Self::default();
        if e.commercial_version >= 500 && e.commercial_build < 1814 {
            q.qpel_chroma = 1;
        }
        if e.commercial_version > 502 && e.commercial_build < 1814 {
            q.qpel_chroma = 2;
        }
        if below(e.open_build, 2) {
            q.qpel_chroma = q.qpel_chroma.max(1);
        }
        q.display_edges = below(e.open_build, 13)
            || below(e.library_build, 4670)
            || below(e.commercial_version, 500);
        q.dc_no_clip = below(e.open_build, 33) || below(e.library_build, 4713);
        q.field_chroma_floor = e.commercial_version >= 0;
        q.encoder_idct = e.open_build >= 0;
        q.legacy_gmc = e.is_legacy_gmc_build();
        q
    }
}
