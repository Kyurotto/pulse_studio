import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/theme/app_theme.dart';
import 'package:music/widgets/devices_sheet.dart';

void main() {
  for (final size in const [Size(390, 844), Size(820, 1180), Size(1440, 900)]) {
    testWidgets('Devices sheet lays out without overflow at ${size.width}x'
        '${size.height}', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: ElevatedButton(
                  onPressed: () => showDevicesSheet(context),
                  child: const Text('Open devices'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open devices'));
      await tester.pumpAndSettle();

      expect(find.byType(DevicesSheet), findsOneWidget);
      expect(find.text('Devices'), findsOneWidget);
      expect(find.byKey(const Key('devices-sheet')), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(DevicesSheet), findsNothing);
    });
  }
}
