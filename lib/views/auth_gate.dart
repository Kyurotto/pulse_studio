import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../auth/auth_service.dart';
import '../auth/saved_credential_store.dart';
import '../data/local_database.dart';
import '../services/biometric_auth_service.dart';
import '../theme/app_theme.dart';
import 'forgot_password_dialog.dart';
import 'music_dashboard_view.dart';

typedef GoogleSignInAction =
    Future<void> Function({
      required bool persistSession,
      required Future<void>? cancellationSignal,
    });

class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Object?>(
      stream: AuthService.instance.authChanges,
      initialData: AuthService.instance.currentUser,
      builder: (context, snapshot) {
        if (!AuthService.instance.isInitialized &&
            AuthService.instance.currentUser == null) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        final user = snapshot.data ?? AuthService.instance.currentUser;
        if (user == null) {
          return const MusicDashboardView(guestMode: true);
        }
        return StreamBuilder<bool>(
          stream: AuthService.instance.lockChanges,
          initialData: AuthService.instance.isAppLocked,
          builder: (context, lockSnapshot) {
            final isLocked =
                lockSnapshot.data ?? AuthService.instance.isAppLocked;
            if (isLocked) {
              // Reopening a locked session returns to the "Welcome back"
              // sign-in view (saved account + fingerprint sign-in) with an
              // option to continue as Guest.
              return const AuthView(allowGuestContinue: true);
            }
            return const MusicDashboardView(guestMode: false);
          },
        );
      },
    );
  }
}

class BiometricLockView extends StatefulWidget {
  final Object user;
  const BiometricLockView({super.key, required this.user});

  @override
  State<BiometricLockView> createState() => _BiometricLockViewState();
}

class _BiometricLockViewState extends State<BiometricLockView> {
  bool _isBusy = false;
  String? _errorMessage;

  String get _displayName {
    final u = widget.user;
    if (u is LocalUser && u.displayName.trim().isNotEmpty) {
      return u.displayName.trim();
    }
    if (u is User && (u.displayName ?? '').trim().isNotEmpty) {
      return u.displayName!.trim();
    }
    final name = AuthService.instance.userDisplayName.trim();
    if (name.isNotEmpty && name.toLowerCase() != 'guest') {
      return name;
    }
    final email = _email;
    if (email.isNotEmpty && email.contains('@')) {
      return email.split('@').first;
    }
    return 'User';
  }

  String get _email {
    final u = widget.user;
    if (u is LocalUser) return u.email.trim();
    if (u is User) return (u.email ?? '').trim();
    return '';
  }

  Future<void> _unlock() async {
    if (_isBusy) return;
    setState(() {
      _isBusy = true;
      _errorMessage = null;
    });
    try {
      final success = await AuthService.instance.unlockWithBiometrics();
      if (!success && mounted) {
        setState(() {
          _errorMessage =
              'Biometric verification was not completed. Please try again or use your password.';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _errorMessage = 'Authentication failed. Please try again.';
        });
      }
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _usePassword() async {
    if (_isBusy) return;
    setState(() => _isBusy = true);
    try {
      await AuthService.instance.lockToPasswordSignIn();
    } catch (_) {
      // The session is still locked; let the user retry the cleanup.
      if (mounted) {
        setState(() {
          _errorMessage = 'Could not clear the session. Please try again.';
        });
      }
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isWindows =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
    final unlockButtonLabel = isWindows
        ? 'Unlock with Windows Hello'
        : 'Unlock with Biometrics';

    return Scaffold(
      backgroundColor: AppTheme.pageBackground(context, AppTheme.background),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              padding: const EdgeInsets.all(28),
              decoration: BoxDecoration(
                color: AppTheme.surface,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: AppTheme.border),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Icon(
                    Icons.lock_outline_rounded,
                    size: 52,
                    color: AppTheme.primary,
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Pulse Studio Locked',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                      color: AppTheme.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Welcome back, $_displayName',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.primary,
                    ),
                  ),
                  if (_email.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      _email,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: AppTheme.textSecondary,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  const Text(
                    'Verify your identity using device biometrics to unlock Pulse Studio.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 24),
                  if (_errorMessage != null) ...[
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.red.withAlpha(25),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.red.withAlpha(100)),
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.error_outline,
                            color: Colors.red,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _errorMessage!,
                              style: const TextStyle(
                                color: Colors.red,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  ElevatedButton.icon(
                    onPressed: _isBusy ? null : _unlock,
                    icon: const Icon(Icons.fingerprint_rounded, size: 22),
                    label: Text(unlockButtonLabel),
                  ),
                  const SizedBox(height: 12),
                  TextButton.icon(
                    onPressed: _isBusy ? null : _usePassword,
                    icon: const Icon(Icons.password_rounded, size: 18),
                    label: const Text('Use Password Instead'),
                    style: TextButton.styleFrom(
                      foregroundColor: AppTheme.textSecondary,
                    ),
                  ),
                  if (_isBusy)
                    const Padding(
                      padding: EdgeInsets.only(top: 12),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class AuthView extends StatefulWidget {
  /// Optional test seams. Production uses the app-wide singletons.
  final SavedCredentialStore? credentialStore;
  final BiometricAuthService? biometricService;
  final GoogleSignInAction? googleSignIn;
  final bool initialRegisterMode;
  final String? promptMessage;
  final bool popOnSuccess;
  final bool allowGuestContinue;

  const AuthView({
    super.key,
    this.credentialStore,
    this.biometricService,
    this.googleSignIn,
    this.initialRegisterMode = false,
    this.promptMessage,
    this.popOnSuccess = false,
    this.allowGuestContinue = false,
  });

  @override
  State<AuthView> createState() => _AuthViewState();
}

class _AuthViewState extends State<AuthView> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _passwordFocusNode = FocusNode();
  final _confirmPasswordController = TextEditingController();
  final _emailFieldKey = GlobalKey();
  final _emailFieldLink = LayerLink();
  final _savedAccountsMenu = OverlayPortalController();
  late final SavedCredentialStore _credentials;
  late final BiometricAuthService _biometrics;
  List<Map<String, Object?>> _rememberedAccounts = const [];
  Set<String> _fingerprintEmails = const {};
  Set<String> _savedPasswordEmails = const {};
  String? _selectedAccountEmail;
  double _savedAccountsMenuWidth = 320;
  bool _loadingSavedAccounts = true;
  bool _isRegistering = false;
  bool _isBusy = false;
  Completer<void>? _googleSignInCancellation;
  bool _obscurePassword = true;
  bool _obscureConfirmPassword = true;
  bool _rememberMe = true;

  /// Accounts whose tap can go straight to the device biometric prompt.
  /// Includes accounts with a saved password and local-only accounts that can
  /// be restored after verification, even if an older build never stored a
  /// password for them.
  bool _canUseFingerprintFor(String email) =>
      _fingerprintEmails.contains(email);

  /// Android uses google_sign_in, web uses Firebase popup auth, and Windows
  /// uses the system-browser OAuth flow.
  bool get _googleSignInAvailable =>
      kIsWeb ||
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.windows;

  @override
  void initState() {
    super.initState();
    _isRegistering = widget.initialRegisterMode;
    _credentials = widget.credentialStore ?? SavedCredentialStore.instance;
    _biometrics = widget.biometricService ?? BiometricAuthService.instance;
    _loadSavedAccounts();
  }

  /// Loads the accounts saved by "Remember me" and fills the most useful one.
  ///
  /// A one-shot email from the accounts drawer takes priority. Otherwise the
  /// most recently used saved account is selected automatically, so its saved
  /// password is autofilled and the fingerprint button is visible immediately.
  /// The panel still lets the user pick a different saved account.
  Future<void> _loadSavedAccounts({String? preferredEmail}) async {
    try {
      final accounts = await LocalDatabase.instance.getRememberedAccounts();

      var oneShotEmail = '';
      if (preferredEmail == null) {
        oneShotEmail =
            (await LocalDatabase.instance.getSetting(
              AuthService.authPrefillEmailKey,
            ))?.trim().toLowerCase() ??
            '';
        if (oneShotEmail.isNotEmpty) {
          await LocalDatabase.instance.removeSetting(
            AuthService.authPrefillEmailKey,
          );
        }
      }

      final passwordEmails = <String>{};
      final fingerprintEmails = <String>{};
      // Device biometrics is what gates the prompt, not a previously saved
      // toggle: an account remembered by an older build may have neither a
      // password nor the biometric flag yet, and the first tap should still be
      // able to set both up.
      final biometricsAvailable =
          _biometrics.isPlatformSupported &&
          await _biometrics.isBiometricEnrolled();
      for (final row in accounts) {
        final email = (row['email'] as String? ?? '').trim().toLowerCase();
        if (email.isEmpty) continue;
        try {
          final savedPassword = await _credentials.readPassword(email);
          if (savedPassword != null && savedPassword.isNotEmpty) {
            passwordEmails.add(email);
          }
        } catch (_) {}
        if (!biometricsAvailable) continue;
        if (passwordEmails.contains(email)) {
          fingerprintEmails.add(email);
          continue;
        }
        try {
          // Local-only accounts can be restored after the device verifies the
          // user, so existing remembered accounts work even when their
          // plaintext password was never stored by an older build.
          if (await AuthService.instance.canSignInLocallyWithBiometrics(
            email,
          )) {
            fingerprintEmails.add(email);
          }
        } catch (_) {}
      }

      if (!mounted) return;
      setState(() {
        _rememberedAccounts = accounts;
        _fingerprintEmails = fingerprintEmails;
        _savedPasswordEmails = passwordEmails;
        _loadingSavedAccounts = false;
      });

      String selected = '';
      if (preferredEmail != null && preferredEmail.trim().isNotEmpty) {
        selected = preferredEmail.trim().toLowerCase();
      } else if (oneShotEmail.isNotEmpty) {
        selected = oneShotEmail;
      }
      if (selected.isNotEmpty) {
        await _selectSavedAccount(selected);
      }
    } catch (error) {
      debugPrint('[AuthView] Could not load saved accounts: $error');
      if (mounted) setState(() => _loadingSavedAccounts = false);
    }
  }

  /// Fills the email field with a remembered account without ever exposing
  /// its saved password in the text field (preventing shoulder-surfing or
  /// revealing the password via the eye icon).
  Future<void> _selectSavedAccount(String email) async {
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty) return;

    _closeSavedAccountsMenu();

    if (!mounted) return;
    setState(() {
      _isRegistering = false;
      _selectedAccountEmail = cleanEmail;
      _emailController.text = cleanEmail;
      _emailController.selection = TextSelection.collapsed(
        offset: cleanEmail.length,
      );
      _passwordController.clear();
    });

    FocusManager.instance.primaryFocus?.unfocus();
  }

  /// Handles a tap on a saved account in the autofill dropdown.
  ///
  /// Fills only the email field (never exposing the saved password in the UI).
  /// When fingerprint / Windows Hello / browser WebAuthn is available, the
  /// biometric prompt opens immediately and a successful check signs in using
  /// the securely stored credential — no retyping needed.
  Future<void> _useSavedAccount(String email) async {
    if (_isBusy) return;
    final cleanEmail = email.trim().toLowerCase();
    await _selectSavedAccount(cleanEmail);
    if (!mounted) return;

    final hasSavedPassword =
        _savedPasswordEmails.contains(cleanEmail) ||
        (await _credentials.readPassword(cleanEmail))?.isNotEmpty == true;
    final canUseFingerprint =
        _canUseFingerprintFor(cleanEmail) ||
        ((hasSavedPassword ||
                await AuthService.instance.canSignInLocallyWithBiometrics(
                  cleanEmail,
                )) &&
            _biometrics.isPlatformSupported &&
            await _biometrics.isBiometricEnrolled());
    if (!canUseFingerprint) return;
    await _signInWithFingerprint(email: cleanEmail);
  }

  bool get _hasSavedAccountsToShow =>
      !_isRegistering &&
      !_loadingSavedAccounts &&
      _rememberedAccounts.isNotEmpty;

  /// Floats the saved-account menu directly under the email field, the same
  /// way a password manager autofill popup appears.
  void _openSavedAccountsMenu() {
    if (!_hasSavedAccountsToShow) return;
    final fieldBox =
        _emailFieldKey.currentContext?.findRenderObject() as RenderBox?;
    if (fieldBox != null && fieldBox.hasSize) {
      _savedAccountsMenuWidth = fieldBox.size.width;
    }
    if (!_savedAccountsMenu.isShowing) {
      _savedAccountsMenu.show();
      if (mounted) setState(() {});
    }
  }

  void _closeSavedAccountsMenu() {
    if (_savedAccountsMenu.isShowing) {
      _savedAccountsMenu.hide();
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    final cancellation = _googleSignInCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    _emailController.dispose();
    _passwordController.dispose();
    _passwordFocusNode.dispose();
    _confirmPasswordController.dispose();
    super.dispose();
  }

  void _toggleMode(bool isRegistering) {
    if (_isRegistering == isRegistering) return;
    _closeSavedAccountsMenu();
    final previousSelected = _selectedAccountEmail;
    setState(() {
      _isRegistering = isRegistering;
      _selectedAccountEmail = null;
      _formKey.currentState?.reset();
      _confirmPasswordController.clear();
    });
    if (!isRegistering && previousSelected != null) {
      _selectSavedAccount(previousSelected);
    }
  }

  Future<void> _submit() async {
    _closeSavedAccountsMenu();
    if (!_formKey.currentState!.validate()) return;
    if (_isRegistering &&
        _passwordController.text != _confirmPasswordController.text) {
      _showError('Passwords do not match.');
      return;
    }
    setState(() => _isBusy = true);
    try {
      final email = _emailController.text.trim().toLowerCase();
      final password = _passwordController.text;
      if (_isRegistering) {
        // Works online + offline: AuthService falls back to local SQLite
        // when Firebase is unreachable (no Wi-Fi/data), so the same
        // button creates the account either way.
        await AuthService.instance.register(
          email: email,
          password: password,
          persistSession: _rememberMe,
        );
      } else {
        await AuthService.instance.signInWithEmail(
          email: email,
          password: password,
          persistSession: _rememberMe,
        );
      }
      // Save the account + password first so a platform autofill hiccup can
      // never leave a successful sign-in without its remembered credentials.
      await _rememberSignedInAccount(email: email, password: password);

      // Tell the browser / OS the autofill context is complete so Chrome,
      // Edge, Safari, etc. offer to SAVE the email+password into their
      // built-in password manager. Next visit the browser autofills BOTH
      // fields automatically.
      try {
        TextInput.finishAutofillContext(shouldSave: true);
      } catch (_) {}
      if (widget.popOnSuccess && mounted) {
        Navigator.of(context).pop(true);
      }
    } on FirebaseAuthException catch (error) {
      _showError(_friendlyError(error));
    } catch (error) {
      _showError(error.toString());
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _signInWithGoogle() async {
    if (_isBusy) return;
    _closeSavedAccountsMenu();
    final canCancel =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
    final cancellation = Completer<void>();
    setState(() {
      _isBusy = true;
      _googleSignInCancellation = canCancel ? cancellation : null;
    });
    try {
      final signIn =
          widget.googleSignIn ?? AuthService.instance.signInWithGoogle;
      await signIn(
        persistSession: _rememberMe,
        cancellationSignal: canCancel ? cancellation.future : null,
      );
      // Google accounts have no app password, but they still belong in the
      // device's saved-account list so they can be restored with fingerprint /
      // Windows Hello after signing out. This also honors "Remember me".
      final email = AuthService.instance.userEmail.trim().toLowerCase();
      if (email.isNotEmpty) {
        await _rememberSignedInAccount(email: email);
      }
      if (widget.popOnSuccess && mounted) {
        Navigator.of(context).pop(true);
      }
    } on FirebaseAuthException catch (error) {
      if (!_isGoogleSignInCancellation(error.code)) {
        debugPrint(
          '[AuthView] Google sign-in failed: ${error.code} ${error.message ?? ''}',
        );
        _showError(_friendlyError(error, google: true));
      }
    } catch (error) {
      _showError(error.toString());
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
          _googleSignInCancellation = null;
        });
      }
    }
  }

  bool _isGoogleSignInCancellation(String code) => const {
    'sign-in-cancelled',
    'login-cancelled',
    'popup-closed-by-user',
    'cancelled-popup-request',
  }.contains(code);

  void _cancelGoogleSignIn() {
    final cancellation = _googleSignInCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  /// Keeps the "Remember me" contract:
  /// - checked: save the account, store the password in encrypted storage,
  ///   and enable fingerprint login for it when the device has biometrics.
  /// - unchecked: forget the account and delete its saved password.
  ///
  /// The SQLite session row is always kept for the current run because it is
  /// also the clock for claimAnonymousPlaylists; persistence is decided at the
  /// next startup from [LocalDatabase.setPersistSession].
  Future<void> _rememberSignedInAccount({
    required String email,
    String? password,
  }) async {
    await LocalDatabase.instance.setPersistSession(_rememberMe);
    final cleanEmail = email.trim().toLowerCase();
    if (!_rememberMe) {
      // Credential deletion can fail; only drop the remembered account
      // once its saved password is gone so a retry is possible.
      await _credentials.deletePassword(cleanEmail);
      await LocalDatabase.instance.removeRememberedAccount(cleanEmail);
      if (mounted) {
        setState(() {
          _rememberedAccounts = _rememberedAccounts
              .where(
                (account) =>
                    (account['email'] as String?)?.trim().toLowerCase() !=
                    cleanEmail,
              )
              .toList();
          _fingerprintEmails = _fingerprintEmails
              .where((accountEmail) => accountEmail != cleanEmail)
              .toSet();
          _savedPasswordEmails = _savedPasswordEmails
              .where((accountEmail) => accountEmail != cleanEmail)
              .toSet();
          if (_selectedAccountEmail == cleanEmail) {
            _selectedAccountEmail = null;
          }
        });
      }
      final accountId = AuthService.instance.currentUserId;
      if (accountId.isNotEmpty &&
          await _biometrics.isBiometricUnlockEnabled(accountId)) {
        await _biometrics.disableBiometricUnlock();
      }
      return;
    }

    final displayName = AuthService.instance.userDisplayName.trim().isNotEmpty
        ? AuthService.instance.userDisplayName.trim()
        : cleanEmail.split('@').first;
    await LocalDatabase.instance.saveRememberedAccount(
      email: cleanEmail,
      displayName: displayName,
    );
    if (mounted) {
      setState(() {
        _rememberedAccounts = [
          {
            'email': cleanEmail,
            'display_name': displayName,
            'saved_at': DateTime.now().millisecondsSinceEpoch,
          },
          ..._rememberedAccounts.where(
            (account) => account['email'] != cleanEmail,
          ),
        ];
      });
    }

    // Google accounts have no plaintext app password to store; biometrics
    // restores them from SQLite instead of a saved credential.
    if (password != null && password.isNotEmpty) {
      await _credentials.savePassword(cleanEmail, password);
      if (mounted) {
        setState(() {
          _savedPasswordEmails = {..._savedPasswordEmails, cleanEmail};
        });
      }
    }

    final accountId = AuthService.instance.currentUserId;
    if (accountId.isEmpty || !_biometrics.isPlatformSupported) return;
    if (!await _biometrics.isBiometricEnrolled()) return;
    try {
      await _biometrics.enableBiometricUnlock(accountId);
    } catch (error) {
      debugPrint('[AuthView] Could not enable biometric unlock: $error');
      return;
    }
    if (!mounted) return;
    setState(() {
      _fingerprintEmails = {..._fingerprintEmails, cleanEmail};
      _selectedAccountEmail = cleanEmail;
    });
  }

  /// Verifies the device fingerprint, then signs in with the password saved
  /// for [email] in the platform keystore.
  ///
  /// Local-only accounts remembered before encrypted password storage existed
  /// have no saved password; those are restored directly from SQLite after the
  /// biometric check, and biometric login is enabled for the next tap.
  Future<void> _signInWithFingerprint({String? email}) async {
    if (_isBusy) return;
    final cleanEmail = (email ?? _selectedAccountEmail ?? _emailController.text)
        .trim()
        .toLowerCase();
    if (cleanEmail.isEmpty) {
      _showError('Choose a saved account first.');
      return;
    }

    setState(() => _isBusy = true);
    try {
      final local = await LocalDatabase.instance.getUserByEmail(cleanEmail);
      final accountId = (local?['id'] as String?) ?? '';
      final password =
          (await _credentials.readPassword(cleanEmail)) ??
          (_passwordController.text.isNotEmpty
              ? _passwordController.text
              : null);
      final hasSavedPassword = password != null && password.isNotEmpty;
      final canRestoreLocally = await AuthService.instance
          .canSignInLocallyWithBiometrics(cleanEmail);
      final biometricsAvailable =
          _biometrics.isPlatformSupported &&
          await _biometrics.isBiometricEnrolled();

      if (!biometricsAvailable) {
        _showError(
          'Biometric sign-in is not set up on this device. '
          'Add a fingerprint or Windows Hello in device settings.',
        );
        return;
      }
      if (!hasSavedPassword && !canRestoreLocally) {
        _showError(
          'No saved password for $cleanEmail. '
          'Sign in with your password once to enable fingerprint login.',
        );
        return;
      }

      final outcome = await _biometrics.authenticateForUnlockDetailed(
        customReason: 'Sign in to Pulse Studio',
        accountEmail: cleanEmail,
      );
      if (!outcome.succeeded) {
        _showError(outcome.userMessage);
        // Put the cursor back on the password field so the fallback is one
        // step away instead of leaving the user stuck at the prompt.
        if (mounted) _passwordFocusNode.requestFocus();
        return;
      }

      if (hasSavedPassword) {
        await AuthService.instance.signInWithSavedPassword(
          email: cleanEmail,
          password: password,
        );
      } else {
        await AuthService.instance.signInWithLocalBiometrics(cleanEmail);
      }

      // Mark this account as fingerprint-ready so the next tap signs in
      // immediately, even though no plaintext password could be saved.
      if (accountId.isNotEmpty) {
        await _biometrics.enableBiometricUnlock(accountId);
        if (mounted) {
          setState(() {
            _fingerprintEmails = {..._fingerprintEmails, cleanEmail};
          });
        }
      }
      try {
        TextInput.finishAutofillContext(shouldSave: true);
      } catch (_) {}
      if (widget.popOnSuccess && mounted) {
        Navigator.of(context).pop(true);
      }
    } on FirebaseAuthException catch (error) {
      _showError(_friendlyError(error));
    } catch (error) {
      debugPrint('[AuthView] Fingerprint sign-in failed: $error');
      _showError('Fingerprint sign-in failed. Please use your password.');
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  void _openForgotPassword() {
    _closeSavedAccountsMenu();
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => ForgotPasswordDialog(
        initialEmail: _emailController.text.trim(),
        onPasswordResetSuccess: (email) {
          if (!mounted) return;
          setState(() {
            _isRegistering = false;
            _confirmPasswordController.clear();
          });
          // The dialog already saved the account and the new password in
          // encrypted storage. Reloading fills the form with both.
          _loadSavedAccounts(preferredEmail: email);
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(
              content: Text(
                'Password reset successfully! Please sign in with your new password.',
              ),
            ),
          );
        },
      ),
    );
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(message)));
  }

  String _friendlyError(FirebaseAuthException error, {bool google = false}) {
    switch (error.code) {
      case 'email-already-in-use':
        return 'An account already uses that email address.';
      case 'account-exists-with-different-credential':
      case 'credential-already-in-use':
        return error.message ??
            'An account already exists with this email address using a different sign-in method. Sign in with your email and password first.';
      case 'google-sign-in-failed':
        return error.message ?? 'Google sign-in failed. Please try again.';
      case 'invalid-credential':
        if (google) {
          return 'Google sign-in was rejected by Firebase. Re-enter the Web '
              'client ID and secret in Firebase Authentication → Google → '
              'Web SDK configuration, then try again.';
        }
        return 'Incorrect email address or password.';
      case 'wrong-password':
      case 'user-not-found':
        return 'Incorrect email address or password.';
      case 'weak-password':
        return 'Use a password with at least 6 characters.';
      case 'invalid-email':
        return 'Enter a valid email address.';
      case 'login-cancelled':
      case 'popup-closed-by-user':
      case 'cancelled-popup-request':
        return 'Sign-in was cancelled.';
      case 'operation-not-allowed':
        return 'This sign-in method is not enabled. Enable it in Firebase Authentication and try again.';
      case 'network-request-failed':
        return 'No internet connection. Please check your connection and try again — your account is saved on this device and works offline.';
      case 'app-not-authorized':
      case 'unauthorized-domain':
        return 'This app or domain is not authorized for Google Sign-In. Check the SHA-1 and OAuth client in Firebase.';
      case 'configuration-not-found':
        return error.message ??
            'Authentication failed. Please verify your credentials and try again.';
      default:
        final msg = (error.message ?? '').toLowerCase();
        if (msg.contains('network') ||
            msg.contains('socket') ||
            msg.contains('offline') ||
            msg.contains('unreachable')) {
          return 'No internet connection. Please check your connection and try again — your account is saved on this device and works offline.';
        }
        return error.message ?? 'Authentication failed. Please try again.';
    }
  }

  /// Full-screen barrier plus the floating card anchored under the email
  /// field. Tapping anywhere outside the card dismisses it.
  Widget _buildSavedAccountsOverlay(BuildContext context) {
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _closeSavedAccountsMenu,
          ),
        ),
        Positioned(
          left: 0,
          top: 0,
          child: CompositedTransformFollower(
            link: _emailFieldLink,
            showWhenUnlinked: false,
            targetAnchor: Alignment.bottomLeft,
            followerAnchor: Alignment.topLeft,
            offset: const Offset(0, 6),
            child: SizedBox(
              width: _savedAccountsMenuWidth,
              child: _buildSavedAccountsCard(context),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSavedAccountsCard(BuildContext context) {
    final isDark = AppTheme.isDark(context);
    final border = AppTheme.borderActiveOf(context);
    final textMuted = AppTheme.textMutedOf(context);

    return Material(
      color: AppTheme.cardSurfaceOf(context),
      elevation: 12,
      shadowColor: Colors.black.withAlpha(isDark ? 170 : 45),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 280),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _closeSavedAccountsMenu,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 11, 12, 9),
                child: Row(
                  children: [
                    Icon(
                      Icons.manage_accounts_outlined,
                      size: 16,
                      color: textMuted,
                    ),
                    const SizedBox(width: 7),
                    Text(
                      'Saved accounts',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.7,
                        color: textMuted,
                      ),
                    ),
                    const Spacer(),
                    Icon(
                      Icons.keyboard_arrow_up_rounded,
                      size: 18,
                      color: textMuted,
                    ),
                  ],
                ),
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (
                      var index = 0;
                      index < _rememberedAccounts.length;
                      index++
                    ) ...[
                      if (index > 0)
                        Divider(
                          height: 1,
                          indent: 58,
                          endIndent: 12,
                          color: AppTheme.borderOf(context),
                        ),
                      _buildSavedAccountMenuItem(
                        context,
                        _rememberedAccounts[index],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSavedAccountMenuItem(
    BuildContext context,
    Map<String, Object?> account,
  ) {
    final email = (account['email'] as String? ?? '').trim();
    final name = (account['display_name'] as String? ?? '').trim();
    final displayName = name.isEmpty ? email.split('@').first : name;
    final cleanEmail = email.toLowerCase();
    final isSelected = _selectedAccountEmail == cleanEmail;
    final hasSavedPassword = _savedPasswordEmails.contains(cleanEmail);
    final canUseFingerprint = _canUseFingerprintFor(cleanEmail);
    final showMaskedPassword = hasSavedPassword || canUseFingerprint;
    final primary = AppTheme.primaryOf(context);
    final textPrimary = AppTheme.textPrimaryOf(context);
    final textSecondary = AppTheme.textSecondaryOf(context);
    final textMuted = AppTheme.textMutedOf(context);

    return Semantics(
      button: true,
      label: canUseFingerprint
          ? 'Use saved account $email and sign in with fingerprint'
          : 'Use saved account $email',
      child: Material(
        color: isSelected ? primary.withAlpha(14) : Colors.transparent,
        child: InkWell(
          onTap: _isBusy ? null : () => _useSavedAccount(email),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 16,
                  backgroundColor: primary.withAlpha(26),
                  child: Text(
                    _initialsFor(displayName, email),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: primary,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        email,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Icon(
                            showMaskedPassword
                                ? Icons.lock_outline_rounded
                                : Icons.lock_open_rounded,
                            size: 11,
                            color: textMuted,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              showMaskedPassword
                                  ? '********'
                                  : 'Password not saved',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                letterSpacing: showMaskedPassword ? 1.6 : 0,
                                color: textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (isSelected)
                  Icon(Icons.check_circle_rounded, size: 20, color: primary)
                else
                  const SizedBox(width: 20),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _initialsFor(String name, String email) {
    final source = name.trim().isNotEmpty
        ? name.trim()
        : email.split('@').first;
    final parts = source
        .split(RegExp(r'\s+'))
        .where((part) => part.isNotEmpty)
        .toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) {
      final value = parts.first;
      return value.substring(0, value.length >= 2 ? 2 : 1).toUpperCase();
    }
    return '${parts.first[0]}${parts.last[0]}'.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppTheme.pageBackground(context, AppTheme.background),
      appBar: widget.popOnSuccess
          ? AppBar(
              backgroundColor: Colors.transparent,
              elevation: 0,
              leading: IconButton(
                tooltip: 'Back to Guest Dashboard',
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => Navigator.of(context).pop(false),
              ),
            )
          : null,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              padding: const EdgeInsets.all(28),
              decoration: BoxDecoration(
                color: AppTheme.surface,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: AppTheme.border),
              ),
              // AutofillGroup lets the browser / OS password manager treat the
              // email + password as one credential, so picking an account
              // fills BOTH fields. Without it, only the email gets filled
              // and the password stays blank (the bug in the screenshot).
              child: AutofillGroup(
                child: Form(
                  key: _formKey,
                  // Each field opts into onUserInteraction individually. If the
                  // whole Form validated on interaction, programmatically
                  // selecting a saved account would immediately flag the
                  // still-empty password field before the user touches it.
                  autovalidateMode: AutovalidateMode.disabled,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Icon(
                        Icons.graphic_eq_rounded,
                        size: 52,
                        color: AppTheme.primary,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        _isRegistering ? 'Create account' : 'Welcome back',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 26,
                          fontWeight: FontWeight.bold,
                          color: AppTheme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _isRegistering
                            ? 'Enter your email and choose a password to get started.'
                            : 'Sign in to continue to Pulse Studio.',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: AppTheme.textSecondary),
                      ),
                      if (widget.promptMessage != null &&
                          widget.promptMessage!.trim().isNotEmpty) ...[
                        const SizedBox(height: 14),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: AppTheme.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: AppTheme.primary.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.lock_outline_rounded,
                                size: 18,
                                color: AppTheme.primary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  widget.promptMessage!,
                                  style: const TextStyle(
                                    fontSize: 12.5,
                                    color: AppTheme.textPrimary,
                                    height: 1.35,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 18),

                      OverlayPortal(
                        controller: _savedAccountsMenu,
                        overlayChildBuilder: _buildSavedAccountsOverlay,
                        child: CompositedTransformTarget(
                          link: _emailFieldLink,
                          child: TextFormField(
                            key: _emailFieldKey,
                            controller: _emailController,
                            autovalidateMode:
                                AutovalidateMode.onUserInteraction,
                            keyboardType: TextInputType.emailAddress,
                            textInputAction: TextInputAction.next,
                            // Tapping the field (or its floating label) opens
                            // the saved-account autofill popup, like a password
                            // manager dropdown.
                            onTap: _openSavedAccountsMenu,
                            onChanged: (value) {
                              _closeSavedAccountsMenu();
                              final clean = value.trim().toLowerCase();
                              if (_selectedAccountEmail != null &&
                                  clean != _selectedAccountEmail) {
                                setState(() {
                                  _selectedAccountEmail = null;
                                });
                              }
                            },
                            // Only hint during registration so browsers do not
                            // auto-fill saved credentials on app reopen.
                            autofillHints: _isRegistering
                                ? const [AutofillHints.email]
                                : null,
                            enableSuggestions: _isRegistering,
                            autocorrect: false,
                            decoration: InputDecoration(
                              labelText: 'Email address',
                              hintText: 'name@example.com',
                              prefixIcon: const Icon(
                                Icons.email_outlined,
                                size: 20,
                              ),
                            ),
                            validator: (value) {
                              final v = value?.trim() ?? '';
                              if (v.isEmpty) return 'Enter an email address.';
                              if (!v.contains('@') || !v.contains('.')) {
                                return 'Enter a valid email address.';
                              }
                              return null;
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      TextFormField(
                        controller: _passwordController,
                        focusNode: _passwordFocusNode,
                        autovalidateMode: AutovalidateMode.onUserInteraction,
                        obscureText: _obscurePassword,
                        // Only hint during registration so browsers do not
                        // auto-fill saved passwords on app reopen.
                        autofillHints: _isRegistering
                            ? const [AutofillHints.newPassword]
                            : null,
                        enableSuggestions: false,
                        autocorrect: false,
                        textInputAction: _isRegistering
                            ? TextInputAction.next
                            : TextInputAction.done,
                        onFieldSubmitted: _isRegistering
                            ? null
                            : (_) => _submit(),
                        decoration: InputDecoration(
                          labelText: 'Password',
                          prefixIcon: const Icon(Icons.lock_outline, size: 20),
                          suffixIcon: IconButton(
                            icon: Icon(
                              _obscurePassword
                                  ? Icons.visibility_off_outlined
                                  : Icons.visibility_outlined,
                              size: 20,
                              color: AppTheme.textSecondary,
                            ),
                            onPressed: () => setState(
                              () => _obscurePassword = !_obscurePassword,
                            ),
                          ),
                        ),
                        validator: (value) => value != null && value.length >= 6
                            ? null
                            : 'Use at least 6 characters.',
                      ),
                      if (_isRegistering) ...[
                        const SizedBox(height: 14),
                        TextFormField(
                          controller: _confirmPasswordController,
                          autovalidateMode: AutovalidateMode.onUserInteraction,
                          obscureText: _obscureConfirmPassword,
                          autofillHints: const [AutofillHints.newPassword],
                          enableSuggestions: false,
                          autocorrect: false,
                          textInputAction: TextInputAction.done,
                          onFieldSubmitted: (_) => _submit(),
                          decoration: InputDecoration(
                            labelText: 'Confirm password',
                            prefixIcon: const Icon(
                              Icons.lock_reset_outlined,
                              size: 20,
                            ),
                            suffixIcon: IconButton(
                              icon: Icon(
                                _obscureConfirmPassword
                                    ? Icons.visibility_off_outlined
                                    : Icons.visibility_outlined,
                                size: 20,
                                color: AppTheme.textSecondary,
                              ),
                              onPressed: () => setState(
                                () => _obscureConfirmPassword =
                                    !_obscureConfirmPassword,
                              ),
                            ),
                          ),
                          validator: (value) {
                            if (!_isRegistering) return null;
                            if (value == null || value.isEmpty) {
                              return 'Please confirm your password.';
                            }
                            if (value != _passwordController.text) {
                              return 'Passwords do not match.';
                            }
                            return null;
                          },
                        ),
                      ],
                      const SizedBox(height: 12),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                height: 24,
                                width: 24,
                                child: Checkbox(
                                  value: _rememberMe,
                                  activeColor: AppTheme.primary,
                                  onChanged: _isBusy
                                      ? null
                                      : (v) => setState(
                                          () => _rememberMe = v ?? true,
                                        ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              GestureDetector(
                                onTap: _isBusy
                                    ? null
                                    : () => setState(
                                        () => _rememberMe = !_rememberMe,
                                      ),
                                child: const Text(
                                  'Remember me',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: AppTheme.textPrimary,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (!_isRegistering)
                            Flexible(
                              child: TextButton(
                                onPressed: _isBusy ? null : _openForgotPassword,
                                style: TextButton.styleFrom(
                                  padding: EdgeInsets.zero,
                                  minimumSize: Size.zero,
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                ),
                                child: const Text(
                                  'Forgot password?',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: AppTheme.textSecondary,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      ElevatedButton(
                        onPressed: _isBusy ? null : _submit,
                        child: Text(
                          _isRegistering ? 'Create account' : 'Sign in',
                        ),
                      ),
                      if (_isBusy) ...[
                        const Padding(
                          padding: EdgeInsets.only(top: 8),
                          child: Center(child: CircularProgressIndicator()),
                        ),
                        if (_googleSignInCancellation != null)
                          TextButton(
                            onPressed: _cancelGoogleSignIn,
                            child: const Text('Cancel'),
                          ),
                      ],
                      if (_googleSignInAvailable) ...[
                        const SizedBox(height: 16),
                        const Row(
                          children: [
                            Expanded(child: Divider(color: AppTheme.border)),
                            Padding(
                              padding: EdgeInsets.symmetric(horizontal: 10),
                              child: Text(
                                'or',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: AppTheme.textSecondary,
                                ),
                              ),
                            ),
                            Expanded(child: Divider(color: AppTheme.border)),
                          ],
                        ),
                        const SizedBox(height: 16),
                        OutlinedButton.icon(
                          onPressed: _isBusy ? null : _signInWithGoogle,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppTheme.textPrimary,
                            side: const BorderSide(color: AppTheme.border),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 14,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                          icon: Container(
                            width: 20,
                            height: 20,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text(
                              'G',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF4285F4),
                              ),
                            ),
                          ),
                          label: const Text('Continue with Google'),
                        ),
                      ],
                      const SizedBox(height: 16),
                      Wrap(
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            _isRegistering
                                ? 'Already have an account? '
                                : "Don't have an account? ",
                            style: const TextStyle(
                              fontSize: 13,
                              color: AppTheme.textSecondary,
                            ),
                          ),
                          TextButton(
                            onPressed: _isBusy
                                ? null
                                : () => _toggleMode(!_isRegistering),
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: Text(
                              _isRegistering ? 'Sign in' : 'Create account',
                              style: const TextStyle(
                                color: AppTheme.primary,
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (widget.allowGuestContinue) ...[
                        const SizedBox(height: 12),
                        TextButton(
                          onPressed: _isBusy
                              ? null
                              : () async {
                                  await AuthService.instance.signOut();
                                },
                          child: const Text(
                            'Continue as Guest',
                            style: TextStyle(
                              color: AppTheme.textSecondary,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 24),
                      Text.rich(
                        TextSpan(
                          text: 'By continuing, you agree to Pulse Studio\'s ',
                          children: [
                            TextSpan(
                              text: 'Terms of Service',
                              style: const TextStyle(
                                color: AppTheme.primary,
                                decoration: TextDecoration.underline,
                              ),
                            ),
                            const TextSpan(text: ' and '),
                            TextSpan(
                              text: 'Privacy Policy',
                              style: const TextStyle(
                                color: AppTheme.primary,
                                decoration: TextDecoration.underline,
                              ),
                            ),
                            const TextSpan(text: '.'),
                          ],
                        ),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.textSecondary,
                          height: 1.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
