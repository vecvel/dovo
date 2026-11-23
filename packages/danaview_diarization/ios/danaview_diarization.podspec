# OWNER: AIS-45
#
# The CocoaPods spec of danaview_diarization (AIS plan D-70c, ARCH v1.2 §7.5): the runtime host API
# (Classes/Glue/: generated Pigeon Swift, host API, plugin class; Classes/Runtime/: the
# Flutter-free symbol probe and device facts the example host's RunnerTests drive) at the app's
# deployment target (iOS 15.0, D-29). Inference is FFI from Dart over the stock sherpa_onnx package
# (owner decision 2026-11-23, option A: +26 MB installed), whose own pod vendors SherpaOnnxC.xcframework;
# this pod adds no binary. System frameworks only, nothing that opens a socket (rules 18, 21).
Pod::Spec.new do |s|
  s.name             = 'danaview_diarization'
  s.version          = '1.2.0'
  s.summary          = 'Danaview on-device speaker diarization (runtime host API).'
  s.description      = 'Danaview on-device speaker diarization: reports whether the linked sherpa-onnx runtime is usable, plus the device facts of the speed gate.'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift'
  s.dependency 'Flutter'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    # D-41: any API newer than iOS 15.0 must sit behind @available / __builtin_available.
    'OTHER_CFLAGS' => '$(inherited) -Werror=unguarded-availability-new',
  }
  # Privacy manifest (no tracking, no collected data, no required-reason API) in its own bundle.
  s.resource_bundles = {
    'danaview_diarization_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
  }
end
