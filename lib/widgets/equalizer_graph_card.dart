import 'package:material_ui/material_ui.dart';

import '../models/equalizer_preset.dart';
import '../services/audio_capabilities.dart';
import '../theme/app_theme.dart';

/// The editable equalizer card: preset dropdown, ±12 dB axis, five draggable
/// band handles on a filled response curve, frequency labels, and Reset.
///
/// It is the whole equalizer UI now. There is no separate equalizer page: the
/// preset name in the header is the dropdown that picks a preset.
class EqualizerGraphCard extends StatelessWidget {
  const EqualizerGraphCard({
    super.key,
    required this.presetName,
    required this.bands,
    required this.enabled,
    required this.supported,
    required this.onPresetSelected,
    required this.onBandChanged,
    required this.onBandChangeEnd,
    required this.onReset,
  });

  final String presetName;
  final List<double> bands;
  final bool enabled;
  final bool supported;
  final ValueChanged<String> onPresetSelected;
  final void Function(int index, double value) onBandChanged;
  final VoidCallback onBandChangeEnd;
  final VoidCallback onReset;

  static const double _maxDb = 12;

  @override
  Widget build(BuildContext context) {
    final primary = AppTheme.primaryOf(context);
    final isPhone = AudioCapabilities.isMobile;
    // DropdownButton throws when its value is not one of the items, so fall
    // back to the default preset if storage ever holds an unknown name.
    final selected = EqualizerPreset.presetNames.contains(presetName)
        ? presetName
        : EqualizerPreset.all.first.name;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
      decoration: BoxDecoration(
        color: AppTheme.cardSurfaceOf(context),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppTheme.borderOf(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'Presets',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.textSecondaryOf(context),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _PresetMenuButton(
                    selected: selected,
                    supported: supported,
                    onSelected: onPresetSelected,
                  ),
                ),
              ),
              if (enabled)
                Icon(Icons.graphic_eq_rounded, size: 18, color: primary)
              else
                Icon(
                  Icons.volume_off_rounded,
                  size: 18,
                  color: AppTheme.textMutedOf(context),
                ),
            ],
          ),
          const SizedBox(height: 18),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 50,
                height: 250,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    _axisLabel(context, '+12dB'),
                    _axisLabel(context, '-12dB'),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 250,
                  child: Opacity(
                    opacity: enabled ? 1 : 0.45,
                    child: _bandGraph(context, primary),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Padding(
            padding: const EdgeInsets.only(left: 60),
            child: Row(
              children: List.generate(EqualizerPreset.frequencyLabels.length, (
                index,
              ) {
                final label = Text(
                  EqualizerPreset.frequencyLabels[index],
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w500,
                    color: AppTheme.textSecondaryOf(context),
                  ),
                );
                return Expanded(
                  child: Center(
                    // Phones leave each band ~35dp, so scale the label down
                    // instead of wrapping "3.6 kHz" onto a second line.
                    child: isPhone
                        ? FittedBox(fit: BoxFit.scaleDown, child: label)
                        : label,
                  ),
                );
              }),
            ),
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton(
              onPressed: supported ? onReset : null,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppTheme.textPrimaryOf(context),
                side: BorderSide(color: AppTheme.borderOf(context)),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
              ),
              child: const Text(
                'Reset',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _axisLabel(BuildContext context, String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: AppTheme.textSecondaryOf(context),
      ),
    );
  }

  Widget _bandGraph(BuildContext context, Color primary) {
    final gridColor = AppTheme.borderOf(context).withValues(alpha: 0.55);
    return Stack(
      children: [
        Positioned.fill(
          child: CustomPaint(
            painter: _EqualizerCurvePainter(
              bands: bands,
              primary: primary,
              gridColor: gridColor,
              maxDb: _maxDb,
            ),
          ),
        ),
        Row(
          children: List.generate(bands.length, (index) {
            return Expanded(
              child: RotatedBox(
                quarterTurns: -1,
                child: SliderTheme(
                  data: SliderThemeData(
                    trackHeight: 1,
                    activeTrackColor: Colors.transparent,
                    inactiveTrackColor: Colors.transparent,
                    disabledActiveTrackColor: Colors.transparent,
                    disabledInactiveTrackColor: Colors.transparent,
                    thumbColor: Colors.transparent,
                    overlayColor: Colors.transparent,
                    thumbShape: SliderComponentShape.noThumb,
                    overlayShape: SliderComponentShape.noOverlay,
                  ),
                  child: Slider(
                    value: bands[index].clamp(-_maxDb, _maxDb).toDouble(),
                    min: -_maxDb,
                    max: _maxDb,
                    onChanged: supported
                        ? (value) => onBandChanged(index, value)
                        : null,
                    onChangeEnd: supported ? (_) => onBandChangeEnd() : null,
                  ),
                ),
              ),
            );
          }),
        ),
      ],
    );
  }
}

/// The preset name plus its chevron, and the menu it opens.
///
/// A [PopupMenuButton] centres its menu on the tapped item and flips it upwards
/// when the list does not fit below, which covered the card. Measuring the
/// anchor and capping the menu to the room underneath keeps it under the name.
class _PresetMenuButton extends StatefulWidget {
  const _PresetMenuButton({
    required this.selected,
    required this.supported,
    required this.onSelected,
  });

  final String selected;
  final bool supported;
  final ValueChanged<String> onSelected;

  @override
  State<_PresetMenuButton> createState() => _PresetMenuButtonState();
}

class _PresetMenuButtonState extends State<_PresetMenuButton> {
  final GlobalKey _anchorKey = GlobalKey();

  Future<void> _openMenu() async {
    final anchor = _anchorKey.currentContext?.findRenderObject();
    final overlay = Overlay.of(context).context.findRenderObject();
    if (anchor is! RenderBox || overlay is! RenderBox) return;

    final topLeft = anchor.localToGlobal(Offset.zero, ancestor: overlay);
    final bottomLeft = anchor.localToGlobal(
      Offset(0, anchor.size.height),
      ancestor: overlay,
    );
    // Leave the menu's own 8px screen inset out of the room below.
    final spaceBelow = overlay.size.height - bottomLeft.dy - 8;

    final chosen = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        topLeft.dx,
        bottomLeft.dy,
        overlay.size.width - topLeft.dx - anchor.size.width,
        0,
      ),
      constraints: BoxConstraints(maxHeight: spaceBelow.clamp(96.0, 420.0)),
      initialValue: widget.selected,
      items: [
        for (final preset in EqualizerPreset.all)
          PopupMenuItem<String>(
            value: preset.name,
            child: Text(
              preset.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
    );
    if (chosen != null && chosen != widget.selected) widget.onSelected(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final primary = AppTheme.primaryOf(context);
    return Tooltip(
      message: 'Choose an equalizer preset',
      child: InkWell(
        key: _anchorKey,
        onTap: widget.supported ? _openMenu : null,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                fit: FlexFit.loose,
                child: Text(
                  widget.selected,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                    color: primary,
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                Icons.expand_more_rounded,
                size: 20,
                color: widget.supported
                    ? primary
                    : AppTheme.textMutedOf(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Draws the grid, the filled response curve, and the band handles.
class _EqualizerCurvePainter extends CustomPainter {
  _EqualizerCurvePainter({
    required this.bands,
    required this.primary,
    required this.gridColor,
    required this.maxDb,
  });

  final List<double> bands;
  final Color primary;
  final Color gridColor;
  final double maxDb;

  static const double _verticalPadding = 10;

  double _yFor(double db, double height) {
    final usable = height - _verticalPadding * 2;
    final normalized = ((db + maxDb) / (maxDb * 2)).clamp(0.0, 1.0);
    return _verticalPadding + usable * (1 - normalized);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (bands.isEmpty) return;
    final width = size.width;
    final height = size.height;

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    for (var i = 0; i < bands.length; i++) {
      final x = width * (i + 0.5) / bands.length;
      canvas.drawLine(Offset(x, 0), Offset(x, height), gridPaint);
    }
    canvas.drawLine(
      Offset(0, height / 2),
      Offset(width, height / 2),
      gridPaint,
    );

    final points = <Offset>[];
    for (var i = 0; i < bands.length; i++) {
      final x = width * (i + 0.5) / bands.length;
      points.add(Offset(x, _yFor(bands[i], height)));
    }

    final linePath = Path()..moveTo(points.first.dx, points.first.dy);
    for (var i = 1; i < points.length; i++) {
      final previous = points[i - 1];
      final current = points[i];
      final midX = (previous.dx + current.dx) / 2;
      linePath.cubicTo(
        midX,
        previous.dy,
        midX,
        current.dy,
        current.dx,
        current.dy,
      );
    }

    final fillPath = Path.from(linePath)
      ..lineTo(points.last.dx, height)
      ..lineTo(points.first.dx, height)
      ..close();

    canvas.drawPath(
      fillPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            primary.withValues(alpha: 0.42),
            primary.withValues(alpha: 0.04),
          ],
        ).createShader(Rect.fromLTWH(0, 0, width, height)),
    );

    canvas.drawPath(
      linePath,
      Paint()
        ..color = primary
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );

    for (final point in points) {
      canvas.drawCircle(point, 6, Paint()..color = Colors.white);
      canvas.drawCircle(
        point,
        6,
        Paint()
          ..color = primary.withValues(alpha: 0.75)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _EqualizerCurvePainter oldDelegate) {
    if (oldDelegate.primary != primary ||
        oldDelegate.gridColor != gridColor ||
        oldDelegate.maxDb != maxDb ||
        oldDelegate.bands.length != bands.length) {
      return true;
    }
    for (var i = 0; i < bands.length; i++) {
      if (oldDelegate.bands[i] != bands[i]) return true;
    }
    return false;
  }
}
