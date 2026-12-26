const fs = require('fs');
const path = require('path');
const assert = require('assert');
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

describe('imported_playlists ownership', () => {
  it('owner can write and read their own playlist', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(collection(alice, 'users/alice/imported_playlists'), 'p1');
    await assertSucceeds(
      setDoc(ref, { id: 'p1', title: 'Road Trip', is_deleted: false }),
    );
    await assertSucceeds(getDoc(ref));
  });

  it('another user cannot read or write it', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const bob = testEnv.authenticatedContext('bob').firestore();
    const ref = doc(collection(alice, 'users/alice/imported_playlists'), 'p1');
    await assertSucceeds(setDoc(ref, { id: 'p1', title: 'Road Trip' }));

    const bobRef = doc(collection(bob, 'users/alice/imported_playlists'), 'p1');
    await assertFails(getDoc(bobRef));
    await assertFails(setDoc(bobRef, { id: 'p1', title: 'Hijack' }));
  });

  it('unauthenticated clients are denied', async () => {
    const anon = testEnv.unauthenticatedContext().firestore();
    const ref = doc(collection(anon, 'users/alice/imported_playlists'), 'p1');
    await assertFails(setDoc(ref, { id: 'p1', title: 'x' }));
    await assertFails(getDoc(ref));
  });

  it('two clients on the same uid see each other\'s writes', async () => {
    const phone = testEnv.authenticatedContext('alice').firestore();
    const desktop = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(collection(phone, 'users/alice/imported_playlists'), 'p2');
    await assertSucceeds(
      setDoc(ref, { id: 'p2', title: 'From Phone', is_deleted: false }),
    );
    await assertSucceeds(getDoc(doc(desktop, 'users/alice/imported_playlists', 'p2')));
  });

  it('owner can write their user_activity doc', async () => {
    const alice = testEnv.authenticatedContext('alice').firestore();
    const ref = doc(alice, 'user_activity/alice');
    await assertSucceeds(setDoc(ref, { screen: 'dashboard' }));
  });
});
