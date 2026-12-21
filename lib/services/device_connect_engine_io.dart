import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../controllers/music_player_controller.dart';
import '../data/local_database.dart';
import 'device_connect_credential_store.dart';
import 'device_connect_models.dart';

const String _deviceIdSettingKey = 'lan_device_id';
const String _issuedTokensSettingKey = 'lan_issued_tokens';
const String _issuedNamesSettingKey = 'lan_issued_names';
const String _clientTokensSettingKey = 'lan_client_tokens';
const String _issuedTokensCredentialKey = 'issued_tokens';
const String _clientPairingsCredentialKey = 'client_pairings';
const String _discoveryAppId = 'pulse_studio';
const int _discoveryVersion = 1;
const int _maxBodyBytes = 4096;
const int _maxResponseBytes = 8192;
const int _challengeTtlSeconds = 30;
const int _maxDeviceNameLength = 64;
const int _maxPairingPromptsPerMinute = 5;
const Duration _pairingApprovalTimeout = Duration(seconds: 60);
const String _dhPrimeHex =
    'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1'
    '29024E088A67CC74020BBEA63B139B22514A08798E3404DD'
    'EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245'
    'E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED'
    'EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D'
    'C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F'
    '83655D23DCA3AD961C62F356208552BB9ED529077096966D'
    '670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B'
    'E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9'
    'DE2BCBF6955817183995497CEA956AE515D2261898FA0510'
    '15728E5A8AACAA68FFFFFFFFFFFFFFFF';
final BigInt _dhPrime = BigInt.parse(_dhPrimeHex, radix: 16);

class _HttpResult {
  const _HttpResult(this.status, this.data);

  final int status;
  final Map<String, dynamic>? data;
}

class _ClientPairing {
  const _ClientPairing({
    required this.token,
    required this.host,
    required this.port,
  });

  final String token;
  final String host;
  final int port;
}

class _PendingPairing {
  const _PendingPairing({
    required this.token,
    required this.deviceName,
    required this.createdAt,
  });

  final String token;
  final String deviceName;
  final DateTime createdAt;
}

class _CommandChallenge {
  const _CommandChallenge(this.deviceId, this.createdAt);

  final String deviceId;
  final DateTime createdAt;
}

enum _AckResult { confirmed, rejected, uncertain }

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
  final ValueNotifier<List<PairedPeer>> pairedPeers =
      ValueNotifier<List<PairedPeer>>(const []);

  /// Code shown on the requesting device while a pairing prompt is pending.
  final ValueNotifier<String?> pairingCode = ValueNotifier<String?>(null);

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
  final Map<String, String> _issuedNames = {};
  final Map<String, _ClientPairing> _clientPairings = {};
  final Map<String, _PendingPairing> _pendingPairings = {};
  final Map<String, _CommandChallenge> _challenges = {};
  final Map<String, List<DateTime>> _pairingPromptTimes = {};
  bool _approvalInFlight = false;
  bool _issuedTokensReadable = true;
  bool _clientPairingsReadable = true;
  int _networkGeneration = 0;
  Future<void> _grantQueue = Future<void>.value();

  /// Serializes granted-token changes so promotion, removal, and rollback
  /// cannot overwrite each other.
  Future<T> _withGrantLock<T>(Future<T> Function() action) {
    final next = _grantQueue.then((_) => action());
    _grantQueue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  bool get isSupported => !kIsWeb;

  String get deviceName {
    if (_deviceName.isNotEmpty) return _deviceName;
    return _clipDeviceName(_defaultDeviceName());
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
    _deviceName = _clipDeviceName(
      deviceNameOverride?.trim().isNotEmpty == true
          ? deviceNameOverride!.trim()
          : _defaultDeviceName(),
    );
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
    _networkGeneration++;
    _pendingPairings.clear();
    pairingCode.value = null;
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
        isPaired: _isBoundEndpoint(id, host, port),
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

  bool _isBoundEndpoint(String deviceId, String host, int port) {
    final pairing = _clientPairings[deviceId];
    return pairing != null && pairing.host == host && pairing.port == port;
  }

  void _updatePeerPaired(String deviceId, bool isPaired) {
    final peer = _peers[deviceId];
    if (peer == null) return;
    final bound = isPaired && _isBoundEndpoint(deviceId, peer.host, peer.port);
    if (peer.isPaired == bound) return;
    _peers[deviceId] = peer.copyWith(lastSeen: DateTime.now(), isPaired: bound);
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
      if (request.method == 'POST' && path == '/pair/ack') {
        await _handlePairAckRequest(request, response);
        return;
      }
      if (request.method == 'POST' && path == '/challenge') {
        await _handleChallengeRequest(request, response);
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
    final clientPublic = body['clientPublic'];
    if (deviceId is! String ||
        deviceId.isEmpty ||
        deviceId.length > 80 ||
        deviceName is! String ||
        deviceName.trim().isEmpty ||
        deviceName.length > _maxDeviceNameLength ||
        clientPublic is! String ||
        !_validDhPublicHex(clientPublic)) {
      await _sendJson(response, 400, {'error': 'invalid_device'});
      return;
    }
    final handler = _pairingHandler;
    if (handler == null) {
      await _sendJson(response, 403, {'error': 'pairing_unavailable'});
      return;
    }
    final remoteAddress =
        request.connectionInfo?.remoteAddress.address ?? 'unknown';
    if (_approvalInFlight || !_allowPairingPrompt(remoteAddress)) {
      await _sendJson(response, 429, {'error': 'pairing_rate_limited'});
      return;
    }
    final generation = _networkGeneration;
    final expiresAt = DateTime.now().add(_pairingApprovalTimeout);
    _approvalInFlight = true;
    bool approved = false;
    try {
      approved = await handler(
        DevicePairingRequest(
          deviceId: deviceId,
          deviceName: deviceName.trim(),
          pairingCode: _pairingCode(clientPublic),
          expiresAt: expiresAt,
        ),
      ).timeout(_pairingApprovalTimeout);
    } catch (_) {
      approved = false;
    } finally {
      _approvalInFlight = false;
    }
    if (!approved) {
      await _sendJson(response, 403, {'error': 'pairing_denied'});
      return;
    }
    if (generation != _networkGeneration) {
      await _sendJson(response, 403, {'error': 'pairing_cancelled'});
      return;
    }
    final token = _randomHex(32);
    final serverPrivate = _generateDhPrivateKey();
    final serverPublic = _dhPublicKey(serverPrivate);
    final sharedHex = _dhSharedHex(_dhShared(clientPublic, serverPrivate));
    final sharedBytes = utf8.encode(sharedHex);
    final encKey = _hmacBytes(sharedBytes, 'pulse-pair-enc');
    final macKey = _hmacBytes(sharedBytes, 'pulse-pair-mac');
    final nonce = _randomHex(16);
    final ciphertext = _sealToken(token, encKey, nonce);
    final mac = Hmac(sha256, macKey)
        .convert(
          utf8.encode(
            '$nonce|$clientPublic|$serverPublic|$_deviceId|$ciphertext',
          ),
        )
        .toString();
    _prunePendingPairings();
    final pending = _PendingPairing(
      token: token,
      deviceName: deviceName.trim(),
      createdAt: DateTime.now(),
    );
    _pendingPairings[deviceId] = pending;
    try {
      await _sendJson(response, 200, {
        'deviceId': _deviceId,
        'serverPublic': serverPublic,
        'nonce': nonce,
        'ciphertext': ciphertext,
        'mac': mac,
      });
    } catch (_) {
      if (identical(_pendingPairings[deviceId], pending)) {
        _pendingPairings.remove(deviceId);
      }
      rethrow;
    }
  }

  /// Promotes a pending pairing to the active grant only after the requester
  /// confirms it saved the new token. The previous grant stays active until
  /// then, so an interrupted handshake cannot lock out a working client.
  Future<void> _handlePairAckRequest(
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
    if (deviceId is! String || deviceId.isEmpty || deviceId.length > 80) {
      await _sendJson(response, 400, {'error': 'invalid_device'});
      return;
    }
    final pending = _pendingPairings[deviceId];
    final pendingProof = pending == null
        ? null
        : _openPairAck(deviceId, pending.token, body);
    if (pending != null && pendingProof != null) {
      final generation = _networkGeneration;
      final outcome = await _withGrantLock(() async {
        // The request may have waited behind a removal or control-off.
        if (!identical(_pendingPairings[deviceId], pending) ||
            generation != _networkGeneration) {
          return null;
        }
        final previousToken = _issuedTokens[deviceId];
        final previousName = _issuedNames[deviceId];
        _issuedTokens[deviceId] = pending.token;
        _issuedNames[deviceId] = pending.deviceName;
        void revert() {
          if (previousToken == null) {
            _issuedTokens.remove(deviceId);
          } else {
            _issuedTokens[deviceId] = previousToken;
          }
          if (previousName == null) {
            _issuedNames.remove(deviceId);
          } else {
            _issuedNames[deviceId] = previousName;
          }
        }

        try {
          await _persistIssuedTokens();
        } catch (_) {
          revert();
          _pendingPairings.remove(deviceId);
          return false;
        }
        if (generation != _networkGeneration) {
          // Control was turned off while the grant was being written.
          revert();
          try {
            await _persistIssuedTokens();
          } catch (_) {}
          _pendingPairings.remove(deviceId);
          return null;
        }
        _pendingPairings.remove(deviceId);
        return true;
      });
      if (outcome == null) {
        await _sendJson(response, 403, {'error': 'pairing_cancelled'});
        return;
      }
      if (!outcome) {
        await _sendJson(response, 500, {'error': 'persist_failed'});
        return;
      }
      await _persistTokenMap(_issuedNamesSettingKey, _issuedNames);
      _publishPairedPeers();
      await _sendJson(
        response,
        200,
        _sealEnvelope(
          pending.token,
          {
            'deviceId': _deviceId,
            'proof': _pairAckProof(pending.token, deviceId),
          },
          deviceId,
          'pair-ack-response',
        ),
      );
      return;
    }
    final active = _issuedTokens[deviceId];
    final activeProof = active == null
        ? null
        : _openPairAck(deviceId, active, body);
    if (active != null && activeProof != null) {
      // Idempotent retry after a lost acknowledgement response.
      await _sendJson(
        response,
        200,
        _sealEnvelope(
          active,
          {'deviceId': _deviceId, 'proof': _pairAckProof(active, deviceId)},
          deviceId,
          'pair-ack-response',
        ),
      );
      return;
    }
    await _sendJson(response, 403, {'error': 'pairing_not_pending'});
  }

  /// Decrypts and validates the sealed pair-ack payload for [token].
  String? _openPairAck(
    String deviceId,
    String token,
    Map<String, dynamic> body,
  ) {
    final payload = _openEnvelope(token, body, deviceId, 'pair-ack');
    if (payload == null) return null;
    final proof = payload['proof'];
    if (proof is! String ||
        !_secureEquals(_pairAckProof(token, deviceId), proof)) {
      return null;
    }
    return proof;
  }

  bool _allowPairingPrompt(String remoteAddress) {
    final now = DateTime.now();
    final cutoff = now.subtract(const Duration(minutes: 1));
    final recent = _pairingPromptTimes[remoteAddress] ?? <DateTime>[];
    recent.removeWhere((time) => time.isBefore(cutoff));
    if (recent.length >= _maxPairingPromptsPerMinute) {
      _pairingPromptTimes[remoteAddress] = recent;
      return false;
    }
    recent.add(now);
    _pairingPromptTimes[remoteAddress] = recent;
    return true;
  }

  String _clipDeviceName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return 'Pulse Studio';
    if (trimmed.length <= _maxDeviceNameLength) return trimmed;
    return trimmed.substring(0, _maxDeviceNameLength);
  }

  void _prunePendingPairings() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 90));
    _pendingPairings.removeWhere(
      (_, pending) => pending.createdAt.isBefore(cutoff),
    );
  }

  String _pairAckProof(String token, String deviceId) {
    return Hmac(
      sha256,
      utf8.encode(token),
    ).convert(utf8.encode('pair-ack\n$deviceId')).toString();
  }

  /// Short code shown in the player's approval prompt and on the requester.
  /// Both sides derive it from the requester's one-time public key.
  String _pairingCode(String clientPublicHex) {
    final digest = Hmac(
      sha256,
      utf8.encode('pulse-pair-code'),
    ).convert(utf8.encode(clientPublicHex.toLowerCase()));
    final bytes = digest.bytes;
    final value =
        (((bytes[0] * 256 + bytes[1]) * 256 + bytes[2]) * 256 + bytes[3]) %
        1000000;
    return value.toString().padLeft(6, '0');
  }

  Future<void> _handleChallengeRequest(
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
    final token = deviceId is String ? _issuedTokens[deviceId] : null;
    if (deviceId is! String || deviceId.isEmpty || token == null) {
      await _sendJson(response, 401, {'error': 'pairing_required'});
      return;
    }
    _pruneChallenges();
    while (_challenges.length >= 512) {
      _challenges.remove(_challenges.keys.first);
    }
    final nonce = _randomHex(16);
    _challenges[nonce] = _CommandChallenge(deviceId, DateTime.now());
    await _sendJson(response, 200, {
      'deviceId': _deviceId,
      'nonce': nonce,
      'mac': _challengeProof(token, deviceId, _deviceId, nonce),
    });
  }

  String _challengeProof(
    String token,
    String requesterId,
    String serverId,
    String nonce,
  ) {
    return Hmac(sha256, utf8.encode(token))
        .convert(utf8.encode('challenge\n$requesterId\n$serverId\n$nonce'))
        .toString();
  }

  Future<void> _handleCommandRequest(
    HttpRequest request,
    HttpResponse response,
  ) async {
    final deviceId = request.headers.value('x-pulse-device-id');
    final nonce = request.headers.value('x-pulse-nonce');
    final proof = request.headers.value('x-pulse-proof');
    final expected = deviceId == null ? null : _issuedTokens[deviceId];
    if (expected == null ||
        nonce == null ||
        nonce.isEmpty ||
        proof == null ||
        proof.isEmpty) {
      await _sendJson(response, 401, {'error': 'pairing_required'});
      return;
    }
    final challenge = _challenges[nonce];
    if (challenge == null ||
        challenge.deviceId != deviceId ||
        DateTime.now().difference(challenge.createdAt) >
            const Duration(seconds: _challengeTtlSeconds)) {
      await _sendJson(response, 401, {'error': 'pairing_required'});
      return;
    }
    if (!_isJsonRequest(request)) {
      await _sendJson(response, 415, {'error': 'json_required'});
      return;
    }
    final bodyBytes = await _readBodyBytes(request);
    if (bodyBytes == null) {
      await _sendJson(response, 400, {'error': 'invalid_body'});
      return;
    }
    final bodyHash = sha256.convert(bodyBytes).toString();
    final expectedProof = Hmac(
      sha256,
      utf8.encode(expected),
    ).convert(utf8.encode('command\n$deviceId\n$nonce\n$bodyHash')).toString();
    if (!_secureEquals(expectedProof, proof)) {
      await _sendJson(response, 401, {'error': 'pairing_required'});
      return;
    }
    // A valid proof consumes the nonce; only one concurrent request can win.
    if (_challenges.remove(nonce) == null) {
      await _sendJson(response, 401, {'error': 'pairing_required'});
      return;
    }
    Map<String, dynamic>? envelope;
    try {
      final decoded = jsonDecode(utf8.decode(bodyBytes));
      if (decoded is Map<String, dynamic>) {
        envelope = decoded;
      } else if (decoded is Map) {
        envelope = Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
    if (envelope == null) {
      await _sendJson(response, 400, {'error': 'invalid_body'});
      return;
    }
    final body = _openEnvelope(
      expected,
      envelope,
      '$deviceId\n$nonce',
      'command',
    );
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
    await _sendJson(
      response,
      200,
      _sealEnvelope(
        expected,
        {'ok': true, 'deviceId': _deviceId},
        '$deviceId\n$nonce',
        'command-response',
      ),
    );
  }

  bool _isJsonRequest(HttpRequest request) {
    return request.headers.contentType?.mimeType == 'application/json';
  }

  Future<List<int>?> _readBodyBytes(HttpRequest request) async {
    if (request.contentLength > _maxBodyBytes) return null;
    final chunks = <int>[];
    await for (final chunk in request) {
      if (chunks.length + chunk.length > _maxBodyBytes) return null;
      chunks.addAll(chunk);
    }
    return chunks;
  }

  Future<Map<String, dynamic>?> _readJsonBody(HttpRequest request) async {
    final chunks = await _readBodyBytes(request);
    if (chunks == null) return null;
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
    final host = device.host;
    final port = device.port;
    final clientPrivate = _generateDhPrivateKey();
    final clientPublic = _dhPublicKey(clientPrivate);
    final code = _pairingCode(clientPublic);
    pairingCode.value = code;
    try {
      final result = await _postJson(
        Uri(scheme: 'http', host: host, port: port, path: '/pair'),
        {
          'deviceId': _deviceId,
          'deviceName': deviceName,
          'clientPublic': clientPublic,
        },
        timeout: const Duration(seconds: 65),
      );
      final data = result?.data;
      final peerId = data?['deviceId'];
      final serverPublic = data?['serverPublic'];
      final nonce = data?['nonce'];
      final ciphertext = data?['ciphertext'];
      final mac = data?['mac'];
      if (result?.status != 200 ||
          peerId != device.id ||
          serverPublic is! String ||
          !_validDhPublicHex(serverPublic) ||
          nonce is! String ||
          nonce.isEmpty ||
          ciphertext is! String ||
          ciphertext.isEmpty ||
          mac is! String ||
          mac.isEmpty) {
        return false;
      }
      final sharedHex = _dhSharedHex(_dhShared(serverPublic, clientPrivate));
      final sharedBytes = utf8.encode(sharedHex);
      final encKey = _hmacBytes(sharedBytes, 'pulse-pair-enc');
      final macKey = _hmacBytes(sharedBytes, 'pulse-pair-mac');
      final expectedMac = Hmac(sha256, macKey)
          .convert(
            utf8.encode(
              '$nonce|$clientPublic|$serverPublic|${device.id}|$ciphertext',
            ),
          )
          .toString();
      if (!_secureEquals(expectedMac, mac)) return false;
      final token = _openToken(ciphertext, encKey, nonce);
      if (token == null) return false;
      final previous = _clientPairings[device.id];
      final pairing = _ClientPairing(token: token, host: host, port: port);
      _clientPairings[device.id] = pairing;
      try {
        await _persistClientPairings();
      } catch (_) {
        _restoreClientPairing(device.id, previous);
        return false;
      }
      final ack = await _ackPairing(device.id, pairing);
      if (ack == _AckResult.confirmed) {
        _updatePeerPaired(device.id, true);
        return true;
      }
      if (ack == _AckResult.rejected) {
        _restoreClientPairing(device.id, previous);
        try {
          await _persistClientPairings();
        } catch (_) {}
        _updatePeerPaired(device.id, previous != null);
        return false;
      }
      // Delivery is uncertain: the receiver may already have committed the new
      // token. Keep the new grant so the next command can confirm it instead
      // of losing the grant of a working pair.
      _updatePeerPaired(device.id, true);
      return false;
    } finally {
      if (pairingCode.value == code) pairingCode.value = null;
    }
  }

  void _restoreClientPairing(String deviceId, _ClientPairing? previous) {
    if (previous == null) {
      _clientPairings.remove(deviceId);
    } else {
      _clientPairings[deviceId] = previous;
    }
  }

  Future<_AckResult> _ackPairing(String peerId, _ClientPairing pairing) async {
    final requesterId = _deviceId;
    final proof = _pairAckProof(pairing.token, requesterId);
    final body = {
      'deviceId': requesterId,
      ..._sealEnvelope(
        pairing.token,
        {'proof': proof},
        requesterId,
        'pair-ack',
      ),
    };
    for (var attempt = 0; attempt < 2; attempt++) {
      final result = await _postJson(
        Uri(
          scheme: 'http',
          host: pairing.host,
          port: pairing.port,
          path: '/pair/ack',
        ),
        body,
      );
      if (result == null) continue;
      if (result.status != 200) return _AckResult.rejected;
      final data = result.data;
      if (data == null) return _AckResult.uncertain;
      final opened = _openEnvelope(
        pairing.token,
        data,
        requesterId,
        'pair-ack-response',
      );
      if (opened == null || opened['deviceId'] != peerId) {
        return _AckResult.uncertain;
      }
      final echoed = opened['proof'];
      if (echoed is! String || !_secureEquals(echoed, proof)) {
        return _AckResult.uncertain;
      }
      return _AckResult.confirmed;
    }
    return _AckResult.uncertain;
  }

  Future<bool> sendCommand(
    RemoteDevice device,
    String action, {
    double? value,
  }) async {
    var pairing = _clientPairings[device.id];
    if (pairing == null) {
      if (!await pairDevice(device)) return false;
      pairing = _clientPairings[device.id];
      if (pairing == null) return false;
    }
    if (pairing.host != device.host || pairing.port != device.port) {
      if (!await _rebindClientPairing(device, pairing)) {
        _updatePeerPaired(device.id, false);
        return false;
      }
      final rebound = _clientPairings[device.id];
      if (rebound == null) return false;
      pairing = rebound;
    }
    var active = pairing;
    for (var attempt = 0; attempt < 2; attempt++) {
      final body = <String, dynamic>{'action': action, 'value': ?value};
      final challenge = await _postJson(
        Uri(
          scheme: 'http',
          host: active.host,
          port: active.port,
          path: '/challenge',
        ),
        {'deviceId': _deviceId},
      );
      final nonce = challenge?.data?['nonce'];
      final challengeMac = challenge?.data?['mac'];
      final challengePeerId = challenge?.data?['deviceId'];
      _HttpResult? result;
      if (challenge?.status == 200 &&
          nonce is String &&
          nonce.isNotEmpty &&
          challengePeerId == device.id &&
          challengeMac is String &&
          _secureEquals(
            challengeMac,
            _challengeProof(active.token, _deviceId, device.id, nonce),
          )) {
        final envelope = _sealEnvelope(
          active.token,
          body,
          '$_deviceId\n$nonce',
          'command',
        );
        final envelopeBytes = utf8.encode(jsonEncode(envelope));
        final bodyHash = sha256.convert(envelopeBytes).toString();
        final proof = Hmac(sha256, utf8.encode(active.token))
            .convert(utf8.encode('command\n$_deviceId\n$nonce\n$bodyHash'))
            .toString();
        result = await _postJson(
          Uri(
            scheme: 'http',
            host: active.host,
            port: active.port,
            path: '/command',
          ),
          envelope,
          encodedBody: envelopeBytes,
          headers: {
            'x-pulse-device-id': _deviceId,
            'x-pulse-nonce': nonce,
            'x-pulse-proof': proof,
          },
        );
        if (result?.status == 200 && result?.data != null) {
          final responseEnvelope = _openEnvelope(
            active.token,
            result!.data!,
            '$_deviceId\n$nonce',
            'command-response',
          );
          if (responseEnvelope != null &&
              responseEnvelope['ok'] == true &&
              responseEnvelope['deviceId'] == device.id) {
            _updatePeerPaired(device.id, true);
            return true;
          }
        }
      }
      final authFailed = challenge?.status == 401 || result?.status == 401;
      if (authFailed && attempt == 0) {
        // The receiver may hold a pending grant whose acknowledgement was lost.
        if (await _ackPairing(device.id, active) == _AckResult.confirmed) {
          continue;
        }
        _clientPairings.remove(device.id);
        try {
          await _persistClientPairings();
        } catch (_) {}
        _updatePeerPaired(device.id, false);
        if (!await pairDevice(device)) return false;
        final renewed = _clientPairings[device.id];
        if (renewed == null) return false;
        active = renewed;
        continue;
      }
      return false;
    }
    return false;
  }

  /// Re-points a saved grant at a new host/port only after the endpoint proves
  /// it holds the paired token.
  Future<bool> _rebindClientPairing(
    RemoteDevice device,
    _ClientPairing pairing,
  ) async {
    final challenge = await _postJson(
      Uri(
        scheme: 'http',
        host: device.host,
        port: device.port,
        path: '/challenge',
      ),
      {'deviceId': _deviceId},
    );
    final nonce = challenge?.data?['nonce'];
    final challengeMac = challenge?.data?['mac'];
    final challengePeerId = challenge?.data?['deviceId'];
    if (challenge?.status != 200 ||
        nonce is! String ||
        nonce.isEmpty ||
        challengePeerId != device.id ||
        challengeMac is! String ||
        !_secureEquals(
          challengeMac,
          _challengeProof(pairing.token, _deviceId, device.id, nonce),
        )) {
      return false;
    }
    _clientPairings[device.id] = _ClientPairing(
      token: pairing.token,
      host: device.host,
      port: device.port,
    );
    try {
      await _persistClientPairings();
    } catch (_) {
      _restoreClientPairing(device.id, pairing);
      return false;
    }
    _updatePeerPaired(device.id, true);
    return true;
  }

  Future<_HttpResult?> _postJson(
    Uri uri,
    Map<String, dynamic> body, {
    List<int>? encodedBody,
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.headers.contentType = ContentType.json;
      headers?.forEach(request.headers.set);
      request.add(encodedBody ?? utf8.encode(jsonEncode(body)));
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

  DeviceConnectCredentialStore get _credentials =>
      DeviceConnectCredentialStore.instance;

  Future<void> _loadTokens() async {
    await _migrateLegacyCredentials();
    final issued = await _readSecureTokenMap(_issuedTokensCredentialKey);
    _issuedTokensReadable = issued != null;
    _issuedTokens
      ..clear()
      ..addAll(issued ?? const <String, String>{});
    _issuedNames
      ..clear()
      ..addAll(await _readTokenMap(_issuedNamesSettingKey))
      ..removeWhere((deviceId, _) => !_issuedTokens.containsKey(deviceId));
    final clients = await _readClientPairings();
    _clientPairingsReadable = clients != null;
    _clientPairings
      ..clear()
      ..addAll(clients ?? const <String, _ClientPairing>{});
    _publishPairedPeers();
  }

  /// Moves tokens written by older builds out of `app_settings` (and out of
  /// workspace copies on the next sync).
  Future<void> _migrateLegacyCredentials() async {
    var removed = false;
    final legacyIssued = await LocalDatabase.instance.getSetting(
      _issuedTokensSettingKey,
    );
    if (legacyIssued != null && legacyIssued.isNotEmpty) {
      try {
        if (await _credentials.read(_issuedTokensCredentialKey) == null) {
          await _credentials.write(_issuedTokensCredentialKey, legacyIssued);
        }
        await LocalDatabase.instance.removeSetting(_issuedTokensSettingKey);
        removed = true;
      } catch (_) {}
    }
    final legacyClients = await LocalDatabase.instance.getSetting(
      _clientTokensSettingKey,
    );
    if (legacyClients != null && legacyClients.isNotEmpty) {
      try {
        if (await _credentials.read(_clientPairingsCredentialKey) == null) {
          await _credentials.write(_clientPairingsCredentialKey, legacyClients);
        }
        await LocalDatabase.instance.removeSetting(_clientTokensSettingKey);
        removed = true;
      } catch (_) {}
    }
    if (removed) {
      try {
        await LocalDatabase.instance.syncToWorkspace();
      } catch (_) {}
    }
  }

  Future<Map<String, String>?> _readSecureTokenMap(String name) async {
    final String? raw;
    try {
      raw = await _credentials.read(name);
    } catch (error) {
      debugPrint('[DeviceConnect] credential read failed for $name: $error');
      return null;
    }
    if (raw == null || raw.isEmpty) return {};
    try {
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

  Future<void> _persistIssuedTokens() async {
    if (!_issuedTokensReadable) {
      throw StateError('stored grants could not be loaded');
    }
    await _credentials.write(
      _issuedTokensCredentialKey,
      jsonEncode(_issuedTokens),
    );
  }

  /// Removes this device's approval for [deviceId] and invalidates its token.
  /// Returns false when the stored grant could not be updated.
  Future<bool> revokePairing(String deviceId) {
    return _withGrantLock(() async {
      final previousToken = _issuedTokens[deviceId];
      if (previousToken == null) return true;
      final previousName = _issuedNames[deviceId];
      _issuedTokens.remove(deviceId);
      _issuedNames.remove(deviceId);
      _pendingPairings.remove(deviceId);
      _challenges.removeWhere((_, challenge) => challenge.deviceId == deviceId);
      try {
        await _persistIssuedTokens();
      } catch (_) {
        _issuedTokens[deviceId] = previousToken;
        if (previousName != null) _issuedNames[deviceId] = previousName;
        _publishPairedPeers();
        return false;
      }
      await _persistTokenMap(_issuedNamesSettingKey, _issuedNames);
      _publishPairedPeers();
      return true;
    });
  }

  void _publishPairedPeers() {
    final peers =
        [
          for (final deviceId in _issuedTokens.keys)
            PairedPeer(
              deviceId: deviceId,
              deviceName: _issuedNames[deviceId] ?? deviceId,
            ),
        ]..sort(
          (a, b) =>
              a.deviceName.toLowerCase().compareTo(b.deviceName.toLowerCase()),
        );
    pairedPeers.value = List<PairedPeer>.unmodifiable(peers);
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

  Future<Map<String, _ClientPairing>?> _readClientPairings() async {
    try {
      final raw = await _credentials.read(_clientPairingsCredentialKey);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final result = <String, _ClientPairing>{};
      decoded.forEach((id, value) {
        if (id is! String || value is! Map) return;
        final token = value['token'];
        final host = value['host'];
        final port = value['port'];
        if (token is String &&
            token.isNotEmpty &&
            host is String &&
            host.isNotEmpty &&
            port is int &&
            port >= 1 &&
            port <= 65535) {
          result[id] = _ClientPairing(token: token, host: host, port: port);
        }
      });
      return result;
    } catch (error) {
      debugPrint('[DeviceConnect] client pairing read failed: $error');
      return null;
    }
  }

  Future<void> _persistClientPairings() async {
    if (!_clientPairingsReadable) {
      throw StateError('stored pairings could not be loaded');
    }
    await _credentials.write(
      _clientPairingsCredentialKey,
      jsonEncode({
        for (final entry in _clientPairings.entries)
          entry.key: {
            'token': entry.value.token,
            'host': entry.value.host,
            'port': entry.value.port,
          },
      }),
    );
  }

  String _defaultDeviceName() {
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) return host;
    } catch (_) {}
    return 'Pulse Studio';
  }

  void _pruneChallenges() {
    final cutoff = DateTime.now().subtract(
      const Duration(seconds: _challengeTtlSeconds),
    );
    _challenges.removeWhere(
      (_, challenge) => challenge.createdAt.isBefore(cutoff),
    );
  }

  BigInt _generateDhPrivateKey() {
    return BigInt.parse(_randomHex(32), radix: 16) | BigInt.one;
  }

  bool _validDhPublicHex(String hex) {
    if (hex.length < 2 ||
        hex.length > 512 ||
        !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) {
      return false;
    }
    final value = BigInt.parse(hex, radix: 16);
    return value > BigInt.one && value < _dhPrime - BigInt.one;
  }

  String _dhPublicKey(BigInt privateKey) {
    final publicKey = BigInt.two.modPow(privateKey, _dhPrime);
    return publicKey.toRadixString(16).padLeft(512, '0');
  }

  BigInt _dhShared(String peerPublicHex, BigInt privateKey) {
    return BigInt.parse(peerPublicHex, radix: 16).modPow(privateKey, _dhPrime);
  }

  String _dhSharedHex(BigInt shared) {
    return shared.toRadixString(16).padLeft(512, '0');
  }

  List<int> _hmacBytes(List<int> key, String message) {
    return Hmac(sha256, key).convert(utf8.encode(message)).bytes;
  }

  Map<String, dynamic> _sealEnvelope(
    String token,
    Map<String, dynamic> payload,
    String aad,
    String domain,
  ) {
    final encKey = _hmacBytes(utf8.encode(token), 'pulse-$domain-enc');
    final macKey = _hmacBytes(utf8.encode(token), 'pulse-$domain-mac');
    final nonce = _randomHex(16);
    final cipher = _xorStream(utf8.encode(jsonEncode(payload)), encKey, nonce);
    final ciphertext = base64.encode(cipher);
    final mac = Hmac(
      sha256,
      macKey,
    ).convert(utf8.encode('$domain\n$aad\n$nonce\n$ciphertext')).toString();
    return {'nonce': nonce, 'ciphertext': ciphertext, 'mac': mac};
  }

  Map<String, dynamic>? _openEnvelope(
    String token,
    Map<String, dynamic> envelope,
    String aad,
    String domain,
  ) {
    final nonce = envelope['nonce'];
    final ciphertext = envelope['ciphertext'];
    final mac = envelope['mac'];
    if (nonce is! String ||
        nonce.isEmpty ||
        ciphertext is! String ||
        ciphertext.isEmpty ||
        ciphertext.length > _maxResponseBytes ||
        mac is! String ||
        mac.isEmpty) {
      return null;
    }
    final macKey = _hmacBytes(utf8.encode(token), 'pulse-$domain-mac');
    final expectedMac = Hmac(
      sha256,
      macKey,
    ).convert(utf8.encode('$domain\n$aad\n$nonce\n$ciphertext')).toString();
    if (!_secureEquals(expectedMac, mac)) return null;
    try {
      final encKey = _hmacBytes(utf8.encode(token), 'pulse-$domain-enc');
      final plain = _xorStream(base64.decode(ciphertext), encKey, nonce);
      final decoded = jsonDecode(utf8.decode(plain));
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }

  List<int> _xorStream(List<int> input, List<int> key, String nonce) {
    final output = <int>[];
    for (var counter = 0; output.length < input.length; counter++) {
      final block = _hmacBytes(key, '$nonce:$counter');
      for (final byte in block) {
        if (output.length < input.length) {
          output.add(byte ^ input[output.length]);
        }
      }
    }
    return output;
  }

  String _sealToken(String token, List<int> encKey, String nonce) {
    return base64.encode(_xorStream(utf8.encode(token), encKey, nonce));
  }

  String? _openToken(String sealed, List<int> encKey, String nonce) {
    try {
      final input = base64.decode(sealed);
      if (input.isEmpty || input.length > 256) return null;
      final output = <int>[];
      for (var counter = 0; output.length < input.length; counter++) {
        final block = _hmacBytes(encKey, '$nonce:$counter');
        for (final byte in block) {
          if (output.length < input.length) {
            output.add(byte ^ input[output.length]);
          }
        }
      }
      final token = utf8.decode(output);
      return token.isEmpty ? null : token;
    } catch (_) {
      return null;
    }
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
