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
  // dashboard renders its offline curated radio stations.
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
});

test('radio card adds to library and can undo on every viewport', async ({
  page,
  viewport,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  const addButton = page
    .getByRole('button', { name: 'Add to your library' })
    .first();
  await expect(addButton).toBeVisible();

  const box = await addButton.boundingBox();
  expect(box).not.toBeNull();
  expect(box!.x).toBeGreaterThanOrEqual(0);
  expect(box!.x + box!.width).toBeLessThanOrEqual((viewport?.width ?? 0) + 1);

  const { scrollWidth, innerWidth } = await page.evaluate(() => ({
    scrollWidth: document.documentElement.scrollWidth,
    innerWidth: window.innerWidth,
  }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth + 1);

  await tap(addButton);

  const removeButton = page
    .getByRole('button', { name: 'Remove from your library' })
    .first();
  await expect(removeButton).toBeVisible();
  await expect(removeButton).toBeEnabled();

  await tap(removeButton);

  const undoButton = page.getByRole('button', { name: 'Undo' });
  await expect(undoButton).toBeVisible();
  const undoBox = await undoButton.boundingBox();
  expect(undoBox).not.toBeNull();
  // Floating snackbar leaves a gap from the bottom edge instead of sitting flush.
  expect(undoBox!.y + undoBox!.height).toBeLessThanOrEqual(
    (viewport?.height ?? 0) - 8,
  );
  // Undo must auto-hide after the default 4 second window instead of lingering.
  await expect(undoButton).toBeHidden({ timeout: 8_000 });

  await expect(
    page.getByRole('button', { name: 'Add to your library' }).first(),
  ).toBeVisible();
  await expect(
    page.getByRole('button', { name: 'Remove from your library' }),
  ).toHaveCount(0);
});
