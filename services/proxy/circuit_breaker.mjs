// Provider circuit breaker: opens after consecutive failures and closes
// again after the cooldown.
export class CircuitBreaker {
  constructor({
    failureThreshold = 3,
    cooldownMs = 30_000,
    now = Date.now,
  } = {}) {
    this.failureThreshold = failureThreshold;
    this.cooldownMs = cooldownMs;
    this.now = now;
    this.failures = 0;
    this.openUntil = 0;
  }

  isOpen() {
    return this.now() < this.openUntil;
  }

  recordFailure() {
    this.failures += 1;
    if (this.failures >= this.failureThreshold) {
      this.openUntil = this.now() + this.cooldownMs;
      this.failures = 0;
    }
  }

  recordSuccess() {
    this.failures = 0;
  }
}
