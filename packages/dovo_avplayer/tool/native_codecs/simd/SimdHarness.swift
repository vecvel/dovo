// Shared pieces of the SIMD kernel checks (`run.sh simd [name]`): a seeded random source, the
// equality check and the timer that prints a kernel's speed-up over its Swift reference. Each
// group (SimdVp9Checks.swift, SimdVc1Checks.swift, SimdAudioChecks.swift) registers its checks in
// `SimdHarness.groups`; a check returns false on the first mismatch and prints where it was.

import Foundation

struct SimdRandom {
  private var state: UInt64
  init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

  mutating func next() -> UInt64 {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return state
  }

  /// A value in lo...hi.
  mutating func int(_ lo: Int, _ hi: Int) -> Int { lo + Int(next() % UInt64(hi - lo + 1)) }
  mutating func bool() -> Bool { next() & 1 == 1 }
  /// A value in lo...hi, a third of the time one of the two ends (edge and saturation cases).
  mutating func edgy(_ lo: Int, _ hi: Int) -> Int {
    switch next() % 6 {
    case 0: return lo
    case 1: return hi
    default: return int(lo, hi)
    }
  }
}

struct SimdCheck {
  let name: String
  let run: () -> Bool
}

enum SimdHarness {
  static var groups: [[SimdCheck]] { [simdVp9Checks(), simdVc1Checks(), simdAudioChecks(), simdMpeg2Checks(), simdVideoDecoderChecks()] }

  /// Runs every check whose name contains `filter` (all when nil); returns whether all passed.
  static func runAll(filter: String?) -> Bool {
    var passed = 0, failed = 0
    for check in groups.joined() where filter == nil || check.name.contains(filter!) {
      if check.run() {
        passed += 1
      } else {
        failed += 1
        print("FAIL \(check.name)")
      }
    }
    print("simd: \(passed) passed, \(failed) failed")
    return failed == 0
  }

  /// Compares two buffers; prints the first difference.
  static func same<T: Equatable>(_ name: String, _ a: UnsafePointer<T>, _ b: UnsafePointer<T>, _ count: Int,
                                 _ context: @autoclosure () -> String = "") -> Bool {
    for i in 0..<count where a[i] != b[i] {
      print("  \(name): differs at \(i): kernel \(a[i]), reference \(b[i]) \(context())")
      return false
    }
    return true
  }

  /// Times `iterations` calls of the reference and the kernel and prints the speed-up.
  static func bench(_ name: String, iterations: Int, reference: () -> Void, kernel: () -> Void) {
    func time(_ body: () -> Void) -> Double {
      var best = Double.infinity
      for _ in 0..<3 {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { body() }
        best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start))
      }
      return best / Double(iterations)
    }
    let saved = NativeSimd.enabled
    let r = time(reference), k = time(kernel)
    NativeSimd.enabled = saved
    let ratio = r / max(k, 0.001)
    print(String(format: "  bench %-34@ reference %9.1f ns  kernel %9.1f ns  x%.2f", name as NSString, r, k, ratio))
  }
}
