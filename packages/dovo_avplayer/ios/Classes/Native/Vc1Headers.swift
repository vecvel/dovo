// OWNER: NAT-06
//
// VC-1 sequence-level syntax (SMPTE 421M 6.1, 6.2 and Annex J): the Simple/Main profile sequence
// header (STRUCT_C, carried in the codec private data of WMV3 streams), the Advanced profile
// sequence header and entry-point header (start codes 0x0000010F and 0x0000010E).

import Foundation

enum Vc1Profile: Int {
  case simple = 0, main = 1, complex = 2, advanced = 3
}

/// Start code suffixes of the Advanced profile (Annex E).
enum Vc1StartCode: UInt8 {
  case endOfSequence = 0x0A, slice = 0x0B, field = 0x0C, frame = 0x0D, entryPoint = 0x0E, sequence = 0x0F
  case sliceUser = 0x1B, fieldUser = 0x1C, frameUser = 0x1D, entryPointUser = 0x1E, sequenceUser = 0x1F
}

/// One pan-scan window (8.9.2): offsets in 1/16 luma samples, size in luma samples, at frame
/// resolution.
struct Vc1PanScanWindow: Equatable {
  var horizontalOffset: Int
  var verticalOffset: Int
  var width: Int
  var height: Int
}

/// Everything the sequence and entry-point headers set.
struct Vc1Sequence {
  var profile: Vc1Profile = .main
  // Simple/Main
  var resX8 = false
  var multires = false
  var resFastTx = true
  var resSprite = false
  var syncMarker = false
  var rangeRed = false
  var maxBFrames = 0
  var resRtmFlag = true
  // Shared (Advanced: from the entry point)
  var loopFilter = false
  var fastUvMc = false
  var extendedMv = false
  var extendedDmv = false
  var dquant = 0
  var vsTransform = false
  var overlap = false
  var quantizerMode = 0
  var finterpFlag = false
  // Advanced
  var level = 0
  var postprocFlag = false
  var maxCodedWidth = 0
  var maxCodedHeight = 0
  var broadcast = false
  var interlace = false
  var tfcntrFlag = false
  var psf = false
  var displayWidth: Int?
  var displayHeight: Int?
  var aspectRatio: (Int, Int)?
  var frameRate: (num: Int, den: Int)?
  var colourMatrix: Int?
  var hrdBuckets = 0
  // Entry point
  var brokenLink = false
  var closedEntry = false
  var panScanFlag = false
  var refDistFlag = false
  var codedWidth = 0
  var codedHeight = 0
  var rangeMapY: Int?
  var rangeMapUV: Int?
  var hasEntryPoint = false

  var isAdvanced: Bool { profile == .advanced }

  /// Parses a Simple/Main sequence header (STRUCT_C, at least 4 bytes). Returns nil for the
  /// Advanced profile marker or reserved values.
  static func parseSimpleMain(_ bits: inout VideoBitReader, width: Int, height: Int) -> Vc1Sequence? {
    var s = Vc1Sequence()
    guard let profile = Vc1Profile(rawValue: bits.read(2)), profile != .advanced else { return nil }
    s.profile = profile == .complex ? .main : profile
    s.resX8 = false
    _ = bits.bit() // RES_Y411 / reserved
    s.resSprite = bits.flag()
    bits.skip(3 + 5) // FRMRTQ_POSTPROC, BITRTQ_POSTPROC
    s.loopFilter = bits.flag()
    s.resX8 = bits.flag()
    s.multires = bits.flag()
    s.resFastTx = bits.flag()
    s.fastUvMc = bits.flag()
    s.extendedMv = bits.flag()
    s.dquant = bits.read(2)
    s.vsTransform = bits.flag()
    _ = bits.bit() // RES_TRANSTAB
    s.overlap = bits.flag()
    s.syncMarker = bits.flag()
    s.rangeRed = bits.flag()
    s.maxBFrames = bits.read(3)
    s.quantizerMode = bits.read(2)
    s.finterpFlag = bits.flag()
    var codedWidth = width, codedHeight = height
    if s.resSprite {
      // Windows Media Image: the sprite size, frame rate, X8 flag, a DC table switch this decoder
      // doesn't take, and the slice code.
      codedWidth = bits.read(11)
      codedHeight = bits.read(11)
      bits.skip(5)
      s.resX8 = bits.flag()
      guard !bits.flag(), codedWidth > 0, codedHeight > 0 else { return nil }
      bits.skip(3)
      s.resRtmFlag = false
    } else {
      s.resRtmFlag = bits.flag()
    }
    if s.profile == .simple { s.loopFilter = false }
    s.codedWidth = codedWidth
    s.codedHeight = codedHeight
    s.maxCodedWidth = codedWidth
    s.maxCodedHeight = codedHeight
    return s
  }

  /// Parses an Advanced profile sequence header (after its start code).
  static func parseAdvanced(_ bits: inout VideoBitReader) -> Vc1Sequence? {
    var s = Vc1Sequence()
    guard bits.read(2) == 3 else { return nil }
    s.profile = .advanced
    s.level = bits.read(3)
    guard bits.read(2) == 1 else { return nil } // CHROMAFORMAT: only 4:2:0
    bits.skip(3 + 5) // FRMRTQ_POSTPROC, BITRTQ_POSTPROC
    s.postprocFlag = bits.flag()
    s.maxCodedWidth = (bits.read(12) + 1) << 1
    s.maxCodedHeight = (bits.read(12) + 1) << 1
    // No level goes past 4096 × 4096 (level 4 is 2048 × 2048); a larger header is damage that
    // would ask for gigabytes.
    guard s.maxCodedWidth <= 4096, s.maxCodedHeight <= 4096 else { return nil }
    s.broadcast = bits.flag()
    s.interlace = bits.flag()
    s.tfcntrFlag = bits.flag()
    s.finterpFlag = bits.flag()
    bits.skip(1) // reserved
    s.psf = bits.flag()
    if bits.flag() { // DISPLAY_EXT
      s.displayWidth = bits.read(14) + 1
      s.displayHeight = bits.read(14) + 1
      if bits.flag() { // ASPECT_RATIO_FLAG
        let ar = bits.read(4)
        if ar == 15 {
          s.aspectRatio = (bits.read(8) + 1, bits.read(8) + 1)
        } else if ar > 0, ar < 14 {
          let table = [(1, 1), (1, 1), (12, 11), (10, 11), (16, 11), (40, 33), (24, 11), (20, 11), (32, 11),
                       (80, 33), (18, 11), (15, 11), (64, 33), (160, 99)]
          s.aspectRatio = table[ar]
        }
      }
      if bits.flag() { // FRAMERATE_FLAG
        if bits.flag() {
          s.frameRate = (bits.read(16) + 1, 32)
        } else {
          let nr = bits.read(8), dr = bits.read(4)
          if (1...7).contains(nr), (1...2).contains(dr) {
            s.frameRate = (Vc1Tables.frameRateNumerators[nr - 1] * 1000, Vc1Tables.frameRateDenominators[dr - 1])
          }
        }
      }
      if bits.flag() { // COLOR_FORMAT_FLAG
        bits.skip(8 + 8) // primaries, transfer
        s.colourMatrix = bits.read(8)
      }
    }
    if bits.flag() { // HRD_PARAM_FLAG
      s.hrdBuckets = bits.read(5)
      bits.skip(4 + 4)
      bits.skip(32 * s.hrdBuckets)
    }
    s.codedWidth = s.maxCodedWidth
    s.codedHeight = s.maxCodedHeight
    return s
  }

  /// Applies an entry-point header (after its start code).
  mutating func parseEntryPoint(_ bits: inout VideoBitReader) {
    brokenLink = bits.flag()
    closedEntry = bits.flag()
    panScanFlag = bits.flag()
    refDistFlag = bits.flag()
    loopFilter = bits.flag()
    fastUvMc = bits.flag()
    extendedMv = bits.flag()
    dquant = bits.read(2)
    vsTransform = bits.flag()
    overlap = bits.flag()
    quantizerMode = bits.read(2)
    if hrdBuckets > 0 { bits.skip(8 * hrdBuckets) }
    if bits.flag() { // CODED_SIZE_FLAG
      // The entry point's size stays within the sequence's maximum.
      codedWidth = min((bits.read(12) + 1) << 1, maxCodedWidth)
      codedHeight = min((bits.read(12) + 1) << 1, maxCodedHeight)
    } else {
      codedWidth = maxCodedWidth
      codedHeight = maxCodedHeight
    }
    extendedDmv = extendedMv ? bits.flag() : false
    rangeMapY = bits.flag() ? bits.read(3) : nil
    rangeMapUV = bits.flag() ? bits.read(3) : nil
    hasEntryPoint = true
  }
}
