import 'package:flutter_test/flutter_test.dart';
import 'package:music/auth/auth_service.dart';
import 'package:music/data/local_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('display name grapheme limit', () {
    test('counts user-perceived characters, not UTF-16 code units', () {
      expect(isDisplayNameWithinLimit('a' * 120), isTrue);
      expect(isDisplayNameWithinLimit('a' * 121), isFalse);

      final emoji120 = '😀' * 120;
      expect(emoji120.length, 240);
      expect(isDisplayNameWithinLimit(emoji120), isTrue);
      expect(isDisplayNameWithinLimit('😀' * 121), isFalse);

      // Firestore rules count UTF-16 code units, so only names that pass that
      // cap may be sent to the cloud profile document.
      expect(isCloudDisplayNameWithinLimit('a' * 120), isTrue);
      expect(isCloudDisplayNameWithinLimit('a' * 121), isFalse);
      expect(isCloudDisplayNameWithinLimit('😀' * 60), isTrue);
      expect(isCloudDisplayNameWithinLimit('😀' * 61), isFalse);
      expect(isCloudDisplayNameWithinLimit(emoji120), isFalse);
    });

    test('unchanged legacy over-limit name stays valid until changed', () {
      final legacy = 'a' * 121;
      expect(isDisplayNameWithinLimit(legacy, currentName: legacy), isTrue);
      expect(
        isDisplayNameWithinLimit('${'a' * 120}b', currentName: legacy),
        isFalse,
      );
    });
  });

  group('updateProfileAccount display name', () {
    late Database db;

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      LocalDatabase.setDatabaseForTesting(db);
      await LocalDatabase.instance.createAllTables(db);
    });

    tearDown(() async {
      try {
        await AuthService.instance.signOut();
      } finally {
        LocalDatabase.setDatabaseForTesting(null);
        await db.close();
      }
    });

    test('rejects a new over-limit name and keeps the old one', () async {
      final auth = AuthService.instance;
      const email = 'name-limit@example.com';
      await auth.registerOffline(
        name: 'Short User',
        email: email,
        password: 'secret123',
      );

      await expectLater(
        auth.updateProfileAccount(
          newEmail: email,
          displayName: 'a' * 121,
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(auth.userDisplayName, 'Short User');

      final emoji120 = '😀' * 120;
      await auth.updateProfileAccount(
        newEmail: email,
        displayName: emoji120,
      );
      expect(auth.userDisplayName, emoji120);
    });

    test('allows saving an unchanged legacy over-limit name', () async {
      final auth = AuthService.instance;
      const email = 'legacy-name@example.com';
      final legacy = 'a' * 121;
      await auth.registerOffline(
        name: legacy,
        email: email,
        password: 'secret123',
      );

      await auth.updateProfileAccount(newEmail: email, displayName: legacy);
      expect(auth.userDisplayName, legacy);
    });
  });
}
