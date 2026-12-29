import 'package:flutter_test/flutter_test.dart';
import 'package:music/auth/auth_service.dart';
import 'package:music/data/local_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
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
    LocalDatabase.setDatabaseForTesting(null);
    await db.close();
  });

  test('parallel session restore uses resolved employee role over cached user role', () async {
    const email = 'employee@example.com';
    const userId = 'u-role-diff-1';
    await LocalDatabase.instance.saveUser(
      id: userId,
      email: email,
      displayName: 'Employee User',
      role: 'user',
    );
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db.insert('employees', {
      'id': 'emp-1',
      'user_id': userId,
      'employee_code': 'EMP-001',
      'display_name': 'Employee User',
      'email': email,
      'status': 'active',
      'created_at': nowMs,
      'updated_at': nowMs,
    });

    final restored = await AuthService.instance
        .loadLocalUserWithResolvedRoleForTesting(userId);

    expect(restored, isNotNull);
    expect(restored!.id, userId);
    expect(restored.email, email);
    expect(restored.role, 'admin');
  });

  test('parallel session restore downgrades cached admin when employee row is missing', () async {
    const email = 'former-admin@example.com';
    const userId = 'u-role-diff-2';
    await LocalDatabase.instance.saveUser(
      id: userId,
      email: email,
      displayName: 'Former Admin',
      role: 'admin',
    );

    final restored = await AuthService.instance
        .loadLocalUserWithResolvedRoleForTesting(userId);

    expect(restored, isNotNull);
    expect(restored!.id, userId);
    expect(restored.role, 'user');
  });
}
