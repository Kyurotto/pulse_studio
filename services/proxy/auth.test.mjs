import { test } from 'node:test';
import assert from 'node:assert/strict';

import { createTokenVerifier } from './auth.mjs';

function okResponse(localId) {
  return new Response(JSON.stringify({ users: [{ localId }] }), {
    status: 200,
    headers: { 'Content-Type': 'application/json' },
  });
}

test('token verifier caches successful lookups until TTL expires', async () => {
  let now = 1_000_000;
  let calls = 0;
  const verify = createTokenVerifier({
    apiKey: 'test-key',
    cacheTtlMs: 300_000,
    now: () => now,
    fetchImpl: async () => {
      calls++;
      return okResponse('uid-1');
    },
  });

  assert.deepEqual(await verify('token-a'), { uid: 'uid-1' });
  assert.deepEqual(await verify('token-a'), { uid: 'uid-1' });
  assert.equal(calls, 1);

  assert.deepEqual(await verify('token-b'), { uid: 'uid-1' });
  assert.equal(calls, 2);

  now += 300_000;
  assert.deepEqual(await verify('token-a'), { uid: 'uid-1' });
  assert.equal(calls, 3);
});

test('token verifier does not cache failures', async () => {
  let calls = 0;
  const verify = createTokenVerifier({
    apiKey: 'test-key',
    fetchImpl: async () => {
      calls++;
      return new Response('{}', { status: 400 });
    },
  });

  assert.deepEqual(await verify('bad'), { error: 'invalid_token' });
  assert.deepEqual(await verify('bad'), { error: 'invalid_token' });
  assert.equal(calls, 2);
});

test('token verifier shares cached lookups across verifiers', async () => {
  const backing = new Map();
  let sets = 0;
  const sharedCache = {
    async get(key) {
      return backing.get(key) ?? null;
    },
    async set(key, uid) {
      sets++;
      backing.set(key, uid);
    },
  };
  let calls = 0;
  const make = () =>
    createTokenVerifier({
      apiKey: 'test-key',
      sharedCache,
      fetchImpl: async () => {
        calls++;
        return okResponse('uid-9');
      },
    });

  assert.deepEqual(await make()('token-x'), { uid: 'uid-9' });
  assert.deepEqual(await make()('token-x'), { uid: 'uid-9' });
  assert.equal(calls, 1);
  assert.equal(sets, 1);
});

test('token verifier reports auth_unavailable without an API key', async () => {
  const verify = createTokenVerifier({
    apiKey: '',
    fetchImpl: async () => {
      throw new Error('must not be called');
    },
  });
  assert.deepEqual(await verify('token'), { error: 'auth_unavailable' });
});

test('token verifier maps upstream 5xx to auth_unavailable', async () => {
  const verify = createTokenVerifier({
    apiKey: 'test-key',
    fetchImpl: async () => new Response('{}', { status: 503 }),
  });
  assert.deepEqual(await verify('token'), { error: 'auth_unavailable' });
});
