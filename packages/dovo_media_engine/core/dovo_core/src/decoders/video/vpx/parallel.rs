//! Ordered pipeline execution and monotonic progress counters for VP8/VP9 row wavefronts.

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

/// Monotonic progress counters (blocks done per row and stage) that jobs publish and wait on.
pub struct VpxProgress {
    values: Mutex<Vec<usize>>,
    cond: Condvar,
}

impl VpxProgress {
    pub fn new(count: usize) -> Self {
        Self {
            values: Mutex::new(vec![0; count.max(1)]),
            cond: Condvar::new(),
        }
    }

    /// Resets `count` counters to zero. Call only while no job runs.
    pub fn reset(&self, count: usize) {
        let mut guard = self.values.lock().unwrap();
        if guard.len() < count {
            guard.resize(count, 0);
        }
        guard[..count].fill(0);
    }

    /// Blocks until counter `index` reaches at least `value`.
    #[inline]
    pub fn wait(&self, index: usize, at_least: usize) {
        let mut guard = self.values.lock().unwrap();
        while guard[index] < at_least {
            guard = self.cond.wait(guard).unwrap();
        }
    }

    /// Sets counter `index` to `value` and wakes any waiters.
    #[inline]
    pub fn publish(&self, index: usize, value: usize) {
        let mut guard = self.values.lock().unwrap();
        guard[index] = value;
        self.cond.notify_all();
    }
}
