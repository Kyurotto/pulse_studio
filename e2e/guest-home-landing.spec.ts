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
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
});

test('Guest launch stays on Home across mobile, tablet and desktop', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  // Home category chips and radio rows are unique to the Home tab.
  await expect(page.getByRole('checkbox', { name: 'All' }).first()).toBeVisible();
  await expect(page.getByRole('checkbox', { name: 'Music' }).first()).toBeVisible();
  await expect(page.getByText('Popular Radio', { exact: true }).first()).toBeAttached();

  const { scrollWidth, innerWidth } = await page.evaluate(() => ({
    scrollWidth: document.documentElement.scrollWidth,
    innerWidth: window.innerWidth,
  }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth + 1);
});
