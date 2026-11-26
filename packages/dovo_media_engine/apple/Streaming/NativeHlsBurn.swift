// OWNER: NAT-05
//
// Subtitles burnt into the picture on the TV (AirPlay, docs/v1.2/player/NATIVE_ENGINE.md step 4).
// HLS carries subtitles as WebVTT or IMSC1 text; Apple's receivers take neither image subtitles nor
// IMSC1's image profile, and WebVTT drops SSA/ASS styling, positions and animation. So while a
// subtitle is selected, the cast plays a second video variant of the same stream with that subtitle
// drawn into the picture: decoded, composed and re-encoded on the hardware encoder
// (NativeVideoTranscoder), segment by segment like any other video segment. Every kind the phone
// shows burns in: PGS, DVD VobSub and DVB pictures, teletext, SRT and SSA/ASS, embedded or from a
// subtitle file next to the video. Selecting none goes back to the untouched video.
//
// A pass reads the burnt track from [leadNs] before its segment (a PGS display set only shows the
// objects of its epoch, which may have started earlier; a teletext page shows until the next one),
// and feeds its packets in storage order to a canvas: in the app the phone's own NativeSubtitles
// (NativeSubtitleCanvas), so palettes and alpha, positions, the 10 s display limit and the DVB page
// time-out, SSA/ASS styling, fonts and animation all match local playback. Without one (the Mac
// harness) picture subtitles still burn in through NativePictureSubtitleTrack.
//
// Each picture of the segment asks the canvas for the subtitle at its presentation time. The
// subtitle is drawn at the video's display size (so text keeps its shape on anamorphic video) and
// scaled onto the coded picture, which the TV stretches back. On HDR video the subtitle's white is
// placed at 203 cd/m², the graphics white of ITU-R BT.2408, rather than at SDR's 100. Dolby Vision
// profile 5 stays Dolby Vision: the subtitle goes into the base layer as the codewords each frame's
// RPU maps to its colours, and the RPUs stay with the re-encoded frames (DolbyVisionBurn).

import CoreGraphics
import CoreImage
import Foundation

/// A subtitle track the cast can burn in.
public struct NativeHlsBurnTrack {
  /// The native engine's id ("s<track number>" embedded, "x<index>" a subtitle file), so the cast
  /// and the phone speak of the same track.
  let id: String
  /// The track number of an embedded track (nil: a subtitle file the canvas holds itself).
  let embedded: Int?
  let kind: NativeFormats.SubtitleKind
  let title: String?
  let language: String?
  /// A sidecar SSA/ASS file's verdict (NativeAssClassifier), decided when the player read it; nil
  /// for embedded tracks (decided from the subtitle index) and other kinds.
  var sidecarNeedsBurn: Bool? = nil
}

/// Draws one subtitle track for burn passes. One pass at a time: reset, the pass's packets, then
/// pictures by time.
public protocol NativeHlsSubtitleCanvas: AnyObject {
  /// Forgets the packets of the previous pass.
  func reset()
  /// One packet of the track, in storage order.
  func ingest(_ p: MediaPacket)
  /// The subtitle at [ns] drawn for a picture of [size] pixels (transparent elsewhere), or nil
  /// when nothing shows.
  func image(atNs ns: Int64, size: CGSize) -> CGImage?
}

/// Makes the canvas of a burn track from the file's tracks and attachments (nil: it can't be drawn).
public typealias NativeHlsCanvasMaker = (NativeHlsBurnTrack, [MediaTrack], [MediaAttachment]) -> NativeHlsSubtitleCanvas?

/// A picture subtitle's canvas without the phone's renderer (the Mac harness).
final class NativePictureSubtitleCanvas: NativeHlsSubtitleCanvas {
  private let timeline: NativePictureSubtitleTrack
  private var cached: (startNs: Int64, size: CGSize, image: CGImage?)?

  init?(kind: NativeFormats.SubtitleKind, codecPrivate: Data?) {
    guard let timeline = NativePictureSubtitleTrack(kind: kind, codecPrivate: codecPrivate) else { return nil }
    self.timeline = timeline
  }

  /// Picture kinds only.
  static let maker: NativeHlsCanvasMaker = { track, tracks, _ in
    guard let number = track.embedded, let t = tracks.first(where: { $0.number == number }) else { return nil }
    return NativePictureSubtitleCanvas(kind: track.kind, codecPrivate: t.codecPrivate)
  }

  func reset() {
    timeline.reset()
    cached = nil
  }

  func ingest(_ p: MediaPacket) { timeline.ingest(p) }

  func image(atNs ns: Int64, size: CGSize) -> CGImage? {
    guard let shown = timeline.shown(atNs: ns) else { return nil }
    if let cached, cached.startNs == shown.startNs, cached.size == size { return cached.image }
    let image = shown.set.render(size: size)
    cached = (shown.startNs, size, image)
    return image
  }
}

final class NativeHlsBurner {
  /// How long before a segment the burnt track's packets are read: a PGS epoch, a teletext page.
  static let leadNs: Int64 = 12_000_000_000

  let track: NativeHlsBurnTrack
  private let canvas: NativeHlsSubtitleCanvas
  /// Where the subtitle is drawn (the display size) and the picture it goes on (the coded size).
  private let drawSize: CGSize
  private let codedSize: CGSize
  private let hdr: Bool
  private let lock = NSLock()
  private var last: (cg: CGImage, ci: CIImage)?

  init(track: NativeHlsBurnTrack, canvas: NativeHlsSubtitleCanvas, video: MediaTrack) {
    self.track = track
    self.canvas = canvas
    codedSize = CGSize(width: max(video.width, 1), height: max(video.height, 1))
    let display = NativeFormats.displaySize(video)
    drawSize = display.width >= 1 && display.height >= 1 ? display : codedSize
    // Dolby Vision profile 5 places the subtitle's white itself (DolbyVisionBurn): SDR here.
    hdr = (video.colour.transfer == 16 || video.colour.transfer == 18) && !NativeHlsVideo.isDolbyVision5(video)
  }

  /// What to draw over each picture of a segment, from the burnt track's [packets] (storage order,
  /// from [NativeHlsBurner.leadNs] before the segment on; none for a subtitle file).
  func overlay(_ packets: [MediaPacket]) -> NativeVideoTranscoder.Overlay {
    lock.lock()
    canvas.reset()
    for p in packets { canvas.ingest(p) }
    last = nil
    lock.unlock()
    return { [self] ns in
      lock.lock()
      defer { lock.unlock() }
      guard let cg = canvas.image(atNs: ns, size: drawSize) else { return nil }
      if let last, last.cg === cg { return last.ci }
      let ci = image(cg)
      last = (cg, ci)
      return ci
    }
  }

  private func image(_ cg: CGImage) -> CIImage {
    var image = CIImage(cgImage: cg)
    let sx = codedSize.width / CGFloat(cg.width), sy = codedSize.height / CGFloat(cg.height)
    if abs(sx - 1) > 0.0001 || abs(sy - 1) > 0.0001 {
      image = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    }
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
