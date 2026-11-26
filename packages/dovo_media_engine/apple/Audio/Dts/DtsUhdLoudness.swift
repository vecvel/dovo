// OWNER: NAT-05
//
// DTS-UHD loudness and dynamics (docs/v1.2/player/NATIVE_ENGINE.md, step 3a): the static loudness
// and DRC metadata of ETSI TS 103 491 V1.2.1 clause 7.7.5 and its application to the rendered
// output. Both are off by default (the presentation plays as authored) and available through
// DtsUhdDecoder.loudnessTarget and .dynamicRange.
//
// What the standard defines and what it leaves to the decoder:
//   • Loudness: the long-term loudness of the complete presentation (5.2.2.2, 7.7.6.5.1) is
//     brought to the player's target by a static gain (target − measured, in dB).
//   • DRC curves: a profile per compression type (low, medium, high; Table 7-12) carries either no
//     curve ("the decoder's default compression curve is used"), a curve index (Table 7-13) or an
//     explicit piece-wise linear curve of seven parameters (Table 7-15, Figure 7-1). The standard
//     prints no numbers for the named curves 1–14 and no figure in its text, so: index 0 is no
//     compression; the explicit curve is a downward branch (unity up to dwnw_null_end dB above the
//     reference loudness, ratio 1 over the next dwnw_knee dB, ratio 2 above, ratio 2 = 0 meaning
//     ratio 1 throughout) and an upward branch (unity down to upw_null_end dB, boost at upw_ratio
//     below it, held from upw_knee dB down); the named curves and an absent curve use this
//     decoder's default curve for the compression type (the decoder's own choice by the standard's
//     text), given below in the same seven parameters.
//   • DRC smoothing: fast and slow attack / release constants and the slow-to-fast thresholds
//     (5.2.2.4–5.2.2.6) are taken as milliseconds and power ratios: the gain follows a drop with
//     the fast attack when the drop exceeds the attack threshold (else the slow one), and a rise
//     with the fast release when the rise exceeds 1 / release threshold (else the slow one).
//     Absent smoothing metadata uses this decoder's defaults.
// The level the DRC sees is the mean-square power of the full-band output channels over blocks of
// 256 samples, relative to the presentation's loudness.

import Foundation

/// One long-term loudness measurement (7.7.6.4).
struct DtsUhdLoudnessSet {
  /// Loudness in dB (LKFS / LUFS).
  let loudness: Float
  /// Table 7-10 asset type (1: the complete presentation).
  let assetType: Int
  /// Table 7-11 measurement type.
  let measurement: Int
}

/// The DRC parameters of one compression type (7.7.6.7 to 7.7.6.16).
struct DtsUhdDrcProfile {
  /// m_ucDRCCurveIndex (nil: none transmitted).
  var curveIndex: Int?
  /// Explicit curve parameters (index 15): down null end, ratio 1, ratio 2, knee; up null end,
  /// ratio, knee.
  var curve: [Float]?
  /// Fast / slow attack and release (ms) and the attack / release thresholds (power).
  var smoothing: (fastAttack: Float, slowAttack: Float, fastRelease: Float, slowRelease: Float,
                  attackThreshold: Float, releaseThreshold: Float)?
}

/// Static loudness and dynamics metadata (7.7.5).
struct DtsUhdStaticMetadata {
  var loudness: [DtsUhdLoudnessSet] = []
  /// By compression type: low, medium, high.
  var drc: [DtsUhdDrcProfile] = []
  /// The whole block was unpacked (not only its first loudness set).
  var complete = false

  /// The complete presentation's loudness (−24 dB when none is transmitted, 7.7.6.5.1).
  var presentationLoudness: Float {
    loudness.first { $0.assetType == 1 }?.loudness ?? loudness.first?.loudness ?? -24
  }

  /// ExtractStaticLandDParams (Table 7-8); with [firstSetOnly] only the first loudness set.
  static func parse(_ b: inout NativeBits, full: Bool, firstSetOnly: Bool) -> DtsUhdStaticMetadata? {
    var md = DtsUhdStaticMetadata()
    let nominal = full ? true : b.bit()
    let sets: Int
    if nominal {
      sets = full ? 1 : (b.bit() ? 3 : 1)
    } else {
      sets = b.uint(4) + 1
    }
    for n in 0..<(firstSetOnly ? 1 : sets) {
      let loudness = DtsUhdTables.longTermLoudness[b.uint(6)]
      let asset = nominal ? [1, 2, 3][min(n, 2)] : b.uint(5)
      let measurement = b.uint(nominal ? 2 : 4)
      md.loudness.append(DtsUhdLoudnessSet(loudness: loudness, assetType: asset, measurement: measurement))
    }
    guard !firstSetOnly else { return md }
    if !nominal { b.skip(1) } // measured off line
    for _ in 0..<3 {
      var profile = DtsUhdDrcProfile()
      if b.bit() {
        let index = b.uint(4)
        profile.curveIndex = index
        if index == 15 { profile.curve = Self.explicitCurve(b.uint(15)) }
      }
      if b.bit() {
        let fastAttack = DtsUhdTables.drcFastAttack[b.uint(6)]
        let slowAttack = 10 * DtsUhdTables.drcFastAttack[b.uint(6)]
        let fastRelease = DtsUhdTables.drcFastRelease[b.uint(6)]
        let slowRelease = 2 * DtsUhdTables.drcFastRelease[b.uint(6)]
        let attackThreshold = 1 / DtsUhdTables.drcSlowToFast[b.uint(6)]
        let releaseThreshold = DtsUhdTables.drcSlowToFast[b.uint(6)]
        profile.smoothing = (fastAttack, slowAttack, fastRelease, slowRelease, attackThreshold, releaseThreshold)
      }
      md.drc.append(profile)
    }
    guard b.bitsLeft >= 0 else { return nil }
    md.complete = true
    return md
  }

  /// GetDRCCurveParamIndices / LookUpDRCCurveParameters: a block code of seven indexes, the first
  /// most significant, each into its alphabet.
  static func explicitCurve(_ code: Int) -> [Float] {
    let sizes = DtsUhdTables.drcCurveAlphabetSizes
    var weights = [Int](repeating: 1, count: sizes.count)
    for k in stride(from: sizes.count - 2, through: 0, by: -1) { weights[k] = weights[k + 1] * sizes[k + 1] }
    var rest = code, base = 0
    var out: [Float] = []
    for k in 0..<sizes.count {
      let index = min(rest / weights[k], sizes[k] - 1)
      rest -= index * weights[k]
      out.append(DtsUhdTables.drcCurveAlphabets[base + index])
      base += sizes[k]
    }
    return out
  }
}

/// DRC compression type (Table 7-12).
enum DtsUhdDrcType: Int {
  case low = 0, medium, high
}

/// Applies loudness normalization and DRC to the rendered, interleaved output.
struct DtsUhdLoudnessProcessor {
  /// This decoder's default curves by compression type (down null end, ratio 1, ratio 2, knee;
  /// up null end, ratio, knee), from the Table 7-15 alphabets.
  static let defaultCurves: [[Float]] = [
    [10, 2, 0, 0, -10, 2, -20],
    [5, 2, 4, 10, -5, 2, -20],
    [2.5, 4, 20, 10, -5, 4, -25],
  ]
  /// Default smoothing: fast / slow attack (ms), fast / slow release (ms), thresholds.
  static let defaultSmoothing: (Float, Float, Float, Float, Float, Float) = (5, 50, 100, 400, 10, 0.1)
  static let block = 256

  /// The gain (dB) the DRC currently applies.
  private var gainDb: Float = 0

  mutating func reset() { gainDb = 0 }

  /// Processes [frames] interleaved frames of [width] channels in place; [lfe] are the indexes of
  /// LFE channels (left out of the level).
  mutating func process(_ pcm: inout [Float], frames: Int, width: Int, lfe: Set<Int>, sampleRate: Double,
                        metadata: DtsUhdStaticMetadata?, target: Float?, drc: DtsUhdDrcType?) {
    guard target != nil || drc != nil, frames > 0, width > 0 else { return }
    let reference = metadata?.presentationLoudness ?? -24
    let staticDb = target.map { $0 - reference } ?? 0
    guard let drc else {
      let g = pow(10, staticDb / 20)
      for i in 0..<min(pcm.count, frames * width) { pcm[i] *= g }
      return
    }
    let profile = metadata.flatMap { drc.rawValue < $0.drc.count ? $0.drc[drc.rawValue] : nil } ?? DtsUhdDrcProfile()
    let curve: [Float]
    if profile.curveIndex == 0 {
      curve = [Float.infinity, 1, 0, 0, -Float.infinity, 1, -Float.infinity]
    } else {
      curve = profile.curve ?? Self.defaultCurves[drc.rawValue]
    }
    let s = profile.smoothing ?? Self.defaultSmoothing
    func coefficient(_ ms: Float, _ samples: Int) -> Float {
      ms <= 0 ? 0 : exp(-Float(samples) / (ms / 1000 * Float(sampleRate)))
    }
    let full = (0..<width).filter { !lfe.contains($0) }
    var start = 0
    while start < frames {
      let count = min(Self.block, frames - start)
      var power: Float = 0
      for n in start..<(start + count) {
        for c in full { let v = pcm[n * width + c]; power += v * v }
      }
      power /= Float(count)
      // The level relative to the presentation loudness (full scale RMS taken as 0 dB).
      let level = 10 * log10(max(power, 1e-12)) - reference
      let target = Self.curveGain(level, curve)
      let delta = target - gainDb
      let ms: Float
      if delta < 0 {
        ms = pow(10, -delta / 10) > s.4 ? s.0 : s.1
      } else {
        ms = pow(10, -delta / 10) < s.5 ? s.2 : s.3
      }
      let a = coefficient(ms, count)
      let previous = gainDb
      gainDb = target + (gainDb - target) * a
      // Linear interpolation of the gain over the block.
      let g0 = pow(10, (previous + staticDb) / 20), g1 = pow(10, (gainDb + staticDb) / 20)
      let step = (g1 - g0) / Float(count)
      for k in 0..<count {
        let g = g0 + step * Float(k + 1)
        let base = (start + k) * width
        for c in 0..<width { pcm[base + c] *= g }
      }
      start += count
    }
  }

  /// The curve's gain (dB) at [level] dB relative to the reference loudness.
  static func curveGain(_ level: Float, _ c: [Float]) -> Float {
    let downNull = c[0], ratio1 = max(c[1], 1), ratio2 = c[2] > 0 ? c[2] : ratio1, knee = c[3]
    let upNull = c[4], upRatio = max(c[5], 1), upKnee = c[6]
    if level > downNull {
      let first = min(level - downNull, knee)
      let second = max(level - downNull - knee, 0)
      return -(first * (1 - 1 / ratio1) + second * (1 - 1 / ratio2))
    }
    if level < upNull {
      let depth = upNull - max(level, upKnee)
      return depth * (1 - 1 / upRatio)
    }
    return 0
  }
}
