import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../controllers/music_player_controller.dart';
import 'audio_capabilities.dart';

/// Bridges the native Windows notification-area icon to the player.
///
/// The runner owns the icon, context menu and close-to-tray behaviour. It
/// reports menu actions and window visibility here, and this service forwards
/// them to the active [MusicPlayerController]. On every other platform this is
/// a no-op so mobile/web keep their existing background playback paths.
class SystemTrayService {
  SystemTrayService._();
  static final SystemTrayService instance = SystemTrayService._();

  static const MethodChannel _channel = MethodChannel(
    'com.example.music/system_tray',
  );

  /// False while the main window is hidden to the tray. The app wraps its
  /// subtree in a [TickerMode] with this value so animations stop while
  /// playback keeps running.
  final ValueNotifier<bool> windowVisible = ValueNotifier<bool>(true);

  MusicPlayerController? _controller;
  bool _lastPlaying = false;
  bool _initialized = false;

  bool get isSupported => AudioCapabilities.isWindows;

  void initialize() {
    if (_initialized || !isSupported) return;
    _initialized = true;
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  /// Registers the dashboard's controller so tray menu actions can drive it.
  void attachController(MusicPlayerController controller) {
    if (!isSupported) return;
    if (identical(_controller, controller)) return;
    detachController();
    _controller = controller;
    _lastPlaying = controller.isPlaying;
    controller.addListener(_onControllerChanged);
    _pushPlayingState();
  }

  /// Detaches [controller] if it is the one currently registered.
  void detachController([MusicPlayerController? controller]) {
    final current = _controller;
    if (current == null) return;
    if (controller != null && !identical(current, controller)) return;
    current.removeListener(_onControllerChanged);
    _controller = null;
  }

  Future<void> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onVisibilityChanged':
        windowVisible.value = call.arguments == true;
        break;
      case 'onTrayAction':
        await _handleAction(call.arguments as String?);
        break;
    }
  }

  Future<void> _handleAction(String? action) async {
    final controller = _controller;
    switch (action) {
      case 'play_pause':
        if (controller == null) return;
        controller.isPlaying ? controller.pause() : controller.play();
        break;
      case 'next':
        controller?.next();
        break;
      case 'previous':
        controller?.previous();
        break;
      case 'exit':
        await _exit();
        break;
    }
  }

  void _onControllerChanged() {
    final controller = _controller;
    if (controller == null || controller.isPlaying == _lastPlaying) return;
    _lastPlaying = controller.isPlaying;
    _pushPlayingState();
  }

  void _pushPlayingState() {
    if (!_initialized) return;
    final playing = _controller?.isPlaying ?? false;
    unawaited(_invokeSetPlaying(playing));
  }

  Future<void> _invokeSetPlaying(bool playing) async {
    try {
      await _channel.invokeMethod<void>('setPlaying', {'playing': playing});
    } catch (_) {}
  }

  Future<void> _exit() async {
    // Stop playback and flush the last position before the runner tears the
    // engine down; widget dispose() is not guaranteed on that path.
    final controller = _controller;
    if (controller != null) {
      await controller.prepareForExit();
    }
    try {
      await _channel.invokeMethod<void>('exit');
    } catch (_) {}
  }
}
