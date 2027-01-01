import 'package:material_ui/material_ui.dart';

import '../controllers/music_player_controller.dart';
import '../data/trending_radio_curation.dart';
import '../services/radio_discovery_service.dart';
import '../theme/app_theme.dart';
import 'playlist_screen.dart';

/// Detail screen for one Trending Radio category: language filter chips and
/// the list of available collections.
class TrendingRadioScreen extends StatefulWidget {
  final TrendingRadioCategory category;
  final RadioDiscoveryService radioService;
  final MusicPlayerController controller;

  const TrendingRadioScreen({
    super.key,
    required this.category,
    required this.radioService,
    required this.controller,
  });

  static Route<void> route({
    required TrendingRadioCategory category,
    required RadioDiscoveryService radioService,
    required MusicPlayerController controller,
  }) {
    return MaterialPageRoute<void>(
      builder: (_) => TrendingRadioScreen(
        category: category,
        radioService: radioService,
        controller: controller,
      ),
    );
  }

  @override
  State<TrendingRadioScreen> createState() => _TrendingRadioScreenState();
}

class _TrendingRadioScreenState extends State<TrendingRadioScreen> {
  String _language = 'all';
  int? _year;
  int? _month;

  void _openCollection(RadioStation station) {
    Navigator.of(context).push(
      PlaylistScreen.route(
        playlist: station.toPlaylist(),
        songs: station.songs,
        controller: widget.controller,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final background = AppTheme.backgroundOf(context);
    return Scaffold(
      backgroundColor: background,
      appBar: AppBar(
        backgroundColor: background,
        foregroundColor: AppTheme.textPrimaryOf(context),
        elevation: 0,
        leading: IconButton(
          tooltip: 'Back',
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        title: Text(
          widget.category.name,
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: AppTheme.textPrimaryOf(context),
          ),
        ),
      ),
      body: ValueListenableBuilder<int>(
        valueListenable: widget.radioService.collectionsRevision,
        builder: (context, _, _) => _buildBody(context),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final allCollections = widget.radioService.getTrendingCollections(
      category: widget.category.id,
    );
    final periods = [
      for (final station in allCollections)
        ?RadioDiscoveryService.parseTrendingCollectionId(station.id),
    ];
    final years = {for (final period in periods) period.year}.toList()
      ..sort((a, b) => b.compareTo(a));
    final months = {
      for (final period in periods)
        if (_year == null || period.year == _year) period.month,
    }.toList()..sort();
    final collections = widget.radioService
        .getTrendingCollections(
          category: widget.category.id,
          language: _language,
        )
        .where((station) {
          final period = RadioDiscoveryService.parseTrendingCollectionId(
            station.id,
          );
          if (period == null) return false;
          if (_year != null && period.year != _year) return false;
          if (_month != null && period.month != _month) return false;
          return true;
        })
        .toList();
    return LayoutBuilder(
      builder: (context, constraints) {
        final horizontal = constraints.maxWidth >= 768 ? 28.0 : 16.0;
        return ListView(
          padding: EdgeInsets.fromLTRB(horizontal, 4, horizontal, 32),
          children: [
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 960),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.category.subtitle,
                      style: TextStyle(
                        fontSize: 14,
                        color: AppTheme.textSecondaryOf(context),
                      ),
                    ),
                    const SizedBox(height: 20),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final language in const ['all', 'en', 'tl'])
                          _TrendingPill(
                            label: trendingRadioLanguageLabel(language),
                            selected: _language == language,
                            onTap: () => setState(() => _language = language),
                          ),
                      ],
                    ),
                    _FilterRow(
                      label: 'Year',
                      children: [
                        _TrendingPill(
                          label: 'All Years',
                          selected: _year == null,
                          onTap: () => setState(() {
                            _year = null;
                            _month = null;
                          }),
                        ),
                        for (final year in years)
                          _TrendingPill(
                            label: '$year',
                            selected: _year == year,
                            onTap: () => setState(() {
                              _year = year;
                              _month = null;
                            }),
                          ),
                      ],
                    ),
                    _FilterRow(
                      label: 'Month',
                      children: [
                        _TrendingPill(
                          label: 'All Months',
                          selected: _month == null,
                          onTap: () => setState(() => _month = null),
                        ),
                        for (final month in months)
                          _TrendingPill(
                            label: RadioDiscoveryService.trendingMonthLabel(
                              month,
                            ),
                            selected: _month == month,
                            onTap: () => setState(() => _month = month),
                          ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    if (collections.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Text(
                          'No collections yet.',
                          style: TextStyle(
                            fontSize: 14,
                            color: AppTheme.textMutedOf(context),
                          ),
                        ),
                      )
                    else
                      Column(
                        children: [
                          for (final station in collections) ...[
                            _CollectionTile(
                              station: station,
                              onTap: () => _openCollection(station),
                            ),
                            const SizedBox(height: 10),
                          ],
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _FilterRow extends StatelessWidget {
  final String label;
  final List<Widget> children;

  const _FilterRow({required this.label, required this.children});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 48,
            child: Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.textSecondaryOf(context),
                ),
              ),
            ),
          ),
          Expanded(child: Wrap(spacing: 8, runSpacing: 8, children: children)),
        ],
      ),
    );
  }
}

class _TrendingPill extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _TrendingPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      onTap: onTap,
      child: ExcludeSemantics(
        child: Material(
          color: selected ? AppTheme.primary : AppTheme.cardSurfaceOf(context),
          shape: StadiumBorder(
            side: BorderSide(
              color: selected ? AppTheme.primary : AppTheme.borderOf(context),
            ),
          ),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: selected
                        ? Colors.black
                        : AppTheme.textPrimaryOf(context),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CollectionTile extends StatelessWidget {
  final RadioStation station;
  final VoidCallback onTap;

  const _CollectionTile({required this.station, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final count = station.songs.length;
    final label = '${station.title}, $count tracks';
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      child: ExcludeSemantics(
        child: Material(
          color: AppTheme.cardSurfaceOf(context),
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          station.title,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.textPrimaryOf(context),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '$count tracks',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppTheme.textSecondaryOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    color: AppTheme.textMutedOf(context),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
