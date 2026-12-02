//! The DTS-HD extension substream (ETSI TS 102 114 §7.4–7.5).

use crate::decoders::audio::bits::MsbBits;

/// A byte range inside the packet.
#[derive(Clone, Copy, Debug)]
pub struct ByteRange {
    pub offset: usize,
    pub size: usize,
}

/// Peak bit rate smoothing parameters for an XLL component.
#[derive(Clone, Copy, Debug)]
pub struct XllBuffering {
    pub bytes: usize,
    pub initial_delay: usize,
    pub sync_offset: usize,
}

/// The XLL component of an asset and how its frames are buffered.
#[derive(Clone, Copy, Debug)]
pub struct LosslessComponent {
    pub range: ByteRange,
    pub buffering: Option<XllBuffering>,
}

/// An asset inside an extension substream.
#[derive(Clone, Debug)]
pub struct DtsExtensionAsset {
    pub range: ByteRange,
    pub core: Option<ByteRange>,
    pub xbr: Option<ByteRange>,
    pub xxch: Option<ByteRange>,
    pub x96: Option<ByteRange>,
    pub lossless: Option<LosslessComponent>,
    pub one_to_one: bool,
}

impl DtsExtensionAsset {
    /// Returns a copy with every byte range moved by `delta` (e.g., for stripped prefix bytes).
    pub fn shifted(&self, delta: isize) -> Self {
        let move_range = |r: ByteRange| -> ByteRange {
            ByteRange {
                offset: (r.offset as isize + delta).max(0) as usize,
                size: r.size,
            }
        };
        Self {
            range: move_range(self.range),
            core: self.core.map(move_range),
            xbr: self.xbr.map(move_range),
            xxch: self.xxch.map(move_range),
            x96: self.x96.map(move_range),
            lossless: self.lossless.map(|l| LosslessComponent {
                range: move_range(l.range),
                buffering: l.buffering,
            }),
            one_to_one: self.one_to_one,
        }
    }
}

/// One extension substream and the coding components of its assets.
#[derive(Clone, Debug)]
pub struct DtsExtensionSubstream {
    pub offset: usize,
    pub size: usize,
    pub assets: Vec<DtsExtensionAsset>,
}

struct Descriptor {
    descriptor_size: usize,
    core: Option<ByteRange>,
    xbr: Option<ByteRange>,
    xxch: Option<ByteRange>,
    x96: Option<ByteRange>,
    lossless: Option<LosslessComponent>,
    one_to_one: bool,
}

impl DtsExtensionSubstream {
    pub const SYNC: u32 = 0x6458_2025;

    /// Speakers named by a Table 7-10 mask (pairs count twice).
    pub fn speaker_count(mask: usize) -> usize {
        const PAIRS: usize = 0x2 | 0x4 | 0x20 | 0x40 | 0x200 | 0x400 | 0x800 | 0x2000 | 0x8000;
        mask.count_ones() as usize + (mask & PAIRS).count_ones() as usize
    }

    /// The substream at `offset` in `data`, or `None` when there is none.
    pub fn parse(data: &[u8], offset: usize) -> Option<Self> {
        if offset + 16 > data.len() {
            return None;
        }
        let mut b = MsbBits::with_bounds(data, None, offset * 8);
        if b.read(32) != Self::SYNC {
            return None;
        }
        b.skip(8); // UserDefinedBits
        let index = b.int(2);
        let wide = b.bit();
        let header_size = b.int(if wide { 12 } else { 8 }) + 1;
        let size_bits = if wide { 20 } else { 16 };
        let size = b.int(size_bits) + 1;
        if header_size > size || offset + size > data.len() {
            return None;
        }

        let mut asset_count = 1usize;
        let mut mix_outputs: Vec<usize> = Vec::new();
        let static_fields = b.bit();
        if static_fields {
            b.skip(2); // nuRefClockCode
            b.skip(3); // nuExSSFrameDurationCode
            if b.bit() {
                b.skip(36); // time stamp
            }
            let presentations = b.int(3) + 1;
            asset_count = b.int(3) + 1;
            let mut active_substreams = Vec::with_capacity(presentations);
            for _ in 0..presentations {
                active_substreams.push(b.int(index + 1));
            }
            for &active in &active_substreams {
                for s in 0..=index {
                    if ((active >> s) & 1) == 1 {
                        b.skip(8);
                    }
                }
            }
            if b.bit() {
                // bMixMetadataEnbl
                b.skip(2); // nuMixMetadataAdjLevel
                let mask_bits = (b.int(2) + 1) << 2;
                let mix_count = b.int(2) + 1;
                for _ in 0..mix_count {
                    mix_outputs.push(Self::speaker_count(b.int(mask_bits)));
                }
            }
        }
        let mut asset_sizes = Vec::with_capacity(asset_count);
        for _ in 0..asset_count {
            asset_sizes.push(b.int(size_bits) + 1);
        }

        let mut assets = Vec::with_capacity(asset_count);
        let mut asset_offset = offset + header_size;
        for &asset_size in &asset_sizes {
            let start = b.position;
            let desc = Self::parse_asset(&mut b, static_fields, &mix_outputs, size_bits, asset_offset);
            b.seek_to_bit(start + desc.descriptor_size * 8);
            assets.push(DtsExtensionAsset {
                range: ByteRange {
                    offset: asset_offset,
                    size: asset_size,
                },
                core: desc.core,
                xbr: desc.xbr,
                xxch: desc.xxch,
                x96: desc.x96,
                lossless: desc.lossless,
                one_to_one: desc.one_to_one,
            });
            asset_offset += asset_size;
        }
        Some(Self {
            offset,
            size,
            assets,
        })
    }

    fn parse_asset(
        b: &mut MsbBits<'_>,
        static_fields: bool,
        mix_outputs: &[usize],
        size_bits: usize,
        data_offset: usize,
    ) -> Descriptor {
        let descriptor_size = b.int(9) + 1;
        b.skip(3); // nuAssetIndex
        let mut stereo_downmix = false;
        let mut six_channel_downmix = false;
        let mut one_to_one = true;
        let mut total_channels = 0usize;
        if static_fields {
            if b.bit() {
                b.skip(4); // asset type
            }
            if b.bit() {
                b.skip(24); // language
            }
            if b.bit() {
                let info_len = b.int(10) + 1;
                b.skip(info_len * 8);
            }
            b.skip(5); // nuBitResolution
            b.skip(4); // nuMaxSampleRate
            total_channels = b.int(8) + 1;
            one_to_one = b.bit();
            if one_to_one {
                if total_channels > 2 {
                    stereo_downmix = b.bit();
                }
                if total_channels > 6 {
                    six_channel_downmix = b.bit();
                }
                let mut mask_bits = 0usize;
                if b.bit() {
                    // bSpkrMaskEnabled
                    mask_bits = (b.int(2) + 1) << 2;
                    b.skip(mask_bits); // nuSpkrActivityMask
                }
                let remap_sets = b.int(3);
                let mut layouts = Vec::with_capacity(remap_sets);
                for _ in 0..remap_sets {
                    layouts.push(b.int(mask_bits));
                }
                for layout in layouts {
                    let decoded = b.int(5) + 1;
                    for _ in 0..Self::speaker_count(layout) {
                        let coeffs = b.read(decoded).count_ones() as usize;
                        b.skip(coeffs * 5);
                    }
                }
            } else {
                b.skip(3); // nuRepresentationType
            }
        }
        let drc = b.bit();
        if drc {
            b.skip(8);
        }
        if b.bit() {
            b.skip(5); // dialogue normalisation
        }
        if drc && stereo_downmix {
            b.skip(8);
        }
        let mix_metadata = !mix_outputs.is_empty() && b.bit();
        if mix_metadata {
            b.skip(1); // bExternalMixFlag
            b.skip(6); // nuPostMixGainAdjCode
            let mixer_drc = b.int(2);
            b.skip(if mixer_drc < 3 { 3 } else { 8 });
            let per_channel = b.bit();
            for &outputs in mix_outputs {
                b.skip(if per_channel { outputs * 6 } else { 6 });
            }
            let mut downmixes = vec![total_channels];
            if six_channel_downmix {
                downmixes.push(6);
            }
            if stereo_downmix {
                downmixes.push(2);
            }
            for &outputs in mix_outputs {
                for &ch in &downmixes {
                    for _ in 0..ch {
                        let bits = b.read(outputs).count_ones() as usize;
                        b.skip(bits * 6);
                    }
                }
            }
        }

        let mut cursor = data_offset;
        let mut core = None;
        let mut xbr = None;
        let mut xxch = None;
        let mut x96 = None;
        let mut lossless = None;

        let component = |b: &mut MsbBits<'_>, cursor: &mut usize, bits: usize| -> ByteRange {
            let range = ByteRange {
                offset: *cursor,
                size: b.int(bits) + 1,
            };
            *cursor += range.size;
            range
        };

        let lossless_field = |b: &mut MsbBits<'_>| -> LosslessComponent {
            let size = b.int(size_bits) + 1;
            let buffering = if b.bit() {
                // bExSSXLLSyncPresent
                let kilobytes = b.int(4) << 4;
                let delay_bits = b.int(5) + 1;
                let delay = b.int(delay_bits);
                let sync_offset = b.int(size_bits);
                Some(XllBuffering {
                    bytes: kilobytes * 1024,
                    initial_delay: delay,
                    sync_offset,
                })
            } else {
                None
            };
            LosslessComponent {
                range: ByteRange { offset: 0, size },
                buffering,
            }
        };

        match b.int(2) {
            0 => {
                let mask = b.int(12);
                if (mask & 0x010) != 0 {
                    let size = b.int(14) + 1;
                    if b.bit() {
                        b.skip(2);
                    }
                    core = Some(ByteRange { offset: cursor, size });
                    cursor += size;
                }
                if (mask & 0x020) != 0 {
                    xbr = Some(component(b, &mut cursor, 14));
                }
                if (mask & 0x040) != 0 {
                    xxch = Some(component(b, &mut cursor, 14));
                }
                if (mask & 0x080) != 0 {
                    x96 = Some(component(b, &mut cursor, 12));
                }
                if (mask & 0x100) != 0 {
                    // LBR
                    cursor += b.int(14) + 1;
                    if b.bit() {
                        b.skip(2);
                    }
                }
                if (mask & 0x200) != 0 {
                    let field = lossless_field(b);
                    lossless = Some(LosslessComponent {
                        range: ByteRange {
                            offset: cursor,
                            size: field.range.size,
                        },
                        buffering: field.buffering,
                    });
                }
            }
            1 => {
                let field = lossless_field(b);
                lossless = Some(LosslessComponent {
                    range: ByteRange {
                        offset: cursor,
                        size: field.range.size,
                    },
                    buffering: field.buffering,
                });
            }
            _ => {}
        }

        Descriptor {
            descriptor_size,
            core,
            xbr,
            xxch,
            x96,
            lossless,
            one_to_one,
        }
    }
}
