/// One completed or partially played track session.
///
/// The row is written when audio actually starts and updated when playback
/// stops (skip, pause, completion or app dispose). [listenedSeconds] is the
/// time the listener actually heard the track, not the track length.
class ListeningHistoryEntry {
  const ListeningHistoryEntry({
    this.id,
    required this.songId,
    required this.title,
    required this.artist,
    required this.album,
    required this.imageUrl,
    required this.startedAt,
    required this.listenedSeconds,
    required this.completed,
  });

  final int? id;
  final String songId;
  final String title;
  final String artist;
  final String album;
  final String imageUrl;
  final DateTime startedAt;
  final int listenedSeconds;
  final bool completed;

  Duration get listenedDuration => Duration(seconds: listenedSeconds);

  factory ListeningHistoryEntry.fromMap(Map<String, Object?> map) {
    final rawStartedAt = map['started_at'];
    final startedAtMs = rawStartedAt is int
        ? rawStartedAt
        : int.tryParse('$rawStartedAt') ?? 0;
    return ListeningHistoryEntry(
      id: map['id'] as int?,
      songId: map['song_id'] as String? ?? '',
      title: map['title'] as String? ?? '',
      artist: map['artist'] as String? ?? '',
      album: map['album'] as String? ?? '',
      imageUrl: map['image_url'] as String? ?? '',
      startedAt: DateTime.fromMillisecondsSinceEpoch(startedAtMs),
      listenedSeconds: (map['listened_seconds'] as int?) ?? 0,
      completed: ((map['completed'] as int?) ?? 0) == 1,
    );
  }
}

/// A song or artist ranked by play count for the Listening Stats screen.
class ListeningRankedItem {
  const ListeningRankedItem({
    required this.key,
    required this.title,
    required this.subtitle,
    required this.imageUrl,
    required this.plays,
    required this.listenedSeconds,
  });

  final String key;
  final String title;
  final String subtitle;
  final String imageUrl;
  final int plays;
  final int listenedSeconds;

  Duration get listenedDuration => Duration(seconds: listenedSeconds);
}

/// Aggregated stats for a single calendar week (Monday to Sunday).
class WeeklyListeningSummary {
  const WeeklyListeningSummary({
    required this.weekStart,
    required this.weekEnd,
    required this.totalPlays,
    required this.totalListenedSeconds,
    required this.uniqueSongs,
    required this.uniqueArtists,
    required this.completedPlays,
    required this.topSongs,
    required this.topArtists,
  });

  final DateTime weekStart;
  final DateTime weekEnd;
  final int totalPlays;
  final int totalListenedSeconds;
  final int uniqueSongs;
  final int uniqueArtists;
  final int completedPlays;
  final List<ListeningRankedItem> topSongs;
  final List<ListeningRankedItem> topArtists;

  int get minutesListened => (totalListenedSeconds / 60).round();

  int get completionPercent =>
      totalPlays == 0 ? 0 : ((completedPlays / totalPlays) * 100).round();

  /// Local Monday 00:00 of the week containing [date].
  static DateTime startOfWeek(DateTime date) {
    final day = DateTime(date.year, date.month, date.day);
    return day.subtract(Duration(days: day.weekday - DateTime.monday));
  }

  /// Builds ranked songs and artists from a list of entries.
  static ({
    List<ListeningRankedItem> topSongs,
    List<ListeningRankedItem> topArtists,
    int totalListenedSeconds,
    int uniqueSongs,
    int uniqueArtists,
    int completedPlays,
  }) aggregateEntries(List<ListeningHistoryEntry> entries, {int limit = 5}) {
    final songBuckets = <String, _Bucket>{};
    final artistBuckets = <String, _Bucket>{};
    var totalSeconds = 0;
    var completed = 0;

    for (final entry in entries) {
      totalSeconds += entry.listenedSeconds;
      if (entry.completed) completed++;

      final songKey = entry.songId.isNotEmpty ? entry.songId : entry.title;
      final song = songBuckets.putIfAbsent(
        songKey,
        () => _Bucket(
          key: songKey,
          title: entry.title,
          subtitle: entry.artist,
          imageUrl: entry.imageUrl,
        ),
      );
      song.plays++;
      song.seconds += entry.listenedSeconds;
      if (song.imageUrl.isEmpty && entry.imageUrl.isNotEmpty) {
        song.imageUrl = entry.imageUrl;
      }

      final artistName = entry.artist.trim();
      if (artistName.isNotEmpty) {
        final artist = artistBuckets.putIfAbsent(
          artistName,
          () => _Bucket(
            key: artistName,
            title: artistName,
            subtitle: '',
            imageUrl: entry.imageUrl,
          ),
        );
        artist.plays++;
        artist.seconds += entry.listenedSeconds;
        if (artist.imageUrl.isEmpty && entry.imageUrl.isNotEmpty) {
          artist.imageUrl = entry.imageUrl;
        }
      }
    }

    int compareBuckets(_Bucket a, _Bucket b) {
      final playCmp = b.plays.compareTo(a.plays);
      return playCmp != 0 ? playCmp : b.seconds.compareTo(a.seconds);
    }

    final sortedSongs = songBuckets.values.toList()..sort(compareBuckets);
    final sortedArtists = artistBuckets.values.toList()..sort(compareBuckets);

    // Prefer artwork from each artist's top song so circular avatars stay fresh.
    final artistTopArt = <String, String>{};
    for (final song in sortedSongs) {
      final name = song.subtitle.trim();
      if (name.isNotEmpty && song.imageUrl.isNotEmpty) {
        artistTopArt.putIfAbsent(name, () => song.imageUrl);
      }
    }

    return (
      topSongs: sortedSongs
          .take(limit)
          .map((b) => b.toItem())
          .toList(growable: false),
      topArtists: sortedArtists
          .take(limit)
          .map(
            (b) => b.toItem(imageOverride: artistTopArt[b.title] ?? b.imageUrl),
          )
          .toList(growable: false),
      totalListenedSeconds: totalSeconds,
      uniqueSongs: songBuckets.length,
      uniqueArtists: artistBuckets.length,
      completedPlays: completed,
    );
  }

  /// Splits [entries] into the current Mon–Sun week and past weeks (newest first).
  static ({
    WeeklyListeningSummary thisWeek,
    List<WeeklyListeningSummary> pastWeeks,
  }) buildWeeklySummaries(
    List<ListeningHistoryEntry> entries, {
    DateTime? now,
    int maxPastWeeks = 12,
  }) {
    final currentWeekStart = startOfWeek(now ?? DateTime.now());
    final grouped = <DateTime, List<ListeningHistoryEntry>>{};

    for (final entry in entries) {
      final weekStart = startOfWeek(entry.startedAt);
      grouped.putIfAbsent(weekStart, () => []).add(entry);
    }

    WeeklyListeningSummary toSummary(
      DateTime weekStart,
      List<ListeningHistoryEntry> weekEntries,
    ) {
      final agg = aggregateEntries(weekEntries);
      return WeeklyListeningSummary(
        weekStart: weekStart,
        weekEnd: weekStart.add(const Duration(days: 6)),
        totalPlays: weekEntries.length,
        totalListenedSeconds: agg.totalListenedSeconds,
        uniqueSongs: agg.uniqueSongs,
        uniqueArtists: agg.uniqueArtists,
        completedPlays: agg.completedPlays,
        topSongs: agg.topSongs,
        topArtists: agg.topArtists,
      );
    }

    final thisWeek = toSummary(
      currentWeekStart,
      grouped.remove(currentWeekStart) ?? const [],
    );

    final pastKeys = grouped.keys
        .where((date) => date.isBefore(currentWeekStart))
        .toList()
      ..sort((a, b) => b.compareTo(a));

    final pastWeeks = pastKeys
        .take(maxPastWeeks)
        .map((start) => toSummary(start, grouped[start]!))
        .toList(growable: false);

    return (thisWeek: thisWeek, pastWeeks: pastWeeks);
  }
}

class _Bucket {
  _Bucket({
    required this.key,
    required this.title,
    required this.subtitle,
    required this.imageUrl,
  });

  final String key;
  final String title;
  final String subtitle;
  String imageUrl;
  int plays = 0;
  int seconds = 0;

  ListeningRankedItem toItem({String? imageOverride}) => ListeningRankedItem(
        key: key,
        title: title,
        subtitle: subtitle,
        imageUrl: imageOverride ?? imageUrl,
        plays: plays,
        listenedSeconds: seconds,
      );
}

/// Aggregated listening figures for the current account.
class ListeningStats {
  const ListeningStats({
    required this.totalPlays,
    required this.totalListenedSeconds,
    required this.uniqueSongs,
    required this.uniqueArtists,
    required this.completedPlays,
    required this.topSongs,
    required this.topArtists,
    this.thisWeek,
    this.pastWeeks = const [],
  });

  final int totalPlays;
  final int totalListenedSeconds;
  final int uniqueSongs;
  final int uniqueArtists;
  final int completedPlays;
  final List<ListeningRankedItem> topSongs;
  final List<ListeningRankedItem> topArtists;
  final WeeklyListeningSummary? thisWeek;
  final List<WeeklyListeningSummary> pastWeeks;

  static const empty = ListeningStats(
    totalPlays: 0,
    totalListenedSeconds: 0,
    uniqueSongs: 0,
    uniqueArtists: 0,
    completedPlays: 0,
    topSongs: [],
    topArtists: [],
  );

  Duration get totalListened => Duration(seconds: totalListenedSeconds);

  int get averageListenedSeconds =>
      totalPlays == 0 ? 0 : totalListenedSeconds ~/ totalPlays;
}
