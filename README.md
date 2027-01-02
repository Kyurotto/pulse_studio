# Pulse Studio

Pulse Studio is a cross-platform Flutter music player for Android, iOS, Windows, and web. It includes playlists, queue and lyrics support, audio equalizer, radio discovery, offline playback, and Spotify playlist import and export.

## Run the app

Requirements: Flutter SDK and a supported device, emulator, or browser. For iOS, use macOS with Xcode. For Windows desktop, install Visual Studio C++ tools.

```bash
git clone https://github.com/Kyurotto/music.git
cd music
flutter pub get
flutter devices
flutter run -d <device-id>
```

Use a device ID listed by `flutter devices`, such as `android`, `ios`, `chrome`, or `windows`.
