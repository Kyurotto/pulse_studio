// Shared token cache backed by Redis. Keys are SHA-256 token hashes.
export class RedisTokenCache {
  constructor(client, { prefix = 'tok:', ttlMs = 5 * 60 * 1000 } = {}) {
    this.client = client;
    this.prefix = prefix;
    this.ttlMs = ttlMs;
  }

  async get(key) {
    const value = await this.client.get(this.prefix + key);
    return typeof value === 'string' && value ? value : null;
  }

  async set(key, uid, ttlMs = this.ttlMs) {
    await this.client.set(this.prefix + key, uid, { px: ttlMs });
  }
}
