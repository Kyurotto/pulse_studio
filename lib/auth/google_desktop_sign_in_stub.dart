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

Future<GoogleDesktopProfile> signInWithGoogleDesktop({
  required String clientId,
  required String clientSecret,
  Future<void>? cancellationSignal,
}) {
  throw const GoogleDesktopSignInException(
    'operation-not-supported',
    'Windows desktop sign-in is not available on this platform.',
  );
}
