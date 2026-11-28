//! Compressed audio carried as IEC 61937 bursts inside 16-bit stereo PCM (S/PDIF or HDMI WAV).

use crate::codec::audio_frames::{self, FrameKind, Parse};
use crate::io::{self, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

use super::{ElementaryStreamReader, ForwardBytes, Frame, Framer, Packetizer, SeekPoint, clamped_i64};

fn kind(data_type: u8) -> Option<FrameKind> {
    match data_type {
        1 | 21 => Some(FrameKind::Ac3),
        4 | 5 | 8 | 9 => Some(FrameKind::Mpeg),
        7 => Some(FrameKind::Adts),
        11 | 12 | 13 => Some(FrameKind::Dts),
        _ => None,
    }
}

fn first_burst(source: &Source, start: i64, size: i64) -> Option<(i64, u8)> {
    let count = size.min(65536).max(0) as usize;
    let b = source.read(start, count)?;
    let mut i = 0usize;
    while i + 8 <= b.len() {
        if b[i] == 0x72 && b[i + 1] == 0xF8 && b[i + 2] == 0x1F && b[i + 3] == 0x4E {
            return Some((start + i as i64, b[i + 4] & 0x1F));
        }
        i += 2;
    }
    None
}

pub fn open(source: Source, start: i64, size: i64, rate: f64) -> Option<Box<dyn Reader>> {
    if rate <= 0.0 {
        return None;
    }
    let (_, data_type) = first_burst(&source, start, size)?;
    let frame_kind = kind(data_type)?;
    let end = io::add(start, size);
    let mut framer = Iec61937Framer::new(source.clone(), start, end, rate);
    let first = framer.next_frame()?;
    let payload = swapped(&source, &first)?;
    let h = match audio_frames::header(frame_kind, &payload, 0) {
        Parse::Frame(h) => h,
        _ => return None,
    };
    let mut t = Track {
        number: 1,
        kind: TrackKind::Audio,
        codec_id: h.codec_id,
        sample_rate: h.sample_rate,
        channels: h.channels,
        ..Default::default()
    };
    if frame_kind == FrameKind::Adts {
        t.codec_private = h.config;
    }
    if frame_kind == FrameKind::Ac3 && h.independent {
        let mut at = h.length;
        while let Parse::Frame(d) = audio_frames::header(frame_kind, &payload, at) {
            if d.independent {
                break;
            }
            t.channels += (d.channels - 2).max(0);
            t.codec_id = "A_EAC3".to_string();
            at += d.length;
        }
    }
    framer.restart(SeekPoint::start());
    let duration = clamped_i64((size / 4) as f64 * 1e9 / rate);
    let direct = Box::new(move |ns: i64| -> SeekPoint {
        let frames = clamped_i64(ns.max(0) as f64 * rate / 1e9);
        let at = io::add(start, io::mul(frames, 4)).min(start.max(end - 8));
        let p_ns = clamped_i64(((at - start) / 4) as f64 * 1e9 / rate);
        SeekPoint { offset: at, ns: p_ns, index: 0, aux: 0 }
    });
    Some(Box::new(ElementaryStreamReader::new(
        Container::AudioFile,
        t,
        duration,
        Box::new(framer),
        None,
        Some(direct),
        Box::new(Iec61937Packetizer { source }),
    )))
}

struct Iec61937Framer {
    bytes: ForwardBytes,
    start: i64,
    end: i64,
    rate: f64,
    offset: i64,
}

impl Iec61937Framer {
    fn new(source: Source, start: i64, end: i64, rate: f64) -> Iec61937Framer {
        Iec61937Framer { bytes: ForwardBytes::new(source), start, end, rate, offset: start }
    }

    fn ns(&self, at: i64) -> i64 {
        clamped_i64(((at - self.start) / 4) as f64 * 1e9 / self.rate)
    }
}

impl Framer for Iec61937Framer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = if point.offset < 0 { self.start } else { point.offset };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        if (self.offset - self.start) & 1 != 0 {
            self.offset += 1;
        }
        while self.offset + 8 <= self.end {
            let win_len = (self.end - self.offset).min(64 * 1024) as usize;
            let found = {
                let w = self.bytes.bytes(self.offset, win_len);
                if w.len() < 8 {
                    return None;
                }
                let mut pos = None;
                let mut i = 0usize;
                while i + 8 <= w.len() {
                    if w[i] == 0x72 && w[i + 1] == 0xF8 && w[i + 2] == 0x1F && w[i + 3] == 0x4E {
                        pos = Some(i);
                        break;
                    }
                    i += 2;
                }
                (pos, w.len())
            };
            let Some(i) = found.0 else {
                self.offset += (found.1 - 6) as i64;
                continue;
            };
            let at = self.offset + i as i64;
            let w = self.bytes.bytes(at + 4, 4);
            if w.len() != 4 {
                return None;
            }
            let data_type = w[0] & 0x1F;
            let length = (w[2] as usize) | ((w[3] as usize) << 8);
            let payload = if data_type == 21 { length } else { (length + 7) / 8 };
            let size = 8 + ((payload + 1) & !1);
            self.offset = at + 8;
            if kind(data_type).is_none() || payload == 0 || io::add(at, size as i64) > self.end {
                continue;
            }
            self.offset = at + size as i64;
            let ns = self.ns(at);
            return Some(Frame {
                offset: at,
                size: 8 + payload,
                ns,
                duration_ns: 0,
                key: true,
                point: SeekPoint { offset: at, ns, index: 0, aux: 0 },
                strip: 8,
            });
        }
        None
    }
}

fn swapped(source: &Source, frame: &Frame) -> Option<Vec<u8>> {
    let size = frame.size.saturating_sub(frame.strip);
    if size == 0 || size >= (1 << 20) {
        return None;
    }
    let mut b = source.read(io::add(frame.offset, frame.strip as i64), (size + 1) & !1)?;
    let mut i = 0usize;
    while i + 1 < b.len() {
        b.swap(i, i + 1);
        i += 2;
    }
    b.truncate(size);
    Some(b)
}

struct Iec61937Packetizer {
    source: Source,
}

impl Packetizer for Iec61937Packetizer {
    fn packets(&mut self, frame: &Frame, track: i64) -> Vec<Packet> {
        let Some(data) = swapped(&self.source, frame) else {
            return Vec::new();
        };
        vec![Packet { track, pts_ns: frame.ns, duration_ns: None, keyframe: true, data, ..Default::default() }]
    }
}
