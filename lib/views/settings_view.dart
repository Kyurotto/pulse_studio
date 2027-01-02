import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import '../auth/auth_guard.dart';
import '../auth/auth_service.dart';
import '../controllers/music_player_controller.dart';
import '../data/local_database.dart';
import '../models/equalizer_preset.dart';
import '../services/artwork_cache.dart';
import '../services/audio_capabilities.dart';
import '../services/custom_background_service.dart';
import '../services/device_connect_models.dart';
import '../services/device_connect_service.dart';
import '../services/disk_space_service.dart';
import '../theme/app_theme.dart';
import '../widgets/equalizer_graph_card.dart';
import 'auth_gate.dart';

/// Cache limit slider steps (MB): 100 MB – 50 GB.
const List<int> _cacheLimitStepsMb = [
  100,
  250,
  500,
  1024,
  2048,
  4096,
  8192,
  16384,
  32768,
  51200,
];
const int _cacheLimitDefaultMb = 1024;
const int _cacheLimitRecommendedMb = 1024;

int _nearestCacheLimitStep(int mb) {
  var best = 0;
  for (var i = 1; i < _cacheLimitStepsMb.length; i++) {
    if ((_cacheLimitStepsMb[i] - mb).abs() <
        (_cacheLimitStepsMb[best] - mb).abs()) {
      best = i;
    }
  }
  return best;
}

String _formatCacheSize(int bytes) {
  if (bytes < 0) return 'Calculating…';
  if (bytes == 0) return '0 MB';
  const kb = 1024;
  const mb = kb * 1024;
  const gb = mb * 1024;
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
  if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
  return '${(bytes / kb).toStringAsFixed(0)} KB';
}

class SettingsView extends StatefulWidget {
  const SettingsView({
    super.key,
    this.controller,
    this.openProfileEdit = false,
    this.guestMode = false,
  });

  final MusicPlayerController? controller;
  final bool openProfileEdit;
  final bool guestMode;

  static Future<void> show(
    BuildContext context, {
    MusicPlayerController? controller,
    bool openProfileEdit = false,
    bool guestMode = false,
  }) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => SettingsView(
          controller: controller,
          openProfileEdit: openProfileEdit,
          guestMode: guestMode,
        ),
      ),
    );
  }

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  // Spotify-style Settings State
  double _crossfadeSeconds = 4.0;
  bool _gaplessPlayback = false;
  bool _automix = true;
  bool _normalizeVolume = false;
  bool _monoAudio = false;
  bool _autoplay = true;

  // New accounts/installs start on "Automatic"; the user can opt into
  // Very High / High from the Media Quality picker afterwards.
  String _streamingQuality = 'Automatic';
  String _downloadQuality = 'Automatic';
  String _equalizerPreset = 'Flat';
  bool _equalizerEnabled = false;
  List<double> _equalizerBands = EqualizerPreset.getByName(null).bands;

  bool _canvasAnimation = true;
  bool _autoLyrics = false;
  bool _allowExplicit = true;
  bool _downloadOnMobile = false;
  bool _dataSaverMode = false;
  bool _localMusicEnabled = true;
  bool _spotifyConnectControl = false;
  bool _localDeviceVisibility = false;
  bool _spotifyConnectSaving = false;
  bool _localDeviceVisibilitySaving = false;
  bool _reduceAnimations = false;
  String _themeModeSetting = 'dark';
  bool _isSearching = false;
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _paneScrollController = ScrollController();
  final ValueNotifier<int> _paneRevision = ValueNotifier<int>(0);
  int _selectedCategoryIndex = 0;

  // Scroll targets for desktop search-to-item navigation.
  final GlobalKey _keyAccountProfile = GlobalKey();
  final GlobalKey _keyTheme = GlobalKey();
  final GlobalKey _keyReduceAnimations = GlobalKey();
  final GlobalKey _keyCanvas = GlobalKey();
  final GlobalKey _keyExplicit = GlobalKey();
  final GlobalKey _keyAutoLyrics = GlobalKey();
  final GlobalKey _keyCrossfade = GlobalKey();
  final GlobalKey _keyGapless = GlobalKey();
  final GlobalKey _keyAutomix = GlobalKey();
  final GlobalKey _keyNormalizeVolume = GlobalKey();
  final GlobalKey _keyMonoAudio = GlobalKey();
  final GlobalKey _keyAutoplay = GlobalKey();
  final GlobalKey _keyEqualizer = GlobalKey();
  final GlobalKey _keyDataSaver = GlobalKey();
  final GlobalKey _keyDownloadNetwork = GlobalKey();
  final GlobalKey _keySpotifyConnectControl = GlobalKey();
  final GlobalKey _keyLocalDeviceVisibility = GlobalKey();
  final GlobalKey _keyLocalMusicFolder = GlobalKey();
  final GlobalKey _keyStorageCache = GlobalKey();
  final GlobalKey _keyStreamingQuality = GlobalKey();
  final GlobalKey _keyDownloadQuality = GlobalKey();

  int _cacheSizeBytes = -1;
  int _downloadSizeBytes = -1;
  int _totalDiskBytes = -1;
  int _freeDiskBytes = -1;
  int _cacheLimitMb = _cacheLimitDefaultMb;
  bool _clearingCache = false;
  bool _cacheRefreshInFlight = false;
  bool _cacheRefreshQueued = false;
  Timer? _cacheRefreshDebounce;

  final List<String> _qualityOptions = const [
    'Automatic',
    'Low (24 kbps)',
    'Normal (96 kbps)',
    'High (160 kbps)',
    'Very High (320 kbps)',
  ];

  /// Download network choices. `_downloadOnMobile` stays the persisted
  /// source of truth (`download_on_mobile_data`), so existing installs keep
  /// their preference.
  static const String _downloadNetworkOnly = 'Network';
  static const String _downloadNetworkAndData = 'Network and data';

  String get _downloadNetworkLabel =>
      _downloadOnMobile ? _downloadNetworkAndData : _downloadNetworkOnly;

  @override
  void initState() {
    super.initState();
    final isGuestRestricted =
        widget.guestMode && !AuthService.instance.isAuthenticated;
    _selectedCategoryIndex = isGuestRestricted ? 1 : 0;
    if (widget.controller != null) {
      _equalizerPreset = widget.controller!.equalizerPreset;
      _equalizerEnabled = widget.controller!.equalizerEnabled;
      _equalizerBands = List<double>.from(
        widget.controller!.currentEqualizer.bands,
      );
      _reduceAnimations = widget.controller!.reduceAnimations;
    }
    CustomBackgroundService.instance.imageBytesNotifier.addListener(
      _onCustomBackgroundChanged,
    );
    if (AppTheme.themeMode == ThemeMode.light) {
      _themeModeSetting = 'light';
    } else if (AppTheme.themeMode == ThemeMode.system) {
      _themeModeSetting = 'system';
    } else {
      _themeModeSetting = 'dark';
    }
    _loadSettings();
    _refreshCacheSize();
    LocalDatabase.audioCacheRevision.addListener(_onAudioCacheChanged);
    if (widget.openProfileEdit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showEditProfileDialog();
      });
    }
  }

  void _updateState(VoidCallback fn) {
    setState(fn);
    _paneRevision.value++;
  }

  void _onCustomBackgroundChanged() {
    if (mounted) _updateState(() {});
  }

  Future<void> _loadSettings() async {
    try {
      final settings = await LocalDatabase.instance.getAllSettings();
      if (!mounted) return;
      _updateState(() {
        if (settings.containsKey('crossfade')) {
          _crossfadeSeconds =
              double.tryParse(settings['crossfade']!) ?? _crossfadeSeconds;
        }
        if (settings.containsKey('gapless_playback')) {
          _gaplessPlayback = settings['gapless_playback'] == 'true';
        }
        if (settings.containsKey('automix')) {
          _automix = settings['automix'] == 'true';
        }
        if (settings.containsKey('normalize_volume')) {
          _normalizeVolume = settings['normalize_volume'] == 'true';
        }
        if (settings.containsKey('mono_audio')) {
          _monoAudio = settings['mono_audio'] == 'true';
        }
        if (settings.containsKey('autoplay')) {
          _autoplay = settings['autoplay'] == 'true';
        }
        if (settings.containsKey('streaming_quality')) {
          _streamingQuality = settings['streaming_quality']!;
        }
        if (settings.containsKey('download_quality')) {
          _downloadQuality = settings['download_quality']!;
        }
        if (settings.containsKey('equalizer_preset')) {
          _equalizerPreset = settings['equalizer_preset']!;
        }
        if (settings.containsKey('equalizer_enabled')) {
          _equalizerEnabled =
              settings['equalizer_enabled'] == 'true' ||
              settings['equalizer_enabled'] == '1';
        }
        _equalizerBands = List<double>.from(
          widget.controller?.currentEqualizer.bands ??
              EqualizerPreset.getByName(_equalizerPreset).bands,
        );
        if (settings.containsKey('canvas_animation')) {
          _canvasAnimation = settings['canvas_animation'] == 'true';
        }
        if (settings.containsKey('auto_lyrics')) {
          _autoLyrics = settings['auto_lyrics'] == 'true';
        }
        if (settings.containsKey('allow_explicit')) {
          _allowExplicit = settings['allow_explicit'] == 'true';
        }
        if (settings.containsKey('download_on_mobile_data')) {
          _downloadOnMobile = settings['download_on_mobile_data'] == 'true';
        }
        if (settings.containsKey('data_saver_mode')) {
          _dataSaverMode = settings['data_saver_mode'] == 'true';
        }
        if (settings.containsKey(
          MusicPlayerController.localMusicFolderSettingKey,
        )) {
          _localMusicEnabled =
              settings[MusicPlayerController.localMusicFolderSettingKey] !=
              'false';
        }
        _spotifyConnectControl = settings['spotify_connect_control'] != 'false';
        _localDeviceVisibility = settings['local_device_visibility'] == 'true';
        if (settings.containsKey('cache_limit_mb')) {
          _cacheLimitMb =
              int.tryParse(settings['cache_limit_mb']!) ?? _cacheLimitMb;
        }
        if (settings.containsKey('reduce_animations')) {
          _reduceAnimations = settings['reduce_animations'] == 'true';
        }
        if (settings.containsKey('theme_mode')) {
          _themeModeSetting = settings['theme_mode']!;
        }
      });
    } catch (e) {
      debugPrint('Error loading settings: $e');
      if (mounted) {
        _updateState(() {
          _spotifyConnectControl = false;
          _localDeviceVisibility = false;
        });
      }
    }
  }

  Future<void> _saveSetting(String key, String value) async {
    try {
      await LocalDatabase.instance.saveSetting(key, value);
    } catch (e) {
      debugPrint('Error saving setting $key: $e');
    }
  }

  void _onAudioCacheChanged() {
    _cacheRefreshDebounce?.cancel();
    _cacheRefreshDebounce = Timer(const Duration(milliseconds: 1200), () {
      _refreshCacheSize();
    });
  }

  Future<void> _refreshCacheSize() async {
    if (_cacheRefreshInFlight) {
      _cacheRefreshQueued = true;
      return;
    }
    _cacheRefreshInFlight = true;
    try {
      // The cache headline counts only the temporary playback cache: the
      // bytes accumulated by playing music. Permanent downloads are read too
      // but listed on their own row, so saving songs for offline use never
      // inflates the cache number.
      final usage = await LocalDatabase.getLocalAudioStorageUsage();
      final disk = await readDiskSpace();
      final cacheBytes =
          usage.cacheBytes + await ArtworkCache.instance.sizeBytes();
      if (!mounted) return;
      final totalBytes = disk?.totalBytes ?? -1;
      final freeBytes = disk?.freeBytes ?? -1;
      if (cacheBytes == _cacheSizeBytes &&
          usage.downloadBytes == _downloadSizeBytes &&
          totalBytes == _totalDiskBytes &&
          freeBytes == _freeDiskBytes) {
        return;
      }
      _updateState(() {
        _cacheSizeBytes = cacheBytes;
        _downloadSizeBytes = usage.downloadBytes;
        _totalDiskBytes = totalBytes;
        _freeDiskBytes = freeBytes;
      });
    } catch (e) {
      debugPrint('Error reading audio cache size: $e');
    } finally {
      _cacheRefreshInFlight = false;
      if (_cacheRefreshQueued) {
        _cacheRefreshQueued = false;
        unawaited(_refreshCacheSize());
      }
    }
  }

  Future<void> _setSpotifyConnectControl(bool enabled) async {
    if (_spotifyConnectSaving) return;
    _spotifyConnectSaving = true;
    var confirmed = false;
    try {
      confirmed = await DeviceConnectService.instance.setSpotifyConnectControl(
        enabled,
      );
    } catch (error) {
      debugPrint('Error saving remote control setting: $error');
    } finally {
      _spotifyConnectSaving = false;
    }
    if (!mounted) return;
    _updateState(() {
      _spotifyConnectControl =
          DeviceConnectService.instance.spotifyConnectControlEnabled;
    });
    if (!confirmed) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save remote control setting.')),
      );
    }
  }

  Future<void> _setLocalDeviceVisibility(bool enabled) async {
    if (_localDeviceVisibilitySaving) return;
    _localDeviceVisibilitySaving = true;
    var confirmed = false;
    try {
      confirmed = await DeviceConnectService.instance.setLocalDeviceVisibility(
        enabled,
      );
    } catch (error) {
      debugPrint('Error saving device visibility setting: $error');
    } finally {
      _localDeviceVisibilitySaving = false;
    }
    if (!mounted) return;
    _updateState(() {
      _localDeviceVisibility =
          DeviceConnectService.instance.localDeviceVisibilityEnabled;
    });
    if (!confirmed) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not save device visibility setting.'),
        ),
      );
    }
  }

  Future<void> _revokePairedPeer(PairedPeer peer) async {
    var removed = false;
    try {
      removed = await DeviceConnectService.instance.revokePairing(
        peer.deviceId,
      );
    } catch (error) {
      debugPrint('Error removing paired device: $error');
    }
    if (!mounted) return;
    if (!removed) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not remove paired device.')),
      );
    }
  }

  Future<void> _setLocalMusicEnabled(bool enabled) async {
    _updateState(() => _localMusicEnabled = enabled);
    if (widget.controller != null) {
      await widget.controller!.setLocalMusicFolderEnabled(enabled);
    } else {
      await _saveSetting(
        MusicPlayerController.localMusicFolderSettingKey,
        enabled.toString(),
      );
    }
    if (!enabled || !mounted) return;
    try {
      final result = await widget.controller?.scanLocalMusicFolder();
      if (!mounted || result == null) return;
      final folder = result.folderPath;
      final message = folder.isEmpty
          ? 'Local music folder is not available on this device.'
          : result.importedCount > 0
          ? 'Imported ${result.importedCount} '
                '${result.importedCount == 1 ? 'song' : 'songs'} from $folder'
          : 'No new music in $folder';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 5)),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not scan local music: $e')));
    }
  }

  Future<void> _showQualityPicker({required bool isStreaming}) async {
    final current = isStreaming ? _streamingQuality : _downloadQuality;
    final selected = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: AppTheme.surfaceOf(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
                child: Text(
                  isStreaming
                      ? 'Streaming Audio Quality'
                      : 'Download Audio Quality',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: AppTheme.textPrimaryOf(sheetContext),
                  ),
                ),
              ),
              Divider(color: AppTheme.borderOf(sheetContext)),
              ..._qualityOptions.map(
                (opt) => ListTile(
                  title: Text(
                    opt,
                    style: TextStyle(
                      color: opt == current
                          ? AppTheme.primaryOf(sheetContext)
                          : AppTheme.textPrimaryOf(sheetContext),
                      fontWeight: opt == current
                          ? FontWeight.w600
                          : FontWeight.normal,
                    ),
                  ),
                  trailing: opt == current
                      ? Icon(
                          Icons.check_rounded,
                          color: AppTheme.primaryOf(sheetContext),
                        )
                      : null,
                  onTap: () => Navigator.of(sheetContext).pop(opt),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (selected != null && mounted) {
      _updateState(() {
        if (isStreaming) {
          _streamingQuality = selected;
        } else {
          _downloadQuality = selected;
        }
      });
      _saveSetting(
        isStreaming ? 'streaming_quality' : 'download_quality',
        selected,
      );
      if (isStreaming) {
        widget.controller?.setStreamingQuality(selected, save: false);
      } else {
        widget.controller?.setDownloadQuality(selected, save: false);
      }
    }
  }

  /// Opens the download network picker: "Network" keeps offline downloads on
  /// Wi-Fi/ethernet, "Network and data" also allows them on cellular data.
  Future<void> _showDownloadNetworkPicker() async {
    final options = const [_downloadNetworkOnly, _downloadNetworkAndData];
    final current = _downloadNetworkLabel;
    final selected = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: AppTheme.surfaceOf(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
                child: Text(
                  'Download network',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: AppTheme.textPrimaryOf(sheetContext),
                  ),
                ),
              ),
              Divider(color: AppTheme.borderOf(sheetContext)),
              ...options.map(
                (opt) => ListTile(
                  title: Text(
                    opt,
                    style: TextStyle(
                      color: opt == current
                          ? AppTheme.primaryOf(sheetContext)
                          : AppTheme.textPrimaryOf(sheetContext),
                      fontWeight: opt == current
                          ? FontWeight.w600
                          : FontWeight.normal,
                    ),
                  ),
                  subtitle: Text(
                    opt == _downloadNetworkAndData
                        ? 'Wi-Fi, ethernet, and cellular data'
                        : 'Wi-Fi and ethernet only',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textMutedOf(sheetContext),
                    ),
                  ),
                  trailing: opt == current
                      ? Icon(
                          Icons.check_rounded,
                          color: AppTheme.primaryOf(sheetContext),
                        )
                      : null,
                  onTap: () => Navigator.of(sheetContext).pop(opt),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (selected != null && mounted) {
      _updateState(
        () => _downloadOnMobile = selected == _downloadNetworkAndData,
      );
      _saveSetting('download_on_mobile_data', _downloadOnMobile.toString());
    }
  }

  /// Applies a preset chosen from the inline dropdown. There is no separate
  /// equalizer page any more, so this is the only place presets are changed.
  void _selectEqualizerPreset(String name) {
    final preset = EqualizerPreset.getByName(name);
    final bands = preset.name == EqualizerPreset.custom.name
        ? List<double>.from(
            widget.controller?.customEqualizerBands ?? preset.bands,
          )
        : List<double>.from(preset.bands);
    _updateState(() {
      _equalizerPreset = preset.name;
      _equalizerBands = bands;
    });
    widget.controller?.setEqualizerPreset(preset.name);
    _saveSetting('equalizer_preset', preset.name);
  }

  void _setEqualizerEnabled(bool value) {
    _updateState(() => _equalizerEnabled = value);
    widget.controller?.setEqualizerEnabled(value, save: false);
    _saveSetting('equalizer_enabled', value.toString());
  }

  void _onEqualizerBandChanged(int index, double value) {
    _updateState(() {
      // New list instance so the curve painter actually repaints.
      _equalizerBands = List<double>.from(_equalizerBands)..[index] = value;
      _equalizerPreset = EqualizerPreset.custom.name;
    });
    widget.controller?.setCustomEqualizerBands(
      List<double>.from(_equalizerBands),
      save: false,
    );
  }

  void _onEqualizerBandChangeEnd() {
    widget.controller?.setCustomEqualizerBands(
      List<double>.from(_equalizerBands),
    );
    _saveSetting('equalizer_preset', _equalizerPreset);
  }

  void _resetEqualizer() {
    final flat = EqualizerPreset.all.first;
    _updateState(() {
      _equalizerBands = List<double>.filled(5, 0);
      _equalizerPreset = flat.name;
    });
    widget.controller?.setEqualizerPreset(flat.name);
    _saveSetting('equalizer_preset', flat.name);
  }

  Future<void> _clearCache() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppTheme.surfaceOf(dialogContext),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: AppTheme.borderOf(dialogContext)),
        ),
        title: Text(
          'Clear playback cache?',
          style: TextStyle(
            color: AppTheme.textPrimaryOf(dialogContext),
            fontWeight: FontWeight.bold,
          ),
        ),
        content: Text(
          'This frees ${_formatCacheSize(_cacheSizeBytes)} of temporary '
          'playback and artwork cache. Your downloaded songs, playlists, '
          'library tracks, and account data will NOT be deleted.',
          style: TextStyle(
            color: AppTheme.textSecondaryOf(dialogContext),
            height: 1.4,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(
              'Cancel',
              style: TextStyle(color: AppTheme.textSecondaryOf(dialogContext)),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.primaryOf(dialogContext),
              foregroundColor: AppTheme.isDark(dialogContext)
                  ? Colors.black87
                  : Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              'Clear',
              style: TextStyle(
                color: AppTheme.isDark(dialogContext)
                    ? Colors.black87
                    : Colors.white,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );

    if (confirm == true && mounted) {
      _updateState(() => _clearingCache = true);
      // Let the controller stop cache-backed playback first (Windows holds an
      // open handle) and reset its in-memory badges/lookups after deletion.
      var freed = widget.controller != null
          ? await widget.controller!.clearAudioCache()
          : await LocalDatabase.clearLocalAudioCache();
      freed += await ArtworkCache.instance.clear();
      // Drop decoded copies too, so covers are fetched again.
      PaintingBinding.instance.imageCache.clear();
      if (!mounted) return;
      await _refreshCacheSize();
      if (!mounted) return;
      _updateState(() => _clearingCache = false);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Playback cache cleared! Freed ${_formatCacheSize(freed)}. Your offline downloads are intact.',
          ),
        ),
      );
    }
  }

  Future<void> _handleLogout() async {
    final displayName = AuthService.instance.userDisplayName;
    final email = AuthService.instance.userEmail;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppTheme.surfaceOf(dialogContext),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: AppTheme.borderOf(dialogContext)),
        ),
        title: Row(
          children: [
            const Icon(Icons.logout_rounded, color: Colors.redAccent, size: 24),
            const SizedBox(width: 10),
            Text(
              'Log out?',
              style: TextStyle(
                color: AppTheme.textPrimaryOf(dialogContext),
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        content: Text(
          'Are you sure you want to log out of $displayName ($email)?\nYou will return to Guest Mode.',
          style: TextStyle(
            color: AppTheme.textSecondaryOf(dialogContext),
            height: 1.4,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(
              'Cancel',
              style: TextStyle(color: AppTheme.textSecondaryOf(dialogContext)),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent.shade700,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Log Out'),
          ),
        ],
      ),
    );

    if (confirm == true && mounted) {
      // Perform sign out
      final cleared = await AuthService.instance.signOut();

      if (!mounted) return;

      if (!cleared) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Signed out, but the saved session could not be removed from '
              'the local database.',
            ),
          ),
        );
      }

      // Navigate back to AuthGate / AuthView cleanly
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const AuthGate()),
        (route) => false,
      );

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('You have been logged out.')),
      );
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _paneScrollController.dispose();
    _paneRevision.dispose();
    LocalDatabase.audioCacheRevision.removeListener(_onAudioCacheChanged);
    CustomBackgroundService.instance.imageBytesNotifier.removeListener(
      _onCustomBackgroundChanged,
    );
    _cacheRefreshDebounce?.cancel();
    super.dispose();
  }

  bool get _hasReadableCustomBackground =>
      (kIsWeb || AudioCapabilities.isWindows || AudioCapabilities.isMobile) &&
      CustomBackgroundService.instance.hasBackground;

  /// Settings keeps the app-wide wallpaper visible behind it, matching the
  /// dashboard chrome: a translucent surface when a background is set, the
  /// plain page colour otherwise.
  Color _settingsPageBackgroundOf(BuildContext context) =>
      _hasReadableCustomBackground
      ? AppTheme.panelSurfaceOf(context)
      : AppTheme.pageBackgroundOf(context);

  Color _settingsAppBarBackgroundOf(BuildContext context) =>
      AppTheme.panelSurfaceOf(context);

  bool _usesTwoPaneLayout(BuildContext context) {
    final isSupportedDevice = AudioCapabilities.isWindows || kIsWeb;
    if (!isSupportedDevice) return false;
    if (!AudioCapabilities.isDesktopUi(context)) return false;
    return MediaQuery.sizeOf(context).width >= 750;
  }

  List<_SettingsCategoryItem> get _categories => [
    _SettingsCategoryItem(
      index: 0,
      icon: Icons.person_outline_rounded,
      title: 'Account',
      subtitle: widget.guestMode && !AuthService.instance.isAuthenticated
          ? 'Sign in to manage your account'
          : 'Username • Close account',
    ),
    const _SettingsCategoryItem(
      index: 1,
      icon: Icons.music_note_outlined,
      title: 'Content and display',
      subtitle: 'Reduce animations • Canvas • Allow explicit content',
    ),
    const _SettingsCategoryItem(
      index: 2,
      icon: Icons.volume_up_outlined,
      title: 'Playback',
      subtitle: 'Gapless playback • Autoplay • Equalizer',
    ),
    const _SettingsCategoryItem(
      index: 3,
      icon: Icons.arrow_circle_down_outlined,
      title: 'Data-saving and offline',
      subtitle: 'Data saver mode • Download network',
    ),
    const _SettingsCategoryItem(
      index: 4,
      icon: Icons.devices_rounded,
      title: 'Apps and devices',
      subtitle: 'Device management • Local audio files',
    ),
    const _SettingsCategoryItem(
      index: 5,
      icon: Icons.bar_chart_rounded,
      title: 'Media quality',
      subtitle: 'Wi-Fi streaming quality • Audio download quality',
    ),
  ];

  Future<void> _selectDesktopCategory(
    int index, {
    GlobalKey? scrollToKey,
  }) async {
    if (index == 0 &&
        !await requireAuthentication(
          context,
          featureName: 'Account Settings',
          guestMode: widget.guestMode,
        )) {
      return;
    }
    if (!mounted) return;
    _updateState(() {
      _selectedCategoryIndex = index;
      if (_isSearching) {
        _isSearching = false;
        _searchController.clear();
      }
    });

    if (scrollToKey != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final targetContext = scrollToKey.currentContext;
        if (targetContext != null) {
          Scrollable.ensureVisible(
            targetContext,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOutCubic,
            alignment: 0.15,
          );
        }
      });
    } else if (_paneScrollController.hasClients) {
      _paneScrollController.jumpTo(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bgColor = _settingsPageBackgroundOf(context);
    final appBarColor = _settingsAppBarBackgroundOf(context);
    final textPrimary = AppTheme.textPrimaryOf(context);
    final textSecondary = AppTheme.textSecondaryOf(context);
    final textMuted = AppTheme.textMutedOf(context);
    final useTwoPane = _usesTwoPaneLayout(context);

    return Scaffold(
      backgroundColor: bgColor,
      appBar: AppBar(
        backgroundColor: appBarColor,
        elevation: 0,
        centerTitle: false,
        leading: IconButton(
          icon: Icon(Icons.arrow_back_rounded, color: textPrimary),
          onPressed: () {
            if (_isSearching) {
              _updateState(() {
                _isSearching = false;
                _searchController.clear();
              });
            } else {
              Navigator.of(context).pop();
            }
          },
        ),
        title: _isSearching
            ? TextField(
                controller: _searchController,
                autofocus: true,
                style: TextStyle(color: textPrimary, fontSize: 16),
                decoration: InputDecoration(
                  hintText: 'Search settings...',
                  hintStyle: TextStyle(color: textMuted, fontSize: 15),
                  border: InputBorder.none,
                ),
                onChanged: (_) => _updateState(() {}),
              )
            : (useTwoPane
                  ? null
                  : Text(
                      'Settings',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: textPrimary,
                      ),
                    )),
        actions: [
          if (_isSearching)
            IconButton(
              icon: Icon(Icons.close_rounded, color: textSecondary),
              onPressed: () {
                if (_searchController.text.isNotEmpty) {
                  _searchController.clear();
                  _updateState(() {});
                } else {
                  _updateState(() => _isSearching = false);
                }
              },
            )
          else
            IconButton(
              icon: Icon(Icons.search_rounded, color: textPrimary),
              onPressed: () => _updateState(() => _isSearching = true),
            ),
        ],
      ),
      body: useTwoPane
          ? _buildDesktopLayout(context)
          : (_isSearching ? _buildSearchResults() : _buildCategoryList()),
    );
  }

  Widget _buildDesktopLayout(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsCategoryNav(
          categories: _categories,
          selectedIndex: _selectedCategoryIndex,
          onSelected: (index) => _selectDesktopCategory(index),
        ),
        VerticalDivider(
          width: 1,
          thickness: 1,
          color: AppTheme.borderOf(context),
        ),
        Expanded(
          child: _isSearching
              ? _buildDesktopSearchResults()
              : SingleChildScrollView(
                  controller: _paneScrollController,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 28,
                    vertical: 24,
                  ),
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: _buildPaneForIndex(_selectedCategoryIndex),
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  Widget _buildCategoryList() {
    final categories = _categories;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: ListView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            for (final category in categories)
              _buildCategoryRow(
                icon: category.icon,
                title: category.title,
                subtitle: category.subtitle,
                onTap: () async {
                  if (category.index == 0 &&
                      !await requireAuthentication(
                        context,
                        featureName: 'Account Settings',
                        guestMode: widget.guestMode,
                      )) {
                    return;
                  }
                  if (!mounted) return;
                  _openCategory(category.title, category.index);
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCategoryRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final isDark = AppTheme.isDark(context);
    final textPrimary = AppTheme.textPrimaryOf(context);
    final textSecondary = AppTheme.textSecondaryOf(context);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        splashColor: (isDark ? Colors.white : Colors.black).withValues(
          alpha: 0.08,
        ),
        highlightColor: (isDark ? Colors.white : Colors.black).withValues(
          alpha: 0.04,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(icon, size: 26, color: textPrimary),
              const SizedBox(width: 20),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: textPrimary,
                        letterSpacing: 0.1,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 13,
                        color: textSecondary,
                        letterSpacing: 0.1,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openCategory(String title, int categoryIndex) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (subContext) => ValueListenableBuilder<int>(
          valueListenable: _paneRevision,
          builder: (ctx, _, _) {
            final bgColor = _settingsPageBackgroundOf(ctx);
            final appBarColor = _settingsAppBarBackgroundOf(ctx);
            final textPrimary = AppTheme.textPrimaryOf(ctx);

            return Scaffold(
              backgroundColor: bgColor,
              appBar: AppBar(
                backgroundColor: appBarColor,
                elevation: 0,
                leading: IconButton(
                  icon: Icon(Icons.arrow_back_rounded, color: textPrimary),
                  onPressed: () => Navigator.of(subContext).pop(),
                ),
                centerTitle: true,
                title: Text(
                  title,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: textPrimary,
                  ),
                ),
              ),
              body: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 16,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: _buildPaneForIndex(categoryIndex),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildPaneForIndex(int index) {
    switch (index) {
      case 0:
        return _AccountPane(
          profileKey: _keyAccountProfile,
          onEditProfile: _showEditProfileDialog,
          onLogout: _handleLogout,
        );
      case 1:
        return _ContentDisplayPane(
          themeModeSetting: _themeModeSetting,
          reduceAnimations: _reduceAnimations,
          canvasAnimation: _canvasAnimation,
          allowExplicit: _allowExplicit,
          autoLyrics: _autoLyrics,
          themeKey: _keyTheme,
          reduceAnimationsKey: _keyReduceAnimations,
          canvasKey: _keyCanvas,
          explicitKey: _keyExplicit,
          autoLyricsKey: _keyAutoLyrics,
          onTapTheme: _showThemePickerDialog,
          onReduceAnimationsChanged: (val) {
            _updateState(() => _reduceAnimations = val);
            widget.controller?.setReduceAnimations(val, save: false);
            _saveSetting('reduce_animations', val.toString());
          },
          onCanvasChanged: (val) {
            _updateState(() => _canvasAnimation = val);
            widget.controller?.setVisualizerEnabled(val, save: false);
            _saveSetting('canvas_animation', val.toString());
          },
          onAllowExplicitChanged: (val) {
            _updateState(() => _allowExplicit = val);
            widget.controller?.setAllowExplicit(val, save: false);
            _saveSetting('allow_explicit', val.toString());
          },
          onAutoLyricsChanged: (val) {
            _updateState(() => _autoLyrics = val);
            widget.controller?.setAutoLyrics(val, save: false);
            _saveSetting('auto_lyrics', val.toString());
          },
        );
      case 2:
        return _PlaybackPane(
          crossfadeSeconds: _crossfadeSeconds,
          gaplessPlayback: _gaplessPlayback,
          automix: _automix,
          normalizeVolume: _normalizeVolume,
          monoAudio: _monoAudio,
          autoplay: _autoplay,
          equalizerPreset: _equalizerPreset,
          equalizerEnabled: _equalizerEnabled,
          equalizerBands: _equalizerBands,
          onPresetSelected: _selectEqualizerPreset,
          onEqualizerEnabledChanged: _setEqualizerEnabled,
          onEqualizerBandChanged: _onEqualizerBandChanged,
          onEqualizerBandChangeEnd: _onEqualizerBandChangeEnd,
          onResetEqualizer: _resetEqualizer,
          crossfadeKey: _keyCrossfade,
          gaplessKey: _keyGapless,
          automixKey: _keyAutomix,
          normalizeVolumeKey: _keyNormalizeVolume,
          monoAudioKey: _keyMonoAudio,
          autoplayKey: _keyAutoplay,
          equalizerKey: _keyEqualizer,
          onCrossfadeChanged: (val) {
            _updateState(() => _crossfadeSeconds = val);
          },
          onCrossfadeChangeEnd: (val) {
            _saveSetting('crossfade', val.toString());
            widget.controller?.setCrossfadeSeconds(val, save: false);
          },
          onGaplessChanged: (val) {
            _updateState(() => _gaplessPlayback = val);
            widget.controller?.setGaplessPlayback(val, save: false);
            _saveSetting('gapless_playback', val.toString());
          },
          onAutomixChanged: (val) {
            _updateState(() => _automix = val);
            widget.controller?.setAutomix(val, save: false);
            _saveSetting('automix', val.toString());
          },
          onNormalizeVolumeChanged: (val) {
            _updateState(() => _normalizeVolume = val);
            widget.controller?.setNormalizeVolume(val, save: false);
            _saveSetting('normalize_volume', val.toString());
          },
          onMonoAudioChanged: (val) {
            _updateState(() => _monoAudio = val);
            widget.controller?.setMonoAudio(val, save: false);
            _saveSetting('mono_audio', val.toString());
          },
          onAutoplayChanged: (val) {
            _updateState(() => _autoplay = val);
            widget.controller?.setAutoplay(val, save: false);
            _saveSetting('autoplay', val.toString());
          },
        );
      case 3:
        return _DataSavingPane(
          dataSaverMode: _dataSaverMode,
          downloadOnMobile: _downloadOnMobile,
          cacheSizeBytes: _cacheSizeBytes,
          downloadSizeBytes: _downloadSizeBytes,
          totalDiskBytes: _totalDiskBytes,
          freeDiskBytes: _freeDiskBytes,
          cacheLimitMb: _cacheLimitMb,
          clearingCache: _clearingCache,
          dataSaverKey: _keyDataSaver,
          downloadNetworkKey: _keyDownloadNetwork,
          storageCacheKey: _keyStorageCache,
          onDataSaverChanged: (val) {
            _updateState(() => _dataSaverMode = val);
            widget.controller?.setDataSaverMode(val, save: false);
            _saveSetting('data_saver_mode', val.toString());
          },
          onTapDownloadNetwork: _showDownloadNetworkPicker,
          onCacheLimitChanged: (mb) {
            _updateState(() => _cacheLimitMb = mb);
          },
          onCacheLimitChangeEnd: (mb) {
            _saveSetting('cache_limit_mb', mb.toString());
          },
          onClearCache: _clearCache,
        );
      case 4:
        return _AppsAndDevicesPane(
          spotifyConnectControl: _spotifyConnectControl,
          localDeviceVisibility: _localDeviceVisibility,
          localMusicEnabled: _localMusicEnabled,
          spotifyConnectControlKey: _keySpotifyConnectControl,
          localDeviceVisibilityKey: _keyLocalDeviceVisibility,
          localMusicKey: _keyLocalMusicFolder,
          onSpotifyConnectControlChanged: _setSpotifyConnectControl,
          onLocalDeviceVisibilityChanged: _setLocalDeviceVisibility,
          onLocalMusicChanged: _setLocalMusicEnabled,
          onRevokePairedPeer: _revokePairedPeer,
        );
      case 5:
      default:
        return _MediaQualityPane(
          streamingQuality: _streamingQuality,
          downloadQuality: _downloadQuality,
          dataSaverMode: _dataSaverMode,
          streamingQualityKey: _keyStreamingQuality,
          downloadQualityKey: _keyDownloadQuality,
          onTapStreamingQuality: () => _showQualityPicker(isStreaming: true),
          onTapDownloadQuality: () => _showQualityPicker(isStreaming: false),
        );
    }
  }

  Future<void> _showThemePickerDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogCtx, setDialogState) {
            Widget buildOption({
              required String id,
              required String title,
              required String subtitle,
              required IconData icon,
            }) {
              final isSelected = _themeModeSetting == id;
              return InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  _updateState(() => _themeModeSetting = id);
                  setDialogState(() {});
                  ThemeMode mode;
                  if (id == 'light') {
                    mode = ThemeMode.light;
                  } else if (id == 'system') {
                    mode = ThemeMode.system;
                  } else {
                    mode = ThemeMode.dark;
                  }
                  AppTheme.setThemeMode(mode);
                  if (Navigator.canPop(ctx)) {
                    Navigator.pop(ctx);
                  }
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        icon,
                        size: 22,
                        color: isSelected
                            ? AppTheme.primaryOf(dialogCtx)
                            : AppTheme.textSecondaryOf(dialogCtx),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: isSelected
                                    ? FontWeight.bold
                                    : FontWeight.w500,
                                color: isSelected
                                    ? AppTheme.textPrimaryOf(dialogCtx)
                                    : AppTheme.textSecondaryOf(dialogCtx),
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              style: TextStyle(
                                fontSize: 12,
                                color: AppTheme.textMutedOf(dialogCtx),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (isSelected)
                        Icon(
                          Icons.check_circle_rounded,
                          size: 20,
                          color: AppTheme.primaryOf(dialogCtx),
                        ),
                    ],
                  ),
                ),
              );
            }

            return AlertDialog(
              backgroundColor: AppTheme.surfaceOf(dialogCtx),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: BorderSide(color: AppTheme.borderOf(dialogCtx)),
              ),
              titlePadding: const EdgeInsets.fromLTRB(24, 20, 24, 8),
              contentPadding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppTheme.primaryOf(
                        dialogCtx,
                      ).withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      Icons.palette_outlined,
                      color: AppTheme.primaryOf(dialogCtx),
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    'Choose theme',
                    style: TextStyle(
                      color: AppTheme.textPrimaryOf(dialogCtx),
                      fontWeight: FontWeight.bold,
                      fontSize: 17,
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  buildOption(
                    id: 'dark',
                    title: 'Dark mode',
                    subtitle: 'Always use dark atmospheric theme',
                    icon: Icons.dark_mode_outlined,
                  ),
                  Divider(height: 1, color: AppTheme.borderOf(dialogCtx)),
                  buildOption(
                    id: 'light',
                    title: 'Light mode',
                    subtitle: 'Always use crisp light theme',
                    icon: Icons.light_mode_outlined,
                  ),
                  Divider(height: 1, color: AppTheme.borderOf(dialogCtx)),
                  buildOption(
                    id: 'system',
                    title: 'Auto (System)',
                    subtitle: 'Follow device system appearance',
                    icon: Icons.brightness_auto_outlined,
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(
                    'Cancel',
                    style: TextStyle(
                      color: AppTheme.textSecondaryOf(dialogCtx),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  List<_SettingsSearchEntry> get _searchEntries => [
    _SettingsSearchEntry(
      title: 'Theme',
      subtitle: _themeModeSetting == 'light'
          ? 'Light mode'
          : (_themeModeSetting == 'system' ? 'Auto (System)' : 'Dark mode'),
      keywords: 'theme dark light auto system appearance mode',
      categoryIndex: 1,
      categoryTitle: 'Content and display',
      targetKey: _keyTheme,
    ),
    _SettingsSearchEntry(
      title: 'Reduce animations',
      subtitle: 'Minimizes visual effects and visualizers to prevent lag',
      keywords: 'reduce animations lag performance',
      categoryIndex: 1,
      categoryTitle: 'Content and display',
      targetKey: _keyReduceAnimations,
    ),
    _SettingsSearchEntry(
      title: 'Canvas (Visualizer)',
      subtitle: 'Display the decorative audio-wave animation in the player bar',
      keywords: 'canvas visualizer wave',
      categoryIndex: 1,
      categoryTitle: 'Content and display',
      targetKey: _keyCanvas,
    ),
    _SettingsSearchEntry(
      title: 'Allow explicit content',
      subtitle: 'Turn on to play explicit-rated tracks',
      keywords: 'explicit content rating filter',
      categoryIndex: 1,
      categoryTitle: 'Content and display',
      targetKey: _keyExplicit,
    ),
    _SettingsSearchEntry(
      title: 'Show lyrics automatically',
      subtitle: 'Pop up lyrics sheet when starting a song',
      keywords: 'lyrics auto show',
      categoryIndex: 1,
      categoryTitle: 'Content and display',
      targetKey: _keyAutoLyrics,
    ),
    _SettingsSearchEntry(
      title: 'Crossfade',
      subtitle: _automix
          ? 'Current: ${_crossfadeSeconds.toInt()}s'
          : 'Current: ${_crossfadeSeconds.toInt()}s · Requires Automix',
      keywords: 'crossfade fade',
      categoryIndex: 2,
      categoryTitle: 'Playback',
      targetKey: _keyCrossfade,
    ),
    _SettingsSearchEntry(
      title: 'Gapless Playback',
      subtitle:
          'Advance immediately without an added silent gap; network tracks may still buffer',
      keywords: 'gapless playback silence',
      categoryIndex: 2,
      categoryTitle: 'Playback',
      targetKey: _keyGapless,
    ),
    _SettingsSearchEntry(
      title: 'Automix',
      subtitle: 'Allow smooth transitions between tracks',
      keywords: 'automix smooth transitions',
      categoryIndex: 2,
      categoryTitle: 'Playback',
      targetKey: _keyAutomix,
    ),
    _SettingsSearchEntry(
      title: 'Normalize Volume',
      subtitle: AudioCapabilities.supportsLoudnessNormalization
          ? 'Adjusts track loudness automatically'
          : 'Not supported on this platform',
      keywords: 'normalize volume loudness',
      categoryIndex: 2,
      categoryTitle: 'Playback',
      targetKey: _keyNormalizeVolume,
    ),
    _SettingsSearchEntry(
      title: 'Mono Audio',
      subtitle: AudioCapabilities.supportsMonoAudio
          ? 'Makes the left and right speakers play the same audio'
          : 'Not supported on this platform',
      keywords: 'mono audio stereo channels',
      categoryIndex: 2,
      categoryTitle: 'Playback',
      targetKey: _keyMonoAudio,
    ),
    _SettingsSearchEntry(
      title: 'Autoplay',
      subtitle: 'Keep listening to similar songs when your queue ends',
      keywords: 'autoplay queue similar',
      categoryIndex: 2,
      categoryTitle: 'Playback',
      targetKey: _keyAutoplay,
    ),
    _SettingsSearchEntry(
      title: 'Equalizer',
      subtitle: AudioCapabilities.supportsEqualizer
          ? _equalizerPreset
          : '$_equalizerPreset · Not supported on this platform',
      keywords: 'equalizer eq bass treble sound',
      categoryIndex: 2,
      categoryTitle: 'Playback',
      targetKey: _keyEqualizer,
    ),
    _SettingsSearchEntry(
      title: 'Data Saver Mode',
      subtitle: AudioCapabilities.supportsCellularDataPolicy
          ? 'Caps streams at 96 kbps and saves data'
          : 'Caps streams where supported and pauses automatic caching',
      keywords: 'data saver cellular mobile offline network',
      categoryIndex: 3,
      categoryTitle: 'Data-saving and offline',
      targetKey: _keyDataSaver,
    ),
    _SettingsSearchEntry(
      title: 'Download network',
      subtitle: AudioCapabilities.supportsCellularDataPolicy
          ? (_downloadOnMobile
                ? 'Network and data · Wi-Fi, ethernet, and cellular'
                : 'Network only · Wi-Fi and ethernet')
          : 'Only applies where a cellular connection can be detected',
      keywords: 'data saver cellular mobile offline network download',
      categoryIndex: 3,
      categoryTitle: 'Data-saving and offline',
      targetKey: _keyDownloadNetwork,
    ),
    _SettingsSearchEntry(
      title: 'Spotify Connect control',
      subtitle:
          'Lets nearby devices on your local Wi-Fi or ethernet control playback here, and lets this device control them.',
      keywords: 'spotify connect control lock screen remote device',
      categoryIndex: 4,
      categoryTitle: 'Apps and devices',
      targetKey: _keySpotifyConnectControl,
    ),
    _SettingsSearchEntry(
      title: 'Local device visibility',
      subtitle:
          'Advertises this device on your local Wi-Fi or ethernet so nearby devices can find it.',
      keywords: 'local device visibility wifi ethernet devices menu network',
      categoryIndex: 4,
      categoryTitle: 'Apps and devices',
      targetKey: _keyLocalDeviceVisibility,
    ),
    _SettingsSearchEntry(
      title: 'Local audio files',
      subtitle: 'Lets you add tracks from this device to Your Library.',
      keywords:
          'local audio files music folder scan import device storage offline',
      categoryIndex: 4,
      categoryTitle: 'Apps and devices',
      targetKey: _keyLocalMusicFolder,
    ),
    _SettingsSearchEntry(
      title: 'Storage & Cache',
      subtitle: 'Playback cache: ${_formatCacheSize(_cacheSizeBytes)}',
      keywords: 'cache storage delete clear local audio',
      categoryIndex: 3,
      categoryTitle: 'Data-saving and offline',
      targetKey: _keyStorageCache,
    ),
    _SettingsSearchEntry(
      title: 'Wi-Fi streaming quality',
      subtitle: _streamingQuality,
      keywords: 'quality streaming bitrate audio download wifi',
      categoryIndex: 5,
      categoryTitle: 'Media quality',
      targetKey: _keyStreamingQuality,
    ),
    _SettingsSearchEntry(
      title: 'Audio download quality',
      subtitle: _downloadQuality,
      keywords: 'quality streaming bitrate audio download',
      categoryIndex: 5,
      categoryTitle: 'Media quality',
      targetKey: _keyDownloadQuality,
    ),
    _SettingsSearchEntry(
      title: 'Account Profile',
      subtitle: AuthService.instance.userDisplayName,
      keywords: 'account profile username credentials email logout',
      categoryIndex: 0,
      categoryTitle: 'Account',
      targetKey: _keyAccountProfile,
    ),
  ];

  Widget _buildEmptySearchHint() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.search_rounded, size: 48, color: Colors.grey.shade600),
            const SizedBox(height: 16),
            Text(
              'Type to search settings',
              style: TextStyle(
                fontSize: 16,
                color: AppTheme.textSecondaryOf(context),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'e.g. reduce animations, playback, equalizer, cache, quality',
              style: TextStyle(
                fontSize: 12,
                color: AppTheme.textMutedOf(context),
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNoSearchResults(String query) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.search_off_rounded,
              size: 48,
              color: Colors.grey.shade600,
            ),
            const SizedBox(height: 16),
            Text(
              'No settings found for "$query"',
              style: TextStyle(fontSize: 15, color: Colors.grey.shade400),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopSearchResults() {
    final query = _searchController.text.trim().toLowerCase();
    if (query.isEmpty) return _buildEmptySearchHint();

    final matches = _searchEntries
        .where(
          (entry) =>
              entry.keywords.contains(query) ||
              entry.title.toLowerCase().contains(query),
        )
        .toList();

    if (matches.isEmpty) return _buildNoSearchResults(query);

    final children = <Widget>[];
    for (var i = 0; i < matches.length; i++) {
      if (i > 0) {
        children.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      final entry = matches[i];
      children.add(
        ListTile(
          title: Text(
            entry.title,
            style: TextStyle(color: AppTheme.textPrimaryOf(context)),
          ),
          subtitle: Text(
            '${entry.categoryTitle} • ${entry.subtitle}',
            style: TextStyle(color: AppTheme.textSecondaryOf(context)),
          ),
          trailing: Icon(
            Icons.chevron_right_rounded,
            color: AppTheme.textMutedOf(context),
          ),
          onTap: () => _selectDesktopCategory(
            entry.categoryIndex,
            scrollToKey: entry.targetKey,
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
      children: [
        Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: _SettingsCard(children: children),
          ),
        ),
      ],
    );
  }

  Widget _buildSearchResults() {
    final query = _searchController.text.trim().toLowerCase();
    if (query.isEmpty) return _buildEmptySearchHint();

    final List<Widget> results = [];

    // Check Theme
    if ('theme dark light auto system appearance mode'.contains(query)) {
      results.add(
        _SettingsThemeTile(
          themeModeSetting: _themeModeSetting,
          onTap: _showThemePickerDialog,
        ),
      );
    }

    // Check Reduce Animations
    if ('reduce animations lag performance'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Reduce animations',
          subtitle: 'Minimizes visual effects and visualizers to prevent lag',
          value: _reduceAnimations,
          onChanged: (val) {
            _updateState(() => _reduceAnimations = val);
            widget.controller?.setReduceAnimations(val, save: false);
            _saveSetting('reduce_animations', val.toString());
          },
        ),
      );
    }

    // Check Canvas
    if ('canvas visualizer wave'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Canvas (Visualizer)',
          subtitle:
              'Display the decorative audio-wave animation in the player bar',
          value: _canvasAnimation,
          onChanged: (val) {
            _updateState(() => _canvasAnimation = val);
            widget.controller?.setVisualizerEnabled(val, save: false);
            _saveSetting('canvas_animation', val.toString());
          },
        ),
      );
    }

    // Check Explicit
    if ('explicit content rating filter'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Allow explicit content',
          subtitle: 'Turn on to play explicit-rated tracks',
          value: _allowExplicit,
          onChanged: (val) {
            _updateState(() => _allowExplicit = val);
            widget.controller?.setAllowExplicit(val, save: false);
            _saveSetting('allow_explicit', val.toString());
          },
        ),
      );
    }

    // Check Lyrics
    if ('lyrics auto show'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Show lyrics automatically',
          subtitle: 'Pop up lyrics sheet when starting a song',
          value: _autoLyrics,
          onChanged: (val) {
            _updateState(() => _autoLyrics = val);
            widget.controller?.setAutoLyrics(val, save: false);
            _saveSetting('auto_lyrics', val.toString());
          },
        ),
      );
    }

    // Check Gapless & Playback
    if ('gapless playback silence'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Gapless Playback',
          subtitle:
              'Advance immediately without an added silent gap; network tracks may still buffer',
          value: _gaplessPlayback,
          onChanged: (val) {
            _updateState(() => _gaplessPlayback = val);
            widget.controller?.setGaplessPlayback(val, save: false);
            _saveSetting('gapless_playback', val.toString());
          },
        ),
      );
    }

    if ('crossfade fade'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        ListTile(
          title: Text(
            'Crossfade',
            style: TextStyle(color: AppTheme.textPrimaryOf(context)),
          ),
          subtitle: Text(
            _automix
                ? 'Current: ${_crossfadeSeconds.toInt()}s'
                : 'Current: ${_crossfadeSeconds.toInt()}s · Requires Automix',
            style: TextStyle(color: AppTheme.primaryOf(context)),
          ),
          onTap: () => _openCategory('Playback', 2),
        ),
      );
    }

    if ('equalizer eq bass treble sound'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      final eqSupported = AudioCapabilities.supportsEqualizer;
      results.add(
        ListTile(
          enabled: eqSupported,
          title: Text(
            'Equalizer',
            style: TextStyle(
              color: eqSupported
                  ? AppTheme.textPrimaryOf(context)
                  : AppTheme.textMutedOf(context),
            ),
          ),
          subtitle: Text(
            eqSupported
                ? _equalizerPreset
                : '$_equalizerPreset · Not supported on this platform',
            style: TextStyle(
              color: eqSupported
                  ? AppTheme.primaryOf(context)
                  : AppTheme.textMutedOf(context),
            ),
          ),
          trailing: eqSupported
              ? Switch(
                  value: _equalizerEnabled,
                  onChanged: _setEqualizerEnabled,
                  activeTrackColor: AppTheme.primaryOf(context),
                )
              : Icon(
                  Icons.lock_outline_rounded,
                  color: AppTheme.textMutedOf(context),
                ),
          onTap: eqSupported ? () => _openCategory('Playback', 2) : null,
        ),
      );
    }

    if ('quality streaming bitrate audio download'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        ListTile(
          title: Text(
            'Wi-Fi streaming quality',
            style: TextStyle(color: AppTheme.textPrimaryOf(context)),
          ),
          subtitle: Text(
            _streamingQuality,
            style: TextStyle(color: AppTheme.primaryOf(context)),
          ),
          trailing: Icon(
            Icons.chevron_right_rounded,
            color: AppTheme.textMutedOf(context),
          ),
          onTap: () => _showQualityPicker(isStreaming: true),
        ),
      );
      results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      results.add(
        ListTile(
          title: Text(
            'Audio download quality',
            style: TextStyle(color: AppTheme.textPrimaryOf(context)),
          ),
          subtitle: Text(
            _downloadQuality,
            style: TextStyle(color: AppTheme.primaryOf(context)),
          ),
          trailing: Icon(
            Icons.chevron_right_rounded,
            color: AppTheme.textMutedOf(context),
          ),
          onTap: () => _showQualityPicker(isStreaming: false),
        ),
      );
    }

    if ('cache storage delete clear'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        ListTile(
          title: Text(
            'Storage & Cache',
            style: TextStyle(color: AppTheme.textPrimaryOf(context)),
          ),
          subtitle: Text(
            'Playback cache: ${_formatCacheSize(_cacheSizeBytes)}',
            style: TextStyle(color: AppTheme.primaryOf(context)),
          ),
          trailing: Icon(
            Icons.chevron_right_rounded,
            color: AppTheme.textMutedOf(context),
          ),
          onTap: () => _openCategory('Data-saving and offline', 3),
        ),
      );
    }

    if ('data saver cellular mobile offline network'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Data Saver Mode',
          subtitle: AudioCapabilities.supportsCellularDataPolicy
              ? 'Caps streams at 96 kbps and saves data'
              : 'Caps streams where supported and pauses automatic caching',
          value: _dataSaverMode,
          onChanged: (val) {
            _updateState(() => _dataSaverMode = val);
            widget.controller?.setDataSaverMode(val, save: false);
            _saveSetting('data_saver_mode', val.toString());
          },
        ),
      );
      results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      results.add(
        _SettingsPickerTile(
          title: 'Download network',
          subtitle: AudioCapabilities.supportsCellularDataPolicy
              ? _downloadOnMobile
                    ? 'Network and data · Wi-Fi, ethernet, and cellular'
                    : 'Network only · Wi-Fi and ethernet'
              : 'Only applies where a cellular connection can be detected',
          enabled: AudioCapabilities.supportsCellularDataPolicy,
          onTap: _showDownloadNetworkPicker,
        ),
      );
    }

    if ('spotify connect control lock screen remote device'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Spotify Connect control',
          subtitle:
              'Lets nearby devices on your local Wi-Fi or ethernet control playback here, and lets this device control them.',
          value: _spotifyConnectControl,
          onChanged: _setSpotifyConnectControl,
        ),
      );
    }

    if ('local device visibility wifi ethernet devices menu network'.contains(
      query,
    )) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Local device visibility',
          subtitle:
              'Advertises this device on your local Wi-Fi or ethernet so nearby devices can find it.',
          value: _localDeviceVisibility,
          onChanged: _setLocalDeviceVisibility,
        ),
      );
    }

    if ('local audio files music folder scan import device storage offline'
        .contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        _SettingsSwitchTile(
          title: 'Local audio files',
          subtitle: 'Lets you add tracks from this device to Your Library.',
          value: _localMusicEnabled,
          onChanged: _setLocalMusicEnabled,
        ),
      );
    }

    if ('account profile username credentials email logout'.contains(query)) {
      if (results.isNotEmpty) {
        results.add(Divider(height: 1, color: AppTheme.borderOf(context)));
      }
      results.add(
        ListTile(
          title: Text(
            'Account Profile',
            style: TextStyle(color: AppTheme.textPrimaryOf(context)),
          ),
          subtitle: Text(
            AuthService.instance.userDisplayName,
            style: TextStyle(color: AppTheme.primaryOf(context)),
          ),
          trailing: Icon(
            Icons.chevron_right_rounded,
            color: AppTheme.textMutedOf(context),
          ),
          onTap: () async {
            if (!await requireAuthentication(
              context,
              featureName: 'Account Settings',
              guestMode: widget.guestMode,
            )) {
              return;
            }
            if (!mounted) return;
            _openCategory('Account', 0);
          },
        ),
      );
    }

    if (results.isEmpty) return _buildNoSearchResults(query);

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      children: [_SettingsCard(children: results)],
    );
  }

  Future<void> _showEditProfileDialog() async {
    final formKey = GlobalKey<FormState>();
    final emailController = TextEditingController(
      text: AuthService.instance.userEmail,
    );
    final backupEmailController = TextEditingController(
      text: AuthService.instance.userBackupEmail,
    );
    final phoneController = TextEditingController(
      text: AuthService.instance.userPhoneNumber,
    );
    final initialDisplayName = AuthService.instance.userDisplayName.trim();
    final nameController = TextEditingController(
      text: AuthService.instance.userDisplayName,
    );
    final passwordController = TextEditingController();
    final confirmPasswordController = TextEditingController();

    bool obscurePassword = true;
    bool obscureConfirm = true;
    bool isSaving = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: !isSaving,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContentContext, setDialogState) {
          return AlertDialog(
            backgroundColor: AppTheme.surfaceOf(dialogContext),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
              side: BorderSide(color: AppTheme.borderOf(dialogContext)),
            ),
            titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 12),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 24,
              vertical: 8,
            ),
            actionsPadding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
            title: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppTheme.primaryOf(
                      dialogContext,
                    ).withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    Icons.manage_accounts_rounded,
                    color: AppTheme.primaryOf(dialogContext),
                    size: 24,
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Edit Profile Account',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: AppTheme.textPrimaryOf(dialogContext),
                        ),
                      ),
                      Text(
                        'Update credentials & recovery details',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppTheme.textSecondaryOf(dialogContext),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                child: Form(
                  key: formKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 8),
                      // Display Name
                      TextFormField(
                        controller: nameController,
                        style: TextStyle(
                          color: AppTheme.textPrimaryOf(dialogContext),
                          fontSize: 14,
                        ),
                        decoration: _inputDecoration(
                          context: dialogContext,
                          label: 'Full Name',
                          hint: 'e.g. John Laurence',
                          icon: Icons.person_outline_rounded,
                        ),
                        validator: (val) {
                          final trimmed = val?.trim() ?? '';
                          if (trimmed.isEmpty) {
                            return 'Please enter your name';
                          }
                          if (!isDisplayNameWithinLimit(
                            trimmed,
                            currentName: initialDisplayName,
                          )) {
                            return 'Name must be $kMaxDisplayNameCharacters characters or fewer';
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 14),

                      // Gmail / Primary Email
                      TextFormField(
                        controller: emailController,
                        keyboardType: TextInputType.emailAddress,
                        style: TextStyle(
                          color: AppTheme.textPrimaryOf(dialogContext),
                          fontSize: 14,
                        ),
                        decoration: _inputDecoration(
                          context: dialogContext,
                          label: 'Gmail / Primary Email',
                          hint: 'user@gmail.com',
                          icon: Icons.email_outlined,
                        ),
                        validator: (val) {
                          if (val == null || val.trim().isEmpty) {
                            return 'Primary Gmail is required';
                          }
                          if (!val.contains('@') || !val.contains('.')) {
                            return 'Enter a valid email address';
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 14),

                      // Backup Gmail
                      TextFormField(
                        controller: backupEmailController,
                        keyboardType: TextInputType.emailAddress,
                        style: TextStyle(
                          color: AppTheme.textPrimaryOf(dialogContext),
                          fontSize: 14,
                        ),
                        decoration: _inputDecoration(
                          context: dialogContext,
                          label: 'Back up Gmail (Recovery)',
                          hint: 'backup@gmail.com',
                          icon: Icons.mark_email_read_outlined,
                        ),
                        validator: (val) {
                          if (val != null && val.trim().isNotEmpty) {
                            if (!val.contains('@') || !val.contains('.')) {
                              return 'Enter a valid backup email address';
                            }
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 14),

                      // Phone Number
                      TextFormField(
                        controller: phoneController,
                        keyboardType: TextInputType.phone,
                        style: TextStyle(
                          color: AppTheme.textPrimaryOf(dialogContext),
                          fontSize: 14,
                        ),
                        decoration: _inputDecoration(
                          context: dialogContext,
                          label: 'Phone Number',
                          hint: '+1 555-0199 or 09123456789',
                          icon: Icons.phone_iphone_rounded,
                        ),
                      ),
                      const SizedBox(height: 20),

                      // Password (Hash) Section
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppTheme.cardSurfaceOf(dialogContext),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: AppTheme.borderOf(dialogContext),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  Icons.shield_outlined,
                                  size: 16,
                                  color: AppTheme.secondaryOf(dialogContext),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  'PASSWORD',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    letterSpacing: 0.8,
                                    color: AppTheme.secondaryOf(dialogContext),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            TextFormField(
                              controller: passwordController,
                              obscureText: obscurePassword,
                              style: TextStyle(
                                color: AppTheme.textPrimaryOf(dialogContext),
                                fontSize: 14,
                              ),
                              decoration: _inputDecoration(
                                context: dialogContext,
                                label: 'New Password',
                                hint: 'Leave blank to keep existing',
                                icon: Icons.lock_outline_rounded,
                                suffixIcon: IconButton(
                                  icon: Icon(
                                    obscurePassword
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                    size: 18,
                                    color: AppTheme.textMutedOf(dialogContext),
                                  ),
                                  onPressed: () => setDialogState(
                                    () => obscurePassword = !obscurePassword,
                                  ),
                                ),
                              ),
                              validator: (val) {
                                if (val != null &&
                                    val.isNotEmpty &&
                                    val.length < 6) {
                                  return 'Password must be at least 6 characters';
                                }
                                return null;
                              },
                            ),
                            const SizedBox(height: 10),
                            TextFormField(
                              controller: confirmPasswordController,
                              obscureText: obscureConfirm,
                              style: TextStyle(
                                color: AppTheme.textPrimaryOf(dialogContext),
                                fontSize: 14,
                              ),
                              decoration: _inputDecoration(
                                context: dialogContext,
                                label: 'Confirm New Password',
                                hint: 'Re-enter password',
                                icon: Icons.lock_reset_rounded,
                                suffixIcon: IconButton(
                                  icon: Icon(
                                    obscureConfirm
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                    size: 18,
                                    color: AppTheme.textMutedOf(dialogContext),
                                  ),
                                  onPressed: () => setDialogState(
                                    () => obscureConfirm = !obscureConfirm,
                                  ),
                                ),
                              ),
                              validator: (val) {
                                if (passwordController.text.isNotEmpty &&
                                    val != passwordController.text) {
                                  return 'Passwords do not match';
                                }
                                return null;
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: isSaving
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: Text(
                  'Cancel',
                  style: TextStyle(
                    color: AppTheme.textSecondaryOf(dialogContext),
                  ),
                ),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primaryOf(dialogContext),
                  foregroundColor: AppTheme.isDark(dialogContext)
                      ? Colors.black87
                      : Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                onPressed: isSaving
                    ? null
                    : () async {
                        if (!formKey.currentState!.validate()) return;
                        setDialogState(() => isSaving = true);
                        try {
                          await AuthService.instance.updateProfileAccount(
                            newEmail: emailController.text.trim(),
                            backupEmail: backupEmailController.text.trim(),
                            phoneNumber: phoneController.text.trim(),
                            displayName: nameController.text.trim(),
                            newPassword: passwordController.text.isNotEmpty
                                ? passwordController.text
                                : null,
                          );
                          if (dialogContext.mounted) {
                            Navigator.of(dialogContext).pop();
                          }
                          if (mounted) {
                            _updateState(() {});
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Profile account updated successfully!',
                                  style: TextStyle(
                                    color: AppTheme.isDark(context)
                                        ? Colors.black87
                                        : Colors.white,
                                  ),
                                ),
                                backgroundColor: AppTheme.primaryOf(context),
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          }
                        } catch (e) {
                          setDialogState(() => isSaving = false);
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('Failed to update account: $e'),
                                backgroundColor: Colors.redAccent,
                              ),
                            );
                          }
                        }
                      },
                child: isSaving
                    ? SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppTheme.isDark(dialogContext)
                              ? Colors.black87
                              : Colors.white,
                        ),
                      )
                    : const Text(
                        'Save Changes',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  InputDecoration _inputDecoration({
    required BuildContext context,
    required String label,
    required String hint,
    required IconData icon,
    Widget? suffixIcon,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      prefixIcon: Icon(icon, size: 18, color: AppTheme.primaryOf(context)),
      suffixIcon: suffixIcon,
      labelStyle: TextStyle(
        color: AppTheme.textSecondaryOf(context),
        fontSize: 13,
      ),
      hintStyle: TextStyle(color: AppTheme.textMutedOf(context), fontSize: 12),
      filled: true,
      fillColor: AppTheme.cardSurfaceOf(context),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: AppTheme.borderOf(context)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: AppTheme.borderOf(context)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: AppTheme.primaryOf(context), width: 1.5),
      ),
    );
  }
}

class _SettingsCategoryItem {
  const _SettingsCategoryItem({
    required this.index,
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final int index;
  final IconData icon;
  final String title;
  final String subtitle;
}

class _SettingsSearchEntry {
  const _SettingsSearchEntry({
    required this.title,
    required this.subtitle,
    required this.keywords,
    required this.categoryIndex,
    required this.categoryTitle,
    required this.targetKey,
  });

  final String title;
  final String subtitle;
  final String keywords;
  final int categoryIndex;
  final String categoryTitle;
  final GlobalKey targetKey;
}

/// Reusable vertical category navigation rail for the desktop settings layout.
class _SettingsCategoryNav extends StatelessWidget {
  const _SettingsCategoryNav({
    required this.categories,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<_SettingsCategoryItem> categories;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final primary = AppTheme.primaryOf(context);
    final textPrimary = AppTheme.textPrimaryOf(context);
    final textSecondary = AppTheme.textSecondaryOf(context);

    return SizedBox(
      width: 260,
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Settings',
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    color: textPrimary,
                  ),
                ),
              ],
            ),
          ),
          for (final category in categories)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: _NavTile(
                category: category,
                isSelected: category.index == selectedIndex,
                primary: primary,
                textPrimary: textPrimary,
                textSecondary: textSecondary,
                onTap: () => onSelected(category.index),
              ),
            ),
        ],
      ),
    );
  }
}

class _NavTile extends StatelessWidget {
  const _NavTile({
    required this.category,
    required this.isSelected,
    required this.primary,
    required this.textPrimary,
    required this.textSecondary,
    required this.onTap,
  });

  final _SettingsCategoryItem category;
  final bool isSelected;
  final Color primary;
  final Color textPrimary;
  final Color textSecondary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: isSelected ? primary.withValues(alpha: 0.14) : Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: isSelected
              ? primary.withValues(alpha: 0.35)
              : Colors.transparent,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Icon(
                category.icon,
                size: 22,
                color: isSelected ? primary : textSecondary,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      category.title,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: isSelected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: isSelected ? textPrimary : textSecondary,
                      ),
                    ),
                    if (category.index == 0 &&
                        category.subtitle == 'Sign in to manage your account')
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          category.subtitle,
                          style: TextStyle(
                            fontSize: 11,
                            color: AppTheme.textMutedOf(context),
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Account settings content without an outer Scaffold or AppBar.
class _AccountPane extends StatelessWidget {
  const _AccountPane({
    required this.onEditProfile,
    required this.onLogout,
    this.profileKey,
  });

  final Key? profileKey;
  final VoidCallback onEditProfile;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) {
    final displayName = AuthService.instance.userDisplayName;
    final email = AuthService.instance.userEmail;
    final initials = AuthService.instance.userInitials;
    final role = AuthService.instance.userRole;
    final isTargetPlatform =
        kIsWeb || AudioCapabilities.isWindows || AudioCapabilities.isMobile;
    final logoutColor = isTargetPlatform && !AppTheme.isDark(context)
        ? const Color(0xFFB42318)
        : Colors.redAccent;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Material(
          key: profileKey,
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: onEditProfile,
            child: Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: AppTheme.surfaceOf(context),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppTheme.borderOf(context)),
                boxShadow: [
                  BoxShadow(
                    color: AppTheme.isDark(context)
                        ? Colors.black.withValues(alpha: 0.2)
                        : Colors.black.withValues(alpha: 0.04),
                    blurRadius: 16,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Stack(
                    children: [
                      Container(
                        width: 58,
                        height: 58,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: LinearGradient(
                            colors: [
                              AppTheme.primaryOf(context),
                              AppTheme.primaryOf(
                                context,
                              ).withValues(alpha: 0.65),
                            ],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: AppTheme.primaryOf(
                                context,
                              ).withValues(alpha: 0.2),
                              blurRadius: 10,
                              spreadRadius: 2,
                            ),
                          ],
                        ),
                        child: Center(
                          child: Text(
                            initials,
                            style: const TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.bold,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: Container(
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            color: AppTheme.cardSurfaceOf(context),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: AppTheme.borderOf(context),
                            ),
                          ),
                          child: Icon(
                            Icons.edit_rounded,
                            size: 12,
                            color: AppTheme.primaryOf(context),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                displayName,
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold,
                                  color: AppTheme.textPrimaryOf(context),
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: role == 'admin'
                                    ? Colors.amber.withValues(alpha: 0.2)
                                    : AppTheme.primaryOf(
                                        context,
                                      ).withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                role.toUpperCase(),
                                style: TextStyle(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.bold,
                                  color: role == 'admin'
                                      ? Colors.amber
                                      : AppTheme.primaryOf(context),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Icon(
                              Icons.email_outlined,
                              size: 13,
                              color: AppTheme.textSecondaryOf(context),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                email.isNotEmpty ? email : 'No Gmail assigned',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: AppTheme.textSecondaryOf(context),
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.cardSurfaceOf(context),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: AppTheme.borderOf(context)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.edit_rounded,
                          size: 14,
                          color: AppTheme.primaryOf(context),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Edit',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppTheme.textPrimaryOf(context),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 24),
        Container(
          margin: const EdgeInsets.symmetric(horizontal: 4),
          child: OutlinedButton.icon(
            onPressed: onLogout,
            icon: Icon(Icons.logout_rounded, color: logoutColor, size: 20),
            label: Text(
              'Log out',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: logoutColor,
              ),
            ),
            style: OutlinedButton.styleFrom(
              backgroundColor: isTargetPlatform
                  ? AppTheme.cardSurfaceOf(context)
                  : null,
              padding: const EdgeInsets.symmetric(vertical: 16),
              side: BorderSide(
                color: logoutColor.withValues(
                  alpha: isTargetPlatform ? 0.85 : 0.5,
                ),
                width: isTargetPlatform ? 1.75 : 1.5,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(30),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Content and display settings content without an outer Scaffold or AppBar.
class _ContentDisplayPane extends StatelessWidget {
  const _ContentDisplayPane({
    required this.themeModeSetting,
    required this.reduceAnimations,
    required this.canvasAnimation,
    required this.allowExplicit,
    required this.autoLyrics,
    required this.onTapTheme,
    required this.onReduceAnimationsChanged,
    required this.onCanvasChanged,
    required this.onAllowExplicitChanged,
    required this.onAutoLyricsChanged,
    this.themeKey,
    this.reduceAnimationsKey,
    this.canvasKey,
    this.explicitKey,
    this.autoLyricsKey,
  });

  final String themeModeSetting;
  final bool reduceAnimations;
  final bool canvasAnimation;
  final bool allowExplicit;
  final bool autoLyrics;
  final Key? themeKey;
  final Key? reduceAnimationsKey;
  final Key? canvasKey;
  final Key? explicitKey;
  final Key? autoLyricsKey;
  final VoidCallback onTapTheme;
  final ValueChanged<bool> onReduceAnimationsChanged;
  final ValueChanged<bool> onCanvasChanged;
  final ValueChanged<bool> onAllowExplicitChanged;
  final ValueChanged<bool> onAutoLyricsChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SettingsSectionHeader(
          icon: Icons.palette_outlined,
          title: 'Display & Animations',
        ),
        _SettingsCard(
          children: [
            KeyedSubtree(
              key: themeKey,
              child: _SettingsThemeTile(
                themeModeSetting: themeModeSetting,
                onTap: onTapTheme,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: reduceAnimationsKey,
              child: _SettingsSwitchTile(
                title: 'Reduce animations',
                subtitle:
                    'Minimizes visual wave effects, disk rotations, and heavy animations to prevent app lag',
                value: reduceAnimations,
                onChanged: onReduceAnimationsChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: canvasKey,
              child: _SettingsSwitchTile(
                title: 'Canvas',
                subtitle:
                    'Display the decorative audio-wave animation in the player bar',
                value: canvasAnimation,
                onChanged: onCanvasChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: explicitKey,
              child: _SettingsSwitchTile(
                title: 'Allow explicit content',
                subtitle: 'Turn on to play explicit-rated tracks',
                value: allowExplicit,
                onChanged: onAllowExplicitChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: autoLyricsKey,
              child: _SettingsSwitchTile(
                title: 'Show lyrics automatically',
                subtitle: 'Pop up the lyrics sheet when starting a song',
                value: autoLyrics,
                onChanged: onAutoLyricsChanged,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Playback settings content without an outer Scaffold or AppBar.
class _PlaybackPane extends StatelessWidget {
  const _PlaybackPane({
    required this.crossfadeSeconds,
    required this.gaplessPlayback,
    required this.automix,
    required this.normalizeVolume,
    required this.monoAudio,
    required this.autoplay,
    required this.equalizerPreset,
    required this.equalizerEnabled,
    required this.equalizerBands,
    required this.onPresetSelected,
    required this.onCrossfadeChanged,
    required this.onCrossfadeChangeEnd,
    required this.onGaplessChanged,
    required this.onAutomixChanged,
    required this.onNormalizeVolumeChanged,
    required this.onMonoAudioChanged,
    required this.onAutoplayChanged,
    required this.onEqualizerEnabledChanged,
    required this.onEqualizerBandChanged,
    required this.onEqualizerBandChangeEnd,
    required this.onResetEqualizer,
    this.crossfadeKey,
    this.gaplessKey,
    this.automixKey,
    this.normalizeVolumeKey,
    this.monoAudioKey,
    this.autoplayKey,
    this.equalizerKey,
  });

  final double crossfadeSeconds;
  final bool gaplessPlayback;
  final bool automix;
  final bool normalizeVolume;
  final bool monoAudio;
  final bool autoplay;
  final String equalizerPreset;
  final bool equalizerEnabled;
  final List<double> equalizerBands;
  final ValueChanged<String> onPresetSelected;
  final Key? crossfadeKey;
  final Key? gaplessKey;
  final Key? automixKey;
  final Key? normalizeVolumeKey;
  final Key? monoAudioKey;
  final Key? autoplayKey;
  final Key? equalizerKey;
  final ValueChanged<double> onCrossfadeChanged;
  final ValueChanged<double> onCrossfadeChangeEnd;
  final ValueChanged<bool> onGaplessChanged;
  final ValueChanged<bool> onAutomixChanged;
  final ValueChanged<bool> onNormalizeVolumeChanged;
  final ValueChanged<bool> onMonoAudioChanged;
  final ValueChanged<bool> onAutoplayChanged;
  final ValueChanged<bool> onEqualizerEnabledChanged;
  final void Function(int index, double value) onEqualizerBandChanged;
  final VoidCallback onEqualizerBandChangeEnd;
  final VoidCallback onResetEqualizer;

  @override
  Widget build(BuildContext context) {
    final loudnessSupported = AudioCapabilities.supportsLoudnessNormalization;
    final monoSupported = AudioCapabilities.supportsMonoAudio;
    final eqSupported = AudioCapabilities.supportsEqualizer;
    final crossfadeEnabled = automix;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SettingsSectionHeader(
          icon: Icons.play_circle_outline_rounded,
          title: 'Playback Settings',
        ),
        _SettingsCard(
          children: [
            Padding(
              key: crossfadeKey,
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Crossfade',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: crossfadeEnabled
                              ? AppTheme.textPrimaryOf(context)
                              : AppTheme.textMutedOf(context),
                        ),
                      ),
                      Text(
                        crossfadeSeconds == 0
                            ? 'Off'
                            : '${crossfadeSeconds.toInt()}s',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          color: crossfadeEnabled
                              ? AppTheme.primaryOf(context)
                              : AppTheme.textMutedOf(context),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    crossfadeEnabled
                        ? 'Allows you to crossfade smoothly between songs'
                        : 'Turn on Automix to use crossfade',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textMutedOf(context),
                    ),
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: AppTheme.primaryOf(context),
                      inactiveTrackColor: AppTheme.borderOf(context),
                      thumbColor: AppTheme.primaryOf(context),
                      disabledActiveTrackColor: AppTheme.borderOf(context),
                      disabledInactiveTrackColor: AppTheme.borderOf(
                        context,
                      ).withValues(alpha: 0.5),
                      disabledThumbColor: AppTheme.textMutedOf(context),
                      overlayColor: AppTheme.primaryOf(
                        context,
                      ).withValues(alpha: 0.2),
                    ),
                    child: Slider(
                      value: crossfadeSeconds,
                      min: 0,
                      max: 12,
                      divisions: 12,
                      onChanged: crossfadeEnabled ? onCrossfadeChanged : null,
                      onChangeEnd: crossfadeEnabled
                          ? onCrossfadeChangeEnd
                          : null,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: gaplessKey,
              child: _SettingsSwitchTile(
                title: 'Gapless Playback',
                subtitle:
                    'Advance immediately without an added silent gap; network tracks may still buffer',
                value: gaplessPlayback,
                onChanged: onGaplessChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: automixKey,
              child: _SettingsSwitchTile(
                title: 'Automix',
                subtitle: 'Allow smooth transitions between tracks',
                value: automix,
                onChanged: onAutomixChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: normalizeVolumeKey,
              child: _SettingsSwitchTile(
                title: 'Normalize Volume',
                subtitle: loudnessSupported
                    ? (AudioCapabilities.isWindows
                          ? 'Evens out loud and quiet tracks with dynamic normalization'
                          : 'Applies a fixed loudness boost to playback')
                    : 'Not supported on this platform',
                value: loudnessSupported && normalizeVolume,
                enabled: loudnessSupported,
                onChanged: onNormalizeVolumeChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: monoAudioKey,
              child: _SettingsSwitchTile(
                title: 'Mono Audio',
                subtitle: monoSupported
                    ? 'Makes the left and right speakers play the same audio'
                    : 'Not supported on this platform',
                value: monoSupported && monoAudio,
                enabled: monoSupported,
                onChanged: onMonoAudioChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: autoplayKey,
              child: _SettingsSwitchTile(
                title: 'Autoplay',
                subtitle:
                    'Keep listening to similar songs when your queue ends',
                value: autoplay,
                onChanged: onAutoplayChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            ListTile(
              key: equalizerKey,
              enabled: eqSupported,
              title: Text(
                'Equalizer',
                style: TextStyle(
                  fontSize: 15,
                  color: eqSupported
                      ? AppTheme.textPrimaryOf(context)
                      : AppTheme.textMutedOf(context),
                ),
              ),
              subtitle: Text(
                eqSupported
                    ? equalizerPreset
                    : '$equalizerPreset · Not supported on this platform',
                style: TextStyle(
                  fontSize: 13,
                  color: eqSupported
                      ? AppTheme.primaryOf(context)
                      : AppTheme.textMutedOf(context),
                ),
              ),
              trailing: eqSupported
                  ? Switch(
                      value: equalizerEnabled,
                      onChanged: onEqualizerEnabledChanged,
                      activeTrackColor: AppTheme.primaryOf(context),
                    )
                  : Icon(
                      Icons.lock_outline_rounded,
                      color: AppTheme.textMutedOf(context),
                    ),
            ),
            if (eqSupported) ...[
              Divider(height: 1, color: AppTheme.borderOf(context)),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 14),
                child: EqualizerGraphCard(
                  presetName: equalizerPreset,
                  bands: equalizerBands,
                  enabled: equalizerEnabled,
                  supported: eqSupported,
                  onPresetSelected: onPresetSelected,
                  onBandChanged: onEqualizerBandChanged,
                  onBandChangeEnd: onEqualizerBandChangeEnd,
                  onReset: onResetEqualizer,
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// Data-saving and offline storage content without an outer Scaffold or AppBar.
class _DataSavingPane extends StatelessWidget {
  const _DataSavingPane({
    required this.dataSaverMode,
    required this.downloadOnMobile,
    required this.cacheSizeBytes,
    required this.downloadSizeBytes,
    required this.totalDiskBytes,
    required this.freeDiskBytes,
    required this.cacheLimitMb,
    required this.clearingCache,
    required this.onDataSaverChanged,
    required this.onTapDownloadNetwork,
    required this.onCacheLimitChanged,
    required this.onCacheLimitChangeEnd,
    required this.onClearCache,
    this.dataSaverKey,
    this.downloadNetworkKey,
    this.storageCacheKey,
  });

  final bool dataSaverMode;
  final bool downloadOnMobile;
  final int cacheSizeBytes;
  final int downloadSizeBytes;

  /// -1 when the platform cannot report disk size.
  final int totalDiskBytes;
  final int freeDiskBytes;
  final int cacheLimitMb;
  final bool clearingCache;
  final Key? dataSaverKey;
  final Key? downloadNetworkKey;
  final Key? storageCacheKey;
  final ValueChanged<bool> onDataSaverChanged;
  final VoidCallback onTapDownloadNetwork;
  final ValueChanged<int> onCacheLimitChanged;
  final ValueChanged<int> onCacheLimitChangeEnd;
  final VoidCallback onClearCache;

  @override
  Widget build(BuildContext context) {
    final cellularSupported = AudioCapabilities.supportsCellularDataPolicy;

    final downloads = downloadSizeBytes > 0 ? downloadSizeBytes : 0;
    final cache = cacheSizeBytes > 0 ? cacheSizeBytes : 0;
    final hasDisk = totalDiskBytes > 0 && freeDiskBytes >= 0;
    final total = hasDisk ? totalDiskBytes : downloads + cache;
    final free = hasDisk ? freeDiskBytes.clamp(0, total) : 0;
    final other = hasDisk
        ? (total - free - downloads - cache).clamp(0, total)
        : 0;
    final segments = <({Color color, int bytes})>[
      if (other > 0) (color: Colors.blueAccent, bytes: other),
      if (downloads > 0)
        (
          color: AppTheme.isDark(context)
              ? AppTheme.accentGreen
              : AppTheme.lightAccentGreen,
          bytes: downloads,
        ),
      if (cache > 0) (color: AppTheme.textMutedOf(context), bytes: cache),
      if (free > 0) (color: AppTheme.borderOf(context), bytes: free),
    ];
    Widget title(String text) => Text(
      text,
      style: TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.w600,
        color: AppTheme.textPrimaryOf(context),
      ),
    );
    final sliderIndex = _nearestCacheLimitStep(cacheLimitMb);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SettingsSectionHeader(
          icon: Icons.data_saver_on_rounded,
          title: 'Data Saver',
        ),
        _SettingsCard(
          children: [
            KeyedSubtree(
              key: dataSaverKey,
              child: _SettingsSwitchTile(
                title: 'Data Saver Mode',
                subtitle: cellularSupported
                    ? 'Caps new streams and downloads at ~96 kbps; playback caching follows the song currently playing.'
                    : 'Caps new streams where the source supports it; playback caching follows the song currently playing.',
                value: dataSaverMode,
                onChanged: onDataSaverChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: downloadNetworkKey,
              child: _SettingsPickerTile(
                title: 'Download network',
                subtitle: !cellularSupported
                    ? 'Only applies where a cellular connection can be detected'
                    : downloadOnMobile
                    ? 'Network and data · Wi-Fi, ethernet, and cellular'
                    : 'Network only · Wi-Fi and ethernet',
                enabled: cellularSupported,
                onTap: onTapDownloadNetwork,
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
        const _SettingsSectionHeader(
          icon: Icons.storage_rounded,
          title: 'Storage & Cache',
        ),
        _SettingsCard(
          children: [
            Padding(
              key: storageCacheKey,
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  title('Storage breakdown'),
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: segments.isEmpty
                        ? Container(
                            height: 8,
                            color: AppTheme.borderOf(context),
                          )
                        : Row(
                            children: [
                              for (final segment in segments)
                                Expanded(
                                  flex: segment.bytes,
                                  child: Container(
                                    height: 8,
                                    color: segment.color,
                                  ),
                                ),
                            ],
                          ),
                  ),
                  const SizedBox(height: 8),
                  if (other > 0)
                    _StorageBreakdownRow(
                      color: Colors.blueAccent,
                      label: 'Other apps',
                      value: _formatCacheSize(other),
                    ),
                  _StorageBreakdownRow(
                    color: AppTheme.isDark(context)
                        ? AppTheme.accentGreen
                        : AppTheme.lightAccentGreen,
                    label: 'Downloads',
                    value: _formatCacheSize(downloadSizeBytes),
                  ),
                  _StorageBreakdownRow(
                    color: AppTheme.textMutedOf(context),
                    label: 'Cache',
                    value: _formatCacheSize(cacheSizeBytes),
                  ),
                  if (free > 0)
                    _StorageBreakdownRow(
                      color: AppTheme.borderOf(context),
                      label: 'Free',
                      value: _formatCacheSize(free),
                    ),
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      Expanded(child: title('Cache limit')),
                      Text(
                        _formatCacheSize(cacheLimitMb * 1024 * 1024),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: AppTheme.textPrimaryOf(context),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Manage how much space Music uses for cached content.',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textMutedOf(context),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Recommended: '
                    '${_formatCacheSize(_cacheLimitRecommendedMb * 1024 * 1024)}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.isDark(context)
                          ? AppTheme.accentGreen
                          : AppTheme.lightAccentGreen,
                    ),
                  ),
                  Row(
                    children: [
                      Text(
                        '100 MB',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppTheme.textMutedOf(context),
                        ),
                      ),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            activeTrackColor: AppTheme.primaryOf(context),
                            inactiveTrackColor: AppTheme.borderOf(context),
                            thumbColor: AppTheme.primaryOf(context),
                            overlayColor: AppTheme.primaryOf(
                              context,
                            ).withValues(alpha: 0.2),
                          ),
                          child: Slider(
                            value: sliderIndex.toDouble(),
                            min: 0,
                            max: (_cacheLimitStepsMb.length - 1).toDouble(),
                            divisions: _cacheLimitStepsMb.length - 1,
                            onChanged: (value) => onCacheLimitChanged(
                              _cacheLimitStepsMb[value.round()],
                            ),
                            onChangeEnd: (value) => onCacheLimitChangeEnd(
                              _cacheLimitStepsMb[value.round()],
                            ),
                          ),
                        ),
                      ),
                      Text(
                        '50 GB',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppTheme.textMutedOf(context),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(child: title('Clear cache')),
                      const SizedBox(width: 12),
                      OutlinedButton(
                        onPressed: cacheSizeBytes > 0 && !clearingCache
                            ? onClearCache
                            : null,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppTheme.textPrimaryOf(context),
                          side: BorderSide(color: AppTheme.borderOf(context)),
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 10,
                          ),
                        ),
                        child: clearingCache
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: AppTheme.textMutedOf(context),
                                ),
                              )
                            : const Text(
                                'Clear',
                                style: TextStyle(fontWeight: FontWeight.bold),
                              ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    "Free up space by clearing your data. (Your downloads won't be removed.)",
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textMutedOf(context),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Apps and devices settings content without an outer Scaffold or AppBar.
class _AppsAndDevicesPane extends StatelessWidget {
  const _AppsAndDevicesPane({
    required this.spotifyConnectControl,
    required this.localDeviceVisibility,
    required this.localMusicEnabled,
    required this.onSpotifyConnectControlChanged,
    required this.onLocalDeviceVisibilityChanged,
    required this.onLocalMusicChanged,
    required this.onRevokePairedPeer,
    this.spotifyConnectControlKey,
    this.localDeviceVisibilityKey,
    this.localMusicKey,
  });

  final bool spotifyConnectControl;
  final bool localDeviceVisibility;
  final bool localMusicEnabled;
  final ValueChanged<bool> onSpotifyConnectControlChanged;
  final ValueChanged<bool> onLocalDeviceVisibilityChanged;
  final ValueChanged<bool> onLocalMusicChanged;
  final ValueChanged<PairedPeer> onRevokePairedPeer;
  final Key? spotifyConnectControlKey;
  final Key? localDeviceVisibilityKey;
  final Key? localMusicKey;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SettingsSectionHeader(
          icon: Icons.devices_rounded,
          title: 'Device management',
        ),
        _SettingsCard(
          children: [
            KeyedSubtree(
              key: spotifyConnectControlKey,
              child: _SettingsSwitchTile(
                title: 'Spotify Connect control',
                subtitle:
                    'Lets nearby devices on your local Wi-Fi or ethernet control playback here, and lets this device control them.',
                value: spotifyConnectControl,
                onChanged: onSpotifyConnectControlChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: localDeviceVisibilityKey,
              child: _SettingsSwitchTile(
                title: 'Local device visibility',
                subtitle:
                    'Advertises this device on your local Wi-Fi or ethernet so nearby devices can find it.',
                value: localDeviceVisibility,
                onChanged: onLocalDeviceVisibilityChanged,
              ),
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            KeyedSubtree(
              key: localMusicKey,
              child: _SettingsSwitchTile(
                title: 'Local audio files',
                subtitle:
                    'Lets you add tracks from this device to Your Library.',
                value: localMusicEnabled,
                onChanged: onLocalMusicChanged,
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        const _SettingsSectionHeader(
          icon: Icons.link_rounded,
          title: 'Paired devices',
        ),
        _SettingsCard(
          children: [
            ValueListenableBuilder<List<PairedPeer>>(
              valueListenable: DeviceConnectService.instance.pairedPeers,
              builder: (context, peers, _) {
                if (peers.isEmpty) {
                  return ListTile(
                    title: Text(
                      'No paired devices',
                      style: TextStyle(
                        fontSize: 15,
                        color: AppTheme.textPrimaryOf(context),
                      ),
                    ),
                    subtitle: Text(
                      'Devices you approve can control playback on this device.',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textMutedOf(context),
                      ),
                    ),
                  );
                }
                return Column(
                  children: [
                    for (var i = 0; i < peers.length; i++) ...[
                      if (i > 0)
                        Divider(height: 1, color: AppTheme.borderOf(context)),
                      ListTile(
                        title: Text(
                          peers[i].deviceName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            color: AppTheme.textPrimaryOf(context),
                          ),
                        ),
                        subtitle: Text(
                          'Can control playback on this device',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppTheme.textMutedOf(context),
                          ),
                        ),
                        trailing: TextButton(
                          key: Key('revoke-pairing-${peers[i].deviceId}'),
                          onPressed: () => onRevokePairedPeer(peers[i]),
                          child: const Text('Remove'),
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ],
        ),
      ],
    );
  }
}

/// Media quality settings content without an outer Scaffold or AppBar.
class _MediaQualityPane extends StatelessWidget {
  const _MediaQualityPane({
    required this.streamingQuality,
    required this.downloadQuality,
    required this.dataSaverMode,
    required this.onTapStreamingQuality,
    required this.onTapDownloadQuality,
    this.streamingQualityKey,
    this.downloadQualityKey,
  });

  final String streamingQuality;
  final String downloadQuality;
  final bool dataSaverMode;
  final Key? streamingQualityKey;
  final Key? downloadQualityKey;
  final VoidCallback onTapStreamingQuality;
  final VoidCallback onTapDownloadQuality;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SettingsSectionHeader(
          icon: Icons.equalizer_rounded,
          title: 'Media Quality',
        ),
        _SettingsCard(
          children: [
            ListTile(
              key: streamingQualityKey,
              title: Text(
                'Wi-Fi streaming quality',
                style: TextStyle(
                  fontSize: 15,
                  color: AppTheme.textPrimaryOf(context),
                ),
              ),
              subtitle: Text(
                dataSaverMode
                    ? '$streamingQuality · Data Saver caps at 96 kbps'
                    : streamingQuality,
                style: TextStyle(
                  fontSize: 13,
                  color: AppTheme.textSecondaryOf(context),
                ),
              ),
              trailing: Icon(
                Icons.chevron_right_rounded,
                color: AppTheme.textSecondaryOf(context),
              ),
              onTap: onTapStreamingQuality,
            ),
            Divider(height: 1, color: AppTheme.borderOf(context)),
            ListTile(
              key: downloadQualityKey,
              title: Text(
                'Audio download quality',
                style: TextStyle(
                  fontSize: 15,
                  color: AppTheme.textPrimaryOf(context),
                ),
              ),
              subtitle: Text(
                dataSaverMode
                    ? '$downloadQuality · Data Saver caps at 96 kbps'
                    : downloadQuality,
                style: TextStyle(
                  fontSize: 13,
                  color: AppTheme.textSecondaryOf(context),
                ),
              ),
              trailing: Icon(
                Icons.chevron_right_rounded,
                color: AppTheme.textSecondaryOf(context),
              ),
              onTap: onTapDownloadQuality,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            'Actual bitrate depends on the source. YouTube streams typically top out around 160 kbps.',
            style: TextStyle(
              fontSize: 11,
              color: AppTheme.textMutedOf(context),
            ),
          ),
        ),
      ],
    );
  }
}

class _SettingsThemeTile extends StatelessWidget {
  const _SettingsThemeTile({
    required this.themeModeSetting,
    required this.onTap,
  });

  final String themeModeSetting;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final String themeLabel;
    final IconData themeIcon;
    switch (themeModeSetting) {
      case 'light':
        themeLabel = 'Light mode';
        themeIcon = Icons.light_mode_outlined;
        break;
      case 'system':
        themeLabel = 'Auto (System)';
        themeIcon = Icons.brightness_auto_outlined;
        break;
      case 'dark':
      default:
        themeLabel = 'Dark mode';
        themeIcon = Icons.dark_mode_outlined;
        break;
    }

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Icon(
        themeIcon,
        color: AppTheme.textPrimaryOf(context),
        size: 22,
      ),
      title: Text(
        'Theme',
        style: TextStyle(
          color: AppTheme.textPrimaryOf(context),
          fontWeight: FontWeight.w600,
          fontSize: 15,
        ),
      ),
      subtitle: Text(
        themeLabel,
        style: TextStyle(
          color: AppTheme.textSecondaryOf(context),
          fontSize: 13,
        ),
      ),
      trailing: Icon(
        Icons.chevron_right_rounded,
        color: AppTheme.textMutedOf(context),
      ),
      onTap: onTap,
    );
  }
}

class _SettingsSectionHeader extends StatelessWidget {
  const _SettingsSectionHeader({required this.icon, required this.title});

  final IconData icon;
  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 10),
      child: Row(
        children: [
          Icon(icon, size: 18, color: AppTheme.primaryOf(context)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.bold,
                color: AppTheme.textPrimaryOf(context),
                letterSpacing: 0.3,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppTheme.surfaceOf(context),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: AppTheme.borderOf(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class _SettingsSwitchTile extends StatelessWidget {
  const _SettingsSwitchTile({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return SwitchListTile.adaptive(
      title: Text(
        title,
        style: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w500,
          color: enabled
              ? AppTheme.textPrimaryOf(context)
              : AppTheme.textMutedOf(context),
        ),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(fontSize: 12, color: AppTheme.textMutedOf(context)),
      ),
      value: value,
      activeTrackColor: AppTheme.primaryOf(context).withValues(alpha: 0.5),
      activeThumbColor: AppTheme.primaryOf(context),
      onChanged: enabled ? onChanged : null,
    );
  }
}

class _SettingsPickerTile extends StatelessWidget {
  const _SettingsPickerTile({
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.enabled = true,
  });

  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      enabled: enabled,
      onTap: enabled ? onTap : null,
      title: Text(
        title,
        style: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w500,
          color: enabled
              ? AppTheme.textPrimaryOf(context)
              : AppTheme.textMutedOf(context),
        ),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(fontSize: 12, color: AppTheme.textMutedOf(context)),
      ),
      trailing: Icon(
        Icons.chevron_right_rounded,
        color: enabled
            ? AppTheme.textSecondaryOf(context)
            : AppTheme.textMutedOf(context),
      ),
    );
  }
}

class _StorageBreakdownRow extends StatelessWidget {
  const _StorageBreakdownRow({
    required this.color,
    required this.label,
    required this.value,
  });

  final Color color;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                color: AppTheme.textPrimaryOf(context),
              ),
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              color: AppTheme.textPrimaryOf(context),
            ),
          ),
        ],
      ),
    );
  }
}
