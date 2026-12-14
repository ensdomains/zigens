# ZigENS development and operations

Zig 0.16, SQLite and PostgreSQL. Mainnet uses PostgreSQL. Start with `README.md`,
`build.zig`, and the compose file **on the branch actually deployed**. Check
the working tree and preserve unrelated changes.

## Production boundaries

- Get explicit approval for each merge, deployment, restart, or production data
  change. Approval for a test on a copy does not authorize a production run.
- During V1 work leave V2 slots, Postgres, PgDog, routing and RPC alone. The
  host is shared: bound CPU, disk, memory, parallelism and RPC usage.
- Check the active branch, compose, service, container ID, database, network
  and checkpoint. A database named `*_repair` can be **live** after a cutover.
  Confirm which database both the API and indexer use before choosing a test target.
- Keep secrets in deployment environment variables. Never print or commit
  connection strings, RPC keys or unfiltered environment dumps. Do not expose
  host ports to debug an internal service.

## Build and test

```sh
zig build
zig build test                     # unit tests
zig build test-indexer             # event dispatch, replay and indexing
zig build test-storage             # storage fixtures
zig build test-graphql-features
zig build test-integration
zig build test-all --summary all   # SQLite CI suite, including conformance
```

For PostgreSQL, use a **disposable local `ensv2_test`** and set `DATABASE_URL`
as in `.github/workflows/ci.yml`. Check `tests/helpers.zig` first: the fixture
opens `ensv2_test` and drops and recreates its `public` schema per test.

```sh
zig build test-pg -j1
zig build test-storage-pg -j1
zig build test-integration-pg -j1
```

- Reproduce the failure before fixing it. Make the regression test fail for the
  right reason, then run the relevant suites and `zig fmt --check` on changed
  Zig files. Report skipped checks and distinguish local results from CI.
- `zig build` regenerates `src/api/introspection.json` and `schema/postgres/`.
  Edit `schema.graphql`, `schema/schema.sql` or the generators in `tools/`;
  review and commit generated changes. Check upgrades on existing data as well
  as initialization on an empty database.
- On newer glibc hosts, a linker error mentioning `crt1.o:.sframe` may need
  the host glibc version from `ldd --version`, e.g.
  `zig build test -Dtarget=native-native-gnu.2.43 --search-prefix /usr`.

## Correctness checks

- `src/indexer_v1_main.zig` and `src/indexer_v2_main.zig` must process only
  their own contract groups, including past the other protocol's deployment
  block. Test the combined indexer and same-namehash V1/V2 rows separately.
  Scope reads, writes, conflict keys, caches and undo records by protocol.
- Preserve chain order `(block_number, log_index)` across contract groups.
  Compare live dispatch and stored-log replay for an existing row and a new
  row, with events in one batch and across batch boundaries. Include a block
  larger than the normal slice limit. Do not split a block or skip its tail.
- For V1, distinguish registry owner, registrar token holder, wrapper owner
  and migration status. A migration controller can be an intermediate owner.
  A later registry transfer must win without clearing `migrated`. Never infer
  ownership from the registrant alone.
- For API changes compare `domain`, `domains`, cursor pages and account
  listings against the **same row**, using different owner and registrant
  addresses. Reuse projections and row decoders. Check cursor sort values.
  Account for `Domain.expiryDate` grace, wrapped ownership and inherited
  resolvers before comparing with raw storage or the chain.
- For chain verification check the RPC chain ID first, pin calls to the
  indexed block, and inspect transaction logs when values disagree. Include
  unaffected names, migrated and wrapped names, and shared resolver records.
  A successful transaction or completion marker alone does not prove parity.

## Storage and code conventions

- Use `Query` with bound parameters, transactions, and the project's dialect
  helpers. Follow `src/storage/names_read.zig` and `names_write.zig`.
  Start storage functions that access `names` with `try db.namesBarrier();`
  so pending V2 inserts land first. Only the flush writers themselves
  (`names_write.insertNamesBatch`, `bulk_entities.*`) and DDL are exempt.
- Test large timestamps, nulls, invalid labels and long untrusted text on
  PostgreSQL. Check inferred parameter types in arithmetic and `CASE`.
  Use the existing SHA-256 index conventions for unbounded unique keys.
  Propagate SQL errors; do not keep writing after a transaction fails.
- Prefer `const`, `try`, and explicit ownership. Use `defer`/`errdefer` for
  cleanup. Follow nearby naming and allocation patterns. Comment only
  non-obvious invariants. Put incident history and measurements in the PR.

## Before any heavy query, repair, migration or backfill

1. Define the affected set, exclusions, expected counts, verification queries
   and rollback path. Repair only damaged rows. Preserve shared resolvers and
   unrelated protocols. Do not substitute a full resync for a targeted fix.
2. Use a separate representative copy first. Verify the server version and
   consult its PostgreSQL manual (mainnet: 18; check CI separately). Check
   disk headroom, index definitions, statement timeouts and active writers.
3. Before handing over a run, provide a reproducible `psql` preflight with
   `ON_ERROR_STOP`, `\timing on`, the real candidate data, `ANALYZE` after
   loading each temporary table, and plain `EXPLAIN` for **every** heavy
   statement. Review the actual output. Inspect FK cascade indexes too.
   Reject unexpected scans of `events`/`raw_logs`, repeated full scans and
   unbounded per-row subplans. `EXPLAIN ANALYZE` executes the statement.
4. Time the actual hot loop and flush on the copy, including dense ranges.
   Measure peak memory and rollback behavior. Count database round trips:
   a good plan for one row can still be slow millions of times. Put plans,
   timings, sample sizes and remaining unknowns in the PR. Give estimates
   only from measured throughput for comparable work.
5. Compare before/after counts, missing rows, sampled projections, raw logs
   and chain truth. Test reruns and rollback. Recheck the live plan and
   preconditions before applying a verified correction. Stop on unexpected
   counts, locks, errors or throughput. Preserve the previous database until
   rollback is no longer needed. Retire incident-only tools after verification.

## Deploy and monitor

- Do not restart a healthy sync for a change that can wait. Inspect
  `src/storage/schema.zig` and `src/indexer/sync_driver.zig`: compare the
  checkpoint gap with `SYNC_INDEX_MIN_GAP_BLOCKS`, check missing indexes
  and account for boot migrations and end-of-sync work. Index builds are
  subject to statement timeouts and can outlive their client.
- Before a restart inspect `pg_stat_progress_create_index` and
  `pg_stat_activity` for the target database. Do not redeploy over a build.
  Confirm a backend is orphaned before requesting cancellation. Check
  `pg_stat_user_indexes` and flush timings before changing bulk indexes.
- After deployment confirm the **new** container ID and binary `--help`
  before issuing commands. Older binaries may ignore unknown flags. Run
  long jobs detached from `/app` with stdin closed and logs redirected.
  Track the actual process, not just its shell job number.
- Verify `/health`, `/ready`, `/status/api`, indexer logs and public GraphQL
  results. Distinguish a running container, an in-flight batch, a committed
  checkpoint and a caught-up index. Schedule real follow-up checks and
  report their results, including any missed check or incorrect estimate.
