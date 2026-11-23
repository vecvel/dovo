# OWNER: AIS-11
#
# The CocoaPods spec of danaview_secure_keys (AIS plan D-46): the Keychain key store at the app's
# deployment target (iOS 15.0, D-29). Classes/Glue/ holds the generated Pigeon Swift
# (SecureKeysApi.g.swift), the host API and the plugin class; Classes/Keychain/ the Flutter-free
# store that the example host's RunnerTests drive on the simulator. System frameworks only
# (Security), nothing that opens a socket (rule 21).
Pod::Spec.new do |s|
  s.name             = 'danaview_secure_keys'
  s.version          = '1.2.0'
  s.summary          = 'Danaview secure keys plugin (AI provider keys in the Keychain).'
  s.description      = 'Danaview secure keys plugin: AI provider keys in the iOS Keychain (WhenUnlockedThisDeviceOnly, never synchronised).'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift'
  s.dependency 'Flutter'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  s.frameworks       = 'Security'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    # D-41: any API newer than iOS 15.0 must sit behind @available / __builtin_available.
    'OTHER_CFLAGS' => '$(inherited) -Werror=unguarded-availability-new',
  }
  # Privacy manifest (no tracking, no collected data, no required-reason API) in its own bundle.
  s.resource_bundles = {
    'danaview_secure_keys_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
  }
end
