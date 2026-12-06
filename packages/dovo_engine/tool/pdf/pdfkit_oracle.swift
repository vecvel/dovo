// Reference page model and timings for the PDF object layer, from PDFKit (an oracle on the Mac,
// never product code).
//
//     swiftc -O -o pdfkit_oracle pdfkit_oracle.swift
//     pdfkit_oracle pages <in.tsv> <out.tsv>
//     pdfkit_oracle bench <first|walk|all|text> <file> [password]
//     pdfkit_oracle text <in.tsv> <out-dir>
//
// `pages` reads `key <tab> file <tab> password` lines (the `oracle-in.tsv` that `pdfcheck scan`
// writes) and prints, a line per file:
//     key <tab> ok <tab> pages <tab> x0,y0,x1,y1;cx0,cy0,cx1,cy1;rotation <tab> ...   (media box, crop box)
//     key <tab> no-open | locked | password-rejected
// `core/pdf/examples/pdfcheck.rs compare` reads it.
//
// `bench` times one stage, as `pdfcheck bench` does: `first` opens the file and reads the first
// page's box, `walk` every page's box and rotation, `all` also visits every object reachable from
// the catalog. Prints `stage <tab> file <tab> ms <tab> pages`; run it under `/usr/bin/time -l`
// for peak memory. `text` reads every page's text.
//
// `text` reads `n <tab> file <tab> password` lines (the `oracle-in.tsv` that `pdfcheck text`
// writes) and writes <out-dir>/kit/<n>.txt, every page's text separated by form feeds, and
// <out-dir>/kit-text.tsv (appended to): `n <tab> ok <tab> pages <tab> ms` (opening and every
// page's text).

import CoreGraphics
import Foundation
import PDFKit

func fail(_ s: String) -> Never {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    exit(1)
}

func box(_ r: CGRect) -> String {
    String(format: "%.2f,%.2f,%.2f,%.2f", r.minX, r.minY, r.maxX, r.maxY)
}

func open(_ path: String, _ password: String) -> (PDFDocument?, String) {
    guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { return (nil, "no-open") }
    if doc.isLocked {
        if password.isEmpty { return (nil, "locked") }
        if !doc.unlock(withPassword: password) { return (nil, "password-rejected") }
    }
    return (doc, "ok")
}

func pages(_ inPath: String, _ outPath: String) {
    guard let input = try? String(contentsOfFile: inPath, encoding: .utf8) else { fail("can't read \(inPath)") }
    FileManager.default.createFile(atPath: outPath, contents: nil)
    guard let out = FileHandle(forWritingAtPath: outPath) else { fail("can't write \(outPath)") }
    for line in input.split(separator: "\n", omittingEmptySubsequences: true) {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 2 else { continue }
        var fields = [f[0]]
        autoreleasepool {
            let (doc, status) = open(f[1], f.count > 2 ? f[2] : "")
            fields.append(status)
            guard let doc else { return }
            fields.append(String(doc.pageCount))
            for i in 0..<doc.pageCount {
                guard let p = doc.page(at: i) else {
                    fields.append("missing")
                    continue
                }
                let rotation = ((p.rotation % 360) + 360) % 360
                fields.append("\(box(p.bounds(for: .mediaBox)));\(box(p.bounds(for: .cropBox)));\(rotation)")
            }
        }
        out.write((fields.joined(separator: "\t") + "\n").data(using: .utf8)!)
    }
}

/// Visits every object reachable from `root` once (dictionaries, arrays and streams by identity).
func visitAll(_ root: CGPDFDictionaryRef) -> Int {
    var seen = Set<UnsafeRawPointer>()
    var stack: [CGPDFObjectRef] = []
    var count = 0
    func push(dict: CGPDFDictionaryRef) {
        CGPDFDictionaryApplyBlock(dict, { _, value, _ in
            stack.append(value)
            return true
        }, nil)
    }
    if seen.insert(unsafeBitCast(root, to: UnsafeRawPointer.self)).inserted { push(dict: root) }
    while let o = stack.popLast() {
        count += 1
        switch CGPDFObjectGetType(o) {
        case .dictionary:
            var d: CGPDFDictionaryRef?
            if CGPDFObjectGetValue(o, .dictionary, &d), let d, seen.insert(unsafeBitCast(d, to: UnsafeRawPointer.self)).inserted { push(dict: d) }
        case .stream:
            var s: CGPDFStreamRef?
            if CGPDFObjectGetValue(o, .stream, &s), let s, seen.insert(unsafeBitCast(s, to: UnsafeRawPointer.self)).inserted,
               let d = CGPDFStreamGetDictionary(s) { push(dict: d) }
        case .array:
            var a: CGPDFArrayRef?
            if CGPDFObjectGetValue(o, .array, &a), let a, seen.insert(unsafeBitCast(a, to: UnsafeRawPointer.self)).inserted {
                for i in 0..<CGPDFArrayGetCount(a) {
                    var v: CGPDFObjectRef?
                    if CGPDFArrayGetObject(a, i, &v), let v { stack.append(v) }
                }
            }
        default:
            break
        }
    }
    return count
}

func text(_ inPath: String, _ outDir: String) {
    guard let input = try? String(contentsOfFile: inPath, encoding: .utf8) else { fail("can't read \(inPath)") }
    let dir = outDir + "/kit"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let tsv = outDir + "/kit-text.tsv"
    if !FileManager.default.fileExists(atPath: tsv) { FileManager.default.createFile(atPath: tsv, contents: nil) }
    guard let out = FileHandle(forWritingAtPath: tsv) else { fail("can't write \(tsv)") }
    out.seekToEndOfFile()
    for line in input.split(separator: "\n", omittingEmptySubsequences: true) {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 2 else { continue }
        var fields = [f[0]]
        autoreleasepool {
            let start = DispatchTime.now()
            let (doc, status) = open(f[1], f.count > 2 ? f[2] : "")
            fields.append(status)
            guard let doc else { return }
            var pages: [String] = []
            for i in 0..<doc.pageCount {
                pages.append(doc.page(at: i)?.string ?? "")
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            fields.append(String(doc.pageCount))
            fields.append(String(format: "%.2f", ms))
            FileManager.default.createFile(atPath: "\(dir)/\(f[0]).txt", contents: pages.joined(separator: "\u{0C}").data(using: .utf8))
        }
        out.write((fields.joined(separator: "\t") + "\n").data(using: .utf8)!)
    }
}

func bench(_ stage: String, _ path: String, _ password: String) {
    let start = DispatchTime.now()
    let (doc, status) = open(path, password)
    guard let doc else { fail("\(path): \(status)") }
    var sink = 0.0
    switch stage {
    case "first":
        sink += Double(doc.page(at: 0)?.bounds(for: .mediaBox).width ?? 0)
    default:
        for i in 0..<doc.pageCount {
            if let p = doc.page(at: i) { sink += Double(p.bounds(for: .mediaBox).width) + Double(p.rotation) }
        }
        if stage == "all", let catalog = doc.documentRef?.catalog {
            sink += Double(visitAll(catalog))
        }
        if stage == "text" {
            for i in 0..<doc.pageCount { sink += Double(doc.page(at: i)?.string?.count ?? 0) }
        }
    }
    let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
    print("\(stage)\t\(path)\t\(String(format: "%.2f", ms))\t\(doc.pageCount)")
    if sink.isNaN { print(sink) }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "pages" where args.count == 3: pages(args[1], args[2])
case "bench" where args.count >= 3: bench(args[1], args[2], args.count > 3 ? args[3] : "")
case "text" where args.count == 3: text(args[1], args[2])
default: fail("usage: pdfkit_oracle pages <in.tsv> <out.tsv> | bench <first|walk|all|text> <file> [password] | text <in.tsv> <out-dir>")
}
