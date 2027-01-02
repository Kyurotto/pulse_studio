import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'artwork_store.dart';

ArtworkStore createArtworkStore() => IoArtworkStore();

class IoArtworkStore implements ArtworkStore {
  /// [root] replaces the app directories in tests.
  IoArtworkStore([this.root]);

  final Directory? root;
  int _writes = 0;

  Future<Directory> _dir() async {
    final base = root ?? await getApplicationSupportDirectory();
    return Directory(p.join(base.path, 'artwork_cache')).create(recursive: true);
  }

  Future<File> _file(String name) async => File(p.join((await _dir()).path, name));

  @override
  Future<Uint8List?> read(String name) async {
    final file = await _file(name);
    if (!await file.exists()) return null;
    final bytes = await file.readAsBytes();
    try {
      // Last use drives eviction.
      await file.setLastModified(DateTime.now());
    } catch (_) {}
    return bytes;
  }

  @override
  Future<void> write(String name, Uint8List bytes) async {
    final file = await _file(name);
    // Write then rename, so a force close never leaves half an image behind.
    final temp = File('${file.path}.${_writes++}.tmp');
    await temp.writeAsBytes(bytes, flush: true);
    await temp.rename(file.path);
  }

  @override
  Future<void> delete(String name) async {
    final file = await _file(name);
    if (await file.exists()) await file.delete();
  }

  @override
  Future<List<ArtworkEntry>> entries() async {
    final found = <(DateTime, ArtworkEntry)>[];
    await for (final file in (await _dir()).list(followLinks: false)) {
      if (file is! File) continue;
      final stat = await file.stat();
      found.add((stat.modified, (name: p.basename(file.path), bytes: stat.size)));
    }
    found.sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final item in found) item.$2];
  }

  @override
  Future<Uint8List?> readDownloaded(String songId) async {
    final roots = root != null
        ? [root!]
        : [
            await getApplicationSupportDirectory(),
            await getApplicationDocumentsDirectory(),
          ];
    for (final base in roots) {
      for (final ext in const ['.jpg', '.jpeg', '.png', '.webp']) {
        final file = File(p.join(base.path, 'offline_audio', '$songId$ext'));
        if (await file.exists()) return file.readAsBytes();
      }
    }
    return null;
  }
}
