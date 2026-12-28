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

  await page.addInitScript(() => {
    const store: Record<string, unknown> = {
      pulse_web_app_settings_v1: [
        { key: 'auth_persist_session', value: '1' },
        { key: 'desktop_library_collapsed', value: 'false' },
        { key: 'dashboard_category', value: 'All' },
      ],
      pulse_web_users_v1: [
        {
          id: 'e2e-user',
          email: 'e2e-dashboard@example.com',
          display_name: 'E2E Listener',
          photo_url: null,
          role: 'user',
          auth_provider: 'password',
          password_hash: null,
          backup_email: null,
          phone_number: null,
          created_at: 1000,
          last_login_at: 1000,
        },
      ],
      pulse_web_user_sessions_v1: [{ user_id: 'e2e-user', saved_at: 1000 }],
    };
    for (const [key, value] of Object.entries(store)) {
      window.localStorage.setItem(key, JSON.stringify(value));
    }
  });
});

test('Signed-in launch lands on Dashboard/Home across mobile, tablet and desktop', async ({
  page,
}) => {
  await page.goto('/');
  await enableFlutterSemantics(page);

  // Confirm the seeded account session was restored rather than falling back to Guest Mode.
  await expect(page.getByRole('button', { name: 'Login', exact: true })).toHaveCount(0);
  await page.getByRole('button', { name: 'Open menu', exact: true }).click({ force: true });
  await expect(page.getByRole('button', { name: /E2E Listener/ })).toBeVisible();
  await page.getByRole('button', { name: 'Dismiss', exact: true }).click({ force: true });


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
