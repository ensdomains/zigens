const std = @import("std");
const models = @import("../types/models.zig");
const json = @import("../utils/json.zig");

pub const Variant = enum {
    Transfer,
    NewOwner,
    NewResolver,
    NewTTL,
    WrappedTransfer,
    NameWrapped,
    NameUnwrapped,
    FusesSet,
    ExpiryExtended,
    NameRegistered,
    NameRenewed,
    NameTransferred,
    AddrChanged,
    MulticoinAddrChanged,
    NameChanged,
    AbiChanged,
    PubkeyChanged,
    TextChanged,
    ContenthashChanged,
    InterfaceChanged,
    AuthorisationChanged,
    VersionChanged,
};

pub fn isVariant(name: []const u8) bool {
    return std.meta.stringToEnum(Variant, name) != null;
}

pub fn variant(event: *const models.Event) ?Variant {
    return switch (event.event_type) {
        .registry_transfer => .Transfer,
        .transfer => if (json.extractStringField(event.data, "tokenId") != null)
            .NameTransferred
        else if (json.extractStringField(event.data, "to") != null)
            .WrappedTransfer
        else
            .NewOwner,
        .resolver_update => if (json.extractIntField(event.data, "ttl") != null)
            .NewTTL
        else if (json.extractStringField(event.data, "target") != null)
            .AuthorisationChanged
        else
            .NewResolver,
        .name_migrated => .NameTransferred,
        .name_wrapped => .NameWrapped,
        .name_unwrapped => .NameUnwrapped,
        .fuses_set => .FusesSet,
        .expiry_updated => .ExpiryExtended,
        .name_registered => .NameRegistered,
        .name_renewed => .NameRenewed,
        .address_changed => if (json.extractIntField(event.data, "coinType") == null) .AddrChanged else .MulticoinAddrChanged,
        .text_changed => .TextChanged,
        .contenthash_changed => .ContenthashChanged,
        .name_changed => .NameChanged,
        .abi_changed => .AbiChanged,
        .pubkey_changed => .PubkeyChanged,
        .interface_changed => .InterfaceChanged,
        .version_changed => .VersionChanged,
        else => null,
    };
}

pub fn payloadField(allocator: std.mem.Allocator, event: *const models.Event, field: []const u8) !std.json.Value {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, event.data, .{}) catch return .null;
    if (parsed != .object) return .null;
    const data = parsed.object;
    const eql = std.mem.eql;
    if (eql(u8, field, "expiryDate")) return data.get("expires") orelse data.get("expiry") orelse .null;
    if (eql(u8, field, "registrant")) return data.get("owner") orelse .null;
    if (eql(u8, field, "owner")) return data.get("owner") orelse data.get("to") orelse .null;
    if (eql(u8, field, "newOwner")) return data.get("to") orelse .null;
    if (eql(u8, field, "addr")) return data.get("address") orelse .null;
    if (eql(u8, field, "hash")) return data.get("contentHash") orelse .null;
    if (eql(u8, field, "version")) return data.get("newVersion") orelse .null;
    if (eql(u8, field, "isAuthorized")) return data.get("isAuthorised") orelse .null;
    if (event.event_type == .text_changed) {
        if (data.get("key")) |key| {
            if (key == .string and std.mem.startsWith(u8, key.string, "hashed:0x0x")) {
                if (eql(u8, field, "key")) return data.get("value") orelse .null;
                if (eql(u8, field, "value")) return .null;
            }
        }
    }
    return data.get(field) orelse .null;
}
