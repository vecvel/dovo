// OWNER: NAT-09
//
// Dovo's own Vorbis decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5b; Vorbis I specification,
// section 4.3): per audio packet it decodes each channel's floor, the residue vectors, undoes the
// square-polar channel coupling, multiplies in the floor curves, runs the inverse MDCT (vDSP),
// windows and overlap-adds with the previous block. The PCM between the previous block's centre
// and this block's centre comes out as interleaved Float32 in the Vorbis channel order, labelled
// with its speakers. Streams with more than 8 channels (whose extra channels the specification
// leaves undefined) decode every channel and play as 7.1 with the extra channels spread over front
// left and right (NativeSpeakerLayouts.foldBeyond71).
//
// All buffers are sized once from the headers; decoding a packet allocates nothing but the
// sample buffer handed to the renderer.

import Accelerate
import CoreMedia
import Foundation

final class VorbisDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription

  private let id: VorbisIdentification
  private let setup: VorbisSetup
  /// Decoded channels (all of them; the interleaved PCM holds them all) and the channels output (8
  /// at most: the Vorbis order defines speakers up to 7.1).
  private let codedChannels: Int
  /// Above 8 channels: the fold to 7.1 and its output.
  private let fold: NativeChannelMatrix?
  private let folded: UnsafeMutablePointer<Float>?
  private let modeBits: Int
  private let mdctShort: NativeMdct, mdctLong: NativeMdct
  /// Rising window slopes of blocksize0 / 2 and blocksize1 / 2 samples.
  private let slopeShort: [Float], slopeLong: [Float]

  // Per-channel buffers: the spectrum (blocksize1 / 2, padded for residue overruns) and the
  // previous block's windowed right half.
  private let spectra: [UnsafeMutablePointer<Float>]
  private let overlaps: [UnsafeMutablePointer<Float>]
  private let spectrumCapacity: Int
  /// One block of IMDCT output, the residue-2 interleave buffer and the interleaved PCM.
  private let block: UnsafeMutablePointer<Float>
  private let interleaved: UnsafeMutablePointer<Float>
  private let interleavedCapacity: Int
  private let pcm: UnsafeMutablePointer<Float>
  private var floorStates: [VorbisFloorState]
  private var floorUsed: [Bool]
  private var noResidue: [Bool]
  private var classifications: [Int32]
  private var classificationStride: Int
  /// The previous block's size, or 0 when there is none (start, after a reset).
  private var previousSize = 0
  /// Laced packets of one Matroska block share its timestamp: those after the first continue
  /// from where the previous output ended.
  private var lastInputPtsNs = Int64.min
  private var nextOutputPtsNs: Int64 = 0

  /// A decoder for a Matroska track's CodecPrivate (the three Xiph-laced header packets).
  convenience init?(codecPrivate: Data) {
    guard let headers = VorbisSetup.headers(codecPrivate) else { return nil }
    self.init(identification: headers[0], setup: headers[2])
  }

  init?(identification: [UInt8], setup setupPacket: [UInt8]) {
    guard let id = VorbisIdentification(identification),
          let setup = try? VorbisSetup(setupPacket, identification: id),
          let mdctShort = NativeMdct(size: id.blocksize0), let mdctLong = NativeMdct(size: id.blocksize1) else { return nil }
    let out = min(id.channels, 8)
    let fold = NativeSpeakerLayouts.foldBeyond71(id.channels)
    guard id.channels <= 8 || fold != nil, let speakers = NativeSpeakerLayouts.vorbis(out),
          let format = NativePcm.format(rate: Double(id.sampleRate), speakers: speakers) else { return nil }
    self.id = id
    self.setup = setup
    sampleRate = Double(id.sampleRate)
    channels = out
    codedChannels = id.channels
    outputFormat = format
    modeBits = VorbisCodebook.ilog(setup.modes.count - 1)
    self.mdctShort = mdctShort
    self.mdctLong = mdctLong
    slopeShort = Self.slope(id.blocksize0 / 2)
    slopeLong = Self.slope(id.blocksize1 / 2)

    let half = id.blocksize1 / 2
    let maxDimensions = setup.codebooks.map(\.dimensions).max() ?? 1
    spectrumCapacity = half + maxDimensions + 8
    spectra = (0..<id.channels).map { _ in
      let p = UnsafeMutablePointer<Float>.allocate(capacity: half + maxDimensions + 8)
      p.initialize(repeating: 0, count: half + maxDimensions + 8)
      return p
    }
    overlaps = (0..<id.channels).map { _ in
      let p = UnsafeMutablePointer<Float>.allocate(capacity: half)
      p.initialize(repeating: 0, count: half)
      return p
    }
    block = .allocate(capacity: id.blocksize1)
    block.initialize(repeating: 0, count: id.blocksize1)
    interleavedCapacity = half * id.channels + maxDimensions + 8
    interleaved = .allocate(capacity: interleavedCapacity)
    interleaved.initialize(repeating: 0, count: interleavedCapacity)
    pcm = .allocate(capacity: half * id.channels)
    pcm.initialize(repeating: 0, count: half * id.channels)
    self.fold = fold
    folded = fold == nil ? nil : .allocate(capacity: half * out)
    let floorCapacity = setup.floors.map(\.stateCapacity).max() ?? 1
    floorStates = (0..<id.channels).map { _ in VorbisFloorState(capacity: floorCapacity) }
    floorUsed = [Bool](repeating: false, count: id.channels)
    noResidue = [Bool](repeating: false, count: id.channels)
    // Classifications: per channel, every partition of the longest residue range (+ one codeword
    // of slack, as a classword fills several partitions at once).
    let maxPartitions = setup.residues.map { r -> Int in
      let span = min(r.end, half * id.channels) - min(r.begin, half * id.channels)
      return max(span, 0) / r.partitionSize + (setup.codebooks[r.classbook].dimensions)
    }.max() ?? 1
    classificationStride = maxPartitions
    classifications = [Int32](repeating: 0, count: maxPartitions * id.channels)
  }

  deinit {
    spectra.forEach { $0.deallocate() }
    overlaps.forEach { $0.deallocate() }
    block.deallocate()
    interleaved.deallocate()
    pcm.deallocate()
    folded?.deallocate()
  }

  func reset() {
    previousSize = 0
    lastInputPtsNs = .min
  }

  /// A packet's audio needs the previous block's right half: one long block back.
  var preRollNs: Int64 { Int64(Double(id.blocksize1) / sampleRate * 1_000_000_000) }

  /// The rising half of the Vorbis power-complementary window over [n] samples.
  private static func slope(_ n: Int) -> [Float] {
    (0..<n).map { i in
      let s = sin((Double(i) + 0.5) / Double(n) * Double.pi / 2)
      return Float(sin(Double.pi / 2 * s * s))
    }
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let frames = packet.withUnsafeBytes { raw -> Int in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress, !raw.isEmpty else { return 0 }
      return decodePacket(NativeLsbBits(base, count: raw.count))
    }
    let pts = ptsNs == lastInputPtsNs ? nextOutputPtsNs : ptsNs
    lastInputPtsNs = ptsNs
    nextOutputPtsNs = pts + Int64(Double(frames) / sampleRate * 1_000_000_000)
    guard frames > 0 else { return nil }
    var out = UnsafePointer(pcm)
    if let fold, let folded {
      fold.apply(pcm, frames: frames, into: folded)
      out = UnsafePointer(folded)
    }
    return NativePcm.sample(UnsafeBufferPointer(start: out, count: frames * channels), frames: frames,
                            format: outputFormat, ptsNs: pts)
  }

  // MARK: - Packet

  /// Decodes one audio packet; the frames written to [pcm].
  private func decodePacket(_ bits: NativeLsbBits) -> Int {
    var b = bits
    // A header packet (odd type) or an empty one carries no audio.
    guard !b.bit() else { return 0 }
    let modeNumber = Int(b.read(modeBits))
    guard modeNumber < setup.modes.count else { return 0 }
    let mode = setup.modes[modeNumber]
    let mapping = setup.mappings[mode.mapping]
    let n = mode.long ? id.blocksize1 : id.blocksize0
    var previousLong = true, nextLong = true
    if mode.long {
      previousLong = b.bit()
      nextLong = b.bit()
    }
    let half = n / 2
    guard !b.exhausted else { return 0 }

    // Floors.
    for c in 0..<codedChannels {
      let floor = setup.floors[mapping.submapFloor[mapping.mux[c]]]
      floorUsed[c] = floor.decode(&b, books: setup.codebooks, into: &floorStates[c])
      noResidue[c] = !floorUsed[c]
    }
    // A coupled pair is decoded if either of its channels is.
    for step in mapping.coupling where !noResidue[step.magnitude] || !noResidue[step.angle] {
      noResidue[step.magnitude] = false
      noResidue[step.angle] = false
    }

    // Residues, per submap.
    for c in 0..<codedChannels { vDSP_vclr(spectra[c], 1, vDSP_Length(spectrumCapacity)) }
    for submap in 0..<mapping.submapFloor.count {
      var members: [Int] = []
      for c in 0..<codedChannels where mapping.mux[c] == submap { members.append(c) }
      decodeResidue(setup.residues[mapping.submapResidue[submap]], &b, channels: members, n: half)
    }

    // Inverse coupling, last step first.
    for step in mapping.coupling.reversed() {
      let m = spectra[step.magnitude], a = spectra[step.angle]
      for i in 0..<half {
        let mv = m[i], av = a[i]
        if mv > 0 {
          if av > 0 { a[i] = mv - av } else { a[i] = mv; m[i] = mv + av }
        } else {
          if av > 0 { a[i] = mv + av } else { a[i] = mv; m[i] = mv - av }
        }
      }
    }

    // Floor curves, IMDCT, window and overlap-add.
    let mdct = mode.long ? mdctLong : mdctShort
    let previous = previousSize
    let frames = previous > 0 ? previous / 4 + n / 4 : 0
    for c in 0..<codedChannels {
      if floorUsed[c] {
        let floor = setup.floors[mapping.submapFloor[mapping.mux[c]]]
        floor.apply(&floorStates[c], to: spectra[c], n: half, long: mode.long)
        mdct.inverse(spectra[c], block)
      } else {
        vDSP_vclr(block, 1, vDSP_Length(n))
      }
      applyWindow(n: n, long: mode.long, previousLong: previousLong, nextLong: nextLong)
      if previous > 0 { overlapAdd(channel: c, n: n, previous: previous, frames: frames) }
      // Keep this block's right half for the next packet.
      memcpy(overlaps[c], block + half, half * MemoryLayout<Float>.size)
    }
    previousSize = n
    return frames
  }

  /// Windows the block in [block] (section 4.3.1).
  private func applyWindow(n: Int, long: Bool, previousLong: Bool, nextLong: Bool) {
    let short = id.blocksize0
    // Left half.
    if long && !previousLong {
      let start = n / 4 - short / 4
      vDSP_vclr(block, 1, vDSP_Length(start))
      slopeShort.withUnsafeBufferPointer { vDSP_vmul(block + start, 1, $0.baseAddress!, 1, block + start, 1, vDSP_Length(short / 2)) }
    } else {
      let slope = long ? slopeLong : slopeShort
      slope.withUnsafeBufferPointer { vDSP_vmul(block, 1, $0.baseAddress!, 1, block, 1, vDSP_Length(n / 2)) }
    }
    // Right half (the rising slope read backwards).
    if long && !nextLong {
      let start = n * 3 / 4 - short / 4
      slopeShort.withUnsafeBufferPointer {
        vDSP_vmul(block + start, 1, $0.baseAddress! + (short / 2 - 1), -1, block + start, 1, vDSP_Length(short / 2))
      }
      let end = start + short / 2
      vDSP_vclr(block + end, 1, vDSP_Length(n - end))
    } else {
      let slope = long ? slopeLong : slopeShort
      slope.withUnsafeBufferPointer {
        vDSP_vmul(block + n / 2, 1, $0.baseAddress! + (n / 2 - 1), -1, block + n / 2, 1, vDSP_Length(n / 2))
      }
    }
  }

  /// Writes the [frames] samples from the previous block's centre to this block's centre into
  /// channel [channel] of [pcm]: the saved right half plus this block's left half, aligned on the
  /// centre of their overlap.
  private func overlapAdd(channel c: Int, n: Int, previous: Int, frames: Int) {
    let stride = codedChannels
    let out = pcm + c
    let saved = min(frames, previous / 2)
    Self.copy(overlaps[c], 1, out, stride, saved)
    if saved < frames { vDSP_vclr(out + saved * stride, stride, vDSP_Length(frames - saved)) }
    let start = max(0, previous / 4 - n / 4)
    let blockStart = max(0, n / 4 - previous / 4)
    let count = frames - start
    vDSP_vadd(block + blockStart, 1, out + start * stride, stride, out + start * stride, stride, vDSP_Length(count))
  }

  /// A strided copy of [n] floats.
  @inline(__always)
  private static func copy(_ src: UnsafePointer<Float>, _ srcStride: Int, _ dst: UnsafeMutablePointer<Float>,
                           _ dstStride: Int, _ n: Int) {
    guard n > 0 else { return }
    var zero: Float = 0
    vDSP_vsadd(src, srcStride, &zero, dst, dstStride, vDSP_Length(n))
  }

  // MARK: - Residue

  /// Decodes residue [r] for [members] (section 8.6) into their spectra.
  private func decodeResidue(_ r: VorbisResidue, _ b: inout NativeLsbBits, channels members: [Int], n: Int) {
    guard !members.isEmpty else { return }
    if r.type == 2 {
      // All channels interleaved into one vector, decoded as format 1.
      guard members.contains(where: { !noResidue[$0] }) else { return }
      let total = n * members.count
      vDSP_vclr(interleaved, 1, vDSP_Length(interleavedCapacity))
      decodePartitions(r, &b, vectors: [interleaved], skip: [false], size: total, format: 1)
      for (k, c) in members.enumerated() {
        Self.copy(interleaved + k, members.count, spectra[c], 1, n)
      }
    } else {
      decodePartitions(r, &b, vectors: members.map { spectra[$0] }, skip: members.map { noResidue[$0] },
                       size: n, format: r.type)
    }
  }

  /// The partitioned VQ decode shared by the three residue types.
  private func decodePartitions(_ r: VorbisResidue, _ b: inout NativeLsbBits, vectors: [UnsafeMutablePointer<Float>],
                                skip: [Bool], size: Int, format: Int) {
    let begin = min(r.begin, size), end = min(r.end, size)
    let toRead = end - begin
    guard toRead > 0 else { return }
    let partitions = toRead / r.partitionSize
    let classbook = setup.codebooks[r.classbook]
    let perWord = classbook.dimensions
    guard perWord > 0, partitions + perWord <= classificationStride else { return }
    for pass in 0..<8 {
      var partition = 0
      while partition < partitions {
        if pass == 0 {
          for j in vectors.indices where !skip[j] {
            var temp = classbook.decode(&b)
            guard temp >= 0 else { return }
            var i = perWord - 1
            while i >= 0 {
              classifications[j * classificationStride + partition + i] = Int32(temp % r.classifications)
              temp /= r.classifications
              i -= 1
            }
          }
        }
        var i = 0
        while i < perWord, partition < partitions {
          for (j, vector) in vectors.enumerated() where !skip[j] {
            let vqClass = Int(classifications[j * classificationStride + partition])
            guard vqClass < r.classifications else { return }
            let bookIndex = r.books[vqClass][pass]
            guard bookIndex >= 0 else { continue }
            let book = setup.codebooks[bookIndex]
            guard book.hasLookup else { return }
            let offset = begin + partition * r.partitionSize
            if !decodeVectors(book, &b, into: vector + offset, size: r.partitionSize, format: format) { return }
          }
          i += 1
          partition += 1
        }
      }
    }
  }

  /// Adds one partition's VQ vectors into [v]; false at the end of the packet.
  @inline(__always)
  private func decodeVectors(_ book: VorbisCodebook, _ b: inout NativeLsbBits, into v: UnsafeMutablePointer<Float>,
                             size: Int, format: Int) -> Bool {
    let dims = book.dimensions
    return book.vectors.withUnsafeBufferPointer { values -> Bool in
      if format == 0 {
        let step = size / dims
        for i in 0..<step {
          let entry = book.decode(&b)
          guard entry >= 0 else { return false }
          let start = entry * dims
          for j in 0..<dims { v[i + j * step] += values[start + j] }
        }
      } else {
        var i = 0
        while i < size {
          let entry = book.decode(&b)
          guard entry >= 0 else { return false }
          let start = entry * dims
          for j in 0..<dims { v[i + j] += values[start + j] }
          i += dims
        }
      }
      return true
    }
  }
}
