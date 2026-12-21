import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/services/device_connect_models.dart';
import 'package:music/services/device_connect_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late MusicPlayerController controller;
  final service = DeviceConnectService.instance;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    LocalDatabase.setDatabaseForTesting(db);
    controller = MusicPlayerController();
  });

  tearDown(() async {
    await service.shutdown();
    LocalDatabase.setDatabaseForTesting(null);
    await db.close();
    controller.dispose();
  });

  test(
    'settings save before listener update and failed writes keep prior state',
    () async {
      await service.initialize(controller);
      expect(service.spotifyConnectControlEnabled, isTrue);
      expect(service.localDeviceVisibilityEnabled, isFalse);

      await db.execute('''
        CREATE TRIGGER fail_spotify BEFORE INSERT ON app_settings
        WHEN NEW.key = 'spotify_connect_control'
        BEGIN SELECT RAISE(ABORT, 'fail'); END
      ''');
      await db.execute('''
        CREATE TRIGGER fail_visibility BEFORE INSERT ON app_settings
        WHEN NEW.key = 'local_device_visibility'
        BEGIN SELECT RAISE(ABORT, 'fail'); END
      ''');
      expect(await service.setSpotifyConnectControl(false), isFalse);
      expect(service.spotifyConnectControlEnabled, isTrue);
      expect(
        await LocalDatabase.instance.getSetting(
          spotifyConnectControlSettingKey,
        ),
        isNull,
      );
      expect(await service.setLocalDeviceVisibility(true), isFalse);
      expect(service.localDeviceVisibilityEnabled, isFalse);
      expect(
        await LocalDatabase.instance.getSetting(
          localDeviceVisibilitySettingKey,
        ),
        isNull,
      );

      await db.execute('DROP TRIGGER fail_spotify');
      await db.execute('DROP TRIGGER fail_visibility');
      expect(await service.setSpotifyConnectControl(false), isTrue);
      expect(service.spotifyConnectControlEnabled, isFalse);
      expect(
        await LocalDatabase.instance.getSetting(
          spotifyConnectControlSettingKey,
        ),
        'false',
      );
      expect(await service.setLocalDeviceVisibility(true), isTrue);
      expect(service.localDeviceVisibilityEnabled, isTrue);
      expect(
        await LocalDatabase.instance.getSetting(
          localDeviceVisibilitySettingKey,
        ),
        'true',
      );
    },
  );

  test(
    'cold-start settings read failure leaves remote control disabled',
    () async {
      await service.initialize(controller);
      expect(service.spotifyConnectControlEnabled, isTrue);
      final closed = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
      );
      await closed.close();
      LocalDatabase.setDatabaseForTesting(closed);
      await service.shutdown();
      await service.initialize(controller);
      expect(service.spotifyConnectControlEnabled, isFalse);
      expect(service.localDeviceVisibilityEnabled, isFalse);
    },
  );
}
