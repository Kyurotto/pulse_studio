import 'package:flutter_test/flutter_test.dart';
import 'package:music/services/provider_proxy.dart';

void main() {
  test('provider proxy URIs follow PULSE_PROXY_URL', () {
    if (!ProviderProxy.isEnabled) {
      expect(ProviderProxy.searchUri('itunes', 'opm'), isNull);
      expect(ProviderProxy.lookupUri('1,2'), isNull);
      return;
    }

    final search = ProviderProxy.searchUri(
      'itunes',
      'opm hits',
      limit: 25,
      entity: 'song',
      country: 'ph',
    )!;
    expect(search.path, endsWith('/proxy/itunes'));
    expect(search.queryParameters, {
      'q': 'opm hits',
      'limit': '25',
      'entity': 'song',
      'country': 'PH',
    });

    final lookup = ProviderProxy.lookupUri(
      '1,2',
      entity: 'song',
      limit: 30,
      country: 'ph',
    )!;
    expect(lookup.path, endsWith('/proxy/itunes/lookup'));
    expect(lookup.queryParameters, {
      'id': '1,2',
      'entity': 'song',
      'country': 'PH',
      'limit': '30',
    });

    final saavn = ProviderProxy.searchUri('saavn', 'opm', limit: 8)!;
    expect(saavn.queryParameters, {'q': 'opm', 'limit': '8'});
  });
}
