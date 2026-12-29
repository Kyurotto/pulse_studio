import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../controllers/music_player_controller.dart';
import '../models/song_model.dart';

/// Lyrics calibration.
///
/// LRC timestamps are authored against the studio master; the audio actually
/// reaching the speakers is delayed by the output buffer, which differs per
/// device (Windows, Android, browser). The device-wide control fixes output
/// latency for every track at once; the per-song control handles an edition
/// whose LRC timestamps are off. Both persist across launches.
class LyricsSyncDialog extends StatefulWidget {
  final Song song;
  final MusicPlayerController controller;

  const LyricsSyncDialog({
    super.key,
    required this.song,
    required this.controller,
  });

  static Future<void> show(
    BuildContext context, {
    required Song song,
    required MusicPlayerController controller,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => LyricsSyncDialog(song: song, controller: controller),
    );
  }

  @override
  State<LyricsSyncDialog> createState() => _LyricsSyncDialogState();
}

class _LyricsSyncDialogState extends State<LyricsSyncDialog> {
  /// Follows the controller's persisted clamp so the dialog can never offer a
  /// range the player refuses to store.
  static final double _maxMs =
      MusicPlayerController.lyricsOffsetLimit.inMilliseconds.toDouble();
  static const double _stepMs = 50;

  late double _offsetMs;
  late double _globalOffsetMs;

  @override
  void initState() {
    super.initState();
    _offsetMs = widget.controller.lyricsOffsetMsFor(widget.song).toDouble();
    _globalOffsetMs = widget.controller.lyricsGlobalOffsetMs.toDouble();
  }

  double _clamp(double valueMs) => valueMs.clamp(-_maxMs, _maxMs).toDouble();

  double _snapped(double totalMs) => (totalMs / _stepMs).round() * _stepMs;

  void _applySong(double valueMs) {
    final clamped = _clamp(valueMs);
    setState(() => _offsetMs = clamped);
    unawaited(
      widget.controller.setLyricsOffset(
        widget.song,
        Duration(milliseconds: clamped.round()),
      ),
    );
  }

  void _applyGlobal(double valueMs) {
    final clamped = _clamp(valueMs);
    setState(() => _globalOffsetMs = clamped);
    unawaited(
      widget.controller.setGlobalLyricsOffset(
        Duration(milliseconds: clamped.round()),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const surface = Color(0xFF16181F);
    const muted = Color(0xFF9CA3AF);

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 420),
        padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
        decoration: BoxDecoration(
          color: surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
          boxShadow: const [
            BoxShadow(
              color: Color(0x99000000),
              blurRadius: 32,
              offset: Offset(0, 12),
            ),
          ],
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(Icons.tune_rounded, size: 18, color: Colors.white),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Lyrics sync',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: Colors.white,
                        letterSpacing: -0.2,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'Line the highlight up with the vocal. If lyrics feel behind '
                'the singer, move the highlight earlier.',
                style: TextStyle(fontSize: 12, color: muted),
              ),
              const SizedBox(height: 18),
              _OffsetSection(
                title: 'All songs on this device',
                subtitle:
                    'Fixes speaker or Bluetooth audio delay for every track.',
                offsetMs: _globalOffsetMs,
                maxMs: _maxMs,
                onChanged: _applyGlobal,
                onNudge: (delta) => _applyGlobal(_snapped(
                  _globalOffsetMs + delta,
                )),
                onReset: () => _applyGlobal(0),
              ),
              const SizedBox(height: 20),
              Container(height: 1, color: Colors.white.withValues(alpha: 0.08)),
              const SizedBox(height: 16),
              _OffsetSection(
                title: 'This song',
                subtitle: '${widget.song.title} · ${widget.song.artist}',
                offsetMs: _offsetMs,
                maxMs: _maxMs,
                onChanged: _applySong,
                onNudge: (delta) => _applySong(_snapped(_offsetMs + delta)),
                onReset: () => _applySong(0),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text(
                    'Done',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OffsetSection extends StatelessWidget {
  const _OffsetSection({
    required this.title,
    required this.subtitle,
    required this.offsetMs,
    required this.maxMs,
    required this.onChanged,
    required this.onNudge,
    required this.onReset,
  });

  static const double _stepMs = 50;

  final String title;
  final String subtitle;
  final double offsetMs;
  final double maxMs;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onNudge;
  final VoidCallback onReset;

  String get _label {
    if (offsetMs == 0) return 'Automatic';
    final sign = offsetMs > 0 ? '+' : '−';
    final seconds = (offsetMs.abs() / 1000).toStringAsFixed(2);
    return '$sign${seconds}s';
  }

  @override
  Widget build(BuildContext context) {
    const muted = Color(0xFF9CA3AF);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
            ),
            Text(
              _label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: offsetMs == 0 ? muted : const Color(0xFF6EE7B7),
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          subtitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, color: muted),
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            activeTrackColor: Colors.white,
            inactiveTrackColor: Colors.white24,
            thumbColor: Colors.white,
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          ),
          child: Slider(
            value: offsetMs,
            min: -maxMs,
            max: maxMs,
            divisions: (maxMs * 2 / _stepMs).round(),
            onChanged: onChanged,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 8,
            runSpacing: 2,
            children: const [
              Text(
                'Highlight later',
                style: TextStyle(fontSize: 11, color: muted),
              ),
              Text(
                'Highlight earlier',
                style: TextStyle(fontSize: 11, color: muted),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            _NudgeButton(label: '−0.5s', onTap: () => onNudge(-500)),
            _NudgeButton(label: '−50ms', onTap: () => onNudge(-_stepMs)),
            _NudgeButton(
              label: 'Reset',
              onTap: onReset,
              emphasized: offsetMs != 0,
            ),
            _NudgeButton(label: '+50ms', onTap: () => onNudge(_stepMs)),
            _NudgeButton(label: '+0.5s', onTap: () => onNudge(500)),
          ],
        ),
      ],
    );
  }
}

class _NudgeButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  final bool emphasized;

  const _NudgeButton({
    required this.label,
    required this.onTap,
    this.emphasized = false,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: emphasized
                ? Colors.white.withValues(alpha: 0.16)
                : Colors.white.withValues(alpha: 0.07),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
          ),
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
        ),
      ),
    );
  }
}
