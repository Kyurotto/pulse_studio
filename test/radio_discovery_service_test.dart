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

http.Client _newReleaseYouTubeClient(List<String> queries) {
  return MockClient((request) async {
    if (request.url.host == 'music.youtube.com') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      queries.add(body['query']?.toString() ?? '');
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
      final service = RadioDiscoveryService(
        client: _offlineClient(),
        enrichmentService: TrackEnrichmentService(
          client: _newReleaseYouTubeClient(queries),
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
      expect(queries.first, contains('OPM new songs'));
      expect(queries.last, contains('new English songs'));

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
