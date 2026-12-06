// CoreGraphics as the drawing engine's oracle and its speed reference: plays the scenes drawtool
// reads (apple/Bench/DrawScene.swift) into an 8-bit premultiplied RGBA page.
//
//     swiftc -O -D DOVO_ENGINE_BENCH cg_oracle.swift ../../apple/Bench/DrawScene.swift -o cg_oracle
//     cg_oracle render <scene.txt> <out.pam>    the page as RGBA PAM
//     cg_oracle time <scene.txt> [rounds]       microseconds the scene takes, the median of 5 runs
//                                               of `rounds` (default 2 000)
//     cg_oracle bench <scene.txt> [repeats]     one JSON line as `drawtool bench` writes it
//
// Only ever run beside the engine (tool/draw/oracle.py); never part of the app.

import CoreGraphics
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

func load(_ path: String) -> DrawScene {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("scene") }
    do {
        return try DrawScene(text: text, directory: URL(fileURLWithPath: path).deletingLastPathComponent())
    } catch {
        fail("\(path): \(error)")
    }
}

func page(_ scene: DrawScene, _ data: UnsafeMutableRawPointer? = nil) -> CGContext {
    guard let c = scene.context(data: data) else { fail("context") }
    return c
}

/// Clears the page and draws the scene.
func draw(_ scene: DrawScene, _ c: CGContext) {
    c.clear(CGRect(x: 0, y: 0, width: scene.width, height: scene.height))
    scene.draw(into: c)
}

func bytes(_ c: CGContext, _ count: Int) -> UnsafeBufferPointer<UInt8> {
    guard let data = c.data else { fail("context") }
    return UnsafeBufferPointer(start: data.bindMemory(to: UInt8.self, capacity: count), count: count)
}

func render(_ scenePath: String, _ outPath: String) {
    let scene = load(scenePath)
    let c = page(scene)
    scene.draw(into: c)
    var out = Data("P7\nWIDTH \(scene.width)\nHEIGHT \(scene.height)\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n".utf8)
    out.append(bytes(c, scene.width * scene.height * 4))
    do { try out.write(to: URL(fileURLWithPath: outPath)) } catch { fail("write") }
}

func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }

func time(_ scenePath: String, _ rounds: Int) {
    let scene = load(scenePath)
    let data = UnsafeMutableRawPointer.allocate(byteCount: scene.width * scene.height * 4, alignment: 64)
    let runs = (0..<5).map { _ in
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<rounds { draw(scene, page(scene, data)) }
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 / Double(rounds)
    }
    print(String(format: "%.2f", median(runs) * 1e6))
}

func bench(_ scenePath: String, _ repeats: Int) {
    let scene = load(scenePath)
    func timed(_ work: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        work()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }
    // A new context each time over the same memory (see DrawScene.context).
    let data = UnsafeMutableRawPointer.allocate(byteCount: scene.width * scene.height * 4, alignment: 64)
    let cold = timed { draw(scene, page(scene, data)) }
    let hash = bytes(page(scene, data), scene.width * scene.height * 4).reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
    let runs = (0..<max(repeats, 1)).map { _ in timed { draw(scene, page(scene, data)) } }
    let list = runs.map { String(format: "%.3f", $0) }.joined(separator: ", ")
    print(String(format: "{\"threads\": 1, \"cold_ms\": %.3f, \"ms\": %.3f, \"runs\": [%@], \"hash\": \"%016llx\"}", cold, median(runs), list, hash))
}

@main
enum Oracle {
    static func main() {
        let args = CommandLine.arguments
        switch (args.count, args.count > 1 ? args[1] : "") {
        case (4, "render"): render(args[2], args[3])
        case (3, "time"), (4, "time"): time(args[2], args.count == 4 ? Int(args[3]) ?? 2000 : 2000)
        case (3, "bench"), (4, "bench"): bench(args[2], args.count == 4 ? Int(args[3]) ?? 3 : 3)
        default: fail("usage: cg_oracle render <scene.txt> <out.pam> | cg_oracle time <scene.txt> [rounds] | cg_oracle bench <scene.txt> [repeats]")
        }
    }
}
