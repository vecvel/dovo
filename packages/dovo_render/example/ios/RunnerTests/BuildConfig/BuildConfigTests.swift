// OWNER: ENG-06
//
// Regression tests for the iOS build configuration of the render layer (DovoMediaEngine's
// Package.swift and podspec, dovo_render's), ported from the IOS-01 spike's linkage and kernel checks
// (docs/editor/spikes/IOS-01.md §2.1, §3; V-N9):
//
// - the prebuilt Core Image kernels ship with the engine (SwiftPM: the DovoMediaEngine module
//   bundle's Prebuilt/; CocoaPods: the `DovoRenderKernels` resource bundle), and only them;
// - every ARCH §13.2 kernel loads with CIKernel(functionName:fromMetalLibraryData:);
// - the engine's privacy manifest declares the render layer's required-reason APIs, and the plugin
//   ships its own;
// - the host is built for the iOS 15.0 floor (D-29, D-41) and the frameworks the engine needs resolve.

import AVFoundation
import BackgroundTasks
import CoreImage
import Metal
import MediaToolbox
import VideoToolbox
import XCTest

@testable import DovoMediaEngine
@testable import dovo_render

final class BuildConfigTests: XCTestCase {
    /// The kernel names ARCH §13.2 / IOS-09 implement (D-08 order).
    private static let kernelNames = [
        "dv_look", "dv_blur_h", "dv_blur_v", "dv_sharpen", "dv_vignette_mask", "dv_cmask", "dv_reveal", "dv_matte",
    ]

    private var pluginBundle: Bundle { Bundle(for: DovoRenderPlugin.self) }

    /// The folder holding the kernels (the module bundle's Prebuilt/ or the kernel resource bundle).
    private func kernelDirectory() throws -> URL { try Kernels.metallibURL().deletingLastPathComponent() }

    /// The resource bundles inside the app (and inside the plugin bundle, for dynamic frameworks).
    private func resourceBundles() -> [URL] {
        var urls: [URL] = []
        for host in [Bundle.main, pluginBundle] {
            urls += host.urls(forResourcesWithExtension: "bundle", subdirectory: nil) ?? []
        }
        return urls
    }

    func testOnlyMetallibsShipInTheKernelFolder() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: try kernelDirectory().path)
        let payload = files.filter { $0 != "Info.plist" && $0 != "_CodeSignature" }
        XCTAssertFalse(payload.isEmpty)
        for name in payload {
            XCTAssertTrue(name.hasSuffix(".metallib"), "unexpected file next to the kernels: \(name)")
            XCTAssertTrue(name.hasPrefix("dv_kernels."), "unexpected metallib name: \(name)")
        }
    }

    func testPrivacyManifestsShip() throws {
        let manifests = resourceBundles().compactMap { Bundle(url: $0)?.url(forResource: "PrivacyInfo", withExtension: "xcprivacy") }
        let engine = try XCTUnwrap(
            manifests.first { $0.path.contains("DovoMediaEngine") || $0.path.contains("dovo_media_engine") },
            "the engine's privacy manifest is missing")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: engine))
        let types = (plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]] ?? []).compactMap { $0["NSPrivacyAccessedAPIType"] as? String }
        XCTAssertEqual(
            Set(types),
            ["NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace", "NSPrivacyAccessedAPICategorySystemBootTime"])
        XCTAssertNotNil(manifests.first { $0.path.contains("dovo_render") }, "the plugin's privacy manifest is missing")
    }

    func testEveryKernelLoads() throws {
        let data = try Data(contentsOf: try Kernels.metallibURL())
        XCTAssertFalse(data.isEmpty)
        for kernel in Self.kernelNames {
            XCTAssertNoThrow(try CIKernel(functionName: kernel, fromMetalLibraryData: data), kernel)
        }
    }

    func testHostIsBuiltForTheIOS15Floor() throws {
        let minimum = try XCTUnwrap(pluginBundle.object(forInfoDictionaryKey: "MinimumOSVersion") as? String)
        XCTAssertEqual(minimum, "15.0")
    }

    func testEngineFrameworksResolve() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "the editor requires a Metal device (ARCH §3.1)")
        let context = CIContext(mtlDevice: device, options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        XCTAssertNotNil(context)
        XCTAssertNotNil(NSClassFromString("AVAssetReader"))
        XCTAssertNotNil(NSClassFromString("AVPlayerItemVideoOutput"))
        XCTAssertNotNil(NSClassFromString("BGTaskScheduler"), "BackgroundTasks is weak-linked but present on iOS 15+")
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 64, height: 64, codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        XCTAssertEqual(status, noErr, "VideoToolbox linked and an H.264 encoder is available")
        if let session { VTCompressionSessionInvalidate(session) }
        let tapCreate: Any = MTAudioProcessingTapCreate
        XCTAssertNotNil(tapCreate, "MediaToolbox linked (IOS-18 GainTap)")
    }
}
