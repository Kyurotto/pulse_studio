import 'dart:async';
import 'dart:convert';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import '../data/local_database.dart';
import '../data/radio_station_presets.dart';
import '../data/tiktok_trending_curation.dart';
import '../data/trending_radio_curation.dart';
import 'cloud_radio_collection_service.dart';
import '../models/song_model.dart';
import 'provider_proxy.dart';
import 'track_enrichment_service.dart';

/// Represents a Spotify-style Radio Station with artist highlights,
/// vibrant background styling, and a pre-curated or dynamic track list.
class RadioStation {
  final String id;
  final String title;
  final String artistName;
  final String subtitle;
  final Color backgroundColor;
  final List<Color> gradientColors;
  final List<String> avatarUrls;
  final List<Song> songs;
  final String heroImageUrl;

  /// When this station's metadata was last refreshed from a provider.
  final DateTime? updatedAt;

  const RadioStation({
    required this.id,
    required this.title,
    required this.artistName,
    required this.subtitle,
    required this.backgroundColor,
    required this.gradientColors,
    this.avatarUrls = const [],
    this.songs = const [],
    this.heroImageUrl = '',
    this.updatedAt,
  });

  /// Converts this radio station into a [MusicPlaylist] representation
  /// so it can be played, enqueued, or displayed in [PlaylistScreen].
  MusicPlaylist toPlaylist() {
    return MusicPlaylist(
      id: 'radio-$id',
      title: title,
      subtitle: subtitle,
      gradient: gradientColors,
      imageUrl: heroImageUrl.isNotEmpty
          ? heroImageUrl
          : (avatarUrls.isNotEmpty ? avatarUrls.first : ''),
      songIds: songs.map((s) => s.id).toList(),
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'title': title,
      'artistName': artistName,
      'subtitle': subtitle,
      'backgroundColor': backgroundColor.toARGB32(),
      'gradientColors': gradientColors.map((c) => c.toARGB32()).toList(),
      'avatarUrls': avatarUrls,
      'heroImageUrl': heroImageUrl,
      'updatedAt': updatedAt?.millisecondsSinceEpoch,
      'songs': songs
          .map(
            (s) => {
              'id': s.id,
              'title': s.title,
              'artist': s.artist,
              'album': s.album,
              'duration_ms': s.duration.inMilliseconds,
              'genre': s.genre,
              'imageUrl': s.imageUrl,
              'gradientColors': s.gradientColors
                  .map((c) => c.toARGB32())
                  .toList(),
              'plays': s.plays,
              'lyrics': s.lyrics,
              'isExplicit': s.isExplicit,
            },
          )
          .toList(),
    };
  }

  factory RadioStation.fromMap(Map<String, dynamic> map) {
    final rawColors = map['gradientColors'] as List<dynamic>? ?? [];
    final colors = rawColors.map((c) => Color((c as num).toInt())).toList();
    final rawAvatars = map['avatarUrls'] as List<dynamic>? ?? [];
    final rawSongs = map['songs'] as List<dynamic>? ?? [];
    final songs = rawSongs.map((sm) {
      final m = sm as Map<String, dynamic>;
      final rawSongColors = m['gradientColors'] as List<dynamic>? ?? [];
      final songColors = rawSongColors.isNotEmpty
          ? rawSongColors.map((c) => Color((c as num).toInt())).toList()
          : (colors.isNotEmpty
                ? colors
                : const [Color(0xFF334155), Color(0xFF64748B)]);
      return Song(
        id: m['id'] as String? ?? '',
        title: m['title'] as String? ?? '',
        artist: m['artist'] as String? ?? '',
        album: m['album'] as String? ?? '',
        duration: Duration(milliseconds: m['duration_ms'] as int? ?? 180000),
        genre: m['genre'] as String? ?? 'Pop',
        imageUrl: m['imageUrl'] as String? ?? '',
        gradientColors: songColors,
        plays: m['plays'] as String? ?? '',
        lyrics: (m['lyrics'] as List<dynamic>? ?? [])
            .map((e) => e.toString())
            .toList(),
        isExplicit: m['isExplicit'] as bool?,
      );
    }).toList();

    return RadioStation(
      id: map['id'] as String? ?? '',
      title: map['title'] as String? ?? '',
      artistName: map['artistName'] as String? ?? '',
      subtitle: map['subtitle'] as String? ?? '',
      backgroundColor: Color(map['backgroundColor'] as int? ?? 0xFF1E3A8A),
      gradientColors: colors.isNotEmpty
          ? colors
          : const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
      avatarUrls: rawAvatars.map((e) => e.toString()).toList(),
      heroImageUrl: map['heroImageUrl'] as String? ?? '',
      updatedAt: map['updatedAt'] is num
          ? DateTime.fromMillisecondsSinceEpoch(
              (map['updatedAt'] as num).toInt(),
            )
          : null,
      songs: songs,
    );
  }
}

/// Represents an artist in the Spotify-style Library and Sidebar
class ArtistProfile {
  final String name;
  final String imageUrl;
  final List<Color> gradientColors;
  final String subtitle;

  const ArtistProfile({
    required this.name,
    this.imageUrl = '',
    this.gradientColors = const [Color(0xFF334155), Color(0xFF64748B)],
    this.subtitle = 'Artist',
  });
}

/// Represents a Spotify-style Daily Mix with dual-tone header,
/// mix number badge (01, 02, etc.), artist subtitle, and curated songs.
class DailyMix {
  final String id;
  final String title;
  final String number;
  final Color accentColor;
  final List<Color> gradientColors;
  final String subtitle;
  final List<Song> songs;

  const DailyMix({
    required this.id,
    required this.title,
    required this.number,
    required this.accentColor,
    required this.gradientColors,
    required this.subtitle,
    this.songs = const [],
  });

  MusicPlaylist toPlaylist() {
    return MusicPlaylist(
      id: 'dailymix-$id',
      title: title,
      subtitle: subtitle,
      gradient: gradientColors,
      imageUrl: '',
      songIds: songs.map((s) => s.id).toList(),
    );
  }
}

/// Service providing curated and dynamic "Popular radio" stations
/// inspired by the Spotify Web Player radio feature.
class RadioDiscoveryService {
  static const String newReleaseStationId = 'new-releases';
  static const String newReleaseSongIdPrefix = 'radio-newrelease-';
  static const String _newReleaseCacheKey = 'cached_new_release_radio_v9';

  static const String _tiktokCacheKey = 'cached_tiktok_trending_stations';
  static const String _trendingCollectionsCacheKey =
      'cached_trending_radio_collections_v1';

  /// Trending Radio refresh windows, applied when the app opens.
  static const Duration tiktokTrendRefreshTtl = Duration(hours: 6);
  static const Duration trendingRefreshTtl = Duration(hours: 24);
  static const Duration newReleaseCacheTtl = Duration(hours: 12);
  static const List<String> _monthNames = [
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December',
  ];
  static final RegExp _newReleaseQueryPattern = RegExp(
    r'\b(new\s*(release|releases|music|song|songs|album|albums)|latest\s*(release|releases|music|song|songs)|bagong\s*(kanta|musika|awit|release))\b',
    caseSensitive: false,
  );

  final http.Client _client;
  final TrackEnrichmentService _enrichment;
  final DateTime Function() _clock;

  /// Maximum number of dynamically-discovered artist stations retained in
  /// memory. Discovery searches are unbounded by nature, so without a cap the
  /// cache grows for the whole session and keeps every parsed song list alive.
  static const int radioCacheMaxEntries = 40;
  List<String> _historyArtists = const [];

  /// Insertion-ordered map used as an LRU: newest access moves to the end and
  /// the least-recently-used entry is evicted from the front.
  final Map<String, RadioStation> _radioCache = <String, RadioStation>{};
  List<RadioStation> _cachedTrendingRadios = [];
  List<RadioStation> _cachedOpmRadios = [];
  List<RadioStation> _cachedGlobalRadios = [];
  RadioStation? _cachedNewReleaseRadio;
  List<RadioStation> _recentStations = [];
  String _lastPlayedArtist = '';
  final Map<int, RadioStation> _tiktokSnapshots = {};
  final Map<String, RadioStation> _trendingCollections = {};
  final Map<String, int> _trendingCollectionSyncAt = {};
  bool _trendingSyncInProgress = false;
  final Map<String, List<RadioTrackSeed>> _liveTrendingSeeds = {};
  DateTime? _liveTrendingSyncedAt;
  /// Collections whose cloud push failed; retried on the next sync.
  final Map<String, Map<String, dynamic>> _pendingCollectionPushes = {};

  /// Test seam: returns live trending seeds for one search query.
  @visibleForTesting
  static Future<List<RadioTrackSeed>> Function(String query, String region)?
  debugLiveTrendsFetcher;

  /// Bumps when a collection is added or merged so open views rebuild that
  /// section only. Playback state is never touched.
  final ValueNotifier<int> collectionsRevision = ValueNotifier<int>(0);
  List<Song>? _curatedSongPoolCache;

  /// Most recently played or selected artist. Empty until the dashboard has
  /// loaded the persisted value; callers fall back to `Hev Abi`.
  String get lastPlayedArtist => _lastPlayedArtist;

  RadioDiscoveryService({
    http.Client? client,
    TrackEnrichmentService? enrichmentService,
    DateTime Function()? clock,
  }) : _client = client ?? http.Client(),
       _enrichment = enrichmentService ?? TrackEnrichmentService(),
       _clock = clock ?? DateTime.now;
  static final RadioDiscoveryService instance = RadioDiscoveryService();

  /// Number of artist stations currently held in the discovery cache.
  /// Exposed for tests and memory diagnostics.
  @visibleForTesting
  int get cachedRadioCount => _radioCache.length;

  RadioStation? _readRadioCache(String key) {
    final cached = _radioCache.remove(key);
    if (cached != null) {
      // Re-insert so the most recently used entry sits at the end.
      _radioCache[key] = cached;
    }
    return cached;
  }

  void _writeRadioCache(String key, RadioStation station) {
    _radioCache.remove(key);
    _radioCache[key] = station;
    while (_radioCache.length > radioCacheMaxEntries) {
      _radioCache.remove(_radioCache.keys.first);
    }
  }

  Future<void>? _loadCachedRadiosFuture;
  bool _cachedRadiosLoaded = false;

  /// Loads previously cached radio stations from persistent local SQLite storage.
  /// This allows Explore and Popular Radio to display immediately on app startup.
  /// Safe to call more than once: the cached data is parsed only once.
  Future<void> loadCachedRadios() {
    if (_cachedRadiosLoaded) return Future<void>.value();
    return _loadCachedRadiosFuture ??= _doLoadCachedRadios();
  }

  Future<void> _doLoadCachedRadios() async {
    var cacheHydrated = true;
    try {
      final db = LocalDatabase.instance;
      final trendingJson = await db.getSetting('cached_trending_radios');
      if (trendingJson != null && trendingJson.isNotEmpty) {
        final list = jsonDecode(trendingJson) as List<dynamic>;
        _cachedTrendingRadios = list
            .map((e) => RadioStation.fromMap(e as Map<String, dynamic>))
            .toList();
      }
      final opmJson = await db.getSetting('cached_opm_radios');
      if (opmJson != null && opmJson.isNotEmpty) {
        final list = jsonDecode(opmJson) as List<dynamic>;
        _cachedOpmRadios = list
            .map((e) => RadioStation.fromMap(e as Map<String, dynamic>))
            .toList();
      }
      final globalJson = await db.getSetting('cached_global_radios');
      if (globalJson != null && globalJson.isNotEmpty) {
        final list = jsonDecode(globalJson) as List<dynamic>;
        _cachedGlobalRadios = list
            .map((e) => RadioStation.fromMap(e as Map<String, dynamic>))
            .toList();
      }
      _lastPlayedArtist = await db.getSetting('last_played_artist') ?? '';
      final recentJson = await db.getSetting('cached_recent_stations');
      if (recentJson != null && recentJson.isNotEmpty) {
        final list = jsonDecode(recentJson) as List<dynamic>;
        final recent = <RadioStation>[];
        for (final e in list) {
          final station = RadioStation.fromMap(e as Map<String, dynamic>);
          if (station.id == newReleaseStationId) {
            final restored = _restoreNewReleaseStation(station);
            if (restored.songs.isNotEmpty) recent.add(restored);
          } else {
            recent.add(station);
          }
        }
        _recentStations = recent;
      }
      final newReleaseJson = await db.getSetting(_newReleaseCacheKey);
      if (newReleaseJson != null && newReleaseJson.isNotEmpty) {
        final map = jsonDecode(newReleaseJson) as Map<String, dynamic>;
        final restored = _restoreNewReleaseStation(RadioStation.fromMap(map));
        // Drop the cache entirely when every persisted song is filtered out so
        // the curated fallback shows instead of an empty row.
        if (restored.songs.isNotEmpty) _cachedNewReleaseRadio = restored;
      }
      final tiktokJson = await db.getSetting(_tiktokCacheKey);
      if (tiktokJson != null && tiktokJson.isNotEmpty) {
        final map = jsonDecode(tiktokJson) as Map<String, dynamic>;
        _tiktokSnapshots.clear();
        for (final entry in map.entries) {
          final year = int.tryParse(entry.key);
          if (year == null || entry.value is! Map) continue;
          final station = RadioStation.fromMap(
            Map<String, dynamic>.from(entry.value as Map),
          );
          if (station.songs.isNotEmpty) _tiktokSnapshots[year] = station;
        }
      }
      final trendingCollectionsJson = await db.getSetting(
        _trendingCollectionsCacheKey,
      );
      if (trendingCollectionsJson != null &&
          trendingCollectionsJson.isNotEmpty) {
        final map = jsonDecode(trendingCollectionsJson) as Map<String, dynamic>;
        final collections = map['collections'] as Map<String, dynamic>? ?? {};
        _trendingCollections.clear();
        for (final entry in collections.entries) {
          if (entry.value is! Map) continue;
          final station = RadioStation.fromMap(
            Map<String, dynamic>.from(entry.value as Map),
          );
          if (station.id.isNotEmpty && station.songs.isNotEmpty) {
            _trendingCollections[station.id] = station;
          }
        }
        final syncAt = map['syncAt'] as Map<String, dynamic>? ?? {};
        _trendingCollectionSyncAt
          ..clear()
          ..addAll({
            for (final entry in syncAt.entries)
              if (entry.value is num) entry.key: (entry.value as num).toInt(),
          });
      }
    } catch (e) {
      cacheHydrated = false;
      _loadCachedRadiosFuture = null;
      debugPrint('[RadioDiscoveryService] loadCachedRadios failed: $e');
    }
    if (cacheHydrated) {
      _cachedRadiosLoaded = true;
      _loadCachedRadiosFuture = null;
    }
    // Network sync runs after the cached data is available so it never blocks
    // the first frame.
    unawaited(_syncTrendingInBackground());
  }

  Future<void> _syncTrendingInBackground() async {
    CloudRadioCollectionService.instance.ensureSignInRetryListener(() {
      if (_pendingCollectionPushes.isNotEmpty) {
        unawaited(syncTrendingCollections());
      }
    });
    try {
      await syncTikTokTrendingStations();
    } catch (e) {
      debugPrint('[RadioDiscoveryService] syncTikTok failed: $e');
    }
    try {
      await syncTrendingCollections();
    } catch (e) {
      debugPrint('[RadioDiscoveryService] syncTrendingCollections failed: $e');
    }
  }

  /// Stable station id for a TikTok trending year, e.g. `tiktok-trending-2026`.
  static String tiktokStationId(int year) => 'tiktok-trending-$year';

  /// Stable station title for a TikTok trending year.
  static String tiktokStationTitle(int year) => 'TikTok Trending Sounds $year';

  /// Current year's TikTok station followed by archived prior-year stations.
  /// Never returns an empty station; returns an empty list when no curated
  /// tracks exist at all so the caller can hide the section.
  List<RadioStation> getTikTokTrendingStations() {
    final now = _clock();
    final currentYear = now.year;
    final years = <int>{
      currentYear,
      ...tiktokTrendingCurations.keys.where((year) => year <= currentYear),
      ..._tiktokSnapshots.keys.where((year) => year <= currentYear),
    }.toList()..sort((a, b) => b.compareTo(a));
    final stations = <RadioStation>[];
    for (final year in years) {
      final station = _tiktokStationForYear(year, now);
      if (station != null && station.songs.isNotEmpty) stations.add(station);
    }
    return stations;
  }

  RadioStation? _tiktokStationForYear(int year, DateTime now) {
    final isCurrent = year == now.year;
    final snapshot = _tiktokSnapshots[year];
    // Prior-year archives stay frozen at the last content saved while current.
    if (!isCurrent && snapshot != null && snapshot.songs.isNotEmpty) {
      return snapshot;
    }
    final curated = _latestTikTokCurated(year, isCurrent ? now.month : 12);
    if (curated != null) {
      return _buildTikTokStation(
        year,
        curated.month,
        curated.seeds,
        isArchive: !isCurrent,
      );
    }
    if (snapshot != null && snapshot.songs.isNotEmpty) return snapshot;
    if (!isCurrent) return null;
    // A new year with no curated list yet keeps the latest available songs so
    // the station is never empty.
    final fallback = _latestTikTokBefore(year);
    if (fallback == null) return null;
    return _buildTikTokStation(
      year,
      fallback.month,
      fallback.seeds,
      isArchive: false,
      isFallback: true,
    );
  }

  ({int month, List<RadioTrackSeed> seeds})? _latestTikTokCurated(
    int year,
    int maxMonth,
  ) {
    final months = tiktokTrendingCurations[year];
    if (months == null) return null;
    final eligible =
        months.keys.where((month) => month >= 1 && month <= maxMonth).toList()
          ..sort();
    for (final month in eligible.reversed) {
      final seeds = months[month];
      if (seeds != null && seeds.isNotEmpty) {
        return (month: month, seeds: seeds);
      }
    }
    return null;
  }

  ({int month, List<RadioTrackSeed> seeds})? _latestTikTokBefore(int year) {
    final years = tiktokTrendingCurations.keys.where((y) => y < year).toList()
      ..sort();
    for (final priorYear in years.reversed) {
      final latest = _latestTikTokCurated(priorYear, 12);
      if (latest != null) return latest;
    }
    return null;
  }

  RadioStation _buildTikTokStation(
    int year,
    int month,
    List<RadioTrackSeed> seeds, {
    required bool isArchive,
    bool isFallback = false,
  }) {
    const accent = Color(0xFF25F4EE);
    const pink = Color(0xFFFE2C55);
    final id = tiktokStationId(year);
    final subtitle = isArchive
        ? 'Global TikTok trends · $year archive'
        : isFallback
        ? 'Global TikTok trends · latest global picks'
        : 'Global TikTok trends · ${_monthNames[month - 1]} $year';
    return RadioStation(
      id: id,
      title: tiktokStationTitle(year),
      artistName: 'TikTok $year',
      subtitle: subtitle,
      backgroundColor: accent,
      gradientColors: const [accent, pink],
      songs: _songsFromSeeds(seeds, idPrefix: id, accent: accent),
      updatedAt: _clock(),
    );
  }

  /// Persists the current year's station and freezes any newly archived years.
  /// Failures are swallowed so stations still work without local storage.
  Future<void> syncTikTokTrendingStations() async {
    final currentYear = _clock().year;
    final stations = getTikTokTrendingStations();
    var changed = false;
    for (final station in stations) {
      final year = _yearFromTikTokStationId(station.id);
      if (year == null || station.songs.isEmpty) continue;
      // Never rewrite a frozen archive that already has saved content.
      if (year < currentYear &&
          _tiktokSnapshots[year]?.songs.isNotEmpty == true) {
        continue;
      }
      final existing = _tiktokSnapshots[year];
      if (existing != null && _sameTikTokStation(existing, station)) continue;
      _tiktokSnapshots[year] = station;
      changed = true;
    }
    if (!changed) return;
    try {
      await LocalDatabase.instance.setSetting(
        _tiktokCacheKey,
        jsonEncode({
          for (final entry in _tiktokSnapshots.entries)
            '${entry.key}': entry.value.toMap(),
        }),
      );
    } catch (e) {
      debugPrint(
        '[RadioDiscoveryService] syncTikTokTrendingStations failed: $e',
      );
    }
  }

  static int? _yearFromTikTokStationId(String id) {
    const prefix = 'tiktok-trending-';
    if (!id.startsWith(prefix)) return null;
    return int.tryParse(id.substring(prefix.length));
  }

  static bool _sameTikTokStation(RadioStation a, RadioStation b) {
    if (a.id != b.id ||
        a.subtitle != b.subtitle ||
        a.songs.length != b.songs.length) {
      return false;
    }
    for (var i = 0; i < a.songs.length; i++) {
      final x = a.songs[i];
      final y = b.songs[i];
      if (x.id != y.id || x.title != y.title || x.artist != y.artist) {
        return false;
      }
    }
    return true;
  }

  /// Stable id for a monthly Trending Radio collection.
  static String trendingCollectionId(
    String category,
    String language,
    int year,
    int month,
  ) {
    final mm = month.toString().padLeft(2, '0');
    return 'trending-$category-$language-$year-$mm';
  }

  static String trendingMonthLabel(int month) => _monthNames[month - 1];

  static ({String category, String language, int year, int month})?
  parseTrendingCollectionId(String id) {
    if (!id.startsWith('trending-')) return null;
    final parts = id.split('-');
    if (parts.length != 5) return null;
    final category = parts[1];
    final language = parts[2];
    if (trendingRadioCategoryById(category) == null) return null;
    if (language != 'all' && !trendingRadioLanguages.contains(language)) {
      return null;
    }
    final year = int.tryParse(parts[3]);
    final month = int.tryParse(parts[4]);
    if (year == null || month == null || month < 1 || month > 12) return null;
    return (category: category, language: language, year: year, month: month);
  }

  List<RadioTrackSeed> _trendingLanguageSeeds(
    String category,
    String language,
    int year,
    int month,
  ) {
    final id = trendingCollectionId(category, language, year, month);
    final live = _liveTrendingSeeds[id] ?? const <RadioTrackSeed>[];
    final curated =
        trendingRadioCurations[category]?[year]?[month]?[language] ??
        const <RadioTrackSeed>[];
    final seeds = [...live, ...curated];
    if (seeds.isEmpty) return const [];
    final blocked = _blockedSongKeys(category, language, year, month);
    final seen = <String>{};
    return [
      for (final seed in seeds)
        if (!blocked.contains(_songNameKey(seed.title, seed.artist)) &&
            seen.add(_songNameKey(seed.title, seed.artist)))
          seed,
    ];
  }

  static String _songNameKey(String title, String artist) =>
      '${title.toLowerCase().trim()}|${artist.toLowerCase().trim()}';

  /// Raw songs of one collection, ignoring duplicate ownership.
  List<RadioTrackSeed> _collectionSeedSource(
    String category,
    String language,
    int year,
    int month,
  ) {
    final id = trendingCollectionId(category, language, year, month);
    final existing = _trendingCollections[id];
    if (existing != null && existing.songs.isNotEmpty) {
      return [
        for (final song in existing.songs)
          RadioTrackSeed(song.title, song.artist),
      ];
    }
    final live = _liveTrendingSeeds[id] ?? const <RadioTrackSeed>[];
    final curated =
        trendingRadioCurations[category]?[year]?[month]?[language] ??
        const <RadioTrackSeed>[];
    return [...live, ...curated];
  }

  Set<({int year, int month})> _categoryPeriods(String categoryId) {
    final periods = <({int year, int month})>{};
    final years = trendingRadioCurations[categoryId] ?? const {};
    for (final year in years.keys) {
      for (final month in years[year]!.keys) {
        periods.add((year: year, month: month));
      }
    }
    for (final id in _trendingCollections.keys) {
      final parsed = parseTrendingCollectionId(id);
      if (parsed != null && parsed.category == categoryId) {
        periods.add((year: parsed.year, month: parsed.month));
      }
    }
    for (final id in _liveTrendingSeeds.keys) {
      final parsed = parseTrendingCollectionId(id);
      if (parsed != null && parsed.category == categoryId) {
        periods.add((year: parsed.year, month: parsed.month));
      }
    }
    return periods;
  }

  /// Song keys that belong to a higher-priority collection: every earlier
  /// category, newer months of the same category, and earlier languages of the
  /// same month. A song shows only once across all months and years.
  Set<String> _blockedSongKeys(
    String categoryId,
    String language,
    int year,
    int month,
  ) {
    final keys = <String>{};
    final categoryIndex = trendingRadioCategories.indexWhere(
      (category) => category.id == categoryId,
    );
    if (categoryIndex < 0) return keys;
    final languageIndex = trendingRadioLanguages.indexOf(language);
    for (var ci = 0; ci <= categoryIndex; ci++) {
      final cid = trendingRadioCategories[ci].id;
      for (final period in _categoryPeriods(cid)) {
        final sameCategory = ci == categoryIndex;
        final samePeriod =
            sameCategory && period.year == year && period.month == month;
        final newerPeriod =
            sameCategory && period.year * 12 + period.month > year * 12 + month;
        if (sameCategory && !samePeriod && !newerPeriod) continue;
        for (var li = 0; li < trendingRadioLanguages.length; li++) {
          if (samePeriod && languageIndex >= 0 && li >= languageIndex) {
            continue;
          }
          final lang = trendingRadioLanguages[li];
          for (final seed in _collectionSeedSource(
            cid,
            lang,
            period.year,
            period.month,
          )) {
            keys.add(_songNameKey(seed.title, seed.artist));
          }
        }
      }
    }
    return keys;
  }

  RadioStation _withoutBlockedSongs(Set<String> blocked, RadioStation station) {
    if (blocked.isEmpty) return station;
    final songs = [
      for (final song in station.songs)
        if (!blocked.contains(_songNameKey(song.title, song.artist))) song,
    ];
    if (songs.length == station.songs.length) return station;
    return RadioStation(
      id: station.id,
      title: station.title,
      artistName: station.artistName,
      subtitle: station.subtitle,
      backgroundColor: station.backgroundColor,
      gradientColors: station.gradientColors,
      avatarUrls: station.avatarUrls,
      songs: songs,
      heroImageUrl: station.heroImageUrl,
      updatedAt: station.updatedAt,
    );
  }

  Future<List<RadioTrackSeed>> _fetchLiveSeeds(
    String query,
    String region,
  ) async {
    final override = debugLiveTrendsFetcher;
    if (override != null) return override(query, region);
    try {
      final hits = await _enrichment.searchYouTubeSongs(
        query,
        region: region,
        limit: 40,
      );
      final seeds = <RadioTrackSeed>[];
      final seen = <String>{};
      for (final hit in hits) {
        if (!_looksLikeSongHit(hit)) continue;
        final title = hit.title.trim();
        final artist = hit.artist.trim().isEmpty
            ? 'Various Artists'
            : hit.artist.trim();
        if (!seen.add(_songNameKey(title, artist))) continue;
        seeds.add(
          RadioTrackSeed(
            title,
            artist,
            duration: hit.durationSeconds > 0
                ? Duration(seconds: hit.durationSeconds)
                : const Duration(minutes: 3, seconds: 30),
          ),
        );
        if (seeds.length >= 30) break;
      }
      return seeds;
    } catch (_) {
      return const [];
    }
  }

  /// Fetches live trending songs for the current month from YouTube search.
  /// Each collection runs two queries so it can reach 20+ songs.
  Future<void> _refreshLiveTrendingSeeds(DateTime now) async {
    final monthYear = '${_monthNames[now.month - 1]} ${now.year}';
    final specs =
        <({String category, String language, String query, String region})>[
          (
            category: 'tiktok',
            language: 'en',
            query: 'tiktok viral dance songs $monthYear',
            region: 'US',
          ),
          (
            category: 'tiktok',
            language: 'en',
            query: 'trending tiktok songs $monthYear',
            region: 'US',
          ),
          (
            category: 'tiktok',
            language: 'tl',
            query: 'tagalog tiktok viral songs $monthYear',
            region: 'PH',
          ),
          (
            category: 'tiktok',
            language: 'tl',
            query: 'opm tiktok viral songs $monthYear',
            region: 'PH',
          ),
          (
            category: 'movie',
            language: 'en',
            query: 'trending movie soundtrack songs $monthYear',
            region: 'US',
          ),
          (
            category: 'movie',
            language: 'en',
            query: 'popular movie soundtrack songs $monthYear',
            region: 'US',
          ),
          (
            category: 'movie',
            language: 'tl',
            query: 'filipino movie soundtrack songs $monthYear',
            region: 'PH',
          ),
          (
            category: 'movie',
            language: 'tl',
            query: 'tagalog movie theme songs $monthYear',
            region: 'PH',
          ),
          (
            category: 'throwback',
            language: 'en',
            query: 'throwback viral songs $monthYear',
            region: 'US',
          ),
          (
            category: 'throwback',
            language: 'en',
            query: 'classic throwback songs $monthYear',
            region: 'US',
          ),
          (
            category: 'throwback',
            language: 'tl',
            query: 'tagalog throwback viral songs $monthYear',
            region: 'PH',
          ),
          (
            category: 'throwback',
            language: 'tl',
            query: 'opm throwback viral songs $monthYear',
            region: 'PH',
          ),
        ];
    List<List<RadioTrackSeed>> batches;
    try {
      batches = await Future.wait([
        for (final spec in specs) _fetchLiveSeeds(spec.query, spec.region),
      ]).timeout(const Duration(seconds: 8));
    } on TimeoutException {
      return;
    }
    final next = <String, List<RadioTrackSeed>>{};
    final seenByCollection = <String, Set<String>>{};
    for (var i = 0; i < specs.length; i++) {
      if (batches[i].isEmpty) continue;
      final spec = specs[i];
      final id = trendingCollectionId(
        spec.category,
        spec.language,
        now.year,
        now.month,
      );
      final merged = next.putIfAbsent(id, () => <RadioTrackSeed>[]);
      final seen = seenByCollection.putIfAbsent(id, () => <String>{});
      for (final seed in batches[i]) {
        if (merged.length >= 30) break;
        if (seen.add(_songNameKey(seed.title, seed.artist))) merged.add(seed);
      }
    }
    if (next.isEmpty) return;
    _liveTrendingSeeds
      ..clear()
      ..addAll(next);
    _liveTrendingSyncedAt = now;
  }

  String _trendingCollectionTitle(
    TrendingRadioCategory category,
    String language,
    int year,
    int month,
  ) {
    final monthName = _monthNames[month - 1];
    if (language == 'all') return '${category.name} \u00b7 $monthName $year';
    final label = trendingRadioLanguageLabel(language);
    return '${category.name} ($label) \u00b7 $monthName $year';
  }

  RadioStation _buildTrendingCollectionStation({
    required TrendingRadioCategory category,
    required String language,
    required int year,
    required int month,
    required List<RadioTrackSeed> seeds,
    DateTime? updatedAt,
  }) {
    final id = trendingCollectionId(category.id, language, year, month);
    final accent = category.gradientColors.first;
    final monthName = _monthNames[month - 1];
    return RadioStation(
      id: id,
      title: _trendingCollectionTitle(category, language, year, month),
      artistName: '${category.name} $year',
      subtitle:
          '${category.subtitle} \u00b7 $monthName $year \u00b7 ${seeds.length} tracks',
      backgroundColor: accent,
      gradientColors: category.gradientColors,
      songs: _songsFromSeeds(seeds, idPrefix: id, accent: accent),
      updatedAt: updatedAt ?? _clock(),
    );
  }

  /// One monthly collection. `all` merges the stored English and Tagalog
  /// collections so the merged list stays in step with archived snapshots.
  RadioStation? getTrendingCollection(
    String categoryId,
    String language,
    int year,
    int month,
  ) {
    final category = trendingRadioCategoryById(categoryId);
    if (category == null || month < 1 || month > 12) return null;
    if (language == 'all') {
      final parts = <RadioStation>[
        for (final lang in trendingRadioLanguages)
          ?getTrendingCollection(categoryId, lang, year, month),
      ];
      if (parts.isEmpty) return null;
      final songs = dedupeSongs(parts.expand((s) => s.songs));
      DateTime? newest;
      for (final part in parts) {
        final at = part.updatedAt;
        if (at != null && (newest == null || at.isAfter(newest))) newest = at;
      }
      return RadioStation(
        id: trendingCollectionId(categoryId, 'all', year, month),
        title: _trendingCollectionTitle(category, 'all', year, month),
        artistName: '${category.name} $year',
        subtitle:
            '${category.subtitle} \u00b7 ${_monthNames[month - 1]} $year \u00b7 '
            '${songs.length} tracks',
        backgroundColor: category.gradientColors.first,
        gradientColors: category.gradientColors,
        songs: songs,
        updatedAt: newest,
      );
    }
    if (!trendingRadioLanguages.contains(language)) return null;
    final id = trendingCollectionId(categoryId, language, year, month);
    final existing = _trendingCollections[id];
    if (existing != null && existing.songs.isNotEmpty) {
      return _withoutBlockedSongs(
        _blockedSongKeys(categoryId, language, year, month),
        existing,
      );
    }
    final seeds = _trendingLanguageSeeds(categoryId, language, year, month);
    if (seeds.isEmpty) return null;
    return _buildTrendingCollectionStation(
      category: category,
      language: language,
      year: year,
      month: month,
      seeds: seeds,
    );
  }

  /// Every available collection, newest month first.
  List<RadioStation> getTrendingCollections({
    String? category,
    String? language,
  }) {
    final categories = category == null
        ? trendingRadioCategories
        : [?trendingRadioCategoryById(category)];
    final languages = language == null
        ? ['all', ...trendingRadioLanguages]
        : [language];
    final months = <({String category, int year, int month})>[];
    final seen = <String>{};
    void addMonth(String categoryId, int year, int month) {
      if (seen.add('$categoryId-$year-$month')) {
        months.add((category: categoryId, year: year, month: month));
      }
    }

    for (final c in categories) {
      final years = trendingRadioCurations[c.id] ?? const {};
      for (final year in years.keys) {
        for (final month in years[year]!.keys) {
          addMonth(c.id, year, month);
        }
      }
    }
    for (final id in _trendingCollections.keys) {
      final parsed = parseTrendingCollectionId(id);
      if (parsed == null) continue;
      if (!categories.any((c) => c.id == parsed.category)) continue;
      addMonth(parsed.category, parsed.year, parsed.month);
    }
    for (final id in _liveTrendingSeeds.keys) {
      final parsed = parseTrendingCollectionId(id);
      if (parsed == null) continue;
      if (!categories.any((c) => c.id == parsed.category)) continue;
      addMonth(parsed.category, parsed.year, parsed.month);
    }
    months.sort((a, b) {
      final aKey = a.year * 12 + a.month;
      final bKey = b.year * 12 + b.month;
      return bKey.compareTo(aKey);
    });
    final result = <RadioStation>[];
    for (final entry in months) {
      for (final lang in languages) {
        final station = getTrendingCollection(
          entry.category,
          lang,
          entry.year,
          entry.month,
        );
        if (station != null && station.songs.isNotEmpty) result.add(station);
      }
    }
    return result;
  }

  /// Rebuilds monthly collections from curated seeds, saves changed ones, then
  /// pushes changes to Firestore and pulls remote copies when their TTL is due.
  /// Past months keep their saved archive. Never touches the audio player.
  Future<void> syncTrendingCollections({bool force = false}) async {
    if (_trendingSyncInProgress) return;
    _trendingSyncInProgress = true;
    try {
      final now = _clock();
      final liveDue =
          force ||
          _liveTrendingSyncedAt == null ||
          now.difference(_liveTrendingSyncedAt!) >= tiktokTrendRefreshTtl;
      if (liveDue) await _refreshLiveTrendingSeeds(now);
      var localChanged = false;
      final pendingPush = <String, Map<String, dynamic>>{
        ..._pendingCollectionPushes,
      };
      for (final category in trendingRadioCategories) {
        final months = <({int year, int month})>{};
        final years = trendingRadioCurations[category.id] ?? const {};
        for (final year in years.keys) {
          for (final month in years[year]!.keys) {
            months.add((year: year, month: month));
          }
        }
        for (final id in _trendingCollections.keys) {
          final parsed = parseTrendingCollectionId(id);
          if (parsed != null && parsed.category == category.id) {
            months.add((year: parsed.year, month: parsed.month));
          }
        }
        for (final id in _liveTrendingSeeds.keys) {
          final parsed = parseTrendingCollectionId(id);
          if (parsed != null && parsed.category == category.id) {
            months.add((year: parsed.year, month: parsed.month));
          }
        }
        for (final entry in months) {
          final isCurrentMonth =
              entry.year == now.year && entry.month == now.month;
          for (final language in trendingRadioLanguages) {
            final seeds = _trendingLanguageSeeds(
              category.id,
              language,
              entry.year,
              entry.month,
            );
            if (seeds.isEmpty) continue;
            final id = trendingCollectionId(
              category.id,
              language,
              entry.year,
              entry.month,
            );
            final existing = _trendingCollections[id];
            // Older months stay frozen once saved.
            if (!isCurrentMonth &&
                existing != null &&
                existing.songs.isNotEmpty) {
              continue;
            }
            final station = _buildTrendingCollectionStation(
              category: category,
              language: language,
              year: entry.year,
              month: entry.month,
              seeds: seeds,
              updatedAt: existing?.updatedAt ?? now,
            );
            if (existing != null && _sameTikTokStation(existing, station)) {
              continue;
            }
            _trendingCollections[id] = station;
            localChanged = true;
            pendingPush[id] = _trendingCollectionCloudDoc(
              station,
              category.id,
              language,
              entry.year,
              entry.month,
            );
          }
        }
      }
      if (localChanged) _notifyCollectionsChanged();

      final cloud = CloudRadioCollectionService.instance;
      if (pendingPush.isNotEmpty) {
        final pushed = await cloud.pushCollections(pendingPush);
        if (pushed) {
          _pendingCollectionPushes.clear();
        } else {
          // Keep the failed collections queued for the next sync.
          _pendingCollectionPushes
            ..clear()
            ..addAll(pendingPush);
        }
      }

      final dueCategories = <String>{};
      for (final category in trendingRadioCategories) {
        if (!force) {
          final lastSync = _trendingCollectionSyncAt[category.id];
          final ttl = category.id == 'tiktok'
              ? tiktokTrendRefreshTtl
              : trendingRefreshTtl;
          if (lastSync != null &&
              now.difference(DateTime.fromMillisecondsSinceEpoch(lastSync)) <
                  ttl) {
            continue;
          }
        }
        dueCategories.add(category.id);
      }
      if (dueCategories.isEmpty) {
        if (localChanged) await _persistTrendingCollections();
        return;
      }
      final remote = await cloud.pullCollections();
      var merged = false;
      if (remote != null && remote.isNotEmpty) {
        merged = mergeRemoteTrendingCollections(
          remote,
          categories: dueCategories,
        );
      }
      // Only a successful read advances the pull timestamp; a failed read is
      // retried on the next sync.
      if (remote != null) {
        for (final id in dueCategories) {
          _trendingCollectionSyncAt[id] = now.millisecondsSinceEpoch;
        }
      }
      if (merged) _notifyCollectionsChanged();
      await _persistTrendingCollections();
    } finally {
      _trendingSyncInProgress = false;
    }
  }

  /// Adds remote collections and remote-only tracks to local state. Local
  /// collections and tracks are never removed.
  @visibleForTesting
  bool mergeRemoteTrendingCollections(
    Iterable<Map<String, dynamic>> docs, {
    Set<String>? categories,
  }) {
    var changed = false;
    for (final doc in docs) {
      final station = _stationFromTrendingDoc(doc);
      if (station == null) continue;
      final parsed = parseTrendingCollectionId(station.id);
      if (parsed == null) continue;
      if (categories != null && !categories.contains(parsed.category)) {
        continue;
      }
      final existing =
          _trendingCollections[station.id] ??
          getTrendingCollection(
            parsed.category,
            parsed.language,
            parsed.year,
            parsed.month,
          );
      if (existing == null) {
        _trendingCollections[station.id] = station;
        changed = true;
        continue;
      }
      final songs = dedupeSongs([...existing.songs, ...station.songs]);
      final existingAt =
          existing.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final remoteAt =
          station.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final remoteNewer = remoteAt.isAfter(existingAt);
      if (songs.length == existing.songs.length && !remoteNewer) continue;
      _trendingCollections[station.id] = RadioStation(
        id: existing.id,
        title: remoteNewer ? station.title : existing.title,
        artistName: existing.artistName,
        subtitle: existing.subtitle,
        backgroundColor: existing.backgroundColor,
        gradientColors: existing.gradientColors,
        avatarUrls: existing.avatarUrls,
        songs: songs,
        heroImageUrl: existing.heroImageUrl,
        updatedAt: remoteNewer ? station.updatedAt : existing.updatedAt,
      );
      changed = true;
    }
    return changed;
  }

  Map<String, dynamic> _trendingCollectionCloudDoc(
    RadioStation station,
    String categoryId,
    String language,
    int year,
    int month,
  ) {
    final addedAt =
        station.updatedAt?.millisecondsSinceEpoch ??
        _clock().millisecondsSinceEpoch;
    return {
      'id': station.id,
      'name': station.title,
      'category': categoryId,
      'language': language,
      'month': month,
      'year': year,
      'updated_at': addedAt,
      'tracks': [
        for (final song in station.songs)
          {
            'id': song.id,
            'title': song.title,
            'artist': song.artist,
            'duration_ms': song.duration.inMilliseconds,
            'source': 'curated',
            'release_year': year,
            'added_at': addedAt,
          },
      ],
    };
  }

  RadioStation? _stationFromTrendingDoc(Map<String, dynamic> doc) {
    final id = doc['id']?.toString() ?? '';
    final parsed = parseTrendingCollectionId(id);
    if (parsed == null || parsed.language == 'all') return null;
    final category = trendingRadioCategoryById(parsed.category);
    if (category == null) return null;
    final rawTracks = doc['tracks'];
    if (rawTracks is! List || rawTracks.isEmpty) return null;
    final accent = category.gradientColors.first;
    final songs = <Song>[];
    for (var i = 0; i < rawTracks.length; i++) {
      final track = rawTracks[i];
      if (track is! Map) continue;
      final title = track['title']?.toString().trim() ?? '';
      final artist = track['artist']?.toString().trim() ?? '';
      if (title.isEmpty || artist.isEmpty) continue;
      final rawId = track['id']?.toString() ?? '';
      final rawDuration = track['duration_ms'];
      songs.add(
        Song(
          id: rawId.isNotEmpty
              ? rawId
              : _stableSeedSongId(id, title, artist),
          title: title,
          artist: artist,
          album: title,
          duration: rawDuration is num && rawDuration > 0
              ? Duration(milliseconds: rawDuration.toInt())
              : const Duration(minutes: 3, seconds: 30),
          genre: 'Pop',
          imageUrl: '',
          gradientColors: [accent, accent.withValues(alpha: 0.8)],
          plays: '',
          lyrics: const [],
          isPreview: false,
        ),
      );
    }
    if (songs.isEmpty) return null;
    final updated = doc['updated_at'];
    final name = doc['name']?.toString() ?? '';
    return RadioStation(
      id: id,
      title: name.isNotEmpty
          ? name
          : _trendingCollectionTitle(
              category,
              parsed.language,
              parsed.year,
              parsed.month,
            ),
      artistName: '${category.name} ${parsed.year}',
      subtitle:
          doc['subtitle']?.toString() ??
          '${category.subtitle} \u00b7 ${_monthNames[parsed.month - 1]} '
              '${parsed.year} \u00b7 ${songs.length} tracks',
      backgroundColor: accent,
      gradientColors: category.gradientColors,
      songs: dedupeSongs(songs),
      updatedAt: updated is num
          ? DateTime.fromMillisecondsSinceEpoch(updated.toInt())
          : null,
    );
  }

  void _notifyCollectionsChanged() {
    collectionsRevision.value = collectionsRevision.value + 1;
  }

  Future<void> _persistTrendingCollections() async {
    try {
      await LocalDatabase.instance.setSetting(
        _trendingCollectionsCacheKey,
        jsonEncode({
          'collections': {
            for (final entry in _trendingCollections.entries)
              entry.key: entry.value.toMap(),
          },
          'syncAt': _trendingCollectionSyncAt,
        }),
      );
    } catch (e) {
      debugPrint('[RadioDiscoveryService] persist trending failed: $e');
    }
  }

  /// Artist pills shown above the Home feed.
  List<String> getQuickFilterArtists() {
    const preferred = <String>[
      'Flow G',
      'Bruno Mars',
      'VK Blanka',
      'Hev Abi',
      'Maki',
      'Tothapi',
      'Arthur Nery',
      'LANY',
    ];
    return [
      for (final name in preferred)
        if (findArtistPreset(name) != null) name,
    ];
  }

  /// The Home "Popular Radio" row. Alias of [getPopularRadios] with the
  /// provider-neutral name used by the dashboard.
  List<RadioStation> getPopularStations() => getPopularRadios();

  /// The Home "Recents" row. Recent plays come first; curated defaults fill
  /// the row when there is no listening history.
  List<RadioStation> getRecentStations() {
    if (_recentStations.isNotEmpty) return List.unmodifiable(_recentStations);
    return List.unmodifiable(_defaultRecentStations());
  }

  /// Rebuilds the Recents row from listening history and persists the result.
  Future<void> refreshRecentStations() async {
    final stations = <RadioStation>[];
    final seenIds = <String>{};
    _historyArtists = const [];

    void add(RadioStation station) {
      if (seenIds.add(station.id)) stations.add(station);
    }

    try {
      final db = LocalDatabase.instance;
      final userId = await db.getActiveSessionUserId();
      if (userId != null && userId.isNotEmpty) {
        final history = await db.getRecentListening(userId: userId, limit: 30);
        _historyArtists = _rankPresetArtists(history.map((e) => e.artist));
        for (final entry in history) {
          if (stations.length >= 6) break;
          final preset = findArtistPreset(entry.artist);
          final name = (preset?.name ?? entry.artist).trim();
          if (name.isEmpty) continue;
          add(_stationForArtist(name));
        }
      }
    } catch (e) {
      debugPrint('[RadioDiscoveryService] refreshRecentStations failed: $e');
    }

    for (final station in _defaultRecentStations()) {
      if (stations.length >= 8) break;
      add(station);
    }
    _recentStations = stations;
    unawaited(_persistRecentStations());
  }

  /// The Home "Recommended Stations" row: most-played artists first, then
  /// their collaborators, then curated defaults. Only artists with a curated
  /// preset are recommended, so unknown uploaders never become a station.
  List<RadioStation> getRecommendedStations() {
    const defaults = <String>[
      'Tothapi',
      'Maki',
      'Lola Amour',
      'Orange & Lemons',
      'Arthur Nery',
      'TJ Monterde',
    ];
    final names = <String>[
      ..._historyArtists,
      for (final name in _historyArtists)
        ...?findArtistPreset(name)?.collaborators,
      ...defaults,
    ];
    final presets = <String, RadioArtistPreset>{};
    for (final name in names) {
      if (presets.length >= 6) break;
      final preset = findArtistPreset(name);
      if (preset != null) presets[preset.slug] = preset;
    }
    return presets.values.map(_stationFromPreset).toList();
  }

  /// Preset artists found in [credits], ordered by how often they appear.
  List<String> _rankPresetArtists(Iterable<String> credits) {
    final plays = <String, int>{};
    for (final credit in credits) {
      for (final part in credit.split(',')) {
        final name = findArtistPreset(part.trim())?.name;
        if (name != null) plays[name] = (plays[name] ?? 0) + 1;
      }
    }
    return plays.keys.toList()..sort((a, b) => plays[b]!.compareTo(plays[a]!));
  }

  /// The Home "Your Top Mixes" row.
  List<DailyMix> getTopMixes() {
    return [
      for (var i = 0; i < radioMixPresets.length; i++)
        _mixFromPreset(radioMixPresets[i]),
    ];
  }

  /// Resolves a curated daily/top mix from its `dailymix-<id>` playlist id.
  DailyMix? findMixById(String playlistId) {
    if (!playlistId.startsWith('dailymix-')) return null;
    for (final mix in [...getDailyMixes(), ...getTopMixes()]) {
      if ('dailymix-${mix.id}' == playlistId) return mix;
    }
    return null;
  }

  /// Stations similar to [artistName] for the "More like" row.
  ///
  /// Empty input falls back to `Hev Abi`, matching the dashboard default.
  /// Extra cards are restricted to the same genre as the seed preset so
  /// unrelated genres (e.g. Hip-Hop under a J-Pop artist) never leak in.
  List<RadioStation> getMoreLikeStations(String artistName) {
    final trimmed = artistName.trim();
    final seed = findArtistPreset(trimmed.isEmpty ? 'Hev Abi' : trimmed);
    final seedName = seed?.name ?? (trimmed.isEmpty ? 'Hev Abi' : trimmed);
    final stations = <RadioStation>[_stationForArtist(seedName)];
    final seen = <String>{stations.first.id};

    final seedGenre = seed?.genre.toLowerCase().trim();
    final candidates = <String>[
      ...?seed?.collaborators,
      if (seedGenre != null && seedGenre.isNotEmpty)
        for (final preset in radioArtistPresets)
          if (preset.genre.toLowerCase().trim() == seedGenre) preset.name,
    ];
    for (final name in candidates) {
      if (stations.length >= 8) break;
      if (artistNamesMatch(name, seedName)) continue;
      final station = _stationForArtist(name);
      if (seen.add(station.id)) stations.add(station);
    }
    return stations;
  }

  /// True when [query] asks for new/latest music rather than an artist.
  static bool isNewReleaseQuery(String query) =>
      _newReleaseQueryPattern.hasMatch(query.trim());

  /// The Home "New Releases Radio" station. Falls back to curated recent
  /// releases until the YouTube search completes or when offline.
  RadioStation getNewReleaseStation() {
    return _cachedNewReleaseRadio ?? _fallbackNewReleaseRadio();
  }

  /// Searches YouTube for this month's new Tagalog and English releases,
  /// caches the resulting station and persists it for [newReleaseCacheTtl].
  Future<RadioStation> fetchNewReleaseStation({bool force = false}) async {
    final cached = _cachedNewReleaseRadio;
    if (!force &&
        cached != null &&
        cached.songs.isNotEmpty &&
        _isNewReleaseCacheFresh(cached)) {
      return cached;
    }
    try {
      final now = DateTime.now();
      const months = [
        'January',
        'February',
        'March',
        'April',
        'May',
        'June',
        'July',
        'August',
        'September',
        'October',
        'November',
        'December',
      ];
      final monthYear = '${months[now.month - 1]} ${now.year}';
      final hits = <YouTubeSearchHit>[];
      final seen = <String>{};
      const target = expandedStationTrackLimit;
      // Run extra queries until the station reaches the same track limit as
      // other radio stations, instead of stopping at one 12-hit search.
      for (final (query, region) in [
        ('Tagalog new songs $monthYear', 'PH'),
        ('OPM new songs $monthYear', 'PH'),
        ('Filipino new releases $monthYear', 'PH'),
        ('new US English songs $monthYear', 'US'),
        ('new pop songs $monthYear', 'US'),
        ('new songs this week $monthYear', 'US'),
      ]) {
        if (hits.length >= target) break;
        try {
          final results = await _enrichment.searchYouTubeSongs(
            query,
            region: region,
            limit: target,
          );
          for (final hit in results) {
            if (_looksLikeSongHit(hit) && seen.add(hit.videoId)) {
              hits.add(hit);
            }
          }
        } catch (e) {
          debugPrint(
            '[RadioDiscoveryService] new release query "$query" failed: $e',
          );
        }
      }
      if (hits.isEmpty) return cached ?? _fallbackNewReleaseRadio();
      final station = _buildNewReleaseStation(hits.take(target).toList(), now);
      if (station.songs.isEmpty) {
        return cached ?? _fallbackNewReleaseRadio();
      }
      _cachedNewReleaseRadio = station;
      unawaited(_persistNewReleaseStation(station));
      return station;
    } catch (e) {
      debugPrint('[RadioDiscoveryService] fetchNewReleaseStation failed: $e');
      return cached ?? _fallbackNewReleaseRadio();
    }
  }

  /// Resolves any radio station (popular, new releases, OPM, global, dynamic
  /// searches or curated) from its station id or `radio-<id>` playlist id.
  RadioStation? findStationById(String playlistId) {
    final slug = playlistId.startsWith('radio-')
        ? playlistId.substring('radio-'.length)
        : playlistId;
    final hydrated = _radioCache['hydrated:$slug'];
    if (hydrated != null && hydrated.songs.isNotEmpty) return hydrated;
    if (slug.startsWith('artist-')) {
      final artistSlug = slug.substring('artist-'.length);
      for (final preset in radioArtistPresets) {
        if (preset.slug == artistSlug) return _stationFromPreset(preset);
      }
    }
    for (final preset in [blackCloverRadioPreset, twoThousandsRadioPreset]) {
      if (slug == preset.id) return _stationFromStationPreset(preset);
    }
    bool matches(RadioStation r) =>
        r.id == playlistId || 'radio-${r.id}' == playlistId;
    final candidates = <RadioStation>[
      ..._cachedTrendingRadios,
      ..._cachedOpmRadios,
      ..._cachedGlobalRadios,
      ..._radioCache.values,
      ...getPopularRadios(),
      ...getRecommendedStations(),
      ...getRecentStations(),
      ...getTikTokTrendingStations(),
      ...getTrendingCollections(),
    ];
    for (final station in candidates) {
      if (matches(station)) return station;
    }
    return null;
  }

  bool _isNewReleaseCacheFresh(RadioStation station) {
    final updated = station.updatedAt;
    if (updated == null) return false;
    return DateTime.now().difference(updated) < newReleaseCacheTtl;
  }

  // Cyrillic, Greek, Armenian, Hebrew, Arabic, Devanagari, Thai, CJK, Hangul,
  // Georgian, Ethiopic and Vietnamese-only letters are never Tagalog or
  // English.
  static final RegExp _nonLatinTitle = RegExp(
    r'[\u0370-\u03FF\u0400-\u04FF\u0530-\u058F\u0590-\u05FF\u0600-\u06FF'
    r'\u0900-\u097F\u0E00-\u0E7F\u10A0-\u10FF\u1200-\u137F'
    r'\u3040-\u30FF\u4E00-\u9FFF\uAC00-\uD7AF'
    r'\u0102\u0103\u0110\u0111\u01A0\u01A1\u01AF\u01B0\u1EA0-\u1EF9]',
  );

  // Chart, compilation and listicle uploads that YouTube Music lists as songs.
  static final RegExp _nonSongTitle = RegExp(
    r"\b(hits|nonstop|non-stop|mix|mixes|medley|top\s*(songs?|tracks?|\d+)|greatest|best\s*of|of\s*the\s*week|weekly|books?|reading\s*list|judge|icc|meditation|playlist|compilation|podcast|karaoke|charts?|billboard|opm)\b",
    caseSensitive: false,
  );

  // Uploader/compilation channels styled as artists; original artists are
  // individual names, not hits/viral/playlist channels.
  static final RegExp _compilationChannel = RegExp(
    r'\b(hits|viral|nonstop|non-stop|playlist|compilation|sounds|official|channel|karaoke|charts?|various\s+artists|opm)\b',
    caseSensitive: false,
  );

  // Distinctive Latin-script words from Zulu/Xhosa/Southern African,
  // Indonesian/Malay, Spanish, Portuguese, French, German, Italian and
  // romanized Korean titles that pass the non-Latin guard. Only words/phrases
  // that are not English or Tagalog are listed, so local releases stay intact.
  static final RegExp _foreignLanguageTitle = RegExp(
    r'\b(?:ubuhlungu|esidlule|esidule|kubo|elinye|ithuba|uthando|thando|'
    r'ngiyakuthanda|ngiyazifela|ngiyabonga|sawubona|mzansi|tsotsi|kwaito|'
    r'amapiano|gqom|maskandi|isicathamiya|indlovu|isibaya|umlilo|amanzi|'
    r'inhliziyo|umphefumulo|ukuthula|inyanga|usisi|bhuti|shaya|petronella|'
    r'yebo|snokonoko|lisuan|malasmas|tolak|tuduhan|penyebar|hoaks|sambom|'
    r'yang|tidak|bukan|kamu|kangen|rindu|cinta|malam|siang|pagi|sore|senja|'
    r'hujan|matahari|bintang|bulan|tanpa|dengan|untuk|kepada|sudah|belum|'
    r'harus|ingin|jangan|bilang|pergi|pulang|datang|tinggal|menunggu|'
    r'kehilangan|kisah|cerita|tentang|karena|tetapi|bagaimana|mengapa|'
    r'kenapa|siapa|semua|selalu|masih|hanya|sangat|terlalu|mencintai|'
    r'merindukan|sendiri|bersama|selamanya|bahagia|sedih|jatuh|terbang|'
    r'melayang|berhenti|kembali|menjadi|adalah|ialah|telah|sedang|boleh|'
    r'hidup|dunia|cahaya|tanah|rumah|jalan|kota|desa|nama|orang|teman|'
    r'sahabat|kekasih|pacar|kakak|adik|keluarga|'
    r'te quiero|te amo|mi amor|sin ti|contigo|b[eé]same|mi vida|mi cielo|'
    r'te extraño|coraz[oó]n|corazones|canci[oó]n|canciones|porque|cuando|'
    r'donde|quiero|quieres|siento|dime|noche|siempre|nunca|feliz|triste|'
    r'recuerdos|recuerdo|sue[ñn]os|sue[ñn]o|mañana|l[aá]grimas|bailar|'
    r'bailando|estrella|estrellas|'
    r'saudade|cora[cç][aã]o|paix[aã]o|n[aã]o|meu amor|beijo|beijos|'
    r"pourquoi|toujours|jamais|mon amour|je t['’]aime|avec toi|l['’]amour|"
    r"d['’]amour|chanson|bonjour|au revoir|r[eê]ve|r[eê]ver|coeur|cœur|"
    r'sans toi|ma vie|tellement|'
    r'ich liebe dich|mein herz|dein herz|f[uü]r dich|f[uü]r mich|nicht|'
    r'ich bin|du bist|himmel|nacht|allein|tr[aä]ume|tr[aä]umen|meine liebe|'
    r'vermiss dich|'
    r'ti amo|amore mio|per sempre|senza te|vorrei|baciami|cuore|notte|'
    r'sogni|sogno|'
    r'sarang\w*|geudae|yeongwonhi|hajima|naneun|jennie|oppa|unnie|noona|'
    r'sunbae|hoobae|'
    r'amanxeba|stofoza|stofo|botshelo|ntombi|umama|ubaba|inkosi|isithandwa|'
    r'ngithanda|ngifuna|ngicela|yini|kanjani|trechyson|'
    r'sahiba|sajna|sajni|laavan|lagan|ishq|mohabbat|dilbar|jatt|pind|'
    r'yaar|rabba|maula|khuda|bewafa|qawwali|bhangra|garba|mahiya|'
    r'heeriye|channa|sajjan|despacito)\b',
    caseSensitive: false,
  );

  // Artist names from foreign music markets that release Latin-script,
  // English-looking titles; these pass title-only checks.
  static final RegExp _foreignArtistName = RegExp(
    r"\b(?:nyoliwala|dhanda|rikhari|sandlas|ravichander|anirudh|namr|"
    r"sami['’]?kay|chanty|plg|blackpink|jennie|bts|twice|aespa|newjeans|"
    r'le\s+sserafim|enhypen|itzy|\(g\)i-dle|babymonster|k-pop|kpop|'
    r'khuzani|amatycooler|bongo\s+maffin|sambom|'
    r'diljit|dosanjh|arijit|jubin|nautiyal|kakkar|ghoshal|nigam|aslam|'
    r'rahman|badshah|moosewala|dhillon|aujla|amrit\s+maan|harrdy\s+sandhu|'
    r'punjabi|bollywood|tollywood|kollywood|'
    r'fonsi|bad\s+bunny|j\s+balvin|maluma|karol\s+g|ozuna|shakira|'
    r'molly\s+vx)\b',
    caseSensitive: false,
  );

  bool _looksLikeSongHit(YouTubeSearchHit hit) {
    if (hit.videoId.trim().isEmpty) return false;
    return isAllowedNewReleaseSong(
      hit.title,
      hit.durationSeconds,
      artist: hit.artist,
    );
  }

  /// True for a playable Tagalog/English song title, false for podcasts,
  /// meditations, listicles, chart/compilation uploads and foreign titles.
  /// Shared with persisted playlist/queue cleanup so old rows are judged by
  /// the same rules as fresh searches.
  static bool isAllowedNewReleaseSong(
    String title,
    int durationSeconds, {
    String artist = '',
  }) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return false;
    // Song-length guard: rejects shorts, unknown-length uploads, long
    // meditations, podcasts and mixes.
    if (durationSeconds < 45 || durationSeconds > 15 * 60) return false;
    if (artist.isNotEmpty &&
        (_compilationChannel.hasMatch(artist) ||
            _nonLatinTitle.hasMatch(artist) ||
            _foreignLanguageTitle.hasMatch(artist) ||
            _foreignArtistName.hasMatch(artist))) {
      return false;
    }
    if (_nonLatinTitle.hasMatch(trimmed) ||
        _foreignLanguageTitle.hasMatch(trimmed) ||
        _foreignArtistName.hasMatch(trimmed) ||
        _nonSongTitle.hasMatch(trimmed)) {
      return false;
    }
    final lower = trimmed.toLowerCase();
    for (final noise in const [
      'playlist',
      'compilation',
      'mashup',
      'reaction',
      '#shorts',
      'meditation',
      'podcast',
      'audiobook',
      'audio book',
      'book',
      'white noise',
      'rain sounds',
      'asmr',
      'sermon',
      'judge',
      'court hearing',
    ]) {
      if (lower.contains(noise)) return false;
    }
    // shortcut: language is enforced by the Tagalog/US English search queries
    // plus a word/script blocklist, not a language detector; unlisted
    // Latin-script foreign titles can still slip through until one is added.
    return true;
  }

  RadioStation _restoreNewReleaseStation(RadioStation station) {
    const prefix = 'radio-newrelease-';
    final songs = <Song>[];
    for (final song in station.songs) {
      if (!isAllowedNewReleaseSong(
        song.title,
        song.duration.inSeconds,
        artist: song.artist,
      )) {
        continue;
      }
      if (song.id.startsWith(prefix)) {
        song.youtubeVideoId = song.id.substring(prefix.length);
      }
      songs.add(song);
    }
    return RadioStation(
      id: station.id,
      title: station.title,
      artistName: station.artistName,
      subtitle: station.subtitle,
      backgroundColor: station.backgroundColor,
      gradientColors: station.gradientColors,
      avatarUrls: station.avatarUrls,
      songs: songs,
      heroImageUrl: station.heroImageUrl,
      updatedAt: station.updatedAt,
    );
  }

  RadioStation _fallbackNewReleaseRadio() {
    return RadioStation(
      id: newReleaseStationId,
      title: 'New Releases',
      artistName: '',
      subtitle: 'Fresh Tagalog and English drops this month',
      backgroundColor: const Color(0xFF7C3AED),
      gradientColors: const [Color(0xFF7C3AED), Color(0xFFEC4899)],
      songs: getRecentDiscoveryReleases(),
    );
  }

  RadioStation _buildNewReleaseStation(
    List<YouTubeSearchHit> hits,
    DateTime now,
  ) {
    const accent = Color(0xFF7C3AED);
    final songs = <Song>[];
    for (final hit in hits) {
      final title = hit.title.trim();
      final artist = hit.artist.trim().isEmpty
          ? 'Various Artists'
          : hit.artist.trim();
      songs.add(
        Song(
          id: 'radio-newrelease-${hit.videoId}',
          title: title,
          artist: artist,
          album: title,
          duration: Duration(seconds: hit.durationSeconds),
          genre: 'New Release',
          imageUrl: 'https://i.ytimg.com/vi/${hit.videoId}/hqdefault.jpg',
          gradientColors: const [accent, Color(0xFFEC4899)],
          plays: '',
          lyrics: const [],
          youtubeVideoId: hit.videoId,
          isPreview: false,
        ),
      );
    }
    final deduped = dedupeSongs(songs);
    return RadioStation(
      id: newReleaseStationId,
      title: 'New Releases',
      artistName: '',
      subtitle: 'Fresh Tagalog and English drops this month',
      backgroundColor: accent,
      gradientColors: const [Color(0xFF7C3AED), Color(0xFFEC4899)],
      avatarUrls: deduped.take(3).map((s) => s.imageUrl).toList(),
      songs: deduped,
      heroImageUrl: deduped.isNotEmpty ? deduped.first.imageUrl : '',
      updatedAt: now,
    );
  }

  Future<void> _persistNewReleaseStation(RadioStation station) async {
    try {
      await LocalDatabase.instance.setSetting(
        _newReleaseCacheKey,
        jsonEncode(station.toMap()),
      );
    } catch (_) {}
  }

  /// Generates a station from a free-text query. Returns null for an empty
  /// query, and a curated fallback station when the catalog is unavailable.
  Future<RadioStation?> searchArtistRadio(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return null;
    try {
      final station = await searchSpotifyRadio(trimmed);
      if (station.songs.isEmpty) return _stationForArtist(trimmed);
      return station;
    } catch (e) {
      debugPrint(
        '[RadioDiscoveryService] searchArtistRadio fallback for "$trimmed": $e',
      );
      return _stationForArtist(trimmed);
    }
  }

  /// Records that a station was played: updates the "More like" seed and the
  /// Recents row. Only metadata/ids are cached, never audio.
  Future<void> recordStationPlayed(RadioStation station) async {
    final artist = station.artistName.trim();
    if (artist.isNotEmpty) _lastPlayedArtist = artist;
    _recentStations = [
      station,
      ..._recentStations.where((s) => s.id != station.id),
    ].take(8).toList();
    unawaited(_persistRecentStations());
    try {
      final db = LocalDatabase.instance;
      if (_lastPlayedArtist.isNotEmpty) {
        await db.setSetting('last_played_artist', _lastPlayedArtist);
      }
    } catch (_) {}
  }

  Future<void> _persistRecentStations() async {
    try {
      await LocalDatabase.instance.setSetting(
        'cached_recent_stations',
        jsonEncode(_recentStations.map((s) => s.toMap()).toList()),
      );
    } catch (_) {}
  }

  List<RadioStation> _defaultRecentStations() {
    final stations = <RadioStation>[];
    for (final name in defaultRecentStationNames) {
      if (name == 'Black Clover OP') {
        stations.add(_stationFromStationPreset(blackCloverRadioPreset));
      } else if (name == '2000s') {
        stations.add(_stationFromStationPreset(twoThousandsRadioPreset));
      } else {
        final preset = findArtistPreset(name);
        if (preset != null) stations.add(_stationFromPreset(preset));
      }
    }
    return stations;
  }

  RadioStation _stationForArtist(String name) {
    final preset = findArtistPreset(name);
    if (preset != null) return _stationFromPreset(preset);
    return buildArtistRadio(
      artistName: name,
      existingSongs: _curatedSongPool(),
    );
  }

  /// Returns the allowed artist names (main artist + declared collaborators)
  /// used to keep curated and live station tracks strictly on-topic.
  List<String> allowedArtistsForStation(RadioStation station) {
    final seedArtist = station.artistName.trim();
    final preset = findArtistPreset(seedArtist);
    final raw = <String>[
      if (seedArtist.isNotEmpty) seedArtist,
      ...?preset?.collaborators,
      ..._collaboratorsFromSubtitle(station.subtitle),
    ];
    final seen = <String>{};
    final result = <String>[];
    for (final name in raw) {
      final cleaned = name.trim();
      if (cleaned.isEmpty) continue;
      if (seen.add(slugify(cleaned))) result.add(cleaned);
    }
    return result;
  }

  /// Returns true when [song] matches at least one artist in [allowedArtists].
  static bool songMatchesAnyArtist(Song song, List<String> allowedArtists) {
    if (allowedArtists.isEmpty) return true;
    return allowedArtists.any(
      (artist) => artistNamesMatch(artist, song.artist),
    );
  }

  List<String> _collaboratorsFromSubtitle(String subtitle) {
    final match = RegExp(
      r'^with\s+(.+?)(?:\s+and\s+more)?$',
      caseSensitive: false,
    ).firstMatch(subtitle.trim());
    if (match == null) return const [];
    return match
        .group(1)!
        .split(',')
        .map((part) => part.trim())
        .where(
          (part) =>
              part.isNotEmpty &&
              part.toLowerCase() != 'similar artists' &&
              part.toLowerCase() != 'trending hits',
        )
        .toList();
  }

  RadioStation _stationFromPreset(RadioArtistPreset preset) {
    final songs = _expandWithCuratedSongs(
      _songsFromSeeds(
        preset.tracks,
        idPrefix: 'preset-${preset.slug}',
        accent: preset.accent,
      ),
      preferredArtists: [preset.name, ...preset.collaborators],
    );
    return RadioStation(
      id: 'artist-${preset.slug}',
      title: '${preset.name} Radio',
      artistName: preset.name,
      subtitle: preset.collaborators.isEmpty
          ? '${preset.genre} picks and more'
          : 'With ${preset.collaborators.join(', ')} and more',
      backgroundColor: preset.accent,
      gradientColors: [preset.accent, preset.accent.withValues(alpha: 0.8)],
      songs: songs,
      updatedAt: DateTime.now(),
    );
  }

  RadioStation _stationFromStationPreset(RadioStationPreset preset) {
    return RadioStation(
      id: preset.id,
      title: preset.title,
      artistName: preset.artistName,
      subtitle: preset.subtitle,
      backgroundColor: preset.accent,
      gradientColors: [preset.accent, preset.accent.withValues(alpha: 0.8)],
      songs: _songsFromSeeds(
        preset.tracks,
        idPrefix: preset.id,
        accent: preset.accent,
      ),
      updatedAt: DateTime.now(),
    );
  }

  DailyMix _mixFromPreset(RadioMixPreset preset) {
    return DailyMix(
      id: preset.id,
      title: preset.title,
      number: preset.number,
      accentColor: preset.accent,
      gradientColors: [preset.accent, preset.accent.withValues(alpha: 0.75)],
      subtitle: preset.subtitle,
      songs: _expandWithCuratedSongs(
        _songsFromSeeds(
          preset.tracks,
          idPrefix: 'seed-${preset.id}',
          accent: preset.accent,
        ),
        preferredArtists: [for (final seed in preset.tracks) seed.artist],
      ),
    );
  }

  /// Target track count for live hydrated stations (and max cap for offline
  /// curated fallbacks, which may carry fewer songs when no matching tracks exist).
  static const int expandedStationTrackLimit = 40;

  /// Slots held for collaborators so a prolific main artist cannot fill all 40.
  static const int _collaboratorSlots = 15;

  /// Keeps [primarySongs] first, then appends curated catalog tracks that match
  /// [preferredArtists]. Never pads with unrelated artists.
  List<Song> _expandWithCuratedSongs(
    List<Song> primarySongs, {
    List<String> preferredArtists = const [],
  }) {
    final preferredSongs = <Song>[];
    for (final song in _curatedSongPool()) {
      final matchesPreferred = preferredArtists.any(
        (artist) => artistNamesMatch(artist, song.artist),
      );
      if (matchesPreferred) preferredSongs.add(song);
    }
    return dedupeSongs([
      ...primarySongs,
      ...preferredSongs,
    ]).take(expandedStationTrackLimit).toList();
  }

  /// Deterministic id for a seed's title + artist, so the same track keeps one
  /// identity across syncs and devices instead of a position-based id.
  /// Uses BigInt so 32-bit FNV-1a multiplication stays exact on web (doubles).
  String _stableSeedSongId(String idPrefix, String title, String artist) {
    final key = _songNameKey(title, artist);
    final mask = BigInt.from(0xffffffff);
    final prime = BigInt.from(0x01000193);
    var hash = BigInt.from(0x811c9dc5);
    for (final code in key.codeUnits) {
      hash ^= BigInt.from(code);
      hash = (hash * prime) & mask;
    }
    return '$idPrefix-${hash.toRadixString(16).padLeft(8, '0')}';
  }

  List<Song> _songsFromSeeds(
    List<RadioTrackSeed> seeds, {
    required String idPrefix,
    required Color accent,
  }) {
    final songs = <Song>[];
    for (var i = 0; i < seeds.length; i++) {
      final seed = seeds[i];
      songs.add(
        Song(
          id: _stableSeedSongId(idPrefix, seed.title, seed.artist),
          title: seed.title,
          artist: seed.artist,
          album: seed.album.isEmpty ? seed.title : seed.album,
          duration: seed.duration,
          genre: 'Pop',
          imageUrl: '',
          gradientColors: [accent, accent.withValues(alpha: 0.8)],
          plays: '',
          lyrics: const [],
          isPreview: false,
        ),
      );
    }
    return songs;
  }

  /// Curated metadata pool used when a provider is unavailable.
  ///
  /// Built once and reused so repeated dashboard refreshes do not rebuild the
  /// same pool.
  List<Song> _curatedSongPool() {
    return _curatedSongPoolCache ??= dedupeSongs([
      for (final preset in radioArtistPresets)
        ..._songsFromSeeds(
          preset.tracks,
          idPrefix: 'preset-${preset.slug}',
          accent: preset.accent,
        ),
      ..._fallbackPopularRadios().expand((s) => s.songs),
      ..._fallbackOpmRadios().expand((s) => s.songs),
      ..._fallbackGlobalRadios().expand((s) => s.songs),
    ]);
  }

  /// Every catalog song id that can be seeded or cached by this service.
  /// Used by the one-time stale-audio migration to delete only app-owned
  /// cached files.
  Set<String> knownCatalogSongIds() {
    final ids = <String>{};
    void addSongs(Iterable<Song> songs) {
      for (final song in songs) {
        if (song.id.isNotEmpty) ids.add(song.id);
      }
    }

    void addStations(Iterable<RadioStation> stations) {
      for (final station in stations) {
        addSongs(station.songs);
      }
    }

    addStations(_radioCache.values);
    addStations(_cachedTrendingRadios);
    final cachedNewRelease = _cachedNewReleaseRadio;
    if (cachedNewRelease != null) addStations([cachedNewRelease]);
    addStations(_cachedOpmRadios);
    addStations(_cachedGlobalRadios);
    addStations(_recentStations);
    addStations(_defaultRecentStations());
    addStations(getTikTokTrendingStations());
    addStations(getTrendingCollections());
    addStations(_fallbackPopularRadios());
    addStations(_fallbackOpmRadios());
    addStations(_fallbackGlobalRadios());
    addStations(getRecommendedStations());
    addSongs(_curatedSongPool());
    for (final mix in getDailyMixes()) {
      addSongs(mix.songs);
    }
    for (final mix in getTopMixes()) {
      addSongs(mix.songs);
    }
    addSongs(getRecentDiscoveryReleases());
    return ids;
  }

  /// Removes duplicate tracks by id and by `title|artist`.
  static List<Song> dedupeSongs(Iterable<Song> songs) {
    final seenIds = <String>{};
    final seenNames = <String>{};
    final result = <Song>[];
    for (final song in songs) {
      // "Song (feat. X)" and "Song", or "Flow-G" and "Flow G", are one track.
      final title = song.title.toLowerCase().replaceAll(_featCredit, '').trim();
      final artist = song.artist.toLowerCase().replaceAll('-', ' ').trim();
      final nameKey = '$title|$artist';
      if (song.id.isNotEmpty && !seenIds.add(song.id)) continue;
      if (!seenNames.add(nameKey)) continue;
      result.add(song);
    }
    return result;
  }

  /// Curated Spotify Daily Mixes matching Screenshot 1
  List<DailyMix> getDailyMixes() {
    return [
      DailyMix(
        id: '01',
        title: 'Daily Mix 01',
        number: '01',
        accentColor: const Color(0xFF0D9488), // Cyan/Teal
        gradientColors: const [Color(0xFF0D9488), Color(0xFF14B8A6)],
        subtitle: 'Taylor Swift, Maroon 5, Bruno Mars and more',
        songs: [
          Song(
            id: 'dm-1-1',
            title: 'Blank Space',
            artist: 'Taylor Swift',
            album: '1989',
            duration: const Duration(minutes: 3, seconds: 51),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF0D9488), Color(0xFF14B8A6)],
            plays: '1.9B',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'dm-1-2',
            title: 'Just the Way You Are',
            artist: 'Bruno Mars',
            album: 'Doo-Wops & Hooligans',
            duration: const Duration(minutes: 3, seconds: 39),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF0D9488), Color(0xFF14B8A6)],
            plays: '2.3B',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'dm-1-3',
            title: 'Sugar',
            artist: 'Maroon 5',
            album: 'V',
            duration: const Duration(minutes: 3, seconds: 55),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF0D9488), Color(0xFF14B8A6)],
            plays: '1.8B',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      DailyMix(
        id: '02',
        title: 'Daily Mix 02',
        number: '02',
        accentColor: const Color(0xFFCA8A04), // Yellow/Amber
        gradientColors: const [Color(0xFFCA8A04), Color(0xFFEAB308)],
        subtitle: 'Top Suzara, Sugarfree, Freestyle and more',
        songs: [
          Song(
            id: 'dm-2-1',
            title: 'Hari ng Sablay',
            artist: 'Sugarfree',
            album: 'Sa Wakas',
            duration: const Duration(minutes: 4, seconds: 12),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFFCA8A04), Color(0xFFEAB308)],
            plays: '28.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'dm-2-2',
            title: 'Before I Let You Go',
            artist: 'Freestyle',
            album: 'Freestyle',
            duration: const Duration(minutes: 4, seconds: 40),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFFCA8A04), Color(0xFFEAB308)],
            plays: '42.1M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'dm-2-3',
            title: 'Burnout',
            artist: 'Sugarfree',
            album: 'Dramamachine',
            duration: const Duration(minutes: 4, seconds: 20),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFFCA8A04), Color(0xFFEAB308)],
            plays: '55.3M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      DailyMix(
        id: '03',
        title: 'Daily Mix 03',
        number: '03',
        accentColor: const Color(0xFFEA580C), // Orange
        gradientColors: const [Color(0xFFEA580C), Color(0xFFF97316)],
        subtitle: 'Ed Sheeran, Boyce Avenue, Coldplay and more',
        songs: [
          Song(
            id: 'dm-3-1',
            title: 'Yellow',
            artist: 'Coldplay',
            album: 'Parachutes',
            duration: const Duration(minutes: 4, seconds: 29),
            genre: 'Alternative',
            imageUrl: '',
            gradientColors: const [Color(0xFFEA580C), Color(0xFFF97316)],
            plays: '2.1B',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'dm-3-2',
            title: 'Shape of You',
            artist: 'Ed Sheeran',
            album: '÷',
            duration: const Duration(minutes: 3, seconds: 53),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFEA580C), Color(0xFFF97316)],
            plays: '3.6B',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      DailyMix(
        id: '04',
        title: 'Daily Mix 04',
        number: '04',
        accentColor: const Color(0xFFC026D3), // Magenta/Purple
        gradientColors: const [Color(0xFFC026D3), Color(0xFFE879F9)],
        subtitle: 'fitterkarma, Adie, Wilbert Ross and more',
        songs: [
          Song(
            id: 'dm-4-1',
            title: 'Paraluman',
            artist: 'Adie',
            album: 'Paraluman',
            duration: const Duration(minutes: 5, seconds: 12),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFFC026D3), Color(0xFFE879F9)],
            plays: '180.2M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'dm-4-2',
            title: 'Mahika',
            artist: 'Adie, Janine Berdin',
            album: 'Mahika',
            duration: const Duration(minutes: 3, seconds: 22),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFFC026D3), Color(0xFFE879F9)],
            plays: '145.7M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      DailyMix(
        id: '05',
        title: 'Daily Mix 05',
        number: '05',
        accentColor: const Color(0xFF2563EB), // Blue
        gradientColors: const [Color(0xFF2563EB), Color(0xFF3B82F6)],
        subtitle: 'Staind, Doors, Daughtry and more',
        songs: [
          Song(
            id: 'dm-5-1',
            title: "It's Been Awhile",
            artist: 'Staind',
            album: 'Break the Cycle',
            duration: const Duration(minutes: 4, seconds: 25),
            genre: 'Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF2563EB), Color(0xFF3B82F6)],
            plays: '410.5M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'dm-5-2',
            title: 'Riders on the Storm',
            artist: 'The Doors',
            album: 'L.A. Woman',
            duration: const Duration(minutes: 7, seconds: 14),
            genre: 'Classic Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF2563EB), Color(0xFF3B82F6)],
            plays: '530.2M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
    ];
  }

  /// Curated Spotify "Recents" tracks
  List<Song> getRecentDiscoveryReleases() {
    return [
      Song(
        id: 'recent-1',
        title: 'Makasarili Malambing',
        artist: 'Kristina Dawn, Hev Abi',
        album: 'Makasarili Malambing',
        duration: const Duration(minutes: 3, seconds: 44),
        genre: 'Hip-Hop',
        imageUrl: '',
        gradientColors: const [Color(0xFF7C3AED), Color(0xFFA855F7)],
        plays: '68.9M',
        lyrics: const [],
        isPreview: false,
      ),
      Song(
        id: 'recent-2',
        title: 'Ebeb',
        artist: 'Flow G',
        album: 'Ebeb',
        duration: const Duration(minutes: 4, seconds: 21),
        genre: 'Hip-Hop',
        imageUrl: '',
        gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
        plays: '45.2M',
        lyrics: const [],
        isPreview: false,
      ),
      Song(
        id: 'recent-3',
        title: 'Uhaw (Tayong Lahat)',
        artist: 'Dilaw',
        album: 'Sansinukob',
        duration: const Duration(minutes: 4, seconds: 1),
        genre: 'Indie Rock',
        imageUrl: '',
        gradientColors: const [Color(0xFF0284C7), Color(0xFF38BDF8)],
        plays: '175.9M',
        lyrics: const [],
        isPreview: false,
      ),
      Song(
        id: 'recent-4',
        title: 'TMA',
        artist: 'groundZERO Records, Tyler, Primera, ODP',
        album: 'TMA',
        duration: const Duration(minutes: 3, seconds: 18),
        genre: 'Hip-Hop',
        imageUrl: '',
        gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
        plays: '18.4M',
        lyrics: const [],
        isPreview: false,
      ),
      Song(
        id: 'recent-5',
        title: 'Paninindigan Kita',
        artist: 'Ben&Ben',
        album: 'Pebble House, Vol. 1',
        duration: const Duration(minutes: 5, seconds: 11),
        genre: 'Folk-Pop',
        imageUrl: '',
        gradientColors: const [Color(0xFFEA580C), Color(0xFFFB923C)],
        plays: '142.0M',
        lyrics: const [],
        isPreview: false,
      ),
    ];
  }

  /// Curated artists inspired by the Spotify library screen
  List<ArtistProfile> getCuratedArtists() {
    return const [
      ArtistProfile(
        name: 'Sugarfree',
        gradientColors: [Color(0xFF047857), Color(0xFF10B981)],
      ),
      ArtistProfile(
        name: 'Bruno Mars',
        gradientColors: [Color(0xFF374151), Color(0xFF4B5563)],
      ),
      ArtistProfile(
        name: 'MATÉO',
        gradientColors: [Color(0xFF1E293B), Color(0xFF334155)],
      ),
      ArtistProfile(
        name: 'Adie',
        gradientColors: [Color(0xFF1D4ED8), Color(0xFF3B82F6)],
      ),
      ArtistProfile(
        name: 'Tothapi',
        gradientColors: [Color(0xFF18181B), Color(0xFF27272A)],
      ),
    ];
  }

  /// Returns dynamic trending radios if fetched, or fallback radios initially
  List<RadioStation> getPopularRadios() {
    if (_cachedTrendingRadios.isNotEmpty) {
      return _cachedTrendingRadios;
    }
    return _fallbackPopularRadios();
  }

  /// Curated fallback Popular Radio stations matching the Spotify Web Player layout.
  List<RadioStation> _fallbackPopularRadios() {
    return [
      RadioStation(
        id: 'flow-g',
        title: 'Flow G Radio',
        artistName: 'Flow G',
        subtitle: 'With SUPAFLY, Lo ki, Hev Abi and more',
        backgroundColor: const Color(0xFF1E3A8A), // Deep Blue
        gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
        heroImageUrl: '',
        songs: [
          Song(
            id: 'radio-flowg-1',
            title: 'Ebeb',
            artist: 'Flow G',
            album: 'Ebeb',
            duration: const Duration(minutes: 4, seconds: 21),
            genre: 'Hip-Hop',
            imageUrl: '',
            gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
            plays: '45.2M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-flowg-2',
            title: 'TMA',
            artist: 'groundZERO Records, Tyler, Primera, ODP',
            album: 'TMA',
            duration: const Duration(minutes: 3, seconds: 18),
            genre: 'Hip-Hop',
            imageUrl: '',
            gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
            plays: '18.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-flowg-3',
            title: 'Rosas',
            artist: 'Yuridope, Skusta Clee',
            album: 'Rosas',
            duration: const Duration(minutes: 4, seconds: 10),
            genre: 'Hip-Hop',
            imageUrl: '',
            gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
            plays: '32.1M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-flowg-4',
            title: 'Since Day One',
            artist: 'Skusta Clee, Flow G',
            album: 'Since Day One',
            duration: const Duration(minutes: 3, seconds: 11),
            genre: 'Hip-Hop',
            imageUrl: '',
            gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
            plays: '52.7M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-flowg-5',
            title: 'Makasarili Malambing',
            artist: 'Kristina Dawn, Hev Abi',
            album: 'Makasarili Malambing',
            duration: const Duration(minutes: 3, seconds: 44),
            genre: 'R&B',
            imageUrl: '',
            gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
            plays: '68.9M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-flowg-6',
            title: 'Praning',
            artist: 'Flow G',
            album: 'Praning',
            duration: const Duration(minutes: 3, seconds: 35),
            genre: 'Hip-Hop',
            imageUrl: '',
            gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
            plays: '38.5M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'air-supply',
        title: 'Air Supply Radio',
        artistName: 'Air Supply',
        subtitle: 'With Chicago, Peter Cetera, Bread and more',
        backgroundColor: const Color(0xFF0F766E), // Teal
        gradientColors: const [Color(0xFF0F766E), Color(0xFF14B8A6)],
        heroImageUrl: '',
        songs: [
          Song(
            id: 'radio-as-1',
            title: 'All Out of Love',
            artist: 'Air Supply',
            album: 'Lost in Love',
            duration: const Duration(minutes: 4, seconds: 2),
            genre: 'Soft Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF0F766E), Color(0xFF14B8A6)],
            plays: '85.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-as-2',
            title: 'Making Love Out of Nothing at All',
            artist: 'Air Supply',
            album: 'Greatest Hits',
            duration: const Duration(minutes: 5, seconds: 41),
            genre: 'Soft Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF0F766E), Color(0xFF14B8A6)],
            plays: '112.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-as-3',
            title: 'Hard to Say I\'m Sorry',
            artist: 'Chicago',
            album: 'Chicago 16',
            duration: const Duration(minutes: 3, seconds: 52),
            genre: 'Soft Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF0F766E), Color(0xFF14B8A6)],
            plays: '94.2M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-as-4',
            title: 'Glory of Love',
            artist: 'Peter Cetera',
            album: 'Solitude / Solitaire',
            duration: const Duration(minutes: 4, seconds: 20),
            genre: 'Soft Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF0F766E), Color(0xFF14B8A6)],
            plays: '76.8M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-as-5',
            title: 'Make It With You',
            artist: 'Bread',
            album: 'On the Waters',
            duration: const Duration(minutes: 3, seconds: 15),
            genre: 'Soft Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF0F766E), Color(0xFF14B8A6)],
            plays: '62.4M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'lany',
        title: 'LANY Radio',
        artistName: 'LANY',
        subtitle: 'With Bazzi, elijah woods, Lauv and more',
        backgroundColor: const Color(0xFF059669), // Mint Green
        gradientColors: const [Color(0xFF059669), Color(0xFF10B981)],
        heroImageUrl: '',
        songs: [
          Song(
            id: 'radio-lany-1',
            title: 'ILYSB',
            artist: 'LANY',
            album: 'Make Out',
            duration: const Duration(minutes: 3, seconds: 31),
            genre: 'Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF059669), Color(0xFF10B981)],
            plays: '142.3M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-lany-2',
            title: 'Mine',
            artist: 'Bazzi',
            album: 'COSMIC',
            duration: const Duration(minutes: 2, seconds: 14),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF059669), Color(0xFF10B981)],
            plays: '210.5M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-lany-3',
            title: '24/7/365',
            artist: 'elijah woods',
            album: 'bright',
            duration: const Duration(minutes: 2, seconds: 43),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF059669), Color(0xFF10B981)],
            plays: '88.1M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-lany-4',
            title: 'I Like Me Better',
            artist: 'Lauv',
            album: 'I met you when I was 18.',
            duration: const Duration(minutes: 3, seconds: 17),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF059669), Color(0xFF10B981)],
            plays: '315.6M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-lany-5',
            title: 'dna',
            artist: 'LANY',
            album: 'gg bb xx',
            duration: const Duration(minutes: 2, seconds: 58),
            genre: 'Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF059669), Color(0xFF10B981)],
            plays: '95.0M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'ben-and-ben',
        title: 'Ben&Ben Radio',
        artistName: 'Ben&Ben',
        subtitle: 'With IV OF SPADES, Adie, Cup of Joe and more',
        backgroundColor: const Color(0xFFEA580C), // Warm Coral
        gradientColors: const [Color(0xFFEA580C), Color(0xFFFB923C)],
        heroImageUrl: '',
        songs: [
          Song(
            id: 'radio-bnb-1',
            title: 'Kathang Isip',
            artist: 'Ben&Ben',
            album: 'Leaves',
            duration: const Duration(minutes: 5, seconds: 18),
            genre: 'OPM / Folk Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFEA580C), Color(0xFFFB923C)],
            plays: '185.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-bnb-2',
            title: 'Leaves',
            artist: 'Ben&Ben',
            album: 'Leaves',
            duration: const Duration(minutes: 5, seconds: 10),
            genre: 'OPM / Folk Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFEA580C), Color(0xFFFB923C)],
            plays: '140.2M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-bnb-3',
            title: 'Mundo',
            artist: 'IV OF SPADES',
            album: 'CLAPCLAPCLAP!',
            duration: const Duration(minutes: 5, seconds: 49),
            genre: 'OPM / Funk',
            imageUrl: '',
            gradientColors: const [Color(0xFFEA580C), Color(0xFFFB923C)],
            plays: '162.7M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-bnb-4',
            title: 'Paraluman',
            artist: 'Adie',
            album: 'Paraluman',
            duration: const Duration(minutes: 5, seconds: 24),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFFEA580C), Color(0xFFFB923C)],
            plays: '138.9M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-bnb-5',
            title: 'Tingin',
            artist: 'Cup of Joe, Janine Teñoso',
            album: 'Patutunguhan',
            duration: const Duration(minutes: 4, seconds: 12),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFFEA580C), Color(0xFFFB923C)],
            plays: '115.4M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'cup-of-joe',
        title: 'Cup of Joe Radio',
        artistName: 'Cup of Joe',
        subtitle: 'With Dilaw, Over October, The Juans and more',
        backgroundColor: const Color(0xFF0284C7), // Cyan/Sky Blue
        gradientColors: const [Color(0xFF0284C7), Color(0xFF38BDF8)],
        heroImageUrl: '',
        songs: [
          Song(
            id: 'radio-coj-1',
            title: 'Estranghero',
            artist: 'Cup of Joe',
            album: 'Patutunguhan',
            duration: const Duration(minutes: 4, seconds: 5),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFF0284C7), Color(0xFF38BDF8)],
            plays: '82.3M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-coj-2',
            title: 'Uhaw (Tayong Lahat)',
            artist: 'Dilaw',
            album: 'Sansinukob',
            duration: const Duration(minutes: 4, seconds: 1),
            genre: 'Indie Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF0284C7), Color(0xFF38BDF8)],
            plays: '175.9M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-coj-3',
            title: 'Istorya',
            artist: 'The Juans',
            album: 'Umaga',
            duration: const Duration(minutes: 4, seconds: 48),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFF0284C7), Color(0xFF38BDF8)],
            plays: '67.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-coj-4',
            title: 'Ikaw Pa Rin Ang Pipiliin Ko',
            artist: 'Cup of Joe',
            album: 'Ikaw Pa Rin',
            duration: const Duration(minutes: 3, seconds: 55),
            genre: 'OPM',
            imageUrl: '',
            gradientColors: const [Color(0xFF0284C7), Color(0xFF38BDF8)],
            plays: '54.2M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'hev-abi',
        title: 'Hev Abi Radio',
        artistName: 'Hev Abi',
        subtitle: 'With Kristina Dawn, Flow G, Yuridope and more',
        backgroundColor: const Color(0xFF7C3AED), // Vibrant Purple
        gradientColors: const [Color(0xFF7C3AED), Color(0xFFA855F7)],
        heroImageUrl: '',
        songs: [
          Song(
            id: 'radio-hev-1',
            title: 'Makasarili Malambing',
            artist: 'Kristina Dawn, Hev Abi',
            album: 'Makasarili Malambing',
            duration: const Duration(minutes: 3, seconds: 44),
            genre: 'R&B / Hip-Hop',
            imageUrl: '',
            gradientColors: const [Color(0xFF7C3AED), Color(0xFFA855F7)],
            plays: '68.9M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-hev-2',
            title: 'Babaero',
            artist: 'Hev Abi',
            album: 'Kung Alam Mo Lang',
            duration: const Duration(minutes: 3, seconds: 28),
            genre: 'Hip-Hop',
            imageUrl: '',
            gradientColors: const [Color(0xFF7C3AED), Color(0xFFA855F7)],
            plays: '92.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-hev-3',
            title: 'Walang Alam',
            artist: 'Hev Abi',
            album: 'Kung Alam Mo Lang',
            duration: const Duration(minutes: 3, seconds: 12),
            genre: 'Hip-Hop',
            imageUrl: '',
            gradientColors: const [Color(0xFF7C3AED), Color(0xFFA855F7)],
            plays: '81.6M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
    ];
  }

  /// Builds a dynamic Radio Station for any specific artist name.
  RadioStation buildArtistRadio({
    required String artistName,
    required List<Song> existingSongs,
  }) {
    final preset = findArtistPreset(artistName);
    if (preset != null) return _stationFromPreset(preset);

    final pool = existingSongs.isNotEmpty
        ? existingSongs
        : [
            ..._fallbackPopularRadios().expand((s) => s.songs),
            ..._fallbackOpmRadios().expand((s) => s.songs),
            ..._fallbackGlobalRadios().expand((s) => s.songs),
          ];

    final artistSongs = pool
        .where((s) => artistNamesMatch(artistName, s.artist))
        .toList();

    final pastel = getPastelColor(artistName);
    return RadioStation(
      id: 'artist-${slugify(artistName)}',
      title: '$artistName Radio',
      artistName: artistName,
      subtitle: 'Popular tracks and recommendations for $artistName',
      backgroundColor: pastel,
      gradientColors: [pastel, pastel.withValues(alpha: 0.85)],
      songs: dedupeSongs(artistSongs),
      updatedAt: DateTime.now(),
    );
  }

  /// Generates authentic Spotify pastel background colors
  Color getPastelColor(String artistName) {
    final lower = artistName.toLowerCase().trim();
    if (lower.contains('flow g') || lower.contains('flow-g')) {
      return const Color(0xFF8BB7F0); // Sky Blue
    }
    if (lower.contains('air supply')) return const Color(0xFF8CECD4); // Mint
    if (lower.contains('lany')) return const Color(0xFFA5EAB7); // Pastel Green
    if (lower.contains('ben&ben') || lower.contains('ben & ben')) {
      return const Color(0xFFF7A278); // Peach/Coral
    }
    if (lower.contains('cup of joe')) {
      return const Color(0xFF8DD8B5); // Sage/Mint
    }
    if (lower.contains('hev abi')) return const Color(0xFFD6B4E8); // Lilac
    if (lower.contains('maroon 5') || lower.contains('maroon5')) {
      return const Color(0xFFF87171); // Coral Red
    }
    if (lower.contains('sugarfree')) {
      return const Color(0xFFFDE047); // Pastel Yellow
    }
    if (lower.contains('eraserheads')) {
      return const Color(0xFFFB923C); // Pastel Orange
    }
    if (lower.contains('coldplay')) return const Color(0xFF7DD3FC); // Light Sky
    if (lower.contains('dilaw')) {
      return const Color(0xFFFCD34D); // Butter Yellow
    }

    const palette = [
      Color(0xFF8BB7F0), // Sky Blue
      Color(0xFF8CECD4), // Mint
      Color(0xFFA5EAB7), // Pastel Green
      Color(0xFFF7A278), // Peach
      Color(0xFFD6B4E8), // Lilac
      Color(0xFFFDE047), // Buttercup Yellow
      Color(0xFFFDA4AF), // Rose Pink
      Color(0xFFBAE6FD), // Baby Blue
      Color(0xFFDDD6FE), // Soft Lavender
    ];
    return palette[lower.hashCode.abs() % palette.length];
  }

  /// Extracts collaborator artists from track titles, artist strings, and known presets
  List<String> extractCollaborators(
    String mainArtist,
    List<dynamic> rawTracks,
  ) {
    final lowerMain = mainArtist.toLowerCase().trim();

    final curated = findArtistPreset(mainArtist);
    if (curated != null && curated.collaborators.isNotEmpty) {
      return curated.collaborators.take(3).toList();
    }

    // Spotify-exact presets for trending stations shown in user screenshots
    final presets = <String, List<String>>{
      'flow g': ['SUPAFLY', 'Lo ki', 'Hev Abi'],
      'flow-g': ['SUPAFLY', 'Lo ki', 'Hev Abi'],
      'air supply': ['Chicago', 'Peter Cetera', 'Bread'],
      'lany': ['Bazzi', 'elijah woods', 'Alex Crichton'],
      'ben&ben': ['IV OF SPADES', 'Adie', 'Cup of Joe'],
      'ben & ben': ['IV OF SPADES', 'Adie', 'Cup of Joe'],
      'cup of joe': ['Dilaw', 'Maki', 'Denise Julia'],
      'hev abi': ['Kristina Dawn', 'Flow G', 'Glock-9'],
      'sugarfree': ['Eraserheads', 'Soapdish', 'Orange & Lemons'],
      'maroon 5': ['Bruno Mars', 'Katy Perry', 'OneRepublic'],
      'maroon5': ['Bruno Mars', 'Katy Perry', 'OneRepublic'],
      'eraserheads': ['Rivermaya', 'Parokya Ni Edgar', 'Kamikazee'],
      'coldplay': ['The Fray', 'OneRepublic', 'Imagine Dragons'],
      'dilaw': ['Cup of Joe', 'Maki', 'SunKissed Lola'],
      'bruno mars': ['Anderson .Paak', 'Cardi B', 'Mark Ronson'],
      'adie': ['Janine Teñoso', 'Arthur Nery', 'Zack Tabudlo'],
    };

    for (final entry in presets.entries) {
      if (lowerMain.contains(entry.key) || entry.key.contains(lowerMain)) {
        return entry.value;
      }
    }

    final Set<String> names = {};
    for (final item in rawTracks) {
      if (item is! Map) continue;
      final title = (item['trackName']?.toString() ?? '').trim();
      final artist = (item['artistName']?.toString() ?? '').trim();

      // Check "(feat. X)" or "(with X)"
      final featMatch = RegExp(
        r'\((?:feat\.|with|ft\.)\s*([^)]+)\)',
        caseSensitive: false,
      ).firstMatch(title);
      if (featMatch != null) {
        final parts = featMatch.group(1)!.split(RegExp(r'[,&/]'));
        for (final p in parts) {
          final cleaned = p.trim();
          if (cleaned.isNotEmpty &&
              !cleaned.toLowerCase().contains(lowerMain) &&
              !lowerMain.contains(cleaned.toLowerCase())) {
            names.add(cleaned);
          }
        }
      }

      // Check artistName if it has multiple artists or differs from mainArtist
      if (artist.isNotEmpty && artist.toLowerCase() != lowerMain) {
        final parts = artist.split(RegExp(r'[,&/]'));
        for (final p in parts) {
          final cleaned = p.trim();
          if (cleaned.isNotEmpty &&
              !cleaned.toLowerCase().contains(lowerMain) &&
              !lowerMain.contains(cleaned.toLowerCase())) {
            names.add(cleaned);
          }
        }
      }

      if (names.length >= 3) break;
    }

    if (names.isEmpty) {
      return ['Similar Artists', 'Trending Hits'];
    }
    return names.take(3).toList();
  }

  static final RegExp _featCredit = RegExp(
    r'[\(\[]\s*(?:feat\.?|ft\.|with)\s+([^)\]]+)[\)\]]',
    caseSensitive: false,
  );

  // shortcut: the catalog has no "AI-generated" flag, so this only catches
  // uploads that label themselves; upgrade if a provider exposes provenance.
  static final RegExp _suspectCatalogText = RegExp(
    r'\b(karaoke|originally performed by|tribute to|type beat|nightcore|'
    r'sped[ -]?up|slowed|a\.?i\.?[ -](generated|cover|version|remix|music)|'
    r'generated by a\.?i|suno ai|udio ai|made with (suno|udio))\b',
    caseSensitive: false,
  );

  /// A catalog row must carry the identifiers a real release has. Rows with
  /// missing information are hidden rather than guessed at.
  static bool _isVerifiableTrack(Map<dynamic, dynamic> t) {
    String text(String key) => t[key]?.toString().trim() ?? '';
    final millis = t['trackTimeMillis'];
    final kind = text('kind');
    return text('trackId').isNotEmpty &&
        text('artistId').isNotEmpty &&
        text('collectionName').isNotEmpty &&
        (kind.isEmpty || kind == 'song') &&
        millis is num &&
        millis >= 45000 &&
        millis <= 900000 &&
        !_suspectCatalogText.hasMatch(
          '${text('trackName')} | ${text('artistName')} | '
          '${text('collectionName')}',
        );
  }

  static bool _creditsArtist(String artist, String trackArtist, String title) {
    if (artistNamesMatch(artist, trackArtist)) return true;
    return _featCredit.allMatches(title).any(
      (m) => artistNamesMatch(artist, m.group(1)!),
    );
  }

  /// The artistId behind most rows credited exactly to [artist]. Other ids
  /// using the same name are namesakes or impostor uploads.
  static String? _dominantArtistId(String artist, List<dynamic> rows) {
    final counts = <String, int>{};
    final slug = slugify(artist);
    for (final t in rows) {
      if (t is! Map || !_isVerifiableTrack(t)) continue;
      if (slugify(t['artistName']?.toString() ?? '') != slug) continue;
      final id = t['artistId'].toString();
      counts[id] = (counts[id] ?? 0) + 1;
    }
    String? best;
    for (final entry in counts.entries) {
      if (best == null || entry.value > counts[best]!) best = entry.key;
    }
    return best;
  }

  /// Fetches live tracks from iTunes strictly matching [artist].
  Future<({List<Song> songs, List<String> artworkUrls, List<dynamic> raw})>
  _fetchArtistTracks(
    String artist, {
    http.Client? client,
    int limit = 30,
    String? country,
    required Color accent,
  }) async {
    final httpClient = client ?? _client;
    final params = <String, String>{
      'term': artist,
      'media': 'music',
      'entity': 'song',
      'limit': '$limit',
      if (country != null && country.isNotEmpty) 'country': country,
    };
    final uri = ProviderProxy.searchUri(
          'itunes',
          artist,
          limit: limit,
          entity: 'song',
          country: country,
        ) ??
        Uri.https('itunes.apple.com', '/search', params);
    final response = await httpClient
        .get(
          uri,
          headers: {'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'},
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) {
      throw Exception(
        'Failed to load radio data from music catalog (HTTP ${response.statusCode})',
      );
    }

    final Map<String, dynamic> decoded = jsonDecode(
      utf8.decode(response.bodyBytes, allowMalformed: true),
    );
    final rawList = decoded['results'] as List<dynamic>? ?? [];
    final songs = <Song>[];
    final artworkUrls = <String>[];
    final seenArtworks = <String>{};
    final artistId = _dominantArtistId(artist, rawList);

    for (var i = 0; i < rawList.length; i++) {
      final t = rawList[i];
      if (t is! Map || !_isVerifiableTrack(t)) continue;
      final title = (t['trackName']?.toString() ?? '').trim();
      if (title.isEmpty) continue;
      final trackArtist = (t['artistName']?.toString() ?? '').trim();
      if (trackArtist.isEmpty ||
          !_creditsArtist(artist, trackArtist, title) ||
          (slugify(trackArtist) == slugify(artist) &&
              t['artistId'].toString() != artistId)) {
        continue;
      }

      final trackId = t['trackId']?.toString() ?? '$i';
      final album = (t['collectionName']?.toString() ?? title).trim();
      final durationMs = (t['trackTimeMillis'] as num?)?.toInt() ?? 180000;
      final artwork = (t['artworkUrl100']?.toString() ?? '').replaceAll(
        '100x100bb',
        '600x600bb',
      );
      final preview = (t['previewUrl']?.toString() ?? '').trim();
      final genre = (t['primaryGenreName']?.toString() ?? 'Pop').trim();

      if (artwork.isNotEmpty && seenArtworks.add(artwork)) {
        artworkUrls.add(artwork);
      }

      songs.add(
        Song(
          id: 'radio-dyn-$trackId',
          title: title,
          artist: trackArtist,
          album: album,
          duration: Duration(milliseconds: durationMs),
          genre: genre,
          imageUrl: artwork,
          gradientColors: [accent, accent.withValues(alpha: 0.85)],
          plays:
              '${(10 + (title.hashCode.abs() % 900) / 10).toStringAsFixed(1)}M',
          lyrics: const [],
          isPreview: preview.isNotEmpty,
        ),
      );
    }

    return (songs: dedupeSongs(songs), artworkUrls: artworkUrls, raw: rawList);
  }

  /// Interleaves [primary] songs ahead of round-robined [groups], keeping
  /// unique songs without truncating accurate tracks.
  List<Song> _mergeArtistSongGroups(
    List<Song> primary,
    List<List<Song>> groups,
  ) {
    final merged = <Song>[...primary];
    final maxGroupLen = groups.fold<int>(
      0,
      (maxLen, group) => group.length > maxLen ? group.length : maxLen,
    );
    for (var i = 0; i < maxGroupLen; i++) {
      for (final group in groups) {
        if (i < group.length) merged.add(group[i]);
      }
    }
    return dedupeSongs(merged);
  }

  /// Caps a station at [expandedStationTrackLimit], main artist first, while
  /// keeping room for collaborator tracks.
  List<Song> _capStationTracks(List<Song> primary, List<List<Song>> groups) {
    final collaborators = _mergeArtistSongGroups(const [], groups);
    final reserved = collaborators.length.clamp(0, _collaboratorSlots);
    return dedupeSongs([
      ...primary.take(expandedStationTrackLimit - reserved),
      ...collaborators,
      ...primary,
    ]).take(expandedStationTrackLimit).toList();
  }

  String? _countryForArtist(String artistName) {
    final preset = findArtistPreset(artistName);
    if (preset?.genre.toLowerCase().trim() == 'opm') return 'PH';
    return null;
  }

  /// Hydrates a preset or dynamic [station] with live catalog tracks for the
  /// station's main artist and declared collaborators so online stations hold
  /// accurate songs (30+ when available) and offline fallback keeps only
  /// matching curated tracks.
  Future<RadioStation> hydrateStation(
    RadioStation station, {
    http.Client? client,
  }) async {
    final cacheKey = 'hydrated:${station.id}';
    final cached = _readRadioCache(cacheKey);
    if (cached != null && cached.songs.length >= expandedStationTrackLimit) {
      return cached;
    }

    final allowedArtists = allowedArtistsForStation(station);
    final seedArtist = allowedArtists.isNotEmpty
        ? allowedArtists.first
        : station.artistName.trim();
    if (seedArtist.isEmpty) return station;

    final collaborators = allowedArtists.length > 1
        ? allowedArtists.sublist(1).take(3).toList()
        : const <String>[];
    final country = _countryForArtist(seedArtist);

    final primaryFallback = station.songs
        .where((s) => songMatchesAnyArtist(s, allowedArtists))
        .toList();

    try {
      final mainResult = await _fetchArtistTracks(
        seedArtist,
        client: client,
        limit: 100,
        country: country,
        accent: station.backgroundColor,
      );
      final collabGroups = await Future.wait(
        collaborators.map((collab) async {
          try {
            final res = await _fetchArtistTracks(
              collab,
              client: client,
              limit: 50,
              country: _countryForArtist(collab) ?? country,
              accent: station.backgroundColor,
            );
            return res.songs;
          } catch (_) {
            return const <Song>[];
          }
        }),
      );

      final liveSongs = _capStationTracks(mainResult.songs, collabGroups);
      if (liveSongs.isEmpty) {
        return RadioStation(
          id: station.id,
          title: station.title,
          artistName: station.artistName,
          subtitle: station.subtitle,
          backgroundColor: station.backgroundColor,
          gradientColors: station.gradientColors,
          avatarUrls: station.avatarUrls,
          heroImageUrl: station.heroImageUrl,
          songs: dedupeSongs(primaryFallback),
          updatedAt: station.updatedAt,
        );
      }

      final avatars = mainResult.artworkUrls.isNotEmpty
          ? mainResult.artworkUrls.take(3).toList()
          : station.avatarUrls;
      final hydrated = RadioStation(
        id: station.id,
        title: station.title,
        artistName: station.artistName,
        subtitle: station.subtitle,
        backgroundColor: station.backgroundColor,
        gradientColors: station.gradientColors,
        avatarUrls: avatars,
        heroImageUrl: station.heroImageUrl.isNotEmpty
            ? station.heroImageUrl
            : (avatars.isNotEmpty ? avatars.first : ''),
        songs: liveSongs,
        updatedAt: DateTime.now(),
      );
      if (liveSongs.isNotEmpty) {
        _writeRadioCache(cacheKey, hydrated);
      }
      return hydrated;
    } catch (_) {
      return RadioStation(
        id: station.id,
        title: station.title,
        artistName: station.artistName,
        subtitle: station.subtitle,
        backgroundColor: station.backgroundColor,
        gradientColors: station.gradientColors,
        avatarUrls: station.avatarUrls,
        heroImageUrl: station.heroImageUrl,
        songs: dedupeSongs(primaryFallback),
        updatedAt: station.updatedAt,
      );
    }
  }

  /// Hydrates a curated [DailyMix] with live catalog tracks for its seed
  /// artists. Offline failures keep only the mix's accurate seed tracks.
  Future<DailyMix> hydrateMix(DailyMix mix, {http.Client? client}) async {
    final artists = <String>[];
    final seen = <String>{};
    for (final song in mix.songs) {
      for (final part in song.artist.split(',')) {
        final cleaned = part.trim();
        if (cleaned.isNotEmpty && seen.add(slugify(cleaned))) {
          artists.add(cleaned);
        }
      }
    }
    if (artists.isEmpty) return mix;

    final groups = await Future.wait(
      artists.take(4).map((artist) async {
        try {
          final res = await _fetchArtistTracks(
            artist,
            client: client,
            limit: 20,
            country: _countryForArtist(artist),
            accent: mix.accentColor,
          );
          return res.songs;
        } catch (_) {
          return const <Song>[];
        }
      }),
    );
    final liveSongs = _mergeArtistSongGroups(const [], groups);
    if (liveSongs.isEmpty) return mix;
    return DailyMix(
      id: mix.id,
      title: mix.title,
      number: mix.number,
      accentColor: mix.accentColor,
      gradientColors: mix.gradientColors,
      subtitle: mix.subtitle,
      songs: dedupeSongs([...liveSongs, ...mix.songs]),
    );
  }

  /// Searches and builds a real-time, dynamic Spotify Radio Station
  /// for [query] using the public music catalog.
  Future<RadioStation> searchSpotifyRadio(
    String query, {
    http.Client? client,
    int limit = 100,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Search query cannot be empty');
    }

    final cacheKey = trimmed.toLowerCase();
    final cachedStation = _readRadioCache(cacheKey);
    if (cachedStation != null) {
      return cachedStation;
    }

    final pastelColor = getPastelColor(trimmed);
    final preset = findArtistPreset(trimmed);
    final country = _countryForArtist(trimmed);

    ({List<Song> songs, List<String> artworkUrls, List<dynamic> raw})
    mainResult;
    try {
      mainResult = await _fetchArtistTracks(
        trimmed,
        client: client,
        limit: limit,
        country: country,
        accent: pastelColor,
      );
    } catch (e) {
      if (preset != null) return _stationFromPreset(preset);
      final allFallbacks = [
        ..._fallbackPopularRadios(),
        ..._fallbackOpmRadios(),
        ..._fallbackGlobalRadios(),
      ];
      return allFallbacks.firstWhere(
        (s) => artistNamesMatch(trimmed, s.artistName),
        orElse: () => buildArtistRadio(
          artistName: trimmed,
          existingSongs: _curatedSongPool(),
        ),
      );
    }

    if (mainResult.raw.isEmpty) {
      throw Exception('No songs found for radio search: "$trimmed"');
    }

    // Determine primary artist display name
    String resolvedArtistName = preset?.name ?? trimmed;
    if (preset == null) {
      for (final item in mainResult.raw) {
        if (item is Map && item['artistName'] != null) {
          final a = item['artistName'].toString().trim();
          if (artistNamesMatch(trimmed, a)) {
            resolvedArtistName = a;
            break;
          }
        }
      }
    }

    final collaborators = extractCollaborators(
      resolvedArtistName,
      mainResult.raw,
    );
    final subtitle = 'With ${collaborators.join(', ')} and more';
    final avatarUrls = mainResult.artworkUrls.take(3).toList();

    final baseStation = RadioStation(
      id: 'dyn-${slugify(resolvedArtistName)}',
      title: '$resolvedArtistName Radio',
      artistName: resolvedArtistName,
      subtitle: subtitle,
      backgroundColor: getPastelColor(resolvedArtistName),
      gradientColors: [
        getPastelColor(resolvedArtistName),
        getPastelColor(resolvedArtistName).withValues(alpha: 0.85),
      ],
      avatarUrls: avatarUrls,
      songs: mainResult.songs.take(expandedStationTrackLimit).toList(),
      heroImageUrl: avatarUrls.isNotEmpty ? avatarUrls.first : '',
      updatedAt: DateTime.now(),
    );

    final station = await _augmentWithCollaborators(
      baseStation,
      collaborators,
      mainResult.songs,
      client: client,
      country: country,
    );

    _writeRadioCache(cacheKey, station);
    return station;
  }

  /// Appends live tracks from [collaborators] ahead of any remaining primary
  /// gaps so a station accurately reflects its "With ..., ... and more" list.
  Future<RadioStation> _augmentWithCollaborators(
    RadioStation station,
    List<String> collaborators,
    List<Song> primarySongs, {
    http.Client? client,
    String? country,
  }) async {
    final validCollabs = collaborators
        .where(
          (c) =>
              c.trim().isNotEmpty &&
              c.toLowerCase() != 'similar artists' &&
              c.toLowerCase() != 'trending hits',
        )
        .take(3)
        .toList();
    if (validCollabs.isEmpty) return station;

    final collabGroups = await Future.wait(
      validCollabs.map((collab) async {
        try {
          final res = await _fetchArtistTracks(
            collab,
            client: client,
            limit: 50,
            country: _countryForArtist(collab) ?? country,
            accent: station.backgroundColor,
          );
          return res.songs;
        } catch (_) {
          return const <Song>[];
        }
      }),
    );
    final merged = _capStationTracks(primarySongs, collabGroups);
    if (merged.isEmpty) return station;
    return RadioStation(
      id: station.id,
      title: station.title,
      artistName: station.artistName,
      subtitle: station.subtitle,
      backgroundColor: station.backgroundColor,
      gradientColors: station.gradientColors,
      avatarUrls: station.avatarUrls,
      heroImageUrl: station.heroImageUrl,
      songs: merged,
      updatedAt: station.updatedAt,
    );
  }

  /// Asynchronously fetches trending Spotify radio stations (Flow G, Air Supply, LANY, Ben&Ben, etc.)
  Future<List<RadioStation>> fetchTrendingRadios({
    http.Client? client,
    List<String>? initialArtists,
  }) async {
    final artists =
        initialArtists ??
        ['Flow G', 'Air Supply', 'LANY', 'Ben&Ben', 'Cup of Joe', 'Hev Abi'];

    final futures = artists.map((artist) async {
      try {
        return await searchSpotifyRadio(artist, client: client);
      } catch (e) {
        // Fall back gracefully to curated station if offline
        return _fallbackPopularRadios().firstWhere(
          (s) => s.artistName.toLowerCase().contains(artist.toLowerCase()),
          orElse: () =>
              buildArtistRadio(artistName: artist, existingSongs: const []),
        );
      }
    });

    final results = await Future.wait(futures);
    _cachedTrendingRadios = results;
    unawaited(
      LocalDatabase.instance.setSetting(
        'cached_trending_radios',
        jsonEncode(results.map((r) => r.toMap()).toList()),
      ),
    );
    return results;
  }

  /// Returns dynamic or curated OPM / Pinoy Rock Radio stations
  List<RadioStation> getOpmRadios() {
    if (_cachedOpmRadios.isNotEmpty) {
      return _cachedOpmRadios;
    }
    return _fallbackOpmRadios();
  }

  List<RadioStation> _fallbackOpmRadios() {
    return [
      RadioStation(
        id: 'opm-sugarfree',
        title: 'Sugarfree Radio',
        artistName: 'Sugarfree',
        subtitle: 'With Eraserheads, Soapdish, Orange & Lemons and more',
        backgroundColor: const Color(0xFFFDE047),
        gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-opm-sf-1',
            title: 'Hari ng Sablay',
            artist: 'Sugarfree',
            album: 'Sa Wakas',
            duration: const Duration(minutes: 4, seconds: 32),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '42.3M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-sf-2',
            title: 'Burnout',
            artist: 'Sugarfree',
            album: 'Sa Wakas',
            duration: const Duration(minutes: 4, seconds: 15),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '78.5M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-sf-3',
            title: 'Makita Kang Muli',
            artist: 'Sugarfree',
            album: 'Tala-Arawan',
            duration: const Duration(minutes: 4, seconds: 50),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '56.1M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-sf-4',
            title: 'Mariposa',
            artist: 'Sugarfree',
            album: 'Sa Wakas',
            duration: const Duration(minutes: 3, seconds: 45),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '31.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-sf-5',
            title: 'Tulog Na',
            artist: 'Sugarfree',
            album: 'Dramamachine',
            duration: const Duration(minutes: 4, seconds: 8),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '28.9M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'opm-eraserheads',
        title: 'Eraserheads Radio',
        artistName: 'Eraserheads',
        subtitle: 'With Rivermaya, Parokya Ni Edgar, Kamikazee and more',
        backgroundColor: const Color(0xFFFB923C),
        gradientColors: const [Color(0xFFFB923C), Color(0xFFEA580C)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-opm-eheads-1',
            title: 'Ang Huling El Bimbo',
            artist: 'Eraserheads',
            album: 'Cutterpillow',
            duration: const Duration(minutes: 7, seconds: 28),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFB923C), Color(0xFFEA580C)],
            plays: '198.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-eheads-2',
            title: 'Ligaya',
            artist: 'Eraserheads',
            album: 'Ultraelectromagneticpop!',
            duration: const Duration(minutes: 4, seconds: 31),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFB923C), Color(0xFFEA580C)],
            plays: '112.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-eheads-3',
            title: 'With a Smile',
            artist: 'Eraserheads',
            album: 'Circus',
            duration: const Duration(minutes: 4, seconds: 24),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFB923C), Color(0xFFEA580C)],
            plays: '135.6M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-eheads-4',
            title: 'Magasin',
            artist: 'Eraserheads',
            album: 'Circus',
            duration: const Duration(minutes: 4, seconds: 11),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFB923C), Color(0xFFEA580C)],
            plays: '95.8M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-eheads-5',
            title: 'Pare Ko',
            artist: 'Eraserheads',
            album: 'Ultraelectromagneticpop!',
            duration: const Duration(minutes: 5, seconds: 25),
            genre: 'OPM / Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFB923C), Color(0xFFEA580C)],
            plays: '88.3M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'opm-benben',
        title: 'Ben&Ben Radio',
        artistName: 'Ben&Ben',
        subtitle: 'With IV OF SPADES, Adie, Cup of Joe and more',
        backgroundColor: const Color(0xFFF7A278),
        gradientColors: const [Color(0xFFF7A278), Color(0xFFEA580C)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-opm-bnb-1',
            title: 'Leaves',
            artist: 'Ben&Ben',
            album: 'Leaves',
            duration: const Duration(minutes: 5, seconds: 10),
            genre: 'OPM / Folk Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF7A278), Color(0xFFEA580C)],
            plays: '140.2M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-bnb-2',
            title: 'Kathang Isip',
            artist: 'Ben&Ben',
            album: 'Leaves',
            duration: const Duration(minutes: 5, seconds: 18),
            genre: 'OPM / Folk Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF7A278), Color(0xFFEA580C)],
            plays: '185.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-bnb-3',
            title: 'Pagtingin',
            artist: 'Ben&Ben',
            album: 'Limasawa Street',
            duration: const Duration(minutes: 3, seconds: 47),
            genre: 'OPM / Folk Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF7A278), Color(0xFFEA580C)],
            plays: '172.5M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-bnb-4',
            title: 'Araw-Araw',
            artist: 'Ben&Ben',
            album: 'Limasawa Street',
            duration: const Duration(minutes: 5, seconds: 13),
            genre: 'OPM / Folk Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF7A278), Color(0xFFEA580C)],
            plays: '128.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-bnb-5',
            title: 'Paninindigan Kita',
            artist: 'Ben&Ben',
            album: 'Paninindigan Kita',
            duration: const Duration(minutes: 5, seconds: 12),
            genre: 'OPM / Folk Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF7A278), Color(0xFFEA580C)],
            plays: '98.1M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'opm-adie',
        title: 'Adie Radio',
        artistName: 'Adie',
        subtitle: 'With Janine Teñoso, Arthur Nery, Zack Tabudlo and more',
        backgroundColor: const Color(0xFF93C5FD),
        gradientColors: const [Color(0xFF93C5FD), Color(0xFF3B82F6)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-opm-adie-1',
            title: 'Paraluman',
            artist: 'Adie',
            album: 'Senaryo',
            duration: const Duration(minutes: 5, seconds: 24),
            genre: 'OPM / Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF93C5FD), Color(0xFF3B82F6)],
            plays: '138.9M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-adie-2',
            title: 'Mahika',
            artist: 'Adie, Janine Teñoso',
            album: 'Senaryo',
            duration: const Duration(minutes: 3, seconds: 22),
            genre: 'OPM / Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF93C5FD), Color(0xFF3B82F6)],
            plays: '155.3M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-adie-3',
            title: 'Tahanan',
            artist: 'Adie',
            album: 'Senaryo',
            duration: const Duration(minutes: 4, seconds: 53),
            genre: 'OPM / Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF93C5FD), Color(0xFF3B82F6)],
            plays: '110.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-adie-4',
            title: 'G.K.Y.A.M.',
            artist: 'Adie',
            album: 'Senaryo',
            duration: const Duration(minutes: 3, seconds: 31),
            genre: 'OPM / Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF93C5FD), Color(0xFF3B82F6)],
            plays: '45.8M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-adie-5',
            title: 'Kabado',
            artist: 'Adie',
            album: 'Senaryo',
            duration: const Duration(minutes: 4, seconds: 5),
            genre: 'OPM / Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF93C5FD), Color(0xFF3B82F6)],
            plays: '62.7M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'opm-dilaw',
        title: 'Dilaw Radio',
        artistName: 'Dilaw',
        subtitle: 'With Cup of Joe, Maki, SunKissed Lola and more',
        backgroundColor: const Color(0xFFFCD34D),
        gradientColors: const [Color(0xFFFCD34D), Color(0xFFD97706)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-opm-dilaw-1',
            title: 'Uhaw (Tayong Lahat)',
            artist: 'Dilaw',
            album: 'Sansinukob',
            duration: const Duration(minutes: 4, seconds: 1),
            genre: 'OPM / Indie Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFCD34D), Color(0xFFD97706)],
            plays: '175.9M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-dilaw-2',
            title: 'Janice',
            artist: 'Dilaw',
            album: 'Sansinukob',
            duration: const Duration(minutes: 5, seconds: 7),
            genre: 'OPM / Indie Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFCD34D), Color(0xFFD97706)],
            plays: '52.3M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-dilaw-3',
            title: 'Orasan',
            artist: 'Dilaw',
            album: 'Sansinukob',
            duration: const Duration(minutes: 4, seconds: 30),
            genre: 'OPM / Indie Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFCD34D), Color(0xFFD97706)],
            plays: '41.1M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-dilaw-4',
            title: '3019',
            artist: 'Dilaw',
            album: 'Sansinukob',
            duration: const Duration(minutes: 3, seconds: 48),
            genre: 'OPM / Indie Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFCD34D), Color(0xFFD97706)],
            plays: '28.6M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-opm-dilaw-5',
            title: 'Kaloy',
            artist: 'Dilaw',
            album: 'Sansinukob',
            duration: const Duration(minutes: 4, seconds: 12),
            genre: 'OPM / Indie Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFCD34D), Color(0xFFD97706)],
            plays: '19.4M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
    ];
  }

  /// Fetches dynamic OPM Radio stations
  Future<List<RadioStation>> fetchOpmRadios({http.Client? client}) async {
    final artists = ['Sugarfree', 'Eraserheads', 'Ben&Ben', 'Adie', 'Dilaw'];
    final futures = artists.map((artist) async {
      try {
        return await searchSpotifyRadio(artist, client: client);
      } catch (_) {
        return _fallbackOpmRadios().firstWhere(
          (s) => s.artistName.toLowerCase().contains(artist.toLowerCase()),
          orElse: () =>
              buildArtistRadio(artistName: artist, existingSongs: const []),
        );
      }
    });

    final results = await Future.wait(futures);
    _cachedOpmRadios = results;
    unawaited(
      LocalDatabase.instance.setSetting(
        'cached_opm_radios',
        jsonEncode(results.map((r) => r.toMap()).toList()),
      ),
    );
    return results;
  }

  /// Returns dynamic or curated Global / Pop Radio stations
  List<RadioStation> getGlobalRadios() {
    if (_cachedGlobalRadios.isNotEmpty) {
      return _cachedGlobalRadios;
    }
    return _fallbackGlobalRadios();
  }

  List<RadioStation> _fallbackGlobalRadios() {
    return [
      RadioStation(
        id: 'global-maroon5',
        title: 'Maroon 5 Radio',
        artistName: 'Maroon 5',
        subtitle: 'With Bruno Mars, Katy Perry, OneRepublic and more',
        backgroundColor: const Color(0xFFF87171),
        gradientColors: const [Color(0xFFF87171), Color(0xFFEF4444)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-global-m5-1',
            title: 'Sugar',
            artist: 'Maroon 5',
            album: 'V',
            duration: const Duration(minutes: 3, seconds: 55),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF87171), Color(0xFFEF4444)],
            plays: '310.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-m5-2',
            title: 'Payphone',
            artist: 'Maroon 5, Wiz Khalifa',
            album: 'Overexposed',
            duration: const Duration(minutes: 3, seconds: 51),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF87171), Color(0xFFEF4444)],
            plays: '280.1M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-m5-3',
            title: 'She Will Be Loved',
            artist: 'Maroon 5',
            album: 'Songs About Jane',
            duration: const Duration(minutes: 4, seconds: 17),
            genre: 'Pop / Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFF87171), Color(0xFFEF4444)],
            plays: '245.8M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-m5-4',
            title: 'Memories',
            artist: 'Maroon 5',
            album: 'JORDI',
            duration: const Duration(minutes: 3, seconds: 9),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF87171), Color(0xFFEF4444)],
            plays: '265.3M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-m5-5',
            title: 'Maps',
            artist: 'Maroon 5',
            album: 'V',
            duration: const Duration(minutes: 3, seconds: 10),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFF87171), Color(0xFFEF4444)],
            plays: '190.2M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'global-brunomars',
        title: 'Bruno Mars Radio',
        artistName: 'Bruno Mars',
        subtitle: 'With Anderson .Paak, Silk Sonic, Mark Ronson and more',
        backgroundColor: const Color(0xFFFDE047),
        gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-global-bm-1',
            title: 'Just the Way You Are',
            artist: 'Bruno Mars',
            album: 'Doo-Wops & Hooligans',
            duration: const Duration(minutes: 3, seconds: 40),
            genre: 'Pop / R&B',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '380.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-bm-2',
            title: 'That\'s What I Like',
            artist: 'Bruno Mars',
            album: '24K Magic',
            duration: const Duration(minutes: 3, seconds: 26),
            genre: 'Pop / R&B',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '340.5M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-bm-3',
            title: 'When I Was Your Man',
            artist: 'Bruno Mars',
            album: 'Unorthodox Jukebox',
            duration: const Duration(minutes: 3, seconds: 33),
            genre: 'Pop / Ballad',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '320.1M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-bm-4',
            title: 'Locked Out of Heaven',
            artist: 'Bruno Mars',
            album: 'Unorthodox Jukebox',
            duration: const Duration(minutes: 3, seconds: 53),
            genre: 'Pop / Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '290.7M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-bm-5',
            title: '24K Magic',
            artist: 'Bruno Mars',
            album: '24K Magic',
            duration: const Duration(minutes: 3, seconds: 46),
            genre: 'Funk / R&B',
            imageUrl: '',
            gradientColors: const [Color(0xFFFDE047), Color(0xFFEAB308)],
            plays: '275.4M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'global-lany',
        title: 'LANY Radio',
        artistName: 'LANY',
        subtitle: 'With Bazzi, elijah woods, Alex Crichton and more',
        backgroundColor: const Color(0xFFA5EAB7),
        gradientColors: const [Color(0xFFA5EAB7), Color(0xFF10B981)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-global-lany-1',
            title: 'ILYSB',
            artist: 'LANY',
            album: 'Make Out',
            duration: const Duration(minutes: 3, seconds: 31),
            genre: 'Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFA5EAB7), Color(0xFF10B981)],
            plays: '142.3M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-lany-2',
            title: 'Malibu Nights',
            artist: 'LANY',
            album: 'Malibu Nights',
            duration: const Duration(minutes: 4, seconds: 46),
            genre: 'Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFA5EAB7), Color(0xFF10B981)],
            plays: '168.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-lany-3',
            title: 'Thick And Thin',
            artist: 'LANY',
            album: 'Malibu Nights',
            duration: const Duration(minutes: 3, seconds: 32),
            genre: 'Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFA5EAB7), Color(0xFF10B981)],
            plays: '112.5M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-lany-4',
            title: 'dna',
            artist: 'LANY',
            album: 'gg bb xx',
            duration: const Duration(minutes: 2, seconds: 58),
            genre: 'Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFA5EAB7), Color(0xFF10B981)],
            plays: '95.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-lany-5',
            title: 'Super Far',
            artist: 'LANY',
            album: 'LANY',
            duration: const Duration(minutes: 3, seconds: 23),
            genre: 'Indie Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFFA5EAB7), Color(0xFF10B981)],
            plays: '124.7M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'global-coldplay',
        title: 'Coldplay Radio',
        artistName: 'Coldplay',
        subtitle: 'With The Fray, OneRepublic, Imagine Dragons and more',
        backgroundColor: const Color(0xFF7DD3FC),
        gradientColors: const [Color(0xFF7DD3FC), Color(0xFF0284C7)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-global-cp-1',
            title: 'Yellow',
            artist: 'Coldplay',
            album: 'Parachutes',
            duration: const Duration(minutes: 4, seconds: 29),
            genre: 'Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF7DD3FC), Color(0xFF0284C7)],
            plays: '410.2M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-cp-2',
            title: 'Fix You',
            artist: 'Coldplay',
            album: 'X&Y',
            duration: const Duration(minutes: 4, seconds: 55),
            genre: 'Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF7DD3FC), Color(0xFF0284C7)],
            plays: '385.9M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-cp-3',
            title: 'The Scientist',
            artist: 'Coldplay',
            album: 'A Rush of Blood to the Head',
            duration: const Duration(minutes: 5, seconds: 9),
            genre: 'Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF7DD3FC), Color(0xFF0284C7)],
            plays: '360.4M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-cp-4',
            title: 'Viva La Vida',
            artist: 'Coldplay',
            album: 'Viva La Vida',
            duration: const Duration(minutes: 4, seconds: 2),
            genre: 'Alternative Rock',
            imageUrl: '',
            gradientColors: const [Color(0xFF7DD3FC), Color(0xFF0284C7)],
            plays: '420.0M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-cp-5',
            title: 'A Sky Full of Stars',
            artist: 'Coldplay',
            album: 'Ghost Stories',
            duration: const Duration(minutes: 4, seconds: 28),
            genre: 'Pop / Dance',
            imageUrl: '',
            gradientColors: const [Color(0xFF7DD3FC), Color(0xFF0284C7)],
            plays: '315.6M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
      RadioStation(
        id: 'global-edsheeran',
        title: 'Ed Sheeran Radio',
        artistName: 'Ed Sheeran',
        subtitle: 'With Shawn Mendes, James Arthur, Lewis Capaldi and more',
        backgroundColor: const Color(0xFF86EFAC),
        gradientColors: const [Color(0xFF86EFAC), Color(0xFF16A34A)],
        avatarUrls: const [],
        songs: [
          Song(
            id: 'radio-global-es-1',
            title: 'Shape of You',
            artist: 'Ed Sheeran',
            album: '÷ (Divide)',
            duration: const Duration(minutes: 3, seconds: 53),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF86EFAC), Color(0xFF16A34A)],
            plays: '520.1M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-es-2',
            title: 'Perfect',
            artist: 'Ed Sheeran',
            album: '÷ (Divide)',
            duration: const Duration(minutes: 4, seconds: 23),
            genre: 'Pop / Ballad',
            imageUrl: '',
            gradientColors: const [Color(0xFF86EFAC), Color(0xFF16A34A)],
            plays: '460.8M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-es-3',
            title: 'Thinking Out Loud',
            artist: 'Ed Sheeran',
            album: 'x (Multiply)',
            duration: const Duration(minutes: 4, seconds: 41),
            genre: 'Pop / Soul',
            imageUrl: '',
            gradientColors: const [Color(0xFF86EFAC), Color(0xFF16A34A)],
            plays: '390.2M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-es-4',
            title: 'Photograph',
            artist: 'Ed Sheeran',
            album: 'x (Multiply)',
            duration: const Duration(minutes: 4, seconds: 18),
            genre: 'Pop',
            imageUrl: '',
            gradientColors: const [Color(0xFF86EFAC), Color(0xFF16A34A)],
            plays: '340.5M',
            lyrics: const [],
            isPreview: false,
          ),
          Song(
            id: 'radio-global-es-5',
            title: 'Bad Habits',
            artist: 'Ed Sheeran',
            album: '= (Equals)',
            duration: const Duration(minutes: 3, seconds: 51),
            genre: 'Pop / Dance',
            imageUrl: '',
            gradientColors: const [Color(0xFF86EFAC), Color(0xFF16A34A)],
            plays: '280.9M',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      ),
    ];
  }

  /// Fetches dynamic Global / Pop Radio stations
  Future<List<RadioStation>> fetchGlobalRadios({http.Client? client}) async {
    final artists = [
      'Maroon 5',
      'Bruno Mars',
      'LANY',
      'Coldplay',
      'Ed Sheeran',
    ];
    final futures = artists.map((artist) async {
      try {
        return await searchSpotifyRadio(artist, client: client);
      } catch (_) {
        return _fallbackGlobalRadios().firstWhere(
          (s) => s.artistName.toLowerCase().contains(artist.toLowerCase()),
          orElse: () =>
              buildArtistRadio(artistName: artist, existingSongs: const []),
        );
      }
    });

    final results = await Future.wait(futures);
    _cachedGlobalRadios = results;
    unawaited(
      LocalDatabase.instance.setSetting(
        'cached_global_radios',
        jsonEncode(results.map((r) => r.toMap()).toList()),
      ),
    );
    return results;
  }

  /// Clears in-memory cache (useful for tests)
  void clearCache() {
    _radioCache.clear();
    _cachedTrendingRadios.clear();
    _cachedOpmRadios.clear();
    _cachedGlobalRadios.clear();
  }
}
