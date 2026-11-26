// OWNER: NAT-09
//
// Vorbis floors (Vorbis I specification, sections 6 and 7): the spectral envelope each channel's
// residue is multiplied by. Floor 0 is an LSP filter curve on a Bark-scale map; floor 1 a piecewise
// linear curve in the dB domain. Decoding reads a floor's packet data into a per-channel state;
// rendering multiplies the curve into the channel's spectrum after the residue is decoded.

import Foundation

/// A channel's decoded floor data for the current packet.
struct VorbisFloorState {
  /// Floor 1: the coded Y values. Floor 0: the LSP coefficients.
  var values: [Int32]
  var coefficients: [Float]
  var amplitude = 0

  init(capacity: Int) {
    values = [Int32](repeating: 0, count: capacity)
    coefficients = [Float](repeating: 0, count: capacity)
  }
}

enum VorbisFloor {
  case zero(VorbisFloor0)
  case one(VorbisFloor1)

  static func read(_ b: inout NativeLsbBits, codebooks: Int, identification: VorbisIdentification) throws -> VorbisFloor {
    switch b.read(16) {
    case 0: return .zero(try VorbisFloor0(&b, codebooks: codebooks, identification: identification))
    case 1: return .one(try VorbisFloor1(&b, codebooks: codebooks))
    default: throw VorbisCodebook.SetupError.invalid
    }
  }

  /// Values a state needs to hold for this floor.
  var stateCapacity: Int {
    switch self {
    case .zero(let f): return f.order + 64
    case .one(let f): return f.xList.count
    }
  }

  /// Reads the floor of one channel; false when the channel is unused this packet.
  func decode(_ b: inout NativeLsbBits, books: [VorbisCodebook], into state: inout VorbisFloorState) -> Bool {
    switch self {
    case .zero(let f): return f.decode(&b, books: books, into: &state)
    case .one(let f): return f.decode(&b, books: books, into: &state)
    }
  }

  /// Multiplies the floor curve into [spectrum] (n values, n = blocksize / 2).
  func apply(_ state: inout VorbisFloorState, to spectrum: UnsafeMutablePointer<Float>, n: Int, long: Bool) {
    switch self {
    case .zero(let f): f.apply(state, to: spectrum, n: n, long: long)
    case .one(let f): f.apply(&state, to: spectrum, n: n)
    }
  }
}

// MARK: - Floor 0

final class VorbisFloor0 {
  let order: Int
  let rate: Int
  let barkMapSize: Int
  let amplitudeBits: Int
  let amplitudeOffset: Int
  let books: [Int]
  /// cos(ω) of each spectral line's Bark bin, and the bin itself, for the short and long blocks.
  private let cosShort: [Float], cosLong: [Float]
  private let mapShort: [Int32], mapLong: [Int32]

  init(_ b: inout NativeLsbBits, codebooks: Int, identification: VorbisIdentification) throws {
    order = Int(b.read(8))
    rate = Int(b.read(16))
    barkMapSize = Int(b.read(16))
    amplitudeBits = Int(b.read(6))
    amplitudeOffset = Int(b.read(8))
    let count = Int(b.read(4)) + 1
    var list: [Int] = []
    for _ in 0..<count { list.append(Int(b.read(8))) }
    books = list
    guard order > 0, barkMapSize > 0, rate > 0, list.allSatisfy({ $0 < codebooks }) else {
      throw VorbisCodebook.SetupError.invalid
    }
    (mapShort, cosShort) = Self.map(n: identification.blocksize0 / 2, rate: rate, size: barkMapSize)
    (mapLong, cosLong) = Self.map(n: identification.blocksize1 / 2, rate: rate, size: barkMapSize)
  }

  private static func bark(_ x: Double) -> Double {
    13.1 * atan(0.00074 * x) + 2.24 * atan(0.0000000185 * x * x) + 0.0001 * x
  }

  /// The Bark-scale bin of each of [n] spectral lines (section 6.2.3), with cos(ω) per line.
  private static func map(n: Int, rate: Int, size: Int) -> ([Int32], [Float]) {
    var map = [Int32](repeating: 0, count: n + 1)
    var cosines = [Float](repeating: 0, count: n)
    let scale = Double(size) / bark(0.5 * Double(rate))
    for i in 0..<n {
      let v = Int(floor(bark(Double(rate) * Double(i) / Double(2 * n)) * scale))
      map[i] = Int32(min(size - 1, v))
      cosines[i] = Float(cos(Double.pi * Double(map[i]) / Double(size)))
    }
    map[n] = -1
    return (map, cosines)
  }

  func decode(_ b: inout NativeLsbBits, books codebooks: [VorbisCodebook], into state: inout VorbisFloorState) -> Bool {
    let amplitude = Int(b.read(amplitudeBits))
    guard amplitude > 0 else { return false }
    let number = Int(b.read(VorbisCodebook.ilog(books.count)))
    guard number < books.count, !b.exhausted else { return false }
    let book = codebooks[books[number]]
    guard book.hasLookup else { return false }
    var count = 0
    var last: Float = 0
    while count < order {
      let entry = book.decode(&b)
      guard entry >= 0 else { return false }
      let start = book.vectorStart(entry)
      for j in 0..<book.dimensions where count + j < state.coefficients.count {
        state.coefficients[count + j] = book.vectors[start + j] + last
      }
      count += book.dimensions
      last = state.coefficients[min(count, state.coefficients.count) - 1]
    }
    state.amplitude = amplitude
    return true
  }

  func apply(_ state: VorbisFloorState, to spectrum: UnsafeMutablePointer<Float>, n: Int, long: Bool) {
    let map = long ? mapLong : mapShort
    let cosines = long ? cosLong : cosShort
    guard map.count == n + 1 else { return }
    let lsp = (0..<order).map { Float(cos(Double(state.coefficients[$0]))) }
    let maxAmplitude = Double((1 << amplitudeBits) - 1)
    let gain = Double(state.amplitude) * Double(amplitudeOffset) / maxAmplitude
    var i = 0
    while i < n {
      let w = cosines[i]
      var p: Float, q: Float
      if order & 1 == 1 {
        p = 1 - w * w
        q = 0.25
        var j = 0
        while j < (order - 1) / 2 {
          let d = lsp[2 * j + 1] - w
          p *= 4 * d * d
          j += 1
        }
        j = 0
        while j <= (order - 1) / 2 {
          let d = lsp[2 * j] - w
          q *= 4 * d * d
          j += 1
        }
      } else {
        p = (1 - w) / 2
        q = (1 + w) / 2
        for j in 0..<(order / 2) {
          let dp = lsp[2 * j + 1] - w, dq = lsp[2 * j] - w
          p *= 4 * dp * dp
          q *= 4 * dq * dq
        }
      }
      let value = Float(exp(0.11512925 * (gain / Double((p + q).squareRoot()) - Double(amplitudeOffset))))
      let bin = map[i]
      while i < n, map[i] == bin {
        spectrum[i] *= value
        i += 1
      }
    }
  }
}

// MARK: - Floor 1

final class VorbisFloor1 {
  private let partitionClass: [Int]
  private let classDimensions: [Int]
  private let classSubclasses: [Int]
  private let classMasterbook: [Int]
  /// Per class, 2^subclasses books (-1: none).
  private let subclassBooks: [[Int]]
  private let multiplier: Int
  let xList: [Int]
  /// xList indices in increasing X order, and each point's neighbours (section 9.2.4, 9.2.5).
  private let sorted: [Int]
  private let low: [Int], high: [Int]
  // Per-render scratch (channels render one after another).
  private var finalY: [Int32]
  private var used: [Bool]

  /// `floor1_inverse_dB_table`: 256 steps from about −140 dB to 0 dB.
  private static let inverseDb: [Float] = (0..<256).map { Float(1.0649863e-07 * pow(1.0 / 1.0649863e-07, Double($0) / 255.0)) }
  private static let ranges = [256, 128, 86, 64]

  init(_ b: inout NativeLsbBits, codebooks: Int) throws {
    let partitions = Int(b.read(5))
    var classes: [Int] = []
    for _ in 0..<partitions { classes.append(Int(b.read(4))) }
    partitionClass = classes
    let classCount = (classes.max() ?? -1) + 1
    var dims: [Int] = [], subs: [Int] = [], masters: [Int] = [], subBooks: [[Int]] = []
    for _ in 0..<classCount {
      dims.append(Int(b.read(3)) + 1)
      let sub = Int(b.read(2))
      subs.append(sub)
      masters.append(sub != 0 ? Int(b.read(8)) : 0)
      var list: [Int] = []
      for _ in 0..<(1 << sub) { list.append(Int(b.read(8)) - 1) }
      subBooks.append(list)
    }
    classDimensions = dims
    classSubclasses = subs
    classMasterbook = masters
    subclassBooks = subBooks
    multiplier = Int(b.read(2)) + 1
    let rangeBits = Int(b.read(4))
    var x = [0, 1 << rangeBits]
    for c in classes {
      for _ in 0..<dims[c] { x.append(Int(b.read(rangeBits))) }
    }
    xList = x
    guard x.count <= 65 * 4, !b.exhausted,
          masters.allSatisfy({ $0 < codebooks }), subBooks.allSatisfy({ $0.allSatisfy { $0 < codebooks } }),
          Set(x).count == x.count else { throw VorbisCodebook.SetupError.invalid }
    sorted = x.indices.sorted { x[$0] < x[$1] }
    var lowList = [Int](repeating: 0, count: x.count), highList = [Int](repeating: 0, count: x.count)
    for i in 2..<x.count {
      var lo = 0, hi = 1, loX = -1, hiX = Int.max
      for j in 0..<i {
        if x[j] < x[i], x[j] > loX { lo = j; loX = x[j] }
        if x[j] > x[i], x[j] < hiX { hi = j; hiX = x[j] }
      }
      lowList[i] = lo
      highList[i] = hi
    }
    low = lowList
    high = highList
    finalY = [Int32](repeating: 0, count: x.count)
    used = [Bool](repeating: false, count: x.count)
  }

  func decode(_ b: inout NativeLsbBits, books: [VorbisCodebook], into state: inout VorbisFloorState) -> Bool {
    guard b.bit() else { return false }
    let range = Self.ranges[multiplier - 1]
    let bits = VorbisCodebook.ilog(range - 1)
    state.values[0] = Int32(b.read(bits))
    state.values[1] = Int32(b.read(bits))
    var offset = 2
    for c in partitionClass {
      let dims = classDimensions[c], subBits = classSubclasses[c]
      let mask = (1 << subBits) - 1
      var cval = 0
      if subBits > 0 {
        cval = books[classMasterbook[c]].decode(&b)
        guard cval >= 0 else { return false }
      }
      for j in 0..<dims {
        let book = subclassBooks[c][cval & mask]
        cval >>= subBits
        if book >= 0 {
          let v = books[book].decode(&b)
          guard v >= 0 else { return false }
          state.values[offset + j] = Int32(v)
        } else {
          state.values[offset + j] = 0
        }
      }
      offset += dims
    }
    return !b.exhausted
  }

  @inline(__always)
  private static func renderPoint(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ x: Int) -> Int {
    let dy = y1 - y0, adx = x1 - x0
    let off = abs(dy) * (x - x0) / adx
    return dy < 0 ? y0 - off : y0 + off
  }

  /// Multiplies the line from (x0, y0) to (x1, y1) (section 9.2.7) into [v], up to [n].
  @inline(__always)
  private static func renderLine(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ v: UnsafeMutablePointer<Float>, _ n: Int) {
    let dy = y1 - y0, adx = x1 - x0
    guard adx > 0, x0 < n else { return }
    let base = dy / adx
    let sy = dy < 0 ? base - 1 : base + 1
    let ady = abs(dy) - abs(base) * adx
    var y = y0, err = 0
    let end = min(x1, n)
    v[x0] *= inverseDb[min(max(y, 0), 255)]
    var x = x0 + 1
    while x < end {
      err += ady
      if err >= adx {
        err -= adx
        y += sy
      } else {
        y += base
      }
      v[x] *= inverseDb[min(max(y, 0), 255)]
      x += 1
    }
  }

  func apply(_ state: inout VorbisFloorState, to v: UnsafeMutablePointer<Float>, n: Int) {
    let range = Self.ranges[multiplier - 1]
    // Step 1: amplitude value synthesis.
    used[0] = true
    used[1] = true
    finalY[0] = state.values[0]
    finalY[1] = state.values[1]
    for i in 2..<xList.count {
      let lo = low[i], hi = high[i]
      let predicted = Self.renderPoint(xList[lo], Int(finalY[lo]), xList[hi], Int(finalY[hi]), xList[i])
      let val = Int(state.values[i])
      let highRoom = range - predicted, lowRoom = predicted
      let room = min(highRoom, lowRoom) * 2
      if val != 0 {
        used[lo] = true
        used[hi] = true
        used[i] = true
        if val >= room {
          finalY[i] = Int32(highRoom > lowRoom ? val - lowRoom + predicted : predicted - val + highRoom - 1)
        } else {
          finalY[i] = Int32(val & 1 == 1 ? predicted - (val + 1) / 2 : predicted + val / 2)
        }
      } else {
        used[i] = false
        finalY[i] = Int32(predicted)
      }
    }
    // Step 2: curve synthesis in X order.
    var lx = 0, ly = Int(finalY[sorted[0]]) * multiplier, hx = 0, hy = 0
    for k in 1..<sorted.count {
      let i = sorted[k]
      guard used[i] else { continue }
      hy = Int(finalY[i]) * multiplier
      hx = xList[i]
      Self.renderLine(lx, ly, hx, hy, v, n)
      lx = hx
      ly = hy
    }
    if hx < n { Self.renderLine(hx, hy, n, hy, v, n) }
  }
}
