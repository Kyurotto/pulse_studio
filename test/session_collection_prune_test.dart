import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';

void main() {
  test('session sets are capped and evict the oldest ids', () {
    final ids = <String>{};
    final total = MusicPlayerController.sessionIdCollectionCap + 25;
    for (var i = 0; i < total; i++) {
      ids.add('song-$i');
    }

    MusicPlayerController.trimSessionSet(ids);

    expect(ids.length, MusicPlayerController.sessionIdCollectionCap);
    // The 25 oldest ids fall out; the newest 2000 stay.
    expect(ids.contains('song-0'), isFalse);
    expect(ids.contains('song-24'), isFalse);
    expect(ids.contains('song-25'), isTrue);
    expect(ids.contains('song-${total - 1}'), isTrue);
  });

  test('session sets below the cap are left untouched', () {
    final ids = {'a', 'b', 'c'};
    MusicPlayerController.trimSessionSet(ids);
    expect(ids, {'a', 'b', 'c'});
  });

  test('session maps are capped and evict the oldest keys', () {
    final entries = <String, int>{};
    final total = MusicPlayerController.sessionIdCollectionCap + 10;
    for (var i = 0; i < total; i++) {
      entries['song-$i'] = i;
    }

    MusicPlayerController.trimSessionMap(entries);

    expect(entries.length, MusicPlayerController.sessionIdCollectionCap);
    expect(entries.containsKey('song-0'), isFalse);
    expect(entries.containsKey('song-9'), isFalse);
    expect(entries.containsKey('song-10'), isTrue);
    expect(entries['song-${total - 1}'], total - 1);
  });

  test('pruning drops ids for songs removed from the library', () {
    final ids = {'keep-1', 'keep-2', 'gone-1'};
    MusicPlayerController.pruneRemovedSessionIds(ids, {'keep-1', 'keep-2'});
    expect(ids, {'keep-1', 'keep-2'});
  });

  test('stale attempt timestamps are dropped but recent ones are kept', () {
    final now = DateTime(2026, 1, 1, 12);
    final attempts = <String, DateTime>{
      'old': now.subtract(const Duration(hours: 2)),
      'edge': now.subtract(
        MusicPlayerController.sessionAttemptRetention +
            const Duration(minutes: 1),
      ),
      'fresh': now.subtract(const Duration(minutes: 5)),
    };

    MusicPlayerController.pruneAgedSessionAttempts(attempts, now);

    expect(attempts.keys, ['fresh']);
  });
}
