// Shared fixed-window rate limiter backed by Redis, with a local memory
// fallback when Redis is unavailable.
export class RedisFixedWindowLimiter {
  constructor({
    client,
    limit,
    windowMs = 60_000,
    prefix = 'rl:',
    keyPrefix = '',
  }) {
    this.client = client;
    this.limit = limit;
    this.windowMs = windowMs;
    this.prefix = prefix || keyPrefix;
  }

  async check(key) {
    const fullKey = this.prefix + key;
    // SET NX PX creates the window atomically on the first request.
    await this.client.set(fullKey, '0', { nx: true, px: this.windowMs });
    const count = await this.client.incr(fullKey);
    let ttlMs = await this.client.pttl(fullKey);
    if (ttlMs < 0) {
      await this.client.pexpire(fullKey, this.windowMs);
      ttlMs = this.windowMs;
    }
    if (count > this.limit) {
      return {
        allowed: false,
        retryAfterSeconds: Math.max(1, Math.ceil(ttlMs / 1000)),
      };
    }
    return { allowed: true, retryAfterSeconds: 0 };
  }
}

export class FallbackLimiter {
  constructor({ primary, fallback, onError = null }) {
    this.primary = primary;
    this.fallback = fallback;
    this.onError = onError;
  }

  async check(key) {
    try {
      return await this.primary.check(key);
    } catch (error) {
      if (this.onError) this.onError(error);
      return this.fallback.check(key);
    }
  }
}
