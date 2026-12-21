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

test.beforeEach(async ({ page }) => {
  // Keep E2E deterministic: block Firebase auth/YouTube/catalog traffic so the
  // dashboard renders its offline catalog and curated New Releases fallback.
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
});

test('Home shows the New Releases Radio row between Popular and Recommended with a quick pill', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  const popular = page.getByText('Popular Radio', { exact: true }).first();
  const newReleases = page
    .getByText('New Releases Radio', { exact: true })
    .first();
  const recommended = page
    .getByText('Recommended Stations', { exact: true })
    .first();
  const pill = page.getByRole('checkbox', { name: 'New Releases' }).first();

  await expect(popular).toBeAttached();
  await expect(newReleases).toBeAttached();
  await expect(recommended).toBeAttached();
  await expect(pill).toBeVisible();

  const [popularBox, newReleasesBox, recommendedBox] = await Promise.all([
    popular.boundingBox(),
    newReleases.boundingBox(),
    recommended.boundingBox(),
  ]);
  expect(popularBox).not.toBeNull();
  expect(newReleasesBox).not.toBeNull();
  expect(recommendedBox).not.toBeNull();
  expect(newReleasesBox!.y).toBeGreaterThan(popularBox!.y);
  expect(newReleasesBox!.y).toBeLessThan(recommendedBox!.y);

  // The row fits the viewport width on every project (mobile/tablet/desktop).
  const { scrollWidth, innerWidth } = await page.evaluate(() => ({
    scrollWidth: document.documentElement.scrollWidth,
    innerWidth: window.innerWidth,
  }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth + 1);
});

test('New Releases quick pill opens the station with its tracks', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  const pill = page.getByRole('checkbox', { name: 'New Releases' }).first();
  await expect(pill).toBeVisible();
  await tap(pill);

  await expect(
    page.getByRole('group', { name: /Makasarili Malambing/ }).first(),
  ).toBeVisible({ timeout: 30_000 });
});
