// Reference page model and timings for the PDF object layer, from PDFKit (an oracle on the Mac,
// never product code).
//
//     swiftc -O -o pdfkit_oracle pdfkit_oracle.swift
//     pdfkit_oracle pages <in.tsv> <out.tsv>
//     pdfkit_oracle bench <first|walk|all> <file> [password]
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
// for peak memory.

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
    }
    let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
    print("\(stage)\t\(path)\t\(String(format: "%.2f", ms))\t\(doc.pageCount)")
    if sink.isNaN { print(sink) }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "pages" where args.count == 3: pages(args[1], args[2])
case "bench" where args.count >= 3: bench(args[1], args[2], args.count > 3 ? args[3] : "")
default: fail("usage: pdfkit_oracle pages <in.tsv> <out.tsv> | bench <first|walk|all> <file> [password]")
}
