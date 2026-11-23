# danaview_secure_keys example

Test host of the `danaview_secure_keys` plugin (AIS-11). Not shipped.

- `lib/main.dart`: one button that saves, reads, lists and deletes a throwaway key through the
  plugin and shows the outcome.
- `integration_test/round_trip_test.dart`: the same round trip from Dart through Pigeon to the
  Keychain, run on the iOS simulator:
  `flutter test integration_test/round_trip_test.dart -d <simulator id>`.
- `ios/RunnerTests/RunnerTests.swift`: XCTests of the Keychain store (round trip, accessibility
  `WhenUnlockedThisDeviceOnly`, not synchronizable, last4 rule, host API error codes), run with
  `../tool/run_ios_tests.sh <simulator id>`.
