//! One-time repair of V1 data written by the V2 phases. Until rangePhases scoped
//! each pass to its own protocol, the V1 pass also indexed the V2 contracts past
//! v2_deployment_block and stored the results under protocol 'v1': V2 events,
//! V2-only tables, the records of resolvers only V2 set, alias rows, and V2
//! upserts onto the V1 rows of the same names.
//!
//! Only the affected names are rebuilt: their rows are deleted and the stored V1
//! raw logs that touch them are dispatched again through the live V1 handlers,
//! in one transaction. Everything else is left as it is.

const std = @import("std");
const zsys = @import("../../utils/system.zig");
const rpc = @import("../../rpc/client.zig");
const Hash = @import("../../types/hash.zig").Hash;
const Address = @import("../../types/address.zig").Address;
const db_module = @import("../../storage/database.zig");
const Database = db_module.Database;
const Query = db_module.Query;
const schema = @import("../../storage/schema.zig");
const raw_logs = @import("../../storage/raw_logs.zig");
const reorg_undo = @import("../../storage/reorg_undo.zig");
const Indexer = @import("../indexer.zig").Indexer;
const indexing = @import("indexing.zig");
const backfill = @import("backfill.zig");
const memstat = @import("../../utils/memstat.zig");

pub const TASK = "v1_v2_contamination_repair";

pub const Outcome = struct {
    affected: u64 = 0,
    v2_resolvers: u64 = 0,
    replayed_logs: u64 = 0,
    without_row: u64 = 0,
    skipped: bool = false,
};

const SCRATCH = [_][]const u8{ "repair_v2_contracts", "repair_v2_resolvers", "repair_bad_contracts", "repair_bad_events", "repair_affected" };

const V2_ONLY_TABLES = [_][]const u8{
    "registries",
    "registry_entries",
    "eac_roles",
    "known_subregistries",
    "init_gap_heal_targets",
    "orphaned_registrations",
    "alias_work",
};

const BAD_EVENT_KEYS = "(SELECT tx_hash, log_index FROM repair_bad_events)";

pub fn runOnBoot(self: *Indexer) void {
    if (!self.config.v1_repair_on_boot) return;
    _ = run(self) catch |err| {
        std.log.err("V1 contamination repair failed and was rolled back: {}", .{err});
    };
}

pub const Options = struct {
    /// Most stored logs replayed at once. Past block 26.3M on mainnet a 10k-block
    /// window holds up to 2.5M of them (mass V1 re-registrations), ~1.5 GB loaded.
    window_rows: usize = 100_000,
    /// Replay only [from, to], report each stage's time and the peak memory, then
    /// roll everything back: a measurement on a copy, never a repair.
    test_range: ?[2]u64 = null,
};

pub fn run(self: *Indexer) !Outcome {
    return runWith(self, .{});
}

pub fn runWith(self: *Indexer, opts: Options) !Outcome {
    const db = self.database;
    if (try isDone(db)) {
        std.log.info("V1 contamination repair already completed, skipping", .{});
        return .{ .skipped = true };
    }

    const prev_timeout = schema.liftStatementTimeout(db);
    defer schema.restoreStatementTimeout(db, prev_timeout);

    const started = zsys.milliTimestamp();
    var stage_started = started;
    try db.beginTransaction();
    errdefer discard(self);

    // Autovacuum never analyzes temporary tables; without statistics Postgres
    // plans every join against them as a full scan of the 50M-row events table.
    try createScratch(db);
    try collectV2Contracts(self);
    try db.exec("ANALYZE repair_v2_contracts");
    var outcome: Outcome = .{};
    try perAddress(self, "repair_v2_contracts", "INSERT INTO repair_affected SELECT DISTINCT namehash FROM events WHERE protocol = 'v1' AND namehash IS NOT NULL AND contract_address = ? ON CONFLICT DO NOTHING");
    try db.exec("INSERT INTO repair_affected SELECT namehash FROM names WHERE protocol = 'v1' AND (is_alias = 1 OR registry IN (SELECT address FROM repair_v2_contracts)) ON CONFLICT DO NOTHING");
    try db.exec("ANALYZE repair_affected");
    outcome.affected = try count(db, "SELECT COUNT(*) FROM repair_affected");
    outcome.v2_resolvers = try collectV2OnlyResolvers(self);
    try db.exec("ANALYZE repair_v2_resolvers");
    try db.exec("INSERT INTO repair_bad_contracts SELECT address FROM repair_v2_contracts UNION SELECT address FROM repair_v2_resolvers");
    try db.exec("ANALYZE repair_bad_contracts");
    try perAddress(self, "repair_bad_contracts", "INSERT INTO repair_bad_events SELECT tx_hash, log_index FROM events WHERE protocol = 'v1' AND contract_address = ?");
    try db.exec("ANALYZE repair_bad_events");

    if (outcome.affected == 0 and outcome.v2_resolvers == 0 and
        try count(db, "SELECT COUNT(*) FROM known_subregistries WHERE protocol = 'v1'") == 0 and
        try count(db, "SELECT COUNT(*) FROM names WHERE protocol = 'v1' AND is_reachable = 0") == 0)
    {
        std.log.info("V1 contamination repair: nothing written by the V2 phases, marking done", .{});
        try dropScratch(db);
        try markDone(db, 0);
        try db.commitTransaction();
        return outcome;
    }
    std.log.info("V1 contamination repair: {d} names to rebuild, {d} V2-only resolvers to drop", .{ outcome.affected, outcome.v2_resolvers });
    stage(&stage_started, "setup");

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var sets: MatchSets = .{};
    try sets.load(arena.allocator(), db);

    try purge(self);
    std.log.info("V1 contamination repair: V2 data purged, replaying V1 logs of the affected names", .{});
    stage(&stage_started, "purge");

    outcome.replayed_logs = try replayAffected(self, &sets, opts);
    stage(&stage_started, "replay");
    _ = try backfill.preMigrationPass(self, " AND t.namehash IN (SELECT namehash FROM repair_affected)");
    try db.exec("DELETE FROM names WHERE protocol = 'v1' AND (is_alias = 1 OR registry IN (SELECT address FROM repair_v2_contracts))");
    stage(&stage_started, "pre-migration pass");

    outcome.without_row = try count(db,
        \\SELECT COUNT(*) FROM repair_affected a
        \\WHERE NOT EXISTS (SELECT 1 FROM names n WHERE n.protocol = 'v1' AND n.namehash = a.namehash)
    );
    if (opts.test_range) |r| {
        discard(self);
        self.clearKnownResolverCache();
        self.pending_resolver_backfills.clearRetainingCapacity();
        std.log.info("V1 contamination repair TEST of blocks {d}-{d} rolled back: {d} logs replayed, {d} affected names without a row, {d}s total, peak memory {d} MB", .{
            r[0], r[1], outcome.replayed_logs, outcome.without_row, @divFloor(zsys.milliTimestamp() - started, 1000), (memstat.peakBytes() orelse 0) / (1024 * 1024),
        });
        return outcome;
    }
    try dropScratch(db);
    try markDone(db, outcome.affected);
    try db.commitTransaction();

    self.clearKnownResolverCache();
    self.pending_resolver_backfills.clearRetainingCapacity();
    std.log.info("V1 contamination repair complete: {d} affected names rebuilt from {d} logs ({d} left without a row: V2-only names, or V1 names the logs did not recreate), {d} V2-only resolvers dropped, {d}s", .{
        outcome.affected, outcome.replayed_logs, outcome.without_row, outcome.v2_resolvers, @divFloor(zsys.milliTimestamp() - started, 1000),
    });
    return outcome;
}

fn discard(self: *Indexer) void {
    self.database.rollbackTransaction();
    self.write_buffer.active = false;
    self.write_buffer.reset();
    self.pending_wrapper_renewals.clearRetainingCapacity();
}

fn stage(since: *i64, comptime name: []const u8) void {
    const now = zsys.milliTimestamp();
    std.log.info("V1 contamination repair: " ++ name ++ " took {d}s (peak memory {d} MB)", .{ @divFloor(now - since.*, 1000), (memstat.peakBytes() orelse 0) / (1024 * 1024) });
    since.* = now;
}

fn createScratch(db: *Database) !void {
    try dropScratch(db);
    try db.exec("CREATE TEMP TABLE repair_v2_contracts (address TEXT PRIMARY KEY)");
    try db.exec("CREATE TEMP TABLE repair_v2_resolvers (address TEXT PRIMARY KEY)");
    try db.exec("CREATE TEMP TABLE repair_bad_contracts (address TEXT PRIMARY KEY)");
    try db.exec("CREATE TEMP TABLE repair_bad_events (tx_hash TEXT NOT NULL, log_index BIGINT NOT NULL)");
    try db.exec("CREATE TEMP TABLE repair_affected (namehash TEXT PRIMARY KEY)");
}

fn dropScratch(db: *Database) !void {
    inline for (SCRATCH) |t| try db.exec("DROP TABLE IF EXISTS " ++ t);
}

/// The configured V2 contracts and every subregistry the V2 phases discovered.
fn collectV2Contracts(self: *Indexer) !void {
    const db = self.database;
    const c = self.config.v2_contracts;
    const configured = [_]Address{
        c.root_registry,               c.eth_registry,                  c.eth_registrar_v2,
        c.eth_renewer_v1,              c.eth_label_store,               c.eth_reverse_registrar,
        c.batch_registrar,             c.premigration_registrar,        c.migration_helper,
        c.locked_migration_controller, c.unlocked_migration_controller,
    };
    for (configured) |addr| {
        if (addr.isZero()) continue;
        try insertAddress(db, "INSERT INTO repair_v2_contracts (address) SELECT ? WHERE NOT EXISTS (SELECT 1 FROM repair_v2_contracts WHERE address = ?)", addr);
    }
    try db.exec(
        \\INSERT INTO repair_v2_contracts (address)
        \\SELECT DISTINCT address FROM known_subregistries WHERE protocol = 'v1'
        \\  AND address NOT IN (SELECT address FROM repair_v2_contracts)
    );
}

fn loadAddresses(a: std.mem.Allocator, db: *Database, comptime table: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var q = try Query.init(db, "SELECT address FROM " ++ table);
    defer q.deinit();
    while (try q.step()) try out.append(a, try a.dupe(u8, q.getTextSlice(0) orelse continue));
    return out.toOwnedSlice(a);
}

/// Runs `sql` once per address in `table`, bound to its one `?`. Joined
/// against the ~2,000-row address table, Postgres misestimates the match as
/// nearly all of events and walks idx_events_namehash over 37M rows; an
/// equality on contract_address always takes idx_events_contract_address.
fn perAddress(self: *Indexer, comptime table: []const u8, comptime sql: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    for (try loadAddresses(arena.allocator(), self.database, table)) |addr| {
        var q = try Query.init(self.database, sql);
        defer q.deinit();
        try q.bindText(addr);
        try q.exec();
    }
}

fn insertAddress(db: *Database, comptime sql: []const u8, addr: Address) !void {
    var buf: [42]u8 = undefined;
    const hex = addr.toHexBuf(&buf);
    var q = try Query.init(db, sql);
    defer q.deinit();
    try q.bindText(hex);
    try q.bindText(hex);
    try q.exec();
}

/// Resolvers set only by V2 `ResolverUpdated`: never the target of a V1
/// `NewResolver` and not the resolver of any V1 name outside the affected set.
/// Their records were indexed only because the V2 phases registered them.
fn collectV2OnlyResolvers(self: *Indexer) !u64 {
    const db = self.database;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var candidates = std.StringHashMap(bool).init(a);
    for (try loadAddresses(a, db, "repair_v2_contracts")) |contract| {
        var q = try Query.init(db, "SELECT data FROM events WHERE protocol = 'v1' AND event_type = 'ResolverUpdated' AND contract_address = ?");
        defer q.deinit();
        try q.bindText(contract);
        while (try q.step()) {
            const addr = jsonAddress(q.getTextSlice(0) orelse continue, "resolver") orelse continue;
            if (std.mem.eql(u8, addr, "0x0000000000000000000000000000000000000000")) continue;
            const gop = try candidates.getOrPut(addr);
            if (!gop.found_existing) {
                gop.key_ptr.* = try a.dupe(u8, addr);
                gop.value_ptr.* = false;
            }
        }
    }
    if (candidates.count() == 0) return 0;
    {
        var q = try Query.init(db, "SELECT data FROM events WHERE protocol = 'v1' AND event_type = 'ResolverUpdate'");
        defer q.deinit();
        while (try q.step()) {
            const addr = jsonAddress(q.getTextSlice(0) orelse continue, "resolver") orelse continue;
            if (candidates.getPtr(addr)) |used| used.* = true;
        }
    }

    var dropped: u64 = 0;
    var it = candidates.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*) continue;
        var in_use = try Query.init(db,
            \\SELECT 1 FROM names n WHERE n.protocol = 'v1' AND n.resolver = ?
            \\  AND NOT EXISTS (SELECT 1 FROM repair_affected a WHERE a.namehash = n.namehash)
            \\LIMIT 1
        );
        defer in_use.deinit();
        try in_use.bindText(entry.key_ptr.*);
        if (try in_use.step()) {
            std.log.warn("V1 contamination repair: keeping resolver {s}, set by V2 but still the resolver of an unaffected V1 name", .{entry.key_ptr.*});
            continue;
        }
        var ins = try Query.init(db, "INSERT INTO repair_v2_resolvers (address) VALUES (?)");
        defer ins.deinit();
        try ins.bindText(entry.key_ptr.*);
        try ins.exec();
        std.log.info("V1 contamination repair: dropping V2-only resolver {s}", .{entry.key_ptr.*});
        dropped += 1;
    }
    std.log.info("V1 contamination repair: {d} resolvers set by V2, {d} of them only by V2", .{ candidates.count(), dropped });
    return dropped;
}

fn jsonAddress(data: []const u8, comptime key: []const u8) ?[]const u8 {
    const pat = "\"" ++ key ++ "\":\"";
    const at = std.mem.indexOf(u8, data, pat) orelse return null;
    const start = at + pat.len;
    if (data.len < start + 42) return null;
    return data[start .. start + 42];
}

fn purge(self: *Indexer) !void {
    const db = self.database;
    try db.exec("DELETE FROM registrations WHERE protocol = 'v1' AND (transaction_hash, log_index) IN " ++ BAD_EVENT_KEYS);
    try db.exec("DELETE FROM registrations WHERE protocol = 'v1' AND namehash IN (SELECT namehash FROM repair_affected)");
    try db.exec("DELETE FROM event_attributions WHERE protocol = 'v1' AND (tx_hash, log_index) IN " ++ BAD_EVENT_KEYS);
    try db.exec("DELETE FROM name_history WHERE protocol = 'v1' AND (tx_hash, log_index) IN " ++ BAD_EVENT_KEYS);
    try db.exec("DELETE FROM token_observers WHERE protocol = 'v1' AND (transaction_hash, log_index) IN " ++ BAD_EVENT_KEYS);
    try db.exec("DELETE FROM approvals WHERE protocol = 'v1' AND registry IN (SELECT address FROM repair_v2_contracts)");
    try perAddress(self, "repair_bad_contracts", "DELETE FROM events WHERE protocol = 'v1' AND contract_address = ?");
    inline for (V2_ONLY_TABLES) |t| try db.exec("DELETE FROM " ++ t ++ " WHERE protocol = 'v1'");

    try db.exec("DELETE FROM known_resolvers WHERE protocol = 'v1' AND address IN (SELECT address FROM repair_v2_resolvers)");
    try db.exec("DELETE FROM resolvers WHERE protocol = 'v1' AND address IN (SELECT address FROM repair_v2_resolvers)");
    try db.exec("DELETE FROM resolvers WHERE protocol = 'v1' AND namehash IN (SELECT namehash FROM repair_affected)");
    inline for (reorg_undo.PROTECTED_TABLES) |t| {
        if (comptime std.mem.startsWith(u8, t, "resolver_"))
            try db.exec("DELETE FROM " ++ t ++ " WHERE protocol = 'v1' AND resolver IN (SELECT address FROM repair_v2_resolvers)");
    }

    try db.exec(schema.UNKNOWN_LABELS_NAME_ID_INDEX);
    try db.exec("DELETE FROM names WHERE protocol = 'v1' AND namehash IN (SELECT namehash FROM repair_affected)");
    try db.exec("UPDATE names SET is_reachable = 1, unreachable_since = NULL WHERE protocol = 'v1' AND is_reachable = 0");
}

/// Which stored V1 logs touch an affected name, by what each log is keyed on.
const MatchSets = struct {
    nodes: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    eth_labels: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    sub_pairs: std.AutoHashMapUnmanaged([64]u8, void) = .empty,
    eth_node: [32]u8 = undefined,

    fn load(self: *MatchSets, a: std.mem.Allocator, db: *Database) !void {
        self.eth_node = (try Hash.fromHex("0x93cdeb708b7545dc668eb9280176169d1c33cfd8ed6f04690a0bcc88a93fc4ae")).bytes;
        var q = try Query.init(db, "SELECT namehash, parent_namehash, label_hash FROM names WHERE protocol = 'v1' AND namehash IN (SELECT namehash FROM repair_affected)");
        defer q.deinit();
        while (try q.step()) {
            const node = Hash.fromHex(q.getTextSlice(0) orelse continue) catch continue;
            try self.nodes.put(a, node.bytes, {});
            const parent = Hash.fromHex(q.getTextSlice(1) orelse continue) catch continue;
            const label = Hash.fromHex(q.getTextSlice(2) orelse continue) catch continue;
            if (std.mem.eql(u8, &parent.bytes, &self.eth_node)) {
                try self.eth_labels.put(a, label.bytes, {});
            } else {
                try self.sub_pairs.put(a, parent.bytes ++ label.bytes, {});
            }
        }
    }

    fn matches(self: *const MatchSets, row: raw_logs.Row) bool {
        const t = row.log.topics;
        if (t.len == 0) return false;
        return switch (row.source) {
            // NewOwner(node, label, owner) is the only three-topic registry event that
            // names a domain; it creates a child of `node`, so it matches on the pair.
            .registry => if (t.len >= 3) self.pairHit(t[1].bytes, t[2].bytes) else t.len == 2 and self.nodes.contains(t[1].bytes),
            .base_registrar, .controller => anyTopic(&self.eth_labels, t),
            .name_wrapper => anyTopic(&self.nodes, t) or anyWord(&self.nodes, row.log.data),
            .reverse_registrar, .resolver => false,
        };
    }

    fn pairHit(self: *const MatchSets, parent: [32]u8, label: [32]u8) bool {
        if (std.mem.eql(u8, &parent, &self.eth_node)) return self.eth_labels.contains(label);
        return self.sub_pairs.contains(parent ++ label);
    }

    fn anyTopic(set: *const std.AutoHashMapUnmanaged([32]u8, void), topics: []const Hash) bool {
        for (topics[1..]) |topic| if (set.contains(topic.bytes)) return true;
        return false;
    }

    fn anyWord(set: *const std.AutoHashMapUnmanaged([32]u8, void), data: []const u8) bool {
        var i: usize = 0;
        while (i + 32 <= data.len) : (i += 32) if (set.contains(data[i..][0..32].*)) return true;
        return false;
    }
};

fn replayAffected(self: *Indexer, sets: *const MatchSets, opts: Options) !u64 {
    var span = (try raw_logs.blockSpan(self.database, .v1)) orelse return 0;
    if (opts.test_range) |r| {
        span = .{ @max(span[0], r[0]), @min(span[1], r[1]) };
        if (span[0] > span[1]) return 0;
    }
    self.replaying_raw_logs = true;
    defer self.replaying_raw_logs = false;
    const prev_arm = self.reorg_arm;
    self.reorg_arm = false;
    defer self.reorg_arm = prev_arm;

    const window = @max(1, self.config.batch_size);
    const rows_cap = @max(1, opts.window_rows);
    var replayed: u64 = 0;
    var windows: u64 = 0;
    var from = span[0];
    while (from <= span[1]) {
        const to = @min(from + window - 1, span[1]);
        try dropV2ResolverLogs(self.database, from, to);
        // A dense window is replayed in block-aligned slices of at most rows_cap
        // logs, the way the live sync shrinks its chunks; a block is never split.
        var slice_from = from;
        while (slice_from <= to) {
            const slice = try replaySlice(self, sets, slice_from, to, rows_cap);
            replayed += slice.hits;
            slice_from = slice.next;
        }
        windows += 1;
        if (windows % 200 == 0 or to == span[1]) {
            std.log.info("V1 contamination repair: replayed through block {d}, {d} logs", .{ to, replayed });
        }
        from = to + 1;
    }
    return replayed;
}

fn dropV2ResolverLogs(db: *Database, from: u64, to: u64) !void {
    var q = try Query.init(db, "DELETE FROM raw_logs WHERE protocol = 'v1' AND block_number >= ? AND block_number <= ? AND source = 'resolver' AND address IN (SELECT address FROM repair_v2_resolvers)");
    defer q.deinit();
    try q.bindInt64(@intCast(from));
    try q.bindInt64(@intCast(to));
    try q.exec();
}

/// Replays the stored logs of whole blocks from `from` on, up to `cap` of them
/// (or one block's worth, if a single block holds more), and returns the block
/// to continue from.
fn replaySlice(self: *Indexer, sets: *const MatchSets, from: u64, to: u64, cap: usize) !struct { hits: u64, next: u64 } {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    defer self.clearBlockTimestampCache();
    const a = arena.allocator();
    var rows = try raw_logs.loadRangeLimit(self.database, a, .v1, from, to, .resolver, cap + 1);
    var next = to + 1;
    if (rows.len > cap) {
        const cut_block = rows[cap].log.block_number;
        if (cut_block == rows[0].log.block_number) {
            rows = try raw_logs.loadRangeExcept(self.database, a, .v1, cut_block, cut_block, .resolver);
            next = cut_block + 1;
        } else {
            var end = cap;
            while (rows[end - 1].log.block_number == cut_block) end -= 1;
            rows = rows[0..end];
            next = cut_block;
        }
    }
    return .{ .hits = try dispatchMatching(self, sets, a, rows), .next = next };
}

fn dispatchMatching(self: *Indexer, sets: *const MatchSets, a: std.mem.Allocator, rows: []const raw_logs.Row) !u64 {
    var lists: [std.meta.fields(raw_logs.Source).len]std.ArrayList(rpc.Log) = @splat(.empty);
    var hits: u64 = 0;
    for (rows) |row| {
        if (!sets.matches(row)) continue;
        try lists[@intFromEnum(row.source)].append(a, row.log);
        self.block_timestamp_cache.put(row.log.block_number, row.block_timestamp) catch {};
        hits += 1;
    }
    if (hits == 0) return 0;

    self.write_buffer.active = true;
    _ = try indexing.dispatchV1Groups(self, .v1, .{
        .controller = lists[@intFromEnum(raw_logs.Source.controller)].items,
        .base_registrar = lists[@intFromEnum(raw_logs.Source.base_registrar)].items,
        .registry = lists[@intFromEnum(raw_logs.Source.registry)].items,
        .name_wrapper = lists[@intFromEnum(raw_logs.Source.name_wrapper)].items,
        .reverse_registrar = &.{},
    });
    self.write_buffer.active = false;
    try self.write_buffer.flush(self.database);
    return hits;
}

fn isDone(db: *Database) !bool {
    var q = try Query.init(db, "SELECT completed FROM backfill_status WHERE task = '" ++ TASK ++ "'");
    defer q.deinit();
    return (try q.step()) and q.getInt64(0) == 1;
}

fn markDone(db: *Database, records: u64) !void {
    const sql = try db.upsertExprSql(db.allocator, "backfill_status", &.{ "task", "completed", "completed_at", "records_processed" }, &.{ "'" ++ TASK ++ "'", "1", "?", "?" }, .replace);
    defer db.allocator.free(sql);
    var q = try Query.init(db, sql);
    defer q.deinit();
    try q.bindInt64(zsys.timestamp());
    try q.bindInt64(@intCast(records));
    try q.exec();
}

fn count(db: *Database, comptime sql: []const u8) !u64 {
    var q = try Query.init(db, sql);
    defer q.deinit();
    if (!try q.step()) return 0;
    return @intCast(q.getInt64(0));
}
