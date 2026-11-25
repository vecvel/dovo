// The native engine's audio processing after decoding (the player's audio settings): a 10-band
// equalizer, night mode (a compressor that lifts quiet speech and tames loud effects), loudness
// levelling (a slow automatic gain toward a steady speech level), a stereo or mono downmix, and
// the volume above 100 % (gain with a peak limiter, so a boost never clips).
//
// Works on the interleaved Float32 sample buffers every decoder produces (NativePcm.swift), on the
// demux queue, one buffer at a time; state (filter memories, envelopes) carries across buffers and
// is cleared after a seek ([reset]).

import AVFoundation
import Accelerate

final class NativeAudioProcessor {
  struct Settings: Equatable {
    var bandFrequencies: [Int] = []
    var bandGainsDb: [Double] = []
    var nightMode = false
    var loudness = false
    /// `auto`, `stereo`, `mono` or `5.1`.
    var downmix = "auto"
    /// 1 = 100 %; up to 3.
    var gain: Double = 1

    /// Whether anything here changes the sound (otherwise compressed audio can go to the renderer
    /// as it is, and decoded audio skips this stage).
    var isNeutral: Bool {
      bandGainsDb.allSatisfy { abs($0) < 0.05 } && !nightMode && !loudness && (downmix == "auto" || downmix == "5.1")
        && abs(gain - 1) < 0.001
    }

    init() {}

    init(_ filter: AvAudioFilterMsg?, volume: Double) {
      if let filter {
        bandFrequencies = filter.bandFrequencies.map { Int($0) }
        bandGainsDb = filter.bandGainsDb
        nightMode = filter.nightMode
        loudness = filter.loudnessNormalization
        downmix = filter.downmix
      }
      gain = min(max(volume, 1), 3)
    }
  }

  private(set) var settings: Settings
  private var sampleRate: Double = 0
  private var channels = 0
  private var bands: [Biquad] = []
  private var state: [[Biquad.State]] = []
  private var compressorEnvelope: Float = 0
  private var loudnessGain: Float = 1
  private var loudnessPower: Float = 0
  private var limiterGain: Float = 1
  private var outputFormats: [Int: CMAudioFormatDescription] = [:]

  init(settings: Settings) { self.settings = settings }

  /// New settings; filter memories stay when only gains move, so a slider never clicks.
  func update(_ new: Settings) {
    let rebuild = new.bandFrequencies != settings.bandFrequencies || new.bandGainsDb != settings.bandGainsDb
    settings = new
    if rebuild { bands = [] }
  }

  /// Clears every memory (after a seek or a track change).
  func reset() {
    state = []
    compressorEnvelope = 0
    limiterGain = 1
  }

  /// [buffer] processed; the same buffer when nothing applies or it isn't Float32 interleaved.
  func process(_ buffer: CMSampleBuffer) -> CMSampleBuffer {
    guard !settings.isNeutral,
          let format = CMSampleBufferGetFormatDescription(buffer),
          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
          asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
          asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0, asbd.mBitsPerChannel == 32,
          let block = CMSampleBufferGetDataBuffer(buffer) else { return buffer }
    let inChannels = Int(asbd.mChannelsPerFrame)
    let frames = CMSampleBufferGetNumSamples(buffer)
    guard inChannels > 0, frames > 0 else { return buffer }
    prepare(rate: asbd.mSampleRate, channels: inChannels)

    var samples = [Float](repeating: 0, count: frames * inChannels)
    let copied = samples.withUnsafeMutableBytes { raw in
      CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
    }
    guard copied == kCMBlockBufferNoErr else { return buffer }

    equalize(&samples, frames: frames, channels: inChannels)
    if settings.nightMode { compress(&samples, frames: frames, channels: inChannels) }
    if settings.loudness { level(&samples, frames: frames, channels: inChannels) }
    var (out, outChannels) = downmix(samples, frames: frames, channels: inChannels)
    limit(&out, frames: frames, channels: outChannels, gain: Float(settings.gain))

    return makeBuffer(out, frames: frames, channels: outChannels, like: buffer) ?? buffer
  }

  // MARK: Stages

  private func prepare(rate: Double, channels: Int) {
    if rate != sampleRate || channels != self.channels {
      sampleRate = rate
      self.channels = channels
      bands = []
      state = []
      outputFormats = [:]
    }
    if bands.isEmpty {
      bands = zip(settings.bandFrequencies, settings.bandGainsDb).compactMap { frequency, gain in
        // A band at or above Nyquist, or flat, does nothing.
        guard abs(gain) >= 0.05, Double(frequency) < rate * 0.45 else { return nil }
        return Biquad.peaking(frequency: Double(frequency), gainDb: gain, q: 1.41, rate: rate)
      }
      state = []
    }
    if state.count != bands.count || state.first?.count != channels {
      state = bands.map { _ in Array(repeating: Biquad.State(), count: channels) }
    }
  }

  private func equalize(_ x: inout [Float], frames: Int, channels: Int) {
    guard !bands.isEmpty else { return }
    for b in bands.indices {
      let f = bands[b]
      for c in 0..<channels {
        var s = state[b][c]
        var i = c
        for _ in 0..<frames {
          x[i] = f.run(x[i], &s)
          i += channels
        }
        state[b][c] = s
      }
    }
  }

  /// A feed-forward compressor on the loudest channel: -24 dB threshold, 4:1, 10 ms attack,
  /// 250 ms release, +8 dB make-up.
  private func compress(_ x: inout [Float], frames: Int, channels: Int) {
    let attack = Float(exp(-1 / (0.010 * sampleRate)))
    let release = Float(exp(-1 / (0.250 * sampleRate)))
    let threshold: Float = -24, ratio: Float = 4, makeUp: Float = 8
    var env = compressorEnvelope
    for n in 0..<frames {
      var peak: Float = 0
      for c in 0..<channels { peak = max(peak, abs(x[n * channels + c])) }
      env = peak > env ? attack * env + (1 - attack) * peak : release * env + (1 - release) * peak
      let level = 20 * log10(max(env, 1e-6))
      let over = level - threshold
      let reduction = over > 0 ? over - over / ratio : 0
      let g = powf(10, (makeUp - reduction) / 20)
      for c in 0..<channels { x[n * channels + c] *= g }
    }
    compressorEnvelope = env
  }

  /// A slow automatic gain toward -20 dBFS RMS (about -16 LUFS for speech), within ±12 dB, moving
  /// at most a few dB per second so music keeps its dynamics.
  private func level(_ x: inout [Float], frames: Int, channels: Int) {
    var power: Float = 0
    vDSP_measqv(x, 1, &power, vDSP_Length(x.count))
    let seconds = Float(frames) / Float(sampleRate)
    let smoothing = min(1, seconds / 3)
    loudnessPower = loudnessPower == 0 ? power : loudnessPower * (1 - smoothing) + power * smoothing
    guard loudnessPower > 1e-7 else { return } // silence: keep the gain
    let target: Float = powf(10, -20 / 20)
    let wanted = min(max(target / sqrt(loudnessPower), powf(10, -12 / 20)), powf(10, 12 / 20))
    let step = 1 + 0.5 * seconds // at most ~3.5 dB per second
    let next = min(max(wanted, loudnessGain / step), loudnessGain * step)
    // A ramp across the buffer, so the change never clicks.
    let from = loudnessGain
    for n in 0..<frames {
      let g = from + (next - from) * Float(n) / Float(frames)
      for c in 0..<channels { x[n * channels + c] *= g }
    }
    loudnessGain = next
  }

  /// Stereo (ITU downmix: centre and surrounds at -3 dB, LFE left out) or mono from any layout in
  /// the usual order (L R C LFE Ls Rs …).
  private func downmix(_ x: [Float], frames: Int, channels: Int) -> ([Float], Int) {
    let target: Int
    switch settings.downmix {
    case "stereo": target = 2
    case "mono": target = 1
    default: return (x, channels)
    }
    guard channels > target else { return (x, channels) }
    let k: Float = 0.7071
    var out = [Float](repeating: 0, count: frames * target)
    for n in 0..<frames {
      let i = n * channels
      var l = x[i], r = channels > 1 ? x[i + 1] : x[i]
      if channels >= 3 {
        l += k * x[i + 2]
        r += k * x[i + 2]
      }
      if channels >= 6 {
        l += k * x[i + 4]
        r += k * x[i + 5]
      }
      if channels >= 8 {
        l += k * x[i + 6]
        r += k * x[i + 7]
      }
      if target == 2 {
        out[n * 2] = l
        out[n * 2 + 1] = r
      } else {
        out[n] = 0.5 * (l + r)
      }
    }
    return (out, target)
  }

  /// The volume gain, then a peak limiter at -1 dBFS (instant attack, 80 ms release), so a boost
  /// or the EQ never clips.
  private func limit(_ x: inout [Float], frames: Int, channels: Int, gain: Float) {
    let ceiling: Float = 0.891
    let release = Float(exp(-1 / (0.080 * sampleRate)))
    var g = limiterGain
    for n in 0..<frames {
      var peak: Float = 0
      for c in 0..<channels { peak = max(peak, abs(x[n * channels + c]) * gain) }
      let needed = peak > ceiling ? ceiling / peak : 1
      g = needed < g ? needed : release * g + (1 - release) * needed
      let total = gain * g
      for c in 0..<channels { x[n * channels + c] *= total }
    }
    limiterGain = g
  }

  // MARK: Output

  private func makeBuffer(_ samples: [Float], frames: Int, channels: Int, like source: CMSampleBuffer) -> CMSampleBuffer? {
    let bytes = samples.count * MemoryLayout<Float>.size
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                             customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0,
                                             blockBufferOut: &block) == noErr, let block else { return nil }
    let stored = samples.withUnsafeBytes { raw in
      CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
    }
    guard stored == noErr, let format = outputFormat(channels: channels, like: source) else { return nil }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                                    presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(source),
                                    decodeTimeStamp: .invalid)
    var size = channels * MemoryLayout<Float>.size
    var out: CMSampleBuffer?
    guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames,
                                    sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                    sampleSizeArray: &size, sampleBufferOut: &out) == noErr else { return nil }
    if let attachments = CMGetAttachment(source, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, attachmentModeOut: nil),
       let out {
      CMSetAttachment(out, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, value: attachments,
                      attachmentMode: kCMAttachmentMode_ShouldPropagate)
    }
    return out
  }

  /// The source's format when the channel count is kept, else a new stereo or mono one.
  private func outputFormat(channels: Int, like source: CMSampleBuffer) -> CMAudioFormatDescription? {
    if channels == self.channels { return CMSampleBufferGetFormatDescription(source) }
    if let cached = outputFormats[channels] { return cached }
    var asbd = AudioStreamBasicDescription(
      mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: UInt32(channels * 4), mFramesPerPacket: 1, mBytesPerFrame: UInt32(channels * 4),
      mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    var layout = AudioChannelLayout()
    layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
                                   layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                   formatDescriptionOut: &format)
    outputFormats[channels] = format
    return format
  }
}

/// One second-order section (RBJ cookbook), transposed direct form II.
struct Biquad {
  struct State {
    var z1: Float = 0
    var z2: Float = 0
  }

  let b0, b1, b2, a1, a2: Float

  static func peaking(frequency: Double, gainDb: Double, q: Double, rate: Double) -> Biquad {
    let a = pow(10, gainDb / 40)
    let w = 2 * Double.pi * frequency / rate
    let alpha = sin(w) / (2 * q)
    let a0 = 1 + alpha / a
    return Biquad(b0: Float((1 + alpha * a) / a0), b1: Float(-2 * cos(w) / a0), b2: Float((1 - alpha * a) / a0),
                  a1: Float(-2 * cos(w) / a0), a2: Float((1 - alpha / a) / a0))
  }

  @inline(__always)
  func run(_ x: Float, _ s: inout State) -> Float {
    let y = b0 * x + s.z1
    s.z1 = b1 * x - a1 * y + s.z2
    s.z2 = b2 * x - a2 * y
    return y
  }
}
