<div align="center">
  <img src="assets/images/app_icon_512.png" alt="Pulse Studio app icon" width="120" />

  <h1>Pulse Studio</h1>
  <p>A cross-platform Flutter music player for Android, iOS, Windows, and the web.</p>
</div>

## What you can do

- Build a music library with playlists, a queue, and lyrics
- Tune playback with an equalizer and review listening stats
- Import and export Spotify playlists
- Explore radio stations, daily mixes, and new-release radio
- Download music for offline listening and import local music
- Discover devices on your LAN and control playback remotely
- Sign in with email or Google, with biometrics and password recovery
- Sync playlists through account-scoped Firestore; SQLite remains the offline store

## Platform support

| Platform | Playback | Firebase setup | Notes |
| --- | --- | --- | --- |
| Android | Supported | `android/app/google-services.json` for `com.example.music` | Release signing uses `android/key.properties` |
| iOS | Supported | `ios/Runner/GoogleService-Info.plist` for `com.example.music` | Add the plist through Xcode |
| Windows | Supported | Embedded web Firebase options and `google_oauth.local.json` | See [Windows setup](#windows-desktop) |
| Web | Supported | Firebase web config passed with `--dart-define` | Use `scripts/build_web.ps1` |
| macOS / Linux | Local-only | Not wired | Not verified as release targets |

Without platform Firebase configuration, the app uses local-only behavior and playlists stay on that device.

## Get started

### Requirements

- Flutter SDK
- A target device, emulator, or browser supported by Flutter
- For iOS: macOS and Xcode
- For Windows desktop: Windows desktop support and Visual Studio C++ tools

### Clone and install

```bash
git clone https://github.com/Kyurotto/music.git
cd music
flutter pub get
```

### Run the app

See available devices:

```bash
flutter devices
```

Then run on your target:

```bash
flutter run -d android
flutter run -d ios
flutter run -d chrome
flutter run -d windows
```

Replace the device name with the ID shown by `flutter devices` when you have multiple devices connected.

## Firebase configuration

The app targets Firebase project `pulse-music-d8d01`.

### Android

The registered Firebase Android app uses package `com.example.music`, which must match `android/app/google-services.json`. If you change `namespace` or `applicationId` in `android/app/build.gradle.kts`, register the new package in Firebase and replace the JSON file before building. For Google Sign-In, add the debug and release SHA-1 fingerprints to the Firebase Android app.

### iOS

Add the Firebase plist for bundle ID `com.example.music` to `ios/Runner/` through Xcode and include it in Copy Bundle Resources. For Google Sign-In, add its reversed client ID URL scheme to `ios/Runner/Info.plist`. If you change the bundle ID, register a matching Firebase iOS app and replace the plist and URL scheme.

### Web

Set the web Firebase values in PowerShell, then run the build helper:

```powershell
$env:FIREBASE_WEB_API_KEY="..."
$env:FIREBASE_WEB_APP_ID="..."
$env:FIREBASE_WEB_MESSAGING_SENDER_ID="..."
$env:FIREBASE_WEB_PROJECT_ID="..."
powershell -ExecutionPolicy Bypass -File scripts/build_web.ps1
```

### Windows desktop

Create the git-ignored `google_oauth.local.json` using the shape expected by the desktop Google sign-in loader, with your Desktop OAuth client ID and secret. On first Google sign-in, the refresh token is stored with Windows DPAPI and used to restore the Firebase session at startup.

Windows builds link the Firebase C++ SDK. See [`docs/playlist-sync-plan.md`](docs/playlist-sync-plan.md) for toolset and SDK requirements.

### Firestore rules

`firestore.rules` is deny-by-default and owner-scoped. Review and deploy rules through your normal Firebase process:

```bash
firebase deploy --only firestore:rules
```

Read [`docs/FIRESTORE_SAFETY.md`](docs/FIRESTORE_SAFETY.md) and [`docs/playlist-sync-plan.md`](docs/playlist-sync-plan.md) before Firestore work.

## Android release signing

Create an upload keystore and copy the example properties file:

```powershell
keytool -genkeypair -v -keystore android/keystore/upload-keystore.jks `
  -keyalg RSA -keysize 2048 -validity 10000 -alias upload
Copy-Item android/key.properties.example android/key.properties
```

Fill in the real passwords in `android/key.properties`, then build the release bundle:

```bash
flutter build appbundle --release
```

Without `key.properties`, release builds use debug signing for local testing.

## Development

```bash
flutter analyze
flutter test --exclude-tags live
```

The live Spotify import tests need network access. Firestore rules tests require the Emulator Suite:

```bash
cd test/firestore
npm ci
npm test
```

Playwright end-to-end tests build the web app first and require `node_modules`:

```bash
npm run test:e2e
```

CI runs analysis, unit and widget tests, and Firestore rules tests in [`.github/workflows/ci.yml`](.github/workflows/ci.yml).
