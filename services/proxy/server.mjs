// Pulse Studio minimal Cloud Run API proxy (Phase 4, not deployed yet).
//
// Routes:
//   GET /healthz                        -> 200 { status: "ok" }
//   GET /proxy/:provider?q=...&limit=   -> allowlisted music provider search
//       providers: itunes, deezer, saavn
//       itunes options: entity=song|album|musicArtist|musicTrack,
//                       country=<2-letter code>
//   GET /proxy/itunes/lookup?id=...     -> iTunes lookup (up to 50 ids)
//       options: entity=song|album|musicArtist, country, limit (1-200)
//
// Env:
//   PORT                (default 8080)
//   FIREBASE_API_KEY    web API key for Identity Toolkit token lookup
//   RATE_LIMIT_IP_PER_MINUTE    (default 120)
//   RATE_LIMIT_USER_PER_MINUTE  (default 120)
//   REDIS_URL                   optional; shared limits/cache/queue
//   CACHE_TTL_SECONDS           provider response cache TTL (default 600)
import { setDefaultResultOrder } from 'node:dns';
import { createServer } from 'node:http';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

import { createTokenVerifier } from './auth.mjs';
import { CacheRefreshWorker } from './cache_refresh_worker.mjs';
import { CircuitBreaker } from './circuit_breaker.mjs';
import {
  ITUNES_LOOKUP_ENTITIES,
  ITUNES_SEARCH_ENTITIES,
  MAX_LIMIT,
  MAX_LOOKUP_IDS,
  MAX_LOOKUP_LIMIT,
  MAX_QUERY_CHARS,
  PROVIDERS,
} from './providers.mjs';
import { FixedWindowLimiter } from './rate_limiter.mjs';
import { RedisJsonCache } from './redis_cache.mjs';
import { RedisClient } from './redis_client.mjs';
import { RedisQueue } from './redis_queue.mjs';
import {
  FallbackLimiter,
  RedisFixedWindowLimiter,
} from './redis_rate_limiter.mjs';
import { RedisTokenCache } from './redis_token_cache.mjs';

// Use IPv4 first for upstream calls. Docker networks often have no IPv6 route,
// but DNS can return IPv6 addresses first and make fetch fail.
setDefaultResultOrder('ipv4first');

const UPSTREAM_TIMEOUT_MS = 8000;
const COUNTRY_PATTERN = /^[A-Z]{2}$/;
const LOOKUP_IDS_PATTERN = /^\d+(,\d+){0,49}$/;

function sendJson(res, status, body, headers = {}) {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    ...headers,
  });
  res.end(payload);
}

function isPrivateAddress(address) {
  if (!address) return false;
  const addr = address.replace(/^::ffff:/i, '');
  if (addr === '::1' || addr.startsWith('127.') || addr.startsWith('10.')) {
    return true;
  }
  if (addr.startsWith('192.168.') || addr.startsWith('169.254.')) return true;
  if (/^172\.(1[6-9]|2\d|3[01])\./.test(addr)) return true;
  if (/^f[cd][0-9a-f]{2}:/i.test(addr)) return true;
  return false;
}

function clientIp(req, trustProxyHops) {
  const remote = req.socket.remoteAddress ?? 'unknown';
  const forwarded = req.headers['x-forwarded-for'];
  // Only honour the header from a trusted front proxy (Cloud Run / private
  // network), and read from the right so client-supplied leftmost entries
  // cannot spoof the rate-limit key.
  if (
    trustProxyHops > 0 &&
    isPrivateAddress(remote) &&
    typeof forwarded === 'string' &&
    forwarded.trim()
  ) {
    const parts = forwarded
      .split(',')
      .map((entry) => entry.trim())
      .filter(Boolean);
    if (parts.length > 0) {
      return parts[Math.max(0, parts.length - trustProxyHops)];
    }
  }
  return remote;
}

function applyCorsHeaders(req, res, allowedOrigins) {
  if (allowedOrigins === '*') {
    res.setHeader('Access-Control-Allow-Origin', '*');
  } else {
    const origin = req.headers.origin;
    if (typeof origin === 'string' && allowedOrigins.has(origin)) {
      res.setHeader('Access-Control-Allow-Origin', origin);
      res.setHeader('Vary', 'Origin');
    }
  }
  res.setHeader('Access-Control-Allow-Methods', 'GET, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Authorization, Content-Type');
  res.setHeader('Access-Control-Max-Age', '600');
}

function parseCorsOrigins(raw) {
  const value = (raw ?? '*').trim();
  if (!value || value === '*') return '*';
  return new Set(
    value
      .split(',')
      .map((entry) => entry.trim())
      .filter(Boolean),
  );
}

function parseLimit(raw, max) {
  const value = Number.parseInt(raw ?? '', 10);
  if (!Number.isFinite(value) || value < 1) return null;
  return Math.min(value, max);
}

function parseCountry(raw) {
  const country = (raw ?? '').trim().toUpperCase();
  if (!country) return { country: null };
  if (!COUNTRY_PATTERN.test(country)) return { error: 'invalid_country' };
  return { country };
}

export function createApp({
  apiKey = process.env.FIREBASE_API_KEY,
  verifyToken,
  fetchImpl = fetch,
  ipLimit = Number(process.env.RATE_LIMIT_IP_PER_MINUTE ?? 120),
  userLimit = Number(process.env.RATE_LIMIT_USER_PER_MINUTE ?? 120),
  rateWindowMs = 60_000,
  breakerOptions = {},
  now = Date.now,
  redisUrl = process.env.REDIS_URL,
  cacheTtlMs = Number(process.env.CACHE_TTL_SECONDS ?? 600) * 1000,
  cacheRefreshAfterMs = Math.floor(cacheTtlMs / 2),
  refreshWorkerIntervalMs = 5000,
  corsOrigin = process.env.CORS_ALLOWED_ORIGIN ?? '*',
  trustProxyHops = Number(process.env.TRUST_PROXY_HOPS ?? 0),
} = {}) {
  const allowedCorsOrigins = parseCorsOrigins(corsOrigin);
  let ipLimiter = new FixedWindowLimiter({
    limit: ipLimit,
    windowMs: rateWindowMs,
    now,
  });
  let userLimiter = new FixedWindowLimiter({
    limit: userLimit,
    windowMs: rateWindowMs,
    now,
  });
  let sharedTokenCache = null;
  let redisClient = null;
  let cache = null;
  let queue = null;
  let worker = null;
  if (redisUrl) {
    // Shared counters for multi-instance deploys. If Redis fails, requests
    // fall back to the per-instance in-memory limiters above.
    redisClient = new RedisClient(redisUrl);
    let warned = false;
    const onError = (error) => {
      if (warned) return;
      warned = true;
      console.error(
        '[pulse-proxy] redis unavailable, using in-memory limits:',
        error?.message ?? error,
      );
    };
    ipLimiter = new FallbackLimiter({
      primary: new RedisFixedWindowLimiter({
        client: redisClient,
        limit: ipLimit,
        windowMs: rateWindowMs,
        prefix: 'rl:ip:',
      }),
      fallback: ipLimiter,
      onError,
    });
    userLimiter = new FallbackLimiter({
      primary: new RedisFixedWindowLimiter({
        client: redisClient,
        limit: userLimit,
        windowMs: rateWindowMs,
        prefix: 'rl:uid:',
      }),
      fallback: userLimiter,
      onError,
    });
    sharedTokenCache = new RedisTokenCache(redisClient, { prefix: 'tok:' });
    cache = new RedisJsonCache(redisClient, { ttlMs: cacheTtlMs, now });
    queue = new RedisQueue(redisClient, { key: 'pulse:jobs' });
    const refreshCacheEntry = async (job) => {
      if (!job || typeof job.key !== 'string' || typeof job.url !== 'string') {
        return;
      }
      const provider = PROVIDERS[job.provider];
      if (!provider) return;
      const breaker = breakerFor(job.provider);
      if (breaker.isOpen()) return;
      const target = new URL(job.url);
      if (target.origin !== new URL(provider.url).origin) return;
      let body;
      try {
        const upstream = await fetchImpl(target, {
          headers: { Accept: 'application/json' },
          signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
        });
        if (!upstream.ok) {
          breaker.recordFailure();
          return;
        }
        body = await upstream.text();
      } catch (_) {
        breaker.recordFailure();
        return;
      }
      breaker.recordSuccess();
      await cache.set(job.key, body);
    };
    worker = new CacheRefreshWorker({
      queue,
      refresh: refreshCacheEntry,
      intervalMs: refreshWorkerIntervalMs,
    });
    worker.start();
  }
  const breakers = new Map();
  const breakerFor = (name) => {
    if (!breakers.has(name)) {
      breakers.set(name, new CircuitBreaker({ now, ...breakerOptions }));
    }
    return breakers.get(name);
  };
  const checkToken =
    verifyToken ??
    (() => {
      const verify = createTokenVerifier({
        apiKey,
        fetchImpl,
        now,
        sharedCache: sharedTokenCache,
      });
      return verify;
    })();

  const handler = async function handler(req, res) {
    try {
      applyCorsHeaders(req, res, allowedCorsOrigins);
      if (req.method === 'OPTIONS') {
        res.writeHead(204);
        res.end();
        return;
      }
      if (req.method !== 'GET') {
        return sendJson(res, 405, { error: 'method_not_allowed' });
      }
      const url = new URL(req.url ?? '/', 'http://localhost');

      if (url.pathname === '/healthz') {
        return sendJson(res, 200, {
          status: 'ok',
          service: 'pulse-proxy',
          uptimeSeconds: Math.floor(process.uptime()),
        });
      }

      const isLookup = url.pathname === '/proxy/itunes/lookup';
      const match = url.pathname.match(/^\/proxy\/([a-z]+)$/);
      if (!isLookup && !match) {
        return sendJson(res, 404, { error: 'not_found' });
      }
      const providerName = isLookup ? 'itunes' : match[1];
      const provider = PROVIDERS[providerName];
      if (!provider) return sendJson(res, 404, { error: 'unknown_provider' });

      const ipCheck = await ipLimiter.check(clientIp(req, trustProxyHops));
      if (!ipCheck.allowed) {
        return sendJson(
          res,
          429,
          { error: 'rate_limited' },
          { 'Retry-After': String(ipCheck.retryAfterSeconds) },
        );
      }

      const authorization = req.headers.authorization;
      if (typeof authorization === 'string' && authorization.trim()) {
        if (!authorization.startsWith('Bearer ')) {
          return sendJson(res, 401, { error: 'invalid_token' });
        }
        const token = authorization.slice('Bearer '.length).trim();
        if (!token) return sendJson(res, 401, { error: 'invalid_token' });
        const verified = await checkToken(token);
        if (verified?.error) {
          const status = verified.error === 'auth_unavailable' ? 503 : 401;
          return sendJson(res, status, { error: verified.error });
        }
        const userCheck = await userLimiter.check(verified.uid);
        if (!userCheck.allowed) {
          return sendJson(
            res,
            429,
            { error: 'rate_limited' },
            { 'Retry-After': String(userCheck.retryAfterSeconds) },
          );
        }
      }

      const target = new URL(provider.url);
      const countryResult = parseCountry(url.searchParams.get('country'));
      if (countryResult.error) {
        return sendJson(res, 400, { error: countryResult.error });
      }
      let cacheKey = null;

      if (isLookup) {
        const ids = (url.searchParams.get('id') ?? '').trim();
        if (!ids || ids.length > 600 || !LOOKUP_IDS_PATTERN.test(ids)) {
          return sendJson(res, 400, { error: 'invalid_ids' });
        }
        if (ids.split(',').length > MAX_LOOKUP_IDS) {
          return sendJson(res, 400, { error: 'invalid_ids' });
        }
        const entity = url.searchParams.get('entity') ?? 'song';
        if (!ITUNES_LOOKUP_ENTITIES.has(entity)) {
          return sendJson(res, 400, { error: 'invalid_entity' });
        }
        target.pathname = '/lookup';
        target.searchParams.set('id', ids);
        target.searchParams.set('entity', entity);
        if (countryResult.country) {
          target.searchParams.set('country', countryResult.country);
        }
        const rawLimit = url.searchParams.get('limit');
        if (rawLimit !== null) {
          const limit = parseLimit(rawLimit, MAX_LOOKUP_LIMIT);
          if (limit === null) return sendJson(res, 400, { error: 'invalid_limit' });
          target.searchParams.set('limit', String(limit));
        }
        cacheKey = `l:itunes:${ids}:${entity}:${countryResult.country ?? ''}:${rawLimit ?? ''}`;
      } else {
        const query = (url.searchParams.get('q') ?? '').trim();
        if (!query || query.length > MAX_QUERY_CHARS) {
          return sendJson(res, 400, { error: 'invalid_query' });
        }
        const entity = url.searchParams.get('entity');
        if (entity !== null && !ITUNES_SEARCH_ENTITIES.has(entity)) {
          return sendJson(res, 400, { error: 'invalid_entity' });
        }
        const limit =
          parseLimit(url.searchParams.get('limit') ?? '', MAX_LIMIT) ?? 25;
        const params = provider.params(query, limit, {
          entity: entity ?? undefined,
          country: countryResult.country ?? undefined,
        });
        for (const [key, value] of Object.entries(params)) {
          target.searchParams.set(key, String(value));
        }
        cacheKey = `s:${providerName}:${entity ?? ''}:${countryResult.country ?? ''}:${limit}:${query}`;
      }

      if (cache && cacheKey) {
        let cached = null;
        try {
          cached = await cache.get(cacheKey);
        } catch (_) {}
        if (cached) {
          if (queue && now() - cached.storedAt >= cacheRefreshAfterMs) {
            try {
              const locked = await redisClient.set(`refresh:${cacheKey}`, '1', {
                nx: true,
                px: 60_000,
              });
              if (locked) {
                await queue.enqueue({
                  provider: providerName,
                  url: target.toString(),
                  key: cacheKey,
                });
              }
            } catch (_) {}
          }
          res.writeHead(200, {
            'Content-Type': 'application/json; charset=utf-8',
            'Cache-Control': 'no-store',
          });
          res.end(cached.body);
          return;
        }
      }

      const breaker = breakerFor(providerName);
      if (breaker.isOpen()) {
        return sendJson(res, 503, { error: 'provider_unavailable' });
      }

      let body;
      try {
        const upstream = await fetchImpl(target, {
          headers: { Accept: 'application/json' },
          signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
        });
        if (!upstream.ok) {
          breaker.recordFailure();
          return sendJson(res, 502, { error: 'provider_error' });
        }
        body = await upstream.text();
      } catch (_) {
        breaker.recordFailure();
        return sendJson(res, 502, { error: 'provider_error' });
      }
      breaker.recordSuccess();
      if (cache && cacheKey) {
        try {
          await cache.set(cacheKey, body);
        } catch (_) {}
      }
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-store',
      });
      res.end(body);
    } catch (error) {
      console.error('[pulse-proxy] request failed:', error?.message ?? error);
      if (!res.headersSent) {
        sendJson(res, 500, { error: 'server_error' });
      } else {
        res.end();
      }
    }
  };
  handler.close = () => {
    worker?.stop();
    redisClient?.close();
  };
  return handler;
}

function startServer() {
  const port = Number(process.env.PORT ?? 8080);
  const app = createApp();
  const server = createServer(app);
  server.listen(port, () => {
    console.log(`[pulse-proxy] listening on port ${port}`);
  });

  const shutdown = (signal) => {
    console.log(`[pulse-proxy] ${signal} received, draining connections`);
    app.close?.();
    server.close((err) => process.exit(err ? 1 : 0));
    // Force exit if in-flight requests never finish.
    setTimeout(() => process.exit(1), 10_000).unref();
  };
  process.on('SIGTERM', () => shutdown('SIGTERM'));
  process.on('SIGINT', () => shutdown('SIGINT'));
}

const isMain =
  process.argv[1] &&
  pathToFileURL(resolve(process.argv[1])).href === import.meta.url;
if (isMain) startServer();
