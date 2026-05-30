# AGENTS.md

Guidance for AI coding agents working in this repository. Read this before making changes.

## Project Overview

**cursor-sync** synchronizes Cursor (VS Code) `settings.json` and `keybindings.json` to a Postgres-backed REST service. It syncs on file change, reconciles local vs. remote on startup, and exposes a manual sync command. Conflict detection uses a three-way comparison (local / remote / last-synced) with content hashing; resolution is last-write-wins with an explicit user prompt on genuine conflicts.

Two deliverables in one repo:

```
cursor-sync/
├── AGENTS.md                  # this file
├── .cursor/rules/             # Cursor agent rules (references this file)
├── backend/                   # .NET REST API + Postgres
└── extension/                 # Cursor/VS Code extension (TypeScript)
```

## Architecture Principles (apply to both projects)

- **One class/interface per file.** File name matches the type name.
- **Dependency injection everywhere.** No `new`-ing collaborators inside business logic; inject abstractions.
- **Single responsibility.** Endpoints route, services hold logic, repositories own data access. No leaking SQL into services or HTTP concerns into repositories.
- **Proportionate design.** This is a small service. Do not introduce layers, abstractions, or configurability that the current requirements don't call for. See `.cursor/rules` for the behavioral guardrails.

---

## Backend — `backend/CursorSync.Api`

### Stack

- .NET 10, ASP.NET Core Minimal API
- Npgsql + Dapper for data access (no EF Core; schema is managed by `schema.sql`)
- Built-in `Microsoft.Extensions.Logging` (`ILogger`) to console
- xUnit + NSubstitute + FluentAssertions for tests

### Layout

```
backend/
├── CursorSync.sln
├── schema.sql                          # canonical DDL (config_sync + history + trigger)
├── CursorSync.Api/
│   ├── Program.cs                      # composition root: DI registration, Serilog, endpoint mapping
│   ├── appsettings.json                # non-secret defaults
│   ├── appsettings.Development.json    # dev connection string lives here (gitignored if it has secrets)
│   ├── Endpoints/
│   │   └── ConfigEndpoints.cs          # MapConfigEndpoints extension; routing + HTTP status mapping only
│   ├── Services/
│   │   ├── IConfigService.cs
│   │   └── ConfigService.cs            # orchestration, conflict/version logic, logging
│   ├── Repositories/
│   │   ├── IConfigRepository.cs
│   │   └── ConfigRepository.cs         # Dapper queries; the upsert with version guard lives here
│   ├── Data/
│   │   ├── IDbConnectionFactory.cs
│   │   └── NpgsqlConnectionFactory.cs  # opens IDbConnection from the resolved connection string
│   └── Models/
│       ├── ConfigRecord.cs             # full row (content + hash + version + metadata)
│       ├── ConfigMeta.cs               # cheap startup-check projection (hash + version + updatedAt)
│       ├── ConfigUpsertRequest.cs
│       └── UpsertResult.cs             # status enum (Ok | Conflict) + record
└── CursorSync.Api.Tests/
    ├── Services/ConfigServiceTests.cs  # unit tests, repository mocked via NSubstitute
    └── Repositories/ConfigRepositoryTests.cs  # integration tests (Testcontainers Postgres), optional/CI-gated
```

### Endpoints (v1)

```
GET  /api/config/{fileType}        -> 200 ConfigRecord | 404
GET  /api/config/{fileType}/meta   -> 200 ConfigMeta   | 404   (cheap startup check; hash only)
PUT  /api/config/{fileType}        -> 200 ConfigRecord | 409 ConfigRecord (version conflict)
GET  /healthz                      -> 200
```

`fileType` is constrained to `settings` | `keybindings`. Rollback/history endpoints are **not** in v1; the history table and trigger exist so data accumulates, but no API surface reads them yet. Do not add rollback endpoints unless explicitly requested.

### Concurrency

`PUT` carries `expectedVersion`. The repository upsert applies a `WHERE version = @ExpectedVersion` guard and `RETURNING *`. Zero rows returned means the version moved underneath the caller: the service fetches current state and returns `409` with that record so the client can reconcile. Never reset or decrement `version` — it is monotonic and the extension depends on that.

### Configuration

- **Connection string key:** `ConnectionStrings:CursorSync`.
- **Development:** value lives in `appsettings.Development.json`. If it contains a real credential, gitignore that file and commit an `appsettings.Development.example.json`.
- **Production:** supplied via environment variable `ConnectionStrings__CursorSync` (double underscore maps to the `:` separator). .NET's default configuration provider order means the env var overrides `appsettings.*` automatically — no code branching on environment.
- Resolve once via `builder.Configuration.GetConnectionString("CursorSync")` and inject it into `NpgsqlConnectionFactory`. Do not read configuration from inside services or repositories.

### Logging

Built-in `Microsoft.Extensions.Logging` to the console. The app runs in a Coolify Docker container, which captures stdout/stderr — no file sink needed; logs are viewed in the Coolify dashboard.

- Use the default `AddConsole` logging that `WebApplication.CreateBuilder` wires up. Set log levels via `appsettings.json` `Logging:LogLevel` (and override per-environment as needed).
- Inject `ILogger<T>` into services. Log: every upsert (file type, device, resulting version), every `409` conflict (expected vs. actual version), and all unhandled exceptions.
- Never log connection strings or full config payloads. Log content **hashes**, not content.

### Database

- Canonical DDL is `schema.sql`: `config_sync` (one row per user+file_type, unique constraint), `config_sync_history`, and the `BEFORE UPDATE` trigger `trg_archive_config_version` that archives prior content when the hash changes.
- `content` columns are `TEXT`, not `jsonb` — Cursor writes JSONC (comments, trailing commas) and round-trips must be byte-exact.
- Postgres 17, runs in Docker; the API runs on the host.

### Testing

- Service layer: pure unit tests, repository and logger substituted with NSubstitute. Cover the conflict path (409), happy-path upsert, and not-found.
- Repository layer: integration tests against a real Postgres via Testcontainers. Keep these out of the default `dotnet test` fast loop if they slow CI; gate behind a trait/category.
- Every PR-equivalent change to service logic must ship with or update tests.

---

## Extension — `extension/`

### Stack

- TypeScript, bundled with **esbuild**, output `dist/extension.js`
- `engines.vscode`: `^1.105.0` (commands auto-activate since 1.74 — no `onCommand` entries in `activationEvents`)
- Packaged to `.vsix` via `@vscode/vsce` and sideloaded into Cursor (Cursor is not on the VS Code Marketplace publish flow)
- Tests: pure-logic units via a fast runner (mocha/vitest, no editor host) + `@vscode/test-cli` for host integration

### Layout

```
extension/
├── package.json                # manifest: engines, contributes (commands/config), scripts
├── esbuild.js                  # bundle config
├── tsconfig.json
├── src/
│   ├── extension.ts            # activate/deactivate; wires dependencies (composition root)
│   ├── core/
│   │   └── SyncManager.ts      # startup reconcile, push-on-change, conflict resolution
│   ├── services/
│   │   ├── ApiClient.ts        # typed REST client (fetch), retry/backoff
│   │   ├── ConfigFileService.ts# locate + read/write settings & keybindings (paths via globalStorageUri)
│   │   ├── HashService.ts      # canonical JSON + SHA-256 (JSONC-safe fallback)
│   │   └── StateStore.ts       # wraps context.globalState (last-synced hash/version, deviceId)
│   ├── watchers/
│   │   └── ConfigWatcher.ts    # debounced FileSystemWatcher on both files
│   ├── util/
│   │   └── debounce.ts
│   └── models/
│       └── types.ts            # FileType, RemoteMeta, ConfigRecord DTOs
└── test/
    ├── unit/                   # HashService, conflict-decision logic — no vscode host
    └── integration/            # @vscode/test-cli, exercises command registration & activation
```

### Sync behavior

- **On change:** `FileSystemWatcher` (debounced ~2s) on both files. Reads, canonicalizes, hashes, compares to `StateStore.lastSyncedHash`. If changed, `PUT` with `expectedVersion`.
- **On startup:** `GET /meta` for each file, compute local hash, three-way compare against `lastSyncedHash`:
  - local changed only → push
  - remote changed only → pull
  - both changed → conflict prompt (`Keep Local` / `Keep Remote` / `Open Diff`)
- **Self-write awareness:** programmatic writes (pull) re-trigger the watcher, but the hash matches `lastSyncedHash` so the push no-ops. Don't add suppression machinery unless a real bug demands it.

### Commands (`contributes.commands`)

```
cursorSync.syncNow      # bidirectional reconcile
cursorSync.pushLocal    # overwrite remote
cursorSync.pullRemote   # overwrite local
cursorSync.showStatus   # last sync time / version / device
```

### File paths

Derive the `User/` directory from `context.globalStorageUri` (walk up two levels), not hardcoded OS paths. This is the fragile spot — verify the resolved path actually points at the folder containing `settings.json` **in Cursor specifically**, not just VS Code.

### JSONC handling

`settings.json` / `keybindings.json` are JSONC. Never `JSON.parse` them strictly anywhere that must not throw. `HashService` canonicalizes with a fallback to trimmed raw text on parse failure; use `jsonc-parser` if robust structural parsing is ever needed.

### Testing

- Pure logic (`HashService`, the conflict decision matrix) is host-independent by design — test it with a fast runner, no Electron.
- `SyncManager` takes all collaborators via constructor injection so it's unit-testable with stubbed `ApiClient` / `ConfigFileService` / `StateStore`.
- Reserve `@vscode/test-cli` integration tests for things that genuinely need the host: command registration, activation, file watching.

---

## Conventions Summary

- **Comments:** XML doc comments on public .NET members; JSDoc/TSDoc on exported TS members. Comment intent, not mechanics. Do not remove or rewrite comments you don't understand.
- **Commits/changes:** surgical. Every changed line should trace to the task. Don't refactor adjacent code "while you're there."
- **Secrets:** never commit real connection strings; never log secrets or config content.
- **Schema:** `schema.sql` is the source of truth. Update it and note the change; don't drift the DB out of band.