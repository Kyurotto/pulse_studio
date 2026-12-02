import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Supported platforms for the horizontal card sliders used on the profile
/// screen. Other platforms keep their existing grid layouts.
bool supportsProfileSlider() {
  if (kIsWeb) return true;
  return defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.windows;
}

/// A single-row, horizontally scrolling strip of fixed-width cards.
///
/// The next card peeks into view so users can tell the row is scrollable.
/// Reuses the same `ListView.separated` carousel pattern already used by the
/// discovery dashboard, keeping the two profile sections consistent with it.
class HorizontalCardSlider extends StatelessWidget {
  const HorizontalCardSlider({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    required this.height,
    required this.itemWidth,
    this.spacing = 12,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final double height;
  final double itemWidth;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    if (itemCount == 0) return const SizedBox.shrink();

    return SizedBox(
      height: height,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.zero,
        itemCount: itemCount,
        separatorBuilder: (context, index) => SizedBox(width: spacing),
        itemBuilder: (context, index) =>
            SizedBox(width: itemWidth, child: itemBuilder(context, index)),
      ),
    );
  }
}
