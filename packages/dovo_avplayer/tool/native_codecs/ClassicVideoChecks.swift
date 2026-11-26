// Classic, pro and game video decoders in the Mac harness (docs/v1.2/player/NATIVE_ENGINE.md,
// "Classic, pro and game video"):
//
//   run.sh frames <file> <out.raw> [max]   every decoded frame's raw samples, in the codec's own layout
//                                          (the printed layout names it), for a check against a
//                                          reference decode
//   run.sh fuzz <file> [seed]              truncated and corrupted packets: no crash, no hang
//   run.sh audio <file> <out.f32>          the first audio track through its decoder (interleaved Float32)

import CoreMedia
import Foundation

enum ClassicVideoChecks {
  static func run(_ args: [String]) {
    switch args[1] {
    case "frames":
      frames(args[2], out: args.count > 3 ? args[3] : nil, max: args.count > 4 ? Int(args[4]) ?? .max : .max)
    case "fuzz":
      var seed = UInt64(args.count > 3 ? Int(args[3]) ?? 1 : 1)
      func next() -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int(truncatingIfNeeded: seed >> 33)
      }
      frames(args[2], out: nil, max: 400) { data in
        guard !data.isEmpty else { return }
        switch next() % 4 {
        case 0: data = data.prefix(next() % data.count)
        case 1:
          for _ in 0..<8 {
            let i = next() % data.count
            data[data.startIndex + i] = UInt8(truncatingIfNeeded: next())
          }
        case 2:
          let i = next() % data.count
          for k in i..<min(data.count, i + 64) { data[data.startIndex + k] = 0xFF }
        default: break
        }
      }
    case "audio":
      audio(args[2], out: args.count > 3 ? args[3] : nil)
    default:
      break
    }
  }

  static func frames(_ path: String, out: String?, max: Int, mutate: ((inout Data) -> Void)? = nil) {
    guard let reader = MediaReaders.open(URL(fileURLWithPath: path)) else { fail("no reader") }
    guard let track = reader.tracks.first(where: { $0.kind == .video }) else { fail("no video track") }
    guard let codec = ClassicVideoCodecs.makeCodec(track) else { fail("no decoder for \(track.codecId)") }
    FileManager.default.createFile(atPath: out ?? "/dev/null", contents: nil)
    let handle = out.flatMap { FileHandle(forWritingAtPath: $0) }
    var frames = 0, packets = 0, empty = 0
    var layout = ""
    let started = Date()
    func emit(_ list: [(DecodedFrame, Int64)]) {
      for (f, _) in list {
        frames += 1
        if layout.isEmpty { layout = "\(f.layoutName) \(f.width)x\(f.height)" }
        handle?.write(f.rawBytes())
      }
    }
    while frames < max, let p = reader.nextPacket() {
      guard p.track == track.number else { continue }
      var data = p.data
      mutate?(&data)
      packets += 1
      let list = codec.decodeFrames(data, ptsNs: p.ptsNs, keyframe: p.keyframe)
      if list.isEmpty { empty += 1 }
      emit(list)
    }
    emit(codec.flushFrames())
    try? handle?.close()
    print("frames=\(frames) packets=\(packets) empty=\(empty) layout=\(layout) codec=\(track.codecId) "
      + "in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
  }

  static func audio(_ path: String, out: String?) {
    guard let reader = MediaReaders.open(URL(fileURLWithPath: path)) else { fail("no reader") }
    guard let track = reader.tracks.first(where: { $0.kind == .audio }) else { fail("no audio track") }
    guard let format = NativeFormats.audio(track), let decoder = format.makeDecoder() else { fail("no decoder for \(track.codecId)") }
    var bytes = Data(), packets = 0
    while let p = reader.nextPacket() {
      guard p.track == track.number else { continue }
      packets += 1
      guard let sample = decoder.decode(p.data, ptsNs: p.ptsNs), let block = CMSampleBufferGetDataBuffer(sample) else { continue }
      let length = CMBlockBufferGetDataLength(block)
      var chunk = Data(count: length)
      _ = chunk.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
      bytes.append(chunk)
    }
    if let out { try? bytes.write(to: URL(fileURLWithPath: out)) }
    print("audio packets=\(packets) rate=\(decoder.sampleRate) channels=\(decoder.channels) samples=\(bytes.count / 4 / max(1, decoder.channels)) codec=\(track.codecId)")
  }
}
