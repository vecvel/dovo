// Reader output as text, for parity checks between reader implementations (parity.py):
//
//   readdump <file> [--seconds s] [--mb m]
//
// Prints everything a reader hands the player: the container and length, every field of every
// track, the attachments and chapters, then every packet with every field (the payload as its
// length and a 64-bit hash), and finally the packets that follow a few seeks. Two readers are
// exact when their dumps are identical. Runs under the robustness limits (exit 97 / 98).

import Foundation

enum ReaderDump {
  /// FNV-1a over the bytes: cheap, and enough to tell payloads apart.
  static func hash(_ data: Data?) -> String {
    guard let data else { return "-" }
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    data.withUnsafeBytes { raw in
      for b in raw.bindMemory(to: UInt8.self) {
        h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3
      }
    }
    return "\(data.count):" + String(h, radix: 16)
  }

  static func opt<T>(_ v: T?) -> String { v.map { "\($0)" } ?? "-" }

  static func text(_ s: String?) -> String {
    guard let s else { return "-" }
    return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\n", with: "\\n") + "\""
  }

  static func track(_ t: MediaTrack) -> String {
    let c = t.colour
    let colour = "colour=\(opt(c.matrix)),\(opt(c.transfer)),\(opt(c.primaries)),\(c.fullRange),\(opt(c.maxCll)),"
      + "\(opt(c.maxFall)),\(c.mastering.map { $0.map { "\($0)" }.joined(separator: "/") } ?? "-")"
    let dv = t.dolbyVision.map { "\($0.type):\(hash($0.record))" } ?? "-"
    return "number=\(t.number) kind=\(t.kind.rawValue) codec=\(text(t.codecId)) private=\(hash(t.codecPrivate)) "
      + "fourcc=\(text(t.fourCC)) lang=\(text(t.language)) name=\(text(t.name)) default=\(t.isDefault) "
      + "forced=\(t.isForced) enabled=\(t.isEnabled) frame=\(opt(t.defaultDurationNs)) size=\(t.width)x\(t.height) "
      + "display=\(opt(t.displayWidth))x\(opt(t.displayHeight)) interlaced=\(t.interlaced) field=\(t.fieldOrder) "
      + "rate=\(t.sampleRate) out=\(opt(t.outputSampleRate)) ch=\(t.channels) depth=\(opt(t.bitDepth)) "
      + "stripped=\(hash(t.strippedHeader)) unsupported=\(t.unsupportedEncoding) delay=\(t.codecDelayNs) \(colour) dv=\(dv)"
  }

  static func packet(_ p: MediaPacket) -> String {
    var line = "P \(p.track) pts=\(p.ptsNs) dts=\(opt(p.dtsNs)) dur=\(opt(p.durationNs)) key=\(p.keyframe ? 1 : 0) "
      + "data=\(hash(p.data))"
    if p.discardPaddingNs != 0 { line += " pad=\(p.discardPaddingNs)" }
    if p.decodeOnly { line += " hidden" }
    if let trim = p.trimBeforeNs { line += " trim=\(trim)" }
    if let stated = p.statedDuration { line += " stated=\(stated.ns)/\(stated.precisionNs)" }
    if let f = p.format { line += "\n  format " + track(f) }
    return line
  }

  static func times(_ v: [Int64]) -> String {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for x in v { h = (h ^ UInt64(bitPattern: x)) &* 0x0000_0100_0000_01b3 }
    return "\(v.count):\(v.first.map { "\($0)" } ?? "-")..\(v.last.map { "\($0)" } ?? "-"):" + String(h, radix: 16)
  }

  /// What some readers offer beyond packets: keyframe indexes, format changes, the keyframe scan,
  /// Matroska's cue lookups, and a read limited to the video track.
  static func extras(_ reader: MediaReader, video: Int?, emit: (String) -> Void) {
    let audios = reader.tracks.filter { $0.kind == .audio && $0.isEnabled }.map(\.number)
    if let index = reader as? MediaKeyframeIndex {
      for t in reader.tracks { emit("keyindex \(t.number) \(times(index.keyframeTimesNs(track: t.number)))") }
    }
    if let index = reader as? MediaFormatChangeIndex, let video {
      for change in index.formatChanges(videoTrack: video, audioTracks: audios) {
        emit("change \(change.ns) video=\(change.video.map(track) ?? "-")")
        for (n, a) in change.audio.sorted(by: { $0.key < $1.key }) { emit("  audio \(n) " + track(a)) }
      }
    }
    if let scanning = reader as? MediaKeyframeScanning, let video {
      Watchdog.note("scan")
      if let r = scanning.scanKeyframes(videoTrack: video, progress: { _, _ in true }) {
        emit("scan keys=\(times(r.keys)) changes=\(times(r.changes)) end=\(r.endNs)")
      } else {
        emit("scan none")
      }
    }
    if let mkv = reader as? CoreMatroskaReader {
      for t in reader.tracks {
        emit("cuetimes \(t.number) \(times(mkv.cueTimesNs(track: t.number)))")
        emit("cueclusters \(t.number) \(times(mkv.cueClusterOffsets(track: t.number)))")
      }
      if let video {
        let length = reader.durationNs
        let some = mkv.cueClusters(track: video, fromNs: length / 4, toNs: length / 2)
        emit("cuerange \(times(some.map(\.timeNs))) \(times(some.map(\.offset)))")
        if let first = mkv.cueClusterOffsets(track: video).dropFirst().first {
          for p in mkv.packets(inClusterAt: first).prefix(16) { emit("  cluster " + packet(p)) }
        }
      }
    }
    if let filtering = reader as? MediaTrackFiltering, let video {
      Watchdog.note("filtered")
      filtering.trackFilter = [video]
      reader.seek(toNs: 0, videoTrack: nil)
      var lines: [String] = []
      var h: UInt64 = 0xcbf2_9ce4_8422_2325
      var count = 0
      while let p = reader.nextPacket() {
        for b in packet(p).utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        if count < 4 { lines.append(packet(p)) }
        count += 1
      }
      emit("filtered \(video) packets=\(count) hash=" + String(h, radix: 16))
      for l in lines { emit("  " + l) }
    }
  }

  static func run(_ options: RobustOptions) {
    guard let path = options.positional.first else { fail("usage: readdump <file>") }
    Watchdog.start(memoryMb: options.memoryMb)
    Watchdog.arm(seconds: options.seconds, "open")
    let out = FileHandle.standardOutput
    var buffer = ""
    func emit(_ s: String) {
      buffer += s
      buffer += "\n"
      if buffer.utf8.count > 1 << 16 { flush() }
    }
    func flush() {
      out.write(buffer.data(using: .utf8)!)
      buffer = ""
    }
    let reader: MediaReader
    do {
      guard let opened = try MediaReaders.openChecked(URL(fileURLWithPath: path)) else {
        emit("noreader")
        flush()
        exit(0)
      }
      reader = opened
    } catch {
      emit("discerror \(error)")
      flush()
      exit(0)
    }
    Watchdog.note("read")
    emit("container=\(reader.container.rawValue) duration=\(reader.durationNs)")
    for t in reader.tracks { emit("track " + track(t)) }
    for a in reader.attachments { emit("attachment name=\(text(a.name)) mime=\(text(a.mime)) data=\(hash(a.data))") }
    if let chapters = (reader as? MediaChapterProviding)?.chapters {
      for c in chapters { emit("chapter \(c.startNs) \(text(c.title))") }
    }
    if let disc = reader as? MediaDiscInfo { emit("disc \(disc.discName) bytes=\(disc.discBytes)") }
    var count = 0
    while let p = reader.nextPacket() {
      emit(packet(p))
      count += 1
    }
    emit("end packets=\(count) duration=\(reader.durationNs)")
    // Seeks: with and without the video track, at a few points of the length, then back to the start.
    let video = reader.tracks.first { $0.kind == .video && $0.isEnabled }?.number
    let length = reader.durationNs
    var targets: [Int64] = [0]
    if length > 0 { targets = [length / 10, length * 37 / 100, length / 2, length * 83 / 100, 0] }
    for target in targets {
      for v in video != nil ? [video, nil] : [nil] {
        Watchdog.note("seek \(target)")
        reader.seek(toNs: target, videoTrack: v)
        emit("seek \(target) video=\(opt(v))")
        for _ in 0..<8 {
          guard let p = reader.nextPacket() else {
            emit("  eof")
            break
          }
          emit("  " + packet(p))
        }
      }
    }
    extras(reader, video: video, emit: emit)
    emit("done")
    flush()
    exit(0)
  }
}
