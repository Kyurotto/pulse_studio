/// Device storage totals for the Settings storage breakdown.
///
/// Returns null when the platform cannot report disk space (web, Linux,
/// macOS); callers then show this app's usage without the free/other-apps
/// slices.
library;

export 'disk_space_service_io.dart'
    if (dart.library.js_interop) 'disk_space_service_web.dart';
