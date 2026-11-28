import CoreMedia
import DovoCore
import Foundation

/// Rust software audio decoder wrapped behind `NativePcmDecoder`.
final class CoreAudioDecoder: NativePcmDecoder {
  private let handle: OpaquePointer
  private(set) var sampleRate: Double
  private(set) var channels: Int
  private(set) var outputFormat: CMAudioFormatDescription
  private var lastSpeakers: [UInt32] = []
  let framesPerPacket: Int
  let preRollNs: Int64

  convenience init?(track t: MediaTrack) {
    self.init(
      codecId: t.codecId,
      codecPrivate: t.codecPrivate,
      sampleRate: t.sampleRate,
      channels: t.channels,
      bitDepth: t.bitDepth,
      codecDelayNs: t.codecDelayNs
    )
  }

  init?(codecId: String, codecPrivate: Data?, sampleRate: Double, channels: Int, bitDepth: Int?, codecDelayNs: Int64) {
    let cid = Data(codecId.utf8)
    let made: OpaquePointer? = cid.withUnsafeBytes { (cidBuf: UnsafeRawBufferPointer) in
      let cidPtr = cidBuf.bindMemory(to: UInt8.self).baseAddress
      let openWithPriv: (UnsafePointer<UInt8>?, Int) -> OpaquePointer? = { privPtr, privLen in
        dovo_audio_decoder_open(
          cidPtr, cid.count,
          privPtr, privLen,
          sampleRate, Int64(channels),
          bitDepth.map(Int64.init) ?? Int64.min,
          codecDelayNs
        )
      }
      if let codecPrivate, !codecPrivate.isEmpty {
        return codecPrivate.withUnsafeBytes { (pBuf: UnsafeRawBufferPointer) in
          openWithPriv(pBuf.bindMemory(to: UInt8.self).baseAddress, codecPrivate.count)
        }
      }
      return openWithPriv(nil, 0)
    }
    guard let handle = made else { return nil }
    let rate = dovo_audio_decoder_sample_rate(handle)
    let sp = Self.readSpeakers(handle)
    guard rate > 0, !sp.isEmpty,
          let format = NativePcm.format(rate: rate, speakers: sp.compactMap(NativeSpeaker.init(rawValue:))),
          sp.count == sp.compactMap(NativeSpeaker.init(rawValue:)).count else {
      dovo_audio_decoder_free(handle)
      return nil
    }
    self.handle = handle
    self.sampleRate = rate
    self.channels = sp.count
    self.lastSpeakers = sp
    self.outputFormat = format
    self.framesPerPacket = Int(dovo_audio_decoder_frames_per_packet(handle))
    self.preRollNs = dovo_audio_decoder_pre_roll_ns(handle)
  }

  deinit {
    dovo_audio_decoder_free(handle)
  }

  private static func readSpeakers(_ handle: OpaquePointer) -> [UInt32] {
    let n = Int(dovo_audio_decoder_speakers(handle, nil, 0))
    guard n > 0 else { return [] }
    var sp = [UInt32](repeating: 0, count: n)
    _ = sp.withUnsafeMutableBufferPointer { buf in
      dovo_audio_decoder_speakers(handle, buf.baseAddress, Int32(n))
    }
    return sp
  }

  private func refreshFormatIfChanged() {
    let rate = dovo_audio_decoder_sample_rate(handle)
    let ch = Int(dovo_audio_decoder_channels(handle))
    guard rate > 0, ch > 0 else { return }
    let sp = Self.readSpeakers(handle)
    if rate != sampleRate || ch != channels || sp != lastSpeakers {
      let mapped = sp.compactMap(NativeSpeaker.init(rawValue:))
      guard mapped.count == sp.count, let format = NativePcm.format(rate: rate, speakers: mapped) else { return }
      sampleRate = rate
      channels = ch
      lastSpeakers = sp
      outputFormat = format
    }
  }

  func reset() {
    dovo_audio_decoder_reset(handle)
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    var frames: Int = 0
    let ptr: UnsafePointer<Float>? = packet.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      dovo_audio_decoder_decode(handle, raw.bindMemory(to: UInt8.self).baseAddress, packet.count, &frames)
    }
    let outPts = dovo_audio_decoder_output_pts_ns(handle, ptsNs, frames)
    guard let ptr, frames > 0 else { return nil }
    refreshFormatIfChanged()
    return NativePcm.sample(UnsafeBufferPointer(start: ptr, count: frames * channels), frames: frames, format: outputFormat, ptsNs: outPts)
  }

  func drain(ptsNs: Int64) -> CMSampleBuffer? {
    var frames: Int = 0
    guard let ptr = dovo_audio_decoder_drain(handle, &frames), frames > 0 else { return nil }
    refreshFormatIfChanged()
    return NativePcm.sample(UnsafeBufferPointer(start: ptr, count: frames * channels), frames: frames, format: outputFormat, ptsNs: ptsNs)
  }
}
