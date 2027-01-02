import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:music/data/local_database.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> _row(
  String id,
  String title,
  String artist, {
  int? artistId,
}) => {
  'trackId': id,
  'artistId': artistId ?? artist.hashCode,
  'trackName': title,
  'artistName': artist,
  'collectionName': '$title - Single',
  'trackTimeMillis': 200000,
};

http.Client _catalog(List<Map<String, dynamic>> Function(String term) rows) =>
    MockClient((request) async {
      final term = request.url.queryParameters['term'] ?? '';
      return http.Response(jsonEncode({'results': rows(term)}), 200);
    });

List<Map<String, dynamic>> _many(String artist, int count) => [
  for (var i = 0; i < count; i++) _row('$artist-$i', '$artist Song $i', artist),
];

Future<RadioStation> _flowG(http.Client client) {
  final service = RadioDiscoveryService(client: client);
  final base = service.getPopularRadios().firstWhere((s) => s.id == 'flow-g');
  return service.hydrateStation(base);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('fills 40 tracks and keeps room for collaborators', () async {
    final station = await _flowG(
      _catalog((term) => _many(term, term == 'Flow G' ? 60 : 10)),
    );

    expect(station.songs.length, 40);
    expect(station.songs.map((s) => s.id).toSet().length, 40);
    for (final name in ['Flow G', 'SUPAFLY', 'Lo ki', 'Hev Abi']) {
      expect(station.songs.any((s) => s.artist == name), isTrue, reason: name);
    }
  });

  test('offline Flow G radio omits unrelated fallback tracks', () async {
    final station = await _flowG(_catalog((_) => const []));

    expect(station.songs, isNotEmpty);
    expect(
      station.songs.every(
        (song) => ['Flow G', 'SUPAFLY', 'Lo ki', 'Hev Abi'].any(
          (artist) => song.artist.toLowerCase().contains(artist.toLowerCase()),
        ),
      ),
      isTrue,
    );
    expect(station.songs.map((song) => song.title), isNot(contains('TMA')));
    expect(station.songs.map((song) => song.title), isNot(contains('Rosas')));
  });

  test('keeps partial catalog results available to the station detail view',
      () async {
    final service = RadioDiscoveryService(
      client: _catalog((term) => term == 'Flow G' ? _many(term, 3) : const []),
    );
    final base = service.getPopularRadios().firstWhere((s) => s.id == 'flow-g');

    final hydrated = await service.hydrateStation(base);

    expect(hydrated.songs, hasLength(3));
    expect(service.findStationById('radio-flow-g')?.songs, hasLength(3));
  });

  test('drops unrelated, duplicate, AI, unverifiable and namesake rows', () async {
    final service = RadioDiscoveryService(
      client: _catalog((term) {
        if (term != 'Flow G') return const [];
        return [
          _row('1', 'Rapstar', 'Flow G', artistId: 7),
          _row('2', 'Praning', 'Flow G', artistId: 7),
          _row('3', 'Rapstar (feat. Skusta Clee)', 'Flow-G', artistId: 7),
          _row('4', 'Collab (feat. Flow G)', 'Skusta Clee'),
          _row('5', 'Unrelated', 'Someone Else'),
          _row('6', 'Rapstar (AI Cover)', 'Flow G', artistId: 7),
          _row('7', 'Fake Hit', 'Flow G', artistId: 99),
          _row('8', 'No Artist Id', 'Flow G')..remove('artistId'),
          _row('9', 'No Album', 'Flow G', artistId: 7)..remove('collectionName'),
        ];
      }),
    );
    final station = await service.searchSpotifyRadio('Flow G');

    expect(station.songs.map((s) => s.title), [
      'Rapstar',
      'Praning',
      'Collab (feat. Flow G)',
    ]);
  });

  test('recommendations lead with the most played preset artists', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'CREATE TABLE user_sessions (user_id TEXT, saved_at INTEGER)',
    );
    await db.insert('user_sessions', {'user_id': 'u1', 'saved_at': 1});
    LocalDatabase.setDatabaseForTesting(db);
    addTearDown(() async {
      LocalDatabase.setDatabaseForTesting(null);
      await db.close();
    });
    var song = 0;
    for (final artist in ['Flow G', 'Skusta Clee, Flow G', 'AI Nobody']) {
      await LocalDatabase.instance.recordListeningStart(
        userId: 'u1',
        songId: 'song-${song++}',
        title: 'Title $song',
        artist: artist,
      );
    }

    final service = RadioDiscoveryService(client: _catalog((_) => const []));
    await service.refreshRecentStations();
    final names = service.getRecommendedStations().map((s) => s.artistName);

    expect(names.first, 'Flow G');
    expect(names, contains('Hev Abi'));
    expect(names, isNot(contains('AI Nobody')));
    expect(names.length, 6);
  });
}
