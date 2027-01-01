// Backup/restore self-check. Run against the emulator:
//   cd test/firestore && npx firebase emulators:exec --only firestore \
//     --project pulse-sync-test "node --test ../../scripts/backup_firestore.test.mjs"
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readdirSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const SCRIPT = resolve(import.meta.dirname, 'backup_firestore.mjs');
const HOST = process.env.FIRESTORE_EMULATOR_HOST;
const PROJECT = process.env.FIREBASE_PROJECT_ID ?? 'pulse-sync-test';
const BASE = `http://${HOST}/v1/projects/${PROJECT}/databases/(default)`;

if (!HOST) {
  throw new Error('Start the Firestore emulator first (see header).');
}

const headers = { Authorization: 'Bearer owner', 'Content-Type': 'application/json' };

async function seed() {
  const fields = { title: { stringValue: 'Road Trip' }, updated_at: { integerValue: '1000' } };
  let res = await fetch(`${BASE}/documents/users?documentId=alice`, {
    method: 'POST',
    headers,
    body: JSON.stringify({ fields }),
  });
  assert.equal(res.status, 200);
  res = await fetch(`${BASE}/documents/users/alice/imported_playlists?documentId=p1`, {
    method: 'POST',
    headers,
    body: JSON.stringify({ fields }),
  });
  assert.equal(res.status, 200);
  res = await fetch(`${BASE}/documents/user_activity?documentId=alice`, {
    method: 'POST',
    headers,
    body: JSON.stringify({ fields: { userId: { stringValue: 'alice' } } }),
  });
  assert.equal(res.status, 200);
  // Subcollection under a missing parent document (no users/ghost doc).
  res = await fetch(`${BASE}/documents/users/ghost/imported_playlists?documentId=p2`, {
    method: 'POST',
    headers,
    body: JSON.stringify({ fields }),
  });
  assert.equal(res.status, 200);
}

async function readDoc(path) {
  const res = await fetch(`${BASE}/documents/${path}`, { headers });
  return { status: res.status, body: res.ok ? await res.json() : null };
}

test('dump then restore keeps every document', async () => {
  await seed();
  const dir = mkdtempSync(join(tmpdir(), 'pulse-backup-'));
  const env = { ...process.env, FIREBASE_PROJECT_ID: PROJECT };

  execFileSync(process.execPath, [SCRIPT, 'dump', dir], { env, stdio: 'pipe' });
  const file = join(dir, readdirSync(dir).find((name) => name.endsWith('.json')));
  const backup = JSON.parse(readFileSync(file, 'utf8'));
  const paths = backup.documents.map((doc) => doc.path).sort();
  assert.deepEqual(paths, [
    'user_activity/alice',
    'users/alice',
    'users/alice/imported_playlists/p1',
    'users/ghost/imported_playlists/p2',
  ]);

  for (const path of paths) {
    const res = await fetch(`${BASE}/documents/${path}`, { method: 'DELETE', headers });
    assert.equal(res.ok, true);
  }
  assert.equal((await readDoc('users/alice/imported_playlists/p1')).status, 404);

  execFileSync(process.execPath, [SCRIPT, 'restore', file], { env, stdio: 'pipe' });
  // Every dumped document must exist again with the exact same fields.
  for (const doc of backup.documents) {
    const restored = await readDoc(doc.path);
    assert.equal(restored.status, 200, `restored ${doc.path}`);
    assert.deepEqual(
      restored.body.fields ?? {},
      doc.fields ?? {},
      `fields of ${doc.path}`,
    );
  }
});
