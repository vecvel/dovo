// An unencrypted DVD-Video disc (a VIDEO_TS folder, a disc root, or a DVD image) as one program
// stream (docs/v1.2/player/NATIVE_ENGINE.md, "Blu-ray and DVD discs"). The main title is the
// title set with the most video: its `VTS_nn_1.VOB`, `VTS_nn_2.VOB`, … are one program stream
// split into files of at most 1 GB, read end to end by MpegPsDemuxer (which stitches the clock
// jumps between cells), with the subpicture palette from `VTS_nn_0.IFO`. Menus (`VTS_nn_0.VOB`,
// `VIDEO_TS.VOB`) are never played.
//
// CSS: a disc whose packs are still scrambled (the PES scrambling control bits of the first
// packs) is refused with DiscError.encrypted, never decoded as noise and never worked around.
// Nothing is logged (rule 30).

import Foundation

final class DvdDiscReader {
  /// The main title set's program stream reader for the DVD at [location].
  static func open(_ location: DiscLocation) throws -> MediaReader {
    let files = location.files
    guard let folder = files.resolve("VIDEO_TS"), let entries = files.entries(folder) else { throw DiscError.noTitle }
    // Title set → its title VOBs (part number ≥ 1) by part.
    var sets: [Int: [(part: Int, entry: DiscEntry)]] = [:]
    for e in entries where !e.isDirectory {
      let name = e.name.uppercased()
      guard name.hasPrefix("VTS_"), name.hasSuffix(".VOB"), name.count == 12 else { continue }
      let digits = name.dropFirst(4)
      guard let set = Int(digits.prefix(2)), let part = Int(digits.dropFirst(3).prefix(1)), part >= 1 else { continue }
      sets[set, default: []].append((part, e))
    }
    guard let main = sets.max(by: { a, b in
      let sa = a.value.reduce(0) { $0 + $1.entry.size }, sb = b.value.reduce(0) { $0 + $1.entry.size }
      return sa != sb ? sa < sb : a.key > b.key
    }) else { throw DiscError.noTitle }
    let parts = main.value.sorted { $0.part < $1.part }.compactMap { files.open(folder + "/" + $0.entry.name) }
    guard !parts.isEmpty else { throw DiscError.noTitle }
    let source: MediaByteSource = parts.count == 1 ? parts[0] : ConcatByteSource(parts)
    if scrambled(source) { throw DiscError.encrypted }
    guard let reader = MpegPsDemuxer(source: source) else { throw DiscError.noTitle }
    let stem = String(format: "VTS_%02d_0", main.key)
    if let ifo = files.contents(folder + "/" + stem + ".IFO") ?? files.contents(folder + "/" + stem + ".BUP"),
       let palette = MpegPsDemuxer.discPalette(ifo: ifo) {
      reader.useDiscPalette(palette)
    }
    return reader
  }

  /// Whether the first packs of [source] carry scrambled PES packets (CSS).
  static func scrambled(_ source: MediaByteSource) -> Bool {
    let pack = 2048
    var scrambled = 0, checked = 0
    for fraction in [0.0, 0.3, 0.6] {
      let first = Int64(Double(source.size / Int64(pack)) * fraction) * Int64(pack)
      guard let d = source.read(first, Int(min(Int64(pack * 64), source.size - first))) else { continue }
      let b = [UInt8](d)
      var at = 0
      while at + pack <= b.count {
        defer { at += pack }
        // An MPEG-2 pack header, then the first PES packet.
        guard b[at] == 0, b[at + 1] == 0, b[at + 2] == 1, b[at + 3] == 0xBA, b[at + 4] >> 6 == 1 else { continue }
        let pes = at + 14 + Int(b[at + 13] & 7)
        guard pes + 7 < at + pack, b[pes] == 0, b[pes + 1] == 0, b[pes + 2] == 1 else { continue }
        let id = b[pes + 3]
        guard id == 0xBD || (0xC0...0xEF).contains(id) else { continue }
        checked += 1
        if (b[pes + 6] >> 4) & 3 != 0 { scrambled += 1 }
      }
    }
    return checked > 0 && scrambled * 4 >= checked
  }
}
