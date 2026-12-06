//! The player takes every decoder's `f32` output; for the lossless codecs that also compute
//! integer PCM, this proves the two carry the same samples: each `f32` is its integer over full
//! scale, exactly, and turns back into that integer. A 24-bit (or narrower) integer always fits a
//! `f32`'s 24-bit significand, so for those streams the float path is bit-exact; a wider stream
//! would not be, and this would catch it.
//!
//! Every lossless file in the test media (`DOVO_TEST_MEDIA`, skipped when unset) is decoded twice,
//! once through each output, from the same packets.
use std::path::{Path, PathBuf};
use std::sync::Arc;

use dovo_base::io::FileSource;
use super::reftest::container_for;
use crate::containers;
use crate::types::{Container, TrackKind};

/// Extensions that may hold a lossless stream with integer output.
const EXTENSIONS: &[&str] = &[
    "thd", "mlp", "dts", "dtshd", "cpt", "wv", "ape", "tta", "wma", "mka", "mkv", "m2ts", "ts",
    "mp4", "m4a", "wav",
];

/// Packets compared per file (enough to cross every frame type; keeps the run short).
const MAX_PACKETS: usize = 4000;

fn files(root: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
            if path.is_dir() {
                if !matches!(name, "tools" | "refs" | "seeds") {
                    stack.push(path);
                }
                continue;
            }
            let ext = path
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            let small = entry
                .metadata()
                .map(|m| m.len() <= 400 * 1024 * 1024)
                .unwrap_or(false);
            if EXTENSIONS.contains(&ext.as_str()) && small {
                out.push(path);
            }
        }
    }
    out.sort();
    out
}

/// The first audio track's packets, when its decoder has integer output; with that output's width.
fn lossless_packets(path: &Path) -> Option<(crate::types::Track, u32, Vec<Vec<u8>>)> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let mut reader = containers::open(Arc::new(FileSource::open(path)?), container_for(&ext), &ext)
        .or_else(|| {
            containers::open(
                Arc::new(FileSource::open(path)?),
                Container::Elementary,
                &ext,
            )
        })?;
    let track = reader
        .tracks()
        .iter()
        .find(|t| t.kind == TrackKind::Audio)
        .cloned()?;
    let bits = super::open(&track)?.integer_bits()?;
    let mut packets = Vec::new();
    while let Some(p) = reader.next_packet() {
        if p.format.is_some() {
            // A mid-stream format change opens a new decoder; compare up to it.
            break;
        }
        if p.track == track.number {
            packets.push(p.data);
            if packets.len() >= MAX_PACKETS {
                break;
            }
        }
    }
    Some((track, bits, packets))
}

#[test]
fn every_lossless_float_output_is_its_integer_output_exactly() {
    let Some(root) = std::env::var_os("DOVO_TEST_MEDIA").map(PathBuf::from) else {
        return;
    };
    let mut checked = Vec::new();
    let mut failures = Vec::new();
    for path in files(&root) {
        let Some((track, bits, packets)) = lossless_packets(&path) else {
            continue;
        };
        let name = path
            .strip_prefix(&root)
            .unwrap_or(&path)
            .display()
            .to_string();
        let (mut floats, mut ints) = (super::open(&track).unwrap(), super::open(&track).unwrap());
        let scale = 1.0f64 / (1u64 << (bits - 1)) as f64;
        let (mut samples, mut differ) = (0usize, 0usize);
        let mut first = None;
        let mut compare = |f: Option<&[f32]>, i: Option<&[i32]>, samples: &mut usize| {
            let (f, i) = (f.unwrap_or(&[]), i.unwrap_or(&[]));
            if f.len() != i.len() {
                first.get_or_insert(format!(
                    "{} float samples against {} integer samples",
                    f.len(),
                    i.len()
                ));
                differ += f.len().max(i.len());
                return;
            }
            for (k, (&fv, &iv)) in f.iter().zip(i).enumerate() {
                // Exactly the integer over full scale, and back to the same integer.
                let exact =
                    fv as f64 == iv as f64 * scale && (fv as f64 / scale) as i64 == iv as i64;
                if !exact {
                    differ += 1;
                    first.get_or_insert(format!(
                        "sample {}: float {fv:e}, integer {iv}",
                        *samples + k
                    ));
                }
            }
            *samples += f.len();
        };
        for data in &packets {
            let f = floats.decode(data).map(<[f32]>::to_vec);
            let i = ints.decode_i32(data).map(<[i32]>::to_vec);
            compare(f.as_deref(), i.as_deref(), &mut samples);
        }
        let f = floats.drain().map(<[f32]>::to_vec);
        let i = ints.drain_i32().map(<[i32]>::to_vec);
        compare(f.as_deref(), i.as_deref(), &mut samples);
        eprintln!(
            "{name}: {} {bits}-bit, {samples} samples, {differ} differ",
            track.codec_id
        );
        checked.push((name.clone(), bits, samples));
        if differ > 0 {
            failures.push(format!(
                "{name} ({}, {bits}-bit): {differ} samples differ, first {}",
                track.codec_id,
                first.unwrap_or_default()
            ));
        }
    }
    assert!(
        !checked.is_empty(),
        "no lossless files with integer output found under {}",
        root.display()
    );
    assert!(
        failures.is_empty(),
        "the float output is not the integer output:\n{}",
        failures.join("\n")
    );
}
