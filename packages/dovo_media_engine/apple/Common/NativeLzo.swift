// OWNER: NAT-06
//
// LZO1X decompression (Matroska ContentCompAlgo 2). The stream is a sequence of instructions,
// each a literal run or a back-reference into what was already written; the low two bits of a
// back-reference's distance field say how many literals (0–3) follow it, and that count decides
// how the next small instruction byte (below 16) is read:
//
// - after a long literal run: a 3-byte copy from 2049 + d bytes back;
// - after 1–3 trailing literals: a 2-byte copy from 1 + d bytes back;
// - after none: a literal run of 3 + n bytes (n extended with zero bytes counting 255 each).
//
// Larger instruction bytes are copies of 3–8 bytes within 2 KB (≥ 64), copies within 16 KB
// (32–63) and copies within 48 KB (16–31; distance 0 there ends the stream). Every read and copy
// is checked, and the output is capped, so damaged input ends in nil.

import Foundation

enum NativeLzo {
  static func decompress(_ input: Data, limit: Int = 64 << 20) -> Data? {
    let src = [UInt8](input)
    var out: [UInt8] = []
    out.reserveCapacity(min(limit, src.count * 3))
    var ip = 0
    /// Literals that followed the last instruction (0–3, or 4 for a run of four or more).
    var state = 0

    func byte() -> Int? {
      guard ip < src.count else { return nil }
      defer { ip += 1 }
      return Int(src[ip])
    }
    /// A length extended by zero bytes (255 each) and a final non-zero byte.
    func extended(_ base: Int) -> Int? {
      var n = 0
      while ip < src.count, src[ip] == 0 {
        n += 255
        ip += 1
        guard n < limit else { return nil }
      }
      guard let last = byte() else { return nil }
      return n + base + last
    }
    func literals(_ n: Int) -> Bool {
      guard n >= 0, ip + n <= src.count, out.count + n <= limit else { return false }
      out.append(contentsOf: src[ip..<(ip + n)])
      ip += n
      return true
    }
    func copy(distance: Int, length: Int) -> Bool {
      guard distance >= 1, distance <= out.count, length >= 0, out.count + length <= limit else { return false }
      let start = out.count - distance
      // Byte by byte: a copy may overlap what it writes (a run).
      for k in 0..<length { out.append(out[start + k]) }
      return true
    }

    guard let first = byte() else { return nil }
    if first > 17 {
      guard literals(first - 17) else { return nil }
      state = first - 17 < 4 ? first - 17 : 4
    } else {
      ip = 0
    }
    while true {
      guard let t = byte() else { return nil }
      var trailing: Int
      if t >= 64 {
        guard let next = byte() else { return nil }
        guard copy(distance: 1 + ((t >> 2) & 7) + (next << 3), length: (t >> 5) + 1) else { return nil }
        trailing = t & 3
      } else if t >= 32 {
        var length = t & 31
        if length == 0 { guard let n = extended(31) else { return nil }; length = n }
        guard let lo = byte(), let hi = byte() else { return nil }
        let d = lo | hi << 8
        guard copy(distance: 1 + (d >> 2), length: length + 2) else { return nil }
        trailing = d & 3
      } else if t >= 16 {
        var length = t & 7
        if length == 0 { guard let n = extended(7) else { return nil }; length = n }
        guard let lo = byte(), let hi = byte() else { return nil }
        let d = lo | hi << 8
        let distance = ((t & 8) << 11) + (d >> 2)
        if distance == 0 { return Data(out) } // end of stream
        guard copy(distance: distance + 16384, length: length + 2) else { return nil }
        trailing = d & 3
      } else if state == 0 {
        // A literal run.
        var length = t
        if length == 0 { guard let n = extended(15) else { return nil }; length = n }
        guard literals(length + 3) else { return nil }
        state = 4
        continue
      } else {
        guard let next = byte() else { return nil }
        if state == 4 {
          guard copy(distance: 2049 + (t >> 2) + (next << 2), length: 3) else { return nil }
        } else {
          guard copy(distance: 1 + (t >> 2) + (next << 2), length: 2) else { return nil }
        }
        trailing = t & 3
      }
      guard literals(trailing) else { return nil }
      state = trailing
    }
  }
}
