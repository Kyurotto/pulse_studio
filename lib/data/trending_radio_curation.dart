import 'package:material_ui/material_ui.dart';

import 'radio_station_presets.dart';

/// A Trending Radio category (for example TikTok Dance Music).
class TrendingRadioCategory {
  const TrendingRadioCategory({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.gradientColors,
  });

  final String id;
  final String name;
  final String subtitle;
  final List<Color> gradientColors;
}

const List<TrendingRadioCategory> trendingRadioCategories = [
  TrendingRadioCategory(
    id: 'tiktok',
    name: 'TikTok Dance Music',
    subtitle: 'Viral dance hits and challenges',
    gradientColors: [Color(0xFF25F4EE), Color(0xFFFE2C55)],
  ),
  TrendingRadioCategory(
    id: 'movie',
    name: 'Movie Music',
    subtitle: 'Hollywood and Filipino soundtracks',
    gradientColors: [Color(0xFFF59E0B), Color(0xFFB91C1C)],
  ),
  TrendingRadioCategory(
    id: 'throwback',
    name: 'Throwback Viral Music',
    subtitle: 'Old songs trending again',
    gradientColors: [Color(0xFF8B5CF6), Color(0xFFF59E0B)],
  ),
];

TrendingRadioCategory? trendingRadioCategoryById(String id) {
  for (final category in trendingRadioCategories) {
    if (category.id == id) return category;
  }
  return null;
}

/// Languages that hold their own collections. `all` is derived by merging them.
const List<String> trendingRadioLanguages = ['en', 'tl'];

String trendingRadioLanguageLabel(String language) {
  switch (language) {
    case 'en':
      return 'English';
    case 'tl':
      return 'Tagalog';
    case 'all':
      return 'All Languages';
    default:
      return language;
  }
}

/// Live search is the only source of Trending Radio songs.
///
/// This map stays empty on purpose: no hardcoded songs. Saved collections and
/// cloud copies still provide older months, and the current month comes from
/// the live YouTube search. Every song appears only once across all
/// categories, months, and years.
const Map<String, Map<int, Map<int, Map<String, List<RadioTrackSeed>>>>>
trendingRadioCurations = {};
