// OWNER: NAT-05
//
// DTS-UHD frame structure and metadata (docs/v1.2/player/NATIVE_ENGINE.md, step 3a), written from
// ETSI TS 103 491 V1.2.1 clauses 5 to 7: the frame table of contents (sync and non-sync frames,
// stream parameters, audio presentations and their explicit object lists, metadata and audio
// chunk navigation, peak bit rate smoothing) and the 0x01 metadata chunk — presentation scaling,
// static loudness and DRC metadata distributed over frames, object groups and objects (channel
// mask, 3D, ambisonic and audio track representations) with interactivity limits, renderer
// configuration (spread, distance, snapping), multiple updates per frame (gain, 3D sources),
// ambisonic adaptor matrices and rendering exception matrices. Which presentations are extracted
// follows the presentation selection API (5.3): the default presentation, another selectable one,
// or a list of object IDs.
//
// Every frame's metadata only updates what changed: the state here persists between sync frames.

import Foundation

// MARK: - Bit reader helpers

extension NativeBits {
  /// ExtractVarLenBitFields (5.2.3.1): a 1–3 bit prefix picks one of four field widths; with
  /// [add] the value is offset by the sizes of the shorter fields.
  mutating func varLen(_ table: [Int], add: Bool = true) -> Int {
    var index = 0
    if bit() { index = 1; if bit() { index = bit() ? 3 : 2 } }
    guard table[index] > 0 else { return 0 }
    var value = 0
    if add { for u in 0..<index { value += 1 << table[u] } }
    return value + Int(read(table[index]))
  }

  mutating func uint(_ n: Int) -> Int { n <= 0 ? 0 : Int(read(min(n, 32))) }
}

/// A parameter coded with UpdateCode (5.2.3.2): a presence flag at the object's first sampling
/// point, then an update flag (or an implied update without a predefined value) and the code.
struct DtsUhdParameter {
  let predefined: Bool
  var present = false
  var updated = false

  init(predefined: Bool) { self.predefined = predefined }

  /// The new code, or nil when the parameter keeps its value (or takes its default: [present]
  /// false at a first sampling point).
  mutating func update(_ b: inout NativeBits, first: Bool, bits: Int) -> Int? {
    if first {
      present = b.bit()
      updated = present ? (predefined ? b.bit() : true) : false
    } else {
      updated = present ? b.bit() : false
    }
    return updated ? b.uint(bits) : nil
  }
}

// MARK: - Speaker masks (Table 7-28)

enum DtsUhdMask {
  static let lfe1: UInt32 = 0x8, lfe2: UInt32 = 0x1000

  /// Speakers per mask bit at their nominal positions (Table 7-28), left first for pairs, in the
  /// renderer's coordinates (ETSI TS 103 584: azimuth negative to the left).
  static let geometry: [[DtsUhdDirection]] = nominal.map { $0.map { DtsUhdDirection(azimuth: $0.0, elevation: $0.1) } }
  private static let nominal: [[(Float, Float)]] = [
    [(0, 0)], [(-30, 0), (30, 0)], [(-110, 0), (110, 0)], [(0, -15)], [(180, 0)], [(-45, 45), (45, 45)],
    [(-150, 0), (150, 0)], [(0, 45)], [(0, 90)], [(-15, 0), (15, 0)], [(-60, 0), (60, 0)], [(-90, 0), (90, 0)],
    [(0, -15)], [(-90, 45), (90, 45)], [(180, 45)], [(-135, 45), (135, 45)], [(0, -30)], [(-45, -30), (45, -30)],
    [(-45, 60), (45, 60)], [(-135, 60), (135, 60)],
  ]

  static func isLfe(_ bit: Int) -> Bool { bit == 3 || bit == 12 }

  static func count(_ mask: UInt32) -> Int {
    var n = 0
    for b in 0..<20 where mask >> b & 1 == 1 { n += DtsUhdTables.channelsPerMaskBit[b] }
    return n
  }

  /// The mask's channels in coding order: (bit, index within the bit's pair).
  static func channels(_ mask: UInt32) -> [(bit: Int, side: Int)] {
    var out: [(Int, Int)] = []
    for b in 0..<20 where mask >> b & 1 == 1 {
      for side in 0..<DtsUhdTables.channelsPerMaskBit[b] { out.append((b, side)) }
    }
    return out
  }
}

// MARK: - Frame table of contents (6.4)

/// Which audio presentation plays (5.3): the default one (5.3.3), the n-th selectable one (5.3.4)
/// or the objects of a list of object IDs wherever they are (5.3.5). Sampled at sync frames.
enum DtsUhdPresentationSelection: Equatable {
  case defaultPresentation
  /// The n-th selectable presentation (0 is the default).
  case selectable(Int)
  case objects([Int])
}

struct DtsUhdAudioChunk {
  let index: Int
  let id: Int
  /// Byte offset in the frame's audio payload (see DtsUhdFrame.audioPayload).
  let offset: Int
  let size: Int
}

/// The peak bit rate smoothing parameters of a frame (6.4.15).
struct DtsUhdSmoothingParams {
  /// Bytes of smoothed audio chunk payload this frame carries.
  let payload: Int
  /// The first XLL frame header's sync word is in this frame's payload: its offset (bytes from the
  /// first audio chunk) and the frames to buffer before decoding starts.
  let firstSync: (offset: Int, delay: Int)?
}

struct DtsUhdFrame {
  let sync: Bool
  let fullChannelMix: Bool
  let ftocBytes: Int
  let metadataChunks: [(offset: Int, size: Int, crc: Bool)]
  let audioChunks: [DtsUhdAudioChunk]
  /// Where the audio chunks start in the frame (just after the last metadata chunk) and their
  /// total size. With peak bit rate smoothing the chunks are taken from the smoothing buffer
  /// instead and the frame carries [smoothing].payload bytes at the next 4-byte boundary.
  let audioPayloadOffset: Int
  let audioPayloadSize: Int
  let clockRate: Int
  let sampleRate: Int
  /// Frame duration in clock periods.
  let duration: Int
  let presentationCount: Int
  /// The presentations whose metadata is extracted (the selected one and its dependencies; every
  /// presentation for an object list).
  let presentationMask: Int
  let explicitListPresent: Int
  let explicitLists: [Int]
  let selectable: [Bool]
  let selection: DtsUhdPresentationSelection
  let interactivityLimits: Bool
  let smoothing: DtsUhdSmoothingParams?
}

/// The FTOC parser, with the stream-level state non-sync frames inherit.
final class DtsUhdToc {
  static let syncWord: UInt32 = 0x4041_1BF2
  static let nonSyncWord: UInt32 = 0x71C4_42E8

  /// The presentation selection requested by the player; taken over at the next sync frame.
  var requestedSelection = DtsUhdPresentationSelection.defaultPresentation

  private var synced = false
  private var selection = DtsUhdPresentationSelection.defaultPresentation
  private var fullChannelMix = false
  private var clockRate = 48000
  private var sampleRate = 48000
  private var duration = 1024
  private var interactivityLimits = false
  private var presentations = 1
  private var selectable: [Bool] = [true]
  private var listPresentByPresentation: [Int] = [0]
  private var explicitLists: [Int] = [0]
  private var presentationMask = 1
  private var explicitListPresent = 0
  private var smoothingEnabled = false
  /// Registered audio chunks (6.4.14.8): index, id (256 = not yet known), size, present.
  private var chunks: [(index: Int, id: Int, size: Int, present: Bool)] = []

  func reset() {
    synced = false
    chunks = []
  }

  /// The number of audio presentations and which of them can be selected (after a sync frame).
  var presentationInfo: (count: Int, selectable: [Bool]) { (presentations, selectable) }

  func parse(_ bytes: [UInt8]) -> DtsUhdFrame? {
    guard bytes.count >= 8 else { return nil }
    var b = NativeBits(bytes)
    let word = b.read(32)
    let sync: Bool
    switch word {
    case Self.syncWord: sync = true
    case Self.nonSyncWord: sync = false
    default: return nil
    }
    guard sync || synced else { return nil }
    let ftocBytes = b.varLen([5, 8, 10, 12]) + 1
    guard ftocBytes <= bytes.count else { return nil }
    if sync { fullChannelMix = b.bit() }
    if !fullChannelMix || sync {
      guard ftocBytes >= 2, DtsCrc.valid(bytes, from: 0, to: ftocBytes) else { synced = false; return nil }
    }
    if sync {
      if !fullChannelMix {
        b.skip(b.bit() ? 6 : 12) // stream version (later versions stay decodable for what they share)
      }
      let base = b.uint(2)
      guard base < 3 else { return nil }
      duration = [512, 480, 384][base] * (b.uint(3) + 1)
      let clock = b.uint(2)
      guard clock < 3 else { return nil }
      clockRate = [32000, 44100, 48000][clock]
      if b.bit() { b.skip(36) } // time code
      sampleRate = clockRate << b.uint(2)
      if !fullChannelMix {
        b.skip(1)
        interactivityLimits = b.bit()
      } else {
        interactivityLimits = false
      }
      presentations = fullChannelMix ? 1 : b.varLen([0, 2, 4, 5]) + 1
      selection = requestedSelection
      synced = true
    }
    readPresentations(&b, sync: sync)
    guard let navigation = readNavigation(&b, sync: sync, ftocBytes: ftocBytes) else { return nil }
    if sync { smoothingEnabled = b.bit() }
    var smoothing: DtsUhdSmoothingParams?
    if smoothingEnabled {
      let bits = 9 + 3 * b.uint(2)
      let payload = b.uint(bits) + 1
      var firstSync: (Int, Int)?
      if b.bit() {
        b.skip(2) // smoothing buffer size: 64 to 256 kB (128 kB for DTS-UHD streams)
        let delay = b.uint(8)
        firstSync = (b.uint(bits - 2) * 4, delay)
      }
      smoothing = DtsUhdSmoothingParams(payload: payload, firstSync: firstSync)
    }
    let audioSize = navigation.audio.reduce(0) { $0 + $1.size }
    if smoothing == nil { guard navigation.audioOffset + audioSize <= bytes.count else { return nil } }
    return DtsUhdFrame(sync: sync, fullChannelMix: fullChannelMix, ftocBytes: ftocBytes,
                       metadataChunks: navigation.metadata, audioChunks: navigation.audio,
                       audioPayloadOffset: navigation.audioOffset, audioPayloadSize: audioSize, clockRate: clockRate,
                       sampleRate: sampleRate, duration: duration, presentationCount: presentations,
                       presentationMask: presentationMask, explicitListPresent: explicitListPresent,
                       explicitLists: explicitLists, selectable: selectable, selection: selection,
                       interactivityLimits: interactivityLimits, smoothing: smoothing)
  }

  /// ResolveAudPresParams / ExtractAudPresParams (6.4.7 to 6.4.12) for the selection.
  private func readPresentations(_ b: inout NativeBits, sync: Bool) {
    if sync {
      selectable = [Bool](repeating: false, count: presentations)
      explicitLists = [Int](repeating: 0, count: presentations)
      listPresentByPresentation = [Int](repeating: 0, count: presentations)
      presentationMask = 0
      explicitListPresent = 0
    }
    var desired = 0, all = false
    switch selection {
    case .defaultPresentation: desired = 0
    case .selectable(let n): desired = max(n, 0)
    case .objects: all = true
    }
    var counter = 0
    for p in 0..<presentations {
      if sync { selectable[p] = fullChannelMix ? true : b.bit() }
      guard selectable[p] else { listPresentByPresentation[p] = 0; continue }
      var dependencies = 0
      if sync {
        dependencies = p > 0 ? b.uint(p) : 0
        var flags = 0
        for u in 0..<p where dependencies >> u & 1 == 1 { flags |= (b.bit() ? 1 : 0) << u }
        listPresentByPresentation[p] = flags
      }
      let save = counter == desired
      for u in 0..<p {
        var value = 0, update = true
        if listPresentByPresentation[p] >> u & 1 == 1 {
          update = sync ? true : b.bit()
          if update { value = b.varLen([4, 8, 16, 32]) }
        }
        if save && update { explicitLists[u] = value }
      }
      if sync && (save || all) {
        presentationMask = dependencies | 1 << p
        explicitListPresent = listPresentByPresentation[p]
      }
      counter += 1
    }
    if sync {
      if all {
        // An object list considers every presentation and ignores the stream's explicit lists.
        presentationMask = (1 << presentations) - 1
        explicitListPresent = 0
        for p in explicitLists.indices { explicitLists[p] = 0 }
      } else if presentationMask == 0 {
        // A selection beyond the selectable presentations plays the default one; a single
        // non-selectable presentation plays as presentation 0.
        if presentations == 1 && !selectable[0] {
          presentationMask = 1
        } else if desired > 0 {
          selection = .defaultPresentation
          presentationMask = 1
        }
      }
    }
  }

  private func readNavigation(_ b: inout NativeBits, sync: Bool, ftocBytes: Int)
    -> (metadata: [(offset: Int, size: Int, crc: Bool)], audio: [DtsUhdAudioChunk], audioOffset: Int)? {
    let mdCount = fullChannelMix ? (sync ? 1 : 0) : b.varLen([2, 4, 6, 8])
    var md: [(Int, Int, Bool)] = []
    var offset = ftocBytes
    for _ in 0..<mdCount {
      let size = b.varLen([6, 9, 12, 15])
      let crc = fullChannelMix ? false : b.bit()
      md.append((offset, size, crc))
      offset += size
    }
    let audioOffset = offset
    let audioCount = fullChannelMix ? 1 : b.varLen([2, 4, 6, 8])
    if sync { chunks = [] } else { for i in chunks.indices { chunks[i].present = false } }
    var audio: [DtsUhdAudioChunk] = []
    var cursor = 0
    for _ in 0..<audioCount {
      let index = fullChannelMix ? 0 : b.varLen([2, 4, 6, 8])
      var slot = chunks.firstIndex { $0.index == index }
      if slot == nil {
        slot = chunks.firstIndex { !$0.present && $0.size == 0 } ?? chunks.count
        if slot == chunks.count { chunks.append((index, 256, 0, true)) } else { chunks[slot!] = (index, 256, 0, true) }
      }
      let s = slot!
      chunks[s].present = true
      let idsPresent = sync ? true : (fullChannelMix ? false : b.bit())
      if idsPresent { chunks[s].id = b.varLen([2, 4, 6, 8]) }
      let id = chunks[s].id // 256: a chunk whose ID was never sent (its payload is skipped)
      let size = id == 0 ? 0 : b.varLen([9, 11, 13, 16])
      chunks[s].size = size
      audio.append(DtsUhdAudioChunk(index: index, id: id, offset: cursor, size: size))
      cursor += size
    }
    for i in chunks.indices where !chunks[i].present { chunks[i].size = 0 }
    return (md, audio, audioOffset)
  }
}

/// The audio chunk payload of DTS-UHD frames with peak bit rate smoothing (6.4.15, 6.4.16): each
/// frame carries its smoothed share of the payload (at the first 4-byte boundary after the last
/// metadata chunk), scheduled ahead of its decoding time. The decoder appends it to the buffer
/// and takes each frame's audio chunks (the sizes its navigation lists) from the front. After
/// (re)synchronization the payload is used from the first XLL frame header sync word on, and
/// decoding waits the signalled number of frames (outputs muted meanwhile).
struct DtsUhdSmoothingBuffer {
  /// The largest smoothing buffer the stream can signal (256 kB).
  static let capacity = 256 * 1024

  private var buffer: [UInt8] = []
  private var delay = 0
  private var synced = false

  mutating func reset() {
    buffer.removeAll(keepingCapacity: true)
    delay = 0
    synced = false
  }

  /// This frame's audio chunk payload, or nil while buffering (or after an error).
  mutating func payload(_ bytes: [UInt8], frame: DtsUhdFrame, params: DtsUhdSmoothingParams) -> [UInt8]? {
    let start = (frame.audioPayloadOffset + 3) & ~3
    let end = min(start + params.payload, bytes.count)
    guard start <= end else { reset(); return nil }
    if !synced {
      guard let first = params.firstSync, start + first.offset <= end else { return nil }
      buffer.removeAll(keepingCapacity: true)
      buffer.append(contentsOf: bytes[(start + first.offset)..<end])
      delay = first.delay
      synced = true
      if delay > 0 { return nil }
    } else {
      guard buffer.count + (end - start) <= Self.capacity else { reset(); return nil }
      buffer.append(contentsOf: bytes[start..<end])
      if delay > 0 {
        delay -= 1
        if delay > 0 { return nil }
      }
    }
    let need = frame.audioPayloadSize
    guard need <= buffer.count else { reset(); return nil }
    let out = Array(buffer[0..<need])
    buffer.removeFirst(need)
    return out
  }
}

// MARK: - Objects (7.8)

enum DtsUhdRepresentation: Int {
  case channelMask = 0, matrix2D, matrix3D, binaural, ambisonic, audioTracks, object3D, monoMultiSource
}

/// A 3D source of an object (7.8.11.27), at one sampling point.
struct DtsUhdSource {
  var active = false
  var azimuth: Float = 0
  var elevation: Float = 0
  var radius: Float = 1
  /// The far end of a radial spread (equal to [radius] when the source has none).
  var auxRadius: Float = 1
  /// Spread angles in degrees (7.8.11.28.6 / 7.8.11.28.7): azimuth and elevation extents, or (with
  /// the object's divergence / aperture flag) a horizontal arc and a spherical cap aperture.
  var spread: Float = 0
  var spreadTwo: Float = 0
  var radiusCode = DtsUhdParameter(predefined: true)
  var azimuthCode = DtsUhdParameter(predefined: false)
  var elevationCode = DtsUhdParameter(predefined: true)
  var auxCode = DtsUhdParameter(predefined: true)
  var spreadOneCode = DtsUhdParameter(predefined: true)
  var spreadTwoCode = DtsUhdParameter(predefined: true)
}

/// A rendering exception matrix (7.8.11.29): a mix of the object's full-band waveforms into the
/// channels of [mask] (full-band speakers, left before right).
struct DtsUhdRenderException {
  var applicable = false
  var mask: UInt32 = 0
  var channels = 0
  /// Row-major [waveform][channel], Q15.
  var matrix: [Int32] = []
}

/// What the renderer needs of an object at one metadata sampling point.
struct DtsUhdObjectPoint {
  var gain: Float = 1
  var sources: [DtsUhdSource] = []
  var exception: DtsUhdRenderException?
}

final class DtsUhdObject {
  let id: Int
  var isStatic = false
  var active = true
  var representation = DtsUhdRepresentation.channelMask
  var typeDescriptor = 0
  var chunkIndex = 0
  var navigationIndex = 0
  var channelMask: UInt32 = 0
  var waveforms = 0
  var enhancedRenderer = false
  var snapCap: Float = 0
  var excludedSpeakers: UInt32 = 0
  /// bUseDivergApperObjSpread: the spread parameters are an arc and an aperture.
  var divergenceSpread = false
  /// The renderer's gain smoothing factor (7.8.11.23; the EMASmoother of ETSI TS 103 584).
  var lambda: Float = 0
  var exceptionPresent = false
  var ambisonicOrder = 0
  /// The adaptor matrix (7.8.11.18) from the transmitted waveforms to AmbiX (ACN, SN3D) signals:
  /// row-major [ACN][waveform], (order + 1)² rows.
  var ambisonicAdaptor: [Float] = []
  var points: [DtsUhdObjectPoint] = []
  // Coding state.
  private var gainCode = DtsUhdParameter(predefined: true)
  private var gain: Float = 1
  private var sources: [DtsUhdSource] = []
  private var exception = DtsUhdRenderException()
  private var lambdaCode = DtsUhdParameter(predefined: true)
  // Group definition (ids 224 to 255).
  var groupReferences: [Int] = []
  var groupMask = 0

  init(id: Int) { self.id = id }

  var isGroup: Bool { id >= 224 && id < 256 }
  var isChannelMask: Bool { [.channelMask, .matrix2D, .matrix3D, .binaural].contains(representation) }
  var is3D: Bool { representation == .object3D || representation == .monoMultiSource }

  func extractGroup(_ b: inout NativeBits, start: Bool) {
    guard !isStatic || start else { return }
    active = b.bit()
    let referencesUpdated = start ? true : b.bit()
    if referencesUpdated {
      let count = b.varLen([1, 3, 3, 4]) + 1
      groupReferences = (0..<count).map { _ in b.uint(b.bit() ? 8 : 4) }
    }
    if start || referencesUpdated || b.bit() { groupMask = b.uint(groupReferences.count) }
    if b.bit() { b.skip(b.varLen([5, 7, 9, 11]) + 1) }
  }

  func extractObject(_ b: inout NativeBits, start: Bool, duration: Int, outputMask: UInt32, limits: Bool) {
    active = id == 256 ? true : b.bit()
    if start {
      representation = DtsUhdRepresentation(rawValue: b.uint(3)) ?? .channelMask
      if id == 256 {
        chunkIndex = 0
        navigationIndex = 0
        typeDescriptor = 1
      } else {
        b.skip(3) // importance
        typeDescriptor = 0
        if b.bit() { typeDescriptor = b.uint(b.bit() ? 3 : 5) }
        let chunk = b.varLen([1, 4, 4, 8])
        if chunk < 256 { chunkIndex = chunk }
        let navigation = b.varLen([3, 3, 4, 8])
        if navigation < 256 { navigationIndex = navigation }
        if b.bit() { b.skip(6 + 1 + 1) } // per-object loudness
        // Interactivity limits.
        if b.bit(), limits, b.bit() { b.skip(2 + 3 + (is3D ? 6 : 0)) }
      }
      exceptionPresent = false
      if isChannelMask {
        let layout = representation == .binaural ? 1 : b.uint(4)
        switch layout {
        case 14: channelMask = UInt32(b.uint(16))
        case 15: channelMask = UInt32(truncatingIfNeeded: b.uint(32))
        default: channelMask = DtsUhdTables.layoutMasks[layout]
        }
        waveforms = DtsUhdMask.count(channelMask)
        exceptionPresent = layout < 2 ? false : b.bit()
      } else if is3D {
        waveforms = representation == .monoMultiSource ? 1 : b.varLen([1, 3, 3, 4]) + 1
        exceptionPresent = b.bit()
        enhancedRenderer = b.bit()
        snapCap = 0
        excludedSpeakers = 0
        divergenceSpread = false
        if enhancedRenderer {
          divergenceSpread = b.bit()
          if b.bit() { snapCap = Float(min(12 * b.uint(5), 360)) }
          excludedSpeakers = UInt32(truncatingIfNeeded: b.varLen([0, 12, 16, 20], add: false))
          b.skip(1)
        }
      } else {
        waveforms = b.varLen([1, 3, 3, 4]) + 1
        if representation == .ambisonic { extractAmbisonics(&b) }
        exceptionPresent = b.bit()
      }
      sources = [DtsUhdSource](repeating: DtsUhdSource(), count: is3D ? waveforms : 0)
      exception = DtsUhdRenderException()
    }
    extractUpdates(&b, start: start, duration: duration, outputMask: outputMask)
    if is3D || exceptionPresent {
      if let code = lambdaCode.update(&b, first: start, bits: 5) {
        lambda = DtsUhdTables.expWindowLambda[code]
      } else if start {
        lambda = 0
      }
    }
    if id < 256, b.bit() { b.skip(b.varLen([7, 9, 11, 13]) + 1) }
  }

  /// ExtractAmbisonicsMD (7.8.11.18): the adaptor matrix from the transmitted waveforms to AmbiX.
  /// The pseudo-code has slips its semantics (7.8.11.19.1) settle: indicator 2 copies the B-format
  /// matrix (not the horizontal one), mH0V has order (W − 1) / 2, and the mixed-order harmonic
  /// loops run over orders 0…m and degrees −l…l inclusive.
  private func extractAmbisonics(_ b: inout NativeBits) {
    let indicator = b.uint(3)
    let w = waveforms
    var acns: [Int] = []
    switch indicator {
    case 1, 2:
      // B format: W (sent at −3 dB, so × √2), X, Y and, for indicator 2, Z; AmbiX order W Y Z X.
      ambisonicOrder = 1
      ambisonicAdaptor = [Float](repeating: 0, count: 4 * w)
      for (wave, acn) in (indicator == 1 ? [0, 3, 1] : [0, 3, 1, 2]).enumerated() where wave < w {
        ambisonicAdaptor[acn * w + wave] = acn == 0 ? Float(2).squareRoot() : 1
      }
      return
    case 3:
      ambisonicOrder = b.uint(2) + 1
      let rows = (ambisonicOrder + 1) * (ambisonicOrder + 1)
      ambisonicAdaptor = [Float](repeating: 0, count: rows * w)
      for column in 0..<w {
        let mask = b.uint(rows)
        for row in 0..<rows where mask >> row & 1 == 1 {
          let sign: Float = b.bit() ? -1 : 1
          // Q0.15 entries sent halved: × 2 into Q1.15.
          ambisonicAdaptor[row * w + column] = sign * 2 * Float(DtsUhdTables.scaleFactors[b.uint(6)]) / 32768
        }
      }
      return
    case 4:
      // mH0V: W and the ±l harmonics of each horizontal order (2m + 1 signals).
      let m = max((w - 1) / 2, 0)
      ambisonicOrder = m
      acns = [0]
      if m >= 1 { for l in 1...m { acns += [l * l, l * l + 2 * l] } }
    case 5:
      // mH1P: full first order and the ±l harmonics above it (2m + 2 signals).
      let m = max((w - 2) / 2, 1)
      ambisonicOrder = m
      acns = [0, 1, 2, 3]
      if m >= 2 { for l in 2...m { acns += [l * l, l * l + 2 * l] } }
    case 6:
      // mHnV: m and n from the table of supported signal counts; order l keeps every degree up to
      // order n and the n + 1 outermost degrees on each side above it.
      let table: [(count: Int, m: Int, n: Int)] = [(8, 2, 1), (12, 3, 1), (15, 3, 2), (16, 4, 1), (20, 5, 1),
                                                    (21, 4, 2), (24, 4, 3), (27, 5, 2), (32, 5, 3)]
      if let entry = table.first(where: { $0.count == w }) {
        ambisonicOrder = entry.m
        for l in 0...entry.m {
          for k in -l...l where l <= entry.n || k <= -l + entry.n || k >= l - entry.n { acns.append(l * l + l + k) }
        }
      }
    default:
      break
    }
    if acns.isEmpty {
      // Indicator 0 (plain AmbiX) and anything unrecognized: the signals in ACN order.
      ambisonicOrder = max(Int(Float(w).squareRoot().rounded(.up)) - 1, 0)
      acns = Array(0..<w)
    }
    let rows = (ambisonicOrder + 1) * (ambisonicOrder + 1)
    ambisonicAdaptor = [Float](repeating: 0, count: rows * w)
    for (wave, acn) in acns.enumerated() where wave < w && acn < rows { ambisonicAdaptor[acn * w + wave] = 1 }
  }

  /// ExtractInvQuantMultiUpdtObjMD (7.8.11.21): every 512 clock periods, maybe an update.
  private func extractUpdates(_ b: inout NativeBits, start: Bool, duration: Int, outputMask: UInt32) {
    let count = max(duration >> 9, 1)
    let fullOutput = outputMask & ~(DtsUhdMask.lfe1 | DtsUhdMask.lfe2)
    let objectMask = isChannelMask ? channelMask & ~(DtsUhdMask.lfe1 | DtsUhdMask.lfe2) : 0
    let fullWaveforms = isChannelMask ? DtsUhdMask.count(objectMask) : waveforms
    points = []
    for p in 0..<count {
      let update: Bool
      let first = start && p == 0
      if first { update = true } else { update = id == 256 ? false : b.bit() }
      if update {
        if let code = gainCode.update(&b, first: first, bits: 6) {
          gain = Float(DtsUhdTables.scaleFactors[code]) / 32768
        } else if first {
          gain = 1
        }
        if is3D { extractSources(&b, first: first) }
        if exceptionPresent {
          extractException(&b, start: start, outputMask: fullOutput, objectMask: objectMask, waveforms: fullWaveforms)
        }
      }
      points.append(DtsUhdObjectPoint(gain: gain, sources: sources, exception: exceptionPresent ? exception : nil))
    }
  }

  private func extractSources(_ b: inout NativeBits, first: Bool) {
    var count = waveforms
    var indexBits = 0
    if representation == .monoMultiSource {
      count = b.varLen([2, 3, 4, 5]) + 1
      indexBits = AceMath.numBits(count)
      let needed = 1 << indexBits
      if sources.count < needed { sources += [DtsUhdSource](repeating: DtsUhdSource(), count: needed - sources.count) }
      for i in sources.indices { sources[i].active = false }
    }
    for s in 0..<count {
      let i = representation == .monoMultiSource ? b.uint(indexBits) : s
      guard i < sources.count else { return }
      var src = sources[i]
      if first && typeDescriptor == 17 { b.skip(3) }
      if let code = src.radiusCode.update(&b, first: first, bits: 6) {
        src.radius = code <= 32 ? Float(code) / 32 : 1 + pow(Float(code - 32) / 8, 2)
      } else if first { src.radius = 1 }
      if let code = src.azimuthCode.update(&b, first: first, bits: 8) {
        var a = -360 + 3 * code
        if a == 219 { a = 220 } else if a == -219 { a = -220 }
        src.azimuth = Float(min(a, 357)) / 2
      } else if first { src.azimuth = 0 }
      if let code = src.elevationCode.update(&b, first: first, bits: 7) {
        src.elevation = Float(min(-180 + 3 * code, 180)) / 2
      } else if first { src.elevation = 0 }
      if enhancedRenderer {
        if let code = src.auxCode.update(&b, first: first, bits: 6) {
          src.auxRadius = code <= 32 ? Float(code) / 32 : 1 + pow(Float(code - 32) / 8, 2)
        } else if !src.auxCode.present {
          src.auxRadius = src.radius
        }
        if let code = src.spreadOneCode.update(&b, first: first, bits: 6) {
          src.spread = Float(code < 7 ? code * 3 : (code - 3) * 6)
        } else if first { src.spread = 0 }
        if let code = src.spreadTwoCode.update(&b, first: first, bits: 6) {
          src.spreadTwo = Float(code < 7 ? code * 3 : (code - 3) * 6)
        } else if first { src.spreadTwo = 0 }
      } else {
        src.auxRadius = src.radius
      }
      src.active = true
      sources[i] = src
    }
  }

  /// ExtractREObjectMD: the applicable set for the output layout (or the largest otherwise).
  private func extractException(_ b: inout NativeBits, start: Bool, outputMask: UInt32, objectMask: UInt32,
                                waveforms: Int) {
    guard start || b.bit() else { return }
    if objectMask > 0 { b.skip(1) } // use for objects with the same mask
    let sets = b.uint(2) + 1
    var result = DtsUhdRenderException()
    for _ in 0..<sets {
      let signed = b.bit()
      let mask = UInt32(truncatingIfNeeded: b.varLen([12, 16, 20, 32], add: false))
      let channels = DtsUhdMask.count(mask)
      let superset = b.bit()
      let applicable = superset ? mask & outputMask == mask : mask == outputMask
      let save = applicable ? (!result.applicable || channels > result.channels)
                            : (!result.applicable && channels > result.channels)
      var matrix = [Int32](repeating: 0, count: save ? waveforms * channels : 0)
      for w in 0..<waveforms {
        let contributions = b.uint(channels)
        for c in 0..<channels where contributions >> c & 1 == 1 {
          let sign: Int32 = signed && b.bit() ? -1 : 1
          let value = sign * DtsUhdTables.scaleFactors[b.uint(6)]
          if save { matrix[w * channels + c] = value }
        }
      }
      if save { result = DtsUhdRenderException(applicable: applicable, mask: mask, channels: channels, matrix: matrix) }
    }
    exception = result
  }
}

// MARK: - 0x01 metadata chunk (7.2 to 7.7)

/// One active presentation's 0x01 metadata: scaling, static metadata acquisition and its objects.
final class DtsUhdPresentationMetadata {
  /// Presentation scale (linear) for 2, 5, 7 and 11 full-band output channels, when transmitted.
  private(set) var scales: [Float]?
  private var staticPresent = false
  private var staticPackets = 1
  private var staticAcquired = 0
  private(set) var objects: [DtsUhdObject] = []

  func extract(_ b: inout NativeBits, frame: DtsUhdFrame, presentation: Int, ids: [Int], outputMask: UInt32) {
    let sync = frame.sync, full = frame.fullChannelMix
    if presentation < frame.selectable.count, frame.selectable[presentation] {
      if sync {
        scales = nil
        if !full {
          var values = [Float](repeating: 1, count: 4)
          var derived = false
          for n in stride(from: 3, through: 0, by: -1) {
            if b.bit() {
              values[n] = pow(10, Float(b.uint(5) - 25) / 20)
              derived = true
            } else {
              values[n] = n == 3 ? 1 : values[n + 1]
            }
          }
          scales = derived ? values : nil
        }
        staticPresent = b.bit()
      }
      if staticPresent { extractStatic(&b, sync: sync, full: full) }
    } else {
      staticPresent = false
    }
    extractObjects(&b, frame: frame, ids: ids, outputMask: outputMask)
  }

  /// ExtractMultiFrameDistribStaticMD (7.6, 7.7): loudness and DRC metadata. A full channel mix
  /// carries it inline in the sync frame; otherwise it is split into equal packets, one per frame,
  /// assembled here and unpacked once complete (the first long-term loudness set as soon as the
  /// first packet arrives) — again only when it changed or was never unpacked.
  private func extractStatic(_ b: inout NativeBits, sync: Bool, full: Bool) {
    if sync {
      staticAcquired = 0
      staticPackets = full ? 1 : b.varLen([0, 6, 9, 12]) + 1
      if !full {
        staticPacketBytes = b.varLen([5, 7, 9, 11]) + 3
        staticBuffer = [UInt8](repeating: 0, count: staticPackets * staticPacketBytes)
      }
      staticUpdated = staticPackets > 1 ? b.bit() : true
    }
    guard staticAcquired < staticPackets else { return }
    if full {
      staticAcquired += 1
      if let parsed = DtsUhdStaticMetadata.parse(&b, full: true, firstSetOnly: false) { staticMetadata = parsed }
      return
    }
    let base = staticAcquired * staticPacketBytes
    for i in 0..<staticPacketBytes { staticBuffer[base + i] = UInt8(b.uint(8)) }
    staticAcquired += 1
    guard staticUpdated || staticMetadata == nil || staticMetadata?.complete == false else { return }
    if staticAcquired == staticPackets || staticAcquired == 1 {
      var r = NativeBits(staticBuffer)
      let firstOnly = staticAcquired < staticPackets
      if let parsed = DtsUhdStaticMetadata.parse(&r, full: false, firstSetOnly: firstOnly) {
        if firstOnly, var known = staticMetadata, known.complete {
          // Keep the DRC profiles until the whole block arrives; take the new overall loudness now.
          known.loudness = parsed.loudness + known.loudness.dropFirst()
          staticMetadata = known
        } else {
          staticMetadata = parsed
        }
      }
    }
  }

  private var staticPacketBytes = 0
  private var staticBuffer: [UInt8] = []
  private var staticUpdated = true
  /// The unpacked static loudness and DRC metadata (nil until the first packet arrived).
  private(set) var staticMetadata: DtsUhdStaticMetadata?

  private func extractObjects(_ b: inout NativeBits, frame: DtsUhdFrame, ids: [Int], outputMask: UInt32) {
    var present = Set<Int>()
    if frame.sync {
      objects = []
      if !frame.fullChannelMix, b.bit() { b.skip(4 + 4 + 3) } // reference mixing studio
    }
    for id in ids {
      if id < 224 && !b.bit() {
        let extended = b.bit()
        let skip = b.varLen([8, 10, 12, 14]) + 1
        if extended { b.skip(skip); continue }
      }
      var object = objects.first { $0.id == id }
      let start = object == nil
      if object == nil {
        object = DtsUhdObject(id: id)
        objects.append(object!)
      }
      guard let o = object else { continue }
      present.insert(id)
      if start { o.isStatic = id == 256 ? true : b.bit() }
      if o.isGroup {
        o.extractGroup(&b, start: start)
      } else {
        o.extractObject(&b, start: start, duration: frame.duration, outputMask: outputMask,
                        limits: frame.interactivityLimits)
      }
    }
    objects.removeAll { !present.contains($0.id) && !$0.isStatic }
  }

  /// The explicit object list of the presentation (7.3.1): bit n activates the n-th packed object.
  func applyExplicitList(_ mask: Int, ids: [Int]) {
    for (n, id) in ids.enumerated() {
      guard let o = objects.first(where: { $0.id == id }) else { continue }
      o.active = mask >> n & 1 == 1
    }
  }

  /// The objects that play: groups unwound in reverse packing order (7.3.2), each setting its
  /// referenced objects and groups to its activity and mask.
  func playingObjects() -> [DtsUhdObject] {
    var activity = Dictionary(uniqueKeysWithValues: objects.map { ($0.id, $0.active) })
    for group in objects.reversed() where group.isGroup {
      let on = activity[group.id] ?? false
      for (n, ref) in group.groupReferences.enumerated() where activity[ref] != nil {
        activity[ref] = on && group.groupMask >> n & 1 == 1
      }
    }
    return objects.filter { !$0.isGroup && activity[$0.id] == true }
  }
}

/// The metadata of every frame: the active presentations' 0x01 chunks (6.2 UnpackMDFrame), kept by
/// audio presentation index.
final class DtsUhdMetadata {
  private var byIndex: [Int: DtsUhdPresentationMetadata] = [:]

  /// The extracted presentations, lowest index first.
  var presentations: [DtsUhdPresentationMetadata] { byIndex.keys.sorted().compactMap { byIndex[$0] } }

  func reset() { byIndex = [:] }

  func unpack(_ bytes: [UInt8], frame: DtsUhdFrame, outputMask: UInt32) {
    if frame.sync { byIndex = [:] }
    var b = NativeBits(bytes)
    // An object list (5.3.5): each requested object plays from the first presentation carrying it.
    // The standard resets the matches only at sync frames, which would leave the non-sync frames
    // of non-static objects without metadata; the matches are made afresh in every frame.
    var wanted: [Int]?
    if case .objects(let list) = frame.selection { wanted = list }
    var matched = Set<Int>()
    for chunk in frame.metadataChunks {
      guard chunk.size > 0, chunk.offset + chunk.size <= bytes.count else { continue }
      if chunk.crc, !DtsCrc.valid(bytes, from: chunk.offset, to: chunk.offset + chunk.size) { continue }
      b.seek(toBit: chunk.offset * 8)
      guard b.uint(8) == 0x01 else { continue } // 0x02 to 0x04 are post-processing exports
      let presentation = b.varLen([0, 2, 4, 4])
      guard frame.presentationMask >> presentation & 1 == 1 else { continue }
      var ids: [Int] = [256]
      if !frame.fullChannelMix {
        let count = b.varLen([3, 4, 6, 8]) + 1
        ids = (0..<count).map { _ in b.uint(b.bit() ? 8 : 4) }
      }
      var explicitList: Int?
      if let wanted {
        var mask = 0
        for (n, id) in ids.enumerated() where wanted.contains(id) && !matched.contains(id) {
          matched.insert(id)
          mask |= 1 << n
        }
        guard mask != 0 else { continue } // no requested object here: the chunk is skipped
        explicitList = mask
      } else if frame.explicitListPresent >> presentation & 1 == 1, presentation < frame.explicitLists.count {
        explicitList = frame.explicitLists[presentation]
      }
      let md = byIndex[presentation] ?? DtsUhdPresentationMetadata()
      byIndex[presentation] = md
      md.extract(&b, frame: frame, presentation: presentation, ids: ids, outputMask: outputMask)
      if let explicitList { md.applyExplicitList(explicitList, ids: ids) }
    }
  }

  /// Presentation scale for an output with [fullBand] full-band channels (7.5.1): the highest
  /// presentation's transmitted scale for the layout class at or above it; 1 when none is sent.
  func scale(fullBand: Int) -> Float {
    let index = fullBand <= 2 ? 0 : fullBand <= 5 ? 1 : fullBand <= 7 ? 2 : 3
    for p in presentations.reversed() { if let s = p.scales { return s[index] } }
    return 1
  }

  /// The static loudness and DRC metadata of the selected presentation (the highest index that
  /// carries it).
  var staticMetadata: DtsUhdStaticMetadata? {
    for p in presentations.reversed() { if let s = p.staticMetadata { return s } }
    return nil
  }
}
