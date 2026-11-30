  # 🎵 Pulse Studio

<p align="center">
  <img src="https://raw.githubusercontent.com/Kyurotto/music/main/assets/icon/icon.png" alt="Pulse Studio Logo" width="100" height="100" onerror="this.style.display='none'"/>
</p>

<p align="center">
  <strong>A high-fidelity, cross-platform music streaming player and studio built with Flutter.</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter" alt="Flutter">
  <img src="https://img.shields.io/badge/Dart-3.x-0175C2?logo=dart" alt="Dart">
  <img src="https://img.shields.io/badge/Platform-Windows%20%7C%20Android%20%7C%20iOS%20%7C%20Web-4CAF50" alt="Platform Support">
  <img src="https://img.shields.io/badge/Tests-235%2B%20Passed-brightgreen" alt="Tests">
  <img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License">
</p>

---

## 🌟 Overview

**Pulse Studio** is a modern music player and streaming application designed with Spotify-grade dark aesthetics, tactile interactive controls, and a robust offline-first architecture. It features synchronized scrolling lyrics, a 10-band graphic equalizer, multi-platform Spotify and YouTube link importing with automated full-track resolution, offline persistence, and seamless responsive support across mobile and desktop devices.

---

## ✨ Key Features

### 🎧 Now Playing & Immersive Lyrics Experience
- **Dynamic Album Artwork**: High-resolution cover art showcase with ambient glow tailored to the track's dominant palette.
- **Synchronized Real-Time Lyrics**: Auto-scrolling lyrics with millisecond timestamp synchronization, tap-to-seek, and line-pinning to prevent cursor fighting.
- **Cover Art & Lyrics Flip-Toggle**: Switch between full album cover art and interactive lyrics mode with one tap.
- **Quick Action Row**:
  - **Lyrics**: Toggles synchronized lyric display.
  - **Save**: Saves and bookmarks tracks to your personal Library and Favorites.
  - **Download**: Instant offline download with real-time status indicators (*Download*, *Saving…*, *Downloaded*).

### 🎛️ Audio Engine & Acoustic Tuning
- **High-Performance Audio Pipeline**: Powered by `just_audio`, `audio_session`, and `just_audio_windows`.
- **10-Band Graphic Equalizer**: Custom sound shaping with interactive frequency sliders, bass boost, and presets (*Rock, Pop, Bass Boost, Vocal Boost, Electronic, Classical, Flat*).
- **Dynamic Visualizer**: Real-time multi-bar frequency animation synced to playback.
- **Gapless Playback & Normalization**: Continuous playback with volume leveling, crossfade support, and lockscreen/notification transport controls via `just_audio_background`.
- **Intelligent Playback Guard**: Stall watchdog with automatic recovery, silent retries, and explicit-content filtering.

### 🔗 Spotify & Multi-Platform Import Engine
- **Universal Link Import**: Import Spotify playlists, artist top tracks, and individual songs directly using Spotify URLs, URIs, or embed links.
- **Multi-Source Audio Resolver**: Automated full-track audio location engine scouring high-quality web audio providers (YouTube, Archive.org, Saavn, JioSaavn, iTunes) with smart metadata deduplication.
- **Playlist Export & Backup**: Portable playlist database backup and JSON import/export functionality.

### 📱 Responsive Hallmark Design
- **Adaptive Breakpoints**:
  - **Mobile Layout**: Ergonomic bottom navigation layer (`Home`, `Explore`, `Library`), sliding hamburger drawer, and sticky bottom playback bar.
  - **Desktop / Tablet Layout**: Persistent left sidebar, hero banner, right activity panel (Now Playing visualizer and lyrics), and responsive grid cards.
- **Hallmark Anti-AI-Slop System**: Deep `#121212` background palette, high-contrast typography, tactile press states, and zero RenderFlex layout overflows.



## 🚀 Getting Started

### Prerequisites
- **Flutter SDK**: `>= 3.12.0` ([Install Flutter](https://docs.flutter.dev/get-started/install))
- **Dart SDK**: `>= 3.12.0`
- **Platform Toolchain**:
  - Windows: Visual Studio 2022 (with Desktop development with C++)
  - Android: Android Studio & Android SDK
  - macOS / iOS: Xcode (for macOS/iOS targets)

### Installation

1. **Clone the repository**:
   ```bash
   git clone https://github.com/Kyurotto/music.git
   cd music
   ```

2. **Install dependencies**:
   ```bash
   flutter pub get
   ```

3. **Run the application**:
   - On Windows Desktop (after creating `google_oauth.local.json`, see below):
     ```bash
      flutter run -d windows
     ```
   - On Android:
     ```bash
     flutter run -d android
     ```
   - On Chrome / Web:
     ```bash
     flutter run -d chrome
     ```

### Google Sign-In setup

- **Web**: Create a Firebase Web app and enable Google in Firebase
  Authentication. Add the deployed domain (or `localhost` during development)
  to Firebase's authorized domains. Provide the public web-app values from
  Firebase's app configuration at build time:
  `FIREBASE_WEB_API_KEY`, `FIREBASE_WEB_APP_ID`,
  `FIREBASE_WEB_MESSAGING_SENDER_ID`, and `FIREBASE_WEB_PROJECT_ID`.
  `FIREBASE_WEB_AUTH_DOMAIN`, `FIREBASE_WEB_STORAGE_BUCKET`, and
  `FIREBASE_WEB_MEASUREMENT_ID` are optional. Web uses Firebase's Google
  sign-in popup.
- **Windows**: Create a **Desktop app** OAuth client in the same Google Cloud
  project. The client ID must belong to a **Desktop app** client, not a Web
  application client: the flow listens on `http://127.0.0.1:<random-port>`, and
  Google rejects that loopback redirect for Web clients with
  `redirect_uri_mismatch`. The desktop flow uses the system browser and PKCE.
  Google still requires the Desktop client's **client secret** in the token
  exchange, so put both values in a local `google_oauth.local.json`
  (gitignored; copy `google_oauth.local.example.json`):

  ```json
  {
    "GOOGLE_DESKTOP_CLIENT_ID": "<desktop-client-id>",
    "GOOGLE_DESKTOP_CLIENT_SECRET": "<desktop-client-secret>"
  }
  ```

  Then run `flutter run -d windows`. The app loads this file automatically when
  the define values are not supplied. You can still use
  `--dart-define-from-file=google_oauth.local.json` explicitly. The client secret
  is not confidential for installed apps, but keeping it out of git avoids secret
  scanners revoking it. Windows accounts are saved to the local SQLite database
  only because Firebase's Windows plugins are disabled in this build, so this
  flow does not create a Firebase/cloud session. If the web app reports
  `auth/invalid-credential`, re-enter the **Web** client ID and secret (not the
  Desktop client) in Firebase Authentication → Sign-in method → Google → Web
  SDK configuration.
- **Android**: Continue using the existing Firebase/Google configuration.

Example web launch:

```bash
flutter run -d chrome \
  --dart-define=FIREBASE_WEB_API_KEY=<api-key> \
  --dart-define=FIREBASE_WEB_APP_ID=<app-id> \
  --dart-define=FIREBASE_WEB_MESSAGING_SENDER_ID=<sender-id> \
  --dart-define=FIREBASE_WEB_PROJECT_ID=<project-id>
```

Example Windows launch:

```bash
flutter run -d windows \
  --dart-define-from-file=google_oauth.local.json
```

---

## 🧪 Testing

Pulse Studio is backed by a suite of over **235+ automated tests** verifying audio playback logic, Spotify and YouTube link resolution, offline cache operations, equalizer state transitions, and responsive UI layout boundaries:

To run static code analysis:
```bash
flutter analyze
```
---

## 📄 License

This project is licensed under the MIT License — see the [LICENSE](LICENSE) file for details.

---
  
<p align="center">
  Crafted with care for <strong>Pulse Studio</strong> 🎧
</p>
