import { expect, test, type Locator, type Page } from '@playwright/test';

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

async function tap(locator: Locator) {
  await locator.evaluate((element) => {
    element.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true }));
    element.dispatchEvent(new PointerEvent('pointerup', { bubbles: true }));
    element.dispatchEvent(new MouseEvent('click', { bubbles: true }));
  });
}

async function typeInto(page: Page, label: RegExp, text: string) {
  const field = page.getByRole('textbox', { name: label }).first();
  await tap(field);
  // Flutter moves focus asynchronously; typing too early drops the first key.
  await page.waitForTimeout(150);
  await page.keyboard.type(text, { delay: 15 });
}

async function fillRegistration(page: Page) {
  await typeInto(page, /Email address/, 'e2e-playlist@example.com');
  await typeInto(page, /^Password$/, 'secret123');
  await typeInto(page, /Confirm password/, 'secret123');
  // Let Flutter commit the last text edit before submitting.
  await page.waitForTimeout(500);
}

test.beforeEach(async ({ page }) => {
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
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
    const playlists = [
      {
        id: 'playlist-old-new-releases',
        user_id: 'default_user',
        title: 'New Releases',
        subtitle: 'Imported from Spotify',
        spotify_url: null,
        image_url: 'https://example.com/cover.jpg',
        gradient_colors: null,
        is_deleted: 0,
        created_at: 1000,
        updated_at: 1000,
      },
      {
        id: 'download-new-releases',
        user_id: 'default_user',
        title: 'New Releases',
        subtitle: 'Downloaded for offline',
        spotify_url: null,
        image_url: '',
        gradient_colors: null,
        is_deleted: 0,
        created_at: 2000,
        updated_at: 2000,
      },
    ];
    const songs = [
      {
        id: 'spotify-old-e2e',
        title: 'Old Import Track',
        artist: 'Old Artist',
        album: '',
        duration_ms: 180000,
        image_url: '',
        audio_url: 'https://example.com/old.mp3',
        lyrics: '["[00:00.00] Old line"]',
        genre: 'Spotify',
        is_preview: 0,
        is_youtube_audio: 0,
        youtube_video_id: '',
        is_deleted: 0,
        is_explicit: 0,
        updated_at: 1000,
      },
      {
        id: 'radio-snapshot-e2e',
        title: 'Snapshot Track',
        artist: 'Radio Artist',
        album: '',
        duration_ms: 180000,
        image_url: '',
        audio_url: 'https://example.com/snapshot.mp3',
        lyrics: '["[00:00.00] Snapshot line"]',
        genre: 'Radio',
        is_preview: 0,
        is_youtube_audio: 0,
        youtube_video_id: '',
        is_deleted: 0,
        is_explicit: 0,
        updated_at: 2000,
      },
    ];
    const links = [
      {
        playlist_id: 'playlist-old-new-releases',
        song_id: 'spotify-old-e2e',
        position: 0,
      },
      {
        playlist_id: 'download-new-releases',
        song_id: 'radio-snapshot-e2e',
        position: 0,
      },
    ];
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

test('same-titled download snapshot and library import stay separate after sign-in', async ({
  page,
  viewport,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  await tap(page.getByRole('button', { name: 'Open menu' }).first());
  await tap(page.getByText('Sign in / Register', { exact: true }).first());

  await expect(
    page.getByRole('button', { name: 'Create account' }).first(),
  ).toBeVisible({ timeout: 30_000 });
  await fillRegistration(page);
  await tap(page.getByRole('button', { name: 'Create account' }).first());

  // The seeded playlists are claimed by the new account. Both entries must be
  // listed: the older library import and the independent download snapshot.
  // Offline registration can take ~20s while Firebase times out and the
  // account falls back to local SQLite.
  if ((viewport?.width ?? 0) < 768) {
    // Narrow web layout has no library sidebar; the profile page lists it.
    await tap(page.getByRole('button', { name: 'Open menu' }).first());
    await tap(page.getByRole('button', { name: /View profile/ }).first());
    await expect(page.getByText('Your Library').first()).toBeVisible({
      timeout: 90_000,
    });
    await expect(page.getByText('2 playlists', { exact: true })).toBeVisible({
      timeout: 30_000,
    });
  } else {
    await expect(
      page.getByText(/New Releases[\s\S]*Imported from Spotify/).first(),
    ).toBeVisible({ timeout: 90_000 });
    await expect(
      page.getByText(/New Releases[\s\S]*Downloaded for offline/).first(),
    ).toBeVisible({ timeout: 30_000 });
  }

  // Loading the playlist cover must not make the local row look newer than cloud.
  await expect
    .poll(
      async () => {
        const raw = await page.evaluate(() =>
          window.localStorage.getItem('pulse_web_imported_playlists_v1'),
        );
        const rows = JSON.parse(raw ?? '[]') as Array<{
          id: string;
          updated_at: number;
        }>;
        return rows.find((row) => row.id === 'playlist-old-new-releases')
          ?.updated_at;
      },
      { timeout: 30_000 },
    )
    .toBe(1000);
});
