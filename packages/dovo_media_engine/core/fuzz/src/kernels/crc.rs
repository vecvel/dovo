//! `kernel_crc32`: the CRC-32 kernel (reflected 0x04C11DB7, as zip and PNG use it) against the
//! bit-at-a-time definition, over any bytes, any starting value and any split into calls.

use super::{same, Input};

unsafe extern "C" {
    fn dovo_crc32(crc: u32, data: *const u8, length: usize) -> u32;
}

fn crc32_bitwise(crc: u32, data: &[u8]) -> u32 {
    let mut c = !crc;
    for &b in data {
        c ^= b as u32;
        for _ in 0..8 {
            c = if c & 1 != 0 { (c >> 1) ^ 0xEDB8_8320 } else { c >> 1 };
        }
    }
    !c
}

pub fn check(input: &mut Input) {
    let mut crc = if input.bool() { 0 } else { input.u32() };
    let mut twin = crc;
    for _ in 0..input.range(1, 4) {
        let len = input.range(0, 300) as usize;
        // Its own allocation, so a read past the end is caught.
        let data: Vec<u8> = (0..len).map(|_| input.u8()).collect();
        crc = unsafe { dovo_crc32(crc, data.as_ptr(), data.len()) };
        twin = crc32_bitwise(twin, &data);
        same("crc32", &[crc], &[twin]);
    }
}
