import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show Response;
import 'package:http/testing.dart';
import 'package:music/auth/google_desktop_sign_in_io.dart';

void main() {
  test('loads the local OAuth file when define values are empty', () async {
    final originalDirectory = Directory.current.path;
    final tempDirectory = await Directory.systemTemp.createTemp(
      'google-oauth-config-test',
    );
    addTearDown(() async {
      Directory.current = originalDirectory;
      await tempDirectory.delete(recursive: true);
    });
    await File(
      '${tempDirectory.path}${Platform.pathSeparator}google_oauth.local.json',
    ).writeAsString(
      jsonEncode({
        'GOOGLE_DESKTOP_CLIENT_ID': 'local-client-id',
        'GOOGLE_DESKTOP_CLIENT_SECRET': 'local-client-secret',
      }),
    );
    Directory.current = tempDirectory.path;

    Uri? authorizationUri;
    await expectLater(
      signInWithGoogleDesktop(
        clientId: '',
        clientSecret: '',
        launchBrowser: (uri) async {
          authorizationUri = uri;
          return false;
        },
      ),
      throwsA(
        isA<GoogleDesktopSignInException>().having(
          (error) => error.code,
          'code',
          'sign-in-failed',
        ),
      ),
    );
    expect(authorizationUri?.queryParameters['client_id'], 'local-client-id');
  });

  test('uses PKCE and returns a verified Google profile', () async {
    Uri? authorizationUri;
    Map<String, String>? tokenRequest;
    final client = MockClient((request) async {
      if (request.url.path == '/token') {
        tokenRequest = request.bodyFields;
        return Response(jsonEncode({'access_token': 'test-access-token'}), 200);
      }

      expect(request.url.path, '/v1/userinfo');
      expect(request.headers['authorization'], 'Bearer test-access-token');
      return Response(
        jsonEncode({
          'sub': 'google-subject',
          'email': 'person@example.com',
          'email_verified': true,
          'name': 'Test Person',
          'picture': 'https://example.com/photo.png',
        }),
        200,
      );
    });
    addTearDown(client.close);

    final profile = await signInWithGoogleDesktop(
      clientId: 'desktop-client-id',
      clientSecret: 'desktop-client-secret',
      httpClient: client,
      launchBrowser: (uri) async {
        authorizationUri = uri;
        final parameters = uri.queryParameters;
        expect(uri.host, 'accounts.google.com');
        expect(uri.path, '/o/oauth2/v2/auth');
        expect(parameters['response_type'], 'code');
        expect(parameters['code_challenge_method'], 'S256');

        final redirectUri = Uri.parse(parameters['redirect_uri']!);
        expect(redirectUri.host, InternetAddress.loopbackIPv4.address);
        final callbackUri = redirectUri.replace(
          queryParameters: {
            'state': parameters['state']!,
            'code': 'test-auth-code',
          },
        );
        final callbackClient = HttpClient();
        try {
          final callbackRequest = await callbackClient.getUrl(callbackUri);
          final callbackResponse = await callbackRequest.close();
          expect(callbackResponse.statusCode, HttpStatus.ok);
          await callbackResponse.drain<void>();
        } finally {
          callbackClient.close(force: true);
        }
        return true;
      },
    );

    expect(profile.subject, 'google-subject');
    expect(profile.email, 'person@example.com');
    expect(profile.displayName, 'Test Person');
    expect(profile.photoUrl, 'https://example.com/photo.png');

    final verifier = tokenRequest!['code_verifier']!;
    final expectedChallenge = base64Url
        .encode(sha256.convert(utf8.encode(verifier)).bytes)
        .replaceAll('=', '');
    expect(
      authorizationUri!.queryParameters['code_challenge'],
      expectedChallenge,
    );
    expect(verifier.length, greaterThanOrEqualTo(43));
    expect(tokenRequest!['code'], 'test-auth-code');
    expect(tokenRequest!['client_id'], 'desktop-client-id');
    expect(tokenRequest!['client_secret'], 'desktop-client-secret');
  });

  test('rejects a callback with an incorrect state', () async {
    final client = MockClient((_) async {
      fail('A callback with an incorrect state must not exchange a code.');
    });
    addTearDown(client.close);

    await expectLater(
      signInWithGoogleDesktop(
        clientId: 'desktop-client-id',
        clientSecret: 'desktop-client-secret',
        httpClient: client,
        timeout: const Duration(milliseconds: 50),
        launchBrowser: (uri) async {
          final parameters = uri.queryParameters;
          final redirectUri = Uri.parse(parameters['redirect_uri']!);
          final callbackUri = redirectUri.replace(
            queryParameters: {
              'state': 'incorrect-state',
              'code': 'attacker-code',
            },
          );
          final callbackClient = HttpClient();
          try {
            final callbackRequest = await callbackClient.getUrl(callbackUri);
            final callbackResponse = await callbackRequest.close();
            expect(callbackResponse.statusCode, HttpStatus.badRequest);
            await callbackResponse.drain<void>();
          } finally {
            callbackClient.close(force: true);
          }
          return true;
        },
      ),
      throwsA(isA<GoogleDesktopSignInException>()),
    );
  });

  test('returns a clear error when the user declines Google consent', () async {
    final client = MockClient((_) async {
      fail('A declined authorization must not exchange a code.');
    });
    addTearDown(client.close);

    await expectLater(
      signInWithGoogleDesktop(
        clientId: 'desktop-client-id',
        clientSecret: 'desktop-client-secret',
        httpClient: client,
        launchBrowser: (uri) async {
          final parameters = uri.queryParameters;
          final redirectUri = Uri.parse(parameters['redirect_uri']!);
          final callbackUri = redirectUri.replace(
            queryParameters: {
              'state': parameters['state']!,
              'error': 'access_denied',
            },
          );
          final callbackClient = HttpClient();
          try {
            final callbackRequest = await callbackClient.getUrl(callbackUri);
            final callbackResponse = await callbackRequest.close();
            expect(callbackResponse.statusCode, HttpStatus.ok);
            await callbackResponse.drain<void>();
          } finally {
            callbackClient.close(force: true);
          }
          return true;
        },
      ),
      throwsA(
        isA<GoogleDesktopSignInException>().having(
          (error) => error.code,
          'code',
          'sign-in-cancelled',
        ),
      ),
    );
  });

  test('cancels while waiting for the Google authorization callback', () async {
    final cancellation = Completer<void>();
    final browserOpened = Completer<void>();
    final signIn = signInWithGoogleDesktop(
      clientId: 'desktop-client-id',
      clientSecret: 'desktop-client-secret',
      cancellationSignal: cancellation.future,
      launchBrowser: (_) async {
        browserOpened.complete();
        return true;
      },
    );

    await browserOpened.future;
    await Future<void>.delayed(Duration.zero);
    cancellation.complete();

    await expectLater(
      signIn,
      throwsA(
        isA<GoogleDesktopSignInException>().having(
          (error) => error.code,
          'code',
          'sign-in-cancelled',
        ),
      ),
    );
  });
}
