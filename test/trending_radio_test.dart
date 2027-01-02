import 'package:flutter_test/flutter_test.dart';
import 'package:music/data/local_database.dart';
import 'package:music/data/radio_station_presets.dart';
import 'package:music/data/trending_radio_curation.dart';
import 'package:music/services/cloud_radio_collection_service.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> useInMemoryDatabase() async {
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
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  setUp(() {
    CloudRadioCollectionService.debugPushOverride = (_) async {};
    CloudRadioCollectionService.debugPullOverride = () async => const [];
    RadioDiscoveryService.debugLiveTrendsFetcher = (_, _) async => const [];
  });

  tearDown(() {
    CloudRadioCollectionService.debugPushOverride = null;
    CloudRadioCollectionService.debugPullOverride = null;
    RadioDiscoveryService.debugLiveTrendsFetcher = null;
  });

  test('collections filter by category, language, and month', () async {
    final service = RadioDiscoveryService(clock: () => DateTime(2026, 12, 30));
    RadioDiscoveryService.debugLiveTrendsFetcher = (query, region) async {
      if (query.contains('tiktok')) {
        return region == 'PH'
            ? const [RadioTrackSeed('Taga TikTok', 'Artist T')]
            : const [RadioTrackSeed('Eng TikTok', 'Artist E')];
      }
      if (query.contains('movie')) {
        return region == 'PH'
            ? const [RadioTrackSeed('Taga Movie', 'Artist M')]
            : const [RadioTrackSeed('Eng Movie', 'Artist N')];
      }
      // Throwback returns only songs owned by TikTok.
      return const [
        RadioTrackSeed('Eng TikTok', 'Artist E'),
        RadioTrackSeed('Taga TikTok', 'Artist T'),
      ];
    };
    await service.syncTrendingCollections();

    final english = service.getTrendingCollection('tiktok', 'en', 2026, 12)!;
    final tagalog = service.getTrendingCollection('tiktok', 'tl', 2026, 12)!;
    final all = service.getTrendingCollection('tiktok', 'all', 2026, 12)!;

    expect(english.id, 'trending-tiktok-en-2026-12');
    expect(english.title, contains('English'));
    expect(english.songs.map((s) => s.title), contains('Eng TikTok'));
    expect(tagalog.songs.map((s) => s.title), contains('Taga TikTok'));
    expect(all.id, 'trending-tiktok-all-2026-12');

    final titles = all.songs.map((s) => s.title).toList();
    expect(titles, containsAll(['Eng TikTok', 'Taga TikTok']));
    expect(titles.length, titles.toSet().length, reason: 'no duplicate tracks');

    expect(service.getTrendingCollection('movie', 'en', 2026, 12), isNotNull);
    expect(
      service.getTrendingCollection('throwback', 'tl', 2026, 12),
      isNull,
      reason: 'songs owned by TikTok stay out of Throwback',
    );
    expect(
      service.getTrendingCollection('tiktok', 'en', 2026, 11),
      isNull,
      reason: 'a month without live songs stays empty',
    );
    expect(trendingRadioCategories.length, 3);
    expect(trendingRadioLanguageLabel('all'), 'All Languages');
  });

  test(
    'older monthly collections stay available after sync and year change',
    () async {
      await useInMemoryDatabase();
      RadioDiscoveryService.debugLiveTrendsFetcher = (query, region) async {
        if (query.contains('movie') && region == 'PH') {
          return const [RadioTrackSeed('Saved Movie Song', 'Artist M')];
        }
        return const [];
      };
      var now = DateTime(2026, 12, 20);
      final first = RadioDiscoveryService(clock: () => now);
      await first.syncTrendingCollections();
      final saved = first.getTrendingCollection('movie', 'tl', 2026, 12)!;
      expect(saved.songs, isNotEmpty);

      now = DateTime(2027, 1, 5);
      RadioDiscoveryService.debugLiveTrendsFetcher = (_, _) async => const [];
      final next = RadioDiscoveryService(clock: () => now);
      await next.loadCachedRadios();

      final archived = next.getTrendingCollection('movie', 'tl', 2026, 12);
      expect(archived, isNotNull);
      expect(
        archived!.songs.map((s) => s.title),
        saved.songs.map((s) => s.title),
      );
      expect(
        next.findStationById('radio-trending-movie-tl-2026-12')?.songs,
        isNotEmpty,
      );
      expect(
        next
            .getTrendingCollections(category: 'movie', language: 'all')
            .any((s) => s.id == 'trending-movie-all-2026-12'),
        isTrue,
      );
    },
  );

  test(
    'live trends fill current month and do not repeat across categories',
    () async {
      final service = RadioDiscoveryService(
        clock: () => DateTime(2026, 12, 30),
      );
      RadioDiscoveryService.debugLiveTrendsFetcher = (query, region) async {
        if (query.contains('tiktok')) {
          return const [
            RadioTrackSeed('Shared Hit', 'Artist A'),
            RadioTrackSeed('TikTok Only', 'Artist B'),
          ];
        }
        if (query.contains('movie')) {
          return const [
            RadioTrackSeed('Shared Hit', 'Artist A'),
            RadioTrackSeed('Movie Only', 'Artist C'),
          ];
        }
        return const [RadioTrackSeed('Shared Hit', 'Artist A')];
      };
      await service.syncTrendingCollections();

      final tiktok = service.getTrendingCollection('tiktok', 'en', 2026, 12)!;
      expect(
        tiktok.songs.map((s) => s.title),
        containsAll(['Shared Hit', 'TikTok Only']),
      );
      final movie = service.getTrendingCollection('movie', 'en', 2026, 12)!;
      final movieTitles = movie.songs.map((s) => s.title).toList();
      expect(movieTitles, contains('Movie Only'));
      expect(movieTitles, isNot(contains('Shared Hit')));
      expect(
        service.getTrendingCollection('throwback', 'en', 2026, 12),
        isNull,
        reason: 'only shared songs remain and their owner is TikTok',
      );
    },
  );

  test('live collections have 20+ songs and never repeat songs', () async {
    final service = RadioDiscoveryService(clock: () => DateTime(2026, 12, 30));
    RadioDiscoveryService.debugLiveTrendsFetcher = (query, region) async {
      final category = query.contains('tiktok')
          ? 'tiktok'
          : query.contains('movie')
          ? 'movie'
          : 'throwback';
      final lang = region == 'PH' ? 'tl' : 'en';
      return [
        for (var i = 1; i <= 20; i++)
          RadioTrackSeed('$category $lang Hit $i', 'Artist $category $lang $i'),
      ];
    };
    await service.syncTrendingCollections();

    final ownerByKey = <String, String>{};
    var collectionCount = 0;
    for (final category in trendingRadioCategories) {
      for (final language in trendingRadioLanguages) {
        final collections = service.getTrendingCollections(
          category: category.id,
          language: language,
        );
        for (final station in collections) {
          collectionCount++;
          expect(
            station.songs.length,
            greaterThanOrEqualTo(20),
            reason: '${station.id} has only ${station.songs.length} songs',
          );
          for (final song in station.songs) {
            final key =
                '${song.title.toLowerCase().trim()}|${song.artist.toLowerCase().trim()}';
            final owner = ownerByKey[key];
            expect(
              owner,
              isNull,
              reason:
                  '${song.title} by ${song.artist} repeats in ${station.id} and $owner',
            );
            ownerByKey[key] = station.id;
          }
        }
      }
    }
    expect(collectionCount, 6);
  });

  test(
    'two live queries for one collection merge without duplicates',
    () async {
      final service = RadioDiscoveryService(
        clock: () => DateTime(2026, 12, 30),
      );
      RadioDiscoveryService.debugLiveTrendsFetcher = (query, region) async {
        if (!query.contains('tiktok') || region != 'US') return const [];
        final second = query.contains('trending tiktok');
        return [
          RadioTrackSeed(second ? 'Live B' : 'Live A', 'Artist A'),
          const RadioTrackSeed('Shared Live', 'Artist S'),
        ];
      };
      await service.syncTrendingCollections();

      final titles = service
          .getTrendingCollection('tiktok', 'en', 2026, 12)!
          .songs
          .map((s) => s.title)
          .toList();
      expect(titles, containsAll(['Live A', 'Live B', 'Shared Live']));
      expect(titles.where((t) => t == 'Shared Live').length, 1);
    },
  );

  test(
    'remote collections merge additively without dropping local tracks',
    () async {
      await useInMemoryDatabase();
      RadioDiscoveryService.debugLiveTrendsFetcher = (query, region) async {
        if (query.contains('tiktok') && region == 'US') {
          return const [
            RadioTrackSeed('Local Dance Hit', 'Local Artist'),
            RadioTrackSeed('Golden', 'HUNTR/X, EJAE, Audrey Nuna, Rei Ami'),
          ];
        }
        return const [];
      };
      final service = RadioDiscoveryService(
        clock: () => DateTime(2026, 12, 30),
      );
      await service.syncTrendingCollections();
      final local = service.getTrendingCollection('tiktok', 'en', 2026, 12)!;
      expect(
        local.songs.map((s) => s.title),
        containsAll(['Local Dance Hit', 'Golden']),
      );

      final changed = service.mergeRemoteTrendingCollections([
      {
        'id': 'trending-tiktok-en-2026-12',
        'name': 'TikTok Dance Music (English) · December 2026',
        'category': 'tiktok',
        'language': 'en',
        'month': 12,
        'year': 2026,
        'updated_at': DateTime(2026, 12, 30).millisecondsSinceEpoch,
        'tracks': [
          {
            'id': 'remote-1',
            'title': 'Remote Dance Hit',
            'artist': 'Remote Artist',
          },
          {
            'id': 'remote-2',
            'title': 'Golden',
            'artist': 'HUNTR/X, EJAE, Audrey Nuna, Rei Ami',
          },
        ],
      },
      {
        'id': 'trending-movie-tl-2025-03',
        'name': 'Movie Music (Tagalog) · March 2025',
        'category': 'movie',
        'language': 'tl',
        'month': 3,
        'year': 2025,
        'updated_at': DateTime(2026, 12, 30).millisecondsSinceEpoch,
        'tracks': [
          {'id': 'remote-3', 'title': 'Bagong Kanta', 'artist': 'Artist'},
        ],
      },
    ]);

      expect(changed, isTrue);
      final english = service.getTrendingCollection('tiktok', 'en', 2026, 12)!;
      final titles = english.songs.map((s) => s.title).toList();
      expect(
        titles,
        containsAll(['Local Dance Hit', 'Remote Dance Hit', 'Golden']),
      );
      expect(titles.where((t) => t == 'Golden').length, 1);
      expect(
        service
            .getTrendingCollection('movie', 'tl', 2025, 3)
            ?.songs
            .map((s) => s.title),
        contains('Bagong Kanta'),
      );
    },
  );

  test('a missing session leaves the next radio pull due', () async {
    await useInMemoryDatabase();
    final service = RadioDiscoveryService(clock: () => DateTime(2026, 12, 30));
    CloudRadioCollectionService.debugPullOverride = null;
    await service.syncTrendingCollections();

    var pulls = 0;
    CloudRadioCollectionService.debugPullOverride = () async {
      pulls++;
      return const [];
    };
    await service.syncTrendingCollections();
    expect(pulls, 1);
    await service.syncTrendingCollections();
    expect(pulls, 1, reason: 'a successful empty read starts the TTL');
  });

  test(
    'sync pushes changed collections and pulls again only after the TTL',
    () async {
      var now = DateTime(2026, 12, 30, 9);
      final service = RadioDiscoveryService(clock: () => now);
      RadioDiscoveryService.debugLiveTrendsFetcher = (_, _) async => const [
        RadioTrackSeed('Live Hit', 'Artist'),
      ];
      var pushed = 0;
      var pulls = 0;
      CloudRadioCollectionService.debugPushOverride = (docs) async {
        pushed += docs.length;
      };
      CloudRadioCollectionService.debugPullOverride = () async {
        pulls++;
        return const [];
      };

      await service.syncTrendingCollections();
      final initialPushes = pushed;
      expect(initialPushes, greaterThan(0));
      expect(pulls, 1);

      await service.syncTrendingCollections();
      expect(pushed, initialPushes);
      expect(pulls, 1, reason: 'within TTL no remote pull runs');

      now = now.add(RadioDiscoveryService.tiktokTrendRefreshTtl);
      await service.syncTrendingCollections();
      expect(pulls, 2, reason: 'TikTok TTL is 6 hours');
      expect(pushed, initialPushes, reason: 'unchanged seeds push nothing');
    },
  );
}
