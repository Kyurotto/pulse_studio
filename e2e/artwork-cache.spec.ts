import { expect, test } from '@playwright/test';

// 1x1 transparent PNG.
const png = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
  'base64',
);
const artworkHost = /mzstatic\.com|scdn\.co|ytimg\.com|dzcdn\.net|saavncdn\.com|googleusercontent\.com|unsplash\.com/;

test('artwork is downloaded once and served from cache after a reload', async ({
  page,
}) => {
  const requested: string[] = [];
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    if (artworkHost.test(url.hostname)) {
      requested.push(url.href);
      return route.fulfill({
        contentType: 'image/png',
        headers: { 'access-control-allow-origin': '*' },
        body: png,
      });
    }
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
  const cachedCount = () =>
    page.evaluate(
      async () => (await (await caches.open('pulse-artwork-v1')).keys()).length,
    );

  await page.goto('/');
  await expect.poll(() => requested.length, { timeout: 60_000 }).toBeGreaterThan(0);
  await expect.poll(cachedCount).toBeGreaterThan(0);
  await page.waitForTimeout(3_000);
  const firstLoad = new Set(requested);

  requested.length = 0;
  await page.reload();
  await page.waitForTimeout(10_000);

  expect(requested.filter((url) => firstLoad.has(url))).toEqual([]);
});
