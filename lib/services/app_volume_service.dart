import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'audio_capabilities.dart';

class AppVolumeState {
  final double volume;
  final bool muted;
  const AppVolumeState(this.volume, this.muted);
}

/// Thin client for the Windows per-app audio session (the "Pulse Studio"
/// slider in the Windows volume mixer).
///
/// The in-app slider is the single source of truth. We deliberately do not
/// expose a change stream: Windows also reports endpoint (laptop master)
/// volume changes through the session, which used to drag the in-app slider
/// around. Spotify behaves the same way — its slider ignores the system
/// master volume.
class AppVolumeService {
  AppVolumeService._();
  static final AppVolumeService instance = AppVolumeService._();
  static const _methods = MethodChannel('com.example.music/app_volume');

  /// Reads the current OS session volume/mute. Used on first run when no
  /// saved value exists yet.
  Future<AppVolumeState?> read() async {
    if (!AudioCapabilities.isWindows) return null;
    try {
      final value = await _methods.invokeMapMethod<String, dynamic>('getVolume');
      if (value == null || value.isEmpty) return null;
      return AppVolumeState(
        ((value['volume'] as num?)?.toDouble() ?? 1).clamp(0.0, 1.0),
        value['muted'] == true,
      );
    } on PlatformException catch (error) {
      debugPrint('[AppVolumeService] read failed: $error');
      return null;
    }
  }

  Future<void> setVolume(double value) async {
    if (!AudioCapabilities.isWindows) return;
    try {
      await _methods.invokeMethod('setVolume', {
        'volume': value.clamp(0.0, 1.0),
      });
    } on PlatformException catch (error) {
      debugPrint('[AppVolumeService] setVolume failed: $error');
    }
  }

  Future<void> setMuted(bool muted) async {
    if (!AudioCapabilities.isWindows) return;
    try {
      await _methods.invokeMethod('setMuted', {'muted': muted});
    } on PlatformException catch (error) {
      debugPrint('[AppVolumeService] setMuted failed: $error');
    }
  }

  Future<void> setWindowTheme({required bool dark}) async {
    if (!AudioCapabilities.isWindows) return;
    try {
      await _methods.invokeMethod('setWindowTheme', {'dark': dark});
    } on PlatformException catch (error) {
      debugPrint('[AppVolumeService] setWindowTheme failed: $error');
    }
  }
}
