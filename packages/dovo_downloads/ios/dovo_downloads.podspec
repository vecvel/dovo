# OWNER: LNK-02
#
# The CocoaPods spec of dovo_downloads (docs/v1.2/player/LINK_VIDEOS.md): background link
# downloads through a URLSession background session, with a NWPathMonitor mobile-data check, at
# the app's deployment target (iOS 15.0). Classes/Core/ is Flutter-free (Foundation and Network;
# its XCTests run on the simulator through Tests/run_xctests.sh), Classes/Glue/ is the plugin.
# System frameworks only.
Pod::Spec.new do |s|
  s.name             = 'dovo_downloads'
  s.version          = '1.2.0'
  s.summary          = 'Dovo downloads plugin (background link downloads on iOS).'
  s.description      = 'Dovo downloads plugin: saves direct video links in a background URLSession, with progress, cancel and resume data.'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift'
  s.dependency 'Flutter'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  s.frameworks       = 'Foundation', 'Network'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    # Any API newer than iOS 15.0 must sit behind @available / #available.
    'OTHER_CFLAGS' => '$(inherited) -Werror=unguarded-availability-new',
  }
  # Privacy manifest (no tracking, no collected data, no required-reason API) in its own bundle.
  s.resource_bundles = {
    'dovo_downloads_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
  }
end
