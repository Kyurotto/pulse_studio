import { expect, test, type Page } from '@playwright/test';

async function enableFlutterSemantics(page: Page) {
  await page.waitForSelector('flt-semantics-placeholder', {
    state: 'attached',
    timeout: 60_000,
  });
  await page.evaluate(() => {
    const placeholder = document.querySelector('flt-semantics-placeholder');
    if (!placeholder) return;
    placeholder.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true }));
    placeholder.dispatchEvent(new PointerEvent('pointerup', { bubbles: true }));
    placeholder.dispatchEvent(new MouseEvent('click', { bubbles: true }));
  });
}

async function tap(locator: import('@playwright/test').Locator) {
  await locator.evaluate((element) => {
    element.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true }));
    element.dispatchEvent(new PointerEvent('pointerup', { bubbles: true }));
    element.dispatchEvent(new MouseEvent('click', { bubbles: true }));
  });
}

test.beforeEach(async ({ page }) => {
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    if (url.hostname === 'itunes.apple.com' && url.pathname === '/search') {
      const term = url.searchParams.get('term') ?? 'Artist';
      const slug = term.toLowerCase().replace(/[^a-z0-9]+/g, '-');
      const results = [
        ...Array.from({ length: 10 }, (_, i) => ({
          trackId: `${slug}-${i + 1}`,
          artistId: 1,
          trackName: `${term} Hit ${i + 1}`,
          artistName: term,
          collectionName: `${term} Album`,
          trackTimeMillis: 200000,
          artworkUrl100: '',
          primaryGenreName: 'OPM',
        })),
        {
          trackId: `${slug}-trap`,
          artistId: 1,
          trackName: term,
          artistName: 'Wrong Artist Trap',
          collectionName: 'Trap',
          trackTimeMillis: 180000,
        },
      ];
      return route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({ resultCount: results.length, results }),
      });
    }
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });

  await page.addInitScript(() => {
    const doneSettings = [
      'songs_table_cleared_v1',
      'original_refilter_v5',
      'original_refilter_v6',
      'saavn_audio_refilter_v1',
      'piano_drum_refilter_v2',
      'karaoke_refilter_v3',
      'clean_googlevideo_v4',
      'clean_m3u8_v1',
      'instrumental_refilter_v7',
    ];
    const settings = [
      ...doneSettings.map((key) => ({ key, value: 'done' })),
      { key: 'desktop_library_collapsed', value: 'false' },
      { key: 'auth_persist_session', value: '1' },
    ];
    const stale = [
      { slug: 'maki', title: 'Maki Radio', seeds: ['Saan?', 'Bakit Ba Ikaw', 'Nandito Ako'] },
      { slug: 'tothapi', title: 'Tothapi Radio', seeds: ['Pahinga', 'Gabi', 'Sana'] },
      { slug: 'lola-amour', title: 'Lola Amour Radio', seeds: ['Fallen', 'Pumapagibig', 'Maybe Maybe'] },
    ];
    const playlists: Array<Record<string, unknown>> = [];
    const songs: Array<Record<string, unknown>> = [];
    const links: Array<Record<string, unknown>> = [];
    stale.forEach((entry, pIndex) => {
      const playlistId = `radio-artist-${entry.slug}`;
      playlists.push({
        id: playlistId,
        user_id: 'default_user',
        title: entry.title,
        subtitle: '',
        spotify_url: null,
        image_url: '',
        gradient_colors: null,
        is_deleted: 0,
        created_at: 1000 + pIndex,
        updated_at: 1000 + pIndex,
      });
      entry.seeds.forEach((title, sIndex) => {
        const songId = `preset-${entry.slug}-${sIndex + 1}`;
        songs.push({
          id: songId,
          title,
          artist: entry.slug === 'lola-amour' ? 'Lola Amour' : entry.title.replace(' Radio', ''),
          album: '',
          duration_ms: 180000,
          image_url: '',
          audio_url: '',
          lyrics: '[]',
          genre: 'OPM',
          is_preview: 0,
          is_youtube_audio: 0,
          youtube_video_id: '',
          is_deleted: 0,
          is_explicit: 0,
          updated_at: 1000,
        });
        links.push({ playlist_id: playlistId, song_id: songId, position: sIndex });
      });
      // Inject an unrelated filler track from the old buggy snapshot.
      const badId = `preset-hev-abi-bad-${pIndex}`;
      songs.push({
        id: badId,
        title: 'Unrelated Filler Track',
        artist: 'Hev Abi',
        album: '',
        duration_ms: 180000,
        image_url: '',
        audio_url: '',
        lyrics: '[]',
        genre: 'Hip-Hop',
        is_preview: 0,
        is_youtube_audio: 0,
        youtube_video_id: '',
        is_deleted: 0,
        is_explicit: 0,
        updated_at: 1000,
      });
      links.push({ playlist_id: playlistId, song_id: badId, position: entry.seeds.length });
    });
    const store: Record<string, unknown> = {
      pulse_web_app_settings_v1: settings,
      pulse_web_imported_playlists_v1: playlists,
      pulse_web_imported_songs_v1: songs,
      pulse_web_imported_playlist_songs_v1: links,
    };
    for (const [key, value] of Object.entries(store)) {
      window.localStorage.setItem(key, JSON.stringify(value));
    }
  });
});

async function openHome(page: Page) {
  await page.goto('/');
  await enableFlutterSemantics(page);
  await expect(page.getByRole('group', { name: /Maki With/ }).first()).toBeVisible({
    timeout: 60_000,
  });
}

test('radio detail hydrates 30+ accurate songs and excludes wrong artists', async ({ page }) => {
  await openHome(page);

  const cases: Array<[RegExp, string]> = [
    [/Maki With/, 'Maki Radio'],
    [/Tothapi With/, 'Tothapi Radio'],
    [/Lola Amour With/, 'Lola Amour Radio'],
  ];
  for (const [card, title] of cases) {
    if (card !== cases[0][0]) await openHome(page);
    await tap(page.getByRole('group', { name: card }).first());
    await expect(page.getByText(title).first()).toBeVisible({ timeout: 30_000 });
    await expect(page.getByText(/40 songs •/).first()).toBeVisible({ timeout: 30_000 });
    await expect(page.getByText('Wrong Artist Trap')).toHaveCount(0);
    await expect(page.getByText('Unrelated Filler Track')).toHaveCount(0);
  }
});
