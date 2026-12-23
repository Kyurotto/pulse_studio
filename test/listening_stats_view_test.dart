import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/data/local_database.dart';
import 'package:music/views/listening_stats_view.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    LocalDatabase.setDatabaseForTesting(db);
    await LocalDatabase.instance.createAllTables(db);
    await LocalDatabase.instance.initialize();
  });

  tearDown(() async {
    await db.close();
    LocalDatabase.setDatabaseForTesting(null);
  });

  // Pumps frames and gives real SQLite futures time to finish, so the view's
  // async DB chain (clear -> reload) can complete inside a widget test.
  Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      await tester.pump();
      if (finder.evaluate().isNotEmpty) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    fail('Timed out waiting for $finder');
  }

  Future<void> seedPlay({required String userId, required String songId}) async {
    final id = await LocalDatabase.instance.recordListeningStart(
      userId: userId,
      songId: songId,
      title: 'Song for $userId',
      artist: 'Artist $userId',
    );
    await LocalDatabase.instance.finishListeningEntry(
      id: id,
      listenedSeconds: 60,
      completed: true,
    );
  }

  for (final size in const [
    Size(390, 844), // mobile
    Size(820, 1180), // tablet
    Size(1440, 900), // desktop
  ]) {
    testWidgets(
      'ListeningStatsView renders without history actions at ${size.width.toInt()}x${size.height.toInt()}',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          const MaterialApp(home: ListeningStatsView()),
        );
        await tester.pumpAndSettle();

        expect(find.text('Listening stats'), findsOneWidget);
        expect(find.byIcon(Icons.delete_outline_rounded), findsNothing);
        expect(find.byTooltip('Clear listening history'), findsNothing);
        expect(find.byTooltip('Share listening stats'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'account holder clears only their own history at ${size.width.toInt()}x${size.height.toInt()}',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.runAsync(() async {
          await seedPlay(userId: 'listener-1', songId: 'song-a');
          await seedPlay(userId: 'listener-2', songId: 'song-b');
        });

        await tester.pumpWidget(
          const MaterialApp(home: ListeningStatsView(userId: 'listener-1')),
        );
        await pumpUntilFound(
          tester,
          find.byTooltip('Clear listening history'),
        );

        expect(find.byTooltip('Clear listening history'), findsOneWidget);
        await tester.tap(find.byTooltip('Clear listening history'));
        await tester.pumpAndSettle();
        expect(find.text('Clear listening history?'), findsOneWidget);

        // Cancel keeps the history.
        await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
        await tester.pumpAndSettle();
        final kept = await tester.runAsync(
          () => LocalDatabase.instance.getListeningStats(userId: 'listener-1'),
        );
        expect(kept!.totalPlays, 1);

        await tester.tap(find.byTooltip('Clear listening history'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(TextButton, 'Clear'));
        await tester.pumpAndSettle();
        await pumpUntilFound(tester, find.text('No listening history yet'));

        expect(find.text('No listening history yet'), findsOneWidget);
        expect(find.text('Listening history cleared.'), findsOneWidget);
        final mine = await tester.runAsync(
          () => LocalDatabase.instance.getListeningStats(userId: 'listener-1'),
        );
        expect(mine!.totalPlays, 0);
        final other = await tester.runAsync(
          () => LocalDatabase.instance.getListeningStats(userId: 'listener-2'),
        );
        expect(other!.totalPlays, 1);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
