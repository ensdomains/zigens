//! The `raw_logs` table: every log a V1 handler was given, as fetched. It is the
//! source `--backfill` rebuilds the V1 projections from, by feeding the logs back
//! through the live dispatch (indexer/v1/raw_replay.zig), so a handler or decoder
//! fix never needs the chain re-fetched.

const std = @import("std");
const db_module = @import("database.zig");
const Database = db_module.Database;
const Query = db_module.Query;
const models = @import("../types/models.zig");
const Address = @import("../types/address.zig").Address;
const Hash = @import("../types/hash.zig").Hash;
const rpc = @import("../rpc/client.zig");

/// The dispatch group a log arrived in. Replay dispatches each group the way the
/// live chunk loop does, so it never has to re-derive a group from an address.
pub const Source = enum {
    controller,
    base_registrar,
    registry,
    name_wrapper,
    reverse_registrar,
    resolver,

    pub fn fromString(s: []const u8) ?Source {
        return std.meta.stringToEnum(Source, s);
    }
};

pub const Row = struct {
    log: rpc.Log,
    block_timestamp: i64,
    source: Source,
};

const COLS = [_][]const u8{ "protocol", "block_number", "log_index", "tx_hash", "tx_index", "block_timestamp", "address", "topics", "data", "source" };
const BATCH_ROWS: usize = 200;

/// Conflict-ignoring multi-row insert. A log already stored (a chunk re-run after a
/// controller discovery, or a resolver sweep overlapping the batch pass) is kept.
pub fn insertBatch(db: *Database, protocol: models.Protocol, rows: []const Row) !void {
    var start: usize = 0;
    while (start < rows.len) {
        const n = @min(BATCH_ROWS, rows.len - start);
        const chunk = rows[start .. start + n];
        const sql = try db.upsertMultiSql(db.allocator, "raw_logs", &COLS, n, .ignore);
        defer db.allocator.free(sql);
        var arena = std.heap.ArenaAllocator.init(db.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var q = try Query.initCached(db, sql);
        defer q.deinit();
        for (chunk) |r| {
            try q.bindTextStatic(protocol.toString());
            try q.bindInt64(@intCast(r.log.block_number));
            try q.bindInt64(@intCast(r.log.log_index));
            try q.bindTextStatic(r.log.transaction_hash.toHexBuf(try scratch.create([66]u8)));
            try q.bindInt64(@intCast(r.log.transaction_index));
            try q.bindInt64(r.block_timestamp);
            try q.bindTextStatic(r.log.address.toHexBuf(try scratch.create([42]u8)));
            try q.bindBlob(try joinTopics(scratch, r.log.topics));
            try q.bindBlob(r.log.data);
            try q.bindTextStatic(@tagName(r.source));
        }
        try q.exec();
        start += n;
    }
}

pub fn count(db: *Database, protocol: models.Protocol) !u64 {
    var q = try Query.init(db, "SELECT COUNT(*) FROM raw_logs WHERE protocol = ?");
    defer q.deinit();
    try q.bindTextStatic(protocol.toString());
    if (!try q.step()) return 0;
    return @intCast(q.getInt64(0));
}

/// Lowest and highest stored block, or null when nothing is stored.
pub fn blockSpan(db: *Database, protocol: models.Protocol) !?[2]u64 {
    var q = try Query.init(db, "SELECT MIN(block_number), MAX(block_number) FROM raw_logs WHERE protocol = ?");
    defer q.deinit();
    try q.bindTextStatic(protocol.toString());
    if (!try q.step()) return null;
    if (q.isNull(0)) return null;
    return .{ @intCast(q.getInt64(0)), @intCast(q.getInt64(1)) };
}

/// Stored logs in [from, to], in chain order. Every slice is allocated from
/// `allocator` (an arena per replay window, in practice).
pub fn loadRange(db: *Database, allocator: std.mem.Allocator, protocol: models.Protocol, from: u64, to: u64) ![]Row {
    return loadRangeExcept(db, allocator, protocol, from, to, null);
}

/// `loadRange` without the logs of one source.
pub fn loadRangeExcept(db: *Database, allocator: std.mem.Allocator, protocol: models.Protocol, from: u64, to: u64, skip: ?Source) ![]Row {
    return loadRangeLimit(db, allocator, protocol, from, to, skip, null);
}

/// `loadRangeExcept` stopping after the first `limit` logs in chain order.
pub fn loadRangeLimit(db: *Database, allocator: std.mem.Allocator, protocol: models.Protocol, from: u64, to: u64, skip: ?Source, limit: ?usize) ![]Row {
    const select =
        \\SELECT block_number, log_index, tx_hash, tx_index, block_timestamp, address, topics, data, source
        \\FROM raw_logs
        \\WHERE protocol = ? AND block_number >= ? AND block_number <= ?
    ;
    const order = "\nORDER BY block_number, log_index";
    const filtered = select ++ " AND source <> ?" ++ order;
    const sql = if (skip == null)
        (if (limit == null) select ++ order else select ++ order ++ " LIMIT ?")
    else
        (if (limit == null) filtered else filtered ++ " LIMIT ?");
    var q = try Query.init(db, sql);
    defer q.deinit();
    try q.bindTextStatic(protocol.toString());
    try q.bindInt64(@intCast(from));
    try q.bindInt64(@intCast(to));
    if (skip) |s| try q.bindTextStatic(@tagName(s));
    if (limit) |n| try q.bindInt64(@intCast(n));

    var rows: std.ArrayList(Row) = .empty;
    while (try q.step()) {
        const block_timestamp = q.getInt64(4);
        try rows.append(allocator, .{
            .log = .{
                .block_number = @intCast(q.getInt64(0)),
                .log_index = @intCast(q.getInt64(1)),
                .transaction_hash = try Hash.fromHex(q.getTextSlice(2) orelse return error.CorruptRawLog),
                .transaction_index = @intCast(q.getInt64(3)),
                .address = try Address.fromHex(q.getTextSlice(5) orelse return error.CorruptRawLog),
                .topics = try splitTopics(allocator, q.getBlobSlice(6) orelse return error.CorruptRawLog),
                .data = try allocator.dupe(u8, q.getBlobSlice(7) orelse return error.CorruptRawLog),
                .removed = false,
                .block_timestamp = @intCast(block_timestamp),
                .block_hash = null,
            },
            .block_timestamp = block_timestamp,
            .source = Source.fromString(q.getTextSlice(8) orelse "") orelse return error.CorruptRawLog,
        });
    }
    return rows.toOwnedSlice(allocator);
}

/// The topics back to back, 32 bytes each; a log has at most four.
fn joinTopics(allocator: std.mem.Allocator, topics: []const Hash) ![]u8 {
    const out = try allocator.alloc(u8, topics.len * 32);
    for (topics, 0..) |t, i| @memcpy(out[i * 32 ..][0..32], &t.bytes);
    return out;
}

fn splitTopics(allocator: std.mem.Allocator, bytes: []const u8) ![]Hash {
    if (bytes.len % 32 != 0) return error.CorruptRawLog;
    const out = try allocator.alloc(Hash, bytes.len / 32);
    for (out, 0..) |*t, i| t.* = .{ .bytes = bytes[i * 32 ..][0..32].* };
    return out;
}

test "topics round-trip through their packed encoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const topics = [_]Hash{ Hash{ .bytes = [_]u8{0xAB} ** 32 }, Hash.zero };
    const joined = try joinTopics(a, &topics);
    try std.testing.expectEqual(@as(usize, 64), joined.len);
    const back = try splitTopics(a, joined);
    try std.testing.expectEqual(@as(usize, 2), back.len);
    try std.testing.expect(back[0].eql(topics[0]) and back[1].eql(topics[1]));
    try std.testing.expectEqual(@as(usize, 0), (try splitTopics(a, try joinTopics(a, &.{}))).len);
    try std.testing.expectError(error.CorruptRawLog, splitTopics(a, joined[0..33]));
}

test "a stored log comes back byte for byte, including an empty data payload" {
    var database = try Database.init(std.testing.allocator, ":memory:");
    defer database.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var topics = [_]Hash{ Hash{ .bytes = [_]u8{0x11} ** 32 }, Hash{ .bytes = [_]u8{0x22} ** 32 } };
    var data = [_]u8{ 0x00, 0x7f, 0xff, 0x00 };
    const base: rpc.Log = .{
        .address = try Address.fromHex("0x1111111111111111111111111111111111111111"),
        .topics = &topics,
        .data = &data,
        .block_number = 100,
        .transaction_hash = Hash{ .bytes = [_]u8{0x33} ** 32 },
        .transaction_index = 7,
        .log_index = 1,
        .removed = false,
        .block_timestamp = 1_700_000_000,
        .block_hash = null,
    };
    var empty = base;
    empty.log_index = 2;
    empty.data = &.{};
    try insertBatch(&database, .v1, &.{
        .{ .log = base, .block_timestamp = 1_700_000_000, .source = .registry },
        .{ .log = empty, .block_timestamp = 1_700_000_000, .source = .resolver },
    });

    const rows = try loadRange(&database, a, .v1, 100, 100);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualSlices(u8, &data, rows[0].log.data);
    try std.testing.expectEqual(@as(usize, 2), rows[0].log.topics.len);
    try std.testing.expect(rows[0].log.topics[1].eql(topics[1]));
    try std.testing.expect(rows[0].log.address.eql(base.address) and rows[0].log.transaction_hash.eql(base.transaction_hash));
    try std.testing.expectEqual(@as(u64, 7), rows[0].log.transaction_index);
    try std.testing.expectEqual(Source.resolver, rows[1].source);
    try std.testing.expectEqual(@as(usize, 0), rows[1].log.data.len);
}
