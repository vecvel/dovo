use crate::kernels::{dovo_vc1_loop_filter_edge, dovo_vc1_overlap_h, dovo_vc1_overlap_v};

pub struct Vc1Filters;

impl Vc1Filters {
    #[inline]
    pub unsafe fn overlap_vertical_edge(
        p: *mut i16,
        stride: usize,
        rows: usize,
        start_odd: bool,
    ) {
        unsafe {
            dovo_vc1_overlap_v(
                p,
                stride as isize,
                rows as i32,
                if start_odd { 1 } else { 0 },
            );
        }
    }

    #[inline]
    pub unsafe fn overlap_horizontal_edge(p: *mut i16, stride: usize, columns: usize) {
        unsafe {
            dovo_vc1_overlap_h(p, stride as isize, columns as i32);
        }
    }

    #[inline]
    pub unsafe fn filter_edge(p: *mut u8, along: isize, across: isize, length: usize, pq: i32) {
        unsafe {
            dovo_vc1_loop_filter_edge(p, along, across, length as i32, pq);
        }
    }
}
