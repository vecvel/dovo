# OWNER: HOM-02
#
# The CocoaPods spec of dovo_library (ARCH v1.2 §4.3, §8): one pod for iOS and macOS (shared
# darwin/ sources), at the app's deployment targets (iOS 15.0, macOS 10.15). Classes/Glue/ holds
# the generated Pigeon Swift (LibraryApi.g.swift) and the plugin glue; each native capability lives
# in its own Classes/<Capability>/ directory. Classes/Downloads/ is the iOS-only link download
# (URLSession background session, NWPathMonitor; LNK-02). XCTests are in Tests/<Capability>/ and
# run through their run_xctests.sh (no app host needed); they are not part of the pod. System
# frameworks only; only Classes/Downloads/ opens connections (rules 21 and D).
Pod::Spec.new do |s|
  s.name             = 'dovo_library'
  s.version          = '1.2.0'
  s.summary          = 'Dovo library plugin (photo library, pickers, save out, share, open in, Quick Look, thumbnails, inbox, link downloads).'
  s.description      = 'Dovo library plugin (photo library, pickers, save out, share, open in, Quick Look, thumbnails, inbox, link downloads).'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift'
  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'
  s.ios.deployment_target = '15.0'
  s.osx.deployment_target = '10.15'
  s.frameworks       = 'Photos', 'ImageIO', 'PDFKit', 'Vision'
  s.ios.frameworks   = 'PhotosUI', 'UIKit', 'Network'
  s.osx.frameworks   = 'Cocoa'
  s.weak_frameworks  = 'UniformTypeIdentifiers'
  s.ios.weak_frameworks = 'VisionKit'
  s.swift_version    = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  # Required-reason API declaration (file timestamps, C617.1) in its own resource bundle (FIX-S2R-1).
  s.resource_bundles = {
    'dovo_library_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
  }
end
