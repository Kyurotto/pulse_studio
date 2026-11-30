import 'package:flutter_test/flutter_test.dart';
import 'package:music/firebase_web_options.dart';

void main() {
  test('web Firebase options require all mandatory project values', () {
    expect(
      createFirebaseWebOptions(
        apiKey: 'web-api-key',
        appId: '',
        messagingSenderId: 'sender-id',
        projectId: 'project-id',
      ),
      isNull,
    );
  });

  test('creates web Firebase options from the supplied project values', () {
    final options = createFirebaseWebOptions(
      apiKey: ' web-api-key ',
      appId: 'web-app-id',
      messagingSenderId: 'sender-id',
      projectId: 'project-id',
      authDomain: 'project.firebaseapp.com',
      storageBucket: 'project.appspot.com',
      measurementId: 'measurement-id',
    );

    expect(options, isNotNull);
    expect(options!.apiKey, 'web-api-key');
    expect(options.appId, 'web-app-id');
    expect(options.messagingSenderId, 'sender-id');
    expect(options.projectId, 'project-id');
    expect(options.authDomain, 'project.firebaseapp.com');
    expect(options.storageBucket, 'project.appspot.com');
    expect(options.measurementId, 'measurement-id');
  });
}
