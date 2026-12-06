//! Worker threads: ordered pipeline execution, rows of a picture on all cores, and monotonic
//! progress counters for VP8/VP9 row wavefronts.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex};

/// Number of logical CPU cores available to the decoders.
#[inline]
pub fn cores() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1)
}

/// Runs `body(job, thread)` for `job in 0..jobs` on up to `threads` threads, claiming jobs in
/// order. `thread` (`0..width`) identifies the worker so per-thread scratch never overlaps.
pub fn pipeline<F>(jobs: usize, threads: usize, body: F)
where
    F: Fn(usize, usize) + Sync,
{
    let width = threads.min(jobs).max(1);
    if width == 1 {
        for j in 0..jobs {
            body(j, 0);
        }
        return;
    }
    let next = AtomicUsize::new(0);
    let body_ref = &body;
    let next_ref = &next;
    std::thread::scope(|scope| {
        for thread in 1..width {
            scope.spawn(move || {
                loop {
                    let job = next_ref.fetch_add(1, Ordering::Relaxed);
                    if job >= jobs {
                        break;
                    }
                    body_ref(job, thread);
                }
            });
        }
        loop {
            let job = next_ref.fetch_add(1, Ordering::Relaxed);
            if job >= jobs {
                break;
            }
            body_ref(job, 0);
        }
    });
}

/// Pictures from this many pixels on are worked on all cores.
pub const PARALLEL_PIXELS: usize = 1 << 18;

/// Threads for a job over `pixels` pixels in `rows` rows.
pub fn threads_for(pixels: usize, rows: usize) -> usize {
    if pixels < PARALLEL_PIXELS { 1 } else { cores().min(rows).max(1) }
}

/// Calls `f(y, row)` for each `stride`-sample row of `out` (the last may be shorter but holds
/// `width` samples), on all cores in bands when there are `pixels` or more.
pub fn rows_mut<T: Send>(out: &mut [T], stride: usize, height: usize, pixels: usize, f: impl Fn(usize, &mut [T]) + Sync) {
    if stride == 0 || height == 0 {
        return;
    }
    let threads = threads_for(pixels, height);
    let band = height.div_ceil(threads);
    if threads <= 1 {
        for (y, row) in out.chunks_mut(stride).take(height).enumerate() {
            f(y, row);
        }
        return;
    }
    std::thread::scope(|scope| {
        for (i, rows) in out.chunks_mut(band * stride).enumerate() {
            let f = &f;
            scope.spawn(move || {
                for (y, row) in rows.chunks_mut(stride).enumerate() {
                    if i * band + y < height {
                        f(i * band + y, row);
                    }
                }
            });
        }
    });
}

/// Monotonic progress counters (blocks done per row and stage) that jobs publish and wait on.
///
/// Counters are atomics, so publishing is a store and a wait whose counter is already far enough
/// is a load. A waiter spins briefly (the block it needs is usually microseconds away), then
/// sleeps after noting the smallest value a sleeper on that counter needs; a publisher takes the
/// lock and wakes sleepers only when it reaches that value, so a busy stage doesn't pay for a
/// wake-up on every block.
pub struct VpxProgress {
    values: Box<[AtomicUsize]>,
    /// Per counter, the smallest value a sleeper waits for (`usize::MAX`: none).
    wanted: Box<[AtomicUsize]>,
    lock: Mutex<()>,
    cond: Condvar,
}

/// Spins before a waiter sleeps.
const SPINS: u32 = 512;

fn counters(count: usize, value: usize) -> Box<[AtomicUsize]> {
    (0..count).map(|_| AtomicUsize::new(value)).collect()
}

impl VpxProgress {
    pub fn new(count: usize) -> Self {
        let count = count.max(1);
        Self {
            values: counters(count, 0),
            wanted: counters(count, usize::MAX),
            lock: Mutex::new(()),
            cond: Condvar::new(),
        }
    }

    /// Resets `count` counters to zero.
    pub fn reset(&mut self, count: usize) {
        if self.values.len() < count {
            self.values = counters(count, 0);
            self.wanted = counters(count, usize::MAX);
        }
        for (v, w) in self.values[..count]
            .iter_mut()
            .zip(&mut self.wanted[..count])
        {
            *v.get_mut() = 0;
            *w.get_mut() = usize::MAX;
        }
    }

    /// Blocks until counter `index` reaches at least `value`.
    #[inline]
    pub fn wait(&self, index: usize, at_least: usize) {
        let value = &self.values[index];
        if value.load(Ordering::Acquire) >= at_least {
            return;
        }
        self.wait_slow(index, at_least);
    }

    #[cold]
    fn wait_slow(&self, index: usize, at_least: usize) {
        let value = &self.values[index];
        for _ in 0..SPINS {
            std::hint::spin_loop();
            if value.load(Ordering::Acquire) >= at_least {
                return;
            }
        }
        // Noting the need before checking pairs with `publish` storing before it reads the
        // need: either the publisher sees it and wakes this sleeper, or this check sees the value.
        let mut guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            self.wanted[index].fetch_min(at_least, Ordering::SeqCst);
            if value.load(Ordering::SeqCst) >= at_least {
                return;
            }
            guard = self.cond.wait(guard).unwrap_or_else(|e| e.into_inner());
        }
    }

    /// Sets counter `index` to `value` and wakes the sleepers it satisfies.
    #[inline]
    pub fn publish(&self, index: usize, value: usize) {
        self.values[index].store(value, Ordering::SeqCst);
        if self.wanted[index].load(Ordering::SeqCst) <= value {
            self.wake(index);
        }
    }

    #[cold]
    fn wake(&self, index: usize) {
        // Sleepers on this counter that need more note it again when they wake.
        let guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        self.wanted[index].store(usize::MAX, Ordering::SeqCst);
        drop(guard);
        self.cond.notify_all();
    }
}
