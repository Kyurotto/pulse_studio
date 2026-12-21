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

async function openAppsAndDevices(page: Page) {
  await tap(page.getByRole('button', { name: 'Open menu' }));
  await tap(page.getByRole('button', { name: 'Settings and privacy' }));

  for (const category of [
    'Content and display',
    'Playback',
    'Data-saving and offline',
    'Media quality',
  ]) {
    await expect(
      page.getByRole('button', { name: new RegExp(`^${category}`) }),
    ).toBeVisible();
  }

  await tap(page.getByRole('button', { name: /^Apps and devices/ }));
  await expect(
    page.getByText('Device management', { exact: true }).first(),
  ).toBeVisible();
  await expect(page.getByText(/Paired devices/).first()).toBeVisible();
  await expect(page.getByText(/No paired devices/).first()).toBeVisible();
}

const spotifyConnectSwitch = (page: Page) =>
  page.getByRole('switch', {
    name: /^Spotify Connect control\s+Lets nearby devices on your local Wi-Fi or ethernet control playback here, and lets this device control them\.$/,
  });

const localDeviceVisibilitySwitch = (page: Page) =>
  page.getByRole('switch', {
    name: /^Local device visibility\s+Advertises this device on your local Wi-Fi or ethernet so nearby devices can find it\.$/,
  });

const localAudioSwitch = (page: Page) =>
  page.getByRole('switch', {
    name: /^Local audio files\s+Lets you add tracks from this device to Your Library\.$/,
  });

test.beforeEach(async ({ page }) => {
  // Keep E2E deterministic: only app assets and the Flutter Firebase JS module
  // may load; Firebase auth/YouTube/Firestore requests are blocked.
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    const allowed =
      url.hostname === '127.0.0.1' ||
      (url.hostname === 'www.gstatic.com' &&
        url.pathname.startsWith('/firebasejs/'));
    return allowed ? route.continue() : route.abort();
  });
});

test('Apps and devices owns Local audio files and the toggle persists', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);
  await openAppsAndDevices(page);

  const spotifyConnect = spotifyConnectSwitch(page);
  await expect(spotifyConnect).toBeVisible();
  await expect(spotifyConnect).toBeInViewport();
  await expect(spotifyConnect).toHaveAttribute('aria-checked', 'true');
  await tap(spotifyConnect);
  await expect(spotifyConnect).toHaveAttribute('aria-checked', 'false');

  const localVisibility = localDeviceVisibilitySwitch(page);
  await expect(localVisibility).toBeVisible();
  await expect(localVisibility).toBeInViewport();
  await expect(localVisibility).toHaveAttribute('aria-checked', 'false');
  await tap(localVisibility);
  await expect(localVisibility).toHaveAttribute('aria-checked', 'true');

  const toggle = localAudioSwitch(page);
  await expect(toggle).toBeVisible();
  await expect(toggle).toBeInViewport();
  await expect(toggle).toHaveAttribute('aria-checked', 'true');

  await tap(toggle);
  await expect(toggle).toHaveAttribute('aria-checked', 'false');

  // Let the async LocalDatabase writes finish before reloading.
  await page.waitForTimeout(800);
  await page.reload();
  await enableFlutterSemantics(page);
  await openAppsAndDevices(page);
  await expect(localAudioSwitch(page)).toHaveAttribute('aria-checked', 'false');
  await expect(localDeviceVisibilitySwitch(page)).toHaveAttribute(
    'aria-checked',
    'true',
  );
  await expect(spotifyConnectSwitch(page)).toHaveAttribute(
    'aria-checked',
    'false',
  );
});
