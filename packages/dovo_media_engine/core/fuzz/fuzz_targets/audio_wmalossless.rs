#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    dovo_core_fuzz::fuzz_decoder("audio_wmalossless", data);
});
