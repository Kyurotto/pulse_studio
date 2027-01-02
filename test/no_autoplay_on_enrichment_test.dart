import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/models/song_model.dart';
import 'package:music/services/soundcloud_hls_downloader.dart';
import 'package:music/services/track_enrichment_service.dart';
import 'package:path/path.dart' as p;

Song _importedSong({String id = 'spotify-autoplay-regression'}) {
  return Song(
    id: id,
    title: 'Background Resolved Track',
    artist: 'Test Artist',
    album: 'Test Album',
    duration: const Duration(minutes: 3),
    genre: 'Spotify',
    imageUrl: '',
    gradientColors: const [Colors.blue, Colors.purple],
    plays: '',
    lyrics: const [],
    audioUrl: '',
    isPreview: false,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Background enrichment must not autoplay', () {
    test(
      'resolving the queue cursor before the user presses play stays paused',
      () {
        final controller = MusicPlayerController();
        addTearDown(controller.dispose);

        final song = _importedSong();
        controller.addSong(song);

        // The queue cursor points at the first saved song on startup, but the
        // user has not started playback yet.
        expect(controller.currentSong?.id, song.id);
        expect(controller.isPlaying, isFalse);

        final changed = controller.applyEnrichmentForTesting(
          song,
          const TrackEnrichment(
            previewUrl: 'https://example.com/resolved-full-track.m4a',
            isFullTrack: true,
          ),
        );

        expect(changed, isTrue);
        expect(song.audioUrl, 'https://example.com/resolved-full-track.m4a');
        expect(
          controller.isPlaying,
          isFalse,
          reason: 'Background enrichment must not start playback on its own',
        );
      },
    );

    test(
      'background enrichment before play does not write into playback cache',
      () async {
        final controller = MusicPlayerController();
        addTearDown(controller.dispose);

        final song = _importedSong(id: 'spotify-no-cache-before-play');
        controller.addSong(song);
        final cacheFile = File(
          p.join(
            Directory.systemTemp.path,
            'pulse_streaming_cache',
            '${song.id}.metadata.json',
          ),
        );
        if (cacheFile.existsSync()) cacheFile.deleteSync();
        addTearDown(() {
          if (cacheFile.existsSync()) cacheFile.deleteSync();
        });

        controller.applyEnrichmentForTesting(
          song,
          const TrackEnrichment(
            previewUrl: 'https://example.com/resolved-full-track.m4a',
            isFullTrack: true,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(
          cacheFile.existsSync(),
          isFalse,
          reason: 'Playback cache must stay empty until the user plays music',
        );
      },
    );

    test(
      'background HLS enrichment before play does not pre-download audio',
      () async {
        final previousOverride =
            MusicPlayerController.debugHlsDownloadOverride;
        var hlsDownloads = 0;
        MusicPlayerController.debugHlsDownloadOverride = ({
          required playlistUrl,
          required target,
        }) async {
          hlsDownloads++;
          return 0;
        };
        addTearDown(() {
          MusicPlayerController.debugHlsDownloadOverride = previousOverride;
        });

        final controller = MusicPlayerController();
        addTearDown(controller.dispose);

        final song = _importedSong(id: 'radio-dyn-no-cache-before-play');
        controller.addSong(song);

        const hlsUrl =
            'https://manifest.googlevideo.com/api/manifest/hls_variant/expire/1';
        expect(SoundCloudHlsDownloader.isHlsPlaylistUrl(hlsUrl), isTrue);

        final changed = controller.applyEnrichmentForTesting(
          song,
          const TrackEnrichment(
            previewUrl: hlsUrl,
            isHlsAudio: true,
            isFullTrack: true,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(changed, isTrue);
        expect(song.audioUrl, hlsUrl);
        expect(controller.isPlaying, isFalse);
        expect(
          hlsDownloads,
          0,
          reason: 'Playback cache must stay empty until the user plays music',
        );
      },
    );

    test('enrichment still hot-swaps while user playback is active', () {
      final controller = MusicPlayerController();
      addTearDown(controller.dispose);

      final song = _importedSong(id: 'spotify-hot-swap');
      song.audioUrl = 'https://example.com/preview.m4a';
      song.isPreview = true;
      controller.addSong(song);
      controller.playSong(song);

      expect(controller.isPlaying, isTrue);

      final changed = controller.applyEnrichmentForTesting(
        song,
        const TrackEnrichment(
          previewUrl: 'https://example.com/full-track.m4a',
          isFullTrack: true,
        ),
      );

      expect(changed, isTrue);
      expect(song.audioUrl, 'https://example.com/full-track.m4a');
      expect(
        controller.isPlaying,
        isTrue,
        reason: 'An active playback session keeps playing after a hot-swap',
      );
    });
  });
}
