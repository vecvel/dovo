// OWNER: NAT-05
//
// Picture subtitles on the TV (AirPlay, docs/v1.2/player/NATIVE_ENGINE.md step 4). HLS carries
// subtitles as WebVTT or IMSC1 text; Apple's receivers take neither image subtitles nor IMSC1's
// image profile, so a PGS track can't be a rendition. While one is selected, the cast plays a
// second video variant of the same stream with the subtitle drawn into the picture: decoded,
// composed and re-encoded on the hardware encoder (NativeVideoTranscoder), segment by segment like
// any other video segment. Selecting a text subtitle or none goes back to the untouched video.
//
// A pass reads the burnt track from a little before its segment (a display set only shows the
// objects of its epoch, which may have started earlier), decodes every display set with the
// engine's own PGS decoder and draws each one once, at the coded picture size. A display set shows
// until the next one (an empty one clears the screen) or 10 s at most, as on the phone. On HDR
// video the subtitle's white is placed at 203 cd/m², the graphics white of ITU-R BT.2408, rather
// than at SDR's 100.

import CoreGraphics
import CoreImage
import Foundation

final class NativeHlsBurner {
  /// How long before a segment its subtitle packets are read (to catch the epoch they belong to).
  static let leadNs: Int64 = 10_000_000_000
  private static let maxShowNs: Int64 = 10_000_000_000

  let track: Int
  private let size: CGSize
  private let hdr: Bool

  init(track: Int, width: Int, height: Int, transfer: Int?) {
    self.track = track
    size = CGSize(width: width, height: height)
    hdr = transfer == 16 || transfer == 18
  }

  /// What to draw over each picture of a segment, from the burnt track's [packets] (storage order,
  /// from [NativeHlsBurner.leadNs] before the segment on).
  func overlay(_ packets: [MkvPacket]) -> NativeVideoTranscoder.Overlay? {
    let decoder = NativePgsDecoder()
    var sets: [(startNs: Int64, image: CIImage?)] = []
    for p in packets.sorted(by: { $0.ptsNs < $1.ptsNs }) {
      guard let set = decoder.decode(p.data) else { continue }
      sets.removeAll { $0.startNs == p.ptsNs }
      sets.append((p.ptsNs, set.pictures.isEmpty ? nil : image(set)))
    }
    guard sets.contains(where: { $0.image != nil }) else { return nil }
    return { ns in
      guard let shown = sets.last(where: { $0.startNs <= ns }), ns - shown.startNs < Self.maxShowNs else { return nil }
      return shown.image
    }
  }

  private func image(_ set: PgsDisplaySet) -> CIImage? {
    guard let cg = set.render(size: size) else { return nil }
    let image = CIImage(cgImage: cg)
    guard hdr else { return image }
    // Core Image composes in linear light where 1.0 is SDR white (100 cd/m²): scale to 203.
    let gain: CGFloat = 2.03
    return image.applyingFilter("CIColorMatrix", parameters: [
      "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
      "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
      "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
      "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
    ])
  }
}
