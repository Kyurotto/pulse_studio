import 'package:material_ui/material_ui.dart';
import '../theme/app_theme.dart';
import '../views/auth_gate.dart';
import 'auth_service.dart';

/// Opens [AuthView] as a modal route from Guest Mode and returns `true` if
/// authentication succeeded.
Future<bool> openAuthFlow(
  BuildContext context, {
  bool register = false,
  String? promptMessage,
}) async {
  final result = await Navigator.of(context).push<bool>(
    MaterialPageRoute<bool>(
      builder: (_) => AuthView(
        initialRegisterMode: register,
        promptMessage: promptMessage,
        popOnSuccess: true,
      ),
    ),
  );
  return result == true || AuthService.instance.isAuthenticated;
}

/// Ensures the user is authenticated before accessing a protected personal
/// feature (e.g. Music Library, Create Playlist, Save Music, Spotify Linking,
/// or Account Settings).
///
/// Returns `true` immediately when [guestMode] is `false` or when
/// [AuthService.instance.isAuthenticated] is `true`. Otherwise prompts the
/// guest with Login / Register options and returns `true` only after they
/// authenticate so the caller can continue to the intended destination.
Future<bool> requireAuthentication(
  BuildContext context, {
  required String featureName,
  String? description,
  bool guestMode = true,
}) async {
  if (!guestMode || AuthService.instance.isAuthenticated) {
    return true;
  }

  final message =
      description ??
      'Sign in or create an account to access $featureName and sync your personal music experience.';

  final action = await showDialog<String>(
    context: context,
    builder: (dialogContext) {
      return AlertDialog(
        backgroundColor: AppTheme.surfaceOf(dialogContext),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: AppTheme.borderOf(dialogContext)),
        ),
        title: Row(
          children: [
            Icon(
              Icons.lock_outline_rounded,
              color: AppTheme.primaryOf(dialogContext),
              size: 22,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Sign in required',
                style: TextStyle(
                  color: AppTheme.textPrimaryOf(dialogContext),
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          message,
          style: TextStyle(
            color: AppTheme.textSecondaryOf(dialogContext),
            fontSize: 13.5,
            height: 1.4,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('cancel'),
            child: Text(
              'Stay as Guest',
              style: TextStyle(color: AppTheme.textMutedOf(dialogContext)),
            ),
          ),
          OutlinedButton(
            onPressed: () => Navigator.of(dialogContext).pop('register'),
            style: OutlinedButton.styleFrom(
              foregroundColor: AppTheme.textPrimaryOf(dialogContext),
              side: BorderSide(color: AppTheme.borderOf(dialogContext)),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: const Text('Register'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(dialogContext).pop('login'),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.primaryOf(dialogContext),
              foregroundColor: AppTheme.isDark(dialogContext)
                  ? Colors.black
                  : Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: const Text('Login'),
          ),
        ],
      );
    },
  );

  if (!context.mounted) return false;
  if (action == 'login') {
    return openAuthFlow(
      context,
      register: false,
      promptMessage: 'Sign in to access $featureName.',
    );
  }
  if (action == 'register') {
    return openAuthFlow(
      context,
      register: true,
      promptMessage: 'Create an account to access $featureName.',
    );
  }
  return false;
}
