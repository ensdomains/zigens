const std = @import("std");
const Address = @import("types/address.zig").Address;

pub const Network = enum {
    sepolia,
    mainnet,
    /// Base mainnet (chain id 8453). Manifest-only: there are no built-in
    /// contract defaults — a deployment MUST set MANIFEST_PATH (the committed
    /// manifests/base.zon is the all-disabled substrate until a Basenames
    /// adapter wires real contracts).
    base,

    pub fn toString(self: Network) []const u8 {
        return switch (self) {
            .sepolia => "sepolia",
            .mainnet => "mainnet",
            .base => "base",
        };
    }

    pub fn fromString(s: []const u8) !Network {
        if (std.ascii.eqlIgnoreCase(s, "sepolia")) return .sepolia;
        if (std.ascii.eqlIgnoreCase(s, "mainnet")) return .mainnet;
        if (std.ascii.eqlIgnoreCase(s, "base")) return .base;
        return error.UnknownNetwork;
    }

    /// EIP-155 chain ID. Used as the leading segment of entity IDs (Resolver
    /// `{chainId}-{protocol}-{address}-{namehash}`, …) so that when this
    /// indexer is later extended to multi-chain plugins (basenames, lineanames,
    /// 3DNS) entity IDs remain globally unique across chains without a schema
    /// migration.
    pub fn chainId(self: Network) u64 {
        return switch (self) {
            .sepolia => 11155111,
            .mainnet => 1,
            .base => 8453,
        };
    }

    /// The registrar root: 2LDs registered through the base-registrar/controller
    /// surface become `<label>.<rootName()>`. Basenames registers under base.eth.
    pub fn rootName(self: Network) []const u8 {
        return switch (self) {
            .sepolia, .mainnet => "eth",
            .base => "base.eth",
        };
    }
};

pub const ContractAddresses = struct {
    // ═══════════════════════════════════════════════════════════════════════
    //  V1 Protocol (Legacy ENS)
    // ═══════════════════════════════════════════════════════════════════════
    // Pre-V1 Temporary Registrar (Auction System, 2017-2019)
    temporary_registrar: Address,

    // V1 contracts
    old_ens_registry: Address, // Pre-migration registry (0x314159265dD8dbb310642f98f50C066173C1259b, deployed 2017)
    old_public_resolver: Address, // Legacy public resolver (0x112234455c3a32fd11230c42e7bccd4a84e02010, deployed 2017)
    ens_registry: Address, // New registry with fallback (0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e, deployed block 9380380)
    base_registrar: Address,
    eth_registrar_controller: Address,
    public_resolver: Address,
    reverse_registrar: Address,
    name_wrapper: Address,
    // ETHRegistrarControllers that renew through NameWrapper.renew. That call moves the
    // wrapper expiry to registrar expiry + 90d without a NameWrapper event, so their
    // NameRenewed is the only signal. They are NameWrapper controllers, not BaseRegistrar
    // ones, so ControllerAdded discovery never finds them. Zero when not deployed.
    wrapped_eth_registrar_controller: Address,
    wrapped_eth_registrar_controller_alt: Address,

    // Query-time ENSIP-10 Universal Resolver (Task 06 live-resolution fallback).
    // Manifest data (Task 08): declared per-network in the code default AND the
    // reference manifests; RESOLVE_UNIVERSAL_RESOLVER overrides it at deploy time
    // (config.zig). Address.zero = not wired for this network.
    universal_resolver: Address,

    // ═══════════════════════════════════════════════════════════════════════
    //  V2 Protocol (ENSv2 — Sepolia and mainnet)
    // ═══════════════════════════════════════════════════════════════════════
    root_registry: Address,
    eth_registry: Address,
    eth_registrar_v2: Address,
    // ETHRenewerV1 — standalone renewer that emits the same ETH-registrar
    // NameRenewed(uint256,string,uint64,uint64,address,bytes32,uint256); renewals can
    // originate here as well as from eth_registrar_v2. Zero when not deployed.
    eth_renewer_v1: Address,
    // LabelStore — on-chain labelhash→label dictionary. Its Label(bytes32,string) events
    // heal unknown labels (same path as the rainbow table). Zero when not deployed.
    eth_label_store: Address,
    eth_reverse_registrar: Address,
    // BatchRegistrar — owner-only batch reserve/renew. Used by deployer for the
    // standard production pre-migration flow on mainnet. Same ABI as
    // premigration_registrar below; only emits OwnershipTransferred.
    batch_registrar: Address,
    // TestnetV1PremigrationRegistrar — second `BatchRegistrar` instance on
    // testnets, used to reserve names that will later be migrated from V1.
    // Same ABI as batch_registrar (only OwnershipTransferred), the registration
    // events themselves are emitted by ETHRegistry.
    premigration_registrar: Address,

    // ═══════════════════════════════════════════════════════════════════════
    //  Migration (V1 → V2)
    // ═══════════════════════════════════════════════════════════════════════
    migration_helper: Address, // V1 side: initiates migration by transferring tokens
    locked_migration_controller: Address, // V2 side: receives locked/wrapped names
    unlocked_migration_controller: Address, // V2 side: receives unlocked/unwrapped names

    // ═══════════════════════════════════════════════════════════════════════
    //  Deployment blocks (sync start markers)
    // ═══════════════════════════════════════════════════════════════════════
    v1_deployment_block: u64, // V1 Permanent Registrar (Base Registrar) deployment
    v2_deployment_block: u64, // V2 protocol deployment (0 if not deployed on this network)
    // Last block of the V1 era on this network; 0 = V1 has no sunset. Deployment
    // data, not a code constant — set it only when a real cutover is decided.
    v1_end_block: u64 = 0,

    // V1 historical markers (mainnet specific; 0 on testnets)
    temp_registrar_start_block: u64, // Temporary Registrar deployment (May 2017)
    v1_migration_block: u64, // 2020 registry migration: ENSRegistryWithFallback + current BaseRegistrar (Jan 2020)
    name_wrapper_deployment_block: u64, // Name Wrapper deployment (September 2022)
};

/// True iff `candidate` is an ACTIVE contract that `addr` matches. A DISABLED contract
/// is represented by the zero address (manifest.zig `status = .disabled` leaves it zero),
/// so a zero `candidate` never matches — that is precisely how a disabled contract is
/// excluded from indexing (Task 08 acceptance criterion 5). Every "is this event from
/// contract X?" check routes through this guard so the zero==disabled invariant holds
/// uniformly.
pub fn isActiveContract(addr: Address, candidate: Address) bool {
    return !candidate.isZero() and addr.eql(candidate);
}

/// A registry that holds the .eth names, and the one parent allowed to point a V2 entry at it
/// (zero: none may).
pub const EthRegistryTarget = struct {
    address: Address,
    allowed_parent: Address,
};

/// The V2 ETH registry, which only the root may adopt, and the V1 contracts holding .eth names,
/// which no V2 registry may adopt. Disabled (zero) contracts are left out.
pub fn ethRegistryTargets(c: ContractAddresses, out: *[4]EthRegistryTarget) []const EthRegistryTarget {
    const all = [_]EthRegistryTarget{
        .{ .address = c.eth_registry, .allowed_parent = c.root_registry },
        .{ .address = c.base_registrar, .allowed_parent = Address.zero },
        .{ .address = c.ens_registry, .allowed_parent = Address.zero },
        .{ .address = c.old_ens_registry, .allowed_parent = Address.zero },
    };
    var n: usize = 0;
    for (all) |t| {
        if (t.address.isZero()) continue;
        out[n] = t;
        n += 1;
    }
    return out[0..n];
}

/// True when a V2 entry in `parent_registry` points its subregistry at an ETH registry it may
/// not adopt. Followed, such a pointer makes every .eth name owe a copy under the pointing
/// label, so the indexer treats it as unset.
pub fn isEthRegistrySubregistry(c: ContractAddresses, parent_registry: Address, subregistry: Address) bool {
    var buf: [4]EthRegistryTarget = undefined;
    for (ethRegistryTargets(c, &buf)) |t| {
        if (subregistry.eql(t.address)) return t.allowed_parent.isZero() or !parent_registry.eql(t.allowed_parent);
    }
    return false;
}

pub fn getContractAddresses(network: Network) !ContractAddresses {
    return switch (network) {
        .sepolia => sepoliaAddresses(),
        .mainnet => mainnetAddresses(),
        // Manifest-only network: silent all-zero defaults would violate the
        // "required present or explicitly disabled; never silent mis-index" rule.
        .base => error.ManifestRequired,
    };
}

pub const RegistryRoleVersion = enum { legacy, root_only_renew };

const sepolia_root_only_renew_block = 12287093;

/// Select the RegistryRolesLib revision used when the grant was indexed.
pub fn registryRoleVersion(chain_id: u64, block: u64) RegistryRoleVersion {
    if (chain_id == Network.sepolia.chainId() and block >= sepolia_root_only_renew_block)
        return .root_only_renew;
    return .legacy;
}

test "registry role revision follows the deployment boundary" {
    try std.testing.expectEqual(.legacy, registryRoleVersion(Network.mainnet.chainId(), 26105294));
    try std.testing.expectEqual(.legacy, registryRoleVersion(Network.sepolia.chainId(), 12287092));
    try std.testing.expectEqual(.root_only_renew, registryRoleVersion(Network.sepolia.chainId(), 12287093));
}

fn sepoliaAddresses() ContractAddresses {
    return .{
        // Temporary Registrar (LegacyETHRegistrarController)
        .temporary_registrar = Address.fromHex("0x7e02892cfc2Bfd53a75275451d73cF620e793fc0") catch unreachable,

        // V1 Sepolia Contracts
        .old_ens_registry = Address.fromHex("0x94f523b8261B815b87EFfCf4d18E6aBeF18d6e4b") catch unreachable,
        .old_public_resolver = Address.fromHex("0x0CeEC524b2807841739D3B5E161F5bf1430FFA48") catch unreachable,
        .ens_registry = Address.fromHex("0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e") catch unreachable,
        .base_registrar = Address.fromHex("0x57f1887a8bf19b14fc0df6fd9b2acc9af147ea85") catch unreachable,
        .eth_registrar_controller = Address.fromHex("0xfb3cE5D01e0f33f41DbB39035dB9745962F1f968") catch unreachable,
        .public_resolver = Address.fromHex("0x5239A812ec9A62F46dbb5de8f346C8eFe7553A9f") catch unreachable,
        .reverse_registrar = Address.fromHex("0xA0a1AbcDAe1a2a4A2EF8e9113Ff0e02DD81DC0C6") catch unreachable,
        .name_wrapper = Address.fromHex("0x0635513f179D50A207757E05759CbD106d7dFcE8") catch unreachable,
        .wrapped_eth_registrar_controller = Address.fromHex("0xFED6a969AaA60E4961FCD3EBF1A2e8913ac65B72") catch unreachable,
        .wrapped_eth_registrar_controller_alt = Address.fromHex("0x4477cAc137F3353Ca35060E01E5aEb777a1Ca01B") catch unreachable,

        // V2 Sepolia Contracts (2026-12-07, ensdomains/contracts-v2#511)
        .root_registry = Address.fromHex("0x256e2630f8d137066320be9c5cd8fa9766e428f0") catch unreachable,
        .eth_renewer_v1 = Address.fromHex("0x1deb5c9fbaeeaf507a812c955c62f456f439561c") catch unreachable,
        .eth_label_store = Address.fromHex("0xe27be035df66c5b480f518b583a80b154a6d70a8") catch unreachable,
        .eth_registry = Address.fromHex("0x8883ad83d864b980e4e59616064435a3e4e13da0") catch unreachable,
        .eth_registrar_v2 = Address.fromHex("0xcb652d346b20cddeccae9083bcf4b3a0a7999e4c") catch unreachable,
        .eth_reverse_registrar = Address.fromHex("0x0000000000000000000000000000000000000000") catch unreachable, // TBD
        .batch_registrar = Address.fromHex("0xd8b9a9238df9b3624089dec79ddd2ebe43f668b9") catch unreachable,
        .premigration_registrar = Address.fromHex("0x0000000000000000000000000000000000000000") catch unreachable,

        // Migration Contracts (V1→V2, Sepolia deployment)
        .migration_helper = Address.fromHex("0x20abfac81b953bf291422e167bd30de978c9a0af") catch unreachable,
        .locked_migration_controller = Address.fromHex("0x9d922711a70a824c56aeebf23cee08b016779d7f") catch unreachable,
        .unlocked_migration_controller = Address.fromHex("0x2ef97622168416501795149d14ca7c7ae9f5bd47") catch unreachable,

        // Preserve V1 history across V2 redeploys. LabelStore was deployed first.
        .v1_deployment_block = 11820289,
        .v2_deployment_block = sepolia_root_only_renew_block,

        // Historical markers (not applicable for testnets)
        .temp_registrar_start_block = 0,
        .v1_migration_block = 0,
        .name_wrapper_deployment_block = 0,

        .universal_resolver = Address.fromHex("0xeEeEEEeE14D718C2B47D9923Deab1335E144EeEe") catch unreachable,
    };
}

fn mainnetAddresses() ContractAddresses {
    return .{
        // Temporary Registrar (Pre-V1 Migration, May 2017 - May 2019)
        .temporary_registrar = Address.fromHex("0x6090A6e47849629b7245Dfa1Ca21D94cd15878Ef") catch unreachable,

        // V1 Mainnet Contracts (ENS V1 - Current Production)
        .old_ens_registry = Address.fromHex("0x314159265dD8dbb310642f98f50C066173C1259b") catch unreachable, // Legacy registry; still serves every node not migrated to ens_registry
        .old_public_resolver = Address.fromHex("0x112234455c3a32fd11230c42e7bccd4a84e02010") catch unreachable, // Legacy public resolver (2017)
        .ens_registry = Address.fromHex("0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e") catch unreachable,
        .base_registrar = Address.fromHex("0x57f1887a8BF19b14fC0dF6Fd9B2acc9Af147eA85") catch unreachable,
        .eth_registrar_controller = Address.fromHex("0x283Af0B28c62C092C9727F1Ee09c02CA627EB7F5") catch unreachable,
        .public_resolver = Address.fromHex("0xF29100983E058B709F3D539b0c765937B804AC15") catch unreachable,
        .reverse_registrar = Address.fromHex("0xa58E81fe9b61B5c3fE2AFD33CF304c454AbFc7Cb") catch unreachable,
        .name_wrapper = Address.fromHex("0xD4416b13d2b3a9aBae7AcD5D6C2BbDBE25686401") catch unreachable,
        .wrapped_eth_registrar_controller = Address.fromHex("0x253553366Da8546fC250F225fe3d25d0C782303b") catch unreachable,
        .wrapped_eth_registrar_controller_alt = Address.zero,

        // V2 Mainnet Contracts (ENSv2 deployment, October 2026)
        .root_registry = Address.fromHex("0x2553c09be6447beffdb86fa622ad41fb8f77a91e") catch unreachable,
        .eth_registry = Address.fromHex("0xf60aba43e1f7f3dab1186ff03b561401c9df85e2") catch unreachable,
        .eth_registrar_v2 = Address.fromHex("0xd6d8369e55c94ae8afa714e6cf7ab5be54d5cc81") catch unreachable,
        .eth_renewer_v1 = Address.fromHex("0x56c447f308f463a01121c41e72b0e7e7557fcb68") catch unreachable,
        .eth_label_store = Address.fromHex("0x31e5e081fe38d15b3e8214ba5cb08dc4708b70ba") catch unreachable,
        .eth_reverse_registrar = Address.zero,
        .batch_registrar = Address.fromHex("0xf0ccfbf6dba1e01ccb833ced6d551a8f000e9721") catch unreachable,
        .premigration_registrar = Address.zero,

        // Migration Contracts (V1→V2, mainnet deployment)
        .migration_helper = Address.fromHex("0x6c8452afc6043b5af32eb345a8135108906f07ee") catch unreachable,
        .locked_migration_controller = Address.fromHex("0x3cea18620883a69ed349b23328a3b6302598e51a") catch unreachable,
        .unlocked_migration_controller = Address.fromHex("0xab821ca676cf2e0790fa273526a165cfa86aeb64") catch unreachable,

        // Deployment blocks
        // ENS Registry + Temporary Registrar deployed in block 3327417 (May 2017)
        // ENSRegistryWithFallback (9380380) and the current BaseRegistrar (9380410) deployed in the Jan 2020 migration
        // Name Wrapper deployed in block 15628465 (September 2022)
        // ENSv2 first indexed contract (LabelStore) deployed in block 26105294 (October 2026,
        // verified on-chain via eth_getCode)
        .v1_deployment_block = 9380410, // current BaseRegistrar deployment (Jan 2020 migration)
        .v2_deployment_block = 26105294, // ENSv2 deployment

        // Historical block markers (mainnet specific)
        .temp_registrar_start_block = 3327417, // Temporary Registrar deployment (May 2017)
        .v1_migration_block = 9380410, // Jan 2020 registry migration
        .name_wrapper_deployment_block = 15628465, // Name Wrapper deployment (September 2022)

        .universal_resolver = Address.fromHex("0xcffd2ae680cd110d28739a70922636b5937b022b") catch unreachable, // ManagedUniversalResolverProxy; 0xeEeE…EeEe forwards here after the DAO switch
    };
}
