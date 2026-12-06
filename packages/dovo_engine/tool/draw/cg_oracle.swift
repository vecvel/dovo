// CoreGraphics as the drawing engine's oracle: renders a scene (the format drawtool reads, see
// core/draw/examples/drawtool.rs) into an 8-bit alpha context and writes it as RGBA PAM (black,
// alpha = coverage). Also times a busy page the way `drawtool bench` draws it.
//
//     swiftc -O cg_oracle.swift -o cg_oracle
//     cg_oracle render <scene.txt> <out.pam>
//     cg_oracle time <scene.txt>     microseconds the scene takes (into 8-bit RGBA)
//     cg_oracle bench
//
// Only ever run beside the engine (tool/draw/oracle.py); never part of the app.

import CoreGraphics
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

func render(_ scenePath: String, _ outPath: String) {
    guard let text = try? String(contentsOfFile: scenePath, encoding: .utf8) else { fail("scene") }
    var ctx: CGContext?
    var width = 0, height = 0
    var ctm = CGAffineTransform.identity
    var path = CGMutablePath()
    var clips = 0
    for raw in text.split(separator: "\n") {
        let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let words = line.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard let op = words.first else { continue }
        let n = words.dropFirst().compactMap { Double($0) }
        func p(_ i: Int) -> CGPoint { CGPoint(x: n[i], y: n[i + 1]) }
        switch op {
        case "size":
            (width, height) = (Int(n[0]), Int(n[1]))
            ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
            guard let c = ctx else { fail("context") }
            // Page coordinates run down from the top, as in the engine.
            c.translateBy(x: 0, y: CGFloat(height))
            c.scaleBy(x: 1, y: -1)
            c.setShouldAntialias(true)
            c.setAllowsAntialiasing(true)
            c.setFillColor(gray: 0, alpha: 1)
            c.setStrokeColor(gray: 0, alpha: 1)
        case "ctm":
            ctm = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
        case "m": path.move(to: p(0), transform: ctm)
        case "l": path.addLine(to: p(0), transform: ctm)
        case "q": path.addQuadCurve(to: p(2), control: p(0), transform: ctm)
        case "c": path.addCurve(to: p(4), control1: p(0), control2: p(2), transform: ctm)
        case "z": path.closeSubpath()
        case "fill":
            guard let c = ctx else { fail("size first") }
            c.addPath(path)
            c.fillPath(using: words[1] == "evenodd" ? .evenOdd : .winding)
            path = CGMutablePath()
        case "stroke":
            guard let c = ctx else { fail("size first") }
            // Stroke in user space: the pen is the user-space pen under the transform. CoreGraphics
            // draws nothing for width 0, so a hairline is its one-pixel pen in device space.
            let hairline = n[0] == 0
            let user = CGMutablePath()
            user.addPath(path, transform: hairline ? .identity : ctm.inverted())
            c.saveGState()
            if !hairline { c.concatenate(ctm) }
            c.setLineWidth(hairline ? 1 : n[0])
            c.setLineCap(words[2] == "round" ? .round : words[2] == "square" ? .square : .butt)
            c.setLineJoin(words[3] == "round" ? .round : words[3] == "bevel" ? .bevel : .miter)
            c.setMiterLimit(n[1])
            if n.count > 3 { c.setLineDash(phase: n[2], lengths: n[3...].map { CGFloat($0) }) }
            c.addPath(user)
            c.strokePath()
            c.restoreGState()
            path = CGMutablePath()
        case "clip":
            guard let c = ctx else { fail("size first") }
            c.saveGState()
            clips += 1
            c.addPath(path)
            c.clip(using: words[1] == "evenodd" ? .evenOdd : .winding)
            path = CGMutablePath()
        case "unclip":
            if clips > 0 {
                ctx?.restoreGState()
                clips -= 1
            }
        default: fail("unknown command \(op)")
        }
    }
    guard let c = ctx, let data = c.data else { fail("size first") }
    let alpha = data.bindMemory(to: UInt8.self, capacity: width * height)
    var out = Data("P7\nWIDTH \(width)\nHEIGHT \(height)\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n".utf8)
    out.reserveCapacity(out.count + width * height * 4)
    for i in 0..<(width * height) {
        out.append(contentsOf: [0, 0, 0, alpha[i]])
    }
    do { try out.write(to: URL(fileURLWithPath: outPath)) } catch { fail("write") }
}

// The same deterministic page as `drawtool bench`.
struct Lcg {
    var s: UInt64
    mutating func next() -> Double {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return Double(s >> 11) / Double(UInt64(1) << 53)
    }
}

func bench() {
    let (w, h) = (1240, 1754)
    var g = Lcg(s: 7)
    struct Op { var kind: Int; var path: CGPath; var t: CGAffineTransform; var width: Double; var cap: CGLineCap; var join: CGLineJoin; var dash: Bool; var colour: [Double] }
    var ops: [Op] = []
    for i in 0..<7200 {
        let (x, y) = (g.next() * Double(w), g.next() * Double(h))
        let s = 4 + g.next() * 60
        let p = CGMutablePath()
        p.move(to: CGPoint(x: x, y: y))
        for _ in 0..<(3 + Int(g.next() * 6)) {
            let (a, b) = (x + (g.next() - 0.5) * s, y + (g.next() - 0.5) * s)
            if g.next() < 0.5 {
                let c1 = CGPoint(x: x + (g.next() - 0.5) * s, y: y + (g.next() - 0.5) * s)
                let c2 = CGPoint(x: a + (g.next() - 0.5) * s, y: b)
                p.addCurve(to: CGPoint(x: a, y: b), control1: c1, control2: c2)
            } else {
                p.addLine(to: CGPoint(x: a, y: b))
            }
        }
        p.closeSubpath()
        let t = CGAffineTransform(rotationAngle: g.next() * 0.02)
        let colour = [g.next(), g.next(), g.next(), 0.5 + 0.5 * g.next()]
        let kind = i % 36 == 35 ? 2 : (i % 12 < 5 ? 1 : 0)
        ops.append(Op(kind: kind, path: p, t: t, width: [0, 0.5, 1, 2.5, 6][i % 5], cap: [.butt, .round, .square][i % 3],
                      join: [.miter, .round, .bevel][(i / 3) % 3], dash: i % 7 == 0, colour: colour))
    }
    let space = CGColorSpaceCreateDeviceRGB()
    var best = Double.infinity
    for _ in 0..<5 {
        let start = Date()
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("context") }
        c.translateBy(x: 0, y: CGFloat(h))
        c.scaleBy(x: 1, y: -1)
        c.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        var clips = 0
        for op in ops {
            switch op.kind {
            case 0:
                c.saveGState(); c.concatenate(op.t)
                c.setFillColor(red: op.colour[0], green: op.colour[1], blue: op.colour[2], alpha: op.colour[3])
                c.addPath(op.path); c.fillPath()
                c.restoreGState()
            case 1:
                c.saveGState(); c.concatenate(op.t)
                c.setStrokeColor(red: op.colour[0], green: op.colour[1], blue: op.colour[2], alpha: op.colour[3])
                c.setLineWidth(op.width); c.setLineCap(op.cap); c.setLineJoin(op.join)
                if op.dash { c.setLineDash(phase: 1, lengths: [3, 2]) }
                c.addPath(op.path); c.strokePath()
                c.restoreGState()
            default:
                if clips == 4 {
                    for _ in 0..<4 { c.restoreGState() }
                    clips = 0
                }
                let b = op.path.boundingBox
                c.saveGState()
                c.concatenate(op.t)
                c.clip(to: CGRect(x: b.minX - 200, y: b.minY - 300, width: 600, height: 700))
                c.concatenate(op.t.inverted())
                clips += 1
            }
        }
        _ = c.makeImage()
        best = min(best, Date().timeIntervalSince(start))
    }
    print(String(format: "CoreGraphics, whole page: best of 5 %.1f ms", best * 1e3))
}

// A scene parsed once into steps, for timing: the page size and what each step draws.
func steps(_ scenePath: String) -> (Int, Int, [(CGContext) -> Void]) {
    guard let text = try? String(contentsOfFile: scenePath, encoding: .utf8) else { fail("scene") }
    var size: (Int, Int)?
    var ctm = CGAffineTransform.identity
    var path = CGMutablePath()
    var out: [(CGContext) -> Void] = []
    for raw in text.split(separator: "\n") {
        let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let words = line.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard let op = words.first else { continue }
        let n = words.dropFirst().compactMap { Double($0) }
        func p(_ i: Int) -> CGPoint { CGPoint(x: n[i], y: n[i + 1]) }
        switch op {
        case "size": size = (Int(n[0]), Int(n[1]))
        case "ctm": ctm = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
        case "m": path.move(to: p(0), transform: ctm)
        case "l": path.addLine(to: p(0), transform: ctm)
        case "q": path.addQuadCurve(to: p(2), control: p(0), transform: ctm)
        case "c": path.addCurve(to: p(4), control1: p(0), control2: p(2), transform: ctm)
        case "z": path.closeSubpath()
        case "fill":
            let (shape, rule) = (path.copy()!, words[1] == "evenodd" ? CGPathFillRule.evenOdd : .winding)
            out.append { c in c.addPath(shape); c.fillPath(using: rule) }
            path = CGMutablePath()
        case "stroke":
            let hairline = n[0] == 0
            let user = CGMutablePath()
            user.addPath(path, transform: hairline ? .identity : ctm.inverted())
            let (t, width, miter) = (ctm, hairline ? 1 : n[0], n[1])
            let cap: CGLineCap = words[2] == "round" ? .round : words[2] == "square" ? .square : .butt
            let join: CGLineJoin = words[3] == "round" ? .round : words[3] == "bevel" ? .bevel : .miter
            let dash = n.count > 3 ? (n[2], n[3...].map { CGFloat($0) }) : nil
            out.append { c in
                c.saveGState()
                if !hairline { c.concatenate(t) }
                c.setLineWidth(width); c.setLineCap(cap); c.setLineJoin(join); c.setMiterLimit(miter)
                if let d = dash { c.setLineDash(phase: d.0, lengths: d.1) }
                c.addPath(user); c.strokePath()
                c.restoreGState()
            }
            path = CGMutablePath()
        case "clip":
            let (shape, rule) = (path.copy()!, words[1] == "evenodd" ? CGPathFillRule.evenOdd : .winding)
            out.append { c in c.saveGState(); c.addPath(shape); c.clip(using: rule) }
            path = CGMutablePath()
        case "unclip": out.append { c in c.restoreGState() }
        default: fail("unknown command \(op)")
        }
    }
    guard let (w, h) = size else { fail("size first") }
    return (w, h, out)
}

// Microseconds a scene takes drawn in black into a cleared 8-bit premultiplied RGBA context, the
// best of 5 rounds.
func time(_ scenePath: String) {
    let (w, h, draw) = steps(scenePath)
    guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("context") }
    c.translateBy(x: 0, y: CGFloat(h))
    c.scaleBy(x: 1, y: -1)
    c.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
    c.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 1)
    let rounds = 2000
    var best = Double.infinity
    for _ in 0..<5 {
        let start = Date()
        for _ in 0..<rounds {
            c.clear(CGRect(x: 0, y: 0, width: w, height: h))
            c.saveGState()
            for step in draw { step(c) }
            c.restoreGState()
            c.flush()
        }
        best = min(best, Date().timeIntervalSince(start) / Double(rounds))
    }
    print(String(format: "%.2f", best * 1e6))
}

let args = CommandLine.arguments
switch (args.count, args.count > 1 ? args[1] : "") {
case (4, "render"): render(args[2], args[3])
case (2, "bench"): bench()
case (3, "time"): time(args[2])
default: fail("usage: cg_oracle render <scene.txt> <out.pam> | cg_oracle time <scene.txt> | cg_oracle bench")
}
