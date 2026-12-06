//! UDF file system reader (ECMA-167 with the OSTA UDF 1.02 / 2.50 / 2.60 profile).

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use dovo_base::io::{self, ByteSource, MemorySource, Source};

use super::fs::{DiscEntry, DiscFileSystem, Extent, ExtentSource, resolve_ci};

#[inline]
fn u16le(d: &[u8], i: usize) -> Option<u16> {
    (i + 2 <= d.len()).then(|| io::u16_le(d, i))
}

#[inline]
fn u32le(d: &[u8], i: usize) -> Option<u32> {
    (i + 4 <= d.len()).then(|| io::u32_le(d, i))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Address {
    block: i64,
    partition: usize,
}

#[derive(Clone)]
enum Partition {
    Physical { start: i64 },
    Metadata { physical: usize, file: Vec<Extent>, size: i64 },
}

#[derive(Clone)]
struct Entry {
    is_directory: bool,
    size: i64,
    extents: Vec<Extent>,
    embedded: Option<Vec<u8>>,
}

#[derive(Clone)]
struct Node {
    name: String,
    is_directory: bool,
    icb: Address,
}

struct LogicalVolume {
    block_size: i64,
    file_set: Address,
    maps: Vec<Vec<u8>>,
    partition_starts: BTreeMap<usize, i64>,
}

const SECTOR: i64 = 2048;

type DirCache = BTreeMap<String, Vec<(Node, DiscEntry)>>;
type EntryCache = BTreeMap<String, Option<Entry>>;

pub struct DiscUdf {
    total_bytes: i64,
    source: Source,
    block_size: i64,
    partitions: Vec<Partition>,
    root_icb: Address,
    state: Mutex<(DirCache, EntryCache)>,
}

impl DiscUdf {
    pub fn open(source: Source) -> Option<DiscUdf> {
        let total_bytes = source.size();
        let lvd = Self::read_volume(source.as_ref())?;
        let block_size = lvd.block_size;
        if block_size != SECTOR {
            return None;
        }
        let mut udf = DiscUdf {
            total_bytes,
            source,
            block_size,
            partitions: Vec::new(),
            root_icb: Address { block: 0, partition: 0 },
            state: Mutex::new((BTreeMap::new(), BTreeMap::new())),
        };
        let maps = udf.build_partitions(&lvd)?;
        udf.partitions = maps;
        let fsd = udf.read_tagged(lvd.file_set, 256)?;
        if fsd.len() < 416 {
            return None;
        }
        let root = Self::long_ad(&fsd, 400)?;
        udf.root_icb = root.1;
        Some(udf)
    }

    fn read_volume(source: &dyn dovo_base::io::ByteSource) -> Option<LogicalVolume> {
        let sectors = source.size() / SECTOR;
        for anchor in [256i64, sectors - 1, sectors - 257] {
            if anchor <= 0 || anchor >= sectors {
                continue;
            }
            let Some(avdp) = Self::sector_data(source, anchor) else { continue };
            if !Self::tag_ok(&avdp, 2, Some(anchor)) {
                continue;
            }
            let main_len = u32le(&avdp, 16)? as i64;
            let main_loc = u32le(&avdp, 20)? as i64;
            let res_len = u32le(&avdp, 24)? as i64;
            let res_loc = u32le(&avdp, 28)? as i64;
            for (loc, len) in [(main_loc, main_len), (res_loc, res_len)] {
                if let Some(lv) = Self::read_sequence(source, loc, len) {
                    return Some(lv);
                }
            }
        }
        None
    }

    fn read_sequence(source: &dyn dovo_base::io::ByteSource, start: i64, length: i64) -> Option<LogicalVolume> {
        let mut starts = BTreeMap::new();
        let mut lvd: Option<Vec<u8>> = None;
        let mut at = start;
        let mut end = start + (length / SECTOR).max(1);
        let mut hops = 0;
        while at < end && at < start + 4096 {
            let Some(d) = Self::sector_data(source, at) else { break };
            let id = u16le(&d, 0)? as usize;
            if !Self::tag_ok(&d, id as u16, Some(at)) {
                break;
            }
            match id {
                3 => {
                    hops += 1;
                    if hops >= 8 {
                        return None;
                    }
                    at = u32le(&d, 24)? as i64;
                    end = at + (u32le(&d, 20)? as i64 / SECTOR).max(1);
                    continue;
                }
                5 => {
                    starts.insert(u16le(&d, 22)? as usize, u32le(&d, 188)? as i64);
                }
                6 => lvd = Some(d),
                8 => {
                    at = end;
                    continue;
                }
                _ => {}
            }
            at += 1;
        }
        let lvd = lvd?;
        if lvd.len() < 440 {
            return None;
        }
        let table_length = u32le(&lvd, 264)? as usize;
        let map_count = u32le(&lvd, 268)? as usize;
        let file_set = Self::long_ad(&lvd, 248)?;
        let mut maps = Vec::new();
        let mut i = 440usize;
        let table_end = lvd.len().min(440 + table_length);
        while maps.len() < map_count && i + 2 <= table_end {
            let len = lvd[i + 1] as usize;
            if len < 6 || i + len > table_end {
                break;
            }
            maps.push(lvd[i..i + len].to_vec());
            i += len;
        }
        if maps.is_empty() {
            return None;
        }
        Some(LogicalVolume {
            block_size: u32le(&lvd, 212)? as i64,
            file_set: file_set.1,
            maps,
            partition_starts: starts,
        })
    }

    fn build_partitions(&mut self, lv: &LogicalVolume) -> Option<Vec<Partition>> {
        let mut made: Vec<Option<Partition>> = vec![None; lv.maps.len()];
        let mut physical_by_number: BTreeMap<usize, usize> = BTreeMap::new();
        for (index, m) in lv.maps.iter().enumerate() {
            match m[0] {
                1 if m.len() >= 6 => {
                    let num = u16le(m, 4)? as usize;
                    let start = *lv.partition_starts.get(&num)?;
                    made[index] = Some(Partition::Physical { start });
                    physical_by_number.insert(num, index);
                }
                2 if m.len() >= 64 => {
                    let raw = &m[5..28];
                    let end = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
                    if raw[..end].starts_with(b"*UDF Sparable") {
                        let num = u16le(m, 38)? as usize;
                        let start = *lv.partition_starts.get(&num)?;
                        made[index] = Some(Partition::Physical { start });
                        physical_by_number.insert(num, index);
                    }
                }
                _ => {}
            }
        }
        self.partitions = made.iter().map(|p| p.clone().unwrap_or(Partition::Physical { start: 0 })).collect();
        for (index, m) in lv.maps.iter().enumerate() {
            if m[0] == 2 && m.len() >= 64 {
                let raw = &m[5..28];
                let end = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
                if raw[..end].starts_with(b"*UDF Metadata") {
                    let number = u16le(m, 38)? as usize;
                    let physical = if let Some(&p) = physical_by_number.get(&number) {
                        p
                    } else {
                        let start = *lv.partition_starts.get(&number)?;
                        self.partitions.push(Partition::Physical { start });
                        self.partitions.len() - 1
                    };
                    let main = u32le(m, 40)? as i64;
                    let mirror = u32le(m, 44)? as i64;
                    let mut file: Option<Entry> = None;
                    for location in [main, mirror] {
                        if let Some(e) = self.read_entry(Address { block: location, partition: physical }, 0)
                            && e.embedded.is_none() {
                                file = Some(e);
                                break;
                            }
                    }
                    let file = file?;
                    let part = Partition::Metadata { physical, file: file.extents, size: file.size };
                    made[index] = Some(part.clone());
                    self.partitions[index] = part;
                } else if made[index].is_none() {
                    return None;
                }
            }
        }
        Some(self.partitions.clone())
    }

    fn sector_data(source: &dyn dovo_base::io::ByteSource, sector: i64) -> Option<Vec<u8>> {
        source.read(sector * SECTOR, SECTOR as usize)
    }

    fn tag_ok(d: &[u8], id: u16, location: Option<i64>) -> bool {
        if d.len() < 16 || u16le(d, 0) != Some(id) {
            return false;
        }
        let mut sum: u32 = 0;
        for (i, &b) in d[..16].iter().enumerate() {
            if i != 4 {
                sum += b as u32;
            }
        }
        if (sum & 0xFF) as u8 != d[4] {
            return false;
        }
        if let Some(loc) = location {
            return u32le(d, 12).map(|v| v as i64) == Some(loc);
        }
        true
    }

    fn image_extents(&self, a: Address, length: i64) -> Option<Vec<Extent>> {
        let p = self.partitions.get(a.partition)?;
        match p {
            Partition::Physical { start } => Some(vec![Extent { offset: Some((*start + a.block) * self.block_size), length }]),
            Partition::Metadata { file, .. } => {
                let mut out = Vec::new();
                let mut skip = a.block * self.block_size;
                let mut left = length;
                for e in file {
                    if left <= 0 {
                        break;
                    }
                    if skip >= e.length {
                        skip -= e.length;
                        continue;
                    }
                    let take = left.min(e.length - skip);
                    out.push(Extent { offset: e.offset.map(|o| o + skip), length: take });
                    left -= take;
                    skip = 0;
                }
                (left == 0).then_some(out)
            }
        }
    }

    fn read_partition(&self, a: Address, count: i64) -> Option<Vec<u8>> {
        let extents = self.image_extents(a, count)?;
        ExtentSource::new(self.source.clone(), extents, None).read(0, count as usize)
    }

    fn read_tagged(&self, a: Address, expect: u16) -> Option<Vec<u8>> {
        let d = self.read_partition(a, self.block_size)?;
        Self::tag_ok(&d, expect, Some(a.block)).then_some(d)
    }

    fn long_ad(d: &[u8], i: usize) -> Option<(i64, Address)> {
        if i + 16 > d.len() {
            return None;
        }
        Some((
            u32le(d, i)? as i64,
            Address { block: u32le(d, i + 4)? as i64, partition: u16le(d, i + 8)? as usize },
        ))
    }

    fn read_entry(&self, icb: Address, depth: usize) -> Option<Entry> {
        if depth >= 4 {
            return None;
        }
        let d = self.read_partition(icb, self.block_size)?;
        if d.len() < 176 {
            return None;
        }
        let id = u16le(&d, 0)?;
        if !Self::tag_ok(&d, id, Some(icb.block)) {
            return None;
        }
        if id == 259 {
            let next = Self::long_ad(&d, 36)?;
            return self.read_entry(next.1, depth + 1);
        }
        let extended = id == 266;
        if id != 261 && !extended {
            return None;
        }
        let file_type = d[27];
        let flags = u16le(&d, 34)?;
        let size = (u32le(&d, 56)? as i64) | ((u32le(&d, 60)? as i64) << 32);
        let ea_length = u32le(&d, if extended { 208 } else { 168 })? as usize;
        let ad_length = u32le(&d, if extended { 212 } else { 172 })? as usize;
        let ad_start = (if extended { 216 } else { 176 }) + ea_length;
        if ad_start + ad_length > d.len() {
            return None;
        }
        let area = d[ad_start..ad_start + ad_length].to_vec();
        let is_directory = file_type == 4;
        if flags & 7 == 3 {
            return Some(Entry {
                is_directory,
                size: size.min(area.len() as i64),
                extents: Vec::new(),
                embedded: Some(area),
            });
        }
        let extents = self.allocation(area, flags & 7, icb, is_directory)?;
        Some(Entry { is_directory, size, extents, embedded: None })
    }

    fn allocation(&self, mut area: Vec<u8>, ty: u16, icb: Address, is_directory: bool) -> Option<Vec<Extent>> {
        let step = match ty {
            0 => 8usize,
            1 => 16,
            2 => 20,
            _ => return None,
        };
        let mut out = Vec::new();
        let mut hops = 0;
        let mut i = 0usize;
        while i + step <= area.len() {
            let raw = u32le(&area, i)?;
            let length = (raw & 0x3FFF_FFFF) as i64;
            let kind = raw >> 30;
            let address = match ty {
                0 => self.short_ad_address(u32le(&area, i + 4)? as i64, length, icb, is_directory),
                1 => Address { block: u32le(&area, i + 4)? as i64, partition: u16le(&area, i + 8)? as usize },
                _ => Address { block: u32le(&area, i + 12)? as i64, partition: u16le(&area, i + 16)? as usize },
            };
            if length == 0 {
                break;
            }
            if kind == 3 {
                hops += 1;
                if hops >= 4096 {
                    return None;
                }
                let next = self.read_tagged(address, 258)?;
                let count = u32le(&next, 20)? as usize;
                if 24 + count > next.len() {
                    return None;
                }
                area = next[24..24 + count].to_vec();
                i = 0;
                continue;
            }
            if kind == 0 {
                let parts = self.image_extents(address, length)?;
                out.extend(parts);
            } else {
                out.push(Extent { offset: None, length });
            }
            i += step;
        }
        Some(out)
    }

    fn short_ad_address(&self, block: i64, length: i64, icb: Address, is_directory: bool) -> Address {
        if !is_directory
            && let Some(Partition::Metadata { physical, size, .. }) = self.partitions.get(icb.partition)
                && block * self.block_size + length > *size {
                    return Address { block, partition: *physical };
                }
        Address { block, partition: icb.partition }
    }

    fn data(&self, e: &Entry) -> Option<Vec<u8>> {
        if let Some(embedded) = &e.embedded {
            return Some(embedded.clone());
        }
        ExtentSource::new(self.source.clone(), e.extents.clone(), Some(e.size)).read(0, e.size as usize)
    }

    fn read_directory(&self, icb: Address) -> Option<Vec<Node>> {
        let entry = self.read_entry(icb, 0)?;
        if !entry.is_directory || entry.size >= (64 << 20) {
            return None;
        }
        let bytes = self.data(&entry)?;
        let mut nodes = Vec::new();
        let mut i = 0usize;
        while i + 38 <= bytes.len() {
            if u16le(&bytes, i) != Some(257) {
                break;
            }
            let characteristics = bytes[i + 18];
            let name_length = bytes[i + 19] as usize;
            let iu_length = u16le(&bytes, i + 36)? as usize;
            let total = (38 + iu_length + name_length + 3) & !3;
            if i + 38 + iu_length + name_length > bytes.len() {
                break;
            }
            let Some(ad) = Self::long_ad(&bytes, i + 20) else { break };
            let deleted = characteristics & 0x04 != 0;
            let parent = characteristics & 0x08 != 0;
            if !deleted && !parent && name_length > 0 {
                let start = i + 38 + iu_length;
                let name = Self::osta_name(&bytes[start..start + name_length]);
                if !name.is_empty() {
                    nodes.push(Node { name, is_directory: characteristics & 0x02 != 0, icb: ad.1 });
                }
            }
            i += total;
        }
        Some(nodes)
    }

    fn osta_name(b: &[u8]) -> String {
        let Some((&id, body)) = b.split_first() else { return String::new() };
        match id {
            8 | 254 => {
                let units: Vec<u16> = body.iter().map(|&c| c as u16).collect();
                String::from_utf16_lossy(&units)
            }
            16 | 255 => {
                let mut units = Vec::with_capacity(body.len() / 2);
                let mut j = 0;
                while j + 1 < body.len() {
                    units.push(((body[j] as u16) << 8) | body[j + 1] as u16);
                    j += 2;
                }
                String::from_utf16_lossy(&units)
            }
            _ => String::new(),
        }
    }

    fn listing(&self, path: &str) -> Option<Vec<(Node, DiscEntry)>> {
        if let Some(hit) = self.state.lock().ok()?.0.get(path).cloned() {
            return Some(hit);
        }
        let icb = if path.is_empty() {
            self.root_icb
        } else {
            let mut parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
            let last = parts.pop()?;
            let parent_path = parts.join("/");
            let parent = self.listing(&parent_path)?;
            let node = parent.into_iter().find(|(n, _)| n.name == last)?.0;
            if !node.is_directory {
                return None;
            }
            node.icb
        };
        let nodes = self.read_directory(icb)?;
        let mut made = Vec::with_capacity(nodes.len());
        for n in nodes {
            let size = if n.is_directory { 0 } else { self.file_entry(&n, path).map_or(0, |e| e.size) };
            let entry = DiscEntry { name: n.name.clone(), is_directory: n.is_directory, size };
            made.push((n, entry));
        }
        if let Ok(mut guard) = self.state.lock() {
            guard.0.insert(path.to_string(), made.clone());
        }
        Some(made)
    }

    fn file_entry(&self, n: &Node, directory: &str) -> Option<Entry> {
        let path = if directory.is_empty() { n.name.clone() } else { format!("{directory}/{}", n.name) };
        if let Some(hit) = self.state.lock().ok()?.1.get(&path).cloned() {
            return hit;
        }
        let e = self.read_entry(n.icb, 0);
        if let Ok(mut guard) = self.state.lock() {
            guard.1.insert(path, e.clone());
        }
        e
    }
}

impl DiscFileSystem for DiscUdf {
    fn entries(&self, directory: &str) -> Option<Vec<DiscEntry>> {
        Some(self.listing(directory)?.into_iter().map(|(_, e)| e).collect())
    }

    fn open(&self, path: &str) -> Option<Source> {
        let resolved = resolve_ci(self, path)?;
        let mut parts: Vec<&str> = resolved.split('/').filter(|p| !p.is_empty()).collect();
        let last = parts.pop()?;
        let directory = parts.join("/");
        let (node, _) = self.listing(&directory)?.into_iter().find(|(n, _)| n.name == last)?;
        let entry = self.file_entry(&node, &directory)?;
        if entry.is_directory {
            return None;
        }
        if let Some(embedded) = entry.embedded {
            return Some(Arc::new(MemorySource(Arc::from(embedded))));
        }
        let base = self.source.reopen().unwrap_or_else(|| self.source.clone());
        Some(Arc::new(ExtentSource::new(base, entry.extents, Some(entry.size))))
    }

    fn total_bytes(&self) -> i64 {
        self.total_bytes
    }
}
