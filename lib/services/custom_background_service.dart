import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

import 'background_image_processor.dart';
import 'custom_background_storage_io.dart'
    if (dart.library.js_interop) 'custom_background_storage_web.dart'
    as storage;

/// Manages a user-uploaded custom background image or animation (PNG, JPG, WebP,
/// GIF) displayed across the entire app on Phone, Windows, and Browser.
class CustomBackgroundService {
  CustomBackgroundService._();

  static final CustomBackgroundService instance = CustomBackgroundService._();

  /// Current background image/animation bytes, or null when none is set.
  final ValueNotifier<Uint8List?> imageBytesNotifier =
      ValueNotifier<Uint8List?>(null);

  /// Reason the last [pickAndSaveBackground] call failed, if any. Cleared at
  /// the start of every pick so stale messages are never shown.
  String? lastError;

  bool get hasBackground => imageBytesNotifier.value != null;

  /// Loads any previously saved background from local storage.
  Future<void> init() async {
    try {
      final bytes = await storage.loadBackgroundBytes();
      if (bytes != null && bytes.isNotEmpty) {
        imageBytesNotifier.value = bytes;
      }
    } catch (_) {
      // Ignore storage errors (e.g. in widget tests or restricted environments).
    }
  }

  /// Opens the platform file picker for images/animations and applies the
  /// selection. Oversized files are rejected by [BackgroundLimits] instead of
  /// being held in memory, and large static images are downscaled first.
  Future<bool> pickAndSaveBackground() async {
    lastError = null;

    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'gif'],
    );

    if (files.isEmpty) {
      return false;
    }

    final file = files.first;
    final Uint8List original = await file.readAsBytes();
    if (original.isEmpty) {
      lastError = 'The selected file is empty.';
      return false;
    }

    // Decode/resize off the UI thread; a multi-megapixel image would otherwise
    // stall the frame that opens the picker result.
    final BackgroundOptimization optimized =
        await compute<Uint8List, BackgroundOptimization>(
      kIsWeb ? optimizeBackgroundBytesWeb : optimizeBackgroundBytes,
      original,
    );

    if (!optimized.isSuccess) {
      lastError = optimized.error;
      return false;
    }

    final Uint8List bytes = optimized.bytes!;
    imageBytesNotifier.value = bytes;
    try {
      await storage.saveBackgroundBytes(bytes);
    } catch (_) {
      // Ignore persistence errors so the in-memory background still works.
    }
    return true;
  }

  /// Removes the custom background and clears persisted storage.
  Future<void> clearBackground() async {
    lastError = null;
    imageBytesNotifier.value = null;
    try {
      await storage.deleteBackgroundBytes();
    } catch (_) {
      // Ignore storage errors.
    }
  }
}
