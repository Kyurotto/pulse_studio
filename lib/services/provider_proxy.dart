/// Optional routes to the Pulse proxy (`services/proxy`).
///
/// Set at build time with `--dart-define=PULSE_PROXY_URL=https://...`.
/// Empty (default): providers are called directly, same as before.
class ProviderProxy {
  const ProviderProxy._();

  /// Compile-time default from `PULSE_PROXY_URL`; tests may override this.
  static String baseUrl = const String.fromEnvironment('PULSE_PROXY_URL');

  static bool get isEnabled => baseUrl.trim().isNotEmpty;

  static String get _base => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  /// Search URI for [provider] (`itunes`, `deezer`, `saavn`).
  static Uri? searchUri(
    String provider,
    String query, {
    int? limit,
    String? entity,
    String? country,
  }) {
    if (!isEnabled) return null;
    return Uri.parse('$_base/proxy/$provider').replace(
      queryParameters: <String, String>{
        'q': query,
        'limit': ?limit?.toString(),
        'entity': ?entity,
        'country': ?(country != null && country.trim().isNotEmpty
            ? country.trim().toUpperCase()
            : null),
      },
    );
  }

  /// iTunes lookup URI for comma-separated [ids].
  static Uri? lookupUri(
    String ids, {
    String? entity,
    String? country,
    int? limit,
  }) {
    if (!isEnabled) return null;
    return Uri.parse('$_base/proxy/itunes/lookup').replace(
      queryParameters: <String, String>{
        'id': ids,
        'entity': ?entity,
        'country': ?(country != null && country.trim().isNotEmpty
            ? country.trim().toUpperCase()
            : null),
        'limit': ?limit?.toString(),
      },
    );
  }
}
