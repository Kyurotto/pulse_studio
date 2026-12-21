import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Stores local-network pairing credentials in the platform credential store
/// (Android Keystore, iOS Keychain, Windows DPAPI, macOS Keychain, libsecret).
/// Pairing authority must not live in the SQLite settings database because
/// desktop builds copy that database into the workspace directory.
class DeviceConnectCredentialStore {
  DeviceConnectCredentialStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  /// Replaceable for tests.
  static DeviceConnectCredentialStore instance = DeviceConnectCredentialStore();

  final FlutterSecureStorage _storage;
  static const String _prefix = 'pulse_lan_';

  Future<String?> read(String name) async {
    try {
      final value = await _storage.read(key: '$_prefix$name');
      return (value == null || value.isEmpty) ? null : value;
    } catch (_) {
      return null;
    }
  }

  Future<void> write(String name, String value) async {
    await _storage.write(key: '$_prefix$name', value: value);
  }

  Future<void> delete(String name) async {
    try {
      await _storage.delete(key: '$_prefix$name');
    } catch (_) {}
  }
}
