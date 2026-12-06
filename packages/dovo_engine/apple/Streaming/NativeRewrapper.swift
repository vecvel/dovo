// OWNER: NAT-02
//
// MKV / WebM / TS / M2TS / AVI / FLV / ASF → MP4 without re-encoding the picture
// (docs/v1.2/player/NATIVE_ENGINE.md, foundation and step 5a): the editor's import of such files,
// Save as MP4 and Save to Photos. Dovo's own container readers hand the compressed frames to an
// AVAssetWriter in pass-through:
//
// - Video is copied as it is (H.264, HEVC, Dolby Vision HEVC). Containers with decode times
//   (MPEG-TS, FLV) give them; for the others (Matroska, AVI) they are rebuilt from the presentation
//   times of a small reorder window (B-frames need them). Files whose video needs another codec
//   (MPEG-2, Theora, the software decoders) are refused.
// - Audio: AAC is copied; any other codec the engine plays is decoded (NativeAudioDecoder) and
//   encoded to AAC by the writer, so Photos and the editor take every file.
// - Subtitles and attachments are left out.
//
// It runs on a background queue, reports progress, can be cancelled, and writes through a `.part`
// file that is renamed when complete (or deleted). Nothing is logged (rule 30).

import AVFoundation
import Foundation

public final class NativeRewrapper: @unchecked Sendable {
  public struct Outcome {
    public let ok: Bool
    /// `unsupported`, `read`, `write` or `cancelled` when not ok.
    public let error: String?
    public let durationMs: Int64
    public let width: Int
    public let height: Int
  }

  private let input: URL
  private let output: URL
  private let progress: (Double) -> Void
  private let lock = NSLock()
  private var cancelled = false
  /// Why the last run failed, as an error domain and code (never a path), for diagnostics.
  private(set) var diagnostic: String?

  public init(input: URL, output: URL, progress: @escaping (Double) -> Void) {
    self.input = input
    self.output = output
    self.progress = progress
  }

  public func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
  }

  private var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  /// Whether [url] can be rewrapped (the native engine reads it).
  public static func canRewrap(_ url: URL) -> Bool {
    guard let demuxer = MediaReaders.open(url) else { return false }
    return NativeProbe.plan(demuxer)?.passthroughVideoFormat != nil
  }

  /// Rewraps the file (blocking: call on a background queue).
  public func run() -> Outcome {
    guard let demuxer = MediaReaders.open(input), let plan = NativeProbe.plan(demuxer), plan.video != nil,
          let videoFormat = plan.passthroughVideoFormat else { return fail("unsupported") }
    let size = NativeFormats.displaySize(plan.videoTrack)
    let part = output.appendingPathExtension("part")
    try? FileManager.default.removeItem(at: part)
    guard let writer = try? AVAssetWriter(outputURL: part, fileType: .mp4) else { return fail("write") }
    writer.shouldOptimizeForNetworkUse = true

    let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
    video.expectsMediaDataInRealTime = false
    guard writer.canAdd(video) else { return fail("unsupported") }
    writer.add(video)

    let audioEntry = plan.audios.first { $0.track.isDefault } ?? plan.audios.first
    var audio: AVAssetWriterInput?
    var decoder: NativePcmDecoder?
    if let entry = audioEntry {
      let format = entry.format
      if format.isAac, let pass = format.passthrough {
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: pass)
      } else if let made = format.makeDecoder() {
        decoder = made
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.aacSettings(made))
      }
      guard let audio, writer.canAdd(audio) else { return fail("unsupported") }
      audio.expectsMediaDataInRealTime = false
      writer.add(audio)
    }

    // Decode times are rebuilt from a reorder window; everything moves later by [shift] so the
    // first decode time is not negative, and the session starts at [shift].
    let frameNs = plan.videoTrack.defaultDurationNs ?? 41_708_333
    let shift = frameNs * 3
    guard writer.startWriting() else { return fail("write") }
    writer.startSession(atSourceTime: NativeSamples.time(ns: shift))

    var window: [MediaPacket] = []
    var lastDts = Int64.min
    var videoQueue: [CMSampleBuffer] = []
    var audioQueue: [CMSampleBuffer] = []
    let duration = max(demuxer.durationNs, 1)
    var lastReport = -1
    var eof = false
    let audioTrack = audioEntry?.track.number
    var videoDone = false
    var audioDone = audio == nil
    var audioSamples = 0
    let delay = audioEntry?.format.delayNs ?? 0

    func emitVideo(_ p: MediaPacket) {
      let dts: Int64
      if let stored = p.dtsNs {
        // The container's decode time, kept increasing, never after the frame's presentation and
        // never before the session's start.
        let bounded = max(min(stored, p.ptsNs), -shift)
        dts = lastDts == .min ? bounded : max(bounded, lastDts + 1)
      } else {
        let minPts = window.map(\.ptsNs).min().map { min($0, p.ptsNs) } ?? p.ptsNs
        dts = max(lastDts == .min ? minPts - shift : lastDts + 1, minPts - shift / 3)
      }
      lastDts = dts
      if let sample = NativeSamples.video(p.data, format: videoFormat, ptsNs: p.ptsNs + shift, dtsNs: dts + shift,
                                          durationNs: p.durationNs ?? frameNs, keyframe: p.keyframe) {
        videoQueue.append(sample)
      }
    }

    while true {
      if isCancelled {
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: part)
        return fail("cancelled")
      }
      // Read while either queue is empty: the writer interleaves, so an input may wait for the
      // other one's samples. A cap keeps memory bounded if one input stalls for good.
      while !eof && (videoQueue.isEmpty || (audio != nil && audioQueue.isEmpty)) && videoQueue.count + audioQueue.count < 4000 {
        guard let p = demuxer.nextPacket() else {
          eof = true
          while !window.isEmpty { emitVideo(window.removeFirst()) }
          break
        }
        if p.track == plan.videoTrack.number {
          window.append(p)
          if window.count > 8 { emitVideo(window.removeFirst()) }
          let percent = Int(Double(p.ptsNs) / Double(duration) * 100)
          if percent > lastReport, percent <= 100 {
            lastReport = percent
            progress(Double(percent) / 100)
          }
        } else if p.track == audioTrack, let entry = audioEntry {
          let pts = p.ptsNs - delay
          let sample: CMSampleBuffer?
          if let decoder {
            // Decoded audio loses its priming (before the start) and the container's end padding.
            guard pts + entry.format.frameNs > 0 else { continue }
            sample = decoder.decode(p.data, ptsNs: pts + shift).flatMap { p.trimmedAudio($0, fromNs: shift) }
          } else {
            guard pts >= 0 else { continue }
            sample = entry.format.passthrough.flatMap { NativeSamples.audio(p.data, format: $0, ptsNs: pts + shift) }
          }
          if let sample {
            audioQueue.append(sample)
            audioSamples += 1
          }
        }
      }
      var moved = false
      while let s = videoQueue.first, video.isReadyForMoreMediaData {
        guard video.append(s) else { return abort(writer, part, "write") }
        videoQueue.removeFirst()
        moved = true
      }
      if let audio {
        while let s = audioQueue.first, audio.isReadyForMoreMediaData {
          guard audio.append(s) else { return abort(writer, part, "write") }
          audioQueue.removeFirst()
          moved = true
        }
      } else {
        audioQueue.removeAll()
      }
      // At the end, an input with nothing left is finished at once, so the writer stops waiting
      // for it to interleave with the other one.
      if eof && videoQueue.isEmpty && !videoDone {
        video.markAsFinished()
        videoDone = true
      }
      if eof && audioQueue.isEmpty && !audioDone {
        audio?.markAsFinished()
        audioDone = true
      }
      if videoDone && audioDone { break }
      if !moved { usleep(2000) }
    }
    diagnostic = audio == nil ? nil : "audio samples \(audioSamples)"
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    guard writer.status == .completed else { return abort(writer, part, "write") }
    try? FileManager.default.removeItem(at: output)
    do {
      try FileManager.default.moveItem(at: part, to: output)
    } catch {
      try? FileManager.default.removeItem(at: part)
      return fail("write")
    }
    progress(1)
    return Outcome(ok: true, error: nil, durationMs: demuxer.durationNs / 1_000_000, width: Int(size.width), height: Int(size.height))
  }

  /// AAC at the decoder's rate and channel layout (mono, stereo, 5.1 or 7.1).
  private static func aacSettings(_ d: NativePcmDecoder) -> [String: Any] {
    var settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatMPEG4AAC,
      AVSampleRateKey: min(d.sampleRate, 48000),
      AVNumberOfChannelsKey: d.channels,
      AVEncoderBitRateKey: d.channels > 2 ? 384_000 : 192_000,
    ]
    let tag: AudioChannelLayoutTag? = switch d.channels {
    case 6: kAudioChannelLayoutTag_MPEG_5_1_D
    case 8: kAudioChannelLayoutTag_MPEG_7_1_B
    default: nil
    }
    if let tag {
      var layout = AudioChannelLayout()
      layout.mChannelLayoutTag = tag
      settings[AVChannelLayoutKey] = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
    }
    return settings
  }

  private func abort(_ writer: AVAssetWriter, _ part: URL, _ error: String) -> Outcome {
    if let e = writer.error as NSError? { diagnostic = "\(e.domain) \(e.code)" }
    writer.cancelWriting()
    try? FileManager.default.removeItem(at: part)
    return fail(error)
  }

  private func fail(_ error: String) -> Outcome {
    Outcome(ok: false, error: error, durationMs: 0, width: 0, height: 0)
  }
}
