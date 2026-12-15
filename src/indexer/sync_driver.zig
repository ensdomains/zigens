//! Sync driver and run loop for the Indexer.
//!
//! The chain-sync core: the run-loop entrypoints (start/stop/startSingleProtocol)
//! plus the per-protocol drive, block-range processing, and reorg detection/rollback
//! (indexProtocol/indexBlockRange/verifyStoredBlockHash/rollbackToLastValidBlock).
//! Split out of indexer.zig using the move-body+alias-stub pattern: bodies live here
//! as `pub fn f(self: *Indexer, ...)` (the four formerly-private helpers are widened
//! to pub — nothing outside indexer.zig referenced them), and indexer.zig re-exports
//! each as `pub const f = sync_driver.f;`. Every collaborator these call is reached
//! through `self` and resolves via the Indexer struct's alias/pub decls.

const std = @import("std");
const zsys = @import("../utils/system.zig");
const shutdown = @import("../utils/shutdown.zig");
const config = @import("../config.zig");
const constants = @import("../constants.zig");
const db = @import("../storage/database.zig");
const rpc = @import("../rpc/client.zig");
const models = @import("../types/models.zig");
const Hash = @import("../types/hash.zig").Hash;
const Address = @import("../types/address.zig").Address;
const webhooks = @import("../webhooks/manager.zig");
const NetworkHealth = @import("../utils/network_health.zig").NetworkHealth;
const status_mod = @import("../server/status.zig");
const IndexerStatus = status_mod.IndexerStatus;
const reorg_undo = @import("../storage/reorg_undo.zig");
const memstat = @import("../utils/memstat.zig");
const process_allocator = @import("../utils/process_allocator.zig");
const ens_normalize = @import("../utils/ens_normalize.zig");
const replay_mod = @import("replay.zig");
const alias_sync = @import("v2/alias_sync.zig");
const backfill_mod = @import("v1/backfill.zig");
const WriteBuffer = @import("write_buffer.zig").WriteBuffer;
const Rainbow = @import("../rainbow/rainbow.zig").Rainbow;
const Indexer = @import("indexer.zig").Indexer;
const SyncFailureWatchdog = @import("sync_watchdog.zig").SyncFailureWatchdog;

/// Near the tip, block lineage is stored per-block (not just at batch boundaries) so a
/// reorg's fork point is located exactly. A batch larger than this is stored at the
/// boundary only, bounding per-batch header RPC during catch-up (those far-from-tip
/// blocks finalize long before the tip reaches them).
const PER_BLOCK_LINEAGE_MAX: u64 = 128;

const BlockLineage = struct { number: u64, hash: Hash, parent_hash: Hash };

/// Classify and absorb a sync-iteration error so the run loop never dies on a
/// transient failure: network errors wait for connectivity to return (the RPC
/// being down for hours must stall indexing, not kill it); anything else gets a
/// bounded pause. The cursor is unchanged, so the next iteration resumes where
/// this one failed.
///
/// Only the non-network branch feeds the fail-fast watchdog: cycles that keep
/// failing while `waitForHealthy` (fresh http.Client, so immune to any rot in
/// the indexer's long-lived one) says the endpoint is fine are exactly the
/// process-local-state failures a restart cures.
fn handleSyncError(self: *Indexer, watchdog: *SyncFailureWatchdog, protocol: models.Protocol, err: anyerror) void {
    switch (err) {
        error.HttpError, error.NetworkUnreachable, error.ConnectionRefused, error.ConnectionTimedOut, error.ConnectionResetByPeer, error.WriteFailed, error.BrokenPipe, error.EndOfStream, error.UnexpectedReadFailure => {
            std.log.warn("{s} network error detected: {}, waiting for connection...", .{ protocol.toString(), err });
            self.v1_network_health.waitForHealthy();
            std.log.info("{s} network restored, continuing...", .{protocol.toString()});
            // 1s breather before retry. Bounds log volume during a sustained
            // outage and prevents the tight spin we'd otherwise hit when
            // `waitForHealthy` (which uses a fresh http.Client) reports healthy
            // while the indexer's pooled client is still failing.
            _ = shutdown.sleepInterruptible(std.time.ns_per_s);
        },
        else => {
            std.log.err("{s} indexing error: {}", .{ protocol.toString(), err });
            if (watchdog.failureWindowElapsed(zsys.milliTimestamp())) {
                std.log.err("no successful sync cycle in {d} minutes with the network reachable; exiting for a supervisor restart (SYNC_FAILURE_EXIT_MINUTES, 0 disables)", .{watchdog.exit_after_ms / std.time.ms_per_min});
                std.process.exit(1);
            }
            _ = shutdown.sleepInterruptible(constants.Timing.error_recovery_delay_ms * std.time.ns_per_ms);
        },
    }
}

/// Blocks of remaining sync below which the bulk index drop/rebuild cycle
/// costs more than it saves: dropping ~40 indexes only pays off when millions
/// of rows are coming. Without the gate, a caught-up restart (a few blocks
/// behind the tip) paid a multi-minute full index rebuild + ANALYZE to sync
/// seconds of chain.
const SYNC_INDEX_MIN_GAP_BLOCKS: u64 = 10_000;

/// Whether the remaining sync gap justifies dropping indexes for bulk mode.
/// An unknown head (RPC error) counts as a large gap: a needless drop is
/// recoverable at completion, a wrongly skipped drop just syncs slower.
fn syncGapWantsIndexDrop(self: *Indexer, protocols: []const models.Protocol, client: *rpc.Client) bool {
    const head = client.getBlockNumber() catch return true;
    for (protocols) |protocol| {
        const era = switch (protocol) {
            .v1 => self.v1EraStart(),
            .v2 => self.config.v2_contracts.v2_deployment_block,
        };
        if (era == 0) continue; // protocol not deployed on this network
        const synced = (self.database.getSyncState(protocol) catch null) orelse Indexer.eraStart(self.config, protocol);
        if (head -| synced >= SYNC_INDEX_MIN_GAP_BLOCKS) return true;
    }
    std.log.info("Sync gap below {d} blocks for all protocols - keeping indexes (no bulk drop/rebuild cycle)", .{SYNC_INDEX_MIN_GAP_BLOCKS});
    return false;
}

/// The protocol, other than `protocol`, that already has sync state in this
/// database — i.e. another indexer process is (or was) serving it from the same
/// tables. Dropping the shared indexes would stall that protocol's indexer and
/// API for the whole length of this bulk sync.
fn liveSiblingProtocol(self: *Indexer, protocol: models.Protocol) ?models.Protocol {
    const sibling: models.Protocol = switch (protocol) {
        .v1 => .v2,
        .v2 => .v1,
    };
    const era = switch (sibling) {
        .v1 => self.v1EraStart(),
        .v2 => self.config.v2_contracts.v2_deployment_block,
    };
    if (era == 0) return null;
    const synced = self.database.getSyncState(sibling) catch return null;
    return if (synced != null) sibling else null;
}

/// Open or close the GraphQL sync gate (storage/sync_readiness.zig) for `protocols`.
/// Returns false if any write failed, so the caller can retry on a later iteration.
fn markSyncReady(self: *Indexer, protocols: []const models.Protocol, ready: bool) bool {
    var ok = true;
    for (protocols) |protocol| {
        self.database.setSyncReady(protocol, ready) catch |err| {
            std.log.err("Failed to mark {s} sync readiness={}: {}", .{ protocol.toString(), ready, err });
            ok = false;
        };
    }
    return ok;
}

/// Mark `protocols` not ready iff the GraphQL gate is closed already, i.e. this
/// database is not serving anything yet: a first index, or a sibling indexer still in
/// its own first sync, whose row this joins so the gate waits for both. A bulk start
/// against a database that IS serving leaves the gate open. Closing it there would take
/// a complete API offline for the whole drop/sync/rebuild cycle of a re-sync (and
/// `syncGapWantsIndexDrop` counts an RPC error at boot as a large gap), or for the whole
/// bulk sync of a protocol added next to a live one.
///
/// Returns false while the close is still owed, for the caller to retry before the
/// next batch lands: either the read or the write failed. A failed read decides
/// NOTHING — taking it for "closed" is how a transient database error would gate a
/// complete API. `memo` keeps the answer once it arrives, so a retry that runs after
/// sync_state has advanced cannot abandon a close this run still owes.
pub fn closeSyncGateIfNotServing(self: *Indexer, protocols: []const models.Protocol, memo: *?bool) bool {
    if (memo.* == null) {
        memo.* = !(self.database.syncGateOpen() catch |err| {
            std.log.warn("Cannot read the GraphQL gate ({}); leaving it as it is for now", .{err});
            return false;
        });
    }
    if (!memo.*.?) return true;
    return markSyncReady(self, protocols, false);
}

pub fn start(self: *Indexer) !void {
    std.log.info("Indexer starting...", .{});
    if (self.config.network == .mainnet) try @import("../storage/v1_controllers.zig").seedMainnet(self.database);

    self.seedV2Registries() catch |err| {
        std.log.warn("Failed to seed V2 registries (non-fatal): {}", .{err});
    };
    self.pruneEthRegistrySubregistries() catch |err| {
        std.log.warn("Failed to prune ETH registry subregistry pointers (non-fatal): {}", .{err});
    };

    // Drop non-essential indexes for faster bulk inserts during initial sync
    var sync_gate_was_closed: ?bool = null;
    var sync_gate_close_owed = false;
    if (!self.initial_sync_complete.load(.acquire) and
        syncGapWantsIndexDrop(self, &.{ .v1, .v2 }, self.v1_client))
    {
        sync_gate_close_owed = !closeSyncGateIfNotServing(self, &.{ .v1, .v2 }, &sync_gate_was_closed);
        self.database.dropSyncIndexes(self.config.v2_contracts.v2_deployment_block != 0) catch |err| {
            std.log.warn("Failed to drop sync indexes (non-fatal): {}", .{err});
        };
        self.sync_indexes_dropped = true;
        self.bulk_sync = true;
    } else {
        self.database.ensureSyncPathIndexes();
        self.database.ensureCaughtUpIndexes();
    }

    var watchdog: SyncFailureWatchdog = .init(self.config.sync_failure_exit_minutes);
    var sync_ready_owed = false;

    while (!self.should_stop.load(.acquire) and !shutdown.isRequested()) {
        // Retry a failed close before this iteration's first batch lands: an advancing
        // sync_state is what the fallback in storage/sync_readiness.zig reads, so an
        // unwritten "not ready" row would open the gate mid-bulk-sync.
        if (sync_gate_close_owed and !self.initial_sync_complete.load(.acquire))
            sync_gate_close_owed = !closeSyncGateIfNotServing(self, &.{ .v1, .v2 }, &sync_gate_was_closed);

        // Index V1 first (SQLite doesn't support concurrent writes from different threads)
        self.indexProtocol(.v1, self.v1_client) catch |err| {
            handleSyncError(self, &watchdog, .v1, err);
            continue;
        };

        // Then index V2
        self.indexProtocol(.v2, self.v1_client) catch |err| {
            handleSyncError(self, &watchdog, .v2, err);
            continue;
        };

        watchdog.recordSuccess();
        if (sync_ready_owed) sync_ready_owed = !markSyncReady(self, &.{ .v1, .v2 }, true);

        // After first successful sync of both chains, recreate indexes and start webhook workers
        if (!self.initial_sync_complete.load(.acquire)) {
            // Only pay the rebuild + ANALYZE when this process dropped them —
            // a small-gap start kept its indexes throughout.
            if (self.sync_indexes_dropped) {
                self.database.createSyncIndexes() catch |err| {
                    std.log.err("Failed to recreate sync indexes: {}", .{err});
                };
            }

            self.initial_sync_complete.store(true, .release);

            // The one-shot recomputes and heals below exist to repair what
            // BULK-mode buffering skipped (buffer-invisible wrapper state,
            // labels discovered after their names, pre-migration rows). A
            // small-gap start never entered bulk mode — every event was
            // processed direct with full fidelity — so the table-wide scans
            // have nothing to repair and are skipped. backfillUnknownLabels
            // stays unconditional: it drains a persistent backlog and is
            // self-limiting (attempts capped, partial-index probe).
            if (self.bulk_sync) {
                // PCC fuse → Domain.expiry mirror (V1 NameWrapper). The
                // per-event mirror in handleV1NameWrapped/FusesSet/
                // ExpiryExtended needs to read existing wrapper state, which
                // the write_buffer can't service during bulk sync. Run a
                // one-shot bulk UPDATE now that the buffer is flushed and
                // indexes are restored (cursor disarmed so it doesn't
                // self-capture into the reorg undo-log).
                self.materializePccUncaptured();
                self.reconcileReachabilityUncaptured();

                // One-shot V1 heals, mirroring the single-protocol loop so the
                // combined and split binaries produce the same database. The reorg
                // cursor is disarmed here (materializePccUncaptured cleared it), so
                // these do NOT self-capture into the undo-log; keep any new backfill
                // inside this disarmed block. All three no-op without V1 data.
                std.log.info("Running pre-migration names backfill...", .{});
                self.backfillPreMigrationNames() catch |err| {
                    std.log.err("Failed to backfill pre-migration names: {}", .{err});
                };
                std.log.info("Running missing .eth 2LD names backfill...", .{});
                self.backfillMissingEth2LDNames() catch |err| {
                    std.log.err("Failed to backfill missing .eth 2LD names: {}", .{err});
                };
            } else {
                // materializePccUncaptured normally disarms the cursor for the
                // heal below; disarm explicitly on the skip path so it doesn't
                // self-capture.
                reorg_undo.clearCursor(self.database, .v1) catch |err|
                    std.log.warn("reorg undo-log: failed to clear v1 cursor before heals: {}", .{err});
                reorg_undo.clearCursor(self.database, .v2) catch |err|
                    std.log.warn("reorg undo-log: failed to clear v2 cursor before heals: {}", .{err});
                self.invalidateReorgCursor();
            }
            // Unconditional, unlike the bulk-only heals above: a small-gap start still
            // buffers V1 writes outside the reorg window, so its renewals skipped the
            // live placeholder heal. No-op without candidates.
            self.healEth2LDPlaceholders() catch |err| {
                std.log.err("Failed to heal .eth 2LD placeholders: {}", .{err});
            };
            self.relinkMigratedV2Names() catch |err| {
                std.log.err("Failed to relink migrated V2 names: {}", .{err});
            };
            // Init-gap heals over the durable per-target ledger: resolver and
            // subregistry init events (EACRolesChanged role grants) predate the
            // on-chain pointer that made the contract known, so the normal scan
            // never sees them. Seed registers every known contract once; drain
            // sweeps owed targets with per-target retry accounting. Cursor is
            // disarmed here (either branch above), which drain requires.
            for ([_]models.Protocol{ .v1, .v2 }) |heal_protocol| {
                self.seedInitGapHealTargets(heal_protocol) catch |err| {
                    std.log.err("Failed to seed {s} init-gap heal targets: {}", .{ heal_protocol.toString(), err });
                };
                self.drainInitGapHeals(heal_protocol, self.v1_client);
            }
            // Open GraphQL before the unknown-labels backfill: it drains a
            // persistent backlog on every start and can run long.
            sync_ready_owed = !markSyncReady(self, &.{ .v1, .v2 }, true);
            std.log.info("Running unknown labels backfill...", .{});
            self.backfillUnknownLabels() catch |err| {
                std.log.err("Failed to backfill unknown labels: {}", .{err});
            };

            if (self.webhook_manager) |wm| {
                std.log.info("Initial sync complete - starting 8 webhook workers", .{});
                wm.startWorkers(8) catch |err| std.log.err("webhook workers failed to start: {}", .{err});
            }
        }

        // Best-effort finality signalling (Task 09); no-op unless FINALITY_ENABLED.
        fetchFinality(self);

        // A configured end block is a hard stop, not just a per-iteration cap —
        // without this the loop keeps polling toward the live head past the
        // requested range.
        if (self.end_block) |eb| {
            const v1_done = ((self.database.getSyncState(.v1) catch null) orelse 0) >= eb or
                self.v1EraStart() > eb;
            const v2_done = ((self.database.getSyncState(.v2) catch null) orelse 0) >= eb or
                self.config.v2_contracts.v2_deployment_block > eb;
            if (v1_done and v2_done) {
                std.log.info("Reached end block {d} for both protocols; stopping", .{eb});
                break;
            }
        }

        // Retry owed init-gap heal sweeps (e.g. a discovery backfill that hit
        // a transient RPC failure). Gated on a cheap existence probe; the
        // sweeps write historical events, so disarm the reorg cursor exactly
        // like the completion-path heals — a captured write would let a later
        // rollback delete healed rows. The next indexProtocol re-arms it.
        if (self.initial_sync_complete.load(.acquire) and (self.hasDueInitGapHeals(.v1) or self.hasDueInitGapHeals(.v2))) {
            reorg_undo.clearCursor(self.database, .v1) catch |err|
                std.log.warn("reorg undo-log: failed to clear v1 cursor before heal drain: {}", .{err});
            reorg_undo.clearCursor(self.database, .v2) catch |err|
                std.log.warn("reorg undo-log: failed to clear v2 cursor before heal drain: {}", .{err});
            self.invalidateReorgCursor();
            self.drainInitGapHeals(.v1, self.v1_client);
            self.drainInitGapHeals(.v2, self.v1_client);
        }

        // Sleep for poll interval before next iteration; wakes early on SIGTERM.
        _ = shutdown.sleepInterruptible(self.config.poll_interval * std.time.ns_per_s);
    }

    std.log.info("Indexer stopped.", .{});
}

/// Best-effort finality fetch (Task 09): when FINALITY_ENABLED, read the chain's `safe`
/// and `finalized` block tags and persist them. Never throws — a provider that lacks the
/// tags (getBlockByTag → null) or a persist failure is skipped, so indexing is unaffected.
fn fetchFinality(self: *Indexer) void {
    if (!self.config.finality_enabled) return;
    const chain_id = self.database.chain_id;
    const now = zsys.timestamp();
    const safe = self.v1_client.getBlockByTag("safe");
    const finalized = self.v1_client.getBlockByTag("finalized");
    if (safe) |s| {
        self.database.setFinality(chain_id, .safe, s.number, s.hash, now) catch |err| std.log.debug("finality safe persist: {}", .{err});
    }
    if (finalized) |f| {
        // Chain invariant finalized <= safe; a provider anomaly is logged and skipped.
        if (safe) |s| {
            if (f.number > s.number) {
                std.log.warn("finality anomaly: finalized {d} > safe {d}; ignoring finalized", .{ f.number, s.number });
                return;
            }
        }
        self.database.setFinality(chain_id, .finalized, f.number, f.hash, now) catch |err| std.log.debug("finality finalized persist: {}", .{err});
    }
}

pub fn stop(self: *Indexer) void {
    self.should_stop.store(true, .release);
}

/// Start indexing a single protocol (for separate process architecture)
pub fn startSingleProtocol(self: *Indexer, protocol: models.Protocol) !void {
    std.log.info("Single-protocol indexer starting for {s}...", .{protocol.toString()});
    if (protocol == .v1 and self.config.network == .mainnet) try @import("../storage/v1_controllers.zig").seedMainnet(self.database);

    if (protocol == .v2) {
        self.seedV2Registries() catch |err| {
            std.log.warn("Failed to seed V2 registries (non-fatal): {}", .{err});
        };
        self.pruneEthRegistrySubregistries() catch |err| {
            std.log.warn("Failed to prune ETH registry subregistry pointers (non-fatal): {}", .{err});
        };
    }

    const client = self.getClient(protocol);

    // Drop non-essential indexes for faster bulk inserts during initial sync,
    // unless another protocol is already live in this database: the indexes are
    // shared, so dropping them would stall its indexer and API until we finish.
    var sync_gate_was_closed: ?bool = null;
    var sync_gate_close_owed = false;
    if (!self.initial_sync_complete.load(.acquire) and
        syncGapWantsIndexDrop(self, &.{protocol}, client))
    {
        self.bulk_sync = true;
        sync_gate_close_owed = !closeSyncGateIfNotServing(self, &.{protocol}, &sync_gate_was_closed);
        if (liveSiblingProtocol(self, protocol)) |sibling| {
            std.log.info("{s} is live in this database - keeping shared indexes for the {s} bulk sync", .{ sibling.toString(), protocol.toString() });
            self.database.ensureSyncPathIndexes();
            self.database.ensureCaughtUpIndexes();
        } else {
            self.database.dropSyncIndexes(protocol == .v2) catch |err| {
                std.log.warn("Failed to drop sync indexes (non-fatal): {}", .{err});
            };
            self.sync_indexes_dropped = true;
        }
    } else {
        self.database.ensureSyncPathIndexes();
        self.database.ensureCaughtUpIndexes();
    }

    var watchdog: SyncFailureWatchdog = .init(self.config.sync_failure_exit_minutes);
    var sync_ready_owed = false;

    while (!self.should_stop.load(.acquire) and !shutdown.isRequested()) {
        // See the combined loop: an unwritten "not ready" row would open the gate
        // mid-bulk-sync once sync_state advances.
        if (sync_gate_close_owed and !self.initial_sync_complete.load(.acquire))
            sync_gate_close_owed = !closeSyncGateIfNotServing(self, &.{protocol}, &sync_gate_was_closed);

        if (self.indexProtocol(protocol, client)) |_| {
            watchdog.recordSuccess();
            if (sync_ready_owed) sync_ready_owed = !markSyncReady(self, &.{protocol}, true);
            // Success - after first successful sync, recreate indexes and start webhook workers
            if (!self.initial_sync_complete.load(.acquire)) {
                // Only pay the rebuild + ANALYZE when this process dropped
                // them — a small-gap start kept its indexes throughout.
                if (self.sync_indexes_dropped) {
                    self.database.createSyncIndexes() catch |err| {
                        std.log.err("Failed to recreate sync indexes: {}", .{err});
                    };
                }

                self.initial_sync_complete.store(true, .release);

                // The one-shot recomputes and heals below repair what BULK-mode
                // buffering skipped; a small-gap start processed everything
                // direct, so the table-wide scans are skipped (see start()).
                if (self.bulk_sync) {
                    // PCC fuse → Domain.expiry mirror (V1 NameWrapper, runs only
                    // on V1 protocol since V2 doesn't have NameWrapper). The
                    // per-event mirror in handleV1NameWrapped/FusesSet/
                    // ExpiryExtended needs to read existing wrapper state, which
                    // the write_buffer can't service during bulk sync. Run a
                    // one-shot bulk UPDATE now that the buffer is flushed.
                    if (protocol == .v1) {
                        self.materializePccUncaptured();
                    }
                    if (protocol == .v2) {
                        self.reconcileReachabilityUncaptured();
                    }
                } else {
                    // materializePccUncaptured normally disarms the cursor for
                    // the heals below; disarm explicitly on the skip path so
                    // the unknown-labels heal doesn't self-capture.
                    reorg_undo.clearCursor(self.database, protocol) catch |err|
                        std.log.warn("reorg undo-log: failed to clear cursor before heals: {}", .{err});
                    self.invalidateReorgCursor();
                }

                // Init-gap heals over the durable per-target ledger — see
                // the combined loop. Cursor is disarmed here (either branch
                // above), which drainInitGapHeals requires.
                self.seedInitGapHealTargets(protocol) catch |err| {
                    std.log.err("Failed to seed init-gap heal targets: {}", .{err});
                };
                self.drainInitGapHeals(protocol, client);

                if (self.webhook_manager) |wm| {
                    std.log.info("Initial sync complete - starting webhook workers", .{});
                    wm.startWorkers(1) catch |err| std.log.err("webhook workers failed to start: {}", .{err});
                }

                // Backfill pre-migration names after initial sync completes.
                // INVARIANT: the reorg cursor is disarmed here (either branch
                // above) and nothing re-arms it until the next indexProtocol —
                // so these one-shot backfills (which UPDATE/DELETE protected & reorg_active
                // tables, incl. unknown_labels) do NOT self-capture into the undo-log, per the
                // backfill-doesn't-capture rule. Keep any new backfill inside this disarmed block.
                if (protocol == .v1 and self.bulk_sync) {
                    std.log.info("Running pre-migration names backfill...", .{});
                    self.backfillPreMigrationNames() catch |err| {
                        std.log.err("Failed to backfill pre-migration names: {}", .{err});
                    };
                }

                // Open GraphQL before the unknown-labels backfill: it drains a
                // persistent backlog on every start and can run long.
                sync_ready_owed = !markSyncReady(self, &.{protocol}, true);

                if (protocol == .v1) {
                    // Backfill unknown subdomain labels from transaction calldata.
                    // Unconditional: drains a persistent backlog and is
                    // self-limiting (attempts capped, partial-index probe).
                    std.log.info("Running unknown labels backfill...", .{});
                    self.backfillUnknownLabels() catch |err| {
                        std.log.err("Failed to backfill unknown labels: {}", .{err});
                    };

                    if (self.bulk_sync) {
                        // Retroactive recovery: create name records for .eth 2LDs
                        // where the label was resolved but no name record was created
                        std.log.info("Running missing .eth 2LD names backfill...", .{});
                        self.backfillMissingEth2LDNames() catch |err| {
                            std.log.err("Failed to backfill missing .eth 2LD names: {}", .{err});
                        };
                    }

                    // Unconditional, unlike the bulk-only heals above: a small-gap start
                    // still buffers V1 writes outside the reorg window, so its renewals
                    // skipped the live placeholder heal. No-op without candidates.
                    self.healEth2LDPlaceholders() catch |err| {
                        std.log.err("Failed to heal .eth 2LD placeholders: {}", .{err});
                    };

                    // A V2 indexer sharing this database may have indexed migrations
                    // before their V1 rows existed here.
                    self.relinkMigratedV2Names() catch |err| {
                        std.log.err("Failed to relink migrated V2 names: {}", .{err});
                    };
                }
            }
        } else |err| {
            handleSyncError(self, &watchdog, protocol, err);
            continue;
        }

        // Best-effort finality signalling (Task 09); no-op unless FINALITY_ENABLED.
        // Wired here too so the single-protocol binaries (ensv2-indexer-v1/-v2) persist
        // finality just like the combined indexer's `start` loop.
        fetchFinality(self);

        // A configured end block is a hard stop, matching the combined loop. A
        // protocol whose deployment lies beyond the end block can never reach
        // it — stop instead of polling forever.
        if (self.end_block) |eb| {
            const deployed_at = switch (protocol) {
                .v1 => self.v1EraStart(),
                .v2 => self.config.v2_contracts.v2_deployment_block,
            };
            if (((self.database.getSyncState(protocol) catch null) orelse 0) >= eb or deployed_at > eb) {
                std.log.info("Reached end block {d} for {s}; stopping", .{ eb, protocol.toString() });
                break;
            }
        }

        // Retry owed init-gap heal sweeps — see the combined loop for the
        // cursor-disarm rationale. The next indexProtocol re-arms it.
        if (self.initial_sync_complete.load(.acquire) and self.hasDueInitGapHeals(protocol)) {
            reorg_undo.clearCursor(self.database, protocol) catch |err|
                std.log.warn("reorg undo-log: failed to clear {s} cursor before heal drain: {}", .{ protocol.toString(), err });
            self.invalidateReorgCursor();
            self.drainInitGapHeals(protocol, client);
        }

        // Sleep for poll interval before next iteration; wakes early on SIGTERM.
        _ = shutdown.sleepInterruptible(self.config.poll_interval * std.time.ns_per_s);
    }

    std.log.info("{s} indexer stopped.", .{protocol.toString()});
}

/// True if the stored hash for `block_number` still matches the protocol, or no hash is stored.
/// On RPC failure, returns true (skip the reorg check this round) rather than aborting the
/// whole sync — reorgs are rare, transient network errors are not, and the next iteration
/// will catch a real reorg.
pub fn verifyStoredBlockHash(self: *Indexer, protocol: models.Protocol, client: *rpc.Client, block_number: u64) !bool {
    const stored = try self.database.getBlockHash(protocol, block_number) orelse return true;
    const actual = client.getBlockByNumber(block_number, false) catch |err| {
        std.log.warn("Skipping reorg check for block {d} ({}): assuming hash unchanged this round", .{ block_number, err });
        return true;
    };
    return std.mem.eql(u8, &stored.bytes, &actual.hash.bytes);
}

/// Walk back from `from_block` to the most recent stored checkpoint whose hash still
/// matches the canonical chain, then roll the database back to it. Returns the block
/// number rolled back to, or `error.ReorgTooDeep` when no matching checkpoint exists
/// within the retained window.
///
/// Two properties keep this fail-closed: (1) a height with no stored hash is skipped
/// rather than treated as a safe stopping point (hashes are dense near the tip, sparse
/// during catch-up), so stopping early would leave orphaned-branch state below it; (2) an RPC
/// error while confirming a checkpoint is propagated, so the round aborts and retries
/// rather than committing a rollback to an unverified height.
pub fn rollbackToLastValidBlock(self: *Indexer, protocol: models.Protocol, client: *rpc.Client, from_block: u64) !u64 {
    // Bound the walk to the hash-retention window; beyond it there are no stored hashes to
    // validate against, so a deeper rollback would be a blind guess (rollbackToBlock guards
    // the same depth). Matches cleanupOldBlockHashes / REORG_ARM_WINDOW.
    const RETENTION_BLOCKS: u64 = 1000;
    const floor = @max(self.config.start_block, from_block -| RETENTION_BLOCKS);

    var rollback_to = from_block;
    var matched = false;
    while (rollback_to > floor) : (rollback_to -= 1) {
        const stored = try self.database.getBlockHash(protocol, rollback_to);
        if (stored == null) continue; // not a stored checkpoint — keep descending
        const actual = try client.getBlockByNumber(rollback_to, false); // propagate RPC errors
        if (std.mem.eql(u8, &stored.?.bytes, &actual.hash.bytes)) {
            matched = true;
            break;
        }
    }
    if (!matched) {
        std.log.err("Reorg on {s} from block {d} has no matching checkpoint within {d}-block retention; refusing blind rollback", .{ protocol.toString(), from_block, RETENTION_BLOCKS });
        return error.ReorgTooDeep;
    }

    std.log.warn("Rolling back {s} to block {d}", .{ protocol.toString(), rollback_to });
    try self.database.rollbackToBlock(protocol, rollback_to);
    // Undo rows can resurrect placeholder rows the ledger already forgot.
    self.placeholders.seed(self.database);
    // rollbackToBlock cleared the reorg_cursor row; drop the in-memory mirror so the
    // next event re-arms it (otherwise capture stays silently disabled for that block).
    self.invalidateReorgCursor();
    return rollback_to;
}

/// First block of the V1 era on this network: the temporary-registrar start
/// where pre-permanent-registrar history exists (mainnet), else the V1
/// deployment block. Everything reasoning about "where does V1 begin" must use
/// this, not v1_deployment_block, or the 2017-2019 era is silently skipped.
pub fn v1EraStart(self: *Indexer) u64 {
    return Indexer.eraStart(self.config, .v1);
}

pub fn indexProtocol(self: *Indexer, protocol: models.Protocol, client: *rpc.Client) !void {
    // Fresh databases start at the protocol's era start (for V1 that includes
    // the pre-permanent-registrar history on networks that have it).
    const deployment_block = switch (protocol) {
        .v1 => self.v1EraStart(),
        .v2 => self.config.v2_contracts.v2_deployment_block,
    };

    // A protocol that is not deployed on this network has nothing to index.
    // Without this guard the combined binary walks the entire chain for the
    // inert protocol, paying reorg-check and lineage RPCs per empty batch.
    if (deployment_block == 0) return;

    // Get last synced block from database (resumability)
    const initial_cursor = Indexer.eraStart(self.config, protocol);
    var last_synced = try self.database.getSyncState(protocol) orelse initial_cursor;

    // Entry reorg check: if the last-committed block no longer matches protocol, roll back.
    if (last_synced > initial_cursor) {
        if (!try self.verifyStoredBlockHash(protocol, client, last_synced)) {
            std.log.err("REORG DETECTED at block {d} on {s} (entry check)", .{ last_synced, protocol.toString() });
            last_synced = try self.rollbackToLastValidBlock(protocol, client, last_synced - 1);
        }
    }

    // Get current block number
    const current_block = try client.getBlockNumber();
    const target_block = if (self.end_block) |eb| @min(eb, current_block) else current_block;

    // Update status target_block to reflect latest protocol block
    if (self.indexer_status) |status| {
        status.target_block = target_block;
    }

    if (last_synced >= target_block) {
        // Mark as complete when caught up
        if (self.indexer_status) |status| {
            status.indexing_complete = true;
        }
        return; // Nothing new to index
    }

    // Mark as in-progress when there are blocks to index
    if (self.indexer_status) |status| {
        status.indexing_complete = false;
    }

    const total_blocks = target_block - last_synced;
    std.log.info("Indexing {s} from block {d} to {d} ({d} blocks)", .{ protocol.toString(), last_synced + 1, target_block, total_blocks });

    // Defensively clear the undo-capture cursor before processing. The in-loop
    // stale-cursor guard only fires when the in-memory mirror knows a cursor was
    // set (reorg_cursor_block != -1) — after a process restart the mirror is
    // always -1, so a cursor row left armed by a crashed near-tip run would
    // silently turn every protected-table write into a full-row undo capture
    // for the rest of the bulk sync. Armed batches re-set the cursor per block.
    reorg_undo.clearCursor(self.database, protocol) catch |err|
        std.log.warn("reorg undo-log: failed to clear cursor at sync start: {}", .{err});
    self.placeholders.seedOnce(self.database);
    self.invalidateReorgCursor();

    // Index in batches with adaptive batch sizing
    // Starts at configured size, halves on RPC response size errors, grows back on success
    var current_batch_size = self.config.batch_size;
    const ABSOLUTE_MIN_BATCH: u64 = 100;
    // Arm reorg undo capture only within this many blocks of the head. Must exceed the
    // deepest realistic reorg (Ethereum finality is ~64-128 blocks); 1000 is a wide
    // safety margin while still skipping capture for the millions of bulk-sync blocks.
    const REORG_ARM_WINDOW: u64 = 1000;
    var from_block = last_synced + 1;
    var blocks_indexed: u64 = 0;

    while (from_block <= target_block and !self.should_stop.load(.acquire) and !shutdown.isRequested()) {
        const to_block = @min(from_block + current_batch_size - 1, target_block);
        const batch_blocks = to_block - from_block + 1;

        // Arm reorg capture only near the tip; far-from-head batches are finalized and
        // can't reorg, so skip capturing their undo (the dominant DB write during bulk
        // sync). On the bulk-sync side, clear any stale cursor an earlier near-tip run
        // may have left armed so the triggers don't capture against it.
        self.reorg_arm = target_block - to_block < REORG_ARM_WINDOW;
        if (!self.reorg_arm and self.reorg_cursor_block != -1) {
            reorg_undo.clearCursor(self.database, protocol) catch |err|
                std.log.warn("reorg undo-log: failed to clear stale cursor: {}", .{err});
            self.invalidateReorgCursor();
        }

        // Rate limit RPC calls to avoid hitting provider limits
        self.rate_limiter.acquire();

        // Mid-sync reorg guard: once we've committed at least one batch this call, verify
        // the previous batch's end block still matches protocol before starting the next.
        // Protects long catch-up passes that would otherwise only notice reorgs at restart.
        if (from_block > last_synced + 1) {
            if (!try self.verifyStoredBlockHash(protocol, client, from_block - 1)) {
                std.log.err("REORG DETECTED at block {d} on {s} (mid-sync)", .{ from_block - 1, protocol.toString() });
                _ = try self.rollbackToLastValidBlock(protocol, client, from_block - 2);
                return; // outer loop re-enters indexProtocol, refreshing target_block and resuming
            }
        }

        // Reset block hash tracking for this batch
        self.resetBlockHashTracking();

        // Use transaction for batch atomicity
        try self.database.beginTransaction();

        // A refusal during this attempt means an allocation size came from an
        // unvalidated length, which is invariant in the batch size — see below.
        const refusals_before = process_allocator.refusalCount();

        // Try indexing - on RPC response size errors, rollback, halve batch, retry
        self.indexBlockRange(protocol, client, from_block, to_block) catch |err| {
            self.database.rollbackTransaction();
            // The reverted transaction included this batch's setCursor writes; drop the
            // in-memory mirror so the smaller-batch retry re-arms the cursor per block.
            self.invalidateReorgCursor();
            // The rolled-back batch reverted its known_resolvers + accounts inserts;
            // drop those dedup caches so the entries get re-inserted on retry.
            self.clearKnownResolverCache();
            self.clearAccountObsCache();
            // The queued first-sighting backfills belonged to the reverted
            // registrations; the retry re-registers and re-queues them.
            self.pending_resolver_backfills.clearRetainingCapacity();

            // An OutOfMemory that came from a REFUSED allocation is not a volume
            // problem and shrinking cannot fix it: the refused size was a corrupt
            // length (maxInt(usize) and the like), which is identical at 1000
            // blocks and at 100. Shrinking anyway walks the batch down to the floor
            // over several minutes, gives up, restarts at full size and repeats —
            // a futile loop that buries the real cause under "response too large".
            // Fail fast and say so instead; the fix belongs at the decode site.
            const refused = process_allocator.refusalCount() > refusals_before;
            if (refused) {
                std.log.err("batch {d}-{d} aborted by a refused allocation, not by memory pressure — NOT shrinking, because a corrupt length is the same size at any batch width. Fix the decode site named in the refusal above.", .{ from_block, to_block });
                return err;
            }

            // Genuine OutOfMemory shrinks for the same reason the size errors do: a
            // batch whose working set will not fit is too big, and half of it may
            // well fit. Without it one refused mapping aborted the batch, rolled
            // the transaction back, left the cursor unmoved and re-failed
            // identically forever. Bounded by ABSOLUTE_MIN_BATCH.
            if ((err == error.RpcError or err == error.RpcRateLimited or err == error.StreamTooLong or err == error.OutOfMemory) and current_batch_size > ABSOLUTE_MIN_BATCH) {
                current_batch_size = @max(ABSOLUTE_MIN_BATCH, current_batch_size / 2);
                // The retry restarts at the batch head, often in a different density
                // regime than the tail this state was learned from — a stale estimate
                // predicts oversized chunks and cascades through overflow retries.
                self.v1_events_per_block = 0;
                self.v1_rpc_chunk_ceiling = 0;
                std.log.warn("batch {d}-{d} failed with {} — reducing batch size to {d} blocks and retrying", .{ from_block, to_block, err, current_batch_size });
                continue; // Retry same from_block with smaller batch
            }

            return err;
        };

        // The active context must not outlive this transaction (see clearActive);
        // dropping the mirror makes the next batch re-arm it per block.
        if (self.reorg_cursor_block != -1) {
            reorg_undo.clearActive(self.database) catch |err|
                std.log.warn("reorg undo-log: failed to clear active context before commit: {}", .{err});
            self.invalidateReorgCursor();
        }

        // Commit transaction FIRST, then update sync state
        try self.database.commitTransaction();

        // After successful batch, gradually grow batch size back toward configured maximum
        if (current_batch_size < self.config.batch_size) {
            current_batch_size = @min(self.config.batch_size, current_batch_size + current_batch_size / 4);
            std.log.info("Growing batch size to {d} blocks", .{current_batch_size});
        }

        blocks_indexed += batch_blocks;
        const progress = (@as(f64, @floatFromInt(blocks_indexed)) / @as(f64, @floatFromInt(total_blocks))) * 100.0;
        std.log.info("Progress: {d:.1}% ({d}/{d} blocks) - Batch {d}-{d} indexed", .{ progress, blocks_indexed, total_blocks, from_block, to_block });
        if (memstat.rssBytes()) |rss| {
            // rss climbing while live stays flat is allocator retention, not a
            // leak; both climbing together is a leak. Printing them side by
            // side is what makes that call possible from a log alone.
            std.log.info("  Memory: rss {d} MB, allocator live {d} MB, peak {d} MB", .{
                rss / (1024 * 1024),
                (memstat.liveBytes() orelse 0) / (1024 * 1024),
                (memstat.peakBytes() orelse 0) / (1024 * 1024),
            });
        }

        // --- Block-hash lineage (reorg detection) ---
        // Near the tip, store per-block (hash, parent_hash) so a reorg's fork point is
        // located exactly and the parent chain is reliable; far from the tip a single
        // boundary hash suffices. Bounded: only a small armed batch is stored per-block.
        const store_per_block = self.reorg_arm and (to_block - from_block + 1) <= PER_BLOCK_LINEAGE_MAX;

        // Gather headers OUTSIDE the write transaction so RPC never holds the DB lock.
        var lineage: std.ArrayList(BlockLineage) = .empty;
        defer lineage.deinit(self.allocator);
        if (store_per_block) {
            // For to_block, prefer the hash observed while indexing its logs: it is
            // consistent with the committed events, so a reorg landing after indexing
            // can't mask itself from the next poll's reorg check (which examines exactly
            // this height). Intermediate blocks are fetched for their real headers in
            // ONE batched call instead of up to 128 sequential round-trips.
            const reuse_boundary = self.last_seen_block_hash != null and self.last_seen_block_number == to_block;
            var numbers: std.ArrayList(u64) = .empty;
            defer numbers.deinit(self.allocator);
            var b = from_block;
            while (b <= to_block) : (b += 1) {
                if (b == to_block and reuse_boundary) continue;
                try numbers.append(self.allocator, b);
            }
            if (numbers.items.len > 0) {
                self.rate_limiter.acquire();
                const headers = try client.getBlockHeadersBatch(numbers.items);
                defer self.allocator.free(headers);
                for (headers, numbers.items) |maybe_header, number| {
                    const info = maybe_header orelse return error.BlockNotFound;
                    try lineage.append(self.allocator, .{ .number = number, .hash = info.hash, .parent_hash = info.parent_hash });
                }
            }
            if (reuse_boundary) {
                try lineage.append(self.allocator, .{ .number = to_block, .hash = self.last_seen_block_hash.?, .parent_hash = Hash.zero });
            }
        }

        // Store block hashes for reorg detection and update sync state ATOMICALLY.
        try self.database.beginTransaction();
        errdefer self.database.rollbackTransaction();

        if (store_per_block) {
            for (lineage.items) |bl| try self.database.storeBlockHash(protocol, bl.number, bl.hash, bl.parent_hash);
        } else if (self.last_seen_block_hash != null and self.last_seen_block_number == to_block) {
            // Bulk sync: reuse the log hash to avoid an extra RPC (parent_hash unused off-tip).
            try self.database.storeBlockHash(protocol, to_block, self.last_seen_block_hash.?, Hash.zero);
        } else {
            const block_info = try client.getBlockByNumber(to_block, false);
            try self.database.storeBlockHash(protocol, to_block, block_info.hash, block_info.parent_hash);
        }

        // Update sync state
        try self.database.setSyncState(protocol, to_block);
        try self.database.commitTransaction();

        // Update status if tracking is enabled
        if (self.indexer_status) |status| {
            status.advance(to_block, zsys.timestamp());
        }

        self.blocks_since_checkpoint += (to_block - from_block + 1);

        // Periodic checkpoint and memory cleanup
        if (self.blocks_since_checkpoint >= self.config.checkpoint_interval) {
            std.log.info("Checkpoint: synced {s} to block {d}", .{ protocol.toString(), to_block });
            self.blocks_since_checkpoint = 0;

            // Prune old block hashes (keep last 1000 blocks)
            try self.database.pruneOldBlockHashes(protocol, to_block);

            // Prune undo-log entries below the reorg retention window (same 1000-block
            // horizon as block_hashes — rollbacks deeper than that are refused).
            const undo_keep_from: u64 = if (to_block > 1000) to_block - 1000 else 0;
            reorg_undo.pruneBelow(self.database, protocol, undo_keep_from) catch |err| {
                std.log.warn("reorg undo-log prune failed (non-fatal): {}", .{err});
            };

            // Clear block timestamp cache to prevent memory growth
            self.clearBlockTimestampCache();

            // Flatten the WAL once per outer batch: chunk-processing reads slow
            // down as WAL depth grows, so trade random mid-chunk stalls for one
            // bounded checkpoint here.
            self.database.checkpointWal();

            // Force a brief pause to allow memory to be reclaimed
            self.rate_limiter.acquire();
        }

        from_block = to_block + 1;
    }

    std.log.info("Synced {s} to block {d}", .{ protocol.toString(), target_block });
}

pub const RangePhases = struct { v1: bool, v2: bool };

/// Which protocol's contracts a batch indexes. Each pass sees only its own
/// protocol's contracts: a V1 pass never fetches V2 contracts and a V2 pass
/// never fetches V1 ones, whatever the block range. Before this the V2 phases
/// were gated on the block number alone, so the V1-only indexer ran the V2
/// ETHRegistry, subregistry and transfer phases past v2_deployment_block and
/// stored their events and state under protocol 'v1' (mainnet V1, 2026-12-13:
/// ~930k LabelReserved upserts zeroed the owner of ~885k .eth names).
pub fn rangePhases(protocol: models.Protocol, v1_start: u64, v1_end: u64, v2_deployment: u64, from_block: u64, to_block: u64) RangePhases {
    return .{
        .v1 = protocol == .v1 and v1_start > 0 and to_block >= v1_start and (v1_end == 0 or from_block <= v1_end),
        .v2 = protocol == .v2 and v2_deployment > 0 and to_block >= v2_deployment,
    };
}

pub fn indexBlockRange(self: *Indexer, protocol: models.Protocol, client: *rpc.Client, from_block: u64, to_block: u64) !void {
    // Per-batch namehash→name read cache: clear each batch to pick up name patches.
    {
        var nv_it = self.name_by_namehash_cache.valueIterator();
        while (nv_it.next()) |v| self.allocator.free(v.*);
        self.name_by_namehash_cache.clearRetainingCapacity();
    }

    // IMPORTANT: Process events in dependency order:
    // 1. First create names (NameRegistered, NewSubname)
    // 2. Then modify names (SubregistryUpdate, ResolverUpdate, Transfer)
    // 3. Then process data dependent on names existing (resolver records)

    // Block range constants from contract config (protocol-specific)
    const v1_contracts = self.config.v1_contracts;

    // === V1 EVENTS ===
    // The V1 era starts at the earliest configured V1 marker for this network:
    // the temporary-registrar start where pre-permanent-registrar history exists
    // (mainnet), else the V1 deployment block. It ends at the explicit per-network
    // v1_end_block (0 = no sunset) — never at a code constant, so V1 activity
    // after a V2 launch keeps indexing until a real cutover is configured.
    const phases = rangePhases(protocol, self.v1EraStart(), v1_contracts.v1_end_block, self.config.v2_contracts.v2_deployment_block, from_block, to_block);
    const should_index_v1 = phases.v1;

    if (should_index_v1) {
        // EFFICIENT: Index all V1 events together per chunk (Registry, Name Wrapper, Base Registrar, Reverse Registrar)
        // This processes each chunk ONCE for all contracts, instead of reprocessing chunks per contract
        try self.indexAllV1Events(protocol, client, from_block, to_block);
    }

    // === V2 EVENTS (ENS V2) ===
    const should_index_v2 = phases.v2;

    // Events-only write buffering for the V2 passes (and the resolver-record
    // pass below), mirroring the V1 bulk path's tradeoff: V2 handlers never
    // buffer NAMES — their read-own-writes flows (token-id lookups) need
    // direct DB visibility — but events are append-only within a batch, so
    // buffering them turns thousands of per-event round trips into a few
    // multi-row inserts at flush. That per-statement RTT was the measured
    // Neon bulk-sync bottleneck. Known, accepted skew shared with V1 bulk: a
    // placeholder→real name patch during this batch misses same-batch
    // buffered events (denorm-only; see the events reorg-capture waiver).
    //
    // Buffered for the ENTIRE initial catch-up — including the near-tip
    // (reorg_arm) batches the old `!reorg_arm` gate excluded: webhooks are
    // suppressed until initial_sync_complete, so per-event notify isn't owed,
    // and events are a deliberate reorg-capture waiver (rollback removes
    // created-after rows by block number), so armed batches lose nothing by
    // buffering. The 2026-08-20 restart catch-up paid ~1 Neon round trip per
    // event (thousands per batch) for exactly these armed batches.
    // Steady-state polls (initial_sync_complete true) stay direct so live
    // webhook notifications keep firing per event.
    const buffer_v2_events = should_index_v2 and !self.initial_sync_complete.load(.acquire) and self.config.v2_event_buffer;
    if (buffer_v2_events) {
        self.write_buffer.active = true;
        self.write_buffer.ledger = &self.placeholders;
        self.database.names_barrier = .{ .ctx = self, .flush = Indexer.namesBarrierFlush };
    }
    errdefer if (buffer_v2_events) {
        self.database.names_barrier = null;
        self.write_buffer.active = false;
        self.write_buffer.reset();
    };

    if (should_index_v2) {
        // Phase 1: Fetch EthRegistry + ETHRegistrar + Datastore events in a single batch RPC call
        // (1 HTTP request instead of 3, eliminates ~100ms of inter-batch sleeps)
        try self.indexPhase1V2Events(protocol, client, from_block, to_block);

        // Phase 1b: Renewals from the standalone ETHRenewerV1 (same NameRenewed as the
        // registrar, second source). No-op when the renewer isn't deployed.
        try self.indexV2RenewerEvents(protocol, client, from_block, to_block);

        // Phase 2: Subregistry events (depends on Phase 1 discovering subregistries)
        try self.indexSubregistryEvents(protocol, client, from_block, to_block);
        try self.processRemainingOrphans(protocol);

        // Phase 3: Transfer events (depends on names existing)
        // Note: V1→V2 migration is detected in handleLabelRegistered via sender address
        try self.indexTransferEvents(protocol, client, from_block, to_block);

        // Phase 5: V2 reverse registrar events. Independent of names — populates
        // the reverse_records table so primary-name lookups don't have to scan
        // the events feed.
        try self.indexV2ReverseRegistrarEvents(protocol, client, from_block, to_block);

        // Phase 6: LabelStore label-dictionary events. Runs after subregistry events
        // so any unknown_labels created in this range are present to heal. No-op when
        // LabelStore isn't deployed.
        try self.indexLabelStoreEvents(protocol, client, from_block, to_block);

        // Phase 7: shared-registry aliases. A subregistry contract pointed at by
        // several live parents makes every label in it resolve under every one of
        // them, so each of those fully-qualified names needs its own row. Derived
        // from state rather than fanned out in the handler: one log cannot back N
        // `events`/`registrations` rows, and an adopting parent's pointer arrives
        // after the labels it adopts. Runs last in the V2 block so the registry
        // pointers and the labels of this range are both already landed; a no-op
        // (one grouped scan) unless a registry really has two live parents.
        aliasSync(self, protocol, to_block);
    }

    // === RESOLVER RECORD EVENTS (V1 and V2) ===
    // Depends on names + resolvers being set, so it runs after both protocol
    // phases. Deliberately OUTSIDE the V2 gate: on mainnet (v2_deployment = 0)
    // the V2 branch never runs, and keeping resolver indexing inside it meant
    // mainnet indexed ZERO resolver records (text/addr/contenthash/...) — the
    // 2026-06-06 readiness-review disqualifier. Discovery comes from V1
    // NewResolver / V2 ResolverUpdated registering known_resolvers, so this
    // single pass serves both protocols; rangePhases scopes each leg to its own
    // protocol's pass.
    if (should_index_v1 or should_index_v2) {
        try self.indexResolverEvents(protocol, client, from_block, to_block);
    }

    // Flush AFTER the resolver pass — it emits a large share of the batch's
    // events and runs outside the V2 gate above. Runs before the caller's
    // block-lineage + sync-state writes, so a crash between flush and commit
    // re-processes the batch into conflict-ignored inserts.
    if (buffer_v2_events) {
        self.write_buffer.active = false;
        defer self.database.names_barrier = null;
        try self.write_buffer.flush(self.database);
    } else if (should_index_v2) {
        // Direct-mode twin of the flush repair: phase 1 writes datastore
        // events before phase 2 creates the root-registry names they name, so
        // same-batch rows need re-resolving after all passes ran.
        const repaired = self.database.repairPlaceholderEvents(protocol, from_block, to_block) catch |err| blk: {
            std.log.warn("placeholder event repair failed: {}", .{err});
            break :blk 0;
        };
        if (repaired > 0) std.log.info("  Repaired {d} placeholder event name(s)", .{repaired});
    }
}

/// Best-effort wrapper around the shared-registry alias derivation: it is a
/// self-healing projection, so a transient failure must never abort the batch —
/// the next batch (or `--backfill`) recomputes it from scratch.
/// Batches between full re-enqueues of every shared-registry candidate.
///
/// The derivation is change-driven: the handlers enqueue a registry when something that
/// can alter its derived names happens. This sweep is the safety net for a missed
/// enqueue — it converts "we forgot a hook" from a permanently missing name into a
/// bounded delay. Cheap enough to run often: it reads the small `registry_entries`
/// mirror (0.09ms measured) plus the registries that still hold derived rows.
const ALIAS_SWEEP_EVERY_BATCHES: u64 = 64;

/// Best-effort wrapper around the shared-registry alias derivation. It is a self-healing
/// projection, so a transient failure must never abort the batch — the next batch (or
/// `--backfill`) recomputes from the queue and the sweep.
fn aliasSync(self: *Indexer, protocol: models.Protocol, to_block: u64) void {
    // First pass of the process, and periodically after: re-enqueue every candidate so a
    // dropped queue or a missed hook heals on its own.
    if (self.alias_batches_since_sweep == 0 or self.alias_batches_since_sweep >= ALIAS_SWEEP_EVERY_BATCHES) {
        _ = alias_sync.sweep(self, protocol, to_block) catch |err| {
            std.log.warn("shared-registry alias sweep failed: {} (retried next batch)", .{err});
        };
        self.alias_batches_since_sweep = 1;
    } else {
        self.alias_batches_since_sweep += 1;
    }

    // Chain time for the parent-expiry test, from the batch head rather than the clock.
    const now = self.getBlockTimestamp(protocol, to_block, null) catch 0;
    _ = alias_sync.syncSharedRegistryAliases(self, protocol, now) catch |err| {
        std.log.warn("shared-registry alias derivation failed: {} (retried next batch)", .{err});
        return;
    };
}
