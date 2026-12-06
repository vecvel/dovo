//! Musepack SV7 (`A_MPC`) and SV8 (`A_MPC8`) software audio decoder.
//!
//! Decodes 32-subband PQMF streams (36 subband samples per frame = 1152 PCM frames)
//! with gapless filterbank delay and leading/trailing sample trimming.

pub(crate) mod sv7;
pub(crate) mod sv8;
pub(crate) mod synth;
pub(crate) mod tables;

use dovo_base::samples::speakers;
use crate::decoders::audio::AudioDecoder;
use crate::types::Track;

use self::sv7::{Sv7Header, Sv7State};
use self::sv8::{Sv8Header, Sv8State};
use self::synth::{FRAME_SAMPLES, SYNTH_DELAY};

enum Variant {
    Sv7(Box<Sv7State>),
    Sv8(Box<Sv8State>),
}

/// Software decoder for Musepack SV7 (`A_MPC`) and SV8 (`A_MPC8`).
pub struct MusepackDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    frames_per_packet: usize,
    pre_roll_ns: i64,
    variant: Variant,
}

impl MusepackDecoder {
    /// Constructs an SV7 decoder from its `codec_private` header bytes.
    pub fn from_sv7(codec_private: &[u8], track_channels: i64) -> Option<Self> {
        let header = Sv7Header::parse(codec_private)?;
        let channels = if track_channels == 1 { 1 } else { header.channels };
        let sp = speakers::wave_default(channels)?;
        let rate = header.sample_rate as f64;
        // SV7 differential scalefactors converge over ~32 frames on seek.
        let pre_roll_ns = ((32.0 * FRAME_SAMPLES as f64) / rate * 1e9).round() as i64;
        Some(Self {
            sample_rate: rate,
            channels,
            speakers: sp,
            frames_per_packet: FRAME_SAMPLES,
            pre_roll_ns,
            variant: Variant::Sv7(Box::new(Sv7State::new(header, channels))),
        })
    }

    /// Constructs an SV8 decoder from its `SH` `codec_private` bytes.
    pub fn from_sv8(codec_private: &[u8]) -> Option<Self> {
        let header = Sv8Header::parse(codec_private)?;
        let channels = header.channels;
        let sp = speakers::wave_default(channels)?;
        let rate = header.sample_rate as f64;
        // Every SV8 `AP` packet begins with a keyframe; only the synthesis delay needs pre-roll.
        let pre_roll_ns = ((SYNTH_DELAY as f64) / rate * 1e9).ceil() as i64;
        let frames_per_packet = header.frames_per_packet().saturating_mul(FRAME_SAMPLES);
        Some(Self {
            sample_rate: rate,
            channels,
            speakers: sp,
            frames_per_packet,
            pre_roll_ns,
            variant: Variant::Sv8(Box::new(Sv8State::new(header))),
        })
    }
}

impl AudioDecoder for MusepackDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn frames_per_packet(&self) -> usize {
        self.frames_per_packet
    }

    fn pre_roll_ns(&self) -> i64 {
        self.pre_roll_ns
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        match &mut self.variant {
            Variant::Sv7(s) => s.decode_packet(packet),
            Variant::Sv8(s) => s.decode_packet(packet),
        }
    }

    fn reset(&mut self) {
        match &mut self.variant {
            Variant::Sv7(s) => s.reset(),
            Variant::Sv8(s) => s.reset(),
        }
    }
}

/// Opens a Musepack SV7 (`"A_MPC"`) or SV8 (`"A_MPC8"`) decoder for `track`.
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    if track.unsupported_encoding {
        return None;
    }
    let priv_data = track.codec_private.as_deref()?;
    match track.codec_id.as_str() {
        "A_MPC" => MusepackDecoder::from_sv7(priv_data, track.channels)
            .map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_MPC8" => {
            MusepackDecoder::from_sv8(priv_data).map(|d| Box::new(d) as Box<dyn AudioDecoder>)
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use dovo_base::io::{MemorySource, Source};
    use crate::containers::musepack::MusepackReader;
    use crate::types::{Reader, Track, TrackKind};

    use super::sv8::crc32_ieee;
    use super::*;

    // Compact 30ms stereo 44.1 kHz SV7 clip (440 Hz L / 880 Hz R, 1323 gapless samples).
    const SV7_STEREO_HEX: &str = concat!(
        "4d502b17020000000000805200000000000000000000b88aaf3502740d6197c2c384972813b722c3",
        "97983079fcffffff31c71333c80c976cbc718873f3c73fd3c93f93ec3fafcc73abfc33c9fc73ca3f",
        "f3c93fbfcb3fb7fc3ec7fc33b7fcb3cadc73cb3cb3ca3ccbcb3fcbdc3fdfdcf3d3ec73cbfc73cc3f",
        "33cc3edbcb3ccffc3cd3dcf3dafcb3cc7f3fc71c03f8fffdf980ef9f1acc67f2196ef2829eb76411",
        "bc2bd09c08822e62358da9eaab8bd583dbd9419bcb20f308d9fddf145fcd504d1ed91a35aec89c0b",
        "f07fe483d740ff01efce2093f5d4909d441ac999175b7c19a1dcff330b9aee3804bbf56c92d7edbc",
        "576ee8bf740c98c7a7002037f4dffffed4b2770d3b0676f0ffe31c3c6b988de9168c58f603494df6",
        "821af3b783bd118a04f103bc83fd7e0d027f828cfffd7faecd1f03c8f8ee6d81ecf7581efa56d4f8",
        "160e48f94260fbb9e38ddffb9d3d9992ce7bb53d9d2ec5cd92901563e08aefb41332df78cb174e58",
        "ea22dcb10218e07f44e1790fe6fef20beb1136f90c825863e147608047e079f51ba4f9f57072a288",
        "f805d55db119a25e07f87fc97e4cb880bf547b58d3f9f311ef39a89198851eb805987f0c7f1bd87e",
        "c77fc8f7f62882de68714787f76d43695fb695ec7fc61679be02f6efaae07028ce7663d85c3effe1",
        "bc6005e0a64d6ee2a137b62b0ecc6132e3e9d289d9fa78bb797c24decf211ef07f00fe073e8ad720",
        "66983b54d5207f2264787326a64f0a872dd6c722cac61d8238e16a251e81fd9983ba49f8fafb97e7",
        "bf8afb00cb90a6750ff9bc8558cf5b430e0d3eb34d623d76d03dd4a7a33789fd6e44476f7f7ffa2c",
        "8073817e90fcd02289cc8191777e7a73816f837d84727b8183966f81955e9d9ae07f70967b0cf607",
        "ce7716e302482284d7a9780c1d6ae6097ffef907d6d1779cbd47e18837e179c0617db3997fc23d49",
        "837b807f7b059972867c7f758b7f77546b758b848c867f86937a797e85886f837f82829007b0dfbf",
        "3e7ff033d0e3c3ef61ba842ba4b78724ed9378d1338e1fbbec788de5801dd5f9b7ef1c498b3fe0ef",
        "aef08203b9823edb9ef2f7eb7bea74b8cd5f8f28c85226717f4b1e91817c7f7f831189748c7c8076",
        "7e958a5d8882916d7680917f7a62808099757b997e7c707ad117fcfd117b775d1f2f07f404ee86c5",
        "ba1fef3748c42983873be110ef87e32d078d3fe05cef4094a4194b3fc4640f67e8b3257977d05f2e",
        "f107f42d11914122a8cefb6b7e8b84437beff08120bfffee6acbbbf782bfdfcf6d0f2cfe12813ee2",
        "1cf0176bdcf998c8b99db47568b42d8559ca608d942e22228b88749f2d7c2f3dddcb87df0b8068f0",
        "772d22d2c2656f7ce50b78a0f69effcf205d44b40e00b5ae46232ee477a301f7770080bb88547777",
        "fed65dbef8cf057a78fd3f08fd738ebfeab316c0c0936d9b09cbb22da66dcb3403c024d186193ebb",
        "deeddb8b6c5787035e34806da71a67ae01005555a2dd92d3b0da40fb6fa46f36ffed8576bfff47fc",
        "ffffffee1ca56df365c916f551a45fb2eeca266ddab6f93fda3671de659a326cb36551a6aaaa1aa9",
        "23dab6ab6d9bb53db66b9a360faf4ddb19b5aafe2f0ae251dc51155511ffffffffffdffd04b4ffff",
        "952a6e0d8a0a0d58db06468d24495368922449924a9224494cc010e2a7fc73fe4cb2cf2189cb3f6b",
        "f638e59f3fc7987fff2cb2cacb3d8332d0e69f233359f967f61966d21c79065b72cd3dbf86d9ffac",
        "9f55067b09cf31fb8ee467963e139a77669fc9cc65b06790dcb2f7f9786e39f6b53cbf4c9c524326",
        "56f9cda7cbe03fd0b64d2dadf0bdaffdce37cf3c3befbcf3efbcf3cebcf3ce3bf3ce3befce3befbc",
        "ac2d50d110f12581aec5f0ebd3e96a387abd5eafafd7ebf5f57abd5e56afd7eb9b30df73cc987409",
        "7915fe181f70878cfbfd7ebf3c1e8ff7c7e3f178d03c1e8f5dd114134df41e571d9193fefbfd7c40",
        "bfdfeff7d7ebf57a7abd5eaf6dd3ebf56e33d9b6b66ddbb6dbb66ddbeff7fb6df57cbfdf4488e092",
        "ebd9660ebfdfefe7f7fbfd7e7ebfdfefeff7fbfd68dbb6cddbd2b9d56ddbb66d026edbb6fdfdfd01",
        "5df605fea977e8a309e6057efdfdfdf9f9fdfdfdf9f9f9f9f9f9f9f955fbf9f9900a5d55aaaaaaaa",
        "fbf97eaabedfeff791d8e0727c41a112eff7fbfdfd7ebfdfdfeff7fbfbfd7ebfdbb66df36d1aaa6b",
        "b66ddbb600b86ddbe569070026e52923000000e8000000006a1c56350080aaaa77dc0d000000e00e",
        "000000007f4ff700060000c0800359da00000000c1030000bcaaea3faa6aa184abaaaaaaaaea7fc5",
        "557d32895555555555fda779aaaae9cdea7fccab55cd5cadff415e5531f93fc8f87fc5fffe35ff27",
        "0000c02a",
    );

    // Compact 30ms stereo 44.1 kHz SV8 clip (440 Hz L / 880 Hz R, 1323 gapless samples).
    const SV8_STEREO_HEX: &str = concat!(
        "4d50434b53480d0848493e088a2b00111b52470c01000000000000000045490781011e01534f088c",
        "1500000041508c0df8eb765cb55354b5260841e7fe728200102318c6302318c6319246459c06924e",
        "00e1a8400801d2800842a0015580386310069540500c000b2bc00ad401968008c00006400edc0d5c",
        "00035012d001dd018bc00ae003cb7012f018cc01dc01adc019e831b0033a031b003bb02db809740c",
        "6c023effefff3bebfffb34d9b0690888dee442890c1e73d015dce91221023a8162a9607abcea1c68",
        "1b9eb104520c714cfc92ca62864a91546a643810e4ce5d03e4fbfe3eda6e33e19d522df19fab2bf4",
        "5ed03290db0f32e003942b787740b62b4730168e5dfe2360021b15e04500c6f167c004beff7fb69b8",
        "6b6d3b03e0c55d45d9f71dcad831c7d78605b1598020259693b40a1e00c303bfec8603cd7a80e0df",
        "2010202a6fbffbcfccf8dd2de5bf4f2c5b8fbe3416cd637201c2c2bf1a082fb18c78b913484874f2",
        "d5df07db93dce8c4e32092aaafe5c070d229098c268a44ec37873abeff7f35f8fda1fc04400372dad",
        "d88f5eaf0359fba4d06771fa4f9d08b0525c19e56069412e58b0f7cd8ba7dff7fdd9b42df54e90c1",
        "17ba1f335c20dd3b6cfefd3f5a369bf7ccfed9f715331d9ac60c314a315928bf03eb092abf7f5fd9",
        "9ddda20906383c27de6a9300ed5b9961ae72eb39070379a67a6ac659798f4ea6463b69b5aea8f7fb",
        "fb475b17bd4c406e70e8eb0393dae84aca2030b9719cfb6d14f37529d0ded0d5bfe653f1d17efcfd",
        "9fcba22899c19b5b2cd07b76cb27999badbd8193c55d5b2428e34e4048e6ab13076142b7efb469bb",
        "f8829c08f1e74903b58c39eee6dacda75634ff3bd0ea3a8c07809a6a849fbfbe6b65f43308ad8e1f",
        "baad1241475c7a5be8e8e8aab097ee4eebc4fd7f6d723313be48a2cfdd871080b1bb3c4c84d39b3e",
        "59cc97bcfb16bd52e037c1afdb91fbdfdf68fee680ebb1077f7d24687897cf0b8fcded7956dddd13",
        "61551d65da1d7f7c65cb9f7528135c0b7d59701b6e9946b95305c3e5d9db98ba98514159b3a63e7e",
        "f504c0fd6fd3215009b8b627a270d7389aadd740ba876c58394a2babfef04a96ae3a1521a7db5532",
        "856174397de9fb5e07e7dd56002700f8d9984334ccd85ce7eb1cabc779b48f5bcc36ccd7dbd7f304",
        "90b5940e7845cdaaa644aadafb1c863d7eef84257ad3552eb67f94a47a2c741f9499cd2174855ff7",
        "81d2fe377cc3734b5fc776b6bf5803307aca026765bd8cf27de2acd52d30294bffe5495dbaa34d39",
        "caee0e475ff2079358d2d7ab0db4a27f439b28c7d27fc85745c1a14fda1a50483dfe406181651117",
        "37e5b915600c1baaa17f0017da46bff557ff809db9696243b52bc38fe982f3fb5cfc9accf9ffe026",
        "7fb95bae0594d690e015b57bc816a1ff0adfe83e55358bbbd67db77321ff91ae87a6bc82b62cd289",
        "7b20af3f85fc7865a2d503e87897a0ff0c7947cc6e771bffbef1b2b85300a3f38408208208208208",
        "200006041018a052f40a9000c3014a806f0240a7801ca051c00410053401080516004180a5c050e0",
        "514001a014901438144003140a480a14050401c7028c061005040508028a0710051a04880296040c",
        "00080e240a14108001004140a1005140a28081c0a1809180a140e200a0c0a12050e08180a2630700",
        "d07e1fb36db18b0fbd648e94a642dc599052104508a91622c4588b11622c4588b11622c4588b1162",
        "2c4588b11617720afe482312008b80e18b2c1f192323242424242424242424242424242424242424",
        "7ea36d9b719c0c125f26bffc0000000000000000000000002e091d905122d3a522798c1be2ed32ff",
        "fc340e0e0e0e0e0e0e0e0e0e0fffffb0493fffff000000000000000afffc4a0c71a74a74afff871a",
        "69a69a69a69a69bff930e7fe00400801002afffe6c02c51175696fffc04060606060606060606060",
        "6ffca412ffc0140280500b5fffaa84040b6eabfff03010101010101010101010111380fffffffaff",
        "fec3820a1672bfff02060c183060c183060c1889c07fff8007ffff8d33bffff00000000000000081",
        "1780ffff000fffff1829bffff00000000000000023401fffffffff8204bff80280500a0148d607ff",
        "ffffffe60cffc0140280500a45003ffffffd8df81ffffffe44d03ffffffd88a01ffffffe44e03fff",
        "c00089c07fff800311403ffffffc8d607fff80011a00fffffff22881fffe00005354060112c05345",
        "03",
    );

    // Compact 30ms mono 48 kHz SV8 clip (500 Hz, 1440 gapless samples).
    const SV8_MONO_HEX: &str = concat!(
        "4d50434b53480d7301e208088b2000300b52470c01000000000000000045490781011e01534f0886",
        "1f00000041508617facfe361b76b374cfc09001008041248c91c0c4c00306a7001095a00e42c0015",
        "8800c5af000ced000ac400321a000c968005720030c6c00ce404b700237001b6010d8047dffdffe7",
        "7d6fffe68b378d3d91c4b78095b2244cfa09162182cf6890f2182cf6890f2182cf6890f2182cf689",
        "0f2182cf6890f2182cf6890f2182cf6890f2183f7fdff6e99c34dd26d24705b47ecac9fb8e34dc16",
        "a080e692b544073495aa2039a4ad5101cd256a880e692b544073495aa2039a4ad57dfefe6b725b24",
        "7c7e9056f7c9af00135fd1dbedb7bb7db6f76fb6de8c114844c608a42263045211318229089fdf9f",
        "b3372ddf64fbfc3f99b22045d584d57361355cd84d5732cc4c01cb3130072cc4c01cb3130077df9f",
        "b3f9742aa6d092decf3c025a37d9790ea65e43a99790ea121aa3f090d51f8486a8fc243547ecfd8e",
        "a0f936bbe7a01d052a044950224a8112540892a044950224a81125cff3e008684bbf7a01fa67b72c",
        "76e58edcb169040cd20819a4103348206afcd2e09b4eb01c058e218e218e2182001f1000f88007c4",
        "003eafda812c06a28003801c60038c0071800e3001c60038c0071802bfee048bac50b99b99b99b87",
        "0a738539c29ce14f5fc81b0d5744c44c5916454623b11d88ec4ff86be301839e0c1cf060e78307ff",
        "80c5f177ffe24023c48047f01e200008000080220fe003ffffc1a8a0654b555835280ca975543504",
        "6a0815efc75fae9fc0000000028368802a70700302a60400602a2a006054080140a782804029c0c0",
        "140a5d00602940700c053ec0100a3d00802900600302959c489a712269c489a71226a048a2a39757",
        "7dd7df7816030180c06030180c06030180c38ac1c560e2b0715b29c280ebdcfe0602020202020202",
        "02020202db6db6d8015b680292fe0c30c30c30c30c30c3ae6e6e3806cc417b7fc104104104104104",
        "104a01455402bbf203e3fc000000000000001b6db6dc10574500edff000000000000000000596cb6",
        "5cc76f4472dfc318c6318c6318c75ddebb1bf211fff00c0300c0300c038c6225e1efe00400801002",
        "ffcef08ff002004008013df045e11fe00400801002cb9c8207fff800319d03ffffffc05354060112",
        "c0534503",
    );

    fn unhex(hex: &str) -> Vec<u8> {
        hex.as_bytes()
            .as_chunks::<2>().0.iter()
            .map(|c| u8::from_str_radix(std::str::from_utf8(c).unwrap(), 16).unwrap())
            .collect()
    }

    fn make_sv8_sh(
        samples: u64,
        beg_silence: u64,
        sr_idx: u8,
        max_band: u8,
        channels: u8,
        ms: bool,
        block_pwr_half: u8,
    ) -> Vec<u8> {
        let mut body = vec![8u8]; // stream version 8
        let push_var = |v: &mut Vec<u8>, mut x: u64| {
            let mut tmp = [0u8; 10];
            let mut n = 0usize;
            loop {
                tmp[n] = (x & 0x7F) as u8;
                n += 1;
                x >>= 7;
                if x == 0 {
                    break;
                }
            }
            for i in (0..n).rev() {
                v.push(tmp[i] | if i > 0 { 0x80 } else { 0 });
            }
        };
        push_var(&mut body, samples);
        push_var(&mut body, beg_silence);
        body.push((sr_idx << 5) | ((max_band - 1) & 0x1F));
        body.push((((channels - 1) & 0x0F) << 4) | (u8::from(ms) << 3) | (block_pwr_half & 7));
        let crc = crc32_ieee(&body);
        let mut out = Vec::with_capacity(4 + body.len());
        out.extend_from_slice(&crc.to_be_bytes());
        out.extend_from_slice(&body);
        out
    }

    fn decode_all(bytes: Vec<u8>) -> (Track, Vec<f32>) {
        let src: Source = Arc::new(MemorySource(bytes.into()));
        let mut reader = MusepackReader::open(src).expect("reader should open");
        let track = reader.tracks()[0].clone();
        let mut dec = open(&track).expect("decoder should open");
        let mut pcm = Vec::new();
        while let Some(pkt) = reader.next_packet() {
            if let Some(s) = dec.decode(&pkt.data) {
                pcm.extend_from_slice(s);
            }
        }
        (track, pcm)
    }

    #[test]
    fn open_validates_sv7_sv8_and_multichannel_tracks() {
        // Valid SV8 stereo, mono, and 6-channel tracks.
        for ch in [1u8, 2, 4, 6, 8] {
            let sh = make_sv8_sh(48_000, 0, 1, 27, ch, true, 3);
            let track = Track {
                number: 1,
                kind: TrackKind::Audio,
                codec_id: "A_MPC8".to_string(),
                codec_private: Some(sh),
                sample_rate: 48_000.0,
                channels: ch as i64,
                ..Track::default()
            };
            let dec = open(&track).expect("valid SV8 track should open");
            assert_eq!(dec.channels(), ch as usize);
            assert_eq!(dec.sample_rate(), 48_000.0);
            assert_eq!(dec.speakers().len(), ch as usize);
        }

        // Compact 2-byte SV8 extradata.
        let compact_sv8 = Track {
            codec_id: "A_MPC8".to_string(),
            codec_private: Some(vec![(1 << 5) | 26, (1 << 4) | (1 << 3) | 3]),
            ..Track::default()
        };
        let dec = open(&compact_sv8).expect("2-byte SV8 extradata should open");
        assert_eq!(dec.sample_rate(), 48_000.0);
        assert_eq!(dec.channels(), 2);

        // Corrupt SV8 CRC must be rejected.
        let mut bad_crc = make_sv8_sh(48_000, 0, 1, 27, 2, true, 3);
        bad_crc[0] ^= 0xFF;
        assert!(open(&Track {
            codec_id: "A_MPC8".to_string(),
            codec_private: Some(bad_crc),
            ..Track::default()
        })
        .is_none());

        // > 8 channels rejected.
        let bad_ch = make_sv8_sh(48_000, 0, 1, 27, 9, false, 3);
        assert!(open(&Track {
            codec_id: "A_MPC8".to_string(),
            codec_private: Some(bad_ch),
            ..Track::default()
        })
        .is_none());

        // Unsupported encoding flag rejected.
        let good_sh = make_sv8_sh(48_000, 0, 1, 27, 2, true, 3);
        assert!(open(&Track {
            codec_id: "A_MPC8".to_string(),
            codec_private: Some(good_sh),
            unsupported_encoding: true,
            ..Track::default()
        })
        .is_none());

        // Compact 16-byte SV7 extradata.
        let mut sv7_16 = vec![0u8; 16];
        let w1: u32 = (1 << 30) | (27 << 24); // MS=1, max_band=27, 44.1kHz
        sv7_16[0..4].copy_from_slice(&w1.to_le_bytes());
        let dec7 = open(&Track {
            codec_id: "A_MPC".to_string(),
            codec_private: Some(sv7_16),
            channels: 2,
            ..Track::default()
        })
        .expect("16-byte SV7 extradata should open");
        assert_eq!(dec7.sample_rate(), 44_100.0);
        assert_eq!(dec7.channels(), 2);
    }

    #[test]
    fn sv7_stereo_decodes_exact_gapless_frames_and_replays_after_reset() {
        let raw = unhex(SV7_STEREO_HEX);
        let (track, pcm) = decode_all(raw.clone());
        assert_eq!(track.codec_id, "A_MPC");
        assert_eq!(track.sample_rate, 44_100.0);
        assert_eq!(track.channels, 2);
        assert_eq!(pcm.len(), 1323 * 2);

        // Verify left-channel RMS matches the 440 Hz sine reference (~0.0885).
        let rms_l = (pcm.iter().step_by(2).take(1000).map(|&x| (x as f64) * (x as f64)).sum::<f64>()
            / 1000.0)
            .sqrt();
        assert!((rms_l - 0.08846).abs() < 0.002, "unexpected SV7 L RMS: {rms_l}");

        // Verify reset() reproduces bit-identical PCM.
        let src: Source = Arc::new(MemorySource(raw.into()));
        let mut reader = MusepackReader::open(src).unwrap();
        let mut pkts = Vec::new();
        while let Some(p) = reader.next_packet() {
            pkts.push(p);
        }
        let mut dec = open(&track).unwrap();
        let mut pass1 = Vec::new();
        for p in &pkts {
            if let Some(s) = dec.decode(&p.data) {
                pass1.extend_from_slice(s);
            }
        }
        dec.reset();
        let mut pass2 = Vec::new();
        for p in &pkts {
            if let Some(s) = dec.decode(&p.data) {
                pass2.extend_from_slice(s);
            }
        }
        assert_eq!(pass1, pass2);
    }

    #[test]
    fn sv8_stereo_and_mono_decode_exact_gapless_frames() {
        let (t_st, pcm_st) = decode_all(unhex(SV8_STEREO_HEX));
        assert_eq!(t_st.codec_id, "A_MPC8");
        assert_eq!(t_st.sample_rate, 44_100.0);
        assert_eq!(t_st.channels, 2);
        assert_eq!(pcm_st.len(), 1323 * 2);
        let rms_st = (pcm_st
            .iter()
            .step_by(2)
            .take(1000)
            .map(|&x| (x as f64) * (x as f64))
            .sum::<f64>()
            / 1000.0)
            .sqrt();
        assert!((rms_st - 0.08846).abs() < 0.002, "unexpected SV8 stereo RMS: {rms_st}");

        let (t_mo, pcm_mo) = decode_all(unhex(SV8_MONO_HEX));
        assert_eq!(t_mo.codec_id, "A_MPC8");
        assert_eq!(t_mo.sample_rate, 48_000.0);
        assert_eq!(t_mo.channels, 1);
        assert_eq!(pcm_mo.len(), 1440);
        let rms_mo = (pcm_mo.iter().take(1000).map(|&x| (x as f64) * (x as f64)).sum::<f64>()
            / 1000.0)
            .sqrt();
        assert!((rms_mo - 0.08867).abs() < 0.002, "unexpected SV8 mono RMS: {rms_mo}");
    }

    #[test]
    fn sv8_beginning_silence_trims_exact_leading_samples() {
        // Decode full mono clip first.
        let mono_bytes = unhex(SV8_MONO_HEX);
        let src: Source = Arc::new(MemorySource(mono_bytes.into()));
        let mut reader = MusepackReader::open(src).unwrap();
        let orig_track = reader.tracks()[0].clone();
        let ap = reader.next_packet().unwrap();

        let mut full_dec = open(&orig_track).unwrap();
        let full_pcm = full_dec.decode(&ap.data).unwrap().to_vec();
        assert_eq!(full_pcm.len(), 1440);

        // Rebuild SH with `beg_silence = 400` and recomputed CRC32.
        let orig_sh = Sv8Header::parse(orig_track.codec_private.as_deref().unwrap()).unwrap();
        let trimmed_sh = make_sv8_sh(
            orig_sh.samples,
            400,
            1, // 48 kHz
            orig_sh.max_band as u8,
            orig_sh.channels as u8,
            orig_sh.ms,
            (orig_sh.block_pwr / 2) as u8,
        );
        let trimmed_track = Track {
            codec_id: "A_MPC8".to_string(),
            codec_private: Some(trimmed_sh),
            sample_rate: 48_000.0,
            channels: 1,
            ..Track::default()
        };
        let mut trim_dec = open(&trimmed_track).unwrap();
        let trimmed_pcm = trim_dec.decode(&ap.data).unwrap();
        assert_eq!(trimmed_pcm.len(), 1040);
        assert_eq!(trimmed_pcm, &full_pcm[400..]);
    }

    #[test]
    fn corrupt_and_truncated_packets_never_panic() {
        let sv7_raw = unhex(SV7_STEREO_HEX);
        let mut sv7_priv = sv7_raw[..28].to_vec();
        let w5 = u32::from_le_bytes(sv7_priv[24..28].try_into().unwrap()) & 0xFF00_0000;
        sv7_priv[24..28].copy_from_slice(&w5.to_le_bytes());
        let mut dec7 = open(&Track {
            codec_id: "A_MPC".to_string(),
            codec_private: Some(sv7_priv),
            channels: 2,
            ..Track::default()
        })
        .unwrap();

        let mut dec8 = open(&Track {
            codec_id: "A_MPC8".to_string(),
            codec_private: Some(make_sv8_sh(44_100, 0, 0, 27, 2, true, 3)),
            channels: 2,
            ..Track::default()
        })
        .unwrap();

        let bad_inputs: &[&[u8]] = &[
            &[],
            &[0],
            &[31, 0, 0, 0],
            &[32, 0, 0, 0, 0, 0, 0, 0],
            &[255, 255, 255, 255, 255, 255, 255, 255],
            &[0; 16],
            &[0xFF; 64],
            &[0x55; 33],
        ];
        for pkt in bad_inputs {
            let _ = dec7.decode(pkt);
            dec7.reset();
            let _ = dec8.decode(pkt);
            dec8.reset();
        }
    }
}
