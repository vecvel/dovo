# OWNER: ENG-06
#
# The CocoaPods spec of the dovo_render plugin (ENGINE_TODO §7.2 step 7): the iOS side of the render
# API, at the app's deployment target (iOS 15.0). Classes/Glue/ holds the plugin class, the generated
# Pigeon Swift (EngineApi.g.swift) and the host API implementations. The render layer itself
# (composition, compositor, preview, export, media jobs, platform services) is Dovo's media engine
# code in packages/dovo_media_engine/apple/Render/, reached through the dovo_render/DovoMediaEngine
# link; it builds in this module while it still speaks the Pigeon messages and Flutter's texture and
# messenger types. The engine's own pod, DovoMediaEngine, is a dependency like dovo_playback's.
# SwiftPM (dovo_render/Package.swift, the sources linked under dovo_render/Sources/) is the app's
# build; this spec mirrors it.
#
# - Any API newer than iOS 15.0 sits behind @available / #available; OTHER_CFLAGS turns unguarded uses
#   of newer C/ObjC APIs into errors (D-41). BackgroundTasks is weak-linked
#   (BGContinuedProcessingTask is iOS 26).
# - Core Image kernels are PREBUILT `-fcikernel` metallibs, one per SDK, built from
#   apple/Render/Compositor/Shaders/DovoKernels.metal by Shaders/build_kernels.sh (Xcode 26 ships no
#   Metal toolchain, so the app build never compiles .metal files). They ship in the
#   `DovoRenderKernels` resource bundle (SwiftPM: the module bundle's Prebuilt/), found by
#   Kernels.swift with Bundle(for:) / Bundle.module, never Bundle.main alone.
# - The privacy manifest ships in its own resource bundle (ARCH §20.4). Info.plist keys
#   (UIBackgroundModes, BGTaskSchedulerPermittedIdentifiers) and the GPU entitlement are app-side.
Pod::Spec.new do |s|
  s.name             = 'dovo_render'
  s.version          = '1.1.0'
  s.summary          = 'Dovo render API for iOS: the bridge to the media engine render layer.'
  s.description      = 'Dovo render API for iOS: preview, export and media services of the media engine render layer (AVFoundation and Core Image on Metal).'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift', 'dovo_render/DovoMediaEngine/apple/Render/**/*.swift'
  s.dependency 'Flutter'
  s.dependency 'DovoMediaEngine'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  s.frameworks       = 'AVFoundation', 'CoreImage', 'CoreMedia', 'CoreVideo', 'Metal',
                       'MediaToolbox', 'VideoToolbox'
  s.weak_frameworks  = 'BackgroundTasks'
  s.resource_bundles = {
    'dovo_render_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
    'DovoRenderKernels' => ['dovo_render/Sources/dovo_render/Prebuilt/*.metallib'],
  }
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    'OTHER_CFLAGS' => '$(inherited) -Werror=unguarded-availability-new',
  }
end
