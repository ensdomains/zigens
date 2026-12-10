//! Tests for the contract-manifest loader (Task 08). Kept in a SEPARATE file (not inline
//! in manifest.zig) because config.zig imports manifest.zig, so inline tests would be
//! pulled into every lane that compiles config — and the validation tests deliberately
//! std.log.err on the fail-fast paths, which the default test runner counts as failures.
//! This file is the root of the `test-manifest` lane, which uses the quiet runner and
//! setCwd(.) so it can read the committed manifests/ reference files.
//!
//! Run `MANIFEST_GEN=1 zig build test-manifest` to (re)generate the reference manifests
//! from the current code defaults; the drift test then asserts they load back to those
//! exact defaults.

const std = @import("std");
const zsys = @import("utils/system.zig");
const testing = std.testing;
const manifest = @import("manifest.zig");
const contracts = @import("contracts.zig");
const Network = contracts.Network;
const ContractAddresses = contracts.ContractAddresses;

fn expectEqualContracts(code: ContractAddresses, loaded: ContractAddresses) !void {
    inline for (@typeInfo(ContractAddresses).@"struct".fields) |f| {
        try testing.expectEqual(@field(code, f.name), @field(loaded, f.name));
    }
}

test "reference manifests load to the code defaults (and regen with MANIFEST_GEN=1)" {
    const a = testing.allocator;
    const gen = zsys.hasEnv("MANIFEST_GEN");
    const nets = [_]struct { net: Network, path: []const u8 }{
        .{ .net = .sepolia, .path = "manifests/sepolia.zon" },
        .{ .net = .mainnet, .path = "manifests/mainnet.zon" },
    };
    for (nets) |n| {
        const code = try contracts.getContractAddresses(n.net);
        if (gen) {
            zsys.makePath("manifests") catch {};
            var buf: std.Io.Writer.Allocating = .init(a);
            defer buf.deinit();
            try manifest.serialize(&buf.writer, code, n.net);
            try zsys.writeFile(n.path, buf.written());
            std.debug.print("generated {s}\n", .{n.path});
            continue;
        }
        const loaded = try manifest.loadManifest(a, n.path, n.net);
        try expectEqualContracts(code, loaded);
    }
}

test "base is manifest-only: no code defaults, and base.zon wires the Basenames surface" {
    // Silent all-zero defaults would mis-index; getContractAddresses must refuse.
    try testing.expectError(error.ManifestRequired, contracts.getContractAddresses(.base));
    try testing.expectEqual(@as(u64, 8453), Network.base.chainId());
    try testing.expectEqualStrings("base.eth", Network.base.rootName());

    const loaded = try manifest.loadManifest(testing.allocator, "manifests/base.zon", .base);
    // Basenames indexing surface wired (registry / registrar / legacy controller /
    // L2 resolver / L2 reverse registrar; the upgradeable controller is discovered
    // at index time via ControllerAdded)...
    try testing.expect(!loaded.ens_registry.isZero());
    try testing.expect(!loaded.base_registrar.isZero());
    try testing.expect(!loaded.eth_registrar_controller.isZero());
    try testing.expect(!loaded.public_resolver.isZero());
    try testing.expect(!loaded.eth_reverse_registrar.isZero());
    // ...while ENS V2 and the mainnet-V1-only surfaces stay disabled on Base.
    try testing.expect(loaded.root_registry.isZero());
    try testing.expect(loaded.eth_registry.isZero());
    try testing.expect(loaded.name_wrapper.isZero());
    try testing.expect(loaded.temporary_registrar.isZero());
    try testing.expect(loaded.locked_migration_controller.isZero());
    try testing.expectEqual(@as(u64, 17571485), loaded.v1_deployment_block);
}

const Address = @import("types/address.zig").Address;
const ZERO_ADDR = "0x0000000000000000000000000000000000000000";
const A_REAL = "0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e";

/// Every ContractAddresses Address field, declared with the zero address — the minimal
/// COMPLETE manifest that passes the required-present check. Tests mutate copies of it.
const all_present: []const manifest.Contract = blk: {
    var arr: []const manifest.Contract = &.{};
    for (@typeInfo(ContractAddresses).@"struct".fields) |f| {
        if (f.type == Address) arr = arr ++ &[_]manifest.Contract{.{ .name = f.name, .address = ZERO_ADDR }};
    }
    break :blk arr;
};

fn withContracts(contracts_slice: []const manifest.Contract) manifest.Manifest {
    return .{
        .manifest_version = 1,
        .chain_id = Network.sepolia.chainId(),
        .contracts = contracts_slice,
        .blocks = std.mem.zeroes(manifest.Blocks),
    };
}

test "manifest validation fails fast on bad/wrong/unknown/missing/duplicate contracts" {
    // A complete, all-zero manifest is valid.
    _ = try manifest.toContractAddresses(withContracts(all_present), .sepolia);

    // Wrong chain_id for the target network (checked first).
    try testing.expectError(manifest.Error.ManifestChainMismatch, manifest.toContractAddresses(withContracts(all_present), .mainnet));

    // Unknown contract name (errors during the loop, before the required-present check).
    try testing.expectError(manifest.Error.ManifestUnknownContract, manifest.toContractAddresses(withContracts(&.{.{ .name = "not_a_contract", .address = A_REAL }}), .sepolia));

    // Malformed address on a present, active contract.
    try testing.expectError(manifest.Error.ManifestBadAddress, manifest.toContractAddresses(withContracts(&.{.{ .name = "ens_registry", .address = "0xnothex" }}), .sepolia));

    // OMITTING a contract fails fast (the spec's cardinal rule): drop the last entry.
    try testing.expectError(manifest.Error.ManifestMissingContract, manifest.toContractAddresses(withContracts(all_present[0 .. all_present.len - 1]), .sepolia));

    // DUPLICATE contract name fails fast.
    var dup: [all_present.len + 1]manifest.Contract = undefined;
    @memcpy(dup[0..all_present.len], all_present);
    dup[all_present.len] = all_present[0];
    try testing.expectError(manifest.Error.ManifestDuplicateContract, manifest.toContractAddresses(withContracts(&dup), .sepolia));

    // A present-but-.disabled contract keeps the zero address even with a real one supplied.
    var dis: [all_present.len]manifest.Contract = all_present[0..all_present.len].*;
    for (&dis) |*c| {
        if (std.mem.eql(u8, c.name, "ens_registry")) c.* = .{ .name = "ens_registry", .address = A_REAL, .status = .disabled };
    }
    const ca = try manifest.toContractAddresses(withContracts(&dis), .sepolia);
    try testing.expect(ca.ens_registry.isZero());
}

test "isActiveContract: a disabled (zero-address) contract is never indexed (Task 08 criterion 5)" {
    const real = try Address.fromHex(A_REAL);
    const other = try Address.fromHex("0x000000000000000000000000000000000000beef");
    // An ACTIVE contract matches its own address and nothing else.
    try testing.expect(contracts.isActiveContract(real, real));
    try testing.expect(!contracts.isActiveContract(other, real));
    // A DISABLED contract is the zero address (manifest status=.disabled leaves it zero):
    // it must never match — not even a zero event address — so getMigrationKind and every
    // other "is this event from contract X?" check exclude it. This is the indexer-side
    // half of criterion 5 (the manifest-side disabled->zero is asserted above).
    try testing.expect(!contracts.isActiveContract(Address.zero, Address.zero));
    try testing.expect(!contracts.isActiveContract(real, Address.zero));
}

test {
    // Pull config.zig's inline tests (validateResolution / validateAuth) into a CI lane.
    // They were previously rooted nowhere (Zig does not auto-run transitively-imported
    // files' tests), so they never executed — this lane is the config-as-data home.
    _ = @import("config.zig");
}

test "only the root may point a V2 entry at the ETH registry, and nothing at a V1 one" {
    const c = try contracts.getContractAddresses(.mainnet);
    const user_registry = try Address.fromHex("0xf0b6d5fe5caef893a11e2494142ecf005faa5ad3");

    try testing.expect(!contracts.isEthRegistrySubregistry(c, c.root_registry, c.eth_registry));
    try testing.expect(contracts.isEthRegistrySubregistry(c, user_registry, c.eth_registry));
    try testing.expect(contracts.isEthRegistrySubregistry(c, c.eth_registry, c.eth_registry));
    for ([_]Address{ c.base_registrar, c.ens_registry, c.old_ens_registry }) |v1| {
        try testing.expect(contracts.isEthRegistrySubregistry(c, user_registry, v1));
        try testing.expect(contracts.isEthRegistrySubregistry(c, c.root_registry, v1));
    }
    try testing.expect(!contracts.isEthRegistrySubregistry(c, c.eth_registry, user_registry));
    try testing.expect(!contracts.isEthRegistrySubregistry(c, user_registry, Address.zero));

    var disabled = c;
    disabled.old_ens_registry = Address.zero;
    var buf: [4]contracts.EthRegistryTarget = undefined;
    try testing.expectEqual(@as(usize, 3), contracts.ethRegistryTargets(disabled, &buf).len);
    try testing.expect(!contracts.isEthRegistrySubregistry(disabled, user_registry, Address.zero));
}
