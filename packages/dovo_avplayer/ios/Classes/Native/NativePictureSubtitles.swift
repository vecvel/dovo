// OWNER: NAT-03
//
// One picture subtitle track (PGS, DVD VobSub, DVB) on a timeline (docs/v1.2/player/NATIVE_ENGINE.md,
// steps 2 and 4): its packets go through the engine's own decoders in storage order and become
// display sets, each shown from its start until the next one (an empty set clears the screen), for
// 10 s at the most, or until a DVB page's own time-out. The phone's subtitle overlay
// (NativeSubtitles) and the AirPlay burn-in (NativeHlsBurner) both read it, so the TV shows the
// same picture at the same moment as the phone.
//
// Not thread-safe: its owner serialises access.

import CoreGraphics
import Foundation

final class NativePictureSubtitleTrack {
  /// The longest a display set stays without a time-out of its own.
  static let maxShowNs: Int64 = 10_000_000_000
  /// Display sets kept (a long seekless stretch drops the oldest).
  private static let maxSets = 600

  let kind: NativeFormats.SubtitleKind
  private let codecPrivate: Data?
  private var pgs = NativePgsDecoder()
  private var dvb: NativeDvbSubtitleDecoder
  private var vobsub: NativeVobSubDecoder?
  private(set) var sets: [(startNs: Int64, set: PgsDisplaySet)] = []

  /// A timeline for a track of [kind] (nil for text kinds); [codecPrivate] carries a VobSub
  /// palette and canvas or the DVB page ids.
  init?(kind: NativeFormats.SubtitleKind, codecPrivate: Data?) {
    guard kind == .pgs || kind == .vobsub || kind == .dvb else { return nil }
    self.kind = kind
    self.codecPrivate = codecPrivate
    dvb = NativeDvbSubtitleDecoder(codecPrivate: codecPrivate)
    vobsub = kind == .vobsub ? NativeVobSubDecoder(config: codecPrivate ?? Data()) : nil
  }

  /// Forgets every set and the decoders' state (a seek, or a new burn pass).
  func reset() {
    sets.removeAll()
    pgs = NativePgsDecoder()
    dvb = NativeDvbSubtitleDecoder(codecPrivate: codecPrivate)
    vobsub = kind == .vobsub ? NativeVobSubDecoder(config: codecPrivate ?? Data()) : nil
  }

  /// One packet of the track, in storage order.
  func ingest(_ p: MediaPacket) {
    switch kind {
    case .pgs, .dvb:
      guard let set = kind == .pgs ? pgs.decode(p.data) : dvb.decode(p.data) else { return }
      put(p.ptsNs, set)
    case .vobsub:
      guard let decoded = vobsub?.decode(p.data, ptsNs: p.ptsNs), !decoded.isEmpty else { return }
      for (start, set) in decoded { put(start, set) }
    default:
      return
    }
    sets.sort { $0.startNs < $1.startNs }
    if sets.count > Self.maxSets { sets.removeFirst(sets.count - Self.maxSets) }
  }

  private func put(_ startNs: Int64, _ set: PgsDisplaySet) {
    sets.removeAll { $0.startNs == startNs }
    sets.append((startNs, set))
  }

  /// The display set showing at [ns], or nil when the screen is clear.
  func shown(atNs ns: Int64) -> (startNs: Int64, set: PgsDisplaySet)? {
    guard let last = sets.last(where: { $0.startNs <= ns }), !last.set.pictures.isEmpty,
          ns - last.startNs < (last.set.timeoutNs ?? Self.maxShowNs) else { return nil }
    return last
  }
}
