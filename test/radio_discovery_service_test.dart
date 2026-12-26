import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:music/models/song_model.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:music/services/track_enrichment_service.dart';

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

Map<String, dynamic> _ytMusicItem(
  String videoId,
  String title,
  String artist,
  String duration, {
  String? type,
}) {
  return {
    'musicResponsiveListItemRenderer': {
      'playlistItemData': {'videoId': videoId},
      'flexColumns': [
        {
          'musicResponsiveListItemFlexColumnRenderer': {
            'text': {
              'runs': [
                {'text': title},
              ],
            },
          },
        },
        {
          'musicResponsiveListItemFlexColumnRenderer': {
            'text': {
              'runs': [
                if (type != null) {'text': type},
                if (type != null) {'text': ' • '},
                {'text': artist},
                {'text': ' • '},
                {'text': duration},
              ],
            },
          },
        },
      ],
    },
  };
}

http.Client _newReleaseYouTubeClient(
  List<String> queries, [
  List<String>? regions,
]) {
  return MockClient((request) async {
    if (request.url.host == 'music.youtube.com') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      queries.add(body['query']?.toString() ?? '');
      final client = (body['context'] as Map<String, dynamic>?)?['client']
          as Map<String, dynamic>?;
      if (regions != null) regions.add(client?['gl']?.toString() ?? '');
      final payload = jsonEncode({
        'contents': {
          'tabbedSearchResultsRenderer': {
            'tabs': [
              {
                'tabRenderer': {
                  'content': {
                    'sectionListRenderer': {
                      'contents': [
                        {
                          'musicShelfRenderer': {
                            'contents': [
                              _ytMusicItem(
                                'vid1',
                                'Bagong Kanta',
                                'Artist A',
                                '4:56',
                              ),
                              _ytMusicItem(
                                'vid2',
                                'Fresh Track',
                                'Artist B',
                                '3:05',
                              ),
                            ],
                          },
                        },
                      ],
                    },
                  },
                },
              },
            ],
          },
        },
      });
      return http.Response(
        payload,
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    return http.Response(
      jsonEncode({
        'contents': {
          'sectionListRenderer': {'contents': []},
        },
      }),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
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

  group('new releases radio', () {
    test('query detection recognizes new-music searches', () {
      expect(RadioDiscoveryService.isNewReleaseQuery('new release'), isTrue);
      expect(RadioDiscoveryService.isNewReleaseQuery('New Music 2026'), isTrue);
      expect(RadioDiscoveryService.isNewReleaseQuery('bagong kanta'), isTrue);
      expect(RadioDiscoveryService.isNewReleaseQuery('latest songs'), isTrue);
      expect(RadioDiscoveryService.isNewReleaseQuery('Hev Abi'), isFalse);
      expect(RadioDiscoveryService.isNewReleaseQuery('Ben&Ben'), isFalse);
    });

    test('fetches new releases from YouTube and caches the station', () async {
      final queries = <String>[];
      final regions = <String>[];
      final service = RadioDiscoveryService(
        client: _offlineClient(),
        enrichmentService: TrackEnrichmentService(
          client: _newReleaseYouTubeClient(queries, regions),
        ),
      );

      final station = await service.fetchNewReleaseStation();
      expect(station.id, RadioDiscoveryService.newReleaseStationId);
      expect(station.title, 'New Releases');
      expect(station.artistName, isEmpty);
      expect(station.songs.length, 2);

      final first = station.songs.first;
      expect(first.id, 'radio-newrelease-vid1');
      expect(first.youtubeVideoId, 'vid1');
      expect(first.title, 'Bagong Kanta');
      expect(first.artist, 'Artist A');
      expect(first.duration, const Duration(minutes: 4, seconds: 56));
      expect(first.imageUrl, contains('vid1'));

      expect(queries, hasLength(2));
      expect(queries.first, contains('Tagalog new songs'));
      expect(queries.last, contains('US English songs'));
      expect(regions, ['PH', 'US']);
      expect(queries.any((q) => q.contains('OPM')), isFalse);

      final again = await service.fetchNewReleaseStation();
      expect(identical(again, station), isTrue);
      expect(queries, hasLength(2));
      expect(identical(service.getNewReleaseStation(), station), isTrue);
      expect(
        identical(service.findStationById('radio-new-releases'), station),
        isTrue,
      );
    });

    test(
      'falls back to curated recent releases when YouTube is unavailable',
      () async {
        final service = RadioDiscoveryService(
          client: _offlineClient(),
          enrichmentService: TrackEnrichmentService(client: _offlineClient()),
        );

        final station = await service.fetchNewReleaseStation();
        expect(station.id, RadioDiscoveryService.newReleaseStationId);
        expect(station.songs, isNotEmpty);
        expect(station.songs.map((s) => s.id), contains('recent-1'));
        expect(
          service.findStationById('radio-new-releases')?.songs,
          isNotEmpty,
        );
      },
    );

    test('keeps only music hits from YouTube Music song results', () async {
      final params = <String?>[];
      final client = MockClient((request) async {
        if (request.url.host == 'music.youtube.com') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          params.add(body['params'] as String?);
          return http.Response(
            jsonEncode({
              'contents': {
                'tabbedSearchResultsRenderer': {
                  'tabs': [
                    {
                      'tabRenderer': {
                        'content': {
                          'sectionListRenderer': {
                            'contents': [
                              {
                                'itemSectionRenderer': {
                                  'contents': [
                                    _ytMusicItem(
                                      'ok',
                                      'Bagong Kanta',
                                      'Artist A',
                                      '3:20',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'med',
                                      'Full Moon Meditation',
                                      'Zen',
                                      '1:02:00',
                                      type: 'Video',
                                    ),
                                    _ytMusicItem(
                                      'judge',
                                      'ICC Judge Corner',
                                      'Law Talk',
                                      '12:30',
                                      type: 'Video',
                                    ),
                                    _ytMusicItem(
                                      'books',
                                      '5 Books You Need',
                                      'Reads',
                                      '8:00',
                                      type: 'Video',
                                    ),
                                    _ytMusicItem(
                                      'pod',
                                      'Music Talk',
                                      'Host',
                                      '10:00',
                                      type: 'Podcast',
                                    ),
                                    _ytMusicItem(
                                      'week',
                                      'New Songs of the Week',
                                      'Channel',
                                      '3:10',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'hits',
                                      'OPM Hits Nonstop',
                                      'Channel',
                                      '5:10',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'books2',
                                      '5 Books You Need to Read',
                                      'Reads',
                                      '8:00',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'icc2',
                                      'ICC Judge Corner',
                                      'Law Talk',
                                      '12:30',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'moon2',
                                      'Full Moon Meditation',
                                      'Zen',
                                      '10:00',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'cyr',
                                      'Новая песня',
                                      'Artist',
                                      '3:20',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'channel',
                                      'Sana',
                                      'OPM Viral Sounds',
                                      '3:20',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'zero',
                                      'Bagong Awit',
                                      'Artist Z',
                                      '0:00',
                                      type: 'Song',
                                    ),
                                    _ytMusicItem(
                                      'mix',
                                      'Afro House Mix 2026',
                                      'DJ',
                                      '5:00',
                                      type: 'Song',
                                    ),
                                  ],
                                },
                              },
                            ],
                          },
                        },
                      },
                    },
                  ],
                },
              },
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 200);
      });

      final service = RadioDiscoveryService(
        client: _offlineClient(),
        enrichmentService: TrackEnrichmentService(client: client),
      );
      final station = await service.fetchNewReleaseStation();

      expect(station.songs.map((s) => s.title).toList(), ['Bagong Kanta']);
      expect(params, everyElement('EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D'));
    });

    test(
      'filters Latin-script foreign-language titles while keeping English and Tagalog',
      () async {
        final client = MockClient((request) async {
          if (request.url.host == 'music.youtube.com') {
            return http.Response(
              jsonEncode({
                'contents': {
                  'tabbedSearchResultsRenderer': {
                    'tabs': [
                      {
                        'tabRenderer': {
                          'content': {
                            'sectionListRenderer': {
                              'contents': [
                                {
                                  'musicShelfRenderer': {
                                    'contents': [
                                      _ytMusicItem(
                                        'keep1',
                                        'What If I Call',
                                        'Alex Crichton',
                                        '4:07',
                                      ),
                                      _ytMusicItem(
                                        'block1',
                                        'Malasmas (2026)',
                                        'Agi',
                                        '4:53',
                                      ),
                                      _ytMusicItem(
                                        'block2',
                                        'Tau lisuan',
                                        'Raps Tutorial',
                                        '4:01',
                                      ),
                                      _ytMusicItem(
                                        'keep2',
                                        'Mundo',
                                        'IV Of Spades',
                                        '5:50',
                                      ),
                                      _ytMusicItem(
                                        'block3',
                                        'SNOKONOKO',
                                        'Al Xapo',
                                        '6:40',
                                      ),
                                      _ytMusicItem(
                                        'block4',
                                        'Elinye Ithuba',
                                        'Khuzani',
                                        '5:10',
                                      ),
                                      _ytMusicItem(
                                        'block5',
                                        'Ubuhlungu Esidlule Kubo',
                                        'AMATYCOOLER',
                                        '4:20',
                                      ),
                                      _ytMusicItem(
                                        'keep3',
                                        'Bawat Piyesa',
                                        'Munimuni',
                                        '6:26',
                                      ),
                                      _ytMusicItem(
                                        'block6',
                                        'Amanxeba',
                                        "Sami'Kay",
                                        '3:05',
                                      ),
                                      _ytMusicItem(
                                        'block7',
                                        'Not Guilty',
                                        'Dhanda Nyoliwala',
                                        '3:20',
                                      ),
                                      _ytMusicItem(
                                        'block8',
                                        'Sahiba',
                                        'Aditya Rikhari',
                                        '3:15',
                                      ),
                                      _ytMusicItem(
                                        'block9',
                                        'SILENT LOVE',
                                        'NAMR GILL',
                                        '3:25',
                                      ),
                                      _ytMusicItem(
                                        'block10',
                                        'LAAVAN',
                                        'Jasmine Sandlas',
                                        '3:10',
                                      ),
                                      _ytMusicItem(
                                        'block11',
                                        'Raga of Revenge (From "DC")',
                                        'Anirudh Ravichander',
                                        '3:35',
                                      ),
                                      _ytMusicItem(
                                        'block12',
                                        'like JENNIE',
                                        'JENNIE',
                                        '3:00',
                                      ),
                                    ],
                                  },
                                },
                              ],
                            },
                          },
                        },
                      },
                    ],
                  },
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 200);
        });

        final service = RadioDiscoveryService(
          client: _offlineClient(),
          enrichmentService: TrackEnrichmentService(client: client),
        );
        final station = await service.fetchNewReleaseStation();

        expect(
          station.songs.map((s) => s.title).toList(),
          ['What If I Call', 'Mundo', 'Bawat Piyesa'],
        );
      },
    );

    test(
      'drops OPM compilations and more foreign languages, keeping US English and Tagalog',
      () async {
        final client = MockClient((request) async {
          if (request.url.host == 'music.youtube.com') {
            return http.Response(
              jsonEncode({
                'contents': {
                  'tabbedSearchResultsRenderer': {
                    'tabs': [
                      {
                        'tabRenderer': {
                          'content': {
                            'sectionListRenderer': {
                              'contents': [
                                {
                                  'musicShelfRenderer': {
                                    'contents': [
                                      _ytMusicItem(
                                        'keep-en',
                                        'Fresh US Single',
                                        'US Artist',
                                        '3:40',
                                      ),
                                      _ytMusicItem(
                                        'keep-tl',
                                        'Bagong Kanta',
                                        'Artist A',
                                        '4:56',
                                      ),
                                      _ytMusicItem(
                                        'opm',
                                        'OPM Bagong Kanta 2026',
                                        'OPM Station',
                                        '4:10',
                                      ),
                                      _ytMusicItem(
                                        'es',
                                        'Te Quiero Mucho',
                                        'Artista',
                                        '3:30',
                                      ),
                                      _ytMusicItem(
                                        'fr',
                                        'Pourquoi Tu Pars',
                                        'Artiste',
                                        '3:45',
                                      ),
                                      _ytMusicItem(
                                        'ko',
                                        'Saranghae',
                                        'Idol',
                                        '3:20',
                                      ),
                                      _ytMusicItem(
                                        'el',
                                        'Αγάπη Μου',
                                        'Greek Artist',
                                        '3:15',
                                      ),
                                      _ytMusicItem(
                                        'vi',
                                        'Đừng Yêu',
                                        'Viet Artist',
                                        '4:05',
                                      ),
                                    ],
                                  },
                                },
                              ],
                            },
                          },
                        },
                      },
                    ],
                  },
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 200);
        });

        final service = RadioDiscoveryService(
          client: _offlineClient(),
          enrichmentService: TrackEnrichmentService(client: client),
        );
        final station = await service.fetchNewReleaseStation();

        expect(
          station.songs.map((s) => s.title).toList(),
          ['Fresh US Single', 'Bagong Kanta'],
        );
      },
    );

    test('never fills new releases from generic YouTube search', () async {
      var mainSearchCalls = 0;
      final client = MockClient((request) async {
        if (request.url.host == 'music.youtube.com') {
          return http.Response(
            jsonEncode({
              'contents': {
                'tabbedSearchResultsRenderer': {
                  'tabs': [
                    {
                      'tabRenderer': {
                        'content': {
                          'sectionListRenderer': {
                            'contents': [
                              {
                                'itemSectionRenderer': {
                                  'contents': [
                                    _ytMusicItem(
                                      'pod',
                                      'Music Talk',
                                      'Host',
                                      '10:00',
                                      type: 'Podcast',
                                    ),
                                  ],
                                },
                              },
                            ],
                          },
                        },
                      },
                    },
                  ],
                },
              },
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (request.url.host.contains('youtube.com') &&
            request.url.path.contains('search')) {
          mainSearchCalls++;
          return http.Response(
            jsonEncode({
              'contents': {
                'sectionListRenderer': {
                  'contents': [
                    {
                      'itemSectionRenderer': {
                        'contents': [
                          {
                            'videoRenderer': {
                              'videoId': 'junk',
                              'title': {
                                'runs': [
                                  {'text': 'ICC Judge Corner'},
                                ],
                              },
                              'ownerText': {
                                'runs': [
                                  {'text': 'Law Talk'},
                                ],
                              },
                              'lengthText': {'simpleText': '3:40'},
                            },
                          },
                        ],
                      },
                    },
                  ],
                },
              },
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 200);
      });

      final service = RadioDiscoveryService(
        client: _offlineClient(),
        enrichmentService: TrackEnrichmentService(client: client),
      );
      final station = await service.fetchNewReleaseStation();

      expect(mainSearchCalls, 0);
      expect(station.songs.map((s) => s.id), contains('recent-1'));
      expect(station.songs.any((s) => s.title.contains('Judge')), isFalse);
    });
  });

  group('new release persisted-row predicate', () {
    test('rejects stale OPM, foreign, long-form and zero-duration uploads', () {
      const rejected = [
        (
          'OPM Hits 2026 🇵🇭 Trending Filipino Songs & Popular Music Mix | Featured on Spotify & YouTube',
          'Sunset OPM Hits',
          3299,
        ),
        (
          'OPM Hits 2026 🇵🇭 Trending Filipino Songs & Best Music Mix | Featured on Spotify & YouTube',
          'Serenata',
          5686,
        ),
        (
          'OPM Viral Hits 2026 🔥 Must-Hear Filipino Songs | Trending OPM Music Mix 🎧',
          'OPM Viral Sounds',
          3618,
        ),
        ('Elinye Ithuba', 'Khuzani', 310),
        ('Ubuhlungu Esidlule Kubo', 'AMATYCOOLER', 290),
        ('Petronella', 'Bongo Maffin', 260),
        ('Sebby Sambom Tolak Tuduhan Penyebar Hoaks', 'Sebby Sambom', 240),
        ('Full Moon Meditation', 'Zen', 600),
        ('5 Books You Need to Read', 'Reads', 480),
        ('ICC Judge Corner', 'Law Talk', 750),
        ('New Songs of the Week', 'Channel', 190),
        ('Bagong Awit', 'Artist Z', 0),
        ('Amanxeba', "Sami'Kay", 180),
        ('Not Guilty', 'Dhanda Nyoliwala', 200),
        ('Stofi Stofoza', 'PLG Chanty', 210),
        ('Sahiba', 'Aditya Rikhari', 195),
        ('SILENT LOVE', 'NAMR GILL', 205),
        ('LAAVAN', 'Jasmine Sandlas', 190),
        ('Raga of Revenge (From "DC")', 'Anirudh Ravichander', 215),
        ('like JENNIE', 'JENNIE', 180),
        ('Новая песня', 'Исполнитель', 200),
        ('Botshelo Ke Eng', 'Trechyson Molly vx', 194),
        ('Despacito', 'Luis Fonsi', 229),
        ('Love Like This', 'DILJIT DOSANJH', 171),
      ];
      for (final (title, artist, seconds) in rejected) {
        expect(
          RadioDiscoveryService.isAllowedNewReleaseSong(
            title,
            seconds,
            artist: artist,
          ),
          isFalse,
          reason: 'should reject "$title" by $artist',
        );
      }
    });

    test('keeps Tagalog, US English and curated recent songs', () {
      const allowed = [
        ('Bagong Kanta', 'Artist A', 240),
        ('What If I Call', 'Alex Crichton', 250),
        ('Makasarili Malambing', 'Kristina Dawn, Hev Abi', 224),
        ('Uhaw (Tayong Lahat)', 'Dilaw', 241),
        ('Bawat Piyesa', 'Munimuni', 386),
        ('Fresh Track', 'Artist B', 190),
        ('14', 'Silent Sanctuary', 240),
        ('Iniwan Si Kabet', 'Ricky Mendoza', 210),
        ('Pag-Ibig ay Kanibalismo II', 'fitterkarma', 200),
        ('City Girl', 'Shanti Dope', 190),
        ('Brazilian Cha Cha (Budots)', 'DJ Sandy', 180),
        ('Muli', 'Ace Banzuelo', 230),
        ('Pahintulot', 'shirebound', 220),
        ('Leaves', 'Ben&Ben', 250),
        ('Larawan (feat. Flow G)', 'Jroa', 210),
        ('Bairan', 'Banjaare', 200),
        ('Wish You Were Here', 'Neck Deep', 220),
        ("Don't Forget Where You Came From", 'Imagine Dragons', 230),
        ('Panaginip', 'Eliza Maturan', 232),
        ('Kalaay', 'Otab Inalab', 322),
        ('PUTO BEMBANG (feat. Uncle Dags)', 'Toni Fowler', 234),
        ('Bakit Siya', 'Queen Manica Money', 220),
        ('Palaisipan', 'Loonie', 241),
        ("Sana'Y Di Nalang", 'Bandang Lapis', 339),
        ('Isa lang', 'Arthur Nery', 207),
        ('Black Beatles (feat. Gucci Mane)', 'Rae Sremmurd', 292),
        ('Legendary Lovers', 'Katy Perry', 224),
        ('One Of The Girls', 'The Weeknd', 245),
        ('we fell in love in october', 'girl in red', 184),
        ('Daylight', 'Maroon 5', 225),
      ];
      for (final (title, artist, seconds) in allowed) {
        expect(
          RadioDiscoveryService.isAllowedNewReleaseSong(
            title,
            seconds,
            artist: artist,
          ),
          isTrue,
          reason: 'should keep "$title" by $artist',
        );
      }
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

  test('knownCatalogSongIds covers curated, mix and recent songs', () {
    final service = RadioDiscoveryService(client: _offlineClient());
    final ids = service.knownCatalogSongIds();
    expect(ids, contains('radio-bnb-1'));
    expect(ids, contains('dm-1-1'));
    expect(ids, contains('recent-5'));
    expect(ids.any((id) => id.startsWith('preset-')), isTrue);
    expect(ids.any((id) => id.startsWith('seed-')), isTrue);
  });
}
