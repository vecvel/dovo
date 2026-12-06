// Reference dump for the font engine, from CoreText (an oracle on the Mac, never product code).
//
//     swiftc -O -o coretext_oracle coretext_oracle.swift
//     coretext_oracle <font file> <out dump> [--face <PostScript name>] [--axes wght=700,wdth=80]
//                     [--strings <file, one test string per line>] [--max-glyphs N]
//
// Writes, at a size of one unit per font unit (size = unitsPerEm):
//     font <PostScript name> / size <n> / axis <tag> <value>… / end-header
//     cmap <hex scalar> <glyph>          for every character in the font's character set
//     advance <glyph> <advance>          horizontal advances
//     outline <glyph> M x y L x y Q … C … Z   unhinted glyph paths
//     shape <line number> <glyph>@<x>,<y> …    glyph runs of each test string (default features)
//     tables <tags>                      the font's table tags (the checker skips shaping for AAT)
// `core/font/examples/fontcheck.rs compare` reads it.

import CoreText
import Foundation

func fail(_ s: String) -> Never {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { fail("usage: coretext_oracle <font> <out> [--face name] [--axes t=v,…] [--strings file] [--max-glyphs n]") }
let fontPath = args.removeFirst()
let outPath = args.removeFirst()
var face: String? = nil
var axesArg: String? = nil
var stringsPath: String? = nil
var maxGlyphs = 6000
while !args.isEmpty {
    let a = args.removeFirst()
    guard !args.isEmpty else { fail("missing value for \(a)") }
    let v = args.removeFirst()
    switch a {
    case "--face": face = v
    case "--axes": axesArg = v
    case "--strings": stringsPath = v
    case "--max-glyphs": maxGlyphs = Int(v) ?? maxGlyphs
    default: fail("unknown option \(a)")
    }
}

guard let descs = CTFontManagerCreateFontDescriptorsFromURL(URL(fileURLWithPath: fontPath) as CFURL) as? [CTFontDescriptor], !descs.isEmpty else {
    fail("CoreText can't open \(fontPath)")
}
func psName(_ d: CTFontDescriptor) -> String {
    (CTFontDescriptorCopyAttribute(d, kCTFontNameAttribute) as? String) ?? ""
}
var desc = descs[0]
if let f = face {
    guard let d = descs.first(where: { psName($0) == f }) else { fail("no face \(f) in \(fontPath)") }
    desc = d
}

func tagValue(_ s: String) -> Int {
    var v = 0
    for b in s.utf8.prefix(4) { v = (v << 8) | Int(b) }
    for _ in s.utf8.count..<4 { v = (v << 8) | 0x20 }
    return v
}
func tagString(_ v: Int) -> String {
    String(bytes: [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)], encoding: .ascii) ?? "????"
}

// Size one unit per font unit.
let probe = CTFontCreateWithFontDescriptor(desc, 12, nil)
let upem = CGFloat(CTFontGetUnitsPerEm(probe))
var font = CTFontCreateWithFontDescriptor(desc, upem, nil)
// Every axis set explicitly (CoreText otherwise ties optical size to the point size).
if let axes = CTFontCopyVariationAxes(font) as? [[String: Any]], !axes.isEmpty {
    var values: [Int: Double] = [:]
    for a in axes {
        let id = (a[kCTFontVariationAxisIdentifierKey as String] as? NSNumber)?.intValue ?? 0
        values[id] = (a[kCTFontVariationAxisDefaultValueKey as String] as? NSNumber)?.doubleValue ?? 0
    }
    if let s = axesArg {
        for part in s.split(separator: ",") {
            let kv = part.split(separator: "=")
            if kv.count == 2, let v = Double(kv[1]) { values[tagValue(String(kv[0]))] = v }
        }
    }
    let vd = CTFontDescriptorCreateCopyWithAttributes(desc, [kCTFontVariationAttribute: values as NSDictionary] as CFDictionary)
    font = CTFontCreateWithFontDescriptor(vd, upem, nil)
}

var out = ""
out += "font \(CTFontCopyPostScriptName(font) as String)\n"
out += "size \(Int(upem))\n"
if let v = CTFontCopyVariation(font) as? [NSNumber: NSNumber] {
    for (k, val) in v.sorted(by: { $0.key.intValue < $1.key.intValue }) {
        out += "axis \(tagString(k.intValue)) \(val.doubleValue)\n"
    }
}
out += "end-header\n"
// The table list holds the tags themselves, not objects.
if let tables = CTFontCopyAvailableTables(font, []) {
    var tags: [String] = []
    for i in 0..<CFArrayGetCount(tables) {
        let raw = Int(bitPattern: CFArrayGetValueAtIndex(tables, i))
        tags.append(tagString(raw).replacingOccurrences(of: " ", with: "_"))
    }
    out += "tables " + tags.joined(separator: " ") + "\n"
}

// cmap: every character the font maps.
let set = CTFontCopyCharacterSet(font) as CharacterSet
var scalars: [UInt32] = []
for plane in 0..<17 where set.hasMember(inPlane: UInt8(plane)) {
    for v in UInt32(plane << 16)..<UInt32((plane + 1) << 16) {
        if let s = Unicode.Scalar(v), set.contains(s) { scalars.append(v) }
    }
}
for v in scalars {
    var units = Array(String(Unicode.Scalar(v)!).utf16)
    var glyphs = [CGGlyph](repeating: 0, count: units.count)
    CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count)
    out += "cmap \(String(v, radix: 16)) \(glyphs[0])\n"
}

// Advances and outlines, sampled evenly past maxGlyphs.
let count = CTFontGetGlyphCount(font)
let step = max(1, count / maxGlyphs)
for g in stride(from: 0, to: count, by: step) {
    var glyph = CGGlyph(g)
    var adv = CGSize.zero
    CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &adv, 1)
    out += "advance \(g) \(adv.width)\n"
    var line = "outline \(g)"
    if let path = CTFontCreatePathForGlyph(font, glyph, nil) {
        path.applyWithBlock { el in
            let p = el.pointee.points
            switch el.pointee.type {
            case .moveToPoint: line += " M \(p[0].x) \(p[0].y)"
            case .addLineToPoint: line += " L \(p[0].x) \(p[0].y)"
            case .addQuadCurveToPoint: line += " Q \(p[0].x) \(p[0].y) \(p[1].x) \(p[1].y)"
            case .addCurveToPoint: line += " C \(p[0].x) \(p[0].y) \(p[1].x) \(p[1].y) \(p[2].x) \(p[2].y)"
            case .closeSubpath: line += " Z"
            @unknown default: break
            }
        }
    }
    out += line + "\n"
}

// Shaped runs with default features.
if let sp = stringsPath, let text = try? String(contentsOfFile: sp, encoding: .utf8) {
    for (n, s) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where !s.isEmpty {
        let attr = NSAttributedString(string: String(s), attributes: [kCTFontAttributeName as NSAttributedString.Key: font])
        let line = CTLineCreateWithAttributedString(attr)
        var entry = "shape \(n)"
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let k = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: k)
            var pos = [CGPoint](repeating: .zero, count: k)
            CTRunGetGlyphs(run, CFRange(location: 0, length: k), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: k), &pos)
            let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
            // A fallback font's glyphs can't be compared.
            let mine = (CTFontCopyPostScriptName(runFont) as String) == (CTFontCopyPostScriptName(font) as String)
            for i in 0..<k { entry += mine ? " \(glyphs[i])@\(pos[i].x),\(pos[i].y)" : " fallback" }
        }
        entry += " end@\(CTLineGetTypographicBounds(line, nil, nil, nil))"
        out += entry + "\n"
    }
}

do { try out.write(toFile: outPath, atomically: true, encoding: .utf8) } catch { fail("can't write \(outPath)") }
