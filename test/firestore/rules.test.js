const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const {
  initializeTestEnvironment,
  assertSucceeds,
  assertFails,
} = require('@firebase/rules-unit-testing');
const {
  doc,
  getDoc,
  setDoc,
  collection,
  serverTimestamp,
} = require('firebase/firestore');

const RULES = fs.readFileSync(
  path.resolve(__dirname, '../../firestore.rules'),
  'utf8',
);

let testEnv;

before(async () => {
  testEnv = await initializeTestEnvironment({
    projectId: 'pulse-sync-test',
    firestore: { rules: RULES, host: '127.0.0.1', port: 8080 },
  });
});

after(async () => {
  await testEnv.cleanup();
});

beforeEach(async () => {
  await testEnv.clearFirestore();
});

function playlistDoc(overrides = {}) {
  return {
    id: 'p1',
    title: 'Road Trip',
    subtitle: 'Imported from Spotify',
    spotify_url: null,
    image_url: '',
    gradient_colors: [1, 2],
    is_deleted: false,
    created_at: 1000,
    updated_at: 1000,
    tracks: [],
    ...overrides,
  };
}

function radioDoc(overrides = {}) {
  return {
    id: 'trending-pop-en-2026-12',
    name: 'Trending Pop',
    category: 'pop',
    language: 'en',
    month: 12,
    year: 2026,
    updated_at: 1000,
    tracks: [],
    ...overrides,
  };
}

describe('imported_playlists ownership and validation', () => {
  it('owner can write and read their own playlist', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(collection(alice, 'users/alice/imported_playlists'), 'p1');
    await assertSucceeds(setDoc(ref, playlistDoc()));
    await assertSucceeds(getDoc(ref));
  });

  it('owner can write a tombstone document', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(collection(alice, 'users/alice/imported_playlists'), 'p-tomb');
    await assertSucceeds(
      setDoc(ref, { id: 'p-tomb', is_deleted: true, updated_at: 1000 }),
    );
  });

  it('another user cannot read or write it', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const bob = testEnv.authenticatedContext('bob').firestore();
    const ref = doc(collection(alice, 'users/alice/imported_playlists'), 'p1');
    await assertSucceeds(setDoc(ref, playlistDoc()));

    const bobRef = doc(collection(bob, 'users/alice/imported_playlists'), 'p1');
    await assertFails(getDoc(bobRef));
    await assertFails(setDoc(bobRef, playlistDoc({ title: 'Hijack' })));
  });

  it('unauthenticated clients are denied', async () => {
    const anon = testEnv.unauthenticatedContext().firestore();
    const ref = doc(collection(anon, 'users/alice/imported_playlists'), 'p1');
    await assertFails(setDoc(ref, playlistDoc()));
    await assertFails(getDoc(ref));
  });

  it('two clients on the same uid see each other\'s writes', async () => {
    const phone = testEnv.authenticatedContext('alice').firestore();
    const desktop = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(collection(phone, 'users/alice/imported_playlists'), 'p2');
    await assertSucceeds(setDoc(ref, playlistDoc({ id: 'p2', title: 'From Phone' })));
    await assertSucceeds(getDoc(doc(desktop, 'users/alice/imported_playlists', 'p2')));
  });

  it('rejects invalid playlist documents', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const base = collection(alice, 'users/alice/imported_playlists');

    await assertFails(
      setDoc(doc(base, 'missing-updated'), {
        id: 'missing-updated',
        title: 'No Timestamp',
        is_deleted: false,
      }),
    );
    await assertFails(
      setDoc(doc(base, 'long-title'), playlistDoc({ title: 'x'.repeat(301) })),
    );
    await assertFails(
      setDoc(doc(base, 'bad-tracks'), playlistDoc({ tracks: 'not-a-list' })),
    );
    await assertFails(
      setDoc(doc(base, 'extra-key'), playlistDoc({ is_admin: true })),
    );
  });

  it('accepts playlists with more than 1000 tracks', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(collection(alice, 'users/alice/imported_playlists'), 'big');
    const tracks = Array.from({ length: 1001 }, (_, i) => ({
      id: `t${i}`,
      title: `Track ${i}`,
      artist: 'Artist',
    }));
    await assertSucceeds(
      setDoc(ref, playlistDoc({ id: 'big', title: 'Big Playlist', tracks })),
    );
  });

  it('allows track edits while preserving an oversized legacy title', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(collection(alice, 'users/alice/imported_playlists'), 'old');
    // White-box seed: bypass rules to store a legacy document over the new caps.
    await testEnv.withSecurityRulesDisabled(async (context) => {
      const admin = context.firestore();
      await setDoc(
        doc(collection(admin, 'users/alice/imported_playlists'), 'old'),
        playlistDoc({ id: 'old', title: 'x'.repeat(500), updated_at: 1000 }),
      );
    });
    await assertSucceeds(
      setDoc(ref, { tracks: [{ id: 'new' }], updated_at: 1500 }, { merge: true }),
    );
    assert.equal((await getDoc(ref)).data().title, 'x'.repeat(500));
    await assertFails(
      setDoc(ref, { title: 'y'.repeat(500) }, { merge: true }),
    );
  });

  it('allows only tombstone changes on a playlist with oversized metadata', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(alice, 'users/alice/imported_playlists/old');
    await testEnv.withSecurityRulesDisabled(async (context) => {
      await setDoc(
        doc(context.firestore(), ref.path),
        playlistDoc({ id: 'old', subtitle: 'x'.repeat(500), updated_at: 1000 }),
      );
    });
    await assertFails(
      setDoc(ref, { is_deleted: true, title: 'Changed' }, { merge: true }),
    );
    await assertSucceeds(
      setDoc(
        ref,
        { id: 'old', is_deleted: true, updated_at: 2000 },
        { merge: true },
      ),
    );
  });

  it('denies unknown subcollections', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(alice, 'users/alice/other_collection/doc1');
    await assertFails(setDoc(ref, { id: 'doc1' }));
  });
});

describe('users profile rules', () => {
  it('owner can create and update their profile', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(alice, 'users/alice');
    await assertSucceeds(
      setDoc(ref, {
        email: 'alice@example.com',
        displayName: 'Alice',
        role: 'user',
        createdAt: serverTimestamp(),
      }),
    );
    await assertSucceeds(
      setDoc(ref, { displayName: 'Alice Updated' }, { merge: true }),
    );
  });

  it('cannot create a profile with an admin role', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(alice, 'users/alice');
    await assertFails(
      setDoc(ref, {
        email: 'alice@example.com',
        displayName: 'Alice',
        role: 'admin',
      }),
    );
  });

  it('cannot change an existing role', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(alice, 'users/alice');
    await assertSucceeds(
      setDoc(ref, { email: 'alice@example.com', role: 'user' }),
    );
    await assertFails(
      setDoc(ref, { role: 'admin' }, { merge: true }),
    );
  });

  it('caps displayName at 120 UTF-16 code units', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(alice, 'users/alice');
    await assertSucceeds(
      setDoc(ref, {
        email: 'alice@example.com',
        role: 'user',
        displayName: '\u{1F600}'.repeat(60),
      }),
    );
    await assertFails(
      setDoc(ref, {
        email: 'alice@example.com',
        role: 'user',
        displayName: '\u{1F600}'.repeat(61),
      }),
    );
  });

  it('another user cannot read or write the profile', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const bob = testEnv.authenticatedContext('bob').firestore();
    const ref = doc(alice, 'users/alice');
    await assertSucceeds(setDoc(ref, { email: 'alice@example.com', role: 'user' }));

    const bobRef = doc(bob, 'users/alice');
    await assertFails(getDoc(bobRef));
    await assertFails(setDoc(bobRef, { displayName: 'Bob' }, { merge: true }));
  });
});

describe('radio_collections rules', () => {
  it('owner can write a valid radio collection', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(
      collection(alice, 'users/alice/radio_collections'),
      radioDoc().id,
    );
    await assertSucceeds(setDoc(ref, radioDoc()));
    await assertSucceeds(getDoc(ref));
  });

  it('accepts accumulated radio collections above 1000 tracks', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(
      collection(alice, 'users/alice/radio_collections'),
      'trending-tiktok-en-2026-12',
    );
    const tracks = Array.from({ length: 1020 }, (_, i) => ({
      id: `r${i}`,
      title: `Track ${i}`,
      artist: 'Artist',
    }));
    await assertSucceeds(
      setDoc(ref, radioDoc({ id: 'trending-tiktok-en-2026-12', tracks })),
    );
  });

  it('rejects invalid radio collection documents', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(collection(alice, 'users/alice/radio_collections'), 'bad');
    await assertFails(
      setDoc(ref, radioDoc({ id: 'bad', tracks: 'not-a-list' })),
    );
    await assertFails(
      setDoc(ref, radioDoc({ id: 'bad', extra: true })),
    );
  });
});

describe('user_activity rules', () => {
  it('owner can write a valid activity doc', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(alice, 'user_activity/alice');
    await assertSucceeds(
      setDoc(ref, {
        userId: 'alice',
        screen: 'dashboard',
        trackTitle: null,
        updatedAt: serverTimestamp(),
      }),
    );
  });

  it('rejects invalid activity payloads and other users', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const bob = testEnv.authenticatedContext('bob').firestore();
    const ref = doc(alice, 'user_activity/alice');
    await assertFails(setDoc(ref, { screen: 'dashboard' }));
    await assertFails(
      setDoc(ref, {
        userId: 'alice',
        screen: 'dashboard',
        tracks: [],
        updatedAt: serverTimestamp(),
      }),
    );
    await assertFails(
      setDoc(doc(bob, 'user_activity/alice'), {
        userId: 'alice',
        screen: 'dashboard',
        updatedAt: serverTimestamp(),
      }),
    );
  });
});
