// OWNER: NAT-08
//
// MPEG audio layers I and II (`A_MPEG/L1` and `A_MPEG/L2`): tries Apple's AudioToolbox first and
// falls back to the Rust core decoder when the system decodes nothing.

import AudioToolbox
import CoreMedia
import Foundation

enum MpegAudioDecoders {
  /// A decoder for layer [layer] (1 or 2) at [sampleRate] with [channels] output channels.
  static func make(layer: Int, sampleRate: Double, channels: Int) -> NativePcmDecoder? {
    MpegAudioLayerDecoder(layer: layer, sampleRate: sampleRate, channels: channels)
  }
}

/// AudioToolbox first, Rust core decoder when the system decodes nothing.
private final class MpegAudioLayerDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  private var system: NativeAudioDecoder?
  private let own: CoreAudioDecoder
  private var systemFailures = 0

  init?(layer: Int, sampleRate: Double, channels: Int) {
    let codecId = layer == 1 ? "A_MPEG/L1" : "A_MPEG/L2"
    guard let own = CoreAudioDecoder(codecId: codecId, codecPrivate: nil, sampleRate: sampleRate,
                                     channels: channels, bitDepth: nil, codecDelayNs: 0) else { return nil }
    self.own = own
    self.sampleRate = sampleRate
    self.channels = own.channels
    outputFormat = own.outputFormat
    var asbd = AudioStreamBasicDescription()
    asbd.mFormatID = layer == 1 ? kAudioFormatMPEGLayer1 : kAudioFormatMPEGLayer2
    asbd.mSampleRate = sampleRate
    asbd.mChannelsPerFrame = UInt32(own.channels)
    asbd.mFramesPerPacket = layer == 1 ? 384 : 1152
    if let decoder = NativeAudioDecoder(NativeAudioInput(asbd: asbd, cookies: [nil])), decoder.channels == own.channels {
      system = decoder
    }
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    if let system {
      if let sample = system.decode(packet, ptsNs: ptsNs) {
        systemFailures = 0
        return sample
      }
      systemFailures += 1
      if systemFailures >= 3 { self.system = nil }
    }
    return own.decode(packet, ptsNs: ptsNs)
  }

  func reset() {
    system?.reset()
    own.reset()
  }
}
