import 'dart:convert';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

const String _webStorageKey = 'pulse_studio_custom_bg_b64';

Future<Uint8List?> loadBackgroundBytes() async {
  final encoded = web.window.localStorage.getItem(_webStorageKey);
  if (encoded != null && encoded.isNotEmpty) {
    return base64Decode(encoded);
  }
  return null;
}

Future<void> saveBackgroundBytes(Uint8List bytes) async {
  web.window.localStorage.setItem(_webStorageKey, base64Encode(bytes));
}

Future<void> deleteBackgroundBytes() async {
  web.window.localStorage.removeItem(_webStorageKey);
}

Future<Uint8List?> readPickedFileBytes(String? path) async => null;
