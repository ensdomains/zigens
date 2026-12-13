# AGENTS.md - ENSv2 Indexer Development Guide

This file provides guidelines for agentic coding agents working on this codebase.

## Project Overview

ENSv2 Indexer is a high-performance Ethereum Name Service indexer written in Zig. It indexes both ENS V1 (legacy) and ENS V2 (new) contract events on Ethereum, provides a GraphQL API, and supports webhooks.

- **Language**: Zig 0.16.0+
- **Database**: SQLite
- **Build System**: Zig build

## Build Commands

> **Newer host glibc note:** if `zig build` fails to *link* with
> `fatal linker error: unhandled relocation type R_X86_64_PC64 ... crt1.o:.sframe`,
> your system glibc/gcc CRT objects are too new for Zig's linker. Pin glibc to
> the host version and re-point the system lib search path, e.g. for glibc 2.43:
> `zig build <step> -Dtarget=native-native-gnu.2.43 --search-prefix /usr`
> (`ldd --version` shows the version; `--search-prefix` lets it still find libsqlite3).

```bash
# Build all binaries
zig build

# Run all tests
zig build test

# Run specific test steps
zig build test-filters
zig build test-events
zig build test-storage
zig build test-graphql
zig build test-graphql-features
zig build test-integration
zig build test-apollo

# Run a single test file
zig test src/storage/names.zig
zig test src/api/filter_test.zig

# Run a specific test within a file
zig test src/storage/names.zig --test-name-pattern "insertName"

# Run the indexer
zig build run-indexer

# Run the API server
zig build run-api
```

### Available Binaries

- `zig-out/bin/ensv2-indexer` - Combined V1+V2 indexer
- `zig-out/bin/ensv2-indexer-v1` - V1-only indexer
- `zig-out/bin/ensv2-indexer-v2` - V2-only indexer
- `zig-out/bin/ensv2-api` - Standalone GraphQL API server
- `zig-out/bin/rainbow-backfill` - Rainbow table label backfill tool

## Code Style Guidelines

### General Principles

- **No comments** - Write self-documenting code instead. Only add comments for complex algorithms.
- **Use `const` by default** - Only use `var` when mutation is required
- **Error handling** - Use `try` for operations that should fail fast, `catch` for recoverable errors
- **Memory** - Always free allocated memory in defer blocks

### Naming Conventions

- **Functions**: `camelCase` (e.g., `getDomainByName`, `insertRegistry`)
- **Types/Structs**: `PascalCase` (e.g., `Address`, `Domain`, `Database`)
- **Constants**: `SCREAMING_SNAKE_CASE` (e.g., `SQL_SELECT_NAMES`, `MAX_DEPTH`)
- **Variables**: `camelCase` (e.g., `allocator`, `query_result`)
- **File names**: `snake_case.zig` (e.g., `names.zig`, `address.zig`)

### Imports

```zig
const std = @import("std");
const testing = std.testing;
const Database = @import("storage/database.zig").Database;
const models = @import("types/models.zig");
const Address = @import("types/address.zig").Address;
```

### Type Annotations

Always annotate function parameters with types and use explicit return types.

```zig
pub fn getName(allocator: std.mem.Allocator, namehash: Hash) !?Name { ... }
```

### Error Handling Patterns

```zig
try someFunction();  // propagate errors
const value = optional_value orelse default_value;  // optionals
const result = maybeFails() catch handleError();  // recoverable
```

### Memory Management

```zig
defer allocator.free(buffer);
defer file.close();

var arena = std.heap.ArenaAllocator.init(allocator);
defer arena.deinit();
const arena_alloc = arena.allocator();
```

### SQLite Patterns

Use the `Query` abstraction for parameterized queries, check `sql_err` after C calls, and use transactions.

Any storage function whose SQL reads or writes the `names` table must start with
`try db.namesBarrier();` — the indexer buffers V2 name inserts during bulk sync and the
barrier lands them before the statement runs. Only the flush writers themselves
(`names_write.insertNamesBatch`, `bulk_entities.*`) and DDL are exempt.

```zig
const stmt = try db.prepare("SELECT * FROM names WHERE namehash = ?");
defer stmt.finalize();
var query = try stmt.query(allocator);
defer query.deinit();
while (try query.next()) |row| { ... }
```

### Operating a Postgres bulk sync (mainnet)

Lessons from the 2026-12-12 V1 mainnet incident (a redeploy mid-sync put the indexer in a
two-hour restart loop). Read this before restarting, redeploying, or "optimizing" a running sync.

- **A restart is not free. Know what boot does against the database as it is now.**
  `Database.init` runs `schema.migrate()` and `loadSchemaFiles()` on every start, against the
  real state of the database, including indexes a bulk sync dropped or an operator dropped by
  hand. Before restarting a running sync, read `src/storage/schema.zig` (`migrate`,
  `convertPgTextIndexes`, `ensureCaughtUpIndexes`, `dropSyncIndexes`, `createSyncIndexes`) and
  `src/indexer/sync_driver.zig` and work out what will execute. Estimate startup from that code
  path, never from how long the previous deploy took. A Dokploy redeploy of a compose rebuilds
  the image (6-8 min) and recreates every container in it, including the API.
- **Do not restart a healthy sync for a change that can wait.** Batch code changes and env
  changes (RPC key, tuning) into one restart, and prefer doing it at a checkpoint boundary or
  after the sync reaches the head. A fix that only encodes what an operator already did by hand
  does not need to ship mid-sync.
- **`DATABASE_STATEMENT_TIMEOUT` applies to every statement, including `CREATE INDEX` and
  anything `migrate()` runs.** The mainnet compose sets 3600 s. A statement cancelled in
  `migrate()` (`ERROR 57014 canceling statement due to statement timeout`) fails the boot, the
  container restarts, and the same statement starts again from zero: an unbounded loop. Any
  index build that can exceed the timeout must lift it for the session (`SET statement_timeout
  = 0`, restore afterwards), and every index build at mainnet size can.
- **Index build costs at mainnet size (2026-12):** `names` is ~3.8 GB / 487k heap blocks,
  `events` 28M+ rows. Hash indexes (`TEXT_INDEXES_PG`: `idx_names_name`, `idx_names_label`,
  `idx_names_parent_name`, ...) build serially on one core, over an hour each, and the build
  slows as the index grows. Postgres parallelises only B-tree, GIN and BRIN builds
  (`max_parallel_maintenance_workers`, default 2). `createSyncIndexes` runs its statements one
  after another on one connection: budget 2+ hours after the head is reached, and the
  statement timeout applies there too.
- **Diagnosing a silent startup.** Indexer at 0% CPU and ~1 MiB with no log line after
  `Database: ...`, and Postgres pinned at exactly one core, means a serial index build. Ask the
  operator to run, in the Postgres container:
  `SELECT p.phase, p.blocks_done, p.blocks_total, now()-a.query_start AS running, left(a.query,80)
  FROM pg_stat_progress_create_index p JOIN pg_stat_activity a USING (pid);`
  Check the indexer log for `57014` before predicting when it finishes. Do not cancel the
  statement: with the boot path as it was, that only restarts the same build.
- **Killing the indexer does not kill its statement.** Postgres notices a vanished client only
  at the next socket interaction, and `client_connection_check_interval` is 0 by default, so a
  `CREATE INDEX` started by a container that was since removed keeps running (until its own
  statement timeout) and keeps its `SHARE` lock on the table. The replacement container's
  boot then blocks on the first write to that table (`wait_event_type = Lock`). Before and
  after any restart, list the live statements with
  `SELECT pid, state, wait_event_type, now()-query_start, left(query,90) FROM pg_stat_activity
  WHERE datname = current_database() AND state <> 'idle' AND pid <> pg_backend_pid();`
  and cancel orphans with `pg_cancel_backend(pid)`. Never redeploy while a build is running.
- **When a bulk sync slows down, check index maintenance first:** `pg_stat_user_indexes`
  (`idx_scan`) on `names` shows which indexes nothing reads during the sync. Writes to a table
  with ~13 btrees are CPU-bound on the single Postgres backend; dropping the unread indexes
  took the names flush from 15-36 s to 1-2 s per chunk. Anything dropped by hand must also be
  on the bulk-mode drop list (`SYNC_DROP_INDEXES` / `dropSyncIndexes`) so the code and the
  database agree, and must be in `createSyncIndexes` so it returns at the end.
- **Verify Postgres behaviour against the manual for the version the compose runs
  (`postgres:18`) before relying on it**: Context7 `/websites/postgresql` with `version: "18"`.
  Things that were guessed wrong here: that index builds parallelise, that a startup estimate
  could be extrapolated linearly, and that no timeout applied to DDL.
- **Keep the operator informed with facts, not projections.** Give the state (what statement is
  running, what the progress view says), the mechanism, and the floor of the remaining time.
  Say when an earlier estimate was wrong and why. A check that is scheduled must actually run:
  a timer killed by the shell is not a check.

### Testing Patterns

Test files in `tests/` or alongside source as `*_test.zig`. Use helpers from `tests/helpers.zig`.

```zig
test "insertName creates new name" {
    const allocator = testing.allocator;
    const database = try helpers.createTestDatabase(allocator);
    defer helpers.destroyTestDatabase(allocator, database);
    try database.insertName(...);
}
```

### GraphQL API Development

Schema in `schema.graphql`, introspection via `tools/generate_introspection.py`, resolvers in `src/api/resolvers/`, complexity limits in `src/lib/graphql/complexity.zig`.

### Configuration

Environment variables - see `.env.example`: `RPC_URL`, `NETWORK` (sepolia/mainnet), `DATABASE_PATH`, `API_PORT` (default 8080).

### Project Structure

```
src/
├── main.zig              # Entry point
├── indexer_main.zig      # Indexer entry
├── api_main.zig          # API entry
├── config.zig            # Configuration
├── types/                # Data types (address.zig, hash.zig, models.zig)
├── storage/              # Database layer (names.zig, events.zig, resolvers.zig)
├── rpc/                  # RPC client
├── indexer/              # Event indexing
├── api/                  # GraphQL API (server.zig, handler.zig, resolvers/)
└── utils/                # Utilities (ens_normalize.zig, keccak.zig)
tests/
├── storage/              # Storage tests
├── graphql/              # GraphQL tests
├── integration.zig       # Integration tests
└── helpers.zig           # Test utilities
```

### Useful Tools

- `zig fmt` - Format code
- `zig build test --summary all` - Verbose test output
- `sqlite3` - Inspect database directly
- `curl` - Test API endpoints
