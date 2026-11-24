// Mac harness for Dovo's own audio decoders (docs/v1.2/player/NATIVE_ENGINE.md, steps 3a/3b):
// walks a raw DTS (.dts) or TrueHD (.thd) stream with the same Swift files the app ships and
// prints what it found, so framing (and later the decoded PCM) can be checked against reference
// tools on this Mac. Build and run:
//
//   tool/native_codecs/run.sh dts file.dts     tool/native_codecs/run.sh thd file.thd

import CoreMedia
import Foundation

func fail(_ message: String) -> Never {
  FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
  exit(1)
}

let args = CommandLine.arguments
guard args.count >= 3, let data = FileManager.default.contents(atPath: args[2]) else { fail("usage: native_codecs dts|thd <file>") }

switch args[1] {
case "dts":
  var offset = 0, frames = 0, hd = 0, xll = 0
  var first: DtsCoreHeader?
  while offset < data.count {
    guard let h = DtsCoreHeader.parse(data.subdata(in: offset..<min(offset + 64, data.count))) else {
      fail("no core frame at byte \(offset) (frame \(frames))")
    }
    first = first ?? h
    frames += 1
    var next = offset + h.frameSize
    if let ss = DtsHdSubstream.find(in: data, at: next) {
      hd += 1
      if ss.xllOffset != nil { xll += 1 }
      next += ss.size
    }
    offset = next
  }
  guard let h = first else { fail("empty") }
  print("dts frames=\(frames) rate=\(h.sampleRate) samples=\(h.samples) amode=\(h.amode) lfe=\(h.lfe) "
    + "channels=\(DtsCoreHeader.amodeChannels[h.amode] + (h.lfe ? 1 : 0)) bits=\(h.sourceBits) ext=\(h.extensionId.map(String.init) ?? "-") "
    + "hd=\(hd) xll=\(xll) end=\(offset == data.count)")
case "thd":
  var offset = 0, units = 0, majors = 0, substreams = 0
  var major: TrueHdMajorSync?
  while offset < data.count {
    guard let unit = TrueHdAccessUnit.parse(data, at: offset, substreams: substreams) else {
      fail("no access unit at byte \(offset) (unit \(units))")
    }
    if let m = unit.major {
      majors += 1
      major = major ?? m
      substreams = m.substreams
    }
    guard let last = unit.substreamEnds.last, unit.dataOffset - offset + last <= unit.length else {
      fail("substream directory overruns unit \(units)")
    }
    units += 1
    offset += unit.length
  }
  guard let m = major else { fail("no major sync") }
  print("thd units=\(units) majors=\(majors) rate=\(m.sampleRate) substreams=\(m.substreams) "
    + "ch6=\(m.speakers6.count) ch8=\(m.speakers8.count) best=\(m.bestSpeakers.map { "\($0)" }.joined(separator: ",")) end=\(offset == data.count)")
case "mkvaudio":
  // Every audio track of a Matroska file through NativeFormats and its decoder.
  guard let demuxer = MkvDemuxer(url: URL(fileURLWithPath: args[2])) else { fail("not matroska") }
  for track in demuxer.tracks where track.kind == .audio {
    guard let format = NativeFormats.audio(track) else {
      print("track \(track.number) \(track.codecId): not supported")
      continue
    }
    guard format.passthrough == nil else {
      print("track \(track.number) \(track.codecId): passthrough rate=\(format.sampleRate)")
      continue
    }
    guard let decoder = format.makeDecoder() else { fail("track \(track.number): no decoder") }
    var packets = 0, frames = 0, empty = 0
    while packets < 200, let p = demuxer.nextPacket() {
      guard p.track == track.number else { continue }
      packets += 1
      if let sample = decoder.decode(p.data, ptsNs: p.ptsNs) { frames += CMSampleBufferGetNumSamples(sample) } else { empty += 1 }
    }
    let layout = CMAudioFormatDescriptionGetChannelLayout(decoder.outputFormat, sizeOut: nil)
    let tag = layout.map { String(format: "%08x/%d", $0.pointee.mChannelLayoutTag, $0.pointee.mNumberChannelDescriptions) } ?? "none"
    print("track \(track.number) \(track.codecId): decoded rate=\(decoder.sampleRate) ch=\(decoder.channels) layout=\(tag) packets=\(packets) frames=\(frames) empty=\(empty)")
  }
case "thdpcm":
  // Decodes a raw TrueHD stream to signed 32-bit little-endian PCM (24 bits << 8, like the
  // reference decoders write it) for a byte-for-byte comparison.
  guard args.count == 4 || true, CommandLine.arguments.count >= 4 else { fail("usage: thdpcm in.thd out.s32") }
  var offset = 0, substreams = 0
  var decoder: TrueHdDecoder?
  var out = Data()
  var units = 0
  while offset < data.count {
    guard let unit = TrueHdAccessUnit.parse(data, at: offset, substreams: substreams) else { break }
    if let m = unit.major {
      substreams = m.substreams
      if decoder == nil { decoder = TrueHdDecoder(major: m) }
    }
    if let decoder, let sample = decoder.decode(data.subdata(in: offset..<(offset + unit.length)), ptsNs: 0),
       let block = CMSampleBufferGetDataBuffer(sample) {
      let length = CMBlockBufferGetDataLength(block)
      var floats = [Float](repeating: 0, count: length / 4)
      _ = floats.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
      for f in floats {
        var v = Int32((f * 8_388_608).rounded()) << 8
        withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
      }
    }
    units += 1
    offset += unit.length
  }
  try! out.write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
  print("thdpcm units=\(units) channels=\(decoder?.channels ?? 0) bytes=\(out.count)")
case "dtspcm":
  // Decodes a raw DTS stream (core frames back to back) to interleaved float32 little-endian PCM.
  guard CommandLine.arguments.count >= 4 else { fail("usage: dtspcm in.dts out.f32") }
  var offset = 0, frames = 0
  var decoder: DtsCoreDecoder?
  var out = Data()
  let started = Date()
  while offset + 16 <= data.count {
    guard let header = DtsCoreHeader.parse(data.subdata(in: offset..<min(data.count, offset + 32))) else { break }
    if decoder == nil { decoder = DtsCoreDecoder(sampleRate: Double(header.sampleRate), channels: 6) }
    let end = min(data.count, offset + header.frameSize)
    if let decoder, let sample = decoder.decode(data.subdata(in: offset..<end), ptsNs: 0),
       let block = CMSampleBufferGetDataBuffer(sample) {
      let length = CMBlockBufferGetDataLength(block)
      var bytes = Data(count: length)
      _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
      out.append(bytes)
    } else {
      print("frame \(frames) failed")
      out.append(Data(count: header.samples * (decoder?.channels ?? 6) * 4))
    }
    frames += 1
    offset = end
    // A DTS-HD stream follows each core frame with its extension substream.
    if let ext = DtsHdSubstream.find(in: data, at: offset) { offset += ext.size }
  }
  try! out.write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
  print("dtspcm frames=\(frames) channels=\(decoder?.channels ?? 0) bytes=\(out.count) in \(String(format: "%.3f", Date().timeIntervalSince(started)))s")
case "rewrap":
  let started = Date()
  let rewrapper = NativeRewrapper(input: URL(fileURLWithPath: args[2]), output: URL(fileURLWithPath: CommandLine.arguments[3])) { p in
    FileHandle.standardError.write("\r\(Int(p * 100))%".data(using: .utf8)!)
  }
  let outcome = rewrapper.run()
  print("\nrewrap ok=\(outcome.ok) error=\(outcome.error ?? "-") diag=\(rewrapper.diagnostic ?? "-") \(outcome.width)x\(outcome.height) dur=\(outcome.durationMs) in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
default:
  fail("unknown mode")
}
