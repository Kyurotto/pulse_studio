import 'package:material_ui/material_ui.dart';

import '../auth/auth_service.dart';
import '../data/local_database.dart';
import '../models/listening_history.dart';
import '../models/song_model.dart';
import '../services/custom_background_service.dart';
import '../theme/app_theme.dart';
import '../widgets/profile_activity_sections.dart';
import '../widgets/profile_library_section.dart';

/// Full-screen account overview reached from the left drawer.
class ProfileView extends StatefulWidget {
  const ProfileView({super.key, this.libraryPlaylists = const []});

  final List<MusicPlaylist> libraryPlaylists;

  static Route<void> route() {
    return MaterialPageRoute<void>(builder: (_) => const ProfileView());
  }

  @override
  State<ProfileView> createState() => _ProfileViewState();
}

class _ProfileViewState extends State<ProfileView> {
  String _activityUserId = '';
  late Future<_ProfileActivity> _activityFuture;

  @override
  void initState() {
    super.initState();
    _activityUserId = AuthService.instance.currentUserId;
    _activityFuture = _loadActivity(_activityUserId);
  }

  Future<_ProfileActivity> _loadActivity(String userId) async {
    if (userId.isEmpty) return _ProfileActivity.empty;
    final stats = LocalDatabase.instance.getListeningStats(userId: userId);
    final recents = LocalDatabase.instance.getRecentListening(
      userId: userId,
      limit: 50,
    );
    return _ProfileActivity(await stats, await recents);
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Object?>(
      stream: AuthService.instance.authChanges,
      initialData: AuthService.instance.currentUser,
      builder: (context, _) {
        final userId = AuthService.instance.currentUserId;
        if (userId != _activityUserId) {
          _activityUserId = userId;
          _activityFuture = _loadActivity(userId);
        }

        return FutureBuilder<_ProfileActivity>(
          future: _activityFuture,
          builder: (context, snapshot) {
            final activity = snapshot.data ?? _ProfileActivity.empty;
            final isLoading =
                snapshot.connectionState == ConnectionState.waiting &&
                !snapshot.hasData;
            return _buildProfile(
              context,
              displayName: AuthService.instance.userDisplayName,
              initials: AuthService.instance.userInitials,
              activity: activity,
              library: widget.libraryPlaylists
                  .map(ProfileLibraryPlaylist.fromMusicPlaylist)
                  .where((playlist) => playlist.title.isNotEmpty)
                  .toList(growable: false),
              isLoading: isLoading,
              hasError: snapshot.hasError,
            );
          },
        );
      },
    );
  }

  Widget _buildProfile(
    BuildContext context, {
    required String displayName,
    required String initials,
    required _ProfileActivity activity,
    required List<ProfileLibraryPlaylist> library,
    required bool isLoading,
    required bool hasError,
  }) {
    return Scaffold(
      backgroundColor: AppTheme.pageBackgroundOf(context),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final isWide = constraints.maxWidth >= 760;
          return CustomScrollView(
            slivers: [
              SliverAppBar(
                pinned: true,
                automaticallyImplyLeading: false,
                backgroundColor: AppTheme.pageBackgroundOf(context),
                surfaceTintColor: Colors.transparent,
                elevation: 0,
                scrolledUnderElevation: 0,
                leadingWidth: isWide ? 72 : 54,
                leading: Padding(
                  padding: EdgeInsets.only(left: isWide ? 24 : 6),
                  child: IconButton(
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(
                      Icons.arrow_back_rounded,
                      color: AppTheme.textPrimaryOf(context),
                      size: 30,
                    ),
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: _ProfileHero(
                  displayName: displayName,
                  initials: initials,
                  isWide: isWide,
                ),
              ),
              SliverToBoxAdapter(
                child: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1120),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        isWide ? 32 : 18,
                        24,
                        isWide ? 32 : 18,
                        32,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ProfileLibrarySection(playlists: library),
                          const SizedBox(height: 30),
                          ProfileActivitySections(
                            stats: activity.stats,
                            recentEntries: activity.recentEntries,
                            isLoading: isLoading,
                            hasError: hasError,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _ProfileActivity {
  const _ProfileActivity(this.stats, this.recentEntries);

  static const empty = _ProfileActivity(
    ListeningStats.empty,
    <ListeningHistoryEntry>[],
  );

  final ListeningStats stats;
  final List<ListeningHistoryEntry> recentEntries;
}

class _ProfileHero extends StatelessWidget {
  const _ProfileHero({
    required this.displayName,
    required this.initials,
    required this.isWide,
  });

  final String displayName;
  final String initials;
  final bool isWide;

  @override
  Widget build(BuildContext context) {
    final avatarSize = isWide ? 160.0 : 108.0;
    return ValueListenableBuilder<Object?>(
      valueListenable: CustomBackgroundService.instance.imageBytesNotifier,
      builder: (context, bgBytes, _) {
        final hasBackground = bgBytes != null;
        final primaryTextColor =
            hasBackground ? AppTheme.textPrimaryOf(context) : Colors.white;
        final secondaryTextColor =
            hasBackground ? AppTheme.textSecondaryOf(context) : Colors.white70;

        return Container(
          decoration: hasBackground
              ? null
              : BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [0, 0.62, 1],
                    colors: [
                      AppTheme.primaryOf(context).withValues(
                        alpha: AppTheme.isDark(context) ? 0.34 : 0.18,
                      ),
                      AppTheme.accentSoftOf(context),
                      AppTheme.backgroundOf(context),
                    ],
                  ),
                ),
          child: SafeArea(
            top: false,
            bottom: false,
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1184),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    isWide ? 32 : 18,
                    8,
                    isWide ? 32 : 18,
                    28,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          CircleAvatar(
                            radius: avatarSize / 2,
                            backgroundColor: AppTheme.primaryOf(context),
                            foregroundColor: AppTheme.onPrimaryOf(context),
                            child: Text(
                              initials,
                              style: TextStyle(
                                fontSize: avatarSize * 0.48,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ),
                          SizedBox(width: isWide ? 28 : 18),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (!isWide)
                                  Text(
                                    'PROFILE',
                                    style: TextStyle(
                                      color: secondaryTextColor,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: 1.1,
                                    ),
                                  ),
                                Text(
                                  displayName,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: primaryTextColor,
                                    fontSize: isWide ? 40 : 28,
                                    fontWeight: FontWeight.w800,
                                    height: 1.05,
                                    letterSpacing: -0.8,
                                  ),
                                ),
                                if (isWide) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    'Your music profile',
                                    style: TextStyle(
                                      color: secondaryTextColor,
                                      fontSize: 14,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
