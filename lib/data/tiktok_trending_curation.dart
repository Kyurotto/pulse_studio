import 'radio_station_presets.dart';

/// Manually curated global TikTok trending tracks, keyed by year then month.
///
/// Add a new monthly list under the matching year to update the current-year
/// station. The service picks the newest month at or before the device month.
const Map<int, Map<int, List<RadioTrackSeed>>> tiktokTrendingCurations = {
  2026: {
    9: [
      RadioTrackSeed('Golden', 'HUNTR/X, EJAE, Audrey Nuna, Rei Ami'),
      RadioTrackSeed('Soda Pop', 'Saja Boys, Andrew Choi, Neckwav'),
      RadioTrackSeed('APT.', 'ROS\u00c9, Bruno Mars'),
      RadioTrackSeed('Espresso', 'Sabrina Carpenter'),
      RadioTrackSeed('Birds of a Feather', 'Billie Eilish'),
      RadioTrackSeed('Die With A Smile', 'Lady Gaga, Bruno Mars'),
      RadioTrackSeed('Ordinary', 'Alex Warren'),
      RadioTrackSeed('Luther', 'Kendrick Lamar, SZA'),
      RadioTrackSeed('Messy', 'Lola Young'),
      RadioTrackSeed('Beautiful Things', 'Benson Boone'),
    ],
    12: [
      RadioTrackSeed('The Fate of Ophelia', 'Taylor Swift'),
      RadioTrackSeed('Opalite', 'Taylor Swift'),
      RadioTrackSeed('Soda Pop', 'Saja Boys, Andrew Choi, Neckwav'),
      RadioTrackSeed('Golden', 'HUNTR/X, EJAE, Audrey Nuna, Rei Ami'),
      RadioTrackSeed('APT.', 'ROS\u00c9, Bruno Mars'),
      RadioTrackSeed('Ordinary', 'Alex Warren'),
      RadioTrackSeed('Daisies', 'Justin Bieber'),
      RadioTrackSeed('Manchild', 'Sabrina Carpenter'),
      RadioTrackSeed('back to friends', 'sombr'),
      RadioTrackSeed('Earrings', 'Malcolm Todd'),
    ],
  },
};
