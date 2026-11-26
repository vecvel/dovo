// OWNER: NAT-04
//
// Pieces the RealAudio speech decoders share (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia): a
// reader for bit fields packed from the least significant bit of each byte up (RealAudio 2.0 and
// Sipro frames), and the linear-prediction helpers of the CELP decoders.

import Foundation

/// Reads bit fields stored least significant bit first: a field's first bit is its lowest.
struct RealSpeechBits {
  private let bytes: [UInt8]
  private(set) var position = 0

  init(_ bytes: [UInt8]) { self.bytes = bytes }

  var bitsLeft: Int { bytes.count * 8 - position }

  /// [n] bits (up to 32); zeros past the end.
  mutating func read(_ n: Int) -> Int {
    var value = 0
    for k in 0..<n {
      let at = position + k
      let byte = at >> 3
      if byte < bytes.count, (bytes[byte] >> UInt8(at & 7)) & 1 != 0 { value |= 1 << k }
    }
    position += n
    return value
  }
}

enum RealSpeechFilters {
  /// All-pole synthesis: out[n] = in[n] − Σ a[i−1]·out[n−i], with [out] holding [order] samples of
  /// history before [start].
  static func synthesize(_ out: inout [Float], start: Int, coefficients a: [Float], input: [Float], count: Int,
                         order: Int) {
    for n in 0..<count {
      var v = input[n]
      for i in 1...order { v -= a[i - 1] * out[start + n - i] }
      out[start + n] = v
    }
  }
}
