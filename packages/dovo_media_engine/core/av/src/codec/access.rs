//! Random access in coded video: which picture decoding can start from, and which pictures after
//! it predict from pictures before it. Start-code streams are read here from their picture layers:
//! MPEG-1/2 (ISO/IEC 13818-2 §6.2.2.6 group of pictures, §6.2.3 picture header), MPEG-4 Part 2
//! (ISO/IEC 14496-2 §6.2.4 group of VOPs, §6.2.5 VOP), VC-1 advanced profile (SMPTE 421M §6.1
//! sequence and entry-point headers, §7.1.1 picture layer) and VVC (ITU-T H.266 §7.4.2.2 NAL unit
//! types). H.264 and HEVC are read in `nal`.

use super::bits::BitReader;
use super::m4v::start_codes;
use super::nal::rbsp;

/// What a picture means to a reader that starts decoding somewhere other than the first picture.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Picture {
    /// Decoding can start here: a signalled random-access point. `closed`: the leading pictures
    /// after it (earlier in display order) decode from it alone. `broken_link`: they never decode,
    /// not even in continuous playback (an edit or splice before this point).
    RandomAccess { closed: bool, broken_link: bool },
    /// Intra-coded but not signalled as a random-access point; a reader that lost its references
    /// starts here when nothing better comes.
    Intra,
    /// A reference picture predicted from earlier ones; it ends a run of leading pictures.
    Inter,
    /// Bidirectionally predicted: when it leads the random-access point before it, it predicts
    /// from pictures before that point (MPEG and VC-1 B pictures, H.264 B pictures, HEVC / VVC
    /// random-access skipped leading pictures).
    Bidirectional,
    /// Decodes whenever the random-access point before it did (VC-1 BI pictures, HEVC / VVC
    /// random-access decodable leading pictures).
    Contained,
    /// No picture header could be read.
    Unknown,
}

impl Picture {
    pub fn is_keyframe(self) -> bool {
        matches!(self, Picture::RandomAccess { .. })
    }
}

/// The start-code video formats whose picture layers are read here.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StartCodeVideo {
    Mpeg12,
    Mpeg4,
    Vc1,
    Vvc,
}

impl StartCodeVideo {
    /// The format a Matroska codec id names, if it is one of these.
    pub fn of(codec_id: &str) -> Option<StartCodeVideo> {
        match codec_id {
            "V_MPEG1" | "V_MPEG2" => Some(StartCodeVideo::Mpeg12),
            "V_MPEG4/ISO/ASP" | "V_MPEG4/ISO/SP" | "V_MPEG4/ISO/AP" => Some(StartCodeVideo::Mpeg4),
            "V_VC1" => Some(StartCodeVideo::Vc1),
            "V_VVC" => Some(StartCodeVideo::Vvc),
            _ => None,
        }
    }

    /// The first picture of the access unit `au` (start codes included). VC-1 frame headers depend
    /// on the sequence header's INTERLACE flag: `interlace` is the one last seen, and a sequence
    /// header inside `au` updates it.
    pub fn picture(self, au: &[u8], interlace: &mut bool) -> Picture {
        match self {
            StartCodeVideo::Mpeg12 => mpeg12(au),
            StartCodeVideo::Mpeg4 => mpeg4(au),
            StartCodeVideo::Vc1 => vc1(au, interlace),
            StartCodeVideo::Vvc => vvc(au),
        }
    }

    /// The first bytes of the sequence-level header in `au` (MPEG-1/2 sequence header, MPEG-4
    /// video object layer, VC-1 sequence header, VVC sequence parameter set): enough to tell a
    /// change of format.
    pub fn sequence_header(self, au: &[u8]) -> Option<&[u8]> {
        start_codes(au).into_iter().find_map(|c| {
            let code = au[c];
            let found = match self {
                StartCodeVideo::Mpeg12 => code == 0xB3,
                StartCodeVideo::Mpeg4 => (0x20..=0x2F).contains(&code),
                StartCodeVideo::Vc1 => code == 0x0F,
                StartCodeVideo::Vvc => au.get(c + 1).is_some_and(|b| b >> 3 == 15),
            };
            found.then(|| &au[(c + 1).min(au.len())..au.len().min(c + 9)])
        })
    }
}

/// MPEG-1/2: a random-access point is an I picture after a sequence or group-of-pictures header
/// (D pictures of MPEG-1 are intra too); the GOP header's closed_gop and broken_link tell whether
/// the B pictures that follow it decode.
fn mpeg12(au: &[u8]) -> Picture {
    let mut entry: Option<(bool, bool)> = None;
    for c in start_codes(au) {
        match au[c] {
            0xB3 => entry = Some(entry.unwrap_or((false, false))),
            0xB8 if c + 4 < au.len() => entry = Some((au[c + 4] & 0x40 != 0, au[c + 4] & 0x20 != 0)),
            0x00 if c + 2 < au.len() => {
                return match (au[c + 2] >> 3) & 7 {
                    1 | 4 => match entry {
                        Some((closed, broken_link)) => Picture::RandomAccess { closed, broken_link },
                        None => Picture::Intra,
                    },
                    2 => Picture::Inter,
                    3 => Picture::Bidirectional,
                    _ => Picture::Unknown,
                };
            }
            _ => {}
        }
    }
    Picture::Unknown
}

/// MPEG-4 Part 2: an I-VOP is a random-access point; a group-of-VOP header before it carries
/// closed_gov and broken_link.
fn mpeg4(au: &[u8]) -> Picture {
    let mut gov = (false, false);
    for c in start_codes(au) {
        match au[c] {
            0xB3 if c + 3 < au.len() => gov = (au[c + 3] & 0x20 != 0, au[c + 3] & 0x10 != 0),
            0xB6 if c + 1 < au.len() => {
                return match au[c + 1] >> 6 {
                    0 => Picture::RandomAccess { closed: gov.0, broken_link: gov.1 },
                    2 => Picture::Bidirectional,
                    _ => Picture::Inter,
                };
            }
            _ => {}
        }
    }
    Picture::Unknown
}

/// VC-1 advanced profile: a random-access point is an entry-point header followed by an I or BI
/// frame, or by an I/I or I/P field pair; the entry point carries broken_link and closed_entry.
fn vc1(au: &[u8], interlace: &mut bool) -> Picture {
    let mut entry: Option<(bool, bool)> = None;
    for c in start_codes(au) {
        let body = || rbsp(&au[c + 1..au.len().min(c + 9)]);
        match au[c] {
            0x0F => {
                // PROFILE 2, LEVEL 3, COLORDIFF_FORMAT 2, FRMRTQ_POSTPROC 3, BITRTQ_POSTPROC 5,
                // POSTPROCFLAG 1, MAX_CODED_WIDTH 12, MAX_CODED_HEIGHT 12, PULLDOWN 1, INTERLACE.
                let body = body();
                let mut b = BitReader::new(&body);
                if b.read(2) == Some(3) {
                    b.skip(39);
                    if let Some(flag) = b.read(1) {
                        *interlace = flag == 1;
                    }
                }
            }
            // BROKEN_LINK, CLOSED_ENTRY.
            0x0E if c + 1 < au.len() => entry = Some((au[c + 1] & 0x40 != 0, au[c + 1] & 0x80 != 0)),
            0x0D => {
                let Some(kind) = vc1_frame(&body(), *interlace) else { return Picture::Unknown };
                return match (kind, entry) {
                    (Vc1Frame::Intra, Some((closed, broken_link))) => Picture::RandomAccess { closed, broken_link },
                    (Vc1Frame::Intra, None) => Picture::Intra,
                    (Vc1Frame::BiIntra, Some((closed, broken_link))) => Picture::RandomAccess { closed, broken_link },
                    (Vc1Frame::BiIntra, None) => Picture::Contained,
                    (Vc1Frame::Predicted, _) => Picture::Inter,
                    (Vc1Frame::Bidirectional, _) => Picture::Bidirectional,
                };
            }
            _ => {}
        }
    }
    Picture::Unknown
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Vc1Frame {
    Intra,
    Predicted,
    Bidirectional,
    BiIntra,
}

/// FCM (interlaced sequences only) and PTYPE / FPTYPE of an advanced-profile frame header.
fn vc1_frame(body: &[u8], interlace: bool) -> Option<Vc1Frame> {
    let mut b = BitReader::new(body);
    // FCM: 0 progressive, 10 frame-interlace, 11 field-interlace.
    let field = interlace && b.read(1)? == 1 && b.read(1)? == 1;
    if field {
        // FPTYPE: I/I, I/P, P/I, P/P, B/B, B/BI, BI/B, BI/BI; the pair is read by its first field.
        return Some(match b.read(3)? {
            0 | 1 => Vc1Frame::Intra,
            2 | 3 => Vc1Frame::Predicted,
            4 | 5 => Vc1Frame::Bidirectional,
            _ => Vc1Frame::BiIntra,
        });
    }
    // PTYPE: 0 P, 10 B, 110 I, 1110 BI, 1111 skipped (a P frame).
    let mut ones = 0;
    while ones < 4 && b.read(1)? == 1 {
        ones += 1;
    }
    Some(match ones {
        0 | 4 => Vc1Frame::Predicted,
        1 => Vc1Frame::Bidirectional,
        2 => Vc1Frame::Intra,
        _ => Vc1Frame::BiIntra,
    })
}

/// VVC: IDR pictures are closed random-access points, CRA open ones; RASL pictures lead a CRA and
/// predict from before it, RADL pictures lead and decode from it.
fn vvc(au: &[u8]) -> Picture {
    for c in start_codes(au) {
        if c + 1 >= au.len() || au[c] & 0x3F != 0 {
            continue;
        }
        return match au[c + 1] >> 3 {
            7 | 8 => Picture::RandomAccess { closed: true, broken_link: false },
            9 => Picture::RandomAccess { closed: false, broken_link: false },
            3 => Picture::Bidirectional,
            2 => Picture::Contained,
            0 | 1 | 4..=6 | 10 | 11 => Picture::Inter,
            _ => continue,
        };
    }
    Picture::Unknown
}

/// Which pictures a reader passes on after it started reading somewhere (the first packet, a seek
/// or any other jump): none before the first picture decoding can start from, and none of the
/// leading pictures after it that predict from before it; a broken link drops leading pictures in
/// continuous playback too. Pictures that pass decode exactly as they would from the start.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LeadingFilter {
    state: State,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
    Playing,
    AwaitingKey,
    /// After a random-access point shown at `pts`.
    AfterKey { drop_leading: bool, pts: Option<i64> },
}

impl Default for LeadingFilter {
    fn default() -> LeadingFilter {
        LeadingFilter { state: State::AwaitingKey }
    }
}

impl LeadingFilter {
    /// Reading jumped: wait for the next random-access point.
    pub fn jumped(&mut self) {
        self.state = State::AwaitingKey;
    }

    /// Whether to pass on `picture`, shown at `pts` when the container stamps it.
    pub fn keep(&mut self, picture: Picture, pts: Option<i64>) -> bool {
        let awaiting = self.state == State::AwaitingKey;
        match picture {
            Picture::RandomAccess { closed, broken_link } => {
                self.state = State::AfterKey { drop_leading: broken_link || (awaiting && !closed), pts };
                true
            }
            Picture::Intra if awaiting => {
                self.state = State::AfterKey { drop_leading: true, pts };
                true
            }
            Picture::Intra | Picture::Inter => {
                if awaiting {
                    return false;
                }
                self.state = State::Playing;
                true
            }
            Picture::Bidirectional => match self.state {
                State::AwaitingKey => false,
                // Shown after the random-access point, it predicts only from it.
                State::AfterKey { drop_leading: true, pts: key } => matches!((pts, key), (Some(p), Some(k)) if p > k),
                _ => true,
            },
            Picture::Contained => !awaiting,
            Picture::Unknown => true,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mpeg2_picture(coding_type: u8) -> Vec<u8> {
        // temporal_reference 0, picture_coding_type, vbv_delay.
        vec![0, 0, 1, 0x00, 0x00, coding_type << 3, 0xFF, 0xF8]
    }

    fn mpeg2_gop(closed: bool, broken: bool) -> Vec<u8> {
        // time_code (25 bits), closed_gop, broken_link, 5 marker bits.
        vec![0, 0, 1, 0xB8, 0x00, 0x08, 0x00, (closed as u8) << 6 | (broken as u8) << 5]
    }

    fn mpeg2_sequence() -> Vec<u8> {
        vec![0, 0, 1, 0xB3, 0x2D, 0x02, 0x40, 0x33, 0x24, 0x9F, 0x23, 0x80]
    }

    #[test]
    fn mpeg2_keyframes_need_a_header_and_an_i_picture() {
        let mut lace = false;
        let i = mpeg2_picture(1);
        let with_seq = [mpeg2_sequence(), mpeg2_gop(true, false), i.clone()].concat();
        assert_eq!(StartCodeVideo::Mpeg12.picture(&with_seq, &mut lace), Picture::RandomAccess { closed: true, broken_link: false });
        let open = [mpeg2_gop(false, true), i.clone()].concat();
        assert_eq!(StartCodeVideo::Mpeg12.picture(&open, &mut lace), Picture::RandomAccess { closed: false, broken_link: true });
        let seq_only = [mpeg2_sequence(), i.clone()].concat();
        assert_eq!(StartCodeVideo::Mpeg12.picture(&seq_only, &mut lace), Picture::RandomAccess { closed: false, broken_link: false });
        assert_eq!(StartCodeVideo::Mpeg12.picture(&i, &mut lace), Picture::Intra);
        // A sequence header before a P picture is no keyframe (the old rule called it one).
        let seq_p = [mpeg2_sequence(), mpeg2_picture(2)].concat();
        assert_eq!(StartCodeVideo::Mpeg12.picture(&seq_p, &mut lace), Picture::Inter);
        assert_eq!(StartCodeVideo::Mpeg12.picture(&mpeg2_picture(3), &mut lace), Picture::Bidirectional);
        assert_eq!(StartCodeVideo::Mpeg12.picture(&mpeg2_sequence(), &mut lace), Picture::Unknown);
    }

    fn vc1_sequence(interlace: bool) -> Vec<u8> {
        // PROFILE 3, LEVEL 3, COLORDIFF 1, then 3+5+1+12+12 bits of zeros, PULLDOWN 0, INTERLACE.
        let mut bits: Vec<u8> = vec![1, 1, 0, 1, 1, 0, 1];
        bits.extend(std::iter::repeat_n(0, 3 + 5 + 1 + 12 + 12 + 1));
        bits.push(interlace as u8);
        bits.resize(64, 0);
        let bytes: Vec<u8> = bits.chunks(8).map(|c| c.iter().fold(0u8, |a, &b| a << 1 | b)).collect();
        [vec![0, 0, 1, 0x0F], bytes].concat()
    }

    fn vc1_entry(broken: bool, closed: bool) -> Vec<u8> {
        vec![0, 0, 1, 0x0E, (broken as u8) << 7 | (closed as u8) << 6 | 0x08, 0x00, 0x00]
    }

    fn vc1_frame_bits(bits: &[u8]) -> Vec<u8> {
        let mut bits = bits.to_vec();
        bits.resize(16, 0);
        let bytes: Vec<u8> = bits.chunks(8).map(|c| c.iter().fold(0u8, |a, &b| a << 1 | b)).collect();
        [vec![0, 0, 1, 0x0D], bytes].concat()
    }

    #[test]
    fn vc1_keyframes_are_entry_points_before_intra_frames() {
        let mut lace = false;
        let i = vc1_frame_bits(&[1, 1, 0]);
        let au = [vc1_sequence(false), vc1_entry(false, true), i.clone()].concat();
        assert_eq!(StartCodeVideo::Vc1.picture(&au, &mut lace), Picture::RandomAccess { closed: true, broken_link: false });
        let au = [vc1_entry(true, false), vc1_frame_bits(&[1, 1, 1, 0])].concat();
        assert_eq!(StartCodeVideo::Vc1.picture(&au, &mut lace), Picture::RandomAccess { closed: false, broken_link: true });
        assert_eq!(StartCodeVideo::Vc1.picture(&i, &mut lace), Picture::Intra);
        // A sequence header before a P frame is no keyframe.
        let au = [vc1_sequence(false), vc1_entry(false, false), vc1_frame_bits(&[0])].concat();
        assert_eq!(StartCodeVideo::Vc1.picture(&au, &mut lace), Picture::Inter);
        assert_eq!(StartCodeVideo::Vc1.picture(&vc1_frame_bits(&[1, 0]), &mut lace), Picture::Bidirectional);
        assert_eq!(StartCodeVideo::Vc1.picture(&vc1_frame_bits(&[1, 1, 1, 1]), &mut lace), Picture::Inter);
        assert_eq!(StartCodeVideo::Vc1.picture(&vc1_frame_bits(&[1, 1, 1, 0]), &mut lace), Picture::Contained);
    }

    #[test]
    fn vc1_interlaced_frames_read_fcm_first() {
        let mut lace = false;
        // Field pair I/P after an entry point in an interlaced sequence: FCM 11, FPTYPE 001.
        let au = [vc1_sequence(true), vc1_entry(false, false), vc1_frame_bits(&[1, 1, 0, 0, 1])].concat();
        assert_eq!(StartCodeVideo::Vc1.picture(&au, &mut lace), Picture::RandomAccess { closed: false, broken_link: false });
        assert!(lace);
        // The flag carries to later access units: P/I field pair, then a frame-interlaced B frame.
        assert_eq!(StartCodeVideo::Vc1.picture(&vc1_frame_bits(&[1, 1, 0, 1, 0]), &mut lace), Picture::Inter);
        assert_eq!(StartCodeVideo::Vc1.picture(&vc1_frame_bits(&[1, 0, 1, 0]), &mut lace), Picture::Bidirectional);
        // Progressive frame in an interlaced sequence: FCM 0, PTYPE 110.
        let au = [vc1_entry(false, true), vc1_frame_bits(&[0, 1, 1, 0])].concat();
        assert_eq!(StartCodeVideo::Vc1.picture(&au, &mut lace), Picture::RandomAccess { closed: true, broken_link: false });
    }

    #[test]
    fn mpeg4_and_vvc_pictures() {
        let mut lace = false;
        let gov = vec![0, 0, 1, 0xB3, 0x00, 0x00, 0x20 | 0x10];
        let i_vop = vec![0, 0, 1, 0xB6, 0x00, 0x00];
        let au = [gov, i_vop.clone()].concat();
        assert_eq!(StartCodeVideo::Mpeg4.picture(&au, &mut lace), Picture::RandomAccess { closed: true, broken_link: true });
        assert_eq!(StartCodeVideo::Mpeg4.picture(&[0, 0, 1, 0xB6, 0x80], &mut lace), Picture::Bidirectional);
        assert_eq!(StartCodeVideo::Mpeg4.picture(&[0, 0, 1, 0xB6, 0x40], &mut lace), Picture::Inter);
        let nal = |t: u8| vec![0, 0, 1, 0x00, t << 3 | 1, 0x80];
        assert_eq!(StartCodeVideo::Vvc.picture(&[nal(14), nal(7)].concat(), &mut lace), Picture::RandomAccess { closed: true, broken_link: false });
        assert_eq!(StartCodeVideo::Vvc.picture(&nal(9), &mut lace), Picture::RandomAccess { closed: false, broken_link: false });
        assert_eq!(StartCodeVideo::Vvc.picture(&nal(3), &mut lace), Picture::Bidirectional);
        assert_eq!(StartCodeVideo::Vvc.picture(&nal(2), &mut lace), Picture::Contained);
        assert_eq!(StartCodeVideo::Vvc.picture(&nal(0), &mut lace), Picture::Inter);
    }

    #[test]
    fn leading_pictures_after_an_open_random_access_point_are_dropped_after_a_jump() {
        use Picture::*;
        let open = RandomAccess { closed: false, broken_link: false };
        // Decode order I0 B-2 B-1 P3 B1 B2, shown at 10 / 8 / 9 / 13 / 11 / 12.
        let gop = [(open, 10), (Bidirectional, 8), (Bidirectional, 9), (Inter, 13), (Bidirectional, 11), (Bidirectional, 12)];
        let mut f = LeadingFilter::default();
        let kept: Vec<i64> = [(Inter, 6), (Bidirectional, 5)].iter().chain(gop.iter()).filter(|(p, t)| f.keep(*p, Some(*t))).map(|x| x.1).collect();
        assert_eq!(kept, vec![10, 13, 11, 12]);
        // In continuous playback the same pictures all pass.
        let kept = gop.iter().filter(|(p, t)| f.keep(*p, Some(*t))).count();
        assert_eq!(kept, gop.len());
        // A closed point keeps its leading pictures after a jump.
        f.jumped();
        let closed = RandomAccess { closed: true, broken_link: false };
        assert!(f.keep(closed, Some(10)) && f.keep(Bidirectional, Some(8)));
        // A broken link drops them in continuous playback too.
        assert!(f.keep(RandomAccess { closed: false, broken_link: true }, Some(20)));
        assert!(!f.keep(Bidirectional, Some(18)) && f.keep(Inter, Some(23)) && f.keep(Bidirectional, Some(21)));
    }

    #[test]
    fn an_unsignalled_intra_picture_ends_the_wait_after_a_jump() {
        use Picture::*;
        let mut f = LeadingFilter::default();
        assert!(!f.keep(Contained, Some(1)) && !f.keep(Inter, Some(2)));
        assert!(f.keep(Intra, Some(10)));
        assert!(!f.keep(Bidirectional, None) && f.keep(Bidirectional, Some(11)));
        assert!(f.keep(Unknown, None));
        assert!(f.keep(Inter, Some(13)) && f.keep(Bidirectional, Some(12)));
    }
}
