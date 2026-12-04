# The CocoaPods spec of Dovo's own media engine (module DovoMediaEngine, iOS 15.0): container
# readers, video and audio decoders, subtitles, HLS packaging for AirPlay and browsers, Share on
# Wi-Fi and the native player, all our own code over Apple's system frameworks. The Flutter plugin
# dovo_playback depends on it; the app's Podfile brings it in by path.
#
# core/ is the engine core in Rust (readers moving there from apple/ area by area), with the SIMD
# kernels of kernels/ (C with NEON intrinsics) built into the same library: core/build-apple.sh makes
# Frameworks/DovoCore.xcframework, which this pod links; `pod install` builds it when it is missing or
# older than the core's sources, and run the script yourself after changing them. The core's C
# interface (core/include/dovo_core.h) and the kernels' headers reach the Swift sources through the
# pod's umbrella header. apple/ is the Swift layer, grouped by
# domain: Common/ (byte sources, bit readers, the reader API), Containers/ (and Containers/Disc/),
# Video/<codec>/, Audio/<codec>/, Subtitles/, Streaming/, Share/ and Player/ (the native player, its
# AirPlay cast and the plain values a host converts its messages to). apple/Render/ is the render
# layer (composition, compositor and Core Image kernels, preview, export, media jobs): it builds in
# the dovo_render plugin's module, not in this pod, while it still speaks that plugin's Pigeon
# messages and Flutter's texture and messenger types. android/ is the Kotlin render layer, built by
# dovo_render's Gradle module for the same reason. tool/native_codecs/ is the harness that builds the
# same sources for macOS (selfcheck, fuzz, corpus, regressions).
Pod::Spec.new do |s|
  s.name             = 'DovoMediaEngine'
  s.version          = '1.2.0'
  s.summary          = 'Dovo media engine: readers, decoders, subtitles, streaming and the native player.'
  s.description      = 'Dovo media engine: our own container readers, video and audio decoders, subtitles, HLS packaging, Share on Wi-Fi and the native player.'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'apple/**/*.swift', 'kernels/*.h', 'core/include/*.h'
  s.exclude_files    = 'apple/Render/**/*'
  s.public_header_files = 'kernels/*.h', 'core/include/*.h'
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
  s.frameworks       = 'AVFoundation', 'AVKit', 'CoreMedia', 'CoreVideo', 'VideoToolbox', 'AudioToolbox', 'Network', 'UIKit'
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
  # Privacy manifest (no tracking, no collected data, no required-reason API) in its own bundle.
  s.resource_bundles = {
    'dovo_media_engine_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
  }
end
