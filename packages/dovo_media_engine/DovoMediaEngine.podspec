# The CocoaPods spec of Dovo's own media engine (module DovoMediaEngine, iOS 15.0): container
# readers, video and audio decoders, subtitles, HLS packaging for AirPlay and browsers, Share on
# Wi-Fi and the native player, all our own code over Apple's system frameworks. The Flutter plugin
# dovo_player depends on it; the app's Podfile brings it in by path.
#
# kernels/ holds the SIMD kernels (C with NEON intrinsics), shared by every platform; their headers
# reach the Swift sources through the pod's umbrella header. apple/ is the Swift layer, grouped by
# domain: Common/ (byte sources, bit readers, the reader API), Containers/ (and Containers/Disc/),
# Video/<codec>/, Audio/<codec>/, Subtitles/, Streaming/, Share/ and Player/ (the native player, its
# AirPlay cast and the plain values a host converts its messages to). tool/native_codecs/ is the
# harness that builds the same sources for macOS (selfcheck, fuzz, corpus, regressions).
Pod::Spec.new do |s|
  s.name             = 'DovoMediaEngine'
  s.version          = '1.2.0'
  s.summary          = 'Dovo media engine: readers, decoders, subtitles, streaming and the native player.'
  s.description      = 'Dovo media engine: our own container readers, video and audio decoders, subtitles, HLS packaging, Share on Wi-Fi and the native player.'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'apple/**/*.swift', 'kernels/*.{h,c}'
  s.public_header_files = 'kernels/*.h'
  # Generated step lists the kernels #include.
  s.preserve_paths   = 'kernels/*.inc'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  # Linked statically into the app with the player (one binary, dead-stripped across both): two
  # dynamic frameworks cost about 0.4 MB more.
  s.static_framework = true
  # AV1 in software for devices without hardware AV1, when built into Frameworks/ (git-ignored);
  # without it AV1 plays only where the hardware decodes it.
  dav1d = 'Frameworks/Dav1d.xcframework'
  s.vendored_frameworks = dav1d if File.exist?(File.join(__dir__, dav1d))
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
