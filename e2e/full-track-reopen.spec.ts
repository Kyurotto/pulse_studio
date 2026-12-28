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

test('live full-track googlevideo URL is preserved across reopen', async ({
  page,
}) => {
  const futureExpire = Math.floor(Date.now() / 1000) + 4 * 60 * 60;
  const liveUrl = `https://rr1---sn-test.googlevideo.com/videoplayback?expire=${futureExpire}&sig=live`;

  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        (url.pathname.startsWith('/firebasejs/') ||
          url.pathname.startsWith('/flutter-canvaskit/')));
    return allowed ? route.continue() : route.abort();
  });

  await page.addInitScript((seededUrl: string) => {
    if (window.localStorage.getItem('pulse_e2e_seeded')) return;
    window.localStorage.setItem('pulse_e2e_seeded', '1');
    const doneSettings = [
      'songs_table_cleared_v1',
      'original_refilter_v5',
      'original_refilter_v6',
      'original_refilter_v8',
      'saavn_audio_refilter_v1',
      'piano_drum_refilter_v2',
      'karaoke_refilter_v3',
      'clean_googlevideo_v4',
      'clean_m3u8_v1',
      'instrumental_refilter_v7',
    ];
    window.localStorage.setItem(
      'pulse_web_app_settings_v1',
      JSON.stringify([
        ...doneSettings.map((key) => ({ key, value: 'done' })),
        { key: 'desktop_library_collapsed', value: 'false' },
        { key: 'auth_persist_session', value: '1' },
      ]),
    );
    window.localStorage.setItem(
      'pulse_web_imported_playlists_v1',
      JSON.stringify([
        {
          id: 'pl-reopen-full-e2e',
          user_id: 'default_user',
          title: 'Reopen Persistence',
          subtitle: 'Imported from Spotify',
          spotify_url: null,
          image_url: '',
          gradient_colors: null,
          is_deleted: 0,
          created_at: 1000,
          updated_at: 1000,
        },
      ]),
    );
    window.localStorage.setItem(
      'pulse_web_imported_songs_v1',
      JSON.stringify([
        {
          id: 'spotify-live-e2e',
          title: 'Live Full Track',
          artist: 'Test Artist',
          album: '',
          duration_ms: 210000,
          image_url: '',
          audio_url: seededUrl,
          lyrics: '[]',
          genre: 'Spotify',
          is_preview: 0,
          is_youtube_audio: 1,
          youtube_video_id: '',
          is_deleted: 0,
          is_explicit: 0,
          updated_at: 1000,
        },
      ]),
    );
    window.localStorage.setItem(
      'pulse_web_imported_playlist_songs_v1',
      JSON.stringify([
        {
          playlist_id: 'pl-reopen-full-e2e',
          song_id: 'spotify-live-e2e',
          position: 0,
        },
      ]),
    );
  }, liveUrl);

  await page.goto('/');
  await enableFlutterSemantics(page);
  await page.waitForTimeout(1500);

  // Simulate a cold reopen by reloading the page and checking the persisted row.
  await page.reload();
  await enableFlutterSemantics(page);
  await page.waitForTimeout(1500);

  const audioUrl = await page.evaluate(() => {
    const raw = window.localStorage.getItem('pulse_web_imported_songs_v1');
    const rows = JSON.parse(raw ?? '[]') as Array<{
      id: string;
      audio_url: string;
    }>;
    return rows.find((row) => row.id === 'spotify-live-e2e')?.audio_url ?? '';
  });

  expect(audioUrl).toBe(liveUrl);
});
