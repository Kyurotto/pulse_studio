import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../data/local_database.dart';

/// One audio file copied into the app's persistent offline downloads.
class LocalImportedTrack {
  final String id;
  final String title;
  final String artist;
  final String album;
  final String genre;
  final Duration duration;
  final String audioPath;
  final String imagePath;

  const LocalImportedTrack({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.genre,
    required this.duration,
    required this.audioPath,
    required this.imagePath,
  });
}

class LocalFilesScanResult {
  final String folderPath;
  final List<LocalImportedTrack> importedTracks;
  final int foundFiles;

  const LocalFilesScanResult({
    required this.folderPath,
    required this.importedTracks,
    required this.foundFiles,
  });
}

/// Imports audio files the user drops into a fixed, user-visible folder.
///
/// Files are copied into the app's permanent `offline_downloads` directory
/// (named `<songId><ext>`), so the copy survives the inbox being cleaned and
/// plays even when the source file is moved. Metadata and embedded cover art
/// are read with `audio_metadata_reader`; anything unreadable falls back to
/// the file name.
class LocalFilesImportService {
  LocalFilesImportService._();

  static final LocalFilesImportService instance = LocalFilesImportService._();

  /// Inbox folder name inside app documents / Android external files.
  static const String folderName = 'Music';

  /// Tag-reader formats the player knows how to locate and play from disk.
  /// Keeping the intersection avoids importing `.ape`/`.aif`/video containers
  /// the playback resolver's extension list does not search.
  static final Set<String> audioExtensions = const {
    '.mp3',
    '.flac',
    '.m4a',
    '.mp4',
    '.ogg',
    '.opus',
    '.wav',
    '.webm',
  }.where(supportedFileExtensions.contains).toSet();

  static const int _fingerprintSampleBytes = 64 * 1024;

  /// The fixed inbox folder, created on demand. Returns null when the
  /// platform cannot provide a writable app directory.
  Future<Directory?> inboxDirectory() async {
    try {
      Directory? base;
      if (Platform.isAndroid) {
        base = await getExternalStorageDirectory();
      }
      base ??= await getApplicationDocumentsDirectory();
      final dir = Directory(p.join(base.path, folderName));
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    } catch (e) {
      debugPrint('[LocalFilesImportService] inbox unavailable: $e');
      return null;
    }
  }

  Future<Directory> _downloadsDirectory() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'offline_downloads'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Stable song id derived from the file's size and first/last bytes, so
  /// rescans skip a file even when it was renamed or moved.
  static Future<String> fingerprint(File file) async {
    final raf = await file.open();
    try {
      final length = await raf.length();
      final head = await raf.read(min(length, _fingerprintSampleBytes));
      List<int> tail = const [];
      if (length > _fingerprintSampleBytes) {
        await raf.setPosition(length - _fingerprintSampleBytes);
        tail = await raf.read(_fingerprintSampleBytes);
      }
      final builder = BytesBuilder(copy: false)
        ..add(utf8.encode('$length:'))
        ..add(head)
        ..add(tail);
      final digest = sha256.convert(builder.takeBytes());
      return 'local-${digest.toString().substring(0, 24)}';
    } finally {
      await raf.close();
    }
  }

  /// Scans [inboxDir] recursively and returns tracks that are new (or whose
  /// app copy needs restoring). [inboxDir]/[offlineDir] are injectable for
  /// tests; production callers omit them.
  Future<LocalFilesScanResult> scan({
    Directory? inboxDir,
    Directory? offlineDir,
  }) async {
    if (kIsWeb) {
      return const LocalFilesScanResult(
        folderPath: '',
        importedTracks: [],
        foundFiles: 0,
      );
    }
    final inbox = inboxDir ?? await inboxDirectory();
    if (inbox == null) {
      return const LocalFilesScanResult(
        folderPath: '',
        importedTracks: [],
        foundFiles: 0,
      );
    }
    final downloads = offlineDir ?? await _downloadsDirectory();
    if (!await downloads.exists()) {
      await downloads.create(recursive: true);
    }

    final files = <File>[];
    if (await inbox.exists()) {
      try {
        await for (final entity in inbox.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          final name = p.basename(entity.path);
          if (name.startsWith('.')) continue;
          final ext = p.extension(name).toLowerCase();
          if (!audioExtensions.contains(ext)) continue;
          files.add(entity);
        }
      } catch (e) {
        debugPrint('[LocalFilesImportService] folder listing stopped: $e');
      }
    }
    files.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));

    final imported = <LocalImportedTrack>[];
    for (final file in files) {
      try {
        final track = await _importOne(file, downloads);
        if (track != null) imported.add(track);
      } catch (e) {
        debugPrint('[LocalFilesImportService] skipped ${file.path}: $e');
      }
    }
    return LocalFilesScanResult(
      folderPath: inbox.path,
      importedTracks: imported,
      foundFiles: files.length,
    );
  }

  Future<LocalImportedTrack?> _importOne(
    File source,
    Directory downloads,
  ) async {
    final length = await source.length();
    if (length == 0) return null;

    final id = await fingerprint(source);
    final sourceExt = p.extension(source.path).toLowerCase();
    final target = File(p.join(downloads.path, '$id$sourceExt'));
    final existingRow = await LocalDatabase.instance.getImportedSong(id);

    if (existingRow != null) {
      final isDeleted = (existingRow['is_deleted'] as int? ?? 0) == 1;
      if (isDeleted) return null;
      if (await target.exists() && await target.length() == length) {
        return null;
      }
    }

    if (!await target.exists() || await target.length() != length) {
      await source.copy(target.path);
    }

    AudioMetadata? metadata;
    try {
      metadata = readMetadata(target, getImage: true);
    } catch (_) {}

    final parsedName = parseFileName(p.basenameWithoutExtension(source.path));
    final title = _nonEmpty(metadata?.title) ?? parsedName.title;
    final artist = _nonEmpty(metadata?.artist) ?? parsedName.artist;
    final album = metadata?.album?.trim() ?? '';
    final genres = metadata?.genres ?? const <String>[];
    final genre = genres
        .map((g) => g.trim())
        .firstWhere((g) => g.isNotEmpty, orElse: () => 'Local Files');

    var imagePath = '';
    for (final picture in metadata?.pictures ?? const <Picture>[]) {
      if (picture.bytes.isEmpty) continue;
      final coverFile = File(
        p.join(downloads.path, '$id${_coverExtension(picture.mimetype)}'),
      );
      await coverFile.writeAsBytes(picture.bytes, flush: true);
      imagePath = coverFile.path;
      break;
    }
    if (imagePath.isEmpty) {
      imagePath = (existingRow?['image_url'] as String? ?? '').trim();
    }

    return LocalImportedTrack(
      id: id,
      title: title,
      artist: artist,
      album: album,
      genre: genre,
      duration: metadata?.duration ?? Duration.zero,
      audioPath: target.path,
      imagePath: imagePath,
    );
  }

  static String? _nonEmpty(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  static String _coverExtension(String mimetype) {
    final lower = mimetype.toLowerCase();
    if (lower.contains('png')) return '.png';
    if (lower.contains('webp')) return '.webp';
    return '.jpg';
  }

  /// Fallback metadata from a file name: `Artist - Title.mp3` splits into
  /// artist and title; otherwise the cleaned base name is the title.
  @visibleForTesting
  static ({String title, String artist}) parseFileName(String baseName) {
    final cleaned = baseName.replaceAll('_', ' ').trim();
    final sep = cleaned.indexOf(' - ');
    if (sep > 0 && sep + 3 < cleaned.length) {
      final artist = cleaned.substring(0, sep).trim();
      final title = cleaned.substring(sep + 3).trim();
      if (artist.isNotEmpty && title.isNotEmpty) {
        return (title: title, artist: artist);
      }
    }
    return (
      title: cleaned.isEmpty ? 'Unknown Title' : cleaned,
      artist: 'Unknown Artist',
    );
  }
}
