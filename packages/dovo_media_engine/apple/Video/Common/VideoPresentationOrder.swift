// OWNER: NAT-07
//
// Presentation order for H.264 and HEVC frames that a container stores in decode order without
// presentation times (AVI counts frames, ASF often stamps decode times): the picture order count of
// each frame's first slice (ITU-T H.264 §8.2.1, picture order count type 0; ITU-T H.265 §8.3.1)
// tells where it is shown.
//
// - PictureOrderCounter reads the parameter sets (from the configuration record and in-band) and
//   the slice headers, and turns the coded lsb into a full order count, as the decoders do.
// - PresentationReorder turns order counts into display indexes. A coded video sequence (from an
//   IDR / IRAP that restarts the count) is shown from its smallest order count; leading pictures
//   (RADL / RASL, open-GOP B-frames) follow the IRAP in decode order and come before all trailing
//   pictures, so the frames of a sequence's head are held until its first trailing picture tells
//   the smallest count. After that every frame is placed as it arrives.
// - A seek primes both from the last IDR before the keyframe (the reader feeds the slice headers of
//   the frames in between), so a non-IDR keyframe gets exactly the times continuous play gives it.

import Foundation

/// The parameter set NAL units of an avcC / hvcC record (ISO/IEC 14496-15).
enum ConfigRecords {
  static func parameterSets(_ record: Data, codec: NalCodec) -> [[UInt8]] {
    let r = [UInt8](record)
    var out: [[UInt8]] = []
    func take(_ i: inout Int) -> Bool {
      guard i + 2 <= r.count else { return false }
      let length = Int(r[i]) << 8 | Int(r[i + 1])
      i += 2
      guard length > 0, i + length <= r.count else { return false }
      out.append(Array(r[i..<(i + length)]))
      i += length
      return true
    }
    switch codec {
    case .h264:
      guard r.count > 6, r[0] == 1 else { return [] }
      var i = 6
      for _ in 0..<Int(r[5] & 0x1F) where !take(&i) { return out }
      guard i < r.count else { return out }
      let pps = Int(r[i])
      i += 1
      for _ in 0..<pps where !take(&i) { return out }
    case .hevc:
      guard r.count > 23, r[0] == 1 else { return [] }
      var i = 23
      for _ in 0..<Int(r[22]) {
        guard i + 3 <= r.count else { return out }
        let count = Int(r[i + 1]) << 8 | Int(r[i + 2])
        i += 3
        for _ in 0..<count where !take(&i) { return out }
      }
    }
    return out
  }

  /// The NAL codec of an AVC / HEVC track, nil for other codecs.
  static func codec(of track: MediaTrack) -> NalCodec? {
    switch track.codecId {
    case NalCodec.h264.codecId: return .h264
    case NalCodec.hevc.codecId: return .hevc
    default: return nil
    }
  }

  /// Whether [track] is AVC / HEVC whose record is missing or carries no parameter sets (the
  /// encoder put them in the stream, at its keyframes).
  static func lacksParameterSets(_ track: MediaTrack) -> Bool {
    guard track.kind == .video, let codec = codec(of: track) else { return false }
    guard let record = track.codecPrivate else { return true }
    return parameterSets(record, codec: codec).isEmpty
  }

  /// A complete record for [track] from the parameter sets in [frame] (length-prefixed NAL units,
  /// as its record's length size says), nil when the frame doesn't carry all of them.
  static func completed(_ track: MediaTrack, frame: Data) -> Data? {
    guard let codec = codec(of: track) else { return nil }
    let r = track.codecPrivate.map([UInt8].init) ?? []
    let lengthSize: Int
    switch codec {
    case .h264: lengthSize = r.count > 4 ? Int(r[4] & 3) + 1 : 4
    case .hevc: lengthSize = r.count > 21 ? Int(r[21] & 3) + 1 : 4
    }
    var sets = VideoParameterSets(codec: codec)
    frame.withUnsafeBytes { _ = sets.collect($0, AnnexB.lengthPrefixedUnits($0, lengthSize: lengthSize)) }
    guard sets.isComplete, var record = sets.record().map([UInt8].init) else { return nil }
    // The new record keeps the stream's own NAL length size.
    switch codec {
    case .h264 where record.count > 4: record[4] = 0xFC | UInt8(lengthSize - 1)
    case .hevc where record.count > 21: record[21] = record[21] & 0xFC | UInt8(lengthSize - 1)
    default: break
    }
    return Data(record)
  }
}

/// Picture order counts of H.264 / HEVC frames in decode order.
struct PictureOrderCounter {
  /// One frame's place.
  struct Picture {
    /// The full picture order count.
    let poc: Int
    /// The count restarts here (IDR, BLA, or a CRA that starts decoding).
    let restarts: Bool
  }

  private struct H264Sps {
    var log2MaxFrameNum = 4
    var pocType = 0
    var log2MaxPocLsb = 4
    var frameMbsOnly = true
    var separateColourPlane = false
  }

  private struct HevcSps {
    var log2MaxPocLsb = 4
    var separateColourPlane = false
  }

  private struct HevcPps {
    var sps = 0
    var outputFlagPresent = false
    var extraSliceHeaderBits = 0
  }

  let codec: NalCodec
  private var h264Sps: [Int: H264Sps] = [:]
  private var h264Pps: [Int: Int] = [:]
  private var hevcSps: [Int: HevcSps] = [:]
  private var hevcPps: [Int: HevcPps] = [:]
  // H.264: prevPicOrderCntMsb / Lsb of the last reference picture; HEVC: of prevTid0Pic.
  private var prevMsb = 0
  private var prevLsb = 0
  /// Whether a picture was counted since the start or the last [forget].
  private var started = false

  init(codec: NalCodec) { self.codec = codec }

  init(codec: NalCodec, record: Data?) {
    self.codec = codec
    if let record { addParameterSets(ConfigRecords.parameterSets(record, codec: codec)) }
  }

  /// After a seek: the next IRAP starts decoding (a CRA then restarts the count).
  mutating func forget() { started = false }

  mutating func addParameterSets(_ nals: [[UInt8]]) {
    for nal in nals where !nal.isEmpty { addParameterSet(nal) }
  }

  /// Takes the parameter sets among [units] of [bytes].
  mutating func addParameterSets(_ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>]) {
    for u in units where codec.isBaseLayer(bytes, u) {
      let type = codec.type(bytes[u.lowerBound])
      let isSet = codec == .h264 ? (type == 7 || type == 8) : (type == 33 || type == 34)
      if isSet { addParameterSet([UInt8](bytes[u])) }
    }
  }

  private mutating func addParameterSet(_ nal: [UInt8]) {
    switch (codec, codec.type(nal[0])) {
    case (.h264, 7):
      // Both widths are 4 to 16 bits; a damaged set beyond that gives counts in the trillions.
      guard let info = VideoSequenceInfo.h264(nal), (4...16).contains(info.log2MaxPocLsb),
            (4...16).contains(info.log2MaxFrameNum) else { return }
      h264Sps[info.id] = H264Sps(log2MaxFrameNum: info.log2MaxFrameNum, pocType: info.pocType,
                                 log2MaxPocLsb: info.log2MaxPocLsb, frameMbsOnly: info.frameMbsOnly,
                                 separateColourPlane: info.separateColourPlane)
    case (.h264, 8):
      var b = BitReader(AnnexB.rbsp(nal.dropFirst().prefix(8)))
      guard let pps = b.ue(), let sps = b.ue() else { return }
      h264Pps[pps] = sps
    case (.hevc, 33):
      guard let info = VideoSequenceInfo.hevc(nal), (4...16).contains(info.log2MaxPocLsb) else { return }
      hevcSps[info.id] = HevcSps(log2MaxPocLsb: info.log2MaxPocLsb, separateColourPlane: info.separateColourPlane)
    case (.hevc, 34):
      var b = BitReader(AnnexB.rbsp(nal.dropFirst(2).prefix(12)))
      guard let pps = b.ue(), let sps = b.ue() else { return }
      b.skip(1) // dependent_slice_segments_enabled_flag
      let output = b.flag()
      guard let extra = b.read(3) else { return }
      hevcPps[pps] = HevcPps(sps: sps, outputFlagPresent: output, extraSliceHeaderBits: extra)
    default:
      break
    }
  }

  /// The order count of the frame made of [units] (in-band parameter sets are taken first), or nil
  /// when it has no readable slice or its codec settings don't order pictures by count.
  mutating func picture(_ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>]) -> Picture? {
    addParameterSets(bytes, units)
    for u in units where codec.isBaseLayer(bytes, u) {
      let header = bytes[u.lowerBound]
      switch codec {
      case .h264:
        let type = Int(header & 0x1F)
        // Slices and data partition A (which carries the slice header).
        guard type == 1 || type == 2 || type == 5 else { continue }
        return h264Picture(bytes, u, type: type, reference: header & 0x60 != 0)
      case .hevc:
        let type = Int((header >> 1) & 0x3F)
        guard type <= 21, type < 10 || type >= 16, u.count > 3 else { continue }
        // A later slice segment of the picture: the first one carries the count.
        guard bytes[u.lowerBound + 2] & 0x80 != 0 else { continue }
        let temporalId = Int(bytes[u.lowerBound + 1] & 7) - 1
        return hevcPicture(bytes, u, type: type, temporalId: temporalId)
      }
    }
    return nil
  }

  private mutating func h264Picture(_ bytes: UnsafeRawBufferPointer, _ u: Range<Int>, type: Int, reference: Bool) -> Picture? {
    var b = BitReader(AnnexB.rbsp(bytes[(u.lowerBound + 1)..<min(u.upperBound, u.lowerBound + 40)]))
    guard b.ue() != nil, b.ue() != nil, let ppsId = b.ue(), let spsId = h264Pps[ppsId], let sps = h264Sps[spsId],
          sps.pocType == 0 else { return nil }
    if sps.separateColourPlane { b.skip(2) }
    b.skip(sps.log2MaxFrameNum)
    if !sps.frameMbsOnly, b.flag() { b.skip(1) }
    if type == 5 { _ = b.ue() }
    guard let lsb = b.read(sps.log2MaxPocLsb) else { return nil }
    let restarts = type == 5
    let msb = restarts ? 0 : Self.msb(lsb, prevLsb: prevLsb, prevMsb: prevMsb, maxLsb: 1 << sps.log2MaxPocLsb)
    if restarts {
      prevMsb = 0
      prevLsb = 0
    }
    if reference {
      prevMsb = msb
      prevLsb = lsb
    }
    started = true
    return Picture(poc: msb + lsb, restarts: restarts)
  }

  private mutating func hevcPicture(_ bytes: UnsafeRawBufferPointer, _ u: Range<Int>, type: Int, temporalId: Int) -> Picture? {
    var b = BitReader(AnnexB.rbsp(bytes[(u.lowerBound + 2)..<min(u.upperBound, u.lowerBound + 40)]))
    b.skip(1) // first_slice_segment_in_pic_flag
    let irap = type >= 16
    if irap { b.skip(1) } // no_output_of_prior_pics_flag
    guard let ppsId = b.ue(), let pps = hevcPps[ppsId], let sps = hevcSps[pps.sps] else { return nil }
    b.skip(pps.extraSliceHeaderBits)
    guard b.ue() != nil else { return nil } // slice_type
    if pps.outputFlagPresent { b.skip(1) }
    if sps.separateColourPlane { b.skip(2) }
    let idr = type == 19 || type == 20
    var lsb = 0
    if !idr {
      guard let coded = b.read(sps.log2MaxPocLsb) else { return nil }
      lsb = coded
    }
    // NoRaslOutputFlag: IDR, BLA, and a CRA where decoding starts.
    let restarts = idr || (16...18).contains(type) || (type == 21 && !started)
    let msb = restarts ? 0 : Self.msb(lsb, prevLsb: prevLsb, prevMsb: prevMsb, maxLsb: 1 << sps.log2MaxPocLsb)
    // prevTid0Pic: temporal layer 0, not a leading or sub-layer non-reference picture.
    let leading = (6...9).contains(type)
    let subLayerNonReference = type <= 14 && type % 2 == 0
    if temporalId == 0, !leading, !subLayerNonReference {
      prevMsb = msb
      prevLsb = lsb
    }
    started = true
    return Picture(poc: msb + lsb, restarts: restarts)
  }

  /// PicOrderCntMsb from the coded lsb and the previous picture's (both codecs share the rule).
  private static func msb(_ lsb: Int, prevLsb: Int, prevMsb: Int, maxLsb: Int) -> Int {
    if lsb < prevLsb, prevLsb - lsb >= maxLsb / 2 { return prevMsb + maxLsb }
    if lsb > prevLsb, lsb - prevLsb > maxLsb / 2 { return prevMsb - maxLsb }
    return prevMsb
  }
}

/// Display indexes for frames handed over in decode order (see the file comment).
struct PresentationReorder {
  private struct Held {
    let poc: Int
    /// Fed while priming after a seek: its index is not handed out.
    let primed: Bool
  }

  /// The order count step between consecutive frames (H.264 frames step by 2, HEVC by 1); a step
  /// that doesn't divide the counts seen shrinks to their common divisor.
  private var step: Int
  private var held: [Held] = []
  private var inHead = false
  private var started = false
  /// The current sequence: its first display index, smallest count and IRAP's count.
  private var base: Int64 = 0
  private var minPoc = 0
  private var anchorPoc = 0
  private var lastPoc = 0
  /// One past the highest display index handed out.
  private var nextDisplay: Int64 = 0
  private var handedOut = false

  init(codec: NalCodec) { step = codec == .h264 ? 2 : 1 }

  /// Frames waiting for their sequence's head to end.
  var heldCount: Int { held.reduce(0) { $0 + ($1.primed ? 0 : 1) } }

  /// Starts over (after a seek): the next frame begins a sequence.
  mutating func reset() {
    held.removeAll(keepingCapacity: true)
    inHead = false
    started = false
    handedOut = false
  }

  /// Takes the frame at [decodeIndex] in decode order ([picture] nil: no readable count, it follows
  /// the one before); the display indexes of the frames this releases, oldest first. A sequence
  /// starts at its first frame's decode index at the earliest, so frames a container left empty
  /// keep their time slots.
  mutating func push(_ picture: PictureOrderCounter.Picture?, decodeIndex: Int64) -> [Int64] {
    add(picture, decodeIndex: decodeIndex, primed: false)
  }

  /// A frame before the seek target, fed only to rebuild the order (its index is never returned).
  mutating func prime(_ picture: PictureOrderCounter.Picture?, decodeIndex: Int64) {
    _ = add(picture, decodeIndex: decodeIndex, primed: true)
  }

  /// Hands out every held frame (the end of the stream).
  mutating func flush() -> [Int64] {
    inHead ? finishHead() : []
  }

  private mutating func add(_ picture: PictureOrderCounter.Picture?, decodeIndex: Int64, primed: Bool) -> [Int64] {
    let poc = picture?.poc ?? lastPoc + step
    lastPoc = poc
    if picture?.restarts == true || !started {
      let out = inHead ? finishHead() : []
      base = handedOut ? max(nextDisplay, decodeIndex) : decodeIndex
      started = true
      minPoc = poc
      anchorPoc = poc
      inHead = true
      held.append(Held(poc: poc, primed: primed))
      return out
    }
    if inHead {
      held.append(Held(poc: poc, primed: primed))
      minPoc = min(minPoc, poc)
      // The first trailing picture ends the head; a head this long has no leading pictures left.
      return poc > anchorPoc || held.count >= 34 ? finishHead() : []
    }
    let index = place(poc)
    return primed ? [] : [index]
  }

  private mutating func finishHead() -> [Int64] {
    inHead = false
    for h in held where (h.poc - minPoc) % step != 0 { step = Self.gcd(step, abs(h.poc - minPoc)) }
    var out: [Int64] = []
    out.reserveCapacity(held.count)
    for h in held {
      let index = place(h.poc)
      if !h.primed { out.append(index) }
    }
    held.removeAll(keepingCapacity: true)
    return out
  }

  private mutating func place(_ poc: Int) -> Int64 {
    let delta = poc - minPoc
    if delta % step != 0 { step = Self.gcd(step, abs(delta)) }
    let index = base + Int64(max(0, delta) / step)
    nextDisplay = max(nextDisplay, index + 1)
    handedOut = true
    return index
  }

  private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? max(a, 1) : gcd(b, a % b) }
}
