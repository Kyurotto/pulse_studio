import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/services/device_connect_credential_store.dart';
import 'package:music/services/device_connect_engine_io.dart';
import 'package:music/services/device_connect_models.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingController extends MusicPlayerController {
  final List<String> calls = [];

  @override
  void play() => calls.add('play');

  @override
  void pause() => calls.add('pause');

  @override
  void togglePlayPause() => calls.add('toggle');

  @override
  void next({bool fromCompletion = false}) => calls.add('next');

  @override
  void previous() => calls.add('previous');

  @override
  void seekTo(Duration position) =>
      calls.add('seek:${position.inMilliseconds}');

  @override
  void setVolume(double val) => calls.add('volume:$val');
}

class _MemoryCredentialStore extends DeviceConnectCredentialStore {
  final Map<String, String> values = {};
  final Set<String> failingWrites = {};
  final Set<String> failingReads = {};
  String? gatedWrite;
  Completer<void>? writeGate;

  @override
  Future<String?> read(String name) async {
    if (failingReads.contains(name)) {
      throw StateError('read failed: $name');
    }
    return values[name];
  }

  @override
  Future<void> write(String name, String value) async {
    if (failingWrites.contains(name)) {
      throw StateError('write failed: $name');
    }
    if (gatedWrite == name) {
      gatedWrite = null;
      final gate = writeGate;
      writeGate = null;
      await gate?.future;
    }
    values[name] = value;
  }

  @override
  Future<void> delete(String name) async {
    values.remove(name);
  }
}

Map<String, dynamic> _sealTestEnvelope(
  String token,
  Map<String, dynamic> payload,
  String aad,
  String domain,
) {
  List<int> hmacBytes(List<int> key, String message) =>
      Hmac(sha256, key).convert(utf8.encode(message)).bytes;
  final encKey = hmacBytes(utf8.encode(token), 'pulse-$domain-enc');
  final macKey = hmacBytes(utf8.encode(token), 'pulse-$domain-mac');
  const nonce = '00112233445566778899aabbccddeeff';
  final input = utf8.encode(jsonEncode(payload));
  final output = <int>[];
  for (var counter = 0; output.length < input.length; counter++) {
    final block = hmacBytes(encKey, '$nonce:$counter');
    for (final byte in block) {
      if (output.length < input.length) {
        output.add(byte ^ input[output.length]);
      }
    }
  }
  final ciphertext = base64.encode(output);
  final mac = Hmac(
    sha256,
    macKey,
  ).convert(utf8.encode('$domain\n$aad\n$nonce\n$ciphertext')).toString();
  return {'nonce': nonce, 'ciphertext': ciphertext, 'mac': mac};
}

Future<int> _freeUdpPort() async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  socket.close();
  return port;
}

/// Forwards HTTP to a real host, but drops the `/pair/ack` response so the
/// requester cannot tell whether the host committed the grant.
class _DropAckResponseProxy {
  _DropAckResponseProxy(this.targetPort);

  final int targetPort;
  HttpServer? _server;
  final HttpClient _client = HttpClient();

  int get port => _server!.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen((request) async {
      try {
        final body = await utf8.decoder.bind(request).join();
        final upstream = await _client.postUrl(
          Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: targetPort,
            path: request.uri.path,
          ),
        );
        request.headers.forEach((name, values) {
          if (name == 'host' || name == 'content-length') return;
          for (final value in values) {
            upstream.headers.add(name, value);
          }
        });
        upstream.write(body);
        final response = await upstream.close();
        final text = await utf8.decoder.bind(response).join();
        if (request.uri.path == '/pair/ack') {
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          socket.destroy();
          return;
        }
        request.response.statusCode = response.statusCode;
        request.response.headers.contentType = ContentType.json;
        request.response.write(text);
        await request.response.close();
      } catch (_) {
        try {
          await request.response.close();
        } catch (_) {}
      }
    });
  }

  Future<void> close() async {
    _client.close(force: true);
    await _server?.close(force: true);
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting${reason == null ? '' : ' for $reason'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 40));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late _RecordingController hostController;
  late _RecordingController clientController;
  DeviceConnectEngine? host;
  DeviceConnectEngine? client;
  late _MemoryCredentialStore credentialStore;

  setUp(() async {
    HttpOverrides.global = null;
    credentialStore = _MemoryCredentialStore();
    DeviceConnectCredentialStore.instance = credentialStore;
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    LocalDatabase.setDatabaseForTesting(db);
    hostController = _RecordingController();
    clientController = _RecordingController();
  });

  tearDown(() async {
    await host?.shutdown();
    await client?.shutdown();
    hostController.dispose();
    clientController.dispose();
    LocalDatabase.setDatabaseForTesting(null);
    await db.close();
  });

  test(
    'discovers visible peers, pairs with approval, and sends allowlisted commands',
    () async {
      var hostPort = await _freeUdpPort();
      var clientPort = await _freeUdpPort();
      while (clientPort == hostPort) {
        clientPort = await _freeUdpPort();
      }

      final hostEngine = host = DeviceConnectEngine(
        discoveryPort: hostPort,
        announcePort: clientPort,
        broadcastAddress: '127.0.0.1',
        announceInterval: const Duration(milliseconds: 100),
        peerTimeout: const Duration(seconds: 2),
        deviceNameOverride: 'Host Studio',
        deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
        allowNetworkInTests: true,
      );
      final clientEngine = client = DeviceConnectEngine(
        discoveryPort: clientPort,
        announcePort: hostPort,
        broadcastAddress: '127.0.0.1',
        announceInterval: const Duration(milliseconds: 100),
        peerTimeout: const Duration(seconds: 2),
        deviceNameOverride: 'Client Studio',
        deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
        allowNetworkInTests: true,
      );
      final requests = <DevicePairingRequest>[];
      hostEngine.setPairingHandler((request) async {
        requests.add(request);
        return true;
      });

      await hostEngine.start(
        hostController,
        connectEnabled: true,
        localVisibilityEnabled: true,
      );
      await clientEngine.start(
        clientController,
        connectEnabled: true,
        localVisibilityEnabled: false,
      );
      expect(hostEngine.debugHttpPort, isNotNull);
      expect(clientEngine.debugHttpPort, isNotNull);

      await _waitUntil(
        () => clientEngine.devices.value.any((d) => d.name == 'Host Studio'),
        reason: 'client to discover host',
      );
      final hostDevice = clientEngine.devices.value.firstWhere(
        (d) => d.name == 'Host Studio',
      );
      expect(hostDevice.isPaired, isFalse);
      expect(hostDevice.port, hostEngine.debugHttpPort);
      // The hidden client does not advertise itself.
      expect(hostEngine.devices.value, isEmpty);

      expect(await clientEngine.pairDevice(hostDevice), isTrue);
      expect(requests, hasLength(1));
      expect(requests.single.deviceName, 'Client Studio');
      expect(requests.single.deviceId, clientEngine.debugDeviceId);
      expect(
        clientEngine.devices.value
            .firstWhere((d) => d.id == hostDevice.id)
            .isPaired,
        isTrue,
      );

      expect(
        await clientEngine.sendCommand(hostDevice, 'volume', value: 0.42),
        isTrue,
      );
      expect(hostController.calls, ['volume:0.42']);
      expect(requests, hasLength(1), reason: 'paired command reuses token');

      expect(
        await clientEngine.sendCommand(hostDevice, 'seek', value: 4200),
        isTrue,
      );
      expect(await clientEngine.sendCommand(hostDevice, 'toggle'), isTrue);
      expect(await clientEngine.sendCommand(hostDevice, 'previous'), isTrue);
      expect(await clientEngine.sendCommand(hostDevice, 'next'), isTrue);
      expect(hostController.calls, [
        'volume:0.42',
        'seek:4200',
        'toggle',
        'previous',
        'next',
      ]);

      expect(await clientEngine.sendCommand(hostDevice, 'delete_all'), isFalse);
      expect(hostController.calls, hasLength(5));

      // Unauthenticated command requests are rejected.
      final http = HttpClient();
      try {
        final request = await http.postUrl(
          Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: hostEngine.debugHttpPort!,
            path: '/command',
          ),
        );
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({'action': 'next'}));
        final response = await request.close();
        expect(response.statusCode, 401);
        await response.drain<void>();
      } finally {
        http.close(force: true);
      }
      expect(hostController.calls, hasLength(5));
    },
  );

  test('denied pairing does not issue a client token', () async {
    final hostPort = await _freeUdpPort();
    var clientPort = await _freeUdpPort();
    while (clientPort == hostPort) {
      clientPort = await _freeUdpPort();
    }
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: hostPort,
      announcePort: clientPort,
      broadcastAddress: '127.0.0.1',
      announceInterval: const Duration(milliseconds: 100),
      peerTimeout: const Duration(seconds: 2),
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: clientPort,
      announcePort: hostPort,
      broadcastAddress: '127.0.0.1',
      announceInterval: const Duration(milliseconds: 100),
      peerTimeout: const Duration(seconds: 2),
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    hostEngine.setPairingHandler((request) async => false);

    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    await _waitUntil(
      () => clientEngine.devices.value.any((d) => d.name == 'Host Studio'),
      reason: 'client to discover host',
    );
    final hostDevice = clientEngine.devices.value.firstWhere(
      (d) => d.name == 'Host Studio',
    );

    expect(await clientEngine.pairDevice(hostDevice), isFalse);
    expect(
      clientEngine.devices.value
          .firstWhere((d) => d.id == hostDevice.id)
          .isPaired,
      isFalse,
    );
    expect(await clientEngine.sendCommand(hostDevice, 'next'), isFalse);
    expect(hostController.calls, isEmpty);

    await hostEngine.update(
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    expect(hostEngine.debugHttpPort, isNull);
    expect(hostEngine.debugDiscoveryPort, isNull);
    await hostEngine.update(
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    expect(hostEngine.debugHttpPort, isNotNull);
    expect(hostEngine.debugDiscoveryPort, isNotNull);
  });

  test(
    'a spoofed discovery record cannot move a saved pairing to a new endpoint',
    () async {
      var hostPort = await _freeUdpPort();
      var clientPort = await _freeUdpPort();
      while (clientPort == hostPort) {
        clientPort = await _freeUdpPort();
      }
      final hostEngine = host = DeviceConnectEngine(
        discoveryPort: hostPort,
        announcePort: clientPort,
        broadcastAddress: '127.0.0.1',
        announceInterval: const Duration(milliseconds: 100),
        peerTimeout: const Duration(seconds: 5),
        deviceNameOverride: 'Host Studio',
        deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
        allowNetworkInTests: true,
      );
      final clientEngine = client = DeviceConnectEngine(
        discoveryPort: clientPort,
        announcePort: hostPort,
        broadcastAddress: '127.0.0.1',
        announceInterval: const Duration(milliseconds: 100),
        peerTimeout: const Duration(seconds: 5),
        deviceNameOverride: 'Client Studio',
        deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
        allowNetworkInTests: true,
      );
      hostEngine.setPairingHandler((request) async => true);

      await hostEngine.start(
        hostController,
        connectEnabled: true,
        localVisibilityEnabled: true,
      );
      await clientEngine.start(
        clientController,
        connectEnabled: true,
        localVisibilityEnabled: false,
      );
      await _waitUntil(
        () => clientEngine.devices.value.any((d) => d.name == 'Host Studio'),
        reason: 'client to discover host',
      );
      final hostDevice = clientEngine.devices.value.firstWhere(
        (d) => d.name == 'Host Studio',
      );
      expect(await clientEngine.pairDevice(hostDevice), isTrue);
      final pairedId = hostDevice.id;

      // Stop the real host announcing so only the spoofed record is visible.
      await hostEngine.update(
        connectEnabled: true,
        localVisibilityEnabled: false,
      );

      final fakeRequests = <String>[];
      final fakeServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      fakeServer.listen((request) async {
        fakeRequests.add(request.uri.path);
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'token': 'attacker-token',
            'deviceId': 'ffffffffffffffffffffffff',
          }),
        );
        await request.response.close();
      });

      final spoofSocket = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      try {
        spoofSocket.send(
          utf8.encode(
            jsonEncode({
              'app': 'pulse_studio',
              'v': 1,
              'id': pairedId,
              'name': 'Spoofed Studio',
              'port': fakeServer.port,
            }),
          ),
          InternetAddress.loopbackIPv4,
          clientEngine.debugDiscoveryPort!,
        );

        await _waitUntil(
          () => clientEngine.devices.value.any(
            (d) => d.id == pairedId && d.port == fakeServer.port,
          ),
          reason: 'client to accept the spoofed discovery record',
        );
        final spoofed = clientEngine.devices.value.firstWhere(
          (d) => d.id == pairedId,
        );
        expect(spoofed.isPaired, isFalse);

        // The saved credential is not sent to the new endpoint: only a
        // verification challenge is tried, and the endpoint cannot answer it.
        expect(await clientEngine.sendCommand(spoofed, 'toggle'), isFalse);
        expect(hostController.calls, isEmpty);
        expect(fakeRequests, ['/challenge']);

        // Pairing success is bound to the peer's own device ID.
        expect(await clientEngine.pairDevice(spoofed), isFalse);
        expect(fakeRequests, ['/challenge', '/pair']);
        expect(
          clientEngine.devices.value
              .firstWhere((d) => d.id == pairedId)
              .isPaired,
          isFalse,
        );

        // The original pairing still targets the real host.
        expect(await clientEngine.sendCommand(hostDevice, 'next'), isTrue);
        expect(hostController.calls, ['next']);
      } finally {
        spoofSocket.close();
        await fakeServer.close(force: true);
      }
    },
  );

  test('revoking a pairing withdraws only that peer grant', () async {
    var hostPort = await _freeUdpPort();
    var clientPort = await _freeUdpPort();
    while (clientPort == hostPort) {
      clientPort = await _freeUdpPort();
    }
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: hostPort,
      announcePort: clientPort,
      broadcastAddress: '127.0.0.1',
      announceInterval: const Duration(milliseconds: 100),
      peerTimeout: const Duration(seconds: 2),
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: clientPort,
      announcePort: hostPort,
      broadcastAddress: '127.0.0.1',
      announceInterval: const Duration(milliseconds: 100),
      peerTimeout: const Duration(seconds: 2),
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    var allowPairing = true;
    hostEngine.setPairingHandler((request) async => allowPairing);
    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    await _waitUntil(
      () => clientEngine.devices.value.any((d) => d.name == 'Host Studio'),
      reason: 'client to discover host',
    );
    final hostDevice = clientEngine.devices.value.firstWhere(
      (d) => d.name == 'Host Studio',
    );
    expect(await clientEngine.pairDevice(hostDevice), isTrue);
    expect(hostEngine.pairedPeers.value, hasLength(1));
    expect(
      hostEngine.pairedPeers.value.single.deviceId,
      clientEngine.debugDeviceId,
    );
    expect(hostEngine.pairedPeers.value.single.deviceName, 'Client Studio');
    expect(await clientEngine.sendCommand(hostDevice, 'toggle'), isTrue);
    expect(hostController.calls, ['toggle']);

    allowPairing = false;
    await hostEngine.revokePairing(clientEngine.debugDeviceId);
    expect(hostEngine.pairedPeers.value, isEmpty);

    // The old grant no longer gets a challenge or runs a command.
    expect(await clientEngine.sendCommand(hostDevice, 'next'), isFalse);
    expect(hostController.calls, ['toggle']);
  });

  test(
    'pairing tokens migrate out of app_settings into secure storage',
    () async {
      await LocalDatabase.instance.saveSetting(
        'lan_issued_tokens',
        jsonEncode({'dddddddddddddddddddddddd': 'issued-token'}),
      );
      await LocalDatabase.instance.saveSetting(
        'lan_client_tokens',
        jsonEncode({
          'eeeeeeeeeeeeeeeeeeeeeeee': {
            'token': 'client-token',
            'host': '127.0.0.1',
            'port': 45555,
          },
        }),
      );
      await LocalDatabase.instance.saveSetting(
        'lan_issued_names',
        jsonEncode({'dddddddddddddddddddddddd': 'Old Peer'}),
      );

      final engine = DeviceConnectEngine(
        deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
        allowNetworkInTests: true,
      );
      await engine.start(
        hostController,
        connectEnabled: false,
        localVisibilityEnabled: false,
      );
      expect(
        await LocalDatabase.instance.getSetting('lan_issued_tokens'),
        isNull,
      );
      expect(
        await LocalDatabase.instance.getSetting('lan_client_tokens'),
        isNull,
      );
      expect(engine.pairedPeers.value, hasLength(1));
      expect(engine.pairedPeers.value.single.deviceName, 'Old Peer');
      expect(credentialStore.values['issued_tokens'], contains('issued-token'));
      expect(
        credentialStore.values['client_pairings'],
        contains('client-token'),
      );
      await engine.shutdown();
    },
  );

  test(
    'pairing response does not expose the token and command requires a fresh proof',
    () async {
      final hostPort = await _freeUdpPort();
      final hostEngine = host = DeviceConnectEngine(
        discoveryPort: hostPort,
        broadcastAddress: '127.0.0.1',
        deviceNameOverride: 'Host Studio',
        deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
        allowNetworkInTests: true,
      );
      hostEngine.setPairingHandler((request) async => true);
      await hostEngine.start(
        hostController,
        connectEnabled: true,
        localVisibilityEnabled: true,
      );
      final port = hostEngine.debugHttpPort!;

      Future<(int, Map<String, dynamic>, String)> post(
        String path,
        Map<String, dynamic> body, {
        Map<String, String>? headers,
      }) async {
        final http = HttpClient();
        try {
          final request = await http.postUrl(
            Uri(scheme: 'http', host: '127.0.0.1', port: port, path: path),
          );
          request.headers.contentType = ContentType.json;
          headers?.forEach(request.headers.set);
          request.write(jsonEncode(body));
          final response = await request.close();
          final text = await utf8.decoder.bind(response).join();
          return (
            response.statusCode,
            (jsonDecode(text) as Map).cast<String, dynamic>(),
            text,
          );
        } finally {
          http.close(force: true);
        }
      }

      final pair = await post('/pair', {
        'deviceId': 'cccccccccccccccccccccccc',
        'deviceName': 'Raw Client',
        'clientPublic': '02',
      });
      expect(pair.$1, 200);
      expect(pair.$2.containsKey('token'), isFalse);
      expect(pair.$3.contains('"token"'), isFalse);
      expect(pair.$2['deviceId'], 'aaaaaaaaaaaaaaaaaaaaaaaa');
      expect(pair.$2['ciphertext'], isA<String>());
      expect(pair.$2['serverPublic'], isA<String>());
      expect(pair.$2['mac'], isA<String>());
      expect(
        await LocalDatabase.instance.getSetting('lan_issued_tokens'),
        isNull,
      );
      expect(hostEngine.pairedPeers.value, isEmpty);

      // An unacknowledged pairing is not an active grant.
      final pendingChallenge = await post('/challenge', {
        'deviceId': 'cccccccccccccccccccccccc',
      });
      expect(pendingChallenge.$1, 401);

      final clientEngine = client = DeviceConnectEngine(
        discoveryPort: await _freeUdpPort(),
        broadcastAddress: '127.0.0.1',
        deviceNameOverride: 'Raw Client',
        deviceIdOverride: 'dddddddddddddddddddddddd',
        allowNetworkInTests: true,
      );
      await clientEngine.start(
        clientController,
        connectEnabled: false,
        localVisibilityEnabled: false,
      );
      expect(
        await clientEngine.pairDevice(
          RemoteDevice(
            id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
            name: 'Host Studio',
            host: '127.0.0.1',
            port: port,
            lastSeen: DateTime.now(),
          ),
        ),
        isTrue,
      );

      final challenge = await post('/challenge', {
        'deviceId': clientEngine.debugDeviceId,
      });
      expect(challenge.$1, 200);
      expect(challenge.$2.keys.toSet(), {'deviceId', 'nonce', 'mac'});

      final oldStyle = await post(
        '/command',
        {'action': 'toggle'},
        headers: {
          'x-pulse-device-id': clientEngine.debugDeviceId,
          'x-pulse-token': 'guessed-token',
        },
      );
      expect(oldStyle.$1, 401);

      final badProof = await post(
        '/command',
        {'action': 'toggle'},
        headers: {
          'x-pulse-device-id': clientEngine.debugDeviceId,
          'x-pulse-nonce': challenge.$2['nonce'] as String,
          'x-pulse-proof': 'forged',
        },
      );
      expect(badProof.$1, 401);
      expect(hostController.calls, isEmpty);
    },
  );

  test(
    'failed credential writes reject pairing and keep the previous grant',
    () async {
      final hostEngine = host = DeviceConnectEngine(
        discoveryPort: await _freeUdpPort(),
        broadcastAddress: '127.0.0.1',
        deviceNameOverride: 'Host Studio',
        deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
        allowNetworkInTests: true,
      );
      hostEngine.setPairingHandler((request) async => true);
      await hostEngine.start(
        hostController,
        connectEnabled: true,
        localVisibilityEnabled: false,
      );
      final clientEngine = client = DeviceConnectEngine(
        discoveryPort: await _freeUdpPort(),
        broadcastAddress: '127.0.0.1',
        deviceNameOverride: 'Client Studio',
        deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
        allowNetworkInTests: true,
      );
      await clientEngine.start(
        clientController,
        connectEnabled: false,
        localVisibilityEnabled: false,
      );
      final hostDevice = RemoteDevice(
        id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
        name: 'Host Studio',
        host: '127.0.0.1',
        port: hostEngine.debugHttpPort!,
        lastSeen: DateTime.now(),
      );
      expect(await clientEngine.pairDevice(hostDevice), isTrue);
      expect(await clientEngine.sendCommand(hostDevice, 'toggle'), isTrue);

      // The client cannot save the new grant, so it does not acknowledge it.
      credentialStore.failingWrites.add('client_pairings');
      expect(await clientEngine.pairDevice(hostDevice), isFalse);
      credentialStore.failingWrites.remove('client_pairings');
      expect(hostEngine.pairedPeers.value, hasLength(1));
      expect(await clientEngine.sendCommand(hostDevice, 'next'), isTrue);

      // The receiver cannot save the new grant, so it rolls back the old one.
      credentialStore.failingWrites.add('issued_tokens');
      expect(await clientEngine.pairDevice(hostDevice), isFalse);
      credentialStore.failingWrites.remove('issued_tokens');
      expect(hostEngine.pairedPeers.value, hasLength(1));
      expect(await clientEngine.sendCommand(hostDevice, 'previous'), isTrue);
      expect(hostController.calls, ['toggle', 'next', 'previous']);
    },
  );

  test('closing the listener cancels an approval in progress', () async {
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    hostEngine.setPairingHandler((request) async => true);
    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    final hostDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: hostEngine.debugHttpPort!,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.pairDevice(hostDevice), isTrue);
    final issuedBefore = credentialStore.values['issued_tokens'];

    final approval = Completer<bool>();
    var handlerEntered = false;
    hostEngine.setPairingHandler((request) {
      handlerEntered = true;
      return approval.future;
    });
    final pairing = clientEngine.pairDevice(hostDevice);
    await _waitUntil(() => handlerEntered, reason: 'approval to start');
    await hostEngine.update(
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    approval.complete(true);
    expect(await pairing, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 150));

    // The late approval does not replace the saved grant.
    expect(credentialStore.values['issued_tokens'], issuedBefore);
    expect(hostEngine.pairedPeers.value, hasLength(1));
  });

  test('pairing acknowledgement is idempotent after a lost response', () async {
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    hostEngine.setPairingHandler((request) async => true);
    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    final hostDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: hostEngine.debugHttpPort!,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.pairDevice(hostDevice), isTrue);
    final pairings =
        jsonDecode(credentialStore.values['client_pairings']!) as Map;
    final token =
        ((pairings['aaaaaaaaaaaaaaaaaaaaaaaa'] as Map)['token'] as String);
    final proof = Hmac(sha256, utf8.encode(token))
        .convert(utf8.encode('pair-ack\n${clientEngine.debugDeviceId}'))
        .toString();

    final http = HttpClient();
    try {
      final request = await http.postUrl(
        Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: hostEngine.debugHttpPort!,
          path: '/pair/ack',
        ),
      );
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({
          'deviceId': clientEngine.debugDeviceId,
          ..._sealTestEnvelope(
            token,
            {'proof': proof},
            clientEngine.debugDeviceId,
            'pair-ack',
          ),
        }),
      );
      final response = await request.close();
      expect(response.statusCode, 200);
      await response.drain<void>();
    } finally {
      http.close(force: true);
    }
    expect(await clientEngine.sendCommand(hostDevice, 'toggle'), isTrue);
  });

  test('both devices show the same pairing code during approval', () async {
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    String? codeFromRequest;
    String? codeOnRequester;
    hostEngine.setPairingHandler((request) async {
      codeFromRequest = request.pairingCode;
      codeOnRequester = clientEngine.pairingCode.value;
      return true;
    });
    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    final hostDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: hostEngine.debugHttpPort!,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.pairDevice(hostDevice), isTrue);
    expect(codeFromRequest, matches(RegExp(r'^\d{6}$')));
    expect(codeFromRequest, codeOnRequester);
    expect(clientEngine.pairingCode.value, isNull);
  });

  test('an uncertain acknowledgement keeps the new grant on the requester', () async {
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    hostEngine.setPairingHandler((_) async => true);
    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    final proxy = _DropAckResponseProxy(hostEngine.debugHttpPort!);
    await proxy.start();
    addTearDown(proxy.close);
    final hostDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: proxy.port,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.pairDevice(hostDevice), isFalse);
    // The host committed the grant even though the acknowledgement was lost.
    expect(hostEngine.pairedPeers.value, hasLength(1));
    // The requester kept the new grant, so control still works.
    expect(await clientEngine.sendCommand(hostDevice, 'toggle'), isTrue);
    expect(hostController.calls, ['toggle']);
  });

  test('turning control off cancels a grant promotion in progress', () async {
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    hostEngine.setPairingHandler((_) async => true);
    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    final hostDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: hostEngine.debugHttpPort!,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.pairDevice(hostDevice), isTrue);
    final issuedBefore = credentialStore.values['issued_tokens'];

    final gate = Completer<void>();
    credentialStore.writeGate = gate;
    credentialStore.gatedWrite = 'issued_tokens';
    final pairing = clientEngine.pairDevice(hostDevice);
    await _waitUntil(
      () => credentialStore.gatedWrite == null,
      reason: 'the grant write to start',
    );
    await hostEngine.update(
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    gate.complete();
    expect(await pairing, isFalse);
    await _waitUntil(
      () => credentialStore.values['issued_tokens'] == issuedBefore,
      reason: 'the promotion to be reverted',
    );
    expect(hostEngine.pairedPeers.value, hasLength(1));
  });

  test('a failed credential read does not overwrite stored grants', () async {
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    hostEngine.setPairingHandler((_) async => true);
    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    final savedGrants = jsonEncode({
      'bbbbbbbbbbbbbbbbbbbbbbbb': 'saved-token',
    });
    credentialStore.values['issued_tokens'] = savedGrants;
    credentialStore.failingReads.add('issued_tokens');
    credentialStore.values['client_pairings'] = 'saved-client-pairings';
    credentialStore.failingReads.add('client_pairings');

    final secondHost = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    secondHost.setPairingHandler((_) async => true);
    await hostEngine.shutdown();
    await secondHost.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    expect(secondHost.pairedPeers.value, isEmpty);

    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    final hostDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: secondHost.debugHttpPort!,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.pairDevice(hostDevice), isFalse);
    expect(credentialStore.values['issued_tokens'], savedGrants);
    expect(
      credentialStore.values['client_pairings'],
      'saved-client-pairings',
    );
  });

  test('failed removal reports false and keeps the grant', () async {
    final hostEngine = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    hostEngine.setPairingHandler((_) async => true);
    await hostEngine.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    final hostDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: hostEngine.debugHttpPort!,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.pairDevice(hostDevice), isTrue);
    credentialStore.failingWrites.add('issued_tokens');
    expect(
      await hostEngine.revokePairing(clientEngine.debugDeviceId),
      isFalse,
    );
    credentialStore.failingWrites.remove('issued_tokens');
    expect(hostEngine.pairedPeers.value, hasLength(1));
    expect(await hostEngine.revokePairing(clientEngine.debugDeviceId), isTrue);
    expect(hostEngine.pairedPeers.value, isEmpty);
  });

  test('a saved pairing rebinds to a verified new endpoint', () async {
    final firstHost = host = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    firstHost.setPairingHandler((_) async => true);
    await firstHost.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    final clientEngine = client = DeviceConnectEngine(
      discoveryPort: await _freeUdpPort(),
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Client Studio',
      deviceIdOverride: 'bbbbbbbbbbbbbbbbbbbbbbbb',
      allowNetworkInTests: true,
    );
    await clientEngine.start(
      clientController,
      connectEnabled: false,
      localVisibilityEnabled: false,
    );
    final oldDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: firstHost.debugHttpPort!,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.pairDevice(oldDevice), isTrue);
    final oldPort = firstHost.debugHttpPort!;
    await firstHost.shutdown();

    var newPort = await _freeUdpPort();
    while (newPort == oldPort) {
      newPort = await _freeUdpPort();
    }
    final secondHost = host = DeviceConnectEngine(
      discoveryPort: newPort,
      broadcastAddress: '127.0.0.1',
      deviceNameOverride: 'Host Studio',
      deviceIdOverride: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      allowNetworkInTests: true,
    );
    await secondHost.start(
      hostController,
      connectEnabled: true,
      localVisibilityEnabled: false,
    );
    final newDevice = RemoteDevice(
      id: 'aaaaaaaaaaaaaaaaaaaaaaaa',
      name: 'Host Studio',
      host: '127.0.0.1',
      port: secondHost.debugHttpPort!,
      lastSeen: DateTime.now(),
    );
    expect(await clientEngine.sendCommand(newDevice, 'toggle'), isTrue);
    expect(hostController.calls, ['toggle']);
    final pairings =
        jsonDecode(credentialStore.values['client_pairings']!) as Map;
    expect(
      ((pairings['aaaaaaaaaaaaaaaaaaaaaaaa'] as Map)['port']),
      secondHost.debugHttpPort,
    );
  });
}
