import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'artwork_store.dart';
import 'artwork_store_io.dart'
    if (dart.library.js_interop) 'artwork_store_web.dart';

/// Cache-first artwork bytes: once a URL is saved it is never fetched again
/// unless the file is gone (evicted or cleared). No background refresh.
class ArtworkCache {
  ArtworkCache({
    ArtworkStore? store,
    http.Client? client,
    this.maxBytes = 200 * 1024 * 1024,
  }) : _store = store ?? createArtworkStore(),
       _client = client ?? http.Client();

  static ArtworkCache instance = ArtworkCache();

  final ArtworkStore _store;
  final http.Client _client;
  final int maxBytes;
  final Map<String, Future<Uint8List>> _downloads = {};
  int? _total;

  /// [slot] names who is showing the image (`song:<id>`, `playlist:<id>`), so a
  /// failed download of a new URL can fall back to that slot's last image.
  Future<Uint8List> load(String url, {String? slot}) async {
    final name = _hash(url);
    var bytes = await _read(name);
    if (bytes == null) {
      try {
        bytes = await (_downloads[name] ??= _download(url, name).whenComplete(
          () {
            _downloads.remove(name);
          },
        ));
      } catch (_) {
        final previous = slot == null ? null : await _lastGood(slot);
        if (previous != null) return previous;
        rethrow;
      }
    }
    if (slot != null) await _remember(slot, name);
    return bytes;
  }

  Future<void> remove(String url) async {
    try {
      await _store.delete(_hash(url));
      _total = null;
    } catch (_) {}
  }

  Future<int> sizeBytes() async {
    try {
      return (await _store.entries()).fold<int>(0, (sum, e) => sum + e.bytes);
    } catch (_) {
      return 0;
    }
  }

  /// Deletes cached artwork only and returns the freed byte count.
  Future<int> clear() async {
    var freed = 0;
    try {
      for (final entry in await _store.entries()) {
        try {
          await _store.delete(entry.name);
          freed += entry.bytes;
        } catch (_) {}
      }
    } catch (_) {}
    _total = null;
    return freed;
  }

  Future<Uint8List> _download(String url, String name) async {
    final response = await _client.get(Uri.parse(url));
    final bytes = response.bodyBytes;
    // Never persist error pages or captive-portal HTML as artwork.
    if (response.statusCode != 200 || !_isImage(bytes)) {
      throw http.ClientException(
        'No artwork (HTTP ${response.statusCode})',
        Uri.parse(url),
      );
    }
    await _write(name, bytes);
    return bytes;
  }

  // Storage problems (quota, permissions) must never stop an image showing.
  Future<Uint8List?> _read(String name) async {
    try {
      return await _store.read(name);
    } catch (_) {
      return null;
    }
  }

  Future<void> _write(String name, Uint8List bytes) async {
    try {
      await _store.write(name, bytes);
      if (_total != null) _total = _total! + bytes.length;
      if (_total == null || _total! > maxBytes) await _evict();
    } catch (_) {}
  }

  Future<void> _evict() async {
    final entries = await _store.entries();
    var total = entries.fold<int>(0, (sum, e) => sum + e.bytes);
    if (total > maxBytes) {
      // Trim to 90% so a full cache is not re-scanned on every download.
      for (final entry in entries) {
        if (total <= maxBytes * 0.9) break;
        await _store.delete(entry.name);
        total -= entry.bytes;
      }
    }
    _total = total;
  }

  Future<void> _remember(String slot, String name) async {
    final key = 'last-${_hash(slot)}';
    final current = await _read(key);
    if (current != null && utf8.decode(current) == name) return;
    await _write(key, utf8.encode(name));
  }

  Future<Uint8List?> _lastGood(String slot) async {
    final pointer = await _read('last-${_hash(slot)}');
    if (pointer != null) {
      final bytes = await _read(utf8.decode(pointer));
      if (bytes != null) return bytes;
    }
    if (!slot.startsWith('song:')) return null;
    try {
      return await _store.readDownloaded(slot.substring('song:'.length));
    } catch (_) {
      return null;
    }
  }

  static String _hash(String value) =>
      sha256.convert(utf8.encode(value)).toString();

  static bool _isImage(Uint8List b) {
    bool at(int offset, List<int> magic) {
      if (b.length < offset + magic.length) return false;
      for (var i = 0; i < magic.length; i++) {
        if (b[offset + i] != magic[i]) return false;
      }
      return true;
    }

    return at(0, const [0xFF, 0xD8, 0xFF]) || // JPEG
        at(0, const [0x89, 0x50, 0x4E, 0x47]) || // PNG
        at(0, const [0x47, 0x49, 0x46, 0x38]) || // GIF
        at(0, const [0x42, 0x4D]) || // BMP
        (at(0, const [0x52, 0x49, 0x46, 0x46]) &&
            at(8, const [0x57, 0x45, 0x42, 0x50])); // WEBP
  }
}
