// OWNER: NAT-06
//
// Vector loads and stores of picture samples (8- or 16-bit) widened to 32-bit lanes, shared by
// the VP8 and VP9 prediction, reconstruction and output code. Loads are unaligned; every caller
// keeps them inside its plane, scratch row or border.

import Foundation

enum VpxSimd {
  @inline(__always)
  static func load4<P: VpxSample>(_ p: UnsafePointer<P>) -> SIMD4<Int32> {
    SIMD4<Int32>(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD4<P>.self))
  }

  @inline(__always)
  static func load8<P: VpxSample>(_ p: UnsafePointer<P>) -> SIMD8<Int32> {
    SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD8<P>.self))
  }

  @inline(__always)
  static func load16<P: VpxSample>(_ p: UnsafePointer<P>) -> SIMD16<Int32> {
    SIMD16<Int32>(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD16<P>.self))
  }

  /// Stores the lanes as samples (the caller has clamped them).
  @inline(__always)
  static func store4<P: VpxSample>(_ v: SIMD4<Int32>, _ p: UnsafeMutablePointer<P>) {
    UnsafeMutableRawPointer(p).storeBytes(of: SIMD4<P>(truncatingIfNeeded: v), as: SIMD4<P>.self)
  }

  @inline(__always)
  static func store8<P: VpxSample>(_ v: SIMD8<Int32>, _ p: UnsafeMutablePointer<P>) {
    UnsafeMutableRawPointer(p).storeBytes(of: SIMD8<P>(truncatingIfNeeded: v), as: SIMD8<P>.self)
  }

  @inline(__always)
  static func store16<P: VpxSample>(_ v: SIMD16<Int32>, _ p: UnsafeMutablePointer<P>) {
    UnsafeMutableRawPointer(p).storeBytes(of: SIMD16<P>(truncatingIfNeeded: v), as: SIMD16<P>.self)
  }

  /// Adds `value` to `count` samples (a multiple of 4), clamping to 0...maxValue.
  @inline(__always)
  static func addClamped<P: VpxSample>(_ row: UnsafeMutablePointer<P>, count: Int, value: Int32, maxValue: Int32) {
    var x = 0
    if count >= 8 {
      let add = SIMD8<Int32>(repeating: value), hi = SIMD8<Int32>(repeating: maxValue)
      while x < count {
        store8((load8(row + x) &+ add).clamped(lowerBound: .zero, upperBound: hi), row + x)
        x += 8
      }
    } else {
      let add = SIMD4<Int32>(repeating: value), hi = SIMD4<Int32>(repeating: maxValue)
      while x < count {
        store4((load4(row + x) &+ add).clamped(lowerBound: .zero, upperBound: hi), row + x)
        x += 4
      }
    }
  }

  /// `dst[k] = (a[k] + b[k] + 1) >> 1` for `count` samples (a multiple of 4).
  @inline(__always)
  static func average<P: VpxSample>(_ a: UnsafePointer<P>, _ b: UnsafePointer<P>, _ dst: UnsafeMutablePointer<P>, count: Int) {
    var x = 0
    let one8 = SIMD8<Int32>(repeating: 1), one4 = SIMD4<Int32>(repeating: 1)
    while x + 8 <= count {
      store8((load8(a + x) &+ load8(b + x) &+ one8) &>> 1, dst + x)
      x += 8
    }
    while x < count {
      store4((load4(a + x) &+ load4(b + x) &+ one4) &>> 1, dst + x)
      x += 4
    }
  }
}
