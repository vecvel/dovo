// OWNER: NAT-09
//
// Inverse DCTs of the classic and pro video decoders (docs/v1.2/player/NATIVE_ENGINE.md, "Classic,
// pro and game video"): the 8×8 transform (DV, DNxHD/HR at 8 to 12 bits) and DV's 2-4-8 transform
// for blocks coded per field. Coefficients use the MPEG normalization (a DC of 8·v gives v), the
// transforms run separably in single precision from cosine tables (well inside IEEE 1180), and
// results are rounded to the nearest integer.

import Foundation

enum ClassicIdct {
  /// basis8[u * 8 + x] = C(u)/2 · cos((2x + 1)uπ/16), C(0) = 1/√2.
  private static let basis8: [Float] = (0..<64).map { i in
    let u = i / 8, x = i % 8
    let c = u == 0 ? 1 / Double(2).squareRoot() : 1
    return Float(c / 2 * cos(Double((2 * x + 1) * u) * Double.pi / 16))
  }

  /// basis4[k * 4 + n] = (1/(2√2)) · (k == 0 ? 1 : √2 · cos((2n + 1)kπ/8)): the field transform,
  /// scaled so a 2-4-8 block's DC lands where an 8×8 block's does.
  private static let basis4: [Float] = (0..<16).map { i in
    let k = i / 4, n = i % 4
    let c = k == 0 ? 1 : Double(2).squareRoot() * cos(Double((2 * n + 1) * k) * Double.pi / 8)
    return Float(c / (2 * Double(2).squareRoot()))
  }

  /// The 8×8 inverse transform of [block] (raster order) into [out], unclamped.
  static func inverse8x8(_ block: UnsafePointer<Int32>, _ out: UnsafeMutablePointer<Int32>) {
    withUnsafeTemporaryAllocation(of: Float.self, capacity: 64) { rowsBuffer in
    let rows = rowsBuffer.baseAddress!
    rows.initialize(repeating: 0, count: 64)
    basis8.withUnsafeBufferPointer { b in
      // Rows: horizontal frequencies to positions.
      for r in 0..<8 {
        var any = false
        for u in 0..<8 where block[r * 8 + u] != 0 { any = true; break }
        guard any else { continue }
        for x in 0..<8 {
          var s: Float = 0
          for u in 0..<8 { s += Float(block[r * 8 + u]) * b[u * 8 + x] }
          rows[r * 8 + x] = s
        }
      }
      // Columns.
      for x in 0..<8 {
        for y in 0..<8 {
          var s: Float = 0
          for v in 0..<8 { s += rows[v * 8 + x] * b[v * 8 + y] }
          out[y * 8 + x] = Int32((s).rounded())
        }
      }
    }
    }
  }

  /// The 2-4-8 inverse transform: rows 2k and 2k + 1 hold the sum and difference of the two
  /// fields' vertical frequency k; output lines alternate between the fields.
  static func inverse248(_ block: UnsafePointer<Int32>, _ out: UnsafeMutablePointer<Int32>) {
    withUnsafeTemporaryAllocation(of: Float.self, capacity: 64) { rowsBuffer in
    let rows = rowsBuffer.baseAddress!
    basis8.withUnsafeBufferPointer { b in
      for k in 0..<4 {
        for x in 0..<8 {
          var sum: Float = 0, difference: Float = 0
          for u in 0..<8 {
            let a = Float(block[2 * k * 8 + u]), d = Float(block[(2 * k + 1) * 8 + u])
            sum += (a + d) * b[u * 8 + x]
            difference += (a - d) * b[u * 8 + x]
          }
          rows[2 * k * 8 + x] = sum
          rows[(2 * k + 1) * 8 + x] = difference
        }
      }
    }
    basis4.withUnsafeBufferPointer { c in
      for field in 0..<2 {
        for x in 0..<8 {
          for n in 0..<4 {
            var s: Float = 0
            for k in 0..<4 { s += rows[(2 * k + field) * 8 + x] * c[k * 4 + n] }
            out[(2 * n + field) * 8 + x] = Int32(s.rounded())
          }
        }
      }
    }
    }
  }
}
