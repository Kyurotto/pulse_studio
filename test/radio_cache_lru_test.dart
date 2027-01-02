import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:music/services/radio_discovery_service.dart';

http.Response _searchResponse(http.Request request) {
  final term = request.url.queryParameters['term'] ?? 'unknown';
  return http.Response(
    jsonEncode({
      'results': [
        {
          'trackName': 'Song for $term',
          'artistName': term,
          'collectionName': 'Album $term',
          'trackId': term.hashCode,
          'artistId': 1,
          'trackTimeMillis': 200000,
          'artworkUrl100': 'https://img.example/100x100bb.jpg',
          'previewUrl': 'https://preview.example/$term.m4a',
          'primaryGenreName': 'Pop',
        },
      ],
    }),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}

void main() {
  test('dynamic radio cache never exceeds the configured entry limit', () async {
    var networkCalls = 0;
    final client = MockClient((request) async {
      networkCalls++;
      return _searchResponse(request);
    });
    final service = RadioDiscoveryService(client: client);

    for (var i = 0; i < RadioDiscoveryService.radioCacheMaxEntries + 10; i++) {
      await service.searchSpotifyRadio('Artist $i');
    }

    expect(networkCalls, RadioDiscoveryService.radioCacheMaxEntries + 10);
    expect(
      service.cachedRadioCount,
      RadioDiscoveryService.radioCacheMaxEntries,
      reason: 'cache must stay bounded regardless of how many searches run',
    );
  });

  test('recently used stations survive eviction (LRU, not FIFO)', () async {
    var networkCalls = 0;
    final client = MockClient((request) async {
      networkCalls++;
      return _searchResponse(request);
    });
    final service = RadioDiscoveryService(client: client);

    for (var i = 0; i < RadioDiscoveryService.radioCacheMaxEntries; i++) {
      await service.searchSpotifyRadio('Artist $i');
    }
    expect(networkCalls, RadioDiscoveryService.radioCacheMaxEntries);

    // Touch the oldest entry so it becomes the most recently used.
    await service.searchSpotifyRadio('Artist 0');
    expect(networkCalls, RadioDiscoveryService.radioCacheMaxEntries,
        reason: 'cache hit must not hit the network');

    // One more insert evicts the least-recently-used entry (Artist 1, not 0).
    await service.searchSpotifyRadio('Artist 100');
    expect(networkCalls, RadioDiscoveryService.radioCacheMaxEntries + 1);

    await service.searchSpotifyRadio('Artist 0');
    expect(networkCalls, RadioDiscoveryService.radioCacheMaxEntries + 1,
        reason: 'Artist 0 was touched recently so it should still be cached');

    await service.searchSpotifyRadio('Artist 1');
    expect(networkCalls, RadioDiscoveryService.radioCacheMaxEntries + 2,
        reason: 'Artist 1 should have been evicted');
  });
}
