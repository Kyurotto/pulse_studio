import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Background playback across track completion', () {
    // A regression for: screen off + playlist -> the first track ends and the
    // next one never starts. Reporting "paused" at `completed` made
    // audio_service drop its foreground service and wake lock, so Android
    // could freeze the app before the completion handler advanced the queue.
    test('completed tracks stay in the media session playing state', () {
      final source = File(
        'packages/just_audio_background/lib/just_audio_background.dart',
      ).readAsStringSync();
      final compact = source.replaceAll(RegExp(r'\s+'), ' ');

      expect(
        compact,
        contains(
          'playing: _playing && _justAudioEvent.processingState != '
          'ProcessingStateMessage.idle,',
        ),
      );
      expect(
        compact,
        isNot(contains('ProcessingStateMessage.completed }')),
      );
    });
  });
}
