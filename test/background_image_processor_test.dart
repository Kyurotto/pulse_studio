import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:music/services/background_image_processor.dart';

Uint8List _noisyJpeg(int width, int height) {
  final image = img.Image(width: width, height: height);
  final random = Random(7);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      image.setPixelRgb(
        x,
        y,
        random.nextInt(256),
        random.nextInt(256),
        random.nextInt(256),
      );
    }
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: 95));
}

Uint8List _animatedGif(int frames) {
  final animation = img.Image(width: 4, height: 4, numChannels: 4);
  for (var i = 1; i < frames; i++) {
    animation.addFrame(img.Image(width: 4, height: 4, numChannels: 4));
  }
  return Uint8List.fromList(img.encodeGif(animation));
}

void main() {
  test('rejects files larger than the source byte cap', () {
    final oversized = Uint8List(BackgroundLimits.maxSourceBytes + 1);
    final result = optimizeBackgroundBytes(oversized);

    expect(result.isSuccess, isFalse);
    expect(result.error, contains('too large'));
  });

  test('web variant applies the smaller localStorage-safe cap', () {
    final overWebCap = Uint8List(BackgroundLimits.maxSourceBytesWeb + 1);
    final underDesktopCap = Uint8List(BackgroundLimits.maxSourceBytesWeb - 1);

    expect(optimizeBackgroundBytesWeb(overWebCap).isSuccess, isFalse);
    expect(
      optimizeBackgroundBytesWeb(overWebCap).error,
      contains('3 MB'),
    );
    // The same payload is within the desktop/mobile limit, so it is not
    // rejected for size there (it fails as an unsupported format instead).
    expect(
      optimizeBackgroundBytes(underDesktopCap).error,
      isNot(contains('too large')),
    );
  });

  test('rejects empty input', () {
    final result = optimizeBackgroundBytes(Uint8List(0));

    expect(result.isSuccess, isFalse);
    expect(result.error, isNotNull);
  });

  test('rejects unsupported formats', () {
    final result = optimizeBackgroundBytes(
      Uint8List.fromList(List<int>.generate(64, (i) => i)),
    );

    expect(result.isSuccess, isFalse);
    expect(result.error, contains('Unsupported'));
  });

  test('passes small static images through unchanged', () {
    final image = img.Image(width: 64, height: 32);
    img.fill(image, color: img.ColorRgb8(10, 20, 30));
    final source = Uint8List.fromList(img.encodePng(image));

    final result = optimizeBackgroundBytes(source);

    expect(result.isSuccess, isTrue);
    expect(identical(result.bytes, source), isTrue);
  });

  test('downscales oversized static images to the dimension cap', () {
    final source = _noisyJpeg(3000, 200);
    expect(source.length, lessThan(BackgroundLimits.maxSourceBytes));

    final result = optimizeBackgroundBytes(source);

    expect(result.isSuccess, isTrue, reason: result.error);
    final decoded = img.decodeImage(result.bytes!)!;
    expect(
      max(decoded.width, decoded.height),
      BackgroundLimits.maxDimension,
    );
  });

  test('accepts animated GIFs within the frame cap', () {
    final source = _animatedGif(10);

    final result = optimizeBackgroundBytes(source);

    expect(result.isSuccess, isTrue, reason: result.error);
    expect(img.decodeGif(result.bytes!)!.numFrames, 10);
  });

  test('rejects animated GIFs over the frame cap', () {
    final source = _animatedGif(BackgroundLimits.maxGifFrames + 1);

    final result = optimizeBackgroundBytes(source);

    expect(result.isSuccess, isFalse);
    expect(result.error, contains('frames'));
  });
}
