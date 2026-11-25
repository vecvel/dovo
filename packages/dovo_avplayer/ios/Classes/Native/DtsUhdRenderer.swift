// OWNER: NAT-05
//
// The spatial renderer of Dovo's own DTS-UHD decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a).
//
// Point sources follow ETSI TS 103 584 V1.1.1, the DTS-UHD point source renderer the format
// standard references: vector based amplitude panning over a convex hull of the physical speakers
// and automatic virtual speakers (clause 6.3.3: equatorial gaps over 180°, a ring at ±45° when a
// hemisphere has no speaker), the virtual speakers folded down into the physical ones, gains
// normalized to unit power, and the exponential smoothing of gains by the object's lambda (5.2.4).
// Azimuths are the renderer's: negative to the left, positive to the right. Its predefined virtual
// speaker tables (clause 7) apply to speakers at its Table 3 positions; the layouts here place
// speakers at ETSI TS 103 491 Table 7-28's nominal positions, which Table 3 does not list, so the
// renderer's own rule (GetChannelMask returns 0) selects the automatic virtual speakers. The
// pseudo-code's slips are read by its text: the lower ring is at −45°, an equatorial point's
// fold-down maps azimuths to 0…360° first, and physical speakers keep their own hull gain.
//
// What neither standard defines — TS 103 491 transmits the parameters, TS 103 584 renders points
// only — is this renderer's own design:
//   • Spread (7.8.11.28.6 / 7.8.11.28.7): the source becomes a set of points over its extent
//     (azimuth × elevation extents, or with divergence/aperture a horizontal arc plus a spherical
//     cap), sampled every 5° or finer; their gains add in power and the result is normalized.
//   • Distance (7.8.11.28.2 / 7.8.11.28.5): inside the unit sphere the source spreads toward every
//     speaker as it nears the listener (power blend of the panned gains and an even spread,
//     weights r and 1 − r); outside it falls off as 1 / r; a radial spread averages the power over
//     radii between the two radius parameters.
//   • Ambisonics without a rendering exception matrix: an all-round decoder — the AmbiX (ACN,
//     SN3D) signals sampled on 240 near-uniform directions, each direction panned by the point
//     source renderer, with max-rE order weights and the decoder scaled to unit average power.

import Foundation
import simd

/// A direction in the renderer's coordinates (degrees; azimuth negative to the left).
struct DtsUhdDirection: Hashable {
  var azimuth: Float
  var elevation: Float

  var cartesian: SIMD3<Float> {
    let a = azimuth * .pi / 180, e = elevation * .pi / 180
    return SIMD3(sin(a) * cos(e), sin(e), -cos(a) * cos(e))
  }
}

// MARK: - Point source renderer (ETSI TS 103 584)

/// VectorBasedPanner (6.5.2) for one speaker configuration.
final class DtsUhdPanner {
  private struct Triplet {
    let points: (Int, Int, Int)
    let inverse: simd_float3x3
  }

  /// Physical speakers, then virtual ones.
  private let points: [DtsUhdDirection]
  private let physical: Int
  private var triplets: [Triplet] = []
  /// Per virtual speaker: its fold-down into the physical speakers.
  private var foldDown: [[Float]] = []
  private static let epsilon: Float = 1e-6

  init(speakers: [DtsUhdDirection]) {
    physical = speakers.count
    // Auto virtual speakers (6.3.3).
    let equatorial = Self.virtualEquatorial(speakers)
    let ring = equatorial + speakers.filter { $0.elevation == 0 }
    let upper = speakers.contains { $0.elevation > 0 } ? [] : ring.map { DtsUhdDirection(azimuth: $0.azimuth, elevation: 45) }
    let lower = speakers.contains { $0.elevation < 0 } ? [] : ring.map { DtsUhdDirection(azimuth: $0.azimuth, elevation: -45) }
    points = speakers + equatorial + upper + lower
    triplets = Self.hull(points)
    // Fold-down coefficients of the virtual speakers (6.3.3.5, 6.3.3.6).
    var fdEquatorial: [[Float]] = []
    if !equatorial.isEmpty, let gap = Self.largestGap(speakers) {
      let lo = min(gap.from, gap.to), hi = max(gap.from, gap.to)
      for v in equatorial {
        let az = Self.to360(v.azimuth)
        let remapped = hi - (az - hi) / (360 - (hi - lo)) * (hi - lo)
        fdEquatorial.append(Array(hullPan(DtsUhdDirection(azimuth: remapped, elevation: 0)).prefix(physical)))
      }
    }
    foldDown = fdEquatorial
    let spreadAngles: [Float] = [-45, 0, 45]
    let spreadGains: [Float] = [pow(10, -3.0 / 20), 1, pow(10, -3.0 / 20)]
    for v in upper + lower {
      var fd = [Float](repeating: 0, count: points.count)
      for (angle, g) in zip(spreadAngles, spreadGains) {
        let h = hullPan(DtsUhdDirection(azimuth: Self.wrap(v.azimuth + angle), elevation: 0))
        for i in fd.indices { fd[i] = (fd[i] * fd[i] + h[i] * g * h[i] * g).squareRoot() }
      }
      for (k, _) in equatorial.enumerated() {
        let gv = fd[physical + k]
        for s in 0..<physical { fd[s] += gv * fdEquatorial[k][s] }
      }
      foldDown.append(Array(fd.prefix(physical)))
    }
  }

  /// Unit-power gains of the physical speakers for a point source at [direction].
  func pan(_ direction: DtsUhdDirection) -> [Float] {
    let h = hullPan(direction)
    var g = Array(h.prefix(physical))
    for (v, fd) in foldDown.enumerated() {
      let gv = h[physical + v]
      guard gv != 0 else { continue }
      for s in 0..<physical { g[s] += gv * fd[s] }
    }
    let power = g.reduce(0) { $0 + $1 * $1 }
    guard power > 0 else {
      // Outside every hull facet (a degenerate configuration): the nearest speaker.
      let p = direction.cartesian
      if let nearest = (0..<physical).max(by: { simd_dot(points[$0].cartesian, p) < simd_dot(points[$1].cartesian, p) }) {
        g[nearest] = 1
      }
      return g
    }
    let norm = 1 / power.squareRoot()
    return g.map { $0 * norm }
  }

  /// Hull::Pan (6.5.3): VBAP in every triplet containing the point, edges counted once, averaged.
  private func hullPan(_ direction: DtsUhdDirection) -> [Float] {
    var gain = [Float](repeating: 0, count: points.count)
    let p = direction.cartesian
    var significant = Set<Int>(), panned = Set<Int>()
    func edge(_ a: Int, _ b: Int) -> Int { min(a, b) << 16 | max(a, b) }
    var count = 0
    for t in triplets {
      var g = t.inverse * p
      let e = Self.epsilon
      guard g.x >= -e, g.y >= -e, g.z >= -e else { continue }
      g = simd_max(g, SIMD3(repeating: 0))
      let (i, j, k) = t.points
      let strong = (g.x > e ? 1 : 0) + (g.y > e ? 1 : 0) + (g.z > e ? 1 : 0)
      if strong == 2 {
        let s = g.x > e && g.y > e ? edge(i, j) : g.x > e && g.z > e ? edge(i, k) : edge(j, k)
        if panned.contains(s) { continue }
        significant.insert(s)
      }
      let edges = [edge(i, j), edge(i, k), edge(j, k)]
      if edges.contains(where: { significant.contains($0) && panned.contains($0) }) { continue }
      panned.formUnion(edges)
      gain[i] += g.x
      gain[j] += g.y
      gain[k] += g.z
      count += 1
    }
    if count > 1 { for i in gain.indices { gain[i] /= Float(count) } }
    return gain
  }

  /// Hull::Init (6.3.5): every positively oriented triplet within one hemisphere with no other
  /// hull point above its plane.
  private static func hull(_ points: [DtsUhdDirection]) -> [Triplet] {
    let v = points.map(\.cartesian)
    var out: [Triplet] = []
    let n = points.count
    guard n >= 3 else { return out }
    for i in 0..<(n - 2) {
      for j in (i + 1)..<(n - 1) {
        for k in (j + 1)..<n {
          var (a, b, c) = (i, j, k)
          let els = [points[a].elevation, points[b].elevation, points[c].elevation]
          let upper = els.allSatisfy { $0 >= 0 }, lower = els.allSatisfy { $0 <= 0 }
          guard upper || lower else { continue }
          if simd_determinant(simd_float3x3(v[a], v[b], v[c])) < 0 { swap(&a, &c) }
          let m = simd_float3x3(v[a], v[b], v[c])
          guard abs(simd_determinant(m)) > 1e-5 else { continue }
          let inverse = m.inverse
          let equator = els.allSatisfy { $0 == 0 }
          var facet = true
          for l in 0..<n {
            if !equator && upper && points[l].elevation < 0 { continue }
            if !equator && lower && points[l].elevation > 0 { continue }
            let g = inverse * v[l]
            if g.x + g.y + g.z > 1 + epsilon {
              facet = false
              break
            }
          }
          if facet { out.append(Triplet(points: (a, b, c), inverse: inverse)) }
        }
      }
    }
    return out
  }

  private static func to360(_ az: Float) -> Float { az - (az / 360).rounded(.down) * 360 }

  private static func wrap(_ az: Float) -> Float {
    var a = to360(az + 180) - 180
    if a == -180 { a = 180 }
    return a
  }

  /// The largest azimuth gap between equatorial speakers (0…360°), clockwise.
  private static func largestGap(_ speakers: [DtsUhdDirection]) -> (from: Float, to: Float, gap: Float)? {
    let ring = speakers.filter { $0.elevation == 0 }.map { to360($0.azimuth) }.sorted()
    guard let first = ring.first else { return nil }
    let closed = ring + [first + 360]
    var best: (Float, Float, Float)?
    for i in 1..<closed.count {
      let gap = closed[i] - closed[i - 1]
      if best == nil || gap > best!.2 { best = (closed[i - 1], closed[i], gap) }
    }
    return best.map { (from: $0.0, to: $0.1, gap: $0.2) }
  }

  /// GetEquatorialVirtualSpeakers (6.3.3.2): two speakers in an equatorial gap over 180°.
  private static func virtualEquatorial(_ speakers: [DtsUhdDirection]) -> [DtsUhdDirection] {
    guard let gap = largestGap(speakers), gap.gap > 180 else { return [] }
    return [DtsUhdDirection(azimuth: wrap(gap.from + gap.gap / 3), elevation: 0),
            DtsUhdDirection(azimuth: wrap(gap.from + 2 * gap.gap / 3), elevation: 0)]
  }
}

/// EMASmoother (TS 103 584 5.2.4): per-sample exponential smoothing of one gain.
struct DtsUhdSmoother {
  var previous: Float = 0

  /// [count] samples of [source] × the smoothed gain toward [target] added to [destination].
  mutating func apply(target: Float, lambda: Float, source: UnsafePointer<Float>, destination: UnsafeMutablePointer<Float>,
                      count: Int) {
    var g = previous
    if lambda <= 0 {
      g = target
      if g != 0 { for t in 0..<count { destination[t] += g * source[t] } }
    } else {
      let a = 1 - lambda
      for t in 0..<count {
        g += (target - g) * a
        destination[t] += g * source[t]
      }
    }
    previous = g
  }
}

// MARK: - Extended sources (own design; see the file header)

enum DtsUhdSpatial {
  /// Unit-power gains of a 3D source: its spread and distance around the point source panning.
  static func gains(_ panner: DtsUhdPanner, source s: DtsUhdSource, divergence: Bool, speakers: Int,
                    fullBand: [Int]) -> [Float] {
    var power = [Float](repeating: 0, count: speakers)
    let centre = DtsUhdDirection(azimuth: s.azimuth, elevation: s.elevation)
    let directions = spread(centre, s.spread, s.spreadTwo, divergence: divergence)
    for d in directions {
      let g = panner.pan(d)
      for i in 0..<min(g.count, speakers) { power[i] += g[i] * g[i] }
    }
    let total = power.reduce(0, +)
    if total > 0 { for i in power.indices { power[i] /= total } }
    // Distance: radii from radius to the auxiliary radius (a radial spread), power-averaged.
    let r0 = s.radius, r1 = s.auxRadius
    let radii: [Float] = abs(r1 - r0) < 1e-3 ? [r0] : (0..<5).map { r0 + (r1 - r0) * Float($0) / 4 }
    var out = [Float](repeating: 0, count: speakers)
    let even = 1 / Float(max(fullBand.count, 1))
    for r in radii {
      let inside = min(max(r, 0), 1)
      let attenuation = r > 1 ? 1 / (r * r) : 1
      for i in 0..<speakers {
        let uniform: Float = fullBand.contains(i) ? even : 0
        out[i] += attenuation * (inside * power[i] + (1 - inside) * uniform)
      }
    }
    return out.map { ($0 / Float(radii.count)).squareRoot() }
  }

  /// The points standing for a source's extent: [one] × [two] degrees of azimuth and elevation, or
  /// with [divergence] an arc of [one] degrees along the latitude plus a cap of aperture [two].
  static func spread(_ c: DtsUhdDirection, _ one: Float, _ two: Float, divergence: Bool) -> [DtsUhdDirection] {
    guard one > 0 || two > 0 else { return [c] }
    func steps(_ extent: Float) -> Int { max(Int((extent / 5).rounded(.up)), 1) }
    var out: [DtsUhdDirection] = []
    if !divergence {
      let na = one > 0 ? steps(one) : 0, ne = two > 0 ? steps(two) : 0
      for i in 0...na {
        for j in 0...ne {
          let az = na == 0 ? c.azimuth : c.azimuth - one / 2 + one * Float(i) / Float(na)
          let el = ne == 0 ? c.elevation : c.elevation - two / 2 + two * Float(j) / Float(ne)
          out.append(DtsUhdDirection(azimuth: az, elevation: min(max(el, -90), 90)))
        }
      }
      return out
    }
    if one > 0 {
      let n = steps(one)
      for i in 0...n { out.append(DtsUhdDirection(azimuth: c.azimuth - one / 2 + one * Float(i) / Float(n), elevation: c.elevation)) }
    }
    if two > 0 {
      // Rings of the cap around the source direction.
      let axis = c.cartesian
      let helper: SIMD3<Float> = abs(axis.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
      let u = simd_normalize(simd_cross(axis, helper)), v = simd_cross(axis, u)
      let half = min(two / 2, 180) * .pi / 180
      let rings = steps(two / 2)
      out.append(c)
      for r in 1...rings {
        let theta = half * Float(r) / Float(rings)
        let around = max(Int((360 * sin(theta) / 5).rounded(.up)), 4)
        for k in 0..<around {
          let phi = 2 * Float.pi * Float(k) / Float(around)
          let p = cos(theta) * axis + sin(theta) * (cos(phi) * u + sin(phi) * v)
          let el = asin(min(max(p.y, -1), 1)) * 180 / .pi
          let az = atan2(p.x, -p.z) * 180 / .pi
          out.append(DtsUhdDirection(azimuth: az, elevation: el))
        }
      }
    }
    return out.isEmpty ? [c] : out
  }
}

// MARK: - Ambisonic decoder (own design; see the file header)

enum DtsUhdAmbisonics {
  /// Real spherical harmonics, AmbiX (ACN order, SN3D, no Condon-Shortley phase), up to [order],
  /// at a direction in the renderer's coordinates (ambisonic azimuth is positive to the left).
  static func harmonics(order: Int, _ d: DtsUhdDirection) -> [Float] {
    let az = -Double(d.azimuth) * .pi / 180, el = Double(d.elevation) * .pi / 180
    let x = sin(el), c = cos(el)
    var out = [Float](repeating: 0, count: (order + 1) * (order + 1))
    for n in 0...order {
      for m in 0...n {
        // Associated Legendre P_n^m(x) without the Condon-Shortley phase.
        var pmm = 1.0
        if m > 0 { for i in 1...m { pmm *= Double(2 * i - 1) * c } }
        var p = pmm
        if n > m {
          var pm1 = x * Double(2 * m + 1) * pmm
          if n == m + 1 {
            p = pm1
          } else {
            var pm2 = pmm
            for l in (m + 2)...n {
              let pl = (x * Double(2 * l - 1) * pm1 - Double(l + m - 1) * pm2) / Double(l - m)
              pm2 = pm1
              pm1 = pl
            }
            p = pm1
          }
        }
        var ratio = 1.0
        if m > 0 { for k in (n - m + 1)...(n + m) { ratio /= Double(k) } }
        let norm = ((m == 0 ? 1.0 : 2.0) * ratio).squareRoot()
        out[n * n + n + m] = Float(norm * p * cos(Double(m) * az))
        if m > 0 { out[n * n + n - m] = Float(norm * p * sin(Double(m) * az)) }
      }
    }
    return out
  }

  /// A decoder matrix, row-major [speaker][ACN], for [order] onto [panner]'s speakers.
  static func decoder(order: Int, panner: DtsUhdPanner, speakers: Int) -> [Float] {
    let rows = (order + 1) * (order + 1)
    let directions = sphere(240)
    // max-rE order weights.
    let angle = 137.9 / (Double(order) + 1.51) * .pi / 180
    var weights = [Double](repeating: 1, count: order + 1)
    if order >= 1 { weights[1] = cos(angle) }
    if order >= 2 {
      for n in 2...order {
        weights[n] = (Double(2 * n - 1) * cos(angle) * weights[n - 1] - Double(n - 1) * weights[n - 2]) / Double(n)
      }
    }
    var d = [Float](repeating: 0, count: speakers * rows)
    var shs: [[Float]] = []
    for dir in directions {
      let g = panner.pan(dir), y = harmonics(order: order, dir)
      shs.append(y)
      for s in 0..<min(speakers, g.count) where g[s] != 0 {
        for n in 0...order {
          let w = Float(Double(2 * n + 1) * weights[n]) / Float(directions.count)
          for acn in (n * n)..<((n + 1) * (n + 1)) { d[s * rows + acn] += g[s] * w * y[acn] }
        }
      }
    }
    // Unit average power over the sampling directions.
    var power: Float = 0
    for y in shs {
      for s in 0..<speakers {
        var v: Float = 0
        for acn in 0..<rows { v += d[s * rows + acn] * y[acn] }
        power += v * v
      }
    }
    power /= Float(shs.count)
    if power > 0 { let k = 1 / power.squareRoot(); for i in d.indices { d[i] *= k } }
    return d
  }

  /// [count] near-uniform directions (a Fibonacci sphere).
  static func sphere(_ count: Int) -> [DtsUhdDirection] {
    let golden = Float.pi * (3 - Float(5).squareRoot())
    return (0..<count).map { i in
      let y = 1 - 2 * (Float(i) + 0.5) / Float(count)
      let az = (golden * Float(i)).truncatingRemainder(dividingBy: 2 * .pi) * 180 / .pi
      return DtsUhdDirection(azimuth: az > 180 ? az - 360 : az, elevation: asin(y) * 180 / .pi)
    }
  }
}
