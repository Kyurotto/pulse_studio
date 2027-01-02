import 'dart:async';

import 'package:material_ui/material_ui.dart';
import '../theme/app_theme.dart';
import '../controllers/music_player_controller.dart';
import '../data/local_database.dart';
import '../models/song_model.dart';
import '../services/cached_artwork_image.dart';

/// How the library list (playlists, albums or artists) is ordered.
enum _LibrarySortMode { recents, recentlyAdded, alphabetical, creator }

/// How the library list is laid out.
enum _LibraryViewMode { list, compact, grid, largeGrid }

/// Desktop left sidebar modeled after the Spotify Web / Desktop Player layout.
/// Displays "Your Library" with quick "+ Create" action, category filter pills
/// ([Playlists], [Albums], [Artists]), and inline search & sort.
/// Per user request, music artist, album, and playlist items are not rendered yet.
class DesktopLibrarySidebar extends StatefulWidget {
  final MusicPlayerController controller;
  final ValueChanged<String>? onPlaylistSelected;
  final ValueChanged<String>? onArtistSelected;
  final ValueChanged<String>? onAlbumSelected;
  final VoidCallback? onCreatePlaylist;
  final VoidCallback? onImportSpotify;
  final VoidCallback? onLibraryTap;
  final String? selectedPlaylistId;
  final double width;
  final bool guestMode;

  /// When true the sidebar renders as a narrow rail of covers, matching the
  /// Spotify-style "Collapse Your Library" state.
  final bool collapsed;
  final ValueChanged<bool>? onCollapsedChanged;

  const DesktopLibrarySidebar({
    super.key,
    required this.controller,
    this.onPlaylistSelected,
    this.onArtistSelected,
    this.onAlbumSelected,
    this.onCreatePlaylist,
    this.onImportSpotify,
    this.onLibraryTap,
    this.selectedPlaylistId,
    this.width = 280,
    this.guestMode = false,
    this.collapsed = false,
    this.onCollapsedChanged,
  });

  static const double collapsedWidth = 72;

  @override
  State<DesktopLibrarySidebar> createState() => _DesktopLibrarySidebarState();
}

class _DesktopLibrarySidebarState extends State<DesktopLibrarySidebar> {
  static const String _sortSettingKey = 'library_sort_mode';
  static const String _viewSettingKey = 'library_view_mode';

  String? _selectedFilter; // null = All, 'Playlists', 'Albums', 'Artists'
  bool _isSearchOpen = false;
  final TextEditingController _searchController = TextEditingController();

  _LibrarySortMode _sortMode = _LibrarySortMode.recents;
  _LibraryViewMode _viewMode = _LibraryViewMode.list;

  @override
  void initState() {
    super.initState();
    _searchController.addListener(_onSearchChanged);
    _loadPreferences();
  }

  /// Restores the last chosen sort + layout so the list looks the same after
  /// a restart. Failures are silent — the defaults above remain in effect.
  Future<void> _loadPreferences() async {
    try {
      final sort = await LocalDatabase.instance.getSetting(_sortSettingKey);
      final view = await LocalDatabase.instance.getSetting(_viewSettingKey);
      if (!mounted) return;
      setState(() {
        _sortMode = _LibrarySortMode.values.firstWhere(
          (m) => m.name == sort,
          orElse: () => _LibrarySortMode.recents,
        );
        _viewMode = _LibraryViewMode.values.firstWhere(
          (m) => m.name == view,
          orElse: () => _LibraryViewMode.list,
        );
      });
    } catch (_) {
      // Keep defaults when settings can't be read.
    }
  }

  void _setSortMode(_LibrarySortMode mode) {
    if (_sortMode == mode) return;
    setState(() => _sortMode = mode);
    unawaited(LocalDatabase.instance.setSetting(_sortSettingKey, mode.name));
  }

  void _setViewMode(_LibraryViewMode mode) {
    if (_viewMode == mode) return;
    setState(() => _viewMode = mode);
    unawaited(LocalDatabase.instance.setSetting(_viewSettingKey, mode.name));
  }

  /// Applies the active sort to whatever list is currently visible.
  /// [secondary] is the "creator" key (artist / playlist owner / subtitle).
  List<T> _applySort<T>(
    List<T> items,
    String Function(T) primary, {
    String Function(T)? secondary,
  }) {
    final list = List<T>.from(items);
    switch (_sortMode) {
      case _LibrarySortMode.recents:
        break; // Natural / most-recent-first order from the controller.
      case _LibrarySortMode.recentlyAdded:
        return list.reversed.toList();
      case _LibrarySortMode.alphabetical:
        list.sort(
          (a, b) =>
              primary(a).toLowerCase().compareTo(primary(b).toLowerCase()),
        );
      case _LibrarySortMode.creator:
        String creatorOf(T item) {
          final value = secondary?.call(item).trim() ?? '';
          return value.isEmpty ? primary(item) : value;
        }

        list.sort((a, b) {
          final byCreator = creatorOf(
            a,
          ).toLowerCase().compareTo(creatorOf(b).toLowerCase());
          if (byCreator != 0) return byCreator;
          return primary(a).toLowerCase().compareTo(primary(b).toLowerCase());
        });
    }
    return list;
  }

  String get _sortLabel => switch (_sortMode) {
    _LibrarySortMode.recents => 'Recents',
    _LibrarySortMode.recentlyAdded => 'Recently added',
    _LibrarySortMode.alphabetical => 'Alphabetical',
    _LibrarySortMode.creator => 'Creator',
  };

  static String _sortModeLabel(_LibrarySortMode mode) => switch (mode) {
    _LibrarySortMode.recents => 'Recents',
    _LibrarySortMode.recentlyAdded => 'Recently added',
    _LibrarySortMode.alphabetical => 'Alphabetical',
    _LibrarySortMode.creator => 'Creator',
  };

  static String _viewModeLabel(_LibraryViewMode mode) => switch (mode) {
    _LibraryViewMode.list => 'List',
    _LibraryViewMode.compact => 'Compact list',
    _LibraryViewMode.grid => 'Grid',
    _LibraryViewMode.largeGrid => 'Large grid',
  };

  /// The "Recents ☰" trigger sits at the right of the search row. Clicking it
  /// opens the Sort by / View as popover.
  Widget _buildSortMenuButton(BuildContext context) {
    return MenuAnchor(
      alignmentOffset: const Offset(-168, 4),
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(
          AppTheme.cardSurfaceOf(context),
        ),
        elevation: const WidgetStatePropertyAll(10.0),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: AppTheme.borderOf(context)),
          ),
        ),
      ),
      menuChildren: [_buildSortMenuPanel(context)],
      builder: (context, controller, child) {
        return Tooltip(
          message: 'Sort & view',
          waitDuration: const Duration(milliseconds: 300),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () =>
                  controller.isOpen ? controller.close() : controller.open(),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _sortLabel,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: AppTheme.textMutedOf(context),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.sort_rounded,
                      size: 15,
                      color: AppTheme.textMutedOf(context),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildSortMenuPanel(BuildContext context) {
    return SizedBox(
      width: 232,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _menuSectionLabel(context, 'Sort by'),
            ..._LibrarySortMode.values.map(
              (mode) => _buildSortRow(context, mode),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Divider(height: 1, color: AppTheme.borderOf(context)),
            ),
            _menuSectionLabel(context, 'View as'),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 2, 10, 4),
              child: Row(
                children: [
                  _buildViewIcon(
                    context,
                    _LibraryViewMode.list,
                    Icons.view_list_rounded,
                  ),
                  _buildViewIcon(
                    context,
                    _LibraryViewMode.compact,
                    Icons.view_stream_rounded,
                  ),
                  _buildViewIcon(
                    context,
                    _LibraryViewMode.grid,
                    Icons.grid_view_rounded,
                  ),
                  _buildViewIcon(
                    context,
                    _LibraryViewMode.largeGrid,
                    Icons.view_module_rounded,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _menuSectionLabel(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: AppTheme.textMutedOf(context),
        ),
      ),
    );
  }

  Widget _buildSortRow(BuildContext context, _LibrarySortMode mode) {
    final selected = _sortMode == mode;
    return InkWell(
      onTap: () => _setSortMode(mode),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _sortModeLabel(mode),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected
                      ? AppTheme.primaryOf(context)
                      : AppTheme.textPrimaryOf(context),
                ),
              ),
            ),
            if (selected)
              Icon(
                Icons.check_rounded,
                size: 18,
                color: AppTheme.primaryOf(context),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildViewIcon(
    BuildContext context,
    _LibraryViewMode mode,
    IconData icon,
  ) {
    final selected = _viewMode == mode;
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: selected
              ? AppTheme.primaryOf(context).withValues(alpha: 0.16)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => _setViewMode(mode),
            child: Tooltip(
              message: _viewModeLabel(mode),
              waitDuration: const Duration(milliseconds: 400),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 9),
                child: Icon(
                  icon,
                  size: 20,
                  color: selected
                      ? AppTheme.primaryOf(context)
                      : AppTheme.textSecondaryOf(context),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _onSearchChanged() {
    setState(() {});
  }

  @override
  void didUpdateWidget(covariant DesktopLibrarySidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedPlaylistId != null &&
        widget.selectedPlaylistId != oldWidget.selectedPlaylistId &&
        _selectedFilter != null &&
        _selectedFilter != 'Playlists') {
      _selectedFilter = null;
    }
  }

  @override
  void dispose() {
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onFilterTap(String filter) {
    setState(() {
      if (_selectedFilter == filter) {
        _selectedFilter = null; // Toggle off
      } else {
        _selectedFilter = filter;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        if (widget.collapsed) {
          return _buildCollapsedRail(context);
        }
        return Container(
          width: widget.width,
          decoration: BoxDecoration(
            color: AppTheme.panelSurfaceOf(context),
            border: Border(
              right: BorderSide(color: AppTheme.borderOf(context), width: 1),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Top Library Header Row ("Your Library" and "+ Create")
              _buildHeader(context),

              // Category filter pills ([Playlists], [Albums], [Artists])
              _buildFilterChips(context),

              // Search & Sort bar (Search icon, "Recents ☰")
              _buildSearchAndSortRow(context),

              const SizedBox(height: 4),

              // Items area below the search bar
              Expanded(child: _buildItemsList(context)),
            ],
          ),
        );
      },
    );
  }

  Widget _buildItemsList(BuildContext context) {
    if (widget.guestMode) {
      return const SizedBox.shrink();
    }
    final query = _searchController.text.trim().toLowerCase();

    if (_selectedFilter == 'Artists') {
      return _buildArtistsList(context, query);
    } else if (_selectedFilter == 'Albums') {
      return _buildAlbumsList(context, query);
    } else {
      return _buildPlaylistsList(context, query);
    }
  }

  Widget _buildPlaylistsList(BuildContext context, String query) {
    var playlists = widget.controller.libraryPlaylists;
    if (query.isNotEmpty) {
      playlists = playlists.where((p) {
        return p.title.toLowerCase().contains(query) ||
            p.subtitle.toLowerCase().contains(query);
      }).toList();
    }
    playlists = _applySort<MusicPlaylist>(
      playlists,
      (p) => p.title,
      secondary: (p) => p.subtitle,
    );

    if (playlists.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 32),
          child: Text(
            query.isNotEmpty
                ? 'No playlists match "$query"'
                : 'No playlists yet',
            style: TextStyle(
              fontSize: 12.5,
              color: AppTheme.textMutedOf(context),
            ),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    if (_isGridMode) {
      return _buildCoverGrid<MusicPlaylist>(
        context,
        items: playlists,
        label: (p) => p.title,
        subtitle: (p) => p.subtitle,
        isCircle: false,
        cover: (p) => p.imageUrl.isNotEmpty
            ? Image(
                image: CachedArtworkImage(p.imageUrl, slot: 'playlist:${p.id}'),
                fit: BoxFit.cover,
                errorBuilder: (ctx, err, stack) =>
                    _buildPlaylistArtFallback(context, p),
              )
            : _buildPlaylistArtFallback(context, p),
        onTap: (p) => widget.onPlaylistSelected?.call(p.id),
        isSelected: (p) => p.id == widget.selectedPlaylistId,
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      itemCount: playlists.length,
      itemBuilder: (context, index) {
        final playlist = playlists[index];
        return _buildPlaylistTile(
          context,
          playlist,
          compact: _viewMode == _LibraryViewMode.compact,
        );
      },
    );
  }

  Widget _buildPlaylistTile(
    BuildContext context,
    MusicPlaylist playlist, {
    bool compact = false,
  }) {
    final isSelected = playlist.id == widget.selectedPlaylistId;
    final cleanSubtitle = playlist.subtitle.isNotEmpty
        ? playlist.subtitle
        : (playlist.songIds.isNotEmpty
              ? '${playlist.songIds.length} ${playlist.songIds.length == 1 ? 'song' : 'songs'}'
              : 'Playlist');

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => widget.onPlaylistSelected?.call(playlist.id),
        hoverColor: AppTheme.primaryOf(context).withValues(alpha: 0.08),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: 8,
            vertical: compact ? 3 : 6,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: isSelected
                ? AppTheme.primaryOf(context).withValues(alpha: 0.12)
                : Colors.transparent,
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  width: compact ? 32 : 44,
                  height: compact ? 32 : 44,
                  child: playlist.imageUrl.isNotEmpty
                      ? Image(
                          image: CachedArtworkImage(
                            playlist.imageUrl,
                            slot: 'playlist:${playlist.id}',
                          ),
                          fit: BoxFit.cover,
                          errorBuilder: (ctx, err, stack) =>
                              _buildPlaylistArtFallback(context, playlist),
                        )
                      : _buildPlaylistArtFallback(context, playlist),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      playlist.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: isSelected
                            ? FontWeight.bold
                            : FontWeight.w600,
                        color: isSelected
                            ? AppTheme.primaryOf(context)
                            : AppTheme.textPrimaryOf(context),
                      ),
                    ),
                    if (!compact) ...[
                      const SizedBox(height: 2),
                      Text(
                        'Playlist • $cleanSubtitle',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppTheme.textMutedOf(context),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (isSelected)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppTheme.primaryOf(context),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPlaylistArtFallback(
    BuildContext context,
    MusicPlaylist playlist,
  ) {
    final colors = playlist.gradient.isNotEmpty
        ? playlist.gradient
        : [AppTheme.primaryOf(context), AppTheme.secondaryOf(context)];
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
        ),
      ),
      child: const Center(
        child: Icon(Icons.music_note_rounded, size: 20, color: Colors.white),
      ),
    );
  }

  Widget _buildArtistsList(BuildContext context, String query) {
    var artists = widget.controller.allSongs
        .map((s) => s.artist)
        .where((a) => a.trim().isNotEmpty)
        .toSet()
        .toList();

    if (query.isNotEmpty) {
      artists = artists.where((a) => a.toLowerCase().contains(query)).toList();
    }
    artists = _applySort<String>(artists, (a) => a, secondary: (a) => a);

    if (artists.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 32),
          child: Text(
            query.isNotEmpty
                ? 'No artists match "$query"'
                : 'No artists in library',
            style: TextStyle(
              fontSize: 12.5,
              color: AppTheme.textMutedOf(context),
            ),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    if (_isGridMode) {
      return _buildCoverGrid<String>(
        context,
        items: artists,
        label: (a) => a,
        subtitle: (_) => 'Artist',
        isCircle: true,
        cover: (a) => _artistCover(context, a),
        onTap: (a) => widget.onArtistSelected?.call(a),
      );
    }

    final compact = _viewMode == _LibraryViewMode.compact;
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      itemCount: artists.length,
      itemBuilder: (context, index) {
        final artist = artists[index];
        return Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => widget.onArtistSelected?.call(artist),
            hoverColor: AppTheme.primaryOf(context).withValues(alpha: 0.08),
            child: Container(
              padding: EdgeInsets.symmetric(
                horizontal: 8,
                vertical: compact ? 3 : 6,
              ),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: compact ? 16 : 22,
                    backgroundColor: AppTheme.cardSurfaceOf(context),
                    child: Text(
                      artist.isNotEmpty ? artist[0].toUpperCase() : '?',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: AppTheme.primaryOf(context),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.textPrimaryOf(context),
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Artist',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppTheme.textMutedOf(context),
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
      },
    );
  }

  Widget _buildAlbumsList(BuildContext context, String query) {
    var albums = widget.controller.allSongs
        .map((s) => s.album)
        .where((a) => a.trim().isNotEmpty)
        .toSet()
        .toList();

    if (query.isNotEmpty) {
      albums = albums.where((a) => a.toLowerCase().contains(query)).toList();
    }
    albums = _applySort<String>(
      albums,
      (a) => a,
      secondary: (a) => _albumArtist(a),
    );

    if (albums.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 32),
          child: Text(
            query.isNotEmpty
                ? 'No albums match "$query"'
                : 'No albums in library',
            style: TextStyle(
              fontSize: 12.5,
              color: AppTheme.textMutedOf(context),
            ),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    if (_isGridMode) {
      return _buildCoverGrid<String>(
        context,
        items: albums,
        label: (a) => a,
        subtitle: (a) => _albumArtist(a),
        isCircle: false,
        cover: (a) => _albumCover(context, a),
        onTap: (a) => widget.onAlbumSelected?.call(a),
      );
    }

    final compact = _viewMode == _LibraryViewMode.compact;
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      itemCount: albums.length,
      itemBuilder: (context, index) {
        final album = albums[index];
        final size = compact ? 32.0 : 44.0;
        return Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => widget.onAlbumSelected?.call(album),
            hoverColor: AppTheme.primaryOf(context).withValues(alpha: 0.08),
            child: Container(
              padding: EdgeInsets.symmetric(
                horizontal: 8,
                vertical: compact ? 3 : 6,
              ),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox(
                      width: size,
                      height: size,
                      child: _albumCover(context, album),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          album,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.textPrimaryOf(context),
                          ),
                        ),
                        if (!compact) ...[
                          const SizedBox(height: 2),
                          Text(
                            'Album',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: AppTheme.textMutedOf(context),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  bool get _isGridMode =>
      _viewMode == _LibraryViewMode.grid ||
      _viewMode == _LibraryViewMode.largeGrid;

  String _albumArtist(String album) {
    for (final song in widget.controller.allSongs) {
      if (song.album == album && song.artist.trim().isNotEmpty) {
        return song.artist;
      }
    }
    return '';
  }

  String _albumImageUrl(String album) {
    for (final song in widget.controller.allSongs) {
      if (song.album == album && song.imageUrl.trim().isNotEmpty) {
        return song.imageUrl.trim();
      }
    }
    return '';
  }

  String _artistImageUrl(String artist) {
    for (final song in widget.controller.allSongs) {
      if (song.artist == artist && song.imageUrl.trim().isNotEmpty) {
        return song.imageUrl.trim();
      }
    }
    return '';
  }

  Widget _albumCover(BuildContext context, String album) {
    final url = _albumImageUrl(album);
    if (url.isEmpty) {
      return Container(
        color: AppTheme.cardSurfaceOf(context),
        child: Icon(
          Icons.album_rounded,
          size: 22,
          color: AppTheme.textMutedOf(context),
        ),
      );
    }
    return Image(
      image: CachedArtworkImage(url),
      fit: BoxFit.cover,
      errorBuilder: (ctx, err, stack) => Container(
        color: AppTheme.cardSurfaceOf(context),
        child: Icon(
          Icons.album_rounded,
          size: 22,
          color: AppTheme.textMutedOf(context),
        ),
      ),
    );
  }

  Widget _artistCover(BuildContext context, String artist) {
    final url = _artistImageUrl(artist);
    if (url.isEmpty) {
      return Container(
        color: AppTheme.cardSurfaceOf(context),
        alignment: Alignment.center,
        child: Text(
          artist.isNotEmpty ? artist[0].toUpperCase() : '?',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.bold,
            color: AppTheme.primaryOf(context),
          ),
        ),
      );
    }
    return Image(
      image: CachedArtworkImage(url),
      fit: BoxFit.cover,
      errorBuilder: (ctx, err, stack) => Container(
        color: AppTheme.cardSurfaceOf(context),
        alignment: Alignment.center,
        child: Text(
          artist.isNotEmpty ? artist[0].toUpperCase() : '?',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.bold,
            color: AppTheme.primaryOf(context),
          ),
        ),
      ),
    );
  }

  /// Shared cover-grid renderer used by the "grid" and "large grid" view modes.
  Widget _buildCoverGrid<T>(
    BuildContext context, {
    required List<T> items,
    required String Function(T) label,
    required String Function(T) subtitle,
    required Widget Function(T) cover,
    required ValueChanged<T> onTap,
    bool isCircle = false,
    bool Function(T)? isSelected,
  }) {
    final columns = _viewMode == _LibraryViewMode.largeGrid ? 1 : 2;
    const horizontalPadding = 10.0;
    const crossAxisSpacing = 10.0;
    // The tile is a square cover followed by a fixed-height text block. Sizing
    // the cell from the real available width (instead of a hardcoded ratio)
    // keeps the two text lines from overflowing at any sidebar width.
    const textBlockHeight = 44.0; // 6 gap + label + subtitle + slack
    return LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth = (constraints.maxWidth - horizontalPadding * 2)
            .clamp(1.0, double.infinity);
        final cellWidth =
            (availableWidth - crossAxisSpacing * (columns - 1)) / columns;
        final cellHeight = cellWidth + textBlockHeight;
        return GridView.builder(
          padding: const EdgeInsets.fromLTRB(
            horizontalPadding,
            4,
            horizontalPadding,
            14,
          ),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: 10,
            crossAxisSpacing: crossAxisSpacing,
            childAspectRatio: cellWidth / cellHeight,
          ),
          itemCount: items.length,
          itemBuilder: (context, index) {
            final item = items[index];
            final selected = isSelected?.call(item) ?? false;
            return Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => onTap(item),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AspectRatio(
                      aspectRatio: 1,
                      child: Container(
                        decoration: BoxDecoration(
                          shape: isCircle
                              ? BoxShape.circle
                              : BoxShape.rectangle,
                          borderRadius: isCircle
                              ? null
                              : BorderRadius.circular(8),
                          border: selected
                              ? Border.all(
                                  color: AppTheme.primaryOf(context),
                                  width: 2,
                                )
                              : null,
                        ),
                        child: ClipRRect(
                          borderRadius: isCircle
                              ? BorderRadius.circular(999)
                              : BorderRadius.circular(8),
                          child: cover(item),
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      label(item),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: selected
                            ? AppTheme.primaryOf(context)
                            : AppTheme.textPrimaryOf(context),
                      ),
                    ),
                    Text(
                      subtitle(item),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: AppTheme.textMutedOf(context),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildHeader(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 16, 12, 10),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Tooltip(
              message: 'Collapse Your Library',
              waitDuration: const Duration(milliseconds: 300),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () {
                    widget.onLibraryTap?.call();
                    widget.onCollapsedChanged?.call(true);
                  },
                  hoverColor: AppTheme.primaryOf(
                    context,
                  ).withValues(alpha: 0.08),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 2,
                      vertical: 4,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.library_music_rounded,
                          size: 20,
                          color: AppTheme.textSecondaryOf(context),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Your Library',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              letterSpacing: -0.3,
                              color: AppTheme.textPrimaryOf(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          // Action Buttons: Import & Create
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // "Import" Icon Button (Spotify link + export ZIP)
              Tooltip(
                message: 'Import Spotify link or export ZIP',
                waitDuration: const Duration(milliseconds: 300),
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: () {
                      setState(() {
                        _selectedFilter = null;
                        _searchController.clear();
                      });
                      widget.onImportSpotify?.call();
                    },
                    hoverColor: AppTheme.primaryOf(
                      context,
                    ).withValues(alpha: 0.12),
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: AppTheme.cardSurfaceOf(context),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: AppTheme.borderOf(context),
                          width: 1,
                        ),
                      ),
                      child: Icon(
                        Icons.download_rounded,
                        size: 15,
                        color: AppTheme.textPrimaryOf(context),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              // "+ Create" Button
              Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () {
                    setState(() {
                      _selectedFilter = null;
                      _searchController.clear();
                    });
                    widget.onCreatePlaylist?.call();
                  },
                  hoverColor: AppTheme.primaryOf(
                    context,
                  ).withValues(alpha: 0.12),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.cardSurfaceOf(context),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: AppTheme.borderOf(context),
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.add_rounded,
                          size: 15,
                          color: AppTheme.textPrimaryOf(context),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Create',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.textPrimaryOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildFilterChips(BuildContext context) {
    final filters = ['Playlists', 'Albums', 'Artists'];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: filters.map((filter) {
            final isSelected = _selectedFilter == filter;
            return Padding(
              padding: const EdgeInsets.only(right: 6.0),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () => _onFilterTap(filter),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: isSelected
                          ? (AppTheme.isDark(context)
                                ? Colors.white
                                : AppTheme.primaryOf(context))
                          : AppTheme.cardSurfaceOf(context),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: isSelected
                            ? Colors.transparent
                            : AppTheme.borderOf(context),
                        width: 1,
                      ),
                    ),
                    child: Text(
                      filter,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: isSelected
                            ? FontWeight.bold
                            : FontWeight.w500,
                        color: isSelected
                            ? (AppTheme.isDark(context)
                                  ? Colors.black
                                  : Colors.white)
                            : AppTheme.textSecondaryOf(context),
                      ),
                    ),
                  ),
                ),
              ),
            );
          }).toList(),
        ),
      ),
    );
  }

  Widget _buildSearchAndSortRow(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // Search Icon or search input
          if (_isSearchOpen)
            Expanded(
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: AppTheme.cardSurfaceOf(context),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppTheme.borderOf(context)),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.search_rounded,
                      size: 16,
                      color: AppTheme.textMutedOf(context),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: TextField(
                        controller: _searchController,
                        autofocus: true,
                        style: TextStyle(
                          fontSize: 12,
                          color: AppTheme.textPrimaryOf(context),
                        ),
                        decoration: InputDecoration(
                          hintText: 'Search in library...',
                          hintStyle: TextStyle(
                            fontSize: 12,
                            color: AppTheme.textMutedOf(context),
                          ),
                          border: InputBorder.none,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: Icon(
                        Icons.close_rounded,
                        size: 14,
                        color: AppTheme.textMutedOf(context),
                      ),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: () {
                        setState(() {
                          _isSearchOpen = false;
                          _searchController.clear();
                        });
                      },
                    ),
                  ],
                ),
              ),
            )
          else
            IconButton(
              tooltip: 'Search in Your Library',
              icon: Icon(
                Icons.search_rounded,
                size: 18,
                color: AppTheme.textMutedOf(context),
              ),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              onPressed: () {
                setState(() {
                  _isSearchOpen = true;
                });
              },
            ),

          if (!_isSearchOpen) _buildSortMenuButton(context),
        ],
      ),
    );
  }

  /// Narrow Spotify-style rail shown when the library is collapsed: the app
  /// mark, an expand control, the create button, then cover-only shortcuts for
  /// playlists, albums and artists.
  Widget _buildCollapsedRail(BuildContext context) {
    final entries = <Widget>[];

    if (!widget.guestMode) {
      for (final playlist in widget.controller.libraryPlaylists) {
        entries.add(
          _buildRailCover(
            context: context,
            tooltip: playlist.title,
            isSelected: playlist.id == widget.selectedPlaylistId,
            onTap: () => widget.onPlaylistSelected?.call(playlist.id),
            child: playlist.imageUrl.isNotEmpty
                ? Image(
                    image: CachedArtworkImage(
                      playlist.imageUrl,
                      slot: 'playlist:${playlist.id}',
                    ),
                    fit: BoxFit.cover,
                    errorBuilder: (ctx, err, stack) =>
                        _buildPlaylistArtFallback(context, playlist),
                  )
                : _buildPlaylistArtFallback(context, playlist),
          ),
        );
      }

      final seenAlbums = <String>{};
      for (final song in widget.controller.allSongs) {
        final album = song.album.trim();
        if (album.isEmpty || !seenAlbums.add(album)) continue;
        entries.add(
          _buildRailCover(
            context: context,
            tooltip: album,
            onTap: () => widget.onAlbumSelected?.call(album),
            child: _railImage(context, song.imageUrl, Icons.album_rounded),
          ),
        );
      }

      final seenArtists = <String>{};
      for (final song in widget.controller.allSongs) {
        final artist = song.artist.trim();
        if (artist.isEmpty || !seenArtists.add(artist)) continue;
        entries.add(
          _buildRailCover(
            context: context,
            tooltip: artist,
            isCircle: true,
            onTap: () => widget.onArtistSelected?.call(artist),
            child: _railImage(context, song.imageUrl, Icons.person_rounded),
          ),
        );
      }
    }

    return Container(
      width: DesktopLibrarySidebar.collapsedWidth,
      decoration: BoxDecoration(
        color: AppTheme.panelSurfaceOf(context),
        border: Border(
          right: BorderSide(color: AppTheme.borderOf(context), width: 1),
        ),
      ),
      child: Column(
        children: [
          const SizedBox(height: 12),
          IconButton(
            tooltip: 'Expand Your Library',
            icon: Icon(
              Icons.library_music_rounded,
              size: 20,
              color: AppTheme.textPrimaryOf(context),
            ),
            splashRadius: 18,
            onPressed: () => widget.onCollapsedChanged?.call(false),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: entries.isEmpty
                ? const SizedBox.shrink()
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: entries.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, index) =>
                        Center(child: entries[index]),
                  ),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Widget _railImage(BuildContext context, String imageUrl, IconData icon) {
    if (imageUrl.isEmpty) {
      return _buildRailArtFallback(context, icon);
    }
    return Image(
      image: CachedArtworkImage(imageUrl),
      fit: BoxFit.cover,
      errorBuilder: (ctx, err, stack) => _buildRailArtFallback(context, icon),
    );
  }

  Widget _buildRailArtFallback(BuildContext context, IconData icon) {
    return Container(
      color: AppTheme.cardSurfaceOf(context),
      child: Icon(icon, size: 20, color: AppTheme.textMutedOf(context)),
    );
  }

  Widget _buildRailCover({
    required BuildContext context,
    required String tooltip,
    required VoidCallback? onTap,
    required Widget child,
    bool isSelected = false,
    bool isCircle = false,
  }) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 300),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          customBorder: isCircle ? const CircleBorder() : null,
          borderRadius: isCircle ? null : BorderRadius.circular(8),
          onTap: onTap,
          child: Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              shape: isCircle ? BoxShape.circle : BoxShape.rectangle,
              borderRadius: isCircle ? null : BorderRadius.circular(8),
              border: isSelected
                  ? Border.all(color: AppTheme.primaryOf(context), width: 2)
                  : null,
            ),
            child: ClipRRect(
              borderRadius: isCircle
                  ? BorderRadius.circular(24)
                  : BorderRadius.circular(6),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}
