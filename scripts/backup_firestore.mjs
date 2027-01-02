#!/usr/bin/env node
// Backup and restore Firestore user data on the Spark plan (no managed export).
//
// Usage:
//   node scripts/backup_firestore.mjs dump [outDir]
//   node scripts/backup_firestore.mjs restore <backupFile>
//
// Auth: FIRESTORE_EMULATOR_HOST (emulator, no auth) or GOOGLE_APPLICATION_CREDENTIALS
// pointing at a service account JSON key. Never commit that key.
import { createSign } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const PROJECT = process.env.FIREBASE_PROJECT_ID ?? 'pulse-music-d8d01';
const EMULATOR = process.env.FIRESTORE_EMULATOR_HOST;
const BASE = EMULATOR
  ? `http://${EMULATOR}/v1/projects/${PROJECT}/databases/(default)`
  : `https://firestore.googleapis.com/v1/projects/${PROJECT}/databases/(default)`;
const ROOT_COLLECTIONS = ['users', 'user_activity'];
const DOC_PREFIX = `projects/${PROJECT}/databases/(default)/documents/`;

async function authHeader() {
  if (EMULATOR) return { Authorization: 'Bearer owner' };
  const keyPath = process.env.GOOGLE_APPLICATION_CREDENTIALS;
  if (!keyPath) {
    throw new Error(
      'Set GOOGLE_APPLICATION_CREDENTIALS to a service account JSON key.',
    );
  }
  const creds = JSON.parse(readFileSync(keyPath, 'utf8'));
  const now = Math.floor(Date.now() / 1000);
  const b64 = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
  const header = b64({ alg: 'RS256', typ: 'JWT' });
  const claims = b64({
    iss: creds.client_email,
    scope: 'https://www.googleapis.com/auth/datastore',
    aud: 'https://oauth2.googleapis.com/token',
    iat: now,
    exp: now + 3600,
  });
  const signer = createSign('RSA-SHA256');
  signer.update(`${header}.${claims}`);
  const jwt = `${header}.${claims}.${signer.sign(creds.private_key).toString('base64url')}`;

  const res = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion: jwt,
    }),
  });
  if (!res.ok) {
    throw new Error(`token request failed: ${res.status} ${await res.text()}`);
  }
  return { Authorization: `Bearer ${(await res.json()).access_token}` };
}

let headers = {};

async function api(path, options = {}) {
  const res = await fetch(`${BASE}/${path}`, {
    ...options,
    headers: { ...headers, 'Content-Type': 'application/json' },
  });
  if (!res.ok) {
    const body = await res.text();
    throw new Error(`${options.method ?? 'GET'} ${path} failed: ${res.status} ${body}`);
  }
  return res.json();
}

async function listAll(collectionPath, out, seen) {
  let pageToken;
  do {
    const query = new URLSearchParams({ pageSize: '300', showMissing: 'true' });
    if (pageToken) query.set('pageToken', pageToken);
    const page = await api(`documents/${collectionPath}?${query}`);
    for (const doc of page.documents ?? []) {
      const path = doc.name.slice(DOC_PREFIX.length);
      if (seen.has(path)) continue;
      seen.add(path);
      // showMissing returns placeholder parents (name only) so their
      // subcollections are still walked even when the parent doc is absent.
      const isMissing =
        doc.missing === true ||
        (doc.createTime === undefined && doc.updateTime === undefined);
      if (!isMissing) out.push({ path, fields: doc.fields ?? {} });
      await listSubcollections(path, out, seen);
    }
    pageToken = page.nextPageToken;
  } while (pageToken);
}

async function listSubcollections(docPath, out, seen) {
  let pageToken;
  do {
    const body = { pageSize: 300, ...(pageToken ? { pageToken } : {}) };
    const page = await api(`documents/${docPath}:listCollectionIds`, {
      method: 'POST',
      body: JSON.stringify(body),
    });
    for (const id of page.collectionIds ?? []) {
      await listAll(`${docPath}/${id}`, out, seen);
    }
    pageToken = page.nextPageToken;
  } while (pageToken);
}

async function dump(outDir) {
  const documents = [];
  const seen = new Set();
  for (const collection of ROOT_COLLECTIONS) {
    await listAll(collection, documents, seen);
  }
  mkdirSync(outDir, { recursive: true });
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const payload = JSON.stringify(
    { project: PROJECT, exportedAt: new Date().toISOString(), documents },
    null,
    2,
  );
  // Exclusive create so two dumps started in the same millisecond never
  // overwrite each other's backup file.
  let file = join(outDir, `firestore-${stamp}.json`);
  for (let attempt = 1; ; attempt++) {
    try {
      writeFileSync(file, payload, { flag: 'wx' });
      break;
    } catch (error) {
      if (error.code !== 'EEXIST' || attempt >= 100) throw error;
      file = join(outDir, `firestore-${stamp}-${attempt}.json`);
    }
  }
  console.log(`Exported ${documents.length} documents to ${file}`);
}

async function restore(file) {
  const backup = JSON.parse(readFileSync(file, 'utf8'));
  if (!Array.isArray(backup.documents)) {
    throw new Error('Not a backup file: missing documents array.');
  }
  let restored = 0;
  for (const doc of backup.documents) {
    await api(`documents/${doc.path}`, {
      method: 'PATCH',
      body: JSON.stringify({ fields: doc.fields ?? {} }),
    });
    restored++;
  }
  console.log(`Restored ${restored} documents from ${file}`);
}

const [mode, arg] = process.argv.slice(2);
if (mode !== 'dump' && mode !== 'restore') {
  console.error('Usage: node scripts/backup_firestore.mjs dump [outDir]');
  console.error('       node scripts/backup_firestore.mjs restore <backupFile>');
  process.exit(1);
}
try {
  headers = await authHeader();
  if (mode === 'dump') {
    await dump(arg ?? 'backups');
  } else {
    if (!arg) throw new Error('restore needs a backup file path.');
    await restore(arg);
  }
} catch (error) {
  console.error(error.message);
  process.exit(1);
}
