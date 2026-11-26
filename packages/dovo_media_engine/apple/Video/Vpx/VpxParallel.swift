// OWNER: NAT-06
//
// The parallelism the VP8/VP9 decoders use on GCD's worker threads:
//
// - `forEach`: independent jobs (picture planes, output bands).
// - `pipeline`: an ordered list of dependent jobs (parse a row, reconstruct a row, loop-filter the
//   row above, ...). Jobs are claimed strictly in list order and a job may only wait, through a
//   `VpxProgress`, for jobs earlier in the list. The oldest unfinished job therefore never waits,
//   so the scheme cannot deadlock however many threads GCD actually provides, and on one thread it
//   degenerates to running the list in order.

import Foundation

enum VpxParallel {
  /// Logical cores available to the decoders.
  static let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)

  /// Runs `body(i)` for i in 0..<count, in parallel when worthwhile.
  static func forEach(_ count: Int, _ body: (Int) -> Void) {
    if count <= 1 || cores == 1 {
      for i in 0..<count { body(i) }
    } else {
      DispatchQueue.concurrentPerform(iterations: count, execute: body)
    }
  }

  /// Runs `body(job, thread)` for job in 0..<jobs on up to `threads` threads, claiming jobs in
  /// order. `thread` (0..<threads) identifies the claiming loop, for per-thread scratch: no two
  /// jobs with the same `thread` ever run at once.
  static func pipeline(jobs: Int, threads: Int, _ body: (_ job: Int, _ thread: Int) -> Void) {
    let width = max(1, min(threads, jobs))
    if width == 1 {
      for j in 0..<jobs { body(j, 0) }
      return
    }
    let counter = VpxJobCounter()
    DispatchQueue.concurrentPerform(iterations: width) { thread in
      while let job = counter.next(below: jobs) { body(job, thread) }
    }
  }
}

/// Hands out job indices in increasing order.
private final class VpxJobCounter {
  private let lock = NSLock()
  private var next = 0

  func next(below limit: Int) -> Int? {
    lock.lock()
    defer { lock.unlock() }
    guard next < limit else { return nil }
    next += 1
    return next - 1
  }
}

/// Monotonic progress counters (blocks done per row and stage) that jobs publish and wait on.
final class VpxProgress {
  private let condition = NSCondition()
  private var values: UnsafeMutablePointer<Int>
  private var capacity: Int
  private var waiters = 0

  init(count: Int = 64) {
    capacity = max(count, 1)
    values = .allocate(capacity: capacity)
    values.initialize(repeating: 0, count: capacity)
  }

  deinit { values.deallocate() }

  /// Makes `count` counters, all zero. Call only while no job runs.
  func reset(count: Int) {
    if count > capacity {
      values.deallocate()
      capacity = count
      values = .allocate(capacity: capacity)
    }
    values.initialize(repeating: 0, count: capacity)
  }

  /// Blocks until counter `index` reaches `value`.
  func wait(_ index: Int, atLeast value: Int) {
    condition.lock()
    while values[index] < value {
      waiters += 1
      condition.wait()
      waiters -= 1
    }
    condition.unlock()
  }

  /// Sets counter `index` to `value` (never lower than before) and wakes the waiters.
  func publish(_ index: Int, _ value: Int) {
    condition.lock()
    values[index] = value
    if waiters > 0 { condition.broadcast() }
    condition.unlock()
  }
}
