import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/models/equalizer_preset.dart';
import 'package:music/widgets/equalizer_graph_card.dart';

Widget _host({
  ValueChanged<String>? onPresetSelected,
  bool supported = true,
  bool enabled = true,
  bool pinnedToBottom = false,
}) {
  final card = EqualizerGraphCard(
    presetName: EqualizerPreset.getByName('Pop').name,
    bands: EqualizerPreset.getByName('Pop').bands,
    enabled: enabled,
    supported: supported,
    onPresetSelected: onPresetSelected ?? (_) {},
    onBandChanged: (_, _) {},
    onBandChangeEnd: () {},
    onReset: () {},
  );
  return MaterialApp(
    home: Scaffold(
      body: pinnedToBottom
          ? Align(alignment: Alignment.bottomCenter, child: card)
          : SingleChildScrollView(child: card),
    ),
  );
}

void main() {
  setUp(() {});

  testWidgets('shows the dB axis, Reset, and no enable switch', (tester) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(_host());
    await tester.pump();

    expect(find.text('Presets'), findsOneWidget);
    // The enable switch lives on the Settings row, not in the card.
    expect(find.byType(Switch), findsNothing);
    expect(find.text('+12dB'), findsOneWidget);
    expect(find.text('-12dB'), findsOneWidget);
    expect(find.text('Reset'), findsOneWidget);
    expect(find.byTooltip('Choose an equalizer preset'), findsOneWidget);
    expect(find.text('Pop'), findsOneWidget);
    for (final label in EqualizerPreset.frequencyLabels) {
      expect(find.text(label), findsOneWidget);
    }
  });

  testWidgets('preset name opens a dropdown listing every preset', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    String? picked;
    await tester.pumpWidget(_host(onPresetSelected: (name) => picked = name));

    await tester.tap(find.byTooltip('Choose an equalizer preset'));
    await tester.pumpAndSettle();

    // Every preset is reachable from the dropdown, including Custom.
    for (final preset in EqualizerPreset.all) {
      expect(find.text(preset.name).last, findsOneWidget);
    }

    await tester.tap(find.text('Rock').last);
    await tester.pumpAndSettle();
    expect(picked, 'Rock');
  });

  testWidgets('menu opens below the preset name, never over it', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(_host());
    await tester.tap(find.byTooltip('Choose an equalizer preset'));
    await tester.pumpAndSettle();

    final trigger = tester.getRect(
      find.byTooltip('Choose an equalizer preset'),
    );
    final menu = tester.getRect(
      find
          .ancestor(
            of: find.byType(PopupMenuItem<String>).first,
            matching: find.byType(SingleChildScrollView),
          )
          .first,
    );
    expect(menu.top, greaterThanOrEqualTo(trigger.bottom));
  });

  testWidgets('menu still opens below when the card sits at the bottom', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(_host(pinnedToBottom: true));
    await tester.tap(find.byTooltip('Choose an equalizer preset'));
    await tester.pumpAndSettle();

    final trigger = tester.getRect(
      find.byTooltip('Choose an equalizer preset'),
    );
    final menu = tester.getRect(
      find
          .ancestor(
            of: find.byType(PopupMenuItem<String>).first,
            matching: find.byType(SingleChildScrollView),
          )
          .first,
    );
    expect(menu.top, greaterThanOrEqualTo(trigger.bottom));
  });

  testWidgets('dropdown and Reset are disabled when unsupported', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(_host(supported: false));
    await tester.pump();

    await tester.tap(find.byTooltip('Choose an equalizer preset'));
    await tester.pumpAndSettle();
    // Nothing opens: there is no equalizer engine to apply a preset to.
    expect(find.text('Flat'), findsNothing);

    final reset = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'Reset'),
    );
    expect(reset.onPressed, isNull);
  });

  testWidgets('frequency labels stay on one line at phone width', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    // Narrowest phone width Hallmark targets; each band gets ~35dp here.
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(_host());
    await tester.pump();

    expect(tester.takeException(), isNull);
    for (final label in EqualizerPreset.frequencyLabels) {
      final size = tester.getSize(find.text(label));
      expect(
        size.height,
        lessThan(16),
        reason: '"$label" wrapped onto a second line at 320dp',
      );
    }
  });
}
