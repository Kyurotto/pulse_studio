# Pulse Studio proxy (Phase 4 — code ready, not deployed)

Minimal Node.js API proxy for Cloud Run. No dependencies outside Node 20.
**Deploy needs Blaze billing.** Nothing here is deployed yet.

## What it does

- `GET /healthz` — liveness check for Cloud Run.
- `GET /proxy/:provider?q=<text>&limit=<1-50>` — allowlisted search proxy:
  - `itunes` → `itunes.apple.com/search` (optional `entity=song|album|musicArtist|musicTrack`, `country=<2-letter>`)
  - `deezer` → `api.deezer.com/search`
  - `saavn` → `saavn.sumit.co/api/search/songs`
- `GET /proxy/itunes/lookup?id=<ids>` — iTunes lookup, up to 50 comma-separated ids; optional `entity=song|album|musicArtist`, `country`, `limit` (1-200).
- Rate limits:
  - per IP: `RATE_LIMIT_IP_PER_MINUTE` (default 120)
  - per Firebase UID when a valid `Authorization: Bearer <idToken>` is sent:
    `RATE_LIMIT_USER_PER_MINUTE` (default 120)
  - returns `429` with `Retry-After`.
  - With `REDIS_URL`, counters are shared across instances (Phase 5).
    Without it, or if Redis fails, limits stay per instance in memory.
- Token cache: successful Identity Toolkit lookups are cached for 5 minutes
  (keys are SHA-256 hashes of the token). Shared via Redis when `REDIS_URL`
  is set; local memory otherwise.
- Provider response cache (radio/trending search and lookup responses) when
  `REDIS_URL` is set: TTL `CACHE_TTL_SECONDS` (default 600). Cache hits older
  than half the TTL enqueue a background refresh job (deduped for 60 s).
  Redis errors skip the cache and call the provider directly. After a Redis
  restart the cache is empty and rebuilds from provider calls.
- Provider circuit breaker: opens after 3 consecutive upstream failures for
  30 s, returns `503 provider_unavailable`.
- Graceful shutdown on `SIGTERM`/`SIGINT`: stops accepting new requests,
  waits for in-flight ones, forces exit after 10 s.

## Env vars

| Name | Purpose |
| --- | --- |
| `PORT` | Listen port, default `8080`. |
| `FIREBASE_API_KEY` | Firebase web API key for Identity Toolkit token lookup. |
| `RATE_LIMIT_IP_PER_MINUTE` | Per-IP limit, default `120`. |
| `RATE_LIMIT_USER_PER_MINUTE` | Per-UID limit, default `120`. |
| `REDIS_URL` | Optional. `redis://[[user]:password@]host:port[/db]` for shared limits, token cache, response cache, and refresh queue. |
| `CACHE_TTL_SECONDS` | Response cache TTL in seconds, default `600`. |
| `TRUST_PROXY_HOPS` | Trusted reverse-proxy hops for `X-Forwarded-For` (rightmost entry, private remote only), default `0`. Set `1` on Cloud Run or behind a single trusted ingress. |
| `CORS_ALLOWED_ORIGIN` | Allowed browser origin(s), comma-separated, or `*` (default `*`). |

## Tests

```bash
node --test services/proxy/server.test.mjs services/proxy/auth.test.mjs services/proxy/redis.test.mjs
```

The Redis tests use an in-process fake RESP server; no real Redis is needed.

## Flutter client

The app uses the proxy only when built with:

```bash
flutter run --dart-define=PULSE_PROXY_URL=https://<proxy-url>
```

Empty (default) keeps direct provider calls. Wired call sites: discovery
(iTunes search/lookup), radio artist tracks, Spotify import (search/lookup),
track enrichment (iTunes/Deezer/Saavn search), and radio cover lookups in the
player controller. The proxy is not deployed yet, so this flag is off by
default.

Live smoke test (2026-12-30, local proxy): iTunes search/lookup and Deezer
search returned 200; Saavn returned 502 because `saavn.sumit.co` answered 429
(Cloudflare 1027) from this network. Identity Toolkit with a bad token returned
`invalid_token`; empty API key returned `auth_unavailable`.

## Run locally with Docker

Needs Docker Desktop. From `services/proxy`:

```bash
docker compose up --build
```

This starts the proxy on `http://localhost:8080` and a Redis container
(`REDIS_URL=redis://redis:6379`). Redis has no disk persistence; it only
holds rate counters, token cache, response cache, and the refresh queue.

Check it:

```bash
curl http://localhost:8080/healthz
curl "http://localhost:8080/proxy/itunes?q=test&limit=1"
```

Override the API key or TTL if needed:

```bash
FIREBASE_API_KEY=<web-api-key> CACHE_TTL_SECONDS=300 docker compose up --build
```

Stop: `docker compose down`. Rebuild after code changes: `docker compose up --build`.

The image uses `gcr.io/distroless/nodejs24-debian13:nonroot` (Node 24 LTS,
nonroot user). No shell, no npm, no perl. Alpine was tried first, but musl DNS
failed with `EAI_AGAIN` on providers with many A records (Deezer has 55).
`server.mjs` also sets `dns.setDefaultResultOrder('ipv4first')` because Docker
networks often have no IPv6 route.

Redis uses `redis.Dockerfile` (`FROM redis:8-alpine` + `apk upgrade`).
Vulnerability scan of `proxy-redis:latest`: 0 critical, 0 high, 0 medium, 0 low.
The old `redis:7-alpine` image had 1 critical and 11 high (zlib, openssl,
busybox from the older Alpine base).

Vulnerability scan (`docker scout cves proxy-proxy:latest`): 0 critical,
0 high, 0 medium, 8 low (glibc, openssl; no Debian fix yet). The earlier
`node:20-slim` image had 9 critical and 72 high, mostly outdated Debian
packages, Node 20 (end-of-life), and npm's bundled libraries (`tar`,
`promzard`).

Smoke test (2026-12-31, Docker Desktop on Windows): `/healthz`, iTunes
search/lookup, Deezer search, and Saavn search all returned 200; Redis cache
keys were created (`cache:s:itunes:...`, `cache:s:deezer:...`,
`cache:l:itunes:...`) and the per-IP rate counter key `rl:ip:...` was present.

To point the Flutter app at the local proxy (emulator/device must reach your host):

```bash
flutter run --dart-define=PULSE_PROXY_URL=http://localhost:8080
```

## Deploy later (requires Blaze)

```bash
gcloud run deploy pulse-proxy \
  --source services/proxy \
  --region asia-southeast1 \
  --allow-unauthenticated \
  --set-env-vars FIREBASE_API_KEY=<web-api-key>,TRUST_PROXY_HOPS=1 \
  --min-instances 0 --max-instances 5
```

Not done yet. Notes:

- Phase 5 code exists (`redis_client.mjs`, `redis_rate_limiter.mjs`,
  `redis_token_cache.mjs`, `redis_cache.mjs`, `redis_queue.mjs`,
  `cache_refresh_worker.mjs`, zero dependencies) but is not tested against a
  live Redis/Memorystore and is not deployed. Add `REDIS_URL` when running
  more than one instance. Memorystore needs Blaze and a VPC connector.
- A Cloud Run service URL is public; Cloud Armor / API Gateway sits in front
  when the client moves to it.
- Client app uses the proxy only with `--dart-define=PULSE_PROXY_URL=...`; the
  default keeps direct provider calls.
