import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { createServer as createNetServer } from 'node:net';

import { CacheRefreshWorker } from './cache_refresh_worker.mjs';
import { createApp } from './server.mjs';
import { RedisJsonCache } from './redis_cache.mjs';
import { RedisClient } from './redis_client.mjs';
import { RedisQueue } from './redis_queue.mjs';
import {
  FallbackLimiter,
  RedisFixedWindowLimiter,
} from './redis_rate_limiter.mjs';
import { RedisTokenCache } from './redis_token_cache.mjs';

function bulk(value) {
  if (value === null) return '$-1\r\n';
  const text = String(value);
  return `$${Buffer.byteLength(text)}\r\n${text}\r\n`;
}

function parseCommand(input) {
  if (!input.startsWith('*')) return null;
  let pos = input.indexOf('\r\n');
  if (pos === -1) return null;
  const count = Number(input.slice(1, pos));
  pos += 2;
  const args = [];
  for (let i = 0; i < count; i++) {
    if (input[pos] !== '$') return null;
    const end = input.indexOf('\r\n', pos);
    if (end === -1) return null;
    const length = Number(input.slice(pos + 1, end));
    const start = end + 2;
    if (input.length < start + length + 2) return null;
    args.push(input.slice(start, start + length));
    pos = start + length + 2;
  }
  return { args, rest: input.slice(pos) };
}

async function startFakeRedis() {
  const store = new Map();
  const sockets = new Set();
  const live = (key) => {
    const entry = store.get(key);
    if (!entry) return null;
    if (entry.expiresAt && entry.expiresAt <= Date.now()) {
      store.delete(key);
      return null;
    }
    return entry;
  };

  function handle(args) {
    const cmd = (args[0] ?? '').toUpperCase();
    if (cmd === 'AUTH' || cmd === 'SELECT') return '+OK\r\n';
    if (cmd === 'SET') {
      const [, key, value, ...options] = args;
      let nx = false;
      let px = null;
      for (let i = 0; i < options.length; i++) {
        const opt = options[i].toUpperCase();
        if (opt === 'NX') nx = true;
        if (opt === 'PX') px = Number(options[++i]);
      }
      if (nx && live(key)) return '$-1\r\n';
      store.set(key, { value, expiresAt: px ? Date.now() + px : null });
      return '+OK\r\n';
    }
    if (cmd === 'INCR') {
      const key = args[1];
      const entry = live(key);
      const next = Number(entry?.value ?? 0) + 1;
      store.set(key, {
        value: String(next),
        expiresAt: entry?.expiresAt ?? null,
      });
      return `:${next}\r\n`;
    }
    if (cmd === 'PEXPIRE') {
      const entry = live(args[1]);
      if (!entry) return ':0\r\n';
      entry.expiresAt = Date.now() + Number(args[2]);
      return ':1\r\n';
    }
    if (cmd === 'PTTL') {
      const entry = live(args[1]);
      if (!entry) return ':-2\r\n';
      if (!entry.expiresAt) return ':-1\r\n';
      return `:${Math.max(0, entry.expiresAt - Date.now())}\r\n`;
    }
    if (cmd === 'GET') {
      const entry = live(args[1]);
      return entry ? bulk(entry.value) : '$-1\r\n';
    }
    if (cmd === 'DEL') {
      let removed = 0;
      for (const key of args.slice(1)) {
        if (store.delete(key)) removed++;
      }
      return `:${removed}\r\n`;
    }
    if (cmd === 'LPUSH') {
      const key = args[1];
      const entry = live(key) ?? { list: [] };
      entry.list.unshift(args[2]);
      store.set(key, entry);
      return `:${entry.list.length}\r\n`;
    }
    if (cmd === 'RPOP') {
      const key = args[1];
      const entry = live(key);
      if (!entry || !Array.isArray(entry.list) || entry.list.length === 0) {
        return '$-1\r\n';
      }
      const value = entry.list.pop();
      if (entry.list.length === 0) store.delete(key);
      return bulk(value);
    }
    if (cmd === 'LLEN') {
      const entry = live(args[1]);
      return `:${Array.isArray(entry?.list) ? entry.list.length : 0}\r\n`;
    }
    return `-ERR unknown command '${cmd}'\r\n`;
  }

  const server = createNetServer((socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => {});
    let buffer = '';
    socket.on('data', (chunk) => {
      buffer += chunk.toString('utf8');
      while (true) {
        const parsed = parseCommand(buffer);
        if (!parsed) break;
        buffer = parsed.rest;
        socket.write(handle(parsed.args));
      }
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    url: `redis://127.0.0.1:${port}`,
    close: () =>
      new Promise((resolve) => {
        for (const socket of sockets) socket.destroy();
        server.close(resolve);
      }),
  };
}

async function startApp(options) {
  const server = createServer(createApp(options));
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

function jsonResponse(body) {
  return new Response(JSON.stringify(body), {
    status: 200,
    headers: { 'Content-Type': 'application/json' },
  });
}

test('redis client round-trips commands and token cache stores values', async () => {
  const redis = await startFakeRedis();
  const client = new RedisClient(redis.url);
  try {
    await client.set('k', 'v', { px: 10_000 });
    assert.equal(await client.get('k'), 'v');
    assert.equal(await client.set('k', 'other', { nx: true }), null);
    assert.equal(await client.get('k'), 'v');

    const cache = new RedisTokenCache(client, { prefix: 'tok:', ttlMs: 60_000 });
    assert.equal(await cache.get('abc'), null);
    await cache.set('abc', 'uid-1');
    assert.equal(await cache.get('abc'), 'uid-1');
    assert.ok((await client.pttl('tok:abc')) > 0);
  } finally {
    client.close();
    await redis.close();
  }
});

test('redis limiter shares counters across instances', async () => {
  const redis = await startFakeRedis();
  const a = new RedisClient(redis.url);
  const b = new RedisClient(redis.url);
  try {
    const la = new RedisFixedWindowLimiter({
      client: a,
      limit: 2,
      windowMs: 60_000,
      prefix: 'rl:',
    });
    const lb = new RedisFixedWindowLimiter({
      client: b,
      limit: 2,
      windowMs: 60_000,
      prefix: 'rl:',
    });
    assert.equal((await la.check('ip-1')).allowed, true);
    assert.equal((await lb.check('ip-1')).allowed, true);
    const third = await la.check('ip-1');
    assert.equal(third.allowed, false);
    assert.ok(third.retryAfterSeconds >= 1);
    assert.ok((await b.pttl('rl:ip-1')) > 0);
  } finally {
    a.close();
    b.close();
    await redis.close();
  }
});

test('two proxy instances share redis user limits', async () => {
  const redis = await startFakeRedis();
  const options = {
    redisUrl: redis.url,
    ipLimit: 100,
    userLimit: 2,
    verifyToken: async () => ({ uid: 'shared-user' }),
    fetchImpl: async () => jsonResponse({ ok: true }),
  };
  const one = await startApp(options);
  const two = await startApp(options);
  try {
    const headers = { Authorization: 'Bearer good' };
    const path = '/proxy/deezer?q=x';
    assert.equal((await fetch(one.baseUrl + path, { headers })).status, 200);
    assert.equal((await fetch(two.baseUrl + path, { headers })).status, 200);
    assert.equal((await fetch(one.baseUrl + path, { headers })).status, 429);
  } finally {
    await one.close();
    await two.close();
    await redis.close();
  }
});

test('redis outage falls back to in-memory limits', async () => {
  const redis = await startFakeRedis();
  const deadUrl = redis.url;
  await redis.close();

  const app = await startApp({
    redisUrl: deadUrl,
    ipLimit: 1,
    userLimit: 100,
    fetchImpl: async () => jsonResponse({ ok: true }),
  });
  try {
    const headers = { 'x-forwarded-for': '203.0.113.7' };
    const path = '/proxy/deezer?q=x';
    assert.equal((await fetch(app.baseUrl + path, { headers })).status, 200);
    assert.equal((await fetch(app.baseUrl + path, { headers })).status, 429);
  } finally {
    await app.close();
  }
});

test('redis json cache, queue, and refresh worker round-trip', async () => {
  const redis = await startFakeRedis();
  const client = new RedisClient(redis.url);
  try {
    const cache = new RedisJsonCache(client, { ttlMs: 60_000, now: () => 1000 });
    assert.equal(await cache.get('k'), null);
    await cache.set('k', '{"a":1}');
    assert.deepEqual(await cache.get('k'), {
      body: '{"a":1}',
      storedAt: 1000,
    });

    const queue = new RedisQueue(client);
    await queue.enqueue({ key: 'k', url: 'https://itunes.apple.com/search?term=x' });
    await queue.enqueue({ key: 'k2', url: 'https://itunes.apple.com/search?term=y' });
    assert.equal(await queue.length(), 2);
    const first = await queue.dequeue();
    assert.equal(first.key, 'k');
    assert.equal(await queue.length(), 1);

    const refreshed = [];
    const worker = new CacheRefreshWorker({
      queue,
      batchSize: 5,
      refresh: async (job) => {
        refreshed.push(job.key);
        await cache.set(job.key, `fresh:${job.key}`);
      },
    });
    assert.equal(await worker.runOnce(), 1);
    assert.deepEqual(refreshed, ['k2']);
    assert.equal(await queue.length(), 0);
    assert.equal((await cache.get('k2')).body, 'fresh:k2');
  } finally {
    client.close();
    await redis.close();
  }
});

test('proxy caches responses across instances and queues stale refresh', async () => {
  const redis = await startFakeRedis();
  let calls = 0;
  const options = {
    redisUrl: redis.url,
    cacheTtlMs: 60_000,
    cacheRefreshAfterMs: 0,
    refreshWorkerIntervalMs: 0,
    ipLimit: 100,
    fetchImpl: async () => {
      calls++;
      return jsonResponse({ results: [{ trackName: `call-${calls}` }] });
    },
  };
  const app = await startApp(options);
  const second = await startApp(options);
  const client = new RedisClient(redis.url);
  try {
    const path = '/proxy/itunes?q=hev%20abi&limit=5';
    const first = await fetch(app.baseUrl + path);
    assert.equal(first.status, 200);
    const firstBody = await first.json();
    assert.equal(firstBody.results[0].trackName, 'call-1');

    const cached = await fetch(second.baseUrl + path);
    assert.equal(cached.status, 200);
    assert.deepEqual(await cached.json(), firstBody);
    assert.equal(calls, 1);

    // A stale cache hit enqueues one refresh job for the worker.
    assert.equal(await client.llen('pulse:jobs'), 1);
    assert.ok((await client.get('cache:s:itunes:::5:hev abi')) !== null);
  } finally {
    client.close();
    await app.close();
    await second.close();
    await redis.close();
  }
});

test('redis outage skips cache and calls the provider directly', async () => {
  const redis = await startFakeRedis();
  const deadUrl = redis.url;
  await redis.close();
  let calls = 0;
  const app = await startApp({
    redisUrl: deadUrl,
    refreshWorkerIntervalMs: 0,
    ipLimit: 100,
    fetchImpl: async () => {
      calls++;
      return jsonResponse({ results: [] });
    },
  });
  try {
    assert.equal(
      (await fetch(`${app.baseUrl}/proxy/deezer?q=x`)).status,
      200,
    );
    assert.equal(
      (await fetch(`${app.baseUrl}/proxy/deezer?q=x`)).status,
      200,
    );
    assert.equal(calls, 2);
  } finally {
    await app.close();
  }
});

test('fallback limiter uses primary when healthy and fallback when it fails', async () => {
  let primaryCalls = 0;
  const primary = {
    async check() {
      primaryCalls++;
      return { allowed: true, retryAfterSeconds: 0 };
    },
  };
  const fallback = {
    async check() {
      return { allowed: false, retryAfterSeconds: 5 };
    },
  };
  const limiter = new FallbackLimiter({ primary, fallback });
  assert.deepEqual(await limiter.check('k'), {
    allowed: true,
    retryAfterSeconds: 0,
  });
  assert.equal(primaryCalls, 1);

  const broken = new FallbackLimiter({
    primary: {
      async check() {
        throw new Error('down');
      },
    },
    fallback,
  });
  assert.deepEqual(await broken.check('k'), {
    allowed: false,
    retryAfterSeconds: 5,
  });
});

test('redis client completes AUTH and SELECT before sending caller commands', async () => {
  const seen = [];
  const sockets = new Set();
  const server = createNetServer((socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    let authed = false;
    let selected = false;
    let buffer = '';
    socket.on('data', (chunk) => {
      buffer += chunk.toString('utf8');
      while (true) {
        const parsed = parseCommand(buffer);
        if (!parsed) break;
        buffer = parsed.rest;
        const cmd = parsed.args[0].toUpperCase();
        seen.push(parsed.args);
        if (cmd === 'AUTH') {
          setTimeout(() => {
            authed = true;
            socket.write('+OK\r\n');
          }, 20);
        } else if (cmd === 'SELECT') {
          if (!authed) return socket.write('-NOAUTH\r\n');
          selected = true;
          socket.write('+OK\r\n');
        } else if (!authed || !selected) {
          socket.write('-ERR out of order\r\n');
        } else {
          socket.write(bulk('pong'));
        }
      }
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const client = new RedisClient(`redis://alice:secret@127.0.0.1:${port}/2`);
  try {
    const [a, b] = await Promise.all([client.get('k1'), client.get('k2')]);
    assert.equal(a, 'pong');
    assert.equal(b, 'pong');
    assert.deepEqual(seen[0], ['AUTH', 'alice', 'secret']);
    assert.deepEqual(seen[1], ['SELECT', '2']);
    assert.deepEqual(seen[2], ['GET', 'k1']);
    assert.deepEqual(seen[3], ['GET', 'k2']);
  } finally {
    client.close();
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => server.close(resolve));
  }
});

test('redis client resets connection on timeout so pending slots never leak', async () => {
  const sockets = new Set();
  const server = createNetServer((socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    let buffer = '';
    socket.on('data', (chunk) => {
      buffer += chunk.toString('utf8');
      while (true) {
        const parsed = parseCommand(buffer);
        if (!parsed) break;
        buffer = parsed.rest;
        const key = parsed.args[1];
        if (key === 'fast') {
          socket.write(bulk('second'));
        }
        // 'slow' and 'silent*' intentionally never receive a reply.
      }
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const client = new RedisClient(`redis://127.0.0.1:${port}`, {
    commandTimeoutMs: 40,
  });
  try {
    await assert.rejects(() => client.get('slow'), /timeout/);
    assert.equal(client.pending.length, 0);
    await assert.rejects(() => Promise.all([
      client.get('silent-1'),
      client.get('silent-2'),
    ]), /timeout/);
    assert.equal(client.pending.length, 0);
    assert.equal(await client.get('fast'), 'second');
    assert.equal(client.pending.length, 0);
  } finally {
    client.close();
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => server.close(resolve));
  }
});

test('redis client close rejects pending commands immediately', async () => {
  const connections = new Set();
  const server = createNetServer((conn) => {
    connections.add(conn);
    conn.on('close', () => connections.delete(conn));
    conn.on('error', () => {});
    // Intentionally never reply so the command stays pending.
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const client = new RedisClient(`redis://127.0.0.1:${port}`, {
    commandTimeoutMs: 60_000,
  });
  try {
    const pending = client.get('never');
    while (client.pending.length === 0) {
      await new Promise((resolve) => setTimeout(resolve, 1));
    }
    client.close();
    await assert.rejects(pending, /closed/);
    assert.equal(client.pending.length, 0);
  } finally {
    client.close();
    for (const conn of connections) conn.destroy();
    await new Promise((resolve) => server.close(resolve));
  }
});

test('redis client decodes multi-byte UTF-8 bulk frames split across chunks', async () => {
  const expected = 'café 🎵 OPM';
  const frame = Buffer.from(bulk(expected), 'utf8');
  const splitAt = frame.indexOf(Buffer.from('🎵', 'utf8')) + 2;
  const sockets = new Set();
  const server = createNetServer((socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    let buffer = '';
    socket.on('data', (chunk) => {
      buffer += chunk.toString('utf8');
      while (true) {
        const parsed = parseCommand(buffer);
        if (!parsed) break;
        buffer = parsed.rest;
        socket.write(frame.subarray(0, splitAt));
        setTimeout(() => socket.write(frame.subarray(splitAt)), 10);
      }
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const client = new RedisClient(`redis://127.0.0.1:${port}`);
  try {
    assert.equal(await client.get('utf8'), expected);
  } finally {
    client.close();
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => server.close(resolve));
  }
});

test('redis client rejects malformed RESP bulk length', async () => {
  const sockets = new Set();
  const server = createNetServer((socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    socket.once('data', () => socket.write('$-5\r\n'));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const client = new RedisClient(`redis://127.0.0.1:${port}`);
  try {
    await assert.rejects(() => client.get('bad'), /protocol error/);
  } finally {
    client.close();
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => server.close(resolve));
  }
});
