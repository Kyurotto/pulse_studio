import 'package:firebase_core/firebase_core.dart';

FirebaseOptions? firebaseWebOptionsFromEnvironment() {
  return createFirebaseWebOptions(
    apiKey: const String.fromEnvironment(
      'FIREBASE_WEB_API_KEY',
      defaultValue: 'AIzaSyBLQFYzeMwXZ3rOJtK4tmTHpTn1ohCfqeY',
    ),
    appId: const String.fromEnvironment(
      'FIREBASE_WEB_APP_ID',
      defaultValue: '1:884136192911:web:de1c609033609ce948b9fa',
    ),
    messagingSenderId: const String.fromEnvironment(
      'FIREBASE_WEB_MESSAGING_SENDER_ID',
      defaultValue: '884136192911',
    ),
    projectId: const String.fromEnvironment(
      'FIREBASE_WEB_PROJECT_ID',
      defaultValue: 'pulse-music-d8d01',
    ),
    authDomain: const String.fromEnvironment(
      'FIREBASE_WEB_AUTH_DOMAIN',
      defaultValue: 'pulse-music-d8d01.firebaseapp.com',
    ),
    storageBucket: const String.fromEnvironment(
      'FIREBASE_WEB_STORAGE_BUCKET',
      defaultValue: 'pulse-music-d8d01.firebasestorage.app',
    ),
    measurementId: const String.fromEnvironment(
      'FIREBASE_WEB_MEASUREMENT_ID',
      defaultValue: 'G-G4F78V36RQ',
    ),
  );
}

FirebaseOptions? createFirebaseWebOptions({
  required String apiKey,
  required String appId,
  required String messagingSenderId,
  required String projectId,
  String? authDomain,
  String? storageBucket,
  String? measurementId,
}) {
  final requiredValues = [apiKey, appId, messagingSenderId, projectId];
  if (requiredValues.any((value) => value.trim().isEmpty)) return null;

  return FirebaseOptions(
    apiKey: apiKey.trim(),
    appId: appId.trim(),
    messagingSenderId: messagingSenderId.trim(),
    projectId: projectId.trim(),
    authDomain: _optionalValue(authDomain),
    storageBucket: _optionalValue(storageBucket),
    measurementId: _optionalValue(measurementId),
  );
}

String? _optionalValue(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}
