//! OMA / AA3 files (`.oma`, `.aa3`, `.at3`): an ID3v2 tag (magic `ea3` or `ID3`), an `EA3` header
//! naming the codec, then fixed-size frames. Unencrypted ATRAC3 is read; other codecs and
//! encrypted files are not.

use crate::codec::riff;
use crate::io::{self, Source};
use crate::media::Reader;

const HEADER_BYTES: i64 = 96;
const CODEC_ATRAC3: u8 = 0;
const SAMPLE_RATES: [u32; 5] = [32_000, 44_100, 48_000, 88_200, 96_000];

pub fn open(source: Source, h: &[u8]) -> Option<Box<dyn Reader>> {
    let mut at = 0i64;
    if h.len() >= 10 && (h.starts_with(b"ea3") || h.starts_with(b"ID3")) {
        if h[6..10].iter().any(|&b| b & 0x80 != 0) {
            return None;
        }
        let size = h[6..10].iter().fold(0i64, |acc, &b| (acc << 7) | b as i64);
        let footer = if h[5] & 0x10 != 0 { 10 } else { 0 };
        at = 10 + size + footer;
    }
    let header = source.read(at, HEADER_BYTES as usize)?;
    if &header[0..3] != b"EA3" || io::u16_be(&header, 4) as i64 != HEADER_BYTES {
        return None;
    }
    // An encryption id other than "none" (0xFFFF, 0xFF80): the frames need a key.
    if !matches!(io::u16_be(&header, 6), 0xFFFF | 0xFF80) || header[32] != CODEC_ATRAC3 {
        return None;
    }
    let params = (header[33] as u32) << 16 | (header[34] as u32) << 8 | header[35] as u32;
    let rate = *SAMPLE_RATES.get(((params >> 13) & 7) as usize)?;
    let joint = (params >> 17) & 1 != 0;
    let start = at + HEADER_BYTES;
    let size = source.size() - start;
    let frame_bytes = (params & 0x3FF) as usize * 8;
    if frame_bytes == 0 || size < frame_bytes as i64 {
        return None;
    }
    // The ATRAC3 setup as the WAVE format states it (always two channels), so the track reads and
    // decodes like ATRAC3 in RIFF; reading it back checks the frame size.
    let setup = riff::Atrac3Format { sample_rate: rate, channels: 2, joint_stereo: joint, frames_per_block: 1, frame_bytes };
    let format = setup.format();
    let samples = riff::samples_per_block(&format)?;
    let (track, _) = riff::riff_audio(&format)?;
    super::pcm_files::build_reader(source, track, None, start, size, frame_bytes as i64, Some(samples))
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use crate::io::{MemorySource, Source};

    /// An OMA file: an optional `ea3` tag, the header (encryption id, codec, joint stereo, 44.1 kHz,
    /// frame bytes / 8 = 48) and three frames.
    fn file(tag: bool, encryption: u16, codec: u8) -> Vec<u8> {
        let mut f = Vec::new();
        if tag {
            f.extend_from_slice(b"ea3\x03\x00\x00\x00\x00\x00\x10");
            f.extend_from_slice(&[0u8; 16]);
        }
        let mut header = [0u8; 96];
        header[0..4].copy_from_slice(b"EA3\x01");
        header[4..6].copy_from_slice(&96u16.to_be_bytes());
        header[6..8].copy_from_slice(&encryption.to_be_bytes());
        header[32] = codec;
        header[33..36].copy_from_slice(&[0x02, 0x20, 0x30]);
        f.extend_from_slice(&header);
        for _ in 0..3 {
            // Joint stereo: a silent first unit; the second one's bytes are stored reversed:
            // unweighted (0, 7), matrix 3 in every band, sync 3, nothing coded.
            let mut frame = [0u8; 384];
            frame[0] = 0x28 << 2;
            frame[383] = 0x7F;
            frame[382] = 0xFC;
            f.extend_from_slice(&frame);
        }
        f
    }

    fn open(f: Vec<u8>) -> Option<Box<dyn crate::media::Reader>> {
        let source: Source = Arc::new(MemorySource(f.clone().into()));
        super::open(source, &f)
    }

    #[test]
    fn reads_atrac3_after_an_ea3_tag() {
        for tag in [false, true] {
            let mut reader = open(file(tag, 0xFFFF, 0)).expect("OMA reader");
            let track = reader.tracks()[0].clone();
            assert_eq!((track.codec_id.as_str(), track.channels, track.sample_rate), ("A_MS/ACM", 2, 44100.0));
            assert_eq!(reader.duration_ns(), 3 * 1024 * 1_000_000_000 / 44100);
            let mut decoder = crate::decoders::audio::open(&track).expect("ATRAC3 decoder");
            let mut times = Vec::new();
            while let Some(p) = reader.next_packet() {
                assert_eq!(p.data.len(), 384);
                assert_eq!(decoder.decode(&p.data).map(<[f32]>::len), Some(2048));
                times.push(p.pts_ns);
            }
            assert_eq!(times, [0, 1024, 2048].map(|n| n * 1_000_000_000 / 44100));
        }
    }

    /// Encrypted files and other codecs are not read; an ID3 tag without an EA3 header after it
    /// is left to the other readers.
    #[test]
    fn leaves_encrypted_and_other_files_alone() {
        assert!(open(file(true, 0x0001, 0)).is_none());
        assert!(open(file(false, 0xFFFF, 1)).is_none());
        let mut mp3 = b"ID3\x03\x00\x00\x00\x00\x00\x00".to_vec();
        mp3.extend_from_slice(&[0xFF; 200]);
        assert!(open(mp3).is_none());
    }
}
