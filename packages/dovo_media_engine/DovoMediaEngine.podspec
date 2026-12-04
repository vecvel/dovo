# The CocoaPods spec of Dovo's own media engine (module DovoMediaEngine, iOS 15.0): container
# readers, video and audio decoders, subtitles, HLS packaging for AirPlay and browsers, Share on
# Wi-Fi, the native player and the render layer, all our own code over Apple's system frameworks. The
# Flutter plugins dovo_playback and dovo_render depend on it.
#
# core/ is the engine core in Rust (readers moving there from apple/ area by area), with the SIMD
# kernels of kernels/ (C with NEON intrinsics) built into the same library: core/build-apple.sh makes
# Frameworks/DovoCore.xcframework, which this pod links; `pod install` builds it when it is missing or
# older than the core's sources, and run the script yourself after changing them. The core's C
# interface (core/include/dovo_core.h) and the kernels' headers reach the Swift sources through the
# pod's umbrella header. apple/ is the Swift layer, grouped by
# domain: Common/ (byte sources, bit readers, the reader API), Containers/ (and Containers/Disc/),
# Video/<codec>/, Audio/<codec>/, Subtitles/, Streaming/, Share/, Player/ (the native player, its
# AirPlay cast and the plain values a host converts its messages to) and Render/ (the render layer:
# composition, compositor and Core Image kernels, preview, export, media jobs, platform services,
# with its own plain request, reply and event values and small seams for the host's textures, views
# and event sink; the dovo_render plugin is its Flutter glue). The kernels ship prebuilt
# (Render/Compositor/Prebuilt/, built from Render/Compositor/Shaders/ by build_kernels.sh) in the
# `DovoRenderKernels` resource bundle; Info.plist keys (UIBackgroundModes,
# BGTaskSchedulerPermittedIdentifiers) and the GPU entitlement of background export are app-side.
# android/ is the Kotlin render layer, the Gradle module
# :dovo_media_engine. tool/native_codecs/ is the harness that builds the same sources for macOS
# (selfcheck, fuzz, corpus, regressions).
Pod::Spec.new do |s|
  s.name             = 'DovoMediaEngine'
  s.version          = '1.2.0'
  s.summary          = 'Dovo media engine: readers, decoders, subtitles, streaming, the native player and rendering.'
  s.description      = 'Dovo media engine: our own container readers, video and audio decoders, subtitles, HLS packaging, Share on Wi-Fi, the native player and the render layer (preview, compositing, export).'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  # The kernels' headers one by one (the umbrella header imports each): kernels/base/dovo_simd.h,
  # which gathers them for the SwiftPM module and the harness, includes them from ../av, a path the
  # pod's flattened headers don't keep.
  s.source_files     = 'apple/**/*.swift', 'kernels/av/*.h', 'kernels/base/dovo_crc32.h', 'core/include/*.h'
  s.public_header_files = 'kernels/av/*.h', 'kernels/base/dovo_crc32.h', 'core/include/*.h'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  # Linked statically into the app with the player (one binary, dead-stripped across both): two
  # dynamic frameworks cost about 0.4 MB more.
  s.static_framework = true
  # The engine core (and the kernels in it), built for iOS devices, the simulator and macOS.
  core = 'Frameworks/DovoCore.xcframework'
  unless system(File.join(__dir__, 'core', 'build-apple.sh'), '--if-stale')
    raise 'DovoMediaEngine: building the engine core failed (core/build-apple.sh; needs rustup with the Apple targets)'
  end
  # AV1 in software for devices without hardware AV1, when built into Frameworks/ (git-ignored);
  # without it AV1 plays only where the hardware decodes it.
  dav1d = 'Frameworks/Dav1d.xcframework'
  s.vendored_frameworks = [core] + (File.exist?(File.join(__dir__, dav1d)) ? [dav1d] : [])
  s.frameworks       = 'AVFoundation', 'AVKit', 'CoreImage', 'CoreMedia', 'CoreVideo', 'MediaToolbox', 'Metal',
                       'VideoToolbox', 'AudioToolbox', 'Network', 'UIKit'
  # BGContinuedProcessingTask (background export) is iOS 26.
  s.weak_frameworks  = 'BackgroundTasks'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    # Any API newer than iOS 15.0 must sit behind @available / #available.
    'OTHER_CFLAGS' => '$(inherited) -Werror=unguarded-availability-new',
    # The software decoders' hot loops read and write class state from threads whose work never
    # overlaps by construction; optimized builds skip the runtime exclusivity checks (debug builds
    # keep them).
    'OTHER_SWIFT_FLAGS[config=Release]' => '$(inherited) -enforce-exclusivity=unchecked',
    'OTHER_SWIFT_FLAGS[config=Profile]' => '$(inherited) -enforce-exclusivity=unchecked',
  }
  # Privacy manifest (no tracking, no collected data; the render layer's required-reason APIs) in
  # its own bundle, and the render layer's prebuilt Core Image kernels, found by Kernels.swift.
  s.resource_bundles = {
    'dovo_media_engine_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
    'DovoRenderKernels' => ['apple/Render/Compositor/Prebuilt/*.metallib'],
  }
end
