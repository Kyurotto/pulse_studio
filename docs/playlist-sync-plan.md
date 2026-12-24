# Playlist Cross-Device Sync — Implementation Plan

Status: P0 core implemented (this pass). Full coverage pending review.

## Goal
Imported playlists saved on one device (Android/iOS phone, Windows, or browser)
appear on the same Firebase account's other devices. SQLite stays the fast,
offline-first store; Firestore is the cross-device source of truth for Firebase
users only.

## Decisions (confirmed)
- Firestore rules live in the repo (`firestore.rules`, `firebase.json`).
- Restore is **cloud merge, additive, newest-wins per playlist** (`updated_at`).
- Deletion propagates as a **tombstone** (`is_deleted = true`), never a hard
  cloud delete, so a removed playlist is not resurrected on another device.
- Local-only accounts (no Firebase UID) keep importing **locally**, labelled
  “This device only”. Guests who are not signed in at all are gated to sign-in
  before a link import.
- Out of scope: downloaded audio / offline cache (device-local by design).

## Data contract
`users/{uid}/imported_playlists/{playlistId}`
```
{
  id, title, subtitle, spotify_url, image_url,
  gradient_colors: [int...],
  is_deleted: bool,
  created_at: int (epoch ms),
  updated_at: int (epoch ms),
  tracks: [ { id, title, artist, album, duration_ms, image_url, audio_url,
              lyrics, genre, is_preview, is_youtube_audio,
              youtube_video_id, is_explicit } ]   // array order == play order
}
```
Reads accept legacy `Timestamp` values for `updated_at`/`created_at`.

## Ownership contract
- Client: every read/write targets `users/{auth.uid}/...`; playlist writes are
  keyed by the live `FirebaseAuth.currentUser.uid` (never by the SQLite account
  id), so a desktop device-local account still writes into its own UID tree.
- Rules: `request.auth.uid == uid` on `/users/{uid}` and its subcollections;
  `/user_activity/{uid}` likewise.

## Rollback note

Per-account stored IDs (`__u_<userId>` on Explore radio and `download-*`
playlists) let same-titled copies coexist across accounts. Older builds that
delete by title without an owner filter can therefore mark another account's
row deleted, and returning to this build does not clear that flag. Avoid
downgrade writes on shared devices, or remove/resolve the affected rows before
returning to this build.

## Desktop identity bridge (done)
Root cause of Windows↔Android invisibility: the Windows Google button only
created a *local* SQLite account and never attached a Firebase identity, while
Android signs in with `GoogleAuthProvider`. Gaps fixed:
- `google_desktop_sign_in_io.dart` now returns the OIDC `id_token`, and
  `AuthService._signInWithGoogleOnWindows` calls
  `FirebaseAuth.signInWithCredential(GoogleAuthProvider.credential(idToken:))`
  before falling back to the local login. A failed/absent bridge still logs in
  locally (imports then stay “this device only”).
- `main.dart` initializes Firebase on desktop with explicit options
  (`firebaseWebOptionsFromEnvironment()`); previously `Firebase.initializeApp()`
  without options failed silently on Windows.
- `CloudPlaylistSyncService.restoreForUser` keys Firestore by `currentUser.uid`
  and uses the caller's local id only for SQLite rows, so desktop restores
  Android's cloud copy into the local account.

### Windows plugin registration (the real blocker)
The Windows release never initialised Firebase because the three Firebase
plugins were not compiled or registered at all. With no `firebase_core`,
`firebase_auth`, or `cloud_firestore` plugin, `Firebase.initializeApp()` could
never succeed on Windows, `Firebase.apps` stayed empty, and every import fell
back to `localOnly` — no matter how many times the user signed in with Google.

#### Root cause: the project's own CMakeLists strips them
`windows/CMakeLists.txt` rewrote `windows/flutter/generated_plugins.cmake` and
`generated_plugin_registrant.cc` on every configure and deleted every
`firebase_core` / `cloud_firestore` / `firebase_auth` line from them (see the
"requires VS 2022 toolset" block). Flutter regenerates the correct files at the
start of every build, then CMake deletes the Firebase entries again — which is
why `flutter pub get` shows Firebase present and `flutter build windows` shows
it missing. The earlier "tool skipped regeneration because it is up-to-date"
message was a red herring.

#### Deterministic fallback (always active)
The runner no longer depends on the generated list:
- `windows/CMakeLists.txt` calls `add_subdirectory` and links any Firebase
  plugin missing from `FLUTTER_PLUGIN_LIST` (guarded by `IN_LIST`, so it is a
  no-op if the generated file is ever correct) and defines
  `PULSE_MANUAL_FIREBASE_PLUGINS`.
- `windows/runner/flutter_window.cpp` then calls the three
  `*PluginCApiRegisterWithRegistrar` functions itself under that define.

#### Firebase C++ SDK on Visual Studio 2019
The SDK (`firebase_cpp_sdk_windows_13.13.1.zip`, ~920 MB) ships libraries in a
folder named `VS2019`, but they are **compiled against a newer MSVC STL**. The
"requires VS 2022" note is therefore right in spirit: linking them with the
VS2019 14.29 STL fails with `LNK2019`/`LNK2001` on internal helpers such as
`__std_find_trivial_1`, `_Cnd_timedwait_for_unchecked`, `_Avx2WmemEnabled` and
`_Thrd_sleep_for`.

`windows/CMakeLists.txt` fixes that without installing another toolset: it picks
the newest MSVC toolset installed on the machine (14.52 from VS 2026 here) and
adds its `lib/x64` directory as a link directory, so those symbols resolve from
that toolset's import libraries. The system CRT is already 14.52, which is what
the app loads at runtime. This means a machine that builds the app needs a
toolset newer than 14.29; if only VS2019 is installed, install the VS 2022/2026
C++ build tools (or copy a newer `msvcp140.dll`/`vcruntime140.dll` next to the
executable for distribution to machines without it).

A second failure is unrelated to the SDK: Flutter's `APPLY_STANDARD_SETTINGS`
defines `_HAS_EXCEPTIONS=0` for every Windows plugin, and the Firebase plugins
use `<any>` (`std::any`) in their generated channel code. With the 14.29 STL,
`_HAS_EXCEPTIONS=0` makes `<any>` reference `std::bad_cast(char const*)`, a
symbol that no MSVC runtime exports, so the link fails on `bad_cast` too. The
CMake file adds `/U_HAS_EXCEPTIONS` to the three Firebase plugin targets only,
which restores the normal inline `bad_cast` definition.

Remaining gotchas:

1. CMake selects the SDK library folder from `CMAKE_BUILD_TYPE`, which is empty
   with the Visual Studio multi-config generator, so it always resolves to the
   `Debug` folder even for `--release`. `windows/CMakeLists.txt` copies the
   `Release` libraries into the matching `Debug` folder: `MD → MD` and
   `MT → MT`. Mixing them fails with `LNK2038: RuntimeLibrary mismatch`.
2. The ~920 MB download is fragile on slow links and CMake's `file(DOWNLOAD)`
   aborts on a connection reset. If it dies, resume it and let CMake reuse the
   cached zip plus the extracted tree:

```powershell
$url = "https://dl.google.com/firebase/sdk/cpp/firebase_cpp_sdk_windows_13.13.1.zip"
$out = "build\windows\x64\firebase_cpp_sdk_windows_13.13.1.zip"
curl.exe -C - --retry 10 --retry-all-errors -o $out $url
# size must be 963835368 bytes, then:
$cm = "C:\Program Files (x86)\Microsoft Visual Studio\2019\BuildTools\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe"
New-Item -ItemType Directory -Force build\windows\x64\extracted | Out-Null
Push-Location build\windows\x64\extracted; & $cm -E tar xf ..\firebase_cpp_sdk_windows_13.13.1.zip; Pop-Location
```

Verify success by checking that `build\windows\x64\runner\Release` contains
`firebase_core_plugin.dll`, `cloud_firestore_plugin.dll`, and
`firebase_auth_plugin.dll`.


### Desktop auto re-auth (done)
The `firebase_auth` Windows plugin stores no session on disk, so the Firebase
session disappeared on every restart. Now:
- The desktop OAuth flow requests `access_type=offline` + `prompt=consent`, and
  returns the Google `refresh_token`.
- `AuthService._signInWithGoogleOnWindows` stores it in secure storage
  (`SavedCredentialStore`, per-email key, Windows DPAPI).
- On startup `AuthService` exchanges it via
  `refreshGoogleIdToken()` and calls `signInWithCredential`, restoring the
  Firebase user without a Google popup.
- `CloudPlaylistSyncService.restoreForUser` awaits
  `AuthService.ensureDesktopSession()` (6 s cap) instead of guessing with a
  1.5 s timer, then pulls/pushes.
- `signOut` deletes the stored refresh token so signing out really stops sync.

Release-build note: `google_oauth.local.json` is git-ignored, and a built app's
working directory is its own folder, not the project root. So
`windows/CMakeLists.txt` now copies the file next to the executable when it
exists, and `_loadLocalGoogleOAuthConfig()` also searches the executable folder
(plus a few parents) instead of only `Directory.current`.

Note: after this change the user must complete **one** Google sign-in on
Windows (the consent screen grants offline access). Every later launch re-attaches
silently.


## P0 core (done)
1. Observable save — `LocalDatabase.saveImportedPlaylist` now awaits Firestore
   and returns `CloudSyncOutcome` (`synced` / `localOnly` / `pending`).
2. Restore — `CloudPlaylistSyncService.restoreForUser(uid)` pulls cloud docs
   into SQLite newest-wins, honouring tombstones and legacy delete markers.
3. Reconcile/retry — same call pushes local playlists missing or newer than the
   cloud snapshot, so offline imports sync when connectivity returns.
4. Gating — link import rejected for guests; local-only accounts allowed with a
   “this device only” notice; cloud pending failure shown, not reported as
   success.
5. Tombstone — `deleteImportedPlaylist` writes `is_deleted: true` to Firestore.
6. Rules + emulator config — `firestore.rules`, `firebase.json`,
   `test/firestore/rules.test.js` (needs `npm i` in `test/firestore`).
7. Restore is invoked at the top of `loadSavedPlaylists`, which runs at
   controller init and on auth changes (all three platforms).

## Build verified (done)
`flutter build windows --release` now links `firebase_core`, `cloud_firestore`
and `firebase_auth` into `music.exe`, and a smoke launch of the Release binary
initializes Firebase (no `[MusicApp] Firebase not configured` fallback line).
The two link failures were fixed in `windows/CMakeLists.txt`:

1. `_HAS_EXCEPTIONS=0` (from Flutter's `APPLY_STANDARD_SETTINGS`) made the VS2019
   14.29 `<any>` reference `std::bad_cast(char const*)`, which no MSVC runtime
   exports. `/U_HAS_EXCEPTIONS` is now applied to the three Firebase plugin
   targets only.
2. The prebuilt SDK libs need newer STL imports (`__std_*`,
   `_Cnd_timedwait_for_unchecked`, `_Avx2WmemEnabled`, `_Thrd_sleep_for`). The
   newest installed MSVC toolset's `lib/x64` (14.52 here) is added as a link
   directory for the app target.

The Firebase plugins are `STATIC` libraries, so their `.lib` is linked into the
exe and only non-static artifacts are copied into the Release folder.

Remaining end-to-end check (needs a signed-in account): sign in with Google on
Windows, import a playlist, confirm the document appears under
`users/<uid>/imported_playlists`, then reopen the Android app and confirm the
library populates.

## Follow-ups (next pass, after review)
- Deletion tombstone retry when offline (currently awaited, best-effort).
- Preserve cloud `created_at` ordering when a row is only remote; verify dashboard
  ordering after restore.
- Emulator multi-client integration test (two app instances, one uid).
- Widget test for the “this device only” / “sync pending” banners.
- Account-switch isolation test: signing out A then in B must not show A's
  cloud playlists (local rows are scoped by `user_id`; confirm no leakage via
  guest fallback in `getImportedPlaylistsForUser`).
- Desktop isolation: assert the live Firebase session's email matches the
  signed-in local account before writing/restoring, so a stale desktop session
  can never target another account's UID tree.
