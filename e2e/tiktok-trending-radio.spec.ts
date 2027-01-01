import { expect, test, type Locator, type Page } from '@playwright/test';

const corsHeaders = {
  'access-control-allow-origin': '*',
  'access-control-allow-methods': 'POST, OPTIONS',
  'access-control-allow-headers': 'content-type',
};

function ytMusicResponse(prefix: string) {
  const items = Array.from({ length: 12 }, (_, i) => ({
    musicResponsiveListItemRenderer: {
      playlistItemData: { videoId: `${prefix}-${i}` },
      flexColumns: [
        {
          musicResponsiveListItemFlexColumnRenderer: {
            text: { runs: [{ text: `${prefix} Song ${i}` }] },
          },
        },
        {
          musicResponsiveListItemFlexColumnRenderer: {
            text: {
              runs: [
                { text: 'Song' },
                { text: '•' },
                { text: `${prefix} Artist ${i}` },
                { text: '•' },
                { text: '3:30' },
              ],
            },
          },
        },
      ],
    },
  }));
  return {
    contents: {
      tabbedSearchResultsRenderer: {
        tabs: [
          {
            tabRenderer: {
              content: {
                sectionListRenderer: {
                  contents: [
                    { musicShelfRenderer: { contents: items } },
                  ],
                },
              },
            },
          },
        ],
      },
    },
  };
}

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

async function expectNoHorizontalOverflow(page: Page) {
  const { scrollWidth, innerWidth } = await page.evaluate(() => ({
    scrollWidth: document.documentElement.scrollWidth,
    innerWidth: window.innerWidth,
  }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth + 1);
}

const now = new Date();
const year = now.getFullYear();
const monthName = now.toLocaleString('en-US', { month: 'long' });

test.beforeEach(async ({ page }) => {
  // Block external traffic, but mock live YouTube Music search so Trending
  // Radio collections come from live search with no hardcoded songs.
  await page.route('**/*', async (route) => {
    const url = new URL(route.request().url());
    if (
      url.hostname === 'music.youtube.com' &&
      url.pathname.startsWith('/youtubei/v1/search')
    ) {
      if (route.request().method() === 'OPTIONS') {
        return route.fulfill({ status: 204, headers: corsHeaders });
      }
      let query = '';
      let gl = 'US';
      try {
        const body = JSON.parse(route.request().postData() ?? '{}');
        query = body?.query ?? '';
        gl = body?.context?.client?.gl ?? 'US';
      } catch {
        // Keep defaults when the body is not JSON.
      }
      const category = query.includes('tiktok')
        ? 'TikTok'
        : query.includes('movie')
          ? 'Movie'
          : 'Throwback';
      const language = gl === 'PH' ? 'Tagalog' : 'English';
      const second = [
        'trending tiktok',
        'opm tiktok',
        'popular movie',
        'tagalog movie theme',
        'classic throwback',
        'opm throwback',
      ].some((part) => query.includes(part));
      const prefix = `${category} ${language} ${second ? 'B' : 'A'}`;
      return route.fulfill({
        status: 200,
        headers: { ...corsHeaders, 'content-type': 'application/json' },
        body: JSON.stringify(ytMusicResponse(prefix)),
      });
    }
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
});

test('Trending Radio shows three category cards on every viewport', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  await expect(
    page.getByText('Trending Radio', { exact: true }).first(),
  ).toBeAttached();
  for (const name of [
    'TikTok Dance Music',
    'Movie Music',
    'Throwback Viral Music',
  ]) {
    await expect(page.getByRole('button', { name }).first()).toBeAttached();
  }
  await expectNoHorizontalOverflow(page);
});

test('TikTok Dance Music filters language and opens a monthly collection', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  await tap(page.getByRole('button', { name: 'TikTok Dance Music' }).first());
  await expect(
    page.getByRole('heading', { name: 'TikTok Dance Music' }).first(),
  ).toBeVisible({ timeout: 30_000 });
  await expectNoHorizontalOverflow(page);

  for (const language of ['All Languages', 'English', 'Tagalog']) {
    await expect(
      page.getByRole('button', { name: language }).first(),
    ).toBeAttached();
  }

  await tap(page.getByRole('button', { name: 'English' }).first());
  const collection = page
    .getByRole('button', {
      name: new RegExp(`${monthName} ${year}, 24 tracks`),
    })
    .first();
  await expect(collection).toBeAttached();
  await tap(collection);

  await expect(
    page.getByRole('group', { name: /TikTok English A Song 0/ }).first(),
  ).toBeVisible({ timeout: 30_000 });

  const importButton = page
    .getByRole('button', { name: 'Fast Import to Library' })
    .first();
  await expect(importButton).toBeVisible();
  await tap(importButton);
  await expect(
    page.getByText(/Successfully imported/).first(),
  ).toBeVisible();
});

test('Movie Music opens the live current-month collection', async ({ page }) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  await tap(page.getByRole('button', { name: 'Movie Music' }).first());
  await expect(
    page.getByRole('heading', { name: 'Movie Music' }).first(),
  ).toBeVisible({ timeout: 30_000 });

  const collection = page
    .getByRole('button', {
      name: new RegExp(`Movie Music.*${monthName} ${year}, 48 tracks`),
    })
    .first();
  await expect(collection).toBeAttached();
  await tap(collection);

  await expect(
    page.getByRole('group', { name: /Movie English A Song 0/ }).first(),
  ).toBeVisible({ timeout: 30_000 });
  await expectNoHorizontalOverflow(page);
});

test('Year and month filters show the current period', async ({ page }) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  await tap(page.getByRole('button', { name: 'Movie Music' }).first());
  await expect(
    page.getByRole('heading', { name: 'Movie Music' }).first(),
  ).toBeVisible({ timeout: 30_000 });

  for (const filter of ['All Years', `${year}`, 'All Months', monthName]) {
    await expect(
      page.getByRole('button', { name: filter, exact: true }).first(),
    ).toBeAttached();
  }

  await tap(
    page.getByRole('button', { name: `${year}`, exact: true }).first(),
  );
  await tap(
    page.getByRole('button', { name: monthName, exact: true }).first(),
  );

  const collection = page
    .getByRole('button', {
      name: new RegExp(`Movie Music.*${monthName} ${year},`),
    })
    .first();
  await expect(collection).toBeAttached();
  await expectNoHorizontalOverflow(page);
});

test('Movie Music does not repeat TikTok Dance Music songs', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  await tap(page.getByRole('button', { name: 'Movie Music' }).first());
  await expect(
    page.getByRole('heading', { name: 'Movie Music' }).first(),
  ).toBeVisible({ timeout: 30_000 });

  await tap(page.getByRole('button', { name: 'English', exact: true }).first());
  const collection = page
    .getByRole('button', {
      name: new RegExp(`${monthName} ${year},`),
    })
    .first();
  await expect(collection).toBeAttached();
  await tap(collection);

  await expect(
    page.getByRole('group', { name: /Movie English A Song 0/ }).first(),
  ).toBeVisible({ timeout: 30_000 });
  await expect(
    page.getByRole('group', { name: /TikTok English A Song 0/ }),
  ).toHaveCount(0);
  await expectNoHorizontalOverflow(page);
});
