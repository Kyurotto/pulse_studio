import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:music/services/artwork_cache.dart';
import 'package:music/services/artwork_store_io.dart';
import 'package:path/path.dart' as p;

const _old = 'https://example.com/old.png';
const _new = 'https://example.com/new.png';

Uint8List _png(int tag, [int length = 16]) {
  final bytes = Uint8List(length)..setAll(0, const [0x89, 0x50, 0x4E, 0x47]);
  bytes[length - 1] = tag;
  return bytes;
}

void main() {
  late Directory root;
  late List<Uri> requests;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('artwork_cache_test');
    requests = [];
  });
  tearDown(() => root.delete(recursive: true));

  // A new instance over the same folder stands in for a force close and reopen.
  ArtworkCache open({bool offline = false, int maxBytes = 1 << 20}) {
    return ArtworkCache(
      store: IoArtworkStore(root),
      maxBytes: maxBytes,
      client: MockClient((request) async {
        requests.add(request.url);
        if (offline) throw http.ClientException('offline');
        return http.Response.bytes(_png(request.url == Uri.parse(_new) ? 2 : 1), 200);
      }),
    );
  }

  test('first load saves the image, reopen needs no network', () async {
    final first = await open().load(_old);
    expect(requests, hasLength(1));
    expect(await open().sizeBytes(), first.length);

    expect(await open(offline: true).load(_old), first);
    expect(requests, hasLength(1));
  });

  test('concurrent loads download once', () async {
    final cache = open();
    await Future.wait([cache.load(_old), cache.load(_old)]);
    expect(requests, hasLength(1));
  });

  test('a new URL downloads the new image', () async {
    await open().load(_old, slot: 'song:1');
    final bytes = await open().load(_new, slot: 'song:1');
    expect(bytes, _png(2));
    expect(requests, [Uri.parse(_old), Uri.parse(_new)]);
  });

  test('a failed new URL keeps showing the last cached image', () async {
    await open().load(_old, slot: 'song:1');
    expect(await open(offline: true).load(_new, slot: 'song:1'), _png(1));
  });

  test('falls back to the artwork of an offline download', () async {
    final downloads = await Directory(p.join(root.path, 'offline_audio')).create();
    await File(p.join(downloads.path, '7.jpg')).writeAsBytes(_png(7));
    expect(await open(offline: true).load(_old, slot: 'song:7'), _png(7));
  });

  test('error pages are not cached', () async {
    final cache = ArtworkCache(
      store: IoArtworkStore(root),
      client: MockClient((_) async => http.Response('<html>login</html>', 200)),
    );
    await expectLater(cache.load(_old), throwsA(isA<http.ClientException>()));
    expect(await cache.sizeBytes(), 0);
  });

  test('evicts the least recently used image past the limit', () async {
    final store = IoArtworkStore(root);
    await store.write('stale', _png(1, 40));
    await store.write('fresh', _png(2, 40));
    final folder = p.join(root.path, 'artwork_cache');
    await File(p.join(folder, 'stale')).setLastModified(DateTime(2020));
    await File(p.join(folder, 'fresh')).setLastModified(DateTime(2021));

    await open(maxBytes: 70).load(_old);

    final names = (await store.entries()).map((e) => e.name);
    expect(names, isNot(contains('stale')));
    expect(names, contains('fresh'));
  });

  test('clear frees artwork and leaves offline downloads', () async {
    final downloads = await Directory(p.join(root.path, 'offline_audio')).create();
    final song = await File(p.join(downloads.path, '7.mp3')).writeAsBytes([1, 2, 3]);
    final cache = open();
    await cache.load(_old);

    expect(await cache.clear(), greaterThan(0));
    expect(await cache.sizeBytes(), 0);
    expect(await song.exists(), isTrue);

    await cache.load(_old);
    expect(requests, hasLength(2));
  });
}
