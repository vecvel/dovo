// Mac harness for Dovo's own audio decoders (docs/v1.2/player/NATIVE_ENGINE.md, steps 3a/3b):
// walks a raw DTS (.dts) or TrueHD (.thd) stream with the same Swift files the app ships and
// prints what it found, so framing (and later the decoded PCM) can be checked against reference
// tools on this Mac. Build and run:
//
//   tool/native_codecs/run.sh dts file.dts     tool/native_codecs/run.sh thd file.thd
//
// AirPlay's HLS packager (step 4): `hls file outdir` writes every playlist and segment of a file
// (any container the engine reads) to a folder; `hlsserve file` serves it on this Mac's network
// address until stopped. The container readers (step 5a): `demux file [seconds]` lists the tracks
// and per-track packet counts, keyframes and first / last times (after a seek when given);
// `rewrap in out.mp4` writes MP4. `selfcheck -` runs synthetic checks of the picture pipeline's
// mid-stream format switches and of the AirPlay burn-in timing (no file needed).

import AVFoundation
import CoreMedia
import Foundation
import ImageIO

func fail(_ message: String) -> Never {
  FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
  exit(1)
}

let args = CommandLine.arguments
guard args.count >= 3 else { fail("usage: native_codecs dts|thd|mkvaudio|rewrap|hls|hlsserve|selfcheck <file> [out]") }
// Modes that read the file through a reader don't load it whole.
let data: Data = {
  if ["mkvaudio", "rewrap", "hls", "hlsserve", "selfcheck"].contains(args[1]) { return Data() }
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
  guard args.count >= 4, let source = NativeHlsSource.open(URL(fileURLWithPath: args[2])) else {
    fail("usage: hls <file> <outdir> (a file the native engine plays)")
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
  guard let source = NativeHlsSource.open(URL(fileURLWithPath: args[2])) else { fail("not a file the native engine plays") }
  let packager = NativeHlsPackager(source: source, preferredAudio: nil, preferredSubtitle: nil)
  guard packager.prepare() else { fail("can't stream this file") }
  let server = NativeHlsServer { packager.respond($0) }
  server.start { url in
    guard let url else { fail("no local network address") }
    print(url.appendingPathComponent("master.m3u8").absoluteString)
  }
  dispatchMain()
case "selfcheck":
  exit(SelfCheck.run() ? 0 : 1)
default:
  fail("unknown mode")
}

/// Synthetic checks that need no media file.
enum SelfCheck {
  private static var failures = 0

  private static func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok    " : "FAIL  ") + what)
    if !ok { failures += 1 }
  }

  /// Polls [condition] for up to [seconds].
  private static func wait(_ seconds: Double = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
      if condition() { return true }
      Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
  }

  static func run() -> Bool {
    formatSwitches()
    burnIn()
    textSubtitles()
    print(failures == 0 ? "selfcheck passed" : "selfcheck: \(failures) failed")
    return failures == 0
  }

  // MARK: - Mid-stream format switches (NativeVideoPipeline, NativeVideoRoute)

  /// A decoder that records what it was given and what it made.
  final class Recorder: NativeVideoDecoder {
    private let inner: NativeVideoDecoder
    private let lock = NSLock()
    private var counts = (packets: 0, flushes: 0, resets: 0)
    private var made: [(ptsNs: Int64, width: Int, height: Int)] = []

    init(_ inner: NativeVideoDecoder) { self.inner = inner }

    var width: Int { inner.width }
    var height: Int { inner.height }
    var packets: Int { locked { counts.packets } }
    var flushes: Int { locked { counts.flushes } }
    var resets: Int { locked { counts.resets } }
    var sizes: [(ptsNs: Int64, width: Int, height: Int)] { locked { made } }

    private func locked<T>(_ body: () -> T) -> T {
      lock.lock()
      defer { lock.unlock() }
      return body()
    }

    private func record(_ pictures: [NativePicture]) -> [NativePicture] {
      locked {
        for p in pictures {
          made.append((p.ptsNs, CVPixelBufferGetWidth(p.pixels), CVPixelBufferGetHeight(p.pixels)))
        }
      }
      return pictures
    }

    func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
      locked { counts.packets += 1 }
      return record(inner.decode(packet, ptsNs: ptsNs, dtsNs: dtsNs, keyframe: keyframe))
    }

    func flush() -> [NativePicture] {
      locked { counts.flushes += 1 }
      return record(inner.flush())
    }

    func reset() {
      locked { counts.resets += 1 }
      inner.reset()
    }
  }

  /// A grey baseline JPEG of [width] × [height].
  private static func jpeg(_ width: Int, _ height: Int) -> Data {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0.5, green: 0.4, blue: 0.3, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let out = NSMutableData()
    let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return out as Data
  }

  private static func formatSwitches() {
    let frameNs: Int64 = 40_000_000
    var small = MediaTrack()
    small.number = 1
    small.kind = .video
    small.codecId = "V_MJPEG"
    small.width = 64
    small.height = 48
    small.defaultDurationNs = frameNs
    var large = small
    large.width = 128
    large.height = 96
    check(NativeVideoRoute.sameConfiguration(small, small), "a repeated format is no change")
    check(!NativeVideoRoute.sameConfiguration(small, large), "a new resolution is a new configuration")
    guard let firstDecoder = NativeVideoRoute.choose(small)?.decoder, let secondDecoder = NativeVideoRoute.choose(large)?.decoder else {
      return check(false, "Motion JPEG routes to a software decoder")
    }
    let a = Recorder(firstDecoder), b = Recorder(secondDecoder)
    // The clock runs far ahead, so every picture is decoded and then dropped as late: the check
    // doesn't depend on a display taking pictures.
    let paths = NativeVideoPaths(sink: Sink(), decoder: a, frameNs: frameNs) { (100_000_000_000, true) }
    let pipeline = paths.pipeline
    let smallFrame = jpeg(64, 48), largeFrame = jpeg(128, 96)
    for i in 0..<10 { pipeline.submit(smallFrame, ptsNs: Int64(i) * frameNs, keyframe: true) }
    paths.switchTo(b, frameNs: frameNs)
    for i in 10..<20 { pipeline.submit(largeFrame, ptsNs: Int64(i) * frameNs, keyframe: true) }
    pipeline.service()
    _ = wait { b.packets == 10 }
    check(a.packets == 10 && b.packets == 10, "each decoder gets exactly its configuration's packets")
    check(a.flushes == 1, "the old decoder hands over what it holds back at the switch")
    check(pipeline.decoderSwitches == 1, "the decoder is replaced once, at the format change")
    check(paths.epoch == 0, "a decoder change on the software path keeps its output epoch")
    check(!a.sizes.isEmpty && a.sizes.allSatisfy { $0.width == 64 && $0.height == 48 && $0.ptsNs < 10 * frameNs },
          "pictures before the change keep the old size")
    check(!b.sizes.isEmpty && b.sizes.allSatisfy { $0.width == 128 && $0.height == 96 && $0.ptsNs >= 10 * frameNs },
          "pictures from the change on have the new size (the picture pool follows)")
    let times = (a.sizes + b.sizes).map(\.ptsNs)
    check(times == (0..<20).map { Int64($0) * frameNs }, "the presentation timeline runs on without a gap")
    check(pipeline.isActive && paths.software, "the software path is active")

    // To the layer's hardware path and back.
    paths.switchTo(nil, frameNs: frameNs)
    check(!pipeline.isActive && !paths.software && paths.epoch == 1, "a hardware configuration opens a layer epoch")
    check(wait { b.flushes == 1 }, "the software decoder hands over its last pictures before the hand-off")
    check(pipeline.picture(atNs: 0) == nil, "no stale software picture is offered for snapshots on the layer's path")
    let c = Recorder(NativeVideoRoute.choose(large)!.decoder!)
    paths.switchTo(c, frameNs: frameNs)
    check(pipeline.isActive && paths.epoch == 2, "a configuration only software decodes brings the software path back")
    pipeline.submit(largeFrame, ptsNs: 30 * frameNs, keyframe: true)
    pipeline.service()
    check(wait { c.packets == 1 }, "the new decoder decodes after the switch back")

    // A seek keeps the configuration the reader reported last.
    let d = Recorder(NativeVideoRoute.choose(small)!.decoder!)
    paths.switchTo(d, frameNs: frameNs)
    paths.reset(showFromNs: 0)
    pipeline.submit(smallFrame, ptsNs: 0, keyframe: true)
    pipeline.service()
    check(wait { d.packets == 1 } && d.resets >= 1, "a seek adopts the last decoder switched to")
    paths.switchTo(nil, frameNs: frameNs)
    paths.reset(showFromNs: 0)
    check(!pipeline.isActive && !paths.software, "a seek into a hardware configuration stays on the layer's path")

    outputOrder(frameNs: frameNs, small: small, smallFrame: smallFrame)
  }

  /// A sink that takes everything and records what it got: (time, decoded picture or not).
  final class Sink: NativeVideoSink {
    private let lock = NSLock()
    private var got: [(ptsNs: Int64, decoded: Bool)] = []
    var isReadyForMoreMediaData: Bool { true }
    var received: [(ptsNs: Int64, decoded: Bool)] {
      lock.lock()
      defer { lock.unlock() }
      return got
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
      lock.lock()
      got.append((NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)), CMSampleBufferGetImageBuffer(sampleBuffer) != nil))
      lock.unlock()
    }
  }

  /// Four path switches (layer, software, layer, software) handed in within half a second, before
  /// any frame went out: every frame must reach the layer in time order, each stretch whole.
  private static func outputOrder(frameNs: Int64, small: MediaTrack, smallFrame: Data) {
    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264, width: 64, height: 48,
                                   extensions: nil, formatDescriptionOut: &format)
    guard let format else { return check(false, "a compressed test format") }
    func compressed(_ i: Int) -> CMSampleBuffer {
      NativeSamples.video(Data([0, 0, 0, 1, 0x65]), format: format, ptsNs: Int64(i) * frameNs, durationNs: frameNs, keyframe: true)!
    }
    let sink = Sink()
    // A paused clock far ahead: nothing counts as late (so nothing is dropped) or too far ahead.
    let paths = NativeVideoPaths(sink: sink, decoder: nil, frameNs: frameNs) { (100_000_000_000, false) }
    let started = Date()
    for i in 0..<10 { paths.appendLayer(compressed(i)) }
    paths.switchTo(NativeVideoRoute.choose(small)!.decoder, frameNs: frameNs)
    for i in 10..<20 { paths.pipeline.submit(smallFrame, ptsNs: Int64(i) * frameNs, keyframe: true) }
    paths.switchTo(nil, frameNs: frameNs)
    for i in 20..<30 { paths.appendLayer(compressed(i)) }
    paths.switchTo(NativeVideoRoute.choose(small)!.decoder, frameNs: frameNs)
    for i in 30..<40 { paths.pipeline.submit(smallFrame, ptsNs: Int64(i) * frameNs, keyframe: true) }
    paths.pipeline.endOfStream()
    let handedIn = Date().timeIntervalSince(started)
    check(handedIn < 0.5 && paths.epoch == 3, "four path switches handed in within half a second")
    let all = wait(10) {
      paths.feed.drain()
      paths.pipeline.service()
      return sink.received.count == 40
    }
    let got = sink.received
    check(all, "every frame of every stretch reaches the layer (\(got.count) of 40)")
    check(got.map(\.ptsNs) == (0..<40).map { Int64($0) * frameNs }, "frames reach the layer strictly in time order")
    let kinds = got.map(\.decoded)
    let expected = (0..<40).map { ($0 / 10) % 2 == 1 }
    check(kinds == expected, "each switch waited for the one before: layer, software, layer, software stretches whole")
  }

  // MARK: - AirPlay burn-in (NativeHlsBurner, NativePictureSubtitleTrack, WebVTT)

  /// One PGS segment.
  private static func segment(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] {
    [type, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)] + payload
  }

  /// A PGS display set on a 1920 × 1080 canvas showing a 4 × 2 white object, or clearing the screen.
  private static func pgs(show: Bool) -> Data {
    var pcs: [UInt8] = [0x07, 0x80, 0x04, 0x38, 0x10, 0x00, 0x00, show ? 0x80 : 0x00, 0x00, 0x00, show ? 1 : 0]
    if show { pcs += [0x00, 0x00, 0x00, 0x00, 0x00, 0x64, 0x03, 0x84] }
    var out = segment(0x16, pcs)
    if show {
      out += segment(0x14, [0x00, 0x00, 0x01, 235, 128, 128, 255])
      let rle: [UInt8] = [1, 1, 1, 1, 0, 0, 1, 1, 1, 1, 0, 0]
      let length = rle.count + 4
      out += segment(0x15, [0x00, 0x00, 0x00, 0xC0, UInt8(length >> 16), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF),
                            0x00, 0x04, 0x00, 0x02] + rle)
    }
    out += segment(0x80, [])
    return Data(out)
  }

  private static func burnIn() {
    var video = MediaTrack()
    video.number = 1
    video.kind = .video
    video.width = 1440
    video.height = 1080
    video.displayWidth = 1920
    video.displayHeight = 1080
    var subtitle = MediaTrack()
    subtitle.number = 3
    subtitle.kind = .subtitle
    subtitle.codecId = "S_HDMV/PGS"
    let track = NativeHlsBurnTrack(id: "s3", embedded: 3, kind: .pgs, title: nil, language: nil)
    guard let canvas = NativePictureSubtitleCanvas.maker(track, [video, subtitle], []) else {
      return check(false, "a PGS track gets a burn canvas")
    }
    let burner = NativeHlsBurner(track: track, canvas: canvas, video: video)
    let s: Int64 = 1_000_000_000
    func packet(_ ns: Int64, _ show: Bool) -> MediaPacket {
      MediaPacket(track: 3, ptsNs: ns, durationNs: nil, keyframe: true, data: pgs(show: show))
    }
    let overlay = burner.overlay([packet(1 * s, true), packet(4 * s, false), packet(6 * s, true)])
    check(overlay(s / 2) == nil, "nothing is burnt in before the first display set")
    let shown = overlay(2 * s)
    check(shown?.extent.size == CGSize(width: 1440, height: 1080),
          "a display set is drawn at the display size and scaled onto the coded picture")
    check(overlay(5 * s) == nil, "an empty display set clears the picture, as on the phone")
    check(overlay(15 * s) != nil && overlay(16 * s + s / 2) == nil, "a display set shows for 10 s at most, as on the phone")
    // A second pass starts clean.
    let next = burner.overlay([])
    check(next(2 * s) == nil, "each pass reads its own packets")

    let pages = [MediaPacket(track: 9, ptsNs: 1 * s, durationNs: 12 * s, keyframe: true, data: Data("Page one".utf8)),
                 MediaPacket(track: 9, ptsNs: 3 * s, durationNs: 12 * s, keyframe: true, data: Data("Page two".utf8))]
    let vtt = NativeHlsWebVtt.segment(pages, ass: false, untilNext: true, startNs: 0, endNs: 6 * s)
    check(vtt.contains("00:00:01.000 --> 00:00:03.000\nPage one"), "a teletext page ends where the next one starts")
  }

  // MARK: - Text subtitles: event index and WebVTT-or-burn verdicts (NativeSubtitleIndex)

  /// Minimal EBML writing for synthetic Matroska files.
  enum Ebml {
    static func id(_ v: UInt32) -> [UInt8] {
      let n = v > 0xFF_FFFF ? 4 : v > 0xFFFF ? 3 : v > 0xFF ? 2 : 1
      return (0..<n).reversed().map { UInt8(truncatingIfNeeded: v >> (8 * $0)) }
    }

    static func element(_ v: UInt32, _ body: [UInt8]) -> [UInt8] {
      let n = UInt64(body.count)
      return id(v) + [0x01] + (0..<7).reversed().map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + body
    }

    static func uint(_ v: UInt32, _ value: UInt64) -> [UInt8] {
      var bytes = (0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
      while bytes.count > 1, bytes[0] == 0 { bytes.removeFirst() }
      return element(v, bytes)
    }

    static func string(_ v: UInt32, _ s: String) -> [UInt8] { element(v, Array(s.utf8)) }

    static func float(_ v: UInt32, _ value: Double) -> [UInt8] {
      element(v, (0..<8).reversed().map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * $0)) })
    }
  }

  static let assHeader = """
  [Script Info]
  ScriptType: v4.00+
  PlayResX: 1280
  PlayResY: 720

  [V4+ Styles]
  Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
  Style: Default,Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,1,2,20,20,30,1
  Style: Sign,Arial,40,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,1,8,20,20,30,1

  [Events]
  Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
  """

  /// A two-minute Matroska file: one MJPEG keyframe a second (track 1) and the SSA/ASS [events]
  /// (start s, length s, block text) on track 2, with Cues for both tracks.
  private static func writeMatroska(_ events: [(start: Int, length: Int, text: String)], to url: URL) {
    let frame = [UInt8](jpeg(64, 48))
    let info = Ebml.element(0x1549_A966, Ebml.uint(0x2AD7B1, 1_000_000) + Ebml.float(0x4489, 120_000))
    let video = Ebml.element(0xAE, Ebml.uint(0xD7, 1) + Ebml.uint(0x83, 1) + Ebml.string(0x86, "V_MJPEG")
      + Ebml.uint(0x23E383, 1_000_000_000) + Ebml.element(0xE0, Ebml.uint(0xB0, 64) + Ebml.uint(0xBA, 48)))
    let text = Ebml.element(0xAE, Ebml.uint(0xD7, 2) + Ebml.uint(0x83, 0x11) + Ebml.string(0x86, "S_TEXT/ASS")
      + Ebml.element(0x63A2, Array(assHeader.utf8)))
    var body = info + Ebml.element(0x1654_AE6B, video + text)
    var cues: [UInt8] = []
    for second in 0..<120 {
      let offset = UInt64(body.count)
      var cluster = Ebml.uint(0xE7, UInt64(second * 1000)) + Ebml.element(0xA3, [0x81, 0, 0, 0x80] + frame)
      var points = Ebml.element(0xB7, Ebml.uint(0xF7, 1) + Ebml.uint(0xF1, offset))
      for (i, e) in events.enumerated() where e.start == second {
        let block = Ebml.element(0xA1, [0x82, 0, 0, 0] + Array("\(i),0,\(e.text)".utf8))
        cluster += Ebml.element(0xA0, block + Ebml.uint(0x9B, UInt64(e.length * 1000)))
        points += Ebml.element(0xB7, Ebml.uint(0xF7, 2) + Ebml.uint(0xF1, offset))
      }
      body += Ebml.element(0x1F43_B675, cluster)
      cues += Ebml.element(0xBB, Ebml.uint(0xB3, UInt64(second * 1000)) + points)
    }
    body += Ebml.element(0x1C53_BB6B, cues)
    let header = Ebml.element(0x1A45_DFA3, Ebml.string(0x4282, "matroska"))
    try? Data(header + Ebml.element(0x1853_8067, body)).write(to: url)
  }

  private static func textSubtitles() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dovo-selfcheck-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let s: Int64 = 1_000_000_000
    // A plain file: a 90 s event that starts at 1 s, then a short one.
    let plain = dir.appendingPathComponent("plain.mkv")
    writeMatroska([(1, 90, "Default,,0,0,0,,{\\i1}Long{\\i0} line"), (50, 2, "Default,,0,0,0,,{\\c&H00FF00&}Short")], to: plain)
    // A styled one: the same plus a placed sign.
    let styled = dir.appendingPathComponent("styled.mkv")
    writeMatroska([(1, 90, "Default,,0,0,0,,Long line"), (70, 3, "Default,,0,0,0,,{\\pos(10,10)}Placed")], to: styled)

    guard let reader = MediaReaders.open(plain) as? MkvDemuxer else { return check(false, "the synthetic Matroska file opens") }
    guard let index = NativeSubtitleIndex.start(url: plain, tracks: reader.tracks) else {
      return check(false, "an SSA/ASS track gets an event index")
    }
    check(index.wait(timeout: 10), "the event index of a local file completes")
    check(index.packets(track: 2)?.count == 2, "the index holds every event of the track")
    let active = index.packets(track: 2, overlapping: 60 * s, 66 * s, defaultNs: 2 * s) ?? []
    check(active.count == 1 && active.first?.ptsNs == 1 * s,
          "an event that started 59 s before a segment (or a seek target) is found in it")
    let late = index.packets(track: 2, overlapping: 95 * s, 101 * s, defaultNs: 2 * s) ?? []
    check(late.isEmpty, "an event is not shown after its end")

    // The cue path a link takes: only the clusters the Cues name, only the subtitle blocks.
    let clusters = reader.cueClusterOffsets(track: 2)
    reader.trackFilter = [2]
    let viaCues = clusters.flatMap { reader.packets(inClusterAt: $0) }
    check(clusters.count == 2 && viaCues.count == 2 && viaCues.allSatisfy { $0.track == 2 },
          "a link reads just the clusters the Cues name for the subtitles, skipping video blocks")
    reader.seek(toNs: 0, videoTrack: nil)
    var filtered = 0, other = 0
    while let p = reader.nextPacket() { if p.track == 2 { filtered += 1 } else { other += 1 } }
    check(filtered == 2 && other == 0, "a filtered pass never reads another track's blocks")

    // WebVTT or burn-in, decided once per track from its styles and events.
    let header = assHeader
    func block(_ text: String) -> Data { Data("0,0,\(text)".utf8) }
    check(!NativeAssClassifier.needsBurnIn(header: header, blocks: [block("Default,,0,0,0,,{\\i1}Hi{\\i0} {\\b1}there{\\c&HFF&}"),
                                                                     block("Default,,0,0,0,,{a comment} plain")]),
          "bold, italic, colour and comments go as WebVTT text")
    check(NativeAssClassifier.needsBurnIn(header: header, blocks: [block("Default,,0,0,0,,{\\pos(100,200)}Sign")]), "a position burns in")
    check(NativeAssClassifier.needsBurnIn(header: header, blocks: [block("Default,,0,0,0,,{\\k20}Ka{\\k30}ra")]), "karaoke burns in")
    check(NativeAssClassifier.needsBurnIn(header: header, blocks: [block("Default,,0,0,0,,{\\t(0,500,\\frz30)}Turn")]),
          "a transform burns in")
    check(NativeAssClassifier.needsBurnIn(header: header, blocks: [block("Default,,0,0,0,,{\\p1}m 0 0 l 10 10{\\p0}")]),
          "a vector drawing burns in")
    check(NativeAssClassifier.needsBurnIn(header: header, blocks: [block("Sign,,0,0,0,,Top text")]),
          "a style placed off the bottom row burns in")
    check(NativeAssClassifier.needsBurnIn(header: header, blocks: [block("Default,,0,0,0,Banner;10,Scrolling")]),
          "an effect burns in")
    if let file = try? String(contentsOfFile: NSHomeDirectory() + "/Desktop/vecvel/dovo-test-media/containers/subs/movie.ass",
                              encoding: .utf8) {
      check(NativeAssClassifier.needsBurnIn(file: file), "a sidecar file with per-event margins burns in")
      check(!NativeAssClassifier.needsBurnIn(file: file.replacingOccurrences(of: ",10,10,50,", with: ",0,0,0,")),
            "the same file without them goes as WebVTT text")
    }

    // The cast's decision per track: plain SSA/ASS is a rendition (no re-encode), styled burns in.
    for (url, styledFile) in [(plain, false), (styled, true)] {
      guard let source = NativeHlsSource.open(url) else {
        check(false, "the synthetic file is a cast source")
        continue
      }
      let packager = NativeHlsPackager(source: source, preferredAudio: nil, preferredSubtitle: nil)
      guard packager.prepare() else {
        check(false, "the synthetic file can be packaged")
        continue
      }
      check(packager.isTextRendition("s2"), "an SSA/ASS track is offered as a WebVTT rendition")
      check(packager.needsBurnIn("s2") == styledFile,
            styledFile ? "SSA/ASS with a placed sign burns in" : "plain SSA/ASS is drawn by the TV, the video passes through")
      if !styledFile, let vtt = packager.respond("s2/10.vtt").flatMap({ String(data: $0.body, encoding: .utf8) }) {
        check(vtt.contains("<i>Long</i> line"), "a WebVTT segment far into a long event still carries it")
      }
      packager.stop()
    }
  }
}
