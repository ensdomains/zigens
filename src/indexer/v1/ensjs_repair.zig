const std = @import("std");
const storage = @import("../../storage/database.zig");
const Database = storage.Database;
const Query = storage.Query;
const raw = @import("../../storage/raw_logs.zig");
const Hash = @import("../../types/hash.zig").Hash;
const Address = @import("../../types/address.zig").Address;
const names = @import("../../utils/v1_names.zig");
const signatures = @import("../abi.zig").EventSignatures;
const json = @import("../../utils/json.zig");

const Counts = struct {
    logs: usize = 0,
    links: usize = 0,
    addresses: usize = 0,
    keys: usize = 0,
    texts: usize = 0,
};

pub fn run(db: *Database, root: Hash, registrar: Address, first: u64, last: u64, apply: bool) !Counts {
    if (last < first or last - first >= 10_000) return error.InvalidRepairRange;
    const head = try db.getSyncState(.v1) orelse return error.NoV1Checkpoint;
    if (last > head) return error.BeyondV1Checkpoint;
    var counts: Counts = .{};
    try db.beginTransaction();
    errdefer db.rollbackTransaction();
    var start = first;
    while (start <= last) {
        var arena = std.heap.ArenaAllocator.init(db.allocator);
        defer arena.deinit();
        const end = @min(start + 63, last);
        const rows = try raw.loadRange(db, arena.allocator(), .v1, start, end);
        counts.logs += rows.len;
        for (rows) |row| {
            const log = row.log;
            const topics = log.topics;
            if (topics.len < 2) continue;
            const sig = topics[0];
            if (row.source == .base_registrar and log.address.eql(registrar)) {
                const label = if (topics.len == 4 and sig.eql(signatures.erc721_transfer_hash))
                    topics[3]
                else if (topics.len == 2 and sig.eql(signatures.base_registrar_name_renewed_hash))
                    topics[1]
                else
                    continue;
                var q = try Query.initCached(db,
                    \\UPDATE events SET namehash = ? WHERE protocol = 'v1' AND tx_hash = ? AND log_index = ?
                    \\AND block_number = ? AND contract_address = ? AND namehash IS NULL
                    \\AND event_type IN ('Transfer', 'NameMigrated', 'NameRenewed')
                );
                defer q.deinit();
                try q.bindHash(names.childFromLabelhash(root, label));
                try bindLog(&q, row);
                try q.exec();
                counts.links += q.changes();
            } else if (row.source == .resolver and !topics[1].isZero()) {
                if (sig.eql(signatures.legacy_addr_changed_hash) and topics.len == 2 and log.data.len == 32) {
                    if (!std.mem.allEqual(u8, log.data[0..12], 0)) continue;
                    const address = Address{ .bytes = log.data[12..32].* };
                    const a = arena.allocator();
                    const payload = try std.fmt.allocPrint(a, "{{\"namehash\":\"{s}\",\"address\":\"{s}\"}}", .{ try topics[1].toHex(a), try address.toHex(a) });
                    if (try db.insertEventIfNew(.{
                        .protocol = .v1,
                        .event_type = .address_changed,
                        .block_number = log.block_number,
                        .tx_hash = log.transaction_hash,
                        .log_index = log.log_index,
                        .contract_address = log.address,
                        .name = null,
                        .namehash = topics[1],
                        .timestamp = row.block_timestamp,
                        .data = payload,
                    })) counts.addresses += 1;
                } else if (sig.eql(signatures.legacy_text_changed_hash) and topics.len == 3) {
                    try repairText(db, arena.allocator(), row, &counts);
                }
            }
        }
        start = end + 1;
    }
    if (counts.logs == 0) return error.NoCachedV1Logs;
    if (apply) try db.commitTransaction() else db.rollbackTransaction();
    return counts;
}

fn bindLog(q: *Query, row: raw.Row) !void {
    try q.bindHash(row.log.transaction_hash);
    try q.bindInt64(row.log.log_index);
    try q.bindInt64(@intCast(row.log.block_number));
    try q.bindAddress(row.log.address);
}

fn repairText(db: *Database, a: std.mem.Allocator, row: raw.Row, counts: *Counts) !void {
    const log = row.log;
    const node = log.topics[1];
    const key_hash = log.topics[2];
    const old = try std.fmt.allocPrint(a, "hashed:0x{s}", .{try key_hash.toHex(a)});
    const key = blk: {
        var q = try Query.initCached(db,
            \\SELECT data FROM events WHERE protocol = 'v1' AND tx_hash = ? AND log_index = ?
            \\AND block_number = ? AND contract_address = ? AND namehash = ? AND event_type = 'TextChanged'
        );
        defer q.deinit();
        try bindLog(&q, row);
        try q.bindHash(node);
        if (!try q.step()) return;
        const data = try std.json.parseFromSliceLeaky(std.json.Value, a, q.getTextSlice(0) orelse return, .{ .allocate = .alloc_always });
        if (data != .object) return;
        const stored = data.object.get("key") orelse return;
        const value = data.object.get("value") orelse return;
        if (stored != .string or !std.mem.eql(u8, stored.string, old) or value != .string) return;
        if (!names.computeLabelHash(value.string).eql(key_hash)) return;
        break :blk value.string;
    };

    // Only the exact old write may move, and never replace a newer plaintext record.
    var record = try Query.initCached(db,
        \\UPDATE resolver_texts SET key = ?, value = '' WHERE protocol = 'v1' AND resolver = ?
        \\AND namehash = ? AND key = ? AND value = ? AND block_number = ? AND transaction_hash = ?
        \\AND NOT EXISTS (SELECT 1 FROM resolver_texts t WHERE t.protocol = 'v1'
        \\AND t.resolver = ? AND t.namehash = ? AND t.key = ?)
    );
    defer record.deinit();
    try record.bindText(key);
    try record.bindAddress(log.address);
    try record.bindHash(node);
    try record.bindText(old);
    try record.bindText(key);
    try record.bindInt64(@intCast(log.block_number));
    try record.bindHash(log.transaction_hash);
    try record.bindAddress(log.address);
    try record.bindHash(node);
    try record.bindText(key);
    try record.exec();
    counts.keys += record.changes();

    const payload = try std.fmt.allocPrint(a, "{{\"namehash\":\"{s}\",\"resolver\":\"{s}\",\"key\":\"{s}\",\"value\":null}}", .{
        try node.toHex(a), try log.address.toHex(a), try json.escapeString(a, key),
    });
    var update = try Query.initCached(db,
        \\UPDATE events SET data = ? WHERE protocol = 'v1' AND tx_hash = ? AND log_index = ?
        \\AND block_number = ? AND contract_address = ? AND namehash = ? AND event_type = 'TextChanged'
    );
    defer update.deinit();
    try update.bindText(payload);
    try bindLog(&update, row);
    try update.bindHash(node);
    try update.exec();
    counts.texts += update.changes();
}

test "ENSjs repair is bounded, rollback-safe, protocol-scoped and idempotent" {
    const t = std.testing;
    var db = try Database.init(t.allocator, ":memory:");
    defer db.deinit();
    try db.setSyncState(.v1, 200);
    const contract = try Address.fromHex("0x1111111111111111111111111111111111111111");
    const root = try @import("../../types/hash.zig").namehash(t.allocator, "eth");
    const label = names.computeLabelHash("ens");
    const node = names.childFromLabelhash(root, label);
    const tx = Hash{ .bytes = @splat(1) };
    const key_hash = names.computeLabelHash("avatar");
    var buf: [66]u8 = undefined;
    const old = try std.fmt.allocPrint(t.allocator, "hashed:0x{s}", .{key_hash.toHexBuf(&buf)});
    defer t.allocator.free(old);
    const data = try std.fmt.allocPrint(t.allocator, "{{\"key\":\"{s}\",\"value\":\"avatar\"}}", .{old});
    defer t.allocator.free(data);
    var text = [_]Hash{ signatures.legacy_text_changed_hash, node, key_hash };
    var renew = [_]Hash{ signatures.base_registrar_name_renewed_hash, label };
    var addr = [_]Hash{ signatures.legacy_addr_changed_hash, node };
    var payload: [32]u8 = @splat(0);
    var row = raw.Row{
        .source = .resolver,
        .block_timestamp = 123,
        .log = .{ .address = contract, .topics = &text, .data = &payload, .block_number = 100, .transaction_hash = tx, .transaction_index = 0, .log_index = 1, .removed = false, .block_timestamp = 123, .block_hash = null },
    };
    try raw.insertBatch(&db, .v1, &.{row});
    row.source = .base_registrar;
    row.log.topics = &renew;
    row.log.log_index = 2;
    try raw.insertBatch(&db, .v1, &.{row});
    row.source = .resolver;
    row.log.topics = &addr;
    row.log.log_index = 3;
    try raw.insertBatch(&db, .v1, &.{row});
    for ([_]@import("../../types/models.zig").Protocol{ .v1, .v2 }) |protocol| {
        try db.storeResolverText(node, contract, old, "avatar", protocol, 100, tx, 123);
        try db.insertEvent(.{ .protocol = protocol, .event_type = .text_changed, .block_number = 100, .tx_hash = tx, .log_index = 1, .contract_address = contract, .name = null, .namehash = node, .timestamp = 123, .data = data });
        try db.insertEvent(.{ .protocol = protocol, .event_type = .name_renewed, .block_number = 100, .tx_hash = tx, .log_index = 2, .contract_address = contract, .name = null, .namehash = null, .timestamp = 123, .data = "{}" });
    }
    try t.expectError(error.NoCachedV1Logs, run(&db, root, contract, 101, 105, true));
    try t.expectError(error.BeyondV1Checkpoint, run(&db, root, contract, 100, 201, true));
    const expected = Counts{ .logs = 3, .links = 1, .addresses = 1, .keys = 1, .texts = 1 };
    try t.expectEqualDeep(expected, try run(&db, root, contract, 36, 100, false));
    try t.expectEqualDeep(expected, try run(&db, root, contract, 100, 100, true));
    try t.expectEqualDeep(Counts{ .logs = 3 }, try run(&db, root, contract, 100, 100, true));
    try t.expectEqual(@as(?u64, 200), try db.getSyncState(.v1));
    var q = try Query.init(&db, "SELECT protocol, key, value FROM resolver_texts ORDER BY protocol");
    defer q.deinit();
    try t.expect(try q.step());
    try t.expectEqualStrings("avatar", q.getTextSlice(1).?);
    try t.expectEqualStrings("", q.getTextSlice(2).?);
    try t.expect(try q.step());
    try t.expectEqualStrings(old, q.getTextSlice(1).?);
    try t.expectEqualStrings("avatar", q.getTextSlice(2).?);
}
