import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:music/data/local_database.dart';
import 'package:music/data/radio_station_presets.dart';
import 'package:music/models/song_model.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:music/services/track_enrichment_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Song _song({
  required String id,
  required String title,
  String artist = 'Hev Abi',
}) {
  return Song(
    id: id,
    title: title,
    artist: artist,
    album: title,
    duration: const Duration(minutes: 3),
    genre: 'Hip-Hop',
    imageUrl: '',
    gradientColors: const [],
    plays: '',
    lyrics: const [],
  );
}

http.Client _catalogClient() {
  return MockClient((request) async {
    final body = jsonEncode({
      'results': [
        {
          'trackId': 1,
          'artistId': 1,
          'trackName': 'Walang Alam',
          'artistName': 'Hev Abi',
          'collectionName': 'Kung Alam Mo Lang',
          'trackTimeMillis': 192000,
          'artworkUrl100': 'https://example.com/a/100x100bb.jpg',
          'previewUrl': 'https://example.com/preview.m4a',
          'primaryGenreName': 'Hip-Hop',
        },
        {
          'trackId': 2,
          'artistId': 1,
          'trackName': 'Babaero',
          'artistName': 'Hev Abi',
          'collectionName': 'Babaero',
          'trackTimeMillis': 180000,
          'artworkUrl100': 'https://example.com/b/100x100bb.jpg',
          'previewUrl': 'https://example.com/preview2.m4a',
          'primaryGenreName': 'Hip-Hop',
        },
      ],
    });
    return http.Response(
      body,
      200,
      headers: {'content-type': 'application/json'},
    );
  });
}

http.Client _offlineClient() {
  return MockClient((request) async {
    throw http.ClientException('offline');
  });
}

class _FakeNewReleaseEnrichment extends TrackEnrichmentService {
  _FakeNewReleaseEnrichment() : super(client: _offlineClient());

  final List<String> calls = [];
  final List<int> limits = [];

  @override
  Future<List<YouTubeSearchHit>> searchYouTubeSongs(
    String query, {
    int limit = 12,
    String? region,
  }) async {
    calls.add(query);
    limits.add(limit);
    return [
      for (var i = 0; i < 15; i++)
        YouTubeSearchHit(
          videoId: 'vid-${calls.length}-$i',
          title: 'Bagong Kanta ${calls.length} $i',
          artist: 'Artist ${calls.length} $i',
          durationSeconds: 210,
        ),
    ].take(limit).toList();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('curated stations', () {
    test('popular stations are non-empty and carry playable metadata', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final stations = service.getPopularStations();
      expect(stations, isNotEmpty);
      expect(stations.every((s) => s.songs.isNotEmpty), isTrue);
      expect(stations.any((s) => s.id == 'flow-g'), isTrue);
    });

    test('recommended stations contain the curated OPM presets', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final titles = service.getRecommendedStations().map((s) => s.title);
      expect(
        titles,
        containsAll([
          'Tothapi Radio',
          'Maki Radio',
          'Lola Amour Radio',
          'Orange & Lemons Radio',
          'Arthur Nery Radio',
          'TJ Monterde Radio',
        ]),
      );
    });

    test('recents fall back to the curated default order', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final recent = service.getRecentStations();
      expect(recent.map((s) => s.id).toList(), [
        'artist-hev-abi',
        'artist-flow-g',
        'recent-black-clover-op',
        'recent-2000s',
        'artist-sugarfree',
      ]);
    });

    test('top mixes are labelled and non-empty', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final mixes = service.getTopMixes();
      expect(mixes.length, 5);
      expect(mixes.first.title, '2000s Mix');
      expect(mixes.map((m) => m.title), contains('Adie Mix'));
      expect(mixes.every((m) => m.songs.isNotEmpty), isTrue);
    });

    test('more-like defaults to Hev Abi and starts with the seed artist', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final stations = service.getMoreLikeStations('');
      expect(stations, isNotEmpty);
      expect(stations.first.artistName, 'Hev Abi');
      expect(stations.length, greaterThan(1));
    });

    test('more-like uses the requested artist as the seed', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final stations = service.getMoreLikeStations('Maki');
      expect(stations.first.title, 'Maki Radio');
      expect(stations.every((s) => s.songs.isNotEmpty), isTrue);
    });
  });

  group('accurate curated catalog and live hydration', () {
    void expectUniqueAndScopedSongs(
      List<Song> songs,
      List<String> allowedArtists,
    ) {
      expect(songs, isNotEmpty);
      expect(songs.map((s) => s.id).toSet(), hasLength(songs.length));
      expect(
        songs
            .map((s) => '${s.title.toLowerCase()}|${s.artist.toLowerCase()}')
            .toSet(),
        hasLength(songs.length),
      );
      for (final song in songs) {
        expect(
          RadioDiscoveryService.songMatchesAnyArtist(song, allowedArtists),
          isTrue,
          reason: '"${song.title}" by "${song.artist}" is not in $allowedArtists',
        );
      }
    }

    test('artist matching uses whole slug tokens and rejects empty input', () {
      expect(artistNamesMatch('Adie', 'Adie, Janine Berdin'), isTrue);
      expect(artistNamesMatch('Adie', 'Sadie'), isFalse);
      expect(artistNamesMatch('Ben', 'Ben&Ben'), isFalse);
      expect(artistNamesMatch('Cup of Joe', 'Cup of Joe & Janine'), isTrue);
      expect(findArtistPreset(''), isNull);
    });

    test('recommended stations keep only seed and collaborator artists offline', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final stations = service.getRecommendedStations();
      expect(stations, isNotEmpty);
      for (final station in stations) {
        final preset = findArtistPreset(station.artistName)!;
        final allowed = [preset.name, ...preset.collaborators];
        expectUniqueAndScopedSongs(station.songs, allowed);
        expect(
          station.songs.take(preset.tracks.length).map((s) => s.title),
          preset.tracks.map((t) => t.title),
        );
        expect(
          station.toPlaylist().songIds,
          station.songs.map((s) => s.id).toList(),
        );
      }
    });

    test('Lola Amour offline radio contains only Lola Amour, Ben&Ben, Cup of Joe, and Dilaw', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final station = service.findStationById('radio-artist-lola-amour')!;
      expectUniqueAndScopedSongs(station.songs, [
        'Lola Amour',
        'Ben&Ben',
        'Cup of Joe',
        'Dilaw',
      ]);
      expect(station.songs.any((s) => s.artist.contains('Hev Abi')), isFalse);
      expect(station.songs.any((s) => s.artist.contains('Flow G')), isFalse);
      expect(station.songs.any((s) => s.artist.contains('Bruno Mars')), isFalse);
      expect(station.songs.length, lessThan(30));
    });

    test('more-like VK Blanka only returns J-Pop collaborators and no unrelated fallback tracks', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final stations = service.getMoreLikeStations('VK Blanka');
      expect(stations.map((s) => s.artistName).toList(), [
        'VK Blanka',
        'Vaundy',
        'Kenshi Yonezu',
        'Official HIGE DANdism',
      ]);
      for (final station in stations.skip(1)) {
        expect(station.songs, isEmpty);
      }
    });

    test('more-like Arthur Nery keeps matching OPM stations and seeds first', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final stations = service.getMoreLikeStations('Arthur Nery');
      final first = stations.first;
      expect(first.title, 'Arthur Nery Radio');
      final preset = findArtistPreset('Arthur Nery')!;
      expectUniqueAndScopedSongs(first.songs, [preset.name, ...preset.collaborators]);
      expect(first.songs.take(3).map((s) => s.title), [
        'Binhi',
        'Pagsamo',
        'Isa Lang',
      ]);
      expect(stations.any((s) => s.artistName == 'VK Blanka'), isFalse);
      expect(stations.any((s) => s.artistName == 'Hev Abi'), isFalse);
    });

    test('top mixes keep only seed artists offline', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final mixes = service.getTopMixes();
      expect(mixes, hasLength(5));
      for (final mix in mixes) {
        final preset = radioMixPresets.firstWhere((p) => p.id == mix.id);
        final allowed = [for (final seed in preset.tracks) seed.artist];
        expectUniqueAndScopedSongs(mix.songs, allowed);
        expect(
          mix.songs.take(preset.tracks.length).map((s) => s.title),
          preset.tracks.map((t) => t.title),
        );
        expect(
          mix.toPlaylist().songIds,
          mix.songs.map((s) => s.id).toList(),
        );
      }
    });

    test('hydrateStation fetches 40 accurate tracks and filters wrong-artist and karaoke hits', () async {
      final queried = <Uri>[];
      final mockClient = MockClient((request) async {
        queried.add(request.url);
        final term = request.url.queryParameters['term'] ?? '';
        final results = <Map<String, dynamic>>[
          for (var i = 1; i <= 10; i++)
            {
              'trackId': '${term.hashCode.abs()}_$i',
              'artistId': 1,
              'trackName': '$term Track $i',
              'artistName': term,
              'collectionName': '$term Album',
              'trackTimeMillis': 200000,
              'artworkUrl100': 'https://example.com/$i/100x100bb.jpg',
              'primaryGenreName': 'OPM',
            },
          // Wrong-artist trap (e.g. Maki - Dilaw returned for "Dilaw").
          {
            'trackId': '${term.hashCode.abs()}_bad',
            'artistId': 1,
            'trackName': term,
            'artistName': 'Unrelated Artist',
            'collectionName': 'Trap',
            'trackTimeMillis': 180000,
          },
          // Karaoke trap.
          {
            'trackId': '${term.hashCode.abs()}_karaoke',
            'artistId': 1,
            'trackName': '$term Song (Karaoke Version)',
            'artistName': term,
            'collectionName': 'Karaoke',
            'trackTimeMillis': 180000,
          },
        ];
        return http.Response(
          jsonEncode({'results': results}),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final service = RadioDiscoveryService(client: mockClient);
      final base = service.findStationById('radio-artist-lola-amour')!;
      final hydrated = await service.hydrateStation(base);

      expect(hydrated.songs.length, greaterThanOrEqualTo(40));
      expectUniqueAndScopedSongs(hydrated.songs, [
        'Lola Amour',
        'Ben&Ben',
        'Cup of Joe',
        'Dilaw',
      ]);
      expect(
        hydrated.songs.any((s) => s.artist == 'Unrelated Artist'),
        isFalse,
      );
      expect(
        hydrated.songs.any((s) => s.title.toLowerCase().contains('karaoke')),
        isFalse,
      );
      expect(
        queried.every((u) => u.queryParameters['country'] == 'PH'),
        isTrue,
      );
    });
  });

  group('artist radio search', () {
    test('empty queries return null', () async {
      final service = RadioDiscoveryService(client: _offlineClient());
      expect(await service.searchArtistRadio('   '), isNull);
    });

    test('provider failures fall back to curated station metadata', () async {
      final service = RadioDiscoveryService(client: _offlineClient());
      final station = await service.searchArtistRadio('Hev Abi');
      expect(station, isNotNull);
      expect(station!.title, 'Hev Abi Radio');
      expect(station.songs, isNotEmpty);
    });

    test('catalog results are parsed, de-duplicated and cached', () async {
      final service = RadioDiscoveryService(client: _catalogClient());
      final first = await service.searchArtistRadio('Hev Abi');
      final second = await service.searchArtistRadio('Hev Abi');
      expect(first, isNotNull);
      expect(first!.songs.length, 2);
      expect(first.songs.first.title, 'Walang Alam');
      expect(identical(first, second), isTrue);
    });
  });

  group('track de-duplication', () {
    test('removes duplicate ids and duplicate title/artist pairs', () {
      final songs = [
        _song(id: 'a', title: 'Walang Alam'),
        _song(id: 'a', title: 'Walang Alam (duplicate id)'),
        _song(id: 'b', title: 'Walang Alam'),
        _song(id: 'c', title: 'Babaero'),
      ];
      final result = RadioDiscoveryService.dedupeSongs(songs);
      expect(result.map((s) => s.id).toList(), ['a', 'c']);
    });
  });

  group('recent station bookkeeping', () {
    test('recording a played station updates the seed and recents', () async {
      final service = RadioDiscoveryService(client: _offlineClient());
      final station = service.getRecommendedStations().first;
      await service.recordStationPlayed(station);
      expect(service.lastPlayedArtist, station.artistName);
      expect(service.getRecentStations().first.id, station.id);
      expect(
        service.getMoreLikeStations(service.lastPlayedArtist).first.artistName,
        station.artistName,
      );
    });

    test(
      'refresh keeps curated defaults when no history is available',
      () async {
        final service = RadioDiscoveryService(client: _offlineClient());
        await service.refreshRecentStations();
        expect(service.getRecentStations(), isNotEmpty);
        expect(service.getRecentStations().first.id, 'artist-hev-abi');
      },
    );
  });

  group('RadioStation serialization', () {
    test('never persists resolved audio fields', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final station = service.getPopularRadios().first;
      final song = station.songs.first;
      song.audioUrl = 'https://example.com/cover.mp3';
      song.isPreview = true;
      song.isYouTubeAudio = true;
      song.youtubeVideoId = 'abc123';

      final map = station.toMap();
      final songMap = (map['songs'] as List).first as Map<String, dynamic>;
      expect(songMap.containsKey('audioUrl'), isFalse);
      expect(songMap.containsKey('isPreview'), isFalse);
      expect(songMap.containsKey('isYouTubeAudio'), isFalse);
      expect(songMap.containsKey('youtubeVideoId'), isFalse);
    });

    test('ignores legacy persisted audio fields on load', () {
      final service = RadioDiscoveryService(client: _offlineClient());
      final map = service.getPopularRadios().first.toMap();
      final songMap = (map['songs'] as List).first as Map<String, dynamic>;
      songMap['audioUrl'] = 'https://example.com/stale-cover.mp3';
      songMap['isPreview'] = true;
      songMap['isYouTubeAudio'] = true;
      songMap['youtubeVideoId'] = 'stale123';

      final song = RadioStation.fromMap(map).songs.first;
      expect(song.audioUrl, isEmpty);
      expect(song.isPreview, isFalse);
      expect(song.isYouTubeAudio, isFalse);
      expect(song.youtubeVideoId, isEmpty);
    });
  });

  test('knownCatalogSongIds covers curated and mix songs', () {
    final service = RadioDiscoveryService(client: _offlineClient());
    final ids = service.knownCatalogSongIds();
    expect(ids, contains('radio-bnb-1'));
    expect(ids, contains('dm-1-1'));
    expect(ids.any((id) => id.startsWith('preset-')), isTrue);
    expect(ids.any((id) => id.startsWith('seed-')), isTrue);
  });

  group('new releases station', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    test('fetches enough songs to fill the station track limit', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('''
        CREATE TABLE IF NOT EXISTS app_settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
      LocalDatabase.setDatabaseForTesting(db);
      addTearDown(() async {
        LocalDatabase.setDatabaseForTesting(null);
        await db.close();
      });

      final enrichment = _FakeNewReleaseEnrichment();
      final service = RadioDiscoveryService(
        client: _offlineClient(),
        enrichmentService: enrichment,
      );

      final station = await service.fetchNewReleaseStation(force: true);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        station.songs.length,
        RadioDiscoveryService.expandedStationTrackLimit,
      );
      expect(enrichment.calls.length, greaterThan(2));
      expect(
        enrichment.limits.every(
          (limit) => limit == RadioDiscoveryService.expandedStationTrackLimit,
        ),
        isTrue,
      );
    });
  });

  group('loadCachedRadios deduplication and retry', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    test('overlapping calls share the same in-flight future', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('''
        CREATE TABLE IF NOT EXISTS app_settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
      LocalDatabase.setDatabaseForTesting(db);
      addTearDown(() async {
        LocalDatabase.setDatabaseForTesting(null);
        await db.close();
      });

      final service = RadioDiscoveryService(client: _offlineClient());
      final first = service.loadCachedRadios();
      final second = service.loadCachedRadios();
      expect(identical(first, second), isTrue);
      await Future.wait([first, second]);
    });

    test('cache read failure leaves loadCachedRadios retryable', () async {
      final badDb = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await badDb.execute('''
        CREATE TABLE IF NOT EXISTS app_settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
      await badDb.insert('app_settings', {
        'key': 'cached_trending_radios',
        'value': '{not-valid-json',
      });
      LocalDatabase.setDatabaseForTesting(badDb);
      addTearDown(() async {
        LocalDatabase.setDatabaseForTesting(null);
        await badDb.close();
      });

      final service = RadioDiscoveryService(client: _offlineClient());
      await service.loadCachedRadios();

      // Fix the cached payload and verify retry re-reads and hydrates.
      final station = service.getPopularRadios().first;
      await badDb.update(
        'app_settings',
        {'value': jsonEncode([station.toMap()])},
        where: 'key = ?',
        whereArgs: ['cached_trending_radios'],
      );
      await badDb.insert('app_settings', {
        'key': 'last_played_artist',
        'value': 'Maki',
      });

      await service.loadCachedRadios();
      expect(service.lastPlayedArtist, 'Maki');
    });
  });
}
