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
// `rewrap in out.mp4` writes MP4; `demux` also prints every format a reader announces.
// `selfcheck -` runs synthetic checks (no file needed): the picture pipeline's format switches and
// path-switch order, AirPlay burn-in timing, the text subtitle index and WebVTT-or-burn verdicts,
// keyframe indexes and scans against the test media, the nominal grid, and a programme change in
// a transport stream through the scan and the packager's discontinuities. With DOVO_SCAN_GB=<n>
// it also times the transport stream pre-scan on an n GB file at a broadcast bit rate.
// Robustness (robust.swift, driven by corpus.py and fuzz.py): `probe`, `fuzz`, `mutate`, `replay`.
//
// Discs (DiscChecks.swift): `demux` also takes a disc (an `.iso`, a BDMV or VIDEO_TS folder, a disc
// root, `index.bdmv`) and reads its main title; `bdinfo <disc>` lists the titles, the main one,
// its chapters and streams; `bdmake <dir> [iso]` writes the synthetic test Blu-ray (and a UDF 2.50
// image of it). `selfcheck` also runs the disc checks: title choice, multi-clip continuity, seek
// accuracy, chapters, encrypted-disc refusal, UDF images with a metadata partition, DVD title sets.
// Subtitle files: `subs file [encoding]` prints the format, encoding and cues SubtitleFiles reads.
//
// Decoder checks against a reference decode: `audiopcm file out.f32 [track]` writes a file's audio
// as interleaved float32, `videoyuv file out.yuv [max]` its pictures as I420 (times in out.yuv.txt),
// `videoraw file out.raw [max]` its pictures as the decoder made them (each plane at its own size and
// sample width, chroma de-interleaved; "time WxH chromaWxchromaH bytes" per picture in out.raw.txt),
// `packets file out.txt` every packet as text.

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ImageIO

func fail(_ message: String) -> Never {
  FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
  exit(1)
}

let args = CommandLine.arguments
// A fault in the engine core (a trap the app survives by ending that reader) fails every mode.
CoreMediaReader.onFault = { fail("core fault: \($0)") }
// The SIMD kernel checks (tool/native_codecs/simd): `simd [name]`, no file.
if args.count >= 2 && args[1] == "simd" {
  exit(SimdHarness.runAll(filter: args.count >= 3 ? args[2] : nil) ? 0 : 1)
}
// Share on Wi-Fi's checks alone (ShareChecks.swift; `selfcheck` runs them too): `sharecheck`.
if args.count >= 2 && args[1] == "sharecheck" {
  exit(ShareChecks.run() == 0 ? 0 : 1)
}
guard args.count >= 3 else { fail("usage: native_codecs dts|thd|mkvaudio|rewrap|hls|hlsserve|demux|bdinfo|bdmake|selfcheck|simd <file> [out]") }
// Modes that read the file through a reader don't load it whole.
let data: Data = {
  if ["mkvaudio", "rewrap", "hls", "hlsserve", "selfcheck", "demux", "bdinfo", "bdmake", "audiopcm", "videoyuv",
      "videoraw", "packets", "probe", "readdump", "fuzz", "mutate", "replay", "shareserve"].contains(args[1]) { return Data() }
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
    guard let last = unit.substreamEnds.last, unit.dataOffset + last <= unit.length else {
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
  guard let demuxer = MediaReaders.open(URL(fileURLWithPath: args[2])), demuxer.container == .matroska else { fail("not matroska") }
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
  let target = args[2].hasPrefix("http") ? URL(string: args[2])! : URL(fileURLWithPath: args[2])
  let opened = Date()
  guard let reader = MediaReaders.open(target) else { fail("no reader") }
  print("opened in \(Int(Date().timeIntervalSince(opened) * 1000)) ms")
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
    if let f = p.format {
      print("format \(p.track) at \(p.ptsNs / 1_000_000)ms key=\(p.keyframe): \(f.codecId) \(f.width)x\(f.height) rate=\(f.sampleRate) ch=\(f.channels)")
    }
  }
  for (track, s) in stats.sorted(by: { $0.key < $1.key }) {
    print("packets \(track): count=\(s.count) keys=\(s.keys) first=\(s.first / 1_000_000)ms last=\(s.last / 1_000_000)ms bytes=\(s.bytes)")
  }
case "subs":
  // A subtitle file through SubtitleFiles: format, encoding, cue count, first and last times; with a
  // third argument, the character set to force (an IANA name such as windows-1251 or shift_jis).
  // A VobSub .idx lists its tracks and how many subpictures its .sub yields.
  let url = URL(fileURLWithPath: args[2])
  if url.pathExtension.lowercased() == "idx" {
    guard let index = VobSubIndex(idx: String(decoding: data, as: UTF8.self)) else { fail("no vobsub index") }
    let sub = (try? Data(contentsOf: url.deletingPathExtension().appendingPathExtension("sub"), options: .alwaysMapped)) ?? Data()
    for t in index.tracks {
      let units = t.entries.compactMap { VobSubIndex.unit(sub, at: $0.position, index: t.index) }
      print("vobsub track \(t.index) lang=\(t.language ?? "-") entries=\(t.entries.count) units=\(units.count) "
        + "first=\(t.entries.first.map { $0.ns / 1_000_000 } ?? 0)ms last=\(t.entries.last.map { $0.ns / 1_000_000 } ?? 0)ms")
    }
    break
  }
  var forced: String.Encoding?
  if args.count > 3 {
    let cf = CFStringConvertIANACharSetNameToEncoding(args[3] as CFString)
    guard cf != kCFStringEncodingInvalidId else { fail("unknown encoding \(args[3])") }
    forced = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
  }
  let detected = SubtitleTextEncoding.decode(data, forced: forced)?.encoding
  let documents = SubtitleFiles.parse(data, extension: url.pathExtension, encoding: forced)
  if documents.isEmpty { fail("no subtitles") }
  for d in documents {
    print("subs format=\(d.format.rawValue) encoding=\(detected.map { String(describing: $0) } ?? "-") cues=\(d.cues.count) "
      + "first=\(d.cues.first.map { $0.startNs / 1_000_000 } ?? 0)ms last=\(d.cues.last.map { $0.startNs / 1_000_000 } ?? 0)ms "
      + "lang=\(d.language ?? "-") styled=\(d.header != nil)")
    for c in d.cues.prefix(3) { print("  \(c.startNs / 1_000_000)-\(c.endNs / 1_000_000) \(c.text)") }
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
case "shareserve":
  // Share on Wi-Fi on this Mac: shares every file named (one video: Watch together; anything else
  // a set) and prints the browser link; joins from nearby Dovo devices are allowed and viewers may
  // control playback. A fake host plays from 0 at 1x (Watch together checks).
  let items = args.dropFirst(2).map { ShareChecks.item(URL(fileURLWithPath: $0)) }
  let title = items.count == 1 ? items[0].fileURL.deletingPathExtension().lastPathComponent : "\(items.count) items"
  let server = NativeShareServer(content: .init(title: title, items: items), hostName: "Dovo harness")
  server.onEvent = { event in
    if event["type"] as? String == "joinRequest", let id = event["id"] as? String { server.answerJoin(id, allow: true) }
    print("event", event)
  }
  server.setViewerControl(true)
  server.start { link in
    guard let link else { fail("no local network address") }
    print(link.absoluteString)
    server.updatePlayback(playing: true, positionMs: 0, rate: 1)
  }
  dispatchMain()
case "readdump":
  ReaderDump.run(RobustOptions(Array(args.dropFirst(2))))
case "probe":
  robustProbe(RobustOptions(Array(args.dropFirst(2))))
case "fuzz", "mutate":
  robustFuzz(args[1], RobustOptions(Array(args.dropFirst(2))))
case "replay":
  robustReplay(RobustOptions(Array(args.dropFirst(2))))
case "audiopcm":
  // A file's first audio track (or track N) through its reader and decoder, written as
  // interleaved float32 little-endian PCM, for comparison with a reference decode.
  guard args.count >= 4, let reader = MediaReaders.open(URL(fileURLWithPath: args[2])) else { fail("usage: audiopcm <file> <out.f32> [track]") }
  let wanted = args.count > 4 ? Int(args[4]) : nil
  guard let track = reader.tracks.first(where: { $0.kind == .audio && (wanted == nil || $0.number == wanted) }) else { fail("no audio track") }
  guard let format = NativeFormats.audio(track), let decoder = format.makeDecoder() else { fail("\(track.codecId): no decoder") }
  var out = Data(), packets = 0, frames = 0, empty = 0
  let started = Date()
  func take(_ sample: CMSampleBuffer?) -> Bool {
    guard let sample, let block = CMSampleBufferGetDataBuffer(sample) else { return false }
    frames += CMSampleBufferGetNumSamples(sample)
    let length = CMBlockBufferGetDataLength(block)
    var bytes = Data(count: length)
    _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
    out.append(bytes)
    return true
  }
  var endNs: Int64 = 0
  while let p = reader.nextPacket() {
    guard p.track == track.number else { continue }
    packets += 1
    endNs = p.ptsNs
    if !take(decoder.decode(p.data, ptsNs: p.ptsNs)) { empty += 1 }
  }
  // What the decoder still holds at the end, as the player takes it.
  _ = take(decoder.drain(ptsNs: endNs))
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
case "videoraw":
  guard args.count >= 4, let reader = MediaReaders.open(URL(fileURLWithPath: args[2])) else { fail("usage: videoraw <file> <out.raw> [max]") }
  let limit = args.count > 4 ? Int(args[4]) ?? Int.max : Int.max
  guard let track = reader.tracks.first(where: { $0.kind == .video }) else { fail("no video track") }
  guard let decoder = NativeVideoDecoders.make(for: track) else { fail("\(track.codecId): no decoder") }
  FileManager.default.createFile(atPath: args[3], contents: nil)
  let handle = FileHandle(forWritingAtPath: args[3])!
  var lines = "", pictures = 0
  func write(_ list: [NativePicture]) {
    for picture in list where pictures < limit {
      let buffer = picture.pixels
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
      let cw = CVPixelBufferGetWidthOfPlane(buffer, 1), ch = CVPixelBufferGetHeightOfPlane(buffer, 1)
      let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
      let bytes = lumaRow >= 2 * w && CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) >= 4 * cw ? 2 : 1
      var y = Data(), u = Data(), v = Data()
      let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
      for row in 0..<h { y.append(luma + row * lumaRow, count: w * bytes) }
      let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
      let chromaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
      for row in 0..<ch {
        let p = chroma + row * chromaRow
        for col in 0..<cw {
          u.append(p + 2 * col * bytes, count: bytes)
          v.append(p + (2 * col + 1) * bytes, count: bytes)
        }
      }
      handle.write(y + u + v)
      lines += "\(picture.ptsNs / 1_000_000) \(w)x\(h) \(cw)x\(ch) \(bytes)\n"
      pictures += 1
    }
  }
  while let p = reader.nextPacket() {
    guard p.track == track.number else { continue }
    write(decoder.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe))
    if pictures >= limit { break }
  }
  write(decoder.flush())
  try! lines.write(toFile: args[3] + ".txt", atomically: true, encoding: .utf8)
  print("videoraw \(track.codecId) pictures=\(pictures)")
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
    text += "P \(p.track) \(p.ptsNs / 1_000_000) \(p.keyframe ? 1 : 0) \(p.data.map { String(format: "%02x", $0) }.joined())"
      + (p.decodeOnly ? " hidden" : "") + "\n"
    count += 1
  }
  try! text.write(toFile: args[3], atomically: true, encoding: .utf8)
  print("packets \(count)")
case "bdinfo":
  DiscChecks.info(args[2])
case "bdmake":
  DiscChecks.make(args[2], image: args.count >= 4 && args[3] == "iso")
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
    indexesAndScans()
    nominalGrid()
    programmeChange()
    largeTsScan()
    audioConcealment()
    failures += DiscChecks.run()
    failures += RealMediaChecks.run()
    failures += DolbyVisionChecks.run()
    failures += OpusChecks.run()
    failures += ShareChecks.run()
    print(failures == 0 ? "selfcheck passed" : "selfcheck: \(failures) failed")
    return failures == 0
  }

  // MARK: - Audio concealment (NativeAudioConcealer)

  /// A decoder of a 440 Hz stereo tone, 1024 frames per packet, that refuses packets starting
  /// with 0xFF (a damaged packet).
  final class ToneDecoder: NativePcmDecoder {
    let sampleRate: Double = 48000
    let channels = 2
    let outputFormat = NativePcm.format(rate: 48000, speakers: [.left, .right])!
    func reset() {}
    func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
      guard packet.first != 0xFF else { return nil }
      let start = Int(ptsNs * 48000 / 1_000_000_000)
      var pcm = [Float](repeating: 0, count: 2048)
      for i in 0..<1024 {
        let v = Float(0.8 * sin(2 * Double.pi * 440 * Double(start + i) / 48000))
        pcm[2 * i] = v
        pcm[2 * i + 1] = v
      }
      return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: 1024, format: outputFormat, ptsNs: ptsNs) }
    }
  }

  private static func audioConcealment() {
    let concealer = NativeAudioConcealer(ToneDecoder())
    var out: [Float] = []
    var nextNs: Int64 = 0
    var continuous = true
    for k in 0..<12 {
      let pts = Int64(k) * 1024 * 1_000_000_000 / 48000
      let packet = Data([k == 5 || k == 6 ? 0xFF : 0x00])
      guard let sample = concealer.decode(packet, ptsNs: pts) else { continue }
      let start = NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(sample))
      if abs(start - nextNs) > 100_000 { continuous = false }
      nextNs = start + Int64(CMSampleBufferGetNumSamples(sample)) * 1_000_000_000 / 48000
      out += RobustDecoders.pcm(sample)
    }
    check(continuous && out.count == 12 * 2048, "concealed audio keeps the timeline (\(out.count / 2) of \(12 * 1024) frames)")
    // A click is a jump far above the tone's own largest step (2π·440/48000·0.8 ≈ 0.046).
    var jump: Float = 0
    for i in stride(from: 2, to: out.count, by: 2) { jump = max(jump, abs(out[i] - out[i - 2])) }
    check(jump < 0.1, "concealed audio has no click (largest step \(String(format: "%.3f", jump)))")
    let silent = out[(5 * 2048 + 1024)..<(7 * 2048 - 2)].allSatisfy { $0 == 0 }
    check(silent, "the lost packets play as silence after the fade-out")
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
    _ = wait { b.packets == 10 && a.sizes.count + b.sizes.count == 20 }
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

    guard let reader = MediaReaders.open(plain) as? CoreMatroskaReader else { return check(false, "the synthetic Matroska file opens") }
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

  // MARK: - Keyframe indexes, scans, nominal grid, configuration periods (AirPlay)

  static let seeds = NSHomeDirectory() + "/Desktop/vecvel/dovo-test-media/seeds/"

  /// Every keyframe time a fresh reader hands out for [video].
  private static func readerKeyframes(_ url: URL, video: Int) -> [Int64] {
    guard let reader = MediaReaders.open(url) else { return [] }
    reader.seek(toNs: 0, videoTrack: video)
    var out: [Int64] = []
    while out.count < 100_000, let p = reader.nextPacket() {
      if p.track == video, p.keyframe { out.append(p.ptsNs) }
    }
    return out.sorted()
  }

  private static func indexesAndScans() {
    // Readers with an index of their own: every time it lists is a keyframe the reader flags.
    var withIndex: Set<String> = []
    for name in ["h264_aac.mkv", "mjpeg_pcm.avi", "mpeg4_mp3.avi", "mp43_wmav2.avi", "wmv1_wmav1.asf", "wmv2_wmav2.wmv",
                 "h264_aac.flv", "flv1_mp3.flv", "mpeg4_aac.mp4", "hevc_alac.mov", "mjpeg_pcm.mov"] {
      let url = URL(fileURLWithPath: seeds + name)
      guard let reader = MediaReaders.open(url), let video = reader.tracks.first(where: { $0.kind == .video }) else { continue }
      let listed = (reader as? MediaKeyframeIndex)?.keyframeTimesNs(track: video.number) ?? []
      let flagged = readerKeyframes(url, video: video.number)
      let matches = listed.allSatisfy { k in flagged.contains { abs($0 - k) <= 1_000_000 } }
      print("      index \(name): \(listed.count) listed, \(flagged.count) flagged by the reader"
        + (matches ? "" : " \(listed.map { $0 / 1_000_000 }) vs \(flagged.map { $0 / 1_000_000 }) ms"))
      if !listed.isEmpty {
        withIndex.insert(reader.container.rawValue)
        check(matches, "\(name): every indexed keyframe is one the reader hands out")
      }
    }
    for container in ["matroska", "avi", "asf", "flv", "mp4"] {
      check(withIndex.contains(container), "\(container) files give VOD playlists from their own index")
    }
    // Readers without one: the scan finds the reader's keyframes (the TS pass reads headers only).
    for name in ["h264_aac.ts", "mpeg2_mp2.ts", "h264_ac3.m2ts", "mpeg1_mp2.mpg", "mpeg2_mp2.vob", "theora_vorbis.ogv",
                 "h264_aac_frag.mp4"] {
      let url = URL(fileURLWithPath: seeds + name)
      guard let reader = MediaReaders.open(url), let video = reader.tracks.first(where: { $0.kind == .video }) else { continue }
      let scan = NativeHlsScan.start(url: url, video: video, audios: [])
      let found = scan.wait(timeout: 20)?.keyframesNs ?? []
      let flagged = readerKeyframes(url, video: video.number)
      let subset = found.allSatisfy { k in flagged.contains { abs($0 - k) <= 1_000_000 } }
      print("      scan \(name): \(found.count) found, \(flagged.count) flagged by the reader")
      check(!found.isEmpty && subset && found.count * 10 >= flagged.count * 9,
            "\(name): the scan finds the reader's keyframes")
    }
  }

  /// The nominal grid: VOD at once, each boundary on the first keyframe in its step (or the step
  /// itself), every frame in exactly one segment, and no segment swallowing the next.
  private static func nominalGrid() {
    let s: Int64 = 1_000_000_000
    let index = NativeHlsIndex(nominalEndNs: 20 * s, periodStarts: [], splitsIndependent: false)
    let snapshot = index.snapshot()
    check(snapshot.isVod && snapshot.complete && snapshot.durationsNs == [6 * s, 6 * s, 6 * s, 2 * s],
          "a file without an index is VOD at once on the 6 s grid")
    check(!snapshot.independent, "passed-through grid segments don't claim to start on keyframes")
    let keys: Set<Int64> = [0, 15 * s / 2, 19 * s]
    index.resolve(1, keyframeNs: 15 * s / 2)
    index.resolve(2, keyframeNs: nil)
    index.resolve(3, keyframeNs: 19 * s)
    let frames = (0..<40).map { Int64($0) * s / 2 }.map {
      MediaPacket(track: 1, ptsNs: $0, durationNs: s / 2, keyframe: keys.contains($0), data: Data())
    }
    var owner: [Int64: Int] = [:]
    var starts: [Int64] = []
    for n in 0..<4 {
      guard let range = index.range(n) else { continue }
      // A reader seeks to the keyframe at or before where the segment's video starts.
      let from = keys.filter { $0 <= range.videoStartNs }.max() ?? 0
      var walker = NativeHlsVideoWalker(index: index, target: n, keyStart: range.keyStartIndex)
      var first: Int64?
      for p in frames where p.ptsNs >= from {
        if walker.place(p) == .inside {
          owner[p.ptsNs, default: 0] += 1
          if first == nil { first = p.ptsNs }
        }
        if walker.isDone { break }
      }
      starts.append(first ?? -1)
    }
    check(owner.count == frames.count && owner.values.allSatisfy { $0 == 1 }, "every frame lands in exactly one grid segment")
    check(starts == [0, 15 * s / 2, 12 * s, 19 * s],
          "grid segments start on the first keyframe of their step, or carry on the GOP before")

    // An exact index with a configuration change forces a keyframe boundary there.
    let exact = NativeHlsIndex(keyframes: [0, 3 * s, 13 * s / 2, 13 * s, 20 * s], endNs: 25 * s, splitAfterNs: 60 * s,
                               splitsIndependent: false, periodStarts: [13 * s])
    let e = exact.snapshot()
    check(e.periods == [0, 0, 1, 1] && exact.range(2)?.videoStartNs == 13 * s,
          "a configuration change is a segment boundary and starts the next period")
    // A keyframe the index lists but the reader doesn't flag still ends the segment before it.
    var walker = NativeHlsVideoWalker(index: exact, target: 0, keyStart: 0)
    var inside = 0
    for p in frames where p.ptsNs < 10 * s {
      let flagged = MediaPacket(track: 1, ptsNs: p.ptsNs, durationNs: nil, keyframe: p.ptsNs == 0, data: Data())
      if walker.place(flagged) == .inside { inside += 1 }
    }
    check(inside == 14, "an unflagged keyframe can't make a segment swallow the next (\(inside) frames)")
  }

  // MARK: Synthetic transport streams

  /// The PES times of a transport stream rewritten by [shift] (90 kHz), packet by packet.
  private static func shiftedTs(_ data: [UInt8], by shift: Int64) -> [UInt8] {
    var out = data
    var i = 0
    while i + 188 <= out.count {
      defer { i += 188 }
      guard out[i] == 0x47, out[i + 1] & 0x40 != 0 else { continue }
      var at = i + 4
      if out[i + 3] & 0x20 != 0 { at += 1 + Int(out[i + 4]) }
      guard at + 14 <= i + 188, out[at] == 0, out[at + 1] == 0, out[at + 2] == 1, out[at + 7] & 0x80 != 0 else { continue }
      func rewrite(_ o: Int) {
        let b = out
        var v = Int64((b[o] >> 1) & 7) << 30 | Int64(b[o + 1]) << 22 | Int64(b[o + 2] >> 1) << 15 | Int64(b[o + 3]) << 7 | Int64(b[o + 4] >> 1)
        v = (v + shift) & ((1 << 33) - 1)
        out[o] = (b[o] & 0xF0) | UInt8((v >> 29) & 0x0E) | 1
        out[o + 1] = UInt8((v >> 22) & 0xFF)
        out[o + 2] = UInt8((v >> 14) & 0xFE) | 1
        out[o + 3] = UInt8((v >> 7) & 0xFF)
        out[o + 4] = UInt8((v << 1) & 0xFE) | 1
      }
      rewrite(at + 9)
      if out[at + 7] & 0x40 != 0, at + 19 <= i + 188 { rewrite(at + 14) }
    }
    return out
  }

  /// The span of a transport stream's PES times (90 kHz), plus one frame.
  private static func tsSpan(_ data: [UInt8]) -> (first: Int64, span: Int64) {
    var lo = Int64.max, hi = Int64.min
    var i = 0
    while i + 188 <= data.count {
      defer { i += 188 }
      guard data[i] == 0x47, data[i + 1] & 0x40 != 0 else { continue }
      var at = i + 4
      if data[i + 3] & 0x20 != 0 { at += 1 + Int(data[i + 4]) }
      guard at + 14 <= i + 188, data[at] == 0, data[at + 1] == 0, data[at + 2] == 1, data[at + 7] & 0x80 != 0 else { continue }
      let b = data, o = at + 9
      let v = Int64((b[o] >> 1) & 7) << 30 | Int64(b[o + 1]) << 22 | Int64(b[o + 2] >> 1) << 15 | Int64(b[o + 3]) << 7 | Int64(b[o + 4] >> 1)
      lo = min(lo, v)
      hi = max(hi, v)
    }
    return (lo, hi - lo + 6000)
  }

  /// [parts] (file, copies) one after another with continuous times; [bitRate] (bit/s) pads each
  /// copy with null packets up to that rate, like the other services of a broadcast multiplex.
  private static func writeTs(_ parts: [(name: String, copies: Int)], to url: URL, bitRate: Double = 0) -> Bool {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    guard let out = try? FileHandle(forWritingTo: url) else { return false }
    defer { try? out.close() }
    var clock: Int64 = 900_000
    for (name, copies) in parts {
      guard let data = FileManager.default.contents(atPath: seeds + name) else { return false }
      let bytes = [UInt8](data.prefix(data.count / 188 * 188))
      let (first, span) = tsSpan(bytes)
      let padPackets = max(0, Int(bitRate * Double(span) / 90_000 / 8 / 188) - bytes.count / 188)
      let padding = Data((0..<padPackets).flatMap { _ in [UInt8(0x47), 0x1F, 0xFF, 0x10] + [UInt8](repeating: 0xFF, count: 184) })
      for _ in 0..<copies {
        out.write(Data(shiftedTs(bytes, by: clock - first)))
        if !padding.isEmpty { out.write(padding) }
        clock += span
      }
    }
    return true
  }

  private static func programmeChange() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dovo-selfcheck-ts-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    // H.264 + AAC, then the next programme: MPEG-2 + MPEG audio on the same PIDs.
    let url = dir.appendingPathComponent("programmes.ts")
    guard writeTs([("h264_aac.ts", 25), ("mpeg2_mp2.ts", 25)], to: url),
          let reader = MediaReaders.open(url), let plan = NativeProbe.plan(reader) else {
      return check(false, "a synthetic programme change opens")
    }
    let scan = NativeHlsScan.start(url: url, video: plan.videoTrack, audios: plan.audios.map(\.track))
    guard let result = scan.wait(timeout: 30) else { return check(false, "the scan of the programme change completes") }
    let change = result.periods.first
    print("      programme change: \(result.periods.map { "\($0.ns / 1_000_000)ms \($0.video?.codecId ?? "-") \($0.audio.mapValues(\.codecId))" })")
    check(result.periods.count == 1 && change?.video?.codecId == "V_MPEG2" && change?.audio[257]?.codecId == "A_MPEG/L2",
          "the scan finds the programme change and its new video and audio configuration")
    let flagged = readerKeyframes(url, video: plan.videoTrack.number)
    check(change.map { c in flagged.contains(c.ns) } ?? false, "the change starts at a keyframe")

    guard let source = NativeHlsSource.open(url) else { return check(false, "the programme change is a cast source") }
    let packager = NativeHlsPackager(source: source, preferredAudio: nil, preferredSubtitle: nil)
    guard packager.prepare() else { return check(false, "the programme change can be packaged") }
    defer { packager.stop() }
    let knowledge = packager.knowledge
    check(knowledge.periods.count == 1 && !knowledge.nominal, "a short local TS is scanned before the playlists go out")
    let video = packager.respond("v.m3u8").flatMap { String(data: $0.body, encoding: .utf8) } ?? ""
    let audio = packager.respond("a257.m3u8").flatMap { String(data: $0.body, encoding: .utf8) } ?? ""
    func segmentBefore(_ marker: String, in playlist: String) -> Int? {
      let lines = playlist.split(separator: "\n").map(String.init)
      guard let at = lines.firstIndex(of: marker) else { return nil }
      return lines[at...].first { $0.hasSuffix(".m4s") }.flatMap { Int($0.split(separator: "/").last?.dropLast(4) ?? "") }
    }
    let videoAt = segmentBefore("#EXT-X-DISCONTINUITY", in: video)
    let audioAt = segmentBefore("#EXT-X-DISCONTINUITY", in: audio)
    check(videoAt != nil && video.contains("#EXT-X-MAP:URI=\"v/init-1.mp4\""),
          "the video playlist marks the change with a discontinuity and the next init segment")
    check(videoAt == audioAt && audio.contains("#EXT-X-MAP:URI=\"a257/init-1.mp4\""),
          "every rendition has its discontinuity at the same segment")
    let firstInit = packager.respond("v/init.mp4")?.body, nextInit = packager.respond("v/init-1.mp4")?.body
    check(firstInit != nil && nextInit != nil && firstInit != nextInit, "each period has its own init segment")
    if let n = videoAt {
      let before = packager.respond("v/\(n - 1).m4s")?.body.count ?? 0
      let after = packager.respond("v/\(n).m4s")?.body.count ?? 0
      let sound = packager.respond("a257/\(n).m4s")?.body.count ?? 0
      print("      around the change: video \(before) / \(after) bytes, audio \(sound) bytes")
      check(before > 0 && after > 0 && sound > 0, "segments on both sides of the change are made, each in its own configuration")
      // Back before the change after reading past it: the reader announces the first configuration
      // again, which is no unknown change.
      let back = packager.respond("v/\(max(0, n - 3)).m4s")?.body.count ?? 0
      check(back > 0, "seeking back across the change makes the earlier segment as it was")
    }
  }

  /// The TS pre-scan on a large file: how long it takes (the result is reported, not judged).
  private static func largeTsScan() {
    guard let gigabytes = Double(ProcessInfo.processInfo.environment["DOVO_SCAN_GB"] ?? "") else { return }
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dovo-selfcheck-big-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("large.ts")
    guard let seed = FileManager.default.contents(atPath: seeds + "h264_aac.ts") else { return }
    // At a broadcast HD rate (15 Mbit/s), so the file is as long as a real recording of that size.
    let bitRate = 15_000_000.0
    let bytes0 = [UInt8](seed.prefix(seed.count / 188 * 188))
    let perCopy = max(Double(bytes0.count), bitRate * Double(tsSpan(bytes0).span) / 90_000 / 8)
    let copies = Int(gigabytes * 1_000_000_000 / perCopy)
    guard writeTs([("h264_aac.ts", copies)], to: url, bitRate: bitRate), let reader = MediaReaders.open(url),
          let video = reader.tracks.first(where: { $0.kind == .video }) else { return check(false, "a large TS is written") }
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    let bytes = (attributes?[.size] as? NSNumber)?.doubleValue ?? 0
    let scan = NativeHlsScan.start(url: url, video: video, audios: [])
    let result = scan.wait(timeout: 600)
    let keysPerCopy = readerKeyframes(URL(fileURLWithPath: seeds + "h264_aac.ts"), video: video.number).count
    let found = result?.keyframesNs.count ?? 0
    print(String(format: "      TS pre-scan: %.2f GB, %.1f h of video, %d keyframes in %.2f s (%.0f MB/s)",
                 bytes / 1e9, Double(result?.endNs ?? 0) / 3.6e12, found, scan.seconds, bytes / 1e6 / max(scan.seconds, 0.001)))
    check(found == copies * keysPerCopy, "the TS pre-scan finds every keyframe of a large file (\(found) of \(copies * keysPerCopy))")
  }
}
