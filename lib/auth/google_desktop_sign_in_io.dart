import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

class GoogleDesktopProfile {
  const GoogleDesktopProfile({
    required this.subject,
    required this.email,
    required this.displayName,
    this.photoUrl,
  });

  final String subject;
  final String email;
  final String displayName;
  final String? photoUrl;
}

class GoogleDesktopSignInException implements Exception {
  const GoogleDesktopSignInException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => message;
}

class _GoogleAuthorizationResult {
  const _GoogleAuthorizationResult.code(this.code) : error = null;
  const _GoogleAuthorizationResult.error(this.error) : code = null;

  final String? code;
  final GoogleDesktopSignInException? error;
}

typedef GoogleDesktopBrowserLauncher = Future<bool> Function(Uri uri);

Future<T> _withCancellation<T>(
  Future<T> operation,
  Future<void>? cancellationSignal,
) {
  if (cancellationSignal == null) return operation;
  return Future.any<T>([
    operation,
    cancellationSignal.then<T>(
      (_) => throw const GoogleDesktopSignInException(
        'sign-in-cancelled',
        'Google sign-in was cancelled.',
      ),
    ),
  ]);
}

Future<Map<String, String>> _loadLocalGoogleOAuthConfig() async {
  final file = File(
    '${Directory.current.path}${Platform.pathSeparator}google_oauth.local.json',
  );
  if (!await file.exists()) return const {};

  try {
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) return const {};

    final values = <String, String>{};
    for (final entry in decoded.entries) {
      if (entry.key is String && entry.value is String) {
        values[entry.key as String] = (entry.value as String).trim();
      }
    }
    return values;
  } on Object {
    return const {};
  }
}

Future<GoogleDesktopProfile> signInWithGoogleDesktop({
  required String clientId,
  required String clientSecret,
  http.Client? httpClient,
  GoogleDesktopBrowserLauncher? launchBrowser,
  Duration timeout = const Duration(minutes: 2),
  Future<void>? cancellationSignal,
}) async {
  var cleanClientId = clientId.trim();
  var cleanClientSecret = clientSecret.trim();
  if (cleanClientId.isEmpty || cleanClientSecret.isEmpty) {
    final localConfig = await _loadLocalGoogleOAuthConfig();
    if (cleanClientId.isEmpty) {
      cleanClientId = localConfig['GOOGLE_DESKTOP_CLIENT_ID'] ?? '';
    }
    if (cleanClientSecret.isEmpty) {
      cleanClientSecret = localConfig['GOOGLE_DESKTOP_CLIENT_SECRET'] ?? '';
    }
  }
  if (cleanClientId.isEmpty || cleanClientSecret.isEmpty) {
    throw const GoogleDesktopSignInException(
      'configuration-not-found',
      'Windows Google sign-in is not configured. Set '
          'GOOGLE_DESKTOP_CLIENT_ID and GOOGLE_DESKTOP_CLIENT_SECRET, or add '
          'google_oauth.local.json to the project directory, then restart '
          'the app.',
    );
  }

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final client = httpClient ?? http.Client();
  final ownsClient = httpClient == null;
  StreamSubscription<HttpRequest>? subscription;

  try {
    final redirectUri = Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
    );
    final state = _randomUrlSafeString(32);
    final verifier = _randomUrlSafeString(64);
    final challenge = base64Url
        .encode(sha256.convert(utf8.encode(verifier)).bytes)
        .replaceAll('=', '');
    final authorizationResult = Completer<_GoogleAuthorizationResult>();

    subscription = server.listen((request) async {
      final response = request.response;
      response.headers.contentType = ContentType.html;
      response.headers.set('Cache-Control', 'no-store');

      if (request.uri.path != '/') {
        response.statusCode = HttpStatus.notFound;
        response.write('Sign-in callback not found.');
        await response.close();
        return;
      }

      if (request.uri.queryParameters['state'] != state) {
        response.statusCode = HttpStatus.badRequest;
        response.write('Invalid sign-in state. Return to the app and retry.');
        await response.close();
        return;
      }

      final error = request.uri.queryParameters['error'];
      if (error != null) {
        response.write('Sign-in was cancelled. You can close this window.');
        await response.close();
        if (!authorizationResult.isCompleted) {
          authorizationResult.complete(
            const _GoogleAuthorizationResult.error(
              GoogleDesktopSignInException(
                'sign-in-cancelled',
                'Google sign-in was cancelled.',
              ),
            ),
          );
        }
        return;
      }

      final code = request.uri.queryParameters['code'];
      if (code == null || code.isEmpty) {
        response.statusCode = HttpStatus.badRequest;
        response.write('Google did not return an authorization code.');
        await response.close();
        if (!authorizationResult.isCompleted) {
          authorizationResult.complete(
            const _GoogleAuthorizationResult.error(
              GoogleDesktopSignInException(
                'google-sign-in-failed',
                'Google did not return an authorization code.',
              ),
            ),
          );
        }
        return;
      }

      response.write('Sign-in complete. You can close this window.');
      await response.close();
      if (!authorizationResult.isCompleted) {
        authorizationResult.complete(_GoogleAuthorizationResult.code(code));
      }
    });

    final authorizationUri =
        Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
          'client_id': cleanClientId,
          'redirect_uri': redirectUri.toString(),
          'response_type': 'code',
          'scope': 'openid email profile',
          'state': state,
          'code_challenge': challenge,
          'code_challenge_method': 'S256',
          'prompt': 'select_account',
        });
    final opened = await _withCancellation(
      (launchBrowser ?? _launchSystemBrowser)(authorizationUri),
      cancellationSignal,
    );
    if (!opened) {
      throw const GoogleDesktopSignInException(
        'sign-in-failed',
        'Could not open your default browser for Google sign-in.',
      );
    }

    final response = await _withCancellation(
      authorizationResult.future.timeout(timeout),
      cancellationSignal,
    );
    if (response.error != null) throw response.error!;
    final code = response.code;
    if (code == null) {
      throw const GoogleDesktopSignInException(
        'google-sign-in-failed',
        'Google did not return an authorization code.',
      );
    }
    final tokenResponse = await _withCancellation(
      client
          .post(
            Uri.https('oauth2.googleapis.com', '/token'),
            body: {
              'client_id': cleanClientId,
              'client_secret': cleanClientSecret,
              'code': code,
              'code_verifier': verifier,
              'grant_type': 'authorization_code',
              'redirect_uri': redirectUri.toString(),
            },
          )
          .timeout(const Duration(seconds: 20)),
      cancellationSignal,
    );
    if (tokenResponse.statusCode != HttpStatus.ok) {
      final description = _googleErrorDescription(tokenResponse.body);
      throw GoogleDesktopSignInException(
        'google-sign-in-failed',
        description == null
            ? 'Google could not complete sign-in. Please try again.'
            : 'Google could not complete sign-in: $description',
      );
    }

    final tokenBody = _decodeJsonObject(tokenResponse.body);
    final accessToken = tokenBody['access_token'];
    if (accessToken is! String || accessToken.isEmpty) {
      throw const GoogleDesktopSignInException(
        'google-sign-in-failed',
        'Google did not return an access token.',
      );
    }

    final userInfoResponse = await _withCancellation(
      client
          .get(
            Uri.https('openidconnect.googleapis.com', '/v1/userinfo'),
            headers: {'Authorization': 'Bearer $accessToken'},
          )
          .timeout(const Duration(seconds: 20)),
      cancellationSignal,
    );
    if (userInfoResponse.statusCode != HttpStatus.ok) {
      final description = _googleErrorDescription(userInfoResponse.body);
      throw GoogleDesktopSignInException(
        'google-sign-in-failed',
        description == null
            ? 'Google could not verify this account. Please try again.'
            : 'Google could not verify this account: $description',
      );
    }

    final userInfo = _decodeJsonObject(userInfoResponse.body);
    final subject = userInfo['sub'];
    final email = userInfo['email'];
    final verified = userInfo['email_verified'];
    if (subject is! String ||
        subject.isEmpty ||
        email is! String ||
        email.isEmpty ||
        verified != true) {
      throw const GoogleDesktopSignInException(
        'google-sign-in-failed',
        'Google did not return a verified email address.',
      );
    }

    final name = userInfo['name'];
    final picture = userInfo['picture'];
    return GoogleDesktopProfile(
      subject: subject,
      email: email,
      displayName: name is String ? name : '',
      photoUrl: picture is String ? picture : null,
    );
  } on TimeoutException {
    throw const GoogleDesktopSignInException(
      'network-request-failed',
      'Google sign-in timed out. Please try again.',
    );
  } on FormatException {
    throw const GoogleDesktopSignInException(
      'google-sign-in-failed',
      'Google returned an invalid sign-in response.',
    );
  } finally {
    await subscription?.cancel();
    await server.close(force: true);
    if (ownsClient) client.close();
  }
}

Map<String, dynamic> _decodeJsonObject(String body) {
  final decoded = jsonDecode(body);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Expected a JSON object.');
  }
  return decoded;
}

/// Extracts Google's `error_description` (or `error`) from a failed response
/// so the UI can explain *why* the token exchange failed instead of hiding it
/// behind a generic credential error.
String? _googleErrorDescription(String body) {
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) {
      final description = decoded['error_description'];
      if (description is String && description.trim().isNotEmpty) {
        return description.trim();
      }
      final error = decoded['error'];
      if (error is String && error.trim().isNotEmpty) {
        return error.trim();
      }
    }
  } on FormatException {
    // Not JSON (for example, an HTML error page).
  }
  return null;
}

String _randomUrlSafeString(int length) {
  const alphabet =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
  final random = Random.secure();
  return List.generate(
    length,
    (_) => alphabet[random.nextInt(alphabet.length)],
  ).join();
}

Future<bool> _launchSystemBrowser(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);
