import 'dart:io';

/// Short label identifying the running desktop binary, e.g. `Release 12/06 12:10`.
/// It reads the on-disk timestamp of the loaded snapshot so it always matches
/// the build that is actually running, which makes stale-binary reports obvious.
String buildStamp() => _cached ??= _computeStamp();

String? _cached;

String _computeStamp() {
  try {
    final exe = File(Platform.resolvedExecutable);
    final appSo = File(
      '${exe.parent.path}${Platform.pathSeparator}data'
      '${Platform.pathSeparator}app.so',
    );
    final isRelease = appSo.existsSync();
    final target = isRelease ? appSo : exe;
    final t = target.lastModifiedSync();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${isRelease ? 'Release' : 'Debug'} '
        '${two(t.month)}/${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  } catch (_) {
    return 'Unknown build';
  }
}
