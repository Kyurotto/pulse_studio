import { expect, test, type Locator } from '@playwright/test';

async function enableFlutterSemantics(page: import('@playwright/test').Page) {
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
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
});

test('New Releases radio behaves like other radios on every viewport', async ({
  page,
  viewport,
  baseURL,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  const chip = page.getByRole('checkbox', { name: 'New Releases' }).first();
  await expect(chip).toBeVisible({ timeout: 60_000 });
  await expect(page.getByText('New Releases Radio').first()).toBeVisible();

  const chipBox = await chip.boundingBox();
  expect(chipBox).not.toBeNull();
  expect(chipBox!.x).toBeGreaterThanOrEqual(0);
  expect(chipBox!.x + chipBox!.width).toBeLessThanOrEqual(
    (viewport?.width ?? 0) + 1,
  );

  const { scrollWidth, innerWidth } = await page.evaluate(() => ({
    scrollWidth: document.documentElement.scrollWidth,
    innerWidth: window.innerWidth,
  }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth + 1);

  // Tapping the chip opens the station with the same controls as other radios.
  await tap(chip);
  await expect(page.getByText(/songs •/).first()).toBeVisible({
    timeout: 30_000,
  });
  await expect(
    page.getByRole('button', { name: 'Download all' }),
  ).toBeVisible({
    timeout: 30_000,
  });
  await expect(
    page.getByRole('button', { name: 'Download song' }).first(),
  ).toBeVisible();
  expect(baseURL).toBeTruthy();
  expect(page.url()).toBe(new URL('/', baseURL!).toString());
});
