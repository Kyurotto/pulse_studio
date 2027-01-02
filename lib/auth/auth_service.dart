import 'dart:async';

import 'package:characters/characters.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import '../data/local_database.dart';
import '../services/audio_capabilities.dart';
import '../services/biometric_auth_service.dart';
import '../services/session_identity.dart';
import 'saved_credential_store.dart';
import 'google_desktop_sign_in_stub.dart'
    if (dart.library.io) 'google_desktop_sign_in_io.dart'
    as google_desktop;

const int kMaxDisplayNameCharacters = 120;

/// Local display-name limit counts user-perceived characters; an existing
/// (legacy) name may stay unchanged even if it is over the cap.
bool isDisplayNameWithinLimit(String name, {String? currentName}) =>
    name == currentName?.trim() ||
    name.characters.length <= kMaxDisplayNameCharacters;

/// Firestore rules measure `displayName.size()` in UTF-16 code units, which is
/// stricter than the local grapheme limit for emoji-heavy names.
bool isCloudDisplayNameWithinLimit(String name) =>
    name.length <= kMaxDisplayNameCharacters;

class LocalUser {
  final String id;
  final String email;
  final String displayName;
  final String role;
  final String? photoUrl;
  final String? backupEmail;
  final String? phoneNumber;

  const LocalUser({
    required this.id,
    required this.email,
    required this.displayName,
    required this.role,
    this.photoUrl,
    this.backupEmail,
    this.phoneNumber,
  });

  LocalUser copyWith({
    String? id,
    String? email,
    String? displayName,
    String? role,
    String? photoUrl,
    String? backupEmail,
    String? phoneNumber,
  }) {
    return LocalUser(
      id: id ?? this.id,
      email: email ?? this.email,
      displayName: displayName ?? this.displayName,
      role: role ?? this.role,
      photoUrl: photoUrl ?? this.photoUrl,
      backupEmail: backupEmail ?? this.backupEmail,
      phoneNumber: phoneNumber ?? this.phoneNumber,
    );
  }

  @override
  String toString() =>
      'LocalUser(id: $id, email: $email, name: $displayName, role: $role, backup: $backupEmail, phone: $phoneNumber)';
}

@visibleForTesting
bool shouldCheckStartupLockPolicy({
  required bool isWeb,
  required TargetPlatform platform,
}) =>
    !isWeb &&
    platform != TargetPlatform.android &&
    platform != TargetPlatform.windows;

class AuthService {
  AuthService._() {
    _initAuthListener();
  }

  static final instance = AuthService._();

  FirebaseAuth? get _auth {
    try {
      if (Firebase.apps.isEmpty) return null;
      return FirebaseAuth.instance;
    } catch (_) {
      return null;
    }
  }

  FirebaseFirestore? get _firestore {
    try {
      if (Firebase.apps.isEmpty) return null;
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  final _authController = StreamController<Object?>.broadcast();
  final _lockController = StreamController<bool>.broadcast();
  bool _isAppLocked = false;
  Object? _currentUser;
  bool _listenerStarted = false;
  bool _isInitialized = false;

  /// Web OAuth client ID for Google Sign-In. Optional when
  /// `android/app/google-services.json` already contains a web client
  /// (`client_type: 3`); pass it with
  /// `--dart-define=GOOGLE_SERVER_CLIENT_ID=...` otherwise.
  static const String _googleServerClientId = String.fromEnvironment(
    'GOOGLE_SERVER_CLIENT_ID',
  );

  /// Public OAuth client ID for the Windows desktop Google sign-in flow.
  ///
  /// This must be a **Desktop app** OAuth client. The flow listens on a
  /// loopback IP with a random port, which Google only allows for Desktop
  /// app clients. A Web application client ID produces a
  /// `redirect_uri_mismatch` error in the browser.
  static const String _googleDesktopClientId = String.fromEnvironment(
    'GOOGLE_DESKTOP_CLIENT_ID',
    defaultValue:
        '884136192911-1ef4cg6epptm8hdimcncod8dak2h9qbi.apps.googleusercontent.com',
  );

  /// OAuth client secret for the Windows desktop flow.
  ///
  /// Google requires this in the token exchange even though Desktop clients
  /// are public clients. Keep it in a local, gitignored
  /// `google_oauth.local.json` and pass it with
  /// `--dart-define-from-file=google_oauth.local.json`.
  static const String _googleDesktopClientSecret = String.fromEnvironment(
    'GOOGLE_DESKTOP_CLIENT_SECRET',
  );

  /// `GoogleSignIn.initialize` must run exactly once per process.
  Future<void>? _googleInitFuture;

  bool get isAppLocked => _isAppLocked;
  Stream<bool> get lockChanges => _lockController.stream;

  void setAppLocked(bool locked) {
    _isAppLocked = locked;
    if (!_lockController.isClosed) _lockController.add(locked);
  }

  /// One-shot app setting: the email the sign-in screen should prefill after
  /// the user taps an account in the drawer's "Add Accounts" screen.
  static const String authPrefillEmailKey = 'auth_prefill_email';

  /// True while an explicit social sign-in (Google/Facebook/OAuth) is in
  /// flight. Background Firebase `authStateChanges` events are still
  /// persisted to SQLite, but never emitted to the UI during that window:
  /// emitting a raw Firebase `User` first and the mirrored `LocalUser`
  /// second rebuilds `AuthGate` twice and unmounts the login form while its
  /// own `await` is still using its `BuildContext`, which trips
  /// `'_dependents.isEmpty'` in framework.dart. The explicit sign-in method
  /// emits exactly one mirrored `LocalUser` when it finishes instead.
  bool _socialSignInInProgress = false;
  bool _emailSignInInProgress = false;
  int _sessionEpoch = 0;

  /// Monotonically increases on every sign-in, sign-out, or account switch so
  /// background sync drains can abort before writing under a new account.
  int get sessionEpoch => _sessionEpoch;
  Future<void> _mirrorWriteChain = Future<void>.value();

  void _emitAuth(Object? user) {
    _sessionEpoch++;
    _currentUser = user;
    if (!_authController.isClosed) _authController.add(user);
  }

  bool get isInitialized => _isInitialized;

  Stream<Object?> get authChanges {
    _initAuthListener();
    return _authController.stream;
  }

  Object? get currentUser => _currentUser;

  /// True when a user is signed in and the session is not locked.
  bool get isAuthenticated => _currentUser != null && !_isAppLocked;

  /// True when no user is signed in (Guest Mode).
  bool get isGuest => _currentUser == null;

  /// True when the signed-in account has a live Firebase identity, which is the
  /// only case where imported playlists can sync across devices via Firestore.
  /// Local-only SQLite accounts return false.
  bool get isFirebaseBacked {
    try {
      final user = _auth?.currentUser;
      return user != null && user.uid == currentUserId && currentUserId.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  String get currentUserId {
    final user = _currentUser;
    if (user is LocalUser) return user.id;
    if (user is User) return user.uid;
    return '';
  }

  String get userDisplayName {
    final user = _currentUser;
    if (user is LocalUser) {
      final n = user.displayName.trim();
      return n.isNotEmpty ? user.displayName : 'Guest';
    }
    if (user is User) {
      final n = (user.displayName ?? '').trim();
      if (n.isNotEmpty) return n;
      final e = (user.email ?? '').trim();
      if (e.isNotEmpty && e.contains('@')) return e.split('@').first;
      return 'Guest';
    }
    return 'Guest';
  }

  String get userEmail {
    final user = _currentUser;
    if (user is LocalUser) return user.email;
    if (user is User) return (user.email ?? '').trim();
    return '';
  }

  String get userBackupEmail {
    final user = _currentUser;
    if (user is LocalUser) return (user.backupEmail ?? '').trim();
    return '';
  }

  String get userPhoneNumber {
    final user = _currentUser;
    if (user is LocalUser) return (user.phoneNumber ?? '').trim();
    if (user is User) return (user.phoneNumber ?? '').trim();
    return '';
  }

  String get userRole {
    final user = _currentUser;
    if (user is LocalUser) return user.role;
    if (user is User) return 'user';
    return 'guest';
  }

  String get userInitials {
    final name = userDisplayName.trim();
    if (name.isEmpty) return 'PM';
    final parts = name.split(' ');
    if (parts.length >= 2 && parts[0].isNotEmpty && parts[1].isNotEmpty) {
      return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
    }
    return name.substring(0, name.length >= 2 ? 2 : 1).toUpperCase();
  }

  /// Maps Firebase providerData to our local auth_provider column.
  /// Email/password stays 'password' even for gmail.com addresses.
  String _firebaseProvider(User user) {
    try {
      for (final info in user.providerData) {
        final id = (info.providerId).toLowerCase();
        if (id.contains('google')) return 'google';
        if (id.contains('password')) return 'password';
      }
    } catch (_) {}
    return 'password';
  }

  /// True when a FirebaseAuthException looks like "no internet / offline"
  /// rather than a real credential rejection. These errors should fall back
  /// to the local SQLite account so Pulse Studio works without Wi-Fi/data.
  bool _isNetworkError(FirebaseAuthException e) {
    if (e.code == 'network-request-failed') return true;
    final msg = (e.message ?? '').toLowerCase();
    return msg.contains('network') ||
        msg.contains('socket') ||
        msg.contains('connection') ||
        msg.contains('host lookup') ||
        msg.contains('failed host') ||
        msg.contains('offline') ||
        msg.contains('unreachable') ||
        msg.contains('timed out') ||
        msg.contains('timeout') ||
        msg.contains('no address');
  }

  /// True when a Firebase *config* error means the backend is unavailable
  /// (not a credential rejection). Local fallback is safe here too.
  bool _isConfigError(FirebaseAuthException e) {
    if (e.code == 'configuration-not-found') return true;
    if (e.code == 'operation-not-allowed') return true;
    final msg = (e.message ?? '').toLowerCase();
    return msg.contains('configuration_not_found') ||
        msg.contains('configuration-not-found');
  }

  /// True when a non-Firebase exception looks like a connectivity failure
  /// (SocketException, HttpException, timeout, etc.).
  bool _isGenericNetworkError(Object e) {
    if (e is TimeoutException) return true;
    final s = e.toString().toLowerCase();
    return s.contains('network-request-failed') ||
        s.contains('socketexception') ||
        s.contains('timeoutexception') ||
        s.contains('host lookup') ||
        s.contains('failed host') ||
        s.contains('connection refused') ||
        s.contains('connection reset') ||
        s.contains('connection timed out') ||
        s.contains('network is unreachable') ||
        s.contains('no address associated') ||
        s.contains('timed out') ||
        s.contains('unreachable');
  }

  /// True when [userRow] is a local-only account: no linked Firebase UID and
  /// auth_provider is password. Local-only IDs are sequential integers
  /// ('2', '3', ...) from [LocalDatabase.getNextUserId]; Firebase UIDs are
  /// long alphanumeric strings and are never purely numeric.
  bool _isLocalOnlyAccount(Map<String, Object?> userRow) {
    final linkedFirebaseUid = (userRow['firebase_uid'] as String? ?? '').trim();
    if (linkedFirebaseUid.isNotEmpty) return false;
    final provider = (userRow['auth_provider'] as String? ?? '').toLowerCase();
    if (provider != 'password') return false;
    final id = (userRow['id'] as String? ?? '');
    if (id.isEmpty) return false;
    if (LocalDatabase.guestUserIds.contains(id)) return false;
    return int.tryParse(id) != null;
  }

  @visibleForTesting
  bool isLocalOnlyAccountForTesting(Map<String, Object?> userRow) =>
      _isLocalOnlyAccount(userRow);

  @visibleForTesting
  void setCurrentUserForTesting(Object? user) {
    _sessionEpoch++;
    _currentUser = user;
  }

  @visibleForTesting
  Future<String?> Function(User user)? debugMirrorFirebaseUserOverride;

  @visibleForTesting
  Future<void> Function()? debugEnsureDesktopSessionOverride;

  @visibleForTesting
  Future<void> restoreAuthStateUserForTesting(
    User user, {
    String? Function()? currentFirebaseUid,
  }) => _handleRestoredAuthUser(
    user,
    currentFirebaseUid: currentFirebaseUid ?? () => _auth?.currentUser?.uid,
  );

  /// True when [userId] belongs to an established local-only password account
  /// (not linked to Firebase and not backed by a matching live Firebase session).
  Future<bool> isEstablishedLocalOnlyAccount(String userId) async {
    if (userId.isEmpty || LocalDatabase.guestUserIds.contains(userId)) {
      return false;
    }
    final row = await LocalDatabase.instance.getUserById(userId);
    if (row == null || !_isLocalOnlyAccount(row)) return false;
    final fbUser = _auth?.currentUser;
    if (fbUser != null &&
        firebaseSessionMatchesLocalEmail(
          fbUser.email,
          row['email'] as String?,
        )) {
      return false;
    }
    return true;
  }

  bool _isGoogleAccount(Map<String, Object?> userRow) =>
      (userRow['auth_provider'] as String? ?? '').toLowerCase() == 'google';

  Future<void> _ensureGoogleInitialized() {
    return _googleInitFuture ??= GoogleSignIn.instance
        .initialize(
          serverClientId: _googleServerClientId.isEmpty
              ? null
              : _googleServerClientId,
        )
        .catchError((Object error) {
          // Let the next tap retry after a transient platform failure.
          _googleInitFuture = null;
          throw error;
        });
  }

  /// Reuses the sign-in screen's existing error mapping by translating the
  /// plugin's exception codes into FirebaseAuthException codes.
  FirebaseAuthException _googleSignInError(GoogleSignInException error) {
    switch (error.code) {
      case GoogleSignInExceptionCode.canceled:
        return FirebaseAuthException(
          code: 'login-cancelled',
          message: 'Google sign-in was cancelled.',
        );
      case GoogleSignInExceptionCode.clientConfigurationError:
      case GoogleSignInExceptionCode.providerConfigurationError:
        return FirebaseAuthException(
          code: 'app-not-authorized',
          message:
              'Google Sign-In is not configured for this build. Check the '
              'SHA-1 and OAuth client in Firebase.',
        );
      case GoogleSignInExceptionCode.uiUnavailable:
        return FirebaseAuthException(
          code: 'operation-not-allowed',
          message: 'Google Sign-In is unavailable right now. Please try again.',
        );
      default:
        return FirebaseAuthException(
          code: 'unknown',
          message:
              error.description ?? 'Google sign-in failed. Please try again.',
        );
    }
  }

  Future<void> _googleSignOutQuietly() async {
    if (_googleInitFuture == null) return;
    try {
      await GoogleSignIn.instance.signOut();
    } catch (_) {}
  }

  /// Creates + signs in a local-only SQLite account. No Firebase involved,
  /// so this works fully offline. Firestore sync is retried best-effort
  /// via [_loginAsLocalUser] when connectivity returns.
  Future<void> _registerLocally({
    required String cleanEmail,
    required String cleanName,
    required String password,
    bool persistSession = true,
  }) async {
    await LocalDatabase.instance.removeDefaultAdminIfSeeded();
    final passwordHash = LocalDatabase.hashPassword(password);
    final newUserId = await LocalDatabase.instance.getNextUserId();
    await LocalDatabase.instance.saveUser(
      id: newUserId,
      email: cleanEmail,
      displayName: cleanName,
      role: 'user',
      authProvider: 'password',
      passwordHash: passwordHash,
    );
    await LocalDatabase.instance.saveActiveSession(newUserId);
    await LocalDatabase.instance.setPersistSession(persistSession);
    await LocalDatabase.instance.seedNewAccountPlaybackDefaults();
    await LocalDatabase.instance.claimAnonymousPlaylists(newUserId);
    final user = await LocalDatabase.instance.getUserById(newUserId);
    if (user != null) {
      await _loginAsLocalUser(user, persistSession: persistSession);
    }
  }

  /// Signs in against the local SQLite password hash. Throws
  /// [FirebaseAuthException] with friendly codes when it fails so the UI
  /// can reuse its existing error mapping.
  Future<void> _signInLocally({
    required String cleanEmail,
    required String password,
    bool persistSession = true,
  }) async {
    final verified = await LocalDatabase.instance.verifyLocalPassword(
      cleanEmail,
      password,
    );
    if (verified != null) {
      await _loginAsLocalUser(verified, persistSession: persistSession);
      return;
    }
    final exists = await LocalDatabase.instance.getUserByEmail(cleanEmail);
    if (exists != null) {
      throw FirebaseAuthException(
        code: 'wrong-password',
        message: 'Incorrect email address or password.',
      );
    }
    throw FirebaseAuthException(
      code: 'user-not-found',
      message: 'Account not found. Please register to create an account.',
    );
  }

  /// Loads the local user row and resolves its role from `employees` in
  /// parallel. Editing the employee row in the database is the only way to
  /// grant admin.
  Future<LocalUser?> _loadLocalUserWithResolvedRole(String savedUserId) async {
    final userAndRole = await Future.wait<Object?>([
      LocalDatabase.instance.getUserById(savedUserId),
      LocalDatabase.instance.refreshUserRoleFromEmployees(savedUserId),
    ]);
    final localData = userAndRole[0] as Map<String, Object?>?;
    final resolvedRole = userAndRole[1] as String;
    if (localData == null) return null;
    return LocalUser(
      id: localData['id'] as String,
      email: (localData['email'] as String? ?? '').trim(),
      displayName: (localData['display_name'] as String? ?? '').trim(),
      role: resolvedRole,
      photoUrl: localData['photo_url'] as String?,
      backupEmail: (localData['backup_email'] as String? ?? '').trim(),
      phoneNumber: (localData['phone_number'] as String? ?? '').trim(),
    );
  }

  @visibleForTesting
  Future<LocalUser?> loadLocalUserWithResolvedRoleForTesting(
    String savedUserId,
  ) => _loadLocalUserWithResolvedRole(savedUserId);

  void _initAuthListener() {
    if (_listenerStarted) return;
    _listenerStarted = true;

    // Check local database for active session
    () async {
      try {
        // Honor "Remember me = off" from the last successful sign-in.
        // The session row is intentionally kept during the run (deleting
        // it at sign-in would corrupt claimAnonymousPlaylists' boundary,
        // which uses user_sessions as its clock); persistence is decided
        // here at startup instead. Firebase keeps its own persistence
        // independently of SQLite, so Firebase accounts must also be
        // signed out here — otherwise auth.currentUser would restore the
        // user even with no local session row.
        // Fetch both independent settings in parallel to shorten startup.
        final persistFuture = LocalDatabase.instance.getPersistSession();
        final savedUserIdFuture = LocalDatabase.instance
            .getActiveSessionUserId()
            .catchError((_) => null);
        var persist = true;
        try {
          persist = await persistFuture;
        } catch (_) {
          // Flag unreadable — fall through to normal restore.
        }
        if (!persist) {
          try {
            await _auth?.signOut();
          } catch (_) {}
          try {
            await LocalDatabase.instance.clearActiveSession();
          } catch (_) {}
          try {
            await LocalDatabase.instance.setPersistSession(true);
          } catch (_) {}
          _currentUser = null;
          _isInitialized = true;
          if (!_authController.isClosed) _authController.add(null);
          return;
        }

        String? savedUserId;
        try {
          savedUserId = await savedUserIdFuture;
        } catch (_) {}
        if (savedUserId != null) {
          final restoredLocalUser = await _loadLocalUserWithResolvedRole(
            savedUserId,
          );
          if (restoredLocalUser != null) {
            _currentUser = restoredLocalUser;
            if (defaultTargetPlatform == TargetPlatform.windows) {
              // Desktop keeps no Firebase session on disk, so re-attach it in
              // the background while the local session is being published.
              _desktopSessionRestore = _restoreDesktopFirebaseSession(
                restoredLocalUser.email,
              );
            }
            await _checkBiometricLockAtStartup(savedUserId);
            _isInitialized = true;
            _authController.add(_currentUser);
            return;
          }
        }

        // If no local session, listen to Firebase Auth if initialized
        final auth = _auth;
        if (auth != null) {
          if (auth.currentUser != null) {
            final startupUser = auth.currentUser!;
            final epoch = _sessionEpoch;
            bool isStartupStale() =>
                _socialSignInInProgress ||
                _emailSignInInProgress ||
                _currentUser != null ||
                _sessionEpoch != epoch ||
                auth.currentUser?.uid != startupUser.uid;
            final restored = await _restoreFirebaseUser(startupUser);
            if (!isStartupStale()) {
              if (restored is LocalUser) {
                await LocalDatabase.instance.saveActiveSession(restored.id);
              }
              if (!isStartupStale()) {
                _currentUser = restored;
              }
            }
          }
          auth.authStateChanges().listen((user) async {
            // Never yank the UI out from under an in-flight sign-in.
            // The sign-in method emits its single mirrored LocalUser itself.
            if (_socialSignInInProgress || _emailSignInInProgress) return;
            if (_currentUser is LocalUser) return;
            if (user == null) {
              _emitAuth(null);
              return;
            }
            await _handleRestoredAuthUser(
              user,
              currentFirebaseUid: () => auth.currentUser?.uid,
            );
          });
        }
        if (_currentUser != null) {
          await _checkBiometricLockAtStartup(currentUserId);
        }
        _isInitialized = true;
        _authController.add(_currentUser);
      } catch (e) {
        debugPrint('[AuthService] Init local session error: $e');
        _isInitialized = true;
        final auth = _auth;
        if (auth != null) {
          _currentUser = auth.currentUser;
          auth.authStateChanges().listen((user) {
            if (_socialSignInInProgress || _emailSignInInProgress) return;
            if (_currentUser is! LocalUser) {
              _emitAuth(user);
            }
          });
        }
        // The fallback restore must honor the biometric lock policy too.
        // Never publish a restored protected session as unlocked.
        if (_currentUser != null) {
          await _checkBiometricLockAtStartup(currentUserId);
        }
        _authController.add(_currentUser);
      }
    }();
  }

  Future<void> _loginAsLocalUser(
    Map<String, Object?> userData, {
    bool persistSession = true,
    String provider = 'password',
    String? firestoreUid,
  }) async {
    _isAppLocked = false;
    if (!_lockController.isClosed) _lockController.add(false);
    final userId = userData['id'] as String;
    // Source of truth is employees.user_id -> users.id. Never trust the
    // cached users.role column; an employee row linked to this ID makes
    // the account admin/employee automatically.
    final resolvedRole = await LocalDatabase.instance
        .refreshUserRoleFromEmployees(userId);
    final localUser = LocalUser(
      id: userId,
      email: userData['email'] as String,
      displayName: userData['display_name'] as String,
      role: resolvedRole,
      photoUrl: userData['photo_url'] as String?,
      backupEmail: userData['backup_email'] as String?,
      phoneNumber: userData['phone_number'] as String?,
    );
    _sessionEpoch++;
    await LocalDatabase.instance.saveActiveSession(localUser.id);
    await LocalDatabase.instance.setPersistSession(persistSession);
    await LocalDatabase.instance.claimAnonymousPlaylists(localUser.id);
    _currentUser = localUser;
    _authController.add(localUser);

    _upsertToFirestore(
      uid: firestoreUid ?? localUser.id,
      email: localUser.email,
      displayName: localUser.displayName,
      photoUrl: localUser.photoUrl,
      provider: provider,
    ).catchError((_) {});
  }

  /// Creates an account. Works offline: when Firebase is unreachable
  /// (no Wi-Fi/data, network-request-failed, or missing config) the account
  /// is created in local SQLite and syncs to Firestore later when online.

  Future<void> register({
    String? name,
    required String email,
    required String password,
    bool persistSession = true,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    final cleanName = (name != null && name.trim().isNotEmpty)
        ? name.trim()
        : cleanEmail.split('@').first;
    const provider = 'password';
    final auth = _auth;

    await LocalDatabase.instance.removeDefaultAdminIfSeeded();

    final existingLocal = await LocalDatabase.instance.getUserByEmail(
      cleanEmail,
    );
    if (existingLocal != null) {
      throw FirebaseAuthException(
        code: 'email-already-in-use',
        message: 'The email address is already in use by another account.',
      );
    }

    // Hash locally — plaintext passwords are never written to SQLite.
    final passwordHash = LocalDatabase.hashPassword(password);

    if (auth != null) {
      try {
        final credential = await auth
            .createUserWithEmailAndPassword(
              email: cleanEmail,
              password: password,
            )
            .timeout(const Duration(seconds: 4));
        await credential.user?.updateDisplayName(cleanName);
        _currentUser = credential.user;
        _authController.add(credential.user);
        _upsertUser(credential.user!, provider: provider).catchError((e) {
          debugPrint('[AuthService] Firestore sync skipped: $e');
        });
        final fbUser = credential.user!;
        final localUserId =
            await _saveFirebaseUserPreservingLocalId(
              fbUser,
              emailOverride: cleanEmail,
              displayNameOverride: cleanName,
              authProviderOverride: provider,
              passwordHash: passwordHash,
              throwOnError: true,
            ) ??
            fbUser.uid;
        await LocalDatabase.instance.saveActiveSession(localUserId);
        await LocalDatabase.instance.setPersistSession(persistSession);
        await LocalDatabase.instance.claimAnonymousPlaylists(localUserId);
        // Keep users.role in sync with employees.user_id == users.id.
        final resolvedRole = await LocalDatabase.instance
            .refreshUserRoleFromEmployees(localUserId);
        if (localUserId != fbUser.uid) {
          final row = await LocalDatabase.instance.getUserById(localUserId);
          if (row != null) {
            _emitAuth(
              LocalUser(
                id: localUserId,
                email: row['email'] as String? ?? cleanEmail,
                displayName: row['display_name'] as String? ?? cleanName,
                role: resolvedRole,
                photoUrl: row['photo_url'] as String?,
                backupEmail: row['backup_email'] as String?,
                phoneNumber: row['phone_number'] as String?,
              ),
            );
          }
        }
        await LocalDatabase.instance.seedNewAccountPlaybackDefaults();
        return;
      } on FirebaseAuthException catch (e) {
        if (e.code == 'email-already-in-use' ||
            e.code == 'invalid-email' ||
            e.code == 'weak-password') {
          rethrow;
        }
        // Offline (no Wi-Fi/data) or missing Firebase config: fall back to
        // a local-only account so Pulse Studio stays usable.
        if (_isNetworkError(e) || _isConfigError(e)) {
          debugPrint(
            '[AuthService] Firebase unavailable (${e.code}), using local registration.',
          );
        } else {
          rethrow;
        }
      } catch (e) {
        // A timeout is ambiguous: Firebase may have created the account
        // server-side even though the client timed out waiting for the
        // response. Falling back to _registerLocally would create a second
        // local-only ID and diverge from the Firebase account, so surface
        // the error instead of registering locally.
        if (e is TimeoutException) {
          throw FirebaseAuthException(
            code: 'network-request-failed',
            message:
                'Request timed out. Please check your connection and try again.',
          );
        }
        // SocketException / HttpException etc. -> offline mode.
        // Anything else (e.g. an updateDisplayName failure or a saveUser
        // ArgumentError after Firebase already created the account) must
        // rethrow: falling back to _registerLocally would create a second
        // local-only ID and diverge from the Firebase account.
        if (_isGenericNetworkError(e)) {
          debugPrint(
            '[AuthService] Network unavailable, using local registration: $e',
          );
        } else {
          rethrow;
        }
      }
    }

    await _registerLocally(
      cleanEmail: cleanEmail,
      cleanName: cleanName,
      password: password,
      persistSession: persistSession,
    );
  }

  /// Creates an account WITHOUT touching Firebase at all. Use for the
  /// explicit "Create offline account" button so it works instantly with
  /// Wi-Fi/data turned off. The account lives in local SQLite and is
  /// synced to Firestore best-effort on the next online sign-in.
  Future<void> registerOffline({
    String? name,
    required String email,
    required String password,
    bool persistSession = true,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty || !cleanEmail.contains('@')) {
      throw FirebaseAuthException(
        code: 'invalid-email',
        message: 'Enter a valid email address.',
      );
    }
    if (password.length < 6) {
      throw FirebaseAuthException(
        code: 'weak-password',
        message: 'Use a password with at least 6 characters.',
      );
    }
    final cleanName = (name != null && name.trim().isNotEmpty)
        ? name.trim()
        : cleanEmail.split('@').first;
    final existingLocal = await LocalDatabase.instance.getUserByEmail(
      cleanEmail,
    );
    if (existingLocal != null) {
      throw FirebaseAuthException(
        code: 'email-already-in-use',
        message: 'The email address is already in use by another account.',
      );
    }
    await _registerLocally(
      cleanEmail: cleanEmail,
      cleanName: cleanName,
      password: password,
      persistSession: persistSession,
    );
  }

  Future<void> signInWithEmail({
    required String email,
    required String password,
    bool persistSession = true,
  }) async {
    final cleanEmail = email.trim().toLowerCase();

    final auth = _auth;
    if (auth == null) {
      final verified = await LocalDatabase.instance.verifyLocalPassword(
        cleanEmail,
        password,
      );
      if (verified != null) {
        await _loginAsLocalUser(verified, persistSession: persistSession);
        return;
      }
      final exists = await LocalDatabase.instance.getUserByEmail(cleanEmail);
      if (exists != null) {
        throw FirebaseAuthException(
          code: 'wrong-password',
          message: 'Incorrect email address or password.',
        );
      }
      throw FirebaseAuthException(
        code: 'configuration-not-found',
        message: 'Account not found. Please register to create an account.',
      );
    }

    try {
      _isAppLocked = false;
      if (!_lockController.isClosed) _lockController.add(false);
      _emailSignInInProgress = true;
      final credential = await auth
          .signInWithEmailAndPassword(email: cleanEmail, password: password)
          .timeout(const Duration(seconds: 4));
      final fbUser = credential.user!;
      // Mirror Firebase account into local SQLite before publishing any auth
      // event so listeners never restore playlists under the raw Firebase UID.
      try {
        final localUserId =
            await _saveFirebaseUserPreservingLocalId(
              fbUser,
              emailOverride: cleanEmail,
              displayNameOverride: fbUser.displayName,
              authProviderOverride: 'password',
              passwordHash: LocalDatabase.hashPassword(password),
              localPasswordToVerify: password,
              throwOnError: true,
            ) ??
            fbUser.uid;
        await LocalDatabase.instance.saveActiveSession(localUserId);
        await LocalDatabase.instance.setPersistSession(persistSession);
        await LocalDatabase.instance.claimAnonymousPlaylists(localUserId);
        // Keep users.role in sync with employees.user_id == users.id.
        final resolvedRole = await LocalDatabase.instance
            .refreshUserRoleFromEmployees(localUserId);
        final row = await LocalDatabase.instance.getUserById(localUserId);
        if (row != null) {
          _emitAuth(
            LocalUser(
              id: localUserId,
              email: row['email'] as String? ?? cleanEmail,
              displayName:
                  row['display_name'] as String? ??
                  cleanEmail.split('@').first,
              role: resolvedRole,
              photoUrl: row['photo_url'] as String?,
              backupEmail: row['backup_email'] as String?,
              phoneNumber: row['phone_number'] as String?,
            ),
          );
        } else {
          _emitAuth(fbUser);
        }
        _upsertUser(fbUser, provider: 'password').catchError((e) {
          debugPrint('[AuthService] Firestore sync skipped: $e');
        });
      } on FirebaseAuthException {
        try {
          await auth.signOut();
        } catch (_) {}
        rethrow;
      } catch (e) {
        debugPrint('[AuthService] Local mirror skipped: $e');
        _emitAuth(fbUser);
        _upsertUser(fbUser, provider: 'password').catchError((err) {
          debugPrint('[AuthService] Firestore sync skipped: $err');
        });
      }
    } on FirebaseAuthException catch (e) {
      // user-disabled is authoritative — never fall back to the local hash.
      // A disabled account must stay signed out even if a stale local
      // SQLite hash still matches the old password.
      if (e.code == 'user-disabled') rethrow;

      // Firebase rejected the credentials authoritatively (wrong-password,
      // invalid-credential, user-not-found). These are NOT network errors —
      // the user's password was changed remotely or the account does not
      // exist remotely. Only fall back to the local hash for local-only
      // accounts (no Firebase UID, auth_provider password) that may have
      // been created offline. A mirrored Firebase account must never log
      // in with a stale local hash.
      final isCredentialError =
          e.code == 'wrong-password' ||
          e.code == 'invalid-credential' ||
          e.code == 'user-not-found';
      if (isCredentialError) {
        final local = await LocalDatabase.instance.getUserByEmail(cleanEmail);
        if (local != null && _isLocalOnlyAccount(local)) {
          // Local-only account (e.g. created while Firebase was
          // unavailable): verify against the local hash.
          final verified = await LocalDatabase.instance.verifyLocalPassword(
            cleanEmail,
            password,
          );
          if (verified != null) {
            await _loginAsLocalUser(verified, persistSession: persistSession);
            return;
          }
          throw FirebaseAuthException(
            code: 'wrong-password',
            message: 'Incorrect email address or password.',
          );
        }
        // Firebase-backed (or unknown) account: Firebase is authoritative.
        rethrow;
      }

      // Offline (no Wi-Fi/data) or missing Firebase config: fall back to
      // the local SQLite password so Pulse Studio stays usable.
      if (_isNetworkError(e) || _isConfigError(e)) {
        debugPrint(
          '[AuthService] Firebase unavailable (${e.code}), trying local sign-in.',
        );
        await _signInLocally(
          cleanEmail: cleanEmail,
          password: password,
          persistSession: persistSession,
        );
        return;
      }
      rethrow;
    } catch (e) {
      // Non-Firebase error (SocketException, timeout, platform): treat as
      // offline and fall back to local SQLite.
      debugPrint('[AuthService] Sign-in network error, trying local: $e');
      final verified = await LocalDatabase.instance.verifyLocalPassword(
        cleanEmail,
        password,
      );
      if (verified != null) {
        await _loginAsLocalUser(verified, persistSession: persistSession);
        return;
      }
      final exists = await LocalDatabase.instance.getUserByEmail(cleanEmail);
      if (exists != null) {
        throw FirebaseAuthException(
          code: 'wrong-password',
          message: 'Incorrect email address or password.',
        );
      }
      rethrow;
    } finally {
      _emailSignInInProgress = false;
    }
  }

  Future<void> signInWithGoogle({
    bool persistSession = true,
    Future<void>? cancellationSignal,
  }) async {
    if (kIsWeb) {
      await _signInWithGoogleOnWeb(persistSession: persistSession);
      return;
    }
    if (defaultTargetPlatform == TargetPlatform.windows) {
      await _signInWithGoogleOnWindows(
        persistSession: persistSession,
        cancellationSignal: cancellationSignal,
      );
      return;
    }
    await _signInWithGoogleOnAndroid(persistSession: persistSession);
  }

  /// Signs in on Android using the Google Sign-In plugin and Firebase.
  Future<void> _signInWithGoogleOnAndroid({
    required bool persistSession,
  }) async {
    final auth = _auth;
    if (auth == null) {
      throw FirebaseAuthException(
        code: 'configuration-not-found',
        message:
            'Google sign-in needs Firebase. Check your connection and try again.',
      );
    }

    final GoogleSignInAccount googleUser;
    try {
      await _ensureGoogleInitialized();
      googleUser = await GoogleSignIn.instance.authenticate();
    } on GoogleSignInException catch (error) {
      throw _googleSignInError(error);
    }

    final idToken = googleUser.authentication.idToken;
    if (idToken == null || idToken.isEmpty) {
      await _googleSignOutQuietly();
      throw FirebaseAuthException(
        code: 'app-not-authorized',
        message:
            'Google did not return an ID token. Add a web OAuth client to '
            'google-services.json and try again.',
      );
    }

    final email = googleUser.email.trim().toLowerCase();
    final existing = await LocalDatabase.instance.getUserByEmail(email);
    if (existing != null && !_isGoogleAccount(existing)) {
      await _googleSignOutQuietly();
      throw FirebaseAuthException(
        code: 'account-exists-with-different-credential',
        message:
            'An account with this email already exists. Sign in with your '
            'email and password first.',
      );
    }

    _socialSignInInProgress = true;
    try {
      final credential = GoogleAuthProvider.credential(idToken: idToken);
      final result = await auth
          .signInWithCredential(credential)
          .timeout(const Duration(seconds: 10));
      final user = result.user;
      if (user == null) {
        throw FirebaseAuthException(
          code: 'unknown',
          message: 'Google sign-in did not return a user.',
        );
      }

      final resolvedEmail = (user.email ?? email).trim().toLowerCase();
      final rawName = (user.displayName ?? googleUser.displayName ?? '').trim();
      // Reuse the existing local account id for this email so playlists already
      // stored under a legacy local id stay attached to the signed-in account.
      final existingId = (existing?['id'] as String?)?.trim();
      final localUserId = existingId != null && existingId.isNotEmpty
          ? existingId
          : user.uid;
      await LocalDatabase.instance.saveUser(
        id: localUserId,
        email: resolvedEmail,
        displayName: rawName.isNotEmpty
            ? rawName
            : resolvedEmail.split('@').first,
        photoUrl: user.photoURL ?? googleUser.photoUrl,
        role: 'user',
        authProvider: 'google',
      );

      final row = await LocalDatabase.instance.getUserById(localUserId);
      if (row != null) {
        await _loginAsLocalUser(
          row,
          persistSession: persistSession,
          provider: 'google',
          firestoreUid: user.uid,
        );
      }
    } on FirebaseAuthException {
      // A rejected credential must not leave a half-finished Google session.
      await _googleSignOutQuietly();
      rethrow;
    } on TimeoutException {
      throw FirebaseAuthException(
        code: 'network-request-failed',
        message:
            'Request timed out. Please check your connection and try again.',
      );
    } finally {
      _socialSignInInProgress = false;
    }
  }

  Future<void> _signInWithGoogleOnWeb({required bool persistSession}) async {
    final auth = _auth;
    if (auth == null) {
      throw FirebaseAuthException(
        code: 'configuration-not-found',
        message:
            'Web Google sign-in needs Firebase web options. Configure the '
            'FIREBASE_WEB_* values, enable Google in Firebase Authentication, '
            'and authorize this domain.',
      );
    }

    _socialSignInInProgress = true;
    var hasGoogleSession = false;
    try {
      final result = await auth.signInWithPopup(GoogleAuthProvider());
      final user = result.user;
      if (user == null) {
        throw FirebaseAuthException(
          code: 'unknown',
          message: 'Google sign-in did not return a user.',
        );
      }
      hasGoogleSession = true;

      final email = (user.email ?? '').trim().toLowerCase();
      if (email.isEmpty) {
        throw FirebaseAuthException(
          code: 'invalid-credential',
          message: 'Google did not return an email address.',
        );
      }
      final existing = await LocalDatabase.instance.getUserByEmail(email);
      // A Google account with this address proves ownership of the email, so
      // upgrade an existing app-password account instead of rejecting the
      // sign-in. Reusing the existing id keeps its library, playlists, role,
      // and local password hash attached to the same account.
      final existingId = (existing?['id'] as String?)?.trim();
      final userId = existingId != null && existingId.isNotEmpty
          ? existingId
          : user.uid;
      debugPrint(
        '[AuthService] Web Google sign-in: $email '
        '(existing=${existing == null ? 'none' : existing['auth_provider']})',
      );

      final existingName = (existing?['display_name'] as String? ?? '').trim();
      await LocalDatabase.instance.saveUser(
        id: userId,
        email: email,
        displayName: (user.displayName ?? '').trim().isNotEmpty
            ? user.displayName!.trim()
            : existingName,
        photoUrl: user.photoURL,
        role: 'user',
        authProvider: 'google',
      );
      final row = await LocalDatabase.instance.getUserById(userId);
      if (row == null) {
        throw FirebaseAuthException(
          code: 'unknown',
          message: 'The Google account could not be saved on this device.',
        );
      }
      await _loginAsLocalUser(
        row,
        persistSession: persistSession,
        provider: 'google',
        firestoreUid: user.uid,
      );
    } catch (error) {
      if (error is FirebaseAuthException) {
        debugPrint(
          '[AuthService] Web Google sign-in failed: '
          '${error.code} ${error.message ?? ''}',
        );
      }
      if (hasGoogleSession) {
        try {
          await auth.signOut();
        } catch (signOutError) {
          debugPrint(
            '[AuthService] Could not clear rejected Google session: '
            '$signOutError',
          );
        }
      }
      rethrow;
    } finally {
      _socialSignInInProgress = false;
    }
  }

  Future<void> _signInWithGoogleOnWindows({
    required bool persistSession,
    Future<void>? cancellationSignal,
  }) async {
    final google_desktop.GoogleDesktopProfile profile;
    try {
      profile = await google_desktop.signInWithGoogleDesktop(
        clientId: _googleDesktopClientId,
        clientSecret: _googleDesktopClientSecret,
        cancellationSignal: cancellationSignal,
      );
    } on google_desktop.GoogleDesktopSignInException catch (error) {
      throw FirebaseAuthException(code: error.code, message: error.message);
    }

    // Attach the verified Google identity to Firebase so this desktop account
    // writes/reads the same users/{uid} tree as Android and web. If Firebase is
    // unavailable the local login below still works, just without cloud sync.
    String? firebaseUid;
    final idToken = profile.idToken;
    if (idToken != null && idToken.isNotEmpty) {
      try {
        final credential = await _auth?.signInWithCredential(
          GoogleAuthProvider.credential(idToken: idToken),
        );
        firebaseUid = credential?.user?.uid;
      } catch (error) {
        debugPrint('[AuthService] Windows Firebase sign-in failed: $error');
      }
    }

    final email = profile.email.trim().toLowerCase();
    // Keep the refresh token so the next launch can re-attach Firebase without
    // asking for Google again (the desktop SDK persists no session itself).
    final refreshToken = profile.refreshToken;
    if (refreshToken != null && refreshToken.isNotEmpty) {
      try {
        await SavedCredentialStore.instance.saveGoogleRefreshToken(
          email,
          refreshToken,
        );
      } catch (error) {
        debugPrint('[AuthService] Could not store Google refresh token: $error');
      }
    }
    final existing = await LocalDatabase.instance.getUserByEmail(email);
    // Google verified this email, so an account previously registered with
    // an app password is upgraded in place instead of blocking the sign-in.
    // Reusing the existing id keeps its library, playlists, role, and local
    // password hash attached to the same account.
    final existingId = (existing?['id'] as String?)?.trim();
    final userId = existingId != null && existingId.isNotEmpty
        ? existingId
        : await LocalDatabase.instance.getNextUserId();
    debugPrint(
      '[AuthService] Windows Google sign-in: $email '
      '(existing=${existing == null ? 'none' : existing['auth_provider']})',
    );
    final existingName = (existing?['display_name'] as String? ?? '').trim();
    await LocalDatabase.instance.saveUser(
      id: userId,
      email: email,
      displayName: profile.displayName.trim().isNotEmpty
          ? profile.displayName.trim()
          : existingName,
      photoUrl: profile.photoUrl,
      role: 'user',
      authProvider: 'google',
    );
    final row = await LocalDatabase.instance.getUserById(userId);
    if (row == null) {
      throw FirebaseAuthException(
        code: 'unknown',
        message: 'The Google account could not be saved on this device.',
      );
    }
    await _loginAsLocalUser(
      row,
      persistSession: persistSession,
      provider: 'google',
      firestoreUid: firebaseUid,
    );
  }

  /// In-flight startup attempt to re-attach a persisted desktop session to
  /// Firebase (desktop SDKs keep no auth session on disk).
  Future<void>? _desktopSessionRestore;
  Future<void>? get desktopSessionRestore => _desktopSessionRestore;

  /// Awaited by playlist sync so a cold start still sees the cloud copy
  /// instead of silently treating a signed-in desktop account as local-only.
  Future<void> ensureDesktopSession() async {
    final override = debugEnsureDesktopSessionOverride;
    if (override != null) {
      await override();
      return;
    }
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    if (_desktopSessionRestore == null) {
      // AuthService init runs async; give it a moment to publish its attempt
      // on the very first restore of the process.
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    final pending = _desktopSessionRestore;
    if (pending == null) return;
    try {
      await pending.timeout(const Duration(seconds: 6));
    } catch (_) {}
  }

  Future<void> _restoreDesktopFirebaseSession(String email) async {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    final auth = _auth;
    if (auth == null || auth.currentUser != null) return;
    final refreshToken = await SavedCredentialStore.instance
        .readGoogleRefreshToken(email);
    if (refreshToken == null) {
      debugPrint(
        '[AuthService] Desktop Firebase re-auth: no stored refresh token; '
        'sign in with Google again to enable sync.',
      );
      return;
    }
    final idToken = await google_desktop.refreshGoogleIdToken(
      clientId: _googleDesktopClientId,
      clientSecret: _googleDesktopClientSecret,
      refreshToken: refreshToken,
    );
    if (idToken == null || idToken.isEmpty) {
      debugPrint('[AuthService] Desktop Firebase re-auth: no id_token');
      return;
    }
    try {
      await auth.signInWithCredential(
        GoogleAuthProvider.credential(idToken: idToken),
      );
      debugPrint(
        '[AuthService] Desktop Firebase session restored: '
        '${auth.currentUser?.uid}',
      );
    } catch (error) {
      debugPrint('[AuthService] Desktop Firebase re-auth failed: $error');
    }
  }

  /// Signs in with the password stored in the device's secure credential
  /// storage after a successful fingerprint check.
  ///
  /// Local-only accounts are verified and restored directly against SQLite so
  /// fingerprint sign-in stays instant and works offline. Google accounts are
  /// restored the same way because they never have an app password. Mirrored
  /// Firebase password accounts still go through Firebase so their cloud
  /// session stays valid.
  Future<void> signInWithSavedPassword({
    required String email,
    required String password,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    final local = await LocalDatabase.instance.getUserByEmail(cleanEmail);
    if (local != null && _isGoogleAccount(local)) {
      // Google accounts have no app password. The caller already verified the
      // device biometrics, so restore the local session directly instead of
      // asking Firebase for a password this account never had.
      await _loginAsLocalUser(local, persistSession: true, provider: 'google');
      return;
    }
    if (local != null && _isLocalOnlyAccount(local)) {
      final verified = await LocalDatabase.instance.verifyLocalPassword(
        cleanEmail,
        password,
      );
      if (verified == null) {
        throw FirebaseAuthException(
          code: 'wrong-password',
          message: 'Incorrect email address or password.',
        );
      }
      await _loginAsLocalUser(verified, persistSession: true);
      return;
    }
    await signInWithEmail(
      email: cleanEmail,
      password: password,
      persistSession: true,
    );
  }

  /// Whether [email] can be restored from this device after a successful
  /// biometric check even when no plaintext password is in secure storage.
  ///
  /// Two kinds of accounts qualify:
  /// - local-only password accounts (for example, remembered by an older
  ///   build that never stored the password), and
  /// - Google accounts, which never have an app password.
  ///
  /// Other Firebase-backed password accounts still need their saved password
  /// so the cloud session can be restored.
  Future<bool> canSignInLocallyWithBiometrics(String email) async {
    try {
      final row = await LocalDatabase.instance.getUserByEmail(
        email.trim().toLowerCase(),
      );
      if (row == null) return false;
      if (_isGoogleAccount(row)) return true;
      if (!_isLocalOnlyAccount(row)) return false;
      return (row['password_hash'] as String? ?? '').isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Completes a saved-account sign-in after the caller has verified device
  /// biometrics. Never call this without a successful biometric check.
  ///
  /// Google accounts are restored from local SQLite because the cloud session
  /// cannot be re-established without the Google provider prompt; their local
  /// library, playlists, and roles keep working, and the next online Google
  /// sign-in reuses the same Firebase UID.
  Future<void> signInWithLocalBiometrics(String email) async {
    final cleanEmail = email.trim().toLowerCase();
    final row = await LocalDatabase.instance.getUserByEmail(cleanEmail);
    final isGoogle = row != null && _isGoogleAccount(row);
    if (row == null || (!_isLocalOnlyAccount(row) && !isGoogle)) {
      throw FirebaseAuthException(
        code: 'user-not-found',
        message: 'This account cannot be signed in with fingerprint.',
      );
    }
    await _loginAsLocalUser(
      row,
      persistSession: true,
      provider: isGoogle ? 'google' : 'password',
    );
  }

  /// Signs in WITHOUT touching Firebase at all. Use for the explicit
  /// "Sign in offline" button so it works instantly with Wi-Fi/data off.
  /// Verifies the email + password against the local SQLite hash created
  /// by [register] or [registerOffline].
  Future<void> signInOffline({
    required String email,
    required String password,
    bool persistSession = true,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    await _signInLocally(
      cleanEmail: cleanEmail,
      password: password,
      persistSession: persistSession,
    );
  }

  /// Sends Firebase's built-in password-reset email.
  ///
  /// Used only for accounts that exist in Firebase Auth but were never mirrored
  /// into local SQLite. Accounts created on this device are reset locally by
  /// the forgot-password dialog, because the Firebase project has email/password
  /// sign-in disabled and those users only exist in SQLite.
  Future<void> sendPasswordResetEmail(String email) async {
    final auth = _auth;
    if (auth == null) {
      throw FirebaseAuthException(
        code: 'configuration-not-found',
        message: 'Email recovery is not available on this device.',
      );
    }
    await auth.sendPasswordResetEmail(email: email.trim().toLowerCase());
  }

  Future<void> recordActivity({
    required String screen,
    String? trackTitle,
  }) async {
    final auth = _auth;
    final firestore = _firestore;
    if (auth == null || firestore == null) return;
    final user = auth.currentUser;
    if (user == null) return;
    await firestore.collection('user_activity').doc(user.uid).set({
      'userId': user.uid,
      'screen': screen,
      'trackTitle': trackTitle,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Future<void> _checkBiometricLockAtStartup(String accountId) async {
    if (accountId.isEmpty) return;
    if (!shouldCheckStartupLockPolicy(
      isWeb: kIsWeb,
      platform: defaultTargetPlatform,
    )) {
      return;
    }
    try {
      if (!AudioCapabilities.isMobile) {
        // Other desktop platforms retain password re-authentication.
        _isAppLocked = true;
        if (!_lockController.isClosed) _lockController.add(true);
        return;
      }
      final biometrics = BiometricAuthService.instance;
      if (!biometrics.isPlatformSupported) return;
      final enabled = await biometrics.isBiometricUnlockEnabled(
        accountId,
        strict: true,
      );
      if (!enabled) return;
      final enrolled = await biometrics.isBiometricEnrolled(strict: true);
      if (enrolled) {
        _isAppLocked = true;
        if (!_lockController.isClosed) _lockController.add(true);
      }
    } catch (e) {
      // Never publish a protected session as unlocked when the policy
      // cannot be resolved.
      debugPrint('[AuthService] Biometric lock check failed: $e');
      _isAppLocked = true;
      if (!_lockController.isClosed) _lockController.add(true);
    }
  }

  /// Prompts for device biometrics to unlock the existing account session.
  /// Does NOT call Firebase signInWithEmail; simply unlocks the local app UI.
  Future<bool> unlockWithBiometrics() async {
    if (_currentUser == null) return false;
    final success = await BiometricAuthService.instance.authenticateForUnlock();
    if (success) {
      _isAppLocked = false;
      if (!_lockController.isClosed) _lockController.add(false);
      _emitAuth(_currentUser);
      return true;
    }
    return false;
  }

  /// Locks the app and reverts to the password sign-in screen.
  ///
  /// The lock stays published until the active session has actually been
  /// cleared. If cleanup fails, the protected session remains locked.
  Future<void> lockToPasswordSignIn() async {
    _isAppLocked = true;
    if (!_lockController.isClosed) _lockController.add(true);
    try {
      await signOut();
    } catch (e) {
      // Keep the lock explicitly in case a future change reorders signOut's
      // cleanup steps.
      _isAppLocked = true;
      if (!_lockController.isClosed) _lockController.add(true);
      rethrow;
    }
  }

  /// Signs the current user out.
  ///
  /// Returns `true` when the persisted session row was cleared. A read-only or
  /// otherwise unwritable database must never trap the user in the signed-in
  /// state: the in-memory account and Firebase session are cleared regardless,
  /// and the failure is logged so it can be diagnosed later.
  Future<bool> signOut() async {
    // Keep the biometric configuration on purpose: after signing out, the
    // sign-in screen offers fingerprint login for the remembered account.
    // It is cleared only when the user turns the setting off or forgets the
    // account.
    // Capture the account before clearing it so its stored Google refresh
    // token (desktop auto re-auth) is removed too.
    final signingOutEmail = userEmail;
    _sessionEpoch++;
    var localSessionCleared = true;
    try {
      await LocalDatabase.instance.clearActiveSession();
    } catch (error) {
      localSessionCleared = false;
      debugPrint('[AuthService] signOut: local session cleanup failed: $error');
    }
    try {
      // Reset to the default so a stale "do not persist" flag from a
      // previous sign-in can't affect the next one.
      await LocalDatabase.instance.setPersistSession(true);
    } catch (_) {}
    _currentUser = null;
    _isInitialized = true;
    _authController.add(null);
    // Publish the unlocked state only after the session is cleared and the
    // signed-out state is out.
    _isAppLocked = false;
    if (!_lockController.isClosed) _lockController.add(false);
    try {
      await _auth?.signOut();
    } catch (e) {
      debugPrint('[AuthService] signOut: $e');
    }
    // Clear the Google session too so the next sign-in shows the account
    // picker instead of silently reusing the previous Google account.
    await _googleSignOutQuietly();
    await SavedCredentialStore.instance.deleteGoogleRefreshToken(
      signingOutEmail,
    );
    return localSessionCleared;
  }

  /// Re-reads the role from the employees table
  /// (employees.user_id == users.id) and updates the in-memory user.
  /// Call this after editing the database, or on screens that show the role.
  Future<String> refreshRoleFromDatabase() async {
    final uid = currentUserId;
    if (uid.isEmpty) return userRole;
    final resolved = await LocalDatabase.instance.refreshUserRoleFromEmployees(
      uid,
    );
    if (_currentUser is LocalUser) {
      _currentUser = (_currentUser as LocalUser).copyWith(role: resolved);
      _authController.add(_currentUser);
    }
    return resolved;
  }

  /// Explicitly switches the user's role and connects/syncs with the employee admin database.
  Future<void> switchRole(String newRole) async {
    final uid = currentUserId;
    if (uid.isEmpty) return;
    final email = userEmail;
    final name = userDisplayName;

    // 1. Update local database and sync with employees table
    await LocalDatabase.instance.updateUserRole(
      userId: uid,
      role: newRole,
      email: email,
      displayName: name,
    );

    // 2. Update local in-memory user
    if (_currentUser is LocalUser) {
      _currentUser = (_currentUser as LocalUser).copyWith(role: newRole);
      _authController.add(_currentUser);
    }

    // 3. Best-effort sync to Firestore
    try {
      final firestore = _firestore;
      final firestoreUid = await _resolveFirestoreUid();
      if (firestore != null && firestoreUid != null) {
        await firestore.collection('users').doc(firestoreUid).set({
          'role': newRole,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    } catch (_) {}
  }

  /// Updates profile information: primary Gmail/email, backup Gmail,
  /// phone number, and optionally updates password (securely hashed with Salted SHA-256).
  Future<void> updateProfileAccount({
    required String newEmail,
    String? backupEmail,
    String? phoneNumber,
    String? newPassword,
    String? displayName,
  }) async {
    final uid = currentUserId;
    if (uid.isEmpty) {
      throw StateError('No active user logged in.');
    }
    final firestoreUid = await _resolveFirestoreUid();
    final previousDisplayName = userDisplayName.trim();
    final cleanEmail = newEmail.trim().toLowerCase();
    final cleanBackup = backupEmail?.trim();
    final cleanPhone = phoneNumber?.trim();
    final cleanName = displayName?.trim();
    if (cleanName != null &&
        !isDisplayNameWithinLimit(
          cleanName,
          currentName: previousDisplayName,
        )) {
      throw ArgumentError.value(
        displayName,
        'displayName',
        'Display name must be $kMaxDisplayNameCharacters characters or fewer.',
      );
    }

    // 1. Update SQLite with hashed password and contact details
    await LocalDatabase.instance.updateUserProfile(
      id: uid,
      email: cleanEmail,
      backupEmail: cleanBackup,
      phoneNumber: cleanPhone,
      newPassword: newPassword,
      displayName: cleanName,
    );

    // 2. In-memory update
    if (_currentUser is LocalUser) {
      final updated = (_currentUser as LocalUser).copyWith(
        email: cleanEmail,
        backupEmail: cleanBackup,
        phoneNumber: cleanPhone,
        displayName: cleanName,
      );
      _currentUser = updated;
      _authController.add(updated);
    } else {
      final localData = await LocalDatabase.instance.getUserById(uid);
      if (localData != null) {
        final resolvedRole = await LocalDatabase.instance
            .refreshUserRoleFromEmployees(uid);
        final updated = LocalUser(
          id: uid,
          email: cleanEmail,
          displayName:
              cleanName ?? (localData['display_name'] as String? ?? 'User'),
          role: resolvedRole,
          photoUrl: localData['photo_url'] as String?,
          backupEmail: cleanBackup,
          phoneNumber: cleanPhone,
        );
        _currentUser = updated;
        _authController.add(updated);
      }
    }

    // 3. Best-effort Firebase updates if available
    final authUser = _auth?.currentUser;
    if (authUser != null && firestoreUid == authUser.uid) {
      final authEmail = (authUser.email ?? '').trim().toLowerCase();
      if (cleanEmail.isNotEmpty && authEmail.isNotEmpty) {
        final markerKey = _pendingEmailUpdateKey(authUser.uid);
        if (cleanEmail != authEmail) {
          await LocalDatabase.instance.setSetting(
            markerKey,
            encodePendingEmailUpdate(
              fromEmail: authEmail,
              toEmail: cleanEmail,
              localUserId: uid,
            ),
          );
        } else {
          await LocalDatabase.instance.removeSetting(markerKey);
        }
      }
      try {
        if (cleanEmail != authEmail && cleanEmail.isNotEmpty) {
          await authUser.verifyBeforeUpdateEmail(cleanEmail);
        }
      } catch (_) {}
      try {
        if (newPassword != null && newPassword.trim().isNotEmpty) {
          await authUser.updatePassword(newPassword.trim());
        }
      } catch (_) {}
    }

    // 4. Best-effort Firestore sync. A legacy display name left unchanged is
    // kept local because the rules reject names above the cap.
    try {
      final firestore = _firestore;
      if (firestore != null && firestoreUid != null) {
        final cloudName =
            cleanName != null && isCloudDisplayNameWithinLimit(cleanName)
            ? cleanName
            : null;
        await firestore.collection('users').doc(firestoreUid).set({
          'email': cleanEmail,
          'backupEmail': ?cleanBackup,
          'phoneNumber': ?cleanPhone,
          'displayName': ?cloudName,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    } catch (e) {
      debugPrint('[AuthService] Firestore profile sync skipped: $e');
    }
  }

  static String _pendingEmailUpdateKey(String firebaseUid) =>
      'pending_email_update_$firebaseUid';

  /// True when the active Firebase session belongs to the signed-in local
  /// account — either emails match, or a pending email update marker binds
  /// this exact Firebase UID, old email, new email, and local account ID.
  Future<bool> matchesCurrentFirebaseSession(
    String firebaseUid,
    String? firebaseEmail,
  ) async {
    if (firebaseSessionMatchesLocalEmail(firebaseEmail, userEmail)) {
      return true;
    }
    final rawMarker = await LocalDatabase.instance.getSetting(
      _pendingEmailUpdateKey(firebaseUid),
    );
    return matchesPendingEmailUpdate(
      rawMarker: rawMarker,
      firebaseEmail: firebaseEmail,
      localEmail: userEmail,
      localUserId: currentUserId,
    );
  }

  Future<String?> _resolveFirestoreUid() async {
    final user = _auth?.currentUser;
    if (user == null) return null;
    if (firebaseSessionMatchesLocalEmail(user.email, userEmail)) {
      await LocalDatabase.instance.removeSetting(
        _pendingEmailUpdateKey(user.uid),
      );
      return user.uid;
    }
    return await matchesCurrentFirebaseSession(user.uid, user.email)
        ? user.uid
        : null;
  }

  Future<void> _handleRestoredAuthUser(
    User user, {
    required String? Function() currentFirebaseUid,
  }) async {
    final epoch = _sessionEpoch;
    bool isStale() =>
        _socialSignInInProgress ||
        _emailSignInInProgress ||
        _currentUser is LocalUser ||
        _sessionEpoch != epoch ||
        currentFirebaseUid() != user.uid;

    final restored = await _restoreFirebaseUser(user);
    if (isStale()) return;
    if (restored != null) {
      await _checkBiometricLockAtStartup(
        restored is LocalUser ? restored.id : user.uid,
      );
    }
    if (isStale()) return;
    if (restored is LocalUser) {
      await LocalDatabase.instance.saveActiveSession(restored.id);
    }
    if (isStale()) return;
    _emitAuth(restored);
  }

  Future<Object?> _restoreFirebaseUser(User user) async {
    try {
      final mirrorOverride = debugMirrorFirebaseUserOverride;
      final localUserId = mirrorOverride != null
          ? await mirrorOverride(user)
          : await _saveFirebaseUserPreservingLocalId(user);
      if (localUserId != null && localUserId.isNotEmpty) {
        final resolvedRole = await LocalDatabase.instance
            .refreshUserRoleFromEmployees(localUserId);
        final row = await LocalDatabase.instance.getUserById(localUserId);
        if (row != null) {
          return LocalUser(
            id: localUserId,
            email: row['email'] as String? ?? (user.email ?? '').trim(),
            displayName:
                row['display_name'] as String? ??
                (user.displayName ?? '').trim(),
            role: resolvedRole,
            photoUrl: row['photo_url'] as String?,
            backupEmail: row['backup_email'] as String?,
            phoneNumber: row['phone_number'] as String?,
          );
        }
      }
      return user;
    } on FirebaseAuthException catch (e) {
      debugPrint('[AuthService] Firebase startup mirror refused: ${e.code}');
      return null;
    }
  }

  @visibleForTesting
  Future<String?> mirrorFirebaseUserForTesting(
    User user, {
    String? emailOverride,
    String? displayNameOverride,
    String? authProviderOverride,
    String? passwordHash,
    String? localPasswordToVerify,
    bool throwOnError = false,
  }) => _saveFirebaseUserPreservingLocalId(
    user,
    emailOverride: emailOverride,
    displayNameOverride: displayNameOverride,
    authProviderOverride: authProviderOverride,
    passwordHash: passwordHash,
    localPasswordToVerify: localPasswordToVerify,
    throwOnError: throwOnError,
  );

  /// Serializes all Firebase-to-SQLite user mirror writes so the auth listener
  /// and explicit sign-in/register paths cannot race and replace each other's
  /// row IDs (leaving `user_sessions` pointing at a missing user row).
  Future<String?> _saveFirebaseUserPreservingLocalId(
    User user, {
    String? emailOverride,
    String? displayNameOverride,
    String? authProviderOverride,
    String? passwordHash,
    String? localPasswordToVerify,
    bool throwOnError = false,
  }) {
    final completer = Completer<String?>();
    final next = _mirrorWriteChain.then((_) async {
      try {
        final id = await _writeFirebaseUserMirror(
          user,
          emailOverride: emailOverride,
          displayNameOverride: displayNameOverride,
          authProviderOverride: authProviderOverride,
          passwordHash: passwordHash,
          localPasswordToVerify: localPasswordToVerify,
          throwOnError: throwOnError,
        );
        completer.complete(id);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    _mirrorWriteChain = next.catchError((_) {});
    return completer.future;
  }

  Future<String?> _writeFirebaseUserMirror(
    User user, {
    String? emailOverride,
    String? displayNameOverride,
    String? authProviderOverride,
    String? passwordHash,
    String? localPasswordToVerify,
    bool throwOnError = false,
  }) async {
    final email = (emailOverride ?? user.email ?? '').trim().toLowerCase();
    if (email.isEmpty) return null;
    try {
      final existing = await LocalDatabase.instance.getUserByEmail(email);
      final existingId = (existing?['id'] as String?)?.trim();
      final existingFirebaseUid = (existing?['firebase_uid'] as String? ?? '')
          .trim();
      if (existing != null) {
        final linkedToDifferentUid =
            existingFirebaseUid.isNotEmpty && existingFirebaseUid != user.uid;
        final alreadyLinkedToSameUid =
            existingFirebaseUid == user.uid || existingId == user.uid;
        final passwordMatches =
            localPasswordToVerify != null &&
            LocalDatabase.verifyPasswordHash(
              localPasswordToVerify,
              existing['password_hash'] as String?,
            );
        if (linkedToDifferentUid ||
            (!alreadyLinkedToSameUid &&
                !user.emailVerified &&
                !passwordMatches)) {
          throw FirebaseAuthException(
            code: 'account-exists-with-different-credential',
            message:
                'An account with this email already exists on this device. '
                'Verify your email or sign in with the existing password first.',
          );
        }
      }
      final localUserId = existingId != null && existingId.isNotEmpty
          ? existingId
          : user.uid;
      final rawName = (displayNameOverride ?? user.displayName ?? '').trim();
      final existingName = (existing?['display_name'] as String? ?? '').trim();
      final resolvedName = rawName.isNotEmpty
          ? rawName
          : (existingName.isNotEmpty ? existingName : email.split('@').first);
      // Email/password accounts stay 'password' even for gmail.com.
      // Only use google/facebook when Firebase providerData says so.
      await LocalDatabase.instance.saveUser(
        id: localUserId,
        email: email,
        displayName: resolvedName,
        photoUrl: user.photoURL,
        role: 'user',
        authProvider: authProviderOverride ?? _firebaseProvider(user),
        passwordHash: passwordHash,
        firebaseUid: user.uid,
      );
      return localUserId;
    } on FirebaseAuthException {
      rethrow;
    } catch (_) {
      if (throwOnError) rethrow;
      return null;
    }
  }

  Future<void> _upsertToFirestore({
    required String uid,
    required String email,
    required String displayName,
    String? photoUrl,
    required String provider,
    String? role,
  }) async {
    try {
      final firestore = _firestore;
      if (firestore == null) return;
      final document = firestore.collection('users').doc(uid);
      final snapshot = await document.get();
      final cloudName = isCloudDisplayNameWithinLimit(displayName)
          ? displayName
          : null;
      await document.set({
        'email': email,
        'displayName': ?cloudName,
        'photoUrl': photoUrl,
        'provider': provider,
        'role': ?role,
        'lastLoginAt': FieldValue.serverTimestamp(),
        if (!snapshot.exists && role == null) ...{
          'role': 'user',
          'createdAt': FieldValue.serverTimestamp(),
        },
      }, SetOptions(merge: true));
    } catch (e) {
      // Firestore sync is best-effort only.
      debugPrint('[AuthService] Firestore sync skipped: $e');
    }
  }

  Future<void> _upsertUser(User user, {required String provider}) async {
    return _upsertToFirestore(
      uid: user.uid,
      email: user.email ?? '',
      displayName:
          user.displayName ?? user.email?.split('@').first ?? 'Music listener',
      photoUrl: user.photoURL,
      provider: provider,
    );
  }
}
