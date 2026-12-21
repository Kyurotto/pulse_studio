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
  bool _spotifyConnectControlEnabled = false;
  bool _localDeviceVisibilityEnabled = false;
  DevicePairingHandler? _pairingHandler;
  final ValueNotifier<int> _stateRevision = ValueNotifier<int>(0);

  ValueListenable<List<RemoteDevice>> get devices => _engine.devices;
  ValueListenable<List<PairedPeer>> get pairedPeers => _engine.pairedPeers;
  ValueListenable<String?> get pairingCode => _engine.pairingCode;
  bool get isSupported => _engine.isSupported;
  String get deviceName => _engine.deviceName;
  bool get spotifyConnectControlEnabled => _spotifyConnectControlEnabled;
  bool get localDeviceVisibilityEnabled => _localDeviceVisibilityEnabled;
  ValueListenable<int> get stateRevision => _stateRevision;

  DevicePairingHandler? get onPairingRequest => _pairingHandler;

  set onPairingRequest(DevicePairingHandler? handler) {
    _pairingHandler = handler;
    _engine.setPairingHandler(handler);
  }

  /// Serializes lifecycle and network updates so a quick dispose cannot leave
  /// the LAN server or discovery socket running after teardown.
  Future<T> _serialize<T>(Future<T> Function() task) {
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
      _stateRevision.value++;
    });
  }

  Future<void> _loadSettings() async {
    try {
      final settings = await LocalDatabase.instance.getAllSettings();
      _spotifyConnectControlEnabled =
          settings[spotifyConnectControlSettingKey] != 'false';
      _localDeviceVisibilityEnabled =
          settings[localDeviceVisibilitySettingKey] == 'true';
    } catch (error) {
      // Fail closed: an unreadable setting must not start remote control.
      _spotifyConnectControlEnabled = false;
      _localDeviceVisibilityEnabled = false;
      debugPrint('[DeviceConnect] settings unavailable: $error');
    }
  }

  Future<bool> _saveDeviceSetting(String key, bool enabled) async {
    try {
      await LocalDatabase.instance.saveSetting(key, enabled.toString());
      return true;
    } catch (error) {
      debugPrint('[DeviceConnect] failed to save $key: $error');
      return false;
    }
  }

  Future<bool> setSpotifyConnectControl(bool enabled) {
    return _serialize(() async {
      if (!await _saveDeviceSetting(spotifyConnectControlSettingKey, enabled)) {
        return false;
      }
      _spotifyConnectControlEnabled = enabled;
      _stateRevision.value++;
      SystemMediaSessionService.instance.setEnabled(enabled);
      if (_initialized) {
        await _engine.update(
          connectEnabled: _spotifyConnectControlEnabled,
          localVisibilityEnabled: _localDeviceVisibilityEnabled,
        );
      }
      return true;
    });
  }

  Future<bool> setLocalDeviceVisibility(bool enabled) {
    return _serialize(() async {
      if (!await _saveDeviceSetting(localDeviceVisibilitySettingKey, enabled)) {
        return false;
      }
      _localDeviceVisibilityEnabled = enabled;
      _stateRevision.value++;
      if (_initialized) {
        await _engine.update(
          connectEnabled: _spotifyConnectControlEnabled,
          localVisibilityEnabled: _localDeviceVisibilityEnabled,
        );
      }
      return true;
    });
  }

  Future<bool> pairDevice(RemoteDevice device) => _engine.pairDevice(device);

  Future<bool> revokePairing(String deviceId) =>
      _engine.revokePairing(deviceId);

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
