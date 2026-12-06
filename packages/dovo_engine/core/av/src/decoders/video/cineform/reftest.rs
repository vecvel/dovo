//! Reference runs: every clip of the test-media folder's `cineform/` sub-folder is decoded with our
//! engine and compared sample for sample with the reference decoder's output stored next to it.
//!
//! Each `<name>.mov` has one reference, `<name>.<FMT>`, in a 16-bit output format of the reference
//! decoder that carries the wavelet reconstruction unchanged (only shifted up and clamped), so the
//! normative part is checked bit for bit:
//!
//! - `YU64`: Y'CbCr 4:2:2 as Y0 Cr Y1 Cb, 16-bit, samples of 10 bits shifted up 6 (clamped at 0xFFFF);
//! - `WP13`: R G B, signed 16-bit with white at 1 << 13: samples of 12 bits shifted up 1, clamped
//!   to 0..=8191;
//! - `W13A`: as `WP13` plus alpha, after the alpha decompanding curve evaluated to 13 bits;
//! - `BYR2`: the Bayer mosaic (R G / G B) as the 16-bit sums of 16-bit channels (12-bit channels
//!   shifted up 4, saturating at 0xFFFF), clamped, with the lowest bit cleared.
//!
//!     DOVO_TEST_MEDIA=~/Desktop/vecvel/dovo-test-media cargo test -- --ignored cineform_reference
//!
//! A run started without the folder fails, it never passes silently. The clips (our own synthetic
//! pictures) and their references are written by `tools/cineform-build/make_clips.sh` in the
//! test-media folder, with the reference encoder and decoder built there.

use super::decoder::{CineFormEngine, DecodedCineForm, EncodedFormat};
use crate::decoders::video::FieldOrder;
use crate::decoders::video::conformance;
use crate::types::TrackKind;

/// One picture of the reference: rows of `row` samples.
struct Reference<'a> {
    format: &'a str,
    samples: &'a [u16],
    row: usize,
}

/// Samples per pixel of a reference format (a Bayer mosaic has one per site).
fn components(format: &str) -> usize {
    match format {
        "YU64" => 2,
        "WP13" => 3,
        "W13A" => 4,
        _ => 1,
    }
}

fn le16(bytes: &[u8]) -> Vec<u16> {
    bytes.as_chunks::<2>().0.iter().map(|c| u16::from_le_bytes(*c)).collect()
}

/// Compares our displayed samples with the reference's, laid out the way the reference writes them.
fn compare_picture(ours: &DecodedCineForm, reference: &Reference<'_>) -> Result<(), String> {
    let w = ours.width;
    let h = ours.height;
    let mut differ = 0usize;
    let mut first = None;
    let mut check = |index: usize, ours: i32, theirs: i32| {
        if ours != theirs {
            differ += 1;
            first.get_or_insert((index, ours, theirs));
        }
    };
    let r = reference.samples;
    let row = reference.row;
    match reference.format {
        "YU64" => {
            let (y, cb, cr) = (&ours.planes[0], &ours.planes[1], &ours.planes[2]);
            for line in 0..h {
                for x in 0..w {
                    let at = line * row + x * 2;
                    check(at, i32::from(y[line * ours.y_stride + x]), unshift(r[at], 6, 10));
                    let c = if x % 2 == 0 { cr } else { cb };
                    check(at + 1, i32::from(c[line * ours.c_stride + x / 2]), unshift(r[at + 1], 6, 10));
                }
            }
        }
        "WP13" | "W13A" => {
            let comps = components(reference.format);
            for line in 0..h {
                for x in 0..w {
                    let at = line * row + x * comps;
                    let i = line * ours.y_stride + x;
                    // Our planes are G B R (A); the reference writes R G B (A).
                    for (k, plane) in [2, 0, 1].into_iter().enumerate() {
                        check(at + k, i32::from(ours.planes[plane][i]), signed13(r[at + k]));
                    }
                    if comps == 4 {
                        check(at + 3, i32::from(ours.planes[3][i]), alpha13(r[at + 3]));
                    }
                }
            }
        }
        "BYR2" => {
            let mosaic = &ours.planes[0];
            for line in 0..h {
                for x in 0..w {
                    let at = line * row + x;
                    check(at, i32::from(mosaic[line * ours.y_stride + x]), bayer16(r[at]));
                }
            }
        }
        other => return Err(format!("unknown reference format {other}")),
    }
    match first {
        None => Ok(()),
        Some((at, o, t)) => Err(format!("{differ} samples differ, first at sample {at}: ours {o}, reference {t}")),
    }
}

/// A reference sample of `bits` bits shifted up `shift`, clamped at 0xFFFF: the sample, or -1 when
/// the low bits are not zero (the reference holds more precision than the format).
fn unshift(v: u16, shift: u32, bits: u32) -> i32 {
    if v == 0xFFFF {
        return (1 << bits) - 1;
    }
    if v & ((1 << shift) - 1) != 0 {
        return -1;
    }
    i32::from(v >> shift)
}

/// A 13-bit colour sample (12 bits shifted up 1, clamped to 0..=8191).
fn signed13(v: u16) -> i32 {
    let s = i32::from(v as i16);
    if s == 8191 {
        return 4095;
    }
    if s & 1 != 0 {
        return -1;
    }
    s >> 1
}

/// A 13-bit alpha sample: the 12-bit result is the 13-bit one rounded down.
fn alpha13(v: u16) -> i32 {
    i32::from(v as i16 >> 1)
}

/// A Bayer mosaic sample: the 16-bit sum the 12-bit one is shifted down from (its low bits are
/// set only where a coded channel saturated).
fn bayer16(v: u16) -> i32 {
    i32::from(v >> 4)
}

const FORMATS: [&str; 4] = ["YU64", "WP13", "W13A", "BYR2"];

#[test]
#[ignore = "needs DOVO_TEST_MEDIA"]
fn cineform_reference_clips() {
    let folder = conformance::media().join("cineform");
    let mut clips: Vec<_> = std::fs::read_dir(&folder)
        .unwrap_or_else(|_| panic!("media folder {} missing", folder.display()))
        .filter_map(|e| e.ok())
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "mov"))
        .collect();
    clips.sort();
    assert!(!clips.is_empty(), "no clips in {}", folder.display());
    let failures: Vec<String> = clips
        .iter()
        .filter_map(|clip| {
            check_clip(clip).err().map(|p| format!("{}: {p}", clip.file_name().unwrap().to_string_lossy()))
        })
        .collect();
    assert!(
        failures.is_empty(),
        "{} of {} clips differ from the reference:\n{}",
        failures.len(),
        clips.len(),
        failures.join("\n")
    );
    eprintln!("{} clips exact", clips.len());
}

fn check_clip(clip: &std::path::Path) -> Result<(), String> {
    let (format, bytes) = FORMATS
        .iter()
        .find_map(|f| std::fs::read(clip.with_extension(f)).ok().map(|b| (*f, b)))
        .ok_or("no reference")?;
    let reference = le16(&bytes);
    let mut reader = conformance::open_reader(clip);
    let track = reader.tracks().iter().find(|t| t.kind == TrackKind::Video).cloned().ok_or("no video track")?;
    let mut packets = Vec::new();
    while let Some(packet) = reader.next_packet() {
        if packet.track == track.number {
            packets.push(packet.data);
        }
    }
    if packets.is_empty() || !reference.len().is_multiple_of(packets.len()) {
        return Err(format!("{} pictures for {} reference samples", packets.len(), reference.len()));
    }
    let frame = reference.len() / packets.len();
    let mut engine = CineFormEngine::new();
    for (index, packet) in packets.iter().enumerate() {
        let picture = engine
            .decode_packet(packet, FieldOrder::TopFirst)
            .ok_or_else(|| format!("picture {index} not decoded"))?;
        if (picture.format == EncodedFormat::Bayer) != (format == "BYR2") {
            return Err(format!("picture {index}: {format} reference for {:?}", picture.format));
        }
        // The reference writes all coded rows of two-frame groups; the displayed rows are compared.
        let row = picture.width * components(format);
        if !frame.is_multiple_of(row) || frame / row < picture.height {
            return Err(format!(
                "picture {index} is {}x{}; the reference's have {frame} samples",
                picture.width, picture.height
            ));
        }
        let samples = &reference[index * frame..(index + 1) * frame];
        compare_picture(&picture, &Reference { format, samples, row })
            .map_err(|p| format!("picture {index} ({}x{}): {p}", picture.width, picture.height))?;
    }
    Ok(())
}
