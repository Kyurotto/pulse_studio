import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/models/song_model.dart';
import 'package:music/widgets/lyrics_sync_dialog.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Song _song(String id) => Song(
  id: id,
  title: 'All Out of Love',
  artist: 'Air Supply',
  album: 'Lost in Love',
  duration: const Duration(minutes: 4),
  genre: 'Pop',
  imageUrl: '',
  gradientColors: const [],
  plays: '0',
  lyrics: const [],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late MusicPlayerController controller;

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
    // Let the constructor's startup settings load finish before mutating.
    await controller.loadSavedPlaylists(syncCloud: false);
  });

  tearDown(() async {
    LocalDatabase.setDatabaseForTesting(null);
    await db.close();
    controller.dispose();
  });

  test('device-wide offset applies to every song and stacks with song offset',
      () async {
    final one = _song('one');
    final two = _song('two');

    await controller.setGlobalLyricsOffset(const Duration(milliseconds: 1500));
    await controller.setLyricsOffset(one, const Duration(milliseconds: 200));

    expect(
      controller.lyricsLeadOffsetFor(one),
      Song.defaultLyricsLeadOffset +
          const Duration(milliseconds: 1700),
    );
    expect(
      controller.lyricsLeadOffsetFor(two),
      Song.defaultLyricsLeadOffset +
          const Duration(milliseconds: 1500),
    );

    final settings = await LocalDatabase.instance.getAllSettings();
    expect(settings[MusicPlayerController.lyricsGlobalOffsetSettingKey], '1500');
  });

  test('device-wide offset clamps and reset clears it', () async {
    await controller.setGlobalLyricsOffset(const Duration(seconds: 20));
    expect(controller.lyricsGlobalOffsetMs, 5000);

    await controller.setGlobalLyricsOffset(const Duration(seconds: -20));
    expect(controller.lyricsGlobalOffsetMs, -5000);

    await controller.setGlobalLyricsOffset(Duration.zero);
    expect(controller.lyricsGlobalOffsetMs, 0);
    final settings = await LocalDatabase.instance.getAllSettings();
    expect(
      settings.containsKey(MusicPlayerController.lyricsGlobalOffsetSettingKey),
      isFalse,
    );
  });

  testWidgets('dialog edits the all-songs offset separately from the song', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: LyricsSyncDialog(song: _song('one'), controller: controller),
      ),
    );
    await tester.pump();

    expect(find.text('All songs on this device'), findsOneWidget);
    expect(find.text('This song'), findsOneWidget);

    await tester.tap(find.text('+0.5s').first);
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();

    expect(controller.lyricsGlobalOffsetMs, 500);
    expect(controller.lyricsOffsetMsFor(_song('one')), 0);
  });

  testWidgets('dialog fits mobile, tablet, and desktop viewports', (
    tester,
  ) async {
    for (final size in const [
      Size(390, 844),
      Size(820, 1180),
      Size(1440, 900),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(
        MaterialApp(
          home: LyricsSyncDialog(song: _song('one'), controller: controller),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('All songs on this device'), findsOneWidget);
      expect(find.text('This song'), findsOneWidget);
    }
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}
