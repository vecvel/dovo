# Store text for Dovo 1.0.0

- App Store listing: `ios/fastlane/metadata` (name, subtitle, promotional text, description, keywords,
  release notes, review notes, categories, copyright). fastlane deliver reads it.
- Web pages for vecvel.com: `privacy.md` (https://vecvel.com/ios/dovo/privacy) and `support.md`
  (https://vecvel.com/ios/dovo/support). The privacy page mirrors the in-app policy
  (`packages/dovo_features/lib/src/more/about/legal_texts.dart`); change both together.
- App Privacy answer: Data Not Collected. Nothing leaves the device except connections the user starts
  (links, speed test, fonts, the speech model), none of which send personal data to vecvel.

- Owner's answers (2026-12-05): App Privacy stays Data Not Collected (the M-Lab speed-test fallback
  included); the terms keep "personal and evaluation use"; copyright "2026 Dovo"; age rating answers no
  to unrestricted web access.

The Play listing (`android/fastlane/metadata`) is not updated yet; it follows when the Android release
is prepared, with every feature that exists on Android switched on.
