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

const year = new Date().getFullYear();

test.beforeEach(async ({ page }) => {
  // Keep E2E deterministic: block Firebase auth/YouTube/catalog traffic so the
  // dashboard renders its offline curated stations.
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
});

test('TikTok Trending Radio shows the current year station on every viewport', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  const heading = page
    .getByText('TikTok Trending Radio', { exact: true })
    .first();
  await expect(heading).toBeAttached();
  const currentCard = page
    .getByRole('group', { name: new RegExp(`TikTok ${year}`) })
    .first();
  await expect(currentCard).toBeAttached();

  const { scrollWidth, innerWidth } = await page.evaluate(() => ({
    scrollWidth: document.documentElement.scrollWidth,
    innerWidth: window.innerWidth,
  }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth + 1);
});

test('TikTok Trending station opens curated tracks and adds to the Library', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  const card = page
    .getByRole('group', { name: new RegExp(`TikTok ${year}`) })
    .first();
  await expect(card).toBeAttached();
  await tap(card);

  await expect(
    page.getByRole('group', { name: /Golden/ }).first(),
  ).toBeVisible({ timeout: 30_000 });

  const importButton = page
    .getByRole('button', { name: 'Fast Import to Library' })
    .first();
  await expect(importButton).toBeVisible();
  await tap(importButton);

  await expect(
    page
      .getByText(new RegExp(`Successfully imported "TikTok Trending Sounds ${year}"`))
      .first(),
  ).toBeVisible();
});
