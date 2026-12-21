import 'package:flutter/foundation.dart';

import '../controllers/music_player_controller.dart';
import 'device_connect_models.dart';

/// Web/tests stub: no raw sockets or HTTP server available.
class DeviceConnectEngine {
  DeviceConnectEngine();

  final ValueNotifier<List<RemoteDevice>> devices =
      ValueNotifier<List<RemoteDevice>>(const []);
  final ValueNotifier<List<PairedPeer>> pairedPeers =
      ValueNotifier<List<PairedPeer>>(const []);
  final ValueNotifier<String?> pairingCode = ValueNotifier<String?>(null);

  bool get isSupported => false;
  String get deviceName => 'Pulse Studio';

  void setPairingHandler(DevicePairingHandler? handler) {}

  Future<void> start(
    MusicPlayerController controller, {
    required bool connectEnabled,
    required bool localVisibilityEnabled,
  }) async {}

  Future<void> update({
    required bool connectEnabled,
    required bool localVisibilityEnabled,
  }) async {}

  Future<bool> pairDevice(RemoteDevice device) async {
    return false;
  }

  Future<bool> sendCommand(
    RemoteDevice device,
    String action, {
    double? value,
  }) async {
    return false;
  }

  Future<bool> revokePairing(String deviceId) async => true;

  Future<void> shutdown() async {}
}
