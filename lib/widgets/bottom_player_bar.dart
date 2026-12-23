// lib/widgets/bottom_player_bar.dart

import 'package:material_ui/material_ui.dart';
import '../models/song_model.dart';
import '../theme/app_theme.dart';
import '../controllers/music_player_controller.dart';
import 'animated_visualizer.dart';
import 'song_artwork_widget.dart';

class BottomPlayerBar extends StatelessWidget {
  final MusicPlayerController controller;
  final VoidCallback? onOpenLyrics;

  const BottomPlayerBar({
    super.key,
    required this.controller,
    this.onOpenLyrics,
  });

  @override
  Widget build(BuildContext context) {
    // Progress ticks only rebuild this small bar, never the whole dashboard.
    return ValueListenableBuilder<Duration>(
      valueListenable: controller.positionListenable,
      builder: (context, _, child) {
        final song = controller.currentSong;
        final isPlaying = controller.isPlaying;

        return Container(
          decoration: BoxDecoration(
            color: AppTheme.panelSurfaceOf(context),
            border: Border(
              top: BorderSide(color: AppTheme.borderOf(context), width: 1),
            ),
            boxShadow: [
              BoxShadow(
                color: (AppTheme.isDark(context)
                        ? Colors.black
                        : Colors.grey.shade400)
                    .withValues(alpha: AppTheme.isDark(context) ? 0.5 : 0.2),
                blurRadius: 16,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final isCompact = constraints.maxWidth < 700;

              if (isCompact) {
                return _buildCompactPlayer(context, song, isPlaying);
              }
              return _buildDesktopPlayer(context, song, isPlaying);
            },
          ),
        );
      },
    );
  }

  Widget _buildCompactPlayer(BuildContext context, Song? song, bool isPlaying) {
    final pos = controller.currentPosition.inMilliseconds.toDouble();
    final dur = controller.currentDuration.inMilliseconds.toDouble();
    final progress = dur > 0 ? (pos / dur).clamp(0.0, 1.0) : 0.0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (controller.dataSaverMode)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.data_saver_on_rounded,
                  size: 13,
                  color: AppTheme.primaryOf(context),
                ),
                const SizedBox(width: 5),
                Text(
                  'Data Saver Mode',
                  style: TextStyle(
                    color: AppTheme.primaryOf(context),
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        LinearProgressIndicator(
          value: progress,
          backgroundColor: AppTheme.borderOf(context),
          valueColor: AlwaysStoppedAnimation<Color>(AppTheme.primaryOf(context)),
          minHeight: 2.5,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: onOpenLyrics,
                  child: Row(
                    children: [
                      SongArtworkWidget(song: song, size: 44, borderRadius: 8),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              song?.title ?? 'No track selected',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: AppTheme.textPrimaryOf(context),
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              song?.artist ?? 'Select or add a track',
                              style: TextStyle(
                                fontSize: 12,
                                color: AppTheme.textMutedOf(context),
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (song != null &&
                                controller.isUnavailable(song.id))
                              Padding(
                                padding: const EdgeInsets.only(top: 2),
                                child: GestureDetector(
                                  onTap: controller.retryCurrentSong,
                                  child: const Text(
                                    "CAN'T PLAY RIGHT NOW • TAP TO RETRY",
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    softWrap: false,
                                    style: TextStyle(
                                      fontSize: 9,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: 0.5,
                                      color: AppTheme.accentPink,
                                    ),
                                  ),
                                ),
                              ),
                            if (song?.isSilentPlaceholder == true)
                              const Padding(
                                padding: EdgeInsets.only(top: 2),
                                child: Text(
                                  'RESOLVING FULL TRACK…',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  softWrap: false,
                                  style: TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.5,
                                    color: AppTheme.accentPink,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (controller.visualizerEnabled)
                SizedBox(
                  width: 26,
                  height: 18,
                  child: AnimatedVisualizer(
                    isPlaying: isPlaying,
                    barCount: 5,
                    maxHeight: 16,
                    barWidth: 2.2,
                    reduceAnimations: controller.reduceAnimations,
                  ),
                ),
              IconButton(
                icon: Icon(
                  (song?.isLiked ?? false)
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  size: 20,
                  color: (song?.isLiked ?? false)
                      ? AppTheme.accentPinkOf(context)
                      : AppTheme.textSecondaryOf(context),
                ),
                onPressed: song != null
                    ? () => controller.toggleLike(song.id)
                    : null,
              ),
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: song != null
                      ? AppTheme.primaryGradient
                      : null,
                  color: song == null ? AppTheme.cardSurfaceHoverOf(context) : null,
                ),
                child: IconButton(
                  icon: Icon(
                    isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    color: song != null
                        ? AppTheme.background
                        : AppTheme.textMutedOf(context),
                    size: 24,
                  ),
                  onPressed: song != null ? controller.togglePlayPause : null,
                ),
              ),
              IconButton(
                icon: Icon(
                  Icons.skip_next_rounded,
                  size: 26,
                  color: AppTheme.textPrimaryOf(context),
                ),
                onPressed: song != null ? controller.next : null,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDesktopPlayer(BuildContext context, Song? song, bool isPlaying) {
    return Container(
      height: 86,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Row(
        children: [
          SizedBox(
            width: 250,
            child: Row(
              children: [
                Expanded(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: onOpenLyrics,
                    child: Row(
                      children: [
                        Container(
                          width: 52,
                          height: 52,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            gradient: LinearGradient(
                              colors:
                                  song?.gradientColors ??
                                  [
                                    AppTheme.cardSurfaceHoverOf(context),
                                    AppTheme.cardSurfaceOf(context),
                                  ],
                            ),
                            boxShadow: song != null
                                ? [
                                    BoxShadow(
                                      color: song.gradientColors.first
                                          .withValues(alpha: 0.3),
                                      blurRadius: 8,
                                    ),
                                  ]
                                : null,
                          ),
                          child: const Center(
                            child: Icon(
                              Icons.music_note_rounded,
                              color: Colors.white,
                              size: 24,
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                song?.title ?? 'No track selected',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.bold,
                                  color: AppTheme.textPrimaryOf(context),
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 3),
                              Text(
                                song?.artist ?? 'Select a song to play',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: AppTheme.textSecondaryOf(context),
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (song?.isPreview == true)
                                const Padding(
                                  padding: EdgeInsets.only(top: 2),
                                  child: Text(
                                    '30s PREVIEW • FULL TRACK ON SPOTIFY',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    softWrap: false,
                                    style: TextStyle(
                                      fontSize: 9,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: 0.5,
                                      color: AppTheme.accentGreen,
                                    ),
                                  ),
                                ),
                              if (song?.isFullTrack == true)
                                const Padding(
                                  padding: EdgeInsets.only(top: 2),
                                  child: Text(
                                    'FULL TRACK',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    softWrap: false,
                                    style: TextStyle(
                                      fontSize: 9,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: 0.5,
                                      color: AppTheme.accentGreen,
                                    ),
                                  ),
                                ),
                              if (song != null &&
                                  controller.isUnavailable(song.id))
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: GestureDetector(
                                    onTap: controller.retryCurrentSong,
                                    child: const Text(
                                      "CAN'T PLAY RIGHT NOW • TAP TO RETRY",
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: 0.5,
                                        color: AppTheme.accentPink,
                                      ),
                                    ),
                                  ),
                                ),
                              if (song?.isSilentPlaceholder == true)
                                const Padding(
                                  padding: EdgeInsets.only(top: 2),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      SizedBox(
                                        width: 8,
                                        height: 8,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 1.5,
                                          valueColor:
                                              AlwaysStoppedAnimation<Color>(
                                                AppTheme.accentPink,
                                              ),
                                        ),
                                      ),
                                      SizedBox(width: 5),
                                      Text(
                                        'RESOLVING FULL TRACK…',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        softWrap: false,
                                        style: TextStyle(
                                          fontSize: 9,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 0.5,
                                          color: AppTheme.accentPink,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                IconButton(
                  icon: Icon(
                    (song?.isLiked ?? false)
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded,
                    size: 20,
                    color: (song?.isLiked ?? false)
                        ? AppTheme.accentPinkOf(context)
                        : AppTheme.textMutedOf(context),
                  ),
                  splashRadius: 18,
                  onPressed: song != null
                      ? () => controller.toggleLike(song.id)
                      : null,
                ),
              ],
            ),
          ),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      icon: Icon(
                        Icons.shuffle_rounded,
                        size: 18,
                        color: controller.isShuffle
                            ? AppTheme.primaryOf(context)
                            : AppTheme.textMutedOf(context),
                      ),
                      splashRadius: 18,
                      tooltip: 'Shuffle',
                      onPressed: song != null ? controller.toggleShuffle : null,
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      icon: Icon(
                        Icons.skip_previous_rounded,
                        size: 26,
                        color: AppTheme.textPrimaryOf(context),
                      ),
                      splashRadius: 20,
                      onPressed: song != null ? controller.previous : null,
                    ),
                    const SizedBox(width: 8),
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: song != null
                            ? AppTheme.primaryGradient
                            : null,
                        color: song == null
                            ? AppTheme.cardSurfaceHoverOf(context)
                            : null,
                        boxShadow: song != null
                            ? [
                                BoxShadow(
                                  color: AppTheme.primary.withValues(
                                    alpha: 0.32,
                                  ),
                                  blurRadius: 12,
                                  offset: const Offset(0, 2),
                                ),
                              ]
                            : null,
                      ),
                      child: IconButton(
                        icon: Icon(
                          isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 26,
                        ),
                        onPressed: song != null
                            ? controller.togglePlayPause
                            : null,
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      icon: Icon(
                        Icons.skip_next_rounded,
                        size: 26,
                        color: AppTheme.textPrimaryOf(context),
                      ),
                      splashRadius: 20,
                      onPressed: song != null ? controller.next : null,
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      icon: Icon(
                        controller.repeatMode == PlaybackRepeatMode.one
                            ? Icons.repeat_one_rounded
                            : Icons.repeat_rounded,
                        size: 18,
                        color: controller.repeatMode != PlaybackRepeatMode.off
                            ? AppTheme.primaryOf(context)
                            : AppTheme.textMutedOf(context),
                      ),
                      splashRadius: 18,
                      tooltip: 'Repeat: ${controller.repeatMode.name}',
                      onPressed: song != null ? controller.toggleRepeat : null,
                    ),
                  ],
                ),
                Row(
                  children: [
                    Text(
                      Song.formatTime(controller.currentPosition),
                      style: TextStyle(
                        fontSize: 11,
                        color: AppTheme.textMutedOf(context),
                      ),
                    ),
                    Expanded(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3.5,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 5,
                          ),
                          overlayShape: const RoundSliderOverlayShape(
                            overlayRadius: 10,
                          ),
                        ),
                        child: Builder(
                          builder: (context) {
                            final totalDur = song != null
                                ? controller.displayDurationFor(song)
                                : controller.currentDuration;
                            final maxMs = totalDur.inMilliseconds > 0
                                ? totalDur.inMilliseconds.toDouble()
                                : 1.0;
                            final currentMs = controller
                                .currentPosition
                                .inMilliseconds
                                .toDouble()
                                .clamp(0.0, maxMs);
                            return Slider(
                              value: currentMs,
                              min: 0.0,
                              max: maxMs,
                              onChanged: song != null
                                  ? (val) {
                                      controller.seekTo(
                                        Duration(milliseconds: val.toInt()),
                                      );
                                    }
                                  : null,
                            );
                          },
                        ),
                      ),
                    ),
                    Text(
                      song != null
                          ? Song.formatTime(controller.displayDurationFor(song))
                          : '0:00',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppTheme.textMutedOf(context),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          SizedBox(
            width: 240,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (onOpenLyrics != null)
                  IconButton(
                    icon: Icon(
                      Icons.lyrics_rounded,
                      size: 20,
                      color: AppTheme.textSecondaryOf(context),
                    ),
                    tooltip: 'View Lyrics',
                    splashRadius: 18,
                    onPressed: song != null ? onOpenLyrics : null,
                  ),
                if (controller.visualizerEnabled) ...[
                  SizedBox(
                    width: 32,
                    height: 20,
                    child: AnimatedVisualizer(
                      isPlaying: isPlaying,
                      barCount: 5,
                      maxHeight: 18,
                      barWidth: 2.5,
                      reduceAnimations: controller.reduceAnimations,
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                IconButton(
                  icon: Icon(
                    controller.isMuted || controller.volume == 0
                        ? Icons.volume_off_rounded
                        : (controller.volume < 0.5
                              ? Icons.volume_down_rounded
                              : Icons.volume_up_rounded),
                    size: 20,
                    color: controller.isMuted
                        ? AppTheme.accentPinkOf(context)
                        : AppTheme.textSecondaryOf(context),
                  ),
                  splashRadius: 18,
                  onPressed: controller.toggleMute,
                ),
                SizedBox(
                  width: 85,
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 4,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 8,
                      ),
                      activeTrackColor: AppTheme.secondary,
                    ),
                    child: Slider(
                      value: controller.volume,
                      min: 0.0,
                      max: 1.0,
                      onChanged: controller.setVolume,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
