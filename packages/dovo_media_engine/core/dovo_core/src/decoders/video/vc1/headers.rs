use super::bits::Vc1BitReader;
use super::tables::{FRAME_RATE_DENOMINATORS, FRAME_RATE_NUMERATORS};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Vc1Profile {
    Simple = 0,
    Main = 1,
    Complex = 2,
    Advanced = 3,
}

impl Vc1Profile {
    pub fn from_raw(v: i32) -> Option<Self> {
        match v {
            0 => Some(Self::Simple),
            1 => Some(Self::Main),
            2 => Some(Self::Complex),
            3 => Some(Self::Advanced),
            _ => None,
        }
    }
}

/// Start code suffixes of the Advanced profile (Annex E).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Vc1StartCode {
    EndOfSequence = 0x0A,
    Slice = 0x0B,
    Field = 0x0C,
    Frame = 0x0D,
    EntryPoint = 0x0E,
    Sequence = 0x0F,
    SliceUser = 0x1B,
    FieldUser = 0x1C,
    FrameUser = 0x1D,
    EntryPointUser = 0x1E,
    SequenceUser = 0x1F,
}

impl Vc1StartCode {
    pub fn from_raw(b: u8) -> Option<Self> {
        match b {
            0x0A => Some(Self::EndOfSequence),
            0x0B => Some(Self::Slice),
            0x0C => Some(Self::Field),
            0x0D => Some(Self::Frame),
            0x0E => Some(Self::EntryPoint),
            0x0F => Some(Self::Sequence),
            0x1B => Some(Self::SliceUser),
            0x1C => Some(Self::FieldUser),
            0x1D => Some(Self::FrameUser),
            0x1E => Some(Self::EntryPointUser),
            0x1F => Some(Self::SequenceUser),
            _ => None,
        }
    }

    pub fn is_valid_suffix(b: u8) -> bool {
        matches!(b, 0x0A..=0x0F | 0x1B..=0x1F)
    }

    /// Scans `data` for `00 00 01 <valid suffix>` start codes and returns `(suffix, body_range)` slices.
    pub fn split_advanced(data: &[u8]) -> Vec<(u8, &[u8])> {
        let mut starts = Vec::new();
        if data.len() >= 4 {
            let mut i = 0;
            while i + 3 < data.len() {
                if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 && Self::is_valid_suffix(data[i + 3]) {
                    starts.push((i, data[i + 3]));
                    i += 4;
                    continue;
                }
                i += 1;
            }
        }
        let mut out = Vec::with_capacity(starts.len());
        for idx in 0..starts.len() {
            let (pos, suffix) = starts[idx];
            let body_start = pos + 4;
            let body_end = if idx + 1 < starts.len() {
                starts[idx + 1].0
            } else {
                data.len()
            };
            if body_start <= body_end {
                out.push((suffix, &data[body_start..body_end]));
            }
        }
        out
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct Vc1PanScanWindow {
    pub horizontal_offset: i32,
    pub vertical_offset: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Clone, Debug)]
pub struct Vc1Sequence {
    pub profile: Vc1Profile,
    // Simple/Main
    pub res_x8: bool,
    pub multires: bool,
    pub res_fast_tx: bool,
    pub res_sprite: bool,
    pub sync_marker: bool,
    pub range_red: bool,
    pub max_b_frames: i32,
    pub res_rtm_flag: bool,
    // Shared (Advanced: from entry point)
    pub loop_filter: bool,
    pub fast_uv_mc: bool,
    pub extended_mv: bool,
    pub extended_dmv: bool,
    pub dquant: i32,
    pub vs_transform: bool,
    pub overlap: bool,
    pub quantizer_mode: i32,
    pub finterp_flag: bool,
    // Advanced
    pub level: i32,
    pub postproc_flag: bool,
    pub max_coded_width: usize,
    pub max_coded_height: usize,
    pub broadcast: bool,
    pub interlace: bool,
    pub tfcntr_flag: bool,
    pub psf: bool,
    pub display_width: Option<usize>,
    pub display_height: Option<usize>,
    pub aspect_ratio: Option<(u32, u32)>,
    pub frame_rate: Option<(i32, i32)>,
    pub colour_matrix: Option<i32>,
    pub hrd_buckets: i32,
    // Entry point
    pub broken_link: bool,
    pub closed_entry: bool,
    pub pan_scan_flag: bool,
    pub ref_dist_flag: bool,
    pub coded_width: usize,
    pub coded_height: usize,
    pub range_map_y: Option<i32>,
    pub range_map_uv: Option<i32>,
    pub has_entry_point: bool,
}

impl Default for Vc1Sequence {
    fn default() -> Self {
        Self {
            profile: Vc1Profile::Main,
            res_x8: false,
            multires: false,
            res_fast_tx: true,
            res_sprite: false,
            sync_marker: false,
            range_red: false,
            max_b_frames: 0,
            res_rtm_flag: true,
            loop_filter: false,
            fast_uv_mc: false,
            extended_mv: false,
            extended_dmv: false,
            dquant: 0,
            vs_transform: false,
            overlap: false,
            quantizer_mode: 0,
            finterp_flag: false,
            level: 0,
            postproc_flag: false,
            max_coded_width: 0,
            max_coded_height: 0,
            broadcast: false,
            interlace: false,
            tfcntr_flag: false,
            psf: false,
            display_width: None,
            display_height: None,
            aspect_ratio: None,
            frame_rate: None,
            colour_matrix: None,
            hrd_buckets: 0,
            broken_link: false,
            closed_entry: false,
            pan_scan_flag: false,
            ref_dist_flag: false,
            coded_width: 0,
            coded_height: 0,
            range_map_y: None,
            range_map_uv: None,
            has_entry_point: false,
        }
    }
}

impl Vc1Sequence {
    pub fn is_advanced(&self) -> bool {
        self.profile == Vc1Profile::Advanced
    }

    pub fn parse_simple_main(
        bits: &mut Vc1BitReader<'_>,
        width: usize,
        height: usize,
    ) -> Option<Self> {
        let mut s = Self::default();
        let profile = Vc1Profile::from_raw(bits.read(2))?;
        if profile == Vc1Profile::Advanced {
            return None;
        }
        s.profile = if profile == Vc1Profile::Complex {
            Vc1Profile::Main
        } else {
            profile
        };
        s.res_x8 = false;
        let _ = bits.bit(); // RES_Y411 / reserved
        s.res_sprite = bits.flag();
        bits.skip(3 + 5); // FRMRTQ_POSTPROC, BITRTQ_POSTPROC
        s.loop_filter = bits.flag();
        s.res_x8 = bits.flag();
        s.multires = bits.flag();
        s.res_fast_tx = bits.flag();
        s.fast_uv_mc = bits.flag();
        s.extended_mv = bits.flag();
        s.dquant = bits.read(2);
        s.vs_transform = bits.flag();
        let _ = bits.bit(); // RES_TRANSTAB
        s.overlap = bits.flag();
        s.sync_marker = bits.flag();
        s.range_red = bits.flag();
        s.max_b_frames = bits.read(3);
        s.quantizer_mode = bits.read(2);
        s.finterp_flag = bits.flag();
        let mut coded_width = width;
        let mut coded_height = height;
        if s.res_sprite {
            coded_width = bits.read(11) as usize;
            coded_height = bits.read(11) as usize;
            bits.skip(5);
            s.res_x8 = bits.flag();
            if bits.flag() || coded_width == 0 || coded_height == 0 {
                return None;
            }
            bits.skip(3);
            s.res_rtm_flag = false;
        } else {
            s.res_rtm_flag = bits.flag();
        }
        if s.profile == Vc1Profile::Simple {
            s.loop_filter = false;
        }
        s.coded_width = coded_width;
        s.coded_height = coded_height;
        s.max_coded_width = coded_width;
        s.max_coded_height = coded_height;
        Some(s)
    }

    pub fn parse_advanced(bits: &mut Vc1BitReader<'_>) -> Option<Self> {
        let mut s = Self::default();
        if bits.read(2) != 3 {
            return None;
        }
        s.profile = Vc1Profile::Advanced;
        s.level = bits.read(3);
        if bits.read(2) != 1 {
            return None; // CHROMAFORMAT: only 4:2:0
        }
        bits.skip(3 + 5); // FRMRTQ_POSTPROC, BITRTQ_POSTPROC
        s.postproc_flag = bits.flag();
        s.max_coded_width = ((bits.read(12) as usize) + 1) << 1;
        s.max_coded_height = ((bits.read(12) as usize) + 1) << 1;
        if s.max_coded_width > 4096 || s.max_coded_height > 4096 {
            return None;
        }
        s.broadcast = bits.flag();
        s.interlace = bits.flag();
        s.tfcntr_flag = bits.flag();
        s.finterp_flag = bits.flag();
        bits.skip(1); // reserved
        s.psf = bits.flag();
        if bits.flag() {
            // DISPLAY_EXT
            s.display_width = Some((bits.read(14) as usize) + 1);
            s.display_height = Some((bits.read(14) as usize) + 1);
            if bits.flag() {
                // ASPECT_RATIO_FLAG
                let ar = bits.read(4);
                if ar == 15 {
                    let w = (bits.read(8) + 1) as u32;
                    let h = (bits.read(8) + 1) as u32;
                    s.aspect_ratio = Some((w, h));
                } else if ar > 0 && ar < 14 {
                    const TABLE: [(u32, u32); 14] = [
                        (1, 1),
                        (1, 1),
                        (12, 11),
                        (10, 11),
                        (16, 11),
                        (40, 33),
                        (24, 11),
                        (20, 11),
                        (32, 11),
                        (80, 33),
                        (18, 11),
                        (15, 11),
                        (64, 33),
                        (160, 99),
                    ];
                    s.aspect_ratio = Some(TABLE[ar as usize]);
                }
            }
            if bits.flag() {
                // FRAMERATE_FLAG
                if bits.flag() {
                    s.frame_rate = Some((bits.read(16) + 1, 32));
                } else {
                    let nr = bits.read(8);
                    let dr = bits.read(4);
                    if (1..=7).contains(&nr) && (1..=2).contains(&dr) {
                        s.frame_rate = Some((
                            FRAME_RATE_NUMERATORS[(nr - 1) as usize] * 1000,
                            FRAME_RATE_DENOMINATORS[(dr - 1) as usize],
                        ));
                    }
                }
            }
            if bits.flag() {
                // COLOR_FORMAT_FLAG
                bits.skip(8 + 8);
                s.colour_matrix = Some(bits.read(8));
            }
        }
        if bits.flag() {
            // HRD_PARAM_FLAG
            s.hrd_buckets = bits.read(5);
            bits.skip(4 + 4);
            bits.skip(32 * s.hrd_buckets);
        }
        s.coded_width = s.max_coded_width;
        s.coded_height = s.max_coded_height;
        Some(s)
    }

    pub fn parse_entry_point(&mut self, bits: &mut Vc1BitReader<'_>) {
        self.broken_link = bits.flag();
        self.closed_entry = bits.flag();
        self.pan_scan_flag = bits.flag();
        self.ref_dist_flag = bits.flag();
        self.loop_filter = bits.flag();
        self.fast_uv_mc = bits.flag();
        self.extended_mv = bits.flag();
        self.dquant = bits.read(2);
        self.vs_transform = bits.flag();
        self.overlap = bits.flag();
        self.quantizer_mode = bits.read(2);
        if self.hrd_buckets > 0 {
            bits.skip(8 * self.hrd_buckets);
        }
        if bits.flag() {
            // CODED_SIZE_FLAG
            self.coded_width = (((bits.read(12) as usize) + 1) << 1).min(self.max_coded_width);
            self.coded_height = (((bits.read(12) as usize) + 1) << 1).min(self.max_coded_height);
        } else {
            self.coded_width = self.max_coded_width;
            self.coded_height = self.max_coded_height;
        }
        self.extended_dmv = if self.extended_mv { bits.flag() } else { false };
        self.range_map_y = if bits.flag() { Some(bits.read(3)) } else { None };
        self.range_map_uv = if bits.flag() { Some(bits.read(3)) } else { None };
        self.has_entry_point = true;
    }
}
