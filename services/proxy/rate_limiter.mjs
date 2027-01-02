// In-memory fixed-window rate limiter (per instance).
// shortcut: counters are per instance; move to Redis when more than one
// instance must share limit state (Phase 5).
export class FixedWindowLimiter {
  constructor({ limit, windowMs = 60_000, now = Date.now }) {
    this.limit = limit;
    this.windowMs = windowMs;
    this.now = now;
    this.windows = new Map();
  }

  check(key) {
    const now = this.now();
    const current = this.windows.get(key);
    if (!current || now >= current.resetAt) {
      // Delete before reinserting so renewed keys move to the tail and prune()
      // can stop at the first live entry without leaving expired entries behind.
      if (current) this.windows.delete(key);
      this.windows.set(key, { count: 1, resetAt: now + this.windowMs });
      this.prune(now);
      return { allowed: true, retryAfterSeconds: 0 };
    }
    if (current.count >= this.limit) {
      return {
        allowed: false,
        retryAfterSeconds: Math.max(1, Math.ceil((current.resetAt - now) / 1000)),
      };
    }
    current.count += 1;
    return { allowed: true, retryAfterSeconds: 0 };
  }

  prune(now) {
    if (this.windows.size < 10_000) return;
    // Windows are inserted in time order, so the first live entry ends the
    // expired run; no need to scan the whole map on every insertion.
    for (const [key, window] of this.windows) {
      if (now < window.resetAt) break;
      this.windows.delete(key);
    }
  }
}
