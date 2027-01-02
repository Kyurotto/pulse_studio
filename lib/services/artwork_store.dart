import 'dart:typed_data';

typedef ArtworkEntry = ({String name, int bytes});

/// Persistent byte storage behind [ArtworkCache]. Owns its own folder (or web
/// cache), so clearing it can never touch offline music downloads.
abstract class ArtworkStore {
  Future<Uint8List?> read(String name);
  Future<void> write(String name, Uint8List bytes);
  Future<void> delete(String name);

  /// Everything stored, next-to-evict first.
  Future<List<ArtworkEntry>> entries();

  /// Read-only peek at the artwork saved with an offline download.
  Future<Uint8List?> readDownloaded(String songId);
}
