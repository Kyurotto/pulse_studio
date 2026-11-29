import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:music/auth/auth_service.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/views/auth_gate.dart';
import 'package:music/views/music_dashboard_view.dart';
import 'package:music/views/settings_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDatabase.instance.initialize();
  });

  setUp(() async {
    await AuthService.instance.signOut();
    AuthService.instance.setAppLocked(false);
  });

  tearDown(() async {
    await AuthService.instance.signOut();
    AuthService.instance.setAppLocked(false);
  });

  Future<void> cleanupTree(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  }

  testWidgets('First-time visitor opens Dashboard in Guest Mode without login', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(const MaterialApp(home: AuthGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(MusicDashboardView), findsOneWidget);
    expect(find.text('Guest Mode'), findsOneWidget);
    expect(find.text('Login'), findsWidgets);
    expect(find.text('Register'), findsWidgets);
    expect(find.text('Unlock Your Personal Music Library'), findsNothing);
    expect(find.text('Unlock Your Library'), findsNothing);

    await cleanupTree(tester);
  });

  testWidgets('Guest tapping Library tab sees sign-in required prompt', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final controller = MusicPlayerController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: MusicDashboardView(controller: controller, guestMode: true),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.text('Library\u200B'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Sign in required'), findsOneWidget);
    expect(find.text('Stay as Guest'), findsOneWidget);
    expect(controller.currentNavIndex, 0);

    await tester.tap(find.text('Stay as Guest'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Sign in required'), findsNothing);
    expect(controller.currentNavIndex, 0);

    await cleanupTree(tester);
  });

  testWidgets(
    'Guest tapping protected Library redirects to Login and lands on Library after auth',
    (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.runAsync(() async {
        await LocalDatabase.instance.saveUser(
          id: 'guest-redirect-user',
          email: 'guestflow@example.com',
          passwordHash: LocalDatabase.hashPassword('password123'),
          displayName: 'Guest Flow',
        );
      });

      final controller = MusicPlayerController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: MusicDashboardView(controller: controller, guestMode: true),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('Library\u200B'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Sign in required'), findsOneWidget);

      await tester.tap(find.widgetWithText(ElevatedButton, 'Login').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(AuthView), findsOneWidget);
      expect(find.text('Sign in to access Music Library.'), findsOneWidget);

      await tester.enterText(
        find.byType(TextFormField).first,
        'guestflow@example.com',
      );
      await tester.enterText(find.byType(TextFormField).at(1), 'password123');
      await tester.runAsync(() async {
        await tester.tap(find.widgetWithText(ElevatedButton, 'Sign in'));
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(MusicDashboardView), findsOneWidget);
      expect(controller.currentNavIndex, 2);
      expect(find.text('Guest Mode'), findsNothing);
      expect(find.text('Unlock Your Personal Music Library'), findsNothing);

      await cleanupTree(tester);
    },
  );

  testWidgets(
    'Guest can open Settings for theme/equalizer, while Account Settings is gated',
    (tester) async {
      tester.view.physicalSize = const Size(900, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final controller = MusicPlayerController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsView(controller: controller, guestMode: true),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('Content and display'), findsOneWidget);
      expect(find.text('Playback'), findsOneWidget);
      expect(find.text('Sign in to manage your account'), findsOneWidget);

      await tester.tap(find.text('Account'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('Sign in required'), findsOneWidget);

      await cleanupTree(tester);
    },
  );

  testWidgets('Logout returns authenticated user to Guest Dashboard', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.runAsync(() async {
      await LocalDatabase.instance.saveUser(
        id: 'logout-test-user',
        email: 'logoutflow@example.com',
        passwordHash: LocalDatabase.hashPassword('password123'),
        displayName: 'Logout Flow',
      );
      await AuthService.instance.signInWithEmail(
        email: 'logoutflow@example.com',
        password: 'password123',
        persistSession: false,
      );
    });

    await tester.pumpWidget(const MaterialApp(home: AuthGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(MusicDashboardView), findsOneWidget);
    expect(find.text('Guest Mode'), findsNothing);

    await tester.runAsync(() async {
      await AuthService.instance.signOut();
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(MusicDashboardView), findsOneWidget);
    expect(find.text('Guest Mode'), findsOneWidget);
    expect(find.text('Unlock Your Personal Music Library'), findsNothing);

    await cleanupTree(tester);
  });

  testWidgets('Locked session shows AuthView with Continue as Guest option', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.runAsync(() async {
      await LocalDatabase.instance.saveUser(
        id: 'locked-user',
        email: 'locked@example.com',
        passwordHash: LocalDatabase.hashPassword('password123'),
        displayName: 'Locked User',
      );
      await AuthService.instance.signInWithEmail(
        email: 'locked@example.com',
        password: 'password123',
        persistSession: false,
      );
      AuthService.instance.setAppLocked(true);
    });

    await tester.pumpWidget(const MaterialApp(home: AuthGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(AuthView), findsOneWidget);
    expect(find.text('Continue as Guest'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.text('Continue as Guest'));
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(MusicDashboardView), findsOneWidget);
    expect(find.text('Guest Mode'), findsOneWidget);

    await cleanupTree(tester);
  });
}
