import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/theme/app_theme.dart';
import 'package:music/widgets/spotify_import_dialog.dart';

void main() {
  testWidgets(
    'Check link button uses high-contrast foreground color in dark and light themes',
    (WidgetTester tester) async {
      final controller = MusicPlayerController();
      addTearDown(controller.dispose);

      // Dark mode: light button background (AppTheme.primary) -> black text/icon.
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(body: SpotifyImportDialog(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      final checkLinkFinder = find.widgetWithText(ElevatedButton, 'Check link');
      expect(checkLinkFinder, findsOneWidget);

      final darkStyle = tester.widget<ElevatedButton>(checkLinkFinder).style!;
      expect(
        darkStyle.backgroundColor?.resolve({}),
        equals(AppTheme.primary),
      );
      expect(
        darkStyle.foregroundColor?.resolve({}),
        equals(Colors.black),
      );

      // Light mode: dark button background (AppTheme.lightPrimary) -> white text/icon.
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: Scaffold(body: SpotifyImportDialog(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      final lightStyle = tester.widget<ElevatedButton>(checkLinkFinder).style!;
      expect(
        lightStyle.backgroundColor?.resolve({}),
        equals(AppTheme.lightPrimary),
      );
      expect(
        lightStyle.foregroundColor?.resolve({}),
        equals(Colors.white),
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
}
