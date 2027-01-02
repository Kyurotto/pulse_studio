import 'package:firebase_auth/firebase_auth.dart' as firebase_auth;
import 'package:flutter_test/flutter_test.dart';
import 'package:music/auth/auth_service.dart';
import 'package:music/data/local_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Failure simulation for an auth outage: Firebase is not initialized in
/// these tests, so every path here must work from local SQLite alone.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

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

  test('offline registration and sign-in work with only local SQLite', () async {
    final auth = AuthService.instance;
    const email = 'offline-user@example.com';

    await auth.registerOffline(
      name: 'Offline User',
      email: email,
      password: 'secret123',
    );
    expect(auth.currentUser, isNotNull);
    expect(auth.userEmail, email);
    final userId = auth.currentUserId;
    expect(await LocalDatabase.instance.getActiveSessionUserId(), userId);

    // Simulate an app restart with no network.
    expect(await auth.signOut(), isTrue);
    expect(auth.currentUser, isNull);
    expect(await LocalDatabase.instance.getActiveSessionUserId(), isNull);
    await auth.signInOffline(email: email, password: 'secret123');
    expect(auth.currentUserId, userId);
    expect(await LocalDatabase.instance.getActiveSessionUserId(), userId);
  });

  test('offline sign-in rejects wrong password and unknown account locally', () async {
    final auth = AuthService.instance;
    const email = 'offline-wrong@example.com';
    await auth.registerOffline(email: email, password: 'secret123');

    await expectLater(
      auth.signInOffline(email: email, password: 'bad-password'),
      throwsA(
        isA<firebase_auth.FirebaseAuthException>().having(
          (e) => e.code,
          'code',
          'wrong-password',
        ),
      ),
    );
    await expectLater(
      auth.signInOffline(email: 'nobody@example.com', password: 'secret123'),
      throwsA(
        isA<firebase_auth.FirebaseAuthException>().having(
          (e) => e.code,
          'code',
          'user-not-found',
        ),
      ),
    );
  });

  test('saved-account biometric restore works for local-only accounts', () async {
    final auth = AuthService.instance;
    const email = 'offline-bio@example.com';
    await auth.registerOffline(email: email, password: 'secret123');
    final userId = auth.currentUserId;
    expect(await auth.signOut(), isTrue);
    expect(auth.currentUser, isNull);

    expect(await auth.canSignInLocallyWithBiometrics(email), isTrue);
    await auth.signInWithLocalBiometrics(email);
    expect(auth.currentUserId, userId);
    expect(await LocalDatabase.instance.getActiveSessionUserId(), userId);
  });
}
