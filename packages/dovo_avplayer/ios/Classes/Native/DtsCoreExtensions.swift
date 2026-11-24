// OWNER: NAT-05
//
// The core extensions of Dovo's own DTS core decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a;
// ETSI TS 102 114 V1.6.1 clause 6), decoded into the core's subband samples before synthesis:
//   • XCH — the DTS-ES 6.1 centre surround, coded like a sixth core channel at the end of the
//     core frame (its embedded downmix into the surrounds is undone at playback);
//   • XXCH — up to two further channels (6.1 / 7.1), in the core frame or the extension substream,
//     with an optional embedded downmix into the core channels;
//   • XBR — extra bit rate residuals added to the core subbands (DTS-HD High Resolution Audio);
//   • X96 — the upper 32 bands of a 96 kHz signal (and residuals of the lower 32), synthesized
//     with the 64-band bank.
// The reference decoder's integer arithmetic is followed throughout, so the output stays bit-exact.

import Foundation

extension DtsCoreDecoder {
  /// Where the core substream's extension starts, in bits (0 when it has none).
  struct CoreExtensionPositions {
    var xch = 0
    var xxch = 0
    var x96 = 0
  }

  static let xchSync: UInt32 = 0x5A5A_5A5A
  static let xxchSync: UInt32 = 0x4700_4A03
  static let x96Sync: UInt32 = 0x1D95_F262
  static let xbrSync: UInt32 = 0x655E_315E
  private static let auxiliarySync: UInt32 = 0x9A11_05A0
  /// Rows of each primary downmix type (auxiliary data).
  private static let downmixRows = [1, 2, 2, 3, 3, 4, 4]

  // MARK: Locating

  /// Skips the optional information after the core audio data ([b] at its end) and finds the
  /// extension the header announces. Sync words sit on 4-byte boundaries and are searched from the
  /// end of the frame backwards (a sync pattern can occur inside audio data); each candidate must
  /// agree with the frame size or its header checksum.
  func locateExtensions(_ h: DtsCoreHeader, bytes: [UInt8], _ b: inout NativeBits) -> CoreExtensionPositions {
    var found = CoreExtensionPositions()
    if h.timeStamp { b.skip(32) }
    if h.auxiliary { skipAuxiliary(h, &b) }
    guard let type = h.extensionId else { return found }
    func word(_ i: Int) -> UInt32 {
      UInt32(bytes[4 * i]) << 24 | UInt32(bytes[4 * i + 1]) << 16 | UInt32(bytes[4 * i + 2]) << 8 | UInt32(bytes[4 * i + 3])
    }
    let last = b.position / 32
    var sync = min(h.frameSize / 4, bytes.count / 4) - 1
    var next: UInt32 = 0
    while sync >= last, sync >= 0 {
      let w = word(sync)
      switch type {
      case 0 where w == Self.xchSync:
        let size = Int(next >> 22) + 1, distance = h.frameSize - sync * 4
        if size >= 96, size == distance || size - 1 == distance, next >> 15 & 0x7F == 0x08 {
          found.xch = sync * 32 + 49
          return found
        }
      case 2 where w == Self.x96Sync:
        let size = Int(next >> 20) + 1, distance = h.frameSize - sync * 4
        if size >= 96, size == distance {
          found.x96 = sync * 32 + 44
          return found
        }
      case 6 where w == Self.xxchSync:
        let size = Int(next >> 26) + 1, distance = bytes.count - sync * 4
        if size >= 11, size <= distance, DtsCrc.valid(bytes, from: (sync + 1) * 4, to: (sync + 1) * 4 + size - 4) {
          found.xxch = sync * 32
          return found
        }
      default:
        break
      }
      next = w
      sync -= 1
    }
    return found
  }

  /// Auxiliary data (§5.7.2): a 4-byte aligned block with a time stamp and downmix coefficients
  /// (stereo downmix is not used here).
  private func skipAuxiliary(_ h: DtsCoreHeader, _ b: inout NativeBits) {
    b.skip(6) // byte count (not to be trusted)
    b.skip(-b.position & 31)
    guard b.read(32) == Self.auxiliarySync else { return }
    if b.bit() { b.skip(47) }
    if b.bit() {
      let type = Int(b.read(3))
      guard type < Self.downmixRows.count else { return }
      b.skip(Self.downmixRows[type] * (DtsCoreHeader.amodeChannels[h.amode] + (h.lfe ? 1 : 0)) * 9)
    }
    b.skip(-b.position & 7)
    b.skip(16)
  }

  // MARK: Dispatch

  /// Parses the extensions of the frame: extra channels (extension substream XXCH, else XXCH or XCH
  /// in the core substream), XBR, and X96 unless [lossless]. A damaged extension is left out (a
  /// damaged channel set reverts to the core's channels).
  func parseExtensions(_ h: DtsCoreHeader, bytes: [UInt8], asset: DtsExtensionSubstream.Asset?,
                       found: CoreExtensionPositions, lossless: Bool) {
    func reader(_ range: DtsExtensionSubstream.Range?) -> NativeBits? {
      guard let range, range.offset >= 0, range.size > 0, range.offset + range.size <= bytes.count else { return nil }
      source = Array(bytes[range.offset..<(range.offset + range.size)])
      return NativeBits(source)
    }
    func coreReader(_ position: Int) -> NativeBits {
      source = bytes
      return NativeBits(bytes, bitOffset: position)
    }

    var channels: (kind: Extensions, ok: Bool)?
    if var b = reader(asset?.xxch) {
      channels = (.xxch, parseXxch(h, &b))
    } else if found.xxch > 0 {
      var b = coreReader(found.xxch)
      channels = (.coreXxch, parseXxch(h, &b))
    } else if found.xch > 0 {
      var b = coreReader(found.xch)
      channels = (.xch, parseXch(h, &b))
    }
    if let channels {
      if channels.ok {
        extensions.insert(channels.kind)
      } else {
        primaryChannels = DtsCoreHeader.amodeChannels[h.amode]
        mask = DtsSpeakerMask.coreMask(amode: h.amode) | (h.lfe ? 1 << DtsSpeakerMask.lfe : 0)
      }
    }
    if var b = reader(asset?.xbr), parseXbr(h, &b) { extensions.insert(.xbr) }
    guard !lossless else { return }
    if var b = reader(asset?.x96) {
      if parseX96(h, exss: true, &b) { extensions.insert(.x96) }
    } else if found.x96 > 0 {
      var b = coreReader(found.x96)
      if parseX96(h, exss: false, &b) { extensions.insert(.coreX96) }
    }
  }

  // MARK: XCH and XXCH

  /// The XCH channel set (§6.1): one more channel, the centre surround, up to the end of the core
  /// frame.
  private func parseXch(_ h: DtsCoreHeader, _ b: inout NativeBits) -> Bool {
    guard mask >> DtsSpeakerMask.centerSurround & 1 == 0,
          parseFrameData(h, .xch, base: primaryChannels, &b) else { return false }
    return seek(&b, to: h.frameSize * 8)
  }

  /// The XXCH frame (§6.3): its header, then one channel set of up to two channels.
  private func parseXxch(_ h: DtsCoreHeader, _ b: inout NativeBits) -> Bool {
    let start = b.position
    guard b.read(32) == Self.xxchSync else { return false }
    let headerSize = Int(b.read(6)) + 1
    guard DtsCrc.valid(source, fromBit: start + 32, toBit: start + headerSize * 8) else { return false }
    xxch.crcPresent = b.bit()
    xxch.maskBits = Int(b.read(5)) + 1
    guard xxch.maskBits > DtsSpeakerMask.centerSurround, b.read(2) == 0 else { return false } // one channel set
    let setSize = Int(b.read(14)) + 1
    xxch.coreMask = Int(b.read(xxch.maskBits))
    // The core's surrounds may be side surrounds in a 7.1 layout.
    var coreMask = mask
    let ls = 1 << DtsSpeakerMask.leftSurround, rs = 1 << DtsSpeakerMask.rightSurround
    let lss = 1 << DtsSpeakerMask.leftSide, rss = 1 << DtsSpeakerMask.rightSide
    if coreMask & ls != 0, xxch.coreMask & lss != 0 { coreMask = coreMask & ~ls | lss }
    if coreMask & rs != 0, xxch.coreMask & rss != 0 { coreMask = coreMask & ~rs | rss }
    guard coreMask == xxch.coreMask, seek(&b, to: start + headerSize * 8),
          parseFrameData(h, .xxch, base: primaryChannels, &b) else { return false }
    return seek(&b, to: start + (headerSize + setSize) * 8)
  }

  // MARK: XBR

  /// The XBR frame (§6.4): residuals for the core subbands of each channel set.
  private func parseXbr(_ h: DtsCoreHeader, _ b: inout NativeBits) -> Bool {
    let start = b.position
    guard b.read(32) == Self.xbrSync else { return false }
    let headerSize = Int(b.read(6)) + 1
    guard DtsCrc.valid(source, fromBit: start + 32, toBit: start + headerSize * 8) else { return false }
    let sets = Int(b.read(2)) + 1
    let sizes = (0..<sets).map { _ in Int(b.read(14)) + 1 }
    let transitions = b.bit()
    var setChannels: [Int] = []
    var bands: [Int] = []
    for _ in 0..<sets {
      let count = Int(b.read(3)) + 1
      let bits = Int(b.read(2)) + 5
      setChannels.append(count)
      for _ in 0..<count {
        let active = Int(b.read(bits)) + 1
        guard active <= Self.bands else { return false }
        bands.append(active)
      }
    }
    guard seek(&b, to: start + headerSize * 8) else { return false }
    var base = 0
    for k in 0..<sets {
      let setStart = b.position
      if base + setChannels[k] <= primaryChannels {
        var position = 0
        for sf in 0..<subframes {
          guard parseXbrSubframe(h, sf, channels: base..<(base + setChannels[k]), bands: bands,
                                 transitions: transitions, position: &position, &b) else { return false }
        }
      }
      base += setChannels[k]
      guard seek(&b, to: setStart + sizes[k] * 8) else { return false }
    }
    return true
  }

  /// One subframe of an XBR channel set: bit allocation, scale factors and residual samples (block
  /// codes or plain words, lossless step sizes), added to the core subbands.
  private func parseXbrSubframe(_ h: DtsCoreHeader, _ sf: Int, channels: Range<Int>, bands: [Int],
                                transitions: Bool, position: inout Int, _ b: inout NativeBits) -> Bool {
    let samples = subsubframes[sf] * 8
    guard position + samples <= h.blocks, b.bitsLeft >= 0 else { return false }
    var allocationBits = [Int](repeating: 0, count: Self.maxChannels)
    var allocation = [Int](repeating: 0, count: Self.maxChannels * Self.bands)
    var scaleBits = [Int](repeating: 0, count: Self.maxChannels)
    var scales = [Int32](repeating: 0, count: Self.maxChannels * Self.bands * 2)
    for ch in channels { allocationBits[ch] = Int(b.read(2)) + 2 }
    for ch in channels {
      for band in 0..<bands[ch] {
        let abits = Int(b.read(allocationBits[ch]))
        guard abits <= 26 else { return false }
        allocation[ch * Self.bands + band] = abits
      }
    }
    for ch in channels {
      scaleBits[ch] = Int(b.read(3))
      guard scaleBits[ch] > 0 else { return false }
    }
    for ch in channels {
      let table = scaleBook[ch] > 5 ? DtsTables.scale7 : DtsTables.scale6
      for band in 0..<bands[ch] where allocation[ch * Self.bands + band] > 0 {
        let i0 = Int(b.read(scaleBits[ch]))
        guard i0 < table.count else { return false }
        scales[(ch * Self.bands + band) * 2] = table[i0]
        if transitions && transitionMode[transitionIndex(sf, ch, band)] > 0 {
          let i1 = Int(b.read(scaleBits[ch]))
          guard i1 < table.count else { return false }
          scales[(ch * Self.bands + band) * 2 + 1] = table[i1]
        }
      }
    }
    var o = position
    for ssf in 0..<subsubframes[sf] {
      for ch in channels {
        guard b.bitsLeft >= 0 else { return false }
        for band in 0..<bands[ch] {
          let abits = allocation[ch * Self.bands + band]
          if abits > 7 {
            for m in 0..<8 { quantized[m] = b.readSigned(abits - 3) }
          } else if abits > 0 {
            guard blockCode(abits, &b) else { return false }
          } else {
            continue
          }
          let t = transitions ? transitionMode[transitionIndex(sf, ch, band)] : 0
          let scale = scales[(ch * Self.bands + band) * 2 + (t == 0 || ssf < t ? 0 : 1)]
          Self.dequantize(quantized, step: DtsTables.stepLossless[abits], scale: scale, into: &subband,
                          at: index(ch, band) + o, residual: true)
        }
      }
      if ssf == subsubframes[sf] - 1 || h.syncEverySubsubframe {
        guard b.read(16) == 0xFFFF else { return false } // DSYNC
      }
      o += 8
    }
    position = o
    return true
  }

  // MARK: X96

  /// The X96 frame (§6.2): in the core substream one channel set for every primary channel; in the
  /// extension substream a header and up to four channel sets.
  private func parseX96(_ h: DtsCoreHeader, exss: Bool, _ b: inout NativeBits) -> Bool {
    if !exss {
      x96.revision = Int(b.read(4))
      guard (1...8).contains(x96.revision) else { return false }
      x96.crcPresent = false
      x96.channels = primaryChannels
      if !h.predictorHistory { eraseX96History() }
      guard parseX96FrameData(h, exss: false, base: 0, &b) else { return false }
      return seek(&b, to: h.frameSize * 8)
    }
    let start = b.position
    guard b.read(32) == Self.x96Sync else { return false }
    let headerSize = Int(b.read(6)) + 1
    guard DtsCrc.valid(source, fromBit: start + 32, toBit: start + headerSize * 8) else { return false }
    x96.revision = Int(b.read(4))
    guard (1...8).contains(x96.revision) else { return false }
    x96.crcPresent = b.bit()
    let sets = Int(b.read(2)) + 1
    let sizes = (0..<sets).map { _ in Int(b.read(12)) + 1 }
    let setChannels = (0..<sets).map { _ in Int(b.read(3)) + 1 }
    guard seek(&b, to: start + headerSize * 8) else { return false }
    if !h.predictorHistory { eraseX96History() }
    x96.channels = 0
    var base = 0
    for k in 0..<sets {
      let setStart = b.position
      if base + setChannels[k] <= primaryChannels {
        x96.channels = base + setChannels[k]
        guard parseX96FrameData(h, exss: true, base: base, &b) else { return false }
      }
      base += setChannels[k]
      guard seek(&b, to: setStart + sizes[k] * 8) else { return false }
    }
    return true
  }

  /// One X96 channel set (channels [base] up to x96.channels): its header and subframes.
  private func parseX96FrameData(_ h: DtsCoreHeader, exss: Bool, base: Int, _ b: inout NativeBits) -> Bool {
    guard parseX96CodingHeader(h, exss: exss, base: base, &b) else { return false }
    var position = 0
    for sf in 0..<subframes {
      guard parseX96SubframeHeader(h, base: base, &b),
            parseX96SubframeAudio(h, sf, base: base, position: &position, &b) else { return false }
    }
    for ch in base..<x96.channels {
      var active = subbandCount[ch]
      if jointIndex[ch] > 0 { active = max(active, subbandCount[jointIndex[ch] - 1]) }
      for band in 0..<Self.x96Bands {
        let o = x96Index(ch, band)
        if band >= x96.firstBand && band < active {
          for k in 0..<Self.history { x96Subband[o - Self.history + k] = x96Subband[o + h.blocks - Self.history + k] }
        } else {
          for k in -Self.history..<h.blocks { x96Subband[o + k] = 0 }
        }
      }
    }
    return true
  }

  private func parseX96CodingHeader(_ h: DtsCoreHeader, exss: Bool, base: Int, _ b: inout NativeBits) -> Bool {
    let start = b.position
    var headerSize = 0
    if exss {
      headerSize = Int(b.read(7)) + 1
      if x96.crcPresent, !DtsCrc.valid(source, fromBit: start, toBit: start + headerSize * 8) { return false }
    }
    x96.highResolution = b.bit()
    if x96.revision < 8 {
      x96.firstBand = Int(b.read(5))
      guard x96.firstBand <= 27 else { return false }
    } else {
      x96.firstBand = Self.bands
    }
    let channels = base..<x96.channels
    for ch in channels {
      subbandCount[ch] = Int(b.read(6)) + 1
      guard subbandCount[ch] >= Self.bands else { return false }
    }
    for ch in channels {
      var n = Int(b.read(3))
      if n > 0, base > 0 { n += base - 1 }
      guard n <= x96.channels else { return false }
      jointIndex[ch] = n
    }
    for ch in channels {
      scaleBook[ch] = Int(b.read(3))
      guard scaleBook[ch] < 6 else { return false }
    }
    for ch in channels { bitAllocationBook[ch] = Int(b.read(3)) }
    for n in 0..<(x96.highResolution ? 10 : 6) {
      for ch in channels { quantBook[ch * 10 + n] = Int(b.read(DtsCodebooks.selectBits[n])) }
    }
    if exss { return seek(&b, to: start + headerSize * 8) }
    if h.crcPresent { b.skip(16) }
    return true
  }

  /// X96 side information: prediction, bit allocation (Huffman differences or plain), a scale
  /// factor for every coded band (allocated or not) and joint scales.
  private func parseX96SubframeHeader(_ h: DtsCoreHeader, base: Int, _ b: inout NativeBits) -> Bool {
    guard b.bitsLeft >= 0 else { return false }
    let channels = base..<x96.channels, first = x96.firstBand
    for ch in channels {
      for band in first..<max(first, subbandCount[ch]) { predictionMode[ch * Self.x96Bands + band] = b.bit() }
    }
    for ch in channels {
      for band in first..<max(first, subbandCount[ch]) where predictionMode[ch * Self.x96Bands + band] {
        predictionVector[ch * Self.x96Bands + band] = Int(b.read(12))
      }
    }
    let highResolution = x96.highResolution
    let books = DtsCodebooks.quant[highResolution ? 8 : 6]
    for ch in channels {
      let book = bitAllocationBook[ch]
      var abits = 0
      for band in first..<max(first, subbandCount[ch]) {
        if book < books.count { abits += Int(books[book].decode(&b)) } else { abits = Int(b.read(highResolution ? 4 : 3)) }
        guard abits >= 0, abits <= (highResolution ? 15 : 7) else { return false }
        bitAllocation[ch * Self.x96Bands + band] = abits
      }
    }
    for ch in channels {
      var index = 0
      for band in first..<max(first, subbandCount[ch]) {
        guard let s = scale(&index, book: scaleBook[ch], &b) else { return false }
        scaleFactors[ch * Self.x96Bands + band] = s
      }
    }
    guard parseJointScales(channels, &b) else { return false }
    if h.crcPresent { b.skip(16) }
    return true
  }

  /// X96 audio data: noise for unallocated bands, VQ bands (16 samples per vector), then the
  /// quantized bands (allocation − 1 is the ABITS), inverse ADPCM and joint bands.
  private func parseX96SubframeAudio(_ h: DtsCoreHeader, _ sf: Int, base: Int, position: inout Int,
                                     _ b: inout NativeBits) -> Bool {
    let samples = subsubframes[sf] * 8
    guard position + samples <= h.blocks, b.bitsLeft >= 0 else { return false }
    let channels = base..<x96.channels, first = x96.firstBand
    for ch in channels {
      for band in first..<max(first, subbandCount[ch]) {
        let o = x96Index(ch, band) + position
        let scale = scaleFactors[ch * Self.x96Bands + band]
        switch bitAllocation[ch * Self.x96Bands + band] {
        case 0:
          if scale <= 1 {
            for n in 0..<samples { x96Subband[o + n] = 0 }
          } else {
            for n in 0..<samples { x96Subband[o + n] = DtsFixed.mul(nextRandom(), scale, 31) }
          }
        case 1:
          var k = 0
          for ssf in 0..<((subsubframes[sf] + 1) / 2) {
            let vector = Int(b.read(10)) * 32
            for n in 0..<min(samples - ssf * 16, 16) {
              x96Subband[o + k] = DtsFixed.clip23((Int64(DtsTables.highFreqVQ[vector + n]) * Int64(scale) + 8) >> 4)
              k += 1
            }
          }
        default:
          break
        }
      }
    }

    let steps = h.rateIndex == 31 ? DtsTables.stepLossless : DtsTables.stepLossy
    var o = position
    for ssf in 0..<subsubframes[sf] {
      for ch in channels {
        guard b.bitsLeft >= 0 else { return false }
        for band in first..<max(first, subbandCount[ch]) {
          let abits = bitAllocation[ch * Self.x96Bands + band] - 1
          guard abits >= 1 else { continue }
          guard extract(abits, channel: ch, &b) != nil else { return false }
          Self.dequantize(quantized, step: steps[abits], scale: scaleFactors[ch * Self.x96Bands + band],
                          into: &x96Subband, at: x96Index(ch, band) + o, residual: false)
        }
      }
      if ssf == subsubframes[sf] - 1 || h.syncEverySubsubframe {
        guard b.read(16) == 0xFFFF else { return false } // DSYNC
      }
      o += 8
    }

    for ch in channels {
      for band in first..<max(first, subbandCount[ch]) where predictionMode[ch * Self.x96Bands + band] {
        Self.inverseAdpcm(&x96Subband, at: x96Index(ch, band) + position, count: samples,
                          vector: predictionVector[ch * Self.x96Bands + band])
      }
    }
    for ch in channels where jointIndex[ch] > 0 {
      let source = jointIndex[ch] - 1
      for band in subbandCount[ch]..<max(subbandCount[ch], subbandCount[source]) {
        Self.joint(&x96Subband, to: x96Index(ch, band) + position, from: x96Index(source, band) + position,
                   count: samples, scale: jointScales[ch * Self.x96Bands + band])
      }
    }
    position = o
    return true
  }

  /// The noise of unallocated X96 bands: a linear congruential generator, −2^30 ..< 2^30.
  private func nextRandom() -> Int32 {
    x96.random = 1_103_515_245 &* x96.random &+ 12_345
    return Int32(x96.random & 0x7FFF_FFFF) - 0x4000_0000
  }
}
