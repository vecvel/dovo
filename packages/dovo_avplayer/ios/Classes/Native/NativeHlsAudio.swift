// OWNER: NAT-05
//
// The audio renditions of the HLS packager (AirPlay to a TV, docs/v1.2/player/NATIVE_ENGINE.md
// step 4):
//
// - AAC, AC3 and E-AC3 go to the TV as they are (`mp4a` + `esds`, `ac-3` + `dac3`, `ec-3` + `dec3`,
//   the configuration boxes read from the stream itself).
// - Everything else (TrueHD, DTS and DTS-HD MA, FLAC, Opus, ALAC, MP3…) is decoded by the engine's
//   own decoders and encoded with AudioToolbox to what AirPlay receivers take. Which encoders exist
//   is asked at run time (kAudioFormatProperty_Encoders; iOS ships AC-3 / E-AC-3 encoders on some
//   devices and versions only): multichannel goes to E-AC3, then AC3, then multichannel AAC;
//   mono and stereo go to AAC. Multichannel AAC is 7.1 when the encoder signals the rear pair
//   unambiguously in its AudioSpecificConfig (channelConfiguration 12, or a program config element
//   with front, side and back pairs), since configuration 7 means a front-wide layout
//   (C Lc Rc L R Ls Rs LFE) that receivers would play rear sound from the front; otherwise it is
//   5.1 (configuration 6, C L R Ls Rs LFE) with the back pair folded into the surrounds.
//
// Every packet sits on a fixed grid (packet i starts at sample i × frames-per-packet), so segments
// made on their own and in any order join without gaps. An encoded segment starts its encoder a
// few packets early (the encoder's priming plus warm-up) and keeps only the packets of its own
// time range; rates above 48 kHz are decimated by our own low-pass filter first.

import AudioToolbox
import CoreMedia
import Foundation

/// The HLS media timeline: file time plus this offset, so no decode time is ever negative.
enum NativeHlsTimeline {
  static let offsetNs: Int64 = 10_000_000_000
}

final class NativeHlsAudio {
  let track: MkvTrack
  /// CODECS of the rendition (`mp4a.40.2`, `ac-3`, `ec-3`).
  let codecs: String
  /// The rendition's channel count (the playlist's CHANNELS).
  let channels: Int
  /// The output sample rate, also the track's timescale.
  let rate: Int
  /// Samples per packet (the grid step).
  let framesPerPacket: Int
  /// True when the stream is re-encoded.
  var isTranscoded: Bool { encoder != nil }

  private let format: NativeFormats.Audio
  private let entry: (inout Mp4Bytes) -> Void
  private let encoder: NativeHlsAudioEncoder?
  private let decoder: NativePcmDecoder?
  private let sourceRate: Int
  private let decimation: Int

  /// Builds the rendition from the track and its first packets (the stream headers).
  init?(track: MkvTrack, format: NativeFormats.Audio, probe: [MkvPacket], receiver: NativeHlsReceiver = .tv) {
    self.track = track
    self.format = format
    let id = track.codecId
    let browser = receiver == .browser
    if NativeFormats.isAac(id), let asc = track.codecPrivate, let info = Self.ascInfo(asc),
       !browser || (info.objectType == 2 && (1...2).contains(info.channels)) {
      codecs = "mp4a.40.\(info.objectType)"
      channels = max(1, info.channels > 0 ? info.channels : track.channels)
      rate = info.sampleRate
      framesPerPacket = 1024
      let count = channels, sampleRate = rate
      entry = { b in Self.writeAudioEntry(&b, "mp4a", channels: count, rate: sampleRate) { b in Self.writeEsds(&b, asc) } }
      encoder = nil
      decoder = nil
      sourceRate = rate
      decimation = 1
      return
    }
    if !browser, id == "A_AC3", let first = probe.first, let h = Ac3Header(first.data) {
      codecs = "ac-3"
      channels = h.channels
      rate = h.sampleRate
      framesPerPacket = 1536
      let count = channels, sampleRate = rate
      entry = { b in Self.writeAudioEntry(&b, "ac-3", channels: count, rate: sampleRate) { b in b.box("dac3") { b in b.bytes(h.dac3) } } }
      encoder = nil
      decoder = nil
      sourceRate = rate
      decimation = 1
      return
    }
    if !browser, id == "A_EAC3", let first = probe.first, let info = Eac3Info(first.data) {
      codecs = "ec-3"
      channels = info.channels
      rate = info.sampleRate
      framesPerPacket = info.framesPerPacket
      let count = channels, sampleRate = rate
      entry = { b in Self.writeAudioEntry(&b, "ec-3", channels: count, rate: sampleRate) { b in b.box("dec3") { b in b.bytes(info.dec3) } } }
      encoder = nil
      decoder = nil
      sourceRate = rate
      decimation = 1
      return
    }
    // Re-encode: learn the decoded rate and channels from the first packets.
    guard let probeDecoder = format.makeDecoder() else { return nil }
    var learnedRate = Int(probeDecoder.sampleRate)
    var learnedChannels = probeDecoder.channels
    for p in probe.prefix(48) {
      if let pcm = probeDecoder.decode(p.data, ptsNs: p.ptsNs), let d = CMSampleBufferGetFormatDescription(pcm),
         let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee {
        learnedRate = Int(asbd.mSampleRate)
        learnedChannels = Int(asbd.mChannelsPerFrame)
        break
      }
    }
    guard learnedRate > 0, learnedChannels > 0 else { return nil }
    var outRate = learnedRate
    var factor = 1
    if learnedRate > 48000 {
      if learnedRate % 48000 == 0 { factor = learnedRate / 48000 } else if learnedRate % 44100 == 0 { factor = learnedRate / 44100 } else { return nil }
      outRate = learnedRate / factor
    }
    guard let made = NativeHlsAudioEncoder.make(sourceChannels: learnedChannels, rate: outRate, stereoAac: browser),
          let decoder = format.makeDecoder() else { return nil }
    encoder = made
    self.decoder = decoder
    sourceRate = learnedRate
    decimation = factor
    codecs = made.codecs
    channels = made.config.channels
    rate = outRate
    framesPerPacket = made.framesPerPacket
    let config = made.config, entryBox = made.entryBox
    let sampleRate = rate
    entry = { b in Self.writeAudioEntry(&b, config.fourcc, channels: config.channels, rate: sampleRate, children: entryBox) }
  }

  func initSegment() -> Data {
    NativeFmp4.initSegment(handler: .audio, timescale: rate, language: track.language) { b in entry(&b) }
  }

  // MARK: - Segments

  /// The first grid packet starting at or after [ns] (file time).
  private func gridIndex(atOrAfter ns: Int64) -> Int64 {
    let f = Int64(framesPerPacket)
    let samples = (Double(ns) * Double(rate) / 1e9).rounded(.up)
    return (Int64(samples) + f - 1) / f
  }

  private var offsetSamples: Int64 { NativeHlsTimeline.offsetNs * Int64(rate) / 1_000_000_000 }

  /// The file-time span of packets this rendition needs to make the segment [startNs, endNs).
  func readWindow(startNs: Int64, endNs: Int64) -> (from: Int64, to: Int64) {
    guard let encoder else { return (startNs - 50_000_000, endNs + 50_000_000) }
    let f = Int64(framesPerPacket)
    let i0 = gridIndex(atOrAfter: startNs), i1 = gridIndex(atOrAfter: endNs)
    let lead = (Int64(encoder.warmupPackets) * f + Int64(encoder.primingFrames)) * 1_000_000_000 / Int64(rate)
    let tail = (3 * f + Int64(encoder.primingFrames)) * 1_000_000_000 / Int64(rate)
    let from = i0 * f * 1_000_000_000 / Int64(rate) - lead - 250_000_000
    let to = i1 * f * 1_000_000_000 / Int64(rate) + tail + 100_000_000
    return (from, to)
  }

  /// The samples of segment [startNs, endNs) from [packets] (this track's, storage order).
  func samples(_ packets: [MkvPacket], startNs: Int64, endNs: Int64) -> [Fmp4Sample] {
    encoder == nil ? passthrough(packets, startNs: startNs, endNs: endNs) : transcode(packets, startNs: startNs, endNs: endNs)
  }

  private func passthrough(_ packets: [MkvPacket], startNs: Int64, endNs: Int64) -> [Fmp4Sample] {
    let f = Int64(framesPerPacket)
    let i0 = gridIndex(atOrAfter: startNs), i1 = gridIndex(atOrAfter: endNs)
    var placed: [(Int64, Data)] = []
    var last = Int64.min
    for p in packets {
      let pts = p.ptsNs - format.delayNs
      let i = Int64((Double(pts) * Double(rate) / 1e9 / Double(f)).rounded())
      guard i >= i0, i < i1, i > last else { continue }
      last = i
      placed.append((i, p.data))
    }
    var out: [Fmp4Sample] = []
    out.reserveCapacity(placed.count)
    for (k, (i, data)) in placed.enumerated() {
      // A gap in the stream stretches the packet before it, so the timeline stays exact.
      let next = k + 1 < placed.count ? placed[k + 1].0 : i + 1
      out.append(Fmp4Sample(data: data, dts: offsetSamples + i * f, duration: Int((next - i) * f),
                            compositionOffset: 0, keyframe: true))
    }
    return out
  }

  private func transcode(_ packets: [MkvPacket], startNs: Int64, endNs: Int64) -> [Fmp4Sample] {
    guard let encoder, let decoder else { return [] }
    let f = Int64(framesPerPacket)
    let i0 = gridIndex(atOrAfter: startNs), i1 = gridIndex(atOrAfter: endNs)
    guard i1 > i0 else { return [] }
    // Encoder input starts so that its packet [warmup] begins exactly on grid packet i0.
    let start = (i0 - Int64(encoder.warmupPackets)) * f + Int64(encoder.primingFrames)
    let count = Int((i1 - i0 + Int64(encoder.warmupPackets) + 3) * f)

    // Decode into a span at the source rate, already in the encoder's channel order.
    decoder.reset()
    let factor = Int64(decimation)
    let margin = Int64(NativeDecimator.halfTaps(decimation))
    let sourceStart = start * factor - margin
    let sourceCount = count * Int(factor) + 2 * Int(margin)
    var span = [Float](repeating: 0, count: sourceCount * encoder.config.channels)
    var expected: Int64?
    var mixer: NativeChannelMixer?
    for p in packets {
      let pts = p.ptsNs - format.delayNs
      guard let pcm = decoder.decode(p.data, ptsNs: pts), let description = CMSampleBufferGetFormatDescription(pcm),
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
            Int(asbd.mSampleRate) == sourceRate, asbd.mFormatID == kAudioFormatLinearPCM,
            asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { continue }
      let inChannels = Int(asbd.mChannelsPerFrame)
      let frames = CMSampleBufferGetNumSamples(pcm)
      guard frames > 0, inChannels > 0, let block = CMSampleBufferGetDataBuffer(pcm) else { continue }
      if mixer?.inputChannels != inChannels {
        mixer = NativeChannelMixer(input: NativeChannelMixer.labels(of: description, channels: inChannels),
                                   target: encoder.config.layout)
      }
      // Contiguous with the packet before unless the stream jumps (within 40 ms counts as joined).
      var position = Int64((Double(pts) * Double(sourceRate) / 1e9).rounded())
      if let e = expected, abs(position - e) < Int64(sourceRate / 25) { position = e }
      expected = position + Int64(frames)
      let from = position - sourceStart
      guard from + Int64(frames) > 0, from < Int64(sourceCount) else { continue }
      var raw = [Float](repeating: 0, count: frames * inChannels)
      let ok = raw.withUnsafeMutableBytes { buffer -> Bool in
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: min(buffer.count, CMBlockBufferGetDataLength(block)),
                                   destination: buffer.baseAddress!) == noErr
      }
      guard ok, let mixer else { continue }
      mixer.mix(raw, frames: frames, into: &span, at: Int(from), spanFrames: sourceCount)
    }
    let pcm = decimation > 1
      ? NativeDecimator.decimate(span, channels: encoder.config.channels, factor: decimation, margin: Int(margin), outFrames: count)
      : span
    let encoded = encoder.encode(pcm, frames: count, packets: Int(i1 - i0) + encoder.warmupPackets)
    var out: [Fmp4Sample] = []
    for (k, data) in encoded.enumerated() where k >= encoder.warmupPackets {
      let i = i0 + Int64(k - encoder.warmupPackets)
      guard i < i1 else { break }
      out.append(Fmp4Sample(data: data, dts: offsetSamples + i * f, duration: Int(f), compositionOffset: 0, keyframe: true))
    }
    return out
  }

  // MARK: - Boxes

  static func writeAudioEntry(_ b: inout Mp4Bytes, _ fourcc: String, channels: Int, rate: Int,
                              children: (inout Mp4Bytes) -> Void) {
    b.box(fourcc) { b in
      b.zeros(6); b.u16(1)
      b.zeros(8)
      b.u16(channels); b.u16(16)
      b.u16(0); b.u16(0)
      b.u32(min(rate, 0xFFFF) << 16)
      children(&b)
    }
  }

  /// `esds` with an MPEG-4 audio decoder config of [asc] and the SL config descriptor.
  static func writeEsds(_ b: inout Mp4Bytes, _ asc: Data) {
    func descriptor(_ b: inout Mp4Bytes, _ tag: UInt8, _ size: Int) {
      b.u8(tag)
      b.u8(UInt8(0x80 | (size >> 21) & 0x7F)); b.u8(UInt8(0x80 | (size >> 14) & 0x7F))
      b.u8(UInt8(0x80 | (size >> 7) & 0x7F)); b.u8(UInt8(size & 0x7F))
    }
    b.fullBox("esds") { b in
      let decoderSpecific = 5 + asc.count
      let decoderConfig = 13 + decoderSpecific
      descriptor(&b, 0x03, 3 + 5 + decoderConfig + 5 + 1)
      b.u16(1); b.u8(0) // ES id, flags
      descriptor(&b, 0x04, decoderConfig)
      b.u8(0x40); b.u8(0x15) // MPEG-4 audio, audio stream
      b.u24(0); b.u32(0); b.u32(0) // buffer size, max and average bitrate
      descriptor(&b, 0x05, asc.count)
      b.bytes(asc)
      descriptor(&b, 0x06, 1)
      b.u8(2)
    }
  }

  struct AscInfo {
    let objectType: Int
    let sampleRate: Int
    let channels: Int
  }

  static let aacRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

  static func ascInfo(_ asc: Data) -> AscInfo? {
    var bits = BitReader([UInt8](asc))
    guard var objectType = bits.read(5) else { return nil }
    if objectType == 31 { objectType = 32 + (bits.read(6) ?? 0) }
    guard let index = bits.read(4) else { return nil }
    let rate: Int
    if index == 15 {
      guard let explicit = bits.read(24) else { return nil }
      rate = explicit
    } else {
      guard index < aacRates.count else { return nil }
      rate = aacRates[index]
    }
    let config = bits.read(4) ?? 0
    var channels = config == 7 ? 8 : config
    // Channel configuration 0: a program config element after the GA specific config counts them.
    if config == 0, [1, 2, 3, 4, 6, 7].contains(objectType) {
      _ = bits.read(1) // frame length
      if bits.read(1) == 1 { _ = bits.read(14) } // core coder delay
      _ = bits.read(1) // extension
      channels = Self.pceChannels(&bits) ?? 0
    }
    return AscInfo(objectType: objectType, sampleRate: rate, channels: channels)
  }

  /// The channels of a program config element (ISO/IEC 14496-3 4.4.1.1).
  private static func pceChannels(_ bits: inout BitReader) -> Int? {
    guard bits.read(4) != nil, bits.read(2) != nil, bits.read(4) != nil, let front = bits.read(4), let side = bits.read(4),
          let back = bits.read(4), let lfe = bits.read(2), bits.read(3) != nil, bits.read(4) != nil else { return nil }
    if bits.read(1) == 1 { _ = bits.read(4) } // mono mixdown
    if bits.read(1) == 1 { _ = bits.read(4) } // stereo mixdown
    if bits.read(1) == 1 { _ = bits.read(3) } // matrix mixdown
    var count = lfe
    for _ in 0..<(front + side + back) {
      guard let pair = bits.read(1), bits.read(4) != nil else { return nil }
      count += pair == 1 ? 2 : 1
    }
    return count > 0 ? count : nil
  }
}

// MARK: - AC3 / E-AC3 headers

/// The fields of an AC3 sync frame the `dac3` box carries.
struct Ac3Header {
  let sampleRate: Int
  let channels: Int
  let dac3: [UInt8]

  init?(_ data: Data) {
    let b = [UInt8](data.prefix(16))
    guard b.count >= 8, b[0] == 0x0B, b[1] == 0x77 else { return nil }
    var bits = BitReader(Array(b[4...]))
    guard let fscod = bits.read(2), fscod < 3, let frmsizecod = bits.read(6), let bsid = bits.read(5), bsid <= 10,
          let bsmod = bits.read(3), let acmod = bits.read(3) else { return nil }
    if acmod & 1 != 0 && acmod != 1 { _ = bits.read(2) }
    if acmod & 4 != 0 { _ = bits.read(2) }
    if acmod == 2 { _ = bits.read(2) }
    let lfe = bits.read(1) ?? 0
    sampleRate = [48000, 44100, 32000][fscod]
    channels = Ac3Header.acmodChannels[acmod] + lfe
    let v = fscod << 22 | bsid << 17 | bsmod << 14 | acmod << 11 | lfe << 10 | (frmsizecod >> 1) << 5
    dac3 = [UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
  }

  static let acmodChannels = [2, 1, 2, 3, 3, 4, 4, 5]
}

/// The independent and dependent substreams of an E-AC3 packet, for the `dec3` box.
struct Eac3Info {
  let sampleRate: Int
  let channels: Int
  let framesPerPacket: Int
  let dec3: [UInt8]

  private struct Substream {
    var fscod = 0, bsid = 16, bsmod = 0, acmod = 0, lfe = 0
    /// The substream ids of its dependent substreams.
    var dependents = Set<Int>()
    var chanLoc = 0
  }

  /// `chan_loc` of `dec3` (ETSI TS 102 366 Table F.6.1: bit 0, the most significant of its nine,
  /// Lc/Rc, then Lrs/Rrs, Cs, Ts, Lsd/Rsd, Lw/Rw, Lvh/Rvh, Cvh, LFE2) from a dependent substream's
  /// `chanmap` (Table E.1.4: bit 0, the most significant of sixteen, L, then C, R, Ls, Rs, Lc/Rc,
  /// Lrs/Rrs, Cs, Ts, Lsd/Rsd, Lw/Rw, Lvh/Rvh, Cvh, Lts/Rts, LFE2, LFE). chanmap bits 5…12 are
  /// chan_loc bits 0…7 and chanmap bit 14 is chan_loc bit 8; the front, surround and LFE channels
  /// (bits 0…4, 15) and the top surround pair (bit 13) have no chan_loc bit.
  static func chanLoc(fromChanmap chanmap: Int) -> Int {
    (chanmap >> 2) & 0x1FE | (chanmap >> 1) & 1
  }

  init?(_ data: Data) {
    let bytes = [UInt8](data)
    var offset = 0
    var subs: [Substream] = []
    var rate = 0
    var blocks = 0
    var seen = Set<Int>()
    while offset + 6 <= bytes.count, bytes[offset] == 0x0B, bytes[offset + 1] == 0x77 {
      var bits = BitReader(Array(bytes[(offset + 2)..<min(bytes.count, offset + 24)]))
      guard let strmtyp = bits.read(2), let substreamId = bits.read(3), let frmsiz = bits.read(11),
            let fscod = bits.read(2) else { return nil }
      var numblkscod = 3
      var sampleRate: Int
      if fscod == 3 {
        let fscod2 = bits.read(2) ?? 0
        sampleRate = [24000, 22050, 16000, 0][fscod2]
      } else {
        numblkscod = bits.read(2) ?? 3
        sampleRate = [48000, 44100, 32000][fscod]
      }
      guard sampleRate > 0, let acmod = bits.read(3), let lfe = bits.read(1), let bsid = bits.read(5) else { return nil }
      _ = bits.read(5) // dialnorm
      if bits.read(1) == 1 { _ = bits.read(8) }
      if acmod == 0 {
        _ = bits.read(5)
        if bits.read(1) == 1 { _ = bits.read(8) }
      }
      if strmtyp == 1 {
        // A dependent substream adds channels to the independent one before it (a packet of several
        // frames repeats it: counted once by its id).
        guard !subs.isEmpty else { return nil }
        if bits.read(1) == 1, let chanmap = bits.read(16) {
          subs[subs.count - 1].chanLoc |= Self.chanLoc(fromChanmap: chanmap)
        }
        subs[subs.count - 1].dependents.insert(substreamId)
      } else {
        if substreamId == 0 {
          rate = sampleRate
          blocks += [1, 2, 3, 6][numblkscod]
        }
        // A further frame of a substream already seen (a packet of several frames) adds no entry.
        if seen.insert(substreamId).inserted {
          subs.append(Substream(fscod: fscod == 3 ? 0 : fscod, bsid: bsid, bsmod: 0, acmod: acmod, lfe: lfe))
        }
      }
      offset += (frmsiz + 1) * 2
    }
    guard let first = subs.first, rate > 0, blocks > 0 else { return nil }
    sampleRate = rate
    framesPerPacket = blocks * 256
    var count = Ac3Header.acmodChannels[first.acmod] + first.lfe
    for loc in 0..<9 where first.chanLoc & (1 << (8 - loc)) != 0 {
      count += [2, 2, 1, 1, 2, 2, 2, 1, 1][loc]
    }
    channels = count
    // dec3: data rate (kbit/s) and substream count, then each substream.
    let kbps = min(8191, Int(Double(data.count) * 8 * Double(rate) / Double(framesPerPacket) / 1000))
    var out = Mp4Bytes(capacity: 8)
    var acc = 0, n = 0
    func put(_ v: Int, _ width: Int) {
      acc = acc << width | (v & ((1 << width) - 1))
      n += width
      while n >= 8 {
        out.u8(UInt8(truncatingIfNeeded: acc >> (n - 8)))
        n -= 8
      }
    }
    put(kbps, 13)
    put(subs.count - 1, 3)
    for s in subs {
      put(s.fscod, 2); put(s.bsid, 5); put(0, 1); put(0, 1); put(s.bsmod, 3); put(s.acmod, 3); put(s.lfe, 1)
      put(0, 3); put(s.dependents.count, 4)
      if !s.dependents.isEmpty { put(s.chanLoc, 9) } else { put(0, 1) }
    }
    if n > 0 { put(0, 8 - n) }
    dec3 = [UInt8](out.data)
  }
}

// MARK: - Encoder

/// An AudioToolbox encoder for one rendition: E-AC3, AC3 or AAC, whichever this system has.
final class NativeHlsAudioEncoder {
  struct Config {
    let formatId: AudioFormatID
    let fourcc: String
    let channels: Int
    /// The channel order the encoder is fed (and its layout tag).
    let layout: [NativeChannelMixer.Position]
    let layoutTag: AudioChannelLayoutTag
    let bitRate: Int
  }

  let config: Config
  let framesPerPacket: Int
  let primingFrames: Int
  /// Packets encoded before the first one kept (beyond the priming), so it starts settled.
  let warmupPackets: Int
  let codecs: String
  /// The sample entry's configuration box.
  let entryBox: (inout Mp4Bytes) -> Void

  private let converter: AudioConverterRef
  private let maxPacketSize: Int
  private let rate: Int

  /// Encoders this system has for [format] (asked once per format).
  static func hasEncoder(_ format: AudioFormatID) -> Bool {
    var id = format
    var size: UInt32 = 0
    let status = AudioFormatGetPropertyInfo(kAudioFormatProperty_Encoders, UInt32(MemoryLayout<AudioFormatID>.size), &id, &size)
    return status == noErr && size > 0
  }

  /// The best encoder for [sourceChannels] at [rate]: E-AC3, then AC3, then AAC for
  /// multichannel; AAC for mono and stereo.
  /// The encoder for [sourceChannels] at [rate]; [stereoAac] (a browser) takes stereo (or mono) AAC
  /// only, downmixed from surround.
  static func make(sourceChannels: Int, rate: Int, stereoAac: Bool = false) -> NativeHlsAudioEncoder? {
    typealias P = NativeChannelMixer.Position
    let surround71A: [P] = [.left, .right, .center, .lfe, .sideLeft, .sideRight, .backLeft, .backRight]
    let surround51A: [P] = [.left, .right, .center, .lfe, .sideLeft, .sideRight]
    let aac51: [P] = [.center, .left, .right, .sideLeft, .sideRight, .lfe]
    // AAC_7_1_B: C L R Ls Rs Rls Rrs LFE (AAC_7_1 is the front-wide layout of configuration 7).
    let aac71: [P] = [.center, .left, .right, .sideLeft, .sideRight, .backLeft, .backRight, .lfe]
    var candidates: [Config] = []
    let dolbyRate = [32000, 44100, 48000].contains(rate)
    if stereoAac {
      candidates.append(sourceChannels == 1
        ? Config(formatId: kAudioFormatMPEG4AAC, fourcc: "mp4a", channels: 1, layout: [.center],
                 layoutTag: kAudioChannelLayoutTag_Mono, bitRate: 128_000)
        : Config(formatId: kAudioFormatMPEG4AAC, fourcc: "mp4a", channels: 2, layout: [.left, .right],
                 layoutTag: kAudioChannelLayoutTag_Stereo, bitRate: 256_000))
    } else if sourceChannels > 2 {
      if dolbyRate && hasEncoder(kAudioFormatEnhancedAC3) {
        if sourceChannels >= 7 {
          candidates.append(Config(formatId: kAudioFormatEnhancedAC3, fourcc: "ec-3", channels: 8, layout: surround71A,
                                   layoutTag: kAudioChannelLayoutTag_MPEG_7_1_C, bitRate: 1_024_000))
        }
        candidates.append(Config(formatId: kAudioFormatEnhancedAC3, fourcc: "ec-3", channels: 6, layout: surround51A,
                                 layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A, bitRate: 768_000))
      }
      if dolbyRate && hasEncoder(kAudioFormatAC3) {
        candidates.append(Config(formatId: kAudioFormatAC3, fourcc: "ac-3", channels: 6, layout: surround51A,
                                 layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A, bitRate: 640_000))
      }
      if sourceChannels >= 7 {
        candidates.append(Config(formatId: kAudioFormatMPEG4AAC, fourcc: "mp4a", channels: 8, layout: aac71,
                                 layoutTag: kAudioChannelLayoutTag_AAC_7_1_B, bitRate: 512_000))
      }
      candidates.append(Config(formatId: kAudioFormatMPEG4AAC, fourcc: "mp4a", channels: 6, layout: aac51,
                               layoutTag: kAudioChannelLayoutTag_MPEG_5_1_D, bitRate: 384_000))
      // Last resort: a stereo downmix, so the track still plays.
      candidates.append(Config(formatId: kAudioFormatMPEG4AAC, fourcc: "mp4a", channels: 2, layout: [.left, .right],
                               layoutTag: kAudioChannelLayoutTag_Stereo, bitRate: 256_000))
    } else if sourceChannels == 2 {
      candidates.append(Config(formatId: kAudioFormatMPEG4AAC, fourcc: "mp4a", channels: 2, layout: [.left, .right],
                               layoutTag: kAudioChannelLayoutTag_Stereo, bitRate: 256_000))
    } else {
      candidates.append(Config(formatId: kAudioFormatMPEG4AAC, fourcc: "mp4a", channels: 1, layout: [.center],
                               layoutTag: kAudioChannelLayoutTag_Mono, bitRate: 128_000))
    }
    for config in candidates {
      if let made = NativeHlsAudioEncoder(config: config, rate: rate) { return made }
    }
    return nil
  }

  private init?(config: Config, rate: Int) {
    self.config = config
    self.rate = rate
    let n = config.channels
    var input = AudioStreamBasicDescription(
      mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: UInt32(4 * n), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * n),
      mChannelsPerFrame: UInt32(n), mBitsPerChannel: 32, mReserved: 0)
    var output = AudioStreamBasicDescription()
    output.mFormatID = config.formatId
    output.mSampleRate = Double(rate)
    output.mChannelsPerFrame = UInt32(n)
    var made: AudioConverterRef?
    guard AudioConverterNew(&input, &output, &made) == noErr, let made else { return nil }
    var layout = AudioChannelLayout()
    layout.mChannelLayoutTag = config.layoutTag
    let layoutSize = UInt32(MemoryLayout<AudioChannelLayout>.size)
    if n > 2 {
      guard AudioConverterSetProperty(made, kAudioConverterInputChannelLayout, layoutSize, &layout) == noErr else {
        AudioConverterDispose(made)
        return nil
      }
      _ = AudioConverterSetProperty(made, kAudioConverterOutputChannelLayout, layoutSize, &layout)
    }
    var bitRate = UInt32(config.bitRate)
    if AudioConverterSetProperty(made, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitRate) != noErr {
      // Not one of the encoder's rates: the closest one it offers below.
      var size: UInt32 = 0
      if AudioConverterGetPropertyInfo(made, kAudioConverterApplicableEncodeBitRates, &size, nil) == noErr, size > 0 {
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        if AudioConverterGetProperty(made, kAudioConverterApplicableEncodeBitRates, &size, &ranges) == noErr,
           let best = ranges.map({ UInt32($0.mMaximum) }).filter({ $0 <= bitRate }).max() {
          var value = best
          _ = AudioConverterSetProperty(made, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &value)
        }
      }
    }
    var current = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    AudioConverterGetProperty(made, kAudioConverterCurrentOutputStreamDescription, &size, &current)
    let frames = Int(current.mFramesPerPacket > 0 ? current.mFramesPerPacket : (config.formatId == kAudioFormatMPEG4AAC ? 1024 : 1536))
    var prime = AudioConverterPrimeInfo()
    size = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
    let priming = AudioConverterGetProperty(made, kAudioConverterPrimeInfo, &size, &prime) == noErr ? Int(prime.leadingFrames) : 0
    var maxPacket: UInt32 = 0
    size = UInt32(MemoryLayout<UInt32>.size)
    AudioConverterGetProperty(made, kAudioConverterPropertyMaximumOutputPacketSize, &size, &maxPacket)
    converter = made
    framesPerPacket = frames
    primingFrames = priming
    warmupPackets = (priming + frames - 1) / frames + 2
    maxPacketSize = Int(max(maxPacket, 8192))

    // The configuration box comes from the encoder itself: its cookie (AAC) or its first frame.
    switch config.formatId {
    case kAudioFormatMPEG4AAC:
      // Without a cookie: AAC LC at this rate with the standard configuration of this width.
      var asc = Self.plainAsc(rate: rate, channels: n)
      var cookieSize: UInt32 = 0
      if AudioConverterGetPropertyInfo(made, kAudioConverterCompressionMagicCookie, &cookieSize, nil) == noErr, cookieSize > 0 {
        var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
        if AudioConverterGetProperty(made, kAudioConverterCompressionMagicCookie, &cookieSize, &cookie) == noErr,
           let found = Self.decoderSpecificInfo(cookie) {
          asc = found
        }
      }
      // The layout the receiver will read must be the one fed in.
      guard Self.signalsLayout(asc, channels: n) else {
        AudioConverterDispose(made)
        return nil
      }
      let info = NativeHlsAudio.ascInfo(asc)
      codecs = "mp4a.40.\(info?.objectType ?? 2)"
      entryBox = { b in NativeHlsAudio.writeEsds(&b, asc) }
    default:
      // Encode a moment of silence and read the stream header of its first frame.
      let silence = [Float](repeating: 0, count: frames * 4 * n)
      let first = Self.encode(made, silence, channels: n, frames: frames * 4, packets: 1, maxPacketSize: Int(max(maxPacket, 8192))).first
      AudioConverterReset(made)
      if config.formatId == kAudioFormatAC3 {
        guard let first, let header = Ac3Header(first) else {
          AudioConverterDispose(made)
          return nil
        }
        codecs = "ac-3"
        entryBox = { b in b.box("dac3") { b in b.bytes(header.dac3) } }
      } else {
        guard let first, let info = Eac3Info(first) else {
          AudioConverterDispose(made)
          return nil
        }
        codecs = "ec-3"
        entryBox = { b in b.box("dec3") { b in b.bytes(info.dec3) } }
      }
    }
  }

  deinit { AudioConverterDispose(converter) }

  /// Whether AudioSpecificConfig [asc] declares the layout this encoder is fed for [channels]
  /// channels (ISO/IEC 14496-3 §1.6.3.4 channel configurations, §4.4.1.1 program config element):
  /// mono 1, stereo 2, 5.1 as configuration 6, 7.1 with a rear pair as configuration 12, or a
  /// program config element of three front channels (one single, one pair), one (5.1) or two (7.1)
  /// surround pairs (side or back) and one LFE.
  static func signalsLayout(_ asc: Data, channels: Int) -> Bool {
    var bits = BitReader([UInt8](asc))
    guard var objectType = bits.read(5) else { return false }
    if objectType == 31 { objectType = 32 + (bits.read(6) ?? 0) }
    guard let rateIndex = bits.read(4) else { return false }
    if rateIndex == 15 { _ = bits.read(24) }
    guard let configuration = bits.read(4) else { return false }
    switch channels {
    case 1: return configuration == 1
    case 2: return configuration == 2
    case 6, 8:
      if configuration == (channels == 6 ? 6 : 12) { return true }
      guard configuration == 0, [1, 2, 4].contains(objectType) else { return false }
      // GASpecificConfig: frameLengthFlag, dependsOnCoreCoder (+ coreCoderDelay), extensionFlag,
      // then the program config element.
      _ = bits.read(1)
      if bits.read(1) == 1 { _ = bits.read(14) }
      _ = bits.read(1)
      _ = bits.read(4 + 2 + 4) // element instance tag, object type, sampling frequency index
      guard let front = bits.read(4), let side = bits.read(4), let back = bits.read(4), let lfe = bits.read(2),
            bits.read(3) != nil, bits.read(4) != nil else { return false } // then assoc data, coupling counts
      if bits.read(1) == 1 { _ = bits.read(4) } // mono mixdown
      if bits.read(1) == 1 { _ = bits.read(4) } // stereo mixdown
      if bits.read(1) == 1 { _ = bits.read(3) } // matrix mixdown
      func elements(_ count: Int) -> [Bool]? {
        var out: [Bool] = []
        for _ in 0..<count {
          guard let isPair = bits.read(1), bits.read(4) != nil else { return nil }
          out.append(isPair == 1)
        }
        return out
      }
      guard let fronts = elements(front), let sides = elements(side), let backs = elements(back) else { return false }
      let frontChannels = fronts.reduce(0) { $0 + ($1 ? 2 : 1) }
      let surroundPairs = (sides + backs).filter { $0 }.count
      let surroundSingles = (sides + backs).filter { !$0 }.count
      return frontChannels == 3 && fronts.count == 2 && surroundPairs == (channels - 4) / 2 && surroundSingles == 0 && lfe == 1
    default:
      return false
    }
  }

  /// A two-byte AudioSpecificConfig: AAC LC, [rate]'s index, channel configuration 1, 2 or 6
  /// (none for other widths, which the layout check then refuses).
  private static func plainAsc(rate: Int, channels: Int) -> Data {
    let index = NativeHlsAudio.aacRates.firstIndex(of: rate) ?? 3
    let configuration = [1: 1, 2: 2, 6: 6][channels] ?? 0
    let v = 2 << 11 | index << 7 | configuration << 3
    return Data([UInt8(v >> 8), UInt8(v & 0xFF)])
  }

  /// The AudioSpecificConfig inside an `esds`-style cookie (descriptor tag 5).
  private static func decoderSpecificInfo(_ cookie: [UInt8]) -> Data? {
    var i = 0
    while i < cookie.count {
      let tag = cookie[i]
      var length = 0, j = i + 1
      while j < cookie.count {
        length = length << 7 | Int(cookie[j] & 0x7F)
        j += 1
        if cookie[j - 1] & 0x80 == 0 { break }
      }
      switch tag {
      case 0x03: i = j + 3 // ES id and flags, then nested descriptors
      case 0x04: i = j + 13
      case 0x05: return j + length <= cookie.count ? Data(cookie[j..<(j + length)]) : nil
      default: i = j + length
      }
    }
    // A bare AudioSpecificConfig.
    return cookie.count >= 2 && cookie.count <= 8 ? Data(cookie) : nil
  }

  /// Encodes [frames] of interleaved PCM into up to [packets] packets, from a fresh encoder state.
  func encode(_ pcm: [Float], frames: Int, packets: Int) -> [Data] {
    AudioConverterReset(converter)
    return Self.encode(converter, pcm, channels: config.channels, frames: frames, packets: packets, maxPacketSize: maxPacketSize)
  }

  private static func encode(_ converter: AudioConverterRef, _ pcm: [Float], channels: Int, frames: Int, packets: Int,
                             maxPacketSize: Int) -> [Data] {
    let feed = NativePcmFeed(pcm, channels: channels, frames: frames)
    var out: [Data] = []
    out.reserveCapacity(packets)
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: maxPacketSize, alignment: 16)
    defer { buffer.deallocate() }
    var description = AudioStreamPacketDescription()
    while out.count < packets {
      var count: UInt32 = 1
      var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
        mNumberChannels: UInt32(channels), mDataByteSize: UInt32(maxPacketSize), mData: buffer))
      let status = withExtendedLifetime(feed) {
        AudioConverterFillComplexBuffer(converter, NativePcmFeed.proc, Unmanaged.passUnretained(feed).toOpaque(),
                                        &count, &list, &description)
      }
      guard status == noErr, count > 0 else { break }
      let size = Int(description.mDataByteSize > 0 ? description.mDataByteSize : list.mBuffers.mDataByteSize)
      out.append(Data(bytes: buffer, count: size))
    }
    return out
  }
}

/// Hands interleaved PCM to an encoder in chunks, then signals the end of the stream.
private final class NativePcmFeed {
  private let pcm: UnsafeMutablePointer<Float>
  private let channels: Int
  private let frames: Int
  private var position = 0

  init(_ samples: [Float], channels: Int, frames: Int) {
    self.channels = max(channels, 1)
    self.frames = min(frames, samples.count / self.channels)
    pcm = UnsafeMutablePointer<Float>.allocate(capacity: max(samples.count, 1))
    samples.withUnsafeBufferPointer { pcm.initialize(from: $0.baseAddress!, count: samples.count) }
  }

  deinit { pcm.deallocate() }

  static let proc: AudioConverterComplexInputDataProc = { _, packets, data, _, user in
    let feed = Unmanaged<NativePcmFeed>.fromOpaque(user!).takeUnretainedValue()
    let chunk = min(4096, feed.frames - feed.position)
    guard chunk > 0 else {
      packets.pointee = 0
      return noErr
    }
    data.pointee.mNumberBuffers = 1
    data.pointee.mBuffers.mData = UnsafeMutableRawPointer(feed.pcm + feed.position * feed.channels)
    data.pointee.mBuffers.mDataByteSize = UInt32(chunk * feed.channels * 4)
    data.pointee.mBuffers.mNumberChannels = UInt32(feed.channels)
    feed.position += chunk
    packets.pointee = UInt32(chunk)
    return noErr
  }
}

// MARK: - Channels

/// Maps a decoder's speakers onto an encoder's channel order, folding what the target lacks.
final class NativeChannelMixer {
  enum Position { case left, right, center, lfe, sideLeft, sideRight, backLeft, backRight }

  let inputChannels: Int
  private let outputChannels: Int
  /// For each output channel: (input channel, gain) pairs.
  private let routes: [[(Int, Float)]]

  init(input labels: [AudioChannelLabel], target: [Position]) {
    inputChannels = labels.count
    outputChannels = target.count
    let hasSideDirect = labels.contains(kAudioChannelLabel_LeftSurroundDirect) || labels.contains(kAudioChannelLabel_RightSurroundDirect)
    // Where each input speaker sits.
    var placed: [[(Position, Float)]] = []
    let g: Float = 0.7071
    for label in labels {
      switch label {
      case kAudioChannelLabel_Left, kAudioChannelLabel_LeftWide, kAudioChannelLabel_LeftCenter: placed.append([(.left, 1)])
      case kAudioChannelLabel_Right, kAudioChannelLabel_RightWide, kAudioChannelLabel_RightCenter: placed.append([(.right, 1)])
      case kAudioChannelLabel_Center, kAudioChannelLabel_Mono: placed.append([(.center, 1)])
      case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2: placed.append([(.lfe, 1)])
      case kAudioChannelLabel_LeftSurround: placed.append([(hasSideDirect ? .backLeft : .sideLeft, 1)])
      case kAudioChannelLabel_RightSurround: placed.append([(hasSideDirect ? .backRight : .sideRight, 1)])
      case kAudioChannelLabel_LeftSurroundDirect: placed.append([(.sideLeft, 1)])
      case kAudioChannelLabel_RightSurroundDirect: placed.append([(.sideRight, 1)])
      case kAudioChannelLabel_RearSurroundLeft: placed.append([(.backLeft, 1)])
      case kAudioChannelLabel_RearSurroundRight: placed.append([(.backRight, 1)])
      case kAudioChannelLabel_CenterSurround: placed.append([(.backLeft, g), (.backRight, g)])
      case kAudioChannelLabel_VerticalHeightLeft: placed.append([(.left, g)])
      case kAudioChannelLabel_VerticalHeightRight: placed.append([(.right, g)])
      case kAudioChannelLabel_VerticalHeightCenter: placed.append([(.center, g)])
      case kAudioChannelLabel_TopCenterSurround: placed.append([(.sideLeft, 0.5), (.sideRight, 0.5)])
      default: placed.append([])
      }
    }
    // A target without back speakers takes them on the sides (at -3 dB when the source has both);
    // a mono or stereo target folds everything to the front.
    let targetSet = Set(target)
    let positions = Set(placed.flatMap { $0.map(\.0) })
    let backGain: Float = positions.contains(.sideLeft) && positions.contains(.backLeft) ? g : 1
    func fold(_ p: Position) -> [(Position, Float)] {
      if targetSet.contains(p) { return [(p, 1)] }
      switch p {
      case .backLeft: return targetSet.contains(.sideLeft) ? [(.sideLeft, backGain)] : fold(.sideLeft)
      case .backRight: return targetSet.contains(.sideRight) ? [(.sideRight, backGain)] : fold(.sideRight)
      case .sideLeft: return targetSet.contains(.left) ? [(.left, g)] : [(.center, g)]
      case .sideRight: return targetSet.contains(.right) ? [(.right, g)] : [(.center, g)]
      case .center: return targetSet.contains(.left) ? [(.left, g), (.right, g)] : []
      case .left, .right: return targetSet.contains(.center) ? [(.center, g)] : []
      case .lfe: return []
      }
    }
    var routes = [[(Int, Float)]](repeating: [], count: target.count)
    for (input, spots) in placed.enumerated() {
      for (position, gain) in spots {
        for (folded, extra) in fold(position) {
          if let output = target.firstIndex(of: folded) { routes[output].append((input, gain * extra)) }
        }
      }
    }
    // Unlabelled input (no layout at all) of the same width goes straight through.
    if placed.allSatisfy({ $0.isEmpty }) {
      for i in 0..<min(labels.count, target.count) { routes[i] = [(i, 1)] }
    }
    self.routes = routes
  }

  /// Mixes [frames] of [input] into [span] (output-interleaved) starting at frame [at].
  func mix(_ input: [Float], frames: Int, into span: inout [Float], at: Int, spanFrames: Int) {
    let n = inputChannels, m = outputChannels
    let first = max(0, -at), last = min(frames, spanFrames - at)
    guard first < last else { return }
    input.withUnsafeBufferPointer { src in
      span.withUnsafeMutableBufferPointer { dst in
        for f in first..<last {
          let s = f * n, d = (at + f) * m
          for (o, route) in routes.enumerated() {
            var v: Float = 0
            for (i, gain) in route { v += src[s + i] * gain }
            dst[d + o] = v
          }
        }
      }
    }
  }

  /// The speaker of each channel of [format] (a stereo or mono default without a layout; the
  /// common film order for wider streams without one).
  static func labels(of format: CMAudioFormatDescription, channels: Int) -> [AudioChannelLabel] {
    var size = 0
    if let layout = CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &size), size > 0 {
      let found = expand(layout, size: size)
      if found.count == channels { return found }
    }
    switch channels {
    case 1: return [kAudioChannelLabel_Mono]
    case 2: return [kAudioChannelLabel_Left, kAudioChannelLabel_Right]
    default:
      let film: [AudioChannelLabel] = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
                                       kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround,
                                       kAudioChannelLabel_RightSurround, kAudioChannelLabel_RearSurroundLeft,
                                       kAudioChannelLabel_RearSurroundRight]
      return (0..<channels).map { $0 < film.count ? film[$0] : kAudioChannelLabel_Unknown }
    }
  }

  private static func expand(_ layout: UnsafePointer<AudioChannelLayout>, size: Int) -> [AudioChannelLabel] {
    let tag = layout.pointee.mChannelLayoutTag
    if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
      let count = Int(layout.pointee.mNumberChannelDescriptions)
      return withUnsafePointer(to: layout.pointee.mChannelDescriptions) { first -> [AudioChannelLabel] in
        // The descriptions continue past the struct inside the layout's own allocation.
        let offset = UnsafeRawPointer(first) - UnsafeRawPointer(layout)
        let base = (UnsafeRawPointer(layout) + offset).assumingMemoryBound(to: AudioChannelDescription.self)
        return (0..<count).map { base[$0].mChannelLabel }
      }
    }
    // A layout tag or bitmap: ask AudioToolbox for its descriptions.
    var outSize: UInt32 = 0
    let property = tag == kAudioChannelLayoutTag_UseChannelBitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
    var specifier: UInt32 = tag == kAudioChannelLayoutTag_UseChannelBitmap ? layout.pointee.mChannelBitmap.rawValue : tag
    guard AudioFormatGetPropertyInfo(property, 4, &specifier, &outSize) == noErr, outSize > 0 else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(outSize), alignment: 8)
    defer { raw.deallocate() }
    guard AudioFormatGetProperty(property, 4, &specifier, &outSize, raw) == noErr else { return [] }
    let expanded = raw.assumingMemoryBound(to: AudioChannelLayout.self)
    guard expanded.pointee.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions else { return [] }
    return expand(expanded, size: Int(outSize))
  }
}

// MARK: - Decimation

/// Integer-factor sample-rate reduction (96 → 48 kHz, 192 → 48, 88.2 → 44.1) with a windowed-sinc
/// low-pass at 90 % of the new Nyquist frequency, centred so it adds no delay.
enum NativeDecimator {
  static func halfTaps(_ factor: Int) -> Int { factor > 1 ? 16 * factor : 0 }

  private static var cache: [Int: [Float]] = [:]
  private static let lock = NSLock()

  private static func taps(_ factor: Int) -> [Float] {
    lock.lock()
    defer { lock.unlock() }
    if let found = cache[factor] { return found }
    let half = halfTaps(factor)
    let cutoff = 0.45 / Double(factor)
    var out = [Float](repeating: 0, count: 2 * half + 1)
    var sum = 0.0
    for i in -half...half {
      let x = Double(i)
      let sinc = i == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
      let window = 0.42 + 0.5 * cos(.pi * x / Double(half + 1)) + 0.08 * cos(2 * .pi * x / Double(half + 1))
      out[i + half] = Float(sinc * window)
      sum += sinc * window
    }
    for i in out.indices { out[i] = Float(Double(out[i]) / sum) }
    cache[factor] = out
    return out
  }

  /// [outFrames] frames from [span], whose frame `margin + k × factor` is output frame k's centre.
  static func decimate(_ span: [Float], channels: Int, factor: Int, margin: Int, outFrames: Int) -> [Float] {
    let h = taps(factor), half = halfTaps(factor)
    let inFrames = span.count / channels
    var out = [Float](repeating: 0, count: outFrames * channels)
    span.withUnsafeBufferPointer { src in
      out.withUnsafeMutableBufferPointer { dst in
        for k in 0..<outFrames {
          let centre = margin + k * factor
          for c in 0..<channels {
            var v: Float = 0
            for t in 0...(2 * half) {
              let i = centre - half + t
              if i >= 0 && i < inFrames { v += src[i * channels + c] * h[t] }
            }
            dst[k * channels + c] = v
          }
        }
      }
    }
    return out
  }
}
