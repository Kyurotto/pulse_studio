import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../auth/auth_service.dart';
import '../controllers/music_player_controller.dart';
import '../data/local_database.dart';
import '../models/listening_history.dart';
import '../services/cached_artwork_image.dart';
import '../theme/app_theme.dart';
import '../widgets/song_artwork_widget.dart';

/// Weekly listening dashboard modeled after the staggered Bento layout:
/// "This week" cards, "Past weeks" history rows, and detail bottom sheets.
class ListeningStatsView extends StatefulWidget {
  const ListeningStatsView({super.key, this.controller, this.userId});

  final MusicPlayerController? controller;

  /// Account whose stats are shown. Defaults to the signed-in account.
  final String? userId;

  static Route<void> route({MusicPlayerController? controller}) {
    return MaterialPageRoute<void>(
      builder: (_) => ListeningStatsView(controller: controller),
    );
  }

  @override
  State<ListeningStatsView> createState() => _ListeningStatsViewState();
}

class _ListeningStatsViewState extends State<ListeningStatsView> {
  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  ListeningStats _stats = ListeningStats.empty;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  String get _userId => widget.userId ?? AuthService.instance.currentUserId;

  Future<void> _load() async {
    final userId = _userId;
    final stats = userId.isEmpty
        ? ListeningStats.empty
        : await LocalDatabase.instance.getListeningStats(userId: userId);
    if (!mounted) return;
    setState(() {
      _stats = stats;
      _loading = false;
    });
  }

  Future<void> _clearHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppTheme.surfaceOf(dialogContext),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: AppTheme.borderOf(dialogContext)),
        ),
        title: Text(
          'Clear listening history?',
          style: TextStyle(color: AppTheme.textPrimaryOf(dialogContext)),
        ),
        content: Text(
          'This removes all saved plays and Listening Stats for this account. '
          'Your downloaded songs and playlists are not deleted.',
          style: TextStyle(color: AppTheme.textSecondaryOf(dialogContext)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(
              'Cancel',
              style: TextStyle(color: AppTheme.textSecondaryOf(dialogContext)),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text(
              'Clear',
              style: TextStyle(color: Colors.redAccent),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final userId = _userId;
    if (userId.isEmpty) return;
    final cleared = await LocalDatabase.instance.clearListeningHistory(
      userId: userId,
    );
    if (!mounted) return;
    if (cleared) {
      await _load();
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          cleared
              ? 'Listening history cleared.'
              : 'Could not clear listening history. Try again.',
        ),
      ),
    );
  }

  void _play(String songId) {
    final controller = widget.controller;
    if (controller == null) return;
    final song = controller.songById(songId);
    if (song == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('This song is no longer in your library.'),
        ),
      );
      return;
    }
    controller.playSong(song);
  }

  Future<void> _shareStats() async {
    final week = _activeWeek;
    final lines = <String>['Listening stats (${_formatWeekRange(week.weekStart, week.weekEnd)})'];
    lines.add('${week.minutesListened} minutes listened · ${week.totalPlays} plays');
    if (week.topArtist != null) {
      lines.add('Top artist: ${week.topArtist!.title}');
    }
    if (week.topSong != null) {
      lines.add('Top song: ${week.topSong!.title}');
    }
    await Clipboard.setData(ClipboardData(text: lines.join('\n')));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Listening stats copied to clipboard.')),
    );
  }

  void _showHelpDialog() {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppTheme.surfaceOf(dialogContext),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: AppTheme.borderOf(dialogContext)),
        ),
        title: Text(
          'About listening stats',
          style: TextStyle(color: AppTheme.textPrimaryOf(dialogContext)),
        ),
        content: Text(
          'Your listening stats are grouped by calendar week (Monday to Sunday) '
          'and stored locally on this device for your signed-in account.',
          style: TextStyle(
            fontSize: 13,
            height: 1.45,
            color: AppTheme.textSecondaryOf(dialogContext),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(
              'Got it',
              style: TextStyle(color: AppTheme.textPrimaryOf(dialogContext)),
            ),
          ),
        ],
      ),
    );
  }

  WeeklyListeningSummary get _activeWeek {
    final current = _stats.thisWeek;
    if (current != null) return current;
    final start = WeeklyListeningSummary.startOfWeek(DateTime.now());
    return WeeklyListeningSummary(
      weekStart: start,
      weekEnd: start.add(const Duration(days: 6)),
      totalPlays: _stats.totalPlays,
      totalListenedSeconds: _stats.totalListenedSeconds,
      uniqueSongs: _stats.uniqueSongs,
      uniqueArtists: _stats.uniqueArtists,
      completedPlays: _stats.completedPlays,
      topSongs: _stats.topSongs,
      topArtists: _stats.topArtists,
    );
  }

  void _openWeekDetail(
    WeeklyListeningSummary week, {
    String? titleOverride,
    bool showArtistsFirst = false,
  }) {
    final range = _formatWeekRange(week.weekStart, week.weekEnd);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.surfaceOf(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetContext) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.62,
          minChildSize: 0.4,
          maxChildSize: 0.9,
          builder: (_, scrollController) {
            final songsSection = week.topSongs.isEmpty
                ? const <Widget>[]
                : [
                    _SheetSectionTitle(label: 'Top songs'),
                    const SizedBox(height: 8),
                    for (final song in week.topSongs)
                      _DetailSongRow(
                        item: song,
                        onTap: widget.controller == null
                            ? null
                            : () {
                                Navigator.of(sheetContext).pop();
                                _play(song.key);
                              },
                      ),
                    const SizedBox(height: 16),
                  ];
            final artistsSection = week.topArtists.isEmpty
                ? const <Widget>[]
                : [
                    _SheetSectionTitle(label: 'Top artists'),
                    const SizedBox(height: 8),
                    for (final artist in week.topArtists)
                      _DetailArtistRow(item: artist),
                    const SizedBox(height: 16),
                  ];

            return SafeArea(
              top: false,
              child: ListView(
                controller: scrollController,
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
                children: [
                  Center(
                    child: Container(
                      width: 38,
                      height: 4,
                      decoration: BoxDecoration(
                        color: AppTheme.textMutedOf(sheetContext),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    titleOverride ?? range,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: AppTheme.textPrimaryOf(sheetContext),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${week.minutesListened} min · ${week.totalPlays} ${_plural(week.totalPlays, 'play')} · '
                    '${week.completionPercent}% finished',
                    style: TextStyle(
                      fontSize: 13,
                      color: AppTheme.textSecondaryOf(sheetContext),
                    ),
                  ),
                  const SizedBox(height: 18),
                  if (showArtistsFirst) ...[
                    ...artistsSection,
                    ...songsSection,
                  ] else ...[
                    ...songsSection,
                    ...artistsSection,
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final currentWeek = _activeWeek;
    final hasAnyHistory = _stats.totalPlays > 0;
    final hasThisWeek = currentWeek.totalPlays > 0;

    return Scaffold(
      backgroundColor: AppTheme.pageBackgroundOf(context),
      appBar: AppBar(
        backgroundColor: AppTheme.pageBackgroundOf(context),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: true,
        leading: IconButton(
          tooltip: 'Back',
          icon: Icon(
            Icons.chevron_left_rounded,
            size: 30,
            color: AppTheme.textPrimaryOf(context),
          ),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          'Listening stats',
          style: TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w700,
            color: AppTheme.textPrimaryOf(context),
          ),
        ),
        actions: [
          if (hasAnyHistory)
            IconButton(
              tooltip: 'Clear listening history',
              icon: Icon(
                Icons.delete_outline_rounded,
                size: 22,
                color: AppTheme.textPrimaryOf(context),
              ),
              onPressed: _clearHistory,
            ),
          IconButton(
            tooltip: 'Share listening stats',
            icon: Icon(
              Icons.share_outlined,
              size: 22,
              color: hasAnyHistory
                  ? AppTheme.textPrimaryOf(context)
                  : AppTheme.textMutedOf(context),
            ),
            onPressed: hasAnyHistory ? _shareStats : null,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              color: AppTheme.primaryOf(context),
              backgroundColor: AppTheme.cardSurfaceOf(context),
              child: !hasAnyHistory
                  ? _buildEmptyState(context)
                  : Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 760),
                        child: ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(16, 10, 16, 96),
                          children: [
                            _buildThisWeekHeader(context, currentWeek),
                            const SizedBox(height: 16),
                            if (hasThisWeek)
                              _buildBentoGrid(context, currentWeek)
                            else
                              _buildEmptyWeekBanner(context),
                            if (_stats.pastWeeks.isNotEmpty) ...[
                              const SizedBox(height: 28),
                              Text(
                                'Past weeks',
                                style: TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w700,
                                  color: AppTheme.textPrimaryOf(context),
                                ),
                              ),
                              const SizedBox(height: 12),
                              for (final week in _stats.pastWeeks) ...[
                                _PastWeekRow(
                                  rangeLabel: _formatWeekRange(
                                    week.weekStart,
                                    week.weekEnd,
                                  ),
                                  week: week,
                                  onTap: () => _openWeekDetail(week),
                                ),
                                const SizedBox(height: 10),
                              ],
                            ],
                          ],
                        ),
                      ),
                    ),
            ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.all(32),
      children: [
        const SizedBox(height: 90),
        Icon(
          Icons.insights_rounded,
          size: 54,
          color: AppTheme.textMutedOf(context),
        ),
        const SizedBox(height: 16),
        Text(
          'No listening history yet',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 19,
            fontWeight: FontWeight.w600,
            color: AppTheme.textPrimaryOf(context),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Play a song and your stats will appear here. '
          'Listening history stays on this device.',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 13,
            height: 1.5,
            color: AppTheme.textSecondaryOf(context),
          ),
        ),
      ],
    );
  }

  Widget _buildThisWeekHeader(
    BuildContext context,
    WeeklyListeningSummary week,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              'This week',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                color: AppTheme.textPrimaryOf(context),
              ),
            ),
            const SizedBox(width: 6),
            IconButton(
              tooltip: 'About listening stats',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              visualDensity: VisualDensity.compact,
              icon: Icon(
                Icons.help_outline_rounded,
                size: 20,
                color: AppTheme.textSecondaryOf(context),
              ),
              onPressed: _showHelpDialog,
            ),
          ],
        ),
        Text(
          _formatWeekRange(week.weekStart, week.weekEnd),
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w500,
            color: AppTheme.textSecondaryOf(context),
          ),
        ),
      ],
    );
  }

  Widget _buildEmptyWeekBanner(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.borderOf(context)),
      ),
      child: Text(
        'No plays recorded this week yet. Check your past weeks below or play a track to start this week.',
        style: TextStyle(
          fontSize: 13,
          height: 1.45,
          color: AppTheme.textSecondaryOf(context),
        ),
      ),
    );
  }

  Widget _buildBentoGrid(BuildContext context, WeeklyListeningSummary week) {
    final topArtist = week.topArtist;
    final topSong = week.topSong;

    final leftColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _MinutesCard(
          minutes: week.minutesListened,
          subtitle:
              '${week.totalPlays} ${_plural(week.totalPlays, 'play')} · ${week.completionPercent}% finished',
          onTap: () => _openWeekDetail(week, titleOverride: 'This week'),
        ),
        if (topArtist != null) ...[
          const SizedBox(height: 12),
          _TopArtistCard(
            artist: topArtist,
            onTap: () => _openWeekDetail(
              week,
              titleOverride: 'Top artists this week',
              showArtistsFirst: true,
            ),
          ),
        ],
        if (week.topArtists.length > 1 || topArtist != null) ...[
          const SizedBox(height: 12),
          _TopArtistsClusterCard(
            artists: week.topArtists,
            onTap: () => _openWeekDetail(
              week,
              titleOverride: 'Top artists this week',
              showArtistsFirst: true,
            ),
          ),
        ],
      ],
    );

    final rightColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (week.topSongs.isNotEmpty) ...[
          _TopSongsStackCard(
            songs: week.topSongs,
            onTap: () => _openWeekDetail(
              week,
              titleOverride: 'Top songs this week',
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (topSong != null)
          _TopSongCard(
            song: topSong,
            onTap: () => _openWeekDetail(
              week,
              titleOverride: 'Top songs this week',
            ),
          ),
      ],
    );

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: leftColumn),
        const SizedBox(width: 12),
        Expanded(child: rightColumn),
      ],
    );
  }

  static String _formatWeekRange(DateTime start, DateTime end) {
    final startMonth = _months[start.month - 1];
    final endMonth = _months[end.month - 1];
    if (start.month == end.month && start.year == end.year) {
      return '$startMonth ${start.day} – ${end.day}';
    }
    return '$startMonth ${start.day} – $endMonth ${end.day}';
  }

  static String _plural(int count, String word) => count == 1 ? word : '${word}s';
}

extension on WeeklyListeningSummary {
  ListeningRankedItem? get topSong => topSongs.isEmpty ? null : topSongs.first;
  ListeningRankedItem? get topArtist =>
      topArtists.isEmpty ? null : topArtists.first;
}

class _BentoCard extends StatelessWidget {
  const _BentoCard({
    required this.label,
    required this.onTap,
    required this.child,
  });

  final String label;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppTheme.surfaceOf(context),
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: AppTheme.borderOf(context).withValues(alpha: 0.6),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: AppTheme.textSecondaryOf(context),
                      ),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: AppTheme.textSecondaryOf(context),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              child,
            ],
          ),
        ),
      ),
    );
  }
}

class _MinutesCard extends StatelessWidget {
  const _MinutesCard({
    required this.minutes,
    required this.subtitle,
    required this.onTap,
  });

  final int minutes;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return _BentoCard(
      label: 'Minutes listened',
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              '$minutes',
              style: TextStyle(
                fontSize: 42,
                height: 1.05,
                fontWeight: FontWeight.w800,
                color: AppTheme.textPrimaryOf(context),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: AppTheme.textSecondaryOf(context),
            ),
          ),
        ],
      ),
    );
  }
}

class _TopArtistCard extends StatelessWidget {
  const _TopArtistCard({required this.artist, required this.onTap});

  final ListeningRankedItem artist;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return _BentoCard(
      label: 'Top artist',
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            artist.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: AppTheme.textPrimaryOf(context),
            ),
          ),
          const SizedBox(height: 12),
          Center(
            child: AspectRatio(
              aspectRatio: 1,
              child: _ArtistAvatar(
                name: artist.title,
                imageUrl: artist.imageUrl,
                size: double.infinity,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TopArtistsClusterCard extends StatelessWidget {
  const _TopArtistsClusterCard({required this.artists, required this.onTap});

  final List<ListeningRankedItem> artists;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final primary = artists.first;
    final left = artists.length > 1 ? artists[1] : null;
    final right = artists.length > 2 ? artists[2] : null;

    return _BentoCard(
      label: 'Top artists',
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              final centerSize = (width * 0.64).clamp(68.0, 128.0);
              final sideSize = centerSize * 0.62;
              final height = centerSize + 8;

              return SizedBox(
                height: height,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    if (left != null)
                      Positioned(
                        left: 0,
                        top: 2,
                        child: _ArtistAvatar(
                          name: left.title,
                          imageUrl: left.imageUrl,
                          size: sideSize,
                        ),
                      ),
                    if (right != null)
                      Positioned(
                        right: 0,
                        bottom: 4,
                        child: _ArtistAvatar(
                          name: right.title,
                          imageUrl: right.imageUrl,
                          size: sideSize,
                        ),
                      ),
                    _ArtistAvatar(
                      name: primary.title,
                      imageUrl: primary.imageUrl,
                      size: centerSize,
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 10),
          Text(
            primary.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: AppTheme.textPrimaryOf(context),
            ),
          ),
        ],
      ),
    );
  }
}

class _TopSongsStackCard extends StatelessWidget {
  const _TopSongsStackCard({required this.songs, required this.onTap});

  final List<ListeningRankedItem> songs;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final primary = songs.first;
    final left = songs.length > 1 ? songs[1] : null;
    final right = songs.length > 2 ? songs[2] : null;

    return _BentoCard(
      label: 'Top songs',
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              final centerSize = (width * 0.66).clamp(72.0, 134.0);
              final sideSize = centerSize * 0.8;

              return SizedBox(
                height: centerSize + 10,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    if (left != null)
                      Transform.translate(
                        offset: Offset(-centerSize * 0.28, 2),
                        child: Transform.rotate(
                          angle: -10 * math.pi / 180,
                          child: SongArtworkWidget(
                            imageUrl: left.imageUrl,
                            title: left.title,
                            artist: left.subtitle,
                            size: sideSize,
                            borderRadius: 6,
                          ),
                        ),
                      ),
                    if (right != null)
                      Transform.translate(
                        offset: Offset(centerSize * 0.28, 4),
                        child: Transform.rotate(
                          angle: 10 * math.pi / 180,
                          child: SongArtworkWidget(
                            imageUrl: right.imageUrl,
                            title: right.title,
                            artist: right.subtitle,
                            size: sideSize,
                            borderRadius: 6,
                          ),
                        ),
                      ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.4),
                            blurRadius: 12,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: SongArtworkWidget(
                        imageUrl: primary.imageUrl,
                        title: primary.title,
                        artist: primary.subtitle,
                        size: centerSize,
                        borderRadius: 6,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 10),
          Text(
            primary.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: AppTheme.textPrimaryOf(context),
            ),
          ),
        ],
      ),
    );
  }
}

class _TopSongCard extends StatelessWidget {
  const _TopSongCard({required this.song, required this.onTap});

  final ListeningRankedItem song;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return _BentoCard(
      label: 'Top song',
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            song.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: AppTheme.textPrimaryOf(context),
            ),
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              return SongArtworkWidget(
                imageUrl: song.imageUrl,
                title: song.title,
                artist: song.subtitle,
                size: constraints.maxWidth,
                borderRadius: 8,
              );
            },
          ),
        ],
      ),
    );
  }
}

class _PastWeekRow extends StatelessWidget {
  const _PastWeekRow({
    required this.rangeLabel,
    required this.week,
    required this.onTap,
  });

  final String rangeLabel;
  final WeeklyListeningSummary week;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final topSong = week.topSong;
    return Material(
      color: AppTheme.surfaceOf(context),
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: AppTheme.borderOf(context).withValues(alpha: 0.5),
            ),
          ),
          child: Row(
            children: [
              SongArtworkWidget(
                imageUrl: topSong?.imageUrl ?? '',
                title: topSong?.title ?? rangeLabel,
                artist: topSong?.subtitle ?? '',
                size: 54,
                borderRadius: 8,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      rangeLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.textPrimaryOf(context),
                      ),
                    ),
                    if (topSong != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        topSong.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: AppTheme.textSecondaryOf(context),
                        ),
                      ),
                    ],
                    const SizedBox(height: 2),
                    Text(
                      '${week.totalPlays} ${week.totalPlays == 1 ? 'play' : 'plays'}',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textMutedOf(context),
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 22,
                color: AppTheme.textSecondaryOf(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ArtistAvatar extends StatelessWidget {
  const _ArtistAvatar({
    required this.name,
    required this.imageUrl,
    required this.size,
  });

  final String name;
  final String imageUrl;
  final double size;

  static String _initials(String name) {
    final parts = name
        .trim()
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
    final hasImage = imageUrl.trim().isNotEmpty;
    final box = Container(
      width: size.isFinite ? size : null,
      height: size.isFinite ? size : null,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: AppTheme.cardSurfaceOf(context),
      ),
      clipBehavior: Clip.antiAlias,
      child: hasImage
          ? Image(
              image: CachedArtworkImage(imageUrl),
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => Center(
                child: Text(
                  _initials(name),
                  style: TextStyle(
                    fontSize: size.isFinite ? (size * 0.28).clamp(12, 30) : 28,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.textPrimaryOf(context),
                  ),
                ),
              ),
            )
          : Center(
              child: Text(
                _initials(name),
                style: TextStyle(
                  fontSize: size.isFinite ? (size * 0.28).clamp(12, 30) : 28,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimaryOf(context),
                ),
              ),
            ),
    );
    return box;
  }
}

class _SheetSectionTitle extends StatelessWidget {
  const _SheetSectionTitle({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Text(
      label,
      style: TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.w700,
        color: AppTheme.textPrimaryOf(context),
      ),
    );
  }
}

class _DetailSongRow extends StatelessWidget {
  const _DetailSongRow({required this.item, this.onTap});

  final ListeningRankedItem item;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      onTap: onTap,
      leading: SongArtworkWidget(
        imageUrl: item.imageUrl,
        title: item.title,
        artist: item.subtitle,
        size: 42,
        borderRadius: 6,
      ),
      title: Text(
        item.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: AppTheme.textPrimaryOf(context),
        ),
      ),
      subtitle: item.subtitle.isEmpty
          ? null
          : Text(
              item.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: AppTheme.textSecondaryOf(context),
              ),
            ),
      trailing: Text(
        '${item.plays} ${item.plays == 1 ? 'play' : 'plays'}',
        style: TextStyle(
          fontSize: 12,
          color: AppTheme.textMutedOf(context),
        ),
      ),
    );
  }
}

class _DetailArtistRow extends StatelessWidget {
  const _DetailArtistRow({required this.item});

  final ListeningRankedItem item;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: _ArtistAvatar(
        name: item.title,
        imageUrl: item.imageUrl,
        size: 42,
      ),
      title: Text(
        item.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: AppTheme.textPrimaryOf(context),
        ),
      ),
      trailing: Text(
        '${item.plays} ${item.plays == 1 ? 'play' : 'plays'}',
        style: TextStyle(
          fontSize: 12,
          color: AppTheme.textMutedOf(context),
        ),
      ),
    );
  }
}
