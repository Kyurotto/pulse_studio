// Shared JSON cache backed by Redis with TTL. Stores the raw upstream body
// plus the time it was cached so stale entries can be refreshed in the
// background.
export class RedisJsonCache {
  constructor(client, { prefix = 'cache:', ttlMs = 10 * 60 * 1000, now = Date.now } = {}) {
    this.client = client;
    this.prefix = prefix;
    this.ttlMs = ttlMs;
    this.now = now;
  }

  async get(key) {
    const raw = await this.client.get(this.prefix + key);
    if (!raw) return null;
    try {
      const entry = JSON.parse(raw);
      if (!entry || typeof entry !== 'object') return null;
      if (typeof entry.body !== 'string') return null;
      return { body: entry.body, storedAt: Number(entry.storedAt) || 0 };
    } catch (_) {
      return null;
    }
  }

  async set(key, body, ttlMs = this.ttlMs) {
    const entry = JSON.stringify({ storedAt: this.now(), body });
    await this.client.set(this.prefix + key, entry, { px: ttlMs });
  }
}
