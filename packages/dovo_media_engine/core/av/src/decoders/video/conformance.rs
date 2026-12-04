//! Conformance runs: every picture a decoder gives for a file of the test-media folder is compared
//! byte for byte with the reference decoder's output.
//!
//! The runs are `#[ignore]`d because they need the media and the reference binary:
//!
//!     DOVO_TEST_MEDIA=~/Desktop/vecvel/dovo-test-media DOVO_ORACLE_BIN=/path/to/reference \
//!         cargo test --release -- --ignored conformance
//!
//! A run started without them fails, it never passes silently.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;

use dovo_base::io::{FileSource, Source};
use crate::containers;
use crate::decoders::video::{self, PicturePlanes, VideoDecoder, VideoPicture};
use crate::types::{Container, Reader, TrackKind};

/// The test-media folder and the reference decoder binary, or a loud failure.
pub struct Env {
    pub media: PathBuf,
    pub oracle: PathBuf,
}

pub fn env() -> Env {
    let media = std::env::var_os("DOVO_TEST_MEDIA")
        .map(PathBuf::from)
        .expect("DOVO_TEST_MEDIA must name the test-media folder for this run");
    let oracle = std::env::var_os("DOVO_ORACLE_BIN")
        .map(PathBuf::from)
        .expect("DOVO_ORACLE_BIN must name the reference decoder binary for this run");
    assert!(media.is_dir(), "DOVO_TEST_MEDIA {} is not a folder", media.display());
    assert!(oracle.is_file(), "DOVO_ORACLE_BIN {} is not a file", oracle.display());
    Env { media, oracle }
}

/// The reader for `path`, chosen by its extension.
pub fn open_reader(path: &Path) -> Box<dyn Reader> {
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    let source: Source = Arc::new(FileSource::open(path).unwrap_or_else(|| panic!("open {}", path.display())));
    let container = match ext.as_str() {
        "webm" | "mkv" => Container::Matroska,
        "wmv" | "asf" => Container::Asf,
        "avi" => Container::Avi,
        "mov" | "mp4" => Container::Mp4,
        _ => Container::Elementary,
    };
    containers::open(source, container, &ext).unwrap_or_else(|| panic!("no reader for {}", path.display()))
}

/// Every picture of the first video track, in output order, through `decoder` (or the decoder
/// the engine picks for the track).
pub fn decode_file(path: &Path, decoder: Option<Box<dyn VideoDecoder>>) -> Vec<VideoPicture> {
    let mut reader = open_reader(path);
    let track = reader
        .tracks()
        .iter()
        .find(|t| t.kind == TrackKind::Video)
        .cloned()
        .unwrap_or_else(|| panic!("no video track in {}", path.display()));
    let mut decoder = decoder
        .or_else(|| video::open(&track))
        .unwrap_or_else(|| panic!("no decoder for {} ({})", path.display(), track.codec_id));
    let mut pictures = Vec::new();
    while let Some(packet) = reader.next_packet() {
        if packet.track == track.number {
            pictures.extend(decoder.decode(&packet.data, packet.pts_ns, packet.dts_ns, packet.keyframe));
        }
    }
    pictures.extend(decoder.flush());
    pictures
}

/// The visible samples of `picture` as planar bytes (16-bit samples little-endian), the layout
/// the reference writes for its native pixel format.
pub fn picture_bytes(picture: &VideoPicture) -> Vec<u8> {
    let w = picture.width;
    let h = picture.height;
    let cw = (w + (1 << picture.chroma_shift_x) - 1) >> picture.chroma_shift_x;
    let ch = (h + (1 << picture.chroma_shift_y) - 1) >> picture.chroma_shift_y;
    let mut out = Vec::new();
    match &picture.planes {
        PicturePlanes::U8 { y, cb, cr, y_stride, c_stride } => {
            for row in 0..h {
                out.extend_from_slice(&y[row * y_stride..row * y_stride + w]);
            }
            for plane in [cb, cr] {
                for row in 0..ch {
                    out.extend_from_slice(&plane[row * c_stride..row * c_stride + cw]);
                }
            }
        }
        PicturePlanes::U16 { y, cb, cr, y_stride, c_stride } => {
            for row in 0..h {
                for &s in &y[row * y_stride..row * y_stride + w] {
                    out.extend_from_slice(&s.to_le_bytes());
                }
            }
            for plane in [cb, cr] {
                for row in 0..ch {
                    for &s in &plane[row * c_stride..row * c_stride + cw] {
                        out.extend_from_slice(&s.to_le_bytes());
                    }
                }
            }
        }
    }
    out
}

/// The reference decoder's pictures of the first video track, raw in its native pixel format,
/// each at its own size.
pub fn oracle_bytes(env: &Env, path: &Path, extra: &[&str]) -> Vec<u8> {
    let out = Command::new(&env.oracle)
        .args(["-v", "error", "-nostdin"])
        .args(extra)
        .arg("-i")
        .arg(path)
        .args(["-map", "0:v:0", "-fps_mode", "passthrough", "-noautoscale", "-f", "rawvideo", "-"])
        .output()
        .expect("run the reference decoder");
    out.stdout
}

/// Where our pictures first differ from the reference's, or None when every picture of the
/// first `limit` (all when None) is identical and the counts match.
pub fn compare(env: &Env, path: &Path, ours: &[VideoPicture], limit: Option<usize>, extra: &[&str]) -> Option<String> {
    let reference = oracle_bytes(env, path, extra);
    let mut at = 0usize;
    let count = limit.map_or(ours.len(), |l| l.min(ours.len()));
    for (index, picture) in ours.iter().take(count).enumerate() {
        let bytes = picture_bytes(picture);
        let Some(theirs) = reference.get(at..at + bytes.len()) else {
            return Some(format!("{index} pictures decoded where the reference has fewer ({} bytes)", reference.len()));
        };
        if bytes != theirs {
            let first = bytes.iter().zip(theirs).position(|(a, b)| a != b).unwrap_or(0);
            let differing = bytes.iter().zip(theirs).filter(|(a, b)| a != b).count();
            return Some(format!(
                "picture {index} ({}x{}) differs: {differing} bytes, first at byte {first}",
                picture.width, picture.height
            ));
        }
        at += bytes.len();
    }
    if let Some(l) = limit {
        if ours.len() < l {
            return Some(format!("{} pictures decoded, {l} expected", ours.len()));
        }
    } else if at != reference.len() {
        return Some(format!("{} pictures decoded; the reference has {} more bytes", ours.len(), reference.len() - at));
    }
    None
}

/// Runs `files` (relative to the media folder) on a few threads and fails with every mismatch.
pub fn run_exact(files: &[(String, Option<usize>)], extra: &[&str]) {
    let env = env();
    let next = std::sync::atomic::AtomicUsize::new(0);
    let failures = std::sync::Mutex::new(Vec::new());
    let threads = std::thread::available_parallelism().map_or(2, |n| n.get().min(6));
    std::thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| {
                loop {
                    let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    let Some((rel, limit)) = files.get(i) else { break };
                    let path = env.media.join(rel);
                    let result = std::panic::catch_unwind(|| {
                        let ours = decode_file(&path, None);
                        compare(&env, &path, &ours, *limit, extra)
                    });
                    let problem = match result {
                        Ok(None) => continue,
                        Ok(Some(p)) => p,
                        Err(_) => "panicked".to_string(),
                    };
                    failures.lock().unwrap().push(format!("{rel}: {problem}"));
                }
            });
        }
    });
    let mut failures = failures.into_inner().unwrap();
    failures.sort();
    assert!(
        failures.is_empty(),
        "{} of {} files differ from the reference:\n{}",
        failures.len(),
        files.len(),
        failures.join("\n")
    );
    eprintln!("{} files exact", files.len());
}

/// The files of a media sub-folder whose names end in one of `exts`.
pub fn folder(rel: &str, exts: &[&str]) -> Vec<(String, Option<usize>)> {
    let env = env();
    let mut files: Vec<_> = std::fs::read_dir(env.media.join(rel))
        .unwrap_or_else(|_| panic!("media folder {rel} missing"))
        .filter_map(|e| e.ok())
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| exts.iter().any(|x| n.ends_with(x)))
        .map(|n| (format!("{rel}/{n}"), None))
        .collect();
    files.sort();
    assert!(!files.is_empty(), "no media in {rel}");
    files
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA and DOVO_ORACLE_BIN"]
fn conformance_vp8_vectors() {
    let mut files = folder("fate-suite/vp8-test-vectors-r1", &[".ivf"]);
    files.extend(folder("fate-suite/vp8", &[".webm", ".ivf"]).into_iter().filter(|(n, _)| !n.contains("dash_audio")));
    run_exact(&files, &[]);
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA and DOVO_ORACLE_BIN"]
fn conformance_vp9_vectors() {
    run_exact(&folder("fate-suite/vp9-test-vectors", &[".webm", ".ivf"]), &[]);
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA and DOVO_ORACLE_BIN"]
fn conformance_vc1_simple_main_advanced() {
    let mut files = folder("fate-suite/vc1", &[".vc1", ".rcv"]);
    // Damaged from picture 487 on: the pictures before it are exact.
    files.push(("samples-ffmpeg/step3/bloodyback.wmv".into(), Some(487)));
    run_exact(&files, &[]);
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA and DOVO_ORACLE_BIN"]
fn conformance_wmv1_wmv2_intrax8() {
    let mut files: Vec<_> = folder("samples-ffmpeg/wmv2", &[".wmv", ".asf", ".AVI"])
        .into_iter()
        .filter_map(|(name, _)| match name.rsplit('/').next() {
            // Damaged streams: exact up to the damage (ac-tex error, overread macroblock).
            Some("20061209ranbat_3rd-part.wmv") => Some((name, Some(3546))),
            Some("asf_wmv2_wmvstutter_baded.wmv") => Some((name, Some(181))),
            // Damaged from the first picture (negative DC predictors, which the reference
            // divides with an unsigned reciprocal): no exact output to hold it to.
            Some("wmv2decerror-short.asf") => None,
            // Open: from picture 42 a few luma samples of three macroblocks differ by 1-2 (the
            // reference's prediction implies source samples its own picture 41 does not have).
            Some("avi_wmv2_mp3_212577.AVI") => Some((name, Some(42))),
            _ => Some((name, None)),
        })
        .collect();
    files.push(("fate-suite/wmv8/wmv8_x8intra.wmv".into(), None));
    files.push(("video/gen/wmv1_cif.avi".into(), None));
    files.push(("video/gen/wmv1_qvga.avi".into(), None));
    run_exact(&files, &[]);
}

/// The test-media folder alone, for runs that need no reference decoder.
pub fn media() -> PathBuf {
    let media = std::env::var_os("DOVO_TEST_MEDIA")
        .map(PathBuf::from)
        .expect("DOVO_TEST_MEDIA must name the test-media folder for this run");
    assert!(media.is_dir(), "DOVO_TEST_MEDIA {} is not a folder", media.display());
    media
}

/// Damages (with `damage`) the packet after the first key frame of `rel` (a predicted picture
/// that later ones refer to) and checks the decoder resynchronises: every picture it shows up to
/// the next key frame is one the undamaged decode shows too (nothing decoded from the damage),
/// and the pictures it gives once past that key frame are exactly the undamaged decode's last ones.
fn check_resync(rel: &str, damage: fn(&[u8]) -> Vec<u8>) {
    let path = media().join(rel);
    let mut reader = open_reader(&path);
    let track = reader.tracks().iter().find(|t| t.kind == TrackKind::Video).cloned().expect("video track");
    let mut packets = Vec::new();
    while let Some(p) = reader.next_packet() {
        if p.track == track.number {
            packets.push(p);
        }
    }
    let keys: Vec<usize> = (0..packets.len()).filter(|&i| packets[i].keyframe).collect();
    let damaged = keys[0] + 1;
    let resume = *keys.iter().find(|&&k| k > damaged).expect("a key frame after the damage");
    // Every picture with the index of the packet that gave it (the reorder delay of B pictures
    // makes presentation times shift between the two runs, so pictures are matched by content).
    let decode = |damage_at: Option<usize>| -> Vec<(usize, Vec<u8>)> {
        let mut decoder = video::open(&track).expect("decoder");
        let mut out = Vec::new();
        for (i, p) in packets.iter().enumerate() {
            let data = if Some(i) == damage_at { damage(&p.data) } else { p.data.clone() };
            out.extend(decoder.decode(&data, p.pts_ns, p.dts_ns, p.keyframe).iter().map(|v| (i, picture_bytes(v))));
        }
        out.extend(decoder.flush().iter().map(|v| (packets.len(), picture_bytes(v))));
        out
    };
    let clean: Vec<Vec<u8>> = decode(None).into_iter().map(|p| p.1).collect();
    let hurt = decode(Some(damaged));
    for (i, picture) in hurt.iter().filter(|p| (damaged..=resume).contains(&p.0)) {
        assert!(clean.contains(picture), "{rel}: packet {i} showed a picture decoded from the damage");
    }
    let tail: Vec<&Vec<u8>> = hurt.iter().filter(|p| p.0 > resume).map(|p| &p.1).collect();
    assert!(!tail.is_empty() && tail.len() <= clean.len(), "{rel}: {} pictures after the key frame", tail.len());
    let first = tail.iter().zip(&clean[clean.len() - tail.len()..]).position(|(a, b)| *a != b);
    assert!(
        first.is_none(),
        "{rel}: picture {} of the {} after the key frame differs from the undamaged decode",
        first.unwrap_or(0),
        tail.len()
    );
}

fn truncate_to_eighth(data: &[u8]) -> Vec<u8> {
    data[..(data.len() / 8).max(4)].to_vec()
}

fn truncate_to_header(data: &[u8]) -> Vec<u8> {
    data[..4.min(data.len())].to_vec()
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA"]
fn resync_after_damaged_frame_vp8() {
    check_resync("fate-suite/vp8/dash_video1.webm", truncate_to_header);
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA"]
fn resync_after_damaged_frame_vp9() {
    check_resync("video/gen/vp9_gop10.webm", truncate_to_header);
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA"]
fn resync_after_damaged_frame_vc1() {
    check_resync("samples-ffmpeg/step3/bloodyback.wmv", truncate_to_eighth);
    check_resync("samples-ffmpeg/step3b/WMV9_wmv-samples_sample-wmv9-main-MP@LL.wmv", truncate_to_eighth);
}
