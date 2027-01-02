/* Hallmark · component: playlist-header-accent · genre: atmospheric · theme: inherits app
 * states: idle · loading · resolved · missing-artwork · error
 * contrast: pass (header tint clamped to white-text-safe lightness)
 */
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:palette_generator/palette_generator.dart';
import 'cached_artwork_image.dart';

/// Derives a Spotify-style accent colour from a playlist's cover artwork so
/// playlist headers can tint themselves to the image instead of a stored,
/// seeded gradient.
///
/// Resolution order used by callers is: playlist artwork → first song artwork
/// → the playlist's stored gradient (handled by the call sites).
///
/// Results are cached per URL. A failed load resolves to `null` so callers
/// fall back cleanly; it is never cached as an error state.
class PlaylistPaletteService {
  PlaylistPaletteService._();

  static final PlaylistPaletteService instance = PlaylistPaletteService._();

  final Map<String, Future<Color?>> _pending = {};
  final Map<String, Color?> _resolved = {};

  /// Synchronous cache read — lets widgets paint the last known accent for a
  /// URL on the first frame instead of flashing the fallback gradient.
  Color? cachedFor(String url) => _resolved[url.trim()];

  /// Returns a header-safe accent for [url], or `null` when the artwork can't
  /// be loaded or no usable palette is found.
  Future<Color?> accentFor(String? url) {
    final clean = (url ?? '').trim();
    if (clean.isEmpty) return Future.value(null);
    final cached = _resolved[clean];
    if (cached != null) return Future.value(cached);
    return _pending.putIfAbsent(clean, () => _extract(clean));
  }

  Future<Color?> _extract(String url) async {
    final provider = _providerFor(url);
    if (provider == null) {
      _pending.remove(url);
      return null;
    }
    try {
      final palette = await PaletteGenerator.fromImageProvider(
        provider,
        maximumColorCount: 12,
        timeout: const Duration(seconds: 10),
      );
      final raw = _pickVibrant(palette);
      if (raw == null) {
        _pending.remove(url);
        return null;
      }
      final tuned = _tuneForHeader(raw);
      _resolved[url] = tuned;
      _pending.remove(url);
      return tuned;
    } catch (_) {
      // Network/CORS/decode failures are expected (offline, web, bad art).
      _pending.remove(url);
      return null;
    }
  }

  ImageProvider? _providerFor(String url) {
    if (url.startsWith('http://') || url.startsWith('https://')) {
      return CachedArtworkImage(url);
    }
    if (url.startsWith('assets/') || url.startsWith('asset:/')) {
      final cleanPath = url
          .replaceFirst('asset:/', 'assets/')
          .replaceFirst(RegExp(r'^/+'), '');
      return AssetImage(cleanPath);
    }
    if (!kIsWeb) {
      try {
        final file = File(url);
        if (file.existsSync()) return FileImage(file);
      } catch (_) {}
    }
    return null;
  }

  Color? _pickVibrant(PaletteGenerator palette) {
    final candidates = <Color?>[
      palette.vibrantColor?.color,
      palette.darkVibrantColor?.color,
      palette.dominantColor?.color,
      if (palette.paletteColors.isNotEmpty) palette.paletteColors.first.color,
    ];
    for (final c in candidates) {
      if (c != null) return c;
    }
    return null;
  }

  /// Keeps the hue of the artwork but pulls lightness into a band that reads
  /// well as a header wash behind white text. Near-grey artwork stays neutral
  /// instead of being pushed toward an arbitrary saturated hue.
  Color _tuneForHeader(Color color) {
    final hsl = HSLColor.fromColor(color);
    var lightness = hsl.lightness;
    if (lightness > 0.52) lightness = 0.42;
    if (lightness < 0.26) lightness = 0.30;
    final saturation = hsl.saturation < 0.12
        ? hsl.saturation
        : hsl.saturation.clamp(0.35, 0.95);
    return hsl.withLightness(lightness).withSaturation(saturation).toColor();
  }
}
