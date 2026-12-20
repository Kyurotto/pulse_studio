import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../controllers/music_player_controller.dart';
import '../data/local_database.dart';
import 'device_connect_models.dart';

const String _deviceIdSettingKey = 'lan_device_id';
const String _issuedTokensSettingKey = 'lan_issued_tokens';
const String _clientTokensSettingKey = 'lan_client_tokens';
const String _discoveryAppId = 'pulse_studio';
const int _discoveryVersion = 1;
const int _maxBodyBytes = 4096;
const int _maxResponseBytes = 8192;

class _HttpResult {
  const _HttpResult(this.status, this.data);

  final int status;
  final Map<String, dynamic>? data;
}

/// Local-network discovery, pairing, and remote-control server.
class DeviceConnectEngine {
  DeviceConnectEngine({
    this.discoveryPort = 47120,
    int? announcePort,
    this.broadcastAddress = '255.255.255.255',
    this.announceInterval = const Duration(seconds: 2),
    this.peerTimeout = const Duration(seconds: 7),
    this.deviceNameOverride,
    this.deviceIdOverride,
    this.allowNetworkInTests = false,
  }) : announcePort = announcePort ?? discoveryPort;

  final int discoveryPort;
  final int announcePort;
  final String broadcastAddress;
  final Duration announceInterval;
  final Duration peerTimeout;
  final String? deviceNameOverride;
  final String? deviceIdOverride;
  final bool allowNetworkInTests;

  final ValueNotifier<List<RemoteDevice>> devices =
      ValueNotifier<List<RemoteDevice>>(const []);

  DevicePairingHandler? _pairingHandler;
  MusicPlayerController? _controller;
  HttpServer? _httpServer;
  RawDatagramSocket? _discoverySocket;
  StreamSubscription<RawSocketEvent>? _discoverySub;
  Timer? _announceTimer;
  Timer? _peerCleanupTimer;
  bool _advertising = false;
  bool _initialized = false;
  bool _connectEnabled = false;
  bool _localVisibilityEnabled = false;
  int? _httpPort;
  String _deviceId = '';
  String _deviceName = '';
  final Map<String, RemoteDevice> _peers = {};
  final Map<String, String> _issuedTokens = {};
  final Map<String, String> _clientTokens = {};

  bool get isSupported => !kIsWeb;

  String get deviceName {
    if (_deviceName.isNotEmpty) return _deviceName;
    return _defaultDeviceName();
  }

  @visibleForTesting
  String get debugDeviceId => _deviceId;

  @visibleForTesting
  int? get debugHttpPort => _httpPort;

  @visibleForTesting
  int? get debugDiscoveryPort => _discoverySocket?.port;

  void setPairingHandler(DevicePairingHandler? handler) {
    _pairingHandler = handler;
  }

  Future<void> start(
    MusicPlayerController controller, {
    required bool connectEnabled,
    required bool localVisibilityEnabled,
  }) async {
    _controller = controller;
    _connectEnabled = connectEnabled;
    _localVisibilityEnabled = localVisibilityEnabled;
    if (!allowNetworkInTests &&
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    _deviceName = deviceNameOverride?.trim().isNotEmpty == true
        ? deviceNameOverride!.trim()
        : _defaultDeviceName();
    _deviceId = deviceIdOverride?.trim().isNotEmpty == true
        ? deviceIdOverride!.trim()
        : await _loadOrCreateDeviceId();
    await _loadTokens();
    _initialized = true;
    await _syncNetwork();
  }

  Future<void> update({
    required bool connectEnabled,
    required bool localVisibilityEnabled,
  }) async {
    _connectEnabled = connectEnabled;
    _localVisibilityEnabled = localVisibilityEnabled;
    if (!_initialized) return;
    await _syncNetwork();
  }

  Future<void> shutdown() async {
    _initialized = false;
    _controller = null;
    _stopAdvertising();
    await _stopNetwork();
  }

  Future<void> _syncNetwork() async {
    if (!_initialized || !_connectEnabled) {
      _stopAdvertising();
      await _stopNetwork();
      return;
    }
    await _startNetwork();
    if (_localVisibilityEnabled) {
      _startAdvertising();
    } else {
      _stopAdvertising();
    }
  }

  Future<void> _startNetwork() async {
    if (_httpServer == null) {
      try {
        final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
        _httpServer = server;
        _httpPort = server.port;
        server.listen((request) {
          unawaited(_handleHttpRequest(request));
        });
      } catch (error) {
        debugPrint('[DeviceConnect] HTTP server unavailable: $error');
      }
    }
    if (_discoverySocket == null) {
      try {
        final socket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          discoveryPort,
          reuseAddress: true,
        );
        socket.broadcastEnabled = true;
        _discoverySocket = socket;
        _discoverySub = socket.listen(
          _onSocketEvent,
          onError: (Object error) {
            debugPrint('[DeviceConnect] discovery socket error: $error');
          },
        );
      } catch (error) {
        debugPrint('[DeviceConnect] discovery unavailable: $error');
      }
    }
    _peerCleanupTimer ??= Timer.periodic(
      Duration(milliseconds: max(500, peerTimeout.inMilliseconds ~/ 2)),
      (_) => _prunePeers(),
    );
  }

  Future<void> _stopNetwork() async {
    _peerCleanupTimer?.cancel();
    _peerCleanupTimer = null;
    await _discoverySub?.cancel();
    _discoverySub = null;
    _discoverySocket?.close();
    _discoverySocket = null;
    final server = _httpServer;
    _httpServer = null;
    _httpPort = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
    _peers.clear();
    _publishPeers();
  }

  void _startAdvertising() {
    if (_advertising) return;
    if (_discoverySocket == null || _httpPort == null) return;
    _advertising = true;
    _announce();
    _announceTimer ??= Timer.periodic(announceInterval, (_) => _announce());
  }

  void _stopAdvertising() {
    _advertising = false;
    _announceTimer?.cancel();
    _announceTimer = null;
  }

  void _announce() {
    final socket = _discoverySocket;
    final port = _httpPort;
    if (socket == null || port == null) return;
    final payload = utf8.encode(
      jsonEncode({
        'app': _discoveryAppId,
        'v': _discoveryVersion,
        'id': _deviceId,
        'name': deviceName,
        'port': port,
      }),
    );
    final targets = <String>{
      broadcastAddress,
      if (broadcastAddress != '127.0.0.1') '127.0.0.1',
    };
    for (final host in targets) {
      try {
        socket.send(payload, InternetAddress(host), announcePort);
      } catch (error) {
        debugPrint('[DeviceConnect] announce to $host failed: $error');
      }
    }
  }

  void _onSocketEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final socket = _discoverySocket;
    if (socket == null) return;
    while (true) {
      final datagram = socket.receive();
      if (datagram == null) break;
      _handleDiscoveryDatagram(datagram);
    }
  }

  void _handleDiscoveryDatagram(Datagram datagram) {
    if (datagram.data.length > 2048) return;
    if (!_isLanAddress(datagram.address)) return;
    try {
      final decoded = jsonDecode(utf8.decode(datagram.data));
      if (decoded is! Map) return;
      if (decoded['app'] != _discoveryAppId ||
          decoded['v'] != _discoveryVersion) {
        return;
      }
      final id = decoded['id'];
      final name = decoded['name'];
      final port = decoded['port'];
      if (id is! String || id.isEmpty || id == _deviceId) return;
      if (id.length > 80) return;
      if (name is! String || name.trim().isEmpty) return;
      if (port is! int || port < 1 || port > 65535) return;
      final host = datagram.address.address;
      _peers[id] = RemoteDevice(
        id: id,
        name: name.trim().length > 64
            ? name.trim().substring(0, 64)
            : name.trim(),
        host: host,
        port: port,
        lastSeen: DateTime.now(),
        isPaired: _clientTokens.containsKey(id),
      );
      _publishPeers();
    } catch (_) {}
  }

  void _prunePeers() {
    final cutoff = DateTime.now().subtract(peerTimeout);
    final before = _peers.length;
    _peers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
    if (_peers.length != before) _publishPeers();
  }

  void _publishPeers() {
    final list = _peers.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    devices.value = List<RemoteDevice>.unmodifiable(list);
  }

  void _updatePeerPaired(String deviceId, bool isPaired) {
    final peer = _peers[deviceId];
    if (peer == null) return;
    _peers[deviceId] = peer.copyWith(
      lastSeen: DateTime.now(),
      isPaired: isPaired,
    );
    _publishPeers();
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    final response = request.response;
    try {
      if (!_isLanAddress(request.connectionInfo?.remoteAddress)) {
        await _sendJson(response, 403, {'error': 'local_network_only'});
        return;
      }
      final path = request.uri.path;
      if (request.method == 'POST' && path == '/pair') {
        await _handlePairRequest(request, response);
        return;
      }
      if (request.method == 'POST' && path == '/command') {
        await _handleCommandRequest(request, response);
        return;
      }
      await _sendJson(response, 404, {'error': 'not_found'});
    } catch (error) {
      debugPrint('[DeviceConnect] request failed: $error');
      try {
        await _sendJson(response, 500, {'error': 'internal_error'});
      } catch (_) {}
    }
  }

  Future<void> _handlePairRequest(
    HttpRequest request,
    HttpResponse response,
  ) async {
    if (!_isJsonRequest(request)) {
      await _sendJson(response, 415, {'error': 'json_required'});
      return;
    }
    final body = await _readJsonBody(request);
    if (body == null) {
      await _sendJson(response, 400, {'error': 'invalid_body'});
      return;
    }
    final deviceId = body['deviceId'];
    final deviceName = body['deviceName'];
    if (deviceId is! String ||
        deviceId.isEmpty ||
        deviceId.length > 80 ||
        deviceName is! String ||
        deviceName.trim().isEmpty ||
        deviceName.length > 64) {
      await _sendJson(response, 400, {'error': 'invalid_device'});
      return;
    }
    final handler = _pairingHandler;
    if (handler == null) {
      await _sendJson(response, 403, {'error': 'pairing_unavailable'});
      return;
    }
    bool approved = false;
    try {
      approved = await handler(
        DevicePairingRequest(deviceId: deviceId, deviceName: deviceName.trim()),
      ).timeout(const Duration(seconds: 60));
    } catch (_) {
      approved = false;
    }
    if (!approved) {
      await _sendJson(response, 403, {'error': 'pairing_denied'});
      return;
    }
    final token = _randomHex(32);
    _issuedTokens[deviceId] = token;
    await _persistTokenMap(_issuedTokensSettingKey, _issuedTokens);
    await _sendJson(response, 200, {'token': token});
  }

  Future<void> _handleCommandRequest(
    HttpRequest request,
    HttpResponse response,
  ) async {
    final deviceId = request.headers.value('x-pulse-device-id');
    final token = request.headers.value('x-pulse-token');
    final expected = deviceId == null ? null : _issuedTokens[deviceId];
    if (expected == null || token == null || !_secureEquals(expected, token)) {
      await _sendJson(response, 401, {'error': 'pairing_required'});
      return;
    }
    if (!_isJsonRequest(request)) {
      await _sendJson(response, 415, {'error': 'json_required'});
      return;
    }
    final body = await _readJsonBody(request);
    if (body == null) {
      await _sendJson(response, 400, {'error': 'invalid_body'});
      return;
    }
    final controller = _controller;
    if (controller == null) {
      await _sendJson(response, 503, {'error': 'player_unavailable'});
      return;
    }
    final action = body['action'];
    final rawValue = body['value'];
    final value = rawValue is num ? rawValue.toDouble() : null;
    if (action is! String) {
      await _sendJson(response, 400, {'error': 'invalid_action'});
      return;
    }
    switch (action) {
      case 'play':
        controller.play();
        break;
      case 'pause':
        controller.pause();
        break;
      case 'toggle':
        controller.togglePlayPause();
        break;
      case 'next':
        controller.next();
        break;
      case 'previous':
        controller.previous();
        break;
      case 'seek':
        if (value == null || !value.isFinite) {
          await _sendJson(response, 400, {'error': 'value_required'});
          return;
        }
        controller.seekTo(
          Duration(milliseconds: value.round().clamp(0, 24 * 60 * 60 * 1000)),
        );
        break;
      case 'volume':
        if (value == null || !value.isFinite) {
          await _sendJson(response, 400, {'error': 'value_required'});
          return;
        }
        controller.setVolume(value.clamp(0.0, 1.0));
        break;
      default:
        await _sendJson(response, 400, {'error': 'invalid_action'});
        return;
    }
    await _sendJson(response, 200, {'ok': true});
  }

  bool _isJsonRequest(HttpRequest request) {
    return request.headers.contentType?.mimeType == 'application/json';
  }

  Future<Map<String, dynamic>?> _readJsonBody(HttpRequest request) async {
    if (request.contentLength > _maxBodyBytes) return null;
    final chunks = <int>[];
    await for (final chunk in request) {
      if (chunks.length + chunk.length > _maxBodyBytes) return null;
      chunks.addAll(chunk);
    }
    try {
      final decoded = jsonDecode(utf8.decode(chunks));
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _sendJson(
    HttpResponse response,
    int status,
    Map<String, dynamic> body,
  ) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    await response.close();
  }

  Future<bool> pairDevice(RemoteDevice device) async {
    if (_deviceId.isEmpty) return false;
    final result = await _postJson(
      Uri(scheme: 'http', host: device.host, port: device.port, path: '/pair'),
      {'deviceId': _deviceId, 'deviceName': deviceName},
      timeout: const Duration(seconds: 65),
    );
    final token = result?.data?['token'];
    if (result?.status != 200 || token is! String || token.isEmpty) {
      return false;
    }
    _clientTokens[device.id] = token;
    await _persistTokenMap(_clientTokensSettingKey, _clientTokens);
    _updatePeerPaired(device.id, true);
    return true;
  }

  Future<bool> sendCommand(
    RemoteDevice device,
    String action, {
    double? value,
  }) async {
    var token = _clientTokens[device.id];
    if (token == null) {
      if (!await pairDevice(device)) return false;
      token = _clientTokens[device.id];
      if (token == null) return false;
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      final result = await _postJson(
        Uri(
          scheme: 'http',
          host: device.host,
          port: device.port,
          path: '/command',
        ),
        {'action': action, 'value': ?value},
        headers: {'x-pulse-device-id': _deviceId, 'x-pulse-token': token!},
      );
      if (result?.status == 200) {
        _updatePeerPaired(device.id, true);
        return true;
      }
      if (result?.status == 401 && attempt == 0) {
        _clientTokens.remove(device.id);
        await _persistTokenMap(_clientTokensSettingKey, _clientTokens);
        _updatePeerPaired(device.id, false);
        if (!await pairDevice(device)) return false;
        token = _clientTokens[device.id];
        if (token == null) return false;
        continue;
      }
      return false;
    }
    return false;
  }

  Future<_HttpResult?> _postJson(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.headers.contentType = ContentType.json;
      headers?.forEach(request.headers.set);
      request.write(jsonEncode(body));
      final response = await request.close().timeout(timeout);
      final text = await _readResponseText(response).timeout(timeout);
      Map<String, dynamic>? data;
      if (text.isNotEmpty) {
        try {
          final decoded = jsonDecode(text);
          if (decoded is Map<String, dynamic>) {
            data = decoded;
          } else if (decoded is Map) {
            data = Map<String, dynamic>.from(decoded);
          }
        } catch (_) {}
      }
      return _HttpResult(response.statusCode, data);
    } catch (error) {
      debugPrint('[DeviceConnect] request to $uri failed: $error');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _readResponseText(HttpClientResponse response) async {
    final chunks = <int>[];
    await for (final chunk in response) {
      if (chunks.length + chunk.length > _maxResponseBytes) {
        throw const FormatException('response too large');
      }
      chunks.addAll(chunk);
    }
    return utf8.decode(chunks);
  }

  Future<String> _loadOrCreateDeviceId() async {
    try {
      final existing = await LocalDatabase.instance.getSetting(
        _deviceIdSettingKey,
      );
      if (_validDeviceId(existing)) return existing!;
    } catch (_) {}
    final id = _randomHex(12);
    try {
      await LocalDatabase.instance.saveSetting(_deviceIdSettingKey, id);
    } catch (_) {}
    return id;
  }

  bool _validDeviceId(String? id) {
    return id != null && RegExp(r'^[a-f0-9]{16,64}$').hasMatch(id);
  }

  Future<void> _loadTokens() async {
    _issuedTokens
      ..clear()
      ..addAll(await _readTokenMap(_issuedTokensSettingKey));
    _clientTokens
      ..clear()
      ..addAll(await _readTokenMap(_clientTokensSettingKey));
  }

  Future<Map<String, String>> _readTokenMap(String key) async {
    try {
      final raw = await LocalDatabase.instance.getSetting(key);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final result = <String, String>{};
      decoded.forEach((key, value) {
        if (key is String && value is String && value.isNotEmpty) {
          result[key] = value;
        }
      });
      return result;
    } catch (_) {
      return {};
    }
  }

  Future<void> _persistTokenMap(String key, Map<String, String> values) async {
    try {
      await LocalDatabase.instance.saveSetting(key, jsonEncode(values));
    } catch (_) {}
  }

  String _defaultDeviceName() {
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) return host;
    } catch (_) {}
    return 'Pulse Studio';
  }

  String _randomHex(int bytes) {
    final random = Random.secure();
    final buffer = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  bool _secureEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  bool _isLanAddress(InternetAddress? address) {
    if (address == null) return false;
    if (address.isLoopback || address.isLinkLocal) return true;
    if (address.type != InternetAddressType.IPv4) return false;
    final bytes = address.rawAddress;
    if (bytes.length != 4) return false;
    final a = bytes[0];
    final b = bytes[1];
    return a == 10 ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168);
  }
}
