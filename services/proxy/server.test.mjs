import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';

import { createApp } from './server.mjs';

async function start(options) {
  const server = createServer(createApp(options));
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

test('GET /healthz returns ok', async () => {
  const app = await start();
  try {
    const res = await fetch(`${app.baseUrl}/healthz`);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.status, 'ok');
  } finally {
    await app.close();
  }
});

test('proxy forwards allowlisted provider query and returns JSON', async () => {
  const calls = [];
  const app = await start({
    fetchImpl: async (url) => {
      calls.push(url.toString());
      return jsonResponse({ resultCount: 1, results: [{ trackName: 'Song' }] });
    },
  });
  try {
    const res = await fetch(
      `${app.baseUrl}/proxy/itunes?q=opm%20hits&limit=5`,
    );
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.results[0].trackName, 'Song');
    assert.match(calls[0], /^https:\/\/itunes\.apple\.com\/search\?/);
    assert.match(calls[0], /term=opm\+hits/);
    assert.match(calls[0], /limit=5/);
  } finally {
    await app.close();
  }
});

test('rejects unknown providers and missing queries', async () => {
  const app = await start({ fetchImpl: async () => jsonResponse({}) });
  try {
    assert.equal((await fetch(`${app.baseUrl}/proxy/unknown?q=x`)).status, 404);
    assert.equal((await fetch(`${app.baseUrl}/proxy/itunes`)).status, 400);
    assert.equal((await fetch(`${app.baseUrl}/proxy/itunes?q=x`, { method: 'POST' })).status, 405);
  } finally {
    await app.close();
  }
});

test('invalid bearer token is rejected with 401', async () => {
  const app = await start({
    verifyToken: async () => ({ error: 'invalid_token' }),
    fetchImpl: async () => jsonResponse({}),
  });
  try {
    const res = await fetch(`${app.baseUrl}/proxy/itunes?q=x`, {
      headers: { Authorization: 'Bearer bad' },
    });
    assert.equal(res.status, 401);
    assert.equal((await res.json()).error, 'invalid_token');
  } finally {
    await app.close();
  }
});

test('per-user rate limit returns 429 with Retry-After', async () => {
  let now = 1_000_000;
  const app = await start({
    verifyToken: async () => ({ uid: 'user-1' }),
    fetchImpl: async () => jsonResponse({ ok: true }),
    ipLimit: 100,
    userLimit: 2,
    now: () => now,
  });
  try {
    const headers = { Authorization: 'Bearer good' };
    const url = `${app.baseUrl}/proxy/deezer?q=x`;
    assert.equal((await fetch(url, { headers })).status, 200);
    assert.equal((await fetch(url, { headers })).status, 200);
    const third = await fetch(url, { headers });
    assert.equal(third.status, 429);
    assert.equal(third.headers.get('retry-after'), '60');

    now += 60_000;
    assert.equal((await fetch(url, { headers })).status, 200);
  } finally {
    await app.close();
  }
});

test('per-IP rate limit applies to anonymous requests', async () => {
  let now = 1_000_000;
  const app = await start({
    fetchImpl: async () => jsonResponse({ ok: true }),
    ipLimit: 1,
    userLimit: 100,
    now: () => now,
  });
  try {
    const url = `${app.baseUrl}/proxy/saavn?q=x`;
    const headers = { 'x-forwarded-for': '203.0.113.9' };
    assert.equal((await fetch(url, { headers })).status, 200);
    assert.equal((await fetch(url, { headers })).status, 429);
  } finally {
    await app.close();
  }
});

test('itunes search accepts entity and country options', async () => {
  const calls = [];
  const app = await start({
    fetchImpl: async (url) => {
      calls.push(url.toString());
      return jsonResponse({ results: [] });
    },
  });
  try {
    const url = `${app.baseUrl}/proxy/itunes?q=opm&limit=300&entity=album&country=ph`;
    assert.equal((await fetch(url)).status, 200);
    assert.match(calls[0], /entity=album/);
    assert.match(calls[0], /country=PH/);
    assert.match(calls[0], /limit=50/);

    const bad = await fetch(`${app.baseUrl}/proxy/itunes?q=opm&entity=bogus`);
    assert.equal(bad.status, 400);
    assert.equal((await bad.json()).error, 'invalid_entity');

    const badCountry = await fetch(`${app.baseUrl}/proxy/itunes?q=opm&country=PHL`);
    assert.equal(badCountry.status, 400);
    assert.equal((await badCountry.json()).error, 'invalid_country');
  } finally {
    await app.close();
  }
});

test('itunes lookup forwards id, entity, country, and limit', async () => {
  const calls = [];
  const app = await start({
    fetchImpl: async (url) => {
      calls.push(url.toString());
      return jsonResponse({ results: [] });
    },
  });
  try {
    const url = `${app.baseUrl}/proxy/itunes/lookup?id=123,456&entity=song&country=PH&limit=30`;
    const res = await fetch(url);
    assert.equal(res.status, 200);
    assert.match(calls[0], /^https:\/\/itunes\.apple\.com\/lookup\?/);
    assert.match(calls[0], /id=123%2C456/);
    assert.match(calls[0], /entity=song/);
    assert.match(calls[0], /country=PH/);
    assert.match(calls[0], /limit=30/);

    assert.equal((await fetch(`${app.baseUrl}/proxy/itunes/lookup?id=abc`)).status, 400);
    assert.equal((await fetch(`${app.baseUrl}/proxy/itunes/lookup`)).status, 400);
  } finally {
    await app.close();
  }
});

test('circuit breaker opens after repeated provider failures', async () => {
  let now = 1_000_000;
  let calls = 0;
  const app = await start({
    fetchImpl: async () => {
      calls++;
      throw new Error('upstream down');
    },
    breakerOptions: { failureThreshold: 3, cooldownMs: 30_000 },
    now: () => now,
    ipLimit: 100,
  });
  try {
    const url = `${app.baseUrl}/proxy/itunes?q=x`;
    for (let i = 0; i < 3; i++) {
      assert.equal((await fetch(url)).status, 502);
    }
    const open = await fetch(url);
    assert.equal(open.status, 503);
    assert.equal((await open.json()).error, 'provider_unavailable');
    assert.equal(calls, 3);

    now += 30_000;
    assert.equal((await fetch(url)).status, 502);
    assert.equal(calls, 4);
  } finally {
    await app.close();
  }
});

test('provider outage keeps healthz up and recovers after cooldown', async () => {
  let now = 2_000_000;
  let down = true;
  let calls = 0;
  const app = await start({
    fetchImpl: async () => {
      calls++;
      if (down) throw new Error('upstream outage');
      return new Response(JSON.stringify({ results: [] }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      });
    },
    breakerOptions: { failureThreshold: 2, cooldownMs: 30_000 },
    now: () => now,
    ipLimit: 100,
  });
  try {
    const url = `${app.baseUrl}/proxy/itunes?q=test`;
    assert.equal((await fetch(url)).status, 502);
    assert.equal((await fetch(url)).status, 502);
    const open = await fetch(url);
    assert.equal(open.status, 503);
    assert.equal((await open.json()).error, 'provider_unavailable');

    // Proxy health stays green while the upstream is down.
    const health = await fetch(`${app.baseUrl}/healthz`);
    assert.equal(health.status, 200);
    assert.equal((await health.json()).status, 'ok');
    assert.equal(calls, 2);

    // Provider comes back; after the cooldown the breaker closes again.
    down = false;
    now += 30_000;
    assert.equal((await fetch(url)).status, 200);
    assert.equal((await fetch(url)).status, 200);
    assert.equal(calls, 4);
  } finally {
    await app.close();
  }
});

test('X-Forwarded-For spoofing leftmost entries cannot bypass per-IP limit', async () => {
  const app = await start({
    fetchImpl: async () => jsonResponse({ ok: true }),
    ipLimit: 1,
    userLimit: 100,
    trustProxyHops: 1,
  });
  try {
    const url = `${app.baseUrl}/proxy/itunes?q=x`;
    assert.equal(
      (await fetch(url, { headers: { 'x-forwarded-for': '1.1.1.1, 203.0.113.9' } })).status,
      200,
    );
    assert.equal(
      (await fetch(url, { headers: { 'x-forwarded-for': '2.2.2.2, 203.0.113.9' } })).status,
      429,
    );
  } finally {
    await app.close();
  }
});

test('default configuration ignores X-Forwarded-For completely', async () => {
  const app = await start({
    fetchImpl: async () => jsonResponse({ ok: true }),
    ipLimit: 1,
    userLimit: 100,
  });
  try {
    const url = `${app.baseUrl}/proxy/itunes?q=x`;
    assert.equal(
      (await fetch(url, { headers: { 'x-forwarded-for': '198.51.100.1' } })).status,
      200,
    );
    assert.equal(
      (await fetch(url, { headers: { 'x-forwarded-for': '198.51.100.2' } })).status,
      429,
    );
  } finally {
    await app.close();
  }
});

test('trustProxyHops=0 ignores X-Forwarded-For completely', async () => {
  const app = await start({
    fetchImpl: async () => jsonResponse({ ok: true }),
    ipLimit: 1,
    userLimit: 100,
    trustProxyHops: 0,
  });
  try {
    const url = `${app.baseUrl}/proxy/itunes?q=x`;
    assert.equal(
      (await fetch(url, { headers: { 'x-forwarded-for': '198.51.100.1' } })).status,
      200,
    );
    assert.equal(
      (await fetch(url, { headers: { 'x-forwarded-for': '198.51.100.2' } })).status,
      429,
    );
  } finally {
    await app.close();
  }
});

test('body read failures record circuit breaker failures and open breaker', async () => {
  let calls = 0;
  const app = await start({
    fetchImpl: async () => {
      calls++;
      return {
        ok: true,
        text: async () => {
          throw new Error('body truncated');
        },
      };
    },
    breakerOptions: { failureThreshold: 3, cooldownMs: 30_000 },
    ipLimit: 100,
  });
  try {
    const url = `${app.baseUrl}/proxy/itunes?q=x`;
    for (let i = 0; i < 3; i++) {
      assert.equal((await fetch(url)).status, 502);
    }
    const open = await fetch(url);
    assert.equal(open.status, 503);
    assert.equal((await open.json()).error, 'provider_unavailable');
    assert.equal(calls, 3);
  } finally {
    await app.close();
  }
});

test('FixedWindowLimiter prunes expired entries even after renewing the first key', async () => {
  const { FixedWindowLimiter } = await import('./rate_limiter.mjs');
  let now = 0;
  const limiter = new FixedWindowLimiter({
    limit: 5,
    windowMs: 1000,
    now: () => now,
  });
  for (let i = 0; i < 10_000; i++) {
    limiter.check(`k-${i}`);
  }
  now = 1001;
  limiter.check('k-0');
  limiter.check('k-new');
  assert.equal(limiter.windows.size, 2);
});

test('CORS handles preflight and enforces comma-separated origin allowlist', async () => {
  const app = await start({
    fetchImpl: async () => jsonResponse({ ok: true }),
    corsOrigin: 'https://app.example.com, http://127.0.0.1:4173',
  });
  try {
    const preflight = await fetch(`${app.baseUrl}/proxy/itunes?q=x`, {
      method: 'OPTIONS',
      headers: { Origin: 'https://app.example.com' },
    });
    assert.equal(preflight.status, 204);
    assert.equal(
      preflight.headers.get('access-control-allow-origin'),
      'https://app.example.com',
    );
    assert.equal(preflight.headers.get('vary'), 'Origin');

    const denied = await fetch(`${app.baseUrl}/proxy/itunes?q=x`, {
      headers: { Origin: 'https://evil.example.com' },
    });
    assert.equal(denied.status, 200);
    assert.equal(denied.headers.get('access-control-allow-origin'), null);
  } finally {
    await app.close();
  }
});
