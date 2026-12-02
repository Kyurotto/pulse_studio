import 'package:material_ui/material_ui.dart';

import '../models/listening_history.dart';
import '../theme/app_theme.dart';
import 'horizontal_card_slider.dart';

class ProfileActivitySections extends StatelessWidget {
  const ProfileActivitySections({
    super.key,
    required this.stats,
    required this.recentEntries,
    required this.isLoading,
    required this.hasError,
  });

  final ListeningStats stats;
  final List<ListeningHistoryEntry> recentEntries;
  final bool isLoading;
  final bool hasError;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionHeading(
          title: 'Top artists',
          detail: 'Based on your listening history',
        ),
        const SizedBox(height: 12),
        if (isLoading)
          const _ActivityMessage(
            icon: Icons.hourglass_empty_rounded,
            message: 'Loading listening activity...',
          )
        else if (hasError)
          const _ActivityMessage(
            icon: Icons.error_outline_rounded,
            message: 'Listening activity could not be loaded.',
          )
        else
          _TopArtists(artists: stats.topArtists),
        const SizedBox(height: 30),
        const _SectionHeading(title: 'Recently played artists'),
        const SizedBox(height: 12),
        if (isLoading)
          const _ActivityMessage(
            icon: Icons.hourglass_empty_rounded,
            message: 'Loading listening activity...',
          )
        else if (hasError)
          const _ActivityMessage(
            icon: Icons.error_outline_rounded,
            message: 'Listening activity could not be loaded.',
          )
        else
          _RecentArtists(artists: _recentArtists(recentEntries)),
      ],
    );
  }

  List<_RecentArtist> _recentArtists(List<ListeningHistoryEntry> entries) {
    final artists = <String, _RecentArtist>{};
    for (final entry in entries) {
      final name = entry.artist.trim();
      if (name.isEmpty) continue;
      artists.putIfAbsent(
        name.toLowerCase(),
        () => _RecentArtist(name, entry.title),
      );
    }
    return artists.values.take(5).toList();
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title, this.detail});

  final String title;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            color: AppTheme.textPrimaryOf(context),
            fontSize: 23,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.35,
          ),
        ),
        if (detail != null) ...[
          const SizedBox(height: 3),
          Text(
            detail!,
            style: TextStyle(
              color: AppTheme.textSecondaryOf(context),
              fontSize: 13,
            ),
          ),
        ],
      ],
    );
  }
}

class _TopArtists extends StatelessWidget {
  const _TopArtists({required this.artists});

  final List<ListeningRankedItem> artists;

  @override
  Widget build(BuildContext context) {
    if (artists.isEmpty) {
      return const _ActivityMessage(
        icon: Icons.mic_none_rounded,
        message: 'Play a few songs and your top artists will appear here.',
      );
    }

    if (supportsProfileSlider()) {
      return _TopArtistsSlider(artists: artists);
    }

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
            for (final artist in artists.take(4))
              SizedBox(
                width: width,
                child: _TopArtistCard(artist: artist),
              ),
          ],
        );
      },
    );
  }
}

class _TopArtistsSlider extends StatelessWidget {
  const _TopArtistsSlider({required this.artists});

  final List<ListeningRankedItem> artists;

  @override
  Widget build(BuildContext context) {
    final itemWidth = MediaQuery.sizeOf(context).width >= 900 ? 200.0 : 168.0;

    return HorizontalCardSlider(
      itemCount: artists.length,
      itemWidth: itemWidth,
      height: 184,
      itemBuilder: (context, index) => _TopArtistCard(artist: artists[index]),
    );
  }
}

class _TopArtistCard extends StatelessWidget {
  const _TopArtistCard({required this.artist});

  final ListeningRankedItem artist;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.borderOf(context)),
      ),
      child: Column(
        children: [
          _ArtistAvatar(name: artist.title, size: 88),
          const SizedBox(height: 10),
          Text(
            artist.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AppTheme.textPrimaryOf(context),
              fontWeight: FontWeight.w600,
              fontSize: 15,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            '${artist.plays} ${artist.plays == 1 ? 'play' : 'plays'}',
            style: TextStyle(
              color: AppTheme.textSecondaryOf(context),
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }
}

class _RecentArtist {
  const _RecentArtist(this.name, this.latestTrack);

  final String name;
  final String latestTrack;
}

class _RecentArtists extends StatelessWidget {
  const _RecentArtists({required this.artists});

  final List<_RecentArtist> artists;

  @override
  Widget build(BuildContext context) {
    if (artists.isEmpty) {
      return const _ActivityMessage(
        icon: Icons.history_rounded,
        message: 'Artists from your recent listening will show up here.',
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: AppTheme.surfaceOf(context),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.borderOf(context)),
      ),
      child: Column(
        children: [
          for (var index = 0; index < artists.length; index++) ...[
            if (index > 0)
              Divider(height: 1, color: AppTheme.borderOf(context)),
            ListTile(
              leading: _ArtistAvatar(name: artists[index].name, size: 56),
              title: Text(
                artists[index].name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppTheme.textPrimaryOf(context),
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                artists[index].latestTrack.isEmpty
                    ? 'Recently played'
                    : 'Latest: ${artists[index].latestTrack}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: AppTheme.textSecondaryOf(context)),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ArtistAvatar extends StatelessWidget {
  const _ArtistAvatar({required this.name, required this.size});

  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    final initial = name.trim().isEmpty ? '' : name.trim()[0].toUpperCase();
    return CircleAvatar(
      radius: size / 2,
      backgroundColor: const Color(0xFF1DB954).withValues(alpha: 0.2),
      foregroundColor: AppTheme.textPrimaryOf(context),
      child: initial.isEmpty
          ? Icon(Icons.music_note_rounded, size: size * 0.38)
          : Text(
              initial,
              style: TextStyle(
                fontSize: size * 0.38,
                fontWeight: FontWeight.w700,
              ),
            ),
    );
  }
}

class _ActivityMessage extends StatelessWidget {
  const _ActivityMessage({required this.icon, required this.message});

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
