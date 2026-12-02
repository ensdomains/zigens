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
            try q.bindTextStatic(try joinTopics(scratch, r.log.topics));
            try q.bindTextStatic(try bytesToHex(scratch, r.log.data));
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
    var q = try Query.init(db,
        \\SELECT block_number, log_index, tx_hash, tx_index, block_timestamp, address, topics, data, source
        \\FROM raw_logs
        \\WHERE protocol = ? AND block_number >= ? AND block_number <= ?
        \\ORDER BY block_number, log_index
    );
    defer q.deinit();
    try q.bindTextStatic(protocol.toString());
    try q.bindInt64(@intCast(from));
    try q.bindInt64(@intCast(to));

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
                .topics = try splitTopics(allocator, q.getTextSlice(6) orelse ""),
                .data = try hexToBytes(allocator, q.getTextSlice(7) orelse return error.CorruptRawLog),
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

fn joinTopics(allocator: std.mem.Allocator, topics: []const Hash) ![]u8 {
    if (topics.len == 0) return allocator.alloc(u8, 0);
    const out = try allocator.alloc(u8, topics.len * 67 - 1);
    for (topics, 0..) |t, i| {
        const at = i * 67;
        _ = t.toHexBuf(out[at..][0..66]);
        if (i + 1 < topics.len) out[at + 66] = ',';
    }
    return out;
}

fn splitTopics(allocator: std.mem.Allocator, text: []const u8) ![]Hash {
    if (text.len == 0) return allocator.alloc(Hash, 0);
    var out: std.ArrayList(Hash) = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |hex| try out.append(allocator, try Hash.fromHex(hex));
    return out.toOwnedSlice(allocator);
}

fn bytesToHex(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try allocator.alloc(u8, 2 + bytes.len * 2);
    out[0] = '0';
    out[1] = 'x';
    for (bytes, 0..) |b, i| {
        out[2 + i * 2] = digits[b >> 4];
        out[3 + i * 2] = digits[b & 0x0f];
    }
    return out;
}

fn hexToBytes(allocator: std.mem.Allocator, hex: []const u8) ![]u8 {
    const digits = if (std.mem.startsWith(u8, hex, "0x")) hex[2..] else hex;
    if (digits.len % 2 != 0) return error.CorruptRawLog;
    const out = try allocator.alloc(u8, digits.len / 2);
    _ = std.fmt.hexToBytes(out, digits) catch return error.CorruptRawLog;
    return out;
}

test "topics and data round-trip through their text encoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const topics = [_]Hash{ Hash{ .bytes = [_]u8{0xAB} ** 32 }, Hash.zero };
    const back = try splitTopics(a, try joinTopics(a, &topics));
    try std.testing.expectEqual(@as(usize, 2), back.len);
    try std.testing.expect(back[0].eql(topics[0]) and back[1].eql(topics[1]));
    try std.testing.expectEqual(@as(usize, 0), (try splitTopics(a, try joinTopics(a, &.{}))).len);
    const data = [_]u8{ 0x00, 0x7f, 0xff };
    try std.testing.expectEqualSlices(u8, &data, try hexToBytes(a, try bytesToHex(a, &data)));
}
