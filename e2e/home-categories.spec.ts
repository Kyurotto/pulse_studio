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

test.beforeEach(async ({ page }) => {
  // Keep E2E deterministic: block Firebase auth/YouTube/catalog traffic.
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
});

test('Home keeps only music categories across mobile, tablet and desktop', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  await expect(page.getByRole('checkbox', { name: 'All' }).first()).toBeVisible();
  await expect(page.getByRole('checkbox', { name: 'Music' }).first()).toBeVisible();
  // Podcasts/Audiobooks have no data source yet; keep their chips out of Home.
  await expect(page.getByRole('checkbox', { name: 'Podcasts' })).toHaveCount(0);
  await expect(page.getByRole('checkbox', { name: 'Audiobooks' })).toHaveCount(0);
  await expect(page.getByText('Popular Radio', { exact: true }).first()).toBeAttached();

  const { scrollWidth, innerWidth } = await page.evaluate(() => ({
    scrollWidth: document.documentElement.scrollWidth,
    innerWidth: window.innerWidth,
  }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth + 1);
});
