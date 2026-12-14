# Note

A minimal, offline-first note-taking app with sync across devices.

## Architecture

```
┌───────────────┐     ┌─────────────────────┐     ┌───────────────┐
│  Flutter App  │◄───►│  Cloudflare Worker  │◄───►│  Turso        │
│ (Drift / FTS5)│     │  (Hono + Drizzle)   │     │  (libSQL)     │
└───────────────┘     └─────────────────────┘     └───────────────┘
        ▲                        ▲
        │                        │
┌───────┴────────┐               │
│   macOS App    │◄──────────────┘
│ (Swift/SQLite) │
└────────────────┘
```

### Mobile (`lib/`)

- **Flutter** (Dart), Android and iOS
- **Drift** (SQLite) for local persistence with reactive streams
- **FTS5** full-text search on title and plain-text content
- **AppFlowy Editor** for rich-text editing (block-based JSON)
- **Operation queue** (`SyncOps` table) for offline changes, stored per account and pushed on the next sync
- Two Android flavors: `dev` (`.dev` application id suffix) and `prod`

### Backend (`server/`)

- **Cloudflare Workers** running a **Hono** app, deployed with the `cf` CLI
- **Turso** (libSQL) through **Drizzle ORM**, using the web client
- JWT auth with `jose` (HS256) and `bcryptjs` password hashing
- A sync endpoint with cursor-based pulls and per-operation conflict resolution

### Desktop (`note-desktop/`)

- **Swift** / Swift Package Manager, macOS 14+
- Three-pane split view (folders / notes / editor) with a native toolbar, context menus, search and inline rename
- Local SQLite persistence with FTS5. It speaks the same sync protocol as mobile, but the local tables are separate: the search index holds the note text extracted from the editor JSON, not the JSON itself
- Shared AppFlowy JSON content format, so notes are compatible with mobile
- Auth, note and folder CRUD, trash, pin, and sync

## Sync protocol

```
POST /api/sync   (Authorization: Bearer <jwt>)
Client → Server:  { cursor, ops: [{ id, type, entityType, entityId, updatedAt, payload }] }
Server → Client:  { nextCursor, notes[], folders[], deleted[], processedOpIds[], errors? }
```

- **Conflict resolution:** last write wins by `updatedAt`, which is the time of the edit on the device. An upsert, or a note hard delete, is skipped when the server copy has a later `updatedAt`. A folder delete always wins.
- **Every edit stamps `updatedAt`,** including pin, move to folder, trash and restore. An edit that keeps the old timestamp can lose to the server copy or never reach other devices.
- **`null` means cleared.** Payloads always carry every field. `folderId: null` moves a note out of its folder, and `deletedAt: null` restores it from the trash.
- **Timestamps are UTC ISO 8601 strings** ending in `Z`. A date that is not a string (for example a number) is rejected, and that op stays queued. Storing it would give a wrong date.
- **Soft deletes:** tombstones are sent in `deleted`. A folder delete is always a soft delete on the server, so other devices learn about it, and the notes inside are detached. Their change time is bumped so every device pulls the new `folderId`.
- **Cursor:** the server stamps each row with its own change time (`changed_at`) when it stores it. Pulls use that time, not the client's `updatedAt`, so an edit made offline still reaches devices that synced after it was made. The cursor is opaque to clients. The server returns it ten seconds behind its clock, so a write committed during a request is not skipped; rows that arrive twice are harmless, because clients upsert.
- **Offline queue:** each op is stored with the account that made it and is pushed only with that account's token. Only the newest op per entity is sent, in batches of 100. The client deletes an op only when its id appears in `processedOpIds`.
- **Expired session:** a `401` signs the app out and returns to the login screen. Local notes and queued ops are kept for that account and sync after its next sign-in.
- **More than one account on a device:** each account's notes stay on the device, but only the signed-in account's notes are shown, synced and scheduled for reminders.

## Getting started

### Prerequisites

- Flutter SDK >= 3.5.4
- Node.js 22.18+ (the `cf` CLI cannot load its config under Bun)
- Bun, for the server tests (`npm test`)
- A Turso database and a Cloudflare account
- macOS with Xcode command line tools (Swift 6, for the desktop app)

### Mobile app

```bash
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter run --flavor dev
```

Release APKs, one per ABI:

```bash
flutter build apk --release --split-per-abi --flavor prod
# build/app/outputs/flutter-apk/app-<abi>-prod-release.apk
```

Flutter may print "Gradle build failed to produce an .apk file" for flavored builds. The files are still written to the path above.

Tests:

```bash
flutter test
```

The API URL is set in `lib/services/api_service.dart` (mobile) and `note-desktop/Sources/Services/ApiService.swift` (desktop).

### Server

```bash
cd server
npm install
cp .env.example .dev.vars   # TURSO_DATABASE_URL, TURSO_AUTH_TOKEN, JWT_SECRET
npm run dev                 # cf dev on http://localhost:5173
npm run typecheck
```

Schema changes (needs `TURSO_DATABASE_URL` and `TURSO_AUTH_TOKEN` in the environment):

```bash
npm run db:generate
npm run db:migrate
```

Run `db:migrate` **before** `npm run deploy` when a release adds a migration. The Worker reads columns that the migration creates. Migration `0001_sync_change_clock` adds `changed_at` and sets it on every existing row, so each device pulls its data once on its next sync.

Deploy:

```bash
npm run deploy                          # cf deploy
cf deploy --secrets-file <file>         # first deploy only: NAME=value lines
cf workers secrets update <NAME> --worker notes-api --type secret_text   # later secret changes
```

`.dev.vars` is gitignored. The Worker needs three secrets: `TURSO_DATABASE_URL`, `TURSO_AUTH_TOKEN` and `JWT_SECRET`. Changing `JWT_SECRET` invalidates every issued token, so all clients must sign in again.

Signup requires a valid email address and a password of 8 to 72 bytes. Login is not checked, so accounts created earlier still sign in.

Tests (uses Bun, which `npm test` runs):

```bash
npm test                  # sync engine against a local libSQL database, signup rules
```

### Known limitations

- Session tokens never expire, and there is no way to revoke a single token. Rotating `JWT_SECRET` signs everyone out.
- Session tokens are stored in plain app preferences (SharedPreferences on Android, UserDefaults on macOS), not in the Keychain or secure storage.
- Local databases are not encrypted at rest.

### Desktop (macOS)

```bash
cd note-desktop
swift build
swift run
```

Tests (needs macOS):

```bash
swift test
```

To build a `.app` and `.dmg`, run `scripts/package.sh`.
