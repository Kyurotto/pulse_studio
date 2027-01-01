// Executable self-check for the Apps Script password-reset backend guards.
//
// Loads the real Code.gs into a vm context with small Google Apps Script
// shims, then exercises the request -> verify -> complete flow for the
// same-UID, different-UID, missing-UID, and no-token (local-only) cases.
//
// Run with: node --test apps_script/code.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createHmac, randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const SOURCE = readFileSync(
  fileURLToPath(new URL('./Code.gs', import.meta.url)),
  'utf8',
);

const TOKENS = {
  'token-a': { localId: 'uid-a', email: 'user@gmail.com' },
  'token-b': { localId: 'uid-b', email: 'user@gmail.com' },
  'token-other': { localId: 'uid-c', email: 'other@gmail.com' },
};

function loadBackend({ fetchResponse } = {}) {
  const store = new Map();
  const emails = [];
  const props = {
    getProperty: (key) => (store.has(key) ? store.get(key) : null),
    setProperty: (key, value) => store.set(key, String(value)),
    deleteProperty: (key) => store.delete(key),
    getProperties: () => Object.fromEntries(store),
  };
  const sandbox = {
    console,
    JSON,
    Object,
    Number,
    String,
    Array,
    Date,
    Math,
    RegExp,
    parseInt,
    Utilities: {
      DigestAlgorithm: { SHA_256: 'SHA_256' },
      getUuid: () => randomUUID(),
      computeDigest: (_alg, value) =>
        [...createHash('sha256').update(String(value)).digest()],
      computeHmacSha256Signature: (value, secret) =>
        [...createHmac('sha256', String(secret)).update(String(value)).digest()],
    },
    PropertiesService: { getScriptProperties: () => props },
    LockService: {
      getScriptLock: () => ({ tryLock: () => true, releaseLock: () => {} }),
    },
    MailApp: {
      getRemainingDailyQuota: () => 10,
      sendEmail: (message) => emails.push(message),
    },
    UrlFetchApp: {
      fetch: (_url, options) => {
        if (fetchResponse) return fetchResponse(options);
        const body = JSON.parse(options.payload);
        const user = TOKENS[body.idToken];
        return {
          getResponseCode: () => (user ? 200 : 400),
          getContentText: () =>
            JSON.stringify(user ? { users: [user] } : { error: {} }),
        };
      },
    },
  };
  vm.createContext(sandbox);
  vm.runInContext(SOURCE, sandbox);
  return { ctx: sandbox, emails };
}

function requestCode(ctx, emails, email, idToken) {
  const body = { email };
  if (idToken) body.idToken = idToken;
  const before = emails.length;
  const result = ctx.handleRequest_(body);
  assert.equal(result.success, true, JSON.stringify(result));
  assert.equal(emails.length, before + 1);
  const match = emails.at(-1).body.match(/\b(\d{6})\b/);
  assert.ok(match, 'OTP is present in the email body');
  return { requestId: result.requestId, code: match[1] };
}

function verify(ctx, email, requestId, code, idToken) {
  const body = { email, requestId, code };
  if (idToken) body.idToken = idToken;
  return ctx.handleVerify_(body);
}

function complete(ctx, requestId, resetToken, idToken) {
  const body = { requestId, resetToken, newPassword: 'n3w-password' };
  if (idToken) body.idToken = idToken;
  return ctx.handleComplete_(body);
}

test('same UID can request, verify, and complete a reset', () => {
  const { ctx, emails } = loadBackend();
  const { requestId, code } = requestCode(
    ctx,
    emails,
    'user@gmail.com',
    'token-a',
  );
  const verified = verify(
    ctx,
    'user@gmail.com',
    requestId,
    code,
    'token-a',
  );
  assert.equal(verified.success, true, JSON.stringify(verified));
  const done = complete(ctx, requestId, verified.resetToken, 'token-a');
  assert.equal(done.success, true, JSON.stringify(done));
});

test('different UID is rejected at verify and at complete', () => {
  const { ctx, emails } = loadBackend();
  const { requestId, code } = requestCode(
    ctx,
    emails,
    'user@gmail.com',
    'token-a',
  );

  const wrongVerify = verify(
    ctx,
    'user@gmail.com',
    requestId,
    code,
    'token-b',
  );
  assert.equal(wrongVerify.success, false);
  assert.equal(wrongVerify.error, 'invalid_request');

  const verified = verify(ctx, 'user@gmail.com', requestId, code, 'token-a');
  assert.equal(verified.success, true, JSON.stringify(verified));

  const wrongComplete = complete(
    ctx,
    requestId,
    verified.resetToken,
    'token-b',
  );
  assert.equal(wrongComplete.success, false);
  assert.equal(wrongComplete.error, 'invalid_reset_token');
});

test('missing UID is rejected for a session created with a token', () => {
  const { ctx, emails } = loadBackend();
  const { requestId, code } = requestCode(
    ctx,
    emails,
    'user@gmail.com',
    'token-a',
  );

  const missingVerify = verify(ctx, 'user@gmail.com', requestId, code);
  assert.equal(missingVerify.success, false);
  assert.equal(missingVerify.error, 'invalid_request');

  const verified = verify(ctx, 'user@gmail.com', requestId, code, 'token-a');
  assert.equal(verified.success, true, JSON.stringify(verified));

  const missingComplete = complete(ctx, requestId, verified.resetToken);
  assert.equal(missingComplete.success, false);
  assert.equal(missingComplete.error, 'invalid_reset_token');
});

test('local-only no-token flow still succeeds end to end', () => {
  const { ctx, emails } = loadBackend();
  const { requestId, code } = requestCode(ctx, emails, 'local@gmail.com');
  const verified = verify(ctx, 'local@gmail.com', requestId, code);
  assert.equal(verified.success, true, JSON.stringify(verified));
  const done = complete(ctx, requestId, verified.resetToken);
  assert.equal(done.success, true, JSON.stringify(done));
});

test('Identity Toolkit 429 and 503 map to auth_unavailable, 400 stays invalid_token', () => {
  for (const status of [429, 503]) {
    const { ctx } = loadBackend({
      fetchResponse: () => ({
        getResponseCode: () => status,
        getContentText: () => '{}',
      }),
    });
    assert.equal(ctx.verifyIdToken_('token-a').error, 'auth_unavailable');
    assert.equal(ctx.callerError_('auth_unavailable').error, 'auth_unavailable');
  }
  const { ctx } = loadBackend({
    fetchResponse: () => ({
      getResponseCode: () => 400,
      getContentText: () => '{}',
    }),
  });
  assert.equal(ctx.verifyIdToken_('bad-token').error, 'invalid_token');
  assert.equal(ctx.callerError_('invalid_token').error, 'invalid_token');
});
