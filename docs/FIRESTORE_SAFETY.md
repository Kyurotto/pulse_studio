# Firestore Safety Policy

Firestore contains persistent user data. No change can guarantee that data is impossible to lose, so changes must minimize risk and make affected behavior reviewable before touching production.

## Project boundaries

- This is a shared Flutter app for Android/iOS phones, Windows, and web. Keep shared Firestore behavior in the existing shared data and auth services.
- Make a platform-specific change only when the requested feature is missing on that platform and existing shared code cannot provide it. Check current platform wiring first. Do not duplicate a feature or extend it to another platform when it already works there.
- Keep SQLite as the local/offline store and Firestore as the account-scoped cloud store. Follow `docs/playlist-sync-plan.md` unless the user approves a reviewed design change.

## Data protections

- Never run destructive production operations during development or verification. This includes clearing a project, deleting collections/documents, overwriting user data, or deploying permissive rules.
- Never use production Firestore for tests. Use the Firestore emulator and test fixtures. Keep real user data, credentials, and production identifiers out of tests and logs.
- Scope user-data reads and writes to the currently authenticated Firebase UID (`users/{uid}/...`). Never trust a caller-provided UID or use a local SQLite account ID as a Firebase UID.
- Preserve existing fields and documents during updates. Prefer narrowly scoped, additive writes. Do not replace whole user documents or collections to change one field or document.
- Do not hard-delete synced records that another device may restore. Follow the existing imported-playlist tombstone behavior unless an explicitly reviewed migration changes it.
- Keep Firestore rules deny-by-default. New collections and access paths need explicit ownership checks and emulator rule tests before deployment.
- Do not change Firebase project selection, credentials, indexes, rules, or deployment configuration as a side effect of an unrelated feature.

## Firestore-affecting code changes

1. Before editing, identify the data path, readers, writers, auth identity source, local SQLite interaction, and platforms already using the feature. Explain the intended behavior and data risk; ask before coding when the request does not clearly authorize that Firestore behavior change.
2. Trace shared code and callers with the project knowledge graph first. Check the Firestore rules, sync plan, and focused tests.
3. Keep the change minimal. Preserve account isolation, offline behavior, merge semantics, and compatibility with existing documents.
4. Validate against the emulator with focused tests. Never verify by editing or deleting production records. Static review alone does not prove data safety.
5. Before a production rules/data migration or deployment, present the exact change or command, target Firebase project, recovery plan, and expected data effects for explicit user approval. Do not execute it without approval.
6. Report files and behaviors changed, emulator checks performed, and remaining uncertainty. If safe validation is unavailable, stop before any production write or deployment.

## Platform scope

Phone means Android and iOS; desktop and browser refer to the existing Flutter Windows and web targets. Keep the shared Firestore contract consistent. If a feature is absent on one target, implement only its missing platform wiring and leave targets that already support it untouched. Verify support in the implementation instead of inferring it from UI or plugin differences.
