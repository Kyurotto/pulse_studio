import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Limits applied when a user picks a custom background on Phone, Windows or
/// Browser. The original bytes are otherwise kept in a [ValueNotifier] and
/// rendered full-size, so an unbounded file means an unbounded decoded bitmap.
class BackgroundLimits {
  BackgroundLimits._();

  /// Largest accepted source file (8 MB).
  static const int maxSourceBytes = 8 * 1024 * 1024;

  /// Browser cap: the bytes are base64-encoded (+33%) into `localStorage`,
  /// whose quota is ~5 MB, so 3 MB is the largest payload that reliably fits.
  static const int maxSourceBytesWeb = 3 * 1024 * 1024;

  /// Longest edge kept for static images after downscaling.
  static const int maxDimension = 1920;

  /// Largest accepted frame count for animated GIF backgrounds. Flutter keeps
  /// every decoded frame of an animated image alive, so this is the memory cap.
  static const int maxGifFrames = 150;

  /// JPEG quality used when re-encoding a downscaled photo.
  static const int jpegQuality = 88;
}

/// Outcome of [optimizeBackgroundBytes].
class BackgroundOptimization {
  const BackgroundOptimization.success(this.bytes) : error = null;
  const BackgroundOptimization.rejected(String this.error) : bytes = null;

  /// Bytes safe to store and render, or null when the input was rejected.
  final Uint8List? bytes;

  /// Human-readable rejection reason, or null on success.
  final String? error;

  bool get isSuccess => bytes != null;
}

enum _ImageKind { gif, png, jpeg, webp, unknown }

_ImageKind _detectKind(Uint8List bytes) {
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 && // G
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x38) {
    return _ImageKind.gif;
  }
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return _ImageKind.png;
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return _ImageKind.jpeg;
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 && // R
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x46 && // F
      bytes[8] == 0x57 && // W
      bytes[9] == 0x45 && // E
      bytes[10] == 0x42 && // B
      bytes[11] == 0x50) {
    return _ImageKind.webp;
  }
  return _ImageKind.unknown;
}

/// Validates and shrinks a picked background before it is stored or rendered.
///
/// Top-level so it can run through `compute()` and keep decoding off the UI
/// thread. The source bytes are returned unchanged when they are already small
/// enough, so ordinary images are not re-encoded (and do not lose quality).
BackgroundOptimization optimizeBackgroundBytes(Uint8List source) =>
    _optimizeBackgroundBytes(source, BackgroundLimits.maxSourceBytes);

/// Browser variant of [optimizeBackgroundBytes] with a localStorage-safe cap.
BackgroundOptimization optimizeBackgroundBytesWeb(Uint8List source) =>
    _optimizeBackgroundBytes(source, BackgroundLimits.maxSourceBytesWeb);

BackgroundOptimization _optimizeBackgroundBytes(
  Uint8List source,
  int maxSourceBytes,
) {
  if (source.isEmpty) {
    return const BackgroundOptimization.rejected('The selected file is empty.');
  }
  if (source.length > maxSourceBytes) {
    final mb = (maxSourceBytes / (1024 * 1024)).toStringAsFixed(0);
    return BackgroundOptimization.rejected(
      'Background is too large. Please choose a file under $mb MB.',
    );
  }

  final kind = _detectKind(source);

  if (kind == _ImageKind.gif) {
    // Animated GIF: never re-encode (that would break timing and balloon the
    // file), but reject frame counts that would pin too much decoded memory.
    final img.Image? animation = img.decodeGif(source);
    if (animation == null) {
      return const BackgroundOptimization.rejected(
        'That GIF could not be read. Try a different file.',
      );
    }
    if (animation.numFrames > BackgroundLimits.maxGifFrames) {
      return BackgroundOptimization.rejected(
        'That animation has ${animation.numFrames} frames. '
        'Please use a GIF with ${BackgroundLimits.maxGifFrames} frames or fewer.',
      );
    }
    return BackgroundOptimization.success(source);
  }

  if (kind == _ImageKind.unknown) {
    return const BackgroundOptimization.rejected(
      'Unsupported image format. Use PNG, JPG, WebP or GIF.',
    );
  }

  final img.Image? decoded = img.decodeImage(source);
  if (decoded == null) {
    return const BackgroundOptimization.rejected(
      'That image could not be read. Try a different file.',
    );
  }

  final longestEdge = decoded.width > decoded.height ? decoded.width : decoded.height;
  if (longestEdge <= BackgroundLimits.maxDimension) {
    return BackgroundOptimization.success(source);
  }

  final scale = BackgroundLimits.maxDimension / longestEdge;
  final targetWidth = (decoded.width * scale).round().clamp(1, BackgroundLimits.maxDimension);
  final targetHeight = (decoded.height * scale).round().clamp(1, BackgroundLimits.maxDimension);
  final resized = img.copyResize(
    decoded,
    width: targetWidth,
    height: targetHeight,
    interpolation: img.Interpolation.average,
  );

  final Uint8List encoded;
  if (resized.numChannels == 4 || decoded.hasAlpha) {
    encoded = Uint8List.fromList(img.encodePng(resized, level: 6));
  } else {
    encoded = Uint8List.fromList(
      img.encodeJpg(resized, quality: BackgroundLimits.jpegQuality),
    );
  }

  // Defensive: never hand back something bigger than the file we started with.
  if (encoded.isEmpty || encoded.length >= source.length) {
    return BackgroundOptimization.success(source);
  }
  return BackgroundOptimization.success(encoded);
}
