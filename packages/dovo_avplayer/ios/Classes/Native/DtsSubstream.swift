// OWNER: NAT-05
//
// The DTS-HD extension substream (ETSI TS 102 114 §7.4–7.5): its header and the audio asset
// descriptors that say where each coding component (a core, the XBR, XXCH and X96 core extensions,
// XLL lossless, ...) sits inside the substream. A Matroska `A_DTS` block of a DTS-HD stream holds one core frame followed by one
// extension substream.

import Foundation

/// One extension substream and the coding components of its assets.
struct DtsExtensionSubstream {
  static let sync: UInt32 = 0x6458_2025

  /// A byte range inside the packet.
  struct Range {
    let offset: Int
    let size: Int
  }

  /// The XLL component of an asset and how its frames are buffered.
  struct Lossless {
    let range: Range
    /// Peak bit rate smoothing: XLL frames are split over substreams and decoded from a buffer of
    /// this many bytes, [initialDelay] substreams late; the first frame starts [syncOffset] bytes
    /// into this component. Nil for streams whose every XLL frame sits whole in its substream.
    let buffering: (bytes: Int, initialDelay: Int, syncOffset: Int)?
  }

  struct Asset {
    let range: Range
    /// A core frame carried in the extension substream itself (no backward-compatible core).
    let core: Range?
    /// Core extensions in the extension substream: extra bit rate residuals, extra channels and
    /// the 96 kHz band.
    let xbr: Range?
    let xxch: Range?
    let x96: Range?
    let lossless: Lossless?
    /// Each channel feeds one speaker (false for sound-field representations).
    let oneToOne: Bool

    /// The asset with every byte range moved by [delta] (for a reader that starts [−delta] bytes
    /// into the packet).
    func shifted(by delta: Int) -> Asset {
      func move(_ r: Range?) -> Range? { r.map { Range(offset: $0.offset + delta, size: $0.size) } }
      return Asset(range: move(range)!, core: move(core), xbr: move(xbr), xxch: move(xxch), x96: move(x96),
                   lossless: lossless.map { Lossless(range: move($0.range)!, buffering: $0.buffering) },
                   oneToOne: oneToOne)
    }
  }

  let offset: Int
  let size: Int
  let assets: [Asset]

  /// Speakers named by a Table 7-10 mask (pairs count twice).
  static func speakerCount(_ mask: Int) -> Int {
    let pairs = 0x2 | 0x4 | 0x20 | 0x40 | 0x200 | 0x400 | 0x800 | 0x2000 | 0x8000
    return (mask.nonzeroBitCount) + (mask & pairs).nonzeroBitCount
  }

  /// The substream at [offset] in [data], or nil when there is none.
  static func parse(_ data: Data, at offset: Int) -> DtsExtensionSubstream? {
    guard offset + 16 <= data.count else { return nil }
    var b = NativeBits(data, offset: offset)
    guard b.read(32) == sync else { return nil }
    b.skip(8) // UserDefinedBits
    let index = Int(b.read(2))
    let wide = b.bit()
    let headerSize = Int(b.read(wide ? 12 : 8)) + 1
    let sizeBits = wide ? 20 : 16
    let size = Int(b.read(sizeBits)) + 1
    guard headerSize <= size, offset + size <= data.count else { return nil }

    var presentations = 1, assetCount = 1
    var mixOutputs: [Int] = []
    let staticFields = b.bit()
    if staticFields {
      b.skip(2) // nuRefClockCode
      b.skip(3) // nuExSSFrameDurationCode
      if b.bit() { b.skip(36) } // time stamp
      presentations = Int(b.read(3)) + 1
      assetCount = Int(b.read(3)) + 1
      var activeSubstreams: [Int] = []
      for _ in 0..<presentations { activeSubstreams.append(Int(b.read(index + 1))) }
      for p in 0..<presentations {
        for s in 0...index where activeSubstreams[p] >> s & 1 == 1 { b.skip(8) }
      }
      if b.bit() { // bMixMetadataEnbl
        b.skip(2) // nuMixMetadataAdjLevel
        let maskBits = (Int(b.read(2)) + 1) << 2
        for _ in 0..<(Int(b.read(2)) + 1) { mixOutputs.append(speakerCount(Int(b.read(maskBits)))) }
      }
    }
    var assetSizes: [Int] = []
    for _ in 0..<assetCount { assetSizes.append(Int(b.read(sizeBits)) + 1) }

    var assets: [Asset] = []
    var assetOffset = offset + headerSize
    for k in 0..<assetCount {
      let start = b.position
      guard let descriptor = parseAsset(&b, staticFields: staticFields, mixOutputs: mixOutputs, sizeBits: sizeBits,
                                        at: assetOffset) else { return nil }
      let descriptorSize = descriptor.descriptorSize
      b.seek(toBit: start + descriptorSize * 8)
      assets.append(Asset(range: Range(offset: assetOffset, size: assetSizes[k]), core: descriptor.core,
                          xbr: descriptor.xbr, xxch: descriptor.xxch, x96: descriptor.x96,
                          lossless: descriptor.lossless, oneToOne: descriptor.oneToOne))
      assetOffset += assetSizes[k]
    }
    return DtsExtensionSubstream(offset: offset, size: size, assets: assets)
  }

  private struct Descriptor {
    let descriptorSize: Int
    let core: Range?
    var xbr: Range?
    var xxch: Range?
    var x96: Range?
    let lossless: Lossless?
    let oneToOne: Bool
  }

  /// One audio asset descriptor (table 7-5) for the asset whose data starts at [dataOffset].
  private static func parseAsset(_ b: inout NativeBits, staticFields: Bool, mixOutputs: [Int], sizeBits: Int,
                                 at dataOffset: Int) -> Descriptor? {
    let descriptorSize = Int(b.read(9)) + 1
    b.skip(3) // nuAssetIndex
    var stereoDownmix = false, sixChannelDownmix = false, oneToOne = true
    var totalChannels = 0
    if staticFields {
      if b.bit() { b.skip(4) } // asset type
      if b.bit() { b.skip(24) } // language
      if b.bit() { b.skip((Int(b.read(10)) + 1) * 8) } // info text
      b.skip(5) // nuBitResolution
      b.skip(4) // nuMaxSampleRate
      totalChannels = Int(b.read(8)) + 1
      oneToOne = b.bit()
      if oneToOne {
        if totalChannels > 2 { stereoDownmix = b.bit() }
        if totalChannels > 6 { sixChannelDownmix = b.bit() }
        var maskBits = 0
        if b.bit() { // bSpkrMaskEnabled
          maskBits = (Int(b.read(2)) + 1) << 2
          b.skip(maskBits) // nuSpkrActivityMask
        }
        let remapSets = Int(b.read(3))
        var layouts: [Int] = []
        for _ in 0..<remapSets { layouts.append(Int(b.read(maskBits))) }
        for set in 0..<remapSets {
          let decoded = Int(b.read(5)) + 1
          for _ in 0..<speakerCount(layouts[set]) {
            let coefficients = Int(b.read(decoded)).nonzeroBitCount
            b.skip(coefficients * 5)
          }
        }
      } else {
        b.skip(3) // nuRepresentationType
      }
    }
    let drc = b.bit()
    if drc { b.skip(8) }
    if b.bit() { b.skip(5) } // dialogue normalisation
    if drc && stereoDownmix { b.skip(8) }
    let mixMetadata = !mixOutputs.isEmpty && b.bit()
    if mixMetadata {
      b.skip(1) // bExternalMixFlag
      b.skip(6) // nuPostMixGainAdjCode
      let mixerDrc = Int(b.read(2))
      b.skip(mixerDrc < 3 ? 3 : 8)
      let perChannel = b.bit()
      for outputs in mixOutputs { b.skip(perChannel ? outputs * 6 : 6) }
      var downmixes = [totalChannels]
      if sixChannelDownmix { downmixes.append(6) }
      if stereoDownmix { downmixes.append(2) }
      for outputs in mixOutputs {
        for channels in downmixes {
          for _ in 0..<channels { b.skip(Int(b.read(outputs)).nonzeroBitCount * 6) }
        }
      }
    }

    // Coding components, laid out in this order inside the asset.
    var cursor = dataOffset
    var core: Range?
    var xbr: Range?, xxch: Range?, x96: Range?
    var lossless: Lossless?
    func component(_ bits: Int) -> Range {
      let range = Range(offset: cursor, size: Int(b.read(bits)) + 1)
      cursor += range.size
      return range
    }
    func losslessField() -> Lossless {
      let size = Int(b.read(sizeBits)) + 1
      var buffering: (Int, Int, Int)?
      if b.bit() { // bExSSXLLSyncPresent
        let kilobytes = Int(b.read(4)) << 4
        let delayBits = Int(b.read(5)) + 1
        let delay = Int(b.read(delayBits))
        let syncOffset = Int(b.read(sizeBits))
        buffering = (kilobytes * 1024, delay, syncOffset)
      }
      return Lossless(range: Range(offset: 0, size: size), buffering: buffering)
    }
    switch Int(b.read(2)) {
    case 0:
      let mask = Int(b.read(12))
      if mask & 0x010 != 0 {
        let size = Int(b.read(14)) + 1
        if b.bit() { b.skip(2) }
        core = Range(offset: cursor, size: size)
        cursor += size
      }
      if mask & 0x020 != 0 { xbr = component(14) }
      if mask & 0x040 != 0 { xxch = component(14) }
      if mask & 0x080 != 0 { x96 = component(12) }
      if mask & 0x100 != 0 { // LBR
        cursor += Int(b.read(14)) + 1
        if b.bit() { b.skip(2) }
      }
      if mask & 0x200 != 0 {
        let field = losslessField()
        lossless = Lossless(range: Range(offset: cursor, size: field.range.size), buffering: field.buffering)
      }
    case 1:
      let field = losslessField()
      lossless = Lossless(range: Range(offset: cursor, size: field.range.size), buffering: field.buffering)
    default:
      break // LBR-only and auxiliary assets carry nothing this decoder plays
    }
    return Descriptor(descriptorSize: descriptorSize, core: core, xbr: xbr, xxch: xxch, x96: x96, lossless: lossless,
                      oneToOne: oneToOne)
  }
}
