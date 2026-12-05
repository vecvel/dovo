# Store text for Dovo 1.0.0

- App Store listing: `ios/fastlane/metadata` (name, subtitle, promotional text, description, keywords,
  release notes, review notes, categories, copyright). fastlane deliver reads it.
- Web pages for vecvel.com: `privacy.md` (https://vecvel.com/ios/dovo/privacy) and `support.md`
  (https://vecvel.com/ios/dovo/support). The privacy page mirrors the in-app policy
  (`packages/dovo_features/lib/src/more/about/legal_texts.dart`); change both together.
- App Privacy answer: Data Not Collected. Nothing leaves the device except connections the user starts
  (links, speed test, fonts, the speech model), none of which send personal data to vecvel.

The Play listing (`android/fastlane/metadata`) is not updated yet; it follows when the Android release
is prepared.
