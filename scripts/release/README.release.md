# Dovo

A private media app for iPhone, iPad and Android: it plays almost any video or audio file,
views and edits photos and documents, and edits video, all on the device.

## Requirements

- Flutter 3.50.1
- Xcode 27 and CocoaPods (iOS)
- Rust (stable) with the `aarch64-apple-ios`, `aarch64-apple-ios-sim` and `x86_64-apple-ios` targets
- CMake 3.28 or newer

## Set up

```sh
flutter pub get
packages/dovo_media_engine/core/build-apple.sh          # the media engine core
packages/dovo_ai/tool/speech/build_ios_xcframework.sh     # on-device speech recognition
```

## Run and test

```sh
flutter run
flutter analyze
flutter test
(cd packages/dovo_media_engine/core && cargo test --release)
```

Each package under `packages/` has its own tests; run `flutter test` inside it.

## Build for iOS

```sh
scripts/build_phone.sh                                   # release build installed on a connected iPhone
(cd ios && fastlane ios ci_release)                     # signed App Store build
```

Releases are built by `.github/workflows/release-ios.yml`: every push to `release` is checked and
built, and a `v*` tag uploads the build to TestFlight and creates a GitHub release.

## Layout

```
lib/          the app shell
packages/     features, the media engine, the editor and shared UI
test/         app tests
ios/ android/ macos/ windows/ linux/   platform projects
scripts/      build and maintenance scripts
```

## License

Proprietary. See [LICENSE](LICENSE).
