import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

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

  /// Opens the platform file picker for images/animations and applies the selection.
  Future<bool> pickAndSaveBackground() async {
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'gif'],
    );

    if (files.isEmpty) {
      return false;
    }

    final file = files.first;
    final Uint8List bytes = await file.readAsBytes();
    if (bytes.isEmpty) {
      return false;
    }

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
    imageBytesNotifier.value = null;
    try {
      await storage.deleteBackgroundBytes();
    } catch (_) {
      // Ignore storage errors.
    }
  }
}
