//! Per-plan lookup caches: tables of 16-bit values filled on first use. They hold atomics, so a
//! plan can be shared between threads; each value is a pure function of its index, so whichever
//! thread fills a slot writes the same value and the output never depends on the threads.

use std::sync::atomic::{AtomicU16, Ordering};

const UNKNOWN: u16 = u16::MAX;

pub(super) struct Memo(Box<[AtomicU16]>);

impl Memo {
    pub fn new(len: usize) -> Memo {
        Memo((0..len).map(|_| AtomicU16::new(UNKNOWN)).collect())
    }

    /// The value at `i`, computed by `f` the first time (values must be below `u16::MAX`;
    /// indexes past the table are computed every time).
    #[inline]
    pub fn get(&self, i: usize, f: impl FnOnce() -> u16) -> u16 {
        let Some(slot) = self.0.get(i) else { return f() };
        let v = slot.load(Ordering::Relaxed);
        if v != UNKNOWN {
            return v;
        }
        let v = f();
        if v != UNKNOWN {
            slot.store(v, Ordering::Relaxed);
        }
        v
    }
}

impl Clone for Memo {
    fn clone(&self) -> Memo {
        Memo::new(self.0.len())
    }
}

impl Default for Memo {
    fn default() -> Memo {
        Memo::new(0)
    }
}

impl std::fmt::Debug for Memo {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        write!(f, "Memo({})", self.0.len())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fills_once_and_passes_beyond() {
        let m = Memo::new(4);
        assert_eq!(m.get(2, || 7), 7);
        assert_eq!(m.get(2, || 9), 7);
        assert_eq!(m.get(10, || 5), 5);
        assert_eq!(m.get(1, || UNKNOWN), UNKNOWN);
        assert_eq!(m.get(1, || 3), 3);
    }
}
