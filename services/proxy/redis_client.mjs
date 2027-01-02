// Minimal RESP2 Redis client over node:net. No external dependencies.
// Supports redis://[[user]:password@]host:port[/db].
import { connect } from 'node:net';

class RedisReplyError extends Error {}

function encodeCommand(args) {
  const chunks = [Buffer.from(`*${args.length}\r\n`)];
  for (const arg of args) {
    const value = Buffer.from(String(arg), 'utf8');
    chunks.push(Buffer.from(`$${value.length}\r\n`), value, Buffer.from('\r\n'));
  }
  return Buffer.concat(chunks);
}

export class RedisClient {
  constructor(url, { connectTimeoutMs = 3000, commandTimeoutMs = 2000 } = {}) {
    const parsed = new URL(url);
    if (parsed.protocol !== 'redis:') {
      throw new Error('REDIS_URL must use redis://');
    }
    this.host = parsed.hostname;
    this.port = Number(parsed.port || 6379);
    this.username = decodeURIComponent(parsed.username || '');
    this.password = decodeURIComponent(parsed.password || '');
    this.db = Number.parseInt(parsed.pathname.replace(/^\//, ''), 10) || 0;
    this.connectTimeoutMs = connectTimeoutMs;
    this.commandTimeoutMs = commandTimeoutMs;
    this.socket = null;
    this.connected = false;
    this.connecting = null;
    this.buffer = Buffer.alloc(0);
    this.pending = [];
  }

  async command(...args) {
    await this.ensureConnected();
    return this._write(args);
  }

  async ensureConnected() {
    if (this.connected) return;
    if (!this.connecting) {
      this.connecting = this._connect();
    }
    try {
      await this.connecting;
    } catch (error) {
      this.connecting = null;
      throw error;
    }
  }

  async _connect() {
    const socket = connect({ host: this.host, port: this.port });
    socket.setNoDelay(true);
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        socket.destroy();
        reject(new Error('redis connect timeout'));
      }, this.connectTimeoutMs);
      socket.once('connect', () => {
        clearTimeout(timer);
        resolve();
      });
      socket.once('error', (error) => {
        clearTimeout(timer);
        reject(error);
      });
    });

    // Bail out if close() was called while awaiting the TCP connect.
    if (this.connecting === null) {
      socket.destroy();
      throw new Error('redis connection closed');
    }
    this.socket = socket;
    this.buffer = Buffer.alloc(0);
    socket.on('data', (chunk) => {
      if (this.socket === socket) this._onData(chunk);
    });
    socket.on('error', (error) => {
      if (this.socket === socket) this._failPending(error);
    });
    socket.on('close', () => {
      if (this.socket !== socket) return;
      this.connected = false;
      this.connecting = null;
      this.socket = null;
      this._failPending(new Error('redis connection closed'));
    });

    // AUTH and SELECT must finish before any caller command is accepted.
    try {
      if (this.password) {
        await this._write(
          this.username
            ? ['AUTH', this.username, this.password]
            : ['AUTH', this.password],
          { handshake: true },
        );
      }
      if (this.db) {
        await this._write(['SELECT', String(this.db)], { handshake: true });
      }
    } catch (error) {
      socket.destroy();
      this.connected = false;
      this.connecting = null;
      throw error;
    }
    if (this.socket !== socket) {
      socket.destroy();
      throw new Error('redis connection closed');
    }
    this.connected = true;
  }

  _write(args, { handshake = false } = {}) {
    return new Promise((resolve, reject) => {
      const socket = this.socket;
      if (!socket || (!this.connected && !handshake)) {
        reject(new Error('redis not connected'));
        return;
      }
      const entry = { resolve, reject, timer: null, settled: false };
      if (this.commandTimeoutMs > 0) {
        entry.timer = setTimeout(() => {
          if (entry.settled) return;
          entry.settled = true;
          const error = new Error('redis command timeout');
          reject(error);
          // Invalidate the stalled connection so pending slots cannot grow
          // unboundedly and the next command reconnects with clean ordering.
          if (this.socket === socket) {
            this.connected = false;
            this.connecting = null;
            this.socket = null;
            this._failPending(error);
          }
          socket.destroy();
        }, this.commandTimeoutMs);
      }
      this.pending.push(entry);
      socket.write(encodeCommand(args));
    });
  }

  _failPending(error) {
    const pending = this.pending;
    this.pending = [];
    for (const entry of pending) {
      if (entry.timer) clearTimeout(entry.timer);
      if (!entry.settled) entry.reject(error);
    }
  }

  _onData(chunk) {
    this.buffer = this.buffer.length
      ? Buffer.concat([this.buffer, chunk])
      : chunk;
    while (this.buffer.length > 0) {
      let parsed;
      try {
        parsed = this._parseAt(0);
      } catch (error) {
        this.buffer = Buffer.alloc(0);
        this._failPending(error);
        this.socket?.destroy();
        return;
      }
      if (parsed === undefined) return;
      this.buffer = this.buffer.subarray(parsed.next);
      const entry = this.pending.shift();
      if (!entry) continue;
      if (entry.timer) clearTimeout(entry.timer);
      if (entry.settled) continue;
      if (parsed.value instanceof RedisReplyError) {
        entry.reject(parsed.value);
      } else {
        entry.resolve(parsed.value);
      }
    }
  }

  _parseAt(pos) {
    const buf = this.buffer;
    if (pos >= buf.length) return undefined;
    const end = buf.indexOf('\r\n', pos);
    if (end === -1) return undefined;
    const prefix = String.fromCharCode(buf[pos]);
    const line = buf.toString('utf8', pos + 1, end);
    const after = end + 2;

    if (prefix === '+') return { value: line, next: after };
    if (prefix === '-') return { value: new RedisReplyError(line), next: after };
    if (prefix === ':') return { value: Number(line), next: after };
    if (prefix === '$') {
      const length = Number(line);
      if (!Number.isInteger(length) || length < -1) {
        throw new Error('redis protocol error');
      }
      if (length === -1) return { value: null, next: after };
      if (buf.length < after + length + 2) return undefined;
      if (buf[after + length] !== 0x0d || buf[after + length + 1] !== 0x0a) {
        throw new Error('redis protocol error');
      }
      return {
        value: buf.toString('utf8', after, after + length),
        next: after + length + 2,
      };
    }
    if (prefix === '*') {
      const count = Number(line);
      if (!Number.isInteger(count) || count < -1) {
        throw new Error('redis protocol error');
      }
      if (count === -1) return { value: null, next: after };
      const values = [];
      let cursor = after;
      for (let i = 0; i < count; i++) {
        const item = this._parseAt(cursor);
        if (item === undefined) return undefined;
        values.push(item.value);
        cursor = item.next;
      }
      return { value: values, next: cursor };
    }
    throw new Error('redis protocol error');
  }

  async get(key) {
    return this.command('GET', key);
  }

  async set(key, value, { nx = false, px = null } = {}) {
    const args = ['SET', key, value];
    if (nx) args.push('NX');
    if (px) args.push('PX', String(px));
    return this.command(...args);
  }

  async incr(key) {
    return this.command('INCR', key);
  }

  async pexpire(key, ms) {
    return this.command('PEXPIRE', key, String(ms));
  }

  async pttl(key) {
    return this.command('PTTL', key);
  }

  async del(key) {
    return this.command('DEL', key);
  }

  async lpush(key, value) {
    return this.command('LPUSH', key, value);
  }

  async rpop(key) {
    return this.command('RPOP', key);
  }

  async llen(key) {
    return this.command('LLEN', key);
  }

  close() {
    this.connected = false;
    this.connecting = null;
    const socket = this.socket;
    this.socket = null;
    this._failPending(new Error('redis connection closed'));
    socket?.destroy();
  }
}
