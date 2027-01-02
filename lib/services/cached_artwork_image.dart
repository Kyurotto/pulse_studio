import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import 'artwork_cache.dart';

/// Drop-in replacement for [NetworkImage] backed by [ArtworkCache].
@immutable
class CachedArtworkImage extends ImageProvider<CachedArtworkImage> {
  const CachedArtworkImage(this.url, {this.slot});

  final String url;
  final String? slot;

  @override
  Future<CachedArtworkImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<CachedArtworkImage>(this);

  @override
  ImageStreamCompleter loadImage(
    CachedArtworkImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(
    codec: _load(key, decode),
    scale: 1,
    debugLabel: url,
  );

  Future<ui.Codec> _load(
    CachedArtworkImage key,
    ImageDecoderCallback decode,
  ) async {
    try {
      final bytes = await ArtworkCache.instance.load(url, slot: slot);
      try {
        return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
      } catch (_) {
        // A corrupt file must not stick forever.
        await ArtworkCache.instance.remove(url);
        rethrow;
      }
    } catch (_) {
      // Same as NetworkImage: do not memoise a failure.
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is CachedArtworkImage && other.url == url && other.slot == slot;

  @override
  int get hashCode => Object.hash(url, slot);

  @override
  String toString() => 'CachedArtworkImage("$url", slot: $slot)';
}
