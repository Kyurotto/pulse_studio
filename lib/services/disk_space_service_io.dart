import 'dart:ffi';
import 'dart:io';

import 'package:disk_space_plus/disk_space_plus.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

const int _bytesPerMb = 1024 * 1024;

Future<({int totalBytes, int freeBytes})?> readDiskSpace() async {
  try {
    if (Platform.isWindows) return _windowsDiskSpace();
    if (Platform.isAndroid || Platform.isIOS) {
      final disk = DiskSpacePlus();
      final freeMb = await disk.getFreeDiskSpace;
      final totalMb = await disk.getTotalDiskSpace;
      if (freeMb == null || totalMb == null || totalMb <= 0) return null;
      return (
        totalBytes: (totalMb * _bytesPerMb).round(),
        freeBytes: (freeMb * _bytesPerMb).round(),
      );
    }
  } catch (e) {
    debugPrint('Disk space unavailable: $e');
  }
  // shortcut: Linux/macOS have no disk-space source yet, the breakdown shows
  // app-only usage there; add statvfs (libc) when those targets matter.
  return null;
}

/// `GetDiskFreeSpaceExW` on the system drive: no plugin covers Windows.
({int totalBytes, int freeBytes})? _windowsDiskSpace() {
  final getDiskFreeSpaceEx = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        Int32 Function(
          Pointer<Utf16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          Pointer<Utf16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetDiskFreeSpaceExW');
  final drive = '${Platform.environment['SystemDrive'] ?? 'C:'}\\';
  final path = drive.toNativeUtf16();
  // [freeToCaller, total, totalFree]
  final out = calloc<Uint64>(3);
  try {
    if (getDiskFreeSpaceEx(path, out, out + 1, out + 2) == 0) return null;
    return (totalBytes: out[1], freeBytes: out[0]);
  } finally {
    calloc.free(path);
    calloc.free(out);
  }
}
