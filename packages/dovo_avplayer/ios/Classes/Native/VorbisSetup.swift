// OWNER: NAT-09
//
// The three Vorbis header packets (Vorbis I specification, section 4.2): identification (channels,
// rate, block sizes), comment (skipped) and setup (codebooks, floors, residues, mappings, modes).
// Matroska stores the three Xiph-laced in CodecPrivate; Ogg carries them as the first packets.

import Foundation

struct VorbisIdentification {
  let channels: Int
  let sampleRate: Int
  let blocksize0: Int
  let blocksize1: Int

  /// The identification header packet (type 1).
  init?(_ packet: [UInt8]) {
    guard packet.count >= 30, packet[0] == 1, Array(packet[1..<7]) == Array("vorbis".utf8) else { return nil }
    func u32(_ i: Int) -> Int { Int(packet[i]) | Int(packet[i + 1]) << 8 | Int(packet[i + 2]) << 16 | Int(packet[i + 3]) << 24 }
    guard u32(7) == 0 else { return nil }
    channels = Int(packet[11])
    sampleRate = u32(12)
    blocksize0 = 1 << Int(packet[28] & 0x0F)
    blocksize1 = 1 << Int(packet[28] >> 4)
    guard channels > 0, sampleRate > 0, blocksize0 >= 64, blocksize1 <= 8192, blocksize0 <= blocksize1,
          packet[29] & 1 == 1 else { return nil }
  }
}

/// A residue configuration (section 8).
struct VorbisResidue {
  let type: Int
  let begin: Int
  let end: Int
  let partitionSize: Int
  let classifications: Int
  let classbook: Int
  /// Per classification, the book of each of the 8 passes (-1: none).
  let books: [[Int]]

  init(_ b: inout NativeLsbBits, codebooks: Int) throws {
    type = Int(b.read(16))
    begin = Int(b.read(24))
    end = Int(b.read(24))
    partitionSize = Int(b.read(24)) + 1
    classifications = Int(b.read(6)) + 1
    classbook = Int(b.read(8))
    var cascade: [Int] = []
    for _ in 0..<classifications {
      var bits = Int(b.read(3))
      if b.bit() { bits |= Int(b.read(5)) << 3 }
      cascade.append(bits)
    }
    var list: [[Int]] = []
    for c in cascade {
      var passes = [Int](repeating: -1, count: 8)
      for pass in 0..<8 where c & (1 << pass) != 0 { passes[pass] = Int(b.read(8)) }
      list.append(passes)
    }
    books = list
    guard type <= 2, classbook < codebooks, list.allSatisfy({ $0.allSatisfy { $0 < codebooks } }) else {
      throw VorbisCodebook.SetupError.invalid
    }
  }
}

/// A mapping (section 4.2.4, type 0): channel coupling and which floor and residue each submap uses.
struct VorbisMapping {
  let coupling: [(magnitude: Int, angle: Int)]
  /// The submap of each channel.
  let mux: [Int]
  let submapFloor: [Int]
  let submapResidue: [Int]

  init(_ b: inout NativeLsbBits, channels: Int, floors: Int, residues: Int) throws {
    guard b.read(16) == 0 else { throw VorbisCodebook.SetupError.invalid }
    let submaps = b.bit() ? Int(b.read(4)) + 1 : 1
    var pairs: [(Int, Int)] = []
    if b.bit() {
      let steps = Int(b.read(8)) + 1
      let bits = VorbisCodebook.ilog(channels - 1)
      for _ in 0..<steps {
        let m = Int(b.read(bits)), a = Int(b.read(bits))
        guard m != a, m < channels, a < channels else { throw VorbisCodebook.SetupError.invalid }
        pairs.append((m, a))
      }
    }
    coupling = pairs
    guard b.read(2) == 0 else { throw VorbisCodebook.SetupError.invalid }
    var muxList = [Int](repeating: 0, count: channels)
    if submaps > 1 {
      for c in 0..<channels {
        muxList[c] = Int(b.read(4))
        guard muxList[c] < submaps else { throw VorbisCodebook.SetupError.invalid }
      }
    }
    mux = muxList
    var floorList: [Int] = [], residueList: [Int] = []
    for _ in 0..<submaps {
      b.skip(8)
      floorList.append(Int(b.read(8)))
      residueList.append(Int(b.read(8)))
    }
    guard floorList.allSatisfy({ $0 < floors }), residueList.allSatisfy({ $0 < residues }) else {
      throw VorbisCodebook.SetupError.invalid
    }
    submapFloor = floorList
    submapResidue = residueList
  }
}

struct VorbisMode {
  let long: Bool
  let mapping: Int
}

/// Everything the setup header configures.
struct VorbisSetup {
  let codebooks: [VorbisCodebook]
  let floors: [VorbisFloor]
  let residues: [VorbisResidue]
  let mappings: [VorbisMapping]
  let modes: [VorbisMode]

  /// The setup header packet (type 5).
  init(_ packet: [UInt8], identification id: VorbisIdentification) throws {
    guard packet.count > 7, packet[0] == 5, Array(packet[1..<7]) == Array("vorbis".utf8) else {
      throw VorbisCodebook.SetupError.invalid
    }
    var setup: VorbisSetup?
    try packet.withUnsafeBufferPointer { raw in
      var b = NativeLsbBits(raw.baseAddress! + 7, count: raw.count - 7)
      var books: [VorbisCodebook] = []
      for _ in 0..<(Int(b.read(8)) + 1) { books.append(try VorbisCodebook(&b)) }
      // Time domain transforms: placeholders, all zero.
      for _ in 0..<(Int(b.read(6)) + 1) where b.read(16) != 0 { throw VorbisCodebook.SetupError.invalid }
      var floors: [VorbisFloor] = []
      for _ in 0..<(Int(b.read(6)) + 1) { floors.append(try VorbisFloor.read(&b, codebooks: books.count, identification: id)) }
      var residues: [VorbisResidue] = []
      for _ in 0..<(Int(b.read(6)) + 1) { residues.append(try VorbisResidue(&b, codebooks: books.count)) }
      var mappings: [VorbisMapping] = []
      for _ in 0..<(Int(b.read(6)) + 1) {
        mappings.append(try VorbisMapping(&b, channels: id.channels, floors: floors.count, residues: residues.count))
      }
      var modes: [VorbisMode] = []
      for _ in 0..<(Int(b.read(6)) + 1) {
        let long = b.bit()
        guard b.read(16) == 0, b.read(16) == 0 else { throw VorbisCodebook.SetupError.invalid }
        let mapping = Int(b.read(8))
        guard mapping < mappings.count else { throw VorbisCodebook.SetupError.invalid }
        modes.append(VorbisMode(long: long, mapping: mapping))
      }
      guard b.bit(), !b.exhausted else { throw VorbisCodebook.SetupError.invalid }
      setup = VorbisSetup(codebooks: books, floors: floors, residues: residues, mappings: mappings, modes: modes)
    }
    guard let setup else { throw VorbisCodebook.SetupError.invalid }
    self = setup
  }

  private init(codebooks: [VorbisCodebook], floors: [VorbisFloor], residues: [VorbisResidue],
               mappings: [VorbisMapping], modes: [VorbisMode]) {
    self.codebooks = codebooks
    self.floors = floors
    self.residues = residues
    self.mappings = mappings
    self.modes = modes
  }

  /// The three header packets of a Matroska CodecPrivate (Xiph lacing: count − 1, then the sizes
  /// of all but the last packet as runs of 255-terminated bytes).
  static func headers(_ data: Data) -> [[UInt8]]? {
    let bytes = [UInt8](data)
    guard bytes.count > 3, bytes[0] == 2 else { return nil }
    var offset = 1
    var sizes: [Int] = []
    for _ in 0..<2 {
      var size = 0
      while offset < bytes.count {
        let v = Int(bytes[offset])
        offset += 1
        size += v
        if v < 255 { break }
      }
      sizes.append(size)
    }
    guard offset + sizes[0] + sizes[1] <= bytes.count else { return nil }
    let first = Array(bytes[offset..<(offset + sizes[0])])
    let second = Array(bytes[(offset + sizes[0])..<(offset + sizes[0] + sizes[1])])
    let third = Array(bytes[(offset + sizes[0] + sizes[1])...])
    return [first, second, third]
  }
}
