Pod::Spec.new do |s|
  s.name             = 'dovo_platform'
  s.version          = '1.0.0'
  s.summary          = 'In-house native window, file dialog, and drag-and-drop platform plugin for Dovo.'
  s.description      = 'In-house native window management, file/folder pickers, and desktop drop target for iOS and macOS.'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'dovo_platform/Sources/dovo_platform/**/*.swift'
  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'
  s.ios.deployment_target = '15.0'
  s.osx.deployment_target = '12.0'
  s.ios.frameworks   = 'UIKit'
  s.osx.frameworks   = 'Cocoa'
  s.weak_frameworks  = 'UniformTypeIdentifiers'
  s.swift_version    = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.resource_bundles = {
    'dovo_platform_privacy' => ['dovo_platform/Sources/dovo_platform/Resources/PrivacyInfo.xcprivacy'],
  }
end
