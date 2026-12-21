import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/views/listening_stats_view.dart';

void main() {
  for (final size in const [
    Size(390, 844), // mobile
    Size(820, 1180), // tablet
    Size(1440, 900), // desktop
  ]) {
    testWidgets(
      'ListeningStatsView renders without trash icon at ${size.width.toInt()}x${size.height.toInt()}',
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
  }
}
