// OWNER: NAT-05
//
// Dovo's own DTS-HD Master Audio lossless (XLL) decoder (docs/v1.2/player/NATIVE_ENGINE.md, step
// 3a), written from ETSI TS 102 114 V1.6.1 §8: the common header, channel set sub-headers and
// navigation table, Rice / hybrid Rice / linear residual codes, inverse fixed and adaptive
// prediction, pairwise channel decorrelation and the MSB/LSB assembly. It turns one XLL frame into
// integer channels at the source resolution; DtsDecoder adds the lossy core where a channel is
// coded as a residual, undoes embedded downmixes and assembles the frequency bands.
//
// Streams above 96 kHz carry their upper frequencies in further bands, decimated: 176.4 / 192 kHz
// streams code two bands, 352.8 / 384 kHz streams four. Every band and the decimator histories of
// bands 1 and 3 (§8.5.2.4) are decoded here; DtsLosslessChannelSet.assembleFrequencyBands() joins
// them into the full rate.
//
// A DTS:X frame may end with a further channel set of four height channels (front and rear height
// pairs, each also folded into the 7.1 bed speaker below it); it is decoded into [heights].

import Foundation

/// One frequency band of a decoded channel set: the most significant parts of its samples (after
/// prediction and decorrelation) and the least significant parts beside them.
struct DtsLosslessBand {
  var msb: [[Int32]]
  var lsb: [[Int32]]
  /// Per channel: bits of the least significant part, and its authoring adjustment.
  var lsbBits: [Int]
  var widthAdjust: [Int]
  /// The encoder performed the set's embedded downmix in this band.
  var downmixEmbedded: Bool
}

/// One channel set of a decoded XLL frame, before the core is added.
struct DtsLosslessChannelSet {
  /// Speaker positions (DtsSpeakerMask bits), one per channel, in channel order.
  var positions: [Int]
  /// Per channel: whether it is a residual over the lossy core (else the audio itself).
  var residual: [Bool]
  /// The decoded frequency bands (one; two above 96 kHz; four above 192 kHz).
  var bands: [DtsLosslessBand]
  /// Per band pair, per channel: the decimator history of the band assembly filter, sent with the
  /// pair's upper band (pair 0 with band 1, pair 1 with band 3).
  var history: [[[Int32]]]
  /// The sample rate of band 0.
  let sampleRate: Int
  let pcmBits: Int
  let storageBits: Int
  let primary: Bool
  let hierarchical: Bool
  var downmixEmbedded: Bool
  /// Channels of the hierarchical sets before this one (the rows of its downmix matrix).
  let hierarchyOffset: Int
  /// Per row: the downmix scale and its inverse (Q15, Q16).
  var downmixScale: [Int32]
  var downmixInverse: [Int32]
  /// Row-major [row][channel]: for a non-primary set, coefficient × inverse scale (Q15).
  var downmixCoefficients: [Int32]
  /// The frame's fixed LSB width (0 when each channel has its own).
  var fixedLsbWidth: Int

  static let historyLength = 8

  var channelCount: Int { positions.count }
  var isHierarchicalDownmix: Bool { !primary && downmixEmbedded && hierarchical }

  /// The width of channel [ch]'s least significant part in [band].
  func lsbWidth(band: Int, channel ch: Int) -> Int {
    if fixedLsbWidth > 0 { return fixedLsbWidth }
    let bits = bands[band].lsbBits[ch], adjust = bands[band].widthAdjust[ch]
    return bits > 0 && adjust > 0 ? bits + adjust - 1 : bits + adjust
  }

  /// The least significant parts of [band] joined to the most significant ones (§8.6.1).
  mutating func assemble(band: Int) {
    for ch in 0..<channelCount {
      let shift = Int32(lsbWidth(band: band, channel: ch))
      guard shift > 0 else { continue }
      let adjust = Int32(bands[band].widthAdjust[ch])
      let withLsb = bands[band].lsbBits[ch] > 0
      let lsb = bands[band].lsb[ch]
      bands[band].msb[ch].withUnsafeMutableBufferPointer { m in
        for n in 0..<m.count { m[n] = withLsb ? (m[n] &<< shift) &+ (lsb[n] &<< adjust) : m[n] &<< shift }
      }
    }
  }

  /// Clears every band (the first frame after a seek plays the core alone).
  mutating func clear() {
    for b in bands.indices {
      for ch in 0..<channelCount {
        for n in bands[b].msb[ch].indices { bands[b].msb[ch][n] = 0 }
        for n in bands[b].lsb[ch].indices { bands[b].lsb[ch][n] = 0 }
        bands[b].lsbBits[ch] = 0
        bands[b].widthAdjust[ch] = 0
      }
    }
    for pair in history.indices {
      for ch in history[pair].indices { for k in history[pair][ch].indices { history[pair][ch][k] = 0 } }
    }
  }

  /// Joins the frequency bands into band 0 at the full rate. Two bands go through the 2-band
  /// assembly lattice once. Four bands go through it as a two-level tree: (0, 1) → the low half and
  /// (2, 3) → the high half, each over its transmitted decimator history, then (low, high) → the full
  /// rate. ETSI TS 102 114 prints only the 2-band filter; the tree is its natural extension (each
  /// split of the encoder's decimator is undone by the same lattice). The top level has no
  /// transmitted history: [carry] holds, per channel, the last low-half samples of the previous
  /// frame (zeros after a seek) and is updated here.
  mutating func assembleFrequencyBands(carry: inout [[Int32]]) {
    guard bands.count > 1 else { return }
    let four = bands.count >= 4
    if four && carry.count != channelCount {
      carry = [[Int32]](repeating: [Int32](repeating: 0, count: Self.historyLength), count: channelCount)
    }
    for ch in 0..<channelCount {
      let low = Self.lattice(history: history[0][ch], band0: bands[0].msb[ch], band1: bands[1].msb[ch])
      if four, history.count > 1 {
        let high = Self.lattice(history: history[1][ch], band0: bands[2].msb[ch], band1: bands[3].msb[ch])
        bands[0].msb[ch] = Self.lattice(history: carry[ch], band0: low, band1: high)
        carry[ch] = Array(low.suffix(Self.historyLength))
      } else {
        bands[0].msb[ch] = low
      }
    }
    bands.removeLast(bands.count - 1)
  }

  /// The 2-band assembly lattice: [band0] (preceded by its decimator [history]) and [band1] joined
  /// into one signal at twice their rate (band 0 comes out seven samples late, the history filling
  /// the gap).
  static func lattice(history: [Int32], band0 lowBand: [Int32], band1 highBand: [Int32]) -> [Int32] {
    let c = DtsTables.xllBandAssembly
    let lead = historyLength
    var low = history + lowBand
    var high = highBand
    let n = min(high.count, lowBand.count)
    var out = [Int32](repeating: 0, count: 2 * n)
    low.withUnsafeMutableBufferPointer { l in
      high.withUnsafeMutableBufferPointer { h in
        let band0 = l.baseAddress! + lead, band1 = h.baseAddress!
        func lift(_ dst: UnsafeMutablePointer<Int32>, _ src: UnsafeMutablePointer<Int32>, _ k: Int32, _ bits: Int) {
          for i in 0..<n { dst[i] &-= DtsFixed.mul(src[i], k, bits) }
        }
        lift(band0, band1, c[0], 22)
        lift(band1, band0, c[1], 22)
        lift(band0, band1, c[2], 22)
        lift(band1, band0, c[3], 22)
        for i in 0..<8 {
          lift(band0 - i, band1, c[i + 4], 23)
          lift(band1, band0 - i, c[i + 12], 23)
          lift(band0 - i, band1, c[i + 4], 23)
        }
        out.withUnsafeMutableBufferPointer { o in
          for i in 0..<n {
            o[2 * i] = band1[i]
            o[2 * i + 1] = band0[i - 7]
          }
        }
      }
    }
    return out
  }
}

/// A decoded XLL frame.
struct DtsLosslessFrame {
  var sets: [DtsLosslessChannelSet]
  /// The DTS:X height channel set (Lh, Rh, Lhr, Rhr), when the frame carries one that decoded.
  var heights: DtsLosslessChannelSet?
  /// The frame carries the DTS:X extension (decoded or not).
  var heightsPresent: Bool
  /// The MSB/LSB split is in use (band 0's parts are joined).
  var scalableLsbs: Bool
  let size: Int
}

final class DtsLosslessDecoder {
  static let sync: UInt32 = 0x41A2_9547
  /// The DTS:X extension after the last band data, and the header before its height channel set.
  private static let heightsSync: UInt32 = 0x0200_0850
  private static let heightsHeaderBytes = 22

  private static let rates = [8000, 16000, 32000, 64000, 128000, 22050, 44100, 88200, 176400, 352800,
                              12000, 24000, 48000, 96000, 192000, 384000]

  /// LAR index → reflection coefficient (Q16), §8.5.4 (shared with the DTS-UHD LFE predictor).
  static var reflectionTable: [Int32] { reflection }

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

  /// One frequency band's coding parameters of a channel set.
  struct Band {
    var decorrelation = false
    var order: [Int] = []           // original channel order
    var pairCoefficients: [Int] = []
    var adaptiveOrder: [Int] = []
    var highestOrder = 0
    var fixedOrder: [Int] = []
    var reflectionIndexes: [[Int]] = []
    var downmixEmbedded = false
    /// Bytes of the LSB section at the end of each segment (with its checksum).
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
    var positions: [Int] = []
    var bandCount = 1
    var abitBits = 5
    var bands: [Band] = []
  }

  /// Segment coding state carried to the next segment (`bUseSegStateCodeParm`).
  fileprivate struct Coding {
    var segmentType = 0
    var rice: [Bool] = []
    var auxBits: [Int] = []
    var abit0: [Int] = []
    var abit: [Int] = []
  }

  /// The frame layout shared by its channel sets.
  fileprivate struct Layout {
    var segments = 1
    var segmentSamples = 1
    var segmentBits = 0
    var sizeBits = 1
    var bandCrc = 0
    var scalableLsbs = false
    var maskBits = 1
    var fixedLsbWidth = 0
    var setCount = 1
    var frameEnd = 0
    var frameSamples: Int { segments * segmentSamples }
  }

  /// The frame at [offset] in [data] (its size bounded by [limit]), or nil when it is damaged.
  /// [oneToOne] is the asset's channel-to-speaker flag (true for every disc stream).
  func decode(_ data: Data, at offset: Int, limit: Int, oneToOne: Bool = true) -> DtsLosslessFrame? {
    decode([UInt8](data), at: offset, limit: limit, oneToOne: oneToOne)
  }

  func decode(_ bytes: [UInt8], at offset: Int, limit: Int, oneToOne: Bool = true) -> DtsLosslessFrame? {
    var b = NativeBits(bytes, bitOffset: offset * 8)
    guard b.read(32) == Self.sync else { return nil }
    let version = Int(b.read(4)) + 1
    guard version <= 1 else { return nil }
    let headerSize = Int(b.read(8)) + 1
    let frameSizeBits = Int(b.read(5)) + 1
    let frameSize = Int(b.read(frameSizeBits)) + 1
    guard frameSize <= limit else { return nil }
    var layout = Layout()
    layout.setCount = Int(b.read(4)) + 1
    layout.segments = 1 << Int(b.read(4))
    layout.segmentBits = Int(b.read(4))
    layout.segmentSamples = 1 << layout.segmentBits
    layout.sizeBits = Int(b.read(5)) + 1
    layout.bandCrc = Int(b.read(2))
    layout.scalableLsbs = b.bit()
    layout.maskBits = Int(b.read(5)) + 1
    layout.fixedLsbWidth = layout.scalableLsbs ? Int(b.read(4)) : 0
    layout.frameEnd = (offset + frameSize) * 8
    guard layout.segmentBits > 0, layout.segmentSamples <= 512, layout.frameSamples <= 65536 else { return nil }
    b.seek(toBit: (offset + headerSize) * 8)

    // Channel set sub-headers.
    var sets: [ChannelSet] = []
    var hierarchyChannels = 0
    for _ in 0..<layout.setCount {
      let start = b.position
      guard let set = parseChannelSet(&b, layout: layout, hierarchyOffset: hierarchyChannels, oneToOne: oneToOne)
      else { return nil }
      sets.append(set.set)
      if set.set.hierarchical { hierarchyChannels += set.set.channels }
      b.seek(toBit: start + set.size * 8)
    }
    // A downmixed set below another downmixed set: fold the upper set's scaling into its matrix.
    for k in stride(from: layout.setCount - 1, to: 0, by: -1) where Self.isHierarchicalDownmix(sets[k]) {
      guard sets[k].hierarchical,
            let o = (k + 1..<layout.setCount).first(where: { Self.isHierarchicalDownmix(sets[$0]) }) else { continue }
      Self.prescale(&sets[k], by: sets[o])
    }

    // Navigation index: band → segment → channel set sizes.
    let bandCount = sets.map(\.bandCount).max() ?? 1
    var sizes = [Int](repeating: 0, count: bandCount * layout.segments * layout.setCount)
    for band in 0..<bandCount {
      for seg in 0..<layout.segments {
        for k in 0..<layout.setCount where sets[k].bandCount > band {
          sizes[(band * layout.segments + seg) * layout.setCount + k] = Int(b.read(layout.sizeBits)) + 1
        }
      }
    }
    b.align()
    b.skip(16) // NAVI CRC

    // Band data: every band of each segment of each channel set into frame-long buffers.
    var out = sets.map { set in
      DtsLosslessChannelSet(
        positions: set.positions, residual: (0..<set.channels).map { set.residualMask >> $0 & 1 == 0 },
        bands: (0..<set.bandCount).map { band in Self.emptyBand(set, band: band, samples: layout.frameSamples) },
        history: [[[Int32]]](repeating: [[Int32]](repeating: [Int32](repeating: 0, count: DtsLosslessChannelSet.historyLength),
                                                  count: set.channels), count: set.bandCount / 2),
        sampleRate: set.sampleRate / set.bandCount, pcmBits: set.bitResolution,
        storageBits: set.bitWidth, primary: set.primary, hierarchical: set.hierarchical,
        downmixEmbedded: set.downmixEmbedded, hierarchyOffset: set.hierarchyOffset, downmixScale: set.downmixScale,
        downmixInverse: set.downmixInverse, downmixCoefficients: set.downmixCoefficients,
        fixedLsbWidth: layout.fixedLsbWidth)
    }
    var coding = [Coding](repeating: Coding(), count: layout.setCount)
    var cursor = b.position
    for band in 0..<bandCount {
      for seg in 0..<layout.segments {
        for k in 0..<layout.setCount where sets[k].bandCount > band {
          let start = cursor
          cursor += sizes[(band * layout.segments + seg) * layout.setCount + k] * 8
          guard cursor <= layout.frameEnd else { return nil }
          guard !sets[k].skip else { continue }
          b.seek(toBit: start)
          if !decodeSegment(&b, set: sets[k], band: band, segment: seg, end: cursor, layout: layout,
                            coding: &coding[k], into: &out[k]) {
            Self.clearSegment(&out[k], band: band, segment: seg, samples: layout.segmentSamples)
          }
        }
      }
    }

    for k in 0..<layout.setCount {
      for band in out[k].bands.indices { reconstruct(&out[k].bands[band].msb, band: sets[k].bands[band]) }
    }

    // The DTS:X height channel set, after the band data on a 4-byte boundary.
    var heights: DtsLosslessChannelSet?
    var heightsPresent = false
    let aligned = (cursor - offset * 8 + 31) & ~31
    if layout.frameEnd > offset * 8 + aligned {
      b.seek(toBit: offset * 8 + aligned)
      if b.peek(32) == Self.heightsSync {
        heightsPresent = true
        if bandCount == 1 { heights = decodeHeights(&b, layout: layout, oneToOne: oneToOne) }
      }
    }

    return DtsLosslessFrame(sets: zip(sets, out).filter { !$0.0.skip }.map(\.1), heights: heights,
                            heightsPresent: heightsPresent, scalableLsbs: layout.scalableLsbs, size: frameSize)
  }

  fileprivate static func emptyBand(_ set: ChannelSet, band: Int, samples: Int) -> DtsLosslessBand {
    let p = set.bands[band]
    let zeros = [[Int32]](repeating: [Int32](repeating: 0, count: samples), count: set.channels)
    return DtsLosslessBand(msb: zeros, lsb: p.lsbSize > 0 ? zeros : [[Int32]](repeating: [], count: set.channels),
                           lsbBits: p.scalableLsbs, widthAdjust: p.widthAdjust, downmixEmbedded: p.downmixEmbedded)
  }

  private static func clearSegment(_ set: inout DtsLosslessChannelSet, band: Int, segment: Int, samples: Int) {
    let range = (segment * samples)..<((segment + 1) * samples)
    for ch in 0..<set.channelCount {
      for n in range { set.bands[band].msb[ch][n] = 0 }
      if !set.bands[band].lsb[ch].isEmpty { for n in range { set.bands[band].lsb[ch][n] = 0 } }
    }
    if segment == 0, band & 1 == 1, band / 2 < set.history.count {
      for ch in set.history[band / 2].indices { for k in set.history[band / 2][ch].indices { set.history[band / 2][ch][k] = 0 } }
    }
  }

  /// The height channel set of a DTS:X frame: a 22-byte header, a channel set sub-header, its own
  /// navigation table (one size per segment) and band 0 data. Nil when it cannot be decoded.
  private func decodeHeights(_ b: inout NativeBits, layout: Layout, oneToOne: Bool) -> DtsLosslessChannelSet? {
    b.skip(Self.heightsHeaderBytes * 8)
    let start = b.position
    guard start < layout.frameEnd,
          let parsed = parseChannelSet(&b, layout: layout, hierarchyOffset: 0, oneToOne: oneToOne, heights: true),
          parsed.set.residualMask == (1 << parsed.set.channels) - 1 else { return nil }
    let set = parsed.set
    b.seek(toBit: start + parsed.size * 8)
    var sizes: [Int] = []
    for _ in 0..<layout.segments { sizes.append(Int(b.read(layout.sizeBits)) + 1) }
    b.align()
    b.skip(16) // NAVI CRC
    var out = DtsLosslessChannelSet(
      positions: set.positions, residual: [Bool](repeating: false, count: set.channels),
      bands: [Self.emptyBand(set, band: 0, samples: layout.frameSamples)], history: [],
      sampleRate: set.sampleRate, pcmBits: set.bitResolution, storageBits: set.bitWidth, primary: true,
      hierarchical: false, downmixEmbedded: false, hierarchyOffset: 0, downmixScale: [], downmixInverse: [],
      downmixCoefficients: [], fixedLsbWidth: layout.fixedLsbWidth)
    var coding = Coding()
    var cursor = b.position
    for seg in 0..<layout.segments {
      let segmentStart = cursor
      cursor += sizes[seg] * 8
      guard cursor <= layout.frameEnd else { return nil }
      b.seek(toBit: segmentStart)
      guard decodeSegment(&b, set: set, band: 0, segment: seg, end: cursor, layout: layout, coding: &coding,
                          into: &out) else { return nil }
    }
    // A two-byte trailer and up to three bytes of padding end the frame.
    guard layout.frameEnd - cursor <= 5 * 8 else { return nil }
    reconstruct(&out.bands[0].msb, band: set.bands[0])
    return out
  }

  static func isHierarchicalDownmix(_ c: ChannelSet) -> Bool { !c.primary && c.downmixEmbedded && c.hierarchical }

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

  /// A channel set sub-header and its size in bytes; [heights] parses the DTS:X height set, whose
  /// four channels are the front and rear height pairs.
  fileprivate func parseChannelSet(_ b: inout NativeBits, layout: Layout, hierarchyOffset: Int, oneToOne: Bool,
                               heights: Bool = false) -> (set: ChannelSet, size: Int)? {
    var c = ChannelSet()
    c.hierarchyOffset = hierarchyOffset
    let size = Int(b.read(10)) + 1
    c.channels = Int(b.read(4)) + 1
    guard !heights || c.channels == 4 else { return nil }
    c.residualMask = Int(b.read(c.channels))
    c.bitResolution = Int(b.read(5)) + 1
    c.bitWidth = Int(b.read(5)) + 1
    c.sampleRate = Self.rates[Int(b.read(4))]
    let interpolation = Int(b.read(2))
    let replacement = Int(b.read(2))
    if heights {
      guard interpolation == 0, replacement == 0, !b.bit() else { return nil } // no mapping coefficients
      c.primary = true
      c.hierarchical = false
      c.positions = [DtsSpeakerMask.leftHeight, DtsSpeakerMask.rightHeight, DtsSpeakerMask.leftRearHeight,
                     DtsSpeakerMask.rightRearHeight]
    } else if oneToOne {
      if replacement > 0, !b.bit() { c.skip = true }
      c.primary = b.bit()
      let coefficientsEmbedded = b.bit()
      if coefficientsEmbedded { c.downmixEmbedded = b.bit() }
      if coefficientsEmbedded && c.primary { c.downmixType = Int(b.read(3)) }
      c.hierarchical = b.bit()
      if coefficientsEmbedded { guard parseDownmix(&b, &c) else { return nil } }
      if b.bit() {
        let mask = Int(b.read(layout.maskBits))
        c.positions = (0..<layout.maskBits).filter { mask >> $0 & 1 == 1 }
      } else {
        b.skip(25 * c.channels) // polar positions
      }
    } else {
      if replacement > 0, !b.bit() { c.skip = true }
      c.primary = true
      c.hierarchical = true
      if b.bit() { // mapping coefficients
        let bits = 6 + 2 * Int(b.read(3))
        for _ in 0..<(Int(b.read(2)) + 1) {
          let active = Int(b.read(c.channels))
          let speakers = Int(b.read(6)) + 1
          let maskEnabled = b.bit()
          if maskEnabled { b.skip(layout.maskBits) }
          for _ in 0..<speakers {
            if !maskEnabled { b.skip(25) }
            b.skip(active.nonzeroBitCount * bits)
          }
        }
      }
      if c.channels == 2 { c.positions = [DtsSpeakerMask.left, DtsSpeakerMask.right] }
    }
    // Positions without a mask (polar or mapped) carry no speaker.
    c.positions = Array(c.positions.prefix(c.channels))
    while c.positions.count < c.channels { c.positions.append(-1) }

    c.bandCount = 1
    if c.sampleRate > 96000 { c.bandCount = b.bit() ? 4 : 2 }
    c.abitBits = c.bitWidth > 16 ? 5 : c.bitWidth > 8 ? 4 : 3
    if (layout.setCount > 1 || c.bandCount > 1) && c.abitBits < 5 { c.abitBits += 1 }

    var orderBits = 0
    while (1 << orderBits) < c.channels { orderBits += 1 }
    for bandIndex in 0..<c.bandCount {
      var band = Band()
      band.decorrelation = b.bit()
      band.order = Array(0..<c.channels)
      band.pairCoefficients = [Int](repeating: 0, count: c.channels / 2)
      if band.decorrelation && c.channels > 1 {
        for ch in 0..<c.channels {
          band.order[ch] = Int(b.read(orderBits))
          guard band.order[ch] < c.channels else { return nil }
        }
        for pair in 0..<(c.channels / 2) { band.pairCoefficients[pair] = b.bit() ? Self.signed(b.read(7)) : 0 }
      }
      for _ in 0..<c.channels {
        let order = Int(b.read(4))
        band.adaptiveOrder.append(order)
        band.highestOrder = max(band.highestOrder, order)
      }
      guard band.highestOrder <= layout.segmentSamples else { return nil }
      for ch in 0..<c.channels { band.fixedOrder.append(band.adaptiveOrder[ch] == 0 ? Int(b.read(2)) : 0) }
      for ch in 0..<c.channels {
        band.reflectionIndexes.append((0..<band.adaptiveOrder[ch]).map { _ in Self.signed(b.read(8)) })
      }
      band.downmixEmbedded = c.downmixEmbedded && (bandIndex == 0 || b.bit())
      if (bandIndex == 0 && layout.scalableLsbs) || (bandIndex > 0 && b.bit()) {
        band.lsbSize = Int(b.read(layout.sizeBits))
        if band.lsbSize > 0, layout.bandCrc > 2 || (bandIndex == 0 && layout.bandCrc > 1) { band.lsbSize += 2 }
        band.scalableLsbs = (0..<c.channels).map { _ in Int(b.read(4)) }
        guard band.lsbSize > 0 || !band.scalableLsbs.contains(where: { $0 > 0 }) else { return nil }
      } else {
        band.scalableLsbs = [Int](repeating: 0, count: c.channels)
      }
      if (bandIndex == 0 && layout.scalableLsbs) || (bandIndex > 0 && b.bit()) {
        band.widthAdjust = (0..<c.channels).map { _ in Int(b.read(4)) }
      } else {
        band.widthAdjust = [Int](repeating: 0, count: c.channels)
      }
      c.bands.append(band)
    }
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

  /// One segment of [band] of a channel set (its data ending at bit [end]) into [out]; false when
  /// it is damaged.
  fileprivate func decodeSegment(_ b: inout NativeBits, set: ChannelSet, band bandIndex: Int, segment: Int, end: Int,
                             layout: Layout, coding c: inout Coding, into out: inout DtsLosslessChannelSet) -> Bool {
    let band = set.bands[bandIndex]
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
    guard !c.rice.isEmpty else { return false }
    let samples = layout.segmentSamples
    let base = segment * samples
    var isolated = [Bool](repeating: false, count: samples)
    for ch in 0..<set.channels {
      let p = c.segmentType == 0 ? ch : 0
      let part0 = segment == 0 ? (c.segmentType == 0 ? band.adaptiveOrder[ch] : band.highestOrder) : 0
      let a0 = c.abit0[p], a = c.abit[p]
      guard b.position <= end else { return false }
      let ok = out.bands[bandIndex].msb[ch].withUnsafeMutableBufferPointer { o -> Bool in
        var n = 0
        // Part 1 (segment 0 only): the samples before adaptive prediction starts.
        while n < part0 {
          o[base + n] = c.rice[p] ? rice(&b, a0) : linear(&b, a0)
          n += 1
        }
        if !c.rice[p] {
          while n < samples {
            o[base + n] = linear(&b, a)
            n += 1
          }
          return true
        }
        // Hybrid Rice: isolated large samples are linear codes of auxBits at listed positions.
        let aux = c.auxBits[p]
        if aux > 0 {
          for k in 0..<samples { isolated[k] = false }
          for _ in 0..<Int(b.read(layout.segmentBits)) {
            let k = Int(b.read(layout.segmentBits))
            guard k < samples - part0 else { return false }
            isolated[k] = true
          }
        }
        var k = 0
        while n < samples {
          o[base + n] = aux > 0 && isolated[k] ? Int32(Self.signed(b.read(aux))) : rice(&b, a)
          n += 1
          k += 1
        }
        return true
      }
      guard ok, b.position <= end else { return false }
    }

    // Decimator history of the band assembly filter (segment 0 of bands 1 and 3, §8.5.2.4).
    if segment == 0, bandIndex & 1 == 1, bandIndex / 2 < out.history.count {
      let pair = bandIndex / 2
      let bits = Int(b.read(5)) + 1
      for ch in 0..<set.channels {
        for j in 1..<DtsLosslessChannelSet.historyLength { out.history[pair][ch][j] = b.readSigned(bits) }
      }
    }

    // The LSB section at the end of the segment.
    if band.lsbSize > 0 {
      let lsbStart = end - band.lsbSize * 8
      guard lsbStart >= b.position else { return false }
      b.seek(toBit: lsbStart)
      for ch in 0..<set.channels where band.scalableLsbs[ch] > 0 {
        let bits = band.scalableLsbs[ch]
        for n in 0..<samples { out.bands[bandIndex].lsb[ch][base + n] = Int32(bitPattern: b.read(bits)) }
      }
    }
    return b.position <= end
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

  fileprivate func reconstruct(_ ch: inout [[Int32]], band: Band) {
    let count = ch.first?.count ?? 0
    for c in 0..<ch.count {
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
      for pair in 0..<(ch.count / 2) where band.pairCoefficients[pair] != 0 {
        let coefficient = Int64(band.pairCoefficients[pair])
        let basis = ch[pair * 2]
        for n in 0..<count { ch[pair * 2 + 1][n] &+= Int32(truncatingIfNeeded: (coefficient * Int64(basis[n]) + 4) >> 3) }
      }
      var ordered = ch
      for c in 0..<ch.count where band.order[c] < ch.count { ordered[band.order[c]] = ch[c] }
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

/// The peak bit rate smoothing buffer of an XLL asset (ETSI TS 102 114 §7.5.3,
/// nuPeakBRCntrlBuffSzkB / nuInitLLDecDlyFrames / nuExSSXLLSyncOffset). An encoder that smooths
/// the peak bit rate splits XLL frames over several extension substreams: a frame starts where
/// the previous one ended, so whatever a substream holds past the end of the frame it completes
/// is the start of the next one. The decoder joins the components here and decodes each frame
/// once it is whole. After (re)synchronization the first frame starts nuExSSXLLSyncOffset bytes
/// into the component and waits nuInitLLDecDlyFrames substreams before it decodes; meanwhile the
/// stream plays its lossy core (or, without one, is muted).
struct DtsLosslessSmoothing {
  /// The largest buffer the standard allows (240 kB in steps of 16 kB).
  static let capacity = 240 * 1024

  private var buffer: [UInt8] = []
  private var delay = 0

  var isEmpty: Bool { buffer.isEmpty }

  mutating func reset() {
    buffer.removeAll(keepingCapacity: true)
    delay = 0
  }

  /// The XLL frame this substream completes: the component [lossless] of [packet] joined to what
  /// is buffered; nil while the frame is incomplete, delayed or damaged (the core plays instead).
  mutating func frame(_ packet: [UInt8], _ lossless: DtsExtensionSubstream.Lossless, oneToOne: Bool,
                      decoder: DtsLosslessDecoder) -> DtsLosslessFrame? {
    let range = lossless.range
    guard range.offset >= 0, range.size > 0, range.offset + range.size <= packet.count else {
      reset()
      return nil
    }
    if !buffer.isEmpty {
      guard buffer.count + range.size <= Self.capacity else {
        reset()
        return nil
      }
      buffer.append(contentsOf: packet[range.offset..<(range.offset + range.size)])
      if delay > 0 {
        delay -= 1
        if delay > 0 { return nil }
      }
      guard let frame = decoder.decode(buffer, at: 0, limit: buffer.count, oneToOne: oneToOne),
            frame.size <= buffer.count else {
        reset()
        return nil
      }
      buffer.removeFirst(frame.size)
      // The smoothing period ends once the buffer holds no further frame.
      if !Self.startsWithSync(buffer, at: 0) { reset() }
      return frame
    }

    // Not buffering: the component starts with a frame or, joining a smoothing period part way,
    // with the tail of one; the next frame then starts at the sync offset.
    var start = range.offset, size = range.size
    if !Self.startsWithSync(packet, at: start) {
      guard let buffering = lossless.buffering, buffering.syncOffset < size else { return nil }
      start += buffering.syncOffset
      size -= buffering.syncOffset
      guard Self.startsWithSync(packet, at: start) else { return nil }
      if buffering.initialDelay > 0 {
        guard size <= Self.capacity else { return nil }
        buffer.append(contentsOf: packet[start..<(start + size)])
        delay = buffering.initialDelay
        return nil
      }
    }
    guard let frame = decoder.decode(packet, at: start, limit: size, oneToOne: oneToOne), frame.size <= size
    else { return nil }
    // A frame shorter than its component starts a smoothing period: the rest is the start of the
    // next frame (padding after the last frame is not).
    if frame.size < size, Self.startsWithSync(packet, at: start + frame.size) { buffer.append(contentsOf: packet[(start + frame.size)..<(start + size)]) }
    return frame
  }

  private static func startsWithSync(_ bytes: [UInt8], at offset: Int) -> Bool {
    guard offset >= 0, offset + 4 <= bytes.count else { return false }
    let word = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8
      | UInt32(bytes[offset + 3])
    return word == DtsLosslessDecoder.sync
  }
}

// MARK: - DTS-UHD XLL audio chunks

/// The XLL frame header of a DTS-UHD stream (audio chunk 0x40): the common header shared by the
/// channel sets that the 0x41 / 0x42 chunks carry.
struct DtsUhdXllHeader {
  fileprivate let layout: DtsLosslessDecoder.Layout
  /// Samples per frame.
  var frameSamples: Int { layout.frameSamples }
}

extension DtsLosslessDecoder {
  /// The XLL common header (ETSI TS 102 114 §8.3) of a 0x40 chunk, with or without its sync word.
  static func uhdHeader(_ bytes: [UInt8]) -> DtsUhdXllHeader? {
    guard bytes.count >= 6 else { return nil }
    var b = NativeBits(bytes)
    if b.peek(32) == sync { b.skip(32) }
    guard Int(b.read(4)) + 1 <= 1 else { return nil } // version
    b.skip(8) // header size
    let frameSizeBits = Int(b.read(5)) + 1
    b.skip(frameSizeBits)
    var layout = Layout()
    layout.setCount = Int(b.read(4)) + 1
    layout.segments = 1 << Int(b.read(4))
    layout.segmentBits = Int(b.read(4))
    layout.segmentSamples = 1 << layout.segmentBits
    layout.sizeBits = Int(b.read(5)) + 1
    layout.bandCrc = Int(b.read(2))
    layout.scalableLsbs = b.bit()
    layout.maskBits = Int(b.read(5)) + 1
    layout.fixedLsbWidth = layout.scalableLsbs ? Int(b.read(4)) : 0
    guard b.bitsLeft >= 0, layout.segmentBits > 0, layout.segmentSamples <= 512, layout.frameSamples <= 65536
    else { return nil }
    return DtsUhdXllHeader(layout: layout)
  }

  /// The channel sets of an XLL audio chunk: one (0x41) or two (0x42), each a channel set
  /// sub-header followed by its band data for every segment and band, and the chunk ending with
  /// the navigation table (segment sizes, byte aligned, then a 16-bit CRC as in an XLL frame).
  /// ETSI TS 103 491 describes these chunks (Table 4-2) without printing their syntax; the layout
  /// here is that description over the TS 102 114 structures, the navigation table listing the
  /// first set's sizes (band by band, segment by segment) before the second's. Each set comes out
  /// with its bands joined and its LSBs assembled, as integers at the set's resolution; [carry]
  /// holds the top-level band assembly history of four-band sets between frames.
  func decodeUhdChunk(_ bytes: [UInt8], header: DtsUhdXllHeader, sets count: Int, oneToOne: Bool,
                      carry: inout [[[Int32]]]) -> [DtsLosslessChannelSet]? {
    var layout = header.layout
    let total = bytes.count * 8
    layout.frameEnd = total
    var b = NativeBits(bytes)
    func subHeader(at bit: Int) -> (set: ChannelSet, data: Int)? {
      guard bit < total else { return nil }
      b.seek(toBit: bit)
      guard let parsed = parseChannelSet(&b, layout: layout, hierarchyOffset: 0, oneToOne: oneToOne) else { return nil }
      return (parsed.set, bit + parsed.size * 8)
    }
    func navigationBytes(_ entries: Int) -> Int { (entries * layout.sizeBits + 7) / 8 + 2 }
    func sizes(_ entries: Int, from: Int) -> [Int]? {
      guard from >= 0, from + entries * layout.sizeBits <= total else { return nil }
      b.seek(toBit: from)
      return (0..<entries).map { _ in Int(b.read(layout.sizeBits)) + 1 }
    }
    guard let first = subHeader(at: 0) else { return nil }
    let firstEntries = first.set.bandCount * layout.segments
    var parsed: [(set: ChannelSet, data: Int, sizes: [Int])] = []
    if count == 1 {
      let navigation = total - navigationBytes(firstEntries) * 8
      guard let s = sizes(firstEntries, from: navigation), first.data + s.reduce(0, +) * 8 <= navigation else { return nil }
      parsed = [(first.set, first.data, s)]
    } else {
      // The second set's band count decides the table's size: the one that parses consistently.
      for bands in [1, 2, 4] {
        let entries = firstEntries + bands * layout.segments
        let navigation = total - navigationBytes(entries) * 8
        guard let all = sizes(entries, from: navigation) else { continue }
        let s1 = Array(all.prefix(firstEntries)), s2 = Array(all.dropFirst(firstEntries))
        let next = first.data + s1.reduce(0, +) * 8
        guard let second = subHeader(at: next), second.set.bandCount == bands,
              second.data + s2.reduce(0, +) * 8 <= navigation else { continue }
        parsed = [(first.set, first.data, s1), (second.set, second.data, s2)]
        break
      }
      guard parsed.count == 2 else { return nil }
    }

    var out: [DtsLosslessChannelSet] = []
    if carry.count != parsed.count { carry = [[[Int32]]](repeating: [], count: parsed.count) }
    for (k, p) in parsed.enumerated() {
      let set = p.set
      var decoded = DtsLosslessChannelSet(
        positions: set.positions, residual: [Bool](repeating: false, count: set.channels),
        bands: (0..<set.bandCount).map { Self.emptyBand(set, band: $0, samples: layout.frameSamples) },
        history: [[[Int32]]](repeating: [[Int32]](repeating: [Int32](repeating: 0, count: DtsLosslessChannelSet.historyLength),
                                                  count: set.channels), count: set.bandCount / 2),
        sampleRate: set.sampleRate / set.bandCount, pcmBits: set.bitResolution, storageBits: set.bitWidth,
        primary: true, hierarchical: false, downmixEmbedded: false, hierarchyOffset: 0, downmixScale: [],
        downmixInverse: [], downmixCoefficients: [], fixedLsbWidth: layout.fixedLsbWidth)
      var coding = Coding()
      var cursor = p.data
      for band in 0..<set.bandCount {
        for segment in 0..<layout.segments {
          let start = cursor
          cursor += p.sizes[band * layout.segments + segment] * 8
          b.seek(toBit: start)
          if !decodeSegment(&b, set: set, band: band, segment: segment, end: cursor, layout: layout,
                            coding: &coding, into: &decoded) {
            for ch in 0..<set.channels {
              let range = (segment * layout.segmentSamples)..<((segment + 1) * layout.segmentSamples)
              for n in range { decoded.bands[band].msb[ch][n] = 0 }
              if !decoded.bands[band].lsb[ch].isEmpty { for n in range { decoded.bands[band].lsb[ch][n] = 0 } }
            }
          }
        }
      }
      for band in decoded.bands.indices { reconstruct(&decoded.bands[band].msb, band: set.bands[band]) }
      if layout.scalableLsbs { decoded.assemble(band: 0) }
      for band in decoded.bands.indices.dropFirst() { decoded.assemble(band: band) }
      decoded.assembleFrequencyBands(carry: &carry[k])
      out.append(decoded)
    }
    return out
  }
}
