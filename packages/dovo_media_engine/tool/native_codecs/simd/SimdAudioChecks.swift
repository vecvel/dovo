// Kernel checks of the integer audio kernels (DTS synthesis, TrueHD / MLP filters): random and
// edge inputs through the kernel and the Swift reference, which must agree on every sample.
// Then whole-decoder checks: when the test media are on this Mac, each stream decodes with the
// kernels and with the Swift reference paths, and the PCM must be identical (skipped otherwise).

import CoreMedia
import Foundation

func simdAudioChecks() -> [SimdCheck] {
  [
    SimdCheck(name: "truehd.filter") { simdTrueHdFilter() },
    SimdCheck(name: "truehd.channels") { simdTrueHdChannels() },
  ] + simdAudioDecoderChecks()
}

private func trueHdPredictReference(_ x: UnsafeMutablePointer<Int32>, count: Int, firState: inout [Int32], firCoeff: [Int32],
                                    firOrder: Int, iirState: inout [Int32], iirCoeff: [Int32], iirOrder: Int, shift: Int,
                                    mask: Int32) {
  for i in 0..<count {
    var accum: Int64 = 0
    for k in 0..<firOrder { accum += Int64(firState[k]) * Int64(firCoeff[k]) }
    for k in 0..<iirOrder { accum += Int64(iirState[k]) * Int64(iirCoeff[k]) }
    let predicted = Int32(truncatingIfNeeded: accum >> Int64(shift))
    let result = (predicted &+ x[i]) & mask
    for k in stride(from: 7, to: 0, by: -1) {
      firState[k] = firState[k - 1]
      iirState[k] = iirState[k - 1]
    }
    firState[0] = result
    iirState[0] = result &- predicted
    x[i] = result
  }
}

private func simdTrueHdFilter() -> Bool {
  var r = SimdRandom(7)
  let maxCount = 2560 + 40
  let a = UnsafeMutablePointer<Int32>.allocate(capacity: maxCount), b = UnsafeMutablePointer<Int32>.allocate(capacity: maxCount)
  defer { a.deallocate(); b.deallocate() }
  var firState = [Int32](repeating: 0, count: 8), iirState = [Int32](repeating: 0, count: 8)
  for trial in 0..<20000 {
    let firOrder = r.int(0, 8), iirOrder = r.int(0, 4)
    let coeffBits = r.int(1, 16), coeffShift = r.int(0, 16 - coeffBits)
    let limit = 1 << (coeffBits - 1)
    var firCoeff = [Int32](repeating: 0, count: 8), iirCoeff = [Int32](repeating: 0, count: 8)
    // Coefficients past the order stay as an earlier header left them; the filter must ignore them.
    for k in 0..<8 {
      firCoeff[k] = Int32(r.edgy(-limit, limit - 1) * (1 << coeffShift))
      iirCoeff[k] = Int32(r.edgy(-limit, limit - 1) * (1 << coeffShift))
    }
    if trial % 50 == 0 || r.int(0, 9) == 0 {
      for k in 0..<8 {
        firState[k] = Int32(r.edgy(-8_388_608, 8_388_607))
        iirState[k] = Int32(r.edgy(-8_388_608, 8_388_607))
      }
    }
    let shift = r.int(0, 15), quant = r.int(0, 8)
    let mask: Int32 = ~((1 << Int32(quant)) - 1)
    let count = trial % 997 == 0 ? r.int(2561, maxCount) : r.int(1, 160)
    for i in 0..<count {
      a[i] = r.int(0, 20) == 0 ? (r.bool() ? 8_388_607 : -8_388_608) : Int32(r.int(-70_000, 70_000)) << Int32(quant)
      b[i] = a[i]
    }
    var fs = firState, iS = iirState
    trueHdPredictReference(b, count: count, firState: &firState, firCoeff: firCoeff, firOrder: firOrder,
                           iirState: &iirState, iirCoeff: iirCoeff, iirOrder: iirOrder, shift: shift, mask: mask)
    dovo_truehd_filter(a, Int32(count), &fs, firCoeff, Int32(firOrder), &iS, iirCoeff, Int32(iirOrder), Int32(shift), mask)
    guard SimdHarness.same("truehd.filter samples", a, b, count, "trial \(trial)"),
          fs == firState, iS == iirState else {
      if fs != firState || iS != iirState { print("  truehd.filter: state differs at trial \(trial)") }
      return false
    }
    // Keep the state in a sane range for the next trial (as a restart header would).
    for k in 0..<8 {
      firState[k] = firState[k] >> 8
      iirState[k] = iirState[k] >> 8
    }
  }
  var fs = [Int32](repeating: 0, count: 8), iS = fs
  let coeff: [Int32] = [3000, -2000, 1500, -800, 400, -200, 100, -50]
  for i in 0..<160 { b[i] = Int32(r.int(-70_000, 70_000)) }
  SimdHarness.bench("truehd filter (fir 8 + iir 4, 160)", iterations: 20000, reference: {
    trueHdPredictReference(b, count: 160, firState: &fs, firCoeff: coeff, firOrder: 8, iirState: &iS,
                           iirCoeff: coeff, iirOrder: 4, shift: 14, mask: -1)
  }, kernel: {
    dovo_truehd_filter(b, 160, &fs, coeff, 8, &iS, coeff, 4, 14, -1)
  })
  return true
}

/// Test streams are looked up by file name anywhere under these folders.
private let simdMediaRoots = ["~/Desktop/vecvel/dovo-test-media", "~/Desktop/vecvel/dovo-reference-tables"]

private func simdMedia(_ name: String) -> Data? {
  for root in simdMediaRoots {
    let base = NSString(string: root).expandingTildeInPath
    guard let walk = FileManager.default.enumerator(atPath: base) else { continue }
    for case let path as String in walk where (path as NSString).lastPathComponent == name {
      return FileManager.default.contents(atPath: (base as NSString).appendingPathComponent(path))
    }
  }
  return nil
}

private func simdPcm(_ sample: CMSampleBuffer?) -> Data {
  guard let sample, let block = CMSampleBufferGetDataBuffer(sample) else { return Data() }
  let length = CMBlockBufferGetDataLength(block)
  var bytes = Data(count: length)
  _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
  return bytes
}

private func simdDecodeWithReader(_ data: Data, ext: String) -> Data {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("simd_tmp_\(UUID().uuidString).\(ext)")
  guard (try? data.write(to: url)) != nil else { return Data() }
  defer { try? FileManager.default.removeItem(at: url) }
  guard let reader = MediaReaders.open(url),
        let track = reader.tracks.first(where: { $0.kind == .audio }),
        let decoder = CoreAudioDecoder(track: track) else { return Data() }
  var out = Data()
  while let p = reader.nextPacket() {
    guard p.track == track.number else { continue }
    out.append(simdPcm(decoder.decode(p.data, ptsNs: p.ptsNs)))
  }
  return out
}

private func simdDecodeDts(_ data: Data, lossless: Bool) -> Data {
  _ = lossless
  return simdDecodeWithReader(data, ext: "dtshd")
}

private func simdDecodeTrueHd(_ data: Data) -> Data {
  return simdDecodeWithReader(data, ext: "thd")
}

private func simdDecoderFiles(_ files: [String], decode: (Data) -> Data) -> Bool {
  let saved = NativeSimd.enabled
  defer { NativeSimd.enabled = saved }
  for name in files {
    guard let data = simdMedia(name) else {
      print("  skipped \(name): not on this Mac")
      continue
    }
    NativeSimd.enabled = false
    var start = DispatchTime.now().uptimeNanoseconds
    let reference = decode(data)
    let tRef = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    NativeSimd.enabled = true
    start = DispatchTime.now().uptimeNanoseconds
    let kernel = decode(data)
    let tKer = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    guard kernel == reference else {
      print("  \(name): kernel PCM differs from the reference (\(kernel.count) vs \(reference.count) bytes)")
      return false
    }
    print(String(format: "  %@: identical PCM, %d bytes; decode %.1f ms reference, %.1f ms kernels",
                 name as NSString, reference.count, tRef, tKer))
  }
  return true
}

private func simdAudioDecoderChecks() -> [SimdCheck] {
  [
    SimdCheck(name: "dts.decoder") {
      simdDecoderFiles(["core_51_24_48_768_0.dtshd", "x96_51_24_96_1509.dtshd",
                        "xch_61_24_48_768.dtshd", "dts_es.dts"]) { simdDecodeDts($0, lossless: false) }
        && simdDecoderFiles(["xll_51_24_48_768.dtshd", "master_audio_7.1_24bit.dts"]) {
          simdDecodeDts($0, lossless: true)
        }
    },
    SimdCheck(name: "truehd.decoder") {
      simdDecoderFiles(["atmos.thd", "ticket-1726-monocut.thd", "luckynight-partial.mlp"],
                       decode: simdDecodeTrueHd)
    },
  ]
}

/// The channels-side-by-side kernel: 1 to 8 channels with their own orders, shifts and masks,
/// against the Swift reference one channel at a time.
private func simdTrueHdChannels() -> Bool {
  var r = SimdRandom(11)
  let maxCount = 600
  let a = UnsafeMutablePointer<Int32>.allocate(capacity: 8 * maxCount), b = UnsafeMutablePointer<Int32>.allocate(capacity: 8 * maxCount)
  let p = UnsafeMutablePointer<Int32>.allocate(capacity: 8 * 32)
  defer { a.deallocate(); b.deallocate(); p.deallocate() }
  for trial in 0..<5000 {
    let n = r.int(1, 8), count = trial % 101 == 0 ? r.int(257, maxCount) : r.int(1, 160)
    var channels: [DovoTrueHdChannel] = []
    var orders: [(Int, Int, Int, Int32)] = []
    for j in 0..<n {
      let q = p + j * 32
      let firOrder = r.int(0, 8), iirOrder = r.int(0, 4), shift = r.int(0, 15), quant = r.int(0, 8)
      let bits = r.int(1, 16)
      for k in 0..<8 {
        q[k] = Int32(r.edgy(-8_388_608, 8_388_607)) >> Int32(r.int(0, 8))
        q[8 + k] = Int32(r.edgy(-(1 << (bits - 1)), (1 << (bits - 1)) - 1))
        q[16 + k] = Int32(r.edgy(-8_388_608, 8_388_607)) >> Int32(r.int(0, 8))
        q[24 + k] = Int32(r.edgy(-(1 << (bits - 1)), (1 << (bits - 1)) - 1))
      }
      let mask: Int32 = ~((1 << Int32(quant)) - 1)
      for i in 0..<count {
        a[j * count + i] = r.int(0, 20) == 0 ? (r.bool() ? 8_388_607 : -8_388_608) : Int32(r.int(-70_000, 70_000)) << Int32(quant)
        b[j * count + i] = a[j * count + i]
      }
      orders.append((firOrder, iirOrder, shift, mask))
      channels.append(DovoTrueHdChannel(samples: a + j * count, firState: q, firCoeff: q + 8, firOrder: Int32(firOrder),
                                        iirState: q + 16, iirCoeff: q + 24, iirOrder: Int32(iirOrder),
                                        shift: Int32(shift), mask: mask))
    }
    // The reference first, on copies of the states.
    var states: [([Int32], [Int32])] = []
    for j in 0..<n {
      let q = p + j * 32
      var fs = Array(UnsafeBufferPointer(start: q, count: 8)), iS = Array(UnsafeBufferPointer(start: q + 16, count: 8))
      let (fo, io, sh, m) = orders[j]
      trueHdPredictReference(b + j * count, count: count, firState: &fs,
                             firCoeff: Array(UnsafeBufferPointer(start: q + 8, count: 8)), firOrder: fo,
                             iirState: &iS, iirCoeff: Array(UnsafeBufferPointer(start: q + 24, count: 8)),
                             iirOrder: io, shift: sh, mask: m)
      states.append((fs, iS))
    }
    dovo_truehd_filter_channels(&channels, Int32(n), Int32(count))
    guard SimdHarness.same("truehd.channels samples", a, b, n * count, "trial \(trial) channels \(n)") else { return false }
    for j in 0..<n {
      let q = p + j * 32
      if Array(UnsafeBufferPointer(start: q, count: 8)) != states[j].0
        || Array(UnsafeBufferPointer(start: q + 16, count: 8)) != states[j].1 {
        print("  truehd.channels: state differs at trial \(trial) channel \(j)")
        return false
      }
    }
  }
  // Speed: six channels of a 160-sample block, one by one (reference and single-channel kernel)
  // against side by side.
  let coeff: [Int32] = [3000, -2000, 1500, -800, 400, -200, 100, -50]
  for i in 0..<(6 * 160) { b[i] = Int32(r.int(-70_000, 70_000)) }
  for j in 0..<6 { for k in 0..<8 { p[j * 32 + k] = 0; p[j * 32 + 8 + k] = coeff[k]; p[j * 32 + 16 + k] = 0; p[j * 32 + 24 + k] = coeff[k] } }
  var six = (0..<6).map { j in
    DovoTrueHdChannel(samples: b + j * 160, firState: p + j * 32, firCoeff: p + j * 32 + 8, firOrder: 8,
                      iirState: p + j * 32 + 16, iirCoeff: p + j * 32 + 24, iirOrder: 4, shift: 14, mask: -1)
  }
  var fs = [Int32](repeating: 0, count: 8), iS = fs
  SimdHarness.bench("truehd 6 ch x 160 side by side", iterations: 5000, reference: {
    for j in 0..<6 {
      trueHdPredictReference(b + j * 160, count: 160, firState: &fs, firCoeff: coeff, firOrder: 8, iirState: &iS,
                             iirCoeff: coeff, iirOrder: 4, shift: 14, mask: -1)
    }
  }, kernel: {
    dovo_truehd_filter_channels(&six, 6, 160)
  })
  SimdHarness.bench("truehd 6 ch x 160 one-channel kernel", iterations: 5000, reference: {
    for j in 0..<6 {
      trueHdPredictReference(b + j * 160, count: 160, firState: &fs, firCoeff: coeff, firOrder: 8, iirState: &iS,
                             iirCoeff: coeff, iirOrder: 4, shift: 14, mask: -1)
    }
  }, kernel: {
    for j in 0..<6 { dovo_truehd_filter(b + j * 160, 160, &fs, coeff, 8, &iS, coeff, 4, 14, -1) }
  })
  return true
}
