import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../models/song_model.dart';
import '../theme/app_theme.dart';
import 'horizontal_card_slider.dart';
import 'song_artwork_widget.dart';

class ProfileLibraryPlaylist {
  const ProfileLibraryPlaylist({
    required this.title,
    required this.imageUrl,
    required this.trackCount,
  });

  factory ProfileLibraryPlaylist.fromMusicPlaylist(MusicPlaylist playlist) {
    return ProfileLibraryPlaylist(
      title: playlist.title,
      imageUrl: playlist.imageUrl,
      trackCount: playlist.trackCount,
    );
  }

  final String title;
  final String imageUrl;
  final int trackCount;
}

class ProfileLibrarySection extends StatelessWidget {
  const ProfileLibrarySection({super.key, required this.playlists});

  final List<ProfileLibraryPlaylist> playlists;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Your Library',
                style: TextStyle(
                  color: AppTheme.textPrimaryOf(context),
                  fontSize: 23,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.35,
                ),
              ),
            ),
            Text(
              '${playlists.length} ${playlists.length == 1 ? 'playlist' : 'playlists'}',
              style: TextStyle(
                color: AppTheme.textSecondaryOf(context),
                fontSize: 13,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (playlists.isEmpty)
          const _LibraryMessage(
            icon: Icons.library_music_outlined,
            message: 'Your library is empty.',
          )
        else if (supportsProfileSlider())
          _LibrarySlider(playlists: playlists)
        else
          _LibraryGrid(playlists: playlists.take(4).toList()),
      ],
    );
  }
}

class _LibraryGrid extends StatelessWidget {
  const _LibraryGrid({required this.playlists});

  final List<ProfileLibraryPlaylist> playlists;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = constraints.maxWidth >= 880
            ? 4
            : constraints.maxWidth >= 560
            ? 3
            : 2;
        const spacing = 12.0;
        final width =
            (constraints.maxWidth - spacing * (columns - 1)) / columns;
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: [
            for (final playlist in playlists)
              SizedBox(
                width: width,
                child: _LibraryPlaylistCard(playlist: playlist),
              ),
          ],
        );
      },
    );
  }
}

class _LibrarySlider extends StatelessWidget {
  const _LibrarySlider({required this.playlists});

  final List<ProfileLibraryPlaylist> playlists;

  @override
  Widget build(BuildContext context) {
    final itemWidth = MediaQuery.sizeOf(context).width >= 900 ? 200.0 : 168.0;
    // Square artwork + title/subtitle + card padding.
    final cardHeight = itemWidth + 54;

    return HorizontalCardSlider(
      itemCount: playlists.length,
      itemWidth: itemWidth,
      height: cardHeight,
      itemBuilder: (context, index) =>
          _LibraryPlaylistCard(playlist: playlists[index]),
    );
  }
}

const double _libraryCardPadding = 12;

class _LibraryPlaylistCard extends StatelessWidget {
  const _LibraryPlaylistCard({required this.playlist});

  final ProfileLibraryPlaylist playlist;

  @override
  Widget build(BuildContext context) {
    final usesSquareArtwork =
        kIsWeb ||
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.windows;

    return Container(
      padding: const EdgeInsets.all(_libraryCardPadding),
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.borderOf(context)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // A finite width keeps SongArtworkWidget's decoded cache size in
          // sync with the rendered size. An infinite width makes it fall back
          // to a 44px cache, which gets upscaled into a blurry/distorted cover.
          final contentWidth = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : 112.0;
          final artworkWidth = usesSquareArtwork
              ? contentWidth
              : double.infinity;
          final artworkHeight = usesSquareArtwork ? contentWidth : 112.0;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SongArtworkWidget(
                imageUrl: playlist.imageUrl,
                title: playlist.title,
                width: artworkWidth,
                height: artworkHeight,
                borderRadius: 10,
              ),
              const SizedBox(height: 10),
              Text(
                playlist.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppTheme.textPrimaryOf(context),
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '${playlist.trackCount} ${playlist.trackCount == 1 ? 'track' : 'tracks'}',
                style: TextStyle(
                  color: AppTheme.textSecondaryOf(context),
                  fontSize: 12,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _LibraryMessage extends StatelessWidget {
  const _LibraryMessage({required this.icon, required this.message});

  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.borderOf(context)),
      ),
      child: Row(
        children: [
          Icon(icon, color: AppTheme.textMutedOf(context), size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                color: AppTheme.textSecondaryOf(context),
                fontSize: 13,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
