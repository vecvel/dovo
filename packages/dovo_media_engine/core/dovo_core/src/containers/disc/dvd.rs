//! Unencrypted DVD-Video disc reader (`VIDEO_TS`), with CSS scrambling refusal.

use std::collections::BTreeMap;
use std::sync::Arc;

use crate::containers::mpeg_ps::MpegPsReader;
use crate::io::{ByteSource, Source};

use super::fs::{ConcatSource, DiscEntry, DiscError, DiscLocation, read_small, resolve_ci};

pub struct DvdDiscReader;

impl DvdDiscReader {
    pub fn open(location: &DiscLocation) -> Result<MpegPsReader, DiscError> {
        let files = location.files.as_ref();
        let folder = resolve_ci(files, "VIDEO_TS").ok_or(DiscError::NoTitle)?;
        let entries = files.entries(&folder).ok_or(DiscError::NoTitle)?;
        let mut sets: BTreeMap<i64, Vec<(i64, DiscEntry)>> = BTreeMap::new();
        for e in entries {
            if e.is_directory {
                continue;
            }
            let name = e.name.to_ascii_uppercase();
            if !name.starts_with("VTS_") || !name.ends_with(".VOB") || name.len() != 12 {
                continue;
            }
            let Ok(set) = name[4..6].parse::<i64>() else { continue };
            let Ok(part) = name[7..8].parse::<i64>() else { continue };
            if part < 1 {
                continue;
            }
            sets.entry(set).or_default().push((part, e));
        }
        let (main_set, mut main_parts) = sets
            .into_iter()
            .max_by(|(ka, va), (kb, vb)| {
                let sa: i64 = va.iter().map(|(_, e)| e.size).sum();
                let sb: i64 = vb.iter().map(|(_, e)| e.size).sum();
                sa.cmp(&sb).then_with(|| kb.cmp(ka))
            })
            .ok_or(DiscError::NoTitle)?;
        main_parts.sort_by_key(|(part, _)| *part);
        let parts: Vec<Source> = main_parts.into_iter().filter_map(|(_, e)| files.open(&format!("{folder}/{}", e.name))).collect();
        if parts.is_empty() {
            return Err(DiscError::NoTitle);
        }
        let source: Source = if parts.len() == 1 { parts.into_iter().next().unwrap() } else { Arc::new(ConcatSource::new(parts)) };
        if Self::scrambled(source.as_ref()) {
            return Err(DiscError::Encrypted);
        }
        let mut reader = MpegPsReader::open(source).ok_or(DiscError::NoTitle)?;
        let stem = format!("VTS_{main_set:02}_0");
        if let Some(ifo) = read_small(files, &format!("{folder}/{stem}.IFO")).or_else(|| read_small(files, &format!("{folder}/{stem}.BUP"))) {
            if let Some(palette) = MpegPsReader::disc_palette_ifo(&ifo) {
                reader.use_disc_palette(&palette);
            }
        }
        Ok(reader)
    }

    pub fn scrambled(source: &dyn ByteSource) -> bool {
        let pack = 2048i64;
        let size = source.size();
        let mut scrambled = 0;
        let mut checked = 0;
        for fraction in [0.0f64, 0.3, 0.6] {
            let first = ((size / pack) as f64 * fraction) as i64 * pack;
            let count = (pack * 64).min(size - first);
            if count <= 0 {
                continue;
            }
            let Some(b) = source.read(first, count as usize) else { continue };
            let mut at = 0usize;
            while at + pack as usize <= b.len() {
                if b[at] == 0 && b[at + 1] == 0 && b[at + 2] == 1 && b[at + 3] == 0xBA && b[at + 4] >> 6 == 1 {
                    let pes = at + 14 + (b[at + 13] & 7) as usize;
                    if pes + 7 < at + pack as usize && b[pes] == 0 && b[pes + 1] == 0 && b[pes + 2] == 1 {
                        let id = b[pes + 3];
                        if id == 0xBD || (0xC0..=0xEF).contains(&id) {
                            checked += 1;
                            if (b[pes + 6] >> 4) & 3 != 0 {
                                scrambled += 1;
                            }
                        }
                    }
                }
                at += pack as usize;
            }
        }
        checked > 0 && scrambled * 4 >= checked
    }
}
