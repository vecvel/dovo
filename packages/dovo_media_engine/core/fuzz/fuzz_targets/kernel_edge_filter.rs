#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    dovo_core_fuzz::fuzz_kernel("kernel_edge_filter", data);
});
