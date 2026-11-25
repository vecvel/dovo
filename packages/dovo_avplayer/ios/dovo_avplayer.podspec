# OWNER: HYB-01
#
# The CocoaPods spec of dovo_avplayer (docs/v1.2/player/HYBRID_PLAYER.md): Apple's AVPlayer behind
# the hybrid player, with Picture in Picture and AirPlay, at the app's deployment target (iOS 15.0).
# Classes/Glue/ holds the generated Pigeon Swift (AvPlayerApi.g.swift) and the plugin class,
# Classes/Player/ the native players, Classes/Native/ the native engine (own container readers), Classes/Views/ the two platform views. System frameworks only.
Pod::Spec.new do |s|
  s.name             = 'dovo_avplayer'
  s.version          = '1.2.0'
  s.summary          = 'Dovo AVPlayer plugin (native iOS playback, Picture in Picture, AirPlay).'
  s.description      = 'Dovo AVPlayer plugin: the native iOS playback engine of the hybrid player, with Picture in Picture and AirPlay.'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  # Classes/Native/Simd/ holds the decoders' SIMD kernels (C with NEON intrinsics); their headers
  # reach the Swift sources through the pod's umbrella header.
  s.source_files     = 'Classes/**/*.{swift,h,c}'
  s.public_header_files = 'Classes/Native/Simd/*.h'
  # Generated step lists the kernels #include.
  s.preserve_paths   = 'Classes/Native/Simd/*.inc'
  s.dependency 'Flutter'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  # AV1 in software for devices without hardware AV1: built by tool/build_dav1d_xcframework.sh
  # (git-ignored). Without it the app still builds; AV1 then plays only where the hardware decodes.
  dav1d = 'Frameworks/Dav1d.xcframework'
  s.vendored_frameworks = dav1d if File.exist?(File.join(__dir__, dav1d))
  s.frameworks       = 'AVFoundation', 'AVKit', 'MediaPlayer', 'CoreMedia', 'VideoToolbox', 'AudioToolbox', 'Network'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    # Any API newer than iOS 15.0 must sit behind @available / #available.
    'OTHER_CFLAGS' => '$(inherited) -Werror=unguarded-availability-new',
    # The software video decoders' hot loops read and write class state from threads whose work
    # never overlaps by construction; optimized builds skip the runtime exclusivity checks
    # (debug builds keep them).
    'OTHER_SWIFT_FLAGS[config=Release]' => '$(inherited) -enforce-exclusivity=unchecked',
    'OTHER_SWIFT_FLAGS[config=Profile]' => '$(inherited) -enforce-exclusivity=unchecked',
  }
  # Privacy manifest (no tracking, no collected data, no required-reason API) in its own bundle.
  s.resource_bundles = {
    'dovo_avplayer_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
  }
end
