// OWNER: NAT-09
//
// Speaker layouts of the phase-5 audio codecs (docs/v1.2/player/NATIVE_ENGINE.md): the Vorbis
// channel order (also Opus mapping family 1) and WAVE channel masks (WMA Pro, WMA Lossless), so
// each decoder hands iOS its channels with the right labels and iOS downmixes or spatialises them.

import Foundation

enum NativeSpeakerLayouts {
  /// The Vorbis I channel order (section 4.3.9) for 1–8 channels; nil above (no defined layout).
  static func vorbis(_ channels: Int) -> [NativeSpeaker]? {
    switch channels {
    case 1: return [.center]
    case 2: return [.left, .right]
    case 3: return [.left, .center, .right]
    case 4: return [.left, .right, .leftSurround, .rightSurround]
    case 5: return [.left, .center, .right, .leftSurround, .rightSurround]
    case 6: return [.left, .center, .right, .leftSurround, .rightSurround, .lfe]
    case 7: return [.left, .center, .right, .leftSurround, .rightSurround, .centerSurround, .lfe]
    case 8: return [.left, .center, .right, .leftSurround, .rightSurround, .rearSurroundLeft, .rearSurroundRight, .lfe]
    default: return nil
    }
  }

  /// The speakers of a WAVE channel mask in mask-bit order (the order WAVE streams store channels),
  /// or nil when the mask doesn't describe [channels] speakers we can label.
  static func wave(mask: UInt32, channels: Int) -> [NativeSpeaker]? {
    guard mask != 0, mask.nonzeroBitCount == channels else { return nil }
    let hasSide = mask & 0x600 != 0
    var out: [NativeSpeaker] = []
    for bit in 0..<18 where mask & (1 << UInt32(bit)) != 0 {
      switch bit {
      case 0: out.append(.left)
      case 1: out.append(.right)
      case 2: out.append(.center)
      case 3: out.append(.lfe)
      // Back speakers are the surrounds unless side speakers are there too.
      case 4: out.append(hasSide ? .rearSurroundLeft : .leftSurround)
      case 5: out.append(hasSide ? .rearSurroundRight : .rightSurround)
      case 6: out.append(.leftCenter)
      case 7: out.append(.rightCenter)
      case 8: out.append(.centerSurround)
      case 9: out.append(.leftSurround)
      case 10: out.append(.rightSurround)
      case 11: out.append(.topCenterSurround)
      case 12: out.append(.verticalHeightLeft)
      case 13: out.append(.verticalHeightCenter)
      case 14: out.append(.verticalHeightRight)
      default: return nil
      }
    }
    return out
  }

  /// The usual WAVE layout for a channel count (when a stream carries no mask).
  static func waveDefault(_ channels: Int) -> [NativeSpeaker]? {
    switch channels {
    case 1: return [.center]
    case 2: return [.left, .right]
    case 3: return [.left, .right, .center]
    case 4: return [.left, .right, .leftSurround, .rightSurround]
    case 5: return [.left, .right, .center, .leftSurround, .rightSurround]
    case 6: return [.left, .right, .center, .lfe, .leftSurround, .rightSurround]
    case 7: return [.left, .right, .center, .lfe, .centerSurround, .leftSurround, .rightSurround]
    case 8: return [.left, .right, .center, .lfe, .rearSurroundLeft, .rearSurroundRight, .leftSurround, .rightSurround]
    default: return nil
    }
  }
}
