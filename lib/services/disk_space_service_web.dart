/// The browser exposes no reliable whole-disk size, so the breakdown falls
/// back to app-only usage.
Future<({int totalBytes, int freeBytes})?> readDiskSpace() async => null;
