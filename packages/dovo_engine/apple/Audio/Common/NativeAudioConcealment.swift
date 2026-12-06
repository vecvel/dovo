// OWNER: NAT-06
//
// Click-free gaps after damaged audio. When a decoder refuses a packet (a failed check, a broken
// frame), the sound used to stop dead at the end of the last good buffer and start again at full
// level after the gap: two clicks. This wrapper turns that into a short fade-out, silence and a
// short fade-in:
//
// - a packet that decodes to nothing is remembered as a possible loss (decoders that buffer
//   input, like DTS PBR or LATM, also return nothing, so a loss alone changes nothing);
// - the next buffer that comes out after a remembered loss and starts later than the last one
//   ended is a real gap: it is returned with a tail in front, which continues the last good
//   buffer by its own last milliseconds played backwards and faded to zero, then silence up to the
//   new buffer, whose first milliseconds fade in.
//
// Timestamps stay continuous (the returned buffer starts where the last one ended), clean streams
// are untouched (no loss, or no gap), and a seek starts afresh.

import CoreMedia
import Foundation

final class NativeAudioConcealer: NativePcmDecoder {
  /// The wrapped decoder.
  let inner: NativePcmDecoder

  /// Length of the fade-out tail and of the fade-in.
  private static let fadeNs: Int64 = 6_000_000
  /// A start this much later than the last end is a gap (container times are often rounded to
  /// the millisecond).
  private static let gapNs: Int64 = 4_000_000
  /// Gaps longer than this are not filled (a cut in the file rather than a lost packet): only the
  /// new buffer fades in.
  private static let maxFillNs: Int64 = 1_000_000_000

  /// The last good buffer's end, format and its last frames (interleaved), for the tail.
  private var lastEndNs: Int64?
  private var lastFormat: CMAudioFormatDescription?
  private var lastFrames: [Float] = []
  private var lostSinceLast = false

  init(_ inner: NativePcmDecoder) { self.inner = inner }

  var sampleRate: Double { inner.sampleRate }
  var channels: Int { inner.channels }
  var outputFormat: CMAudioFormatDescription { inner.outputFormat }
  var preRollNs: Int64 { inner.preRollNs }

  func reset() {
    inner.reset()
    lastEndNs = nil
    lastFormat = nil
    lastFrames.removeAll()
    lostSinceLast = false
  }

  func drain(ptsNs: Int64) -> CMSampleBuffer? {
    defer {
      lastEndNs = nil
      lastFormat = nil
      lastFrames.removeAll()
      lostSinceLast = false
    }
    return inner.drain(ptsNs: ptsNs)
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let out = inner.decode(packet, ptsNs: ptsNs) else {
      if !packet.isEmpty, lastEndNs != nil { lostSinceLast = true }
      return nil
    }
    defer { remember(out) }
    guard lostSinceLast, let end = lastEndNs, let format = CMSampleBufferGetFormatDescription(out),
          let previous = lastFormat, Self.sameLayout(format, previous) else { return out }
    lostSinceLast = false
    let start = NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(out))
    let gap = start - end
    guard gap > Self.gapNs else { return out }
    return concealed(out, format: format, gapStartNs: end, gapNs: gap) ?? out
  }

  // MARK: Building the concealed buffer

  private static func layout(_ format: CMAudioFormatDescription) -> (rate: Double, channels: Int)? {
    guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
          asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
          asbd.mBitsPerChannel == 32, asbd.mChannelsPerFrame > 0, asbd.mSampleRate > 0 else { return nil }
    return (asbd.mSampleRate, Int(asbd.mChannelsPerFrame))
  }

  private static func sameLayout(_ a: CMAudioFormatDescription, _ b: CMAudioFormatDescription) -> Bool {
    guard let x = layout(a), let y = layout(b) else { return false }
    return x.rate == y.rate && x.channels == y.channels
  }

  private static func floats(_ sample: CMSampleBuffer) -> [Float]? {
    guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
    let length = CMBlockBufferGetDataLength(block)
    var values = [Float](repeating: 0, count: length / 4)
    let ok = values.withUnsafeMutableBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return length == 0 }
      return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: base) == noErr
    }
    return ok ? values : nil
  }

  /// Keeps the end of [sample] for a later tail.
  private func remember(_ sample: CMSampleBuffer) {
    guard let format = CMSampleBufferGetFormatDescription(sample), let layout = Self.layout(format) else {
      lastEndNs = nil
      return
    }
    let frames = CMSampleBufferGetNumSamples(sample)
    let start = NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(sample))
    lastEndNs = start + Bytes.ns(Double(frames) / layout.rate * 1_000_000_000)
    lastFormat = format
    let keep = min(frames, Int(min(Double(frames), Double(Self.fadeNs) / 1_000_000_000 * layout.rate)))
    if keep > 0, let values = Self.floats(sample), values.count >= frames * layout.channels {
      lastFrames = Array(values[((frames - keep) * layout.channels)..<(frames * layout.channels)])
    } else {
      lastFrames.removeAll()
    }
  }

  /// [out] preceded by the tail of the last good buffer and silence, starting at [gapStartNs].
  private func concealed(_ out: CMSampleBuffer, format: CMAudioFormatDescription, gapStartNs: Int64,
                         gapNs: Int64) -> CMSampleBuffer? {
    guard let layout = Self.layout(format), var body = Self.floats(out) else { return nil }
    let ch = layout.channels
    let frames = min(CMSampleBufferGetNumSamples(out), body.count / ch)
    let fade = max(1, Int(min(4096, Double(Self.fadeNs) / 1_000_000_000 * layout.rate)))
    // Fade in the new buffer's start (raised cosine).
    let fadeIn = min(fade, frames)
    for i in 0..<fadeIn {
      let w = Float(0.5 - 0.5 * cos(Double.pi * Double(i + 1) / Double(fadeIn + 1)))
      for c in 0..<ch { body[i * ch + c] *= w }
    }
    guard gapNs <= Self.maxFillNs else {
      return body.withUnsafeBufferPointer {
        NativePcm.sample($0, frames: frames, format: format,
                         ptsNs: NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(out)))
      }
    }
    // The gap in frames: a fade-out tail (the last good frames mirrored at the junction, so the
    // level carries on from where it stopped), then zeros.
    // A rate or a gap no real stream has (damaged headers): no fill.
    guard layout.rate <= 768_000 else { return nil }
    let gapFrames = Int((Double(gapNs) / 1_000_000_000 * layout.rate).rounded())
    guard (gapFrames + frames) * ch <= 1 << 22 else { return nil }
    var filled = [Float](repeating: 0, count: (gapFrames + frames) * ch)
    let have = lastFrames.count / ch
    let tail = min(fade, gapFrames, have)
    for k in 0..<tail {
      let w = Float(0.5 + 0.5 * cos(Double.pi * Double(k + 1) / Double(tail + 1)))
      let from = (have - 1 - k) * ch
      for c in 0..<ch { filled[k * ch + c] = lastFrames[from + c] * w }
    }
    for i in 0..<(frames * ch) { filled[gapFrames * ch + i] = body[i] }
    return filled.withUnsafeBufferPointer {
      NativePcm.sample($0, frames: gapFrames + frames, format: format, ptsNs: gapStartNs)
    }
  }
}
