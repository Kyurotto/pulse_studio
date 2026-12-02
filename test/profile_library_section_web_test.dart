import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/widgets/profile_library_section.dart';
import 'package:music/widgets/song_artwork_widget.dart';

void main() {
  testWidgets('uses square playlist artwork in the browser', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProfileLibrarySection(
              playlists: const [
                ProfileLibraryPlaylist(
                  title: 'Saved Mix',
                  imageUrl: '',
                  trackCount: 1,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final artworkSize = tester.getSize(find.byType(SongArtworkWidget));
    expect(artworkSize.width, closeTo(artworkSize.height, 0.1));

    final artwork = tester.widget<SongArtworkWidget>(
      find.byType(SongArtworkWidget),
    );
    expect(artwork.width?.isFinite, isTrue);
    expect(artwork.width, artwork.height);
  }, skip: !kIsWeb);
}
