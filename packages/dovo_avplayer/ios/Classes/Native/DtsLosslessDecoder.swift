// OWNER: NAT-05
//
// Dovo's own DTS-HD Master Audio lossless (XLL) decoder (docs/v1.2/player/NATIVE_ENGINE.md, step
// 3a), written from ETSI TS 102 114 V1.6.1 §8: the common header, channel set sub-headers and
// navigation table, Rice / hybrid Rice / linear residual codes, inverse fixed and adaptive
// prediction, pairwise channel decorrelation and the MSB/LSB assembly. It turns one XLL frame into
// integer channels at the source resolution; DtsDecoder adds the lossy core where a channel is
// coded as a residual and undoes embedded downmixes.
//
// Frequency band 0 is decoded (up to 96 kHz). Streams above 96 kHz carry their upper half in
// further bands; the standard lets a decoder play band 0 alone, at half the rate.

import Foundation

/// One channel set of a decoded XLL frame, before the core is added: the most significant parts of
/// its samples (after prediction and decorrelation) and the least significant parts beside them.
struct DtsLosslessChannelSet {
  /// Channel positions (Table 6-22 bits), one per channel, in channel order.
  var speakers: [Int]
  var msb: [[Int32]]
  var lsb: [[Int32]]
  /// Per channel: whether it is a residual over the lossy core (else the audio itself).
  var residual: [Bool]
  /// Per channel: the width of the least significant part, and its authoring adjustment.
  let lsbWidth: [Int]
  let lsbBits: [Int]
  let widthAdjust: [Int]
  let sampleRate: Int
  let pcmBits: Int
  let storageBits: Int
  let primary: Bool
  let hierarchical: Bool
  let downmixEmbedded: Bool
  /// Channels of the hierarchical sets before this one (the rows of its downmix matrix).
  let hierarchyOffset: Int
  /// Per row: the downmix scale and its inverse (Q15, Q16).
  var downmixScale: [Int32]
  var downmixInverse: [Int32]
  /// Row-major [row][channel]: for a non-primary set, coefficient × inverse scale (Q15).
  var downmixCoefficients: [Int32]

  /// The least significant parts joined to the most significant ones (§8.6.1), in place of [msb].
  mutating func assemble() {
    for c in 0..<msb.count where lsbWidth[c] > 0 {
      let shift = Int32(lsbWidth[c]), adjust = Int32(widthAdjust[c])
      if lsbBits[c] > 0 {
        for n in 0..<msb[c].count { msb[c][n] = (msb[c][n] &<< shift) &+ (lsb[c][n] &<< adjust) }
      } else {
        for n in 0..<msb[c].count { msb[c][n] = msb[c][n] &<< shift }
      }
    }
  }
}

final class DtsLosslessDecoder {
  static let sync: UInt32 = 0x41A2_9547

  private static let rates = [8000, 16000, 32000, 64000, 128000, 22050, 44100, 88200, 176400, 352800,
                              12000, 24000, 48000, 96000, 192000, 384000]

  /// LAR index → reflection coefficient (Q16), §8.5.4.
  private static let reflection: [Int32] = [
    0, 3070, 5110, 7140, 9156, 11154, 13132, 15085, 17010, 18904, 20764, 22588, 24373, 26117, 27818, 29474,
    31085, 32648, 34164, 35631, 37049, 38418, 39738, 41008, 42230, 43404, 44530, 45609, 46642, 47630, 48575,
    49477, 50337, 51157, 51937, 52681, 53387, 54059, 54697, 55302, 55876, 56421, 56937, 57426, 57888, 58326,
    58741, 59132, 59502, 59852, 60182, 60494, 60789, 61066, 61328, 61576, 61809, 62029, 62236, 62431, 62615,
    62788, 62951, 63105, 63250, 63386, 63514, 63635, 63749, 63855, 63956, 64051, 64140, 64224, 64302, 64376,
    64446, 64512, 64573, 64631, 64686, 64737, 64785, 64830, 64873, 64913, 64950, 64986, 65019, 65050, 65079,
    65107, 65133, 65157, 65180, 65202, 65222, 65241, 65259, 65275, 65291, 65306, 65320, 65333, 65345, 65357,
    65368, 65378, 65387, 65396, 65405, 65413, 65420, 65427, 65434, 65440, 65446, 65451, 65456, 65461, 65466,
    65470, 65474, 65478, 65481, 65485, 65488, 65491,
  ]

  /// One frequency band's coding parameters of a channel set (band 0 here).
  struct Band {
    var decorrelation = false
    var order: [Int] = []           // original channel order
    var pairCoefficients: [Int] = []
    var adaptiveOrder: [Int] = []
    var highestOrder = 0
    var fixedOrder: [Int] = []
    var reflectionIndexes: [[Int]] = []
    var lsbSize = 0
    var scalableLsbs: [Int] = []
    var widthAdjust: [Int] = []
  }

  struct ChannelSet {
    var channels = 0
    var residualMask = 0
    var bitResolution = 24
    var bitWidth = 24
    var sampleRate = 48000
    var skip = false
    var primary = true
    var hierarchical = true
    var downmixEmbedded = false
    var downmixType: Int?
    var hierarchyOffset = 0
    var downmixScale: [Int32] = []
    var downmixInverse: [Int32] = []
    var downmixCoefficients: [Int32] = []
    var mask = 0
    var bands = 1
    var abitBits = 5
    var band = Band()
  }

  /// Segment coding state carried to the next segment (`bUseSegStateCodeParm`).
  private struct Coding {
    var segmentType = 0
    var rice: [Bool] = []
    var auxBits: [Int] = []
    var abit0: [Int] = []
    var abit: [Int] = []
  }

  /// The frame at [offset] in [data] (its size bounded by [limit]), or nil when it is damaged.
  /// [oneToOne] is the asset's channel-to-speaker flag (true for every disc stream).
  func decode(_ data: Data, at offset: Int, limit: Int, oneToOne: Bool = true) -> (sets: [DtsLosslessChannelSet], size: Int)? {
    var b = NativeBits(data, offset: offset)
    guard b.read(32) == Self.sync else { return nil }
    let version = Int(b.read(4)) + 1
    guard version <= 1 else { return nil }
    let headerSize = Int(b.read(8)) + 1
    let frameSizeBits = Int(b.read(5)) + 1
    let frameSize = Int(b.read(frameSizeBits)) + 1
    guard frameSize <= limit else { return nil }
    let setCount = Int(b.read(4)) + 1
    let segments = 1 << Int(b.read(4))
    let segmentSamples = 1 << Int(b.read(4))
    let sizeBits = Int(b.read(5)) + 1
    let bandCrc = Int(b.read(2))
    let scalableLsbs = b.bit()
    let maskBits = Int(b.read(5)) + 1
    let fixedLsbWidth = scalableLsbs ? Int(b.read(4)) : 0
    b.seek(toBit: (offset + headerSize) * 8)

    // Channel set sub-headers.
    var sets: [ChannelSet] = []
    var hierarchyChannels = 0
    for _ in 0..<setCount {
      let start = b.position
      guard let set = parseChannelSet(&b, setCount: setCount, maskBits: maskBits, sizeBits: sizeBits,
                                      scalableLsbs: scalableLsbs, hierarchyOffset: hierarchyChannels,
                                      oneToOne: oneToOne) else { return nil }
      sets.append(set.set)
      if set.set.hierarchical { hierarchyChannels += set.set.channels }
      b.seek(toBit: start + set.size * 8)
    }
    // A downmixed set below another downmixed set: fold the upper set's scaling into its matrix.
    for k in stride(from: setCount - 1, to: 0, by: -1) where Self.isHierarchicalDownmix(sets[k]) {
      guard let o = (k + 1..<setCount).first(where: { sets[k].hierarchical && Self.isHierarchicalDownmix(sets[$0]) }) else { continue }
      Self.prescale(&sets[k], by: sets[o])
    }

    // Navigation index: band → segment → channel set sizes.
    let bandCount = sets.map(\.bands).max() ?? 1
    var sizes = [[[Int]]](repeating: [[Int]](repeating: [Int](repeating: 0, count: setCount), count: segments),
                          count: bandCount)
    for band in 0..<bandCount {
      for seg in 0..<segments {
        for k in 0..<setCount where sets[k].bands > band { sizes[band][seg][k] = Int(b.read(sizeBits)) + 1 }
      }
    }
    b.align()
    b.skip(16) // NAVI CRC
    var cursor = b.position / 8

    // Band 0: decode each segment of each channel set into frame-long buffers.
    let frameSamples = segments * segmentSamples
    var msb = sets.map { [[Int32]](repeating: [Int32](repeating: 0, count: frameSamples), count: $0.channels) }
    var lsb = sets.map { [[Int32]](repeating: [Int32](repeating: 0, count: frameSamples), count: $0.channels) }
    var coding = [Coding](repeating: Coding(), count: setCount)
    for seg in 0..<segments {
      for k in 0..<setCount {
        let size = sizes[0][seg][k]
        defer { cursor += size }
        guard !sets[k].skip, cursor + size <= offset + frameSize else { continue }
        var s = NativeBits(data, offset: cursor)
        guard decodeSegment(&s, set: sets[k], segment: seg, segmentSamples: segmentSamples, coding: &coding[k],
                            into: &msb[k]) else { return nil }
        let set = sets[k]
        if scalableLsbs, set.band.lsbSize > 0 {
          let crc = bandCrc >= 2 ? 2 : 0
          var l = NativeBits(data, offset: cursor + size - crc - set.band.lsbSize)
          for ch in 0..<set.channels where set.band.scalableLsbs[ch] > 0 {
            let bits = set.band.scalableLsbs[ch]
            for n in 0..<segmentSamples { lsb[k][ch][seg * segmentSamples + n] = Int32(bitPattern: l.read(bits)) }
          }
        }
      }
    }
    // Further bands are skipped (band 0 alone plays at half the rate).

    var out: [DtsLosslessChannelSet] = []
    for k in 0..<setCount where !sets[k].skip {
      let set = sets[k]
      var channels = msb[k]
      reconstruct(&channels, set: set)
      var speakers: [Int] = []
      for bit in 0..<maskBits where set.mask >> bit & 1 == 1 { speakers.append(1 << bit) }
      while speakers.count < set.channels { speakers.append(0) }
      let widths = (0..<set.channels).map { ch -> Int in
        let adjust = set.band.widthAdjust[ch], lsbs = set.band.scalableLsbs[ch]
        if fixedLsbWidth > 0 { return fixedLsbWidth }
        return lsbs > 0 && adjust > 0 ? lsbs + adjust - 1 : lsbs + adjust
      }
      out.append(DtsLosslessChannelSet(
        speakers: Array(speakers.prefix(set.channels)), msb: channels, lsb: lsb[k],
        residual: (0..<set.channels).map { set.residualMask >> $0 & 1 == 0 },
        lsbWidth: widths, lsbBits: set.band.scalableLsbs, widthAdjust: set.band.widthAdjust,
        sampleRate: set.sampleRate / max(1, set.bands), pcmBits: set.bitResolution, storageBits: set.bitWidth,
        primary: set.primary, hierarchical: set.hierarchical, downmixEmbedded: set.downmixEmbedded,
        hierarchyOffset: set.hierarchyOffset, downmixScale: set.downmixScale, downmixInverse: set.downmixInverse,
        downmixCoefficients: set.downmixCoefficients))
    }
    return (out, frameSize)
  }

  static func isHierarchicalDownmix(_ c: ChannelSet) -> Bool { !c.primary && c.downmixEmbedded && c.hierarchical }
  static func isHierarchicalDownmix(_ c: DtsLosslessChannelSet) -> Bool { !c.primary && c.downmixEmbedded && c.hierarchical }

  private static func prescale(_ c: inout ChannelSet, by o: ChannelSet) {
    for i in 0..<c.hierarchyOffset where i < o.downmixScale.count {
      c.downmixScale[i] = DtsFixed.mul(c.downmixScale[i], o.downmixScale[i], 15)
      c.downmixInverse[i] = DtsFixed.mul(c.downmixInverse[i], o.downmixInverse[i], 16)
      for j in 0..<c.channels {
        let k = i * c.channels + j
        let coefficient = DtsFixed.mul(c.downmixCoefficients[k], o.downmixInverse[i], 16)
        c.downmixCoefficients[k] = DtsFixed.mul(coefficient, o.downmixScale[c.hierarchyOffset + j], 15)
      }
    }
  }

  // MARK: Channel set sub-header (table 8-4)

  private static func signed(_ v: UInt32) -> Int { v & 1 == 1 ? -Int(v >> 1) - 1 : Int(v >> 1) }

  private func parseChannelSet(_ b: inout NativeBits, setCount: Int, maskBits: Int, sizeBits: Int, scalableLsbs: Bool,
                               hierarchyOffset: Int, oneToOne: Bool) -> (set: ChannelSet, size: Int)? {
    var c = ChannelSet()
    c.hierarchyOffset = hierarchyOffset
    let size = Int(b.read(10)) + 1
    c.channels = Int(b.read(4)) + 1
    c.residualMask = Int(b.read(c.channels))
    c.bitResolution = Int(b.read(5)) + 1
    c.bitWidth = Int(b.read(5)) + 1
    c.sampleRate = Self.rates[Int(b.read(4))]
    b.skip(2) // nFsInterpolate
    let replacement = Int(b.read(2))
    if replacement > 0, !b.bit() { c.skip = true }
    if oneToOne {
      c.primary = b.bit()
      let coefficientsEmbedded = b.bit()
      if coefficientsEmbedded { c.downmixEmbedded = b.bit() }
      if coefficientsEmbedded && c.primary { c.downmixType = Int(b.read(3)) }
      c.hierarchical = b.bit()
      if coefficientsEmbedded { guard parseDownmix(&b, &c) else { return nil } }
      if b.bit() {
        c.mask = Int(b.read(maskBits))
      } else {
        b.skip(25 * c.channels) // polar positions
      }
    } else {
      c.primary = true
      c.hierarchical = true
      if b.bit() { // mapping coefficients
        let bits = 6 + 2 * Int(b.read(3))
        for _ in 0..<(Int(b.read(2)) + 1) {
          let active = Int(b.read(c.channels))
          let speakers = Int(b.read(6)) + 1
          let maskEnabled = b.bit()
          if maskEnabled { b.skip(maskBits) }
          for _ in 0..<speakers {
            if !maskEnabled { b.skip(25) }
            b.skip(active.nonzeroBitCount * bits)
          }
        }
      }
    }
    c.bands = 1
    if c.sampleRate > 96000 { c.bands = b.bit() ? 4 : 2 }

    // Band 0 parameters.
    var band = Band()
    var orderBits = 0
    while (1 << orderBits) < c.channels { orderBits += 1 }
    band.decorrelation = b.bit()
    band.order = Array(0..<c.channels)
    if band.decorrelation {
      for ch in 0..<c.channels { band.order[ch] = Int(b.read(orderBits)) }
      for _ in 0..<(c.channels / 2) { band.pairCoefficients.append(b.bit() ? Self.signed(b.read(7)) : 0) }
    }
    for _ in 0..<c.channels {
      let order = Int(b.read(4))
      band.adaptiveOrder.append(order)
      band.highestOrder = max(band.highestOrder, order)
    }
    for ch in 0..<c.channels { band.fixedOrder.append(band.adaptiveOrder[ch] == 0 ? Int(b.read(2)) : 0) }
    for ch in 0..<c.channels {
      band.reflectionIndexes.append((0..<band.adaptiveOrder[ch]).map { _ in Self.signed(b.read(8)) })
    }
    if scalableLsbs { band.lsbSize = Int(b.read(sizeBits)) }
    c.abitBits = c.bitWidth > 16 ? 5 : c.bitWidth > 8 ? 4 : 3
    if setCount > 1 && c.abitBits < 5 { c.abitBits += 1 }
    band.scalableLsbs = (0..<c.channels).map { _ in scalableLsbs ? Int(b.read(4)) : 0 }
    band.widthAdjust = (0..<c.channels).map { _ in scalableLsbs ? Int(b.read(4)) : 0 }
    c.band = band
    // Extension band parameters follow; band 0 alone is decoded, and the sub-header size skips them.
    return (c, size)
  }

  /// The downmix matrix (C.9): for the primary set, nLLDownmixType's fold-down rows of plain
  /// coefficients; for any other set, one row per channel of the hierarchy below it, each a scale
  /// code followed by a coefficient per channel of this set (stored as coefficient × inverse scale).
  private func parseDownmix(_ b: inout NativeBits, _ c: inout ChannelSet) -> Bool {
    let rows = c.primary ? [1, 2, 2, 3, 3, 4, 4, 0][c.downmixType ?? 7] : c.hierarchyOffset
    for _ in 0..<rows {
      var inverse: Int32 = 0
      if !c.primary {
        let code = Int(b.read(9))
        let index = (code & 0xFF) - 41
        guard index >= 0, index < DtsTables.inverseDownmix.count else { return false }
        let sign: Int32 = code & 0x100 != 0 ? 1 : -1
        inverse = DtsTables.inverseDownmix[index]
        c.downmixScale.append(sign * DtsTables.downmix[index + 40])
        c.downmixInverse.append(sign * inverse)
      }
      for _ in 0..<c.channels {
        let code = Int(b.read(9))
        let index = code & 0xFF
        guard index <= DtsTables.downmix.count else { return false }
        var coefficient: Int32 = index == 0 ? 0 : DtsTables.downmix[index - 1]
        if !c.primary { coefficient = DtsFixed.mul(inverse, coefficient, 16) }
        c.downmixCoefficients.append(code & 0x100 != 0 ? coefficient : -coefficient)
      }
    }
    return true
  }

  // MARK: Band data (§8.5.2)

  private func decodeSegment(_ b: inout NativeBits, set: ChannelSet, segment: Int, segmentSamples: Int,
                             coding c: inout Coding, into out: inout [[Int32]]) -> Bool {
    let keep = segment != 0 && b.bit()
    if !keep {
      c.segmentType = Int(b.read(1))
      let sets = c.segmentType == 0 ? set.channels : 1
      c.rice = []
      c.auxBits = []
      for _ in 0..<sets {
        let rice = b.bit()
        c.rice.append(rice)
        c.auxBits.append(c.segmentType == 0 && rice && b.bit() ? Int(b.read(set.abitBits)) + 1 : 0)
      }
      c.abit0 = []
      c.abit = []
      for p in 0..<sets {
        var a0 = 0
        if segment == 0 {
          a0 = Int(b.read(set.abitBits))
          if !c.rice[p] && a0 > 0 { a0 += 1 }
        }
        var a = Int(b.read(set.abitBits))
        if !c.rice[p] && a > 0 { a += 1 }
        c.abit0.append(a0)
        c.abit.append(a)
      }
    }
    var lociBits = 0
    while (1 << lociBits) < segmentSamples { lociBits += 1 }
    let base = segment * segmentSamples
    for ch in 0..<set.channels {
      let p = c.segmentType == 0 ? ch : 0
      let part0 = segment == 0 ? (c.segmentType == 0 ? set.band.adaptiveOrder[ch] : set.band.highestOrder) : 0
      let a0 = c.abit0[p], a = c.abit[p]
      var n = 0
      // Part 1 (segment 0 only): the samples before adaptive prediction starts.
      while n < part0 {
        out[ch][base + n] = c.rice[p] ? rice(&b, a0) : linear(&b, a0)
        n += 1
      }
      if !c.rice[p] {
        while n < segmentSamples {
          out[ch][base + n] = linear(&b, a)
          n += 1
        }
        continue
      }
      // Hybrid Rice: isolated large samples are linear codes of auxBits at listed positions.
      var isolated = Set<Int>()
      if c.auxBits[p] > 0 {
        for _ in 0..<Int(b.read(lociBits)) { isolated.insert(Int(b.read(lociBits))) }
      }
      var k = 0
      while n < segmentSamples {
        out[ch][base + n] = isolated.contains(k) ? Int32(Self.signed(b.read(c.auxBits[p]))) : rice(&b, a)
        n += 1
        k += 1
      }
      guard b.bitsLeft >= 0 else { return false }
    }
    return true
  }

  @inline(__always)
  private func linear(_ b: inout NativeBits, _ bits: Int) -> Int32 {
    bits == 0 ? 0 : Int32(Self.signed(b.read(bits)))
  }

  /// A Rice code: zeros up to a one, then [bits] binary digits.
  @inline(__always)
  private func rice(_ b: inout NativeBits, _ bits: Int) -> Int32 {
    var unary: UInt32 = 0
    while !b.bit() {
      unary += 1
      if unary > 4096 || b.bitsLeft <= 0 { return 0 }
    }
    let value = bits == 0 ? unary : unary << UInt32(bits) | b.read(bits)
    return Int32(Self.signed(value))
  }

  // MARK: Reconstruction (§8.5.3–8.5.5)

  private func reconstruct(_ ch: inout [[Int32]], set: ChannelSet) {
    let band = set.band
    let count = ch.first?.count ?? 0
    for c in 0..<set.channels {
      // Inverse fixed prediction: each order integrates the one above it.
      for _ in 0..<band.fixedOrder[c] {
        var sum: Int32 = 0
        for n in 0..<count {
          sum &+= ch[c][n]
          ch[c][n] = sum
        }
      }
      // Inverse adaptive prediction from the reflection coefficients.
      let order = band.adaptiveOrder[c]
      guard order > 0 else { continue }
      let lp = Self.predictor(band.reflectionIndexes[c])
      ch[c].withUnsafeMutableBufferPointer { s in
        for n in order..<count {
          var acc: Int64 = 0
          for k in 0..<order { acc += Int64(s[n - order + k]) * Int64(lp[k]) }
          let predicted = max(-8_388_608, min(8_388_607, (acc + 32768) >> 16))
          s[n] = s[n] &- Int32(predicted)
        }
      }
    }
    // Inverse pairwise decorrelation (coefficients in Q3), then the original channel order.
    if band.decorrelation {
      for pair in 0..<(set.channels / 2) where band.pairCoefficients[pair] != 0 {
        let coefficient = Int64(band.pairCoefficients[pair])
        let basis = ch[pair * 2]
        for n in 0..<count { ch[pair * 2 + 1][n] &+= Int32(truncatingIfNeeded: (coefficient * Int64(basis[n]) + 4) >> 3) }
      }
      var ordered = ch
      for c in 0..<set.channels where band.order[c] < set.channels { ordered[band.order[c]] = ch[c] }
      ch = ordered
    }
  }

  /// Direct-form predictor coefficients (Q16, oldest sample first) from LAR indexes.
  private static func predictor(_ indexes: [Int]) -> [Int32] {
    let order = indexes.count
    var c = [Int64](repeating: 0, count: order)
    for (i, index) in indexes.enumerated() {
      let rc = Int64(index >= 0 ? reflection[min(index, reflection.count - 1)] : -reflection[min(-index, reflection.count - 1)])
      let ord = i + 1
      var f = 0, bk = ord - 2
      for _ in 0..<(ord >> 1) {
        let x = c[f], y = c[bk]
        c[f] = x + ((rc * y + 32768) >> 16)
        c[bk] = y + ((rc * x + 32768) >> 16)
        f += 1
        bk -= 1
      }
      c[ord - 1] = rc
    }
    return c.reversed().map { Int32(truncatingIfNeeded: $0) }
  }
}
