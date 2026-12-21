import 'package:flutter/foundation.dart';

const String spotifyConnectControlSettingKey = 'spotify_connect_control';
const String localDeviceVisibilitySettingKey = 'local_device_visibility';

/// A Pulse Studio instance discovered on the local network.
@immutable
class RemoteDevice {
  const RemoteDevice({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    required this.lastSeen,
    this.isPaired = false,
  });

  final String id;
  final String name;
  final String host;
  final int port;
  final DateTime lastSeen;
  final bool isPaired;

  RemoteDevice copyWith({DateTime? lastSeen, bool? isPaired}) {
    return RemoteDevice(
      id: id,
      name: name,
      host: host,
      port: port,
      lastSeen: lastSeen ?? this.lastSeen,
      isPaired: isPaired ?? this.isPaired,
    );
  }
}

/// A peer that this device has approved to control playback.
@immutable
class PairedPeer {
  const PairedPeer({required this.deviceId, required this.deviceName});

  final String deviceId;
  final String deviceName;
}

class DevicePairingRequest {
  const DevicePairingRequest({
    required this.deviceId,
    required this.deviceName,
    required this.expiresAt,
  });

  final String deviceId;
  final String deviceName;
  final DateTime expiresAt;
}

typedef DevicePairingHandler =
    Future<bool> Function(DevicePairingRequest request);
