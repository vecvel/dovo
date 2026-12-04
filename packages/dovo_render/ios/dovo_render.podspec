# OWNER: ENG-06
#
# The CocoaPods spec of the dovo_render plugin (ENGINE_TODO §7.2 step 7): the iOS side of the render
# API, at the app's deployment target (iOS 15.0). Classes/Glue/ holds the plugin class, the generated
# Pigeon Swift (EngineApi.g.swift), the host API implementations, the conversions between the
# messages and the engine's values (EngineMessages.swift) and Flutter's side of the engine's seams
# (FlutterHost.swift: texture registry, event stream, Flutter view, channel errors). The render
# layer itself is Dovo's media engine code (packages/dovo_media_engine/apple/Render/), in the
# DovoMediaEngine pod, which this plugin imports like dovo_playback. SwiftPM (dovo_render/Package.swift,
# the glue linked under dovo_render/Sources/) is the app's build; this spec mirrors it.
Pod::Spec.new do |s|
  s.name             = 'dovo_render'
  s.version          = '1.1.0'
  s.summary          = 'Dovo render API for iOS: the bridge to the media engine render layer.'
  s.description      = 'Dovo render API for iOS: preview, export and media services of the media engine render layer (AVFoundation and Core Image on Metal).'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift'
  s.dependency 'Flutter'
  s.dependency 'DovoMediaEngine'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  # Static, like DovoMediaEngine and dovo_playback, so they link into the app as one piece.
  s.static_framework = true
  s.frameworks       = 'UIKit'
  # Privacy manifest (no tracking, no collected data, no required-reason API) in its own bundle.
  s.resource_bundles = {
    'dovo_render_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
  }
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    'OTHER_CFLAGS' => '$(inherited) -Werror=unguarded-availability-new',
  }
end
