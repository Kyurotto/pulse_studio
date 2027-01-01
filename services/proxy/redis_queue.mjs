// Shared FIFO job queue backed by a Redis list (LPUSH / RPOP).
export class RedisQueue {
  constructor(client, { key = 'pulse:jobs' } = {}) {
    this.client = client;
    this.key = key;
  }

  async enqueue(job) {
    await this.client.lpush(this.key, JSON.stringify(job));
  }

  async dequeue() {
    const raw = await this.client.rpop(this.key);
    if (!raw) return null;
    try {
      return JSON.parse(raw);
    } catch (_) {
      return null;
    }
  }

  async length() {
    return this.client.llen(this.key);
  }
}
