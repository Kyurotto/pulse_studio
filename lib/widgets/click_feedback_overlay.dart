import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';

/// Global non-blocking overlay that renders a smooth reactive ripple/glow
/// animation at the pointer position on every click or tap across the entire
/// app (Dashboard, Settings, Profile) on Phone, Windows, and Browser.
class ClickFeedbackOverlay extends StatefulWidget {
  const ClickFeedbackOverlay({super.key, required this.child});

  final Widget child;

  @override
  State<ClickFeedbackOverlay> createState() => _ClickFeedbackOverlayState();
}

class _ClickFeedbackOverlayState extends State<ClickFeedbackOverlay>
    with TickerProviderStateMixin {
  final List<_ClickPulse> _pulses = [];

  void _spawnPulse(Offset position) {
    final controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
    );
    final pulse = _ClickPulse(position: position, controller: controller);
    setState(() {
      _pulses.add(pulse);
    });
    controller.forward().whenComplete(() {
      if (!mounted) return;
      setState(() {
        _pulses.remove(pulse);
      });
      controller.dispose();
    });
  }

  @override
  void dispose() {
    for (final pulse in _pulses) {
      pulse.controller.dispose();
    }
    _pulses.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = AppTheme.primaryOf(context);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) => _spawnPulse(event.localPosition),
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (_pulses.isNotEmpty)
            IgnorePointer(
              child: CustomPaint(
                painter: _ClickPulsePainter(
                  pulses: _pulses,
                  color: accent,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ClickPulse {
  _ClickPulse({required this.position, required this.controller});

  final Offset position;
  final AnimationController controller;
}

class _ClickPulsePainter extends CustomPainter {
  _ClickPulsePainter({required this.pulses, required this.color})
      : super(
          repaint: Listenable.merge(pulses.map((p) => p.controller).toList()),
        );

  final List<_ClickPulse> pulses;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    for (final pulse in pulses) {
      final t = Curves.easeOutCubic.transform(pulse.controller.value);
      final opacity = (1.0 - t).clamp(0.0, 1.0);
      final radius = 8.0 + (t * 44.0);

      final fillPaint = Paint()
        ..color = color.withValues(alpha: 0.16 * opacity)
        ..style = PaintingStyle.fill;
      canvas.drawCircle(pulse.position, radius * 0.75, fillPaint);

      final ringPaint = Paint()
        ..color = color.withValues(alpha: 0.55 * opacity)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0 * (1.0 - t * 0.5);
      canvas.drawCircle(pulse.position, radius, ringPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ClickPulsePainter oldDelegate) =>
      oldDelegate.pulses.length != pulses.length || oldDelegate.color != color;
}
