const std = @import("std");

// The indexer's inline tests (abi_eth) and the pure helpers it relies on (DNS wire
// decode, token-id/canonical-id math, calldata decoding, V1 name helpers) are NOT
// reached by the lib.zig-rooted `test` step — so they never ran in CI. Pull them in
// here so `zig build test-indexer` executes them, plus the new coverage below.
// Rooted under src/ so the relative imports stay inside the module path (Zig 0.15
// forbids @import escaping the module root, which a tests/ location would do).
comptime {
    _ = @import("indexer/abi_eth.zig");
    _ = @import("utils/dns.zig");
    _ = @import("utils/calldata_decoder.zig");
    _ = @import("utils/v1_names.zig");
    _ = @import("types/token_id.zig");
    _ = @import("indexer/replay.zig");
    _ = @import("indexer/v2/handlers_resolver_records.zig");
    _ = @import("indexer/discovery_backfill.zig");
    _ = @import("indexer/placeholders.zig");
    _ = @import("indexer/write_buffer.zig");
    _ = @import("indexer/cdp_intake.zig");
    _ = @import("storage/raw_logs.zig");
    _ = @import("indexer/sync_watchdog.zig");
    _ = @import("server/status.zig");
}

const dns = @import("utils/dns.zig");
const token_id = @import("types/token_id.zig");
const models_mod = @import("types/models.zig");

fn expectDns(a: std.mem.Allocator, wire: []const u8, want: []const u8) !void {
    const got = (try dns.decodeDNSNameToString(a, wire)) orelse return error.TestUnexpectedResult;
    defer a.free(got);
    try std.testing.expectEqualStrings(want, got);
}

// Pins the semantics the V2 resolver handlers rely on after the duplicate
// decoder was folded into utils/dns.zig: identical dotted-name output on valid
// input, `null` for THE ROOT NAME and nothing else, and a propagated
// `error.InvalidDNSEncoding` for a malformed encoding.
//
// This test previously asserted that malformed input and the root name BOTH
// produced null. That is what let handleNamedResourceKind discard three real
// root-name records as undecodable, so the two outcomes are now pinned apart.
test "decodeDNSNameToString: dotted name; null means root; malformed errors" {
    const a = std.testing.allocator;
    try expectDns(a, "\x03eth\x00", "eth");
    try expectDns(a, "\x05alice\x03eth\x00", "alice.eth");
    try expectDns(a, "\x03sub\x05alice\x03eth\x00", "sub.alice.eth");
    // A missing root terminator still decodes (the loop ends at data.len).
    try expectDns(a, "\x03eth", "eth");
    // Bytes after the root terminator are ignored, not an error.
    try expectDns(a, "\x03eth\x00junk", "eth");
    // Zero labels is the root name — reported as null, and NOT as a failure.
    try std.testing.expectEqual(@as(?[]const u8, null), try dns.decodeDNSNameToString(a, "\x00"));
    try std.testing.expectEqual(@as(?[]const u8, null), try dns.decodeDNSNameToString(a, ""));
    // A label length that runs past the payload is malformed. It must surface as
    // an error so utils.isMalformedEventError can skip that one event with its
    // coordinates, instead of masquerading as the root name.
    try std.testing.expectError(error.InvalidDNSEncoding, dns.decodeDNSNameToString(a, "\x05ab"));
}

test "getCanonicalId: clears the low 32 version bits (EAC/token-id stability)" {
    // A versioned token id and its canonical id differ only in the low 32 bits.
    const high: u256 = 0xABCDEF; // the canonical (high) bits
    const versioned = (high << 32) | 0x12345678; // a version in the low 32 bits
    try std.testing.expectEqual(high << 32, token_id.getCanonicalId(versioned));
    // Already-canonical (low 32 bits zero) is unchanged; zero stays zero (resolver EAC).
    try std.testing.expectEqual(high << 32, token_id.getCanonicalId(high << 32));
    try std.testing.expectEqual(@as(u256, 0), token_id.getCanonicalId(0));
}

test "Approved event signature matches the deployed PublicResolver topic" {
    // Externally verified topic0 (keccak of the canonical signature); guards
    // the signature string in abi.zig against drift.
    const abi = @import("indexer/abi.zig");
    var expect_bytes: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expect_bytes, "f0ddb3b04746704017f9aa8bd728fcc2c1d11675041205350018915f5e4750a0");
    try std.testing.expectEqualSlices(u8, &expect_bytes, &abi.EventSignatures.approved_hash.bytes);
}

test "controllerNotFetched: a controller swapped in mid-chunk triggers a refetch, one added and removed does not" {
    const indexing = @import("indexer/v1/indexing.zig");
    const Address = @import("types/address.zig").Address;
    const migration = try Address.fromHex("0x6109dd117aa5486605fc85e040ab00163a75c662");
    const controller_2020 = try Address.fromHex("0x283af0b28c62c092c9727f1ee09c02ca627eb7f5");
    const proxy = try Address.fromHex("0xcf60916b6cb4753f58533808fa610fcbd4098ec0");
    const wrapper = try Address.fromHex("0xd4416b13d2b3a9abae7acd5d6c2bbdbe25686401");

    // The mainnet handover: one controller out, another in, same count.
    const fetched = [_]Address{ proxy, migration };
    const after_swap = [_]Address{ proxy, controller_2020 };
    try std.testing.expect(indexing.controllerNotFetched(&fetched, &after_swap).?.eql(controller_2020));

    // Nothing changed, or a controller was only removed: the fetch already covered everything.
    try std.testing.expect(indexing.controllerNotFetched(&fetched, &fetched) == null);
    const after_removal = [_]Address{proxy};
    try std.testing.expect(indexing.controllerNotFetched(&fetched, &after_removal) == null);

    // The ETH renewer adds and removes the NameWrapper within one renewal. It is
    // not active afterwards, so no refetch; left active, it would be.
    const renewer_fetched = [_]Address{proxy};
    try std.testing.expect(indexing.controllerNotFetched(&renewer_fetched, &after_removal) == null);
    const wrapper_still_active = [_]Address{ proxy, wrapper };
    try std.testing.expect(indexing.controllerNotFetched(&renewer_fetched, &wrapper_still_active).?.eql(wrapper));
}

test "basenames flow: controller preimage + registrar registration land under base.eth" {
    // Mini-flow through the REAL handlers with NETWORK=base: the controller event
    // supplies the label preimage, then the registrar event materializes
    // <label>.base.eth with the base.eth parent node — proving the root
    // parameterization end-to-end. The same registrar path on eth networks
    // asserts the fixed parent node (was namehash("<empty>.eth") via
    // computeEthNamehash("")).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = @import("config.zig").Config.fromEnv(allocator) catch return;
    cfg.status_port = null;
    cfg.webhooks_enabled = false;
    cfg.network = .base;
    defer cfg.deinit();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const db_mod = @import("storage/database.zig");
    var database = try db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    const indexer_mod = @import("indexer/indexer.zig");
    var idx = try indexer_mod.Indexer.init(allocator, io, cfg, &database, null);
    defer idx.deinit();

    const hash_mod = @import("types/hash.zig");
    const Hash = hash_mod.Hash;
    const Address = @import("types/address.zig").Address;
    const abi = @import("indexer/abi.zig");
    const v1_names = @import("utils/v1_names.zig");

    // Cross-implementation check: the incremental child namehash equals the full
    // namehash parser's answer, and the Indexer cached the base.eth root node.
    const base_root = try hash_mod.namehash(allocator, "base.eth");
    const expected_nh = try hash_mod.namehash(allocator, "jesse.base.eth");
    const child = v1_names.computeChildNamehash(base_root, "jesse");
    try std.testing.expectEqualSlices(u8, &expected_nh.bytes, &child.bytes);
    try std.testing.expectEqualSlices(u8, &base_root.bytes, &idx.root_node.bytes);

    const owner = try Address.fromHex("0x1111111111111111111111111111111111111111");
    var owner_topic = Hash.zero;
    @memcpy(owner_topic.bytes[12..32], &owner.bytes);
    const label_hash = v1_names.computeLabelHash("jesse");

    // (1) Basenames controller NameRegistered (4-arg): data = (string, uint256).
    // ABI layout: [offset=0x40][expires][len=5]["jesse" padded to 32].
    var reg_data = [_]u8{0} ** 128;
    reg_data[31] = 0x40;
    std.mem.writeInt(u256, reg_data[32..64], 2_000_000_000, .big);
    reg_data[95] = 5;
    @memcpy(reg_data[96..101], "jesse");
    var reg_topics = [_]Hash{ abi.EventSignatures.basenames_controller_name_registered_hash, label_hash, owner_topic };
    try idx.handleBasenamesControllerNameRegistered(.v1, .{
        .address = try Address.fromHex("0x4ccb0bb02fcaba27e82a56646e81d8c5bc4119a5"),
        .topics = reg_topics[0..],
        .data = reg_data[0..],
        .block_number = 100,
        .transaction_hash = Hash.zero,
        .transaction_index = 0,
        .log_index = 0,
        .removed = false,
        .block_timestamp = 1_700_000_000,
        .block_hash = null,
    });

    // (2) Registrar NameRegisteredWithRecord — the CANONICAL Basenames registration
    // event (registerWithRecord flow): topics (sig, tokenId=labelhash, owner),
    // data = (uint256 expires, address resolver, uint64 ttl). The label is cached
    // from step 1, so this takes the label-known path and applies the resolver.
    const resolver_addr = try Address.fromHex("0xcccccccccccccccccccccccccccccccccccccccc");
    var wr_data = [_]u8{0} ** 96;
    std.mem.writeInt(u256, wr_data[0..32], 2_000_000_000, .big);
    @memcpy(wr_data[44..64], &resolver_addr.bytes);
    var wr_topics = [_]Hash{ abi.EventSignatures.basenames_registrar_name_registered_with_record_hash, label_hash, owner_topic };
    try idx.handleBasenamesRegistrarNameRegisteredWithRecord(.v1, .{
        .address = try Address.fromHex("0x03c4738ee98ae44591e1a4a4f3cab6641d95dd9a"),
        .topics = wr_topics[0..],
        .data = wr_data[0..],
        .block_number = 101,
        .transaction_hash = Hash.zero,
        .transaction_index = 0,
        .log_index = 1,
        .removed = false,
        .block_timestamp = 1_700_000_000,
        .block_hash = null,
    });

    const row_opt = try database.getNameByNamehashAndProtocol(expected_nh, .v1);
    try std.testing.expect(row_opt != null);
    var row = row_opt.?;
    defer row.deinit(database.allocator);
    try std.testing.expectEqualStrings("jesse.base.eth", row.name.?);
    try std.testing.expectEqualStrings("base.eth", row.parent_name.?);
    try std.testing.expectEqualSlices(u8, &base_root.bytes, &row.parent_namehash.bytes);
    try std.testing.expect(row.resolver.eql(resolver_addr));
}

test "Basenames controller signatures match independently computed topics" {
    // topic0 values computed independently (keccak-256 of the canonical
    // signatures); guards the abi.zig signature strings against drift.
    const abi = @import("indexer/abi.zig");
    const cases = .{
        .{ abi.EventSignatures.basenames_controller_name_registered_hash, "0667086d08417333ce63f40d5bc2ef6fd330e25aaaf317b7c489541f8fe600fa" },
        .{ abi.EventSignatures.basenames_controller_name_renewed_hash, "93bc1a84707231b1d9552157299797c64a1a8c5bc79f05153716630c9c4936fc" },
        .{ abi.EventSignatures.basenames_registrar_name_registered_with_record_hash, "fd724d251af149ea2929b9061ddab2bb31e2d87778cc0acfa1d68add62e222e8" },
    };
    inline for (cases) |case| {
        var expect_bytes: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expect_bytes, case[1]);
        const got: [32]u8 = case[0].bytes;
        try std.testing.expectEqualSlices(u8, &expect_bytes, &got);
    }
}

test "Named*Resource signatures match the contracts-v2 PermissionedResolver topics" {
    const abi = @import("indexer/abi.zig");
    const cases = .{
        .{ abi.EventSignatures.named_resource_hash, "737038e72be1d204e2c7336c20bff2169d9dffe11face28c5969af4ecce04f67" },
        .{ abi.EventSignatures.named_text_resource_hash, "ab228e072dd20e63d6891264ea8f6a2459e6852ab494b707970f978ba630859c" },
        .{ abi.EventSignatures.named_data_resource_hash, "db7aa4f21d01358b79d5574f3f3f6805f4f97606c53cb70598063387352206ac" },
        .{ abi.EventSignatures.named_addr_resource_hash, "2fe6caf984256b1a1844b92f52cf88703e829b07ce397a6c7fcf1f779db7a185" },
    };
    inline for (cases) |case| {
        var expect_bytes: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expect_bytes, case[1]);
        const got: [32]u8 = case[0].bytes;
        try std.testing.expectEqualSlices(u8, &expect_bytes, &got);
    }
}

fn dispatchV2(idx: *@import("indexer/indexer.zig").Indexer, table: anytype, log: @import("rpc/client.zig").Log) !void {
    for (table) |cfg| {
        if (cfg.event_hash.eql(log.topics[0])) return cfg.handler(idx, .v2, log);
    }
    return error.EventNotInTable;
}

fn syntheticLog(address: @import("types/address.zig").Address, topics: []@import("types/hash.zig").Hash, data: []u8, block_number: u64, block_timestamp: u64) @import("rpc/client.zig").Log {
    var tx_hash = @import("types/hash.zig").Hash.zero;
    std.mem.writeInt(u64, tx_hash.bytes[24..32], block_number, .big);
    return .{
        .address = address,
        .topics = topics,
        .data = data,
        .block_number = block_number,
        .transaction_hash = tx_hash,
        .transaction_index = 0,
        .log_index = 0,
        .removed = false,
        .block_timestamp = block_timestamp,
        .block_hash = null,
    };
}

test "ETH registry fetch set covers every PermissionedRegistry event of the deployed ETHRegistry" {
    const abi = @import("indexer/abi.zig");
    const Indexer = @import("indexer/indexer.zig").Indexer;
    const datastore = [_]@import("types/hash.zig").Hash{ abi.EventSignatures.subregistry_updated_hash, abi.EventSignatures.resolver_updated_hash };
    for (Indexer.SUBREGISTRY_ENS_EVENTS) |sub| {
        var covered = false;
        for (Indexer.ETH_REGISTRY_EVENTS) |eth| covered = covered or eth.event_hash.eql(sub.event_hash);
        for (datastore) |h| covered = covered or h.eql(sub.event_hash);
        if (!covered) std.debug.print("ETH registry does not fetch {s}\n", .{sub.name});
        try std.testing.expect(covered);
    }

    const cases = .{
        .{ abi.EventSignatures.label_reserved_hash, "734822851860327a80c624af1471efac6bb0ac641852fc6c7bfeeee3202ae6a8" },
        .{ abi.EventSignatures.label_unregistered_hash, "5293e83951c7b759c1ef192ceed240dc2caa652e29ddbd95cafe1d88e5a9cea8" },
        .{ abi.EventSignatures.expiry_updated_hash, "3260962d42d8f7ae0af25cbfdb2983c214a859cfa2ac6df8ea29b534c267d429" },
        .{ abi.EventSignatures.parent_updated_hash, "e49f02c945e0ee4a8d961a371289bd054aa21d9ca1b73250ffd4880eb708cff4" },
        .{ abi.EventSignatures.registry_created_hash, "ce2f8c55f0f6fbc489417a09291281b739419d412c063df417ab075e6f052687" },
    };
    inline for (cases) |case| {
        var expect_bytes: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expect_bytes, case[1]);
        const got: [32]u8 = case[0].bytes;
        try std.testing.expectEqualSlices(u8, &expect_bytes, &got);
    }
}

test "LabelReserved from the main ETH registry creates an owner-less <label>.eth name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = @import("config.zig").Config.fromEnv(allocator) catch return;
    cfg.status_port = null;
    cfg.webhooks_enabled = false;
    defer cfg.deinit();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    const db_mod = @import("storage/database.zig");
    var database = try db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    const Indexer = @import("indexer/indexer.zig").Indexer;
    var idx = try Indexer.init(allocator, threaded.io(), cfg, &database, null);
    defer idx.deinit();

    const hash_mod = @import("types/hash.zig");
    const Hash = hash_mod.Hash;
    const Address = @import("types/address.zig").Address;
    const abi = @import("indexer/abi.zig");
    const v1_names = @import("utils/v1_names.zig");

    const eth_registry = idx.getEthRegistry(.v2);
    if (eth_registry.isZero()) return;

    const label_hash = v1_names.computeLabelHash("reserved");
    const reserved_token_id = std.mem.readInt(u256, &label_hash.bytes, .big) & ~@as(u256, 0xffffffff);
    var token_topic = Hash.zero;
    std.mem.writeInt(u256, &token_topic.bytes, reserved_token_id, .big);
    const sender = try Address.fromHex("0xbe68ff9afc7d5a1864ffef5c82de0a1c13e6b529");
    var sender_topic = Hash.zero;
    @memcpy(sender_topic.bytes[12..32], &sender.bytes);

    var data = [_]u8{0} ** 128;
    data[31] = 0x40;
    std.mem.writeInt(u256, data[32..64], 1_900_000_000, .big);
    data[95] = 8;
    @memcpy(data[96..104], "reserved");
    var topics = [_]Hash{ abi.EventSignatures.label_reserved_hash, token_topic, label_hash, sender_topic };
    try dispatchV2(&idx, Indexer.ETH_REGISTRY_EVENTS, syntheticLog(eth_registry, topics[0..], data[0..], 200, 1_700_000_200));

    const nh = try hash_mod.namehash(allocator, "reserved.eth");
    var row = (try database.getNameByNamehashAndProtocol(nh, .v2)).?;
    defer row.deinit(database.allocator);
    try std.testing.expectEqualStrings("reserved.eth", row.name.?);
    try std.testing.expect(row.registry.eql(eth_registry));
    try std.testing.expect(row.owner.isZero());
    try std.testing.expectEqual(@as(u64, 1_900_000_000), row.expiry);
}

test "seeded registries take RegistryCreated (root) or their first SubregistryUpdated (eth), live and on replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = @import("config.zig").Config.fromEnv(allocator) catch return;
    cfg.status_port = null;
    cfg.webhooks_enabled = false;
    defer cfg.deinit();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    const db_mod = @import("storage/database.zig");
    var database = try db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    const Indexer = @import("indexer/indexer.zig").Indexer;
    var idx = try Indexer.init(allocator, threaded.io(), cfg, &database, null);
    defer idx.deinit();

    const hash_mod = @import("types/hash.zig");
    const Hash = hash_mod.Hash;
    const Address = @import("types/address.zig").Address;
    const abi = @import("indexer/abi.zig");

    const eth_registry = idx.getEthRegistry(.v2);
    const root_registry = cfg.v2_contracts.root_registry;
    if (eth_registry.isZero() or root_registry.isZero()) return;

    try idx.seedV2Registries();
    const sub = try Address.fromHex("0x9999999999999999999999999999999999999999");
    try database.insertRegistry(.{
        .address = sub,
        .protocol = .v2,
        .name = "sub.eth",
        .namehash = try hash_mod.namehash(allocator, "sub.eth"),
        .parent_registry = eth_registry,
        .created_block = 700,
        .created_at = 1_700_000_700,
    });

    var no_data = [_]u8{};
    var root_topics = [_]Hash{abi.EventSignatures.registry_created_hash};
    var eth_topics = [_]Hash{abi.EventSignatures.registry_created_hash};
    var sub_topics = [_]Hash{abi.EventSignatures.registry_created_hash};
    try dispatchV2(&idx, Indexer.SUBREGISTRY_ENS_EVENTS, syntheticLog(root_registry, root_topics[0..], no_data[0..], 400, 1_700_000_400));
    try dispatchV2(&idx, Indexer.ETH_REGISTRY_EVENTS, syntheticLog(eth_registry, eth_topics[0..], no_data[0..], 500, 1_700_000_500));
    try dispatchV2(&idx, Indexer.SUBREGISTRY_ENS_EVENTS, syntheticLog(sub, sub_topics[0..], no_data[0..], 650, 1_700_000_650));

    const expectCreation = struct {
        fn run(db: *db_mod.Database, addr: Address, block: u64, ts: i64) !void {
            const reg = (try db.getRegistry(.v2, addr)).?;
            try std.testing.expectEqual(block, reg.created_block);
            try std.testing.expectEqual(ts, reg.created_at);
        }
    }.run;
    try expectCreation(&database, root_registry, 400, 1_700_000_400);
    try expectCreation(&database, eth_registry, cfg.v2_contracts.v2_deployment_block, 0);
    try expectCreation(&database, sub, 700, 1_700_000_700);

    const subregistryUpdated = struct {
        fn topics(label: []const u8, subregistry: Address) [4]Hash {
            const label_hash = @import("utils/v1_names.zig").computeLabelHash(label);
            var token_topic = Hash.zero;
            std.mem.writeInt(u256, &token_topic.bytes, std.mem.readInt(u256, &label_hash.bytes, .big) & ~@as(u256, 0xffffffff), .big);
            var sub_topic = Hash.zero;
            @memcpy(sub_topic.bytes[12..32], &subregistry.bytes);
            return .{ abi.EventSignatures.subregistry_updated_hash, token_topic, sub_topic, Hash.zero };
        }
    }.topics;
    const seedName = struct {
        fn run(ix: *Indexer, a: std.mem.Allocator, name: []const u8, label: []const u8, parent: []const u8, registry: Address) !void {
            const label_hash = @import("utils/v1_names.zig").computeLabelHash(label);
            const canonical = std.mem.readInt(u256, &label_hash.bytes, .big) & ~@as(u256, 0xffffffff);
            try ix.insertName(.{
                .name = name,
                .label = label,
                .label_hash = label_hash,
                .parent_name = parent,
                .parent_namehash = try hash_mod.namehash(a, parent),
                .protocol = .v2,
                .registry = registry,
                .owner = Address.zero,
                .registrant = Address.zero,
                .resolver = Address.zero,
                .token_id = canonical,
                .canonical_id = canonical,
                .token_version = 0,
                .namehash = try hash_mod.namehash(a, name),
                .expiry = 0,
                .registry_locked = false,
                .migrated = false,
                .created_block = 300,
                .created_at = 1_700_000_300,
                .registered_at = 1_700_000_300,
                .updated_block = 300,
                .updated_at = 1_700_000_300,
                .is_wrapped = false,
                .wrapper_fuses = null,
                .wrapper_expiry = null,
                .is_v1_name = false,
                .v1_label_hash = null,
            });
        }
    }.run;
    try seedName(&idx, allocator, "eth", "eth", "", root_registry);
    try seedName(&idx, allocator, "sub.eth", "sub", "eth", eth_registry);

    var link_eth = subregistryUpdated("eth", eth_registry);
    var link_sub = subregistryUpdated("sub", sub);
    try dispatchV2(&idx, Indexer.SUBREGISTRY_ENS_EVENTS, syntheticLog(root_registry, link_eth[0..], no_data[0..], 501, 1_700_000_501));
    try dispatchV2(&idx, Indexer.SUBREGISTRY_ENS_EVENTS, syntheticLog(eth_registry, link_sub[0..], no_data[0..], 800, 1_700_000_800));
    try expectCreation(&database, eth_registry, 501, 1_700_000_501);
    try expectCreation(&database, sub, 700, 1_700_000_700);

    {
        var count_q = try db_mod.Query.init(&database, "SELECT count(*) FROM registries WHERE protocol = 'v2'");
        defer count_q.deinit();
        try std.testing.expect(try count_q.step());
        try std.testing.expectEqual(@as(i64, 3), count_q.getInt64(0));
    }

    try @import("indexer/replay.zig").replayV2RegistriesCore(&idx);
    try expectCreation(&database, root_registry, 400, 1_700_000_400);
    try expectCreation(&database, eth_registry, 501, 1_700_000_501);
}

test "an entry pointing at an ETH registry is indexed as unset, live, on replay and by the startup prune" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = @import("config.zig").Config.fromEnv(allocator) catch return;
    cfg.status_port = null;
    cfg.webhooks_enabled = false;
    defer cfg.deinit();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    const db_mod = @import("storage/database.zig");
    var database = try db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    const Indexer = @import("indexer/indexer.zig").Indexer;
    var idx = try Indexer.init(allocator, threaded.io(), cfg, &database, null);
    defer idx.deinit();

    const hash_mod = @import("types/hash.zig");
    const Hash = hash_mod.Hash;
    const Address = @import("types/address.zig").Address;
    const abi = @import("indexer/abi.zig");
    const v1_names = @import("utils/v1_names.zig");

    const eth_registry = idx.getEthRegistry(.v2);
    const root_registry = cfg.v2_contracts.root_registry;
    const base_registrar = cfg.v2_contracts.base_registrar;
    if (eth_registry.isZero() or root_registry.isZero() or base_registrar.isZero()) return;
    try idx.seedV2Registries();

    const user_registry = try Address.fromHex("0x9999999999999999999999999999999999999999");
    const tokenOf = struct {
        fn run(label: []const u8) u256 {
            const label_hash = v1_names.computeLabelHash(label);
            return std.mem.readInt(u256, &label_hash.bytes, .big) & ~@as(u256, 0xffffffff);
        }
    }.run;
    const pointerTopics = struct {
        fn run(label: []const u8, subregistry: Address) [4]Hash {
            var token_topic = Hash.zero;
            std.mem.writeInt(u256, &token_topic.bytes, tokenOf(label), .big);
            var sub_topic = Hash.zero;
            @memcpy(sub_topic.bytes[12..32], &subregistry.bytes);
            return .{ abi.EventSignatures.subregistry_updated_hash, token_topic, sub_topic, Hash.zero };
        }
    }.run;
    const count = struct {
        fn run(db: *db_mod.Database, sql: []const u8) !i64 {
            var q = try db_mod.Query.init(db, sql);
            defer q.deinit();
            try std.testing.expect(try q.step());
            return q.getInt64(0);
        }
    }.run;

    var no_data = [_]u8{};
    var link_user = pointerTopics("papa", user_registry);
    var to_eth = pointerTopics("kami", eth_registry);
    var to_v1 = pointerTopics("legacy", base_registrar);
    try dispatchV2(&idx, Indexer.SUBREGISTRY_ENS_EVENTS, syntheticLog(eth_registry, link_user[0..], no_data[0..], 600, 1_700_000_600));
    try dispatchV2(&idx, Indexer.SUBREGISTRY_ENS_EVENTS, syntheticLog(user_registry, to_eth[0..], no_data[0..], 700, 1_700_000_700));
    try dispatchV2(&idx, Indexer.SUBREGISTRY_ENS_EVENTS, syntheticLog(user_registry, to_v1[0..], no_data[0..], 701, 1_700_000_701));

    const expectUnset = struct {
        fn run(db: *db_mod.Database, parent: Address, eth: Address, v1: Address) !void {
            try std.testing.expect((try db.getRegistryEntrySubregistry(.v2, parent, tokenOf("kami"))).isZero());
            try std.testing.expect((try db.getRegistryEntrySubregistry(.v2, parent, tokenOf("legacy"))).isZero());
            var hex_eth: [42]u8 = undefined;
            var hex_v1: [42]u8 = undefined;
            const sql = try std.fmt.allocPrint(db.allocator, "SELECT count(*) FROM registries WHERE protocol = 'v2' AND (address = '{s}' OR address = '{s}')", .{ eth.toHexBuf(&hex_eth), v1.toHexBuf(&hex_v1) });
            defer db.allocator.free(sql);
            try std.testing.expectEqual(@as(i64, 1), try count(db, sql));
            try std.testing.expectEqual(@as(i64, 0), try count(db, "SELECT count(*) FROM alias_work WHERE protocol = 'v2' AND done = 0 AND registry <> '0x9999999999999999999999999999999999999999'"));
        }
    }.run;
    try expectUnset(&database, user_registry, eth_registry, base_registrar);
    try std.testing.expectEqual(@as(i64, 2), try count(&database, "SELECT count(*) FROM events WHERE protocol = 'v2' AND event_type = 'SubregistryUpdated' AND contract_address = '0x9999999999999999999999999999999999999999'"));

    try @import("indexer/replay.zig").replayV2RegistriesCore(&idx);
    try expectUnset(&database, user_registry, eth_registry, base_registrar);

    _ = try database.upsertRegistryEntrySubregistry(.v2, user_registry, tokenOf("kami"), eth_registry, 700, 1_700_000_700);
    _ = try database.upsertRegistryEntrySubregistry(.v2, user_registry, tokenOf("legacy"), base_registrar, 701, 1_700_000_701);
    for ([_]Address{ eth_registry, base_registrar }) |target| {
        try database.insertRegistry(.{
            .address = target,
            .protocol = .v2,
            .name = "kami.papa.eth",
            .namehash = try hash_mod.namehash(allocator, "kami.papa.eth"),
            .parent_registry = user_registry,
            .created_block = 700,
            .created_at = 1_700_000_700,
        });
    }
    try database.enqueueAliasWork(.v2, eth_registry, 700);

    try idx.pruneEthRegistrySubregistries();
    try expectUnset(&database, user_registry, eth_registry, base_registrar);
    try std.testing.expect((try database.getRegistryEntrySubregistry(.v2, eth_registry, tokenOf("papa"))).eql(user_registry));
}

test "buffered V2 name inserts are landed by the names barrier before any direct names access" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = @import("config.zig").Config.fromEnv(allocator) catch return;
    cfg.status_port = null;
    cfg.webhooks_enabled = false;
    defer cfg.deinit();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const db_mod = @import("storage/database.zig");
    var database = try db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    const indexer_mod = @import("indexer/indexer.zig");
    var idx = try indexer_mod.Indexer.init(allocator, io, cfg, &database, null);
    defer idx.deinit();

    const models = @import("types/models.zig");
    const Hash = @import("types/hash.zig").Hash;
    const Address = @import("types/address.zig").Address;
    const nh_a = Hash{ .bytes = [_]u8{0xa1} ** 32 };
    const nh_b = Hash{ .bytes = [_]u8{0xb2} ** 32 };
    var owner: Address = .{ .bytes = [_]u8{0} ** 20 };
    owner.bytes[19] = 1;
    const mk = struct {
        fn name(nh: Hash, label: []const u8, full: []const u8, reg: Address, own: Address) models.Name {
            return .{ .name = full, .label = label, .parent_name = "eth", .namehash = nh, .protocol = .v2, .label_hash = Hash.zero, .parent_namehash = Hash.zero, .registry = reg, .owner = own, .registrant = own, .resolver = Address.zero, .token_id = 0, .canonical_id = 0, .token_version = 0, .expiry = 1_000, .registry_locked = false, .migrated = false, .created_block = 10, .created_at = 100, .registered_at = 100, .updated_block = 10, .updated_at = 100, .is_wrapped = false, .wrapper_fuses = null, .wrapper_expiry = null, .is_v1_name = false, .v1_label_hash = null };
        }
    };
    const countNames = struct {
        fn run(db: *db_mod.Database) !i64 {
            var q = try db_mod.Query.init(db, "SELECT COUNT(*) FROM names");
            defer q.deinit();
            _ = try q.step();
            return q.getInt64(0);
        }
    };

    // Buffered window: active buffer, disarmed cursor, barrier armed like the driver does.
    idx.write_buffer.active = true;
    idx.reorg_arm = false;
    database.names_barrier = .{ .ctx = &idx, .flush = indexer_mod.Indexer.namesBarrierFlush };
    defer database.names_barrier = null;

    // Init seeds the TLD rows; measure against that baseline.
    const base = try countNames.run(&database);
    try idx.insertName(mk.name(nh_a, "alpha", "alpha.eth", idx.getEthRegistry(.v2), owner));
    try std.testing.expectEqual(base, try countNames.run(&database));
    try std.testing.expect(idx.write_buffer.hasPendingNames());

    // A direct names write lands the pending row first, then applies.
    try database.updateNameExpiry(nh_a, 2_000);
    try std.testing.expect(!idx.write_buffer.hasPendingNames());
    try std.testing.expectEqual(base + 1, try countNames.run(&database));
    const row = (try database.getNameByNamehash(nh_a)).?;
    var row_mut = row;
    defer row_mut.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 2_000), row_mut.expiry);

    // A buffered insert followed by a direct delete removes the row, never resurrects it.
    try idx.insertName(mk.name(nh_b, "beta", "beta.eth", idx.getEthRegistry(.v2), owner));
    try database.deleteNameByNamehash(nh_b);
    idx.write_buffer.active = false;
    try idx.write_buffer.flush(&database);
    try std.testing.expectEqual(base + 1, try countNames.run(&database));
    try std.testing.expect((try database.getNameByNamehash(nh_b)) == null);
}

// Both of the following pinned nothing before: sabotaging either fix left the
// whole suite green, which is how the defects survived in the first place.

test "Transfer for an unknown tokenId records a repairable placeholder, not a nameless event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = @import("config.zig").Config.fromEnv(allocator) catch return;
    cfg.status_port = null;
    cfg.webhooks_enabled = false;
    defer cfg.deinit();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    const db_mod = @import("storage/database.zig");
    var database = try db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    const Indexer = @import("indexer/indexer.zig").Indexer;
    var idx = try Indexer.init(allocator, threaded.io(), cfg, &database, null);
    defer idx.deinit();

    const hash_mod = @import("types/hash.zig");
    const Hash = hash_mod.Hash;
    const Address = @import("types/address.zig").Address;
    const abi = @import("indexer/abi.zig");
    const v1_names = @import("utils/v1_names.zig");

    // A registry of our own, not cfg.v2_contracts: both handlers key only off
    // `log.address`, and the configured registry is the zero address whenever the
    // deployment env is absent — which silently skipped this test.
    const eth_registry = try Address.fromHex("0x7777777777777777777777777777777777777777");

    // Canonical (low 32 version bits zero) so the repair's canonical-id lookup is exact.
    const tok: u256 = @as(u256, 0x5EED) << 32;
    const to = try Address.fromHex("0x2222222222222222222222222222222222222222");
    var to_topic = Hash.zero;
    @memcpy(to_topic.bytes[12..32], &to.bytes);

    // TransferSingle(operator, from, to, id, value) — arriving BEFORE the name is
    // known (a reorg, a backfill gap, or an orphaned transfer).
    var topics = [_]Hash{ abi.EventSignatures.transfer_single_hash, Hash.zero, Hash.zero, to_topic };
    var data = [_]u8{0} ** 64;
    std.mem.writeInt(u256, data[0..32], tok, .big);
    std.mem.writeInt(u256, data[32..64], 1, .big);
    try Indexer.handleTransfer(&idx, .v2, syntheticLog(eth_registry, topics[0..], data[0..], 300, 1_700_000_300));

    // The event must be addressable by its token id. Written with a null name and
    // null namehash it was unreachable from the name it belongs to and nothing
    // could ever repair it — a permanent hole in that name's history.
    const placeholder = try std.fmt.allocPrint(allocator, "tokenId:{d}", .{tok});
    {
        const evs = try database.getEventsByDomain(placeholder, 10);
        defer {
            for (evs) |*e| e.deinit(database.allocator);
            database.allocator.free(evs);
        }
        try std.testing.expectEqual(@as(usize, 1), evs.len);
        try std.testing.expectEqual(models_mod.EventType.transfer, evs[0].event_type);
    }

    // Once the name is known, the existing placeholder ledger heals the row —
    // which is the whole reason the placeholder name is the right thing to write.
    const nh = try hash_mod.namehash(allocator, "xfer.eth");
    try idx.insertName(.{
        .name = "xfer.eth",
        .label = "xfer",
        .label_hash = v1_names.computeLabelHash("xfer"),
        .parent_name = "eth",
        .parent_namehash = idx.eth_namehash,
        .protocol = .v2,
        .registry = eth_registry,
        .owner = to,
        .registrant = to,
        .resolver = Address.zero,
        .token_id = tok,
        .canonical_id = tok,
        .token_version = 0,
        .namehash = nh,
        .expiry = 1_900_000_000,
        .registry_locked = false,
        .migrated = false,
        .created_block = 299,
        .created_at = 1_700_000_299,
        .registered_at = 1_700_000_299,
        .updated_block = 299,
        .updated_at = 1_700_000_299,
        .is_wrapped = false,
        .wrapper_fuses = null,
        .wrapper_expiry = null,
        .is_v1_name = false,
        .v1_label_hash = null,
    });
    try std.testing.expectEqual(@as(usize, 1), try database.repairPlaceholderEvents(.v2, 0, 1000));
    {
        const evs = try database.getEventsByDomain("xfer.eth", 10);
        defer {
            for (evs) |*e| e.deinit(database.allocator);
            database.allocator.free(evs);
        }
        try std.testing.expectEqual(@as(usize, 1), evs.len);
        try std.testing.expect(evs[0].namehash.?.eql(nh));
    }
}

test "TokenRegenerated re-keys approvals even when the name is not indexed yet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = @import("config.zig").Config.fromEnv(allocator) catch return;
    cfg.status_port = null;
    cfg.webhooks_enabled = false;
    defer cfg.deinit();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    const db_mod = @import("storage/database.zig");
    var database = try db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    const Indexer = @import("indexer/indexer.zig").Indexer;
    var idx = try Indexer.init(allocator, threaded.io(), cfg, &database, null);
    defer idx.deinit();

    const hash_mod = @import("types/hash.zig");
    const Hash = hash_mod.Hash;
    const Address = @import("types/address.zig").Address;
    const abi = @import("indexer/abi.zig");

    // A registry of our own, not cfg.v2_contracts: both handlers key only off
    // `log.address`, and the configured registry is the zero address whenever the
    // deployment env is absent — which silently skipped this test.
    const eth_registry = try Address.fromHex("0x7777777777777777777777777777777777777777");

    const old_token_id: u256 = 900;
    const new_token_id: u256 = 901;
    const owner = try Address.fromHex("0x1111111111111111111111111111111111111111");
    const operator = try Address.fromHex("0x3333333333333333333333333333333333333333");
    try database.insertApproval(.v2, old_token_id, owner, operator, 100, Hash.zero, eth_registry);

    // TokenRegenerated(oldTokenId, newTokenId), both indexed, for a token whose
    // name this indexer has never seen. Approvals are keyed by (token_id,
    // registry) — both of which this log supplies — so the re-key must happen
    // regardless. It used to sit inside the "namehash is known" branch, which
    // left the approval pointing at a token id the chain had already retired,
    // permanently: a later sighting re-keys the name row but never the approval.
    var old_topic = Hash.zero;
    std.mem.writeInt(u256, &old_topic.bytes, old_token_id, .big);
    var new_topic = Hash.zero;
    std.mem.writeInt(u256, &new_topic.bytes, new_token_id, .big);
    var topics = [_]Hash{ abi.EventSignatures.token_regenerated_hash, old_topic, new_topic };
    var empty: [0]u8 = .{};
    try Indexer.handleTokenRegenerated(&idx, .v2, syntheticLog(eth_registry, topics[0..], empty[0..], 400, 1_700_000_400));

    const Query = db_mod.Query;
    var q = try Query.init(&database, "SELECT token_id FROM approvals WHERE registry = ? AND protocol = ?");
    defer q.deinit();
    try q.bindAddress(eth_registry);
    try q.bindTextStatic("v2");
    try std.testing.expect(try q.step());
    try std.testing.expectEqualStrings("901", q.getTextSlice(0).?);
    try std.testing.expect(!try q.step());
}

// NameWrapper.renew (reached through a wrapped ETHRegistrarController) moves the wrapper
// expiry without emitting a NameWrapper event. Numbers are Sepolia's test.eth (renewed
// through the wrapped controller) and furyan.eth (renewed through the legacy controller,
// which calls BaseRegistrar.renew directly and leaves the wrapper lapsed).
const WrapperRenewalFixture = struct {
    const Address = @import("types/address.zig").Address;
    const Hash = @import("types/hash.zig").Hash;
    const Indexer = @import("indexer/indexer.zig").Indexer;
    const db_mod = @import("storage/database.zig");

    const OWNER = "0x179A862703a4adfb29896552DF9e307980D19285";
    const FUSES = "196608"; // PARENT_CANNOT_CONTROL | IS_DOT_ETH
    const STALE_WRAPPER_EXPIRY: i64 = 1_761_294_960;
    const LEASE_EXPIRES: u64 = 2_007_950_758;
    const RENEWED_WRAPPER_EXPIRY: i64 = 2_015_726_758;
    const WRAPPED_CONTROLLER = "0xFED6a969AaA60E4961FCD3EBF1A2e8913ac65B72";
    const LEGACY_CONTROLLER = "0x7e02892cfc2Bfd53a75275451d73cF620e793fc0";

    fn seedWrapped(idx: *Indexer, a: std.mem.Allocator, label: []const u8, wrapper_expiry: i64) !Hash {
        const hash_mod = @import("types/hash.zig");
        const v1_names = @import("utils/v1_names.zig");
        const full = try std.fmt.allocPrint(a, "{s}.eth", .{label});
        const nh = try hash_mod.namehash(a, full);
        const owner = try Address.fromHex(OWNER);
        try idx.insertName(.{
            .name = full,
            .label = label,
            .label_hash = v1_names.computeLabelHash(label),
            .parent_name = "eth",
            .parent_namehash = idx.eth_namehash,
            .protocol = .v1,
            .registry = Address.zero,
            .owner = owner,
            .registrant = owner,
            .resolver = Address.zero,
            .token_id = 0,
            .canonical_id = 0,
            .token_version = 0,
            .namehash = nh,
            .expiry = 1_753_518_960,
            .registry_locked = false,
            .migrated = false,
            .created_block = 100,
            .created_at = 1_690_405_056,
            .registered_at = 1_690_405_056,
            .updated_block = 100,
            .updated_at = 1_690_405_056,
            .is_wrapped = true,
            .wrapper_fuses = FUSES,
            .wrapper_expiry = wrapper_expiry,
            .is_v1_name = true,
            .v1_label_hash = null,
        });
        return nh;
    }

    /// 4-arg controller NameRenewed(string name, bytes32 indexed label, uint256 cost, uint256 expires).
    fn renewedLog(a: std.mem.Allocator, controller: Address, label: []const u8, expires: u64) !@import("rpc/client.zig").Log {
        const abi = @import("indexer/abi.zig");
        const v1_names = @import("utils/v1_names.zig");
        const topics = try a.alloc(Hash, 2);
        topics[0] = abi.EventSignatures.controller_name_renewed_hash;
        topics[1] = v1_names.computeLabelHash(label);
        const data = try a.alloc(u8, 160);
        @memset(data, 0);
        std.mem.writeInt(u256, data[0..32], 0x60, .big);
        std.mem.writeInt(u256, data[32..64], 1, .big);
        std.mem.writeInt(u256, data[64..96], expires, .big);
        std.mem.writeInt(u256, data[96..128], label.len, .big);
        @memcpy(data[128 .. 128 + label.len], label);
        return syntheticLog(controller, topics, data, 11_900_000, 1_780_000_000);
    }

    fn wrapperExpiry(database: *db_mod.Database, nh: Hash) !?i64 {
        var row = (try database.getNameByNamehashAndProtocol(nh, .v1)).?;
        defer row.deinit(database.allocator);
        return row.wrapper_expiry;
    }
};

fn wrapperRenewalIndexer(allocator: std.mem.Allocator, io: std.Io, database: *WrapperRenewalFixture.db_mod.Database) !WrapperRenewalFixture.Indexer {
    var cfg = try @import("config.zig").Config.fromEnv(allocator);
    cfg.status_port = null;
    cfg.webhooks_enabled = false;
    cfg.network = .sepolia;
    cfg.v1_contracts = try @import("contracts.zig").getContractAddresses(.sepolia);
    return WrapperRenewalFixture.Indexer.init(allocator, io, cfg, database, null);
}

test "wrapped-controller renewal moves the wrapper expiry to expires + 90d and keeps the owner" {
    const F = WrapperRenewalFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = try wrapperRenewalIndexer(allocator, threaded.io(), &database);
    defer idx.deinit();

    const nh = try F.seedWrapped(&idx, allocator, "test", F.STALE_WRAPPER_EXPIRY);
    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, try F.renewedLog(allocator, try F.Address.fromHex(F.WRAPPED_CONTROLLER), "test", F.LEASE_EXPIRES));

    // Queued, not applied: the chunk's NameWrapper events have not been dispatched yet.
    try std.testing.expectEqual(@as(?i64, F.STALE_WRAPPER_EXPIRY), try F.wrapperExpiry(&database, nh));
    try idx.applyPendingWrapperRenewals();
    try std.testing.expectEqual(@as(?i64, F.RENEWED_WRAPPER_EXPIRY), try F.wrapperExpiry(&database, nh));
    try std.testing.expectEqual(@as(usize, 0), idx.pending_wrapper_renewals.items.len);

    var row = (try database.getNameByNamehashAndProtocol(nh, .v1)).?;
    defer row.deinit(database.allocator);
    try std.testing.expect(row.owner.eql(try F.Address.fromHex(F.OWNER)));
    try std.testing.expectEqualStrings(F.FUSES, row.wrapper_fuses.?);

    // Recorded so a replay of the events table rebuilds it.
    var q = try F.db_mod.Query.init(&database, "SELECT contract_address, data FROM events WHERE event_type = 'ExpiryUpdated'");
    defer q.deinit();
    try std.testing.expect(try q.step());
    try std.testing.expect((try F.Address.fromHex(q.getTextSlice(0).?)).eql(try F.Address.fromHex(F.WRAPPED_CONTROLLER)));
    try std.testing.expect(std.mem.indexOf(u8, q.getTextSlice(1).?, "\"expiry\":2015726758") != null);
}

test "legacy-controller renewal leaves the wrapper expiry alone" {
    const F = WrapperRenewalFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = try wrapperRenewalIndexer(allocator, threaded.io(), &database);
    defer idx.deinit();

    const lapsed: i64 = 1_765_291_236;
    const nh = try F.seedWrapped(&idx, allocator, "furyan", lapsed);
    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, try F.renewedLog(allocator, try F.Address.fromHex(F.LEGACY_CONTROLLER), "furyan", 1_789_051_236));
    try std.testing.expectEqual(@as(usize, 0), idx.pending_wrapper_renewals.items.len);
    try idx.applyPendingWrapperRenewals();
    try std.testing.expectEqual(@as(?i64, lapsed), try F.wrapperExpiry(&database, nh));
}

// Mainnet block 14,501,860 registered the label "sload\0" (NUL included). The V1
// handlers took the controller's string as-is, so the NUL reached a Postgres text
// bind, which rejected it and aborted the chunk's transaction; the sync retried the
// same chunk for eleven hours. An unusable label is now left unlearned and the
// name keeps its [labelhash] placeholder, as the subgraph does.
test "a controller label with a NUL byte is not learned: the name keeps its [labelhash] placeholder" {
    const F = WrapperRenewalFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = try wrapperRenewalIndexer(allocator, threaded.io(), &database);
    defer idx.deinit();

    const abi = @import("indexer/abi.zig");
    const v1_names = @import("utils/v1_names.zig");
    const handlers_v1 = @import("indexer/v1/handlers.zig");

    const label = "sload\x00";
    const label_hash = v1_names.computeLabelHash(label);
    var label_hash_buf: [66]u8 = undefined;
    const label_hash_hex = label_hash.toHexBuf(&label_hash_buf);
    var placeholder_buf: [66]u8 = undefined;
    const placeholder = handlers_v1.placeholderLabel(&placeholder_buf, label_hash_hex);
    const owner = try F.Address.fromHex(F.OWNER);
    var owner_topic = F.Hash.zero;
    @memcpy(owner_topic.bytes[12..32], &owner.bytes);
    const block: u64 = 14_501_860;
    const ts: u64 = 1_648_800_000;
    const expires: u64 = 1_680_400_905;

    // Legacy controller NameRegistered(string name, bytes32 indexed label, address indexed owner, uint256 cost, uint256 expires).
    const controller_topics = try allocator.alloc(F.Hash, 3);
    controller_topics[0] = abi.EventSignatures.controller_name_registered_hash;
    controller_topics[1] = label_hash;
    controller_topics[2] = owner_topic;
    const controller_data = try allocator.alloc(u8, 160);
    @memset(controller_data, 0);
    std.mem.writeInt(u256, controller_data[0..32], 0x60, .big);
    std.mem.writeInt(u256, controller_data[32..64], 1, .big);
    std.mem.writeInt(u256, controller_data[64..96], expires, .big);
    std.mem.writeInt(u256, controller_data[96..128], label.len, .big);
    @memcpy(controller_data[128 .. 128 + label.len], label);
    var controller_log = syntheticLog(try F.Address.fromHex(F.LEGACY_CONTROLLER), controller_topics, controller_data, block, ts);
    controller_log.log_index = 1;

    // BaseRegistrar NameRegistered(uint256 indexed id, address indexed owner, uint256 expires); the id is the labelhash.
    const registrar_topics = try allocator.alloc(F.Hash, 3);
    registrar_topics[0] = abi.EventSignatures.base_registrar_name_registered_hash;
    registrar_topics[1] = label_hash;
    registrar_topics[2] = owner_topic;
    const registrar_data = try allocator.alloc(u8, 32);
    std.mem.writeInt(u256, registrar_data[0..32], expires, .big);
    const registrar_log = syntheticLog(idx.config.v1_contracts.base_registrar, registrar_topics, registrar_data, block, ts);

    // Chunk dispatch: controller labels are primed, then logs run in chain order (mint first).
    try handlers_v1.primeControllerLabels(&idx, &.{controller_log});
    try F.Indexer.handleV1BaseRegistrarNameRegistered(&idx, .v1, registrar_log);
    try F.Indexer.handleV1ETHControllerNameRegistered(&idx, .v1, controller_log);

    try std.testing.expectEqual(@as(?[]const u8, null), try idx.getCachedV1Label(label_hash_hex));
    try std.testing.expectEqual(@as(?[]const u8, null), try v1_names.tokenIdToLabel(allocator, &database, label_hash_hex));

    const namehash = v1_names.computeChildNamehash(idx.root_node, label);
    var row = (try database.getNameByNamehashAndProtocol(namehash, .v1)).?;
    defer row.deinit(database.allocator);
    try std.testing.expectEqualStrings(placeholder, row.label.?);
    const expected_name = try std.fmt.allocPrint(allocator, "{s}.eth", .{placeholder});
    try std.testing.expectEqualStrings(expected_name, row.name.?);

    var q = try F.db_mod.Query.init(&database, "SELECT COUNT(*) FROM registrations WHERE label = ? AND label_name = ?");
    defer q.deinit();
    try q.bindText(placeholder);
    try q.bindText(placeholder);
    try std.testing.expect(try q.step());
    try std.testing.expectEqual(@as(i64, 1), q.getInt64(0));

    // Neither recorded event carries the raw bytes.
    var ev = try F.db_mod.Query.init(&database, "SELECT COUNT(*) FROM events WHERE name LIKE '[%'");
    defer ev.deinit();
    try std.testing.expect(try ev.step());
    try std.testing.expectEqual(@as(i64, 2), ev.getInt64(0));
}

test "wrapper renewal: an older NameWrapped in the same chunk does not win, an unwrap clears it" {
    const F = WrapperRenewalFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = try wrapperRenewalIndexer(allocator, threaded.io(), &database);
    defer idx.deinit();

    const controller = try F.Address.fromHex(F.WRAPPED_CONTROLLER);
    const nh = try F.seedWrapped(&idx, allocator, "test", F.STALE_WRAPPER_EXPIRY);
    const other = try F.seedWrapped(&idx, allocator, "other", F.STALE_WRAPPER_EXPIRY);

    // Buffered chunk, dispatched in group order: controller logs first, NameWrapper after.
    idx.write_buffer.active = true;
    idx.reorg_arm = false;
    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, try F.renewedLog(allocator, controller, "test", F.LEASE_EXPIRES));
    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, try F.renewedLog(allocator, controller, "other", F.LEASE_EXPIRES));
    try idx.write_buffer.updateNameWrapperState(nh, 196608, @intCast(F.STALE_WRAPPER_EXPIRY));
    try idx.write_buffer.clearNameWrapperState(other);
    try idx.applyPendingWrapperRenewals();
    idx.write_buffer.active = false;
    try idx.write_buffer.flush(&database);

    try std.testing.expectEqual(@as(?i64, F.RENEWED_WRAPPER_EXPIRY), try F.wrapperExpiry(&database, nh));
    try std.testing.expectEqual(@as(?i64, null), try F.wrapperExpiry(&database, other));
}

test "owner filters skip an emancipated name whose wrapper lapsed" {
    const F = WrapperRenewalFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = try wrapperRenewalIndexer(allocator, threaded.io(), &database);
    defer idx.deinit();

    const live = try F.seedWrapped(&idx, allocator, "test", F.RENEWED_WRAPPER_EXPIRY);
    const lapsed = try F.seedWrapped(&idx, allocator, "furyan", 1_765_291_236);
    const owner = try F.Address.fromHex(F.OWNER);

    const owned = try database.getNamesByOwner(owner, null);
    try std.testing.expectEqual(@as(usize, 1), owned.len);
    try std.testing.expect(owned[0].namehash.eql(live));

    const filtered = try database.getFilteredNames(.{ .owner = owner }, 0, 10, .desc, .created_at);
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expect(filtered[0].namehash.eql(live));

    const not_owned = try database.getFilteredNames(.{ .owner_not = owner, .name_ends_with = ".eth" }, 0, 10, .desc, .created_at);
    var found_lapsed = false;
    for (not_owned) |n| {
        try std.testing.expect(!n.namehash.eql(live));
        if (n.namehash.eql(lapsed)) found_lapsed = true;
    }
    try std.testing.expect(found_lapsed);

    const wrapped = try database.getWrappedDomains(.{ .owner = owner }, 0, 10);
    try std.testing.expectEqual(@as(usize, 1), wrapped.len);
    try std.testing.expect(wrapped[0].namehash.eql(live));
}

test "wrapped-controller renewal of an unwrapped name writes nothing and records no event" {
    const F = WrapperRenewalFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = try wrapperRenewalIndexer(allocator, threaded.io(), &database);
    defer idx.deinit();

    const controller = try F.Address.fromHex(F.WRAPPED_CONTROLLER);
    const direct = try F.seedWrapped(&idx, allocator, "plain", F.STALE_WRAPPER_EXPIRY);
    try @import("storage/names.zig").updateNameUnwrapperState(&database, direct);
    const buffered = try F.seedWrapped(&idx, allocator, "gone", F.STALE_WRAPPER_EXPIRY);

    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, try F.renewedLog(allocator, controller, "plain", F.LEASE_EXPIRES));
    try idx.applyPendingWrapperRenewals();

    // Unwrapped in the same buffered chunk, before the renewal is applied.
    idx.write_buffer.active = true;
    idx.reorg_arm = false;
    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, try F.renewedLog(allocator, controller, "gone", F.LEASE_EXPIRES));
    try idx.write_buffer.clearNameWrapperState(buffered);
    try idx.applyPendingWrapperRenewals();
    idx.write_buffer.active = false;
    try idx.write_buffer.flush(&database);

    try std.testing.expectEqual(@as(?i64, null), try F.wrapperExpiry(&database, direct));
    try std.testing.expectEqual(@as(?i64, null), try F.wrapperExpiry(&database, buffered));
    var q = try F.db_mod.Query.init(&database, "SELECT COUNT(*) FROM events WHERE event_type = 'ExpiryUpdated'");
    defer q.deinit();
    try std.testing.expect(try q.step());
    try std.testing.expectEqual(@as(i64, 0), q.getInt64(0));
}

test "near-tip wrapper renewal is undone at its own block, not the last dispatched one" {
    const F = WrapperRenewalFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = try wrapperRenewalIndexer(allocator, threaded.io(), &database);
    defer idx.deinit();

    const nh = try F.seedWrapped(&idx, allocator, "test", F.STALE_WRAPPER_EXPIRY);
    const log = try F.renewedLog(allocator, try F.Address.fromHex(F.WRAPPED_CONTROLLER), "test", F.LEASE_EXPIRES);
    idx.markEventBlock(.v1, log.block_number);
    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, log);
    // A later log of the chunk's NameWrapper group moves the cursor before the drain.
    idx.markEventBlock(.v1, log.block_number + 5);
    try idx.applyPendingWrapperRenewals();
    try std.testing.expectEqual(@as(?i64, F.RENEWED_WRAPPER_EXPIRY), try F.wrapperExpiry(&database, nh));

    try @import("storage/reorg_undo.zig").replayUndo(&database, .v1, log.block_number + 2);
    try std.testing.expectEqual(@as(?i64, F.RENEWED_WRAPPER_EXPIRY), try F.wrapperExpiry(&database, nh));
    try @import("storage/reorg_undo.zig").replayUndo(&database, .v1, log.block_number - 1);
    try std.testing.expectEqual(@as(?i64, F.STALE_WRAPPER_EXPIRY), try F.wrapperExpiry(&database, nh));
}

const SharedDbFixture = struct {
    const db_mod = @import("storage/database.zig");
    const Indexer = @import("indexer/indexer.zig").Indexer;
    const Hash = @import("types/hash.zig").Hash;
    const Address = @import("types/address.zig").Address;
    const hash_mod = @import("types/hash.zig");

    const LOCKED_CONTROLLER = "0x3cea18620883a69ed349b23328a3b6302598e51a";
    const OWNER = "0x1111111111111111111111111111111111111111";

    fn indexer(allocator: std.mem.Allocator, io: std.Io, database: *db_mod.Database) !Indexer {
        var cfg = try @import("config.zig").Config.fromEnv(allocator);
        cfg.status_port = null;
        cfg.webhooks_enabled = false;
        cfg.v1_contracts.locked_migration_controller = try Address.fromHex(LOCKED_CONTROLLER);
        return Indexer.init(allocator, io, cfg, database, null);
    }

    fn name(allocator: std.mem.Allocator, protocol: models_mod.Protocol, label: []const u8, block: u64) !models_mod.Name {
        const full = try std.fmt.allocPrint(allocator, "{s}.eth", .{label});
        return .{
            .name = full,
            .namehash = try hash_mod.namehash(allocator, full),
            .label = try allocator.dupe(u8, label),
            .label_hash = try hash_mod.keccak256(allocator, label),
            .parent_name = try allocator.dupe(u8, "eth"),
            .parent_namehash = try hash_mod.namehash(allocator, "eth"),
            .protocol = protocol,
            .registry = try Address.fromHex("0x0000000000000000000000000000000000000001"),
            .owner = try Address.fromHex(OWNER),
            .registrant = try Address.fromHex(OWNER),
            .resolver = Address.zero,
            .token_id = 0,
            .canonical_id = 0,
            .token_version = 0,
            .expiry = 0,
            .registry_locked = false,
            .migrated = false,
            .created_block = block,
            .created_at = @intCast(1_700_000_000 + block),
            .registered_at = @intCast(1_700_000_000 + block),
            .updated_block = block,
            .updated_at = @intCast(1_700_000_000 + block),
            .is_wrapped = false,
            .wrapper_fuses = null,
            .wrapper_expiry = null,
            .is_v1_name = protocol == .v1,
            .v1_label_hash = null,
        };
    }

    fn event(database: *db_mod.Database, event_type: models_mod.EventType, protocol: models_mod.Protocol, nh: Hash, block: u64, data: []const u8) !void {
        var tx = Hash.zero;
        std.mem.writeInt(u64, tx.bytes[24..32], block, .big);
        try database.insertEvent(.{
            .event_type = event_type,
            .protocol = protocol,
            .block_number = block,
            .tx_hash = tx,
            .log_index = 0,
            .contract_address = Address.zero,
            .name = null,
            .namehash = nh,
            .data = data,
            .timestamp = @intCast(1_700_000_000 + block),
        });
    }
};

test "relinkMigratedV2Names links a V2 migration indexed before its V1 row, carrying locked fuses" {
    const F = SharedDbFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    // V2 indexed the locked migration first: no V1 row existed, so nothing was carried over.
    var v2 = try F.name(allocator, .v2, "early", 900);
    v2.migrated = true;
    try database.insertName(v2);
    const data = try std.fmt.allocPrint(allocator, "{{\"name\":\"early\",\"tokenId\":1,\"canonicalId\":1,\"owner\":\"{s}\",\"expiry\":0,\"sender\":\"{s}\",\"registry\":\"0x0000000000000000000000000000000000000001\"}}", .{ F.OWNER, F.LOCKED_CONTROLLER });
    try F.event(&database, .label_registered, .v2, v2.namehash, 900, data);

    // V1 catches up later and lands the wrapped source row.
    var v1 = try F.name(allocator, .v1, "early", 100);
    v1.is_wrapped = true;
    v1.wrapper_fuses = try allocator.dupe(u8, "65537");
    v1.wrapper_expiry = 4_000_000_000;
    try database.insertName(v1);

    try idx.relinkMigratedV2Names();

    var got = (try database.getNameByNamehashAndProtocol(v2.namehash, .v2)).?;
    defer got.deinit(database.allocator);
    var label_hash_buf: [66]u8 = undefined;
    try std.testing.expectEqualStrings(v1.label_hash.toHexBuf(&label_hash_buf), got.v1_label_hash.?);
    try std.testing.expect(got.is_wrapped);
    try std.testing.expectEqualStrings("65537", got.wrapper_fuses.?);
    try std.testing.expectEqual(@as(?i64, 4_000_000_000), got.wrapper_expiry);

    // Idempotent: a linked row is no longer a candidate.
    try idx.relinkMigratedV2Names();
}

test "relinkMigratedV2Names is not captured into an armed V2 undo-log" {
    const F = SharedDbFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    const reorg_undo = @import("storage/reorg_undo.zig");

    var v2 = try F.name(allocator, .v2, "armed", 900);
    v2.migrated = true;
    try database.insertName(v2);
    const data = try std.fmt.allocPrint(allocator, "{{\"name\":\"armed\",\"tokenId\":1,\"canonicalId\":1,\"owner\":\"{s}\",\"expiry\":0,\"sender\":\"{s}\",\"registry\":\"0x0000000000000000000000000000000000000001\"}}", .{ F.OWNER, F.LOCKED_CONTROLLER });
    try F.event(&database, .label_registered, .v2, v2.namehash, 900, data);
    try database.insertName(try F.name(allocator, .v1, "armed", 100));

    // A V2 indexer sharing the database is near the tip: its cursor row is committed.
    try reorg_undo.setCursor(&database, .v2, 950);
    try reorg_undo.clearActive(&database);

    try idx.relinkMigratedV2Names();

    const undoRows = struct {
        fn count(db: *F.db_mod.Database) !i64 {
            var q = try F.db_mod.Query.init(db, "SELECT COUNT(*) FROM reorg_undo WHERE table_name = 'names'");
            defer q.deinit();
            _ = try q.step();
            return q.getInt64(0);
        }
    }.count;
    try std.testing.expectEqual(@as(i64, 0), try undoRows(&database));
    var got = (try database.getNameByNamehashAndProtocol(v2.namehash, .v2)).?;
    defer got.deinit(database.allocator);
    try std.testing.expect(got.v1_label_hash != null);

    // Suppression ends with the relink's transaction: an ordinary V2 write is captured again.
    try database.updateNameOwner(.v2, v2.namehash, try F.Address.fromHex("0x00000000000000000000000000000000000000c1"));
    try std.testing.expectEqual(@as(i64, 1), try undoRows(&database));
}

test "relinkMigratedV2Names leaves non-migration V2 names alone" {
    const F = SharedDbFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    var v2 = try F.name(allocator, .v2, "fresh", 900);
    v2.migrated = true;
    try database.insertName(v2);
    const data = try std.fmt.allocPrint(allocator, "{{\"name\":\"fresh\",\"tokenId\":1,\"canonicalId\":1,\"owner\":\"{s}\",\"expiry\":0,\"sender\":\"{s}\",\"registry\":\"0x0000000000000000000000000000000000000001\"}}", .{ F.OWNER, F.OWNER });
    try F.event(&database, .label_registered, .v2, v2.namehash, 900, data);
    try database.insertName(try F.name(allocator, .v1, "fresh", 100));

    try idx.relinkMigratedV2Names();

    var got = (try database.getNameByNamehashAndProtocol(v2.namehash, .v2)).?;
    defer got.deinit(database.allocator);
    try std.testing.expect(got.v1_label_hash == null);
}

test "backfillMissingEth2LDNames takes owner and expiry from the stored NameRegistered events" {
    const F = SharedDbFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    const nh = try F.hash_mod.namehash(allocator, "lost.eth");
    var nh_buf: [66]u8 = undefined;
    const nh_hex = nh.toHexBuf(&nh_buf);
    const label_hash = try F.hash_mod.keccak256(allocator, "lost");
    var lh_buf: [66]u8 = undefined;
    {
        var q = try F.db_mod.Query.init(&database, "INSERT INTO v1_labels (token_id, label, namehash, first_seen_block, first_seen_tx, source) VALUES (?, 'lost', ?, 500, '0x00', 'controller')");
        defer q.deinit();
        try q.bindText(label_hash.toHexBuf(&lh_buf));
        try q.bindText(nh_hex);
        try q.exec();
    }
    const new_owner = "0x2222222222222222222222222222222222222222";
    try F.event(&database, .name_registered, .v1, nh, 500, "{\"id\":\"0x01\",\"name\":\"lost\",\"owner\":\"" ++ F.OWNER ++ "\",\"expires\":1000}");
    try F.event(&database, .name_registered, .v1, nh, 800, "{\"id\":\"0x01\",\"name\":\"lost\",\"owner\":\"" ++ new_owner ++ "\",\"expires\":3000000000}");

    // A V2 twin must not stop the V1 row from being recovered.
    try database.insertName(try F.name(allocator, .v2, "lost", 900));

    try idx.backfillMissingEth2LDNames();

    var got = (try database.getNameByNamehashAndProtocol(nh, .v1)).?;
    defer got.deinit(database.allocator);
    try std.testing.expect(got.owner.eql(try F.Address.fromHex(new_owner)));
    try std.testing.expectEqual(@as(u64, 3_000_000_000), got.expiry);
    try std.testing.expectEqual(@as(u64, 500), got.created_block);
}

const LegacyRegistryFixture = struct {
    const db_mod = @import("storage/database.zig");
    const Indexer = @import("indexer/indexer.zig").Indexer;
    const Hash = @import("types/hash.zig").Hash;
    const Address = @import("types/address.zig").Address;
    const hash_mod = @import("types/hash.zig");
    const abi = @import("indexer/abi.zig");

    fn indexer(allocator: std.mem.Allocator, io: std.Io, database: *db_mod.Database) !Indexer {
        var cfg = try @import("config.zig").Config.fromEnv(allocator);
        cfg.status_port = null;
        cfg.webhooks_enabled = false;
        cfg.network = .mainnet;
        cfg.v1_contracts = try @import("contracts.zig").getContractAddresses(.mainnet);
        return Indexer.init(allocator, io, cfg, database, null);
    }

    fn addressWord(allocator: std.mem.Allocator, addr: Address) ![]u8 {
        const data = try allocator.alloc(u8, 32);
        @memset(data, 0);
        @memcpy(data[12..32], &addr.bytes);
        return data;
    }

    fn newOwner(idx: *Indexer, allocator: std.mem.Allocator, registry: Address, parent: Hash, label: []const u8, owner: Address, block: u64) !void {
        const topics = try allocator.dupe(Hash, &.{ abi.EventSignatures.new_owner_hash, parent, try hash_mod.keccak256(allocator, label) });
        try Indexer.handleV1NewOwner(idx, .v1, syntheticLog(registry, topics, try addressWord(allocator, owner), block, 1_600_000_000 + block));
    }

    fn transfer(idx: *Indexer, allocator: std.mem.Allocator, registry: Address, node: Hash, owner: Address, block: u64) !void {
        const topics = try allocator.dupe(Hash, &.{ abi.EventSignatures.registry_transfer_hash, node });
        try Indexer.handleV1RegistryTransfer(idx, .v1, syntheticLog(registry, topics, try addressWord(allocator, owner), block, 1_600_000_000 + block));
    }

    fn row(database: *db_mod.Database, node: Hash) !models_mod.Name {
        return (try database.getNameByNamehashAndProtocol(node, .v1)) orelse error.NameMissing;
    }
};

test "legacy registry: a subname under a legacy .eth name is indexed until the 2020 registry takes it over" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    const legacy = idx.config.v1_contracts.old_ens_registry;
    const current = idx.config.v1_contracts.ens_registry;
    const eth = try F.hash_mod.namehash(allocator, "eth");
    const parent = try F.hash_mod.namehash(allocator, "alice.eth");
    const sub = try F.hash_mod.namehash(allocator, "sub.alice.eth");
    const owners = [_]F.Address{
        try F.Address.fromHex("0x1111111111111111111111111111111111111111"),
        try F.Address.fromHex("0x2222222222222222222222222222222222222222"),
        try F.Address.fromHex("0x3333333333333333333333333333333333333333"),
        try F.Address.fromHex("0x4444444444444444444444444444444444444444"),
    };

    // 2017-2019: the legacy registry is the only registry. The .eth name and its
    // subname both come from it, so the subname is named under its parent.
    try F.newOwner(&idx, allocator, legacy, eth, "alice", owners[0], 4_000_000);
    try F.newOwner(&idx, allocator, legacy, parent, "sub", owners[0], 4_000_001);
    {
        var p = try F.row(&database, parent);
        defer p.deinit(database.allocator);
        try std.testing.expect(p.is_legacy);
        var s = try F.row(&database, sub);
        defer s.deinit(database.allocator);
        try std.testing.expect(s.is_legacy);
        try std.testing.expectEqualStrings(p.name.?, s.parent_name.?);
    }

    // After the 2020 migration the subname was not copied: the legacy registry
    // still serves it, so its events still apply.
    try F.transfer(&idx, allocator, legacy, sub, owners[1], 10_000_000);
    {
        var s = try F.row(&database, sub);
        defer s.deinit(database.allocator);
        try std.testing.expect(s.owner.eql(owners[1]));
    }

    // The owner moves it to the 2020 registry; from then on the legacy registry is ignored.
    try F.newOwner(&idx, allocator, current, parent, "sub", owners[2], 10_000_001);
    try F.transfer(&idx, allocator, legacy, sub, owners[3], 10_000_002);
    {
        var s = try F.row(&database, sub);
        defer s.deinit(database.allocator);
        try std.testing.expect(!s.is_legacy);
        try std.testing.expect(s.owner.eql(owners[2]));
    }
}

test "legacy registry: a 2020 registry NewOwner for a legacy .eth name marks it migrated" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    const eth = try F.hash_mod.namehash(allocator, "eth");
    const node = try F.hash_mod.namehash(allocator, "bob.eth");
    const owner = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const stale = try F.Address.fromHex("0x5555555555555555555555555555555555555555");

    try F.newOwner(&idx, allocator, idx.config.v1_contracts.old_ens_registry, eth, "bob", owner, 4_000_000);
    try F.newOwner(&idx, allocator, idx.config.v1_contracts.ens_registry, eth, "bob", owner, 9_400_000);
    try F.transfer(&idx, allocator, idx.config.v1_contracts.old_ens_registry, node, stale, 9_400_001);

    var r = try F.row(&database, node);
    defer r.deinit(database.allocator);
    try std.testing.expect(!r.is_legacy);
    try std.testing.expect(r.owner.eql(owner));
}

fn v1Snapshot(allocator: std.mem.Allocator, database: *LegacyRegistryFixture.db_mod.Database) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const queries = [_]struct { sql: []const u8, cols: usize }{
        .{ .sql = "SELECT namehash, COALESCE(name,''), COALESCE(label,''), owner, resolver, expiry, is_legacy, is_wrapped, COALESCE(parent_name,''), created_block FROM names WHERE protocol = 'v1' ORDER BY namehash", .cols = 10 },
        .{ .sql = "SELECT event_type, block_number, log_index, contract_address, COALESCE(namehash,''), data FROM events WHERE protocol = 'v1' ORDER BY block_number, log_index", .cols = 6 },
        .{ .sql = "SELECT resolver, namehash, coin_type, address FROM resolver_addresses WHERE protocol = 'v1' ORDER BY resolver, namehash, coin_type", .cols = 4 },
        .{ .sql = "SELECT namehash, registrant, COALESCE(expiry, 0), block_number FROM registrations WHERE protocol = 'v1' ORDER BY block_number", .cols = 4 },
    };
    for (queries) |query| {
        var q = try LegacyRegistryFixture.db_mod.Query.init(database, query.sql);
        defer q.deinit();
        while (try q.step()) {
            for (0..query.cols) |c| {
                if (q.getTextSlice(c)) |t| try out.appendSlice(allocator, t) else try out.print(allocator, "{d}", .{q.getInt64(c)});
                try out.append(allocator, '|');
            }
            try out.append(allocator, '\n');
        }
        try out.appendSlice(allocator, "--\n");
    }
    return out.toOwnedSlice(allocator);
}

test "V1 --backfill rebuilds from raw_logs exactly what live indexing wrote" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    idx.config.raw_log_cache = true;
    const indexing = @import("indexer/v1/indexing.zig");
    const event_fetchers = @import("indexer/event_fetchers.zig");
    const rpc = @import("rpc/client.zig");

    const c = idx.config.v1_contracts;
    const owner = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const resolver = try F.Address.fromHex("0x2222222222222222222222222222222222222222");
    const target = try F.Address.fromHex("0x3333333333333333333333333333333333333333");
    const eth = try F.hash_mod.namehash(allocator, "eth");
    const alice_label = try F.hash_mod.keccak256(allocator, "alice");
    const alice = try F.hash_mod.namehash(allocator, "alice.eth");
    const sub = try F.hash_mod.namehash(allocator, "sub.alice.eth");

    var owner_topic = F.Hash.zero;
    @memcpy(owner_topic.bytes[12..32], &owner.bytes);
    var expires = [_]u8{0} ** 32;
    std.mem.writeInt(u256, &expires, 1_900_000_000, .big);

    const L = struct {
        fn log(a: std.mem.Allocator, address: F.Address, topics: []const F.Hash, data: []const u8, block: u64) !rpc.Log {
            return syntheticLog(address, try a.dupe(F.Hash, topics), try a.dupe(u8, data), block, 1_500_000_000 + block);
        }
    };
    // Two live chunks, the way the chunk loop sees them: the 2017 legacy registry
    // activity, then the 2020 migration re-registering the .eth name.
    var chunk_2017 = [_]rpc.Log{
        try L.log(allocator, c.old_ens_registry, &.{ F.abi.EventSignatures.new_owner_hash, eth, alice_label }, try F.addressWord(allocator, owner), 4_000_000),
        try L.log(allocator, c.old_ens_registry, &.{ F.abi.EventSignatures.new_owner_hash, alice, try F.hash_mod.keccak256(allocator, "sub") }, try F.addressWord(allocator, owner), 4_000_001),
        try L.log(allocator, c.old_ens_registry, &.{ F.abi.EventSignatures.new_resolver_hash, sub }, try F.addressWord(allocator, resolver), 4_000_002),
    };
    var resolver_2017 = [_]rpc.Log{
        try L.log(allocator, resolver, &.{ F.abi.EventSignatures.legacy_addr_changed_hash, sub }, try F.addressWord(allocator, target), 4_000_003),
    };
    var base_2020 = [_]rpc.Log{
        try L.log(allocator, c.base_registrar, &.{ F.abi.EventSignatures.base_registrar_name_registered_hash, alice_label, owner_topic }, &expires, 9_400_000),
    };
    var registry_2020 = [_]rpc.Log{
        try L.log(allocator, c.ens_registry, &.{ F.abi.EventSignatures.new_owner_hash, eth, alice_label }, try F.addressWord(allocator, owner), 9_400_001),
        try L.log(allocator, c.old_ens_registry, &.{ F.abi.EventSignatures.registry_transfer_hash, sub }, try F.addressWord(allocator, target), 9_400_002),
    };

    const Chunk = struct { base: []rpc.Log, registry: []rpc.Log, resolver: []rpc.Log };
    for ([_]Chunk{
        .{ .base = &.{}, .registry = &chunk_2017, .resolver = &resolver_2017 },
        .{ .base = &base_2020, .registry = &registry_2020, .resolver = &.{} },
    }) |chunk| {
        try database.beginTransaction();
        idx.write_buffer.active = true;
        _ = try indexing.dispatchV1Groups(&idx, .v1, .{
            .controller = &.{},
            .base_registrar = chunk.base,
            .registry = chunk.registry,
            .name_wrapper = &.{},
            .reverse_registrar = &.{},
        });
        idx.write_buffer.active = false;
        try idx.write_buffer.flush(&database);
        var processed: usize = 0;
        var skipped: usize = 0;
        var type_ns: [F.Indexer.RESOLVER_EVENTS.len]i128 = @splat(0);
        var type_count: [F.Indexer.RESOLVER_EVENTS.len]usize = @splat(0);
        try event_fetchers.processResolverChunk(&idx, .v1, chunk.resolver, null, &processed, &skipped, &type_ns, &type_count);
        try database.commitTransaction();
    }

    const live = try v1Snapshot(allocator, &database);
    try std.testing.expect(std.mem.indexOf(u8, live, "--\n--\n") == null); // names and events are not empty
    try std.testing.expectEqual(@as(u64, 7), try @import("storage/raw_logs.zig").count(&database, .v1));

    try idx.replayEventsToRebuildNames();
    try std.testing.expectEqualStrings(live, try v1Snapshot(allocator, &database));

    // The subname kept its parent, and as a legacy row it took the legacy Transfer.
    var sub_row = try F.row(&database, sub);
    defer sub_row.deinit(database.allocator);
    try std.testing.expect(sub_row.owner.eql(target));
    try std.testing.expect(sub_row.resolver.eql(resolver));
    var alice_row = try F.row(&database, alice);
    defer alice_row.deinit(database.allocator);
    try std.testing.expectEqualStrings(alice_row.name.?, sub_row.parent_name.?);
    try std.testing.expect(!alice_row.is_legacy);
}

test "V1 contamination repair undoes the V2 phases' writes and leaves V1 data as live indexing wrote it" {
    try checkContaminationRepair(100_000);
}

test "V1 contamination repair replays a window too dense to load at once in block-aligned slices" {
    try checkContaminationRepair(1);
}

fn checkContaminationRepair(window_rows: usize) !void {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    idx.config.raw_log_cache = true;
    idx.config.v2_contracts = try @import("contracts.zig").getContractAddresses(.mainnet);
    const indexing = @import("indexer/v1/indexing.zig");
    const event_fetchers = @import("indexer/event_fetchers.zig");
    const repair = @import("indexer/v1/contamination_repair.zig");
    const rpc = @import("rpc/client.zig");
    const Q = F.db_mod.Query;

    const c = idx.config.v1_contracts;
    const owner = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const v1_resolver = try F.Address.fromHex("0x2222222222222222222222222222222222222222");
    const target = try F.Address.fromHex("0x3333333333333333333333333333333333333333");
    const bob_owner = try F.Address.fromHex("0x4444444444444444444444444444444444444444");
    const v2_resolver = "0x5555555555555555555555555555555555555555";
    const eth = try F.hash_mod.namehash(allocator, "eth");
    const alice_label = try F.hash_mod.keccak256(allocator, "alice");
    const bob_label = try F.hash_mod.keccak256(allocator, "bob");
    const alice = try F.hash_mod.namehash(allocator, "alice.eth");
    const bob = try F.hash_mod.namehash(allocator, "bob.eth");

    var owner_topic = F.Hash.zero;
    @memcpy(owner_topic.bytes[12..32], &owner.bytes);
    var bob_topic = F.Hash.zero;
    @memcpy(bob_topic.bytes[12..32], &bob_owner.bytes);
    var expires = [_]u8{0} ** 32;
    std.mem.writeInt(u256, &expires, 1_900_000_000, .big);

    const L = struct {
        fn log(a: std.mem.Allocator, address: F.Address, topics: []const F.Hash, data: []const u8, block: u64) !rpc.Log {
            return syntheticLog(address, try a.dupe(F.Hash, topics), try a.dupe(u8, data), block, 1_500_000_000 + block);
        }
        fn logAt(a: std.mem.Allocator, address: F.Address, topics: []const F.Hash, data: []const u8, block: u64, log_index: u32) !rpc.Log {
            var l = try log(a, address, topics, data, block);
            l.log_index = log_index;
            return l;
        }
        fn labelReserved(a: std.mem.Allocator, registry: F.Address, label: []const u8, block: u64) !rpc.Log {
            const label_hash = try F.hash_mod.keccak256(a, label);
            var data = [_]u8{0} ** 128;
            std.mem.writeInt(u256, data[0..32], 0x40, .big);
            std.mem.writeInt(u256, data[32..64], 2_000_000_000, .big);
            std.mem.writeInt(u256, data[64..96], label.len, .big);
            @memcpy(data[96..][0..label.len], label);
            return log(a, registry, &.{ F.abi.EventSignatures.label_reserved_hash, label_hash, label_hash, F.Hash.zero }, &data, block);
        }
    };

    var base = [_]rpc.Log{
        try L.log(allocator, c.base_registrar, &.{ F.abi.EventSignatures.base_registrar_name_registered_hash, alice_label, owner_topic }, &expires, 9_400_000),
        try L.log(allocator, c.base_registrar, &.{ F.abi.EventSignatures.base_registrar_name_registered_hash, bob_label, bob_topic }, &expires, 9_400_004),
    };
    var registry = [_]rpc.Log{
        try L.log(allocator, c.ens_registry, &.{ F.abi.EventSignatures.new_owner_hash, eth, alice_label }, try F.addressWord(allocator, owner), 9_400_001),
        try L.logAt(allocator, c.ens_registry, &.{ F.abi.EventSignatures.new_resolver_hash, alice }, try F.addressWord(allocator, v1_resolver), 9_400_001, 1),
        try L.log(allocator, c.ens_registry, &.{ F.abi.EventSignatures.new_owner_hash, eth, bob_label }, try F.addressWord(allocator, bob_owner), 9_400_003),
    };
    var resolver_logs = [_]rpc.Log{
        try L.log(allocator, v1_resolver, &.{ F.abi.EventSignatures.legacy_addr_changed_hash, alice }, try F.addressWord(allocator, target), 9_400_005),
    };
    try database.beginTransaction();
    idx.write_buffer.active = true;
    _ = try indexing.dispatchV1Groups(&idx, .v1, .{ .controller = &.{}, .base_registrar = &base, .registry = &registry, .name_wrapper = &.{}, .reverse_registrar = &.{} });
    idx.write_buffer.active = false;
    try idx.write_buffer.flush(&database);
    var processed: usize = 0;
    var skipped: usize = 0;
    var type_ns: [F.Indexer.RESOLVER_EVENTS.len]i128 = @splat(0);
    var type_count: [F.Indexer.RESOLVER_EVENTS.len]usize = @splat(0);
    try event_fetchers.processResolverChunk(&idx, .v1, &resolver_logs, null, &processed, &skipped, &type_ns, &type_count);
    try database.commitTransaction();
    const clean = try v1Snapshot(allocator, &database);

    // What the V1-only indexer did past v2_deployment_block: the V2 ETHRegistry's
    // reservations upserted onto the V1 row (owner zeroed) and created V2-only
    // rows, and V2 ResolverUpdated registered a resolver whose records it indexed.
    const eth_registry = idx.config.v2_contracts.eth_registry;
    try F.Indexer.handleLabelReserved(&idx, .v1, try L.labelReserved(allocator, eth_registry, "alice", 26_200_000));
    try F.Indexer.handleLabelReserved(&idx, .v1, try L.labelReserved(allocator, eth_registry, "carol", 26_200_001));
    {
        var row = try F.row(&database, alice);
        defer row.deinit(database.allocator);
        try std.testing.expect(row.owner.isZero());
    }
    var eth_registry_buf: [42]u8 = undefined;
    const eth_registry_hex = eth_registry.toHexBuf(&eth_registry_buf);
    var alice_buf: [66]u8 = undefined;
    const alice_hex = alice.toHexBuf(&alice_buf);
    for ([_][]const u8{ v2_resolver, "0x2222222222222222222222222222222222222222" }, 0..) |res, i| {
        var q = try Q.init(&database, "INSERT INTO events (protocol, event_type, block_number, tx_hash, log_index, contract_address, name, namehash, data, timestamp) VALUES ('v1', 'ResolverUpdated', ?, ?, 0, ?, 'alice.eth', ?, ?, 0)");
        defer q.deinit();
        try q.bindInt64(@intCast(26_200_010 + i));
        try q.bindText(try std.fmt.allocPrint(allocator, "0x{x:0>64}", .{26_200_010 + i}));
        try q.bindText(eth_registry_hex);
        try q.bindText(alice_hex);
        try q.bindText(try std.fmt.allocPrint(allocator, "{{\"tokenId\":1,\"resolver\":\"{s}\",\"sender\":\"0x0000000000000000000000000000000000000000\"}}", .{res}));
        try q.exec();
    }
    try database.exec("INSERT INTO known_resolvers (protocol, address, first_seen_block, last_indexed_block) VALUES ('v1', '" ++ v2_resolver ++ "', 26200010, 26200010)");
    try database.exec("INSERT INTO resolver_texts (namehash, resolver, key, value, protocol, block_number, transaction_hash, timestamp) VALUES ('0x00', '" ++ v2_resolver ++ "', 'url', 'x', 'v1', 26200011, '0x00', 0)");
    try database.exec("INSERT INTO known_subregistries (protocol, address, first_seen_block, last_indexed_block) VALUES ('v1', '0x6666666666666666666666666666666666666666', 26200012, 26200012)");
    try @import("storage/raw_logs.zig").insertBatch(&database, .v1, &.{.{
        .log = try L.log(allocator, try F.Address.fromHex(v2_resolver), &.{ F.abi.EventSignatures.legacy_addr_changed_hash, alice }, try F.addressWord(allocator, target), 26_200_013),
        .block_timestamp = 0,
        .source = .resolver,
    }});
    {
        var q = try Q.init(&database, "UPDATE names SET is_reachable = 0, unreachable_since = 1 WHERE protocol = 'v1' AND namehash = ?");
        defer q.deinit();
        var bob_buf: [66]u8 = undefined;
        try q.bindText(bob.toHexBuf(&bob_buf));
        try q.exec();
    }

    const Count = struct {
        fn of(d: *F.db_mod.Database, comptime sql: []const u8) !i64 {
            var q = try Q.init(d, sql);
            defer q.deinit();
            _ = try q.step();
            return q.getInt64(0);
        }
    };

    // A test range replays and measures, then leaves the database as it found it.
    const contaminated = try v1Snapshot(allocator, &database);
    const trial = try repair.runWith(&idx, .{ .window_rows = window_rows, .test_range = .{ 0, std.math.maxInt(u64) } });
    try std.testing.expectEqual(@as(u64, 2), trial.affected);
    try std.testing.expectEqual(@as(u64, 1), trial.without_row);
    try std.testing.expectEqualStrings(contaminated, try v1Snapshot(allocator, &database));
    try std.testing.expectEqual(@as(i64, 1), try Count.of(&database, "SELECT COUNT(*) FROM raw_logs WHERE address = '" ++ v2_resolver ++ "'"));

    const outcome = try repair.runWith(&idx, .{ .window_rows = window_rows });
    try std.testing.expectEqual(@as(u64, 2), outcome.affected);
    try std.testing.expectEqual(@as(u64, 1), outcome.v2_resolvers);
    try std.testing.expectEqual(@as(u64, 1), outcome.without_row);
    try std.testing.expectEqualStrings(clean, try v1Snapshot(allocator, &database));
    try std.testing.expectEqual(@as(i64, 0), try Count.of(&database, "SELECT COUNT(*) FROM resolver_texts WHERE resolver = '" ++ v2_resolver ++ "'"));
    try std.testing.expectEqual(@as(i64, 0), try Count.of(&database, "SELECT COUNT(*) FROM known_resolvers WHERE address = '" ++ v2_resolver ++ "'"));
    try std.testing.expectEqual(@as(i64, 1), try Count.of(&database, "SELECT COUNT(*) FROM known_resolvers WHERE address = '0x2222222222222222222222222222222222222222'"));
    try std.testing.expectEqual(@as(i64, 0), try Count.of(&database, "SELECT COUNT(*) FROM known_subregistries"));
    try std.testing.expectEqual(@as(i64, 0), try Count.of(&database, "SELECT COUNT(*) FROM raw_logs WHERE address = '" ++ v2_resolver ++ "'"));
    try std.testing.expectEqual(@as(i64, 1), try Count.of(&database, "SELECT COUNT(*) FROM raw_logs WHERE source = 'resolver' AND address = '0x2222222222222222222222222222222222222222'"));
    try std.testing.expectEqual(@as(i64, 0), try Count.of(&database, "SELECT COUNT(*) FROM names WHERE is_reachable = 0"));

    try std.testing.expect((try repair.run(&idx)).skipped);
}

test "V1 contamination repair on a clean database only records that it ran" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    idx.config.v2_contracts = try @import("contracts.zig").getContractAddresses(.mainnet);
    const repair = @import("indexer/v1/contamination_repair.zig");

    try F.newOwner(&idx, allocator, idx.config.v1_contracts.ens_registry, try F.hash_mod.namehash(allocator, "eth"), "kept", try F.Address.fromHex("0x1111111111111111111111111111111111111111"), 9_500_000);
    const before = try v1Snapshot(allocator, &database);
    const outcome = try repair.run(&idx);
    try std.testing.expectEqual(@as(u64, 0), outcome.affected);
    try std.testing.expect(!outcome.skipped);
    try std.testing.expectEqualStrings(before, try v1Snapshot(allocator, &database));
    try std.testing.expect((try repair.run(&idx)).skipped);
}

test "V1 --backfill refuses to clear V1 data it cannot rebuild" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    // V1 data indexed with capture off: nothing in raw_logs to rebuild it from.
    idx.config.raw_log_cache = false;
    try F.newOwner(&idx, allocator, idx.config.v1_contracts.old_ens_registry, try F.hash_mod.namehash(allocator, "eth"), "kept", try F.Address.fromHex("0x1111111111111111111111111111111111111111"), 9_500_000);
    try std.testing.expectError(error.RawLogCacheDisabled, idx.replayEventsToRebuildNames());
    idx.config.raw_log_cache = true;
    try std.testing.expectError(error.RawLogCacheEmpty, idx.replayEventsToRebuildNames());
    var kept = try F.row(&database, try F.hash_mod.namehash(allocator, "kept.eth"));
    defer kept.deinit(database.allocator);
}

test "buffered owner and resolver updates touch only their own protocol's row of a migrated name" {
    const F = SharedDbFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    try database.insertName(try F.name(allocator, .v1, "twin", 100));
    try database.insertName(try F.name(allocator, .v2, "twin", 900));
    const nh = try F.hash_mod.namehash(allocator, "twin.eth");

    // Owner/resolver-only updates take the batched flush path.
    const v1_owner = try F.Address.fromHex("0x00000000000000000000000000000000000000a1");
    const v1_resolver = try F.Address.fromHex("0x00000000000000000000000000000000000000a2");
    const v2_owner = try F.Address.fromHex("0x00000000000000000000000000000000000000b1");
    idx.write_buffer.active = true;
    try idx.write_buffer.updateNameOwner(.v1, nh, v1_owner);
    try idx.write_buffer.updateNameResolver(.v1, nh, v1_resolver);
    idx.write_buffer.active = false;
    try idx.write_buffer.flush(&database);

    idx.write_buffer.active = true;
    try idx.write_buffer.updateNameOwner(.v2, nh, v2_owner);
    idx.write_buffer.active = false;
    try idx.write_buffer.flush(&database);

    var v1 = (try database.getNameByNamehashAndProtocol(nh, .v1)).?;
    defer v1.deinit(database.allocator);
    var v2 = (try database.getNameByNamehashAndProtocol(nh, .v2)).?;
    defer v2.deinit(database.allocator);
    try std.testing.expect(v1.owner.eql(v1_owner));
    try std.testing.expect(v1.resolver.eql(v1_resolver));
    try std.testing.expect(v2.owner.eql(v2_owner));
    try std.testing.expect(v2.resolver.isZero());
}

test "bulk sync: a subname created in the same chunk as its parent's registration is named under it" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    const indexing = @import("indexer/v1/indexing.zig");
    const rpc = @import("rpc/client.zig");

    const c = idx.config.v1_contracts;
    const owner = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const eth = try F.hash_mod.namehash(allocator, "eth");
    const carol_label = try F.hash_mod.keccak256(allocator, "carol");
    const carol = try F.hash_mod.namehash(allocator, "carol.eth");
    var owner_topic = F.Hash.zero;
    @memcpy(owner_topic.bytes[12..32], &owner.bytes);
    var expires = [_]u8{0} ** 32;
    std.mem.writeInt(u256, &expires, 1_900_000_000, .big);

    var base = [_]rpc.Log{
        syntheticLog(c.base_registrar, try allocator.dupe(F.Hash, &.{ F.abi.EventSignatures.base_registrar_name_registered_hash, carol_label, owner_topic }), try allocator.dupe(u8, &expires), 12_000_000, 1_600_000_000),
    };
    var registry = [_]rpc.Log{
        syntheticLog(c.ens_registry, try allocator.dupe(F.Hash, &.{ F.abi.EventSignatures.new_owner_hash, eth, carol_label }), try F.addressWord(allocator, owner), 12_000_001, 1_600_000_001),
        syntheticLog(c.ens_registry, try allocator.dupe(F.Hash, &.{ F.abi.EventSignatures.new_owner_hash, carol, try F.hash_mod.keccak256(allocator, "sub") }), try F.addressWord(allocator, owner), 12_000_002, 1_600_000_002),
    };

    try database.beginTransaction();
    idx.write_buffer.active = true;
    _ = try indexing.dispatchV1Groups(&idx, .v1, .{ .controller = &.{}, .base_registrar = &base, .registry = &registry, .name_wrapper = &.{}, .reverse_registrar = &.{} });
    idx.write_buffer.active = false;
    try idx.write_buffer.flush(&database);
    try database.commitTransaction();

    var parent = try F.row(&database, carol);
    defer parent.deinit(database.allocator);
    var sub = try F.row(&database, try F.hash_mod.namehash(allocator, "sub.carol.eth"));
    defer sub.deinit(database.allocator);
    try std.testing.expectEqualStrings(parent.name.?, sub.parent_name.?);
    try std.testing.expect(std.mem.endsWith(u8, sub.name.?, parent.name.?));
}

test "V1 --backfill refuses when V1 events extend past the last stored raw log" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    idx.config.raw_log_cache = true;
    const indexing = @import("indexer/v1/indexing.zig");
    const rpc = @import("rpc/client.zig");

    // Captured through block 4_000_000.
    const eth = try F.hash_mod.namehash(allocator, "eth");
    var captured = [_]rpc.Log{
        syntheticLog(idx.config.v1_contracts.old_ens_registry, try allocator.dupe(F.Hash, &.{ F.abi.EventSignatures.new_owner_hash, eth, try F.hash_mod.keccak256(allocator, "early") }), try F.addressWord(allocator, try F.Address.fromHex("0x1111111111111111111111111111111111111111")), 4_000_000, 1_500_000_000),
    };
    try database.beginTransaction();
    _ = try indexing.dispatchV1Groups(&idx, .v1, .{ .controller = &.{}, .base_registrar = &.{}, .registry = &captured, .name_wrapper = &.{}, .reverse_registrar = &.{} });
    try database.commitTransaction();

    // Then a range ingested without capture (what --cdp-backfill used to leave behind).
    idx.config.raw_log_cache = false;
    try F.newOwner(&idx, allocator, idx.config.v1_contracts.old_ens_registry, eth, "late", try F.Address.fromHex("0x1111111111111111111111111111111111111111"), 4_500_000);
    idx.config.raw_log_cache = true;

    try std.testing.expectError(error.RawLogCacheIncomplete, idx.replayEventsToRebuildNames());
    var late = try F.row(&database, try F.hash_mod.namehash(allocator, "late.eth"));
    defer late.deinit(database.allocator);
}

test "a rainbow-resolved registration is labelled for the transfers and renewals that follow" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    // No controller event and no v1_labels row: only the rainbow table knows the label.
    const label_hash = try F.hash_mod.keccak256(allocator, "dave");
    try idx.rainbow_cache.put(label_hash.bytes, try idx.allocator.dupe(u8, "dave"));

    const c = idx.config.v1_contracts;
    const first = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const second = try F.Address.fromHex("0x2222222222222222222222222222222222222222");
    var first_topic = F.Hash.zero;
    @memcpy(first_topic.bytes[12..32], &first.bytes);
    var second_topic = F.Hash.zero;
    @memcpy(second_topic.bytes[12..32], &second.bytes);
    var expires = [_]u8{0} ** 32;
    std.mem.writeInt(u256, &expires, 1_900_000_000, .big);

    try F.Indexer.handleV1BaseRegistrarNameRegistered(&idx, .v1, syntheticLog(c.base_registrar, try allocator.dupe(F.Hash, &.{ F.abi.EventSignatures.base_registrar_name_registered_hash, label_hash, first_topic }), try allocator.dupe(u8, &expires), 9_400_000, 1_580_000_000));
    try F.Indexer.handleV1ERC721Transfer(&idx, .v1, syntheticLog(c.base_registrar, try allocator.dupe(F.Hash, &.{ F.abi.EventSignatures.erc721_transfer_hash, first_topic, second_topic, label_hash }), try allocator.alloc(u8, 0), 9_400_001, 1_580_000_001));

    var row = try F.row(&database, try F.hash_mod.namehash(allocator, "dave.eth"));
    defer row.deinit(database.allocator);
    // The token moved, so the registrant follows it; the registry owner is untouched.
    try std.testing.expect(row.registrant.eql(second));
    try std.testing.expect(row.owner.eql(first));

    // Persisted, so a restart finds it without the rainbow table.
    var token_buf: [66]u8 = undefined;
    const token_hex = label_hash.toHexBuf(&token_buf);
    var q = try F.db_mod.Query.init(&database, "SELECT label, source FROM v1_labels WHERE token_id = ?");
    defer q.deinit();
    try q.bindText(token_hex);
    try std.testing.expect(try q.step());
    try std.testing.expectEqualStrings("dave", q.getTextSlice(0).?);
    try std.testing.expectEqualStrings("rainbow_table", q.getTextSlice(1).?);
}

const ChainOrderFixture = struct {
    const F = LegacyRegistryFixture;
    const rpc = @import("rpc/client.zig");
    const indexing = @import("indexer/v1/indexing.zig");

    fn logAt(address: F.Address, topics: []F.Hash, data: []u8, block: u64, log_index: u32) rpc.Log {
        var log = syntheticLog(address, topics, data, block, 1_600_000_000 + block);
        log.log_index = log_index;
        return log;
    }

    fn addrTopic(addr: F.Address) F.Hash {
        var topic = F.Hash.zero;
        @memcpy(topic.bytes[12..32], &addr.bytes);
        return topic;
    }

    fn word(allocator: std.mem.Allocator, value: u256) ![]u8 {
        const data = try allocator.alloc(u8, 32);
        std.mem.writeInt(u256, data[0..32], value, .big);
        return data;
    }

    /// Data of the 2020 controller's NameRegistered(string name, bytes32 indexed label,
    /// address indexed owner, uint256 cost, uint256 expires).
    fn controllerRegisteredData(allocator: std.mem.Allocator, name: []const u8, cost: u256, expires: u256) ![]u8 {
        const data = try allocator.alloc(u8, 160);
        @memset(data, 0);
        data[31] = 0x60;
        std.mem.writeInt(u256, data[32..64], cost, .big);
        std.mem.writeInt(u256, data[64..96], expires, .big);
        data[127] = @intCast(name.len);
        @memcpy(data[128 .. 128 + name.len], name);
        return data;
    }

    fn dispatchChunk(idx: *F.Indexer, database: *F.db_mod.Database, groups: indexing.V1Groups) !void {
        try database.beginTransaction();
        idx.write_buffer.active = true;
        _ = try indexing.dispatchV1Groups(idx, .v1, groups);
        idx.write_buffer.active = false;
        try idx.write_buffer.flush(database);
        try database.commitTransaction();
    }

    fn transferEventsFor(database: *F.db_mod.Database, nh: F.Hash) !usize {
        var nh_buf: [66]u8 = undefined;
        const evs = try database.getEventsFiltered(.{ .namehash = nh.toHexBuf(&nh_buf), .limit = 10 });
        defer {
            for (evs) |*e| e.deinit(database.allocator);
            database.allocator.free(evs);
        }
        var count: usize = 0;
        for (evs) |e| {
            if (e.event_type == .transfer) count += 1;
        }
        return count;
    }
};

test "V1 dispatch runs in chain order: the controller's NameRegistered lands after the registrar's and still labels and prices the name" {
    const C = ChainOrderFixture;
    const F = C.F;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    const c = idx.config.v1_contracts;
    const sigs = F.abi.EventSignatures;
    const eth = try F.hash_mod.namehash(allocator, "eth");
    const label = try F.hash_mod.keccak256(allocator, "erin");
    const user = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const controller = c.eth_registrar_controller;
    const block: u64 = 16_000_000;

    // One registration tx as the chain emits it: mint to the controller, registry
    // NewOwner to the controller, the registrar's NameRegistered, the reclaim to the
    // user, the token to the user, and the controller's NameRegistered last.
    var base = [_]C.rpc.Log{
        C.logAt(c.base_registrar, try allocator.dupe(F.Hash, &.{ sigs.erc721_transfer_hash, C.addrTopic(F.Address.zero), C.addrTopic(controller), label }), try allocator.alloc(u8, 0), block, 0),
        C.logAt(c.base_registrar, try allocator.dupe(F.Hash, &.{ sigs.base_registrar_name_registered_hash, label, C.addrTopic(controller) }), try C.word(allocator, 1_900_000_000), block, 2),
        C.logAt(c.base_registrar, try allocator.dupe(F.Hash, &.{ sigs.erc721_transfer_hash, C.addrTopic(controller), C.addrTopic(user), label }), try allocator.alloc(u8, 0), block, 5),
    };
    var registry = [_]C.rpc.Log{
        C.logAt(c.ens_registry, try allocator.dupe(F.Hash, &.{ sigs.new_owner_hash, eth, label }), try F.addressWord(allocator, controller), block, 1),
        C.logAt(c.ens_registry, try allocator.dupe(F.Hash, &.{ sigs.new_owner_hash, eth, label }), try F.addressWord(allocator, user), block, 4),
    };
    var ctrl = [_]C.rpc.Log{
        C.logAt(controller, try allocator.dupe(F.Hash, &.{ sigs.controller_name_registered_hash, label, C.addrTopic(user) }), try C.controllerRegisteredData(allocator, "erin", 1000, 1_900_000_000), block, 6),
    };
    try C.dispatchChunk(&idx, &database, .{ .controller = &ctrl, .base_registrar = &base, .registry = &registry, .name_wrapper = &.{}, .reverse_registrar = &.{} });

    const nh = try F.hash_mod.namehash(allocator, "erin.eth");
    var row = try F.row(&database, nh);
    defer row.deinit(database.allocator);
    try std.testing.expectEqualStrings("erin.eth", row.name.?);
    try std.testing.expect(row.owner.eql(user));
    try std.testing.expect(row.registrant.eql(user));
    var q = try F.db_mod.Query.init(&database, "SELECT base_cost FROM registrations WHERE protocol = 'v1' AND namehash = ?");
    defer q.deinit();
    try q.bindHash(nh);
    try std.testing.expect(try q.step());
    try std.testing.expectEqualStrings("1000", q.getTextSlice(0).?);
}

test "a .eth 2LD NewOwner moves the owner and an ERC721 Transfer only the registrant, in one chunk or split across two" {
    const C = ChainOrderFixture;
    const F = C.F;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    const c = idx.config.v1_contracts;
    const sigs = F.abi.EventSignatures;
    const eth = try F.hash_mod.namehash(allocator, "eth");
    const registrant = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const manager = try F.Address.fromHex("0x2222222222222222222222222222222222222222");
    const buyer = try F.Address.fromHex("0x3333333333333333333333333333333333333333");

    // Mainnet token 0x448d92…: NewOwner at 16000191, then the sale at 16001196. The
    // second name runs 10k blocks later so its synthetic tx hashes stay distinct.
    for ([_]struct { label: []const u8, split: bool, base: u64 }{ .{ .label = "fay", .split = false, .base = 16_000_000 }, .{ .label = "gus", .split = true, .base = 16_010_000 } }) |case| {
        const label_hash = try F.hash_mod.keccak256(allocator, case.label);
        try idx.rainbow_cache.put(label_hash.bytes, try idx.allocator.dupe(u8, case.label));
        var registered = [_]C.rpc.Log{
            C.logAt(c.base_registrar, try allocator.dupe(F.Hash, &.{ sigs.base_registrar_name_registered_hash, label_hash, C.addrTopic(registrant) }), try C.word(allocator, 1_900_000_000), case.base, 0),
        };
        try C.dispatchChunk(&idx, &database, .{ .controller = &.{}, .base_registrar = &registered, .registry = &.{}, .name_wrapper = &.{}, .reverse_registrar = &.{} });
        var reclaim = [_]C.rpc.Log{
            C.logAt(c.ens_registry, try allocator.dupe(F.Hash, &.{ sigs.new_owner_hash, eth, label_hash }), try F.addressWord(allocator, manager), case.base + 191, 3),
        };
        var sale = [_]C.rpc.Log{
            C.logAt(c.base_registrar, try allocator.dupe(F.Hash, &.{ sigs.erc721_transfer_hash, C.addrTopic(registrant), C.addrTopic(buyer), label_hash }), try allocator.alloc(u8, 0), case.base + 1196, 7),
        };
        if (case.split) {
            try C.dispatchChunk(&idx, &database, .{ .controller = &.{}, .base_registrar = &.{}, .registry = &reclaim, .name_wrapper = &.{}, .reverse_registrar = &.{} });
            try C.dispatchChunk(&idx, &database, .{ .controller = &.{}, .base_registrar = &sale, .registry = &.{}, .name_wrapper = &.{}, .reverse_registrar = &.{} });
        } else {
            try C.dispatchChunk(&idx, &database, .{ .controller = &.{}, .base_registrar = &sale, .registry = &reclaim, .name_wrapper = &.{}, .reverse_registrar = &.{} });
        }
        const nh = try F.hash_mod.namehash(allocator, try std.fmt.allocPrint(allocator, "{s}.eth", .{case.label}));
        var row = try F.row(&database, nh);
        defer row.deinit(database.allocator);
        try std.testing.expect(row.owner.eql(manager));
        try std.testing.expect(row.registrant.eql(buyer));
        // The reclaim is the one owner change here, and it leaves a Transfer event; the
        // sale's event is filed under the token, not the name.
        try std.testing.expectEqual(@as(usize, 1), try C.transferEventsFor(&database, nh));
    }
}

test "V1 unlocked migration keeps the final registry owner and the migration flag in one chunk" {
    const C = ChainOrderFixture;
    const F = C.F;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(a, ":memory:");
    defer database.deinit();
    var idx = try F.indexer(a, threaded.io(), &database);
    defer idx.deinit();
    const c = idx.config.v1_contracts;
    const sigs = F.abi.EventSignatures;
    const eth = try F.hash_mod.namehash(a, "eth");
    const label = try F.hash_mod.keccak256(a, "v1rtl");
    const node = try F.hash_mod.namehash(a, "v1rtl.eth");
    const user = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const controller = c.unlocked_migration_controller;
    const locker = try F.Address.fromHex("0xda021a2c1c2f99574d861ef8c6fa745851beb7f6");
    const block = 26_282_920;

    try idx.rainbow_cache.put(label.bytes, try a.dupe(u8, "v1rtl"));
    var registered = [_]C.rpc.Log{
        C.logAt(c.base_registrar, try a.dupe(F.Hash, &.{ sigs.base_registrar_name_registered_hash, label, C.addrTopic(user) }), try C.word(a, 1_979_130_095), block - 1, 0),
    };
    try C.dispatchChunk(&idx, &database, .{ .controller = &.{}, .base_registrar = &registered, .registry = &.{}, .name_wrapper = &.{}, .reverse_registrar = &.{} });

    var base = [_]C.rpc.Log{
        C.logAt(c.base_registrar, try a.dupe(F.Hash, &.{ sigs.erc721_transfer_hash, C.addrTopic(user), C.addrTopic(controller), label }), try a.alloc(u8, 0), block, 1260),
        C.logAt(c.base_registrar, try a.dupe(F.Hash, &.{ sigs.erc721_transfer_hash, C.addrTopic(controller), C.addrTopic(locker), label }), try a.alloc(u8, 0), block, 1264),
    };
    var registry = [_]C.rpc.Log{
        C.logAt(c.ens_registry, try a.dupe(F.Hash, &.{ sigs.new_owner_hash, eth, label }), try F.addressWord(a, controller), block, 1261),
        C.logAt(c.ens_registry, try a.dupe(F.Hash, &.{ sigs.registry_transfer_hash, node }), try F.addressWord(a, locker), block, 1262),
        C.logAt(c.ens_registry, try a.dupe(F.Hash, &.{ sigs.new_resolver_hash, node }), try F.addressWord(a, F.Address.zero), block, 1263),
    };
    try C.dispatchChunk(&idx, &database, .{ .controller = &.{}, .base_registrar = &base, .registry = &registry, .name_wrapper = &.{}, .reverse_registrar = &.{} });

    var row = try F.row(&database, node);
    defer row.deinit(database.allocator);
    try std.testing.expect(row.migrated);
    try std.testing.expect(row.registrant.eql(locker));
    try std.testing.expect(row.owner.eql(locker));
}

test "relinkMigratedV2Names links an unlocked migration without carrying wrapper state" {
    const F = SharedDbFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    const unlocked = "0xab821ca676cf2e0790fa273526a165cfa86aeb64";
    idx.config.v1_contracts.unlocked_migration_controller = try F.Address.fromHex(unlocked);

    var v2 = try F.name(allocator, .v2, "loose", 900);
    v2.migrated = true;
    try database.insertName(v2);
    const data = try std.fmt.allocPrint(allocator, "{{\"name\":\"loose\",\"tokenId\":1,\"canonicalId\":1,\"owner\":\"{s}\",\"expiry\":0,\"sender\":\"{s}\",\"registry\":\"0x0000000000000000000000000000000000000001\"}}", .{ F.OWNER, unlocked });
    try F.event(&database, .label_registered, .v2, v2.namehash, 900, data);
    var v1 = try F.name(allocator, .v1, "loose", 100);
    v1.is_wrapped = true;
    v1.wrapper_fuses = try allocator.dupe(u8, "65537");
    v1.wrapper_expiry = 4_000_000_000;
    try database.insertName(v1);

    try idx.relinkMigratedV2Names();

    var got = (try database.getNameByNamehashAndProtocol(v2.namehash, .v2)).?;
    defer got.deinit(database.allocator);
    try std.testing.expect(got.v1_label_hash != null);
    try std.testing.expect(!got.is_wrapped);
    try std.testing.expect(got.wrapper_fuses == null);
}

test "the init-gap heal ledger covers V1 resolvers: a seeded target is due, and a failed sweep stays owed" {
    const F = LegacyRegistryFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();
    const discovery_backfill = @import("indexer/discovery_backfill.zig");
    const resolver = "0x4976fb03c32e5b8cfe2b6ccb31c09ba78ebaba41";

    // A V1 resolver the ordinary pass registered owes a sweep once seeded.
    try database.registerResolver(.v1, resolver, 9_400_000);
    try std.testing.expect(!idx.hasDueInitGapHeals(.v1));
    try idx.seedInitGapHealTargets(.v1);
    try std.testing.expect(idx.hasDueInitGapHeals(.v1));
    try std.testing.expect(!idx.hasDueInitGapHeals(.v2));

    // A sweep that failed is counted and stays owed instead of vanishing.
    try std.testing.expectEqual(@as(u32, 1), try database.recordHealTargetFailure(discovery_backfill.RESOLVER_HEAL_TASK, .v1, resolver, 0));
    try std.testing.expect(idx.hasDueInitGapHeals(.v1));
    try database.recordHealTargetSuccess(discovery_backfill.RESOLVER_HEAL_TASK, .v1, resolver);
    try std.testing.expect(!idx.hasDueInitGapHeals(.v1));
}

test "a bulk start closes the GraphQL gate only while the database is not serving" {
    const F = LegacyRegistryFixture;
    const sync_driver = @import("indexer/sync_driver.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    // A first index closes it, and a sibling starting its own first sync joins the
    // closed gate, so GraphQL waits for both.
    {
        var database = try F.db_mod.Database.init(allocator, ":memory:");
        defer database.deinit();
        var idx = F.indexer(allocator, threaded.io(), &database) catch return;
        defer idx.deinit();

        var v2_memo: ?bool = null;
        try std.testing.expect(sync_driver.closeSyncGateIfNotServing(&idx, &.{.v2}, &v2_memo));
        try database.setSyncState(.v2, 100);
        var v1_memo: ?bool = null;
        try std.testing.expect(sync_driver.closeSyncGateIfNotServing(&idx, &.{.v1}, &v1_memo));
        try database.setSyncReady(.v2, true);
        try std.testing.expect(!try database.isSyncReady());
        try database.setSyncReady(.v1, true);
        try std.testing.expect(try database.isSyncReady());
    }

    // A V1 indexer added next to a live V2 one leaves the gate open, both when V2 has
    // marked itself ready and when an older build never wrote a row.
    inline for (.{ true, false }) |v2_row| {
        var database = try F.db_mod.Database.init(allocator, ":memory:");
        defer database.deinit();
        var idx = F.indexer(allocator, threaded.io(), &database) catch return;
        defer idx.deinit();

        try database.setSyncState(.v2, 26_000_000);
        if (v2_row) try database.setSyncReady(.v2, true);
        var memo: ?bool = null;
        try std.testing.expect(sync_driver.closeSyncGateIfNotServing(&idx, &.{.v1}, &memo));
        try std.testing.expect(try database.isSyncReady());
    }

    // A failed read decides nothing: the close stays owed and the gate untouched, and
    // the retry reads the gate again.
    {
        var database = try F.db_mod.Database.init(allocator, ":memory:");
        defer database.deinit();
        var idx = F.indexer(allocator, threaded.io(), &database) catch return;
        defer idx.deinit();

        try database.exec("DROP TABLE sync_readiness");
        var memo: ?bool = null;
        try std.testing.expect(!sync_driver.closeSyncGateIfNotServing(&idx, &.{.v2}, &memo));
        try std.testing.expect(memo == null);

        try @import("storage/sync_readiness.zig").ensureSchema(&database);
        try std.testing.expect(sync_driver.closeSyncGateIfNotServing(&idx, &.{.v2}, &memo));
        try std.testing.expect(memo.?);
        try database.setSyncState(.v2, 100);
        try std.testing.expect(!try database.isSyncReady());
    }
}

test "a .eth name known only by its hash takes its label from a renewal, down to its subnames" {
    const F = LegacyRegistryFixture;
    const R = WrapperRenewalFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var database = try F.db_mod.Database.init(allocator, ":memory:");
    defer database.deinit();
    var idx = F.indexer(allocator, threaded.io(), &database) catch return;
    defer idx.deinit();

    const legacy = idx.config.v1_contracts.old_ens_registry;
    const controller = try F.Address.fromHex(R.LEGACY_CONTROLLER);
    const owner = try F.Address.fromHex("0x1111111111111111111111111111111111111111");
    const eth = try F.hash_mod.namehash(allocator, "eth");
    const labels = [_][]const u8{ "auctioned", "bulked" };

    // Auction-era names the legacy registry created before any event named them, each
    // with a subname two levels deep and a registration without a label.
    var nodes: [labels.len][3]F.Hash = undefined;
    for (labels, 0..) |label, i| {
        nodes[i][0] = try F.hash_mod.namehash(allocator, try std.fmt.allocPrint(allocator, "{s}.eth", .{label}));
        nodes[i][1] = try F.hash_mod.namehash(allocator, try std.fmt.allocPrint(allocator, "sub.{s}.eth", .{label}));
        nodes[i][2] = try F.hash_mod.namehash(allocator, try std.fmt.allocPrint(allocator, "deep.sub.{s}.eth", .{label}));
        try F.newOwner(&idx, allocator, legacy, eth, label, owner, 4_000_000);
        try F.newOwner(&idx, allocator, legacy, nodes[i][0], "sub", owner, 4_000_001);
        try F.newOwner(&idx, allocator, legacy, nodes[i][1], "deep", owner, 4_000_002);
        try database.insertRegistration(.v1, nodes[i][0], "[placeholder]", "eth", owner, 1_500_000_000, null, 4_000_000, F.Hash.zero, @intCast(i), .name_registered);

        var row = try F.row(&database, nodes[i][0]);
        defer row.deinit(database.allocator);
        try std.testing.expect(row.label.?[0] == '[');
    }

    const Check = struct {
        fn healed(db: *F.db_mod.Database, a: std.mem.Allocator, label: []const u8, chain: [3]F.Hash) !void {
            const full = try std.fmt.allocPrint(a, "{s}.eth", .{label});
            var parent_name: []const u8 = "eth";
            for (chain, 0..) |node, depth| {
                var row = try F.row(db, node);
                defer row.deinit(db.allocator);
                if (depth == 0) {
                    try std.testing.expectEqualStrings(label, row.label.?);
                    try std.testing.expectEqualStrings(full, row.name.?);
                } else {
                    try std.testing.expect(std.mem.endsWith(u8, row.name.?, full));
                }
                try std.testing.expectEqualStrings(parent_name, row.parent_name.?);
                parent_name = try a.dupe(u8, row.name.?);
            }
            var q = try F.db_mod.Query.init(db, "SELECT label_name FROM registrations WHERE protocol = 'v1' AND namehash = ?");
            defer q.deinit();
            try q.bindHash(chain[0]);
            try std.testing.expect(try q.step());
            try std.testing.expectEqualStrings(label, q.getTextSlice(0) orelse "");
        }
    };

    // Near the tip, the renewal heals the name as it arrives.
    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, try R.renewedLog(allocator, controller, labels[0], R.LEASE_EXPIRES));
    try Check.healed(&database, allocator, labels[0], nodes[0]);

    // During a bulk sync it only records the label; the post-sync pass heals the name.
    idx.write_buffer.active = true;
    try F.Indexer.handleV1ETHControllerNameRenewed(&idx, .v1, try R.renewedLog(allocator, controller, labels[1], R.LEASE_EXPIRES));
    idx.write_buffer.active = false;
    {
        var row = try F.row(&database, nodes[1][0]);
        defer row.deinit(database.allocator);
        try std.testing.expect(row.label.?[0] == '[');
    }
    try idx.healEth2LDPlaceholders();
    try Check.healed(&database, allocator, labels[1], nodes[1]);

    try idx.healEth2LDPlaceholders();
    try Check.healed(&database, allocator, labels[0], nodes[0]);
    try Check.healed(&database, allocator, labels[1], nodes[1]);
}

test "a pass indexes only its own protocol's contracts, whatever the block range" {
    const sync_driver = @import("indexer/sync_driver.zig");
    const v1_start: u64 = 3_327_417;
    const v2_dep: u64 = 26_105_294;
    const past_v2 = sync_driver.rangePhases(.v1, v1_start, 0, v2_dep, 26_110_001, 26_120_000);
    try std.testing.expect(past_v2.v1);
    try std.testing.expect(!past_v2.v2);
    const v2_pass = sync_driver.rangePhases(.v2, v1_start, 0, v2_dep, 26_110_001, 26_120_000);
    try std.testing.expect(v2_pass.v2);
    try std.testing.expect(!v2_pass.v1);
    try std.testing.expectEqual(sync_driver.RangePhases{ .v1 = false, .v2 = false }, sync_driver.rangePhases(.v2, v1_start, 0, v2_dep, 20_000_001, 20_010_000));
    try std.testing.expectEqual(sync_driver.RangePhases{ .v1 = false, .v2 = false }, sync_driver.rangePhases(.v1, v1_start, 20_000_000, v2_dep, 20_000_001, 20_010_000));
    try std.testing.expectEqual(sync_driver.RangePhases{ .v1 = false, .v2 = false }, sync_driver.rangePhases(.v2, v1_start, 0, 0, 26_110_001, 26_120_000));
}
