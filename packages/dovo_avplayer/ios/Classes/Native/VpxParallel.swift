// OWNER: NAT-06
//
// The two kinds of parallelism the VP8/VP9 decoders use on GCD's worker threads:
//
// - `forEach`: independent jobs (VP9 tile columns, picture planes, output rows).
// - `wavefront`: rows of blocks where block (r, c) may start once row r - 1 has finished block
//   c + lag (loop filters and VP8 reconstruction, whose edges reach into the row above and the
//   block to the upper right). Rows are claimed in order, so the oldest unfinished row is always
//   running and the scheme cannot deadlock however many threads GCD provides.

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

  /// Runs `body(row, col)` over a rows x cols grid. Block (r, c) starts only after (r - 1, c + lag)
  /// (clamped to the last column) has finished; blocks of a row run left to right. With
  /// `exclusiveRows` n > 1, row r also waits for row r - n to finish entirely (rows that share a
  /// sequential resource, like a VP8 token partition).
  static func wavefront(rows: Int, cols: Int, lag: Int, exclusiveRows: Int = 0, _ body: (Int, Int) -> Void) {
    guard rows > 0, cols > 0 else { return }
    let workers = min(cores, rows)
    if workers == 1 {
      for r in 0..<rows { for c in 0..<cols { body(r, c) } }
      return
    }
    let sync = WavefrontSync(rows: rows)
    DispatchQueue.concurrentPerform(iterations: workers) { _ in
      while let r = sync.claimRow() {
        if exclusiveRows > 1 && r >= exclusiveRows { sync.wait(row: r - exclusiveRows, done: cols) }
        for c in 0..<cols {
          if r > 0 { sync.wait(row: r - 1, done: min(c + lag + 1, cols)) }
          body(r, c)
          sync.publish(row: r, done: c + 1)
        }
      }
    }
  }
}

/// Progress of each row of a wavefront.
private final class WavefrontSync {
  private let condition = NSCondition()
  private var done: [Int]
  private var nextRow = 0
  private let rows: Int

  init(rows: Int) {
    self.rows = rows
    done = Array(repeating: 0, count: rows)
  }

  func claimRow() -> Int? {
    condition.lock()
    defer { condition.unlock() }
    guard nextRow < rows else { return nil }
    nextRow += 1
    return nextRow - 1
  }

  func wait(row: Int, done needed: Int) {
    condition.lock()
    while done[row] < needed { condition.wait() }
    condition.unlock()
  }

  func publish(row: Int, done value: Int) {
    condition.lock()
    done[row] = value
    condition.broadcast()
    condition.unlock()
  }
}
