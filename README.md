PULSE STUDIO

[Logo: assets/images/app_icon_512.png]
Cross-platform Flutter music player for Android, iOS, Windows, and web.

CLONE AND PREPARE

Install Flutter, then run:

  git clone https://github.com/Kyurotto/music.git
  cd music
  flutter pub get

RUN THE APP

First check connected devices:

  flutter devices

Then run the command for your platform:

  Android app:  flutter run -d android
  iOS app:      flutter run -d ios
  Browser:      flutter run -d chrome
  Windows app:  flutter run -d windows

Requirements:
- Android: Android device/emulator and Android toolchain
- iOS: macOS, Xcode, and iOS simulator/device
- Browser: Chrome
- Windows: Windows desktop support and Visual Studio C++ tools

If multiple devices are connected, use the device ID shown by flutter devices instead of the platform name.
