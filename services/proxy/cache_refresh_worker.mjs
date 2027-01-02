// Drains cache-refresh jobs from a queue in the background.
export class CacheRefreshWorker {
  constructor({ queue, refresh, intervalMs = 5000, batchSize = 10 } = {}) {
    this.queue = queue;
    this.refresh = refresh;
    this.intervalMs = intervalMs;
    this.batchSize = batchSize;
    this.timer = null;
    this.running = false;
  }

  async runOnce() {
    if (this.running) return 0;
    this.running = true;
    let processed = 0;
    try {
      for (let i = 0; i < this.batchSize; i++) {
        let job;
        try {
          job = await this.queue.dequeue();
        } catch (_) {
          break;
        }
        if (!job) break;
        processed++;
        try {
          await this.refresh(job);
        } catch (_) {
          // Next tick or next request will retry the refresh.
        }
      }
    } finally {
      this.running = false;
    }
    return processed;
  }

  start() {
    if (this.timer || this.intervalMs <= 0) return;
    this.timer = setInterval(() => {
      this.runOnce().catch(() => {});
    }, this.intervalMs);
    this.timer.unref?.();
  }

  stop() {
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
  }
}
