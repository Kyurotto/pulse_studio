import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/models/song_model.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:music/views/playlist_screen.dart';

Song _metadataSong(String id, String title, String artist) => Song(
      id: id,
      title: title,
      artist: artist,
      album: title,
      duration: const Duration(minutes: 3),
      genre: 'Pop',
      imageUrl: '',
      gradientColors: const [],
      plays: '1M',
      lyrics: const [],
      isPreview: false,
    );

RadioStation _station(String title, List<Song> songs) => RadioStation(
      id: 'nr-test',
      title: title,
      artistName: 'Various Artists',
      subtitle: 'Fresh tracks',
      backgroundColor: const Color(0xFF1E3A8A),
      gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
      songs: songs,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Instant radio metadata insertion', () {
    test(
      'insertRadioMetadata adds unique songs once and never resolves audio',
      () {
        final controller = MusicPlayerController();
        final station = _station('New Releases Radio', [
          _metadataSong('nr-1', 'First Song', 'Artist A'),
          _metadataSong('nr-2', 'Second Song', 'Artist B'),
        ]);
        final playlist = controller.fastImportRadioStation(station);

        expect(controller.songsForPlaylist(playlist.id).map((s) => s.id),
            ['nr-1', 'nr-2']);
        for (final id in ['nr-1', 'nr-2']) {
          final song = controller.allSongs.firstWhere((s) => s.id == id);
          expect(song.hasAudio, isFalse);
          expect(song.isLocating, isTrue);
          expect(controller.isEnriching(id), isFalse);
        }

        // Re-importing the same metadata is a no-op with no extra songs or enrichment.
        final second = controller.insertRadioMetadata(playlist, [
          _metadataSong('nr-1', 'First Song', 'Artist A'),
          _metadataSong('nr-2', 'Second Song', 'Artist B'),
        ]);
        expect(second, isEmpty);
        expect(controller.songsForPlaylist(playlist.id).length, 2);
        expect(controller.isEnriching('nr-1'), isFalse);

        // Incremental addition of one new track preserves the existing list.
        final third = controller.insertRadioMetadata(playlist, [
          _metadataSong('nr-3', 'Third Song', 'Artist C'),
        ]);
        expect(third.map((s) => s.id), ['nr-3']);
        expect(controller.songsForPlaylist(playlist.id).map((s) => s.id),
            ['nr-1', 'nr-2', 'nr-3']);
        expect(controller.isEnriching('nr-3'), isFalse);

        controller.dispose();
      },
    );

    test(
      'inserting new radio metadata preserves current playback, queue and index',
      () {
        final controller = MusicPlayerController();
        final current = _metadataSong('playing-1', 'Now Playing', 'Artist P');
        final queued = _metadataSong('queued-1', 'Up Next', 'Artist Q');
        controller.playSong(current);
        controller.queue.add(queued);

        final playlist = controller.fastImportRadioStation(
          _station('New Releases Radio', [
            _metadataSong('nr-10', 'Fresh Song', 'Artist F'),
          ]),
        );
        final inserted = controller.insertRadioMetadata(playlist, [
          _metadataSong('nr-11', 'Fresher Song', 'Artist G'),
        ]);

        expect(inserted.map((s) => s.id), ['nr-11']);
        expect(controller.currentSong?.id, 'playing-1');
        expect(controller.currentIndex, 0);
        expect(controller.queue.map((s) => s.id), ['playing-1', 'queued-1']);
        expect(controller.isEnriching('nr-10'), isFalse);
        expect(controller.isEnriching('nr-11'), isFalse);

        controller.dispose();
      },
    );

    testWidgets(
      'New Releases station auto-locates tracks like other radios',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final previousOnlineOverride =
            MusicPlayerController.debugDeviceOnlineOverride;
        final onlineGate = Completer<bool>();
        MusicPlayerController.debugDeviceOnlineOverride =
            () => onlineGate.future;
        addTearDown(() {
          MusicPlayerController.debugDeviceOnlineOverride =
              previousOnlineOverride;
          if (!onlineGate.isCompleted) onlineGate.complete(false);
        });
        final controller = MusicPlayerController();
        final station = RadioStation(
          id: RadioDiscoveryService.newReleaseStationId,
          title: 'New Releases',
          artistName: '',
          subtitle: 'Fresh tracks',
          backgroundColor: const Color(0xFF7C3AED),
          gradientColors: const [Color(0xFF7C3AED), Color(0xFFEC4899)],
          songs: [
            _metadataSong('radio-newrelease-yt1', 'Fresh Song', 'Artist F'),
          ],
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlaylistScreen(
                playlist: station.toPlaylist(),
                songs: station.songs,
                controller: controller,
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        expect(find.text('Fresh Song'), findsOneWidget);
        expect(
          controller.isEnriching('radio-newrelease-yt1'),
          isTrue,
          reason: 'Opening the New Releases radio must start locating tracks',
        );
        final locatingBadge = find.byWidgetPredicate(
          (widget) =>
              widget is Text &&
              (widget.data == 'LOCATING' || widget.data == 'NOT FOUND'),
        );
        expect(locatingBadge, findsWidgets);

        onlineGate.complete(false);
        await tester.pump();
        controller.dispose();
        await tester.pump();
      },
    );

    test('audio resolution happens on demand when a metadata-only song plays',
        () async {
      final controller = MusicPlayerController();
      final song = _metadataSong('nr-play-1', 'Play Song', 'Artist P');
      final playlist = controller.fastImportRadioStation(
        _station('New Releases Radio', [song]),
      );
      expect(playlist.songIds, ['nr-play-1']);
      expect(song.hasAudio, isFalse);
      expect(controller.isEnriching('nr-play-1'), isFalse);

      var resolvedOrResolving = false;
      void onChanged() {
        if (controller.isEnriching('nr-play-1') ||
            controller.currentSong?.hasAudio == true) {
          resolvedOrResolving = true;
        }
      }

      controller.addListener(onChanged);
      controller.playSong(song);
      for (var i = 0; i < 20 && !resolvedOrResolving; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      controller.removeListener(onChanged);
      expect(resolvedOrResolving, isTrue);

      controller.playSong(song);
      expect(controller.queue.map((s) => s.id), ['nr-play-1']);
      expect(controller.currentIndex, 0);

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
  });
}
