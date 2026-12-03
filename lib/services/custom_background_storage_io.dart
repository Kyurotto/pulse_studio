import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

const String _fileName = 'custom_background.bin';

Future<Uint8List?> loadBackgroundBytes() async {
  final dir = await getApplicationDocumentsDirectory();
  final file = File('${dir.path}${Platform.pathSeparator}$_fileName');
  if (await file.exists()) {
    final bytes = await file.readAsBytes();
    if (bytes.isNotEmpty) {
      return bytes;
    }
  }
  return null;
}

Future<void> saveBackgroundBytes(Uint8List bytes) async {
  final dir = await getApplicationDocumentsDirectory();
  final file = File('${dir.path}${Platform.pathSeparator}$_fileName');
  await file.writeAsBytes(bytes, flush: true);
}

Future<void> deleteBackgroundBytes() async {
  final dir = await getApplicationDocumentsDirectory();
  final file = File('${dir.path}${Platform.pathSeparator}$_fileName');
  if (await file.exists()) {
    await file.delete();
  }
}

Future<Uint8List?> readPickedFileBytes(String? path) async {
  if (path == null) return null;
  return File(path).readAsBytes();
}
