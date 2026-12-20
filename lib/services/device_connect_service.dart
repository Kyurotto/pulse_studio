import 'package:flutter/foundation.dart';

import '../controllers/music_player_controller.dart';
import '../data/local_database.dart';
import '../services/system_media_session_service.dart';
import 'device_connect_engine_stub.dart'
    if (dart.library.io) 'device_connect_engine_io.dart';
import 'device_connect_models.dart';

/// App-facing facade for LAN device discovery, pairing, and remote control.
class DeviceConnectService {
  DeviceConnectService._();

  static final DeviceConnectService instance = DeviceConnectService._();

  final DeviceConnectEngine _engine = DeviceConnectEngine();
  Future<void> _queue = Future<void>.value();
  bool _initialized = false;
  bool _spotifyConnectControlEnabled = true;
  bool _localDeviceVisibilityEnabled = false;
  DevicePairingHandler? _pairingHandler;

  ValueListenable<List<RemoteDevice>> get devices => _engine.devices;
  bool get isSupported => _engine.isSupported;
  String get deviceName => _engine.deviceName;
  bool get spotifyConnectControlEnabled => _spotifyConnectControlEnabled;
  bool get localDeviceVisibilityEnabled => _localDeviceVisibilityEnabled;

  DevicePairingHandler? get onPairingRequest => _pairingHandler;

  set onPairingRequest(DevicePairingHandler? handler) {
    _pairingHandler = handler;
    _engine.setPairingHandler(handler);
  }

  /// Serializes lifecycle and network updates so a quick dispose cannot leave
  /// the LAN server or discovery socket running after teardown.
  Future<void> _serialize(Future<void> Function() task) {
    final next = _queue.then((_) => task());
    _queue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> initialize(MusicPlayerController controller) {
    return _serialize(() async {
      await _loadSettings();
      _initialized = true;
      SystemMediaSessionService.instance.setEnabled(
        _spotifyConnectControlEnabled,
      );
      await _engine.start(
        controller,
        connectEnabled: _spotifyConnectControlEnabled,
        localVisibilityEnabled: _localDeviceVisibilityEnabled,
      );
    });
  }

  Future<void> _loadSettings() async {
    try {
      final settings = await LocalDatabase.instance.getAllSettings();
      if (settings.containsKey(spotifyConnectControlSettingKey)) {
        _spotifyConnectControlEnabled =
            settings[spotifyConnectControlSettingKey] != 'false';
      }
      if (settings.containsKey(localDeviceVisibilitySettingKey)) {
        _localDeviceVisibilityEnabled =
            settings[localDeviceVisibilitySettingKey] == 'true';
      }
    } catch (_) {}
  }

  Future<void> setSpotifyConnectControl(bool enabled) {
    _spotifyConnectControlEnabled = enabled;
    SystemMediaSessionService.instance.setEnabled(enabled);
    return _serialize(() async {
      if (!_initialized) return;
      await _engine.update(
        connectEnabled: _spotifyConnectControlEnabled,
        localVisibilityEnabled: _localDeviceVisibilityEnabled,
      );
    });
  }

  Future<void> setLocalDeviceVisibility(bool enabled) {
    _localDeviceVisibilityEnabled = enabled;
    return _serialize(() async {
      if (!_initialized) return;
      await _engine.update(
        connectEnabled: _spotifyConnectControlEnabled,
        localVisibilityEnabled: _localDeviceVisibilityEnabled,
      );
    });
  }

  Future<bool> pairDevice(RemoteDevice device) => _engine.pairDevice(device);

  Future<bool> sendCommand(
    RemoteDevice device,
    String action, {
    double? value,
  }) => _engine.sendCommand(device, action, value: value);

  Future<void> shutdown() {
    return _serialize(() async {
      if (!_initialized) return;
      _initialized = false;
      await _engine.shutdown();
    });
  }
}
