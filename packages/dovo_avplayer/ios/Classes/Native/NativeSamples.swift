// OWNER: NAT-02
//
// Core Media sample buffers for the native engine (docs/v1.2/player/NATIVE_ENGINE.md): compressed
// frames (video and audio, for the renderers and the MP4 writer), decoded PCM (the decoded-audio
// path) and decoded pictures (the decoded-frame path software decoders use). One place, so the
// player, the snapshot and the rewrap writer build them the same way.

import CoreMedia
import CoreVideo
import Foundation

enum NativeSamples {
  static func time(ns: Int64) -> CMTime { CMTime(value: ns, timescale: 1_000_000_000) }

  static func ns(_ time: CMTime) -> Int64 {
    guard time.isNumeric else { return 0 }
    return Int64(time.seconds * 1_000_000_000)
  }

  /// [data] copied into a new block buffer.
  static func blockBuffer(_ data: Data) -> CMBlockBuffer? {
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
      blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
      dataLength: data.count, flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
    let ok = data.withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return false }
      return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0,
                                           dataLength: data.count) == noErr
    }
    return ok ? block : nil
  }

  /// One compressed video frame. [dtsNs] is needed by the MP4 writer for streams with B-frames;
  /// [hidden] marks a frame decoded only to reach a seek target.
  static func video(_ data: Data, format: CMVideoFormatDescription, ptsNs: Int64, dtsNs: Int64? = nil,
                    durationNs: Int64?, keyframe: Bool, hidden: Bool = false) -> CMSampleBuffer? {
    guard !data.isEmpty, let block = blockBuffer(data) else { return nil }
    var timing = CMSampleTimingInfo(
      duration: durationNs.map { time(ns: $0) } ?? .invalid,
      presentationTimeStamp: time(ns: ptsNs),
      decodeTimeStamp: dtsNs.map { time(ns: $0) } ?? .invalid)
    var size = data.count
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
      sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
      sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
    if !keyframe { mark(sample, kCMSampleAttachmentKey_NotSync) }
    if hidden { mark(sample, kCMSampleAttachmentKey_DoNotDisplay) }
    return sample
  }

  /// One compressed audio packet.
  static func audio(_ data: Data, format: CMAudioFormatDescription, ptsNs: Int64) -> CMSampleBuffer? {
    guard !data.isEmpty, let block = blockBuffer(data) else { return nil }
    var packet = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                              mDataByteSize: UInt32(data.count))
    var sample: CMSampleBuffer?
    guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
      allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
      presentationTimeStamp: time(ns: ptsNs), packetDescriptions: &packet,
      sampleBufferOut: &sample) == noErr else { return nil }
    return sample
  }

  /// [frames] of interleaved PCM in [format] (the decoded-audio path).
  static func pcm(_ bytes: UnsafeRawPointer, byteCount: Int, frames: Int, format: CMAudioFormatDescription,
                  ptsNs: Int64) -> CMSampleBuffer? {
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
      blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
      dataLength: byteCount, flags: 0, blockBufferOut: &block) == noErr, let block,
      CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: block, offsetIntoDestination: 0,
                                    dataLength: byteCount) == noErr else { return nil }
    var sample: CMSampleBuffer?
    guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
      allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: frames,
      presentationTimeStamp: time(ns: ptsNs), packetDescriptions: nil, sampleBufferOut: &sample) == noErr
    else { return nil }
    return sample
  }

  /// A decoded picture (the decoded-frame path: software decoders hand their frames to the same
  /// display layer and PiP).
  static func picture(_ pixels: CVPixelBuffer, ptsNs: Int64, durationNs: Int64?) -> CMSampleBuffer? {
    var format: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &format) == noErr,
      let format else { return nil }
    var timing = CMSampleTimingInfo(duration: durationNs.map { time(ns: $0) } ?? .invalid,
                                    presentationTimeStamp: time(ns: ptsNs), decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescription: format,
      sampleTiming: &timing, sampleBufferOut: &sample) == noErr else { return nil }
    return sample
  }

  private static func mark(_ sample: CMSampleBuffer, _ key: CFString) {
    guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
          CFArrayGetCount(attachments) > 0 else { return }
    let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
    CFDictionarySetValue(dict, Unmanaged.passUnretained(key).toOpaque(),
                         Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
  }
}
