# Pulse Studio — Infrastructure Scalability & Reliability Audit

Status: audit and plan only. No code is changed until this plan is approved.
Scope: keep the current app architecture (Flutter, SQLite, Firebase Auth, Firestore, playback engine).

## Review Decisions (from owner)

- Firebase plan: Spark (free). No billing account. All work must fit Spark quotas and cost $0.
- Monthly budget: none. Stay at $0.
- Platform scope: Android, Windows, Web, and iOS together.
- Password reset: keep Apps Script for now.
- External provider backend proxy: wanted by the owner, but Cloud Run / Cloud Functions need the Blaze plan. This is a conflict with Spark and is an open point below.
- Expected users / playlists: owner expects growth, but gave no numbers. Plan assumes modest growth and no hard numbers yet.

## 1. Current Architecture Audit

| Layer | What exists today |
| --- | --- |
| Client | Flutter app for Android, iOS, Windows, Web. `lib/` with a large `MusicPlayerController` (~11.9k lines), `LocalDatabase` (~4.6k), `RadioDiscoveryService` (~4.3k), `TrackEnrichmentService` (~3.9k), `AuthService` (~2.0k). |
| Local store | SQLite (`sqflite`, `sqflite_common_ffi`, `sqflite_common_ffi_web`). WAL mode. Web mirrors selected tables into browser `localStorage`. Desktop copies the DB file to the working directory on maintenance. |
| Auth | Email/password accounts stored in SQLite (salted SHA-256 hash). Google Sign-In: native SDK on Android/iOS/Web, desktop OAuth loopback on Windows with refresh token in `flutter_secure_storage` (DPAPI), then bridged to Firebase with an ID token. Firebase Auth session is required for cloud sync. |
| Cloud | Firebase project `pulse-music-d8d01` with Auth and Firestore only. No Storage, Functions, Hosting, FCM, Analytics, Crashlytics, or App Check. |
| Backend | One Google Apps Script web app (`apps_script/Code.gs`) for password-reset OTP by Gmail. No other server. |
| Playback | `just_audio` (+ Android background service) and `media_kit` (Windows). Offline downloads and caches are device-local. Web offline audio uses a service worker and `pulse-offline.local`. Device Connect uses LAN HTTP/UDP. |
| CI | GitHub Actions: `flutter analyze`, `flutter test --exclude-tags live`, Firestore rules tests against the emulator. Playwright E2E exists locally (`e2e/`, 3 viewports) and is not in CI. |

### Existing Firebase integrations

- **Firebase Auth**: Google and (where enabled) email sign-in. Emulator hooks via `--dart-define=FIREBASE_EMULATOR_HOST`.
- **Firestore collection structure** (all client-side, owner-scoped by rules):
  - `users/{uid}` — profile: `email`, `displayName`, `photoUrl`, `provider`, `role`, `lastLoginAt`, `createdAt`. Write path reads the doc first, then merges.
  - `users/{uid}/imported_playlists/{playlistId}` — playlist metadata plus a `tracks` array with the full track map (including lyrics and audio URLs). Tombstones use `is_deleted: true`. One platform-only playlist (`local-files`) is excluded.
  - `users/{uid}/radio_collections/{collectionId}` — curated Trending Radio collections, with songs embedded.
  - `user_activity/{uid}` — last screen and track. The method exists (`AuthService.recordActivity`) but has no callers.
- **Firestore rules** (`firestore.rules`): deny by default; `users/{uid}` and one subcollection level plus `user_activity/{uid}` are owner-only (`request.auth.uid == uid`). Covered by emulator tests (`test/firestore/rules.test.js`).
- **Emulator config** (`firebase.json`) exists. Rules are not shown as deployed by CI.

### External APIs (all called directly from the client)

| Provider | Use | Auth |
| --- | --- | --- |
| iTunes Search / Lookup, Apple RSS | Discovery rows, covers, 30s previews, metadata | None |
| Deezer | Fallback 30s previews | None |
| JioSaavn (`saavn.dev`) | Full-length audio | None |
| YouTube `youtubei` | Search and audio resolution | Embedded public key |
| `yt.chocolatemoo53.com` + 6 mirrors, Invidious list | YouTube stream proxy fallback on Web | None |
| SoundCloud | Search and HLS stream, scraped `client_id` | None |
| Archive.org, DuckDuckGo Lite, `r.jina.ai`, Spotify oEmbed | Full-track fallback search, embed scrape | None |
| LRCLIB, lyrics.ovh | Lyrics | None |
| Google OAuth (`accounts.google.com`, `oauth2.googleapis.com`, `openidconnect.googleapis.com`) | Desktop sign-in | OAuth desktop client |
| `script.google.com` Apps Script | Password-reset OTP | Public URL as endpoint |
| `i.scdn.co`, `is1-ssl.mzstatic.com`, `i.ytimg.com`, `spotifycdn`, etc. | Images and artwork | None |

### Background tasks and scheduled automation

- Client timers only: dashboard discovery auto-refresh (10 min), connectivity watcher (10 s), silent-stream retry (3 s), import retry loop (30 s, per-song backoff up to 5 min), player progress timer (100 ms), Lyrics/format timers, Device Connect announce/cleanup.
- Firestore realtime listener on `users/{uid}/imported_playlists` (whole collection).
- Trending Radio sync on TTL per category, triggered from the dashboard.
- No server cron, no push, no WorkManager. Nothing runs when the app is closed.
- Developer-only scripts in `scripts/` (`db_sync_daemon.py`, `sync_user_playlists.py`) are not part of the app.

### Existing error handling, retry, and sync behavior

- Firestore calls are best-effort with `try/catch` and `debugPrint`; failures do not block UI or playback.
- Per-provider "cooldown" flags in `TrackEnrichmentService` act as small circuit breakers for YouTube/Saavn/Googlevideo.
- HTTP calls have explicit timeouts (mostly 4–25 s). Google OAuth and OTP API have timeouts.
- Playlist delete: tombstone is queued in SQLite (`app_settings` key `pending_tombstone_*`) and retried on restore. Queued ordering avoids resurrecting a newer import.
- Playlist save/push failures are not queued; local `updated_at` wins and pushes again on the next restore.
- Radio collection push failure is only logged. The next TTL sync rebuilds it.
- Cloud sync pulls every document in the collection (`collection.get()`) with no query limit or pagination, then pushes every locally newer playlist one doc at a time.
- The realtime listener (`watchForUser`) fires a full restore (`restoreForUser`) on any remote change, including the device's own writes, then reloads playlists. This causes read amplification.
- Auth profile writes read the user doc before merging (one extra read per sign-in/profile update).
- SQLite has a read-only repair path (reopen + retry once) for Windows.

### Security and secrets

- Firestore rules are owner-scoped and deny by default. Good base.
- `google-services.json` and `GoogleService-Info.plist` are tracked in git. This is normal for Firebase client configs but means those API keys are public; they must be restricted.
- `google_oauth.local.json` is git-ignored and holds the Windows Desktop OAuth client ID and secret. Desktop client secrets are not confidential on user machines, but must not leak.
- Firebase web options have working default values in source (`lib/firebase_web_options.dart`) plus `--dart-define` overrides.
- The Apps Script `/exec` URL is a default constant in `lib/auth/password_recovery_api.dart` and can be overridden by `--dart-define=PULSE_BACKEND_URL`. The URL is effectively public once shipped.
- Apps Script OTP backend: HMAC-SHA256 hashed OTP and reset token, 5-min OTP TTL, 5 attempts, 15-min single-use reset token, per-email limit 5 per 15 min, 60 s resend cooldown, 90 emails/day, script lock, no secrets stored in client. No per-IP limit, no Firebase ID token check, no App Check. Only `@gmail.com` addresses are accepted.
- SQLite local passwords use salted SHA-256. Web mirrors `users` (with `password_hash`) and `user_sessions` into `localStorage`.
- No App Check, no Crashlytics, no remote error reporting. Logs are local only.

## 2. Infrastructure Dependency Map

```
Flutter app (Android / iOS / Windows / Web)
├── SQLite (primary local store)
│   ├── Desktop: copies DB to working dir + hardcoded dev path
│   └── Web: mirrors selected tables to localStorage
├── Firebase Auth ── Google OAuth (native SDK or desktop loopback) / email-password (SQLite)
├── Firestore ── users/{uid}, imported_playlists, radio_collections, user_activity
├── Apps Script OTP backend ── Gmail MailApp (100 emails/day)
├── External keyless APIs ── iTunes/Apple RSS, Deezer, JioSaavn, YouTube/youtubei,
│                             yt proxy mirrors, SoundCloud, Archive.org, DDG, Jina,
│                             LRCLIB, lyrics.ovh
├── Playback engines (just_audio/music_kit, media_kit)
├── Offline audio cache + service worker (web)
└── Device Connect (LAN HTTP/UDP)
```

Key dependency facts:
- The only server-side state is Firestore and the Apps Script OTP backend. Everything else is client + third parties.
- Playback has no dependency on Firebase, Firestore, or the OTP backend.
- Cloud sync and the OTP backend depend on the Firebase project and the Google account that deployed Apps Script.

## 3. Bottlenecks and Failure Risks

### Data and cost risks (Firestore)

| # | Finding | Impact | Severity |
| --- | --- | --- | --- |
| D1 | Full collection `.get()` on every restore; realtime listener triggers full restore on every remote change, including own writes | Read amplification; cost and latency grow with library size | High |
| D2 | Playlist document stores the full `tracks` array (lyrics, URLs, images) | 1 MiB document limit can break large playlists; every metadata edit rewrites the whole doc | High |
| D3 | Radio collections store full song lists per doc and push in batches triggered by TTL sync | Write bursts; large docs; unnecessary rewrites | Medium |
| D4 | No queries, limits, `orderBy`, or pagination anywhere | Cannot scale; every sync reads all rows | Medium |
| D5 | `local-files` excluded, but device-only audio URLs can be present on imported tracks | Cross-device broken playback if URLs are device-local | Medium |
| D6 | No durable outbox for failed playlist/radio pushes (only tombstones are queued in `app_settings`) | Failed writes retry only on next restore/sync, or never for radio | Medium |
| D7 | `recordActivity` writes a doc per call (currently unused) | If wired up later, write traffic | Low |
| D8 | Web mirrors all main tables (incl. playlists, history, users) to `localStorage` | 5 MB quota overflow and slower startup as data grows | High |
| D9 | Desktop DB copied to working directory and hardcoded `c:\Users\johnl\All Codes\music` | Developer-specific path, writes outside app data, privacy/corruption risk on another machine | Medium |

### Authentication and backend risks

| # | Finding | Impact | Severity |
| --- | --- | --- | --- |
| A1 | Single Apps Script OTP backend on one Gmail account, 100 email/day quota | Password reset stops for all users at quota or if the Google account/script is unavailable | High |
| A2 | Apps Script URL is public; no per-IP limit or caller verification; only Gmail addresses | Abuse can burn the daily quota; non-Gmail users cannot recover | Medium |
| A3 | Firebase Auth email/password is disabled; OTP resets only the local SQLite password | Gmail/Firebase account password and local password can diverge | Medium |
| A4 | Local salted SHA-256 password hash | Fast hash; weak for stolen local DB | Medium |
| A5 | Web localStorage holds `users` and `user_sessions` | XSS or shared browser exposes credentials | Medium |

### Availability and provider risks

| # | Finding | Impact | Severity |
| --- | --- | --- | --- |
| R1 | External audio providers are keyless/unofficial (JioSaavn, YouTube, SoundCloud, proxies, Jina) | Provider changes or blocks break full-track playback; mirrors are single points | High |
| R2 | No monitoring, alerting, or remote crash reporting | Failures are invisible until users report them; `debugPrint` only | Medium |
| R3 | No documented backup or restore test for Firestore; SQLite has no app-level export/restore | Data loss cannot be recovered or proven recoverable | High |
| R4 | No App Check on Firebase | Public API key can be used outside the app | Medium |
| R5 | `user_activity/{uid}` and `users/{uid}` rules allow any field, including `role` | Client can set its own `role` field; role is advisory today but a trust risk | Medium |
| R6 | No graceful degradation contract for cloud errors beyond `try/catch` | Works today for playback, but sync status is not visible (only local "pending" outcome) | Low |
| R7 | No server-side rate limits because there is no server | Not a current bottleneck; becomes required if a backend proxy is added | Low |

### Playback protection (current status)

- Playback state, queue, position, and offline cache are in SQLite and the local engines. They do not depend on Firestore, Firebase, or the OTP backend.
- Any cloud change must stay asynchronous and off the playback path. Do not call `setUrl`/reload on sync or network events.
- Current startup already defers maintenance and post-launch work; keep that pattern.

## 4. Recommended Target Architecture

Keep the client-first architecture. Do not replace SQLite or Firestore, and do not add servers until a specific requirement justifies it.

```
Client (unchanged architecture)
├── SQLite = offline source of truth for local data and playback
├── Sync layer (improved): incremental pull, per-doc writes, durable outbox, visible status
├── Firestore = cross-device source of truth (owner-scoped, validated rules, backups)
├── Firebase Auth = identity (email/password optionally enabled, Google)
└── Optional Cloud Run / Cloud Functions service (only when justified)
    ├── /healthz, graceful shutdown, min/max instances
    ├── External provider proxy + per-user (Firebase ID token) and per-IP rate limits
    └── Redis (Memorystore) only after >1 instance needs shared limit state
```

Concrete changes, in order:

### Database (SQLite + Firestore)
1. Replace the full-collection restore with incremental sync:
   - Query `imported_playlists` with `where('updated_at', isGreaterThan: lastSyncMs)`, `orderBy('updated_at')`, `limit(50)`, and paginate with `startAfter`. Store `lastSyncMs` per user in SQLite.
   - Use a metadata-only realtime listener or drop the listener; if kept, diff doc ids/versions and fetch only changed docs. Ignore snapshots caused by this device's own pending writes.
2. Keep documents under the 1 MiB limit:
   - Keep `tracks` in the playlist doc only if playlists are guaranteed small.
   - Better: move tracks to `users/{uid}/imported_playlists/{playlistId}/tracks/{trackId}` (note: update rules to allow the extra nesting level) or store a compact `track_ids` array plus track docs. Backward-compatible read path for old docs.
   - Same treatment for `radio_collections` songs.
3. Add a small durable outbox table in SQLite (`sync_outbox`: op, collection, doc_id, payload, updated_at, attempts, next_retry_at). Use it for playlist writes, deletes, and radio collection writes. Drain it with exponential backoff and idempotency (idempotent `set(merge)` + version).
4. Remove the hardcoded workspace path and automatic DB copy on Windows; replace with an explicit backup/export action and keep DB in app data only. On Web, stop mirroring tables to `localStorage` in full; keep only small settings or rely on the existing web SQLite storage.
5. Backups: Firestore scheduled managed export to a Cloud Storage bucket (needs Blaze), weekly restore drill; SQLite: user-triggered export file plus optional platform backup rules.

### Backend
- Keep Apps Script for OTP until email volume or abuse makes it insufficient. Add caller verification (Firebase ID token) and a per-IP or per-token limit if it moves to Cloud Functions/Cloud Run.
- Introduce Cloud Run only when one of these is true: secret provider keys must move server-side, external APIs must be proxied to protect keys/quotas, provider rate limits must be enforced centrally, or server-side scheduled jobs/backups are needed.
- When added: stateless service, `/healthz`, graceful shutdown on SIGTERM (stop accepting, finish in-flight), autoscaling min 0–1 and max N, retries with idempotency keys, Cloud Scheduler + Cloud Tasks for jobs. Prefer Cloud Run for a small custom proxy; Cloud Functions for event/scheduled jobs.

### Rate limiting
- Current state: no backend, so limits exist only in Apps Script (per email). Client-side limits are advisory.
- Add per-user and per-IP limits only at the server layer:
  - Apps Script: per-email already; add a token check before claiming per-user.
  - Cloud Run: per-user keyed by verified Firebase UID, per-IP keyed by Cloud Armor/client IP. Use Cloud Armor or in-memory token bucket for a single instance; switch to Redis only when multiple instances must share state.
- External provider limits: identical from all users' IPs today (each user's device). If calls move to a shared backend, enforce provider quotas in that backend, not in clients.

### Redis
- Do not add now. There are no servers and no shared mutable state.
- Re-evaluate only if Cloud Run runs more than one instance and needs shared rate-limit counters or a shared cache. Never store permanent data in Redis.

### Reliability
- Circuit breakers: formalize the existing provider cooldown flags into one small shared breaker (per provider, failure count, open/half-open) with timeouts per call.
- Timeouts: keep explicit timeouts on every HTTP/Firestore call.
- Exponential backoff with jitter for outbox drain, sync retries, and provider retries. Cap backoff (existing 5-min cap is fine).
- Idempotent jobs: every write is keyed by doc id + version (`updated_at`), so retries converge.
- Monitoring: Firebase budget alerts; Cloud Monitoring alerts for Firestore error rate, read/write spikes, Cloud Run 5xx/latency/instance restarts; crash reporting (Crashlytics or existing logging sink) as a deliberate new dependency decision.
- Disaster recovery: documented runbook, restore test at least once per quarter, recovery time and data-loss targets stated.

### Music player protection
- Sync and backend changes must never touch the player controller's playback path, queue, or position.
- Run cloud work after first frame and after playback starts; do not reload audio on network or sync events.
- Keep offline cache and downloaded audio independent of Firestore and backend availability.

## 5. Implementation Phases

| Phase | Scope | Code changes | Exit criteria |
| --- | --- | --- | --- |
| 0. Approve | Review this audit; confirm Firebase plan (Spark/Blaze), expected users, budget, and whether a backend proxy is wanted | None | Sign-off |
| 1. Low-risk client fixes | Pagination/incremental sync, listener diffing, remove hardcoded Windows path, stop full `localStorage` mirror, tighten rules (`role` and field validation), restrict API keys + App Check decision | Yes, small, tested | Emulator + unit tests pass; read count drops in emulator run; playback unchanged |
| 2. Durable sync and document shape | `sync_outbox` table, backoff drain, track subcollection/compact schema with backward-compatible reads and migration | Yes | Two-client emulator test syncs offline changes and tombstones without data loss |
| 3. Backups and observability | On Spark: local admin-SDK dump script (JSON export of each user's data) + app-side JSON export for the SQLite DB; restore drill from the JSON dump; Firebase console usage checks; optional crash reporting. Managed Firestore exports, Cloud Monitoring, and budget alerts need Blaze and move to the Blaze phase. | Scripts + docs | One successful restore test documented; usage check steps documented |
| 4. Backend decision (needs Blaze) | Cloud Run needs Blaze billing. When Blaze is on (cost can still be $0 inside free tier): Cloud Run proxy with `/healthz`, graceful shutdown, autoscaling, per-user/per-IP limits, provider quota handling; move OTP if needed | New service + client switch via `--dart-define` | Load test of limits; health/restart test; client falls back cleanly |
| 5. Redis (only if needed) | Shared rate-limit/cache state for multi-instance backend | Infra only | Multi-instance limits verified |
| 6. Password security | Re-evaluate KDF (PBKDF2/Argon2id), enable Firebase email/password reset if desired, OTP backend caller verification | Yes, with migration path | Existing users can still sign in |

### Phase 1 Implementation Status

Done in code:

- Playlist restore uses paginated reads and a time-window incremental query (per-user local index + watermark in `app_settings`). A full scan runs on first sync; older remote docs are not re-read on later syncs.
- Realtime playlist listener (`watchForUser`) now sends only changed documents to `applyRemoteChanges`; it no longer triggers a full restore. Own writes that do not change local rows skip the UI reload.
- Radio collection pull is paginated.
- Web: persistent SQLite tables are not mirrored to `localStorage` anymore. Legacy `localStorage` keys are imported once into an empty table (or missing settings keys) and then removed, except for the in-memory fallback database, which still mirrors to `localStorage` because it has no IndexedDB backing. Web SQLite persists in IndexedDB via `sqflite_common_ffi_web`.
- Desktop: removed the working-directory copy and the hardcoded `c:\Users\johnl\All Codes\music` path. SQLite stays in the app support directory.
- `firestore.rules`: explicit `imported_playlists` and `radio_collections` subcollections (other subcollections denied), field allow-lists and type/size caps, tombstone-compatible playlist validation, profile field validation, role cannot be changed by the client, and `user_activity` payload validation. Rules tests extended.
- Updated `e2e/playlist-restore-fixes.spec.ts` because the web mirror assertion no longer applies; the replacement check was not run here (no browser).

Rules deployed: `firebase deploy --only firestore:rules --project pulse-music-d8d01` succeeded on 2026-12-30.

Checks run:

- `flutter analyze` on changed Dart files: no issues.
- `flutter test test/imported_playlist_cloud_restore_test.dart`: 47 passed.
- Firestore emulator rules tests (`cd test/firestore && npm test`): 15 passed.
- Full Flutter suite (`flutter test --exclude-tags live`): 604 passed, 1 skipped, 24 failed. A baseline run without the Phase 1 changes reproduced 22 of the same failures; the other 2 are in the same already-failing files. The failures are in UI/color/network-locator tests, not in the changed sync, rules, or storage code.
- Playwright E2E (`npm run test:e2e`, all 42 tests across mobile/tablet/desktop): 32 passed, 10 failed. The mobile playlist test passes after the assertion update; the other failures are existing New Releases radio, expanded-catalog, and radio-library-button tests.
- Builds: `flutter build web --release` succeeded (582 s); `flutter build windows --release` succeeded; `flutter build apk --debug` succeeded.
- Windows smoke launch: release `music.exe` started and logged the SQLite path in app support (`%APPDATA%\com.example\Pulse Studio\pulse_music.db`). No interactive UI check.
- Android/iOS real-device runs: not done. No Android device/emulator is connected here, and iOS cannot build or run on Windows.

Manual console steps still pending (cannot be done in code or without console/gcloud access):

- Restrict the Firebase web/Android/iOS API keys and OAuth clients to the registered app IDs and web origins. Values collected from the project config and the console screenshots (2026-12-30):
  - Android app `com.example.music`: API key `AIzaSyAH3fmc67nl2zBZMPdoqKtrLrP0CxhoSUc`; registered SHA-1 `d5:cc:58:0e:7c:2c:0c:26:42:3c:ac:2a:16:75:3d:ce:a5:ee:ce:ac`, SHA-256 `0d:d8:de:39:3e:89:4b:8b:be:cd:cf:cc:f3:ff:78:26:e6:06:02:4d:52:76:4a:80:5d:8b:bd:17:08:b2:97:99`. **These match the local debug keystore**, and no `android/key.properties` or release keystore exists. Release builds currently fall back to debug keys. Before Play Store release, create a release keystore and add its SHA-1/SHA-256 to Firebase and the Android OAuth client.
  - iOS app `com.example.music` (bundle ID; no `DEVELOPMENT_TEAM` in project): API key from `ios/Runner/GoogleService-Info.plist`.
  - Web API key `AIzaSyBLQFYzeMwXZ3rOJtK4tmTHpTn1ohCfqeY` is **also embedded for Windows/Linux/macOS desktop** (`lib/main.dart` reuses web options). Do not apply HTTP-referrer restriction to this key while desktop uses it, or desktop Firebase stops working. Either restrict only API scope on this key (Identity Toolkit, Token Service, Firestore, Firebase Installations), or create a separate desktop key and referrer-restrict the web key to the real web origins.
  - Production web origins: still unknown. No Hosting deploy config in `firebase.json` and no deploy workflow in CI. Add the real web host when known (plus `https://pulse-music-d8d01.firebaseapp.com` and `https://pulse-music-d8d01.web.app` if Firebase Hosting/Auth is used).
  - Console check on 2026-12-30: the Credentials page lists 3 API keys (iOS, Android, Browser) and each shows `25 APIs` under Restrictions with **Application restrictions = None** on all three keys (confirmed on the iOS key edit page; the user reports all keys are the same). User later reported trimming the keys to 4 APIs and applying Application restrictions (Android apps / iOS apps / Browser left None) on 2026-12-30. Not verified directly by the agent (no console access); Windows app tested by user after restrictions: sign-in and sync ran with no error (2026-12-30). Web and Android tests still pending. Start of the API list in screenshot: Cloud Datastore API, Cloud Firestore API, Cloud Logging API, Cloud SQL Admin API, Cloud Storage for Firebase API, FCM Registration API, Firebase AI Logic API, Firebase App Check API, Firebase App Distribution API, Firebase App Hosting API, Firebase App Testers API, Firebase Hosting API, Firebase In-App Messaging API, Firebase Installations API, Firebase Management API, Firebase ML API, Firebase Phone Number Verification API, Firebase Realtime Database Management API, Firebase Remote Config API, Firebase Remote Config Realtime API, Firebase Rules API, Firebase SQL Connect API, Identity Toolkit API, ML Kit API, Token Service API. The 25-API list is: Cloud Datastore API, Cloud Firestore API, Cloud Logging API, Cloud SQL Admin API, Cloud Storage for Firebase API, FCM Registration API, Firebase AI Logic API, Firebase App Check API, Firebase App Distribution API, Firebase App Hosting API, Firebase App Testers API, Firebase Hosting API, Firebase In-App Messaging API, Firebase Installations API, Firebase Management API, Firebase ML API, Firebase Phone Number Verification API, Firebase Realtime Database Management API, Firebase Remote Config API, Firebase Remote Config Realtime API, Firebase Rules API, Firebase SQL Connect API, Identity Toolkit API, ML Kit API, Token Service API. Needed client APIs are only Cloud Firestore API, Firebase Installations API, Identity Toolkit API, and Token Service API. Key IDs: Android `7e2a57ae-f1cd-4a66-9c99-a2610caeedd4`, iOS `024c71b1-1936-449c-a57c-02a246e86443`, Browser `3cd0cf3a-7b65-4eab-9ee7-9a5acbd5e6ac`.
  - OAuth 2.0 clients in `pulse-music-d8d01` (Google Auth Platform → Clients): Web `884136192911-v78nm4050vv62cduuu9n92mc4dboggj1` (auto-created; add authorized JS origins/redirect URIs), Android `884136192911-9h70q9as49lc5261qmhbtomvht2r1dom` (package + debug SHA-1), iOS `884136192911-vi9mkg8gnrf6qu8al3riqcv41ppen0l5` (bundle `com.example.music`), Desktop `884136192911-1ef4cg6epptm8hdimcncod8dak2h9qbi` (loopback flow, no origin restriction).
- App Check: free on Spark, but needs a new `firebase_app_check` package, provider setup (reCAPTCHA, Play Integrity, App Attest/DeviceCheck), and confirmation of Windows support before enforcement. No client change in Phase 1. Also note Windows/Linux/macOS use the web Firebase config, so App Check enforcement may block desktop unless a supported desktop provider is added.

## 6. Estimated Infrastructure Costs (USD, order of magnitude)

Verify current pricing before committing. Free tiers still apply on Blaze for Firestore daily ops.

| Service | Free tier | Typical small scale (e.g. ~1k users, ~50k reads/day) | Notes |
| --- | --- | --- | --- |
| Firebase Auth | Email/password and Google within free monthly active user tiers | $0 at small scale | Check Identity Platform pricing above free MAU |
| Firestore | ~50k reads, 20k writes, 20k deletes per day; 1 GiB storage | Usually $0–$5/month; grows with reads per restore | Current full-collection restore amplifies reads; incremental sync keeps this near $0 |
| Cloud Storage (backups) | 5 GB free | < $1/month | Firestore exports are small |
| Cloud Scheduler | 3 jobs free | $0–$0.10/job/month | One daily backup job |
| Cloud Functions | 2M invocations/month free | $0–$2/month if used | Only if chosen over Cloud Run |
| Cloud Run | 2M requests/month, free vCPU/GiB-second quota | $0–$5/month at low traffic; ~$15–$30/month for 1 always-on small instance | Only if backend is justified; min 0 keeps idle cost at 0 |
| Memorystore Redis | No free tier | ~$35–$40/month basic 1 GB | Do not add until multi-instance need |
| Gmail / Apps Script | Free (100 emails/day) | $0 | Hard quota; upgrade path is Cloud Functions + email provider |
| Monitoring / Logging | Free tiers | $0–$5/month | Budget alerts are free |

Total for Phases 1–3 at small scale: about $0–$10/month. On Spark the target is $0, so Phase 3 must avoid Cloud Storage, Cloud Scheduler, and Cloud Monitoring. Adding Redis would multiply the bill and is not needed now.

## 7. Security and Disaster Recovery Plan

### Security
- Keep deny-by-default rules. Split `allow read, write` into explicit operations; validate fields and types; cap `tracks` array size, string lengths, and `gradient_colors` length; block client writes to `role` or restrict it to admins; keep one-level subcollection unless track subcollection is adopted (then extend rules + tests).
- Enable App Check for Firebase (Android/iOS/Web/Windows) after the client changes; enforce in Firestore rules later.
- Restrict the Firebase/web API key and OAuth clients to the registered app IDs and origins.
- Move the Apps Script URL to a `--dart-define` build input and rotate it if it has leaked; add Firebase ID token verification before accepting OTP requests; keep the existing OTP/token hashing and rate limits.
- Treat `google_oauth.local.json` as local-only. Never commit it. Desktop OAuth secrets are not confidential; use PKCE where possible.
- Do not mirror `users`/`user_sessions` to `localStorage`. Prefer OS secure storage on mobile/desktop (already used for some credentials).
- Plan KDF upgrade for local password hashes (hash re-write on next successful login).
- Keep secrets out of source; document env/`--dart-define` names in README (already partly done).

### Disaster recovery
- Firestore: enable scheduled managed backups/exports to Cloud Storage; keep 7 daily + 4 weekly; test restore to a separate project/emulator quarterly; document who can restore and how long it takes.
- SQLite: user-visible export/import backup of the DB file (mobile/desktop), with clear location; rely on OS backup for app data; no automatic copy to arbitrary folders.
- Web: treat browser storage as a cache, not a backup; server copy in Firestore is the recovery source for synced accounts.
- Apps Script: keep `Code.gs` in repo and README deployment steps; deployment is one manual redeploy. Note the quota and single-account dependency. If password reset becomes critical, move OTP to Cloud Functions/Cloud Run with an email provider and budget.
- External providers: keep multiple resolution paths (already present: JioSaavn → YouTube → SoundCloud → Archive.org → iTunes/Deezer preview). Add circuit breaker and cached metadata so a dead provider degrades instead of failing.
- Runbook: capture steps for Firestore outage (app works offline; queue syncs), Auth outage (local accounts still sign in), provider outage (fallback chain), OTP outage (admin contact path), and backup restore.

## 8. Testing and Deployment Plan

### Testing
- Unit/widget tests (existing suite): add for incremental sync window, outbox ordering/backoff, tombstone races, large-playlist split/merge, rules validation helpers, and no-reload playback guard with sync events.
- Firestore emulator tests (`test/firestore`): extend for new field validation, track subcollection, `user_activity`, role protection.
- Two-client emulator integration test: device A imports/deletes offline, device B syncs and sees the result; no data loss.
- Playwright E2E (`@playwright/test`, existing `mobile` 390×844, `tablet` 820×1180, `desktop` 1440×900 projects): add minimal critical flows for any UI-visible sync status and offline/online behavior; check no overflow at all three viewports. Run only the changed specs during development.
- Backup restore drill: documented, repeatable, not automated first.
- Load check only if a backend is added: rate limits per user/IP, health check, graceful shutdown under load.

### Deployment
- Phase 1–2 are client-only: ship behind existing build flags; keep backward-compatible Firestore reads (old docs with inline `tracks` still load); bump DB schema version with tested migrations; release to one platform first (Android or Web) before all four.
- Deploy rules with `firebase deploy --only firestore:rules` only after emulator tests pass; keep rules in repo.
- Phase 3 infra (scheduled export, alerts) is additive and has no client impact.
- Phase 4 backend: deploy the Cloud Run proxy and point provider calls at it with `--dart-define=PULSE_PROXY_URL` (client fallback to direct calls when empty), while the password-recovery API uses `--dart-define=PULSE_BACKEND_URL` for its `apps_script/Code.gs` endpoint. Keep old path until metrics show stability.
- CI: extend the existing workflow to run rules tests on rule changes and optionally a web build + Playwright smoke job. Do not add broad E2E to every push if build time is high.

## Review Decisions and Open Points

Confirmed: Spark (free) plan, $0 budget, all four platforms, keep Apps Script password reset.

Open points before Phase 4:

1. The owner wants a provider proxy, but Cloud Run / Cloud Functions need the Blaze plan (billing account with a card). Free-tier usage can still be $0. Choose one: (a) stay on Spark and keep Phases 1–3 client-only, or (b) enable Blaze when Phase 4 starts.
2. Expected users and playlists per user (numbers) for capacity checks.

Phase 1 needs no billing and can start after approval.
