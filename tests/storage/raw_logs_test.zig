//! Tests for the raw log cache (src/storage/raw_logs.zig), the source a V1
//! `--backfill` rebuilds from. Runs against SQLite by default and against
//! PostgreSQL with TEST_BACKEND=postgres (the `test-storage-pg` lane): the blob
//! columns take a different bind and decode path on each driver, and a log that
//! does not come back byte for byte is a replay that silently diverges from live.

const std = @import("std");
const testing = std.testing;
const helpers = @import("helpers");
const lib = @import("lib");
const raw_logs = lib.storage.raw_logs;
const Log = lib.rpc.client.Log;
const Hash = lib.types.hash.Hash;
const Address = lib.types.address.Address;

const TIMESTAMP: i64 = 1_700_000_000;

fn log(address: Address, topics: []Hash, data: []u8, block: u64, log_index: u32) Log {
    return .{
        .address = address,
        .topics = topics,
        .data = data,
        .block_number = block,
        .transaction_hash = Hash{ .bytes = [_]u8{@truncate(block)} ** 32 },
        .transaction_index = 7,
        .log_index = log_index,
        .removed = false,
        .block_timestamp = @intCast(TIMESTAMP),
        .block_hash = null,
    };
}

fn row(l: Log, source: raw_logs.Source) raw_logs.Row {
    return .{ .log = l, .block_timestamp = TIMESTAMP, .source = source };
}

test "a stored log loads back byte for byte, including empty topics and data" {
    const allocator = testing.allocator;
    const database = try helpers.createTestDatabase(allocator);
    defer helpers.destroyTestDatabase(allocator, database);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const address = try Address.fromHex("0x1111111111111111111111111111111111111111");
    var topics = [_]Hash{ Hash{ .bytes = [_]u8{0x11} ** 32 }, Hash.zero, Hash{ .bytes = [_]u8{0xff} ** 32 } };
    var data = [_]u8{ 0x00, 0x5c, 0x78, 0x27, 0x7f, 0xff, 0x00 };
    var no_topics = [_]Hash{};
    var no_data = [_]u8{};
    try raw_logs.insertBatch(database, .v1, &.{
        row(log(address, &topics, &data, 100, 4), .registry),
        row(log(address, &no_topics, &no_data, 100, 9), .resolver),
    });

    const rows = try raw_logs.loadRange(database, a, .v1, 100, 100);
    try testing.expectEqual(@as(usize, 2), rows.len);

    const full = rows[0];
    try testing.expectEqual(@as(u64, 100), full.log.block_number);
    try testing.expectEqual(@as(u32, 4), full.log.log_index);
    try testing.expectEqual(@as(u64, 7), full.log.transaction_index);
    try testing.expect(full.log.address.eql(address));
    try testing.expect(full.log.transaction_hash.eql(Hash{ .bytes = [_]u8{100} ** 32 }));
    try testing.expectEqual(@as(usize, 3), full.log.topics.len);
    for (topics, full.log.topics) |want, got| try testing.expect(want.eql(got));
    try testing.expectEqualSlices(u8, &data, full.log.data);
    try testing.expectEqual(TIMESTAMP, full.block_timestamp);
    try testing.expectEqual(@as(?u64, @intCast(TIMESTAMP)), full.log.block_timestamp);
    try testing.expectEqual(raw_logs.Source.registry, full.source);

    const empty = rows[1];
    try testing.expectEqual(@as(u32, 9), empty.log.log_index);
    try testing.expectEqual(@as(usize, 0), empty.log.topics.len);
    try testing.expectEqual(@as(usize, 0), empty.log.data.len);
    try testing.expectEqual(raw_logs.Source.resolver, empty.source);
}

test "a log stored twice is kept once, with its first source" {
    const allocator = testing.allocator;
    const database = try helpers.createTestDatabase(allocator);
    defer helpers.destroyTestDatabase(allocator, database);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const address = try Address.fromHex("0x2222222222222222222222222222222222222222");
    var topics = [_]Hash{Hash{ .bytes = [_]u8{0x22} ** 32 }};
    var data = [_]u8{ 1, 2, 3 };
    const first = log(address, &topics, &data, 200, 1);
    try raw_logs.insertBatch(database, .v1, &.{row(first, .resolver)});
    try raw_logs.insertBatch(database, .v1, &.{ row(first, .registry), row(first, .registry) });

    try testing.expectEqual(@as(u64, 1), try raw_logs.count(database, .v1));
    const rows = try raw_logs.loadRange(database, a, .v1, 200, 200);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(raw_logs.Source.resolver, rows[0].source);
}

test "count, blockSpan and loadRange are scoped to the protocol and the block window" {
    const allocator = testing.allocator;
    const database = try helpers.createTestDatabase(allocator);
    defer helpers.destroyTestDatabase(allocator, database);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(u64, 0), try raw_logs.count(database, .v1));
    try testing.expectEqual(@as(?[2]u64, null), try raw_logs.blockSpan(database, .v1));
    try testing.expectEqual(@as(usize, 0), (try raw_logs.loadRange(database, a, .v1, 0, 1_000_000)).len);

    const address = try Address.fromHex("0x3333333333333333333333333333333333333333");
    var topics = [_]Hash{Hash{ .bytes = [_]u8{0x33} ** 32 }};
    var data = [_]u8{9};
    try raw_logs.insertBatch(database, .v1, &.{
        row(log(address, &topics, &data, 300, 5), .controller),
        row(log(address, &topics, &data, 300, 2), .base_registrar),
        row(log(address, &topics, &data, 150, 8), .name_wrapper),
        row(log(address, &topics, &data, 900, 0), .reverse_registrar),
    });
    try raw_logs.insertBatch(database, .v2, &.{row(log(address, &topics, &data, 50, 0), .registry)});

    try testing.expectEqual(@as(u64, 4), try raw_logs.count(database, .v1));
    try testing.expectEqual(@as(u64, 1), try raw_logs.count(database, .v2));
    try testing.expectEqual([2]u64{ 150, 900 }, (try raw_logs.blockSpan(database, .v1)).?);
    try testing.expectEqual([2]u64{ 50, 50 }, (try raw_logs.blockSpan(database, .v2)).?);

    const window = try raw_logs.loadRange(database, a, .v1, 150, 300);
    try testing.expectEqual(@as(usize, 3), window.len);
    try testing.expectEqual(@as(u64, 150), window[0].log.block_number);
    try testing.expectEqual(@as(u64, 300), window[1].log.block_number);
    try testing.expectEqual(@as(u32, 2), window[1].log.log_index);
    try testing.expectEqual(@as(u32, 5), window[2].log.log_index);
    try testing.expectEqual(raw_logs.Source.name_wrapper, window[0].source);
    try testing.expectEqual(raw_logs.Source.base_registrar, window[1].source);
    try testing.expectEqual(raw_logs.Source.controller, window[2].source);
}

test "a batch larger than one statement lands whole and in order" {
    const allocator = testing.allocator;
    const database = try helpers.createTestDatabase(allocator);
    defer helpers.destroyTestDatabase(allocator, database);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const address = try Address.fromHex("0x4444444444444444444444444444444444444444");
    const n: usize = 450;
    const rows = try a.alloc(raw_logs.Row, n);
    for (rows, 0..) |*r, i| {
        const topics = try a.alloc(Hash, 2);
        topics[0] = Hash{ .bytes = [_]u8{0x44} ** 32 };
        topics[1] = Hash{ .bytes = [_]u8{@truncate(i)} ** 32 };
        const data = try a.alloc(u8, i % 70);
        for (data, 0..) |*b, j| b.* = @truncate(i + j);
        r.* = row(log(address, topics, data, 1_000 + i / 3, @intCast(i % 3)), .registry);
    }
    try raw_logs.insertBatch(database, .v1, rows);

    try testing.expectEqual(@as(u64, n), try raw_logs.count(database, .v1));
    const back = try raw_logs.loadRange(database, a, .v1, 1_000, 1_000 + n / 3);
    try testing.expectEqual(n, back.len);
    for (back, 0..) |got, i| {
        try testing.expectEqual(@as(u64, 1_000 + i / 3), got.log.block_number);
        try testing.expectEqual(@as(u32, @intCast(i % 3)), got.log.log_index);
        try testing.expect(got.log.topics[1].eql(Hash{ .bytes = [_]u8{@truncate(i)} ** 32 }));
        try testing.expectEqual(i % 70, got.log.data.len);
        for (got.log.data, 0..) |b, j| try testing.expectEqual(@as(u8, @truncate(i + j)), b);
    }
}
