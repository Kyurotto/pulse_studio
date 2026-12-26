# Pulse Studio

Cross-platform Flutter music player for Android, iOS, Windows, and web
(macOS/Linux are not release targets yet).

## Features

- Music library, playlists, queue, lyrics, equalizer, listening stats
- Spotify playlist import/export
- Explore radio stations, daily mixes, and new-release radio
- Offline downloads/cache; local music folder import (desktop/mobile)
- LAN device discovery and remote playback control
- Account auth (email, Google, biometrics, password recovery) with
  account-scoped Firestore playlist sync (SQLite stays the offline store)

## Platform status

| Platform | Playback | Firebase auth/sync | Notes |
| --- | --- | --- | --- |
| Android | Yes | Uses `android/app/google-services.json` for package `com.example.music` | Release signing via `android/key.properties` |
| iOS | Yes | Needs `ios/Runner/GoogleService-Info.plist` for bundle id `com.example.music` | Add the plist through Xcode so it is bundled |
| Windows | Yes | Uses embedded web Firebase options + `google_oauth.local.json` | See desktop notes below |
| Web | Yes | Requires `--dart-define` Firebase web config | Use `scripts/build_web.ps1` |
| macOS / Linux | Not verified | Not wired | Treated as local-only |

Without the platform Firebase config, auth/sync falls back to local-only and
playlists stay on that device.

## Firebase setup

The app targets Firebase project `pulse-music-d8d01`.

### Android (package `com.example.music`)

The registered Firebase apps currently use package `com.example.music`.
`android/app/google-services.json` already matches it.

If you later rename the package in `android/app/build.gradle.kts`
(`namespace` + `applicationId`), you must register the new package in
Firebase, download its `google-services.json`, and replace the file first —
the google-services Gradle plugin fails the build when package names differ.

For Google Sign-In, add the release/debug SHA-1 fingerprints to the registered
Firebase Android app.

### iOS (bundle id `com.example.music`)

1. The registered Firebase iOS app uses bundle id `com.example.music`.
2. Download `GoogleService-Info.plist`, add it to `ios/Runner/` via Xcode
   (Copy Bundle Resources), and make sure its reversed client id URL scheme is
   in `ios/Runner/Info.plist` for Google Sign-In.
3. If you rename the bundle id later, register a new iOS app and replace the
   plist/reset the URL scheme first.

### Web

Pass the Firebase web config as `--dart-define`s. PowerShell helper:

```powershell
$env:FIREBASE_WEB_API_KEY="..."
$env:FIREBASE_WEB_APP_ID="..."
$env:FIREBASE_WEB_MESSAGING_SENDER_ID="..."
$env:FIREBASE_WEB_PROJECT_ID="..."
powershell -ExecutionPolicy Bypass -File scripts/build_web.ps1
```

### Windows desktop

- Create `google_oauth.local.json` (git-ignored, same shape the desktop Google
  sign-in loader reads) with the Desktop OAuth client id/secret.
- The first Google sign-in asks for offline access; the refresh token is stored
  via Windows DPAPI and used to re-attach the Firebase session at startup.
- Windows builds link the Firebase C++ SDK; see `docs/playlist-sync-plan.md`
  for the toolset/SDK requirements.

### Firestore rules

`firestore.rules` is deny-by-default and owner-scoped. Review and deploy with
your normal Firebase process (`firebase deploy --only firestore:rules`).
Data safety rules: `docs/FIRESTORE_SAFETY.md` and
`docs/playlist-sync-plan.md`.

## Android release signing

Create an upload keystore and `android/key.properties` (git-ignored):

```powershell
keytool -genkeypair -v -keystore android/keystore/upload-keystore.jks `
  -keyalg RSA -keysize 2048 -validity 10000 -alias upload
Copy-Item android/key.properties.example android/key.properties
```

Fill in real passwords, then `flutter build appbundle --release`. Without
`key.properties` the release build falls back to debug signing so local
testing still works.

## Development

```powershell
flutter pub get
flutter analyze
flutter test --exclude-tags live   # live Spotify import needs real network
```

- Firestore rules tests (Emulator Suite required):
  `cd test/firestore; npm ci; npm test`
- Playwright E2E (mobile/tablet/desktop projects):
  `npm run test:e2e` (builds the web app first; needs `node_modules`)

CI runs analyze, unit/widget tests, and Firestore rules tests
(`.github/workflows/ci.yml`).
