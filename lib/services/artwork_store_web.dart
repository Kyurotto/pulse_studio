import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'artwork_store.dart';

ArtworkStore createArtworkStore() => _CacheApiArtworkStore();

/// Browser Cache Storage, separate from the offline audio caches.
///
/// shortcut: evicts oldest-written first (the Cache API has no access time);
/// track last use if popular covers start being re-downloaded.
class _CacheApiArtworkStore implements ArtworkStore {
  static const _cacheName = 'pulse-artwork-v1';
  static const _prefix = 'https://pulse-artwork.local/';

  Future<web.Cache> _open() => web.window.caches.open(_cacheName).toDart;

  @override
  Future<Uint8List?> read(String name) async {
    final cache = await _open();
    final response = await cache.match('$_prefix$name'.toJS).toDart;
    if (response == null) return null;
    return (await response.arrayBuffer().toDart).toDart.asUint8List();
  }

  @override
  Future<void> write(String name, Uint8List bytes) async {
    final cache = await _open();
    await cache.put('$_prefix$name'.toJS, web.Response(bytes.toJS)).toDart;
  }

  @override
  Future<void> delete(String name) async {
    final cache = await _open();
    await cache.delete('$_prefix$name'.toJS).toDart;
  }

  @override
  Future<List<ArtworkEntry>> entries() async {
    final cache = await _open();
    final found = <ArtworkEntry>[];
    for (final request in (await cache.keys().toDart).toDart) {
      final response = await cache.match(request).toDart;
      if (response == null) continue;
      final blob = await response.blob().toDart;
      found.add((name: request.url.substring(_prefix.length), bytes: blob.size));
    }
    return found;
  }

  @override
  Future<Uint8List?> readDownloaded(String songId) async => null;
}
