//! V1 `--backfill`: rebuild every V1 projection by feeding the stored raw logs
//! back through the live dispatch, so a rebuild runs the handler code a live sync
//! runs. Windows are a fixed `batch_size` blocks while live chunks are adaptive, so
//! the group order inside a window (controllers before the registrar) can differ
//! from live where a live chunk boundary fell elsewhere: a controller event in the
//! next window cannot label a registration at the end of this one. Capture lives here too: every V1 dispatch site hands its logs
//! to `capture` before the handlers see them, which is what lets a decoder fix
//! recover an event the handler once rejected.

const std = @import("std");
const zsys = @import("../../utils/system.zig");
const models = @import("../../types/models.zig");
const rpc = @import("../../rpc/client.zig");
const db_module = @import("../../storage/database.zig");
const Query = db_module.Query;
const raw_logs = @import("../../storage/raw_logs.zig");
const reorg_undo = @import("../../storage/reorg_undo.zig");
const Indexer = @import("../indexer.zig").Indexer;
const indexing = @import("indexing.zig");
const event_fetchers = @import("../event_fetchers.zig");
const backfill = @import("backfill.zig");

/// Store `logs` as the `source` group, in the caller's transaction. A no-op for V2,
/// with RAW_LOG_CACHE off, and while replaying (the rows are already there).
pub fn capture(self: *Indexer, protocol: models.Protocol, logs: []const rpc.Log, source: raw_logs.Source) !void {
    if (protocol != .v1 or !self.config.raw_log_cache or self.replaying_raw_logs or logs.len == 0) return;
    const rows = try self.allocator.alloc(raw_logs.Row, logs.len);
    defer self.allocator.free(rows);
    for (logs, rows) |log, *row| {
        row.* = .{
            .log = log,
            .block_timestamp = try self.getBlockTimestamp(protocol, log.block_number, log.block_timestamp),
            .source = source,
        };
    }
    try raw_logs.insertBatch(self.database, protocol, rows);
}

/// Everything V1 dispatch writes, keyed by a `protocol` column. Kept, deliberately:
/// `accounts` (shared with V2; the replayed handlers re-record V1's observations),
/// `v1_labels` (a label dictionary that also holds RPC-healed labels) and
/// `unknown_labels` (the healing backlog; replayed NewOwners re-queue what is still
/// unknown, and rows whose names were deleted go with them through the FK cascade).
const V1_TABLES = reorg_undo.PROTECTED_TABLES ++ [_][]const u8{
    "events",
    "event_attributions",
    "name_history",
    "resolvers",
    "temp_pre_migration_names",
    "known_resolvers",
};

/// Clear the V1 projections and rebuild them from `raw_logs`. Refuses (before
/// touching anything) when the stored logs cannot reproduce what is there: capture
/// turned off, nothing stored while V1 events exist, or V1 events outside the span of
/// the stored logs.
pub fn replayV1(self: *Indexer) !void {
    const db = self.database;
    if (!self.config.raw_log_cache) {
        std.log.warn("V1 --backfill needs RAW_LOG_CACHE (the raw logs are its source); refusing to clear V1 data", .{});
        return error.RawLogCacheDisabled;
    }
    const event_span = try v1EventSpan(db);
    const span = (try raw_logs.blockSpan(db, .v1)) orelse {
        if (event_span != null) {
            std.log.warn("V1 events exist but raw_logs holds none; re-index V1 with RAW_LOG_CACHE on before using --backfill", .{});
            return error.RawLogCacheEmpty;
        }
        std.log.info("No V1 raw logs stored; nothing to replay", .{});
        return;
    };
    // Both ends: events before the first stored log (indexed before capture existed)
    // or after the last one (ingested by a path that did not capture). A gap in the
    // middle is not detectable this way; see blueprint/operations.md.
    if (event_span) |events| if (events[0] < span[0] or events[1] > span[1]) {
        std.log.warn("V1 events cover blocks {d}-{d} but raw_logs only {d}-{d}; refusing to rebuild from a partial log", .{ events[0], events[1], span[0], span[1] });
        return error.RawLogCacheIncomplete;
    };

    std.log.info("V1 replay: {d} raw logs, blocks {d}-{d}", .{ try raw_logs.count(db, .v1), span[0], span[1] });
    try clearV1(self);

    self.replaying_raw_logs = true;
    defer self.replaying_raw_logs = false;
    self.reorg_arm = false;

    const window = @max(1, self.config.batch_size);
    var from = span[0];
    var processed: u64 = 0;
    const started = zsys.milliTimestamp();
    while (from <= span[1]) {
        const to = @min(from + window - 1, span[1]);
        processed += try replayWindow(self, from, to);
        if (processed > 0 and (to == span[1] or (to - span[0]) / window % 100 == 0)) {
            std.log.info("V1 replay: through block {d}, {d} logs, {d}s", .{ to, processed, @divFloor(zsys.milliTimestamp() - started, 1000) });
        }
        from = to + 1;
    }

    // The completion heals a bulk sync runs, cursor disarmed (materializePccUncaptured
    // clears it). unknown labels need the RPC and drain on the next live start.
    self.materializePccUncaptured();
    backfill.backfillPreMigrationNames(self) catch |err| std.log.warn("backfillPreMigrationNames failed: {}", .{err});
    backfill.backfillMissingEth2LDNames(self) catch |err| std.log.warn("backfillMissingEth2LDNames failed: {}", .{err});
    backfill.healEth2LDPlaceholders(self) catch |err| std.log.warn("healEth2LDPlaceholders failed: {}", .{err});
    backfill.relinkMigratedV2Names(self) catch |err| std.log.warn("relinkMigratedV2Names failed: {}", .{err});
    self.pending_resolver_backfills.clearRetainingCapacity();
    std.log.info("V1 replay complete: {d} logs in {d}s", .{ processed, @divFloor(zsys.milliTimestamp() - started, 1000) });
}

fn replayWindow(self: *Indexer, from: u64, to: u64) !u64 {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    defer self.clearBlockTimestampCache();
    const a = arena.allocator();
    const rows = try raw_logs.loadRange(self.database, a, .v1, from, to);
    if (rows.len == 0) return 0;

    var lists: [std.meta.fields(raw_logs.Source).len]std.ArrayList(rpc.Log) = @splat(.empty);
    for (rows) |row| {
        try lists[@intFromEnum(row.source)].append(a, row.log);
        self.block_timestamp_cache.put(row.log.block_number, row.block_timestamp) catch {};
    }

    try self.database.beginTransaction();
    errdefer {
        self.database.rollbackTransaction();
        self.write_buffer.active = false;
        self.write_buffer.reset();
        self.pending_wrapper_renewals.clearRetainingCapacity();
    }

    self.write_buffer.active = true;
    _ = try indexing.dispatchV1Groups(self, .v1, .{
        .controller = lists[@intFromEnum(raw_logs.Source.controller)].items,
        .base_registrar = lists[@intFromEnum(raw_logs.Source.base_registrar)].items,
        .registry = lists[@intFromEnum(raw_logs.Source.registry)].items,
        .name_wrapper = lists[@intFromEnum(raw_logs.Source.name_wrapper)].items,
        .reverse_registrar = lists[@intFromEnum(raw_logs.Source.reverse_registrar)].items,
    });
    self.write_buffer.active = false;
    try self.write_buffer.flush(self.database);

    var processed: usize = 0;
    var skipped: usize = 0;
    var type_ns: [Indexer.RESOLVER_EVENTS.len]i128 = @splat(0);
    var type_count: [Indexer.RESOLVER_EVENTS.len]usize = @splat(0);
    try event_fetchers.processResolverChunk(self, .v1, lists[@intFromEnum(raw_logs.Source.resolver)].items, null, &processed, &skipped, &type_ns, &type_count);

    try self.database.commitTransaction();
    return rows.len;
}

fn clearV1(self: *Indexer) !void {
    const db = self.database;
    try db.beginTransaction();
    errdefer db.rollbackTransaction();
    try db.exec("DELETE FROM reorg_cursor WHERE protocol = 'v1'");
    // Not another process's context: an indexer deletes its reorg_active row before
    // each batch commits, so no committed row exists for this to remove.
    try db.exec("DELETE FROM reorg_active");
    try db.exec("DELETE FROM reorg_undo WHERE protocol = 'v1'");
    inline for (V1_TABLES) |table| {
        try db.exec("DELETE FROM " ++ table ++ " WHERE protocol = 'v1'");
    }
    try db.exec("DELETE FROM v1_controllers");
    try db.exec("DELETE FROM backfill_status WHERE task = 'pre_migration_names'");
    try db.ensureRootName();
    try db.commitTransaction();

    self.invalidateReorgCursor();
    self.invalidateControllerCache();
    self.clearKnownResolverCache();
    self.clearAccountObsCache();
}

fn v1EventSpan(db: *db_module.Database) !?[2]u64 {
    var q = try Query.init(db, "SELECT MIN(block_number), MAX(block_number) FROM events WHERE protocol = 'v1'");
    defer q.deinit();
    if (!try q.step() or q.isNull(0)) return null;
    return .{ @intCast(q.getInt64(0)), @intCast(q.getInt64(1)) };
}
