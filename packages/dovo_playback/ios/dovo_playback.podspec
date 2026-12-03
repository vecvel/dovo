# OWNER: HYB-01
#
# The CocoaPods spec of dovo_playback (docs/v1.2/player/HYBRID_PLAYER.md): the iOS side of the
# player, at the app's deployment target (iOS 15.0). Classes/Glue/ holds the generated Pigeon Swift
# (AvPlayerApi.g.swift), the plugin class and the conversions between the messages and the engine's
# player values; Classes/Player/ the session (AVPlayer, or the engine's NativePlayer), the can-play
# probe and the Share on Wi-Fi channel; Classes/Views/ the two platform views. Dovo's own media
# engine is its own pod, DovoMediaEngine (packages/dovo_media_engine), which this plugin imports.
Pod::Spec.new do |s|
  s.name             = 'dovo_playback'
  s.version          = '1.2.0'
  s.summary          = 'Dovo player for iOS: AVPlayer and the media engine behind the player screens.'
  s.description      = 'Dovo player for iOS: AVPlayer and Dovo media engine playback, Picture in Picture, AirPlay and Share on Wi-Fi.'
  s.homepage         = 'https://vecvel.com'
  s.license          = { :type => 'Proprietary', :text => 'Copyright Vecvel' }
  s.author           = { 'Vecvel' => 'support@vecvel.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift'
  s.dependency 'Flutter'
  s.dependency 'DovoMediaEngine'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  # Static, like DovoMediaEngine, so both link into the app as one piece.
  s.static_framework = true
  s.frameworks       = 'AVFoundation', 'AVKit', 'MediaPlayer', 'CoreMedia', 'VideoToolbox', 'AudioToolbox', 'Network'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    # Any API newer than iOS 15.0 must sit behind @available / #available.
    'OTHER_CFLAGS' => '$(inherited) -Werror=unguarded-availability-new',
  }
  # Privacy manifest (no tracking, no collected data, no required-reason API) in its own bundle.
  s.resource_bundles = {
    'dovo_player_privacy' => ['Resources/PrivacyInfo.xcprivacy'],
  }
end
