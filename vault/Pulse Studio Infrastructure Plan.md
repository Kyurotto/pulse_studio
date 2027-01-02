---
title: Pulse Studio — Enterprise-Ready Infrastructure Plan
date: 2026-12-30
tags:
  - pulse-studio
  - architecture
  - infrastructure
  - firebase
aliases:
  - Pulse Studio Architecture Plan
status: active
---

# Pulse Studio — Enterprise-Ready Infrastructure Plan

Target: handle thousands to millions of users eventually, without buying many servers now.
Constraint locked by owner: **Firebase + Google Cloud only**. Start on **Spark (free, $0, no billing)**.

Related: [Infrastructure Audit](../docs/INFRASTRUCTURE_AUDIT.md) · [Playlist Sync Plan](../docs/playlist-sync-plan.md) · [Firestore Safety Policy](../docs/FIRESTORE_SAFETY.md)

## 1. Target Architecture

Flutter stays the client. SQLite stays local/offline. Firestore stays the cloud source of truth.

```mermaid
graph TD
    C[Pulse Studio Clients<br/>Android · iOS · Windows · Web] --> CF[Firebase Auth]
    C --> FS[Cloud Firestore<br/>managed replication + auto partitioning]
    C --> PROV[External music providers<br/>iTunes · Deezer · JioSaavn · YouTube · SoundCloud]
    C --> SQL[(SQLite<br/>offline source of truth)]

    FS -.-> B[Backup script<br/>scripts/backup_firestore.mjs<br/>Spark: local JSON dump]
    FS -.-> R[Rules + indexes<br/>firestore.rules · firestore.indexes.json]

    subgraph Later["Later (needs Blaze billing)"]
        CR[Cloud Run API proxy<br/>health checks · rate limits · auto scaling]
        CS[Cloud Scheduler + Cloud Functions<br/>scheduled jobs · OTP]
        RD[Memorystore Redis<br/>cache · shared rate-limit counters]
        GS[Cloud Storage<br/>scheduled Firestore exports]
        CR --> RD
        CR --> FS
        CS --> GS
    end

    C -.-> CR
```

### What exists today

| Layer | Status |
| --- | --- |
| Client | Flutter (Android, iOS, Windows, Web). Playback, queue, offline cache are independent of any backend. |
| Local DB | SQLite. Web uses IndexedDB (`sqflite_common_ffi_web`). |
| Auth | Firebase Auth (Google) + local SQLite accounts. Desktop OAuth loopback bridge. |
| Cloud DB | Firestore `pulse-music-d8d01`, owner-scoped rules deployed. |
| Backend | One Google Apps Script web app for password-reset OTP only. |
| CI | GitHub Actions: `flutter analyze`, `flutter test`, Firestore rules emulator tests. |
| Not yet | Cloud Functions/Cloud Run, Cloud Storage, Cloud Scheduler, Firebase project on Spark so far. |

## 2. Scaling Decisions

| Decision | Choice | Why |
| --- | --- | --- |
| Vertical scaling | Yes, first | Resize one Cloud Run instance before adding instances. Simple to manage. |
| Horizontal scaling | Yes, later | Cloud Run autoscaling adds/removes instances on CPU/RAM/requests. No VPS to manage. |
| Load balancer | Only when custom servers exist | Cloud Run routes automatically. No separate LB on Spark. |
| Auto scaling | Yes (Cloud Run phase) | Scales on load; idle cost near $0 with min instances 0. |
| Redis | Later, never primary | Only after more than one backend instance needs shared counters/cache. |
| Rate limiting | Yes | Today: Apps Script per-email limits only. Server-side limits start with Cloud Run. |
| DB sharding | No | Firestore partitions and replicates automatically. |
| Firestore replication | Managed | Built into Firestore. No manual DB servers. |
| Backups | Yes | Spark: local JSON dump script. Blaze: scheduled managed export to Cloud Storage. |
| Disaster recovery | Yes | Runbook + restore drill each quarter. |

> [!warning] Spark vs Blaze
> Cloud Run, Cloud Functions, Cloud Scheduler, Cloud Storage and managed Firestore exports need **Blaze** (billing account with card).
> Free-tier usage can still cost $0. Stay on Spark until Phase 4 starts, then enable Blaze deliberately.

## 3. Database Rules

| Store | Role |
| --- | --- |
| SQLite | Local device database, offline source of truth. |
| Firestore | Primary cloud database, source of truth across devices. |
| Redis | Temporary cache later. Not permanent data. |
| Cloud Storage | Media files, artwork, backups later. |

Current collections (all owner-scoped by `firestore.rules`):

- `users/{uid}` — profile.
- `users/{uid}/imported_playlists/{playlistId}` — playlist docs with inline `tracks`. Tombstones use `is_deleted: true`.
- `users/{uid}/radio_collections/{collectionId}` — curated Trending Radio collections.
- `user_activity/{uid}` — last screen/track (currently unused).

Scaling rules for Firestore:

- Use pagination and cursor-based queries (`orderBy` + `startAfter`) everywhere. Done in Phase 1.
- Avoid huge documents. The 1 MiB limit breaks large playlists; moving tracks to a subcollection is Phase 2.
- Avoid heavy writes to a single document. Prefer separate track docs for large playlists.
- Keep indexes small and purposeful. Current queries use automatic single-field indexes, so `firestore.indexes.json` is empty. Add a composite index when a query combines `is_deleted` + `updated_at`.
- If Redis restarts, the app must rebuild everything from Firestore.

## 4. Redis — Later

Do not add Redis now. No servers, no shared mutable state.

| Data | Redis? |
| --- | --- |
| Popular radio metadata | Yes |
| Trending music metadata | Yes |
| API responses | Yes |
| Temporary sessions | Depends on auth design |
| Rate-limit counters | Yes (multi-instance backend) |
| User accounts | No |
| User playlists (source of truth) | No |
| Original music files | No |

Re-evaluate only when Cloud Run runs more than one instance and needs shared rate-limit counters or shared cache.

## 5. Rate Limiting and Abuse Protection

Today: no server, so limits exist only in Apps Script (per email: 5 per 15 min, 5-min OTP TTL, 5 attempts, 60 s resend). Client-side limits are advisory.

Planned limits once Cloud Run exists (tune with load testing):

| Endpoint | Initial limit |
| --- | --- |
| Login | 5 attempts / minute |
| Search | 30 requests / minute |
| Radio metadata | 60 requests / minute |
| Spotify sync | 5 requests / minute |
| General API | 120 requests / minute |

Also planned: per-IP limits, login attempt limits, provider quota limits, background task concurrency limits, abuse detection, temporary blocks. Shared counters go in Redis only after multiple instances.

## 6. Failure Handling

What protects Pulse Studio when one server is full or down (Cloud Run phase):

1. **Health checks** — `/healthz` endpoint.
2. **Automatic restart** — Cloud Run restarts crashed instances.
3. **Auto scaling** — more instances on CPU/RAM/request load.
4. **Traffic redistribution** — load routing skips unhealthy instances.
5. **Graceful shutdown** — finish in-flight requests on SIGTERM.
6. **Circuit breaker** — stop calling failed services for a short time.

Today on the client: Firestore calls have explicit timeouts (20 s), errors are caught and logged, failed syncs return `pending`, playback never depends on the cloud. Provider cooldown flags act as small circuit breakers for YouTube/Saavn/Googlevideo.

> [!important] Single point
> Multiple API servers do not help if the database is the failure. Firestore is managed, so keep backups, restore drills and monitoring next to it.

### If the database fills up

- Monitor Firestore usage in the Firebase console (Spark).
- Set billing alerts when Blaze is on.
- Apply retention policies to temporary data.
- Scheduled backups + tested restore.
- Never delete user data to free space. `users/{uid}` and subcollections keep deny-delete rules.

## 7. Tech Stack

| Component | Technology | Phase |
| --- | --- | --- |
| Frontend | Flutter | now |
| Local database | SQLite | now |
| Cloud database | Firebase Firestore | now |
| Auth | Firebase Auth | now |
| Cache | Memorystore Redis | 5 (later) |
| Backend functions | Cloud Functions | 4 |
| API servers | Cloud Run | 4 (needs Blaze) |
| Scheduled jobs | Cloud Scheduler | 4/6 (needs Blaze) |
| File storage | Cloud Storage | 4/6 (needs Blaze) |
| Rate limiting | Cloud Run middleware + Redis counters | 3–5 |
| Monitoring | Firebase console usage (Spark), Cloud Monitoring (Blaze) | 1/3 |
| Error tracking | Crashlytics (decision pending) | 3 |
| CI/CD | GitHub Actions (`flutter analyze`, tests, rules emulator) | now |

## 8. Implementation Roadmap

### Phase 1 — Foundation (done in code on Spark)

- [x] Keep Flutter architecture; SQLite local; Firestore cloud.
- [x] Firestore rules deny-by-default, owner-scoped, validated; deployed and tested in emulator.
- [x] Add `firestore.indexes.json` (no composite index needed yet) and wire in `firebase.json`.
- [x] Backup: `scripts/backup_firestore.mjs` — local JSON dump + restore (Spark-safe, zero deps). Tested in emulator.
- [x] Error handling: explicit 20 s timeout on Firestore playlist/radio fetch and batch push.
- [x] Monitoring on Spark: check Firebase console usage (Firestore reads/writes, Auth). No alerts without Blaze.
- [ ] Manual: restrict API keys, OAuth clients (see audit doc).

### Phase 2 — Server reliability (outbox + circuit breaker done)

- [x] Durable sync outbox (`sync_outbox` table in SQLite). Playlist writes, tombstones, and radio collection pushes that fail are queued per account and retried with exponential backoff (30 s, up to 5 min). One row per account + kind + document; a newer edit replaces the row.
- [x] Legacy `pending_tombstone_*` settings migrate into the outbox on first drain.
- [x] Outbox drains on cloud restore, on remote listener updates, and when connectivity returns.
- [x] Circuit breaker (`lib/services/circuit_breaker.dart`) replaces the ad-hoc provider cooldown timers (Saavn, YouTube player, archive.org, googlevideo).
- [x] 20 s timeout on Firestore playlist writes and tombstone transactions.
- [ ] Track subcollection for large playlists (backward-compatible reads). Deferred: it changes Firestore document shape and rules.
- [ ] Move provider secrets server-side. Needs Blaze; moved to Phase 4.

### Phase 3 — Traffic protection (Spark part done)

- [x] OTP backend request validation: 8 KB body cap, strict action/field type and length checks.
- [x] Optional Firebase ID token check on all three OTP actions (`request`, `verify`, `complete`). A valid token must match the reset email; sessions started with a token need that same account to verify and complete; per-UID request limit is 5 per 15 minutes. Local-only accounts keep the per-email flow.
- [x] Restore drill documented (see section 9). Run the emulator drill each quarter.
- [ ] App Check. Deferred: needs the `firebase_app_check` package, console providers (reCAPTCHA, Play Integrity, App Attest), and a Windows support check. Do not enforce in rules yet.
- [ ] Per-IP and server-side rate limits. Needs Cloud Run (Phase 4, Blaze).

### Phase 4 — Horizontal scaling (code-ready, not deployed)

- [x] Cloud Run proxy code in `services/proxy/` (Node 20, no dependencies): `/healthz`, graceful shutdown on SIGTERM, allowlisted provider proxy (iTunes search/lookup, Deezer, Saavn), provider circuit breaker, per-IP and per-UID (Firebase ID token) in-memory rate limits, 5-minute token cache, `Dockerfile`, and tests (`node --test services/proxy/server.test.mjs services/proxy/auth.test.mjs` — 12 passed).
- [x] Live local smoke test: iTunes search/lookup and Deezer search returned 200. Saavn returned 502 because `saavn.sumit.co` answered 429 (Cloudflare 1027) from this network — provider-side, not proxy-side. Identity Toolkit with a bad token returned `invalid_token`; empty key returned `auth_unavailable`.
- [x] Flutter client proxy wiring via `--dart-define=PULSE_PROXY_URL=...` (default empty = direct calls): `lib/services/provider_proxy.dart` plus discovery, radio, Spotify import, track enrichment, and player cover lookups. Tested default and enabled URI modes.
- [ ] Deploy to Cloud Run (needs Blaze + gcloud; not installed on this machine).
- [ ] Shared rate limits across instances with Redis (Phase 5; needs Blaze/VPC). Until then, cap Cloud Run at 1 instance or accept per-instance limits.
- [ ] Move OTP from Apps Script if volume or abuse justifies it.
- [ ] Move provider secrets server-side once Blaze is on.
- [ ] Multi-region only if users justify it.

### Phase 5 — Redis (limiter/cache code-ready, not deployed)

- [x] Zero-dependency Redis client (`services/proxy/redis_client.mjs`, RESP2 over `node:net`), shared fixed-window rate limiter (`redis_rate_limiter.mjs`) with in-memory fallback when Redis fails, and shared token cache (`redis_token_cache.mjs`).
- [x] `REDIS_URL` env switch in `services/proxy/server.mjs`; tests against an in-process fake RESP server (`node --test services/proxy/redis.test.mjs`).
- [x] Cache for popular radio/trending metadata: Redis JSON cache for proxy search/lookup responses (`redis_cache.mjs`), TTL `CACHE_TTL_SECONDS` (default 600), skipped when Redis fails.
- [x] Background task queue: Redis list queue (`redis_queue.mjs`) plus `CacheRefreshWorker`, enqueues a deduped refresh job when a cached hit is older than half the TTL.
- [x] Cache invalidation: TTL expiry plus refresh worker; after Redis restart cache is empty and rebuilds from provider calls.
- [ ] Live Redis/Memorystore test and deploy (needs Blaze + VPC connector).

### Phase 6 — Disaster recovery (Spark parts done)

- [x] Local Firestore dump + restore script (`scripts/backup_firestore.mjs`) and emulator test.
- [x] Restore procedure and emulator drill recorded (2026-12-31).
- [x] Failure simulation tests: auth outage (local SQLite sign-in, `test/auth_offline_local_signin_test.dart`), provider outage (proxy breaker health + recovery in `services/proxy/server.test.mjs`; app fallback chain covered by `track_enrichment_test.dart` and `radio_discovery_service_test.dart`).
- [ ] Managed Firestore export on Blaze (scheduled backup).
- [ ] Server failover drill on Cloud Run (needs deploy, Blaze).
- [ ] Real-data restore drill on a test project.

## 9. Disaster Recovery Runbook (Spark)

Backup (needs a service account key with Firestore access, kept out of git):

```powershell
$env:GOOGLE_APPLICATION_CREDENTIALS = "C:\path\to\firebase-service-account.json"
node scripts/backup_firestore.mjs dump backups
```

Restore (only to an approved target; emulator test first):

```powershell
node scripts/backup_firestore.mjs restore backups\firestore-<timestamp>.json
```

> [!danger] Production restore
> Never run a restore against production without explicit owner approval. Validate the exact file and target project first.

Emulator self-check:

```bash
cd test/firestore
npx firebase emulators:exec --only firestore --project pulse-sync-test \
  "node --test ../../scripts/backup_firestore.test.mjs"
```

### Quarterly restore drill checklist

1. Run the emulator self-check above. It seeds docs, dumps, deletes, restores, and asserts every field. Expected: 1 test passed.
2. Real-data drill on a test project or emulator with production-shaped data: run `dump`, check the JSON document count matches the expected collections, note the file size and timestamp.
3. Restore that file into the test project. Never restore directly to production without explicit owner approval.
4. Compare a sample of documents before and after restore (playlist title, `updated_at`, track count).
5. Record the date, file, target, result, and time taken in this note or the audit doc.

### Drill log

| Date | Scope | Target | Result | Time |
| --- | --- | --- | --- | --- |
| 2026-12-31 | Emulator self-check: seed → dump → delete → restore → field asserts | Firestore emulator, project `pulse-sync-test` | Pass (1/1) | 21.6 s total (4.3 s test) |

No drill yet on production-shaped data or a separate test project.

### Outage runbook

| Scenario | What happens today | Detect | Action | Verify |
| --- | --- | --- | --- | --- |
| Firestore outage | App keeps working offline from SQLite; outbox drains later with backoff. | Sync errors in logs; outbox rows stay in `sync_outbox`. | Do nothing on the client. Wait for recovery; outbox retries on reconnect. | `pending` clears after reconnect; playlists match Firestore. |
| Auth outage | Local SQLite accounts still sign in (`signInOffline`, saved-account/biometric restore). Cloud sync waits. | Sign-in fails for Firebase-only accounts; local sign-in succeeds. | Use local account or "Sign in offline". Do not delete local data. | Local library plays; active session restored after restart. |
| External provider outage | Fallback chain: JioSaavn → YouTube → SoundCloud → Archive.org → iTunes/Deezer preview; radio falls back to curated metadata. | Empty previews, `429`/`5xx` in proxy logs, breaker `503 provider_unavailable`. | Keep direct calls as default; no client action. Check `/healthz`; breaker closes after 30 s cooldown. | Search returns results or curated station; `/healthz` is `ok`. |
| Proxy outage | App keeps direct provider calls when `PULSE_PROXY_URL` is empty (default). With proxy enabled, requests fail until Cloud Run recovers. | Client request failures; `/healthz` not 200. | Rebuild without `--dart-define=PULSE_PROXY_URL` to use direct calls, or redeploy/restart proxy. Redis down falls back to in-memory limits automatically. | App fetches tracks again. |
| OTP / Apps Script outage | Single Apps Script deploy + Gmail quota (100 emails/day). | Reset request errors or no email. | Admin contact path; retry after quota reset. | Reset email arrives. |
| Server failover | Cloud Run restarts instances automatically; not deployed yet, so no drill. | Cloud Run logs / uptime alerts. | Redeploy or roll back revision; keep `--max-instances` at 1 until Redis shared limits are live. | `/healthz` returns `ok`. |

## 10. Music Player Protection

- Playback must not depend on a backend server. Player, queue, and local metadata cache stay in SQLite and local engines.
- Any cloud or backend change must stay asynchronous and off the playback path.
- Do not call `setUrl` or reload audio on sync or network events.
- Run cloud work after first frame and after playback starts.

## Open Decisions

- Crashlytics for remote crash reporting (new dependency, decide later).
- When to enable Blaze (start of Phase 4).
- Expected user count and playlists per user for capacity checks.
- Web hosting origin for key restriction.
