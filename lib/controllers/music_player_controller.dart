import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;
import 'package:audio_session/audio_session.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import '../auth/auth_service.dart';
import '../data/local_database.dart';
import '../models/cloud_sync_outcome.dart';
import '../models/equalizer_preset.dart';
import '../models/song_model.dart';
import '../services/audio_capabilities.dart';
import '../services/audio_equalizer_service.dart';
import '../services/app_volume_service.dart';
import '../services/cloud_playlist_sync_service.dart';
import '../services/local_files_import_service.dart';
import '../services/media_kit_playback_engine.dart';
import '../services/playback_engine.dart';
import '../services/playlist_persistence_service.dart';
import '../services/provider_proxy.dart';
import '../services/radio_discovery_service.dart';
import '../services/spotify_import_service.dart';
import '../services/soundcloud_hls_downloader.dart';
import '../services/system_media_session_service.dart';
import '../services/track_enrichment_service.dart';
import '../services/web_offline_audio.dart';
import '../services/web_youtube_audio_resolver.dart';

enum PlaybackRepeatMode { off, all, one }

/// Result of merging Spotify-imported tracks into a playlist.
class SpotifyPlaylistImportResult {
  final String playlistId;
  final int addedCount;
  final int reusedLocalCount;

  /// Outcome of the cross-device Firestore copy; null when the import was
  /// created on the synchronous path which does not await the cloud write.
  final CloudSyncOutcome? cloudOutcome;

  const SpotifyPlaylistImportResult({
    required this.playlistId,
    required this.addedCount,
    required this.reusedLocalCount,
    this.cloudOutcome,
  });
}

class _DownloadTask {
  final Song song;
  final List<Song> playlistSongs;
  final MusicPlaylist? playlist;
  final String? title;
  final String? subtitle;
  final List<Completer<bool>> completers;

  _DownloadTask({
    required this.song,
    required this.playlistSongs,
    this.playlist,
    this.title,
    this.subtitle,
    required this.completers,
  });
}

Object? _decodePlaybackStateJson(String raw) => jsonDecode(raw);

class MusicPlayerController extends ChangeNotifier {
  /// Files below this are treated as truncated/incomplete audio.
  static const int _minimumAudioFileBytes = 50000;

  /// Legacy 30-second preview cutoff. Kept for preview detection, but full
  /// downloads smaller than this are now trusted when the database marks
  /// them as non-preview.
  static const int _previewFileSizeThreshold = 1600000;

  /// Containers the downloader can produce. YouTube resolves to WebM/Opus
  /// more often than M4A, so downloads keep the real container instead of
  /// being renamed to `.m4a` and relying on the player to sniff it.
  static const List<String> _audioExtensions = [
    '.m4a',
    '.mp3',
    '.mp4',
    '.aac',
    '.wav',
    '.ogg',
    '.webm',
    '.opus',
    '.flac',
  ];

  static const List<String> _staleAudioIdPrefixes = [
    'spotify-',
    'itunes-',
    'radio-',
    'preset-',
    'artist-',
    'dyn-',
    'discovery-',
    'dm-',
    'recent-',
    'seed-',
  ];

  static bool _isStaleAudioCatalogId(String id) =>
      _staleAudioIdPrefixes.any(id.startsWith);

  /// Picks the on-disk extension for a downloaded stream.
  ///
  /// The response [contentType] wins when the server sends one; otherwise the
  /// URL (including a `mime=` query parameter) is inspected. Falling back to
  /// `.m4a` keeps older downloads discoverable.
  static String _audioExtensionForUrl(String url, {String? contentType}) {
    final mime = (contentType ?? '').toLowerCase().trim();
    if (mime.isNotEmpty) {
      if (mime.contains('audio/mpeg') && !mime.contains('audio/mp4')) {
        return '.mp3';
      }
      if (mime.contains('audio/mp4') ||
          mime.contains('audio/x-m4a') ||
          mime.contains('audio/m4a')) {
        return '.m4a';
      }
      if (mime.contains('audio/aac')) return '.aac';
      if (mime.contains('audio/wav') || mime.contains('audio/x-wav')) {
        return '.wav';
      }
      if (mime.contains('audio/flac') || mime.contains('audio/x-flac')) {
        return '.flac';
      }
      if (mime.contains('audio/opus') || mime.contains('audio/ogg')) {
        return '.ogg';
      }
      if (mime.contains('audio/webm') || mime.contains('video/webm')) {
        return '.webm';
      }
    }

    final lower = url.toLowerCase();
    final mimeParam = RegExp(
      r'[?&](?:mime|mimetype|type)=([^&]+)',
    ).firstMatch(lower)?.group(1);
    if (mimeParam != null && mimeParam.isNotEmpty) {
      final decoded = Uri.decodeComponent(mimeParam);
      // Guard against `type=audio`-style values that carry no container.
      if (decoded.contains('/')) {
        return _audioExtensionForUrl('', contentType: decoded);
      }
    }
    for (final ext in _audioExtensions) {
      if (lower.contains(ext)) return ext;
    }
    return '.m4a';
  }

  final List<Song> _allSongs = [];
  final List<MusicPlaylist> _playlists = [];
  final List<MusicPlaylist> _exploreRadioPlaylists = [];
  final Set<String> _deletedPlaylistIds = <String>{};
  late final UnmodifiableListView<MusicPlaylist> _playlistsView =
      UnmodifiableListView<MusicPlaylist>(_playlists);
  late List<Song> _queue;
  int _currentIndex = 0;

  /// O(1) lookup for [_allSongs]. Rebuilt lazily only when the list structure
  /// changes, instead of scanning the whole library for every row/playlist
  /// check (which made large libraries quadratic).
  final Map<String, Song> _songIndex = <String, Song>{};
  int _songsRevision = 0;
  int _indexedSongsRevision = -1;

  /// Playback progress is published separately from [notifyListeners] so the
  /// whole dashboard/library is not rebuilt 3x per second while a song plays.
  /// Only the small widgets that display progress listen to this notifier.
  final ValueNotifier<Duration> _positionNotifier = ValueNotifier<Duration>(
    Duration.zero,
  );

  bool _isPlaying = false;
  Duration _currentPosition = Duration.zero;
  Duration _audioDuration = Duration.zero;
  double _volume = 1.0;
  double _prevVolume = 1.0;
  bool _isMuted = false;
  bool _isShuffle = false;
  PlaybackRepeatMode _repeatMode = PlaybackRepeatMode.all;
  Timer? _playbackTimer;

  /// Responsive position-stream throttle so lyrics tracking and slider update smoothly (~16x/sec).
  DateTime _lastPositionNotify = DateTime(0);
  static const _positionNotifyInterval = Duration(milliseconds: 60);

  // Real audio player. The Android equalizer and loudness effects are attached
  // to the same audio session so setting changes modify the actual output.
  final AudioEqualizerService _equalizer = AudioEqualizerService();
  final AndroidLoudnessEnhancer _loudnessEnhancer = AndroidLoudnessEnhancer();

  /// The active audio backend. On Windows this is the libmpv engine; tests
  /// and mobile keep the original `just_audio` player behind the same facade.
  late final PlaybackEngine _audioPlayer = _createPlaybackEngine();

  /// The un-wrapped `just_audio` player on mobile, kept so the patched Android
  /// implementation's `setMonoAudio` channel can be reached directly.
  AudioPlayer? _justAudioPlayer;

  PlaybackEngine _createPlaybackEngine() {
    if (AudioCapabilities.isWindows) {
      try {
        return MediaKitPlaybackEngine(initialVolume: 1.0);
      } catch (e) {
        debugPrint(
          '[MusicPlayerController] MediaKit engine init failed, falling back: $e',
        );
      }
    }
    final player = AudioPlayer(
      useProxyForRequestHeaders: false,
      audioPipeline: AudioEqualizerService.isPlatformSupported
          ? AudioPipeline(
              androidAudioEffects: [_equalizer.effect, _loudnessEnhancer],
            )
          : null,
    );
    _justAudioPlayer = player;
    return JustAudioPlaybackEngine(player);
  }

  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration?>? _durationSub;
  StreamSubscription<PlayerState>? _playerStateSub;
  StreamSubscription<PlaybackEvent>? _playbackEventSub;
  StreamSubscription<int?>? _audioSessionSub;
  StreamSubscription<EngineHandoff>? _engineHandoffSub;
  bool _audioPlayerHasSource = false;

  /// Id of the song whose audio is actually loaded in [_audioPlayer].
  ///
  /// [currentSong] only reports the queue cursor, which points at the first
  /// saved track before the user has pressed play. Hot-swapping an enrichment
  /// based on that alone started playback on its own.
  String? _loadedSongId;

  /// The exact audio source (and preview flag) that was handed to
  /// [_audioPlayer] for [_loadedSongId].
  ///
  /// Enrichment normally lands on a *copy* of the queue song, so comparing
  /// that copy's own before/after values (or `currentSong.audioUrl`, which can
  /// still be empty mid-load) mistook the same file for a new source and
  /// reloaded a downloaded track several times right after it started.
  String? _loadedAudioUrl;
  bool _loadedWasPreview = false;
  bool _isPlayingAudioInProgress = false;

  /// Id of the song whose audio load is currently in flight, so a request for
  /// a different song can supersede it instead of being dropped.
  String? _loadingSongId;
  int _playSessionId = 0;

  /// Guards [_onSongComplete] against duplicate completion signals.
  ///
  /// The player-state stream and the playback heartbeat timer can both report
  /// the same finished track (a 164s file with a 163s expected duration is a
  /// common trigger). Without this guard the first signal advanced to the next
  /// song and the second one immediately skipped that song too
  /// (Lil Kasalanan Shortie -> Babaero -> Burgis).
  bool _completionHandled = false;

  /// When an enrichment hot-swap arrives while [_isPlayingAudioInProgress] is
  /// true, [_playCurrentSongAudio] returns immediately and the new full-track
  /// URL is never loaded. This flag tells the `finally` block to re-enter
  /// [_playCurrentSongAudio] once the current attempt finishes.
  bool _pendingHotSwapReload = false;
  Duration _pendingHotSwapResumePosition = Duration.zero;

  // Keyless enrichment (full-length audio + lyrics) for Spotify imports.
  final TrackEnrichmentService _enrichment = TrackEnrichmentService();
  final Set<String> _enrichingIds = {};
  final Set<String> _enrichedIds = {};

  /// Preview tracks re-attempt a full-length upgrade on a cooldown so an
  /// old 30s import self-heals without spamming Saavn/YouTube on every tick.
  final Map<String, DateTime> _fullUpgradeAttemptedAt = {};
  static const _fullUpgradeCooldown = Duration(seconds: 15);

  /// Failed full-length resolve attempts this session per song. Feeds the
  /// exponential backoff in [_shouldAttemptFullUpgrade] so a track whose
  /// sources are unreachable does not hammer Saavn/YouTube/web search every
  /// 15s. The map is in-memory only, so a stuck preview always restarts at
  /// the 15s interval on the next app start — it is never marked done.
  final Map<String, int> _fullTrackAttemptCount = {};

  /// Per-song lyrics lookup backoff so lyrics views that rebuild (or a track
  /// whose providers have no lyrics) do not re-query every provider endlessly.
  final Map<String, DateTime> _lyricsLookupAttemptedAt = {};
  final Map<String, int> _lyricsLookupFailureCount = {};
  static const _lyricsLookupCooldown = Duration(seconds: 15);

  /// YouTube URLs expire after a few hours; each successful play re-arms a
  /// single refresh so an expired saved URL resolves fresh instead of
  /// going silent.
  final Set<String> _ytRefreshAttemptedIds = {};

  /// Consecutive audio-source load failures per song in this session. Recovery
  /// re-resolves the stream once; if the fresh source also fails there is no
  /// point hot-swapping the same broken track forever (a stale YouTube URL
  /// that keeps answering 403 used to relaunch the player in a loop and leave
  /// `_isPlayingAudioInProgress` stuck, so every later tap was ignored).
  /// Cleared as soon as real playback advances.
  final Map<String, int> _playbackFailureCount = {};

  /// How many load failures are tolerated before automatic recovery stops.
  /// The user can always retry manually (tap / play), which starts a fresh
  /// budget.
  static const int _maxPlaybackLoadFailures = 2;

  /// Test seam for the bounded playback-recovery policy.
  @visibleForTesting
  static bool shouldAbandonPlaybackForTesting(int failures) =>
      failures >= _maxPlaybackLoadFailures;

  /// Songs currently playing a bundled offline fallback asset (playback-only).
  /// Their in-memory audioUrl/lyrics are placeholders so real enrichment can
  /// still overwrite them when connectivity returns. Without this, assigning
  /// a fallback would clear isSilentPlaceholder / fill lyrics and permanently
  /// block the background upgrade, leaving the track on the wrong audio with
  /// a stuck slider + lyrics tracker both offline and back online.
  final Set<String> _offlineFallbackIds = {};

  /// Hard ceiling for the session-scoped id collections below. They only cache
  /// "already resolved / already tried" hints, so evicting the oldest entry at
  /// worst repeats one enrichment or refresh attempt; nothing durable is lost.
  @visibleForTesting
  static const int sessionIdCollectionCap = 2000;

  /// Attempt timestamps older than this can never gate a retry (the full-upgrade
  /// backoff tops out at 5 minutes), so they are dropped instead of kept forever.
  @visibleForTesting
  static const Duration sessionAttemptRetention = Duration(hours: 1);

  /// Drops the oldest entries of an insertion-ordered set down to the cap.
  @visibleForTesting
  static void trimSessionSet(Set<String> ids) {
    if (ids.length <= sessionIdCollectionCap) return;
    final excess = ids.length - sessionIdCollectionCap;
    for (final id in ids.take(excess).toList(growable: false)) {
      ids.remove(id);
    }
  }

  /// Same as [trimSessionSet], for the insertion-ordered session maps.
  @visibleForTesting
  static void trimSessionMap<T>(Map<String, T> entries) {
    if (entries.length <= sessionIdCollectionCap) return;
    final excess = entries.length - sessionIdCollectionCap;
    for (final key in entries.keys.take(excess).toList(growable: false)) {
      entries.remove(key);
    }
  }

  /// Forgets session state for tracks that left the library and queue entirely.
  @visibleForTesting
  static void pruneRemovedSessionIds(Set<String> ids, Set<String> liveIds) {
    ids.removeWhere((id) => !liveIds.contains(id));
  }

  /// Drops attempt timestamps that are too old to gate another retry.
  @visibleForTesting
  static void pruneAgedSessionAttempts(
    Map<String, DateTime> attempts,
    DateTime now,
  ) {
    final cutoff = now.subtract(sessionAttemptRetention);
    attempts.removeWhere((_, at) => at.isBefore(cutoff));
  }

  /// Enforces the caps and TTL after a new id or attempt is recorded.
  void _enforceSessionCaps() {
    trimSessionSet(_enrichedIds);
    trimSessionSet(_ytRefreshAttemptedIds);
    trimSessionSet(_offlineFallbackIds);
    trimSessionMap(_fullUpgradeAttemptedAt);
    trimSessionMap(_fullTrackAttemptCount);
    trimSessionMap(_lyricsLookupAttemptedAt);
    trimSessionMap(_lyricsLookupFailureCount);
    trimSessionMap(_playbackFailureCount);
    pruneAgedSessionAttempts(_fullUpgradeAttemptedAt, DateTime.now());
    pruneAgedSessionAttempts(_lyricsLookupAttemptedAt, DateTime.now());
  }

  /// Drops session state for songs removed from the library or queue, then
  /// re-applies the caps/TTL. Retry logic only reads these for live tracks, so
  /// a removed track never needs its entry again.
  void _pruneSessionCollections() {
    final liveIds = <String>{
      for (final s in _allSongs) s.id,
      for (final s in _queue) s.id,
    };
    pruneRemovedSessionIds(_enrichedIds, liveIds);
    pruneRemovedSessionIds(_ytRefreshAttemptedIds, liveIds);
    pruneRemovedSessionIds(_offlineFallbackIds, liveIds);
    _fullUpgradeAttemptedAt.removeWhere((id, _) => !liveIds.contains(id));
    _fullTrackAttemptCount.removeWhere((id, _) => !liveIds.contains(id));
    _lyricsLookupAttemptedAt.removeWhere((id, _) => !liveIds.contains(id));
    _lyricsLookupFailureCount.removeWhere((id, _) => !liveIds.contains(id));
    _playbackFailureCount.removeWhere((id, _) => !liveIds.contains(id));
    pruneAgedSessionAttempts(_fullUpgradeAttemptedAt, DateTime.now());
    pruneAgedSessionAttempts(_lyricsLookupAttemptedAt, DateTime.now());
    _enforceSessionCaps();
  }

  /// Last time the position stream emitted a non-zero position. Used by the
  /// stall watchdog to detect a remote URL stuck in buffering (muted + frozen
  /// slider/lyrics) and fall back to a local file instead of hanging forever.
  DateTime? _lastPositionUpdate;
  Timer? _stallWatchdog;

  /// Anchor for bridging gaps between native position ticks. The cursor is
  /// advanced by real wall-clock elapsed time (base + elapsed) instead of a
  /// fixed +500 ms per timer tick, which accumulated drift and made the lyrics
  /// highlight trail the vocal on engines with sparse position streams.
  Duration? _interpolationBase;
  DateTime? _interpolationStartedAt;

  String _searchQuery = '';
  String _selectedGenre = 'All';
  int _currentNavIndex = 0; // 0: Home, 1: Explore, 2: Library, 3: Favorites

  /// Monotonically increasing version counter bumped whenever any song's
  /// audio locating, preview-to-full track resolution, or offline caching status changes.
  int _locatingStatusVersion = 0;
  int get locatingStatusVersion => _locatingStatusVersion;

  void bumpLocatingVersion() {
    _locatingStatusVersion++;
    notifyListeners();
  }

  void _unmuteOnPlay() {
    var changed = false;
    if (_isMuted) {
      _isMuted = false;
      changed = true;
    }
    if (_volume <= 0.05) {
      _volume = _prevVolume > 0.05 ? _prevVolume : 0.8;
      changed = true;
    }
    if (changed && AudioCapabilities.isWindows) {
      _applyWindowsVolume();
      _scheduleWindowsVolumePersist();
    }
  }

  static const String _equalizerPresetSetting = 'equalizer_preset';
  static const String _equalizerBandsSetting = 'equalizer_custom_bands';
  static const String _equalizerEnabledSetting = 'equalizer_enabled';

  String _equalizerPreset = 'Flat';
  List<double> _customEqualizerBands = const [0, 0, 0, 0, 0];
  bool _equalizerEnabled = false;

  String get equalizerPreset => _equalizerPreset;

  List<double> get customEqualizerBands => _customEqualizerBands;

  /// Whether the equalizer curve is applied at all.
  ///
  /// Turning this off pushes a flat curve so the native Android effect and the
  /// Windows libmpv filter both bypass, and the choice survives a restart.
  bool get equalizerEnabled => _equalizerEnabled;

  EqualizerPreset get currentEqualizer {
    if (_equalizerPreset == EqualizerPreset.custom.name) {
      return EqualizerPreset.customWithBands(_customEqualizerBands);
    }
    return EqualizerPreset.getByName(_equalizerPreset);
  }

  void setEqualizerPreset(String presetName, {bool save = true}) {
    _equalizerPreset = EqualizerPreset.getByName(presetName).name;
    _applyCurrentEqualizer();
    notifyListeners();
    if (save) {
      unawaited(_persistEqualizerPreset(_equalizerPreset));
      if (_equalizerPreset == EqualizerPreset.custom.name) {
        unawaited(_persistEqualizerBands(_customEqualizerBands));
      }
    }
  }

  /// Applies a user-edited five-band curve (dB) and selects the Custom preset.
  ///
  /// Sliders call this while dragging, so the native equalizer follows the
  /// curve immediately instead of only updating the drawing.
  void setCustomEqualizerBands(List<double> bands, {bool save = true}) {
    _customEqualizerBands = List<double>.unmodifiable(
      bands.map((band) => band.clamp(-12.0, 12.0).toDouble()),
    );
    _equalizerPreset = EqualizerPreset.custom.name;
    _applyCurrentEqualizer();
    notifyListeners();
    if (save) {
      unawaited(_persistEqualizerPreset(_equalizerPreset));
      unawaited(_persistEqualizerBands(_customEqualizerBands));
    }
  }

  /// Toggles the whole equalizer on or off and persists the choice.
  void setEqualizerEnabled(bool enabled, {bool save = true}) {
    if (_equalizerEnabled == enabled) return;
    _equalizerEnabled = enabled;
    _applyCurrentEqualizer();
    notifyListeners();
    if (save) unawaited(_persistEqualizerEnabled(_equalizerEnabled));
  }

  void _applyCurrentEqualizer() {
    // When disabled, send a flat curve; both the native Android stage and the
    // libmpv filter treat all-zero gains as a bypass, so no preset stays
    // audible behind the switch.
    final bands = _equalizerEnabled
        ? currentEqualizer.bands
        : const <double>[0, 0, 0, 0, 0];
    // Fire-and-forget: the service queues the latest curve until the native
    // effect has published its band layout.
    // ignore: discarded_futures
    _equalizer.applyBands(bands);
    _applyDesktopDsp();
  }

  /// Pushes the equalizer, normalizer, and mono downmix to the desktop engine.
  ///
  /// The facade makes this a no-op on mobile, where the Android effects own
  /// the pipeline instead.
  void _applyDesktopDsp() {
    if (!_audioPlayer.supportsNativeDsp) return;
    // ignore: discarded_futures
    _audioPlayer.applyDsp(
      DspSettings(
        equalizerEnabled:
            _equalizerEnabled && AudioCapabilities.supportsEqualizer,
        bands: currentEqualizer.bands,
        normalize: _normalizeVolume,
        mono: _monoAudio,
      ),
    );
  }

  Future<void> _loadEqualizerPreset() async {
    try {
      final savedPreset = await LocalDatabase.instance.getSetting(
        _equalizerPresetSetting,
      );
      final savedBands = await LocalDatabase.instance.getSetting(
        _equalizerBandsSetting,
      );
      final savedEnabled = await LocalDatabase.instance.getSetting(
        _equalizerEnabledSetting,
      );
      _customEqualizerBands = _parseCustomBands(savedBands);
      if (savedPreset != null && savedPreset.isNotEmpty) {
        _equalizerPreset = EqualizerPreset.getByName(savedPreset).name;
      }
      if (savedEnabled != null && savedEnabled.isNotEmpty) {
        _equalizerEnabled = savedEnabled == 'true' || savedEnabled == '1';
      }
    } catch (_) {}
    _applyCurrentEqualizer();
    notifyListeners();
  }

  static List<double> _parseCustomBands(String? raw) {
    const flat = <double>[0, 0, 0, 0, 0];
    if (raw == null || raw.trim().isEmpty) return flat;
    final parsed = raw
        .split(',')
        .map((value) => double.tryParse(value.trim()))
        .whereType<double>()
        .toList();
    if (parsed.length != EqualizerPreset.frequencyLabels.length) return flat;
    return parsed
        .map((value) => value.clamp(-12.0, 12.0).toDouble())
        .toList(growable: false);
  }

  Future<void> _persistEqualizerPreset(String preset) =>
      LocalDatabase.instance.saveSetting(_equalizerPresetSetting, preset);

  Future<void> _persistEqualizerBands(List<double> bands) => LocalDatabase
      .instance
      .saveSetting(_equalizerBandsSetting, bands.join(','));

  Future<void> _persistEqualizerEnabled(bool enabled) => LocalDatabase.instance
      .saveSetting(_equalizerEnabledSetting, enabled.toString());

  static const String allowExplicitSettingKey = 'allow_explicit';
  static const String visualizerSettingKey = 'canvas_animation';

  bool _allowExplicit = true;
  bool _visualizerEnabled = true;
  bool _autoDownloadOnImport = true;

  /// False when the user enabled the Explicit Content Filter (i.e. the
  /// "Allow playback of explicit-rated content" switch is off).
  bool get allowExplicit => _allowExplicit;

  /// Whether the animated audio wave visualizer should be rendered.
  bool get visualizerEnabled => _visualizerEnabled;

  /// Whether newly imported playlists automatically begin downloading
  /// with 3 concurrent workers for offline mode.
  bool get autoDownloadOnImport => _autoDownloadOnImport;

  set autoDownloadOnImport(bool value) {
    _autoDownloadOnImport = value;
    notifyListeners();
  }

  void setAllowExplicit(bool allow, {bool save = true}) {
    if (_allowExplicit != allow) {
      _allowExplicit = allow;
      if (!allow && (currentSong?.isExplicit ?? false)) {
        pause();
        _notifyExplicitBlocked(currentSong!);
      }
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          allowExplicitSettingKey,
          allow.toString(),
        ),
      );
    }
  }

  void setVisualizerEnabled(bool enabled, {bool save = true}) {
    if (_visualizerEnabled != enabled) {
      _visualizerEnabled = enabled;
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          visualizerSettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  // Playback settings persisted in `app_settings` and consumed by the audio
  // pipeline. The Settings screen used to write these keys without anything
  // ever reading them, so every toggle was a no-op.

  static const String autoLyricsSettingKey = 'auto_lyrics';
  static const String streamingQualitySettingKey = 'streaming_quality';
  static const String downloadQualitySettingKey = 'download_quality';
  static const String gaplessPlaybackSettingKey = 'gapless_playback';
  static const String automixSettingKey = 'automix';
  static const String normalizeVolumeSettingKey = 'normalize_volume';
  static const String monoAudioSettingKey = 'mono_audio';
  static const String autoplaySettingKey = 'autoplay';
  static const String crossfadeSettingKey = 'crossfade';
  static const String dataSaverModeSettingKey = 'data_saver_mode';
  static const String reduceAnimationsSettingKey = 'reduce_animations';

  /// Per-song manual lyrics calibration, persisted as
  /// `lyrics_offset_ms:<songId>` so a track keeps its calibration across
  /// launches and across Windows / Android / web.
  static const String lyricsOffsetSettingPrefix = 'lyrics_offset_ms:';
  static const String lyricsGlobalOffsetSettingKey = 'lyrics_offset_global_ms';
  static const Duration lyricsOffsetLimit = Duration(seconds: 5);
  final Map<String, int> _lyricsOffsetsMs = <String, int>{};
  int _lyricsGlobalOffsetMs = 0;

  /// Manual calibration the user applied to [song] (0 when untouched).
  int lyricsOffsetMsFor(Song song) => _lyricsOffsetsMs[song.id] ?? 0;

  /// Device-wide calibration shared by every track, compensating for output
  /// latency (e.g. Bluetooth sink buffers) that is the same for all audio.
  int get lyricsGlobalOffsetMs => _lyricsGlobalOffsetMs;

  /// Total lead used by the lyrics tracker: the automatic buffer-latency
  /// compensation plus this device's calibration and this song's calibration.
  Duration lyricsLeadOffsetFor(Song song) =>
      Song.defaultLyricsLeadOffset +
      Duration(milliseconds: _lyricsGlobalOffsetMs + lyricsOffsetMsFor(song));

  /// Nudges the lyric highlight for [song]. Positive values highlight earlier
  /// (lyrics feel ahead), negative values highlight later (lyrics feel behind).
  Future<void> setLyricsOffset(Song song, Duration offset) async {
    final limit = lyricsOffsetLimit.inMilliseconds;
    final clamped = offset.inMilliseconds.clamp(-limit, limit);
    final key = '$lyricsOffsetSettingPrefix${song.id}';
    if (clamped == 0) {
      _lyricsOffsetsMs.remove(song.id);
      await LocalDatabase.instance.removeSetting(key);
    } else {
      _lyricsOffsetsMs[song.id] = clamped;
      await LocalDatabase.instance.saveSetting(key, '$clamped');
    }
    notifyListeners();
  }

  /// Nudges the lyric highlight for every track on this device. Same sign
  /// convention as [setLyricsOffset].
  Future<void> setGlobalLyricsOffset(Duration offset) async {
    final limit = lyricsOffsetLimit.inMilliseconds;
    final clamped = offset.inMilliseconds.clamp(-limit, limit);
    if (clamped == 0) {
      _lyricsGlobalOffsetMs = 0;
      await LocalDatabase.instance.removeSetting(lyricsGlobalOffsetSettingKey);
    } else {
      _lyricsGlobalOffsetMs = clamped;
      await LocalDatabase.instance.saveSetting(
        lyricsGlobalOffsetSettingKey,
        '$clamped',
      );
    }
    notifyListeners();
  }

  void _loadLyricsOffsets(Map<String, String> settings) {
    _lyricsOffsetsMs.clear();
    final global = int.tryParse(settings[lyricsGlobalOffsetSettingKey] ?? '');
    final limit = lyricsOffsetLimit.inMilliseconds;
    _lyricsGlobalOffsetMs = global?.clamp(-limit, limit) ?? 0;
    settings.forEach((key, value) {
      if (!key.startsWith(lyricsOffsetSettingPrefix)) return;
      final id = key.substring(lyricsOffsetSettingPrefix.length);
      final ms = int.tryParse(value);
      if (id.isNotEmpty && ms != null) {
        _lyricsOffsetsMs[id] = ms;
      }
    });
  }

  /// Data Saver caps every freshly resolved stream at 96 kbps.
  static const int dataSaverBitrateKbps = 96;

  bool _autoLyrics = false;
  bool _gaplessPlayback = false;
  bool _automix = true;
  bool _normalizeVolume = false;
  bool _monoAudio = false;
  bool _autoplay = true;
  bool _dataSaverMode = false;
  bool _reduceAnimations = false;
  bool _isLoadingPlaylists = true;
  // New accounts/installs start on "Automatic"; the user can opt into
  // Very High / High from the Media Quality picker afterwards.
  String _streamingQuality = 'Automatic';
  String _downloadQuality = 'Automatic';
  double _crossfadeSeconds = 4.0;

  /// Whether saved playlists are currently being loaded from local storage.
  bool get isLoadingPlaylists => _isLoadingPlaylists;

  /// Pop the lyrics sheet automatically whenever a new song starts.
  bool get autoLyrics => _autoLyrics;

  /// Whether animations, visualizers, and heavy transitions should be minimized.
  bool get reduceAnimations => _reduceAnimations;

  /// Whether auto-advance should start the next track immediately instead of
  /// inserting the artificial 500 ms gap. True gapless playback still depends
  /// on the source and the native engine.
  bool get gaplessPlayback => _gaplessPlayback;

  /// Whether automatic transitions fade out/in using [crossfadeSeconds].
  bool get automix => _automix;

  /// Whether the Android loudness enhancer is boosting quiet tracks.
  bool get normalizeVolume => _normalizeVolume;

  /// Saved mono preference. `just_audio` 0.9.x exposes no channel-mapping
  /// processor, so the value is kept for engines that can honour it.
  bool get monoAudio => _monoAudio;

  /// Whether the queue should be extended with similar local songs when the
  /// user's own queue runs out.
  bool get autoplay => _autoplay;

  /// Reduces mobile data use by capping freshly resolved streams. Playback
  /// caching still follows the song that is currently being played; it is a
  /// temporary copy and is not a user-requested download.
  bool get dataSaverMode => _dataSaverMode;

  String get streamingQuality => _streamingQuality;

  String get downloadQuality => _downloadQuality;

  double get crossfadeSeconds => _crossfadeSeconds;

  /// Preferred bitrate parsed from labels such as `High (160 kbps)`.
  /// `null` means "Automatic" (keep the resolver's default choice).
  static int? qualityBitrateKbps(String quality) {
    if (quality.trim().toLowerCase().startsWith('automatic')) return null;
    final match = RegExp(r'(\d+)').firstMatch(quality);
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  int? get streamingQualityKbps => qualityBitrateKbps(_streamingQuality);

  int? get downloadQualityKbps => qualityBitrateKbps(_downloadQuality);

  /// Bitrate actually used for newly resolved playback streams.
  int? get effectiveStreamingQualityKbps =>
      _dataSaverMode ? dataSaverBitrateKbps : streamingQualityKbps;

  /// Bitrate actually used for newly resolved downloads.
  int? get effectiveDownloadQualityKbps =>
      _dataSaverMode ? dataSaverBitrateKbps : downloadQualityKbps;

  void setAutoLyrics(bool enabled, {bool save = true}) {
    if (_autoLyrics != enabled) {
      _autoLyrics = enabled;
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          autoLyricsSettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  void setGaplessPlayback(bool enabled, {bool save = true}) {
    if (_gaplessPlayback != enabled) {
      _gaplessPlayback = enabled;
      notifyListeners();
    }
    _syncEngineTransitions();
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          gaplessPlaybackSettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  void setAutomix(bool enabled, {bool save = true}) {
    if (_automix != enabled) {
      _automix = enabled;
      if (!enabled) _cancelAutomixFade();
      notifyListeners();
    }
    _syncEngineTransitions();
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          automixSettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  void setNormalizeVolume(bool enabled, {bool save = true}) {
    if (_normalizeVolume != enabled) {
      _normalizeVolume = enabled;
      unawaited(_applyLoudnessNormalization());
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          normalizeVolumeSettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  void setMonoAudio(bool enabled, {bool save = true}) {
    if (_monoAudio != enabled) {
      _monoAudio = enabled;
      // Android downmixes in the patched just_audio sink; Windows downmixes in
      // the engine's FFmpeg filter chain.
      unawaited(_applyMonoAudio());
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          monoAudioSettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  /// Pushes the mono preference to whichever engine is active.
  Future<void> _applyMonoAudio() async {
    if (AudioCapabilities.isAndroid) {
      if (!await _pushMonoSettingToJustAudio()) return;
      // The processor is activated when the sink is configured, so reload the
      // current source to make a live toggle audible without stopping playback.
      if (_audioPlayerHasSource && _isPlaying && _loadedSongId != null) {
        final resumeAt = _currentPosition;
        await _playCurrentSongAudio();
        if (resumeAt > Duration.zero) {
          seekTo(resumeAt);
        }
      }
      return;
    }
    _applyDesktopDsp();
  }

  /// Sends the mono flag to the patched just_audio player without reloading.
  ///
  /// Returns false when the native player has not been initialized yet; the
  /// flag is retried from [_markSourceLoaded] once a source is attached.
  Future<bool> _pushMonoSettingToJustAudio() async {
    if (!AudioCapabilities.isAndroid) return false;
    final player = _justAudioPlayer;
    if (player == null) return false;
    try {
      await player.setMonoAudio(_monoAudio);
      return true;
    } on MissingPluginException {
      debugPrint(
        '[MusicPlayerController] setMonoAudio unavailable yet on this Android player; will retry later',
      );
      return false;
    } catch (e) {
      debugPrint('[MusicPlayerController] setMonoAudio failed: $e');
      return false;
    }
  }

  void setAutoplay(bool enabled, {bool save = true}) {
    if (_autoplay != enabled) {
      _autoplay = enabled;
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          autoplaySettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  void setDataSaverMode(bool enabled, {bool save = true}) {
    if (_dataSaverMode != enabled) {
      _dataSaverMode = enabled;
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          dataSaverModeSettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  void setReduceAnimations(bool enabled, {bool save = true}) {
    if (_reduceAnimations != enabled) {
      _reduceAnimations = enabled;
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          reduceAnimationsSettingKey,
          enabled.toString(),
        ),
      );
    }
  }

  void setStreamingQuality(String quality, {bool save = true}) {
    if (_streamingQuality != quality) {
      _streamingQuality = quality;
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(streamingQualitySettingKey, quality),
      );
    }
  }

  void setDownloadQuality(String quality, {bool save = true}) {
    if (_downloadQuality != quality) {
      _downloadQuality = quality;
      notifyListeners();
    }
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(downloadQualitySettingKey, quality),
      );
    }
  }

  void setCrossfadeSeconds(double seconds, {bool save = true}) {
    final clamped = seconds.clamp(0.0, 12.0).toDouble();
    if (_crossfadeSeconds != clamped) {
      _crossfadeSeconds = clamped;
      notifyListeners();
    }
    _syncEngineTransitions();
    if (save) {
      unawaited(
        LocalDatabase.instance.saveSetting(
          crossfadeSettingKey,
          clamped.toString(),
        ),
      );
    }
  }

  /// Reads the playback settings from the shared settings map. Missing keys
  /// keep the documented defaults (matching the Settings screen).
  void _loadPlaybackSettings(Map<String, String> settings) {
    _gaplessPlayback = settings[gaplessPlaybackSettingKey] == 'true';
    _automix = settings[automixSettingKey] != 'false';
    _normalizeVolume = settings[normalizeVolumeSettingKey] == 'true';
    _monoAudio = settings[monoAudioSettingKey] == 'true';
    _autoplay = settings[autoplaySettingKey] != 'false';
    _autoLyrics = settings[autoLyricsSettingKey] == 'true';
    _dataSaverMode = settings[dataSaverModeSettingKey] == 'true';
    _reduceAnimations = settings[reduceAnimationsSettingKey] == 'true';

    final streaming = settings[streamingQualitySettingKey];
    if (streaming != null && streaming.trim().isNotEmpty) {
      _streamingQuality = streaming;
    }
    final download = settings[downloadQualitySettingKey];
    if (download != null && download.trim().isNotEmpty) {
      _downloadQuality = download;
    }
    final crossfade = double.tryParse(settings[crossfadeSettingKey] ?? '');
    if (crossfade != null) {
      _crossfadeSeconds = crossfade.clamp(0.0, 12.0).toDouble();
    }

    unawaited(_applyLoudnessNormalization());
    _syncEngineTransitions();
    unawaited(_applyMonoAudio());
  }

  /// The Android loudness enhancer only applies a gain offset; it has no
  /// ReplayGain metadata to normalise against. A small boost is still audible
  /// when the user turns the setting on, while "off" leaves output untouched.
  Future<void> _applyLoudnessNormalization() async {
    if (AudioCapabilities.isWindows) {
      // The desktop engine normalizes inside its filter chain.
      _applyDesktopDsp();
      return;
    }
    if (!AudioEqualizerService.isPlatformSupported) return;
    try {
      await _loudnessEnhancer.setEnabled(true);
      await _loudnessEnhancer.setTargetGain(_normalizeVolume ? 3.0 : 0.0);
    } catch (e) {
      debugPrint('[MusicPlayerController] Loudness enhancer error: $e');
    }
  }

  bool _isExplicitBlocked(Song? song) =>
      !_allowExplicit && (song?.isExplicit ?? false);

  String? _explicitBlockNotice;
  int _explicitBlockNoticeVersion = 0;

  String? get explicitBlockNotice => _explicitBlockNotice;
  int get explicitBlockNoticeVersion => _explicitBlockNoticeVersion;

  void clearExplicitBlockNotice() {
    _explicitBlockNotice = null;
  }

  void _notifyExplicitBlocked(Song song) {
    if (_disposed) return;
    _explicitBlockNotice =
        '“${song.title}” is marked explicit. Turn off “Explicit Content '
        'Filter” in Settings to allow it.';
    _explicitBlockNoticeVersion++;
    notifyListeners();
  }

  /// First index at or after [start] whose track is not blocked by the
  /// explicit-content filter (wraps around the list).
  int? _firstAllowedIndex(List<Song> songs, int start) {
    if (songs.isEmpty) return null;
    final normalized = start.clamp(0, songs.length - 1);
    for (var offset = 0; offset < songs.length; offset++) {
      final index = (normalized + offset) % songs.length;
      if (!_isExplicitBlocked(songs[index])) return index;
    }
    return null;
  }

  /// Effective volume to push to the native player.
  ///
  /// Equalization happens on the audio session via [AudioEqualizerService], so
  /// volume no longer doubles as a fake preset gain.
  double get _effectiveVolume {
    if (AudioCapabilities.isWindows) return 1.0;
    final baseVol = _isMuted ? 0.0 : (_volume > 0.05 ? _volume : 0.8);
    return baseVol.clamp(0.0, 1.0).toDouble();
  }

  // Automix uses the existing crossfade duration to duck the outgoing track
  // and ramp the incoming one in. The override is kept separate from
  // [_volume] so the user's slider value is not destroyed by a fade.
  Timer? _automixFadeTimer;
  double? _automixFadeLevel;
  bool _automixFadeInPending = false;

  double get _outputVolume => _automixFadeLevel ?? _effectiveVolume;

  /// Re-assert volume on the native player.
  ///
  /// ExoPlayer resets its volume while a source is being (re)prepared, so a
  /// value written before `play()` is often discarded and the track starts
  /// silent — the mute the user reported on imported Spotify tracks. Nudging
  /// volume on every ready transition and for a few seconds after play covers
  /// both the immediate and the late-activating cases.
  void _assertNativeVolume() {
    if (_disposed || !_audioPlayerHasSource) return;
    try {
      // ignore: discarded_futures
      _audioPlayer.setVolume(_outputVolume).catchError((_) {});
    } catch (_) {}
  }

  /// Spread the volume re-assertions over the first few seconds of playback.
  void _scheduleVolumeReasserts() {
    for (final delayMs in const [0, 80, 200, 450, 800, 1400, 2200, 3200]) {
      Future.delayed(Duration(milliseconds: delayMs), _assertNativeVolume);
    }
  }

  void _cancelAutomixFade({bool restore = true}) {
    _automixFadeTimer?.cancel();
    _automixFadeTimer = null;
    _automixFadeInPending = false;
    final hadLevel = _automixFadeLevel != null;
    _automixFadeLevel = null;
    if (restore && hadLevel) {
      try {
        // ignore: discarded_futures
        _audioPlayer.setVolume(_effectiveVolume).catchError((_) {});
      } catch (_) {}
    }
  }

  /// Starts ducking the current track when it is within the crossfade window.
  /// Called from the 500 ms playback heartbeat.
  void _maybeStartAutomixFadeOut() {
    // The desktop engine owns the overlapping crossfade; a controller-side
    // fade would fight its volume ramp.
    if (AudioCapabilities.isWindows) return;
    if (!_automix || _automixFadeTimer != null) return;
    if (_crossfadeSeconds <= 0 ||
        _repeatMode == PlaybackRepeatMode.one ||
        !_isPlaying ||
        !_audioPlayerHasSource ||
        _disposed) {
      return;
    }

    final hasNext =
        nextPlayableTrackIndex(
          _queue,
          _currentIndex,
          _repeatMode == PlaybackRepeatMode.all,
          isBlocked: _isExplicitBlocked,
        ) !=
        null;
    if (!hasNext &&
        !(_autoplay &&
            _repeatMode == PlaybackRepeatMode.off &&
            _queue.length < _allSongs.length)) {
      return;
    }

    final remaining = currentDuration - _currentPosition;
    final fadeWindow = Duration(
      milliseconds: (_crossfadeSeconds * 1000).round(),
    );
    if (remaining <= Duration.zero || remaining > fadeWindow) return;

    _startAutomixFadeOut(remaining);
  }

  void _startAutomixFadeOut(Duration remaining) {
    final totalMs = remaining.inMilliseconds.clamp(150, 12000);
    final startLevel = _automixFadeLevel ?? _effectiveVolume;
    final startedAt = DateTime.now();
    _automixFadeTimer?.cancel();
    _automixFadeTimer = Timer.periodic(const Duration(milliseconds: 80), (
      timer,
    ) {
      if (_disposed || !_isPlaying) {
        _cancelAutomixFade();
        return;
      }
      final elapsed = DateTime.now().difference(startedAt).inMilliseconds;
      final progress = (elapsed / totalMs).clamp(0.0, 1.0);
      final level = startLevel * (1.0 - progress);
      _automixFadeLevel = level.clamp(0.0, 1.0).toDouble();
      try {
        // ignore: discarded_futures
        _audioPlayer.setVolume(_automixFadeLevel!).catchError((_) {});
      } catch (_) {}
      if (progress >= 1.0) {
        timer.cancel();
        _automixFadeTimer = null;
        _automixFadeLevel = 0.0;
        _automixFadeInPending = true;
      }
    });
  }

  /// Ramps the next track in after an automix crossfade. Safe to call after
  /// every successful source load; it only acts when a fade-out completed.
  void _maybeStartAutomixFadeIn() {
    if (AudioCapabilities.isWindows) return;
    if (!_automix || !_automixFadeInPending) return;
    _automixFadeInPending = false;
    if (_crossfadeSeconds <= 0) {
      _automixFadeLevel = null;
      _assertNativeVolume();
      return;
    }

    final totalMs = (_crossfadeSeconds * 1000).round().clamp(250, 12000);
    final startedAt = DateTime.now();
    _automixFadeTimer?.cancel();
    _automixFadeLevel = 0.0;
    try {
      // ignore: discarded_futures
      _audioPlayer.setVolume(0).catchError((_) {});
    } catch (_) {}

    _automixFadeTimer = Timer.periodic(const Duration(milliseconds: 80), (
      timer,
    ) {
      if (_disposed || !_isPlaying) {
        _cancelAutomixFade();
        return;
      }
      final elapsed = DateTime.now().difference(startedAt).inMilliseconds;
      final progress = (elapsed / totalMs).clamp(0.0, 1.0);
      final level = _effectiveVolume * progress;
      _automixFadeLevel = level.clamp(0.0, 1.0).toDouble();
      try {
        // ignore: discarded_futures
        _audioPlayer.setVolume(_automixFadeLevel!).catchError((_) {});
      } catch (_) {}
      if (progress >= 1.0) {
        timer.cancel();
        _automixFadeTimer = null;
        _automixFadeLevel = null;
        _assertNativeVolume();
      }
    });
  }

  /// Re-assert audio focus before starting playback.
  ///
  /// Android deactivates the session when another app takes focus. When that
  /// happens `play()` still succeeds but the output stays silent, which is the
  /// mute the user hit after backgrounding/resuming on imported tracks.
  void _activateAudioSession() {
    // ignore: discarded_futures
    _requestAudioFocus();
  }

  /// Ask the platform to re-activate the audio session (audio focus).
  Future<void> _requestAudioFocus() async {
    try {
      final session = await AudioSession.instance;
      await session.setActive(true);
      _audioFocusRequested = true;
    } catch (_) {}
  }

  /// True once we have successfully asked the platform for audio focus.
  /// `AudioSession` exposes no `isActive`, so we track our own request.
  bool _audioFocusRequested = false;

  /// The controller currently receiving media-notification transport taps.
  /// The notification outlives widgets, so this reference is static.
  static MusicPlayerController? _notificationController;

  MusicPlayerController() {
    _allSongs.addAll(SampleMusicData.sampleSongs);
    _playlists.addAll(SampleMusicData.initialPlaylists);
    _queue = List<Song>.from(_allSongs);

    _initAudioPlayer();
    if (AudioCapabilities.isWindows) {
      unawaited(_initWindowsVolume());
    }
    _bindNotificationControls();
    // Windows/Web only: publish the queue to the OS media hub (Windows 11
    // Quick Settings, volume flyout, Crest, browser media controls).
    unawaited(SystemMediaSessionService.instance.attach(this));
    primeStaticOfflineCache();
    unawaited(_equalizer.initialize());
    unawaited(_offlineCandidateDirs());
    unawaited(_hydrateWebAudioStore().catchError((_) {}));
    if (!kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(
        RadioDiscoveryService.instance.loadCachedRadios().catchError((_) {}),
      );
    }
    _startImportRetryLoop();
    _startConnectivityWatcher();
    // Load previously imported playlists for the active user
    unawaited(() async {
      try {
        await _syncLocalMusicFolderEnabled();
        await loadSavedPlaylists(localFirst: true);
        await _restorePlaybackState();
        if (!kIsWeb &&
            !Platform.environment.containsKey('FLUTTER_TEST') &&
            _localMusicFolderEnabled) {
          try {
            await scanLocalMusicFolder();
          } catch (e) {
            debugPrint('[MusicPlayerController] Local music scan skipped: $e');
          }
        }
      } catch (e) {
        debugPrint(
          '[MusicPlayerController] Initial loadSavedPlaylists skipped: $e',
        );
        await _restorePlaybackState();
      }
    }());
    _initPlaybackLifecycleListener();
    // Pre-extract offline audio assets after the first dashboard frames so
    // startup stays smooth.
    Future<void> preExtract() async {
      if (_disposed) return;
      try {
        await _preExtractBundledAssets();
      } catch (e) {
        debugPrint(
          '[MusicPlayerController] _preExtractBundledAssets skipped: $e',
        );
      }
    }

    final isTestEnv =
        !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
    if (isTestEnv) {
      unawaited(preExtract());
    } else {
      _preExtractTimer = Timer(
        const Duration(milliseconds: 1500),
        () => unawaited(preExtract()),
      );
    }
    unawaited(_loadEqualizerPreset());
    unawaited(_abandonedRemoteLoaded);
  }

  // The in-app slider is the source of truth for the Windows per-app volume
  // (Spotify-style). These keys remember it across restarts; the OS mixer
  // value alone is not enough because the audio session may not exist yet when
  // the controller is built.
  static const String _windowsVolumeSetting = 'windows_app_volume';
  static const String _windowsMutedSetting = 'windows_app_muted';
  Timer? _windowsVolumePersistTimer;
  Timer? _preExtractTimer;
  Timer? _postStartupTasksTimer;

  /// Set when the user moves the slider before the async restore finishes, so
  /// a late restore cannot overwrite their choice.
  bool _windowsVolumeTouched = false;

  Future<void> _initWindowsVolume() async {
    final savedVolume = double.tryParse(
      (await LocalDatabase.instance.getSetting(_windowsVolumeSetting)) ?? '',
    );
    final savedMuted =
        (await LocalDatabase.instance.getSetting(_windowsMutedSetting)) ==
        'true';
    if (_disposed || _windowsVolumeTouched) return;

    if (savedVolume != null) {
      _volume = savedVolume.clamp(0.0, 1.0);
      _isMuted = savedMuted;
      _prevVolume = _volume > 0 ? _volume : 0.8;
      notifyListeners();
    } else {
      // First run: adopt whatever the OS session currently reports.
      final state = await AppVolumeService.instance.read();
      if (_disposed || _windowsVolumeTouched) return;
      if (state != null) {
        _volume = state.volume;
        _isMuted = state.muted;
        _prevVolume = _volume > 0 ? _volume : 0.8;
        notifyListeners();
      }
    }

    _applyWindowsVolume();
    _scheduleWindowsVolumePersist();
  }

  /// Pushes the controller's volume/mute to the Windows audio session.
  ///
  /// No change listener is attached: Windows also reports endpoint (laptop
  /// master) volume changes through the session, and mirroring those back into
  /// [_volume] is exactly what made the in-app slider follow the laptop keys.
  void _applyWindowsVolume() {
    if (!AudioCapabilities.isWindows) return;
    unawaited(AppVolumeService.instance.setVolume(_volume));
    unawaited(AppVolumeService.instance.setMuted(_isMuted));
  }

  void _scheduleWindowsVolumePersist() {
    if (!AudioCapabilities.isWindows) return;
    _windowsVolumePersistTimer?.cancel();
    _windowsVolumePersistTimer = Timer(const Duration(milliseconds: 300), () {
      unawaited(
        LocalDatabase.instance.saveSetting(
          _windowsVolumeSetting,
          _volume.toStringAsFixed(4),
        ),
      );
      unawaited(
        LocalDatabase.instance.saveSetting(
          _windowsMutedSetting,
          _isMuted ? 'true' : 'false',
        ),
      );
    });
  }

  /// Routes the media notification's previous/next buttons to this controller.
  ///
  /// `just_audio` is loaded one track at a time (`setAudioSource` per song), so
  /// its native sequence never reports a next/previous item and the
  /// notification would otherwise show only play/pause. The local fork in
  /// `packages/just_audio_background` exposes these callbacks; see
  /// [JustAudioBackground.onSkipToNext] / [onSkipToPrevious].
  ///
  /// Safe to call repeatedly: creating a new controller (e.g. after signing
  /// out and back in) simply re-points the notification at the live instance.
  void _bindNotificationControls() {
    _notificationController = this;
    JustAudioBackground.onSkipToNext = _skipToNextFromNotification;
    JustAudioBackground.onSkipToPrevious = _skipToPreviousFromNotification;
    // A notification from a previous session may still be visible; refresh it
    // so the new buttons appear immediately. Idle players ignore this.
    JustAudioBackground.refreshNotification();
  }

  static Future<void> _skipToNextFromNotification() async {
    final controller = _notificationController;
    if (controller == null || controller._disposed) return;
    controller.next();
  }

  static Future<void> _skipToPreviousFromNotification() async {
    final controller = _notificationController;
    if (controller == null || controller._disposed) return;
    controller.previous();
  }

  /// Configure and activate the shared audio session.
  ///
  /// main() configures the session before this controller (and therefore
  /// before its AudioPlayer) is created; this re-applies the music
  /// configuration and grabs focus so a freshly-created player always starts
  /// audible instead of silent.
  Future<void> _initAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
      await session.setActive(true);

      // Another app (call, other player) took audio focus: when it hands
      // focus back, re-activate the session and re-assert volume/playback.
      // Without this the track resumed with the output still silent.
      await _interruptionSub?.cancel();
      _interruptionSub = session.interruptionEventStream.listen((event) {
        if (_disposed || event.begin) return;
        if (_isPlaying && _audioPlayerHasSource) {
          _activateAudioSession();
          _assertNativeVolume();
          _scheduleVolumeReasserts();
          try {
            if (!_audioPlayer.playing) {
              // ignore: discarded_futures
              _audioPlayer.play().catchError((_) {});
            }
          } catch (_) {}
        }
      });

      // Headphones unplugged / Bluetooth disconnected: pause instead of
      // blasting the speaker or playing to nowhere.
      await _noisySub?.cancel();
      _noisySub = session.becomingNoisyEventStream.listen((_) {
        if (_disposed) return;
        pause();
      });
    } catch (e) {
      debugPrint('[MusicPlayerController] AudioSession configure error: $e');
    }
  }

  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _noisySub;

  void _initAudioPlayer() {
    try {
      // ignore: discarded_futures
      _initAudioSession();

      // ignore: discarded_futures
      _audioPlayer
          .setVolume(AudioCapabilities.isWindows ? 1.0 : _volume)
          .catchError((_) {});

      // The effect is attached to the pipeline at construction; push the
      // persisted gain once the player is available.
      unawaited(_applyLoudnessNormalization());
      _applyDesktopDsp();
      unawaited(_applyMonoAudio());

      // Desktop engine: the preloaded next track became audible. Adopt its
      // state instead of reloading it through the normal play path.
      _engineHandoffSub = _audioPlayer.handoffStream.listen(_onEngineHandoff);

      // Listen to position updates from real audio player
      _positionSub = _audioPlayer.positionStream.listen((pos) {
        if (_audioPlayerHasSource && _isPlaying) {
          _currentPosition = pos;
          _lastPositionUpdate = DateTime.now();
          // Re-anchor the interpolation clock to this real tick. just_audio
          // only emits a position every ~200ms on Android (media_kit on
          // desktop emits every ~40ms), so the heartbeat has to bridge the
          // gap from here instead of sampling a stale value.
          _interpolationBase = pos;
          _interpolationStartedAt = _lastPositionUpdate;
          // A real position means this is genuine audio, not a placeholder.
          // Clear any stale fallback flag so future upgrades work normally.
          final song = currentSong;
          if (song != null && pos > Duration.zero) {
            // Audio is actually flowing: give this track a fresh failure
            // budget so a later genuine failure can still recover once.
            _playbackFailureCount.remove(song.id);
            _ytRefreshAttemptedIds.remove(song.id);
          }
          if (song != null &&
              pos > Duration.zero &&
              _offlineFallbackIds.contains(song.id) &&
              !song.audioUrl.contains('offline_audio') &&
              !song.audioUrl.contains('assets_audio_')) {
            _offlineFallbackIds.remove(song.id);
          }
          // Throttle to ~3 updates/sec — position ticks fire far more often
          // and rebuilding the whole app for each tick caused visible lag on
          // large libraries. Only progress widgets listen to this notifier.
          final now = DateTime.now();
          if (now.difference(_lastPositionNotify) >= _positionNotifyInterval) {
            _lastPositionNotify = now;
            _positionNotifier.value = _currentPosition;
          }
        }
      });

      // Listen to duration updates
      _durationSub = _audioPlayer.durationStream.listen((dur) {
        if (dur != null && dur > Duration.zero) {
          _audioDuration = dur;
          // If duration reported by the player is ~30s but the song's expected length
          // is > 60s, this is a 30s preview clip. Trigger full upgrade immediately.
          final song = currentSong;
          if (song != null) {
            if (dur <= const Duration(seconds: 35) &&
                song.duration > const Duration(seconds: 60)) {
              song.isPreview = true;
              // Skip when the full-track pass is already running (the quick
              // preview pass clears the flag in _enrichingIds when it ends).
              if (!_enrichingIds.contains(song.id) &&
                  !_pendingEnrichment.containsKey(song.id)) {
                _fullUpgradeAttemptedAt.remove(song.id);
                _enrichingIds.add(song.id);
                // ignore: discarded_futures
                _enrichOneSong(song, fastImport: true);
              }
            } else if (dur > const Duration(seconds: 45)) {
              // Real full track audio is active: clear any stuck preview flag and persist
              if (song.isPreview) {
                song.isPreview = false;
                song.duration = dur;
                _syncSongPathToQueueAndDb(song);
              }
            }
          }
          notifyListeners();
        }
      });

      // Listen to player state: when the stream enters the ready & playing state,
      // re-assert volume to guarantee that native audio initialization never leaves
      // the track muted.
      _playerStateSub = _audioPlayer.playerStateStream.listen((state) {
        if (state.processingState == ProcessingState.ready) {
          _cancelStallWatchdog();
          if (state.playing) {
            // Playback of the current track has genuinely started. Re-arm the
            // completion guard so a stale "completed" signal from the previous
            // track cannot skip this one (and so the next real completion is
            // handled normally).
            _completionHandled = false;
          }
          if (_isPlaying && !_isMuted && _audioPlayerHasSource) {
            _unmuteOnPlay();
            _assertNativeVolume();
            _scheduleVolumeReasserts();
          }
          final readySong = currentSong;
          if (readySong != null && state.playing) {
            // ignore: discarded_futures
            _logPlaybackDiagnostics('PLAYBACK READY', readySong);
          }
        }
        // A remote URL stuck in buffering/loading with no position progress
        // is the classic "muted + frozen slider + frozen lyrics" state.
        // Arm the watchdog so we fall back to a local file instead of
        // hanging forever on an expired YouTube link or dead offline stream.
        if (_isPlaying &&
            (state.processingState == ProcessingState.buffering ||
                state.processingState == ProcessingState.loading)) {
          _startStallWatchdog();
        }
        if (state.processingState == ProcessingState.completed) {
          _cancelStallWatchdog();
          _onSongComplete();
        }
      });

      // Keep the native equalizer bound to whatever audio session the player
      // is currently using. The id changes when the platform recreates its
      // audio track, and an effect attached to a dead session is silent.
      _audioSessionSub = _audioPlayer.androidAudioSessionIdStream.listen(
        (sessionId) {
          // ignore: discarded_futures
          _equalizer.setAudioSessionId(sessionId);
        },
        onError: (Object e) {
          debugPrint('Audio session id stream error: $e');
        },
      );

      // Async media failures arrive on the playback-event channel.
      // If the current song encounters a playback error, immediately recover!
      _playbackEventSub = _audioPlayer.playbackEventStream.listen(
        (_) {},
        onError: (Object e) {
          final song = currentSong;
          if (song == null) return;
          debugPrint('Audio playback error for ${song.title}: $e');
          // ignore: discarded_futures
          _handleAudioLoadFailure(song);
        },
      );
    } catch (e) {
      debugPrint('Error initializing audio player: $e');
    }
  }

  // Getters
  List<Song> get allSongs => _allSongs;
  List<MusicPlaylist> get playlists {
    for (final p in _playlists) {
      if (p.imageUrl.isEmpty) {
        final curated = _curatedCoverForTitle(p.title);
        if (curated.isNotEmpty) {
          p.imageUrl = curated;
          unawaited(
            LocalDatabase.instance.updateImportedPlaylistImageUrl(
              p.id,
              curated,
              userId: _activePlaylistUserId,
            ),
          );
        }
      }
    }
    return _playlistsView;
  }

  /// Helper to check if a playlist ID belongs to an internal Explore radio station.
  static bool isExploreRadioPlaylist(String id) =>
      LocalDatabase.isExploreRadioPlaylistId(id);

  /// Current curated catalog tracks for a saved Explore radio/mix snapshot id.
  List<Song> _freshExploreRadioSongs(String playlistId) {
    final service = RadioDiscoveryService.instance;
    final station = service.findStationById(playlistId);
    if (station != null && station.songs.isNotEmpty) return station.songs;
    final mix = service.findMixById(playlistId);
    if (mix != null && mix.songs.isNotEmpty) return mix.songs;
    return const [];
  }

  /// Returns only user library playlists, strictly excluding Explore radio
  /// stations and the Local Files playlist while local music is disabled.
  List<MusicPlaylist> get libraryPlaylists => _playlists
      .where(
        (p) =>
            !isExploreRadioPlaylist(p.id) &&
            (_localMusicFolderEnabled || p.id != localFilesPlaylistId),
      )
      .toList();

  /// Returns active Explore radio playlists (which stay solely in Explore).
  List<MusicPlaylist> get exploreRadioPlaylists =>
      List.unmodifiable(_exploreRadioPlaylists);

  List<Song> get queue => _queue;
  int get currentIndex => _currentIndex;
  Song? get currentSong =>
      (_queue.isNotEmpty && _currentIndex >= 0 && _currentIndex < _queue.length)
      ? _queue[_currentIndex]
      : null;
  bool get isPlaying => _isPlaying;
  Duration get currentPosition => _currentPosition;

  /// Lightweight listenable for playback progress. Widgets that render the
  /// slider/lyrics subscribe here instead of rebuilding on every
  /// [notifyListeners] call.
  ValueListenable<Duration> get positionListenable => _positionNotifier;
  Duration get currentDuration {
    if (_audioDuration > Duration.zero) return _audioDuration;
    return currentSong?.duration ?? Duration.zero;
  }

  /// Duration to display for [song].
  ///
  /// Preview clips report ~30s once loaded while full streams report the
  /// whole track. Once real audio loads, [_audioDuration] holds the true
  /// playable length — use it for the current track so the slider max and
  /// the time labels always agree.
  Duration displayDurationFor(Song song) {
    if (currentSong?.id == song.id && _audioDuration > Duration.zero) {
      return _audioDuration;
    }
    return song.duration;
  }

  double get volume => _isMuted ? 0.0 : _volume;
  bool get isMuted => _isMuted;
  bool get isShuffle => _isShuffle;
  PlaybackRepeatMode get repeatMode => _repeatMode;
  String get searchQuery => _searchQuery;
  String get selectedGenre => _selectedGenre;
  int get currentNavIndex => _currentNavIndex;

  List<Song> get filteredSongs {
    return _allSongs.where((song) {
      final matchesGenre =
          _selectedGenre == 'All' ||
          song.genre.toLowerCase() == _selectedGenre.toLowerCase();
      final matchesQuery =
          _searchQuery.isEmpty ||
          song.title.toLowerCase().contains(_searchQuery.toLowerCase()) ||
          song.artist.toLowerCase().contains(_searchQuery.toLowerCase()) ||
          song.album.toLowerCase().contains(_searchQuery.toLowerCase());
      return matchesGenre && matchesQuery;
    }).toList();
  }

  List<Song> get favoriteSongs {
    return _allSongs.where((song) => song.isLiked).toList();
  }

  MusicPlaylist? playlistById(String playlistId) {
    for (final playlist in _playlists) {
      if (playlist.id == playlistId) {
        if (playlist.imageUrl.isEmpty) {
          final curated = _curatedCoverForTitle(playlist.title);
          if (curated.isNotEmpty) {
            playlist.imageUrl = curated;
            unawaited(
              LocalDatabase.instance.updateImportedPlaylistImageUrl(
                playlist.id,
                curated,
                userId: _activePlaylistUserId,
              ),
            );
          }
        }
        return playlist;
      }
    }
    for (final playlist in _exploreRadioPlaylists) {
      if (playlist.id == playlistId) {
        return playlist;
      }
    }
    return null;
  }

  static bool isSameSong(Song a, Song b) {
    if (a.id == b.id) return true;
    final aTitle = _normalizeKey(a.title);
    final bTitle = _normalizeKey(b.title);
    if (aTitle.isEmpty || bTitle.isEmpty) return false;

    final aClean = _normalizeKey(_cleanSongTitle(a.title));
    final bClean = _normalizeKey(_cleanSongTitle(b.title));
    final titleMatch =
        aTitle == bTitle ||
        (aClean.isNotEmpty &&
            (aClean == bClean || aTitle == bClean || bTitle == aClean));
    if (!titleMatch) return false;

    // Check version tags so different versions aren't treated as the same
    final aTags = TrackEnrichmentService.versionTags(a.title);
    final bTags = TrackEnrichmentService.versionTags(b.title);
    if (aTags.length != bTags.length || !aTags.containsAll(bTags)) {
      return false;
    }

    final aArtist = _normalizeKey(a.artist);
    final bArtist = _normalizeKey(b.artist);
    final artistMatch =
        aArtist.isNotEmpty &&
        (aArtist == bArtist ||
            aArtist.contains(bArtist) ||
            bArtist.contains(aArtist));
    return artistMatch;
  }

  List<Song> songsForPlaylist(String playlistId) {
    final playlist = playlistById(playlistId);
    if (playlist == null) return const [];
    final seenIds = <String>{};
    final seenKeys = <String>{};
    final result = <Song>[];
    for (final songId in playlist.songIds) {
      if (!seenIds.add(songId)) continue;
      final song = songById(songId);
      if (song == null) continue;
      final vTags = TrackEnrichmentService.versionTags(song.title).join(',');
      final key =
          '${_normalizeKey(song.title)}|${_normalizeKey(song.artist)}|$vTags';
      if (key != '||' && !seenKeys.add(key)) continue;
      if (song.audioUrl.isEmpty ||
          (!song.audioUrl.startsWith('http') &&
              !song.audioUrl.startsWith('asset') &&
              !File(song.audioUrl).existsSync())) {
        final cached = findCachedAudioFileSync(song.id);
        if (cached != null &&
            cached.existsSync() &&
            cached.lengthSync() > 1024) {
          song.audioUrl = cached.path;
          song.isPreview = false;
          song.isYouTubeAudio = false;
        }
      }
      result.add(song);
    }
    return result;
  }

  /// Checks whether two playlist titles refer to the same artist playlist
  /// (e.g. "Adie", "This Is Adie", "Adie - Top Songs", "Adie Top Tracks").
  static bool isSameArtistPlaylist(String a, String b) {
    final normA = _normalizeKey(a);
    final normB = _normalizeKey(b);
    if (normA.isEmpty || normB.isEmpty) return false;
    if (normA == normB) return true;

    String stripArtistDecorations(String s) {
      var res = s.toLowerCase().trim();
      res = res.replaceAll(
        RegExp(r'^(this is|best of|top songs of|top tracks of)\s+'),
        '',
      );
      res = res.replaceAll(
        RegExp(r'\s*-\s*(top songs|top tracks|essentials|greatest hits)'),
        '',
      );
      res = res.replaceAll(
        RegExp(r'\s+(top songs|top tracks|essentials|greatest hits)$'),
        '',
      );
      return _normalizeKey(res);
    }

    final cleanA = stripArtistDecorations(a);
    final cleanB = stripArtistDecorations(b);
    return cleanA.isNotEmpty && cleanA == cleanB;
  }

  bool createPlaylist(String name) {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty ||
        _playlists.any(
          (playlist) =>
              !LocalDatabase.isDownloadSnapshotPlaylistId(playlist.id) &&
              (playlist.title.toLowerCase() == trimmedName.toLowerCase() ||
                  _normalizeKey(playlist.title) == _normalizeKey(trimmedName) ||
                  isSameArtistPlaylist(playlist.title, trimmedName)),
        )) {
      return false;
    }
    _playlists.add(
      MusicPlaylist(
        id: _newPlaylistId(),
        title: trimmedName,
        subtitle: 'Created by you',
        gradient: const [Color(0xFF11998E), Color(0xFF38EF7D)],
      ),
    );
    notifyListeners();
    return true;
  }

  /// Unique playlist id — microsecond timestamps alone can collide when two
  /// playlists are created in the same tick (rapid imports, tests).
  String _newPlaylistId() {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    var id = 'playlist-$stamp';
    var attempt = 0;
    while (_playlists.any((playlist) => playlist.id == id)) {
      attempt++;
      id = 'playlist-$stamp-$attempt';
    }
    return id;
  }

  bool addSongToPlaylist(String playlistId, Song song) {
    final playlist = playlistById(playlistId);
    if (playlist == null || playlist.songIds.contains(song.id)) return false;

    // Prevent duplicate entries of the same song (e.g. from discovery or import)
    final existingSongs = songsForPlaylist(playlistId);
    if (existingSongs.any((s) => isSameSong(s, song))) {
      return false;
    }

    if (!_allSongs.any((existing) => existing.id == song.id)) {
      _allSongs.add(song);
      _markSongsChanged();
    }
    playlist.songIds.add(song.id);
    _persistPlaylistToDb(playlist, null);
    notifyListeners();
    return true;
  }

  /// Creates (or reuses) a playlist named [playlistName] and merges every
  /// imported Spotify track into it.
  ///
  /// Tracks already present in the local library (matched by title + artist)
  /// reuse the existing [Song] so real audio keeps playing. Tracks that only
  /// exist on Spotify are added as metadata entries, then enriched in the
  /// background with a playable preview + lyrics so they are audible.
  /// Re-running the same import never duplicates songs.
  SpotifyPlaylistImportResult importSpotifyTracks({
    required String playlistName,
    required List<SpotifyImportedTrack> tracks,
    String? targetPlaylistId,
    String? spotifyUrl,
    String? imageUrl,
    String? userId,
    bool persistToDb = true,
  }) {
    var playlist = targetPlaylistId == null
        ? null
        : playlistById(targetPlaylistId);
    playlist ??= _playlistByTitle(playlistName, excludeDownloadSnapshots: true);
    playlist ??= _playlists
        .where(
          (p) =>
              !LocalDatabase.isDownloadSnapshotPlaylistId(p.id) &&
              isSameArtistPlaylist(p.title, playlistName),
        )
        .firstOrNull;
    if (playlist == null) {
      final created = createPlaylist(playlistName);
      if (created) {
        playlist = _playlists.last;
      } else {
        playlist = _playlistByTitle(
          playlistName,
          excludeDownloadSnapshots: true,
        );
        playlist ??= _playlists
            .where(
              (p) =>
                  !LocalDatabase.isDownloadSnapshotPlaylistId(p.id) &&
                  isSameArtistPlaylist(p.title, playlistName),
            )
            .firstOrNull;
      }
    }

    var resolvedCover = (imageUrl ?? '').trim();
    if (resolvedCover.isEmpty) {
      resolvedCover = _curatedCoverForTitle(playlistName);
    }
    if (resolvedCover.isEmpty && tracks.isNotEmpty) {
      for (final t in tracks) {
        if (t.artworkUrl.isNotEmpty) {
          resolvedCover = t.artworkUrl;
          break;
        }
      }
    }

    if (playlist == null) {
      playlist = MusicPlaylist(
        id: _newPlaylistId(),
        title: playlistName.trim().isEmpty
            ? 'Spotify Imports'
            : playlistName.trim(),
        subtitle: 'Imported from Spotify',
        gradient: _gradientFor(playlistName).colors,
        imageUrl: resolvedCover,
      );
      _playlists.add(playlist);
    } else if (resolvedCover.isNotEmpty && playlist.imageUrl.isEmpty) {
      playlist.imageUrl = resolvedCover;
    }

    if (playlist.imageUrl.isNotEmpty) {
      unawaited(
        LocalDatabase.instance.updateImportedPlaylistImageUrl(
          playlist.id,
          playlist.imageUrl,
          userId: _activePlaylistUserId,
        ),
      );
    }

    if (playlist.imageUrl.isEmpty) {
      final targetPl = playlist;
      unawaited(() async {
        String? thumb;
        if (spotifyUrl != null && spotifyUrl.isNotEmpty) {
          thumb = await SpotifyImportService.fetchSpotifyThumbnail(spotifyUrl);
        }
        if ((thumb == null || thumb.isEmpty) && !_disposed) {
          thumb = await _fetchItunesCoverForTitle(targetPl.title);
        }
        if (thumb != null && thumb.isNotEmpty && !_disposed) {
          if (targetPl.imageUrl.isEmpty) {
            targetPl.imageUrl = thumb;
            await LocalDatabase.instance.updateImportedPlaylistImageUrl(
              targetPl.id,
              thumb,
              userId: _activePlaylistUserId,
            );
            notifyListeners();
          }
        }
      }());
    }

    var added = 0;
    var reusedLocal = 0;
    final newlyAdded = <Song>[];
    final uniqueTracks = <SpotifyImportedTrack>[];
    final seenImportKeys = <String>{};
    for (final t in tracks) {
      final key =
          '${_normalizeKey(t.title)}|${_normalizeKey(t.artist)}|${TrackEnrichmentService.versionTags(t.title).join(',')}';
      if (seenImportKeys.add(key)) {
        uniqueTracks.add(t);
      }
    }

    for (final imported in uniqueTracks) {
      final localMatch = _findLocalMatch(imported);
      final Song song;
      if (localMatch != null) {
        song = localMatch;
        reusedLocal++;
        // A silent reused row is not enriched by the import otherwise.
        if (!song.hasAudio) newlyAdded.add(song);
      } else {
        song = _songForImportedTrack(imported);
        if (!_allSongs.any((existing) => existing.id == song.id)) {
          _allSongs.add(song);
          _markSongsChanged();
          if (!_queue.any((existing) => existing.id == song.id)) {
            _queue.add(song);
          }
          newlyAdded.add(song);
        } else {
          // Already known — make sure a previous failed enrichment or preview track retries full resolution.
          final existing = _allSongs.firstWhere((e) => e.id == song.id);
          if (existing.isPreview ||
              !existing.hasAudio ||
              existing.audioUrl.contains('apple.com') ||
              existing.audioUrl.contains('itunes') ||
              existing.audioUrl.contains('deezer') ||
              existing.audioUrl.contains('dzcdn.net')) {
            existing.audioUrl = '';
            existing.isPreview = false;
            existing.isYouTubeAudio = true;
            _enrichedIds.remove(existing.id);
            newlyAdded.add(existing);
          } else if (existing.isSilentPlaceholder &&
              !_enrichedIds.contains(existing.id)) {
            newlyAdded.add(existing);
          }
        }
      }
      unawaited(
        LocalDatabase.instance.removeSetting('deleted_song_${song.id}'),
      );
      if (addSongToPlaylist(playlist.id, song)) {
        added++;
      }
    }

    notifyListeners();
    // Clear any stale backoff so newly imported songs attempt full-length
    // audio immediately instead of waiting on a previous failure's cooldown.
    for (final s in newlyAdded) {
      _fullUpgradeAttemptedAt.remove(s.id);
      _fullTrackAttemptCount.remove(s.id);
      _clearLocatingExhausted(s.id);
      // A fresh import is a user-initiated retry; do not inherit a dead-stream
      // marker from a previous copy of the same track.
      _clearAbandonedRemoteStream(s.id);
    }
    // Locate all imported tracks (full audio + lyrics) immediately.
    // As each song resolves, _applyEnrichment automatically downloads the audio
    // file for permanent offline playback.
    if (newlyAdded.isNotEmpty) {
      fastLocateImportedSongs(songs: newlyAdded);
    }

    // Persist imported playlist & tracks to local database for current user
    if (persistToDb) {
      unawaited(_persistPlaylistToDb(playlist, spotifyUrl, userId: userId));
    }

    // Automatically start downloading imported tracks with 3 concurrent workers
    // so the playlist is rapidly saved to SQLite and ready for offline playback.
    if (_autoDownloadOnImport) {
      final songsToDownload = newlyAdded.isNotEmpty
          ? newlyAdded
          : _allSongs.where((s) => playlist!.songIds.contains(s.id)).toList();
      if (songsToDownload.isNotEmpty) {
        unawaited(
          downloadPlaylistSongs(
            songsToDownload,
            playlist: playlist,
            title: playlist.title,
            subtitle: playlist.subtitle,
            maxConcurrentWorkers: 3,
          ),
        );
      }
    }

    return SpotifyPlaylistImportResult(
      playlistId: playlist.id,
      addedCount: added,
      reusedLocalCount: reusedLocal,
    );
  }

  /// Asynchronous variant of [importSpotifyTracks] that awaits SQLite disk write
  /// and WAL flush so imports are guaranteed persisted across immediate restarts.
  Future<SpotifyPlaylistImportResult> importSpotifyTracksAsync({
    required String playlistName,
    required List<SpotifyImportedTrack> tracks,
    String? targetPlaylistId,
    String? spotifyUrl,
    String? imageUrl,
    String? userId,
    ImportedPlaylistRepairGuard? repairGuard,
  }) async {
    final result = importSpotifyTracks(
      playlistName: playlistName,
      tracks: tracks,
      targetPlaylistId: targetPlaylistId,
      spotifyUrl: spotifyUrl,
      imageUrl: imageUrl,
      userId: userId,
      persistToDb: false,
    );
    final playlist = playlistById(result.playlistId);
    CloudSyncOutcome? cloudOutcome;
    if (playlist != null) {
      cloudOutcome = await _persistPlaylistToDb(
        playlist,
        spotifyUrl,
        userId: userId,
        repairGuard: repairGuard,
      );
    }
    return SpotifyPlaylistImportResult(
      playlistId: result.playlistId,
      addedCount: result.addedCount,
      reusedLocalCount: result.reusedLocalCount,
      cloudOutcome: cloudOutcome,
    );
  }

  /// Finds the Library playlist for a radio station title, using the same
  /// title matching and snapshot exclusion as [fastImportRadioStation].
  MusicPlaylist? libraryPlaylistForTitle(String title) {
    final playlist = _playlistByTitle(title, excludeDownloadSnapshots: true);
    if (playlist == null) return null;
    for (final candidate in libraryPlaylists) {
      if (candidate.id == playlist.id) return candidate;
    }
    return null;
  }

  /// Whether a radio station already has a matching Library playlist.
  bool isRadioStationInLibrary(String title) =>
      libraryPlaylistForTitle(title) != null;

  /// Appends metadata-only [songs] to [playlist] incrementally.
  ///
  /// Never touches the queue, current index, audio player, locating, or
  /// downloads: audio is resolved on demand when a song is played.
  /// Returns the songs that were actually inserted.
  List<Song> insertRadioMetadata(MusicPlaylist playlist, List<Song> songs) {
    if (_disposed || songs.isEmpty) return const [];
    final existingSongs = songsForPlaylist(playlist.id).toList();
    final added = <Song>[];
    for (final song in songs) {
      if (playlist.songIds.contains(song.id) ||
          existingSongs.any((s) => isSameSong(s, song))) {
        continue;
      }
      // Reuse the library copy when the same track already exists (for
      // example in an Explore radio row) so its resolved audio is kept, and
      // still add it to this playlist instead of skipping it.
      final existing = _allSongs.where((s) => s.id == song.id).firstOrNull;
      final entry = existing ?? song;
      if (existing == null) {
        _allSongs.add(song);
      }
      existingSongs.add(entry);
      playlist.songIds.add(entry.id);
      added.add(entry);
    }
    if (added.isEmpty) return const [];
    _markSongsChanged();
    unawaited(_persistPlaylistToDb(playlist, null));
    notifyListeners();
    return added;
  }

  /// Fast imports an entire RadioStation into the user's Library playlists.
  MusicPlaylist fastImportRadioStation(RadioStation station) {
    String resolvedRadioCover = station.heroImageUrl.trim();
    if (resolvedRadioCover.isEmpty && station.avatarUrls.isNotEmpty) {
      resolvedRadioCover = station.avatarUrls.first.trim();
    }
    if (resolvedRadioCover.isEmpty) {
      resolvedRadioCover = _curatedCoverForTitle(station.title);
    }
    if (resolvedRadioCover.isEmpty && station.songs.isNotEmpty) {
      for (final s in station.songs) {
        if (s.imageUrl.trim().isNotEmpty) {
          resolvedRadioCover = s.imageUrl.trim();
          break;
        }
      }
    }

    var playlist = _playlistByTitle(
      station.title,
      excludeDownloadSnapshots: true,
    );
    if (playlist == null) {
      final newId = _newPlaylistId();
      playlist = MusicPlaylist(
        id: newId,
        title: station.title,
        subtitle: station.subtitle,
        gradient: station.gradientColors,
        imageUrl: resolvedRadioCover,
        songIds: [],
      );
      _playlists.add(playlist);
    } else {
      if (playlist.imageUrl.isEmpty && resolvedRadioCover.isNotEmpty) {
        playlist.imageUrl = resolvedRadioCover;
      }
    }

    if (playlist.imageUrl.isNotEmpty) {
      unawaited(
        LocalDatabase.instance.updateImportedPlaylistImageUrl(
          playlist.id,
          playlist.imageUrl,
          userId: _activePlaylistUserId,
        ),
      );
    }

    final unmarkUserId = AuthService.instance.currentUserId;
    unawaited(
      LocalDatabase.instance.unmarkPlaylistDeleted(
        playlist.id,
        title: playlist.title,
        userId: unmarkUserId.isEmpty ? 'default_user' : unmarkUserId,
      ),
    );

    final added = insertRadioMetadata(playlist, station.songs);
    if (added.isEmpty) notifyListeners();
    return playlist;
  }

  Future<CloudSyncOutcome?> _persistPlaylistToDb(
    MusicPlaylist playlist,
    String? spotifyUrl, {
    String? userId,
    ImportedPlaylistRepairGuard? repairGuard,
  }) async {
    try {
      final playlistSongs = _allSongs
          .where((s) => playlist.songIds.contains(s.id))
          .toList();

      final rawUserId = (userId != null && userId.isNotEmpty)
          ? userId
          : AuthService.instance.currentUserId;
      final currentUserId = rawUserId.isEmpty ? 'default_user' : rawUserId;
      if (rawUserId.isNotEmpty) {
        // Desktop rebuilds its Firebase session at startup; wait for it so an
        // import made right after launch still reaches Firestore.
        try {
          await AuthService.instance.ensureDesktopSession();
        } catch (_) {}
      }

      return await PlaylistPersistenceService.instance.persistPlaylist(
        playlist: playlist,
        songs: playlistSongs,
        spotifyUrl: spotifyUrl,
        userId: currentUserId,
        repairGuard: repairGuard,
      );
    } catch (e) {
      debugPrint('[MusicPlayerController] _persistPlaylistToDb skipped: $e');
      return null;
    }
  }

  /// Offline variant: saves the in-memory playlist [playlistId] and its
  /// songs to local SQLite for [userId] (defaults to the current user,
  /// falling back to the anonymous owner), without touching Firebase or
  /// requiring connectivity. Awaitable so callers can confirm the save;
  /// throws on ownership violations or database errors.
  Future<void> persistPlaylistOffline(
    String playlistId, {
    String? userId,
  }) async {
    final playlist = playlistById(playlistId);
    if (playlist == null) {
      throw StateError('Playlist not found: $playlistId');
    }
    final rawId = (userId ?? AuthService.instance.currentUserId);
    final effectiveUserId = rawId.isEmpty ? 'default_user' : rawId;
    final playlistSongs = _allSongs
        .where((s) => playlist.songIds.contains(s.id))
        .map(_songToImportedMap)
        .toList();
    await LocalDatabase.instance.saveImportedPlaylistOffline(
      id: playlist.id,
      userId: effectiveUserId,
      title: playlist.title,
      subtitle: playlist.subtitle,
      spotifyUrl: null,
      gradientColors: playlist.gradient.map((c) => c.toARGB32()).toList(),
      songs: playlistSongs,
    );
  }

  /// Playlist id for songs imported from the fixed local `Music` folder.
  static const String localFilesPlaylistId = 'local-files';

  /// Setting key for the Data-saving and offline toggle that enables scanning
  /// the fixed local `Music` folder. Enabled by default.
  static const String localMusicFolderSettingKey = 'local_music_folder_enabled';

  /// Whether the Local Files playlist is shown in the library and the fixed
  /// Music folder is scanned for new audio files.
  bool get localMusicFolderEnabled => _localMusicFolderEnabled;

  int _localMusicFolderSettingRevision = 0;

  Future<bool> _readLocalMusicFolderEnabled() async {
    try {
      final value = await LocalDatabase.instance.getSetting(
        localMusicFolderSettingKey,
      );
      return value != 'false';
    } catch (_) {
      return true;
    }
  }

  Future<bool> isLocalMusicFolderEnabled() => _readLocalMusicFolderEnabled();

  Future<void> _syncLocalMusicFolderEnabled() async {
    final revision = _localMusicFolderSettingRevision;
    final enabled = await _readLocalMusicFolderEnabled();
    if (_disposed || revision != _localMusicFolderSettingRevision) return;
    _localMusicFolderEnabled = enabled;
  }

  Future<void> setLocalMusicFolderEnabled(bool enabled) async {
    _localMusicFolderSettingRevision++;
    _localMusicFolderEnabled = enabled;
    try {
      await LocalDatabase.instance.saveSetting(
        localMusicFolderSettingKey,
        enabled.toString(),
      );
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Local music setting save skipped: $e',
      );
    }
    notifyListeners();
  }

  /// Scans the fixed local music folder, copies any new audio files into the
  /// app's persistent downloads and merges them into the "Local Files"
  /// playlist. Returns how many files were imported and how many total files
  /// were found, plus the scanned folder path for user feedback.
  Future<({int importedCount, String folderPath})> scanLocalMusicFolder({
    @visibleForTesting LocalFilesScanResult? scanResult,
  }) async {
    if (kIsWeb) return (importedCount: 0, folderPath: '');
    final result = scanResult ?? await LocalFilesImportService.instance.scan();
    final tracks = result.importedTracks;

    final existingPlaylist = _playlists
        .where((p) => p.id == localFilesPlaylistId)
        .firstOrNull;
    final playlist =
        existingPlaylist ??
        MusicPlaylist(
          id: localFilesPlaylistId,
          title: 'Local Files',
          subtitle: 'Music from your local folder',
          gradient: _gradientFor('Local Files').colors,
        );
    if (existingPlaylist == null) {
      _playlists.add(playlist);
    }
    if (tracks.isEmpty) {
      if (existingPlaylist == null) notifyListeners();
      return (importedCount: 0, folderPath: result.folderPath);
    }

    for (final track in tracks) {
      final existing = _allSongs.where((s) => s.id == track.id).firstOrNull;
      final Song song;
      if (existing == null) {
        song = Song(
          id: track.id,
          title: track.title,
          artist: track.artist,
          album: track.album,
          duration: track.duration,
          genre: track.genre,
          imageUrl: track.imagePath,
          gradientColors: _gradientFor('${track.title}${track.artist}').colors,
          plays: '',
          lyrics: const [],
          audioUrl: track.audioPath,
          isPreview: false,
          isYouTubeAudio: false,
        );
        _allSongs.add(song);
        if (!_queue.any((s) => s.id == song.id)) {
          _queue.add(song);
        }
      } else {
        existing.audioUrl = track.audioPath;
        existing.isPreview = false;
        existing.isYouTubeAudio = false;
        if (track.imagePath.isNotEmpty) {
          existing.imageUrl = track.imagePath;
        }
        song = existing;
      }
      if (!playlist.songIds.contains(song.id)) {
        playlist.songIds.add(song.id);
      }
      _downloadedSongIds.add(song.id);
      _invalidateOfflineLookup(song.id);
      _invalidateOfflineLookup(song.id, artwork: true);
    }

    _markSongsChanged();
    notifyListeners();

    final rawId = AuthService.instance.currentUserId;
    final effectiveUserId = rawId.isEmpty ? 'default_user' : rawId;
    final playlistSongs = _allSongs
        .where((s) => playlist.songIds.contains(s.id))
        .map(_songToImportedMap)
        .toList();
    try {
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: playlist.id,
        userId: effectiveUserId,
        title: playlist.title,
        subtitle: playlist.subtitle,
        imageUrl: playlist.imageUrl,
        gradientColors: playlist.gradient.map((c) => c.toARGB32()).toList(),
        songs: playlistSongs,
      );
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Local Files playlist save skipped: $e',
      );
    }
    LocalDatabase.notifyAudioCacheChanged();
    return (importedCount: tracks.length, folderPath: result.folderPath);
  }

  String? _loadedUserId;
  bool _localMusicFolderEnabled = true;
  String? get loadedUserId => _loadedUserId;

  /// Account whose stored radio playlist rows are updated. Falls back to the
  /// signed-in account when playlists load before [_loadedUserId] is set.
  String? get _activePlaylistUserId {
    final loaded = _loadedUserId;
    if (loaded != null && loaded.isNotEmpty) return loaded;
    final current = AuthService.instance.currentUserId;
    return current.isNotEmpty ? current : null;
  }

  final Set<String> _repopulatingPlaylistIds = <String>{};
  final Set<Future<void>> _activeSpotifyRepairs = <Future<void>>{};
  final Map<String, Set<Future<void>>> _activeCloudRestores =
      <String, Set<Future<void>>>{};

  @visibleForTesting
  Future<void> waitForPendingSpotifyRepairs() async {
    while (_activeSpotifyRepairs.isNotEmpty) {
      await Future.wait(List<Future<void>>.from(_activeSpotifyRepairs));
    }
  }

  @visibleForTesting
  Future<void> waitForPendingCloudRestores({String? userId}) async {
    while (true) {
      final pending = userId == null
          ? _activeCloudRestores.values.expand((s) => s).toList()
          : List<Future<void>>.from(_activeCloudRestores[userId] ?? const []);
      if (pending.isEmpty) return;
      await Future.wait(pending);
    }
  }

  @visibleForTesting
  static Future<SpotifyImportResult> Function(String spotifyUrl)?
  debugImportSpotifyLinkOverride;

  Future<void> _repopulateEmptySpotifyPlaylist({
    required String playlistId,
    required String title,
    required String spotifyUrl,
    required String expectedUserId,
    required int expectedUpdatedAt,
  }) async {
    if (_disposed ||
        _loadedUserId != expectedUserId ||
        !_repopulatingPlaylistIds.add(playlistId)) {
      return;
    }
    try {
      final normalizedUrl = spotifyUrl.trim();
      final importOverride = debugImportSpotifyLinkOverride;
      final imported = importOverride != null
          ? await importOverride(normalizedUrl)
          : await SpotifyImportService().importFromLink(normalizedUrl);
      if (_disposed || imported.tracks.isEmpty) return;
      if (_loadedUserId != expectedUserId) return;
      final currentAuthUid = AuthService.instance.currentUserId;
      if (currentAuthUid.isNotEmpty && currentAuthUid != expectedUserId) {
        return;
      }
      final guard = await LocalDatabase.instance.getImportedPlaylistRepairGuard(
        playlistId,
        userId: expectedUserId,
      );
      final expectedOwner = expectedUserId.isEmpty
          ? 'default_user'
          : expectedUserId;
      if (guard == null ||
          guard.isDeleted ||
          guard.userId != expectedOwner ||
          guard.spotifyUrl != normalizedUrl ||
          guard.updatedAt != expectedUpdatedAt) {
        return;
      }
      if (_disposed || _loadedUserId != expectedUserId) return;
      final authUidAfter = AuthService.instance.currentUserId;
      if (authUidAfter.isNotEmpty && authUidAfter != expectedUserId) return;
      final pl = playlistById(playlistId);
      if (pl == null || pl.songIds.length > 1) return;
      if (imported.tracks.length <= pl.songIds.length) return;
      await importSpotifyTracksAsync(
        playlistName: pl.title.isNotEmpty ? pl.title : title,
        tracks: imported.tracks,
        targetPlaylistId: playlistId,
        spotifyUrl: normalizedUrl,
        imageUrl: pl.imageUrl.isNotEmpty ? pl.imageUrl : imported.imageUrl,
        userId: expectedUserId,
        repairGuard: (
          userId: expectedOwner,
          spotifyUrl: normalizedUrl,
          updatedAt: expectedUpdatedAt,
        ),
      );
      debugPrint(
        '[MusicPlayerController] Auto-repopulated "$title" '
        '(${imported.tracks.length} tracks)',
      );
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Auto-repopulate skipped for "$title": $e',
      );
    } finally {
      _repopulatingPlaylistIds.remove(playlistId);
    }
  }

  /// Restores all saved imported playlists and songs for [userId] (or the current user).
  ///
  /// With [localFirst], cached SQLite rows are loaded and shown before the
  /// cloud restore runs in the background, then the local list is refreshed.
  Future<void> loadSavedPlaylists({
    String? userId,
    bool localFirst = false,
    bool syncCloud = true,
  }) => _loadSavedPlaylists(
    userId: userId,
    localFirst: localFirst,
    syncCloud: syncCloud,
  );

  Future<void> _loadSavedPlaylists({
    String? userId,
    bool localFirst = false,
    bool syncCloud = true,
    bool? allowSpotifyRecoveryOverride,
  }) async {
    _isLoadingPlaylists = true;
    final uid = userId ?? AuthService.instance.currentUserId;
    // Gate on auth state, not guest sentinel ids: a legacy local account
    // whose id is '1' can still be backed by a live Firebase session.
    final canSyncCloud =
        uid.isNotEmpty && (!AuthService.instance.isGuest || userId != null);
    final deferCloudDependentWrites = localFirst && syncCloud && canSyncCloud;
    var allowSpotifyRecovery =
        allowSpotifyRecoveryOverride ?? !deferCloudDependentWrites;
    try {
      if (syncCloud) {
        if (!localFirst && canSyncCloud) {
          allowSpotifyRecovery = false;
          // Pull this Firebase account's playlists from Firestore (and push any
          // offline-created ones) before reading SQLite, so a playlist imported on
          // another device is visible here. Local-only accounts are a cheap no-op.
          try {
            final outcome = await CloudPlaylistSyncService.instance
                .restoreForUser(uid);
            final allowLocalOnlyRecovery =
                outcome.isLocalOnly &&
                await AuthService.instance.isEstablishedLocalOnlyAccount(uid);
            allowSpotifyRecovery =
                allowSpotifyRecoveryOverride ??
                (outcome.isSynced || allowLocalOnlyRecovery);
            unawaited(
              CloudPlaylistSyncService.instance.watchForUser(
                uid,
                onRemoteChanged: (changedDocs) async {
                  final result = await CloudPlaylistSyncService.instance
                      .applyRemoteChanges(uid, changedDocs);
                  if (!result.changed) return;
                  await _loadSavedPlaylists(
                    userId: uid,
                    syncCloud: false,
                    allowSpotifyRecoveryOverride: result.outcome.isSynced,
                  );
                },
              ),
            );
          } catch (e) {
            debugPrint('[MusicPlayerController] cloud restore skipped: $e');
          }
        } else if (!canSyncCloud) {
          unawaited(CloudPlaylistSyncService.instance.stopWatching());
        }
      }

      if (_loadedUserId != null && _loadedUserId != uid) {
        _playlists.clear();
      }
      _loadedUserId = uid;

      // Purge any playlists or songs that were explicitly marked deleted by ID from in-memory state
      final allSettings = await LocalDatabase.instance.getAllSettings();
      // Make the durable dead-stream markers authoritative before any row is
      // merged, so a quarantined row can never inherit an old in-memory URL.
      await _abandonedRemoteLoaded;
      _allowExplicit = allSettings[allowExplicitSettingKey] != 'false';
      _visualizerEnabled = allSettings[visualizerSettingKey] != 'false';
      _loadPlaybackSettings(allSettings);
      _loadLyricsOffsets(allSettings);

      // One-time clear of the local songs tables only (accounts, playlists and
      // settings stay). Old rows could keep replaying pre-fix cover/wrong
      // recordings; their cached files are removed so a fresh import cannot
      // relink them either.
      if (allSettings['songs_table_cleared_v1'] != 'done') {
        final removedSongIds = await LocalDatabase.instance
            .clearImportedSongs();
        if (removedSongIds.isNotEmpty) {
          final removed = removedSongIds.toSet();
          _allSongs.removeWhere(
            (s) =>
                removed.contains(s.id) &&
                !s.audioUrl.startsWith('assets/') &&
                !s.audioUrl.startsWith('asset:/'),
          );
          _queue.removeWhere((s) => removed.contains(s.id));
          for (final playlist in [..._playlists, ..._exploreRadioPlaylists]) {
            playlist.songIds.removeWhere(removed.contains);
          }
          for (final id in removed) {
            _invalidateOfflineLookup(id);
            _downloadedSongIds.remove(id);
            _enrichedIds.remove(id);
            _fullTrackAttemptCount.remove(id);
            _fullUpgradeAttemptedAt.remove(id);
            _clearLocatingExhausted(id);
            _clearAbandonedRemoteStream(id);
          }
          _markSongsChanged();
          notifyListeners();
        }
        await LocalDatabase.instance.saveSetting(
          'songs_table_cleared_v1',
          'done',
        );
      }

      final snapshotIds = _playlists.map((p) => p.id).toList(growable: false);
      final deletedIds = <String>{};
      for (final id in snapshotIds) {
        if (await LocalDatabase.instance.isPlaylistDeleted(id, userId: uid)) {
          deletedIds.add(id);
        }
      }
      if (deletedIds.isNotEmpty) {
        _playlists.removeWhere((p) => deletedIds.contains(p.id));
      }

      _allSongs.removeWhere(
        (s) => allSettings['deleted_song_${s.id}'] == 'true',
      );
      _markSongsChanged();
      _queue.removeWhere((s) => allSettings['deleted_song_${s.id}'] == 'true');

      // One-time cleanup v8: purge every cached catalog/radio/imported
      // recording that predates the original-artist guard, including files
      // whose DB row is missing. Runs before playlists are read so the
      // cached-file auto-heal cannot relink a stale file.
      if (!kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST')) {
        await _runOriginalRefilterV8();
      }

      final savedPlaylists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(uid, allSettings: allSettings);
      if (savedPlaylists.isEmpty) {
        notifyListeners();
        return;
      }

      // Index offline audio dirs once so loading hundreds of songs does O(1)
      // map lookups instead of thousands of sequential File.exists() calls.
      final offlineAudioIndex = await _buildOfflineAudioIndex();
      var hasChanges = false;
      for (final pData in savedPlaylists) {
        final playlistId = pData['id'] as String;
        final title = pData['title'] as String;
        final isDel = (pData['is_deleted'] as int? ?? 0) == 1;
        if (isDel) continue;

        if (allSettings['deleted_playlist_$playlistId'] == 'true') continue;
        final cleanId = playlistId.replaceAll(RegExp(r'-[356]$'), '');
        if (cleanId != playlistId &&
            allSettings['deleted_playlist_$cleanId'] == 'true') {
          continue;
        }

        final subtitle =
            pData['subtitle'] as String? ?? 'Imported from Spotify';
        final rawColors = pData['gradient_colors'] as List<int>?;
        final colors = (rawColors != null && rawColors.isNotEmpty)
            ? rawColors.map((c) => Color(c)).toList()
            : _gradientFor(title).colors;

        final rawSongs = pData['songs'] as List<dynamic>? ?? [];
        final songIds = <String>[];

        for (final sMap in rawSongs) {
          final s = sMap as Map<String, dynamic>;
          final songId = s['id'] as String;
          final isSongDel = (s['is_deleted'] as int? ?? 0) == 1;
          if (isSongDel) continue;
          if (allSettings['deleted_song_$songId'] == 'true') continue;
          songIds.add(songId);

          var resolvedAudio = s['audio_url'] as String? ?? '';
          var isPreviewVal = s['is_preview'];
          var isPreview = isPreviewVal == 1 || isPreviewVal == true;
          var isYouTubeVal = s['is_youtube_audio'];
          var isYouTubeAudio = isYouTubeVal == 1 || isYouTubeVal == true;
          final youtubeVideoId = s['youtube_video_id'] as String? ?? '';

          // Discard expired googlevideo URLs as well as any 30s preview URLs
          // (apple.com/itunes/deezer/dzcdn.net) so they automatically resolve
          // full-length streams on the phone's live network. A still-valid
          // YouTube stream is kept so a FULL TRACK row does not flip back to
          // LOCATING on every app restart.
          if ((resolvedAudio.contains('googlevideo.com') &&
                  _isGoogleVideoExpired(resolvedAudio)) ||
              resolvedAudio.contains('apple.com') ||
              resolvedAudio.contains('itunes') ||
              resolvedAudio.contains('deezer') ||
              resolvedAudio.contains('dzcdn.net')) {
            resolvedAudio = '';
            isPreview = false;
            isYouTubeAudio = true;
          }

          final cachedFile = offlineAudioIndex[songId];
          if (cachedFile != null) {
            if (await _isCompleteOfflineFile(songId, cachedFile)) {
              resolvedAudio = cachedFile.path;
              isPreview = false;
              isYouTubeAudio = false;
              if (_isPersistentDownloadPath(cachedFile.path)) {
                _downloadedSongIds.add(songId);
              }
            } else {
              // Delete incomplete or 30s preview clips so the full track can
              // resolve on the live network.
              try {
                await cachedFile.delete();
              } catch (_) {}
              _invalidateOfflineLookup(songId);
              resolvedAudio = '';
              isPreview = false;
              isYouTubeAudio = true;
            }
          } else if (resolvedAudio.isNotEmpty &&
              !resolvedAudio.startsWith('http://') &&
              !resolvedAudio.startsWith('https://') &&
              !resolvedAudio.startsWith('assets/') &&
              !resolvedAudio.startsWith('asset:/')) {
            if (kIsWeb) {
              // Browsers cannot probe native file paths persisted by another
              // platform. Treat them as unresolved so playback re-resolves the
              // track and the rest of the playlists still restore.
              resolvedAudio = '';
              isPreview = false;
              isYouTubeAudio = true;
            } else {
              final f = File(resolvedAudio);
              final exists = await f.exists();
              final length = exists ? await f.length() : 0;
              final isPreviewFile =
                  isPreview && length < _previewFileSizeThreshold;
              if (!exists || length < _minimumAudioFileBytes || isPreviewFile) {
                try {
                  if (exists) await f.delete();
                } catch (_) {}
                resolvedAudio = '';
                isPreview = false;
                isYouTubeAudio = true;
              } else if (_isPersistentDownloadPath(resolvedAudio)) {
                _downloadedSongIds.add(songId);
              }
            }
          }

          // Library tracks used to be forced onto a bundled default clip here
          // whenever their title matched one of the sample songs, so the real
          // track was never even tried. Leave resolvedAudio alone: the real
          // source is resolved at play time and the bundled copy is only a
          // last-resort fallback there.

          final existingIdx = _allSongs.indexWhere(
            (existing) => existing.id == songId,
          );
          if (existingIdx < 0) {
            final songTitle = s['title'] as String? ?? 'Unknown';
            final songArtist = s['artist'] as String? ?? 'Unknown Artist';
            var img = (s['image_url'] as String? ?? '').trim();
            if (img.isEmpty) img = _curatedCoverForTitle(songTitle);

            final song = Song(
              id: songId,
              title: songTitle,
              artist: songArtist,
              album: s['album'] as String? ?? '',
              duration: Duration(
                milliseconds: s['duration_ms'] as int? ?? 180000,
              ),
              genre: s['genre'] as String? ?? 'Spotify',
              imageUrl: img,
              gradientColors: _gradientFor(
                '${s['title']}${s['artist']}',
              ).colors,
              plays: '',
              lyrics: _withoutPlaceholderLyrics(
                (s['lyrics'] as List<dynamic>? ?? [])
                    .map((e) => e.toString())
                    .toList(),
              ),
              audioUrl: resolvedAudio,
              isPreview: isPreview,
              isYouTubeAudio: isYouTubeAudio,
              youtubeVideoId: youtubeVideoId,
              isExplicit:
                  (s['is_explicit'] == 1 ||
                      s['is_explicit'] == true ||
                      s['is_explicit'] == 'true')
                  ? true
                  : null,
            );
            _ensureOfflineLyrics(song);
            if (song.imageUrl.isEmpty) {
              _resolveMissingSongArtwork(song);
            }
            _allSongs.add(song);
            _markSongsChanged();
            if (!_queue.any((existing) => existing.id == songId)) {
              _queue.add(song);
            }
            hasChanges = true;
          } else {
            final existing = _allSongs[existingIdx];
            // The playlist row is the source of truth on startup. When the DB
            // has no durable audio, drop any remote signature still hanging on
            // the in-memory instance (or a quarantined one), otherwise a row
            // that is really NOT FOUND renders FULL TRACK and offers a download
            // that can only fail. Downloaded/local paths are left untouched.
            final existingIsRemote =
                existing.audioUrl.startsWith('http://') ||
                existing.audioUrl.startsWith('https://');
            final existingIsEphemeral =
                existing.audioUrl.contains('googlevideo.com') ||
                existing.audioUrl.contains('apple.com') ||
                existing.audioUrl.contains('itunes') ||
                existing.audioUrl.contains('deezer') ||
                existing.audioUrl.contains('dzcdn.net');
            if (resolvedAudio.isEmpty &&
                existingIsRemote &&
                (existingIsEphemeral || _abandonedRemoteIds.contains(songId))) {
              existing.audioUrl = '';
              existing.isPreview = false;
              existing.isYouTubeAudio = false;
              hasChanges = true;
            }
            final storedExplicit =
                s['is_explicit'] == 1 ||
                s['is_explicit'] == true ||
                s['is_explicit'] == 'true';
            if (storedExplicit && !existing.isExplicit) {
              existing.isExplicit = true;
              hasChanges = true;
            }
            final incomingImage = (s['image_url'] as String? ?? '').trim();
            if (existing.imageUrl.isEmpty && incomingImage.isNotEmpty) {
              existing.imageUrl = incomingImage;
              hasChanges = true;
            }
            if (youtubeVideoId.isNotEmpty && existing.youtubeVideoId.isEmpty) {
              existing.youtubeVideoId = youtubeVideoId;
            }
            if (!existing.id.startsWith('spotify-') &&
                !existing.id.startsWith('itunes-') &&
                existing.title.toLowerCase().contains('lips of an angel')) {
              existing.isPreview = false;
              existing.isYouTubeAudio = false;
              existing.duration = const Duration(minutes: 4, seconds: 21);
              if (existing.audioUrl.isEmpty ||
                  existing.audioUrl.contains('googlevideo.com') ||
                  existing.audioUrl.contains('apple.com') ||
                  existing.audioUrl.contains('itunes') ||
                  existing.audioUrl.contains('deezer')) {
                existing.audioUrl = 'assets/audio/lips-of-an-angel.mp3';
                hasChanges = true;
              }
            }
            if (resolvedAudio.isNotEmpty &&
                (!existing.hasAudio ||
                    existing.isSilentPlaceholder ||
                    existing.isPreview ||
                    (cachedFile != null &&
                        existing.audioUrl != cachedFile.path))) {
              existing.audioUrl = resolvedAudio;
              existing.isPreview = isPreview;
              existing.isYouTubeAudio = isYouTubeAudio;
              hasChanges = true;
            } else if (existing.audioUrl.contains('apple.com') ||
                existing.audioUrl.contains('itunes') ||
                existing.audioUrl.contains('deezer') ||
                existing.audioUrl.contains('dzcdn.net')) {
              existing.audioUrl = '';
              existing.isPreview = false;
              existing.isYouTubeAudio = true;
              hasChanges = true;
            }
            final dbLyrics = _withoutPlaceholderLyrics(
              (s['lyrics'] as List<dynamic>? ?? [])
                  .map((e) => e.toString())
                  .toList(),
            );
            if (existing.lyrics.isEmpty && dbLyrics.isNotEmpty) {
              existing.lyrics = dbLyrics;
              hasChanges = true;
            }
            _ensureOfflineLyrics(existing);
          }
        }

        // Old download snapshots can keep a short or polluted radio/mix song
        // list (for example from earlier unrelated-artist padding). Merge the
        // accurate catalog in and keep only saved songs that match the
        // station/mix artists or fresh catalog so downloaded audio survives.
        List<Song>? refreshedRadioSongs;
        if (isExploreRadioPlaylist(playlistId)) {
          final service = RadioDiscoveryService.instance;
          final station = service.findStationById(playlistId);
          final freshSongs = _freshExploreRadioSongs(playlistId);
          final allowedArtists = station != null
              ? service.allowedArtistsForStation(station)
              : freshSongs.map((s) => s.artist).toSet().toList();
          if (freshSongs.isNotEmpty) {
            final savedSongs = <Song>[];
            for (final sid in songIds) {
              final saved = _allSongs.where((s) => s.id == sid).firstOrNull;
              if (saved != null &&
                  (RadioDiscoveryService.songMatchesAnyArtist(
                        saved,
                        allowedArtists,
                      ) ||
                      freshSongs.any((f) => isSameSong(saved, f)))) {
                savedSongs.add(saved);
              }
            }
            final wasStale =
                savedSongs.length != songIds.length ||
                freshSongs.any(
                  (song) => !savedSongs.any((saved) => isSameSong(saved, song)),
                );
            if (wasStale) {
              final merged = <Song>[];
              final mergedIds = <String>{};
              void addSong(Song song) {
                if (mergedIds.add(song.id)) merged.add(song);
              }

              for (final song in savedSongs) {
                addSong(song);
              }
              for (final song in freshSongs) {
                if (merged.any((s) => isSameSong(s, song))) continue;
                final existing = _allSongs
                    .where((s) => s.id == song.id)
                    .firstOrNull;
                if (existing == null) {
                  _allSongs.add(song);
                  _markSongsChanged();
                }
                addSong(existing ?? song);
              }
              songIds
                ..clear()
                ..addAll(merged.map((s) => s.id));
              refreshedRadioSongs = merged;
              hasChanges = true;
            }
          }
        }

        var rawImageUrl = (pData['image_url'] as String? ?? '').trim();
        final spotifyUrl = (pData['spotify_url'] as String? ?? '').trim();

        // 1. Resolve curated covers for imported playlists
        if (rawImageUrl.isEmpty) {
          rawImageUrl = _curatedCoverForTitle(title);
        }

        // 2. Fallback to first song with artwork
        if (rawImageUrl.isEmpty) {
          for (final sid in songIds) {
            final s = _allSongs.where((song) => song.id == sid).firstOrNull;
            if (s != null && s.imageUrl.isNotEmpty) {
              rawImageUrl = s.imageUrl;
              break;
            }
          }
        }

        final isRadio = isExploreRadioPlaylist(playlistId);
        if (isRadio) {
          final existingExploreIdx = _exploreRadioPlaylists.indexWhere(
            (p) => p.id == playlistId,
          );
          if (existingExploreIdx >= 0) {
            final existing = _exploreRadioPlaylists[existingExploreIdx];
            for (final sid in songIds) {
              if (!existing.songIds.contains(sid)) {
                existing.songIds.add(sid);
              }
            }
          } else {
            _exploreRadioPlaylists.add(
              MusicPlaylist(
                id: playlistId,
                title: title,
                subtitle: subtitle,
                gradient: colors,
                songIds: songIds,
                imageUrl: rawImageUrl.isNotEmpty
                    ? rawImageUrl
                    : _curatedCoverForTitle(title),
              ),
            );
          }
          _playlists.removeWhere((p) => p.id == playlistId);
        } else {
          final isSnapshot = LocalDatabase.isDownloadSnapshotPlaylistId(
            playlistId,
          );
          final existingPlaylistIdx = _playlists.indexWhere(
            (p) =>
                p.id == playlistId ||
                (!isSnapshot &&
                    !LocalDatabase.isDownloadSnapshotPlaylistId(p.id) &&
                    (_normalizeKey(p.title) == _normalizeKey(title) ||
                        isSameArtistPlaylist(p.title, title))),
          );
          if (existingPlaylistIdx >= 0) {
            final existing = _playlists[existingPlaylistIdx];
            final resolvedImage = rawImageUrl.isNotEmpty
                ? rawImageUrl
                : _curatedCoverForTitle(existing.title);
            if (resolvedImage.isNotEmpty && existing.imageUrl.isEmpty) {
              existing.imageUrl = resolvedImage;
              hasChanges = true;
            }
            if (!localFirst && existing.id == playlistId) {
              final incomingIds = songIds.toSet();
              final beforeLen = existing.songIds.length;
              existing.songIds.removeWhere((id) => !incomingIds.contains(id));
              if (existing.songIds.length != beforeLen) {
                hasChanges = true;
              }
            }
            final existingSongs = songsForPlaylist(existing.id);
            for (final sid in songIds) {
              if (existing.songIds.contains(sid)) continue;
              final incomingSong = _allSongs
                  .where((s) => s.id == sid)
                  .firstOrNull;
              if (incomingSong != null &&
                  existingSongs.any((s) => isSameSong(s, incomingSong))) {
                continue;
              }
              existing.songIds.add(sid);
              hasChanges = true;
            }
          } else {
            final cleanSongIds = <String>[];
            final seenKeys = <String>{};
            for (final sid in songIds) {
              final s = _allSongs.where((song) => song.id == sid).firstOrNull;
              if (s != null) {
                final vTags = TrackEnrichmentService.versionTags(
                  s.title,
                ).join(',');
                final key =
                    '${_normalizeKey(s.title)}|${_normalizeKey(s.artist)}|$vTags';
                if (!seenKeys.add(key)) continue;
              }
              if (!cleanSongIds.contains(sid)) cleanSongIds.add(sid);
            }
            final newPlaylist = MusicPlaylist(
              id: playlistId,
              title: title,
              subtitle: subtitle,
              gradient: colors,
              songIds: cleanSongIds,
              imageUrl: rawImageUrl.isNotEmpty
                  ? rawImageUrl
                  : _curatedCoverForTitle(title),
            );
            _playlists.add(newPlaylist);
            hasChanges = true;
          }
        }

        final targetPl = playlistById(playlistId);
        if (refreshedRadioSongs != null && targetPl != null) {
          unawaited(
            _safePersistDownloadTarget(
              refreshedRadioSongs,
              playlist: targetPl,
              title: title,
              subtitle: subtitle,
            ),
          );
        }
        final currentPlCover = targetPl?.imageUrl ?? rawImageUrl;
        if (currentPlCover.isNotEmpty) {
          unawaited(
            LocalDatabase.instance.updateImportedPlaylistImageUrl(
              playlistId,
              currentPlCover,
              userId: uid,
            ),
          );
        } else {
          // Try Spotify oEmbed first, then fall back to iTunes search
          unawaited(() async {
            String? thumb;
            if (spotifyUrl.isNotEmpty) {
              thumb = await SpotifyImportService.fetchSpotifyThumbnail(
                spotifyUrl,
              );
            }
            if ((thumb == null || thumb.isEmpty) && !_disposed) {
              thumb = await _fetchItunesCoverForTitle(title);
            }
            if (thumb != null && thumb.isNotEmpty && !_disposed) {
              final pl = playlistById(playlistId);
              if (pl != null && pl.imageUrl.isEmpty) {
                pl.imageUrl = thumb;
                await LocalDatabase.instance.updateImportedPlaylistImageUrl(
                  playlistId,
                  thumb,
                  userId: uid,
                );
                notifyListeners();
              }
            }
          }());
        }
        final isCollectionUrl =
            spotifyUrl.contains('/playlist/') ||
            spotifyUrl.contains('/album/') ||
            spotifyUrl.contains('/artist/');
        final rowOwner = (pData['user_id'] as String? ?? '').trim();
        final expectedOwner = uid.isEmpty ? 'default_user' : uid;
        if (allowSpotifyRecovery &&
            rowOwner == expectedOwner &&
            targetPl != null &&
            (targetPl.songIds.isEmpty ||
                (targetPl.songIds.length == 1 && isCollectionUrl)) &&
            spotifyUrl.isNotEmpty &&
            !LocalDatabase.isExploreRadioPlaylistId(playlistId) &&
            !LocalDatabase.isDownloadSnapshotPlaylistId(playlistId)) {
          final repair = _repopulateEmptySpotifyPlaylist(
            playlistId: playlistId,
            title: title,
            spotifyUrl: spotifyUrl,
            expectedUserId: uid,
            expectedUpdatedAt: pData['updated_at'] as int? ?? 0,
          );
          _activeSpotifyRepairs.add(repair);
          unawaited(
            repair.whenComplete(() => _activeSpotifyRepairs.remove(repair)),
          );
        }
      }

      if (hasChanges) {
        notifyListeners();
      }

      // One-time refilter: audio resolved before the piano/drum/karaoke
      // cover guard existed may point at same-title cover tracks (common
      // on 2000s imports, where JioSaavn returns "Piano Version"/"Drums"
      // uploads). Drop those stored URLs and delete their cached files so
      // enrichment re-resolves them with the stricter matching.
      final needsAudioRefilter =
          (await LocalDatabase.instance.getSetting(
            'saavn_audio_refilter_v1',
          )) !=
          'done';
      if (needsAudioRefilter) {
        for (final s in _allSongs.where((s) => s.id.startsWith('spotify-'))) {
          final looksBad =
              s.audioUrl.contains('saavn.') ||
              (s.audioUrl.isNotEmpty && !s.audioUrl.startsWith('http'));
          if (!looksBad) continue;
          try {
            if (!s.audioUrl.startsWith('http')) {
              final f = File(s.audioUrl);
              if (await f.exists()) await f.delete();
            }
          } catch (_) {}
          s.audioUrl = '';
          s.isPreview = false;
          s.isYouTubeAudio = false;
          try {
            unawaited(
              LocalDatabase.instance.updateImportedSong(
                id: s.id,
                audioUrl: '',
                isPreview: false,
                isYouTubeAudio: false,
                durationMs: s.duration.inMilliseconds,
                imageUrl: s.imageUrl,
                lyrics: s.lyrics,
              ),
            );
          } catch (_) {}
        }
        await LocalDatabase.instance.saveSetting(
          'saavn_audio_refilter_v1',
          'done',
        );
      }

      // One-time cleanup: drop any remaining 30-second piano/drum previews,
      // iTunes/Deezer clips, or expired YouTube URLs so that real full studio
      // tracks from YouTube are freshly resolved and attached.
      final needsAudioRefilterV2 =
          (await LocalDatabase.instance.getSetting('piano_drum_refilter_v2')) !=
          'done';
      if (needsAudioRefilterV2) {
        for (final s in _allSongs.where((s) => s.id.startsWith('spotify-'))) {
          final isLipsOfAnAngel = s.title.toLowerCase().contains(
            'lips of an angel',
          );
          if (isLipsOfAnAngel) continue;
          final isPreviewOrExpired =
              s.isPreview ||
              s.audioUrl.contains('apple.com') ||
              s.audioUrl.contains('itunes') ||
              s.audioUrl.contains('deezer') ||
              s.audioUrl.contains('dzcdn.net') ||
              s.audioUrl.contains('saavn.') ||
              s.audioUrl.contains('googlevideo.com');
          if (!isPreviewOrExpired) continue;
          try {
            if (!s.audioUrl.startsWith('http')) {
              final f = File(s.audioUrl);
              if (await f.exists()) await f.delete();
            }
          } catch (_) {}
          s.audioUrl = '';
          s.isPreview = false;
          s.isYouTubeAudio = false;
          try {
            unawaited(
              LocalDatabase.instance.updateImportedSong(
                id: s.id,
                audioUrl: '',
                isPreview: false,
                isYouTubeAudio: false,
                durationMs: s.duration.inMilliseconds,
                imageUrl: s.imageUrl,
                lyrics: s.lyrics,
              ),
            );
          } catch (_) {}
        }
        await LocalDatabase.instance.saveSetting(
          'piano_drum_refilter_v2',
          'done',
        );
      }

      // One-time cleanup v3: drop stored karaoke/instrumental/cover-variant
      // audio, 30s Spotify-preview URLs and pre-gate web-match URLs so the
      // real studio full tracks are re-resolved from Spotify/YouTube with
      // the stricter guard (which then plays unmuted via the normal
      // hot-swap path). Runs only while online — a silent LOCATING track
      // must never lose its only audio while offline.
      final needsAudioRefilterV3 =
          (await LocalDatabase.instance.getSetting('karaoke_refilter_v3')) !=
          'done';
      if (needsAudioRefilterV3) {
        if (await _isDeviceOnline()) {
          final cacheDirs = await _offlineCandidateDirs();
          for (final s in _allSongs.where((s) => s.id.startsWith('spotify-'))) {
            final url = s.audioUrl;
            final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
            final isStaleHost =
                host.contains('scdn.co') || host.contains('archive.org');
            if (!isStaleHost &&
                !TrackEnrichmentService.isNonStudioTitle(s.title)) {
              continue;
            }
            // Delete any cached file for this song so a stale karaoke
            // download cannot be resurrected after the URL is wiped.
            for (final dir in cacheDirs) {
              for (final ext in _audioExtensions) {
                try {
                  final f = File(p.join(dir.path, '${s.id}$ext'));
                  if (await f.exists()) await f.delete();
                } catch (_) {}
              }
            }
            try {
              if (url.isNotEmpty && !url.startsWith('http')) {
                final f = File(url);
                if (await f.exists()) await f.delete();
              }
            } catch (_) {}
            _invalidateOfflineLookup(s.id);
            s.audioUrl = '';
            s.isPreview = false;
            s.isYouTubeAudio = false;
            try {
              unawaited(
                LocalDatabase.instance.updateImportedSong(
                  id: s.id,
                  audioUrl: '',
                  isPreview: false,
                  isYouTubeAudio: false,
                  durationMs: s.duration.inMilliseconds,
                  imageUrl: s.imageUrl,
                  lyrics: s.lyrics,
                ),
              );
            } catch (_) {}
          }
          await LocalDatabase.instance.saveSetting(
            'karaoke_refilter_v3',
            'done',
          );
        }
      }

      // Drop unplayable googlevideo.com URLs (which fail with 403 Forbidden on ExoPlayer)
      // so all imported playlists cleanly resolve authentic audio from Saavn / iTunes / Deezer.
      final needsCleanGoogleVideoV4 =
          (await LocalDatabase.instance.getSetting('clean_googlevideo_v4')) !=
          'done';
      if (needsCleanGoogleVideoV4) {
        for (final s in _allSongs.where((s) => s.id.startsWith('spotify-'))) {
          if (s.audioUrl.contains('googlevideo.com')) {
            s.audioUrl = '';
            s.isYouTubeAudio = false;
            unawaited(
              LocalDatabase.instance.updateImportedSong(
                id: s.id,
                audioUrl: '',
                isPreview: false,
                isYouTubeAudio: false,
                durationMs: s.duration.inMilliseconds,
                imageUrl: s.imageUrl,
                lyrics: s.lyrics,
              ),
            );
          }
        }
        await LocalDatabase.instance.saveSetting(
          'clean_googlevideo_v4',
          'done',
        );
      }

      // Drop unplayable .m3u8 HLS playlist URLs which fail with ExoPlayer Source/Zip errors
      final needsCleanM3u8V1 =
          (await LocalDatabase.instance.getSetting('clean_m3u8_v1')) != 'done';
      if (needsCleanM3u8V1) {
        for (final s in _allSongs.where(
          (s) => s.id.startsWith('spotify-') || s.id.startsWith('itunes-'),
        )) {
          if (s.audioUrl.toLowerCase().contains('.m3u8')) {
            s.audioUrl = '';
            s.isPreview = false;
            s.isYouTubeAudio = true;
            unawaited(
              LocalDatabase.instance.updateImportedSong(
                id: s.id,
                audioUrl: '',
                isPreview: false,
                isYouTubeAudio: true,
                durationMs: s.duration.inMilliseconds,
                imageUrl: s.imageUrl,
                lyrics: s.lyrics,
              ),
            );
          }
        }
        await LocalDatabase.instance.saveSetting('clean_m3u8_v1', 'done');
      }

      // One-time cleanup v7: rows already resolved to an instrumental/cover
      // upload (e.g. Saavn "*-Instrumental-2026" remakes whose slug only shows
      // in the artwork URL) are dropped so the guards re-resolve the original.
      // Not gated on the online probe: a wrong recording is never worth keeping.
      final needsInstrumentalRefilterV7 =
          (await LocalDatabase.instance.getSetting(
            'instrumental_refilter_v7',
          )) !=
          'done';
      if (needsInstrumentalRefilterV7) {
        for (final s in _allSongs.where((s) => s.id.startsWith('spotify-'))) {
          if (!TrackEnrichmentService.isNonStudioVariant(
            '${s.audioUrl} ${s.imageUrl}',
            '${s.title} ${s.artist}',
          )) {
            continue;
          }
          await _purgeCachedAudioForSong(s, clearYouTubeId: true);
          s.imageUrl = '';
          try {
            await LocalDatabase.instance.updateImportedSong(
              id: s.id,
              audioUrl: '',
              isPreview: false,
              isYouTubeAudio: false,
              youtubeVideoId: '',
              durationMs: s.duration.inMilliseconds,
              imageUrl: '',
              lyrics: s.lyrics,
            );
          } catch (_) {}
          _fullUpgradeAttemptedAt.remove(s.id);
          _clearAbandonedRemoteStream(s.id);
          _clearLocatingExhausted(s.id);
        }
        await LocalDatabase.instance.saveSetting(
          'instrumental_refilter_v7',
          'done',
        );
      }

      // One-time cleanup v5: drop cached catalog/radio/preset audio that may
      // hold a pre-fix live/slowed/cover recording, so the original-recording
      // guard re-resolves it. User playlist downloads are left alone.
      final needsOriginalRefilterV5 =
          (await LocalDatabase.instance.getSetting('original_refilter_v5')) !=
          'done';
      if (needsOriginalRefilterV5) {
        if (await _isDeviceOnline()) {
          for (final s in _allSongs.where(
            (s) => s.id.startsWith('radio-') || s.id.startsWith('preset-'),
          )) {
            await _purgeCachedAudioForSong(s);
          }
          await LocalDatabase.instance.saveSetting(
            'original_refilter_v5',
            'done',
          );
        }
      }

      // One-time cleanup v6: imported rows resolved before the strict
      // original-artist guard may be Saavn/SoundCloud covers or cached files
      // with no YouTube source. Drop their audio so the guard re-resolves them.
      final needsOriginalRefilterV6 =
          (await LocalDatabase.instance.getSetting('original_refilter_v6')) !=
          'done';
      if (needsOriginalRefilterV6) {
        if (await _isDeviceOnline()) {
          for (final s in _allSongs.where(
            (s) =>
                s.id.startsWith('spotify-') &&
                s.hasAudio &&
                s.youtubeVideoId.isEmpty,
          )) {
            await _purgeCachedAudioForSong(s, clearYouTubeId: true);
            _fullUpgradeAttemptedAt.remove(s.id);
            _clearAbandonedRemoteStream(s.id);
            _clearLocatingExhausted(s.id);
          }
          await LocalDatabase.instance.saveSetting(
            'original_refilter_v6',
            'done',
          );
        }
      }

      // Pin resolved tracks first: re-link cached full downloads so they
      // never flip back to LOCATING after a restart.
      if (await _relinkCachedAudio() > 0) {
        _locatingStatusVersion++;
        notifyListeners();
      }

      // Re-enrich songs that are actually missing playable audio: no URL,
      // a preview, a dead preview host, or an expired YouTube stream.
      //
      // `isYouTubeAudio` alone is not a reason to re-resolve: it stays true
      // for every YouTube-backed track, so including it here made the app
      // re-run hundreds of lookups on every launch and left the library
      // showing LOCATING while that queue drained.
      final toEnrich = _allSongs
          .where(
            (s) =>
                _isImportedCatalogId(s.id) &&
                (s.isSilentPlaceholder ||
                    s.isPreview ||
                    s.audioUrl.isEmpty ||
                    s.audioUrl.contains('apple.com') ||
                    s.audioUrl.contains('itunes') ||
                    s.audioUrl.contains('deezer') ||
                    s.title.toLowerCase().contains('lips of an angel') ||
                    (s.audioUrl.contains('googlevideo.com') &&
                        _isGoogleVideoExpired(s.audioUrl)) ||
                    _offlineFallbackIds.contains(s.id)),
          )
          .toList();
      // Ensure internal Explore radio stations are never in the user's Library
      _playlists.removeWhere((p) => isExploreRadioPlaylist(p.id));

      // Network-heavy work starts after the first dashboard frames so it does
      // not compete with the startup animation for the UI thread.
      final isTestEnv =
          !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
      final autoDownload =
          _autoDownloadOnImport && !isTestEnv && !deferCloudDependentWrites;
      void runPostStartupTasks() {
        if (_disposed) return;
        if (toEnrich.isNotEmpty) {
          _enrichImportedSongs(toEnrich);
        }

        // Resolve every still-silent track across all accounts, one by one,
        // in the background (results are saved permanently).
        // ignore: discarded_futures
        _backfillSilentTracks();

        // Backfill missing song artworks across the entire library from iTunes
        _backfillMissingSongArtworks();

        // Automatically download saved playlists with undownloaded tracks
        // using 3 workers.
        if (autoDownload) {
          for (final pl in _playlists) {
            final plSongs = _allSongs
                .where((s) => pl.songIds.contains(s.id))
                .toList();
            final hasUndownloaded = plSongs.any((s) => !isSongDownloaded(s.id));
            if (hasUndownloaded) {
              unawaited(
                downloadPlaylistSongs(
                  plSongs,
                  playlist: pl,
                  title: pl.title,
                  subtitle: pl.subtitle,
                  maxConcurrentWorkers: 3,
                ),
              );
            }
          }
        }
      }

      if (isTestEnv) {
        runPostStartupTasks();
      } else {
        _postStartupTasksTimer?.cancel();
        _postStartupTasksTimer = Timer(
          const Duration(milliseconds: 1500),
          runPostStartupTasks,
        );
      }
    } catch (e) {
      debugPrint('[MusicPlayerController] loadSavedPlaylists skipped: $e');
    } finally {
      _isLoadingPlaylists = false;
      notifyListeners();
      if (deferCloudDependentWrites) {
        final restore = _restoreCloudPlaylistsInBackground(uid);
        (_activeCloudRestores[uid] ??= <Future<void>>{}).add(restore);
        unawaited(
          restore.whenComplete(() {
            final set = _activeCloudRestores[uid];
            set?.remove(restore);
            if (set != null && set.isEmpty) _activeCloudRestores.remove(uid);
          }),
        );
      }
    }
  }

  Future<void> _restoreCloudPlaylistsInBackground(String uid) async {
    var allowSpotifyRecovery = false;
    try {
      final outcome = await CloudPlaylistSyncService.instance.restoreForUser(
        uid,
      );
      final allowLocalOnlyRecovery =
          outcome.isLocalOnly &&
          await AuthService.instance.isEstablishedLocalOnlyAccount(uid);
      allowSpotifyRecovery = outcome.isSynced || allowLocalOnlyRecovery;
      unawaited(
        CloudPlaylistSyncService.instance.watchForUser(
          uid,
          onRemoteChanged: (changedDocs) async {
            final result = await CloudPlaylistSyncService.instance
                .applyRemoteChanges(uid, changedDocs);
            if (!result.changed) return;
            await _loadSavedPlaylists(
              userId: uid,
              syncCloud: false,
              allowSpotifyRecoveryOverride: result.outcome.isSynced,
            );
          },
        ),
      );
    } catch (e) {
      debugPrint('[MusicPlayerController] cloud restore skipped: $e');
    }
    if (_disposed || _loadedUserId != uid) return;
    await _loadSavedPlaylists(
      userId: uid,
      syncCloud: false,
      allowSpotifyRecoveryOverride: allowSpotifyRecovery,
    );
  }

  Future<bool> deletePlaylist(String playlistId, {String? userId}) async {
    final index = _playlists.indexWhere((p) => p.id == playlistId);
    if (index < 0) return false;
    final deletedPlaylist = _playlists.removeAt(index);
    final deletedTitle = deletedPlaylist.title;
    final isSnapshot = LocalDatabase.isDownloadSnapshotPlaylistId(playlistId);
    _deletedPlaylistIds.add(playlistId);
    if (!isSnapshot) {
      _deletedPlaylistIds.add(_normalizeKey(deletedTitle));
    }

    // Also remove duplicate or same-artist variations of the same kind from
    // memory. A download snapshot stays independent of a same-titled import.
    bool matchesDeleted(MusicPlaylist p) =>
        p.id == playlistId ||
        (!isSnapshot &&
            !LocalDatabase.isDownloadSnapshotPlaylistId(p.id) &&
            (_normalizeKey(p.title) == _normalizeKey(deletedTitle) ||
                isSameArtistPlaylist(p.title, deletedTitle)));
    _playlists.removeWhere(matchesDeleted);
    _exploreRadioPlaylists.removeWhere(matchesDeleted);

    // Remove songs that are no longer part of any playlist from _allSongs
    // so they do NOT appear on the dashboard or library screen.
    // (Full tracks remain permanently saved in SQLite imported_songs).
    final sampleSongIds = SampleMusicData.sampleSongs.map((s) => s.id).toSet();
    final remainingSongIds = _playlists.expand((p) => p.songIds).toSet();
    _allSongs.removeWhere(
      (s) => !sampleSongIds.contains(s.id) && !remainingSongIds.contains(s.id),
    );
    _markSongsChanged();

    _queue.removeWhere(
      (s) => !sampleSongIds.contains(s.id) && !remainingSongIds.contains(s.id),
    );
    _pruneSessionCollections();

    if (currentSong != null &&
        !sampleSongIds.contains(currentSong!.id) &&
        !remainingSongIds.contains(currentSong!.id)) {
      pause();
      _currentIndex = -1;
      _currentPosition = Duration.zero;
      _audioDuration = Duration.zero;
    } else if (currentSong != null) {
      _currentIndex = _queue.indexWhere((s) => s.id == currentSong!.id);
    }

    notifyListeners();
    try {
      final uid = (userId != null && userId.isNotEmpty)
          ? userId
          : ((_loadedUserId != null && _loadedUserId!.isNotEmpty)
                ? _loadedUserId!
                : (AuthService.instance.currentUserId.isNotEmpty
                      ? AuthService.instance.currentUserId
                      : AuthService.instance.userEmail));
      await LocalDatabase.instance.deleteImportedPlaylist(
        playlistId,
        userId: uid,
      );
    } catch (e) {
      debugPrint('[MusicPlayerController] deletePlaylist DB error: $e');
    }
    return true;
  }

  /// Removes [songId] from [playlistId] and automatically syncs the deletion to SQLite.
  Future<bool> deleteSongFromPlaylist(
    String playlistId,
    String songId, {
    String? userId,
  }) async {
    final playlist = playlistById(playlistId);
    if (playlist == null) return false;

    final removed = playlist.songIds.remove(songId);
    if (!removed) return false;

    // If this song is not part of any remaining playlist, remove from _allSongs and _queue
    // so it does not appear on the dashboard or library screen.
    final sampleSongIds = SampleMusicData.sampleSongs.map((s) => s.id).toSet();
    final remainingSongIds = _playlists.expand((p) => p.songIds).toSet();
    if (!sampleSongIds.contains(songId) && !remainingSongIds.contains(songId)) {
      _allSongs.removeWhere((s) => s.id == songId);
      _markSongsChanged();
      _queue.removeWhere((s) => s.id == songId);
      _pruneSessionCollections();
    }

    if (currentSong?.id == songId &&
        !sampleSongIds.contains(songId) &&
        !remainingSongIds.contains(songId)) {
      pause();
      _currentIndex = -1;
      _currentPosition = Duration.zero;
      _audioDuration = Duration.zero;
    } else if (currentSong != null) {
      _currentIndex = _queue.indexWhere((s) => s.id == currentSong!.id);
    }

    notifyListeners();
    try {
      final effectiveUserId = (userId != null && userId.isNotEmpty)
          ? userId
          : _activePlaylistUserId;
      await LocalDatabase.instance.deleteImportedSongFromPlaylist(
        playlistId: playlistId,
        songId: songId,
        userId: effectiveUserId,
      );
    } catch (e) {
      debugPrint('[MusicPlayerController] deleteSongFromPlaylist DB error: $e');
    }
    return true;
  }

  /// Removes [songId] completely from all playlists, catalog, and SQLite database.
  Future<bool> deleteSong(String songId) async {
    for (final p in _playlists) {
      p.songIds.remove(songId);
    }
    _allSongs.removeWhere((s) => s.id == songId);
    _markSongsChanged();
    _queue.removeWhere((s) => s.id == songId);
    _pruneSessionCollections();

    if (currentSong?.id == songId) {
      pause();
      _queue.clear();
      _currentIndex = -1;
      _currentPosition = Duration.zero;
      _audioDuration = Duration.zero;
    } else if (currentSong != null) {
      _currentIndex = _queue.indexWhere((s) => s.id == currentSong!.id);
    }

    notifyListeners();
    try {
      await LocalDatabase.instance.deleteImportedSongCompletely(songId);
    } catch (e) {
      debugPrint('[MusicPlayerController] deleteSong DB error: $e');
    }
    return true;
  }

  /// Returns a high-quality cover URL for well-known artist/playlist names,
  /// sourced from Apple Music (iTunes). Returns empty string when not found.
  static String _curatedCoverForTitle(String title) {
    final t = title.toLowerCase();
    // Specific song & track-named playlists
    if (t.contains('perfect')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/15/e6/e8/15e6e8a4-4190-6a8b-86c3-ab4a51b88288/190295851286.jpg/600x600bb.jpg';
    } else if (t.contains('just the way you are') ||
        t.contains('just way you are') ||
        t.contains('the way you are')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music114/v4/52/b1/45/52b1452b-229e-78db-231b-7b43fa0077cc/075679956491.jpg/600x600bb.jpg';
    } else if (t.contains('maroon 5') ||
        t.contains('maroon5') ||
        t.contains('maroon-5')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/22/4d/37/224d3743-a17b-7e87-bc7e-e5d1e8d6d3e6/00602567039976.rgb.jpg/600x600bb.jpg';
    }
    // Artist-named playlists & radios
    if (t.contains('calum scott')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/cd/12/9f/cd129f77-7690-7440-2a25-d9c7f39889d8/17UM1IM44770.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('bruno mars')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/71/6a/d0/716ad090-a548-c2bb-6e06-5381aa99e1ee/075679907721.jpg/600x600bb.jpg';
    } else if (t.contains('the script')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/be/fc/74/befc74ff-ce69-b5bf-4076-2f1d9fa496e5/886444857430.jpg/600x600bb.jpg';
    } else if (t.contains('ed sheeran')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/15/e6/e8/15e6e8a4-4190-6a8b-86c3-ab4a51b88288/190295851286.jpg/600x600bb.jpg';
    } else if (t.contains('eminem')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music128/v4/ea/ac/03/eaac03e5-8e9d-847e-d5b9-af7dee6a970b/00606949063221.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('hinder')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music112/v4/20/a1/64/20a1646d-5e48-2461-21f5-b6201362941f/16UMGIM02722.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('westlife')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music124/v4/02/19/c5/0219c580-295f-5f65-fa83-0ee1f0a0d54b/mzi.iykdfloi.jpg/600x600bb.jpg';
    } else if (t.contains('one direction')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Features125/v4/66/75/88/6675882c-3685-2b6b-f9de-c6d3e06602b5/dj.fuklqvvg.jpg/600x600bb.jpg';
    } else if (t.contains('adele')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music221/v4/eb/ca/25/ebca2596-cd1e-b295-91a3-771c868d0a79/191404113868.png/600x600bb.jpg';
    } else if (t.contains('coldplay')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/59/4b/e9/594be9e1-5573-6eba-f1ff-83ef7ded2a30/886449255382.jpg/600x600bb.jpg';
    } else if (t.contains('taylor swift')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music116/v4/de/a2/a5/dea2a5fc-4b6b-3b30-7e3d-6fb7e0d65bc4/23UM1IM24638.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('imagine dragons')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/43/72/0f/43720fa0-4273-cd5c-8e0a-5e7e3b99fd78/00602547549334.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('linkin park')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/c7/ea/4a/c7ea4af9-80dd-0d3e-3e37-a28eb9bbbf0f/00093624781523.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('sam smith')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/cf/88/af/cf88af5c-6a73-b265-dbbe-62c76a2a3bb2/00602547064141.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('shawn mendes')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/c1/96/6f/c1966f80-77b1-8fc2-b4e9-fc6df7c8e6d5/00602567673224.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('dua lipa')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music124/v4/c0/de/ca/c0deca7a-5faf-a7ea-65dd-f08f49c56b1e/00602508614125.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('the weeknd')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/07/48/63/0748637b-4f7d-22de-a04d-1d0ad9dcc6a9/00602508189005.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('justin bieber')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music124/v4/01/26/ad/0126ad4b-9e73-4cd9-bb3a-0617b6fa5a38/00602435963556.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('billie eilish')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/82/36/58/82365809-9ab7-9c64-2f31-d1bb3b7e0d0c/00602547859273.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('ariana grande')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/a5/71/1c/a5711c8f-fae6-1264-a8c3-c18cf99ecdcb/00602577513527.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('post malone')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/56/dd/7a/56dd7ac9-fb56-e55e-fa1d-4a70e18dc0e0/00602577506482.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('rihanna')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/d7/4a/ef/d74aef27-7e18-d4d4-0476-e11ffa7a9daa/886445445855.jpg/600x600bb.jpg';
    } else if (t.contains('beyonce') || t.contains('beyoncé')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music116/v4/2f/36/1b/2f361b9d-65d2-5e45-7f5c-a3498a1e8fd5/mzl.oibdotot.jpg/600x600bb.jpg';
    } else if (t.contains('drake')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/4a/51/b6/4a51b6de-0f54-a2b3-b0ba-df3044c5be45/00602567799498.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('khalid')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/b1/76/46/b17646c1-ee87-0b90-56c2-60f3b3e83e0f/00602577533792.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('charlie puth')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/ac/f4/eb/acf4ebee-3a67-4e26-2e0a-0f7c2fa09e26/00602567804628.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('lewis capaldi')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/d0/c9/95/d0c995e9-3de6-0fc3-5c76-7a0ba0e6deff/00602577838668.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('a-ha') || t.contains('aha')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/5f/37/15/5f371523-ca16-fe52-a80a-39e9c41beecd/00731452649928.rgb.jpg/600x600bb.jpg';
    }
    // Genre/era playlists
    if (t.contains('2000') || t.contains('2000s')) {
      return 'https://image-cdn-fa.spotifycdn.com/image/ab67706c0000da8449869823efd0e91716bcc00c';
    } else if (t.contains('pop rock') || t.contains('pop-rock')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/31/6f/a0/316fa05d-9c3a-2336-39db-1faad46d6107/00602547549321.rgb.jpg/600x600bb.jpg';
    } else if (t.contains('r&b') || t.contains('rnb')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Features115/v4/05/a3/09/05a30904-e4bf-49c6-b5d3-5afa09e0b4f0/dj.bdpocjib.jpg/600x600bb.jpg';
    } else if (t.contains('hip hop') ||
        t.contains('hip-hop') ||
        t.contains('hiphop')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Features115/v4/6a/01/6c/6a016cbe-82dd-c81f-5aac-ce0e05a4c3e8/dj.dnogaida.jpg/600x600bb.jpg';
    } else if (t.contains('chill') || t.contains('relax')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Features115/v4/58/4d/c8/584dc8cb-bcd5-9e0c-c22f-da3f4df53a79/dj.mwkfyqga.jpg/600x600bb.jpg';
    } else if (t.contains('workout') ||
        t.contains('gym') ||
        t.contains('fitness')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Features115/v4/b4/8e/0f/b48e0f3c-4fe0-5e93-7614-cbc6b46e7efa/dj.eidpvvts.jpg/600x600bb.jpg';
    } else if (t.contains('love') ||
        t.contains('romance') ||
        t.contains('romantic')) {
      return 'https://is1-ssl.mzstatic.com/image/thumb/Features115/v4/3c/57/12/3c571250-2dbd-84ff-e8fc-5dc3be5c0985/dj.xvdbttiu.jpg/600x600bb.jpg';
    }
    return '';
  }

  /// Queries the iTunes Search API for a cover image matching [title].
  /// Returns null if nothing useful is found or on any network error.
  static Future<String?> _fetchItunesCoverForTitle(String title) async {
    try {
      final clean = title
          .replaceAll(RegExp(r'\s*radio\b', caseSensitive: false), '')
          .replaceAll(RegExp(r'^(the\s+)', caseSensitive: false), '')
          .trim();
      final terms = <String>[
        if (clean.isNotEmpty && clean != title.trim()) clean,
        title.trim(),
      ];

      final client = http.Client();
      try {
        for (final term in terms) {
          for (final entity in const ['album', 'song']) {
            final query = Uri.encodeQueryComponent(term);
            final url =
                ProviderProxy.searchUri(
                  'itunes',
                  term,
                  limit: 1,
                  entity: entity,
                ) ??
                Uri.parse(
                  'https://itunes.apple.com/search?term=$query&entity=$entity&limit=1',
                );
            final res = await client
                .get(url)
                .timeout(const Duration(seconds: 4));
            if (res.statusCode == 200) {
              final data = jsonDecode(res.body) as Map<String, dynamic>?;
              final results = data?['results'] as List<dynamic>?;
              if (results != null && results.isNotEmpty) {
                final item = results.first as Map<String, dynamic>?;
                var artUrl = (item?['artworkUrl100'] as String? ?? '').trim();
                if (artUrl.isNotEmpty) {
                  return artUrl.replaceAll('/100x100bb.', '/600x600bb.');
                }
              }
            }
          }
        }
      } finally {
        client.close();
      }
    } catch (_) {}
    return null;
  }

  /// Queries the iTunes Search API for a cover image matching a specific [title] and [artist].
  static Future<String?> _fetchItunesCoverForSong(
    String title,
    String artist,
  ) async {
    try {
      final cleanTitle = _cleanSongTitle(title);
      final rawQuery = '$cleanTitle $artist';
      final query = Uri.encodeQueryComponent(rawQuery);
      final url =
          ProviderProxy.searchUri(
            'itunes',
            rawQuery,
            limit: 1,
            entity: 'song',
          ) ??
          Uri.parse(
            'https://itunes.apple.com/search?term=$query&entity=song&limit=1',
          );
      final client = http.Client();
      try {
        final res = await client.get(url).timeout(const Duration(seconds: 4));
        if (res.statusCode == 200) {
          final data = jsonDecode(res.body) as Map<String, dynamic>?;
          final results = data?['results'] as List<dynamic>?;
          if (results != null && results.isNotEmpty) {
            final item = results.first as Map<String, dynamic>?;
            var art = (item?['artworkUrl100'] as String? ?? '').trim();
            if (art.isNotEmpty) {
              return art.replaceAll('/100x100bb.', '/600x600bb.');
            }
          }
        }
      } finally {
        client.close();
      }
    } catch (_) {}
    return null;
  }

  void _resolveMissingSongArtwork(Song song) {
    if (song.imageUrl.isNotEmpty) return;
    unawaited(() async {
      try {
        var art = _curatedCoverForTitle(song.title);
        if (art.isEmpty) {
          art = await _fetchItunesCoverForSong(song.title, song.artist) ?? '';
        }
        if (art.isNotEmpty && !_disposed) {
          if (song.imageUrl.isEmpty) {
            song.imageUrl = art;
            await LocalDatabase.instance.updateImportedSong(
              id: song.id,
              imageUrl: art,
            );
            notifyListeners();
          }
        }
      } catch (_) {}
    }());
  }

  void _backfillMissingSongArtworks() {
    final missing = _allSongs.where((s) => s.imageUrl.isEmpty).toList();
    if (missing.isEmpty) return;

    unawaited(() async {
      for (final song in missing) {
        if (_disposed) break;
        if (song.imageUrl.isNotEmpty) continue;
        var art = _curatedCoverForTitle(song.title);
        if (art.isEmpty) {
          art = await _fetchItunesCoverForSong(song.title, song.artist) ?? '';
        }
        if (art.isNotEmpty && !_disposed) {
          song.imageUrl = art;
          try {
            await LocalDatabase.instance.updateImportedSong(
              id: song.id,
              imageUrl: art,
            );
          } catch (_) {}
          notifyListeners();
        }
      }
    }());
  }

  MusicPlaylist? _playlistByTitle(
    String title, {
    bool excludeDownloadSnapshots = false,
  }) {
    final needle = _normalizeKey(title);
    if (needle.isEmpty) return null;
    for (final playlist in _playlists) {
      if (excludeDownloadSnapshots &&
          LocalDatabase.isDownloadSnapshotPlaylistId(playlist.id)) {
        continue;
      }
      if (_normalizeKey(playlist.title) == needle) return playlist;
    }
    return null;
  }

  static String _cleanSongTitle(String title) {
    return title
        .replaceAll(RegExp(r'\s*\([^)]*\)'), '')
        .replaceAll(RegExp(r'\s*\[[^\]]*\]'), '')
        .replaceAll(RegExp(r'\s*-\s*.*$'), '')
        .replaceAll(
          RegExp(r'\b(feat|ft|featuring)\b.*$', caseSensitive: false),
          '',
        )
        .trim();
  }

  Song? _findLocalMatch(SpotifyImportedTrack imported) {
    final titleKey = _normalizeKey(imported.title);
    final cleanTitleKey = _normalizeKey(_cleanSongTitle(imported.title));
    final artistKey = _normalizeKey(imported.artist);
    if ((titleKey.isEmpty && cleanTitleKey.isEmpty) || artistKey.isEmpty) {
      return null;
    }

    for (final song in _allSongs) {
      // Do not match bundled assets — imported music must not default to the assets folder.
      if (song.audioUrl.startsWith('assets/') ||
          song.audioUrl.startsWith('asset:/')) {
        continue;
      }
      // An app-resolved row that already has audio may hold a pre-fix wrong
      // recording, and reusing it skips enrichment. Let the import resolve its
      // own track with the original-artist matcher instead.
      if (song.hasAudio &&
          (_isDownloadableCatalogId(song.id) ||
              song.id.startsWith('preset-'))) {
        continue;
      }

      final songTitleKey = _normalizeKey(song.title);
      final songCleanTitleKey = _normalizeKey(_cleanSongTitle(song.title));
      final titleMatches =
          songTitleKey == titleKey ||
          (cleanTitleKey.isNotEmpty &&
              (songCleanTitleKey == cleanTitleKey ||
                  songTitleKey == cleanTitleKey ||
                  (cleanTitleKey.length >= 4 &&
                      (songTitleKey.contains(cleanTitleKey) ||
                          cleanTitleKey.contains(songCleanTitleKey)))));
      if (!titleMatches) continue;

      // "X (Tagalog Version)" and "X (English Version)" clean to the same
      // title, so the second one used to be merged into the first and dropped
      // from the playlist. Different versions are different songs.
      final importedTags = TrackEnrichmentService.versionTags(imported.title);
      final songTags = TrackEnrichmentService.versionTags(song.title);
      if (importedTags.length != songTags.length ||
          !importedTags.containsAll(songTags)) {
        continue;
      }

      final songArtist = _normalizeKey(song.artist);
      if (songArtist.isNotEmpty &&
          (songArtist == artistKey ||
              songArtist.contains(artistKey) ||
              artistKey.contains(songArtist))) {
        return song;
      }
    }

    for (final song in SampleMusicData.bundledTracks) {
      final songTitleKey = _normalizeKey(song.title);
      final songCleanTitleKey = _normalizeKey(_cleanSongTitle(song.title));
      final titleMatches =
          songTitleKey == titleKey ||
          (cleanTitleKey.isNotEmpty &&
              (songCleanTitleKey == cleanTitleKey ||
                  songTitleKey == cleanTitleKey ||
                  (cleanTitleKey.length >= 4 &&
                      (songTitleKey.contains(cleanTitleKey) ||
                          cleanTitleKey.contains(songCleanTitleKey)))));
      if (!titleMatches) continue;

      final songArtist = _normalizeKey(song.artist);
      if (songArtist.isNotEmpty &&
          (songArtist == artistKey ||
              songArtist.contains(artistKey) ||
              artistKey.contains(songArtist))) {
        return song;
      }
    }

    return null;
  }

  Song _songForImportedTrack(SpotifyImportedTrack imported) {
    final duration = imported.duration > Duration.zero
        ? imported.duration
        : const Duration(minutes: 3);

    var artwork = imported.artworkUrl.trim();
    if (artwork.isEmpty) {
      artwork = _curatedCoverForTitle(imported.title);
    }

    final song = Song(
      id: 'spotify-${imported.spotifyId}',
      title: imported.title,
      artist: imported.artist,
      album: imported.album,
      duration: duration,
      genre: 'Spotify',
      imageUrl: artwork,
      gradientColors: _gradientFor(
        '${imported.title}${imported.artist}',
      ).colors,
      plays: '',
      lyrics: const [],
      audioUrl:
          '', // Do NOT default to assets/audio! Stored dynamically in local audio cache.
      isPreview: false,
      isExplicit: imported.isExplicit,
    );
    _ensureOfflineLyrics(song);
    if (song.imageUrl.isEmpty) {
      _resolveMissingSongArtwork(song);
    }
    return song;
  }

  void _enrichImportedSongs(
    List<Song> songs, {
    bool fastImport = true,
    int maxConcurrency = 3,
  }) {
    final pending = songs.where((s) {
      if (_enrichingIds.contains(s.id)) return false;
      final isFallback = _offlineFallbackIds.contains(s.id);
      final isRadioTrack = s.id.startsWith('radio-') || s.id.startsWith('dm-');

      // Silent tracks and fallbacks retry under exponential backoff
      final needsAudio =
          (!s.hasAudio || s.isSilentPlaceholder || isFallback || s.isPreview) &&
          (fastImport || isRadioTrack || _shouldAttemptFullUpgrade(s.id));

      final hasSyncedLyrics = s.lyrics.any((l) => l.trim().startsWith('['));
      final needsLyrics =
          (s.lyrics.isEmpty ||
              Song.hasPlaceholderLyrics(s.lyrics) ||
              !hasSyncedLyrics) &&
          (fastImport || isRadioTrack || !_enrichedIds.contains(s.id));
      return needsAudio || needsLyrics;
    }).toList();

    if (pending.isEmpty) return;

    // Process with bounded concurrency (3 concurrent workers) so whole playlists
    // resolve in seconds on WiFi and mobile data without network choking.
    // Prioritizes currently active or first tracks first.
    // ignore: discarded_futures
    Future.microtask(() async {
      _importEnrichPasses++;
      try {
        final activeId = currentSong?.id;
        final ordered = List<Song>.from(pending);
        if (activeId != null) {
          final activeIdx = ordered.indexWhere((s) => s.id == activeId);
          if (activeIdx > 0) {
            final activeSong = ordered.removeAt(activeIdx);
            ordered.insert(0, activeSong);
          }
        }

        var nextIdx = 0;

        Future<void> worker() async {
          while (!_disposed) {
            final song = nextIdx < ordered.length ? ordered[nextIdx++] : null;
            if (song == null) break;
            // Clear the stale backoff timestamp so fast-locate never skips a
            // song, but KEEP the failure count: clearing it here reset every
            // row to "LOCATING" on each pass, so a track that kept failing
            // could never reach the NOT FOUND state.
            _fullUpgradeAttemptedAt.remove(song.id);
            _enrichingIds.add(song.id);
            _fullUpgradeAttemptedAt[song.id] = DateTime.now();
            try {
              await _enrichOneSong(song, fastImport: fastImport);
            } catch (_) {}
          }
        }

        final workers = List.generate(
          ordered.length < maxConcurrency ? ordered.length : maxConcurrency,
          (_) => worker(),
        );
        await Future.wait(workers);
      } finally {
        _importEnrichPasses--;
      }
    });
  }

  /// Background pass that keeps retrying full-track resolution for imported
  /// songs that are still silent. Strict mode never falls back to a 30s
  /// preview, so without this loop a failed resolve would leave the song
  /// muted until the next app restart or manual play/lyrics-sheet attempt.
  /// The exponential backoff in [_shouldAttemptFullUpgrade] keeps the loop
  /// cheap: a track that keeps failing is re-checked less often, capped at
  /// once every 5 minutes.
  Timer? _importRetryTimer;
  int _importEnrichPasses = 0;
  bool _backfillRunning = false;

  void _startImportRetryLoop() {
    _importRetryTimer?.cancel();
    _importRetryTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_disposed || _importEnrichPasses > 0) return;
      // Nothing to resolve while offline; the connectivity watcher re-runs
      // this the moment the network returns.
      if (!_cachedOnline) return;
      // Re-running while YouTube/Saavn is cooling down only re-triggers the
      // block the moment the cooldown expires, leaving every row on NOT FOUND.
      if (_enrichment.providersCoolingDown) return;
      // Tracks on an offline fallback or a 30s preview are included too:
      // before, only tracks with no audio at all were ever retried, so a
      // fallback/preview track never upgraded after connectivity returned.
      final stuck = _allSongs
          .where(
            (s) =>
                needsFullTrack(s) &&
                !_enrichingIds.contains(s.id) &&
                _shouldAttemptFullUpgrade(s.id),
          )
          .toList();
      if (stuck.isEmpty) return;
      _logDiag('import retry loop: ${stuck.length} silent/preview track(s)');
      _enrichImportedSongs(stuck, maxConcurrency: 2);
    });
  }

  // ---------------------------------------------------------------------
  // Connectivity watcher (Wi-Fi / mobile data / offline)
  // ---------------------------------------------------------------------

  Timer? _connectivityTimer;
  Timer? _outboxRetryTimer;
  bool _watchedOnline = true;

  /// app_settings key written by the "Download on mobile data" switch.
  static const String _downloadOnMobileKey = 'download_on_mobile_data';

  /// Playback always writes a temporary copy to the streaming cache.
  /// Explicit downloads remain in the separate permanent offline store.
  bool get autoCachePlayedSongs => true;

  /// Songs the player gave up on (no cache, no stream, no bundled asset).
  /// Drives the "can't play" message and Retry in the player bar.
  final Set<String> _unavailableIds = {};

  /// Remote tracks that failed two loads in a row and were abandoned. The
  /// block is persisted in `app_settings` because a background enrichment pass
  /// used to re-resolve the same broken googlevideo signature a few minutes
  /// later, flipping NOT FOUND back to FULL TRACK even though the stream still
  /// answered 403. Automatic retry is suppressed until the entry expires or
  /// the user asks for a manual retry.
  final Set<String> _abandonedRemoteIds = {};
  static const String _abandonedRemoteKeyPrefix = 'abandoned_remote_';
  static const Duration _abandonedRemoteTtl = Duration(hours: 6);
  late final Future<void> _abandonedRemoteLoaded = _loadPersistedRetryState();

  /// Songs that already used up their full-track attempts. Persisted (with the
  /// same TTL) so reopening the app does not show them as LOCATING again while
  /// the background pass works through its next round. A successful resolve,
  /// a new import, or a manual retry clears the marker.
  static const String _locatingFailedKeyPrefix = 'locating_failed_';

  /// True when repeated full-track lookups have failed for [songId]. The row
  /// keeps retrying in the background with backoff, but the UI should stop
  /// showing an endless spinner for a track that is not going to appear any
  /// time soon. Display-only: a later successful resolve clears the count and
  /// the row becomes playable.
  bool isLocatingExhausted(String songId) =>
      (_fullTrackAttemptCount[songId] ?? 0) >= 3;

  /// Test seam for the NOT FOUND threshold: records failed full-track
  /// lookups without running the network pipeline.
  @visibleForTesting
  void registerFullTrackFailureForTesting(String songId, {int times = 1}) {
    if (times <= 0) return;
    _fullTrackAttemptCount[songId] =
        (_fullTrackAttemptCount[songId] ?? 0) + times;
  }

  bool isUnavailable(String songId) => _unavailableIds.contains(songId);

  /// True on cellular without Wi-Fi/ethernet. Returns false when the platform
  /// can't tell (tests, desktop) so downloads are never blocked by mistake.
  Future<bool> _isOnMeteredConnection() async {
    try {
      final results = await Connectivity().checkConnectivity();
      final unmetered =
          results.contains(ConnectivityResult.wifi) ||
          results.contains(ConnectivityResult.ethernet);
      return results.contains(ConnectivityResult.mobile) && !unmetered;
    } catch (_) {
      return false;
    }
  }

  /// User-requested offline downloads are skipped on mobile data unless the
  /// user picked "Network and data" in Settings. That choice is authoritative:
  /// Data Saver only caps bitrate, it does not override it. Automatic playback
  /// caching deliberately does not use this gate because it must work for every
  /// played song.
  Future<bool> _mayDownloadNow() async {
    if (!await _isOnMeteredConnection()) return true;
    try {
      final v = await LocalDatabase.instance.getSetting(_downloadOnMobileKey);
      return v == 'true';
    } catch (_) {
      // Default "Network": never spend mobile data on a failed settings read.
      return false;
    }
  }

  /// The current song could not be played: stop pretending it is playing.
  void _markUnavailable(Song song) {
    if (_disposed || song.id != currentSong?.id) return;
    _unavailableIds.add(song.id);
    _cancelStallWatchdog();
    _playbackTimer?.cancel();
    _isPlaying = false;
    _logDiag('marked unavailable', song: song);
    notifyListeners();
  }

  /// Retry button in the player bar after "can't play".
  void retryCurrentSong() {
    final song = currentSong;
    if (song == null) return;
    resetEnrichmentBackoff(song.id);
    _playbackFailureCount.remove(song.id);
    _unavailableIds.remove(song.id);
    _clearSilentRetry();
    _isPlaying = true;
    _unmuteOnPlay();
    _lastPositionUpdate = DateTime.now();
    _startTimer();
    _playCurrentSongAudio();
    notifyListeners();
  }

  Future<void> _loadPersistedRetryState() async {
    try {
      final settings = await LocalDatabase.instance.getAllSettings();
      final now = DateTime.now();
      final expired = <String>[];
      for (final entry in settings.entries) {
        final isAbandoned = entry.key.startsWith(_abandonedRemoteKeyPrefix);
        final isExhausted = entry.key.startsWith(_locatingFailedKeyPrefix);
        if (!isAbandoned && !isExhausted) continue;
        final prefix = isAbandoned
            ? _abandonedRemoteKeyPrefix
            : _locatingFailedKeyPrefix;
        final songId = entry.key.substring(prefix.length);
        if (songId.isEmpty) continue;
        final stamp = int.tryParse(entry.value);
        final markedAt = stamp == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(stamp);
        if (markedAt != null &&
            now.difference(markedAt) < _abandonedRemoteTtl) {
          if (isAbandoned) {
            _abandonedRemoteIds.add(songId);
          } else {
            _fullTrackAttemptCount[songId] = 3;
          }
        } else {
          // Expired (or unreadable) marker: allow one fresh attempt.
          expired.add(entry.key);
        }
      }
      for (final key in expired) {
        unawaited(LocalDatabase.instance.removeSetting(key).catchError((_) {}));
      }
    } catch (_) {}
  }

  /// Durable "this remote stream is dead" marker. Background enrichment reads
  /// it so a URL that already failed twice cannot come back as FULL TRACK.
  Future<void> _abandonRemoteStream(String songId) async {
    if (songId.isEmpty) return;
    _abandonedRemoteIds.add(songId);
    try {
      await LocalDatabase.instance.saveSetting(
        '$_abandonedRemoteKeyPrefix$songId',
        DateTime.now().millisecondsSinceEpoch.toString(),
      );
    } catch (_) {}
  }

  void _clearAbandonedRemoteStream(String songId) {
    if (!_abandonedRemoteIds.remove(songId)) return;
    unawaited(
      LocalDatabase.instance
          .removeSetting('$_abandonedRemoteKeyPrefix$songId')
          .catchError((_) {}),
    );
  }

  /// Remember that [songId] already showed NOT FOUND so a restart does not
  /// flash LOCATING until the retry loop catches up.
  void _markLocatingExhausted(String songId) {
    if ((_fullTrackAttemptCount[songId] ?? 0) < 3) return;
    unawaited(
      LocalDatabase.instance
          .saveSetting(
            '$_locatingFailedKeyPrefix$songId',
            DateTime.now().millisecondsSinceEpoch.toString(),
          )
          .catchError((_) {}),
    );
  }

  void _clearLocatingExhausted(String songId) {
    unawaited(
      LocalDatabase.instance
          .removeSetting('$_locatingFailedKeyPrefix$songId')
          .catchError((_) {}),
    );
  }

  /// True when automatic enrichment should stay away from [songId] because its
  /// remote stream already failed twice.
  @visibleForTesting
  Future<bool> isAutoRetryBlockedForTesting(String songId) async {
    await _abandonedRemoteLoaded;
    return _abandonedRemoteIds.contains(songId);
  }

  /// Test seam mirroring the persistence done when playback gives up.
  @visibleForTesting
  Future<void> abandonRemoteStreamForTesting(String songId) =>
      _abandonRemoteStream(songId);

  /// Test seam: waits for persisted retry state, then reports the badge state.
  @visibleForTesting
  Future<bool> isLocatingExhaustedAfterLoadForTesting(String songId) async {
    await _abandonedRemoteLoaded;
    return isLocatingExhausted(songId);
  }

  /// Test seam for the playback recovery path. A quarantined track must return
  /// without attaching a freshly resolved remote signature.
  @visibleForTesting
  Future<void> recoverAudioForTesting(Song song) =>
      _ensureRecoverableAudio(song);

  /// Polls reachability every 10s and reacts to changes. There is no
  /// platform connectivity callback in this app, so without this the
  /// controller only noticed the network had returned when the user pressed
  /// play or the 30s retry loop happened to run.
  void _startConnectivityWatcher() {
    _connectivityTimer?.cancel();
    _outboxRetryTimer?.cancel();
    _connectivityTimer = Timer.periodic(const Duration(seconds: 10), (_) async {
      if (_disposed) return;
      bool online;
      try {
        online = await _isDeviceOnline();
      } catch (_) {
        return;
      }
      // Back on Wi-Fi after mobile data: playback-triggered caching will retry
      // naturally on the next play. Do not bulk-download the whole library.
      if (_disposed || online == _watchedOnline) return;
      _watchedOnline = online;
      _logDiag('connectivity changed: online=$online');
      if (online) {
        _onBackOnline();
      }
      notifyListeners();
    });
  }

  /// Network came back: forget the failure backoff (it was caused by being
  /// offline, not by the tracks) and upgrade every silent, fallback or
  /// preview imported track, current song first.
  void _onBackOnline() {
    // Retry cloud writes that failed while offline (no-op without a session).
    _drainOutboxWithRetry();
    _fullUpgradeAttemptedAt.clear();
    _lyricsLookupAttemptedAt.clear();
    _lyricsLookupFailureCount.clear();
    // Keep _fullTrackAttemptCount: it is only incremented for attempts made
    // while online, and clearing it here made every NOT FOUND row flash back to
    // LOCATING after a Wi-Fi/mobile-data flap. The backoff timestamps above are
    // what actually gate retries, so those rows are retried immediately.
    _ytRefreshAttemptedIds.clear();
    _unavailableIds.clear();
    final pending = _allSongs
        .where(
          (s) =>
              (needsFullTrack(s) ||
                  _offlineFallbackIds.contains(s.id) ||
                  (s.lyrics.isEmpty && !_enrichedIds.contains(s.id))) &&
              !_enrichingIds.contains(s.id),
        )
        .toList();
    if (pending.isNotEmpty) {
      _enrichImportedSongs(pending, maxConcurrency: 2);
    }
    // A song that never got a source while offline should start now.
    if (_isPlaying && !_audioPlayerHasSource && !_isPlayingAudioInProgress) {
      _playCurrentSongAudio();
    }
  }

  void _drainOutboxWithRetry() {
    final epoch = AuthService.instance.sessionEpoch;
    unawaited(
      LocalDatabase.instance.drainSyncOutbox().then((nextDelayMs) {
        if (_disposed ||
            nextDelayMs == null ||
            AuthService.instance.sessionEpoch != epoch) {
          return;
        }
        _outboxRetryTimer?.cancel();
        _outboxRetryTimer = Timer(Duration(milliseconds: nextDelayMs), () {
          if (_disposed || AuthService.instance.sessionEpoch != epoch) return;
          _drainOutboxWithRetry();
        });
      }).catchError((Object _) {}),
    );
  }

  /// Lets the lyrics sheet's Retry button bypass the per-song backoff.
  void resetEnrichmentBackoff(String songId) {
    _fullUpgradeAttemptedAt.remove(songId);
    _fullTrackAttemptCount.remove(songId);
    _lyricsLookupAttemptedAt.remove(songId);
    _lyricsLookupFailureCount.remove(songId);
    _clearLocatingExhausted(songId);
    // A manual retry is the escape hatch from the durable dead-stream marker:
    // the user may know the track changed or want to try another source.
    _clearAbandonedRemoteStream(songId);
  }

  bool _shouldAttemptFullUpgrade(String songId) {
    final last = _fullUpgradeAttemptedAt[songId];
    if (last == null) return true;
    return DateTime.now().difference(last) >= _fullUpgradeBackoff(songId);
  }

  /// Retry spacing for a track's full-length resolve: 15s, then 30s, 60s,
  /// 120s and 240s, capped at 5 minutes. Consecutive failures slow a stuck
  /// preview down instead of locking it out, and the count is per-session so
  /// the next app start always begins at the eager 15s interval again.
  Duration _fullUpgradeBackoff(String songId) {
    final failures = (_fullTrackAttemptCount[songId] ?? 0) - 1;
    if (failures <= 0) return _fullUpgradeCooldown;
    var seconds = 15;
    for (var i = 0; i < failures && seconds < 300; i++) {
      seconds *= 2;
    }
    return Duration(seconds: seconds > 300 ? 300 : seconds);
  }

  bool _shouldAttemptLyricsLookup(String songId) {
    final last = _lyricsLookupAttemptedAt[songId];
    if (last == null) return true;
    return DateTime.now().difference(last) >= _lyricsLookupBackoff(songId);
  }

  /// Same 15s -> 5min exponential spacing as the full-audio upgrade backoff.
  Duration _lyricsLookupBackoff(String songId) {
    final failures = (_lyricsLookupFailureCount[songId] ?? 0) - 1;
    if (failures <= 0) return _lyricsLookupCooldown;
    var seconds = 15;
    for (var i = 0; i < failures && seconds < 300; i++) {
      seconds *= 2;
    }
    return Duration(seconds: seconds > 300 ? 300 : seconds);
  }

  @visibleForTesting
  bool shouldAttemptLyricsLookupForTesting(String songId) =>
      _shouldAttemptLyricsLookup(songId);

  @visibleForTesting
  void recordLyricsLookupFailureForTesting(String songId) {
    _lyricsLookupAttemptedAt[songId] = DateTime.now();
    _lyricsLookupFailureCount[songId] =
        (_lyricsLookupFailureCount[songId] ?? 0) + 1;
    _enforceSessionCaps();
  }

  /// Decode a stored lyrics JSON blob the same way the playlist loader
  /// does, so the backfill never overwrites kept lyrics with blanks.
  static List<String> _decodeDbLyrics(String? raw) {
    if (raw == null || raw.isEmpty) return <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).toList();
      }
    } catch (_) {
      return raw.split('\n');
    }
    return <String>[];
  }

  /// One-by-one backfill across EVERY account: resolves each silent or
  /// preview-only imported track (artist playlists, radios, all users)
  /// through the normal Spotify/YouTube/iTunes-web chain and saves the
  /// result permanently, oldest playlists first. Sequential with small
  /// gaps and online-gated so it never hammers the network; each launch
  /// resumes where the last one stopped.
  Future<void> _backfillSilentTracks() async {
    if (_backfillRunning || _disposed) return;
    _backfillRunning = true;
    try {
      if (!await _isDeviceOnline()) return;
      // Never spend a provider lookup on a row whose remote stream already
      // failed twice. The marker is durable, so a cold start must respect it
      // before the first pass touches the row.
      await _abandonedRemoteLoaded;
      final rows = await LocalDatabase.instance.getUnresolvedImportedSongs();
      if (rows.isEmpty || _disposed) return;
      debugPrint(
        '[MusicPlayerController] Backfill: ${rows.length} unresolved track(s)',
      );
      final resolvedIds = <String>{};
      for (final row in rows) {
        if (_disposed) return;
        final id = row['id']?.toString() ?? '';
        if (id.isEmpty ||
            _abandonedRemoteIds.contains(id) ||
            !_isBackfillableId(id) ||
            resolvedIds.contains(id) ||
            _pendingEnrichment.containsKey(id) ||
            _pendingEnrichment.containsKey('$id:preview') ||
            _enrichingIds.contains(id)) {
          continue;
        }
        Song? mem;
        try {
          mem = _allSongs.firstWhere((s) => s.id == id);
        } catch (_) {}
        if (mem != null && mem.hasAudio && !mem.isPreview) continue;
        if (!await _isDeviceOnline()) return;
        final song =
            mem ??
            Song(
              id: id,
              title: row['title']?.toString() ?? '',
              artist: row['artist']?.toString() ?? '',
              album: row['album']?.toString() ?? '',
              duration: Duration(
                milliseconds: (row['duration_ms'] as int?) ?? 180000,
              ),
              genre: 'Spotify',
              imageUrl: '',
              gradientColors: const [],
              plays: '',
              lyrics: _decodeDbLyrics(row['lyrics']?.toString()),
              audioUrl: row['audio_url']?.toString() ?? '',
              isPreview: ((row['is_preview'] as int?) ?? 0) == 1,
              isYouTubeAudio: ((row['is_youtube_audio'] as int?) ?? 0) == 1,
              youtubeVideoId: row['youtube_video_id']?.toString() ?? '',
              isExplicit: ((row['is_explicit'] as int?) ?? 0) == 1
                  ? true
                  : null,
            );
        if (song.title.isEmpty) continue;
        try {
          // Full track first, 30s preview as last resort — the shared
          // recovery persists the result and unmutes silent tracks.
          await _ensureRecoverableAudio(song);
          if (song.hasAudio) {
            debugPrint(
              '[MusicPlayerController] Backfill resolved: ${song.title}',
            );
            resolvedIds.add(id);
            _locatingStatusVersion++;
            notifyListeners();
          }
          // Album-mates found along the way resolve sibling rows in place.
          await _attachSiblings(resolvedIds, rows, song.artist);
        } catch (_) {
          // Next track.
        }
        await Future.delayed(const Duration(milliseconds: 500));
      }
      debugPrint('[MusicPlayerController] Backfill pass finished');
    } finally {
      _backfillRunning = false;
    }
  }

  /// Attaches album-mate audio discovered while resolving another track:
  /// any still-unresolved row with the same artist and a matching title +
  /// duration window gets its sibling file saved permanently.
  Future<void> _attachSiblings(
    Set<String> resolvedIds,
    List<Map<String, Object?>> rows,
    String artist,
  ) async {
    final urls = _enrichment.lastSiblingUrls;
    if (urls.isEmpty || _disposed) return;
    final seconds = _enrichment.lastSiblingSeconds;
    final wantArtist = TrackEnrichmentService.normalizeKey(artist);
    for (final row in rows) {
      if (_disposed) return;
      final id = row['id']?.toString() ?? '';
      if (id.isEmpty ||
          _abandonedRemoteIds.contains(id) ||
          !_isBackfillableId(id) ||
          resolvedIds.contains(id)) {
        continue;
      }
      final key = TrackEnrichmentService.normalizeKey(
        row['title']?.toString() ?? '',
      );
      final url = urls[key];
      if (key.isEmpty || url == null || url.isEmpty) continue;
      final rowArtist = TrackEnrichmentService.normalizeKey(
        row['artist']?.toString() ?? '',
      );
      if (rowArtist.isEmpty ||
          !(rowArtist == wantArtist ||
              rowArtist.contains(wantArtist) ||
              wantArtist.contains(rowArtist))) {
        continue;
      }
      final s = seconds[key] ?? -1;
      final rowMs = (row['duration_ms'] as int?) ?? 0;
      if (s > 0 && rowMs > 60000) {
        final rowSecs = rowMs ~/ 1000;
        if (rowSecs < (s * 75) ~/ 100 || rowSecs > (s * 160) ~/ 100) {
          continue;
        }
      }
      Song? mem;
      try {
        mem = _allSongs.firstWhere((s) => s.id == id);
      } catch (_) {}
      if (mem != null && mem.hasAudio && !mem.isPreview) {
        resolvedIds.add(id);
        continue;
      }
      if (mem != null) {
        final changed = _applyEnrichment(
          mem,
          TrackEnrichment(
            previewUrl: url,
            previewDuration: s > 0 ? Duration(seconds: s) : null,
            isFullTrack: true,
          ),
        );
        if (changed) notifyListeners();
      } else {
        try {
          await LocalDatabase.instance.updateImportedSong(
            id: id,
            audioUrl: url,
            isPreview: false,
            isYouTubeAudio: false,
            durationMs: s > 0 ? s * 1000 : (rowMs > 0 ? rowMs : null),
          );
        } catch (_) {}
      }
      resolvedIds.add(id);
      debugPrint(
        '[MusicPlayerController] Backfill sibling resolved: ${row['title']}',
      );
    }
  }

  /// Pin: once a track is full, it stays full. Re-links the cached full
  /// download on startup so resolved tracks never flip back to LOCATING
  /// after a restart (expiring stream URLs are intentionally not stored,
  /// but the permanent offline file is). Only full downloads qualify —
  /// preview clips are left alone so they can still upgrade.
  /// Returns how many tracks were pinned.
  Future<int> _relinkCachedAudio() async {
    var pinned = 0;
    try {
      try {
        final dirs = await _offlineCandidateDirs();
        for (final dir in dirs) {
          if (!await dir.exists()) continue;
          final list = await dir.list().toList();
          for (final f in list) {
            if (f is File) {
              final name = p.basename(f.path);
              final ext = p.extension(name).toLowerCase();
              if (!_audioExtensions.contains(ext)) continue;
              final length = await f.length();
              if (length < _minimumAudioFileBytes) continue;
              final songId = p.basenameWithoutExtension(name);
              // Large files are trustworthy by size alone; smaller ones must
              // be confirmed by the database so short full tracks survive a
              // restart while 30s previews stay out of the downloaded set.
              if (_isPersistentDownloadPath(f.path) &&
                  (length >= _previewFileSizeThreshold ||
                      await _isCompleteOfflineFile(songId, f))) {
                _downloadedSongIds.add(songId);
              }
            }
          }
        }
      } catch (_) {}

      for (final s in _allSongs.where(
        (s) =>
            _isDownloadableCatalogId(s.id) &&
            (!s.hasAudio ||
                s.isPreview ||
                !s.audioUrl.contains('offline_audio')),
      )) {
        if (_disposed) break;
        try {
          final cached = await _findCachedAudioFile(s.id);
          if (cached != null &&
              _isPersistentDownloadPath(cached.path) &&
              await cached.exists() &&
              await _isCompleteOfflineFile(s.id, cached)) {
            _downloadedSongIds.add(s.id);
            final wasPreview = s.isPreview;
            s.audioUrl = cached.path;
            s.isPreview = false;
            s.isYouTubeAudio = false;
            _syncSongPathToQueueAndDb(s);
            if (wasPreview) {
              unawaited(
                LocalDatabase.instance
                    .updateImportedSong(
                      id: s.id,
                      audioUrl: cached.path,
                      isPreview: false,
                      isYouTubeAudio: false,
                      durationMs: s.duration.inMilliseconds,
                    )
                    .catchError((_) {}),
              );
            }
            pinned++;
          }
        } catch (_) {}
      }
    } catch (_) {}
    return pinned;
  }

  /// Pull-to-refresh entry point: (re)starts the one-by-one full-track
  /// backfill. Safe to call anytime; no-ops while a pass is running.
  void kickBackfill() {
    // ignore: discarded_futures
    _backfillSilentTracks();
  }

  /// In-flight enrichment passes keyed by song id, so the playback path and
  /// the audio-source resolver share one lookup instead of each paying for
  /// their own (previously a 12s await plus a separate 15s await).
  final Map<String, Future<void>> _pendingEnrichment = {};

  /// Starts enrichment for [song] once and returns the shared in-flight
  /// future. Callers may await it (with a bounded timeout) when they genuinely
  /// need audio, or ignore it to stay fully non-blocking. Preview fallbacks
  /// run in their own slot so a slow in-flight full pass never starves them
  /// (the attach rules keep the two passes safe: preview only attaches
  /// while silent, full always upgrades a preview).
  Future<void> _ensureEnrichment(
    Song song, {
    bool previewFallbackOnly = false,
    bool fastImport = false,
    int? preferredBitrateKbps,
  }) {
    if (_disposed) return Future<void>.value();
    // Dead-stream marker: skip the whole provider chain. This keeps a row that
    // already settled on NOT FOUND from flickering back to LOCATING when a
    // background pass (connectivity recovery, queue preload) runs.
    if (_abandonedRemoteIds.contains(song.id)) {
      _fullTrackAttemptCount[song.id] = 3;
      return Future<void>.value();
    }
    final key = previewFallbackOnly ? '${song.id}:preview' : song.id;
    final existing = _pendingEnrichment[key];
    if (existing != null) return existing;
    _fullUpgradeAttemptedAt[song.id] = DateTime.now();
    // _enrichOneSong only clears this flag in its `finally`, so the caller has
    // to raise it. Without it isEnriching() reports false mid-pass and the
    // lyrics sheet stops waiting and flashes "not available" too early.
    _enrichingIds.add(song.id);
    final future = _enrichOneSong(
      song,
      previewFallbackOnly: previewFallbackOnly,
      fastImport: fastImport,
      preferredBitrateKbps: preferredBitrateKbps,
    ).whenComplete(() => _pendingEnrichment.remove(key));
    _pendingEnrichment[key] = future;
    return future;
  }

  /// Playback-failure recovery for a track's audio source.
  Future<void> _ensureRecoverableAudio(
    Song song, {
    String? failedUrl,
    String? failedVideoId,
  }) async {
    // The direct YouTube lookup below bypasses the provider chain, so it also
    // bypassed the dead-stream gate. That is how a quarantined row (Kaba) kept
    // coming back as FULL TRACK on every launch: the startup backfill called
    // _ensureEnrichment (blocked), then resolved song.youtubeVideoId anyway and
    // attached a fresh googlevideo signature that answered 403 again.
    await _abandonedRemoteLoaded;
    if (_abandonedRemoteIds.contains(song.id)) {
      _fullTrackAttemptCount[song.id] = 3;
      _markLocatingExhausted(song.id);
      return;
    }
    final isImported = _isDownloadableCatalogId(song.id);
    if (!isImported) {
      // Local/bundled tracks have no full-track catalog to search.
      try {
        await _ensureEnrichment(
          song,
          previewFallbackOnly: true,
        ).timeout(const Duration(seconds: 8));
      } catch (_) {}
      return;
    }

    final fullPass = _ensureEnrichment(song, fastImport: true);
    try {
      await fullPass.timeout(const Duration(seconds: 12));
    } catch (_) {
      try {
        await fullPass.timeout(const Duration(seconds: 8));
      } catch (_) {}
    }
    if (_disposed) return;
    final isFailedUrl =
        failedUrl != null && failedUrl.isNotEmpty && song.audioUrl == failedUrl;
    final isGvExpired =
        song.audioUrl.contains('googlevideo.com') &&
        _isGoogleVideoExpired(song.audioUrl);
    if (song.hasAudio &&
        !song.isPreview &&
        !isGvExpired &&
        !(song.audioUrl.toLowerCase().contains('.m3u8') &&
            !SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) &&
        !isFailedUrl) {
      return;
    }
    // DO NOT downgrade to 30s preview clip from iTunes/Deezer!
    // Try one more clean full track resolution with direct YouTube stream lookup ONLY
    // if videoId is known and is NOT the failed video ID that triggered recovery!
    if (song.youtubeVideoId.isNotEmpty &&
        song.youtubeVideoId != failedVideoId) {
      try {
        final ytStream = await _enrichment.fetchYouTubeStreamById(
          song.youtubeVideoId,
          preferredBitrateKbps: effectiveStreamingQualityKbps,
          title: song.title,
          artist: song.artist,
          duration: song.duration,
        );
        if (ytStream.hasAudio && ytStream.previewUrl != failedUrl) {
          _applyEnrichment(song, ytStream);
          notifyListeners();
          return;
        }
      } catch (_) {}
    }
  }

  /// Records a failed audio-source load for [song]. Returns true when
  /// automatic recovery should stop instead of re-resolving a stream that
  /// keeps failing.
  bool _registerPlaybackFailure(Song song) {
    final failures = (_playbackFailureCount[song.id] ?? 0) + 1;
    _playbackFailureCount[song.id] = failures;
    _enforceSessionCaps();
    return failures >= _maxPlaybackLoadFailures;
  }

  /// Stops automatic recovery for a track that keeps failing: the row is
  /// marked unavailable and playback advances instead of spinning on the same
  /// broken URL forever.
  void _abandonPlayback(Song song) {
    _logDiag(
      'recovery: giving up after ${_playbackFailureCount[song.id] ?? 0} failed loads',
      song: song,
    );
    _unavailableIds.add(song.id);
    // Two failed loads after a stream refresh mean this remote URL is not a
    // usable full track. Drop it so the row stops advertising FULL TRACK (and
    // stops offering a download that is guaranteed to fail). Background
    // enrichment can still resolve a new stream later.
    //
    // The first failure already clears song.audioUrl before re-resolving, so an
    // empty URL here still means "this was a remote stream": local files and
    // bundled assets are never cleared on that path.
    final isLocalFile =
        song.audioUrl.isNotEmpty &&
        !song.audioUrl.startsWith('http://') &&
        !song.audioUrl.startsWith('https://') &&
        !song.audioUrl.startsWith('assets/') &&
        !song.audioUrl.startsWith('asset:/');
    // A track that never had any source at all must stay eligible for
    // background locating; only a stream that was actually attempted and
    // failed earns the dead-stream marker. The refresh marker survives the
    // first failure's URL clearing, so an empty URL here still identifies a
    // previously remote track.
    final wasRemoteStream =
        !isLocalFile &&
        (song.audioUrl.isNotEmpty ||
            _ytRefreshAttemptedIds.contains(song.id) ||
            song.isYouTubeAudio);
    if (!isLocalFile) {
      song.audioUrl = '';
      song.isYouTubeAudio = false;
      song.isPreview = false;
      _fullTrackAttemptCount[song.id] = 3;
      _markLocatingExhausted(song.id);
      _syncSongPathToQueueAndDb(song);
    }
    if (wasRemoteStream) {
      unawaited(_abandonRemoteStream(song.id));
    }
    // A recovery that started while this song was current can finish after the
    // queue moved on. It must only update its own row, never tear down the
    // track that is actually playing now.
    if (song.id != currentSong?.id || !_isPlaying) {
      notifyListeners();
      return;
    }
    _audioPlayerHasSource = false;
    _loadedSongId = null;
    _pendingHotSwapReload = false;
    _pendingHotSwapResumePosition = Duration.zero;
    _playbackTimer?.cancel();
    _cancelStallWatchdog();
    if (_queue.length > 1) {
      next();
    } else {
      _isPlaying = false;
      notifyListeners();
    }
  }

  static bool _isImportedCatalogId(String id) {
    return id.startsWith('spotify-') || id.startsWith('itunes-');
  }

  /// Catalog ids the background backfill may resolve. Imported playlists mix
  /// `spotify-*` rows with shared `radio-*`/`artist-*`/`dyn-*` rows, and a row
  /// the user can see must not stay on LOCATING just because YouTube is
  /// bot-checking. This is the same set the download pipeline can resolve.
  static bool _isBackfillableId(String id) => _isDownloadableCatalogId(id);

  static bool _isDownloadableCatalogId(String id) {
    return id.startsWith('spotify-') ||
        id.startsWith('itunes-') ||
        id.startsWith('radio-') ||
        id.startsWith('artist-') ||
        id.startsWith('dyn-') ||
        id.startsWith('discovery-') ||
        id.startsWith('dm-') ||
        id.startsWith('recent-');
  }

  /// Explore radio/discovery tracks resolve strictly via YouTube. Local and
  /// bundled tracks keep their own audio and never reach this path.
  ///
  /// Spotify/iTunes imports deliberately return false: YouTube is still tried
  /// first (prioritizeYouTube), but when YouTube cannot serve a stream the
  /// import must fall back to the full-track chain (JioSaavn, SoundCloud,
  /// web/Archive.org) instead of staying on LOCATING forever. Strict mode
  /// applies to every import automatically, not to one playlist.
  ///
  /// `radio-dyn-*` rows are shared dynamic-radio songs that also get merged
  /// into imported playlists. They must not be strict, otherwise a YouTube
  /// bot-check leaves the user's own playlist stuck on LOCATING even though
  /// the same track resolves from SoundCloud.
  ///
  /// `radio-flowg-*` is the same case for the Flow G station: those rows are
  /// seeded once and shared by the radio playlists and the user's imports, so
  /// they follow the same flexible policy.
  static bool _requiresStrictYouTube(Song song) {
    if (song.id.startsWith('discovery-')) return true;
    if (song.id.startsWith('radio-dyn-') ||
        song.id.startsWith('radio-flowg-')) {
      return false;
    }
    return song.id.startsWith('radio-');
  }

  /// Test seam for the strict-YouTube catalog policy above.
  @visibleForTesting
  static bool requiresStrictYouTubeForTesting(Song song) =>
      _requiresStrictYouTube(song);

  Future<void> _enrichOneSong(
    Song song, {
    bool previewFallbackOnly = false,
    bool fastImport = false,
    int? preferredBitrateKbps,
  }) async {
    // Playback resolution honours the Streaming Quality setting; downloads pass
    // Download Quality explicitly when they need to resolve a fresh stream.
    final qualityKbps = preferredBitrateKbps ?? effectiveStreamingQualityKbps;
    // Every full-track provider below is a network call. Probing first keeps
    // the LOCATING -> NOT FOUND counter honest (three offline launches must
    // not exhaust a row that simply had no connection) and lets the provider
    // chain be skipped entirely. Cached files and the DB are still consulted.
    final online = await _isDeviceOnline();
    var countedAttempt = false;
    var countBefore = 0;
    if (!previewFallbackOnly && online) {
      final isStuck =
          !song.hasAudio ||
          song.isPreview ||
          (song.audioUrl.contains('googlevideo.com') &&
              _isGoogleVideoExpired(song.audioUrl)) ||
          _offlineFallbackIds.contains(song.id);
      // A provider rate-limit (429 / YouTube bot check) says nothing about
      // the track: counting it flipped whole libraries to NOT FOUND.
      if (isStuck && !_enrichment.providersCoolingDown) {
        countBefore = _fullTrackAttemptCount[song.id] ?? 0;
        final wasExhausted = countBefore >= 3;
        _fullTrackAttemptCount[song.id] = countBefore + 1;
        countedAttempt = true;
        if (!wasExhausted) _markLocatingExhausted(song.id);
      }
    }
    song.isEnrichingLyrics = true;
    final enrichStart = DateTime.now();
    try {
      // A local path that no longer exists (e.g. cleared downloads folder) is
      // silent audio, not a playable source: clear it so enrichment attaches
      // a real stream/cache file instead of keeping the dead path.
      if (song.audioUrl.isNotEmpty &&
          _isLocalAudioPath(song.audioUrl) &&
          !File(song.audioUrl).existsSync()) {
        song.audioUrl = '';
        song.isPreview = false;
      }
      // Validate a known YouTube source before trusting cached audio: an old
      // non-original match (live/slowed/cover) may still sit in the cache, and
      // cache-first playback kept replaying it even after matching improved.
      final savedDbRead = await _readImportedSongForEnrichment(song.id);
      final savedDbSong = savedDbRead.row;
      final savedDbGeneration = savedDbRead.generation;
      var rejectedYouTubeId = false;
      if (online) {
        final dbYtId = (savedDbSong?['youtube_video_id'] as String? ?? '')
            .trim();
        final storedYtId = song.youtubeVideoId.isNotEmpty
            ? song.youtubeVideoId
            : dbYtId;
        if (storedYtId.isNotEmpty) {
          try {
            final ytEnrichment = await _enrichment
                .fetchYouTubeStreamById(
                  storedYtId,
                  preferredBitrateKbps: qualityKbps,
                  title: song.title,
                  artist: song.artist,
                  duration: song.duration,
                )
                .timeout(const Duration(seconds: 8));
            if (ytEnrichment.hasAudio) {
              // Cleanup started while the lookup was running: the stored id
              // may be pre-cleanup state. Drop the result and resolve fresh.
              if (_originalRefilterV8Generation == savedDbGeneration) {
                final changed = _applyEnrichment(song, ytEnrichment);
                song.isEnrichingLyrics = false;
                if (changed) notifyListeners();
                return;
              }
            } else {
              rejectedYouTubeId = true;
              // Only a resolved-but-wrong video is discarded. A failed lookup
              // (bot check, 403, timeout) used to purge the stored URL and the
              // downloaded file, wiping every download source in the library.
              if (ytEnrichment.rejectedSource &&
                  _originalRefilterV8Generation == savedDbGeneration) {
                await _purgeCachedAudioForSong(song, clearYouTubeId: true);
              }
            }
          } catch (_) {}
        }
      }

      // Fast check: if a valid offline full-track audio file already exists on device,
      // attach it immediately with 0ms network latency.
      final cached = await _findCachedAudioFile(song.id);
      if (cached != null && cached.existsSync()) {
        if (await _isCompleteOfflineFile(song.id, cached)) {
          if (_isPersistentDownloadPath(cached.path)) {
            _downloadedSongIds.add(song.id);
          }
          final changed = _applyEnrichment(
            song,
            TrackEnrichment(previewUrl: cached.path, isFullTrack: true),
          );
          song.isEnrichingLyrics = false;
          if (changed) notifyListeners();
          return;
        } else {
          // Purge 30s previews and truncated files so the full track can
          // resolve from the network.
          try {
            cached.deleteSync();
          } catch (_) {}
          _invalidateOfflineLookup(song.id);
        }
      }

      // A stream that already failed twice must not be resolved again by a
      // background pass: re-resolving used to bring back the same 403
      // googlevideo signature minutes after the row settled on NOT FOUND.
      // Manual retry (and the TTL) clears this marker.
      await _abandonedRemoteLoaded;
      if (_abandonedRemoteIds.contains(song.id)) {
        _fullTrackAttemptCount[song.id] = 3;
        song.isEnrichingLyrics = false;
        _locatingStatusVersion++;
        notifyListeners();
        return;
      }

      // Check if this song was already located as a full track in the local
      // database. Re-read after the awaits above (and wait for any in-flight
      // v8 cleanup) so audio observed before cleanup cannot be restored.
      final dbRead = await _readImportedSongForEnrichment(song.id);
      final dbRow = dbRead.row;
      if (dbRow != null && dbRead.generation == _originalRefilterV8Generation) {
        final dbAudio = (dbRow['audio_url'] as String? ?? '').trim();
        final dbPreview = (dbRow['is_preview'] as int? ?? 0) == 1;
        if (!dbPreview &&
            dbAudio.isNotEmpty &&
            !(rejectedYouTubeId && online) &&
            (!_isLocalAudioPath(dbAudio) || File(dbAudio).existsSync()) &&
            !_unavailableIds.contains(song.id) &&
            !_isGoogleVideoExpired(dbAudio) &&
            !dbAudio.contains('apple.com') &&
            !dbAudio.contains('itunes') &&
            !dbAudio.contains('deezer') &&
            !dbAudio.contains('dzcdn.net')) {
          // The DB stores lyrics as a JSON string; getImportedSong returns the
          // raw row. Casting that string to List<dynamic> threw before the
          // fast path could run, aborting enrichment for every song that had
          // saved lyrics.
          final rawLyrics = dbRow['lyrics'];
          final dbLyrics = rawLyrics is List
              ? rawLyrics.map((e) => e.toString()).toList()
              : _decodeDbLyrics(rawLyrics is String ? rawLyrics : null);
          final changed = _applyEnrichment(
            song,
            TrackEnrichment(
              previewUrl: dbAudio,
              isFullTrack: true,
              lyrics: dbLyrics,
            ),
          );
          song.isEnrichingLyrics = false;
          if (changed) notifyListeners();
          return;
        }
      }

      // Imports try YouTube first, then fall back to the other full-track
      // sources (JioSaavn → SoundCloud → web/Archive) so a YouTube outage or
      // region block never leaves an imported playlist stuck on LOCATING.
      // Explore radio/discovery stays strictly YouTube via youtubeOnly.
      if (!online) {
        // Cache and DB were checked above; nothing else can succeed without a
        // connection, so stop before the multi-provider network chain.
        song.isEnrichingLyrics = false;
        _locatingStatusVersion++;
        notifyListeners();
        return;
      }
      final enrichment = await _enrichment.enrichTrack(
        title: song.title,
        artist: song.artist,
        album: song.album,
        duration: song.duration,
        previewFallbackOnly: false,
        allowPreviewFallback: false,
        prioritizeYouTube: true,
        fastImport: fastImport,
        youtubeOnly: _requiresStrictYouTube(song),
        preferredBitrateKbps: qualityKbps,
      );
      _logDiag(
        'enrichment done in ${DateTime.now().difference(enrichStart).inMilliseconds}ms '
        'hasAudio=${enrichment.hasAudio} fullTrack=${enrichment.isFullTrack} '
        'host=${_hostOf(enrichment.previewUrl)} previewOnly=$previewFallbackOnly',
        song: song,
      );
      if (enrichment.hasAudio || enrichment.hasLyrics) {
        _enrichedIds.add(song.id);
        _enforceSessionCaps();
      }
      _applyEnrichment(song, enrichment);
      // This attempt itself hit the rate-limit (e.g. YouTube bot check):
      // undo its failure count so the row stays LOCATING and retries later.
      if (countedAttempt &&
          !enrichment.hasAudio &&
          _enrichment.providersCoolingDown) {
        _fullTrackAttemptCount[song.id] = countBefore;
        if (countBefore < 3) _clearLocatingExhausted(song.id);
      }
      song.isEnrichingLyrics = false;
      // Bump even when nothing resolved: the attempt count drives the
      // LOCATING -> NOT FOUND badge, which otherwise never refreshed.
      _locatingStatusVersion++;
      notifyListeners();
    } catch (e) {
      _logDiag(
        'enrichment FAILED after ${DateTime.now().difference(enrichStart).inMilliseconds}ms: $e',
        song: song,
      );
      song.isEnrichingLyrics = false;
    } finally {
      _enrichingIds.remove(song.id);
    }
  }

  /// SoundCloud and YouTube serve many full-length tracks only as fragmented-MP4
  /// HLS. Their playlist URL expires and cannot be played or stored directly;
  /// downloading the init segment plus media segments produces one normal
  /// `.m4a` file, so the track becomes streamable and available offline in a
  /// single step.
  final Map<String, ({bool persistent, Future<bool> future})>
  _materializingHls = <String, ({bool persistent, Future<bool> future})>{};

  /// Cache paths owned by an in-flight HLS publish. The one-time v8 purge
  /// skips these so it cannot delete a file while the worker hands its path
  /// to playback and SQLite.
  final Set<String> _publishingHlsPaths = <String>{};

  static String _normalizeCachePath(String path) =>
      p.normalize(path).replaceAll('\\', '/').toLowerCase();

  /// Background enrichment resolves many HLS tracks at once. Letting every
  /// one download concurrently saturates a mobile connection and makes whole
  /// tracks fail mid-way, so at most three are materialised in parallel.
  int _activeHlsMaterialisations = 0;
  final List<Completer<void>> _hlsMaterialisationWaiters = <Completer<void>>[];

  Future<T> _withHlsMaterialisationSlot<T>(Future<T> Function() action) async {
    while (_activeHlsMaterialisations >= 3) {
      final waiter = Completer<void>();
      _hlsMaterialisationWaiters.add(waiter);
      await waiter.future;
    }
    _activeHlsMaterialisations++;
    try {
      return await action();
    } finally {
      _activeHlsMaterialisations--;
      if (_hlsMaterialisationWaiters.isNotEmpty) {
        _hlsMaterialisationWaiters.removeAt(0).complete();
      }
    }
  }

  Future<bool> _materializeHlsAudio(
    Song song, {
    bool persistent = false,
  }) async {
    final playlistUrl = song.audioUrl;
    if (!SoundCloudHlsDownloader.isHlsPlaylistUrl(playlistUrl)) {
      return false;
    }
    // New materialisations start only after an in-flight v8 cleanup finishes,
    // so their file belongs to the post-cleanup cache generation.
    await _waitForOriginalRefilterV8();
    final inFlight = _materializingHls[song.id];
    if (inFlight != null) {
      final ok = await inFlight.future;
      if (ok) {
        if (!persistent || inFlight.persistent) return true;
        return _promoteCachedAudioToPersistent(
          song,
          source: _isLocalAudioPath(song.audioUrl) ? File(song.audioUrl) : null,
        );
      }
      if (!persistent) return false;
    }

    final future = _runHlsMaterialisation(
      song,
      playlistUrl,
      persistent: persistent,
    );
    _materializingHls[song.id] = (persistent: persistent, future: future);
    try {
      return await future;
    } finally {
      if (identical(_materializingHls[song.id]?.future, future)) {
        _materializingHls.remove(song.id);
      }
    }
  }

  Future<bool> _runHlsMaterialisation(
    Song song,
    String playlistUrl, {
    required bool persistent,
  }) async {
    final ok = await _withHlsMaterialisationSlot(
      () => _downloadHlsToFile(song, playlistUrl, persistent: persistent),
    );
    if (ok) {
      _hlsMaterialiseFailures.remove(song.id);
      return true;
    }
    if (_disposed) return false;

    // One stalled segment must not leave a track silent for the whole
    // session. Retry the same signed playlist (valid for hours) with
    // backoff; after that, drop it so normal enrichment can resolve a
    // fresh URL instead of keeping an unplayable playlist in memory.
    final failures = (_hlsMaterialiseFailures[song.id] ?? 0) + 1;
    _hlsMaterialiseFailures[song.id] = failures;
    if (failures <= 2 &&
        SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) {
      Timer(Duration(seconds: 60 * failures), () {
        if (!_disposed &&
            song.audioUrl == playlistUrl &&
            !_materializingHls.containsKey(song.id)) {
          unawaited(_materializeHlsAudio(song, persistent: persistent));
        }
      });
    } else if (song.audioUrl == playlistUrl) {
      song.audioUrl = '';
      song.isPreview = false;
      song.isYouTubeAudio = false;
      _syncSongPathToQueueAndDb(song);
      notifyListeners();
    }
    return false;
  }

  /// Failed HLS materialisation counts, used for the bounded retry above.
  final Map<String, int> _hlsMaterialiseFailures = <String, int>{};

  /// Test seam: replaces the network HLS download used by
  /// [_downloadHlsToFile] so tests can pause a download across a v8 cleanup.
  @visibleForTesting
  static Future<int> Function({
    required String playlistUrl,
    required File target,
  })?
  debugHlsDownloadOverride;

  @visibleForTesting
  Future<bool> materializeHlsAudioForTesting(
    Song song, {
    bool persistent = false,
  }) => _materializeHlsAudio(song, persistent: persistent);

  Future<bool> _downloadHlsToFile(
    Song song,
    String playlistUrl, {
    required bool persistent,
  }) async {
    final downloader = SoundCloudHlsDownloader();
    // Cache generation this download belongs to. A v8 cleanup bump means the
    // downloaded source predates the cleanup and must not be published after
    // its completion marker.
    final downloadGeneration = _originalRefilterV8Generation;
    try {
      final offlineDir = persistent
          ? await _getPersistentOfflineDirectory()
          : await _getStreamingCacheDirectory();
      final tempFile = File(p.join(offlineDir.path, '${song.id}.hls.tmp'));
      final override = debugHlsDownloadOverride;
      final bytes = override != null
          ? await override(playlistUrl: playlistUrl, target: tempFile)
          : await downloader.download(
              playlistUrl: playlistUrl,
              target: tempFile,
            );
      if (bytes < _minimumAudioFileBytes) {
        debugPrint(
          '[MusicPlayerController] HLS download incomplete for ${song.title} '
          '($bytes bytes)',
        );
        return false;
      }

      if (_originalRefilterV8Generation != downloadGeneration) {
        // Cleanup started during the download: wait for it and discard the
        // pre-cleanup temp file instead of renaming it into the cache.
        await _waitForOriginalRefilterV8();
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } catch (_) {}
        return false;
      }

      final targetFile = File(p.join(offlineDir.path, '${song.id}.m4a'));
      final normalizedTarget = _normalizeCachePath(targetFile.path);
      _publishingHlsPaths.add(normalizedTarget);
      try {
        if (await targetFile.exists()) {
          try {
            await targetFile.delete();
          } catch (_) {}
        }
        await tempFile.rename(targetFile.path);
        final publishedStat = await targetFile.stat();

        if (_originalRefilterV8Generation != downloadGeneration) {
          // Cleanup started during the rename: wait it out and drop the file.
          await _waitForOriginalRefilterV8();
          await _discardPublishedHlsAudio(
            song,
            targetFile,
            publishedLength: publishedStat.size,
            publishedModified: publishedStat.modified,
          );
          return false;
        }

        _invalidateOfflineLookup(song.id);
        if (persistent) _downloadedSongIds.add(song.id);
        LocalDatabase.notifyAudioCacheChanged();

        song.audioUrl = targetFile.path;
        song.isPreview = false;
        song.isYouTubeAudio = false;
        _syncSongPathToQueueAndDb(song);
        _locatingStatusVersion++;
        notifyListeners();
        debugPrint(
          '[MusicPlayerController] Materialised HLS audio ${song.title} '
          '($bytes bytes) to: ${targetFile.path}',
        );
        if (!persistent) {
          unawaited(_enforcePlaybackCacheLimit(currentSong?.id ?? ''));
        }

        try {
          final db = LocalDatabase.instance;
          await db.ensureImportedSong(
            id: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            durationMs: song.duration.inMilliseconds,
            imageUrl: song.imageUrl,
            lyrics: song.lyrics,
            genre: song.genre,
            isPreview: false,
            isYouTubeAudio: false,
            youtubeVideoId: song.youtubeVideoId,
            isExplicit: song.isExplicit,
          );
          await db.updateImportedSong(
            id: song.id,
            audioUrl: targetFile.path,
            isPreview: false,
            isYouTubeAudio: false,
            durationMs: song.duration.inMilliseconds,
            imageUrl: song.imageUrl,
            lyrics: song.lyrics,
          );
        } catch (e) {
          debugPrint('[MusicPlayerController] persist HLS error: $e');
        }

        if (_originalRefilterV8Generation != downloadGeneration) {
          // Cleanup started while the path was being persisted: let it finish,
          // then remove the file and clear the now-stale path in memory/DB.
          await _waitForOriginalRefilterV8();
          await _discardPublishedHlsAudio(
            song,
            targetFile,
            publishedLength: publishedStat.size,
            publishedModified: publishedStat.modified,
          );
          return false;
        }
        return true;
      } finally {
        _publishingHlsPaths.remove(normalizedTarget);
      }
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] HLS materialise error for ${song.title}: $e',
      );
      return false;
    } finally {
      downloader.dispose();
    }
  }

  /// Waits until an in-flight HLS publish for [songId] has finished.
  Future<void> _waitForInFlightHlsPublish(String songId) async {
    while (true) {
      final inFlight = _materializingHls[songId];
      if (inFlight == null) return;
      await inFlight.future;
    }
  }

  /// Removes a materialised cache file whose publish raced a v8 cleanup and
  /// clears its path from playback state and SQLite when it still points there.
  /// Leaves the file alone if another writer replaced it after publish.
  Future<void> _discardPublishedHlsAudio(
    Song song,
    File file, {
    required int publishedLength,
    required DateTime publishedModified,
  }) async {
    try {
      if (await file.exists()) {
        final stat = await file.stat();
        if (stat.size != publishedLength ||
            stat.modified != publishedModified) {
          return;
        }
        await file.delete();
      }
    } catch (_) {}
    _invalidateOfflineLookup(song.id);
    _downloadedSongIds.remove(song.id);
    if (song.audioUrl == file.path) {
      song.audioUrl = '';
      song.isPreview = false;
      song.isYouTubeAudio = false;
      _syncSongPathToQueueAndDb(song);
      notifyListeners();
    }
    try {
      final row = await LocalDatabase.instance.getImportedSong(song.id);
      final stored = (row?['audio_url'] as String? ?? '').trim();
      if (stored == file.path) {
        await LocalDatabase.instance.updateImportedSong(
          id: song.id,
          audioUrl: '',
          isPreview: false,
          isYouTubeAudio: false,
        );
      }
    } catch (_) {}
  }

  /// Shared audio/lyrics attach used by import enrichment and the lyrics
  /// sheet retry. Returns true when the song actually changed.
  ///
  /// Attaches audio when silent, upgrades a 30s preview when a full-length
  /// stream resolves, refreshes duration from the real stream, and fills
  /// lyrics once. Mid-playback upgrades hot-swap and resume in place.
  bool _applyEnrichment(Song song, TrackEnrichment enrichment) {
    var changed = false;

    final isImported = _isDownloadableCatalogId(song.id);
    final isFallbackAudio = _offlineFallbackIds.contains(song.id);
    final isLoadedCurrentSong =
        song.id == currentSong?.id &&
        (_isPlaying ||
            _loadingSongId == song.id ||
            (_audioPlayerHasSource && _loadedSongId == song.id));
    var attachedHls = false;
    // An HLS playlist is not directly playable, but it is a real
    // full-length stream: attach it so the row leaves LOCATING, then
    // [_materializeHlsAudio] turns it into a normal file.
    final isM3u8 =
        !enrichment.isHlsAudio &&
        (enrichment.previewUrl ?? '').toLowerCase().contains('.m3u8');
    // Offline-first: a downloaded full file already on disk must never be
    // replaced by a remote stream. Doing so threw away the only source that
    // works without a connection and queued a hot-swap reload on every
    // background enrichment pass (audible restarts at the start of playback).
    final hasCompleteLocalAudio =
        !kIsWeb &&
        !song.isPreview &&
        _isLocalAudioPath(song.audioUrl) &&
        File(song.audioUrl).existsSync();
    final shouldAttachAudio =
        enrichment.hasAudio &&
        !isM3u8 &&
        !hasCompleteLocalAudio &&
        (!isImported || enrichment.isFullTrack) &&
        (!song.hasAudio ||
            song.audioUrl.contains('googlevideo.com') ||
            song.audioUrl.toLowerCase().contains('.m3u8') ||
            isFallbackAudio ||
            song.isPreview ||
            ((song.isYouTubeAudio ||
                    song.audioUrl.contains('googlevideo.com')) &&
                enrichment.isFullTrack));
    // Last line of defence: a quarantined row may only accept local audio.
    // Attaching another remote signature would flip NOT FOUND back to FULL
    // TRACK even though playback is guaranteed to fail. A manual retry clears
    // the marker first, so user-initiated recovery still works.
    final attachesRemoteStream = (enrichment.previewUrl ?? '').startsWith(
      'http',
    );
    if (shouldAttachAudio &&
        !(attachesRemoteStream && _abandonedRemoteIds.contains(song.id))) {
      final previousAudioUrl = song.audioUrl;
      final previousWasPreview = song.isPreview;
      final resumePosition = song.id == currentSong?.id
          ? _currentPosition
          : Duration.zero;
      song.audioUrl = enrichment.previewUrl!;
      song.isPreview = !enrichment.isFullTrack;
      song.isYouTubeAudio = enrichment.isFullTrack && enrichment.isYouTube;
      attachedHls = enrichment.isHlsAudio;
      if (enrichment.youtubeVideoId != null &&
          enrichment.youtubeVideoId!.isNotEmpty) {
        song.youtubeVideoId = enrichment.youtubeVideoId!;
      }
      // Prefer the resolved stream length (full track or real 30s clip)
      // so list rows and the slider agree with what actually plays.
      if (enrichment.isFullTrack &&
          enrichment.previewDuration != null &&
          enrichment.previewDuration! > Duration.zero) {
        song.duration = enrichment.previewDuration!;
      }
      if (enrichment.artworkUrl != null && enrichment.artworkUrl!.isNotEmpty) {
        song.imageUrl = enrichment.artworkUrl!;
      }
      changed = true;
      // Real audio replaces the offline fallback — clear the placeholder flag
      // so future logic treats this as genuine audio, not a fallback.
      _offlineFallbackIds.remove(song.id);
      if (enrichment.isFullTrack) {
        // Full-length audio landed: the failure history (and its backoff)
        // no longer applies to this track.
        _fullUpgradeAttemptedAt.remove(song.id);
        _fullTrackAttemptCount.remove(song.id);
        _clearLocatingExhausted(song.id);
      }
      _unavailableIds.remove(song.id);
      // Hot-swap only when this song is the one the player actually loaded
      // (playing, paused, or mid-load). Being the queue cursor is not enough:
      // at startup the first saved song becomes currentSong before the user
      // presses play, and background enrichment used to start it playing.
      // Re-applying the same stream must not reload the player. Background
      // enrichment can return the identical URL (or the same googlevideo
      // signature) while the song is mid-load; treating that as a change
      // queued a hot-swap after every attempt and looped forever.
      //
      // Compare against the exact source handed to the player. Enrichment
      // usually lands on a *copy* of the song, and `currentSong.audioUrl` can
      // still be empty while a load is resolving its cached file, which made
      // the same downloaded file look like a brand new stream.
      final loadedUrlMatches =
          _audioPlayerHasSource && _loadedSongId == song.id;
      final isSameInstance = identical(song, currentSong);
      final referenceAudioUrl = loadedUrlMatches
          ? (_loadedAudioUrl ?? '')
          : (isSameInstance
                ? previousAudioUrl
                : (currentSong?.audioUrl ?? previousAudioUrl));
      final referenceWasPreview = loadedUrlMatches
          ? _loadedWasPreview
          : (isSameInstance
                ? previousWasPreview
                : (currentSong?.isPreview ?? previousWasPreview));
      // There is nothing to swap away from when no source is attached yet:
      // the in-flight load (or the next play) already resolves the updated
      // song, so queuing a reload here only restarted playback.
      final audioSourceChanged =
          referenceAudioUrl.isNotEmpty &&
          _audioSourceChanged(
            referenceAudioUrl,
            referenceWasPreview,
            song.audioUrl,
            song.isPreview,
          );
      if (isLoadedCurrentSong && audioSourceChanged) {
        if (_isPlaying) {
          _unmuteOnPlay();
          _lastPositionUpdate = DateTime.now();
          _startTimer();
        }
        if (!_isPlayingAudioInProgress) {
          // ignore: discarded_futures
          _playCurrentSongAudio().then((_) {
            if (resumePosition > Duration.zero) {
              seekTo(resumePosition);
            }
          });
        } else {
          // A play attempt is in-flight. Queue a deferred reload so the
          // `finally` block picks it up once the in-flight attempt finishes.
          _pendingHotSwapReload = true;
          _pendingHotSwapResumePosition = resumePosition;
          _logDiag(
            'hot-swap deferred — play in progress, queued reload '
            '${_audioSourceLabel(referenceAudioUrl)} -> '
            '${_audioSourceLabel(song.audioUrl)} '
            '(preview $referenceWasPreview -> ${song.isPreview}, '
            'full=${enrichment.isFullTrack})',
            song: song,
          );
        }
      }
      // Cache playback extras only once this song is actually loaded/playing;
      // background enrichment of the startup queue cursor must not fill it.
      if (isLoadedCurrentSong) {
        unawaited(_cacheAudioOffline(song));
      }
    }

    final hasSyncedLyrics = Song.hasSyncedLyrics(song.lyrics);
    final enrichmentHasSynced = Song.hasSyncedLyrics(enrichment.lyrics);
    if (enrichment.hasLyrics &&
        (song.lyrics.isEmpty ||
            Song.hasPlaceholderLyrics(song.lyrics) ||
            !hasSyncedLyrics ||
            enrichmentHasSynced)) {
      song.lyrics = enrichment.lyrics;
      changed = true;
    }

    if (changed &&
        !enrichment.isHlsAudio &&
        (_isDownloadableCatalogId(song.id) ||
            song.id.startsWith('discovery-'))) {
      try {
        // Keep live YouTube URLs in the DB: discarding them made every
        // YouTube-backed track return to LOCATING after a restart even when
        // the URL was still valid. Expiry is checked on load/playback, and
        // `_isGoogleVideoExpired` forces a refresh only when needed.
        // HLS playlists expire, so they are never persisted:
        // [_materializeHlsAudio] writes the downloaded file path instead.
        final dbAudioUrl =
            song.audioUrl.toLowerCase().contains('.m3u8') ||
                SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)
            ? ''
            : song.audioUrl;
        unawaited(
          LocalDatabase.instance
              .updateImportedSong(
                id: song.id,
                audioUrl: dbAudioUrl,
                isPreview: song.isPreview,
                isYouTubeAudio: song.isYouTubeAudio,
                youtubeVideoId: song.youtubeVideoId.isNotEmpty
                    ? song.youtubeVideoId
                    : null,
                durationMs: song.duration.inMilliseconds,
                imageUrl: song.imageUrl,
                lyrics: song.lyrics,
              )
              .catchError((e) {
                debugPrint(
                  '[MusicPlayerController] Error updating song in DB: $e',
                );
              }),
        );
      } catch (_) {}
    }

    // An attached HLS playlist is turned into a real file in the background
    // so a slow multi-megabyte download never holds an enrichment worker (or
    // the rest of the playlist) hostage. Only do this while the song is
    // actually loaded/playing: background enrichment of the library must not
    // fill the playback cache on its own.
    if (changed && attachedHls && isLoadedCurrentSong) {
      unawaited(_materializeHlsAudio(song));
    }
    if (changed) {
      _locatingStatusVersion++;
    }
    return changed;
  }

  static const int _maxConcurrentDownloadWorkers = 3;
  int _activeDownloadWorkers = 0;
  final List<_DownloadTask> _downloadQueue = [];
  final Map<String, List<Completer<bool>>> _inFlightCompleters = {};
  final Set<String> _cachingIds = {};
  final Set<String> _downloadedSongIds = {};

  /// Browser-only persistent audio store (Cache API). Null on native builds,
  /// where downloads continue to be written to the offline directory.
  final WebOfflineAudioStore? _webAudioStore = kIsWeb
      ? LocalDatabase.webAudioStore
      : null;
  final WebOfflineAudioStore? _webStreamingAudioStore = kIsWeb
      ? LocalDatabase.webStreamingAudioStore
      : null;
  Future<void>? _webAudioHydrated;
  Future<void>? _webStreamingAudioHydrated;

  /// Resolves full YouTube tracks through a CORS-enabled Invidious proxy for
  /// browser downloads. Null on native builds, which have their own provider.
  final WebYouTubeAudioResolver? _webYouTubeResolver = kIsWeb
      ? WebYouTubeAudioResolver()
      : null;

  /// Reads the ids already stored in the browser cache. Called once at startup
  /// so download badges are correct before the user opens a playlist.
  Future<void> _hydrateWebAudioStore([WebOfflineAudioStore? targetStore]) {
    final store = targetStore ?? _webAudioStore;
    final isStreaming = identical(store, _webStreamingAudioStore);
    final existing = isStreaming
        ? _webStreamingAudioHydrated
        : _webAudioHydrated;
    if (existing != null) return existing;
    if (store == null) {
      final done = Future<void>.value();
      if (isStreaming) {
        _webStreamingAudioHydrated = done;
      } else {
        _webAudioHydrated = done;
      }
      return done;
    }
    late final Future<void> future;
    future = store
        .hydrate()
        .then((_) {
          if (!_disposed) notifyListeners();
        })
        .catchError((Object e, StackTrace st) {
          if (isStreaming) {
            if (identical(_webStreamingAudioHydrated, future)) {
              _webStreamingAudioHydrated = null;
            }
          } else if (identical(_webAudioHydrated, future)) {
            _webAudioHydrated = null;
          }
          debugPrint('[MusicPlayerController] web audio hydrate error: $e');
          Error.throwWithStackTrace(e, st);
        });
    if (isStreaming) {
      _webStreamingAudioHydrated = future;
    } else {
      _webAudioHydrated = future;
    }
    return future;
  }

  /// True when [value] points at a user-requested offline download rather
  /// than the temporary playback cache. Paths are normalised so Windows
  /// backslashes match the same rules as Android and Linux.
  static bool _isPersistentDownloadPath(String value) {
    if (value.isEmpty) return false;
    final normalized = value.replaceAll('\\', '/').toLowerCase();
    if (normalized.contains('/offline_downloads/') ||
        normalized.contains('/pulse_music_downloads/')) {
      return true;
    }
    // Legacy downloads live in `offline_audio` under documents/support. Only
    // copies inside an OS cache/temp directory are temporary.
    if (normalized.contains('/offline_audio/')) {
      final temporary =
          normalized.contains('/cache/') ||
          normalized.contains('/temp/') ||
          normalized.contains('/tmp/');
      return !temporary;
    }
    return false;
  }

  /// True when [value] points into the temporary playback cache.
  static bool _isTemporaryCachePath(String value) {
    if (value.isEmpty) return false;
    final normalized = value.replaceAll('\\', '/').toLowerCase();
    return normalized.contains('/streaming_cache/') ||
        normalized.contains('/pulse_streaming_cache/') ||
        normalized.contains('/pulse_music_offline/') ||
        (normalized.contains('/cache/') &&
            normalized.contains('/offline_audio/')) ||
        (normalized.contains('/temp/') &&
            normalized.contains('/offline_audio/'));
  }

  /// Synchronously checks if a song is downloaded and available offline.
  ///
  /// Temporary streaming-cache copies are deliberately excluded: they are
  /// playback cache, not a Download, so clearing the cache never removes the
  /// Downloaded badge from a track the user did not explicitly download.
  bool isSongDownloaded(String songId) {
    // Web downloads live in the browser Cache API, not on disk.
    if (kIsWeb) return _webAudioStore?.has(songId) ?? false;
    if (_downloadedSongIds.contains(songId)) {
      final cached = findCachedAudioFileSync(songId);
      if (cached != null && _isPersistentDownloadPath(cached.path)) {
        return true;
      }
      // The file was deleted or only ever lived in the temporary cache; drop
      // the stale in-memory flag so the download button becomes actionable.
      _downloadedSongIds.remove(songId);
    }
    final memo = _audioLookupMemo[songId];
    if (memo != null &&
        memo.existsSync() &&
        memo.lengthSync() > 1024 &&
        _isPersistentDownloadPath(memo.path)) {
      _downloadedSongIds.add(songId);
      return true;
    }
    final song = songById(songId);
    if (song != null &&
        _isPersistentDownloadPath(song.audioUrl) &&
        !song.audioUrl.startsWith('assets/')) {
      try {
        final file = File(song.audioUrl);
        if (file.existsSync() && file.lengthSync() > 1024) {
          _downloadedSongIds.add(songId);
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  /// Synchronously checks if a song is currently downloading or waiting in the 3-worker queue.
  bool isSongDownloading(String songId) =>
      _cachingIds.contains(songId) ||
      _downloadQueue.any((t) => t.song.id == songId);

  /// Synchronously checks if all songs in a playlist are downloaded.
  bool isPlaylistFullyDownloaded(List<Song> songs) {
    if (songs.isEmpty) return false;
    return songs.every((s) => isSongDownloaded(s.id));
  }

  /// Synchronously checks if any song in a playlist is currently downloading.
  bool isPlaylistDownloading(List<Song> songs) {
    return songs.any((s) => isSongDownloading(s.id));
  }

  /// Deletes the temporary playback cache on phone, Windows, and web.
  ///
  /// Permanent downloads (`offline_downloads` on native, `webAudioStore` on
  /// web) are preserved. If the loaded audio comes from the temporary cache,
  /// playback is stopped first so Windows releases the file handle before the
  /// file is deleted.
  ///
  /// [dirs] is injectable for tests; production callers omit it.
  Future<int> clearAudioCache({List<Directory>? dirs}) async {
    final loaded =
        (_loadedSongId == null ? null : songById(_loadedSongId!)) ??
        currentSong;
    final loadedFromTemporaryCache =
        loaded != null &&
        (_isTemporaryCachePath(loaded.audioUrl) ||
            (kIsWeb && (_webStreamingAudioStore?.has(loaded.id) ?? false)));

    if (loadedFromTemporaryCache && (_audioPlayerHasSource || _isPlaying)) {
      // Finish history before zeroing the position; the row uses the delta.
      _finishListeningHistory();
      _isPlaying = false;
      _completionHandled = false;
      _pendingHotSwapReload = false;
      _currentPosition = Duration.zero;
      _audioDuration = Duration.zero;
      _positionNotifier.value = Duration.zero;
      _playbackTimer?.cancel();
      _cancelStallWatchdog();
      _cancelAutomixFade();
      // Invalidate any in-flight load so it cannot reopen the deleted file.
      _playSessionId++;
      try {
        await _audioPlayer.stop();
      } catch (_) {}
      _audioPlayerHasSource = false;
      _loadedSongId = null;
    }

    final freed = await LocalDatabase.clearLocalAudioCache(dirs: dirs);

    // The files are gone: forget memoised lookups and Download badges, and
    // clear any in-memory URL that still points at the deleted cache.
    _audioLookupMemo.clear();
    _staticAudioLookupMemo.clear();
    _artworkLookupMemo.clear();
    LocalDatabase.invalidateCachedAudioFileMemo();
    _downloadedSongIds.clear();

    void resetSong(Song song) {
      if (_isTemporaryCachePath(song.audioUrl)) {
        song.audioUrl = '';
        song.isPreview = false;
        song.isYouTubeAudio = true;
      }
    }

    for (final song in _allSongs) {
      resetSong(song);
    }
    for (final song in _queue) {
      resetSong(song);
    }
    _locatingStatusVersion++;
    notifyListeners();
    return freed;
  }

  /// Directory for permanent user-initiated offline downloads.
  /// Lives in persistent app documents or support storage, NEVER cleared by
  /// OS cache sweeps or the user "Clear Audio Cache" setting.
  Future<Directory> _getPersistentOfflineDirectory() async {
    Directory? primary;
    try {
      final docs = await getApplicationDocumentsDirectory();
      primary = Directory(p.join(docs.path, 'offline_downloads'));
    } catch (_) {}
    if (primary == null) {
      try {
        final supp = await getApplicationSupportDirectory();
        primary = Directory(p.join(supp.path, 'offline_downloads'));
      } catch (_) {}
    }
    // Keep the fallback distinct from `pulse_music_offline`, the legacy
    // temporary cache, so Clear Audio Cache can never delete downloads.
    primary ??= Directory(
      p.join(Directory.systemTemp.path, 'pulse_music_downloads'),
    );
    if (!await primary.exists()) {
      await primary.create(recursive: true);
    }
    return primary;
  }

  /// Directory for temporary streaming playback cache.
  /// Lives in the OS-managed temporary cache partition (`getTemporaryDirectory`).
  /// Fast for replay during the session, and safely cleared by the OS when space
  /// is low or when the user triggers "Clear Audio Cache".
  Future<Directory> _getStreamingCacheDirectory() async {
    Directory? cacheDir;
    try {
      final temp = await getTemporaryDirectory();
      cacheDir = Directory(p.join(temp.path, 'streaming_cache'));
    } catch (_) {}
    cacheDir ??= Directory(
      p.join(Directory.systemTemp.path, 'pulse_streaming_cache'),
    );
    if (!await cacheDir.exists()) {
      await cacheDir.create(recursive: true);
    }
    return cacheDir;
  }

  Future<Directory> _getPrimaryOfflineDirectory() =>
      _getPersistentOfflineDirectory();

  /// Offline cache directories, resolved once per session.
  ///
  /// Both lookups below ran 3 `path_provider` plugin calls *each*, and the
  /// player called them 2-3 times for the same song on every play. Memoizing
  /// the dirs removes that repeated cross-isolate chatter from the hot path.
  List<Directory>? _offlineDirCache;
  static List<Directory>? _staticOfflineDirs;
  static final Map<String, File?> _staticAudioLookupMemo = {};

  static final String _systemTempOfflineDir = p.join(
    Directory.systemTemp.path,
    'pulse_music_offline',
  );

  /// Fallback persistent download directory used only when path_provider is
  /// unavailable. Kept separate from the legacy temporary cache directory so
  /// Clear Audio Cache cannot delete it.
  static final String _systemTempDownloadDir = p.join(
    Directory.systemTemp.path,
    'pulse_music_downloads',
  );

  static final List<String> _knownFallbackDirs = [
    if (!kIsWeb && Platform.isAndroid) ...[
      '/data/user/0/com.example.music/app_flutter/offline_downloads',
      '/data/user/0/com.example.music/files/offline_downloads',
      '/data/data/com.example.music/files/offline_downloads',
      '/data/user/0/com.example.music/cache/streaming_cache',
      '/data/user/0/com.example.music/files/offline_audio',
      '/data/user/0/com.example.music/files',
      '/data/user/0/com.example.music/app_flutter/offline_audio',
      '/data/user/0/com.example.music/app_flutter',
      '/data/data/com.example.music/files/offline_audio',
      '/data/data/com.example.music/files',
    ],
    if (!kIsWeb && Platform.isWindows) ...[
      p.join(Directory.systemTemp.path, 'streaming_cache'),
      p.join(Directory.systemTemp.path, 'pulse_streaming_cache'),
      if (Platform.environment['USERPROFILE'] != null) ...[
        p.join(
          Platform.environment['USERPROFILE']!,
          'OneDrive',
          'Documents',
          'offline_downloads',
        ),
        p.join(
          Platform.environment['USERPROFILE']!,
          'Documents',
          'offline_downloads',
        ),
        p.join(
          Platform.environment['USERPROFILE']!,
          'AppData',
          'Roaming',
          'offline_downloads',
        ),
      ],
    ],
    'offline_downloads',
    'streaming_cache',
    'offline_audio',
    _systemTempOfflineDir,
    _systemTempDownloadDir,
  ];

  static bool _staticOfflineCachePrimeScheduled = false;

  /// Scans the offline audio folders once, after the first frame.
  ///
  /// The scan uses async file APIs so it does not block the UI thread.
  static void primeStaticOfflineCache() {
    if (kIsWeb) return;
    if (_staticOfflineCachePrimeScheduled) return;
    _staticOfflineCachePrimeScheduled = true;
    try {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_primeStaticOfflineCacheAsync());
      });
    } catch (_) {
      // WidgetsBinding may not be initialized in pure unit tests.
      unawaited(_primeStaticOfflineCacheAsync());
    }
  }

  static Future<void> _primeStaticOfflineCacheAsync() async {
    final dirs = <Directory>[
      ...?_staticOfflineDirs,
      for (final pth in _knownFallbackDirs) Directory(pth),
    ];
    for (final dir in dirs) {
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is File) {
            final ext = p.extension(entity.path).toLowerCase();
            if (!_audioExtensions.contains(ext)) continue;
            try {
              if (await entity.length() > 1024) {
                final id = p.basenameWithoutExtension(entity.path);
                _staticAudioLookupMemo[id] = entity;
              }
            } catch (_) {}
          }
        }
      } catch (_) {}
    }
  }

  static File? findCachedAudioFileSync(String songId) {
    if (kIsWeb) return null;
    final memo = _staticAudioLookupMemo[songId];
    if (memo != null && memo.existsSync() && memo.lengthSync() > 1024) {
      return memo;
    }
    // A previous lookup already determined there is no cached file. Trust it
    // until a download/extraction invalidates the memo; rescanning every
    // directory for every row made large playlists crawl.
    if (_staticAudioLookupMemo.containsKey(songId)) {
      return null;
    }
    final dirs = <Directory>[
      ...?_staticOfflineDirs,
      for (final pth in _knownFallbackDirs) Directory(pth),
    ];
    for (final dir in dirs) {
      try {
        if (!dir.existsSync()) continue;
        for (final ext in _audioExtensions) {
          final f = File(p.join(dir.path, '$songId$ext'));
          if (f.existsSync() && f.lengthSync() > 1024) {
            _staticAudioLookupMemo[songId] = f;
            return f;
          }
        }
      } catch (_) {}
    }
    _staticAudioLookupMemo[songId] = null;
    return null;
  }

  Future<List<Directory>> _offlineCandidateDirs() async {
    if (kIsWeb) return const [];
    final cached = _offlineDirCache;
    if (cached != null) return cached;
    final dirs = <Directory>[];
    if (!kIsWeb && Platform.isAndroid) {
      dirs.add(
        Directory(
          '/data/user/0/com.example.music/app_flutter/offline_downloads',
        ),
      );
      dirs.add(
        Directory('/data/user/0/com.example.music/files/offline_downloads'),
      );
      dirs.add(
        Directory('/data/data/com.example.music/files/offline_downloads'),
      );
      dirs.add(
        Directory('/data/user/0/com.example.music/cache/streaming_cache'),
      );
      dirs.add(Directory('/data/user/0/com.example.music/files/offline_audio'));
      dirs.add(Directory('/data/user/0/com.example.music/files'));
      dirs.add(
        Directory('/data/user/0/com.example.music/app_flutter/offline_audio'),
      );
      dirs.add(Directory('/data/user/0/com.example.music/app_flutter'));
      dirs.add(Directory('/data/data/com.example.music/files/offline_audio'));
      dirs.add(Directory('/data/data/com.example.music/files'));
    }
    try {
      final docs = await getApplicationDocumentsDirectory();
      dirs.add(Directory(p.join(docs.path, 'offline_downloads')));
      dirs.add(Directory(p.join(docs.path, 'offline_audio')));
      dirs.add(docs);
    } catch (_) {}
    try {
      final supp = await getApplicationSupportDirectory();
      dirs.add(Directory(p.join(supp.path, 'offline_downloads')));
      dirs.add(Directory(p.join(supp.path, 'offline_audio')));
      dirs.add(supp);
    } catch (_) {}
    try {
      final temp = await getTemporaryDirectory();
      dirs.add(Directory(p.join(temp.path, 'streaming_cache')));
      dirs.add(Directory(p.join(temp.path, 'offline_audio')));
      dirs.add(temp);
    } catch (_) {}
    dirs.add(Directory(_systemTempOfflineDir));
    dirs.add(Directory(_systemTempDownloadDir));
    dirs.add(
      Directory(p.join(Directory.systemTemp.path, 'pulse_streaming_cache')),
    );
    _offlineDirCache = dirs;
    _staticOfflineDirs = dirs;
    // Any lookup made before the candidate directories were known could not
    // see real cache files. Forget those premature misses now that the search
    // paths are final.
    _staticAudioLookupMemo.clear();
    return dirs;
  }

  final Map<String, File?> _audioLookupMemo = {};
  final Map<String, File?> _artworkLookupMemo = {};

  /// Drop memoized cache lookups for a song after we write a file for it.
  void _invalidateOfflineLookup(String songId, {bool artwork = false}) {
    if (artwork) {
      _artworkLookupMemo.remove(songId);
    } else {
      _audioLookupMemo.remove(songId);
      _staticAudioLookupMemo.remove(songId);
    }
  }

  /// True when [file] is a complete offline download rather than a 30-second
  /// preview or a truncated stream. Files at/above the legacy preview cutoff
  /// are always trusted; smaller files are trusted only when the database
  /// records this exact path as a non-preview download.
  Future<bool> _isCompleteOfflineFile(
    String songId,
    File file, {
    Map<String, Object?>? songRow,
  }) async {
    try {
      final length = await file.length();
      if (length < _minimumAudioFileBytes) return false;
      if (length >= _previewFileSizeThreshold) return true;
      final row =
          songRow ?? await LocalDatabase.instance.getImportedSong(songId);
      if (row == null) return false;
      final isPreviewVal = row['is_preview'];
      final isPreview = isPreviewVal == 1 || isPreviewVal == true;
      if (isPreview) return false;
      final audioUrl = (row['audio_url'] as String? ?? '').trim();
      if (audioUrl.isEmpty) return true;
      return p.equals(audioUrl, file.path) ||
          p.basename(audioUrl).toLowerCase() ==
              p.basename(file.path).toLowerCase();
    } catch (_) {
      return false;
    }
  }

  /// A fresh network resolve is needed when the stored URL is empty, expired,
  /// an HLS playlist, a local path, or a known preview URL.
  bool _needsFreshDownloadUrl(Song song, String url) {
    if (url.isEmpty) return true;
    // A supported HLS playlist is a usable full-length source: it gets
    // materialised into a file instead of being re-resolved.
    if (SoundCloudHlsDownloader.isHlsPlaylistUrl(url)) return false;
    final lower = url.toLowerCase();
    if (lower.contains('.m3u8')) return true;
    if (_isGoogleVideoExpired(url)) return true;
    if (!url.startsWith('http://') && !url.startsWith('https://')) return true;
    // A preview is never a permanent download, even when it is a live
    // googlevideo URL: try to resolve the full track first.
    if (song.isPreview) return true;
    return false;
  }

  /// Deletes every cached copy of [song]'s audio so a stale or wrong recording
  /// cannot be replayed, and clears its stored audio source in memory/DB.
  Future<void> _purgeCachedAudioForSong(
    Song song, {
    bool clearYouTubeId = false,
  }) async {
    var purged = song.audioUrl.isNotEmpty && _isLocalAudioPath(song.audioUrl);
    for (final dir in await _offlineCandidateDirs()) {
      try {
        if (!await dir.exists()) continue;
        for (final ext in _audioExtensions) {
          final f = File(p.join(dir.path, '${song.id}$ext'));
          if (await f.exists()) {
            await f.delete();
            purged = true;
          }
        }
      } catch (_) {}
    }
    if (!purged && !clearYouTubeId) return;
    _invalidateOfflineLookup(song.id);
    song.audioUrl = '';
    song.isPreview = false;
    song.isYouTubeAudio = false;
    if (clearYouTubeId) song.youtubeVideoId = '';
    try {
      await LocalDatabase.instance.updateImportedSong(
        id: song.id,
        audioUrl: '',
        isPreview: false,
        isYouTubeAudio: false,
        youtubeVideoId: clearYouTubeId ? '' : null,
        durationMs: song.duration.inMilliseconds,
        imageUrl: song.imageUrl,
        lyrics: song.lyrics,
      );
    } catch (_) {}
  }

  static void _collectStationSongIds(Object? raw, Set<String> out) {
    if (raw is! String || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      for (final station in decoded) {
        if (station is! Map) continue;
        final songs = station['songs'];
        if (songs is! List) continue;
        for (final song in songs) {
          if (song is! Map) continue;
          final id = song['id']?.toString() ?? '';
          if (id.isNotEmpty) out.add(id);
        }
      }
    } catch (_) {}
  }

  /// Ids of stale-prefix tracks that exist as user downloads in the persistent
  /// offline directories. One-time cleanup must not delete these files or
  /// clear their stored audio.
  Future<({Set<String> ids, bool hadError})>
  _stalePersistentDownloadIds() async {
    final ids = <String>{};
    var hadError = false;
    if (kIsWeb) return (ids: ids, hadError: false);
    final extensions = _audioExtensions.toSet();
    for (final dir in await _offlineCandidateDirs()) {
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          if (!_isPersistentDownloadPath(entity.path)) continue;
          final name = p.basename(entity.path);
          final dot = name.lastIndexOf('.');
          if (dot <= 0) continue;
          if (!extensions.contains(name.substring(dot).toLowerCase())) {
            continue;
          }
          final id = name.substring(0, dot);
          if (_isStaleAudioCatalogId(id)) ids.add(id);
        }
      } catch (e) {
        hadError = true;
        debugPrint('[MusicPlayerController] v8 download scan error: $e');
      }
    }
    return (ids: ids, hadError: hadError);
  }

  /// Deletes temporary cached audio for stale catalog ids. Matches by id
  /// prefix so orphaned cache files with no DB row are purged too. Persistent
  /// user downloads are always skipped.
  Future<({bool purged, bool hadError})> _purgeCatalogAudioFiles(
    Set<String> knownIds,
  ) async {
    final extensions = _audioExtensions.toSet();
    final seenDirs = <String>{};
    var purged = false;
    var hadError = false;
    for (final dir in await _offlineCandidateDirs()) {
      if (!seenDirs.add(dir.path)) continue;
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          if (_isPersistentDownloadPath(entity.path)) continue;
          if (_publishingHlsPaths.contains(_normalizeCachePath(entity.path))) {
            continue;
          }
          final name = p.basename(entity.path);
          final dot = name.lastIndexOf('.');
          if (dot <= 0) continue;
          final ext = name.substring(dot).toLowerCase();
          if (!extensions.contains(ext)) continue;
          final id = name.substring(0, dot);
          if (!knownIds.contains(id) && !_isStaleAudioCatalogId(id)) continue;
          try {
            await entity.delete();
            purged = true;
          } catch (e) {
            hadError = true;
            debugPrint(
              '[MusicPlayerController] v8 delete failed for ${entity.path}: $e',
            );
          }
        }
      } catch (e) {
        hadError = true;
        debugPrint('[MusicPlayerController] v8 cache scan error: $e');
      }
    }
    return (purged: purged, hadError: hadError);
  }

  /// One-time cleanup v8: every catalog/radio/preset/dynamic/imported row and
  /// cached station may still point at a pre-fix cover recording (e.g. a
  /// female cover cached for a radio track). Clear stored audio/youtube ids
  /// and delete only app-owned cached files for known catalog ids, then let
  /// the original-recording guard resolve them again. Local files and bundled
  /// assets are untouched.
  /// In-flight v8 cleanup. Enrichment awaits it and compares the generation
  /// so a pass that read database state before cleanup cannot restore it.
  static Future<void>? _originalRefilterV8Future;
  static int _originalRefilterV8Generation = 0;

  Future<void> _runOriginalRefilterV8({bool force = false}) {
    final pending = _originalRefilterV8Future;
    if (pending != null) return pending;
    late final Future<void> future;
    future = _runOriginalRefilterV8Impl(force: force).whenComplete(() {
      if (identical(_originalRefilterV8Future, future)) {
        _originalRefilterV8Future = null;
      }
    });
    _originalRefilterV8Future = future;
    return future;
  }

  Future<void> _runOriginalRefilterV8Impl({bool force = false}) async {
    if (!force) {
      final done =
          (await LocalDatabase.instance.getSetting('original_refilter_v8')) ==
          'done';
      if (done) return;
    }
    // Mark every enrichment pass that already read the database as stale.
    _originalRefilterV8Generation++;

    final allSettings = await LocalDatabase.instance.getAllSettings();
    final knownIds = <String>{
      ...RadioDiscoveryService.instance.knownCatalogSongIds(),
    };
    for (final key in const [
      'cached_trending_radios',
      'cached_opm_radios',
      'cached_global_radios',
      'cached_recent_stations',
    ]) {
      _collectStationSongIds(allSettings[key], knownIds);
    }
    for (final song in [..._allSongs, ..._queue]) {
      if (song.id.isNotEmpty) knownIds.add(song.id);
    }

    final preservedScan = await _stalePersistentDownloadIds();
    final preservedDownloadIds = preservedScan.ids;
    final clearedDbIds = await LocalDatabase.instance
        .clearImportedSongAudioForPrefixes(
          _staleAudioIdPrefixes,
          preserveAudioUrl: _isPersistentDownloadPath,
          preserveIds: preservedDownloadIds,
        );
    if (clearedDbIds != null) {
      knownIds.addAll(clearedDbIds);
    }
    knownIds.removeWhere((id) => !_isStaleAudioCatalogId(id));

    final purgeResult = await _purgeCatalogAudioFiles(knownIds);

    var memoryChanged = false;
    for (final song in {..._allSongs, ..._queue}) {
      if (!_isStaleAudioCatalogId(song.id)) continue;
      if (preservedDownloadIds.contains(song.id)) continue;
      if (song.audioUrl.startsWith('assets/') ||
          song.audioUrl.startsWith('asset:/') ||
          _isPersistentDownloadPath(song.audioUrl)) {
        continue;
      }
      if (song.audioUrl.isNotEmpty ||
          song.isPreview ||
          song.isYouTubeAudio ||
          song.youtubeVideoId.isNotEmpty) {
        song.audioUrl = '';
        song.isPreview = false;
        song.isYouTubeAudio = false;
        song.youtubeVideoId = '';
        memoryChanged = true;
      }
    }
    for (final id in knownIds) {
      if (preservedDownloadIds.contains(id)) continue;
      _invalidateOfflineLookup(id);
      _downloadedSongIds.remove(id);
      _enrichedIds.remove(id);
      _fullTrackAttemptCount.remove(id);
      _fullUpgradeAttemptedAt.remove(id);
      _clearLocatingExhausted(id);
      _clearAbandonedRemoteStream(id);
    }
    if (purgeResult.purged) {
      LocalDatabase.invalidateCachedAudioFileMemo();
    }
    // Only mark v8 complete when DB clear and filesystem cleanup succeeded so
    // the next startup retries any incomplete invalidation.
    if (clearedDbIds != null &&
        !preservedScan.hadError &&
        !purgeResult.hadError) {
      await LocalDatabase.instance.saveSetting('original_refilter_v8', 'done');
    }
    if (memoryChanged) {
      _markSongsChanged();
      if (!_disposed) notifyListeners();
    }
  }

  /// Waits until any in-flight v8 cleanup has finished.
  static Future<void> _waitForOriginalRefilterV8() async {
    while (true) {
      final pending = _originalRefilterV8Future;
      if (pending == null) return;
      try {
        await pending;
      } catch (_) {}
    }
  }

  /// Reads an imported song row for enrichment after any in-flight v8 cleanup
  /// has finished, so pre-cleanup audio cannot be reused or persisted.
  Future<({Map<String, dynamic>? row, int generation})>
  _readImportedSongForEnrichment(String songId) async {
    while (true) {
      final pending = _originalRefilterV8Future;
      if (pending != null) {
        try {
          await pending;
        } catch (_) {}
        continue;
      }
      final generation = _originalRefilterV8Generation;
      final row = await LocalDatabase.instance.getImportedSong(songId);
      if (_originalRefilterV8Future != null ||
          _originalRefilterV8Generation != generation) {
        continue;
      }
      return (row: row, generation: generation);
    }
  }

  @visibleForTesting
  Future<void> runOriginalRefilterV8ForTesting() =>
      _runOriginalRefilterV8(force: true);

  /// Lists every offline candidate directory once and returns `songId -> File`
  /// for files larger than 1024 bytes, avoiding thousands of per-song probes.
  Future<Map<String, File>> _buildOfflineAudioIndex() async {
    final index = <String, File>{};
    if (kIsWeb) return index;
    final dirs = await _offlineCandidateDirs();
    for (final dir in dirs) {
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final ext = p.extension(entity.path).toLowerCase();
          if (!_audioExtensions.contains(ext)) continue;
          final id = p.basenameWithoutExtension(entity.path);
          if (index.containsKey(id)) continue;
          try {
            if (await entity.length() > 1024) {
              index[id] = entity;
              _audioLookupMemo[id] = entity;
              _staticAudioLookupMemo[id] = entity;
            }
          } catch (_) {}
        }
      } catch (_) {}
    }
    return index;
  }

  Future<File?> _findCachedAudioFile(String songId) async {
    final memo = _audioLookupMemo[songId];
    if (memo != null || _audioLookupMemo.containsKey(songId)) {
      return memo;
    }
    final staticMemo = _staticAudioLookupMemo[songId];
    if (staticMemo != null || _staticAudioLookupMemo.containsKey(songId)) {
      _audioLookupMemo[songId] = staticMemo;
      return staticMemo;
    }

    final dirs = await _offlineCandidateDirs();
    for (final dir in dirs) {
      try {
        if (!await dir.exists()) continue;
        for (final ext in _audioExtensions) {
          final f = File(p.join(dir.path, '$songId$ext'));
          if (await f.exists()) {
            final len = await f.length();
            if (len > 1024) {
              _audioLookupMemo[songId] = f;
              _staticAudioLookupMemo[songId] = f;
              return f;
            }
          }
        }
      } catch (_) {}
    }
    _audioLookupMemo[songId] = null;
    _staticAudioLookupMemo[songId] = null;
    return null;
  }

  Future<File?> _findCachedArtworkFile(String songId) async {
    final memo = _artworkLookupMemo[songId];
    if (memo != null || _artworkLookupMemo.containsKey(songId)) {
      return memo;
    }

    final dirs = await _offlineCandidateDirs();
    for (final dir in dirs) {
      try {
        if (!await dir.exists()) continue;
        for (final ext in const ['.jpg', '.jpeg', '.png', '.webp']) {
          final f = File(p.join(dir.path, '$songId$ext'));
          if (await f.exists() && await f.length() > 100) {
            _artworkLookupMemo[songId] = f;
            return f;
          }
        }
      } catch (_) {}
    }
    _artworkLookupMemo[songId] = null;
    return null;
  }

  Future<MediaItem> _createSafeMediaItem(Song song) async {
    Uri? safeArtUri;
    if (song.imageUrl.isNotEmpty) {
      if (kIsWeb) {
        // Browsers cannot read the filesystem or `file:` URIs, so only a
        // remote artwork URL is usable; anything else is omitted.
        final lower = song.imageUrl.toLowerCase();
        if (lower.startsWith('http://') || lower.startsWith('https://')) {
          safeArtUri = Uri.tryParse(song.imageUrl);
        }
      } else if (song.imageUrl.startsWith('file://') ||
          song.imageUrl.startsWith('asset:///')) {
        safeArtUri = Uri.tryParse(song.imageUrl);
      } else if (File(song.imageUrl).existsSync()) {
        safeArtUri = Uri.file(song.imageUrl);
      } else {
        final cachedArt = await _findCachedArtworkFile(song.id);
        if (cachedArt != null && cachedArt.existsSync()) {
          safeArtUri = Uri.file(cachedArt.path);
        }
      }
    }

    final duration = song.duration > Duration.zero
        ? song.duration
        : const Duration(minutes: 3);

    return MediaItem(
      id: song.id,
      album: song.album.isNotEmpty ? song.album : 'Pulse Studio',
      title: song.title,
      artist: song.artist,
      artUri: safeArtUri,
      duration: duration,
    );
  }

  /// Artwork reference for the OS media session (Windows SMTC / browser Media
  /// Session API).
  ///
  /// Returns an `http(s)` URL, an absolute Windows path, or `null`. Browsers
  /// can only load remote artwork, and bundled `asset:` images are skipped
  /// because the OS cannot read the Flutter asset bundle by path.
  Future<String?> systemMediaArtworkFor(Song song) async {
    final raw = song.imageUrl.trim();
    if (raw.isEmpty) return null;
    final lower = raw.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return raw;
    }
    if (kIsWeb || lower.startsWith('asset')) return null;
    if (lower.startsWith('file://')) {
      final path = Uri.tryParse(raw)?.toFilePath();
      if (path != null && path.isNotEmpty && File(path).existsSync()) {
        return path;
      }
    } else if (File(raw).existsSync()) {
      return raw;
    }
    final cachedArt = await _findCachedArtworkFile(song.id);
    if (cachedArt != null && cachedArt.existsSync()) {
      return cachedArt.path;
    }
    return null;
  }

  static String _cleanAssetUri(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return '';
    final clean = trimmed
        .replaceFirst(RegExp(r'^asset:[/\\]*'), '')
        .replaceFirst(RegExp(r'^[/\\]+'), '');
    if (clean.isEmpty) return '';
    return clean.startsWith('assets/') ? clean : 'assets/audio/$clean';
  }

  /// Browser-loadable URL for a bundled asset key.
  ///
  /// Browsers cannot read `asset:///` URIs or device files. Flutter web serves
  /// the asset bundle under the `assets/` URL prefix, so keeping the URL
  /// relative lets the page's `<base href>` resolve it on any deployment path.
  static Uri _webAssetUri(String assetKey) {
    final encoded = assetKey.split('/').map(Uri.encodeComponent).join('/');
    return Uri.parse('assets/$encoded');
  }

  static const Map<String, ({String asset, String artist})> _bundledAssets = {
    'lips of an angel': (
      asset: 'assets/audio/lips-of-an-angel.mp3',
      artist: 'hinder',
    ),
    'perfect': (asset: 'assets/audio/perfect.m4a', artist: 'ed sheeran'),
    'shape of you': (
      asset: 'assets/audio/shape-of-you.m4a',
      artist: 'ed sheeran',
    ),
    'bad habits': (asset: 'assets/audio/bad-habits.m4a', artist: 'ed sheeran'),
    'thinking out loud': (
      asset: 'assets/audio/thinking-out-loud.m4a',
      artist: 'ed sheeran',
    ),
    'blank space': (
      asset: 'assets/audio/blank-space.m4a',
      artist: 'taylor swift',
    ),
    'cruel summer': (
      asset: 'assets/audio/cruel-summer.m4a',
      artist: 'taylor swift',
    ),
    'just the way you are': (
      asset: 'assets/audio/just-the-way-you-are.m4a',
      artist: 'bruno mars',
    ),
    'uptown funk': (
      asset: 'assets/audio/uptown-funk.m4a',
      artist: 'mark ronson',
    ),
    'lose yourself': (
      asset: 'assets/audio/lose-yourself.m4a',
      artist: 'eminem',
    ),
    'mockingbird': (asset: 'assets/audio/mockingbird.m4a', artist: 'eminem'),
    'the real slim shady': (
      asset: 'assets/audio/the-real-slim-shady.m4a',
      artist: 'eminem',
    ),
    'without me': (asset: 'assets/audio/without-me.m4a', artist: 'eminem'),
  };

  String _getOfflineAssetFallbackForFields(
    String title,
    String artist,
    String songId,
  ) {
    // Imported songs must not default to bundled folder assets — they use local audio cache
    if (songId.startsWith('spotify-') || songId.startsWith('itunes-')) {
      return '';
    }
    // A Tagalog/English/acoustic version is a different recording: never
    // substitute the bundled original for it.
    if (TrackEnrichmentService.versionTags(title).isNotEmpty) return '';
    final cleanT = _cleanSongTitle(title).toLowerCase();
    final cleanA = _normalizeKey(artist);

    // 1. Direct title AND artist match against bundled assets (never substitute a different song/artist)
    for (final entry in _bundledAssets.entries) {
      final key = entry.key;
      final expectedArtist = entry.value.artist;
      final titleMatches =
          cleanT == key ||
          (cleanT.isNotEmpty &&
              key.isNotEmpty &&
              (cleanT.contains(key) || key.contains(cleanT)));
      if (titleMatches) {
        // Enforce strict artist match so e.g. Simple Plan "Perfect" never matches Ed Sheeran "Perfect"
        if (cleanA.isNotEmpty &&
            (cleanA.contains(expectedArtist) ||
                expectedArtist.contains(cleanA))) {
          return entry.value.asset;
        }
      }
    }

    // 2. Exact title AND artist match against bundled sample songs
    for (final sample in SampleMusicData.sampleSongs) {
      final sampleT = _cleanSongTitle(sample.title).toLowerCase();
      final sampleA = _normalizeKey(sample.artist);
      final titleMatches =
          cleanT.isNotEmpty &&
          (cleanT == sampleT ||
              cleanT.contains(sampleT) ||
              sampleT.contains(cleanT));
      if (titleMatches && cleanA.isNotEmpty && sampleA.isNotEmpty) {
        if (cleanA.contains(sampleA) || sampleA.contains(cleanA)) {
          if (sample.audioUrl.isNotEmpty) return sample.audioUrl;
        }
      }
    }

    return '';
  }

  String _getOfflineAssetFallback(Song song) {
    return _getOfflineAssetFallbackForFields(song.title, song.artist, song.id);
  }

  Future<String> _extractAssetToFile(String assetPath) async {
    final cleanPath = assetPath
        .replaceFirst(RegExp(r'^asset:[/\\]*'), '')
        .replaceFirst(RegExp(r'^[/\\]+'), '');
    try {
      final offlineDir = await _getPrimaryOfflineDirectory();
      final sanitizedFileName = cleanPath.replaceAll(RegExp(r'[/\\]'), '_');
      final file = File(p.join(offlineDir.path, sanitizedFileName));
      if (!await file.exists() || await file.length() < 1000) {
        final data = await rootBundle.load(cleanPath);
        await file.writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          flush: true,
        );
      }
      return file.path;
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Primary asset extraction failed for $cleanPath: $e',
      );
      try {
        final tempDir = await getTemporaryDirectory();
        final sanitizedFileName = cleanPath.replaceAll(RegExp(r'[/\\]'), '_');
        final file = File(p.join(tempDir.path, sanitizedFileName));
        if (!await file.exists() || await file.length() < 1000) {
          final data = await rootBundle.load(cleanPath);
          await file.writeAsBytes(
            data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
            flush: true,
          );
        }
        return file.path;
      } catch (e2) {
        debugPrint('[MusicPlayerController] Temp asset extraction failed: $e2');
        return cleanPath;
      }
    }
  }

  Future<void> _preExtractBundledAssets() async {
    if (kIsWeb) return;
    try {
      for (final sample in SampleMusicData.sampleSongs) {
        if (sample.audioUrl.isNotEmpty &&
            sample.audioUrl.startsWith('assets/')) {
          await _extractAssetToFile(sample.audioUrl);
        }
      }
    } catch (e) {
      debugPrint('[MusicPlayerController] Pre-extraction error: $e');
    }
  }

  /// Whether playback should look for a fresher stream before loading.
  ///
  /// A live googlevideo URL only needs a fresh resolve once it has expired.
  /// Treating every googlevideo URL as stale made each hot-swap reload
  /// re-enrich the song, which queued another reload: an endless loop of play
  /// requests on a perfectly playable track.
  static bool _needsFreshStream(Song song) {
    if (song.title.toLowerCase().contains('lips of an angel')) return false;
    final url = song.audioUrl;
    final hasUsableGoogleVideo =
        url.contains('googlevideo.com') && !_isGoogleVideoExpired(url);
    return song.isSilentPlaceholder ||
        url.isEmpty ||
        song.isPreview ||
        (url.contains('googlevideo.com') && !hasUsableGoogleVideo) ||
        (url.toLowerCase().contains('.m3u8') &&
            !SoundCloudHlsDownloader.isHlsPlaylistUrl(url));
  }

  /// Records what the player is actually holding. Used by the hot-swap guard:
  /// a resolved source is only a "change" when it differs from this exact URL.
  void _markSourceLoaded(Song song) {
    _audioPlayerHasSource = true;
    _loadedSongId = song.id;
    _loadedAudioUrl = song.audioUrl;
    _loadedWasPreview = song.isPreview;
    // The native player is now initialized, so a mono preference restored from
    // disk (or toggled before the first load) can finally reach the processor.
    unawaited(_pushMonoSettingToJustAudio());
  }

  /// True when [url] points at a file on the device (not a remote stream or a
  /// bundled asset).
  static bool _isLocalAudioPath(String url) {
    if (url.isEmpty) return false;
    final lower = url.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return false;
    }
    if (lower.startsWith('assets/') || lower.startsWith('asset:/')) {
      return false;
    }
    return true;
  }

  /// Short, log-safe description of an audio source (no signed query strings).
  static String _audioSourceLabel(String url) {
    if (url.isEmpty) return 'none';
    final lower = url.toLowerCase();
    if (lower.startsWith('assets/') || lower.startsWith('asset:/')) {
      return 'asset';
    }
    if (lower.contains('.m3u8')) return 'hls';
    if (lower.contains('googlevideo.com')) return 'googlevideo';
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return 'http:${_hostOf(url)}';
    }
    return 'local:${p.basename(url)}';
  }

  static bool _audioSourceChanged(
    String previousAudioUrl,
    bool previousWasPreview,
    String newAudioUrl,
    bool newIsPreview,
  ) {
    // The same file on disk is not a source change, even when only the
    // preview flag differs. Reloading for that made a downloaded track
    // restart several times right after playback began.
    if (_isLocalAudioPath(previousAudioUrl) &&
        _isLocalAudioPath(newAudioUrl) &&
        p.basename(previousAudioUrl) == p.basename(newAudioUrl)) {
      return false;
    }
    return previousAudioUrl != newAudioUrl ||
        previousWasPreview != newIsPreview;
  }

  static bool _isGoogleVideoExpired(String url) {
    if (!url.contains('googlevideo.com')) return false;
    final uri = Uri.tryParse(url);
    if (uri == null) return true;
    final expireStr = uri.queryParameters['expire'];
    if (expireStr == null) return false;
    final expireEpoch = int.tryParse(expireStr);
    if (expireEpoch == null) return false;
    final expireTime = DateTime.fromMillisecondsSinceEpoch(expireEpoch * 1000);
    return DateTime.now().isAfter(
      expireTime.subtract(const Duration(minutes: 5)),
    );
  }

  DateTime? _lastOnlineCheck;
  bool _cachedOnline = true;
  Future<bool>? _onlineProbeInFlight;

  /// Test seam for deterministic reachability without real network probes.
  @visibleForTesting
  static Future<bool> Function()? debugDeviceOnlineOverride;

  /// Reachability probe for the playback path.
  ///
  /// Reachability verdict with a *short* negative cache.
  ///
  /// A success is trusted for 20s. A failure is only trusted for 2s: the old
  /// code cached `false` for a full 20s after a single 1.2s DNS timeout, so
  /// one slow resolver made the player believe it was offline for the entire
  /// recovery window. Every online fallback (fresh enrichment, stream
  /// re-resolve, `_handleAudioLoadFailure`) was skipped because of it, which
  /// is what left the track muted with a frozen progress slider and a frozen
  /// lyrics tracker. Concurrent callers still share a single in-flight probe.
  Future<bool> _isDeviceOnline() {
    final override = debugDeviceOnlineOverride;
    if (override != null) return override();
    final last = _lastOnlineCheck;
    if (last != null) {
      final ttl = _cachedOnline
          ? const Duration(seconds: 20)
          : const Duration(seconds: 2);
      if (DateTime.now().difference(last) < ttl) {
        return Future<bool>.value(_cachedOnline);
      }
    }
    final inFlight = _onlineProbeInFlight;
    if (inFlight != null) return inFlight;

    final probe = _probeReachability();
    _onlineProbeInFlight = probe;
    return probe.whenComplete(() => _onlineProbeInFlight = null);
  }

  /// Probes DNS *and* plain HTTP in parallel and reports online as soon as
  /// either answers.
  ///
  /// A DNS-only check false-negatives on mobile networks where the resolver
  /// is slow or `dns.google` is unreachable while normal HTTP works fine, and
  /// that false negative used to be cached long enough to disable playback
  /// recovery. Only when both probes fail is the device reported offline,
  /// bounded to roughly 2.5s.
  Future<bool> _probeReachability() async {
    final now = DateTime.now();
    if (kIsWeb) {
      // `InternetAddress.lookup` is unavailable on the web and the native
      // HTTP probes (Google/Spotify) do not send CORS headers, so every probe
      // failed and downloads were skipped as "offline". `navigator.onLine`
      // (exposed through connectivity_plus) is the only reliable signal.
      var ok = true;
      try {
        final results = await Connectivity().checkConnectivity();
        ok =
            results.isNotEmpty &&
            results.any((r) => r != ConnectivityResult.none);
      } catch (_) {
        // Never report offline because the probe itself failed.
        ok = true;
      }
      _cachedOnline = ok;
      _lastOnlineCheck = now;
      debugPrint('[MusicDiag] web connectivity probe: online=$ok');
      return ok;
    }
    var ok = false;
    try {
      // Start every probe eagerly instead of wrapping each one in
      // `Future<bool>(() async ...)`. That wrapper schedules a zero-duration
      // timer per probe, which widget tests reported as "a timer is still
      // pending" once the tree was disposed. A `.timeout` on the DNS lookup
      // leaked the same way whenever an HTTP probe answered first: the timer
      // survived until the resolver finished. The HTTP probes below already
      // bound the whole check, so DNS needs no timeout of its own.
      ok = await _firstSuccess(<Future<bool>>[
        _probeDns(),
        _probeHttp(
          Uri.parse('http://connectivitycheck.gstatic.com/generate_204'),
          useHead: false,
        ),
        // Hosts this app really needs. Some carriers and Wi-Fi networks block
        // Google's check hosts while Spotify/iTunes work, so a Google-only
        // probe reported "offline" on a perfectly usable connection.
        _probeHttp(Uri.parse('https://itunes.apple.com/')),
        _probeHttp(Uri.parse('https://open.spotify.com/')),
      ]);
    } catch (_) {
      ok = false;
    }
    _cachedOnline = ok;
    _lastOnlineCheck = now;
    return ok;
  }

  static Future<bool> _probeDns() async {
    final res = await InternetAddress.lookup('dns.google');
    return res.isNotEmpty && res.first.rawAddress.isNotEmpty;
  }

  /// Any HTTP answer (even a 4xx or redirect) proves the network is up.
  static Future<bool> _probeHttp(Uri uri, {bool useHead = true}) async {
    final res = useHead
        ? await http
              .head(
                uri,
                headers: {
                  'User-Agent': TrackEnrichmentService.browserUserAgent,
                },
              )
              .timeout(const Duration(milliseconds: 2500))
        : await http
              .get(
                uri,
                headers: {
                  'User-Agent': TrackEnrichmentService.browserUserAgent,
                },
              )
              .timeout(const Duration(milliseconds: 2500));
    return res.statusCode > 0 && res.statusCode < 500;
  }

  /// Completes with `true` as soon as any probe succeeds, and with `false`
  /// only after every probe has failed.
  static Future<bool> _firstSuccess(List<Future<bool>> probes) {
    var pending = probes.length;
    final completer = Completer<bool>();
    void settle(bool value) {
      if (value) {
        if (!completer.isCompleted) completer.complete(true);
      } else {
        pending -= 1;
        if (pending == 0 && !completer.isCompleted) completer.complete(false);
      }
    }

    for (final probe in probes) {
      probe.then(settle, onError: (_) => settle(false));
    }
    return completer.future;
  }

  /// Drops invented placeholder lyrics that older builds saved to the
  /// database. Kept, they looked like real synced lyrics, so the lyrics sheet
  /// never looked the real ones up and the highlight sat on a fake timeline.
  static List<String> _withoutPlaceholderLyrics(List<String> lines) {
    if (Song.hasPlaceholderLyrics(lines)) return <String>[];
    return lines;
  }

  List<String> _ensureOfflineLyrics(Song song) {
    if (Song.hasPlaceholderLyrics(song.lyrics)) {
      song.lyrics = const [];
    }
    if (song.lyrics.isNotEmpty) return song.lyrics;
    // Check if a matched bundled track has genuine lyrics.
    final cleanT = _cleanSongTitle(song.title).toLowerCase();
    for (final sample in SampleMusicData.bundledTracks) {
      final sampleT = _cleanSongTitle(sample.title).toLowerCase();
      if (cleanT.isNotEmpty &&
          (cleanT == sampleT ||
              cleanT.contains(sampleT) ||
              sampleT.contains(cleanT))) {
        // Same title is not enough: another artist's "Perfect" must not get
        // Ed Sheeran's lyrics.
        final a = _normalizeKey(song.artist);
        final sa = _normalizeKey(sample.artist);
        final sameArtist =
            a.isNotEmpty && sa.isNotEmpty && (a.contains(sa) || sa.contains(a));
        if (sample.lyrics.isNotEmpty && sameArtist) {
          song.lyrics = List<String>.from(sample.lyrics);
          return song.lyrics;
        }
      }
    }
    // Never invent placeholder lyrics: an empty list makes the lyrics views
    // look up the real ones (or say they are unavailable).
    return song.lyrics;
  }

  @visibleForTesting
  String getOfflineAssetFallbackForTesting(Song song) =>
      _getOfflineAssetFallback(song);

  @visibleForTesting
  Future<void> cachePlaybackMetadataForTesting(Song song, Directory cacheDir) =>
      _cachePlaybackMetadata(song, cacheDir);

  @visibleForTesting
  List<String> ensureOfflineLyricsForTesting(Song song) =>
      _ensureOfflineLyrics(song);

  /// Simulates the audio player finishing the current song. Used by tests to
  /// verify that duplicate completion signals advance exactly one track.
  @visibleForTesting
  void handleSongCompleteForTesting() => _onSongComplete();

  /// Applies an enrichment result without network access. Used by tests to
  /// verify that background resolution never starts playback by itself.
  @visibleForTesting
  bool applyEnrichmentForTesting(Song song, TrackEnrichment enrichment) =>
      _applyEnrichment(song, enrichment);

  /// Guards the hot-swap loop: a usable, unexpired googlevideo stream must not
  /// trigger another enrichment pass on every play attempt.
  @visibleForTesting
  static bool needsFreshStreamForTesting(Song song) => _needsFreshStream(song);

  /// Guards the hot-swap loop: re-applying an identical stream is a no-op.
  @visibleForTesting
  static bool audioSourceChangedForTesting({
    required String previousAudioUrl,
    required bool previousWasPreview,
    required String newAudioUrl,
    required bool newIsPreview,
  }) => _audioSourceChanged(
    previousAudioUrl,
    previousWasPreview,
    newAudioUrl,
    newIsPreview,
  );

  /// Keeps the temporary playback cache inside the user's cache limit.
  ///
  /// Called after playback caching adds files. Only temporary cache files are
  /// removed; permanent offline downloads stay untouched. The track playing
  /// now ([currentSongId]) is protected so its audio is never evicted.
  Future<void> _enforcePlaybackCacheLimit(String currentSongId) async {
    if (kIsWeb) return;
    try {
      const defaultLimitMb = 1024;
      final raw = await LocalDatabase.instance.getSetting('cache_limit_mb');
      final limitMb = int.tryParse(raw ?? '') ?? defaultLimitMb;
      if (limitMb <= 0) return;
      final freed = await LocalDatabase.enforceLocalAudioCacheLimit(
        limitBytes: limitMb * 1024 * 1024,
        protectSongId: currentSong?.id ?? currentSongId,
      );
      if (freed > 0) {
        debugPrint(
          '[MusicPlayerController] Cache limit ${limitMb}MB evicted $freed '
          'bytes',
        );
      }
    } catch (e) {
      debugPrint('[MusicPlayerController] cache limit error: $e');
    }
  }

  Future<void> _cacheAudioOffline(Song song) async {
    // Playback caching is temporary and separate from explicit downloads.

    // Web caches via browser Cache API (WebOfflineAudioStore).
    if (kIsWeb) {
      final streamingStore = _webStreamingAudioStore;
      if (streamingStore == null) return;
      await _hydrateWebAudioStore(streamingStore);
      await _cachePlaybackMetadataOnWeb(song, streamingStore);

      // A browser download already lives in the permanent audio Cache API.
      // Keep only artwork/metadata in the temporary playback cache; copying
      // the downloaded audio again would defeat the separate-storage model.
      final downloadStore = _webAudioStore;
      var hasPersistentAudio = false;
      if (downloadStore != null) {
        await _hydrateWebAudioStore(downloadStore);
        if (downloadStore.has(song.id)) {
          hasPersistentAudio = await downloadStore.verifyExists(song.id);
        }
      }
      if (hasPersistentAudio) return;

      unawaited(
        _downloadSongOnWeb(
          song,
          allowPreviewFallback: true,
          targetStore: streamingStore,
          markAsDownloaded: false,
          cacheDuringPlayback: true,
        ),
      );
      return;
    }

    final cacheDir = await _getStreamingCacheDirectory();
    // A downloaded track already has its audio in permanent storage. Cache
    // only the small playback extras here so the Local Audio Cache reflects
    // played tracks without duplicating the downloaded audio.
    await _cachePlaybackMetadata(song, cacheDir);

    // 1. Check if a valid local offline file already exists
    final cached = await _findCachedAudioFile(song.id);
    if (cached != null) {
      if (!await _isCompleteOfflineFile(song.id, cached)) {
        try {
          await cached.delete();
        } catch (_) {}
        _invalidateOfflineLookup(song.id);
      } else {
        if (song.audioUrl != cached.path) {
          song.audioUrl = cached.path;
          song.isPreview = false;
          song.isYouTubeAudio = false;
          _syncSongPathToQueueAndDb(song);
          notifyListeners();
        }
        return;
      }
    }

    if (SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) {
      if (await _materializeHlsAudio(song)) return;
    }

    if (_cachingIds.contains(song.id)) return;
    _cachingIds.add(song.id);

    try {
      String urlToDownload = song.audioUrl;

      // If the URL is empty or expired, resolve fresh full or preview stream
      if (urlToDownload.isEmpty ||
          urlToDownload.toLowerCase().contains('.m3u8') ||
          _isGoogleVideoExpired(urlToDownload) ||
          (song.isPreview && !urlToDownload.contains('googlevideo.com'))) {
        try {
          final enrichment = await _enrichment.enrichTrack(
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            previewFallbackOnly: false,
            allowPreviewFallback: false,
            prioritizeYouTube: true,
            youtubeOnly: _requiresStrictYouTube(song),
            preferredBitrateKbps: effectiveDownloadQualityKbps,
          );
          if (enrichment.hasAudio &&
              enrichment.previewUrl != null &&
              enrichment.previewUrl!.startsWith('http')) {
            if (enrichment.isHlsAudio) {
              _applyEnrichment(song, enrichment);
              if (await _materializeHlsAudio(song)) return;
              urlToDownload = song.audioUrl;
            } else if (!enrichment.previewUrl!.toLowerCase().contains(
              '.m3u8',
            )) {
              urlToDownload = enrichment.previewUrl!;
              _applyEnrichment(song, enrichment);
            }
          }
        } catch (_) {}
      }

      if (urlToDownload.isEmpty ||
          urlToDownload.toLowerCase().contains('.m3u8') ||
          (!urlToDownload.startsWith('http://') &&
              !urlToDownload.startsWith('https://'))) {
        return;
      }

      final tempFile = File(p.join(cacheDir.path, '${song.id}.tmp'));
      var downloadUrl = urlToDownload;
      var cachedOk = false;
      String? contentType;

      for (var attempt = 0; attempt < 2 && !cachedOk; attempt++) {
        final isGoogleVideo = downloadUrl.contains('googlevideo.com');
        final result = await _downloadToCacheFile(
          song: song,
          url: downloadUrl,
          tempFile: tempFile,
          isGoogleVideo: isGoogleVideo,
        );
        cachedOk = result.ok;
        contentType = result.contentType;
        if (cachedOk) break;

        if ((result.statusCode == 403 || result.statusCode == 429) &&
            isGoogleVideo) {
          _enrichment.noteGooglevideoThrottle();
        }
        if (attempt == 0) {
          // A googlevideo URL that was valid for the player can still reject a
          // second request (throttled binding). Resolve a fresh stream once so
          // Playback caching does not silently stay at 0 MB.
          final refresh = await _freshCacheUrl(song);
          if (refresh.materialized) break;
          final fresh = refresh.url;
          if (fresh != null && fresh != downloadUrl) {
            _logDiag(
              'cache retry with a freshly resolved stream '
              '(${result.statusCode})',
              song: song,
            );
            downloadUrl = fresh;
            continue;
          }
        }
        debugPrint(
          '[MusicPlayerController] Cache rejected (${result.statusCode}) for ${song.title}',
        );
      }

      if (cachedOk) {
        final downloadedBytes = await tempFile.length();
        final ext = _audioExtensionForUrl(
          downloadUrl,
          contentType: contentType,
        );
        final targetFile = File(p.join(cacheDir.path, '${song.id}$ext'));
        if (await targetFile.exists()) {
          try {
            await targetFile.delete();
          } catch (_) {}
        }
        try {
          await tempFile.rename(targetFile.path);
        } catch (_) {
          await tempFile.copy(targetFile.path);
          try {
            await tempFile.delete();
          } catch (_) {}
        }
        _invalidateOfflineLookup(song.id);
        LocalDatabase.notifyAudioCacheChanged();

        song.audioUrl = targetFile.path;
        song.isPreview = false;
        song.isYouTubeAudio = false;
        _syncSongPathToQueueAndDb(song);
        _locatingStatusVersion++;
        notifyListeners();
        debugPrint(
          '[MusicPlayerController] Successfully cached ${song.title} ($downloadedBytes bytes) to streaming cache: ${targetFile.path}',
        );

        // Persist to local SQLite database so offline playback works
        unawaited(
          LocalDatabase.instance
              .updateImportedSong(
                id: song.id,
                audioUrl: targetFile.path,
                isPreview: false,
                isYouTubeAudio: false,
                durationMs: song.duration.inMilliseconds,
                imageUrl: song.imageUrl,
                lyrics: song.lyrics,
              )
              .catchError((e) {
                debugPrint(
                  '[MusicPlayerController] updateImportedSong error: $e',
                );
              }),
        );

        // Also cache artwork locally if available
        if (song.imageUrl.startsWith('http')) {
          try {
            final artTarget = File(p.join(cacheDir.path, '${song.id}.jpg'));
            if (!artTarget.existsSync()) {
              final artResp = await http
                  .get(Uri.parse(song.imageUrl))
                  .timeout(const Duration(seconds: 15));
              if (artResp.statusCode == 200 && artResp.bodyBytes.isNotEmpty) {
                await artTarget.writeAsBytes(artResp.bodyBytes, flush: true);
                _invalidateOfflineLookup(song.id, artwork: true);
                LocalDatabase.notifyAudioCacheChanged();
              }
            }
          } catch (_) {}
        }
        // Playback caching just added files: enforce the cache limit while
        // protecting the track that is actually playing.
        unawaited(_enforcePlaybackCacheLimit(currentSong?.id ?? ''));
      } else {
        if (await tempFile.exists()) {
          try {
            await tempFile.delete();
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Offline cache error for ${song.title}: $e',
      );
    } finally {
      _cachingIds.remove(song.id);
    }
  }

  /// Stores the non-audio playback data for one track in the temporary cache.
  ///
  /// The file names are derived from the song id, so replaying a track updates
  /// the same metadata/artwork files instead of adding another copy. This is
  /// intentionally separate from the downloaded audio file: a permanent
  /// offline download should never be duplicated into the playback cache.
  Future<void> _cachePlaybackMetadata(Song song, Directory cacheDir) async {
    try {
      if (!await cacheDir.exists()) {
        await cacheDir.create(recursive: true);
      }

      var changed = false;
      final metadataFile = File(
        p.join(cacheDir.path, '${song.id}.metadata.json'),
      );
      final metadata = jsonEncode({
        'id': song.id,
        'title': song.title,
        'artist': song.artist,
        'album': song.album,
        'genre': song.genre,
        'durationMs': song.duration.inMilliseconds,
        'plays': song.plays,
        'lyrics': song.lyrics,
        'imageUrl': song.imageUrl,
        'isExplicit': song.isExplicit,
      });
      var existingMetadata = '';
      try {
        existingMetadata = await metadataFile.readAsString();
      } catch (_) {}
      if (existingMetadata != metadata) {
        await metadataFile.writeAsString(metadata, flush: true);
        changed = true;
      }

      final imageUrl = song.imageUrl.trim();
      if (imageUrl.isNotEmpty) {
        final artworkFile = File(p.join(cacheDir.path, '${song.id}.jpg'));
        final artworkIsUsable =
            await artworkFile.exists() && await artworkFile.length() > 100;
        if (!artworkIsUsable) {
          List<int>? bytes;
          final lowerImageUrl = imageUrl.toLowerCase();
          if (lowerImageUrl.startsWith('http://') ||
              lowerImageUrl.startsWith('https://')) {
            try {
              final response = await http
                  .get(Uri.parse(imageUrl))
                  .timeout(const Duration(seconds: 15));
              if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
                bytes = response.bodyBytes;
              }
            } catch (_) {}
          } else {
            try {
              final source = imageUrl.startsWith('file://')
                  ? File.fromUri(Uri.parse(imageUrl))
                  : File(imageUrl);
              if (await source.exists() && await source.length() > 100) {
                bytes = await source.readAsBytes();
              }
            } catch (_) {}
          }
          if (bytes != null && bytes.isNotEmpty) {
            await artworkFile.writeAsBytes(bytes, flush: true);
            _invalidateOfflineLookup(song.id, artwork: true);
            changed = true;
          }
        }
      }

      if (changed) LocalDatabase.notifyAudioCacheChanged();
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Playback metadata cache error for ${song.title}: $e',
      );
    }
  }

  /// Stores artwork and metadata in the browser's temporary playback cache.
  ///
  /// Cache API entries are keyed by track id and asset name, so replaying a
  /// track replaces the same metadata entry and reuses the same artwork entry.
  /// The downloaded audio remains in the separate persistent audio cache.
  Future<void> _cachePlaybackMetadataOnWeb(
    Song song,
    WebOfflineAudioStore store,
  ) async {
    try {
      final metadata = utf8.encode(
        jsonEncode({
          'id': song.id,
          'title': song.title,
          'artist': song.artist,
          'album': song.album,
          'genre': song.genre,
          'durationMs': song.duration.inMilliseconds,
          'plays': song.plays,
          'lyrics': song.lyrics,
          'imageUrl': song.imageUrl,
          'isExplicit': song.isExplicit,
        }),
      );
      await store.saveAuxiliary(
        song.id,
        'metadata.json',
        metadata,
        contentType: 'application/json',
      );

      final imageUrl = song.imageUrl.trim();
      if (imageUrl.isEmpty || await store.hasAuxiliary(song.id, 'artwork')) {
        return;
      }
      final lowerImageUrl = imageUrl.toLowerCase();
      if (!lowerImageUrl.startsWith('http://') &&
          !lowerImageUrl.startsWith('https://')) {
        return;
      }
      try {
        final response = await http
            .get(Uri.parse(imageUrl))
            .timeout(const Duration(seconds: 15));
        if (response.statusCode != 200 || response.bodyBytes.isEmpty) return;
        await store.saveAuxiliary(
          song.id,
          'artwork',
          response.bodyBytes,
          contentType: response.headers['content-type'] ?? 'image/jpeg',
        );
      } catch (_) {}
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Web playback metadata cache error for ${song.title}: $e',
      );
    }
  }

  /// Streams [url] into [tempFile] and reports progress to the Settings cache
  /// counter while the bytes are still arriving.
  Future<({bool ok, int statusCode, String? contentType})>
  _downloadToCacheFile({
    required Song song,
    required String url,
    required File tempFile,
    required bool isGoogleVideo,
  }) async {
    final userAgent = isGoogleVideo
        ? TrackEnrichmentService.ytAndroidUserAgent
        : TrackEnrichmentService.browserUserAgent;

    final request = http.Request('GET', Uri.parse(url));
    request.headers['User-Agent'] = userAgent;
    request.headers['Accept'] = '*/*';
    if (!isGoogleVideo) {
      request.headers['Range'] = 'bytes=0-';
    }

    final client = http.Client();
    try {
      final streamedResponse = await client
          .send(request)
          .timeout(const Duration(seconds: 50));
      final contentType = streamedResponse.headers['content-type'];
      if (streamedResponse.statusCode != 200 &&
          streamedResponse.statusCode != 206) {
        try {
          await streamedResponse.stream.drain<void>();
        } catch (_) {}
        return (
          ok: false,
          statusCode: streamedResponse.statusCode,
          contentType: contentType,
        );
      }

      final sink = tempFile.openWrite();
      var lastNotify = DateTime.now();
      try {
        await for (final chunk in streamedResponse.stream) {
          sink.add(chunk);
          final now = DateTime.now();
          if (now.difference(lastNotify) >= const Duration(seconds: 2)) {
            lastNotify = now;
            // Let the Settings "Local Audio Cache" counter grow while the
            // track is still downloading instead of only at completion.
            LocalDatabase.notifyAudioCacheChanged();
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      final length = await tempFile.length();
      return (
        ok: length >= _minimumAudioFileBytes,
        statusCode: streamedResponse.statusCode,
        contentType: contentType,
      );
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Cache download failed for ${song.title}: $e',
      );
      return (ok: false, statusCode: -1, contentType: null);
    } finally {
      client.close();
    }
  }

  /// Resolves one fresh full-track URL after a throttled cache download.
  ///
  /// Googlevideo URLs are bound to the request that resolved them; a second
  /// request can be rejected even while the player keeps streaming fine.
  Future<({String? url, bool materialized})> _freshCacheUrl(
    Song song, {
    bool persistent = false,
  }) async {
    try {
      final enrichment = await _enrichment.enrichTrack(
        title: song.title,
        artist: song.artist,
        album: song.album,
        duration: song.duration,
        previewFallbackOnly: false,
        allowPreviewFallback: false,
        prioritizeYouTube: true,
        youtubeOnly: _requiresStrictYouTube(song),
        preferredBitrateKbps: effectiveDownloadQualityKbps,
      );
      final url = enrichment.previewUrl;
      if (url != null &&
          url.startsWith('http') &&
          !url.toLowerCase().contains('.m3u8')) {
        return (url: url, materialized: false);
      }
      if (enrichment.isHlsAudio) {
        _applyEnrichment(song, enrichment);
        final saved = await _materializeHlsAudio(song, persistent: persistent);
        return (url: null, materialized: saved);
      }
    } catch (_) {}
    return (url: null, materialized: false);
  }

  void _syncSongPathToQueueAndDb(Song song) {
    for (final s in _allSongs) {
      if (s.id == song.id) {
        s.audioUrl = song.audioUrl;
        s.isPreview = song.isPreview;
        s.isYouTubeAudio = song.isYouTubeAudio;
        s.duration = song.duration;
      }
    }
    for (final s in _queue) {
      if (s.id == song.id) {
        s.audioUrl = song.audioUrl;
        s.isPreview = song.isPreview;
        s.isYouTubeAudio = song.isYouTubeAudio;
        s.duration = song.duration;
      }
    }
    if (_isDownloadableCatalogId(song.id) || song.id.startsWith('discovery-')) {
      try {
        final dbAudioUrl =
            song.audioUrl.toLowerCase().contains('.m3u8') ||
                SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)
            ? ''
            : song.audioUrl;
        unawaited(
          LocalDatabase.instance
              .updateImportedSong(
                id: song.id,
                audioUrl: dbAudioUrl,
                isPreview: song.isPreview,
                isYouTubeAudio: song.isYouTubeAudio,
                durationMs: song.duration.inMilliseconds,
                imageUrl: song.imageUrl,
                lyrics: song.lyrics,
              )
              .catchError((_) {}),
        );
      } catch (_) {}
    }
  }

  /// Copies a complete temporary playback-cache file into the permanent
  /// downloads directory and records it as the song's offline source.
  Future<bool> _promoteCachedAudioToPersistent(
    Song song, {
    File? source,
  }) async {
    if (kIsWeb) return false;
    final cached = source ?? await _findCachedAudioFile(song.id);
    if (cached == null || !cached.existsSync() || cached.lengthSync() < 1024) {
      return false;
    }
    try {
      final persistentDir = await _getPersistentOfflineDirectory();
      final targetFile = _isPersistentDownloadPath(cached.path)
          ? cached
          : File(
              p.join(
                persistentDir.path,
                '${song.id}${p.extension(cached.path)}',
              ),
            );
      if (!identical(targetFile, cached) &&
          (!targetFile.existsSync() || targetFile.lengthSync() < 1024)) {
        await cached.copy(targetFile.path);
      }
      _invalidateOfflineLookup(song.id);
      _downloadedSongIds.add(song.id);
      song.audioUrl = targetFile.path;
      song.isPreview = false;
      song.isYouTubeAudio = false;
      _syncSongPathToQueueAndDb(song);
      LocalDatabase.notifyAudioCacheChanged();
      final db = LocalDatabase.instance;
      await db.ensureImportedSong(
        id: song.id,
        title: song.title,
        artist: song.artist,
        album: song.album,
        durationMs: song.duration.inMilliseconds,
        imageUrl: song.imageUrl,
        lyrics: song.lyrics,
        genre: song.genre,
        isPreview: false,
        isYouTubeAudio: false,
        youtubeVideoId: song.youtubeVideoId,
        isExplicit: song.isExplicit,
      );
      await db.updateImportedSong(
        id: song.id,
        audioUrl: targetFile.path,
        isPreview: false,
        isYouTubeAudio: false,
        durationMs: song.duration.inMilliseconds,
        imageUrl: song.imageUrl,
        lyrics: song.lyrics,
      );
      _locatingStatusVersion++;
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Downloads a song to the local offline directory for permanent offline playback.
  /// Resolves the stream if needed, saves audio and artwork, and updates local database.
  ///
  /// Full tracks only by default: preview clips are not stored as permanent
  /// downloads. Set [allowPreviewFallback] only when a caller explicitly
  /// accepts a 30-second clip.
  Future<bool> downloadSong(
    Song song, {
    bool allowPreviewFallback = false,
  }) async {
    // Browsers have no writable app directory: store the track in the Cache
    // API so it can be replayed from a `blob:` URL while offline.
    if (kIsWeb) {
      return _downloadSongOnWeb(
        song,
        allowPreviewFallback: allowPreviewFallback,
      );
    }

    // 1. Check if a valid local offline file already exists. If a persistent
    // HLS publish is still in flight, wait for its outcome before adopting the
    // file so a v8 discard cannot delete an already-reported download.
    var cached = await _findCachedAudioFile(song.id);
    if (cached != null &&
        _isPersistentDownloadPath(cached.path) &&
        _publishingHlsPaths.contains(_normalizeCachePath(cached.path))) {
      await _waitForInFlightHlsPublish(song.id);
      cached = await _findCachedAudioFile(song.id);
    }
    if (cached != null && cached.existsSync()) {
      if (await _isCompleteOfflineFile(song.id, cached)) {
        // If file is only in temporary streaming cache, promote it to persistent offline downloads.
        // Never report download success with a temporary path if promotion failed (e.g. purged by v8).
        if (!_isPersistentDownloadPath(cached.path)) {
          if (await _promoteCachedAudioToPersistent(song, source: cached)) {
            return true;
          }
          _invalidateOfflineLookup(song.id);
        } else {
          _downloadedSongIds.add(song.id);
          if (song.audioUrl != cached.path) {
            song.audioUrl = cached.path;
            song.isPreview = false;
            song.isYouTubeAudio = false;
            _syncSongPathToQueueAndDb(song);
            notifyListeners();
          }
          return true;
        }
      } else {
        try {
          await cached.delete();
        } catch (_) {}
        _invalidateOfflineLookup(song.id);
      }
    }

    // A quarantined remote stream cannot produce a permanent download. Local
    // files were handled above; a manual retry clears the marker first.
    await _abandonedRemoteLoaded;
    if (_abandonedRemoteIds.contains(song.id)) {
      _logDiag('downloadSong skipped: remote stream quarantined', song: song);
      return false;
    }

    // Don't download over mobile data unless the user allowed it.
    if (!await _mayDownloadNow()) {
      _logDiag('downloadSong skipped: on mobile data', song: song);
      return false;
    }

    // Everything below resolves a remote stream. Without a connection the
    // automatic download workers used to fire a full provider chain per track
    // on every offline launch (dozens of doomed DNS lookups) instead of
    // leaving the rows queued for the next online session.
    if (!await _isDeviceOnline()) {
      _logDiag('downloadSong skipped: offline', song: song);
      return false;
    }

    // An HLS playlist is a full-length stream that has to be materialised
    // before it can be stored (as a file, with or without persistence).
    if (SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) {
      if (await _materializeHlsAudio(song, persistent: true)) return true;
    }

    if (_cachingIds.contains(song.id)) return false;
    _cachingIds.add(song.id);
    notifyListeners();

    try {
      final offlineDir = await _getPersistentOfflineDirectory();
      var urlToDownload = song.audioUrl;
      var previewOnly = song.isPreview;

      // Reuse the controller's shared enrichment pass so a download and a
      // concurrent playback/radio lookup never resolve the same track twice
      // (duplicate searches were a major source of YouTube throttling).
      if (_needsFreshDownloadUrl(song, urlToDownload)) {
        try {
          await _ensureEnrichment(
            song,
            fastImport: true,
            preferredBitrateKbps: effectiveDownloadQualityKbps,
          ).timeout(const Duration(seconds: 45));
        } catch (_) {}
        urlToDownload = song.audioUrl;
        previewOnly = song.isPreview;
        if (SoundCloudHlsDownloader.isHlsPlaylistUrl(urlToDownload)) {
          if (await _materializeHlsAudio(song, persistent: true)) return true;
          urlToDownload = song.audioUrl;
          previewOnly = song.isPreview;
        }
        if (!kIsWeb &&
            _isLocalAudioPath(urlToDownload) &&
            File(urlToDownload).existsSync() &&
            await _promoteCachedAudioToPersistent(
              song,
              source: File(urlToDownload),
            )) {
          return true;
        }
      }

      // Preview fallback is opt-in only. Catalog downloads stay full-track so
      // a 30s clip is never stored as if it were a permanent download.
      if (_needsFreshDownloadUrl(song, urlToDownload) && allowPreviewFallback) {
        try {
          final enrichment = await _enrichment.enrichTrack(
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            previewFallbackOnly: true,
            allowPreviewFallback: true,
            prioritizeYouTube: true,
            youtubeOnly: _requiresStrictYouTube(song),
            preferredBitrateKbps: effectiveDownloadQualityKbps,
          );
          if (enrichment.hasAudio &&
              enrichment.previewUrl != null &&
              !enrichment.previewUrl!.toLowerCase().contains('.m3u8') &&
              enrichment.previewUrl!.startsWith('http')) {
            urlToDownload = enrichment.previewUrl!;
            previewOnly = !enrichment.isFullTrack;
          }
        } catch (_) {}
      }

      // Never persist a 30-second clip as a permanent download unless the
      // caller explicitly opted in. This also covers previews that were
      // already attached with a live googlevideo URL before the download.
      if (previewOnly && !allowPreviewFallback) {
        _logDiag(
          'downloadSong skipped: only a preview stream is available',
          song: song,
        );
        return false;
      }

      if (urlToDownload.isEmpty ||
          urlToDownload.toLowerCase().contains('.m3u8') ||
          (!urlToDownload.startsWith('http://') &&
              !urlToDownload.startsWith('https://'))) {
        _logDiag('downloadSong skipped: no playable stream URL', song: song);
        return false;
      }

      var downloadUrl = urlToDownload;
      final tempFile = File(p.join(offlineDir.path, '${song.id}.tmp'));
      // Googlevideo URLs are bound to the IP that resolved them (mobile vs
      // Wi-Fi). A 403/429 on a still-unexpired URL means re-resolve once.
      for (var attempt = 0; attempt < 2; attempt++) {
        final isGoogleVideo = downloadUrl.contains('googlevideo.com');
        final userAgent = isGoogleVideo
            ? TrackEnrichmentService.ytAndroidUserAgent
            : TrackEnrichmentService.browserUserAgent;

        final uri = Uri.parse(downloadUrl);
        final request = http.Request('GET', uri);
        request.headers['User-Agent'] = userAgent;
        request.headers['Accept'] = '*/*';
        if (!isGoogleVideo) {
          request.headers['Range'] = 'bytes=0-';
        }

        final client = http.Client();
        try {
          final streamedResponse = await client
              .send(request)
              .timeout(const Duration(seconds: 50));
          if (streamedResponse.statusCode == 200 ||
              streamedResponse.statusCode == 206) {
            final sink = tempFile.openWrite();
            try {
              await streamedResponse.stream
                  .timeout(const Duration(seconds: 30))
                  .pipe(sink);
              await sink.flush();
              await sink.close();
            } catch (_) {
              try {
                await sink.close();
              } catch (_) {}
              rethrow;
            }

            final downloadedBytes = await tempFile.length();
            if (downloadedBytes >= _minimumAudioFileBytes) {
              final ext = _audioExtensionForUrl(
                downloadUrl,
                contentType: streamedResponse.headers['content-type'],
              );
              final targetFile = File(
                p.join(offlineDir.path, '${song.id}$ext'),
              );
              if (await targetFile.exists()) {
                try {
                  await targetFile.delete();
                } catch (_) {}
              }
              try {
                await tempFile.rename(targetFile.path);
              } catch (_) {
                await tempFile.copy(targetFile.path);
                try {
                  await tempFile.delete();
                } catch (_) {}
              }
              _invalidateOfflineLookup(song.id);
              _downloadedSongIds.add(song.id);
              LocalDatabase.notifyAudioCacheChanged();

              song.audioUrl = targetFile.path;
              song.isPreview = previewOnly;
              song.isYouTubeAudio = false;
              _syncSongPathToQueueAndDb(song);
              _locatingStatusVersion++;
              notifyListeners();
              debugPrint(
                '[MusicPlayerController] Successfully downloaded ${song.title} ($downloadedBytes bytes) to: ${targetFile.path}',
              );

              // Persist to local SQLite before reporting success. Radio and
              // discovery tracks may not have a row yet, so insert first and
              // then point that row at the downloaded file.
              try {
                final db = LocalDatabase.instance;
                await db.ensureImportedSong(
                  id: song.id,
                  title: song.title,
                  artist: song.artist,
                  album: song.album,
                  durationMs: song.duration.inMilliseconds,
                  imageUrl: song.imageUrl,
                  lyrics: song.lyrics,
                  genre: song.genre,
                  isPreview: song.isPreview,
                  isYouTubeAudio: false,
                  youtubeVideoId: song.youtubeVideoId,
                  isExplicit: song.isExplicit,
                );
                await db.updateImportedSong(
                  id: song.id,
                  audioUrl: targetFile.path,
                  isPreview: song.isPreview,
                  isYouTubeAudio: false,
                  youtubeVideoId: song.youtubeVideoId.isNotEmpty
                      ? song.youtubeVideoId
                      : null,
                  durationMs: song.duration.inMilliseconds,
                  imageUrl: song.imageUrl,
                  lyrics: song.lyrics,
                );
              } catch (e) {
                debugPrint(
                  '[MusicPlayerController] persist download error: $e',
                );
              }

              // Also cache artwork locally if available
              if (song.imageUrl.startsWith('http')) {
                try {
                  final artTarget = File(
                    p.join(offlineDir.path, '${song.id}.jpg'),
                  );
                  if (!artTarget.existsSync()) {
                    final artResp = await http
                        .get(Uri.parse(song.imageUrl))
                        .timeout(const Duration(seconds: 15));
                    if (artResp.statusCode == 200 &&
                        artResp.bodyBytes.isNotEmpty) {
                      await artTarget.writeAsBytes(
                        artResp.bodyBytes,
                        flush: true,
                      );
                      _invalidateOfflineLookup(song.id, artwork: true);
                      LocalDatabase.notifyAudioCacheChanged();
                    }
                  }
                } catch (_) {}
              }
              return true;
            }
            try {
              await tempFile.delete();
            } catch (_) {}
            return false;
          }

          debugPrint(
            '[MusicPlayerController] Download HTTP ${streamedResponse.statusCode} '
            'for ${song.title} (attempt ${attempt + 1})',
          );
          if (await tempFile.exists()) {
            try {
              await tempFile.delete();
            } catch (_) {}
          }
          if ((streamedResponse.statusCode == 429 ||
                  streamedResponse.statusCode == 403) &&
              isGoogleVideo &&
              attempt == 0) {
            final refresh = await _freshCacheUrl(song, persistent: true);
            // The refresh may have materialised an HLS stream and saved the
            // permanent download directly; that is a successful download.
            if (refresh.materialized) return true;
            final fresh = refresh.url;
            if (fresh != null && fresh != downloadUrl) {
              debugPrint(
                '[MusicPlayerController] Retrying download for ${song.title} '
                'with fresh URL',
              );
              downloadUrl = fresh;
              continue;
            }
          }
          if ((streamedResponse.statusCode == 429 ||
                  streamedResponse.statusCode == 403) &&
              isGoogleVideo) {
            _enrichment.noteGooglevideoThrottle();
          }
          return false;
        } finally {
          client.close();
        }
      }
      return false;
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Download error for ${song.title}: $e',
      );
      return false;
    } finally {
      _cachingIds.remove(song.id);
      notifyListeners();
    }
  }

  /// Web implementation of [downloadSong].
  ///
  /// Fetches the resolved stream with a normal cross-origin request and stores
  /// the bytes in the browser Cache API. Only sources that send
  /// `Access-Control-Allow-Origin` can be stored directly (JioSaavn CDN,
  /// Archive.org, iTunes previews). YouTube's media CDN is not CORS-readable,
  /// so those tracks fall back to the Invidious proxy in
  /// [WebYouTubeAudioResolver].
  Future<bool> _downloadSongOnWeb(
    Song song, {
    bool allowPreviewFallback = false,
    WebOfflineAudioStore? targetStore,
    bool markAsDownloaded = true,
    bool cacheDuringPlayback = false,
  }) async {
    final store = targetStore ?? _webAudioStore;
    if (store == null) return false;

    await _hydrateWebAudioStore(store);
    if (store.has(song.id)) {
      final exists = await store.verifyExists(song.id);
      if (!exists) {
        if (markAsDownloaded) {
          _downloadedSongIds.remove(song.id);
          _locatingStatusVersion++;
          notifyListeners();
        }
      } else {
        final cachedIsPreview = store.isPreview(song.id);
        if (!cachedIsPreview || allowPreviewFallback) {
          if (markAsDownloaded) _downloadedSongIds.add(song.id);
          notifyListeners();
          return true;
        }
      }
    }
    if (_cachingIds.contains(song.id)) return false;

    if (!cacheDuringPlayback && !await _mayDownloadNow()) {
      _logDiag('downloadSong skipped: on mobile data', song: song);
      return false;
    }
    if (!await _isDeviceOnline()) {
      _logDiag('downloadSong skipped: offline', song: song);
      return false;
    }

    _cachingIds.add(song.id);
    notifyListeners();

    try {
      final urlToDownload = song.audioUrl;
      final previewOnly = song.isPreview;

      final lowerUrl = urlToDownload.toLowerCase();
      final isHttpUrl =
          urlToDownload.startsWith('http://') ||
          urlToDownload.startsWith('https://');
      final isGoogleVideo = lowerUrl.contains('googlevideo.com');
      final isHls = lowerUrl.contains('.m3u8');

      // 1. A full-length stream from a CORS-enabled source can be stored
      // directly. YouTube, HLS playlists and 30-second previews cannot.
      var directAttempted = false;
      if (isHttpUrl && !isGoogleVideo && !isHls && !previewOnly) {
        directAttempted = true;
        final fetched = await _fetchWebAudio(song, urlToDownload);
        if (fetched != null &&
            await _storeWebDownload(
              song,
              fetched.bytes,
              contentType: fetched.contentType,
              preview: false,
              persistedUrl: urlToDownload,
              targetStore: store,
              markAsDownloaded: markAsDownloaded,
            )) {
          return true;
        }
      }

      // 2. Fall back to a full YouTube track through Invidious. Its media CDN
      // is the only full-length source for many catalog/radio tracks, and the
      // proxy endpoint is the one YouTube route a browser may read.
      final needsYouTube =
          isGoogleVideo ||
          isHls ||
          previewOnly ||
          !isHttpUrl ||
          directAttempted ||
          song.isYouTubeAudio;
      if (needsYouTube) {
        final resolved = await _webYouTubeResolver?.resolve(
          title: song.title,
          artist: song.artist,
          duration: song.duration,
          videoId: song.youtubeVideoId,
          audioUrl: urlToDownload,
        );
        if (resolved != null &&
            resolved.bytes.length >= _minimumAudioFileBytes &&
            await _storeWebDownload(
              song,
              resolved.bytes,
              contentType: resolved.contentType,
              preview: false,
              persistedUrl: resolved.streamUrl,
              youtubeVideoId: resolved.videoId,
              duration: resolved.duration,
              targetStore: store,
              markAsDownloaded: markAsDownloaded,
            )) {
          return true;
        }
      }

      // 3. No full track is available. Previews are stored only when the
      // caller explicitly opted in.
      if (previewOnly && !allowPreviewFallback) {
        _logDiag(
          'downloadSong skipped: only a preview stream is available',
          song: song,
        );
        return false;
      }
      if (!isHttpUrl || isGoogleVideo || isHls) {
        _logDiag('downloadSong skipped: no downloadable stream', song: song);
        return false;
      }
      if (directAttempted) return false;

      final fetched = await _fetchWebAudio(song, urlToDownload);
      if (fetched == null) return false;
      return await _storeWebDownload(
        song,
        fetched.bytes,
        contentType: fetched.contentType,
        preview: previewOnly,
        persistedUrl: urlToDownload,
        targetStore: store,
        markAsDownloaded: markAsDownloaded,
      );
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Web download error for ${song.title}: $e',
      );
      return false;
    } finally {
      _cachingIds.remove(song.id);
      notifyListeners();
    }
  }

  /// Checks whether [bytes] match known audio media container signatures.
  static bool _looksLikeAudioBytes(Uint8List bytes) {
    if (bytes.length < 12) return false;
    // ID3v2 (MP3 with ID3 header)
    if (bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33) return true;
    // MP3 frame sync (11 bits set: 0xFF followed by 0xE0..0xFF)
    if (bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) return true;
    // Ogg container (OggS)
    if (bytes[0] == 0x4F &&
        bytes[1] == 0x67 &&
        bytes[2] == 0x67 &&
        bytes[3] == 0x53) {
      return true;
    }
    // RIFF (WAV)
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46) {
      if (bytes[8] == 0x57 &&
          bytes[9] == 0x41 &&
          bytes[10] == 0x56 &&
          bytes[11] == 0x45) {
        return true;
      }
    }
    // FLAC (fLaC)
    if (bytes[0] == 0x66 &&
        bytes[1] == 0x4C &&
        bytes[2] == 0x61 &&
        bytes[3] == 0x43) {
      return true;
    }
    // MP4/M4A (ftyp box at offset 4)
    if (bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      return true;
    }
    // Matroska / WebM EBML header (0x1A 0x45 0xDF 0xA3)
    if (bytes[0] == 0x1A &&
        bytes[1] == 0x45 &&
        bytes[2] == 0xDF &&
        bytes[3] == 0xA3) {
      return true;
    }
    return false;
  }

  /// Fetches a directly downloadable (CORS-readable) audio URL.
  Future<({Uint8List bytes, String contentType})?> _fetchWebAudio(
    Song song,
    String url,
  ) async {
    try {
      final response = await http
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 90));
      if (response.statusCode != 200 && response.statusCode != 206) {
        debugPrint(
          '[MusicPlayerController] Web download HTTP ${response.statusCode} '
          'for ${song.title}',
        );
        return null;
      }
      final rawContentType = (response.headers['content-type'] ?? '')
          .toLowerCase();
      if (rawContentType.startsWith('text/') ||
          rawContentType.startsWith('image/') ||
          rawContentType.contains('html') ||
          rawContentType.contains('json') ||
          rawContentType.contains('xml')) {
        debugPrint(
          '[MusicPlayerController] Web download rejected non-audio content-type: $rawContentType for ${song.title}',
        );
        return null;
      }
      final bytes = response.bodyBytes;
      if (bytes.length < _minimumAudioFileBytes) {
        _logDiag(
          'downloadSong skipped: response too small (${bytes.length} bytes)',
          song: song,
        );
        return null;
      }
      final isGeneric =
          rawContentType.isEmpty ||
          rawContentType == 'application/octet-stream' ||
          rawContentType == 'binary/octet-stream';
      if (isGeneric) {
        if (!_looksLikeAudioBytes(bytes)) {
          debugPrint(
            '[MusicPlayerController] Web download rejected unrecognized media container for ${song.title}',
          );
          return null;
        }
      }
      return (
        bytes: bytes,
        contentType: rawContentType.isNotEmpty ? rawContentType : 'audio/mpeg',
      );
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Web download direct-fetch failed for ${song.title}: $e',
      );
      return null;
    }
  }

  /// Stores [bytes] in the browser cache and points the song metadata at the
  /// cached copy. Never persists a `blob:` URL: those die with the page.
  Future<bool> _storeWebDownload(
    Song song,
    List<int> bytes, {
    required String contentType,
    required bool preview,
    required String persistedUrl,
    String? youtubeVideoId,
    Duration? duration,
    WebOfflineAudioStore? targetStore,
    bool markAsDownloaded = true,
  }) async {
    final store = targetStore ?? _webAudioStore;
    if (store == null) return false;

    final saved = await store.save(
      song.id,
      bytes,
      contentType: contentType,
      preview: preview,
    );
    if (!saved) {
      _logDiag(
        'downloadSong skipped: browser storage rejected the file',
        song: song,
      );
      return false;
    }

    final videoId = (youtubeVideoId ?? '').trim();
    if (markAsDownloaded) {
      _downloadedSongIds.add(song.id);
      song.audioUrl = persistedUrl;
      song.isPreview = preview;
      song.isYouTubeAudio = false;
      if (videoId.isNotEmpty) song.youtubeVideoId = videoId;
      if (duration != null && duration > Duration.zero) {
        song.duration = duration;
      }
    }
    LocalDatabase.notifyAudioCacheChanged();

    // Persist metadata only. Playback re-resolves the stored bytes from the
    // Cache API before it ever consults [Song.audioUrl].
    try {
      final db = LocalDatabase.instance;
      await db.ensureImportedSong(
        id: song.id,
        title: song.title,
        artist: song.artist,
        album: song.album,
        durationMs: song.duration.inMilliseconds,
        imageUrl: song.imageUrl,
        audioUrl: persistedUrl,
        lyrics: song.lyrics,
        genre: song.genre,
        isPreview: song.isPreview,
        isYouTubeAudio: false,
        youtubeVideoId: song.youtubeVideoId,
        isExplicit: song.isExplicit,
      );
      await db.updateImportedSong(
        id: song.id,
        audioUrl: persistedUrl,
        isPreview: song.isPreview,
        isYouTubeAudio: false,
        youtubeVideoId: song.youtubeVideoId.isNotEmpty
            ? song.youtubeVideoId
            : null,
        durationMs: song.duration.inMilliseconds,
        imageUrl: song.imageUrl,
        lyrics: song.lyrics,
      );
    } catch (e) {
      debugPrint('[MusicPlayerController] persist web download error: $e');
    }

    _locatingStatusVersion++;
    notifyListeners();
    debugPrint(
      '[MusicPlayerController] Stored ${song.title} in browser cache '
      '(${bytes.length} bytes)',
    );
    return true;
  }

  Completer<void>? _persistDownloadLock;

  Future<void> _safePersistDownloadTarget(
    List<Song> songs, {
    MusicPlaylist? playlist,
    String? title,
    String? subtitle,
  }) async {
    while (_persistDownloadLock != null) {
      try {
        await _persistDownloadLock!.future;
      } catch (_) {}
    }
    final lock = Completer<void>();
    _persistDownloadLock = lock;
    try {
      await _persistDownloadTarget(
        songs,
        playlist: playlist,
        title: title,
        subtitle: subtitle,
      );
    } finally {
      if (_persistDownloadLock == lock) {
        _persistDownloadLock = null;
      }
      if (!lock.isCompleted) {
        lock.complete();
      }
    }
  }

  /// Downloads all pending songs in a playlist concurrently using [maxConcurrentWorkers]
  /// parallel download workers (defaults to 3), progressively persisting completed tracks
  /// directly to the local SQLite database so offline playback is immediately available.
  ///
  /// The playlist is persisted before the first download so radio, artist,
  /// and discovery playlists (which normally live only in memory) are restored
  /// with their downloaded files after a restart.
  ///
  /// Returns how many tracks are available offline when the pass finishes.
  Future<int> downloadPlaylistSongs(
    List<Song> songs, {
    MusicPlaylist? playlist,
    String? title,
    String? subtitle,
    int maxConcurrentWorkers = 3,
  }) async {
    final distinct = <Song>[];
    final seen = <String>{};
    for (final song in songs) {
      if (seen.add(song.id)) distinct.add(song);
    }
    if (distinct.isEmpty) return 0;

    await _safePersistDownloadTarget(
      distinct,
      playlist: playlist,
      title: title,
      subtitle: subtitle,
    );

    var available = 0;
    final completers = <Completer<bool>>[];

    for (final song in distinct) {
      if (isSongDownloaded(song.id)) {
        available++;
        continue;
      }

      final completer = Completer<bool>();
      completers.add(completer);

      if (_cachingIds.contains(song.id)) {
        _inFlightCompleters.putIfAbsent(song.id, () => []).add(completer);
        continue;
      }

      final existingTask = _downloadQueue
          .where((t) => t.song.id == song.id)
          .firstOrNull;
      if (existingTask != null) {
        existingTask.completers.add(completer);
      } else {
        _downloadQueue.add(
          _DownloadTask(
            song: song,
            playlistSongs: distinct,
            playlist: playlist,
            title: title,
            subtitle: subtitle,
            completers: [completer],
          ),
        );
      }
    }

    _processDownloadQueue();

    if (completers.isNotEmpty) {
      final results = await Future.wait(completers.map((c) => c.future));
      available += results.where((ok) => ok).length;
    }

    await _safePersistDownloadTarget(
      distinct,
      playlist: playlist,
      title: title,
      subtitle: subtitle,
    );
    return available;
  }

  void _processDownloadQueue() {
    if (_disposed) return;
    while (_activeDownloadWorkers < _maxConcurrentDownloadWorkers &&
        _downloadQueue.isNotEmpty) {
      _activeDownloadWorkers++;
      final task = _downloadQueue.removeAt(0);
      _runDownloadWorker(task);
    }
  }

  Future<void> _runDownloadWorker(_DownloadTask task) async {
    final song = task.song;
    var success = false;
    try {
      if (isSongDownloaded(song.id)) {
        success = true;
      } else {
        success = await downloadSong(song);
      }
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] worker download error for ${song.title}: $e',
      );
      success = false;
    } finally {
      for (final c in task.completers) {
        if (!c.isCompleted) c.complete(success);
      }
      final inFlight = _inFlightCompleters.remove(song.id);
      if (inFlight != null) {
        for (final c in inFlight) {
          if (!c.isCompleted) c.complete(success);
        }
      }

      if (success && !_disposed) {
        await _safePersistDownloadTarget(
          task.playlistSongs,
          playlist: task.playlist,
          title: task.title,
          subtitle: task.subtitle,
        );
      }

      _activeDownloadWorkers--;
      _processDownloadQueue();
    }
  }

  /// Automatically downloads and persists the songs in Explore radio playlists
  /// using 3 parallel workers so they are available offline and saved in the SQLite database.
  void autoDownloadExploreRadios(List<RadioStation> stations) {
    if (stations.isEmpty || _disposed || !_autoDownloadOnImport) return;
    for (final st in stations) {
      if (st.songs.isEmpty) continue;
      unawaited(
        downloadPlaylistSongs(
          st.songs,
          playlist: st.toPlaylist(),
          title: st.title,
          subtitle: st.subtitle,
          maxConcurrentWorkers: 3,
        ),
      );
    }
  }

  /// Moves the given songs to the front of the download queue so the screen the user
  /// is currently viewing downloads first with the 3 workers.
  void prioritizePlaylistDownloads(List<Song> songs) {
    if (songs.isEmpty || _downloadQueue.isEmpty) return;
    final ids = songs.map((s) => s.id).toSet();
    final prioritized = <_DownloadTask>[];
    final remaining = <_DownloadTask>[];
    for (final task in _downloadQueue) {
      if (ids.contains(task.song.id)) {
        prioritized.add(task);
      } else {
        remaining.add(task);
      }
    }
    if (prioritized.isNotEmpty) {
      _downloadQueue
        ..clear()
        ..addAll(prioritized)
        ..addAll(remaining);
    }
  }

  /// Downloads playlist songs using [workerCount] concurrent workers (defaults to 3)
  /// for high-speed offline caching and immediate SQLite database persistence.
  Future<int> downloadPlaylistWithWorkers(
    List<Song> songs, {
    MusicPlaylist? playlist,
    String? title,
    String? subtitle,
    int workerCount = 3,
  }) {
    return downloadPlaylistSongs(
      songs,
      playlist: playlist,
      title: title,
      subtitle: subtitle,
      maxConcurrentWorkers: workerCount,
    );
  }

  /// Downloads all songs for a specific playlist ID using 3 parallel workers.
  Future<int> downloadPlaylistById(
    String playlistId, {
    int workerCount = 3,
  }) async {
    final playlist = playlistById(playlistId);
    if (playlist == null) return 0;
    final songs = _allSongs
        .where((s) => playlist.songIds.contains(s.id))
        .toList();
    return downloadPlaylistSongs(
      songs,
      playlist: playlist,
      title: playlist.title,
      subtitle: playlist.subtitle,
      maxConcurrentWorkers: workerCount,
    );
  }

  /// Persists a playlist from a download action and returns whether the track
  /// is available offline afterwards. Used by the per-song download buttons so
  /// a single radio/discovery download is still reachable after a restart.
  Future<bool> downloadPlaylistSong(
    Song song, {
    MusicPlaylist? playlist,
    List<Song>? songs,
    String? title,
    String? subtitle,
  }) async {
    final context = <Song>[...?songs, song];
    await _safePersistDownloadTarget(
      context,
      playlist: playlist,
      title: title,
      subtitle: subtitle,
    );
    final success = await downloadSong(song);
    if (success) {
      await _safePersistDownloadTarget(
        context,
        playlist: playlist,
        title: title,
        subtitle: subtitle,
      );
    }
    return success;
  }

  /// Saves the playlist + its songs to local SQLite before downloading.
  ///
  /// [playlist] is used for radio/artist/daily-mix screens. Discovery sections
  /// pass only [title]/[subtitle], in which case a stable `download-*` playlist
  /// is created (or an existing same-title playlist is reused).
  Future<void> _persistDownloadTarget(
    List<Song> songs, {
    MusicPlaylist? playlist,
    String? title,
    String? subtitle,
  }) async {
    if (songs.isEmpty) return;
    try {
      final rawUserId = (_loadedUserId != null && _loadedUserId!.isNotEmpty)
          ? _loadedUserId!
          : (AuthService.instance.currentUserId.isNotEmpty
                ? AuthService.instance.currentUserId
                : 'default_user');
      final userId = rawUserId;

      MusicPlaylist target;
      if (playlist != null) {
        target = playlistById(playlist.id) ?? playlist;
        final isSnapshot = LocalDatabase.isDownloadSnapshotPlaylistId(
          target.id,
        );
        if (_deletedPlaylistIds.contains(target.id) ||
            (!isSnapshot &&
                _deletedPlaylistIds.contains(_normalizeKey(target.title))) ||
            await LocalDatabase.instance.isPlaylistDeleted(
              target.id,
              title: target.title,
              userId: userId,
            )) {
          return;
        }
        if (isExploreRadioPlaylist(target.id)) {
          if (!_exploreRadioPlaylists.any((p) => p.id == target.id)) {
            _exploreRadioPlaylists.add(target);
          }
          _playlists.removeWhere((p) => p.id == target.id);
        } else if (!_playlists.any((p) => p.id == target.id)) {
          _playlists.add(target);
        }
      } else {
        final cleanTitle = (title ?? '').trim();
        if (cleanTitle.isEmpty) return;
        final existing = _playlistByTitle(cleanTitle);
        if (existing != null) {
          target = existing;
        } else {
          final pId = _downloadPlaylistId(cleanTitle);
          target = MusicPlaylist(
            id: pId,
            title: cleanTitle,
            subtitle: (subtitle ?? '').trim().isEmpty
                ? 'Downloaded for offline'
                : subtitle!.trim(),
            gradient: _gradientFor(cleanTitle).colors,
          );
          if (_deletedPlaylistIds.contains(target.id) ||
              await LocalDatabase.instance.isPlaylistDeleted(
                target.id,
                title: target.title,
                userId: userId,
              )) {
            return;
          }
          if (isExploreRadioPlaylist(target.id)) {
            if (!_exploreRadioPlaylists.any((p) => p.id == target.id)) {
              _exploreRadioPlaylists.add(target);
            }
          } else {
            _playlists.add(target);
          }
        }
      }

      final existingSongs = <Song>[];
      for (final id in target.songIds) {
        final found = _allSongs.where((s) => s.id == id).firstOrNull;
        if (found != null) existingSongs.add(found);
      }
      final seen = <String>{};
      var addedSong = false;
      for (final song in songs) {
        if (!seen.add(song.id)) continue;
        if (!_allSongs.any((s) => s.id == song.id)) {
          _allSongs.add(song);
          addedSong = true;
        }
        if (target.songIds.contains(song.id)) continue;
        if (existingSongs.any((s) => isSameSong(s, song))) continue;
        existingSongs.add(song);
        target.songIds.add(song.id);
      }
      if (addedSong) _markSongsChanged();

      final playlistSongs = _allSongs
          .where((s) => target.songIds.contains(s.id))
          .toList();
      final songRows = <Map<String, dynamic>>[];
      for (final s in playlistSongs) {
        final row = _songToImportedMap(s);
        // saveImportedPlaylistOffline rewrites whole rows with INSERT OR
        // REPLACE. Inject the on-disk file for tracks that are already
        // downloaded so re-saving a playlist never resets them to a network
        // URL (which also made startup cleanup delete the file).
        final cached = await _findCachedAudioFile(s.id);
        if (cached != null &&
            _isPersistentDownloadPath(cached.path) &&
            await cached.exists() &&
            await _isCompleteOfflineFile(s.id, cached)) {
          row['audio_url'] = cached.path;
          row['is_preview'] = 0;
          row['is_youtube_audio'] = 0;
          _downloadedSongIds.add(s.id);
        } else {
          final audioUrl = row['audio_url'] as String? ?? '';
          // Expiring stream URLs and temporary cache paths are dead after a
          // restart; leave the row empty so enrichment resolves a fresh one.
          if (_isTemporaryCachePath(audioUrl) ||
              audioUrl.contains('googlevideo.com') ||
              audioUrl.toLowerCase().contains('.m3u8')) {
            row['audio_url'] = '';
          }
        }
        songRows.add(row);
      }
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: target.id,
        userId: userId,
        title: target.title,
        subtitle: target.subtitle,
        imageUrl: target.imageUrl,
        gradientColors: target.gradient.map((c) => c.toARGB32()).toList(),
        songs: songRows,
      );
      if (!_disposed) notifyListeners();
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] persist download playlist skipped: $e',
      );
    }
  }

  static String _downloadPlaylistId(String title) =>
      LocalDatabase.downloadSnapshotId(title);

  static Map<String, dynamic> _songToImportedMap(Song s) {
    return <String, dynamic>{
      'id': s.id,
      'title': s.title,
      'artist': s.artist,
      'album': s.album,
      'duration_ms': s.duration.inMilliseconds,
      'image_url': s.imageUrl,
      'audio_url': s.audioUrl,
      'lyrics': s.lyrics,
      'genre': s.genre,
      'is_preview': s.isPreview ? 1 : 0,
      'is_youtube_audio': s.isYouTubeAudio ? 1 : 0,
      'youtube_video_id': s.youtubeVideoId,
      'is_explicit': s.isExplicit ? 1 : 0,
    };
  }

  /// Removes a downloaded song and artwork from offline storage,
  /// updating the local database and notifying listeners.
  Future<bool> removeDownloadedSong(Song song) async {
    try {
      if (kIsWeb) {
        await _webAudioStore?.remove(song.id);
        _downloadedSongIds.remove(song.id);
        LocalDatabase.notifyAudioCacheChanged();
        song.audioUrl = '';
        _syncSongPathToQueueAndDb(song);
        _locatingStatusVersion++;
        notifyListeners();
        unawaited(
          LocalDatabase.instance
              .updateImportedSong(
                id: song.id,
                audioUrl: '',
                isPreview: false,
                isYouTubeAudio: true,
              )
              .catchError((_) {}),
        );
        return true;
      }
      _downloadedSongIds.remove(song.id);
      final cached = await _findCachedAudioFile(song.id);
      if (cached != null && await cached.exists()) {
        try {
          await cached.delete();
        } catch (_) {}
      }
      _invalidateOfflineLookup(song.id);

      final artwork = await _findCachedArtworkFile(song.id);
      if (artwork != null && await artwork.exists()) {
        try {
          await artwork.delete();
        } catch (_) {}
      }
      _invalidateOfflineLookup(song.id, artwork: true);
      LocalDatabase.notifyAudioCacheChanged();

      song.audioUrl = '';
      _syncSongPathToQueueAndDb(song);
      _locatingStatusVersion++;
      notifyListeners();

      unawaited(
        LocalDatabase.instance
            .updateImportedSong(
              id: song.id,
              audioUrl: '',
              isPreview: false,
              isYouTubeAudio: true,
            )
            .catchError((_) {}),
      );

      return true;
    } catch (e) {
      debugPrint(
        '[MusicPlayerController] Error removing downloaded song ${song.title}: $e',
      );
      return false;
    }
  }

  /// Requests lyrics (and a full-length upgrade when needed) for any track.
  /// Returns true when real lyrics are available; unavailable tracks stay
  /// empty instead of showing invented placeholder lines.
  Future<bool> ensureLyricsFor(Song song) async {
    if (Song.hasPlaceholderLyrics(song.lyrics)) {
      song.lyrics = const [];
    }
    final needsLyrics =
        song.lyrics.isEmpty || !Song.hasSyncedLyrics(song.lyrics);
    final needsFullAudio =
        (song.isPreview ||
            _offlineFallbackIds.contains(song.id) ||
            song.isYouTubeAudio ||
            song.isSilentPlaceholder) &&
        _shouldAttemptFullUpgrade(song.id);
    if (!needsLyrics && !needsFullAudio) return song.lyrics.isNotEmpty;
    final existingPass = _pendingEnrichment[song.id];
    if (existingPass != null) {
      try {
        await existingPass;
      } catch (_) {}
      return song.lyrics.isNotEmpty;
    }
    if (_enrichingIds.contains(song.id)) return song.lyrics.isNotEmpty;
    if (needsLyrics &&
        !needsFullAudio &&
        !_shouldAttemptLyricsLookup(song.id)) {
      return song.lyrics.isNotEmpty;
    }
    _enrichingIds.add(song.id);
    if (needsLyrics) {
      _lyricsLookupAttemptedAt[song.id] = DateTime.now();
    }
    if (needsFullAudio) {
      _fullUpgradeAttemptedAt[song.id] = DateTime.now();
    }
    song.isEnrichingLyrics = true;
    notifyListeners();
    try {
      final enrichment = await _enrichment.enrichTrack(
        title: song.title,
        artist: song.artist,
        album: song.album,
        duration: song.duration,
        allowPreviewFallback: true,
        prioritizeYouTube: false,
        youtubeOnly: _requiresStrictYouTube(song),
        preferredBitrateKbps: effectiveStreamingQualityKbps,
      );
      if (enrichment.hasAudio || enrichment.hasLyrics) {
        _enrichedIds.add(song.id);
        _enforceSessionCaps();
      }
      _applyEnrichment(song, enrichment);
    } catch (_) {
      // Leave the track empty; views show an honest unavailable state.
    } finally {
      song.isEnrichingLyrics = false;
      if (song.lyrics.isEmpty) {
        // A bundled track still has genuine local lyrics even when offline.
        _ensureOfflineLyrics(song);
      }
      if (needsLyrics) {
        if (Song.hasSyncedLyrics(song.lyrics)) {
          _lyricsLookupAttemptedAt.remove(song.id);
          _lyricsLookupFailureCount.remove(song.id);
        } else {
          _lyricsLookupFailureCount[song.id] =
              (_lyricsLookupFailureCount[song.id] ?? 0) + 1;
        }
      }
      _enrichingIds.remove(song.id);
      notifyListeners();
    }
    return song.lyrics.isNotEmpty;
  }

  bool isEnriching(String songId) => _enrichingIds.contains(songId);

  static String _normalizeKey(String value) {
    return value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
  }

  static LinearGradient _gradientFor(String seed) {
    const palettes = <LinearGradient>[
      LinearGradient(colors: [Color(0xFF8B5CF6), Color(0xFF6366F1)]),
      LinearGradient(colors: [Color(0xFF06B6D4), Color(0xFF3B82F6)]),
      LinearGradient(colors: [Color(0xFFEC4899), Color(0xFFF59E0B)]),
      LinearGradient(colors: [Color(0xFF10B981), Color(0xFF06B6D4)]),
      LinearGradient(colors: [Color(0xFFF43F5E), Color(0xFF8B5CF6)]),
    ];
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return palettes[hash % palettes.length];
  }

  void playPlaylist(String playlistId) {
    final songs = songsForPlaylist(playlistId);
    if (songs.isEmpty) return;
    final firstAllowed = _firstAllowedIndex(songs, 0);
    if (firstAllowed == null) {
      _notifyExplicitBlocked(songs.first);
      return;
    }
    _queue = List<Song>.from(songs);
    _currentIndex = firstAllowed;
    _completionHandled = false;
    _currentPosition = Duration.zero;
    _audioDuration = Duration.zero;
    _lastPositionUpdate = DateTime.now();
    _unmuteOnPlay();
    _isPlaying = true;
    _pendingHotSwapReload = false;
    _playbackTimer?.cancel();
    _cancelStallWatchdog();
    _startTimer();
    _clearSilentRetry();
    _playbackFailureCount.remove(_queue[_currentIndex].id);
    _playCurrentSongAudio();
    notifyListeners();
  }

  /// Plays [songs] as the active queue starting at [startIndex], without
  /// adding them to the saved library. Used by the dashboard discovery rows
  /// and their playlist pages.
  void playSongList(List<Song> songs, {int startIndex = 0}) {
    if (songs.isEmpty) return;
    var start = startIndex;
    if (start < 0) start = 0;
    if (start > songs.length - 1) start = songs.length - 1;
    final firstAllowed = _firstAllowedIndex(songs, start);
    if (firstAllowed == null) {
      _notifyExplicitBlocked(songs[start]);
      return;
    }
    start = firstAllowed;
    _queue = List<Song>.from(songs);
    _currentIndex = start;
    _completionHandled = false;

    for (final s in _queue) {
      if (s.audioUrl.isEmpty ||
          (!s.audioUrl.startsWith('http') &&
              !s.audioUrl.startsWith('asset') &&
              !File(s.audioUrl).existsSync())) {
        final cached = findCachedAudioFileSync(s.id);
        if (cached != null &&
            cached.existsSync() &&
            cached.lengthSync() > 1024) {
          s.audioUrl = cached.path;
          s.isPreview = false;
          s.isYouTubeAudio = false;
        }
      }
    }

    // When starting playback, if the target track is actively in "LOCATING" status
    // (no audio resolved yet), skip forward to the next playable track so playback
    // begins immediately without stalling on "LOCATING".
    if (isLocatingStatus(_queue[_currentIndex])) {
      final playableIndex = nextPlayableTrackIndex(
        _queue,
        _currentIndex - 1,
        true,
        isBlocked: _isExplicitBlocked,
      );
      if (playableIndex != null) {
        final skipped = <Song>[];
        for (var i = 0; i < playableIndex; i++) {
          if (isLocatingStatus(_queue[i])) skipped.add(_queue[i]);
        }
        _currentIndex = playableIndex;
        if (skipped.isNotEmpty) {
          for (final s in skipped) {
            _fullUpgradeAttemptedAt.remove(s.id);
          }
          _enrichImportedSongs(skipped, fastImport: true);
        }
      }
    }

    _currentPosition = Duration.zero;
    _audioDuration = Duration.zero;
    _lastPositionUpdate = DateTime.now();
    _unmuteOnPlay();
    _isPlaying = true;
    _pendingHotSwapReload = false;
    _playbackTimer?.cancel();
    _cancelStallWatchdog();
    _startTimer();
    _clearSilentRetry();
    _playbackFailureCount.remove(_queue[_currentIndex].id);
    _playCurrentSongAudio();
    notifyListeners();
  }

  /// Fast-locates full tracks, audio and lyrics for discovery tracks across
  /// Quick Picks, Covers & Remixes, Community Favorites, and Trending For You.
  /// Bypasses retry backoff cooldowns so refreshing immediately locates the songs.
  void fastLocateDiscoverySongs(List<Song> songs) {
    if (songs.isEmpty || _disposed) return;
    final seen = <String>{};
    final unique = <Song>[];
    for (final s in songs) {
      if (!seen.add(s.id)) continue;
      _fullUpgradeAttemptedAt.remove(s.id);
      unique.add(s);
    }
    // Earlier rows (Quick Picks first) are located first, 2 at a time to prevent UI lag.
    _enrichImportedSongs(unique, fastImport: true, maxConcurrency: 2);
  }

  /// Fast-locates full tracks + audio + lyrics strictly via YouTube for
  /// Explore radio playlists and imported radio stations.
  /// Bypasses backoff cooldowns and uses 4 workers for immediate resolution.
  void fastLocateRadioSongs(List<Song> songs) {
    if (songs.isEmpty || _disposed) return;
    final seen = <String>{};
    final unique = <Song>[];
    for (final s in songs) {
      if (!seen.add(s.id)) continue;
      _fullUpgradeAttemptedAt.remove(s.id);
      unique.add(s);
    }
    _enrichImportedSongs(unique, fastImport: true, maxConcurrency: 4);
  }

  /// Pre-locates tracks for the given Explore radio stations in the background
  /// using YouTube only, so that when a user browses or opens a radio station,
  /// the songs are already resolved to full tracks instead of showing "LOCATING".
  void preLocateExploreRadios(List<RadioStation> stations) {
    if (stations.isEmpty || _disposed) return;
    final allSongs = <Song>[];
    for (final st in stations.take(4)) {
      allSongs.addAll(st.songs);
    }
    fastLocateRadioSongs(allSongs);
  }

  /// Fast-locates full tracks + audio + lyrics for imported Spotify playlist
  /// songs (the ones stuck on "LOCATING AUDIO"). Clears retry backoff so a
  /// re-import / refresh locates them immediately instead of waiting minutes.
  /// Uses higher concurrency (4) since imported tracks are the user's priority.
  void fastLocateImportedSongs({List<Song>? songs}) {
    final targets =
        songs ??
        _allSongs
            .where(
              (s) =>
                  s.id.startsWith('spotify-') ||
                  s.id.startsWith('itunes-') ||
                  s.isSilentPlaceholder ||
                  s.isPreview,
            )
            .toList();
    if (targets.isEmpty || _disposed) return;
    final seen = <String>{};
    final unique = <Song>[];
    for (final s in targets) {
      if (!seen.add(s.id)) continue;
      _fullUpgradeAttemptedAt.remove(s.id);
      unique.add(s);
    }
    _enrichImportedSongs(unique, fastImport: true, maxConcurrency: 6);
  }

  void addSong(Song song) {
    _allSongs.add(song);
    _markSongsChanged();
    _queue.add(song);
    notifyListeners();
  }

  void setSongs(List<Song> songs) {
    _allSongs.clear();
    _allSongs.addAll(songs);
    _markSongsChanged();
    _queue = List<Song>.from(_allSongs);
    _currentIndex = 0;
    _completionHandled = false;
    _currentPosition = Duration.zero;
    _audioDuration = Duration.zero;
    _isPlaying = false;
    _playbackTimer?.cancel();
    try {
      // ignore: discarded_futures
      _audioPlayer.stop().catchError((_) {});
    } catch (_) {}
    _audioPlayerHasSource = false;
    _loadedSongId = null;
    notifyListeners();
  }

  void clearSongs() {
    _allSongs.clear();
    _markSongsChanged();
    _queue.clear();
    _currentIndex = 0;
    _completionHandled = false;
    _currentPosition = Duration.zero;
    _audioDuration = Duration.zero;
    _isPlaying = false;
    _playbackTimer?.cancel();
    try {
      // ignore: discarded_futures
      _audioPlayer.stop().catchError((_) {});
    } catch (_) {}
    _audioPlayerHasSource = false;
    _loadedSongId = null;
    notifyListeners();
  }

  void setNavIndex(int index) {
    _currentNavIndex = index;
    notifyListeners();
  }

  void setSearchQuery(String query) {
    _searchQuery = query;
    notifyListeners();
  }

  void setSelectedGenre(String genre) {
    _selectedGenre = genre;
    notifyListeners();
  }

  void playSong(Song song) {
    if (_isExplicitBlocked(song)) {
      _notifyExplicitBlocked(song);
      return;
    }
    final existingIndex = _queue.indexWhere((s) => s.id == song.id);
    if (existingIndex != -1) {
      _currentIndex = existingIndex;
    } else if (_queue.isEmpty ||
        _currentIndex < 0 ||
        _currentIndex >= _queue.length) {
      _queue.add(song);
      _currentIndex = _queue.length - 1;
    } else {
      _queue.insert(_currentIndex + 1, song);
      _currentIndex++;
    }
    _completionHandled = false;
    _currentPosition = Duration.zero;
    _audioDuration = Duration.zero;
    _lastPositionUpdate = DateTime.now();
    _unmuteOnPlay();
    _isPlaying = true;
    _pendingHotSwapReload = false;
    _playbackTimer?.cancel();
    _cancelStallWatchdog();
    _startTimer();
    _clearSilentRetry();
    // Explicit user action: a manual retry always starts a fresh recovery
    // budget even if automatic recovery already gave up on this track.
    _playbackFailureCount.remove(song.id);
    _playCurrentSongAudio();
    notifyListeners();
  }

  void togglePlayPause() {
    if (currentSong == null) return;
    _hasUserInitiatedPlayback = true;
    if (!_isPlaying && _isExplicitBlocked(currentSong)) {
      _notifyExplicitBlocked(currentSong!);
      return;
    }
    _isPlaying = !_isPlaying;
    if (_isPlaying) {
      _completionHandled = false;
      _playbackFailureCount.remove(currentSong!.id);
      _unmuteOnPlay();
      _activateAudioSession();
      _lastPositionUpdate = DateTime.now();
      _startTimer();
      if (_audioPlayerHasSource) {
        try {
          // ignore: discarded_futures
          _audioPlayer.setVolume(_outputVolume).catchError((_) {});
          // ignore: discarded_futures
          _audioPlayer.play().catchError((_) {});
          _maybeStartAutomixFadeIn();
          _startListeningHistory(currentSong!);
          _scheduleVolumeReasserts();
        } catch (_) {}
      } else {
        _playCurrentSongAudio();
      }
    } else {
      if (_audioPlayerHasSource) {
        try {
          // ignore: discarded_futures
          _audioPlayer.pause().catchError((_) {});
        } catch (_) {}
      }
      _finishListeningHistory();
      _playbackTimer?.cancel();
      _cancelStallWatchdog();
      _cancelAutomixFade();
      unawaited(_savePlaybackState());
    }
    notifyListeners();
  }

  void play() {
    if (currentSong == null) return;
    _hasUserInitiatedPlayback = true;
    if (_isExplicitBlocked(currentSong)) {
      _notifyExplicitBlocked(currentSong!);
      return;
    }
    if (!_isPlaying) {
      _completionHandled = false;
      _unmuteOnPlay();
      _activateAudioSession();
      _isPlaying = true;
      _lastPositionUpdate = DateTime.now();
      _startTimer();
      if (_audioPlayerHasSource) {
        try {
          // ignore: discarded_futures
          _audioPlayer.setVolume(_outputVolume).catchError((_) {});
          // ignore: discarded_futures
          _audioPlayer.play().catchError((_) {});
          _maybeStartAutomixFadeIn();
          _startListeningHistory(currentSong!);
          _scheduleVolumeReasserts();
        } catch (_) {}
      } else {
        _playCurrentSongAudio();
      }
      notifyListeners();
    }
  }

  void pause() {
    if (_isPlaying) {
      _isPlaying = false;
      if (_audioPlayerHasSource) {
        try {
          // ignore: discarded_futures
          _audioPlayer.pause().catchError((_) {});
        } catch (_) {}
      }
      _finishListeningHistory();
      _playbackTimer?.cancel();
      _interpolationBase = null;
      _interpolationStartedAt = null;
      unawaited(_savePlaybackState());
      _cancelStallWatchdog();
      _cancelAutomixFade();
      notifyListeners();
    }
  }

  /// Stops audible playback and flushes the last position before the native
  /// runner quits. The Flutter engine is torn down right after, so widget
  /// `dispose()` may not run; do the user-visible cleanup here.
  Future<void> prepareForExit() async {
    if (_disposed) return;
    pause();
    await _savePlaybackState();
  }

  /// True when a track has no full audio yet (still locating, silent,
  /// or a 30s preview) — these skip forward into full tracks or are targeted for full upgrade.
  /// Status FULL TRACK (song.isFullTrack == true) must NEVER be skipped or flagged as needing full track.
  static bool needsFullTrack(Song song) {
    if (song.isFullTrack) {
      return false;
    }
    if (song.audioUrl.startsWith('assets/') ||
        song.audioUrl.startsWith('asset:/')) {
      return false;
    }
    if (song.id.startsWith('local-') || song.id.startsWith('sample-')) {
      return false;
    }
    return !song.hasAudio || song.isPreview || song.isSilentPlaceholder;
  }

  /// Index of the next full track after [fromIndex] in [queue], or null
  /// when none exists. Locating/preview placeholders are skipped; with
  /// [wrap] the search continues from the top (repeat-all / shuffle).
  static int? nextFullTrackIndex(List<Song> queue, int fromIndex, bool wrap) {
    if (queue.isEmpty) return null;
    final start = fromIndex.clamp(-1, queue.length - 1);
    for (var i = start + 1; i < queue.length; i++) {
      if (!needsFullTrack(queue[i])) return i;
    }
    if (wrap) {
      for (var i = 0; i <= start && i < queue.length; i++) {
        if (!needsFullTrack(queue[i])) return i;
      }
    }
    return null;
  }

  /// Checks whether a song should be skipped during sequential playback.
  ///
  /// Only genuinely unplayable placeholders are skipped:
  /// 1. "LOCATING" status (no audio URL resolved yet), OR
  /// 2. "PREVIEW" status (30s preview clip, not a full track).
  ///
  /// Full tracks must NEVER be skipped here — even when their saved URL is an
  /// expired YouTube link, an .m3u8, or a local path that no longer exists.
  /// Those are playback-recovery problems: playback refreshes or re-resolves
  /// the source instead of silently jumping over a real song the user expects
  /// to hear.
  static bool isLocatingStatus(Song song) {
    // Bundled assets, local songs, and offline cached files are full tracks.
    if (song.audioUrl.startsWith('assets/') ||
        song.audioUrl.startsWith('asset:/')) {
      return false;
    }
    if (song.id.startsWith('local-') || song.id.startsWith('sample-')) {
      return false;
    }

    // A local audio file that already exists on disk is a full track.
    if (song.audioUrl.isNotEmpty &&
        !song.audioUrl.startsWith('http://') &&
        !song.audioUrl.startsWith('https://')) {
      final f = File(song.audioUrl);
      if (f.existsSync() && f.lengthSync() > 1024) {
        return false;
      }
    }

    // Recover an unlinked cached full-track file before deciding to skip.
    final cached = findCachedAudioFileSync(song.id);
    if (cached != null && cached.existsSync() && cached.lengthSync() > 1024) {
      song.audioUrl = cached.path;
      song.isPreview = false;
      song.isYouTubeAudio = false;
      unawaited(
        LocalDatabase.instance.updateImportedSong(
          id: song.id,
          audioUrl: cached.path,
          isPreview: false,
          isYouTubeAudio: false,
        ),
      );
      return false;
    }

    // A resolved, non-preview track is a full track no matter how its source
    // currently looks. Never skip it; let playback try to recover the URL.
    if (song.isFullTrack) {
      return false;
    }

    // 30-second preview clips are not full tracks.
    if (song.isPreview) {
      return true;
    }

    // No audio URL at all means the track is still locating.
    return !song.hasAudio || song.audioUrl.isEmpty;
  }

  /// Index of the next playable track after [fromIndex] in [queue], or null
  /// when none exists. Tracks in "LOCATING" status (no audio yet) are skipped.
  /// With [wrap] the search continues from the top (repeat-all / shuffle).
  static int? nextPlayableTrackIndex(
    List<Song> queue,
    int fromIndex,
    bool wrap, {
    bool Function(Song)? isBlocked,
  }) {
    if (queue.isEmpty) return null;
    bool playable(Song song) =>
        !isLocatingStatus(song) && !(isBlocked?.call(song) ?? false);
    final start = fromIndex.clamp(-1, queue.length - 1);
    for (var i = start + 1; i < queue.length; i++) {
      if (playable(queue[i])) return i;
    }
    if (wrap) {
      for (var i = 0; i <= start && i < queue.length; i++) {
        if (playable(queue[i])) return i;
      }
    }
    return null;
  }

  /// Index of the previous playable track before [fromIndex] in [queue], or null
  /// when none exists. Tracks in "LOCATING" status are skipped.
  static int? previousPlayableTrackIndex(
    List<Song> queue,
    int fromIndex,
    bool wrap, {
    bool Function(Song)? isBlocked,
  }) {
    if (queue.isEmpty) return null;
    bool playable(Song song) =>
        !isLocatingStatus(song) && !(isBlocked?.call(song) ?? false);
    final start = fromIndex.clamp(0, queue.length);
    for (var i = start - 1; i >= 0; i--) {
      if (playable(queue[i])) return i;
    }
    if (wrap) {
      for (var i = queue.length - 1; i >= start && i >= 0; i--) {
        if (playable(queue[i])) return i;
      }
    }
    return null;
  }

  /// Appends up to [limit] similar local songs when the queue runs out.
  ///
  /// Only genuinely playable library tracks are considered, and songs already
  /// queued are skipped so autoplay cannot loop the same few tracks.
  int _appendAutoplayTracks({int limit = 8}) {
    if (_queue.length >= 500) return 0;
    final current = currentSong;
    final queuedIds = _queue.map((song) => song.id).toSet();
    final candidates = _allSongs.where((song) {
      return !queuedIds.contains(song.id) &&
          song.hasAudio &&
          !song.isSilentPlaceholder &&
          !song.isPreview &&
          !isLocatingStatus(song) &&
          !_isExplicitBlocked(song);
    }).toList();
    if (candidates.isEmpty) return 0;

    int affinity(Song song) {
      var value = 0;
      if (current != null && song.artist == current.artist) value += 4;
      if (current != null && song.genre == current.genre) value += 2;
      if (song.isLiked) value += 1;
      return value;
    }

    candidates.sort((a, b) => affinity(b).compareTo(affinity(a)));
    final picked = candidates.take(limit).toList();
    if (picked.isEmpty) return 0;
    _queue.addAll(picked);
    return picked.length;
  }

  void next({bool fromCompletion = false}) {
    if (_queue.isEmpty) return;
    if (!fromCompletion) {
      // A manual skip starts fresh; only auto-advance keeps the completion
      // guard armed so a duplicate completion signal cannot skip twice.
      _completionHandled = false;
    }
    _finishListeningHistory();

    for (final s in _queue) {
      if (s.audioUrl.isEmpty ||
          (!s.audioUrl.startsWith('http') &&
              !s.audioUrl.startsWith('asset') &&
              !File(s.audioUrl).existsSync())) {
        final cached = findCachedAudioFileSync(s.id);
        if (cached != null &&
            cached.existsSync() &&
            cached.lengthSync() > 1024) {
          s.audioUrl = cached.path;
          s.isPreview = false;
          s.isYouTubeAudio = false;
        }
      }
    }

    if (_repeatMode == PlaybackRepeatMode.one &&
        !_isExplicitBlocked(currentSong)) {
      _currentPosition = Duration.zero;
      _audioDuration = Duration.zero;
      _playCurrentSongAudio();
      _startTimer();
      notifyListeners();
      return;
    }

    int? nextIndex;

    if (_isShuffle) {
      final random = Random();
      final playableIndices = <int>[];
      for (var i = 0; i < _queue.length; i++) {
        if (!isLocatingStatus(_queue[i]) && !_isExplicitBlocked(_queue[i])) {
          playableIndices.add(i);
        }
      }
      if (playableIndices.isNotEmpty) {
        nextIndex = playableIndices[random.nextInt(playableIndices.length)];
      }
    } else {
      nextIndex = nextPlayableTrackIndex(
        _queue,
        _currentIndex,
        _repeatMode == PlaybackRepeatMode.all,
        isBlocked: _isExplicitBlocked,
      );
    }

    if (nextIndex == null &&
        _autoplay &&
        !_isShuffle &&
        _repeatMode == PlaybackRepeatMode.off) {
      // The user's queue is exhausted. Extend it with similar local songs so
      // playback keeps going instead of stopping on the last track.
      final added = _appendAutoplayTracks();
      if (added > 0) nextIndex = _queue.length - added;
    }

    if (nextIndex == null) {
      // No playable tracks available ahead in queue.
      // Trigger background enrichment for all locating songs so they can resolve.
      final locatingSongs = _queue.where((s) => isLocatingStatus(s)).toList();
      if (locatingSongs.isNotEmpty) {
        for (final s in locatingSongs) {
          _fullUpgradeAttemptedAt.remove(s.id);
        }
        _enrichImportedSongs(locatingSongs, fastImport: true);
      }
      pause();
      return;
    }

    // Identify tracks that were skipped because they have LOCATING status
    final skippedLocating = <Song>[];
    if (nextIndex > _currentIndex) {
      for (var i = _currentIndex + 1; i < nextIndex; i++) {
        if (isLocatingStatus(_queue[i])) {
          skippedLocating.add(_queue[i]);
        }
      }
    } else if (nextIndex < _currentIndex) {
      for (var i = _currentIndex + 1; i < _queue.length; i++) {
        if (isLocatingStatus(_queue[i])) {
          skippedLocating.add(_queue[i]);
        }
      }
      for (var i = 0; i < nextIndex; i++) {
        if (isLocatingStatus(_queue[i])) {
          skippedLocating.add(_queue[i]);
        }
      }
    }

    _currentIndex = nextIndex;

    // Fast-track enrichment for all skipped locating tracks in the background
    if (skippedLocating.isNotEmpty) {
      for (final s in skippedLocating) {
        _fullUpgradeAttemptedAt.remove(s.id);
      }
      _enrichImportedSongs(skippedLocating, fastImport: true);
    }

    // Trigger priority enrichment for newly selected song if it needs audio or full track
    final nextSong = _queue[_currentIndex];
    if (needsFullTrack(nextSong) &&
        !_enrichingIds.contains(nextSong.id) &&
        !_pendingEnrichment.containsKey(nextSong.id)) {
      _fullUpgradeAttemptedAt.remove(nextSong.id);
      // ignore: discarded_futures
      _ensureEnrichment(nextSong, fastImport: true);
    }

    _currentPosition = Duration.zero;
    _audioDuration = Duration.zero;
    _pendingHotSwapReload = false;
    if (_isPlaying) {
      _unmuteOnPlay();
      _lastPositionUpdate = DateTime.now();
      _playbackTimer?.cancel();
      _startTimer();
      _playCurrentSongAudio();
    }
    notifyListeners();
  }

  void previous() {
    if (_queue.isEmpty) return;
    _completionHandled = false;
    _finishListeningHistory();

    if (_currentPosition.inSeconds > 3 && !_isExplicitBlocked(currentSong)) {
      _currentPosition = Duration.zero;
      _audioDuration = Duration.zero;
      _pendingHotSwapReload = false;
      if (_isPlaying) {
        _unmuteOnPlay();
        _lastPositionUpdate = DateTime.now();
        _playbackTimer?.cancel();
        _startTimer();
        _playCurrentSongAudio();
      }
      return;
    }

    for (final s in _queue) {
      if (s.audioUrl.isEmpty ||
          (!s.audioUrl.startsWith('http') &&
              !s.audioUrl.startsWith('asset') &&
              !File(s.audioUrl).existsSync())) {
        final cached = findCachedAudioFileSync(s.id);
        if (cached != null &&
            cached.existsSync() &&
            cached.lengthSync() > 1024) {
          s.audioUrl = cached.path;
          s.isPreview = false;
          s.isYouTubeAudio = false;
        }
      }
    }

    final prevIndex = previousPlayableTrackIndex(
      _queue,
      _currentIndex,
      _repeatMode == PlaybackRepeatMode.all || _isShuffle,
      isBlocked: _isExplicitBlocked,
    );

    if (prevIndex != null) {
      _currentIndex = prevIndex;
      _currentPosition = Duration.zero;
      _audioDuration = Duration.zero;
      _pendingHotSwapReload = false;
      if (_isPlaying) {
        _unmuteOnPlay();
        _lastPositionUpdate = DateTime.now();
        _playbackTimer?.cancel();
        _startTimer();
        _playCurrentSongAudio();
      }
      notifyListeners();
    }
  }

  void seekTo(Duration position) {
    _completionHandled = false;
    if (position < Duration.zero) {
      _currentPosition = Duration.zero;
    } else if (position > currentDuration) {
      _currentPosition = currentDuration;
    } else {
      _currentPosition = position;
    }
    _lastPositionUpdate = DateTime.now();
    _interpolationBase = null;
    _interpolationStartedAt = null;
    if (_audioPlayerHasSource) {
      try {
        // ignore: discarded_futures
        _audioPlayer.seek(_currentPosition).catchError((_) {});
      } catch (_) {}
    }
    notifyListeners();
  }

  void setVolume(double val) {
    _cancelAutomixFade(restore: false);
    _volume = val.clamp(0.0, 1.0);
    if (_volume > 0) {
      _isMuted = false;
    }
    if (AudioCapabilities.isWindows) {
      _windowsVolumeTouched = true;
      _applyWindowsVolume();
      _scheduleWindowsVolumePersist();
    } else {
      try {
        // ignore: discarded_futures
        _audioPlayer.setVolume(_isMuted ? 0.0 : _volume).catchError((_) {});
      } catch (_) {}
    }
    notifyListeners();
  }

  void toggleMute() {
    _cancelAutomixFade(restore: false);
    if (_isMuted) {
      _isMuted = false;
      _volume = _prevVolume > 0 ? _prevVolume : 0.5;
    } else {
      _prevVolume = _volume;
      _isMuted = true;
    }
    if (AudioCapabilities.isWindows) {
      _windowsVolumeTouched = true;
      _applyWindowsVolume();
      _scheduleWindowsVolumePersist();
    } else {
      try {
        // ignore: discarded_futures
        _audioPlayer.setVolume(_isMuted ? 0.0 : _volume).catchError((_) {});
      } catch (_) {}
    }
    notifyListeners();
  }

  void toggleShuffle() {
    _isShuffle = !_isShuffle;
    _syncEngineTransitions();
    notifyListeners();
  }

  void toggleRepeat() {
    switch (_repeatMode) {
      case PlaybackRepeatMode.off:
        _repeatMode = PlaybackRepeatMode.all;
        break;
      case PlaybackRepeatMode.all:
        _repeatMode = PlaybackRepeatMode.one;
        break;
      case PlaybackRepeatMode.one:
        _repeatMode = PlaybackRepeatMode.off;
        break;
    }
    _syncEngineTransitions();
    notifyListeners();
  }

  void toggleLike(String songId) {
    var changed = false;
    final index = _allSongs.indexWhere((s) => s.id == songId);
    if (index != -1) {
      _allSongs[index].isLiked = !_allSongs[index].isLiked;
      changed = true;
      final newStatus = _allSongs[index].isLiked;
      for (final q in _queue) {
        if (q.id == songId) q.isLiked = newStatus;
      }
    } else {
      final qIndex = _queue.indexWhere((s) => s.id == songId);
      if (qIndex != -1) {
        _queue[qIndex].isLiked = !_queue[qIndex].isLiked;
        changed = true;
        if (_queue[qIndex].isLiked) {
          _allSongs.add(_queue[qIndex]);
          _markSongsChanged();
        }
      }
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// Call whenever songs are added to or removed from [_allSongs].
  void _markSongsChanged() {
    _songsRevision++;
  }

  Song? songById(String id) {
    if (_indexedSongsRevision != _songsRevision) {
      _songIndex.clear();
      // Keep the first occurrence for duplicate ids, matching the previous
      // linear scan.
      for (final song in _allSongs) {
        _songIndex.putIfAbsent(song.id, () => song);
      }
      _indexedSongsRevision = _songsRevision;
    }
    return _songIndex[id];
  }

  void addToQueue(Song song) {
    _queue.add(song);
    notifyListeners();
  }

  void enqueue(Song song) => addToQueue(song);

  void enqueueNext(Song song) {
    if (_queue.isEmpty || _currentIndex < 0 || _currentIndex >= _queue.length) {
      _queue.add(song);
    } else {
      _queue.insert(_currentIndex + 1, song);
    }
    _preloadNextQueueSong();
    notifyListeners();
  }

  void enqueueList(List<Song> songs) {
    _queue.addAll(songs);
    notifyListeners();
  }

  void removeFromQueue(int index) {
    if (index >= 0 && index < _queue.length && _queue.length > 1) {
      if (index == _currentIndex) {
        next();
      }
      _queue.removeAt(index);
      if (_currentIndex >= _queue.length) {
        _currentIndex = _queue.length - 1;
      }
      _preloadNextQueueSong();
      notifyListeners();
    }
  }

  /// Load and play the current song's audio URL or asset.
  /// Resolves the optimal AudioSource for [song] with multi-tier resilience:
  /// 1. Cached offline audio file on disk
  /// 2. Local audio file on disk
  /// 3. Bundled asset in app package (direct asset URI or extracted file)
  /// 4. Remote HTTP stream (if online and not expired)
  /// 5. Bundled offline fallback asset
  Future<AudioSource> _resolveAudioSource(
    Song song,
    MediaItem mediaItem, {
    bool forceAsset = false,
    bool cachePlayback = true,
  }) async {
    // Materialise an HLS playlist before ExoPlayer sees it: the playlist URL
    // is not a directly playable source and it expires.
    var triedHlsMaterialisation = false;
    if (SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) {
      triedHlsMaterialisation = true;
      final materialised = await _materializeHlsAudio(song);
      if (materialised) {
        final file = File(song.audioUrl);
        if (file.existsSync()) {
          return AudioSource.file(file.path, tag: mediaItem);
        }
      }
    }

    // Drop unplayable .m3u8 or expired googlevideo streams so ExoPlayer is never sent unplayable sources
    if ((song.audioUrl.toLowerCase().contains('.m3u8') &&
            !SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) ||
        (song.audioUrl.contains('googlevideo.com') &&
            _isGoogleVideoExpired(song.audioUrl))) {
      song.audioUrl = '';
      song.isYouTubeAudio = true;
      song.isPreview = false;
    }

    WebOfflineAudioStore? cachedWebStore;
    var cachedWebIsPreview = false;

    // Set when a cached preview is held in reserve while the online enrichment
    // branch below tries to select a full source.
    var cachedPreviewFallback = false;

    // 0b. Audio downloaded into the browser Cache API. Native builds never
    // populate this store, so the lookup is web-only.
    if (!forceAsset && kIsWeb) {
      await _hydrateWebAudioStore();
      await _hydrateWebAudioStore(_webStreamingAudioStore);
      final persistentStore = _webAudioStore;
      final streamingStore = _webStreamingAudioStore;
      if (persistentStore?.has(song.id) ?? false) {
        cachedWebStore = persistentStore;
      } else if (streamingStore?.has(song.id) ?? false) {
        cachedWebStore = streamingStore;
      }
      cachedWebIsPreview = cachedWebStore?.isPreview(song.id) ?? false;
      final isOnline = await _isDeviceOnline();
      // Prefer verified full cached copies and play a cached preview when it
      // is the only available source for offline playback. While online, a
      // cached preview is kept in reserve instead of being skipped: the
      // enrichment branch below gets a chance to select a full source, and the
      // preview is used for playback when it does not.
      if (cachedWebStore != null && (!cachedWebIsPreview || !isOnline)) {
        final blobUrl = await cachedWebStore.objectUrl(song.id);
        if (blobUrl != null && blobUrl.isNotEmpty) {
          _offlineFallbackIds.remove(song.id);
          song.isYouTubeAudio = false;
          song.isPreview = cachedWebIsPreview;
          return AudioSource.uri(Uri.parse(blobUrl), tag: mediaItem);
        }
      } else if (cachedWebStore != null) {
        cachedPreviewFallback = true;
      }
      // A desktop/Android file path is meaningless in the browser: clear it
      // so the online enrichment branch can resolve a stream.
      if (_isLocalAudioPath(song.audioUrl)) {
        song.audioUrl = '';
        song.isYouTubeAudio = true;
        song.isPreview = false;
      }
    }

    // 0. Dedicated check for Lips of an Angel: use bundled high-fidelity asset (4:21 full track)
    if (!forceAsset &&
        !song.id.startsWith('spotify-') &&
        !song.id.startsWith('itunes-') &&
        song.title.toLowerCase().contains('lips of an angel')) {
      final matching = _cleanAssetUri(_getOfflineAssetFallback(song));
      if (matching.isNotEmpty) {
        if (kIsWeb) {
          // Browsers cannot extract the asset to disk: stream the bundled
          // asset URL instead of probing the filesystem.
          song.duration = const Duration(minutes: 4, seconds: 21);
          song.isPreview = false;
          song.isYouTubeAudio = false;
          _offlineFallbackIds.remove(song.id);
          return AudioSource.uri(_webAssetUri(matching), tag: mediaItem);
        }
        final extracted = await _extractAssetToFile(matching);
        if (File(extracted).existsSync() &&
            File(extracted).lengthSync() > 1024) {
          song.audioUrl = extracted;
          song.duration = const Duration(minutes: 4, seconds: 21);
          song.isPreview = false;
          song.isYouTubeAudio = false;
          _offlineFallbackIds.remove(song.id);
          _syncSongPathToQueueAndDb(song);
          return AudioSource.file(extracted, tag: mediaItem);
        }
      }
    }

    // 1. Cached offline audio file on disk
    if (!forceAsset) {
      final cached = await _findCachedAudioFile(song.id);
      if (cached != null && cached.existsSync() && cached.lengthSync() > 1024) {
        song.audioUrl = cached.path;
        final isComplete = await _isCompleteOfflineFile(song.id, cached);
        song.isPreview = !isComplete;
        song.isYouTubeAudio = false;
        _offlineFallbackIds.remove(song.id);
        _syncSongPathToQueueAndDb(song);
        return AudioSource.file(cached.path, tag: mediaItem);
      }
    }

    // 2. Local audio file on disk
    if (!forceAsset &&
        !kIsWeb &&
        song.audioUrl.isNotEmpty &&
        !song.audioUrl.startsWith('http://') &&
        !song.audioUrl.startsWith('https://') &&
        !song.audioUrl.startsWith('assets/') &&
        !song.audioUrl.startsWith('asset:/')) {
      final f = File(song.audioUrl);
      if (f.existsSync() && f.lengthSync() > 1024) {
        return AudioSource.file(f.path, tag: mediaItem);
      } else {
        final cachedOnDevice = await _findCachedAudioFile(song.id);
        if (cachedOnDevice != null &&
            cachedOnDevice.existsSync() &&
            cachedOnDevice.lengthSync() > 1024) {
          song.audioUrl = cachedOnDevice.path;
          final isComplete = await _isCompleteOfflineFile(
            song.id,
            cachedOnDevice,
          );
          song.isPreview = !isComplete;
          song.isYouTubeAudio = false;
          _syncSongPathToQueueAndDb(song);
          return AudioSource.file(cachedOnDevice.path, tag: mediaItem);
        } else {
          // Reset stale/preview path so remote playback or online enrichment can execute!
          song.audioUrl = '';
          song.isYouTubeAudio = true;
          song.isPreview = false;
        }
      }
    }

    // 3. Bundled asset in app package
    if (!forceAsset &&
        (song.audioUrl.startsWith('assets/') ||
            song.audioUrl.startsWith('asset:/'))) {
      final clean = _cleanAssetUri(song.audioUrl);
      if (kIsWeb) {
        // Browser playback streams the asset over HTTP; native extraction and
        // file probes are unavailable here.
        if (clean.isNotEmpty) {
          return AudioSource.uri(_webAssetUri(clean), tag: mediaItem);
        }
        // Nothing playable in this row: fall through to the later branches.
        song.audioUrl = '';
        song.isYouTubeAudio = true;
      } else {
        final extracted = await _extractAssetToFile(clean);
        if (File(extracted).existsSync() &&
            File(extracted).lengthSync() > 1024) {
          return AudioSource.file(extracted, tag: mediaItem);
        }
        return AudioSource.uri(Uri.parse('asset:///$clean'), tag: mediaItem);
      }
    }

    // 4. Remote HTTP stream or opportunistic online enrichment
    if (!forceAsset &&
        (song.audioUrl.isEmpty ||
            song.audioUrl.startsWith('http://') ||
            song.audioUrl.startsWith('https://'))) {
      final online = await _isDeviceOnline();
      if (online) {
        final needsFreshAudio =
            song.audioUrl.isEmpty ||
            song.isPreview ||
            song.audioUrl.contains('googlevideo.com') ||
            song.audioUrl.toLowerCase().contains('.m3u8') ||
            _isGoogleVideoExpired(song.audioUrl);

        if (needsFreshAudio) {
          if (song.audioUrl.isEmpty || song.isPreview) {
            // Track with no full audio or on preview: prioritize resolving full-length track
            final fullPass = _ensureEnrichment(song, fastImport: true);
            try {
              await fullPass.timeout(const Duration(seconds: 12));
            } catch (_) {}
            // The URL is read below, so a hot-swap queued while we waited
            // would only reload the same source a second later if full audio already landed.
            if (currentSong?.id == song.id &&
                song.audioUrl.isNotEmpty &&
                !song.isPreview) {
              _pendingHotSwapReload = false;
            }
          } else {
            unawaited(_ensureEnrichment(song, fastImport: true));
          }
        }
        if (!triedHlsMaterialisation &&
            SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) {
          final materialised = await _materializeHlsAudio(song);
          if (materialised) {
            final file = File(song.audioUrl);
            if (file.existsSync()) {
              return AudioSource.file(file.path, tag: mediaItem);
            }
          }
        }
        if (!kIsWeb &&
            _isLocalAudioPath(song.audioUrl) &&
            File(song.audioUrl).existsSync()) {
          return AudioSource.file(song.audioUrl, tag: mediaItem);
        }
        if (cachePlayback &&
            song.audioUrl.isNotEmpty &&
            !song.audioUrl.toLowerCase().contains('.m3u8')) {
          unawaited(_cacheAudioOffline(song));
        }
        if (song.audioUrl.isNotEmpty &&
            !song.audioUrl.toLowerCase().contains('.m3u8') &&
            (song.audioUrl.startsWith('http://') ||
                song.audioUrl.startsWith('https://')) &&
            !(cachedPreviewFallback && song.isPreview)) {
          final isGv = song.audioUrl.contains('googlevideo.com');
          return AudioSource.uri(
            Uri.parse(song.audioUrl),
            headers: {
              'User-Agent': isGv
                  ? TrackEnrichmentService.ytAndroidUserAgent
                  : TrackEnrichmentService.browserUserAgent,
            },
            tag: mediaItem,
          );
        }
      }
    }

    // The online enrichment branch did not select a full source: play the
    // cached preview held in reserve rather than skipping it.
    if (cachedPreviewFallback) {
      final blobUrl = await cachedWebStore?.objectUrl(song.id);
      if (blobUrl != null && blobUrl.isNotEmpty) {
        _offlineFallbackIds.remove(song.id);
        song.isYouTubeAudio = false;
        song.isPreview = cachedWebStore?.isPreview(song.id) ?? true;
        return AudioSource.uri(Uri.parse(blobUrl), tag: mediaItem);
      }
    }

    // 5. Offline fallback asset (only if an asset actually matches this song and is not imported)
    if (!song.id.startsWith('spotify-') && !song.id.startsWith('itunes-')) {
      final fallbackAsset = _cleanAssetUri(_getOfflineAssetFallback(song));
      if (fallbackAsset.isNotEmpty) {
        _offlineFallbackIds.add(song.id);
        if (kIsWeb) {
          return AudioSource.uri(_webAssetUri(fallbackAsset), tag: mediaItem);
        }
        final extracted = await _extractAssetToFile(fallbackAsset);
        if (File(extracted).existsSync() &&
            File(extracted).lengthSync() > 1024) {
          return AudioSource.file(extracted, tag: mediaItem);
        }
        return AudioSource.uri(
          Uri.parse('asset:///$fallbackAsset'),
          tag: mediaItem,
        );
      }
    }

    if (song.audioUrl.isNotEmpty &&
        !song.audioUrl.toLowerCase().contains('.m3u8') &&
        (song.audioUrl.startsWith('http://') ||
            song.audioUrl.startsWith('https://'))) {
      final isGv = song.audioUrl.contains('googlevideo.com');
      return AudioSource.uri(
        Uri.parse(song.audioUrl),
        headers: {
          'User-Agent': isGv
              ? TrackEnrichmentService.ytAndroidUserAgent
              : TrackEnrichmentService.browserUserAgent,
        },
        tag: mediaItem,
      );
    }

    throw StateError('No audio source available for ${song.title}');
  }

  // ---------------------------------------------------------------------
  // Listening history (Recents + Listening Stats)
  // ---------------------------------------------------------------------

  int? _activeHistoryEntryId;
  String? _activeHistorySongId;
  int _activeHistoryStartSeconds = 0;
  int _activeHistorySongDurationSeconds = 0;
  int _historyToken = 0;
  bool _historyStartPending = false;

  /// Writes a history row when audio actually starts for [song]. Repeated
  /// calls for the same active song (resume, retry, hot-swap) are ignored.
  void _startListeningHistory(Song song) {
    if (_activeHistorySongId == song.id &&
        (_activeHistoryEntryId != null || _historyStartPending)) {
      return;
    }
    _finishListeningHistory();
    _activeHistorySongId = song.id;
    _activeHistoryStartSeconds = _currentPosition.inSeconds;
    _activeHistorySongDurationSeconds = song.duration.inSeconds;
    _activeHistoryEntryId = null;
    final userId = AuthService.instance.currentUserId;
    if (userId.isEmpty) return;
    _historyStartPending = true;
    final token = ++_historyToken;
    final songId = song.id;
    unawaited(() async {
      try {
        final id = await LocalDatabase.instance.recordListeningStart(
          userId: userId,
          songId: songId,
          title: song.title,
          artist: song.artist,
          album: song.album,
          imageUrl: song.imageUrl,
        );
        if (token == _historyToken && _activeHistorySongId == songId) {
          _activeHistoryEntryId = id;
        } else {
          // The session ended before the insert returned: keep the play in
          // Recents/Stats but with no measured listening time.
          await LocalDatabase.instance.finishListeningEntry(
            id: id,
            listenedSeconds: 0,
            completed: false,
          );
        }
      } catch (_) {
      } finally {
        if (token == _historyToken) _historyStartPending = false;
      }
    }());
  }

  /// Finalises the active history row using the playback position delta.
  void _finishListeningHistory({bool completed = false}) {
    final id = _activeHistoryEntryId;
    final startSeconds = _activeHistoryStartSeconds;
    final durationSeconds = _activeHistorySongDurationSeconds;
    _activeHistoryEntryId = null;
    _activeHistorySongId = null;
    _activeHistoryStartSeconds = 0;
    _activeHistorySongDurationSeconds = 0;
    _historyStartPending = false;
    _historyToken++;
    if (id == null) return;
    var listened = _currentPosition.inSeconds - startSeconds;
    if (listened < 0) listened = 0;
    if (completed && listened < 1) listened = durationSeconds;
    if (durationSeconds > 0 && listened > durationSeconds) {
      listened = durationSeconds;
    }
    if (listened > 24 * 60 * 60) listened = 24 * 60 * 60;
    unawaited(
      LocalDatabase.instance
          .finishListeningEntry(
            id: id,
            listenedSeconds: listened,
            completed: completed,
          )
          .catchError((_) {}),
    );
  }

  /// Load and play the current song's audio URL or asset.
  ///
  /// Multi-tier resilience ensures imported Spotify playlists across all accounts
  /// produce real, audible, high-fidelity sound through speakers/headphones
  /// while keeping the progress slider and lyrics tracker in perfect real-time sync.
  Future<void> _playCurrentSongAudio() async {
    final song = currentSong;
    if (song == null) return;
    if (_isExplicitBlocked(song)) {
      _isPlaying = false;
      _notifyExplicitBlocked(song);
      return;
    }
    // A row quarantined after two failed remote loads must not reuse a URL
    // still attached to this in-memory instance (the startup merge used to keep
    // one alive). Clearing it here makes playback fail fast, marks the row
    // unavailable and advances the queue instead of stalling on a 403.
    await _abandonedRemoteLoaded;
    if (_abandonedRemoteIds.contains(song.id) &&
        (song.audioUrl.startsWith('http://') ||
            song.audioUrl.startsWith('https://'))) {
      song.audioUrl = '';
      song.isYouTubeAudio = false;
      song.isPreview = false;
    }
    // A stale half-fade from an interrupted transition must not leave the new
    // track quieter than the user's slider value. A completed fade-out sets
    // [_automixFadeInPending], which is the only case we keep the 0-volume.
    if (!_automixFadeInPending) {
      _automixFadeTimer?.cancel();
      _automixFadeTimer = null;
      _automixFadeLevel = null;
    }
    if (_isPlayingAudioInProgress) {
      // A different song was requested (skip / previous / tap) while another
      // load is still running. Previously this returned silently, so the new
      // song never loaded and the old attempt finished against the old song:
      // muted, frozen slider, frozen lyrics. Supersede the old attempt and
      // have its `finally` block start the current song.
      final loadingId = _loadingSongId;
      if (loadingId != null && loadingId != song.id) {
        _playSessionId++;
        _pendingHotSwapReload = true;
        _pendingHotSwapResumePosition = Duration.zero;
        _audioPlayerHasSource = false;
        _loadedSongId = null;
        _logDiag(
          'play superseded by a newer request — aborting old load',
          song: song,
        );
        try {
          // ignore: discarded_futures
          _audioPlayer.stop().catchError((_) {});
        } catch (_) {}
      }
      return;
    }
    _isPlayingAudioInProgress = true;
    _loadingSongId = song.id;
    _unavailableIds.remove(song.id);

    final sessionId = ++_playSessionId;

    try {
      // Library tracks are imported and resolve their audio at play time.
      // Until the new source loads, the player still holds the PREVIOUS track:
      // its position kept feeding the new song's progress slider and lyrics
      // tracker (stuck / wrong) and its volume state leaked into the new track.
      // Drop it first. Bundled songs resolve instantly and are left as they are.
      if (_isDownloadableCatalogId(song.id)) {
        _audioPlayerHasSource = false;
        _loadedSongId = null;
        try {
          await _audioPlayer.stop().timeout(const Duration(seconds: 1));
        } catch (_) {}
      }
      if (sessionId != _playSessionId || _disposed) return;

      final playStart = DateTime.now();
      _logDiag('PLAY REQUESTED', song: song);
      final online = await _isDeviceOnline();
      _logDiag(
        'online=$online',
        song: song,
        since: DateTime.now().difference(playStart),
      );

      // Opportunistic upgrade: if online and song is on fallback or preview,
      // fire background enrichment without blocking audible playback.
      final needsUpgrade = _needsFreshStream(song);

      if (online && needsUpgrade && !_enrichingIds.contains(song.id)) {
        // Fire-and-forget. Awaiting enrichment here blocked playback for up to
        // 12s before setAudioSource() even ran, which is the ~10s "delay then
        // play" the user sees on imported Spotify tracks. The resolved
        // full-track URL hot-swaps in via _applyEnrichment when it lands.
        // ignore: discarded_futures
        _ensureEnrichment(song, fastImport: true);
      }

      // Ensure audioUrl is valid (check for empty or deleted local file paths)
      final isLocalPath =
          song.audioUrl.isNotEmpty &&
          !song.audioUrl.startsWith('http://') &&
          !song.audioUrl.startsWith('https://') &&
          !song.audioUrl.startsWith('assets/') &&
          !song.audioUrl.startsWith('asset:/');
      if ((song.audioUrl.toLowerCase().contains('.m3u8') &&
              !SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) ||
          (song.audioUrl.contains('googlevideo.com') &&
              _isGoogleVideoExpired(song.audioUrl))) {
        song.audioUrl = '';
        song.isYouTubeAudio = true;
        song.isPreview = false;
      }
      if (song.audioUrl.isEmpty ||
          (isLocalPath && !File(song.audioUrl).existsSync())) {
        final cached = await _findCachedAudioFile(song.id);
        if (cached != null &&
            cached.existsSync() &&
            cached.lengthSync() > 1024) {
          song.audioUrl = cached.path;
          _offlineFallbackIds.remove(song.id);
        } else {
          final fallback = _cleanAssetUri(_getOfflineAssetFallback(song));
          if (fallback.isNotEmpty) {
            song.audioUrl = fallback;
            _offlineFallbackIds.add(song.id);
          } else {
            song.audioUrl = '';
          }
        }
      }

      _ensureOfflineLyrics(song);

      final mediaItem = await _createSafeMediaItem(song);
      final audioSource = await _resolveAudioSource(song, mediaItem);
      // The user skipped while the source was resolving: never load the old
      // song's source over the new request.
      if (sessionId != _playSessionId || _disposed) return;
      _logDiag(
        'source resolved, loading',
        song: song,
        since: DateTime.now().difference(playStart),
      );
      unawaited(_logPlaybackDiagnostics('PRE-LOAD', song));

      // The patched Android sink reads the mono flag when it configures for
      // this source, so push it before the load rather than after.
      unawaited(_pushMonoSettingToJustAudio());

      final loadStart = DateTime.now();
      try {
        await _audioPlayer
            .setAudioSource(audioSource)
            .timeout(const Duration(seconds: 8));
        _logDiag(
          'setAudioSource OK in ${DateTime.now().difference(loadStart).inMilliseconds}ms',
          song: song,
        );
        _markSourceLoaded(song);
        _clearSilentRetry();
      } on MissingPluginException {
        _audioPlayerHasSource = false;
        _loadedSongId = null;
      } catch (loadErr) {
        // Aborted because a newer play request superseded this one: skip the
        // slow online recovery chain, the new attempt takes over.
        if (sessionId != _playSessionId || _disposed) return;
        _logDiag(
          'setAudioSource FAILED in ${DateTime.now().difference(loadStart).inMilliseconds}ms: $loadErr',
          song: song,
        );
        debugPrint(
          '[MusicPlayerController] Primary setAudioSource failed ($loadErr)',
        );
        // A broken source (for example an expired YouTube signature that keeps
        // answering 403) fails the same way no matter how often it is
        // re-resolved. Allow one automatic retry, then mark the row
        // unavailable and move on instead of looping forever.
        if (_registerPlaybackFailure(song)) {
          _abandonPlayback(song);
          return;
        }
        var recovered = false;

        // Re-resolve the stream: a fresh full-length source first (Saavn →
        // YouTube → web search), preview-only as a last resort.
        final online = await _isDeviceOnline();
        _logDiag('recovery: online=$online', song: song);
        if (online) {
          debugPrint(
            '[MusicPlayerController] Attempting stream fallback recovery for ${song.title}...',
          );
          try {
            try {
              await _audioPlayer.stop();
            } catch (_) {}
            // Share the in-flight pass when one exists so recovery never pays
            // for a second lookup on top of the one already running.
            final failedUrl = song.audioUrl;
            final failedVideoId = song.youtubeVideoId;
            _enrichment.clearGooglevideoThrottle();
            song.audioUrl = '';
            song.youtubeVideoId =
                ''; // Clear failed video ID so recovery doesn't loop
            // Bound the whole re-resolve: the inner chain can otherwise run
            // up to ~35s with the player silent and the slider frozen.
            await _ensureRecoverableAudio(
              song,
              failedUrl: failedUrl,
              failedVideoId: failedVideoId,
            ).timeout(const Duration(seconds: 12), onTimeout: () {});
            if (sessionId != _playSessionId || _disposed) return;
            var retryUrl = song.audioUrl;
            if (SoundCloudHlsDownloader.isHlsPlaylistUrl(retryUrl)) {
              if (await _materializeHlsAudio(song)) retryUrl = song.audioUrl;
            }
            // Retry whatever the resolve produced.
            if (retryUrl.isNotEmpty &&
                !retryUrl.toLowerCase().contains('.m3u8') &&
                retryUrl != failedUrl) {
              final isGv = retryUrl.contains('googlevideo.com');
              final retrySource = _isLocalAudioPath(retryUrl)
                  ? AudioSource.file(retryUrl, tag: mediaItem)
                  : AudioSource.uri(
                      Uri.parse(retryUrl),
                      headers: {
                        'User-Agent': isGv
                            ? TrackEnrichmentService.ytAndroidUserAgent
                            : TrackEnrichmentService.browserUserAgent,
                      },
                      tag: mediaItem,
                    );
              await _audioPlayer
                  .setAudioSource(retrySource)
                  .timeout(const Duration(seconds: 8));
              _markSourceLoaded(song);
              recovered = true;
              // Crucial: clear pending hot swap so finally block does not trigger a duplicate reload
              _pendingHotSwapReload = false;
              _logDiag('recovery: retried fresh URL and it loaded', song: song);
            } else {
              _logDiag(
                'recovery: no fresh URL (retryUrl=${retryUrl.isEmpty ? "empty" : "same-failed"})',
                song: song,
              );
            }
          } catch (err) {
            debugPrint('[MusicPlayerController] Live fallback failed: $err');
            _logDiag('recovery: retry threw — $err', song: song);
          }
        } else {
          _logDiag('recovery SKIPPED — device reported offline', song: song);
        }

        if (!recovered) {
          final matchingAsset = _cleanAssetUri(_getOfflineAssetFallback(song));
          _logDiag(
            'recovery: asset=${matchingAsset.isEmpty ? "none" : matchingAsset}',
            song: song,
          );
          if (matchingAsset.isNotEmpty) {
            _offlineFallbackIds.add(song.id);
            try {
              await _audioPlayer.stop();
            } catch (_) {}
            try {
              final fallbackSource = await _resolveAudioSource(
                song,
                mediaItem,
                forceAsset: true,
              );
              await _audioPlayer
                  .setAudioSource(fallbackSource)
                  .timeout(const Duration(seconds: 6));
              _markSourceLoaded(song);
              recovered = true;
            } catch (fbErr) {
              debugPrint(
                '[MusicPlayerController] Fallback setAudioSource failed: $fbErr',
              );
              _audioPlayerHasSource = false;
              _loadedSongId = null;
            }
          } else {
            _audioPlayerHasSource = false;
            _loadedSongId = null;
          }
        }
      }

      if (sessionId != _playSessionId) {
        _logDiag(
          'session superseded ($sessionId != $_playSessionId) — abandoning attempt',
          song: song,
        );
        return;
      }

      _ytRefreshAttemptedIds.remove(song.id);
      _playbackTimer?.cancel();

      if (_isPlaying) {
        _unmuteOnPlay();
        _activateAudioSession();
        _lastPositionUpdate = DateTime.now();
      }
      final effectiveVolume = _outputVolume;
      try {
        await _audioPlayer.setVolume(effectiveVolume);
      } catch (_) {}

      if (_isPlaying) {
        _startTimer();
        if (_audioPlayerHasSource) {
          try {
            unawaited(
              _audioPlayer.play().catchError((playErr) {
                debugPrint('[MusicPlayerController] play() error: $playErr');
                // ignore: discarded_futures
                _handleAudioLoadFailure(song);
              }),
            );
            _maybeStartAutomixFadeIn();
            _startListeningHistory(song);
            if (sessionId == _playSessionId) {
              try {
                await _audioPlayer.setVolume(_outputVolume);
              } catch (_) {}
              _scheduleVolumeReasserts();
              _preloadNextQueueSong();
              if ((kIsWeb || song.audioUrl.isNotEmpty) &&
                  !song.audioUrl.startsWith('assets/') &&
                  !song.audioUrl.startsWith('asset:/')) {
                unawaited(_cacheAudioOffline(song));
              }
            }
          } catch (playErr) {
            debugPrint(
              '[MusicPlayerController] play() failed: $playErr, recovering…',
            );
            await _handleAudioLoadFailure(song);
          }
        } else {
          _cancelStallWatchdog();
          _startTimer();
          _logDiag(
            'no source after recovery — scheduling silent retry',
            song: song,
          );
          _scheduleSilentRetry(song, sessionId);
        }
      }
    } catch (e) {
      if (sessionId != _playSessionId || _disposed) return;
      debugPrint('Audio playback load error for ${song.title}: $e');
      await _handleAudioLoadFailure(song);
    } finally {
      _isPlayingAudioInProgress = false;
      _loadingSongId = null;
      _logDiag(
        'play attempt finished: hasSource=$_audioPlayerHasSource '
        'session=$sessionId/$_playSessionId playing=$_isPlaying '
        'pendingSwap=$_pendingHotSwapReload',
        song: song,
      );

      // A full-track enrichment arrived while we were mid-load and was
      // deferred. Now that we are done, honour it so the new URL actually
      // gets loaded instead of leaving the player on the old source.
      if (_pendingHotSwapReload && !_disposed) {
        _pendingHotSwapReload = false;
        final resumePos = _pendingHotSwapResumePosition;
        _pendingHotSwapResumePosition = Duration.zero;
        _logDiag('executing deferred hot-swap reload', song: song);
        if (_isPlaying) {
          _unmuteOnPlay();
          _lastPositionUpdate = DateTime.now();
          _startTimer();
        }
        // ignore: discarded_futures
        _playCurrentSongAudio().then((_) {
          if (resumePos > Duration.zero) {
            seekTo(resumePos);
          }
        });
      }
    }
  }

  /// Keeps the desktop engine's transition mode in sync with the settings.
  void _syncEngineTransitions() {
    _audioPlayer.setTransition(
      gapless: _gaplessPlayback,
      crossfadeSeconds: _automix ? _crossfadeSeconds : 0,
    );
    _preloadNextQueueSong();
  }

  /// Resolves and preloads the next track.
  ///
  /// On mobile this only warms up enrichment, exactly as before. On Windows it
  /// also gives the engine the next audio source so it can overlap the
  /// transition instead of waiting for the completion signal.
  void _preloadNextQueueSong() {
    if (_disposed || _queue.isEmpty || _currentIndex < 0) return;
    // Preloading only makes sense once a track is actually loaded; otherwise
    // startup/settings changes would resolve a source nobody is going to use.
    if (!_audioPlayerHasSource) return;

    final nextIndex = _nextQueueIndexForPreload();
    if (nextIndex == null) {
      _audioPlayer.cancelPreload();
      return;
    }
    final nextSong = _queue[nextIndex];

    if (needsFullTrack(nextSong)) {
      if (!_enrichingIds.contains(nextSong.id) &&
          !_pendingEnrichment.containsKey(nextSong.id)) {
        // ignore: discarded_futures
        _ensureEnrichment(nextSong, fastImport: true);
      }
    }

    if (!_audioPlayer.supportsNativeDsp) return;
    // Gapless off means the user asked for a gap; Automix must not override
    // that (the settings screen documents the same precedence).
    if (!_gaplessPlayback ||
        _repeatMode == PlaybackRepeatMode.one ||
        needsFullTrack(nextSong) ||
        isLocatingStatus(nextSong) ||
        _abandonedRemoteIds.contains(nextSong.id) ||
        SoundCloudHlsDownloader.isHlsPlaylistUrl(nextSong.audioUrl) ||
        nextSong.audioUrl.isEmpty) {
      _audioPlayer.cancelPreload();
      return;
    }

    final currentId = currentSong?.id;
    unawaited(_preloadEngineTrack(nextSong, currentId));
  }

  /// Index the engine should preload. Shuffle picks a candidate here so the
  /// engine and the eventual automatic advance agree on the same song.
  int? _nextQueueIndexForPreload() {
    if (_repeatMode == PlaybackRepeatMode.one) return null;
    if (_isShuffle) {
      final candidates = <int>[];
      for (var i = 0; i < _queue.length; i++) {
        if (i == _currentIndex) continue;
        if (!isLocatingStatus(_queue[i]) && !_isExplicitBlocked(_queue[i])) {
          candidates.add(i);
        }
      }
      if (candidates.isEmpty) return null;
      return candidates[Random().nextInt(candidates.length)];
    }
    return nextPlayableTrackIndex(
      _queue,
      _currentIndex,
      _repeatMode == PlaybackRepeatMode.all,
      isBlocked: _isExplicitBlocked,
    );
  }

  Future<void> _preloadEngineTrack(Song song, String? currentId) async {
    try {
      // A lightweight tag is enough here; artwork resolution is only needed
      // for the media notification on mobile.
      final mediaItem = MediaItem(
        id: song.id,
        title: song.title,
        artist: song.artist,
        album: song.album,
      );
      final source = await _resolveAudioSource(
        song,
        mediaItem,
        cachePlayback: false,
      );
      if (_disposed || currentSong?.id != currentId || !_queue.contains(song)) {
        return;
      }
      if (source is! UriAudioSource) return;
      await _audioPlayer.preloadNext(
        EnginePreload(
          songId: song.id,
          uri: source.uri.isScheme('file')
              ? source.uri.toFilePath()
              : source.uri.toString(),
          headers: source.headers,
        ),
      );
    } catch (error) {
      debugPrint('[MusicPlayerController] Next-track preload failed: $error');
    }
  }

  /// The desktop engine started the preloaded track near the end of the
  /// previous one. Mirror that in the queue/UI without touching audio.
  void _onEngineHandoff(EngineHandoff handoff) {
    if (_disposed) return;
    final index = _queue.indexWhere((song) => song.id == handoff.songId);
    if (index < 0) {
      // The preloaded track was removed from the queue while it was fading
      // in. There is no queue state to represent it, so stop honestly.
      _audioPlayerHasSource = false;
      _loadedSongId = null;
      _isPlaying = false;
      unawaited(_audioPlayer.stop().catchError((_) {}));
      notifyListeners();
      return;
    }
    final song = _queue[index];
    if (currentSong?.id == song.id) return;

    // The outgoing track reached the transition window, so count it as
    // completed instead of a skip in listening history.
    _finishListeningHistory(completed: true);
    _currentIndex = index;
    _currentPosition = Duration.zero;
    _positionNotifier.value = Duration.zero;
    _audioDuration = _audioPlayer.duration ?? song.duration;
    _completionHandled = false;
    _pendingHotSwapReload = false;
    _isPlaying = true;
    _markSourceLoaded(song);
    _unmuteOnPlay();
    _lastPositionUpdate = DateTime.now();
    _cancelStallWatchdog();
    _playbackTimer?.cancel();
    _startTimer();
    _startListeningHistory(song);
    if (song.audioUrl.isNotEmpty &&
        !song.audioUrl.startsWith('assets/') &&
        !song.audioUrl.startsWith('asset:/')) {
      unawaited(_cacheAudioOffline(song));
    }
    notifyListeners();
    _preloadNextQueueSong();
  }

  /// Shared recovery for sync load errors and async media failures.
  Future<void> _handleAudioLoadFailure(Song song) async {
    if (_disposed || song.id != currentSong?.id) return;
    _cancelStallWatchdog();
    _logDiag('AUDIO LOAD FAILURE RECOVERY ENTERED', song: song);

    // Prevent redundant recovery loops if already running fallback with active source
    if (_offlineFallbackIds.contains(song.id) && _audioPlayerHasSource) {
      return;
    }

    // 1. Check if offline cached file exists before trying online recovery
    final cached = await _findCachedAudioFile(song.id);
    if (cached != null &&
        song.audioUrl != cached.path &&
        cached.existsSync() &&
        cached.lengthSync() > 1024) {
      debugPrint('Recovering with offline cached file: ${cached.path}');
      song.audioUrl = cached.path;
      _offlineFallbackIds.remove(song.id);
      _syncSongPathToQueueAndDb(song);
      if (song.id == currentSong?.id) {
        await _playCurrentSongAudio();
        return;
      }
    }

    // 2. Online stream recovery: if connected, try to refresh full stream
    // Bounded retry: the custom fallback above already gave the cached file a
    // chance. A second failed load means automatic recovery is done; retrying
    // the same broken source is what left the player stuck before.
    if (_registerPlaybackFailure(song)) {
      _abandonPlayback(song);
      return;
    }
    final online = await _isDeviceOnline();
    if (online && !_ytRefreshAttemptedIds.contains(song.id)) {
      _ytRefreshAttemptedIds.add(song.id);
      _enforceSessionCaps();
      try {
        final failedUrl = song.audioUrl;
        final failedVideoId = song.youtubeVideoId;
        song.audioUrl = '';
        song.youtubeVideoId =
            ''; // Clear failed video ID to break infinite recovery loops
        try {
          await _ensureRecoverableAudio(
            song,
            failedUrl: failedUrl,
            failedVideoId: failedVideoId,
          );
        } catch (_) {}
        if (SoundCloudHlsDownloader.isHlsPlaylistUrl(song.audioUrl)) {
          await _materializeHlsAudio(song);
        }
        if (song.audioUrl.isNotEmpty &&
            !song.audioUrl.toLowerCase().contains('.m3u8')) {
          if (song.id == currentSong?.id) {
            await _playCurrentSongAudio();
            return;
          }
        }
      } catch (_) {}
    }

    // Recovery can outlive the track it started for (the queue may have
    // auto-skipped or the user tapped another song). Never let that stale
    // pass replace or skip the track that is actually playing now.
    if (_disposed || song.id != currentSong?.id) return;

    // 3. Offline Fallback: Only play bundled audio if a genuine matching asset exists for THIS song (title match)
    final matchingAsset = _cleanAssetUri(_getOfflineAssetFallback(song));
    if (matchingAsset.isNotEmpty) {
      try {
        _offlineFallbackIds.add(song.id);
        final mediaItem = await _createSafeMediaItem(song);
        _ensureOfflineLyrics(song);

        try {
          await _audioPlayer.stop();
        } catch (_) {}

        final fallbackSource = await _resolveAudioSource(
          song,
          mediaItem,
          forceAsset: true,
        );
        await _audioPlayer
            .setAudioSource(fallbackSource)
            .timeout(const Duration(seconds: 6));
        _markSourceLoaded(song);
        _lastPositionUpdate = DateTime.now();
        _unmuteOnPlay();
        _activateAudioSession();
        await _audioPlayer.setVolume(_outputVolume);
        if (_isPlaying) {
          if (_currentPosition > Duration.zero &&
              _currentPosition < currentDuration) {
            try {
              await _audioPlayer.seek(_currentPosition);
            } catch (_) {}
          }
          unawaited(_audioPlayer.play().catchError((_) {}));
          _maybeStartAutomixFadeIn();
          _startListeningHistory(song);
          _scheduleVolumeReasserts();
        }
        _startTimer();
        notifyListeners();
      } catch (err) {
        debugPrint(
          '[MusicPlayerController] Fallback asset recovery failed: $err',
        );
        _audioPlayerHasSource = false;
        _loadedSongId = null;
        notifyListeners();
      }
    } else {
      // No cached file, no working stream, and no matching bundled asset:
      // there is genuinely nothing to play. Reset playing flag and timers so UI
      // does not freeze in an artificial playing-yet-stuck state.
      _audioPlayerHasSource = false;
      _loadedSongId = null;
      _playbackTimer?.cancel();
      _cancelStallWatchdog();
      _logDiag(
        'NO AUDIO SOURCE AVAILABLE (no cache, no stream, no asset)',
        song: song,
      );
      _markUnavailable(song);

      // If we were actively playing, automatically skip to the next playable track
      // instead of remaining stalled in an unplayable locating state.
      if (_isPlaying && _queue.isNotEmpty) {
        _logDiag(
          'Auto-skipping unplayable locating track to next playable song',
          song: song,
        );
        next();
        return;
      }

      _isPlaying = false;
      notifyListeners();
    }
  }

  /// Called when audio completes a song
  void _onSongComplete() {
    if (_completionHandled) {
      // The heartbeat timer and the native player-state stream can both report
      // the same completion. Advancing twice skipped a real full track
      // (Lil Kasalanan Shortie -> Babaero -> Burgis).
      _logDiag('duplicate completion signal ignored');
      return;
    }
    _completionHandled = true;
    if (_repeatMode == PlaybackRepeatMode.one) {
      _finishListeningHistory(completed: true);
      _currentPosition = Duration.zero;
      _playCurrentSongAudio();
      _startTimer();
      notifyListeners();
      return;
    }
    final song = currentSong;
    // A 30s preview just ended: go to this song's full track audio first
    // instead of skipping to the next song.
    if (song != null && (song.isPreview || needsFullTrack(song))) {
      _finishListeningHistory();
      // ignore: discarded_futures
      _proceedToFullTrack(song);
      return;
    }
    _finishListeningHistory(completed: true);

    // A crossfade may still be in flight when the completion signal lands.
    // Remember it so the next track ramps in instead of starting at full blast.
    if (_automix && _automixFadeLevel != null) {
      _automixFadeInPending = true;
    }

    if (!_gaplessPlayback) {
      // Gapless is off: leave a short, audible gap between tracks. This
      // deliberately takes precedence over Automix so the toggle is never
      // silently ignored while a fade is enabled.
      Future.delayed(const Duration(milliseconds: 500), () {
        if (_disposed || !_completionHandled || !_isPlaying) return;
        next(fromCompletion: true);
      });
      return;
    }
    next(fromCompletion: true);
  }

  final Set<String> _fullTrackHandoffIds = {};

  /// The preview indicator ended (or was skipped): resolve the full track
  /// audio and continue the same song from where the preview stopped.
  /// [_applyEnrichment] hot-swaps the full audio in and resumes in place.
  /// Only when no full audio exists does playback move to the next full track.
  Future<void> _proceedToFullTrack(Song song) async {
    if (!_fullTrackHandoffIds.add(song.id)) return;
    try {
      _fullUpgradeAttemptedAt.remove(song.id);
      try {
        await _ensureEnrichment(song).timeout(const Duration(seconds: 12));
      } catch (_) {}
    } finally {
      _fullTrackHandoffIds.remove(song.id);
    }
    if (_disposed || currentSong?.id != song.id) return;
    if (needsFullTrack(song)) {
      _logDiag('no full track yet — skipping to next full track', song: song);
      next(fromCompletion: true);
    } else {
      _logDiag('preview -> full track audio', song: song);
      _currentPosition = Duration.zero;
      _audioDuration = Duration.zero;
      _isPlaying = true;
      _unmuteOnPlay();
      _playCurrentSongAudio();
    }
  }

  /// RELIABILITY HARDWARE — TEMPORARY DIAGNOSTICS.
  ///
  /// Mute-vs-no-source was ambiguous because the UI fabricated playback
  /// progress while no audio existed, so "silent" was indistinguishable from
  /// "playing quietly". This one switch prints everything needed to tell them
  /// apart in a single test play. Remove once the device confirms the cause.
  static const bool _diagEnabled = true;

  void _logDiag(String message, {Song? song, Duration? since}) {
    if (!_diagEnabled) return;
    final s = song ?? currentSong;
    final pos = since != null ? ' (+${since.inMilliseconds}ms)' : '';
    debugPrint(
      '[MusicDiag]$pos $message'
      '${s == null ? '' : ' | ${s.title} / ${s.artist}'}',
    );
  }

  /// Host portion of a URL, for diagnostics only.
  static String _hostOf(String? url) {
    if (url == null || url.isEmpty) return 'none';
    if (!url.startsWith('http')) return 'non-http';
    return Uri.tryParse(url)?.host ?? 'unparsable';
  }

  /// Dump every value that distinguishes "volume is zero" from "nothing loaded".
  Future<void> _logPlaybackDiagnostics(String label, Song song) async {
    if (!_diagEnabled) return;
    double nativeVol = -1;
    try {
      nativeVol = _audioPlayer.volume;
    } catch (_) {}
    var sessionActive = false;
    try {
      await AudioSession.instance;
      sessionActive = _audioFocusRequested;
    } catch (_) {}
    final url = song.audioUrl;
    String host = 'none';
    if (url.startsWith('http')) {
      host = Uri.tryParse(url)?.host ?? 'unparsable';
    } else if (url.isEmpty) {
      host = 'EMPTY';
    } else if (url.startsWith('assets/') || url.startsWith('asset:/')) {
      host = 'bundled-asset';
    } else {
      host = 'local-file';
    }
    Duration nativeDuration = Duration.zero;
    try {
      nativeDuration = _audioPlayer.duration ?? Duration.zero;
    } catch (_) {}
    _logDiag(
      '$label -> source=$host hasSource=$_audioPlayerHasSource '
      'preview=${song.isPreview} yt=${song.isYouTubeAudio} '
      'nativeVol=$nativeVol effectiveVol=${_effectiveVolume.toStringAsFixed(2)} '
      'muted=$_isMuted uiVol=${_volume.toStringAsFixed(2)} '
      'sessionActive=$sessionActive '
      'nativeDur=${nativeDuration.inSeconds}s expectedDur=${song.duration.inSeconds}s',
    );
  }

  /// Reliable playback heartbeat timer and lyrics tracker.
  ///
  /// Historically this synthesized `_currentPosition` whenever the native
  /// stream wasn't emitting ticks. That made a track with **no audio at all**
  /// look like it was playing: the slider slid and lyrics scrolled for the
  /// full song duration while nothing was audible. Interpolation is now only
  /// allowed once real audio has actually produced a position, so a dead
  /// source surfaces honestly instead of masquerading as playback.
  /// Counter that triggers a periodic save every ~5s during playback, so the
  /// on-disk state stays reasonably fresh even if the process is killed without
  /// the lifecycle callbacks firing (e.g. the user force-closes the window).
  int _periodicSaveCounter = 0;

  void _startTimer() {
    _playbackTimer?.cancel();
    _periodicSaveCounter = 0;
    // Every timer start is a fresh interpolation session. Keeping an anchor
    // from before a pause would make the cursor (and the lyric highlight)
    // jump forward by the whole paused span on the first tick after resume.
    _interpolationBase = null;
    _interpolationStartedAt = null;
    // 100ms heartbeat (it used to be 500ms). This is what keeps the lyric
    // clock current between native position ticks: just_audio only emits a
    // position every ~200ms on Android, and sampling that stale value is what
    // made the highlight trail the vocal on phones. Desktop media_kit emits
    // every ~40ms, which is why the same code looked correct on Windows.
    _playbackTimer = Timer.periodic(const Duration(milliseconds: 100), (timer) {
      if (!_isPlaying) {
        timer.cancel();
        return;
      }

      // Duck the outgoing track if it is inside the crossfade window.
      _maybeStartAutomixFadeOut();

      // If audio load is actively in progress, pause timer briefly until resolved
      if (!_audioPlayerHasSource && _isPlayingAudioInProgress) {
        return;
      }

      final lastUpdate = _lastPositionUpdate;

      // Never fake progress for a source that never produced audio. Wait for
      // real ticks (or the stall watchdog) instead of inventing them.
      if (!_audioPlayerHasSource || lastUpdate == null) {
        return;
      }

      // Only bridge the gap between ticks while the native player is truly
      // playing. During a buffering stall or a lost audio focus it is not,
      // and interpolating then made the slider and lyrics keep moving over
      // silence. Instead make sure the stall watchdog is armed so the track
      // recovers rather than looking alive.
      var nativeReady = true;
      var nativeLoading = false;
      try {
        final ps = _audioPlayer.playerState;
        nativeReady = ps.playing && ps.processingState == ProcessingState.ready;
        nativeLoading =
            ps.processingState == ProcessingState.buffering ||
            ps.processingState == ProcessingState.loading;
      } catch (_) {}
      if (!nativeReady) {
        // Stuck loading/buffering: arm recovery. Ready-but-paused means the
        // system paused us (audio focus); the interruption listener resumes
        // it, so it must not be treated as a dead stream.
        if (nativeLoading && _stallWatchdog?.isActive != true) {
          _startStallWatchdog();
        }
        return;
      }

      final now = DateTime.now();
      final isNativeAdvancing =
          now.difference(lastUpdate) < const Duration(milliseconds: 1200);

      // Advance the cursor by the wall-clock time actually elapsed since the
      // last real tick. This runs on every heartbeat, not only after the
      // native stream goes quiet, so repeated timer fires cannot accumulate
      // drift and the lyric highlight stays locked to the vocal.
      if (_currentPosition < currentDuration) {
        _interpolationBase ??= _currentPosition;
        _interpolationStartedAt ??= lastUpdate;
        final elapsed = now.difference(_interpolationStartedAt!);
        var target = _interpolationBase! + elapsed;
        if (target > currentDuration) target = currentDuration;
        if (target > _currentPosition) _currentPosition = target;
        if (_positionNotifier.value != _currentPosition) {
          _positionNotifier.value = _currentPosition;
        }
        // Persist state every ~5s so a killed process never loses more than a
        // few seconds of progress. The counter resets on every _startTimer().
        _periodicSaveCounter++;
        if (_periodicSaveCounter >= 50) {
          _periodicSaveCounter = 0;
          unawaited(_savePlaybackState());
        }
      } else if (!isNativeAdvancing) {
        timer.cancel();
        _onSongComplete();
      }
    });
  }

  /// Retries a play attempt that ended with **no source at all**.
  ///
  /// One failed `setAudioSource` used to leave the player reporting "playing"
  /// with nothing behind it: the progress slider sat at 0:00, the lyrics
  /// tracker never advanced and no sound came out — for the rest of the song.
  /// Three tries, three seconds apart, give a slow enrichment or a flaky
  /// resolver time to land while still giving up quickly on a track that is
  /// genuinely unplayable.
  Timer? _silentRetryTimer;
  String? _silentRetrySongId;
  int _silentRetryCount = 0;

  void _scheduleSilentRetry(Song song, int sessionId) {
    if (!_isPlaying || _disposed) {
      _logDiag('silent retry NOT scheduled — not playing', song: song);
      return;
    }
    if (song.id != currentSong?.id) return;
    if (_silentRetrySongId != song.id) {
      _silentRetrySongId = song.id;
      _silentRetryCount = 0;
    }
    if (_silentRetryCount >= 3) {
      // Out of retries: show "can't play" instead of a silent frozen player.
      _markUnavailable(song);
      return;
    }
    _silentRetryCount += 1;
    final attempt = _silentRetryCount;
    _logDiag('silent retry #$attempt scheduled in 3s', song: song);
    _silentRetryTimer?.cancel();
    _silentRetryTimer = Timer(const Duration(seconds: 3), () {
      if (_disposed || sessionId != _playSessionId) return;
      if (_audioPlayerHasSource || !_isPlaying) return;
      if (currentSong?.id != song.id) return;
      _logDiag(
        'silent retry #$attempt — no source yet, re-resolving',
        song: song,
      );
      // ignore: discarded_futures
      _playCurrentSongAudio();
    });
  }

  /// Drops any pending silent retry and returns the per-song retry budget.
  void _clearSilentRetry() {
    _silentRetryTimer?.cancel();
    _silentRetryTimer = null;
    _silentRetrySongId = null;
    _silentRetryCount = 0;
  }

  /// Watches for an audio stream stuck in buffering/loading. If no position
  /// progress arrives within 8s while playing a remote stream, recover to a bundled
  /// local asset so the user is never left muted with a frozen player.
  /// Local files and assets decode cleanly without network stalls and bypass watchdog.
  void _startStallWatchdog() {
    _cancelStallWatchdog();
    final song = currentSong;
    if (song == null) return;

    // Local assets and local files decode without network stalls; watchdog not needed
    if (_offlineFallbackIds.contains(song.id) ||
        song.audioUrl.startsWith('assets/') ||
        song.audioUrl.startsWith('asset:/') ||
        (song.audioUrl.isNotEmpty &&
            !song.audioUrl.startsWith('http://') &&
            !song.audioUrl.startsWith('https://'))) {
      return;
    }

    final startedAt = DateTime.now();
    _lastPositionUpdate ??= startedAt;
    _stallWatchdog = Timer.periodic(const Duration(milliseconds: 1000), (
      timer,
    ) {
      if (_disposed || !_isPlaying || song.id != currentSong?.id) {
        timer.cancel();
        return;
      }
      final last = _lastPositionUpdate;
      final stalled =
          last == null ||
          DateTime.now().difference(last) > const Duration(milliseconds: 3500);
      final elapsed = DateTime.now().difference(startedAt);
      if (stalled && elapsed > const Duration(milliseconds: 3500)) {
        timer.cancel();
        debugPrint(
          '[MusicPlayerController] Stall detected for ${song.title} (${elapsed.inSeconds}s), recovering…',
        );
        // ignore: discarded_futures
        _handleAudioLoadFailure(song);
      }
      if (elapsed > const Duration(seconds: 45)) {
        timer.cancel();
      }
    });
  }

  void _cancelStallWatchdog() {
    _stallWatchdog?.cancel();
    _stallWatchdog = null;
  }

  bool _disposed = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    final binding = WidgetsBinding.instance;
    if (binding.buildOwner?.debugBuilding == true ||
        binding.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      binding.addPostFrameCallback((_) {
        if (!_disposed) {
          _syncPositionNotifier();
          super.notifyListeners();
        }
      });
      return;
    }
    _syncPositionNotifier();
    super.notifyListeners();
  }

  void _syncPositionNotifier() {
    if (_positionNotifier.value != _currentPosition) {
      _positionNotifier.value = _currentPosition;
    }
  }

  static const String _lastPlaybackStateKey = 'last_playback_state_v1';
  bool _hasUserInitiatedPlayback = false;
  bool _hasRestoredPlaybackState = false;
  AppLifecycleListener? _lifecycleListener;

  /// True once a previously saved track/queue has been restored on launch.
  bool get hasRestoredPlaybackState => _hasRestoredPlaybackState;

  void _initPlaybackLifecycleListener() {
    try {
      _lifecycleListener = AppLifecycleListener(
        onPause: () => unawaited(_savePlaybackState()),
        onHide: () => unawaited(_savePlaybackState()),
        onDetach: () => unawaited(_savePlaybackState()),
        onExitRequested: () async {
          // Stop playback before persisting so reopening always starts paused.
          pause();
          await _savePlaybackState();
          return ui.AppExitResponse.exit;
        },
      );
    } catch (_) {
      // WidgetsBinding may not be initialized in pure unit tests.
    }
  }

  Map<String, dynamic> _songToPlaybackJson(Song song) => {
    'id': song.id,
    'title': song.title,
    'artist': song.artist,
    'album': song.album,
    'durationMs': song.duration.inMilliseconds,
    'genre': song.genre,
    'imageUrl': song.imageUrl,
    'plays': song.plays,
    'audioUrl': song.audioUrl,
    'isFeatured': song.isFeatured,
    'isLiked': song.isLiked,
    'isPreview': song.isPreview,
    'isYouTubeAudio': song.isYouTubeAudio,
    'youtubeVideoId': song.youtubeVideoId,
    'isExplicit': song.isExplicit,
  };

  Song _songFromPlaybackJson(Map<String, dynamic> json) {
    final id = json['id']?.toString() ?? '';
    final existingIdx = _allSongs.indexWhere((s) => s.id == id);
    if (existingIdx != -1) {
      return _allSongs[existingIdx];
    }
    final title = json['title']?.toString() ?? '';
    final artist = json['artist']?.toString() ?? '';
    return Song(
      id: id,
      title: title,
      artist: artist,
      album: json['album']?.toString() ?? '',
      duration: Duration(
        milliseconds: (json['durationMs'] as num?)?.toInt() ?? 0,
      ),
      genre: json['genre']?.toString() ?? '',
      imageUrl: json['imageUrl']?.toString() ?? '',
      gradientColors: _gradientFor('$title$artist').colors,
      plays: json['plays']?.toString() ?? '',
      lyrics: const [],
      audioUrl: json['audioUrl']?.toString() ?? '',
      isFeatured: json['isFeatured'] == true,
      isLiked: json['isLiked'] == true,
      isPreview: json['isPreview'] == true,
      isYouTubeAudio: json['isYouTubeAudio'] == true,
      youtubeVideoId: json['youtubeVideoId']?.toString() ?? '',
      isExplicit: json['isExplicit'] as bool?,
    );
  }

  Future<void> _savePlaybackState() async {
    if (_queue.isEmpty || _currentIndex < 0 || _currentIndex >= _queue.length) {
      return;
    }
    try {
      final payload = {
        'currentIndex': _currentIndex,
        'positionMs': _currentPosition.inMilliseconds,
        'queue': _queue.take(200).map(_songToPlaybackJson).toList(),
      };
      await LocalDatabase.instance.saveSetting(
        _lastPlaybackStateKey,
        jsonEncode(payload),
      );
    } catch (e) {
      debugPrint('[MusicPlayerController] _savePlaybackState skipped: $e');
    }
  }

  Future<void> _restorePlaybackState() async {
    if (_disposed || _hasUserInitiatedPlayback || _isPlaying) return;
    try {
      final raw = await LocalDatabase.instance.getSetting(
        _lastPlaybackStateKey,
      );
      if (raw == null ||
          raw.isEmpty ||
          _disposed ||
          _hasUserInitiatedPlayback ||
          _isPlaying) {
        debugPrint(
          '[MusicPlayerController] _restorePlaybackState: no saved state',
        );
        return;
      }
      final decoded = raw.length > 8192
          ? await compute(_decodePlaybackStateJson, raw)
          : jsonDecode(raw);
      if (_disposed || _hasUserInitiatedPlayback || _isPlaying) return;
      if (decoded is! Map<String, dynamic>) return;
      final rawQueue = decoded['queue'];
      if (rawQueue is! List || rawQueue.isEmpty) return;

      final restoredQueue = <Song>[];
      final rawSavedIndex = (decoded['currentIndex'] as num?)?.toInt() ?? 0;
      for (final item in rawQueue) {
        Map<String, dynamic>? map;
        if (item is Map<String, dynamic>) {
          map = item;
        } else if (item is Map) {
          map = Map<String, dynamic>.from(item);
        }
        if (map == null) continue;
        restoredQueue.add(_songFromPlaybackJson(map));
      }

      final savedIndex = rawSavedIndex;
      final savedPosMs = (decoded['positionMs'] as num?)?.toInt() ?? 0;

      _queue = restoredQueue;
      _currentIndex = savedIndex.clamp(0, _queue.length - 1);
      _currentPosition = Duration(
        milliseconds: savedPosMs > 0 ? savedPosMs : 0,
      );
      _pendingHotSwapResumePosition = _currentPosition;
      _isPlaying = false;
      _hasRestoredPlaybackState = true;
      _syncPositionNotifier();
      debugPrint(
        '[MusicPlayerController] Restored: "${_queue[_currentIndex].title}" by '
        '${_queue[_currentIndex].artist} at '
        '${_currentPosition.inSeconds}s (queue: ${_queue.length} tracks)',
      );
      notifyListeners();
    } catch (e) {
      debugPrint('[MusicPlayerController] _restorePlaybackState skipped: $e');
    }
  }

  @visibleForTesting
  Future<void> restorePlaybackStateForTesting() => _restorePlaybackState();

  @override
  void dispose() {
    // Some desktop close paths dispose the widget tree without delivering
    // AppLifecycleListener.onExitRequested first.
    pause();
    _disposed = true;
    _finishListeningHistory();
    for (final task in _downloadQueue) {
      for (final c in task.completers) {
        if (!c.isCompleted) c.complete(false);
      }
    }
    _downloadQueue.clear();
    for (final completers in _inFlightCompleters.values) {
      for (final c in completers) {
        if (!c.isCompleted) c.complete(false);
      }
    }
    _inFlightCompleters.clear();
    _playbackTimer?.cancel();
    _automixFadeTimer?.cancel();
    _silentRetryTimer?.cancel();
    _importRetryTimer?.cancel();
    _connectivityTimer?.cancel();
    _outboxRetryTimer?.cancel();
    _windowsVolumePersistTimer?.cancel();
    _preExtractTimer?.cancel();
    _postStartupTasksTimer?.cancel();
    if (AudioCapabilities.isWindows) {
      // Flush the debounced slider value so a quick close keeps the last level.
      unawaited(
        LocalDatabase.instance.saveSetting(
          _windowsVolumeSetting,
          _volume.toStringAsFixed(4),
        ),
      );
      unawaited(
        LocalDatabase.instance.saveSetting(
          _windowsMutedSetting,
          _isMuted ? 'true' : 'false',
        ),
      );
    }
    _interruptionSub?.cancel();
    _noisySub?.cancel();
    _stallWatchdog?.cancel();
    _positionSub?.cancel();
    _durationSub?.cancel();
    unawaited(CloudPlaylistSyncService.instance.stopWatching());
    _lifecycleListener?.dispose();
    unawaited(_savePlaybackState());
    _playerStateSub?.cancel();
    _playbackEventSub?.cancel();
    _audioSessionSub?.cancel();
    _engineHandoffSub?.cancel();
    _equalizer.dispose();
    _enrichment.dispose();
    _webYouTubeResolver?.dispose();
    unawaited(_webAudioStore?.dispose() ?? Future<void>.value());
    // Release the Windows SMTC / browser Media Session entry with the player.
    SystemMediaSessionService.instance.detach();
    _positionNotifier.dispose();
    // Only unbind if the notification still points at this controller; a
    // newer instance may already have replaced these handlers.
    if (identical(_notificationController, this)) {
      _notificationController = null;
      JustAudioBackground.onSkipToNext = null;
      JustAudioBackground.onSkipToPrevious = null;
    }
    try {
      // ignore: discarded_futures
      _audioPlayer.dispose().catchError((_) {});
    } catch (_) {}
    super.dispose();
  }
}
