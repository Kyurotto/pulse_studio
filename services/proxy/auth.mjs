// Verifies a Firebase ID token with Identity Toolkit.
// Successful lookups are cached in memory for a short TTL per instance.
import { createHash } from 'node:crypto';

export async function verifyFirebaseIdToken(idToken, { apiKey, fetchImpl = fetch }) {
  if (!apiKey) return { error: 'auth_unavailable' };
  let res;
  try {
    res = await fetchImpl(
      `https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=${encodeURIComponent(apiKey)}`,
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ idToken }),
        signal: AbortSignal.timeout(8000),
      },
    );
  } catch (_) {
    return { error: 'auth_unavailable' };
  }
  if (!res.ok) {
    const failure = await res.json().catch(() => null);
    const message = String(failure?.error?.message ?? '');
    if (message.includes('API_KEY_INVALID') || message.includes('API key not valid')) {
      return { error: 'auth_unavailable' };
    }
    // Identity Toolkit server failures are an outage, not a bad token.
    if (res.status >= 500) return { error: 'auth_unavailable' };
    return { error: 'invalid_token' };
  }
  const data = await res.json().catch(() => null);
  const user = data?.users?.[0];
  if (!user?.localId) return { error: 'invalid_token' };
  return { uid: String(user.localId) };
}

export function createTokenVerifier({
  apiKey,
  fetchImpl = fetch,
  cacheTtlMs = 5 * 60 * 1000,
  maxEntries = 5000,
  now = Date.now,
  sharedCache = null,
} = {}) {
  const cache = new Map();

  function readLocal(key) {
    const cached = cache.get(key);
    if (cached && cached.expiresAt > now()) return cached.uid;
    if (cached) cache.delete(key);
    return null;
  }

  function writeLocal(key, uid) {
    if (cache.size >= maxEntries) {
      const nowMs = now();
      for (const [entryKey, entry] of cache) {
        if (entry.expiresAt <= nowMs) cache.delete(entryKey);
      }
      if (cache.size >= maxEntries) {
        cache.delete(cache.keys().next().value);
      }
    }
    cache.set(key, { uid, expiresAt: now() + cacheTtlMs });
  }

  return async function verify(token) {
    const key = createHash('sha256').update(token).digest('hex');
    const localUid = readLocal(key);
    if (localUid) return { uid: localUid };

    if (sharedCache) {
      try {
        const sharedUid = await sharedCache.get(key);
        if (sharedUid) {
          writeLocal(key, sharedUid);
          return { uid: sharedUid };
        }
      } catch (_) {
        // Redis unavailable: fall through to Identity Toolkit.
      }
    }

    const result = await verifyFirebaseIdToken(token, { apiKey, fetchImpl });
    if (result?.error) return result; // never cache failures

    writeLocal(key, result.uid);
    if (sharedCache) {
      try {
        await sharedCache.set(key, result.uid, cacheTtlMs);
      } catch (_) {
        // Best effort; local cache still has it.
      }
    }
    return { uid: result.uid };
  };
}
