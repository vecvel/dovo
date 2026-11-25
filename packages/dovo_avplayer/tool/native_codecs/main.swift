// Mac harness for Dovo's own audio decoders (docs/v1.2/player/NATIVE_ENGINE.md, steps 3a/3b):
// walks a raw DTS (.dts) or TrueHD (.thd) stream with the same Swift files the app ships and
// prints what it found, so framing (and later the decoded PCM) can be checked against reference
// tools on this Mac. Build and run:
//
//   tool/native_codecs/run.sh dts file.dts     tool/native_codecs/run.sh thd file.thd
//
// AirPlay's HLS packager (step 4): `hls file.mkv outdir` writes every playlist and segment of a
// file to a folder; `hlsserve file.mkv` serves it on this Mac's network address until stopped.
// The container readers (step 5a): `demux file [seconds]` lists the tracks and per-track packet
// counts, keyframes and first / last times (after a seek when given); `rewrap in out.mp4` writes MP4.

import CoreMedia
import CoreVideo
import Foundation

func fail(_ message: String) -> Never {
  FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
  exit(1)
}

let args = CommandLine.arguments
guard args.count >= 3 else { fail("usage: native_codecs dts|thd|mkvaudio|rewrap|hls|hlsserve <file> [out]") }
// Modes that read the file through a reader don't load it whole.
let data: Data = {
  if ["mkvaudio", "rewrap", "hls", "hlsserve", "audiopcm", "videoyuv", "packets"].contains(args[1]) { return Data() }
  guard let bytes = FileManager.default.contents(atPath: args[2]) else { fail("can't read the file") }
  return bytes
}()

switch args[1] {
case "dts":
  var offset = 0, frames = 0, hd = 0, xll = 0, xllSynced = 0
  var first: DtsCoreHeader?
  while offset < data.count {
    guard let h = DtsCoreHeader.parse(data.subdata(in: offset..<min(offset + 64, data.count))) else {
      fail("no core frame at byte \(offset) (frame \(frames))")
    }
    first = first ?? h
    frames += 1
    var next = offset + h.frameSize
    if let ss = DtsExtensionSubstream.parse(data, at: next) {
      hd += 1
      for asset in ss.assets {
        guard let l = asset.lossless else { continue }
        xll += 1
        let o = l.range.offset + (l.buffering?.syncOffset ?? 0)
        if o + 4 <= data.count, data[o] == 0x41, data[o + 1] == 0xA2, data[o + 2] == 0x95, data[o + 3] == 0x47 { xllSynced += 1 }
        if frames == 1 { print("asset core=\(asset.core.map { "\($0.size)" } ?? "-") xll=\(l.range.size) buffering=\(l.buffering.map { "\($0)" } ?? "-")") }
      }
      next += ss.size
    }
    offset = next
  }
  guard let h = first else { fail("empty") }
  print("dts frames=\(frames) rate=\(h.sampleRate) samples=\(h.samples) amode=\(h.amode) lfe=\(h.lfe) "
    + "channels=\(DtsCoreHeader.amodeChannels[h.amode] + (h.lfe ? 1 : 0)) bits=\(h.sourceBits) ext=\(h.extensionId.map(String.init) ?? "-") "
    + "hd=\(hd) xll=\(xll) synced=\(xllSynced) end=\(offset == data.count)")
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
  var decoder: NativePcmDecoder?
  var out = Data()
  let started = Date()
  let lossless = CommandLine.arguments.count > 4 && CommandLine.arguments[4] == "hd"
  while offset + 16 <= data.count {
    guard let header = DtsCoreHeader.parse(data.subdata(in: offset..<min(data.count, offset + 32))) else { break }
    if decoder == nil {
      decoder = lossless ? DtsDecoder(sampleRate: Double(header.sampleRate), channels: 8)
        : DtsCoreDecoder(sampleRate: Double(header.sampleRate), channels: 6)
    }
    var end = min(data.count, offset + header.frameSize)
    // Parse the substream from a bounded slice (a whole-file copy per frame would dominate the timing).
    let window = data.subdata(in: end..<min(data.count, end + 65536))
    let ext = DtsExtensionSubstream.parse(window, at: 0)
    if lossless, let ext { end += ext.size }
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
    if !lossless, let ext { offset += ext.size }
  }
  try! out.write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
  print("dtspcm frames=\(frames) channels=\(decoder?.channels ?? 0) rate=\(decoder?.sampleRate ?? 0) bytes=\(out.count) in \(String(format: "%.3f", Date().timeIntervalSince(started)))s")
case "xll":
  // Prints the XLL structure of frame N (default 100) of a raw DTS-HD stream.
  let wanted = CommandLine.arguments.count > 3 ? Int(CommandLine.arguments[3]) ?? 100 : 100
  var offset = 0, frame = 0
  while offset + 16 <= data.count, let h = DtsCoreHeader.parse(data.subdata(in: offset..<min(data.count, offset + 32))) {
    let next = offset + h.frameSize
    guard let ext = DtsExtensionSubstream.parse(data, at: next) else { fail("no substream") }
    if frame == wanted, let l = ext.assets.first?.lossless {
      let x = l.range.offset
      print("xll at \(x) size \(l.range.size) head \(data[x..<x+24].map { String(format: "%02x", $0) }.joined())")
      if let r = DtsLosslessDecoder().decode(data, at: x, limit: l.range.size) {
        print("frameSize \(r.size) heights=\(r.heightsPresent)/\(r.heights != nil)")
        for s in r.sets {
          let widths = (0..<s.channelCount).map { s.lsbWidth(band: 0, channel: $0) }
          print("set ch=\(s.channelCount) pos=\(s.positions) res=\(s.residual) bits=\(s.pcmBits)/\(s.storageBits) fs=\(s.sampleRate) bands=\(s.bands.count) primary=\(s.primary) hier=\(s.hierarchical) dmx=\(s.downmixEmbedded) hierOfs=\(s.hierarchyOffset) lsb=\(widths) coeffs=\(s.downmixCoefficients)")
        }
      } else { print("decode failed") }
      break
    }
    offset = next + ext.size
    frame += 1
  }
case "demux":
  // Any container through its reader: tracks, then per track the packet count, keyframes, first
  // and last time; with a third argument (seconds), a seek there first.
  guard let reader = MediaReaders.open(URL(fileURLWithPath: args[2])) else { fail("no reader") }
  print("container=\(reader.container.rawValue) duration=\(reader.durationNs / 1_000_000)ms native=\(NativeProbe.plan(reader) != nil)")
  for t in reader.tracks {
    print("track \(t.number) \(t.kind) \(t.codecId) \(t.width)x\(t.height) rate=\(t.sampleRate) ch=\(t.channels) "
      + "config=\(t.codecPrivate?.count ?? 0) frame=\(t.defaultDurationNs ?? 0) lang=\(t.language ?? "-")")
  }
  if args.count >= 4, let seconds = Double(args[3]) {
    reader.seek(toNs: Int64(seconds * 1_000_000_000), videoTrack: nil)
  }
  var stats: [Int: (count: Int, keys: Int, first: Int64, last: Int64, bytes: Int)] = [:]
  while let p = reader.nextPacket() {
    var s = stats[p.track] ?? (0, 0, p.ptsNs, p.ptsNs, 0)
    s.count += 1
    s.keys += p.keyframe ? 1 : 0
    s.first = min(s.first, p.ptsNs)
    s.last = max(s.last, p.ptsNs)
    s.bytes += p.data.count
    stats[p.track] = s
  }
  for (track, s) in stats.sorted(by: { $0.key < $1.key }) {
    print("packets \(track): count=\(s.count) keys=\(s.keys) first=\(s.first / 1_000_000)ms last=\(s.last / 1_000_000)ms bytes=\(s.bytes)")
  }
case "rewrap":
  let started = Date()
  let rewrapper = NativeRewrapper(input: URL(fileURLWithPath: args[2]), output: URL(fileURLWithPath: CommandLine.arguments[3])) { p in
    FileHandle.standardError.write("\r\(Int(p * 100))%".data(using: .utf8)!)
  }
  let outcome = rewrapper.run()
  print("\nrewrap ok=\(outcome.ok) error=\(outcome.error ?? "-") diag=\(rewrapper.diagnostic ?? "-") \(outcome.width)x\(outcome.height) dur=\(outcome.durationMs) in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
case "hls":
  // Packages the whole file into a folder, exactly as the server would serve it.
  guard args.count >= 4, let source = NativeHlsSource.matroska(URL(fileURLWithPath: args[2])) else {
    fail("usage: hls <file.mkv> <outdir> (a file the native engine plays)")
  }
  let started = Date()
  let packager = NativeHlsPackager(source: source, preferredAudio: nil, preferredSubtitle: nil)
  guard packager.prepare() else { fail("can't stream this file") }
  let out = URL(fileURLWithPath: args[3], isDirectory: true)
  func save(_ path: String) -> Data? {
    guard let response = packager.respond(path) else { return nil }
    let file = out.appendingPathComponent(path)
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? response.body.write(to: file)
    return response.body
  }
  guard let master = save("master.m3u8").flatMap({ String(data: $0, encoding: .utf8) }) else { fail("no master playlist") }
  var bytes = 0, files = 0
  for line in master.split(separator: "\n") {
    // Every media playlist the master names, then every file each one names.
    var playlist: String?
    if line.hasSuffix(".m3u8") && !line.hasPrefix("#") { playlist = String(line) }
    if line.hasPrefix("#EXT-X-MEDIA"), let range = line.range(of: "URI=\"") {
      playlist = String(line[range.upperBound...].prefix { $0 != "\"" })
    }
    guard let name = playlist, !FileManager.default.fileExists(atPath: out.appendingPathComponent(name).path),
          let text = save(name).flatMap({ String(data: $0, encoding: .utf8) }) else { continue }
    for entry in text.split(separator: "\n") {
      var file: String?
      if !entry.hasPrefix("#") { file = String(entry) }
      if entry.hasPrefix("#EXT-X-MAP:URI=\"") { file = String(entry.dropFirst(16).prefix { $0 != "\"" }) }
      guard let file, let body = save(file) else { continue }
      bytes += body.count
      files += 1
    }
  }
  let t = packager.transcodes
  print("hls files=\(files) bytes=\(bytes) videoTranscode=\(t.video) audioTranscode=\(t.audio) in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
  packager.stop()
case "hlsserve":
  guard let source = NativeHlsSource.matroska(URL(fileURLWithPath: args[2])) else { fail("not a file the native engine plays") }
  let packager = NativeHlsPackager(source: source, preferredAudio: nil, preferredSubtitle: nil)
  guard packager.prepare() else { fail("can't stream this file") }
  let server = NativeHlsServer { packager.respond($0) }
  server.start { url in
    guard let url else { fail("no local network address") }
    print(url.appendingPathComponent("master.m3u8").absoluteString)
  }
  dispatchMain()
case "audiopcm":
  // A file's first audio track (or track N) through its reader and decoder, written as
  // interleaved float32 little-endian PCM, for comparison with a reference decode.
  guard args.count >= 4, let reader = MediaReaders.open(URL(fileURLWithPath: args[2])) else { fail("usage: audiopcm <file> <out.f32> [track]") }
  let wanted = args.count > 4 ? Int(args[4]) : nil
  guard let track = reader.tracks.first(where: { $0.kind == .audio && (wanted == nil || $0.number == wanted) }) else { fail("no audio track") }
  guard let format = NativeFormats.audio(track), let decoder = format.makeDecoder() else { fail("\(track.codecId): no decoder") }
  var out = Data(), packets = 0, frames = 0, empty = 0
  let started = Date()
  while let p = reader.nextPacket() {
    guard p.track == track.number else { continue }
    packets += 1
    guard let sample = decoder.decode(p.data, ptsNs: p.ptsNs), let block = CMSampleBufferGetDataBuffer(sample) else {
      empty += 1
      continue
    }
    frames += CMSampleBufferGetNumSamples(sample)
    let length = CMBlockBufferGetDataLength(block)
    var bytes = Data(count: length)
    _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
    out.append(bytes)
  }
  try! out.write(to: URL(fileURLWithPath: args[3]))
  print("audiopcm \(track.codecId) rate=\(decoder.sampleRate) ch=\(decoder.channels) packets=\(packets) frames=\(frames) empty=\(empty) in \(String(format: "%.3f", Date().timeIntervalSince(started)))s")
case "videoyuv":
  // A file's first video track through its reader and software decoder, written as raw I420
  // pictures in presentation order, with one line per picture (time and size) in <out>.txt.
  guard args.count >= 4, let reader = MediaReaders.open(URL(fileURLWithPath: args[2])) else { fail("usage: videoyuv <file> <out.yuv> [max]") }
  let limit = args.count > 4 ? Int(args[4]) ?? Int.max : Int.max
  guard let track = reader.tracks.first(where: { $0.kind == .video }) else { fail("no video track") }
  guard let decoder = NativeVideoDecoders.make(for: track) else { fail("\(track.codecId): no decoder") }
  FileManager.default.createFile(atPath: args[3], contents: nil)
  let handle = FileHandle(forWritingAtPath: args[3])!
  var times = "", pictures = 0, packets = 0
  func write(_ list: [NativePicture]) {
    for picture in list where pictures < limit {
      let buffer = picture.pixels
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
      var y = Data(capacity: w * h), u = Data(capacity: w * h / 4), v = Data(capacity: w * h / 4)
      let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
      let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
      for row in 0..<h { y.append(luma + row * lumaStride, count: w) }
      let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
      let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
      for row in 0..<((h + 1) / 2) {
        for col in 0..<((w + 1) / 2) {
          u.append(chroma[row * chromaStride + 2 * col])
          v.append(chroma[row * chromaStride + 2 * col + 1])
        }
      }
      CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
      handle.write(y + u + v)
      times += "\(picture.ptsNs / 1_000_000) \(w)x\(h)\n"
      pictures += 1
    }
  }
  let started = Date()
  while let p = reader.nextPacket() {
    guard p.track == track.number else { continue }
    packets += 1
    write(decoder.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe))
    if pictures >= limit { break }
  }
  write(decoder.flush())
  try! times.write(toFile: args[3] + ".txt", atomically: true, encoding: .utf8)
  print("videoyuv \(track.codecId) \(decoder.width)x\(decoder.height) packets=\(packets) pictures=\(pictures) in \(String(format: "%.3f", Date().timeIntervalSince(started)))s")
case "packets":
  // Every packet of a file through its reader, as plain text for decoder work: per track
  // "T number kind codecId rate channels width height privateHex", then per packet
  // "P track ptsMs key hexData".
  guard args.count >= 4, let reader = MediaReaders.open(URL(fileURLWithPath: args[2])) else { fail("usage: packets <file> <out.txt>") }
  var text = ""
  for t in reader.tracks {
    let hex = (t.codecPrivate ?? Data()).map { String(format: "%02x", $0) }.joined()
    text += "T \(t.number) \(t.kind.rawValue) \(t.codecId) \(Int(t.sampleRate)) \(t.channels) \(t.width) \(t.height) \(hex.isEmpty ? "-" : hex)\n"
  }
  var count = 0
  while let p = reader.nextPacket() {
    text += "P \(p.track) \(p.ptsNs / 1_000_000) \(p.keyframe ? 1 : 0) \(p.data.map { String(format: "%02x", $0) }.joined())\n"
    count += 1
  }
  try! text.write(toFile: args[3], atomically: true, encoding: .utf8)
  print("packets \(count)")
default:
  fail("unknown mode")
}
