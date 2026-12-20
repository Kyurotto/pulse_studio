import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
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

Future<int> _freeUdpPort() async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  socket.close();
  return port;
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

  setUp(() async {
    HttpOverrides.global = null;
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
}
