import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/services/system_tray_service.dart';
import 'package:music/views/music_dashboard_view.dart';

Future<MusicPlayerController> _pumpDashboard(
  WidgetTester tester, {
  required Size size,
  bool guestMode = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);

  final controller = MusicPlayerController();
  addTearDown(controller.dispose);

  await tester.pumpWidget(
    MaterialApp(
      home: MusicDashboardView(controller: controller, guestMode: guestMode),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return controller;
}

Finder get _searchField => find.widgetWithText(
  TextField,
  'Search songs, artists, albums...',
);

void main() {
  const sizes = {
    'phone': Size(390, 844),
    'tablet': Size(820, 1180),
    'desktop': Size(1440, 900),
  };

  for (final entry in sizes.entries) {
    testWidgets('Signed-in launch lands on Dashboard/Home on ${entry.key}', (
      tester,
    ) async {
      final controller = await _pumpDashboard(tester, size: entry.value);

      expect(controller.currentNavIndex, 0);
      expect(_searchField, findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('Guest launch stays on Home on ${entry.key}', (tester) async {
      final controller = await _pumpDashboard(
        tester,
        size: entry.value,
        guestMode: true,
      );

      expect(controller.currentNavIndex, 0);
      expect(_searchField, findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  void backgroundAndResume(WidgetTester tester) {
    final binding = tester.binding;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  testWidgets('Signed-in Android resume from background lands on Home', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final controller = await _pumpDashboard(
      tester,
      size: const Size(390, 844),
    );
    controller.setNavIndex(2);
    await tester.pump();
    expect(controller.currentNavIndex, 2);

    backgroundAndResume(tester);
    await tester.pump();

    expect(controller.currentNavIndex, 0);
    expect(_searchField, findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Guest Android resume stays on Home', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final controller = await _pumpDashboard(
      tester,
      size: const Size(390, 844),
      guestMode: true,
    );

    backgroundAndResume(tester);
    await tester.pump();

    expect(controller.currentNavIndex, 0);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Signed-in Windows tray restore lands on Home', (tester) async {
    final controller = await _pumpDashboard(
      tester,
      size: const Size(1440, 900),
    );
    controller.setNavIndex(2);
    await tester.pump();
    expect(controller.currentNavIndex, 2);

    SystemTrayService.instance.windowVisible.value = false;
    SystemTrayService.instance.windowVisible.value = true;
    await tester.pump();

    expect(controller.currentNavIndex, 0);
    expect(_searchField, findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
