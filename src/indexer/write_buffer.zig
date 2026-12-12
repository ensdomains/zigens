/// Write buffer for batching database operations during chunk processing.
/// Instead of writing to SQLite per-event, handlers accumulate operations in memory.
/// At the end of each chunk, all buffered writes are flushed to the database.
///
/// Benefits:
/// - Deduplication: multiple writes to the same name merge into a single INSERT/UPDATE
/// - Better locality: all writes of the same type execute in a tight loop
/// - Eliminates per-event DB round-trip overhead
const std = @import("std");
const zsys = @import("../utils/system.zig");
const models = @import("../types/models.zig");
const Hash = @import("../types/hash.zig").Hash;
const token_id_utils = @import("../types/token_id.zig");
const Address = @import("../types/address.zig").Address;
const Database = @import("../storage/database.zig").Database;
const names_storage = @import("../storage/names.zig");
const events_storage = @import("../storage/events.zig");
const roles_storage = @import("../storage/roles.zig");
const bulk_entities = @import("../storage/bulk_entities.zig");
const placeholders_mod = @import("placeholders.zig");
const ens_normalize = @import("../utils/ens_normalize.zig");

/// Safely convert u64 expiry to i64 for SQLite storage.
/// Values exceeding i64::max are mapped to 0 (never expires).
fn safeU64ToI64(val: u64) i64 {
    if (val > @as(u64, @intCast(std.math.maxInt(i64)))) return 0;
    return @intCast(val);
}

pub const WriteBuffer = struct {
    allocator: std.mem.Allocator,

    /// Buffered name operations, keyed by namehash (32 bytes).
    /// For new names: stores full record with all subsequent updates applied in-place.
    /// For existing DB names: stores only the pending field updates.
    /// Keyed by (protocol, namehash), NOT namehash alone.
    ///
    /// `names` is UNIQUE(protocol, namehash) and a MIGRATED name has a row in each protocol,
    /// while both the V1 handlers and the V2 ones buffer field updates through here. Keyed on
    /// the namehash alone, a V1 NewOwner and a V2 Transfer for the same node shared one entry:
    /// the later call silently overwrote the earlier one's pending owner, and the flush then
    /// wrote that single value to BOTH protocols' rows. The protocol has to be part of the
    /// identity, not an afterthought at flush time.
    names: std.AutoHashMap(NameKey, BufferedName),

    /// Buffered events (append-only, no deduplication needed).
    events: std.ArrayList(models.Event),
    /// Extra names of buffered events that belong to several (see the
    /// event_attributions table). `name` strings are owned.
    attributions: std.ArrayList(events_storage.EventAttribution),

    /// Buffered EAC role assignments, keyed by the table's conflict key
    /// (protocol, resource, account, contract) — last write wins, mirroring the
    /// direct path's upsert semantics: the batch is a single transaction, so
    /// only the final per-key state is ever observable, and the winning
    /// event's metadata (block/tx/log_index) is preserved. A null bitmap is a
    /// buffered delete (all roles revoked).
    ///
    /// INVARIANT (enforced at the handler routing site): roles are only
    /// buffered while the reorg cursor is DISARMED. eac_roles is a
    /// capture-protected table; a flush-time capture would tag every undo row
    /// with the batch's LAST block and break mid-batch fork restoration.
    roles: std.StringHashMap(BufferedRole),

    /// V2 entity writes that used to cost one round trip per event, buffered
    /// under the same DISARMED-cursor invariant as `roles` (all four tables
    /// are capture-protected). Insertion order is kept so serial ids land in
    /// chain order, exactly as the per-event writes assigned them.
    registrations: std.ArrayList(BufferedRegistration),
    registration_keys: std.StringHashMap(void),
    /// Registrar economics per (protocol, namehash): the last write wins and
    /// is applied by namehash at flush, which is what the per-event UPDATE
    /// already did (older rows of a re-registered name included).
    economics: std.StringHashMap(BufferedEconomics),
    resolver_entities: std.ArrayList(BufferedResolverEntity),
    resolver_entity_keys: std.StringHashMap(void),
    accounts: std.ArrayList(BufferedAccount),
    account_index: std.StringHashMap(usize),
    /// Whether the buffer is currently active (handlers should use buffer vs direct DB).
    active: bool,
    /// Placeholder ledger to re-note events that land with a placeholder
    /// name after the flush repair (set by the driver alongside `active`).
    ledger: ?*placeholders_mod.PlaceholderLedger = null,
    /// Re-entrancy guard: the names flush itself runs storage functions that
    /// call the names barrier.
    flushing_names: bool = false,
    next_name_seq: u64 = 0,

    pub const BufferedRole = struct {
        protocol: models.Protocol,
        /// Owned. Also embedded in the map key, but kept here so the flush
        /// doesn't re-parse keys.
        resource: []const u8,
        account: Address,
        contract_address: Address,
        /// Owned. Null = delete (newRoleBitmap == 0).
        role_bitmap: ?[]const u8,
        block_number: u64,
        tx_hash: Hash,
        log_index: u32,
        /// The BLOCK's timestamp, carried through the buffer so the flush does not have to
        /// invent one. See storage/roles.zig's upsertEACRole.
        block_timestamp: i64,
    };

    pub const BufferedRegistration = struct {
        protocol: models.Protocol,
        namehash: Hash,
        /// Owned.
        label: []const u8,
        /// Owned.
        parent_name: []const u8,
        registrant: Address,
        registered_at: i64,
        expiry: ?u64,
        block_number: u64,
        tx_hash: Hash,
        log_index: u32,
        event_type: models.EventType,
    };

    pub const BufferedEconomics = struct {
        protocol: models.Protocol,
        namehash: Hash,
        /// Owned.
        label_name: []const u8,
        base_cost: u256,
        premium: u256,
        referrer: ?Hash,
    };

    pub const BufferedResolverEntity = struct {
        protocol: models.Protocol,
        /// Owned.
        address: []const u8,
        /// Owned.
        name: []const u8,
        /// Owned.
        namehash: []const u8,
        block_number: u64,
        timestamp: i64,
    };

    pub const BufferedAccount = struct {
        /// Owned; also the index key.
        address: []const u8,
        seen_v1: bool,
        seen_v2: bool,
        first_seen_block: u64,
        first_seen_timestamp: i64,
    };

    /// Identity of a buffered `names` row. See the `names` field comment.
    pub const NameKey = struct {
        protocol: models.Protocol,
        namehash: [32]u8,
    };

    fn nameKey(protocol: models.Protocol, namehash: Hash) NameKey {
        return .{ .protocol = protocol, .namehash = namehash.bytes };
    }

    pub const BufferedName = struct {
        /// True if this name was INSERT'd in this chunk (vs UPDATE to existing DB record).
        is_new: bool,
        /// Insertion order of a buffered INSERT, so the flush assigns serial
        /// ids in chain order like the per-event path did.
        seq: u64 = 0,
        /// Full name record (for new inserts). All string fields are owned by the buffer.
        record: ?models.Name = null,
        /// Pending field updates (applied at flush time for existing DB names).
        owner: ?Address = null,
        registrant: ?Address = null,
        expiry: ?u64 = null,
        resolver: ?Address = null,
        /// Wrapper state: set via NameWrapped
        wrapper_state: ?WrapperState = null,
        /// Unwrap flag: set via NameUnwrapped (clears wrapper fields)
        unwrap: bool = false,
        /// Individual wrapper field updates
        fuses_update: ?u32 = null,
        wrapper_expiry_update: ?u64 = null,
        /// NameWrapper.renew via a wrapped controller; flushed last, through the guarded
        /// names_storage.updateV1WrapperRenewal.
        wrapper_renewal: ?u64 = null,
        /// Set when a V1 token is transferred to a migration controller. Carries
        /// the new owner (the controller address) so the flush can apply both
        /// `owner=controller` and `migrated=true` in a single statement.
        migrated_to: ?Address = null,

        const WrapperState = struct {
            fuses: u32,
            expiry: u64,
        };
    };

    pub fn init(allocator: std.mem.Allocator) WriteBuffer {
        return .{
            .allocator = allocator,
            .names = std.AutoHashMap(NameKey, BufferedName).init(allocator),
            .events = .empty,
            .attributions = .empty,
            .roles = std.StringHashMap(BufferedRole).init(allocator),
            .registrations = .empty,
            .registration_keys = std.StringHashMap(void).init(allocator),
            .economics = std.StringHashMap(BufferedEconomics).init(allocator),
            .resolver_entities = .empty,
            .resolver_entity_keys = std.StringHashMap(void).init(allocator),
            .accounts = .empty,
            .account_index = std.StringHashMap(usize).init(allocator),
            .active = false,
        };
    }

    pub fn deinit(self: *WriteBuffer) void {
        self.freeAll();
        self.names.deinit();
        self.events.deinit(self.allocator);
        self.attributions.deinit(self.allocator);
        self.roles.deinit();
        self.registrations.deinit(self.allocator);
        self.registration_keys.deinit();
        self.economics.deinit();
        self.resolver_entities.deinit(self.allocator);
        self.resolver_entity_keys.deinit();
        self.accounts.deinit(self.allocator);
        self.account_index.deinit();
    }

    pub fn reset(self: *WriteBuffer) void {
        self.freeAll();
        self.names.clearRetainingCapacity();
        self.events.clearRetainingCapacity();
        self.attributions.clearRetainingCapacity();
        self.roles.clearRetainingCapacity();
        self.registrations.clearRetainingCapacity();
        self.registration_keys.clearRetainingCapacity();
        self.economics.clearRetainingCapacity();
        self.resolver_entities.clearRetainingCapacity();
        self.resolver_entity_keys.clearRetainingCapacity();
        self.accounts.clearRetainingCapacity();
        self.account_index.clearRetainingCapacity();
    }

    fn freeAll(self: *WriteBuffer) void {
        // Free all owned name record strings
        var it = self.names.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.record) |*rec| {
                freeNameStrings(self.allocator, rec);
            }
        }
        // Free all event strings
        for (self.events.items) |*event| {
            if (event.name) |n| self.allocator.free(n);
            self.allocator.free(event.data);
        }
        for (self.attributions.items) |a| {
            if (a.name) |n| self.allocator.free(n);
        }
        // Free role keys and owned role strings
        var rit = self.roles.iterator();
        while (rit.next()) |entry| {
            self.allocator.free(entry.value_ptr.resource);
            if (entry.value_ptr.role_bitmap) |b| self.allocator.free(b);
            self.allocator.free(entry.key_ptr.*);
        }
        for (self.registrations.items) |r| {
            self.allocator.free(r.label);
            self.allocator.free(r.parent_name);
        }
        var rk = self.registration_keys.keyIterator();
        while (rk.next()) |k| self.allocator.free(k.*);
        var eit = self.economics.iterator();
        while (eit.next()) |entry| {
            self.allocator.free(entry.value_ptr.label_name);
            self.allocator.free(entry.key_ptr.*);
        }
        for (self.resolver_entities.items) |r| {
            self.allocator.free(r.address);
            self.allocator.free(r.name);
            self.allocator.free(r.namehash);
        }
        var rek = self.resolver_entity_keys.keyIterator();
        while (rek.next()) |k| self.allocator.free(k.*);
        for (self.accounts.items) |a| self.allocator.free(a.address);
        // account_index keys alias the account address strings freed above.
    }

    // ========================================================================
    // NAME OPERATIONS
    // ========================================================================

    /// Buffer a new name INSERT. Dupes all string fields so the caller can free theirs.
    pub fn insertName(self: *WriteBuffer, name: models.Name) !void {
        const key = nameKey(name.protocol, name.namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            // Name already buffered (shouldn't happen for INSERTs, but handle gracefully).
            // Replace with the new record (UPSERT semantics).
            if (gop.value_ptr.record) |*old_rec| {
                freeNameStrings(self.allocator, old_rec);
            }
            gop.value_ptr.* = .{
                .is_new = true,
                .seq = self.next_name_seq,
                .record = try dupeName(self.allocator, name),
            };
        } else {
            gop.value_ptr.* = .{
                .is_new = true,
                .seq = self.next_name_seq,
                .record = try dupeName(self.allocator, name),
            };
        }
        self.next_name_seq += 1;
        // Compute the ENSIP-15 flag here (the buffered insert chokepoint) so flushed
        // V1 names persist it just like the direct-insert path (Indexer.insertName).
        gop.value_ptr.record.?.is_normalized = ens_normalize.nameIsNormalized(self.allocator, name.name);
    }

    /// Mutable view of a name INSERT'd this chunk but not yet flushed. Update
    /// handlers use it so same-chunk creation+update sequences behave exactly
    /// like the direct path: field updates land on the pending record in-place
    /// instead of no-op'ing against a DB row that doesn't exist yet. The
    /// pointer is invalidated by the next names-map mutation — use immediately.
    pub fn pendingNewName(self: *WriteBuffer, protocol: models.Protocol, namehash: Hash) ?*models.Name {
        const entry = self.names.getPtr(nameKey(protocol, namehash)) orelse return null;
        if (!entry.is_new) return null;
        return &entry.record.?;
    }

    /// Buffer an owner update. If the name was INSERT'd this chunk, updates in-place.
    pub fn updateNameOwner(self: *WriteBuffer, protocol: models.Protocol, namehash: Hash, owner: Address) !void {
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                // Update the buffered record in-place
                gop.value_ptr.record.?.owner = owner;
            } else {
                gop.value_ptr.owner = owner;
            }
        } else {
            // Name exists in DB, record pending update
            gop.value_ptr.* = .{ .is_new = false, .owner = owner };
        }
    }

    pub fn updateNameRegistrant(self: *WriteBuffer, protocol: models.Protocol, namehash: Hash, registrant: Address) !void {
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                gop.value_ptr.record.?.registrant = registrant;
            } else {
                gop.value_ptr.registrant = registrant;
            }
        } else {
            gop.value_ptr.* = .{ .is_new = false, .registrant = registrant };
        }
    }

    /// Buffer a V1→V2 migration: sets `owner=controller` and `migrated=true`.
    /// If the name was INSERT'd this chunk (rare for migrations), updates the
    /// buffered record in-place; otherwise records pending update.
    pub fn markNameMigrated(self: *WriteBuffer, protocol: models.Protocol, namehash: Hash, controller: Address) !void {
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                gop.value_ptr.record.?.owner = controller;
                gop.value_ptr.record.?.migrated = true;
            } else {
                gop.value_ptr.migrated_to = controller;
            }
        } else {
            gop.value_ptr.* = .{ .is_new = false, .migrated_to = controller };
        }
    }

    /// Buffer a BaseRegistrar renewal expiry update. Rows already in the DB
    /// flush through names_storage.updateV1RenewalExpiry (grace-aware CASE for
    /// wrapped rows); records buffered this chunk store the bare value.
    pub fn updateV1RenewalExpiry(self: *WriteBuffer, namehash: Hash, expires: u64) !void {
        // NameWrapper and V1 renewals are V1-only concepts, so the buffered row can only
        // ever be the V1 one — see the `names` field comment on why the key carries protocol.
        const protocol = models.Protocol.v1;
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                // Bare registrar value, even when the buffered record is
                // wrapped: grace for wrapped rows comes from the post-sync PCC
                // materialize pass (the buffer is only active during bulk
                // sync). Pre-applying it here double-counted after an unwrap
                // later in the same chunk — the in-memory unwrap can't re-base.
                gop.value_ptr.record.?.expiry = expires;
            } else {
                gop.value_ptr.expiry = expires;
            }
        } else {
            gop.value_ptr.* = .{ .is_new = false, .expiry = expires };
        }
    }

    /// Buffer a resolver update.
    pub fn updateNameResolver(self: *WriteBuffer, protocol: models.Protocol, namehash: Hash, resolver: Address) !void {
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                gop.value_ptr.record.?.resolver = resolver;
            } else {
                gop.value_ptr.resolver = resolver;
            }
        } else {
            gop.value_ptr.* = .{ .is_new = false, .resolver = resolver };
        }
    }

    /// Buffer a wrapper state update (NameWrapped event).
    pub fn updateNameWrapperState(self: *WriteBuffer, namehash: Hash, fuses: u32, expiry: u64) !void {
        // NameWrapper and V1 renewals are V1-only concepts, so the buffered row can only
        // ever be the V1 one — see the `names` field comment on why the key carries protocol.
        const protocol = models.Protocol.v1;
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                gop.value_ptr.record.?.is_wrapped = true;
                // Store fuses as string (matching DB format)
                if (gop.value_ptr.record.?.wrapper_fuses) |old| {
                    self.allocator.free(old);
                }
                gop.value_ptr.record.?.wrapper_fuses = std.fmt.allocPrint(self.allocator, "{d}", .{fuses}) catch null;
                gop.value_ptr.record.?.wrapper_expiry = safeU64ToI64(expiry);
            } else {
                gop.value_ptr.wrapper_state = .{ .fuses = fuses, .expiry = expiry };
                gop.value_ptr.unwrap = false; // Cancel any pending unwrap
            }
        } else {
            gop.value_ptr.* = .{
                .is_new = false,
                .wrapper_state = .{ .fuses = fuses, .expiry = expiry },
            };
        }
    }

    /// Buffer a name unwrap (NameUnwrapped event).
    pub fn clearNameWrapperState(self: *WriteBuffer, namehash: Hash) !void {
        // NameWrapper and V1 renewals are V1-only concepts, so the buffered row can only
        // ever be the V1 one — see the `names` field comment on why the key carries protocol.
        const protocol = models.Protocol.v1;
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                gop.value_ptr.record.?.is_wrapped = false;
                if (gop.value_ptr.record.?.wrapper_fuses) |old| {
                    self.allocator.free(old);
                }
                gop.value_ptr.record.?.wrapper_fuses = null;
                gop.value_ptr.record.?.wrapper_expiry = null;
            } else {
                gop.value_ptr.unwrap = true;
                gop.value_ptr.wrapper_state = null; // Cancel any pending wrap
                gop.value_ptr.fuses_update = null;
                gop.value_ptr.wrapper_expiry_update = null;
            }
        } else {
            gop.value_ptr.* = .{ .is_new = false, .unwrap = true };
        }
    }

    /// Buffer a fuses-only update (FusesSet event).
    pub fn updateNameWrapperFuses(self: *WriteBuffer, namehash: Hash, fuses: u32) !void {
        // NameWrapper and V1 renewals are V1-only concepts, so the buffered row can only
        // ever be the V1 one — see the `names` field comment on why the key carries protocol.
        const protocol = models.Protocol.v1;
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                if (gop.value_ptr.record.?.wrapper_fuses) |old| {
                    self.allocator.free(old);
                }
                gop.value_ptr.record.?.wrapper_fuses = std.fmt.allocPrint(self.allocator, "{d}", .{fuses}) catch null;
            } else {
                gop.value_ptr.fuses_update = fuses;
            }
        } else {
            gop.value_ptr.* = .{ .is_new = false, .fuses_update = fuses };
        }
    }

    /// Buffer a wrapper expiry-only update (ExpiryExtended event).
    pub fn updateNameWrapperExpiry(self: *WriteBuffer, namehash: Hash, expiry: u64) !void {
        // NameWrapper and V1 renewals are V1-only concepts, so the buffered row can only
        // ever be the V1 one — see the `names` field comment on why the key carries protocol.
        const protocol = models.Protocol.v1;
        const key = nameKey(protocol, namehash);
        const gop = try self.names.getOrPut(key);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                gop.value_ptr.record.?.wrapper_expiry = safeU64ToI64(expiry);
            } else {
                gop.value_ptr.wrapper_expiry_update = expiry;
            }
        } else {
            gop.value_ptr.* = .{ .is_new = false, .wrapper_expiry_update = expiry };
        }
    }

    /// Wrapped state of a V1 name as the buffered updates leave it; null when this
    /// chunk has not touched it, so the DB row is current.
    pub fn bufferedWrapped(self: *const WriteBuffer, namehash: Hash) ?bool {
        const bn = self.names.getPtr(nameKey(.v1, namehash)) orelse return null;
        if (bn.is_new) return bn.record.?.is_wrapped;
        if (bn.unwrap) return false;
        if (bn.wrapper_state != null) return true;
        return null;
    }

    /// Buffer a NameWrapper.renew wrapper expiry. Same guard as
    /// names_storage.updateV1WrapperRenewal: wrapped rows only, never lowered.
    pub fn updateV1WrapperRenewal(self: *WriteBuffer, namehash: Hash, wrapper_expiry: u64) !void {
        const key = nameKey(.v1, namehash);
        const gop = try self.names.getOrPut(key);
        const v = safeU64ToI64(wrapper_expiry);

        if (gop.found_existing) {
            if (gop.value_ptr.is_new) {
                const rec = &gop.value_ptr.record.?;
                if (rec.is_wrapped and (rec.wrapper_expiry == null or rec.wrapper_expiry.? < v)) rec.wrapper_expiry = v;
            } else {
                const prev = gop.value_ptr.wrapper_renewal orelse 0;
                gop.value_ptr.wrapper_renewal = @max(prev, wrapper_expiry);
            }
        } else {
            gop.value_ptr.* = .{ .is_new = false, .wrapper_renewal = wrapper_expiry };
        }
    }

    // ========================================================================
    // EVENT OPERATIONS
    // ========================================================================

    /// Buffer an event. Takes ownership of event.name and event.data strings.
    /// Caller must NOT free these strings after calling addEvent.
    pub fn addEvent(self: *WriteBuffer, event: models.Event) !void {
        try self.events.append(self.allocator, event);
    }

    /// Buffer an event attribution. Dupes `attribution.name`.
    pub fn addEventAttribution(self: *WriteBuffer, attribution: events_storage.EventAttribution) !void {
        var owned = attribution;
        owned.name = if (attribution.name) |n| try self.allocator.dupe(u8, n) else null;
        errdefer if (owned.name) |n| self.allocator.free(n);
        try self.attributions.append(self.allocator, owned);
    }

    // ========================================================================
    // EAC ROLE OPERATIONS
    // ========================================================================

    /// Buffer an EACRolesChanged outcome: `role_bitmap` = the new bitmap hex,
    /// or null when all roles were revoked (a delete). Later writes to the
    /// same (protocol, resource, account, contract) key replace earlier ones
    /// — identical end state to the direct upsert/delete sequence within the
    /// batch transaction. Dupes `resource`/`role_bitmap` so the caller keeps
    /// ownership of its slices.
    pub fn setRole(
        self: *WriteBuffer,
        protocol: models.Protocol,
        resource: []const u8,
        account: Address,
        role_bitmap: ?[]const u8,
        block_number: u64,
        tx_hash: Hash,
        log_index: u32,
        contract_address: Address,
        block_timestamp: i64,
    ) !void {
        var account_buf: [42]u8 = undefined;
        var contract_buf: [42]u8 = undefined;
        const key = try std.fmt.allocPrint(self.allocator, "{s}|{s}|{s}|{s}", .{
            protocol.toString(),
            resource,
            account.toHexBuf(&account_buf),
            contract_address.toHexBuf(&contract_buf),
        });
        errdefer self.allocator.free(key);

        const resource_dup = try self.allocator.dupe(u8, resource);
        errdefer self.allocator.free(resource_dup);
        const bitmap_dup: ?[]const u8 = if (role_bitmap) |b| try self.allocator.dupe(u8, b) else null;
        errdefer if (bitmap_dup) |b| self.allocator.free(b);

        const gop = try self.roles.getOrPut(key);
        if (gop.found_existing) {
            self.allocator.free(key);
            self.allocator.free(gop.value_ptr.resource);
            if (gop.value_ptr.role_bitmap) |b| self.allocator.free(b);
        }
        gop.value_ptr.* = .{
            .protocol = protocol,
            .resource = resource_dup,
            .account = account,
            .contract_address = contract_address,
            .role_bitmap = bitmap_dup,
            .block_number = block_number,
            .tx_hash = tx_hash,
            .log_index = log_index,
            .block_timestamp = block_timestamp,
        };
    }

    // ========================================================================
    // FLUSH — Write all buffered data to database
    // ========================================================================

    /// A direct write to the names row just happened (insert/upsert/delete):
    /// updates buffered BEFORE it are superseded by what the direct writer
    /// wrote, so drop them — otherwise a burn + re-register in one batch
    /// would flush a stale owner over the new row. Buffered INSERTs (V1
    /// bulk) are untouched.
    pub fn discardPendingName(self: *WriteBuffer, protocol: models.Protocol, namehash: Hash) void {
        const entry = self.names.getPtr(nameKey(protocol, namehash)) orelse return;
        if (entry.is_new) return;
        _ = self.names.remove(nameKey(protocol, namehash));
    }

    // ========================================================================
    // ENTITY OPERATIONS (V2, disarmed-cursor batches only)
    // ========================================================================

    /// Buffer a registrations row (conflict key protocol, tx, log_index;
    /// duplicates are dropped like the conflict-ignoring insert would).
    pub fn addRegistration(self: *WriteBuffer, row: bulk_entities.RegistrationRow) !void {
        var tx_buf: [66]u8 = undefined;
        const key = try std.fmt.allocPrint(self.allocator, "{s}|{s}|{d}", .{ row.protocol.toString(), row.tx_hash.toHexBuf(&tx_buf), row.log_index });
        errdefer self.allocator.free(key);
        const gop = try self.registration_keys.getOrPut(key);
        if (gop.found_existing) {
            self.allocator.free(key);
            return;
        }
        const label = try self.allocator.dupe(u8, row.label);
        errdefer self.allocator.free(label);
        const parent = try self.allocator.dupe(u8, row.parent_name);
        errdefer self.allocator.free(parent);
        try self.registrations.append(self.allocator, .{
            .protocol = row.protocol,
            .namehash = row.namehash,
            .label = label,
            .parent_name = parent,
            .registrant = row.registrant,
            .registered_at = row.registered_at,
            .expiry = row.expiry,
            .block_number = row.block_number,
            .tx_hash = row.tx_hash,
            .log_index = row.log_index,
            .event_type = row.event_type,
        });
    }

    /// Buffer registrar economics for (protocol, namehash); last write wins.
    pub fn setEconomics(self: *WriteBuffer, protocol: models.Protocol, namehash: Hash, label_name: []const u8, base_cost: u256, premium: u256, referrer: ?Hash) !void {
        var nh_buf: [66]u8 = undefined;
        const key = try std.fmt.allocPrint(self.allocator, "{s}|{s}", .{ protocol.toString(), namehash.toHexBuf(&nh_buf) });
        errdefer self.allocator.free(key);
        const label_dup = try self.allocator.dupe(u8, label_name);
        errdefer self.allocator.free(label_dup);
        const gop = try self.economics.getOrPut(key);
        if (gop.found_existing) {
            self.allocator.free(key);
            self.allocator.free(gop.value_ptr.label_name);
        }
        gop.value_ptr.* = .{
            .protocol = protocol,
            .namehash = namehash,
            .label_name = label_dup,
            .base_cost = base_cost,
            .premium = premium,
            .referrer = referrer,
        };
    }

    /// Buffer a Resolver entity binding; the first sighting per
    /// (protocol, namehash, address) wins, like the conflict-ignoring insert.
    pub fn addResolverEntity(self: *WriteBuffer, protocol: models.Protocol, address: []const u8, namehash: []const u8, name: []const u8, block_number: u64, timestamp: i64) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s}|{s}|{s}", .{ protocol.toString(), namehash, address });
        errdefer self.allocator.free(key);
        const gop = try self.resolver_entity_keys.getOrPut(key);
        if (gop.found_existing) {
            self.allocator.free(key);
            return;
        }
        const address_dup = try self.allocator.dupe(u8, address);
        errdefer self.allocator.free(address_dup);
        const name_dup = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_dup);
        const namehash_dup = try self.allocator.dupe(u8, namehash);
        errdefer self.allocator.free(namehash_dup);
        try self.resolver_entities.append(self.allocator, .{
            .protocol = protocol,
            .address = address_dup,
            .name = name_dup,
            .namehash = namehash_dup,
            .block_number = block_number,
            .timestamp = timestamp,
        });
    }

    /// Buffer an account observation, merging like the upsert does (seen
    /// flags OR, first-seen MIN).
    pub fn observeAccount(self: *WriteBuffer, protocol: models.Protocol, address: []const u8, block_number: u64, timestamp: i64) !void {
        if (self.account_index.get(address)) |idx| {
            const a = &self.accounts.items[idx];
            if (protocol == .v1) a.seen_v1 = true else a.seen_v2 = true;
            if (block_number < a.first_seen_block) a.first_seen_block = block_number;
            if (timestamp < a.first_seen_timestamp) a.first_seen_timestamp = timestamp;
            return;
        }
        const address_dup = try self.allocator.dupe(u8, address);
        errdefer self.allocator.free(address_dup);
        try self.accounts.append(self.allocator, .{
            .address = address_dup,
            .seen_v1 = protocol == .v1,
            .seen_v2 = protocol == .v2,
            .first_seen_block = block_number,
            .first_seen_timestamp = timestamp,
        });
        errdefer _ = self.accounts.pop();
        try self.account_index.put(address_dup, self.accounts.items.len - 1);
    }

    pub fn hasPendingNames(self: *const WriteBuffer) bool {
        return self.names.count() > 0;
    }

    /// The names tier of `flush`, also run by the names barrier: every buffered
    /// INSERT (chain order) and pending field update lands in the database and
    /// the map empties, so a following direct names read/write sees exactly
    /// the direct path's state. Re-entrant calls (the storage functions used
    /// here hit the barrier themselves) are no-ops.
    pub fn flushNames(self: *WriteBuffer, db: *Database) !void {
        if (self.flushing_names or self.names.count() == 0) return;
        self.flushing_names = true;
        defer self.flushing_names = false;
        var stats: NamesFlushStats = .{};
        try self.flushNamesInner(db, &stats);
        var it = self.names.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.record) |*rec| freeNameStrings(self.allocator, rec);
        }
        self.names.clearRetainingCapacity();
    }

    const NamesFlushStats = struct {
        inserted: usize = 0,
        updated: usize = 0,
        op_ns: [9]i128 = @splat(0),
        op_count: [9]usize = @splat(0),
    };

    pub fn flush(self: *WriteBuffer, db: *Database) !void {
        const timer = zsys.milliTimestamp();
        var stats: NamesFlushStats = .{};
        self.flushing_names = true;
        self.flushNamesInner(db, &stats) catch |err| {
            self.flushing_names = false;
            return err;
        };
        self.flushing_names = false;
        const names_inserted = stats.inserted;
        const names_updated = stats.updated;
        const op_ns = stats.op_ns;
        const op_count = stats.op_count;
        const names_ms = zsys.milliTimestamp() - timer;
        try self.flushRest(db, timer, names_inserted, names_updated, names_ms, op_ns, op_count);
    }

    fn flushNamesInner(self: *WriteBuffer, db: *Database, stats: *NamesFlushStats) !void {
        var names_inserted: usize = 0;
        var names_updated: usize = 0;
        var op_ns: [9]i128 = @splat(0);
        var op_count: [9]usize = @splat(0);

        // 1. Flush names (events may reference names). New names are collected
        // and written in one multi-row upsert pass below — on a remote
        // Postgres the per-row round trips dominated the flush.
        const SeqName = struct { seq: u64, name: models.Name };
        var new_names: std.ArrayList(SeqName) = .empty;
        defer new_names.deinit(self.allocator);
        // Owner/registrant/resolver and registrar-expiry updates to existing rows
        // (the bulk shapes: V2 mint Transfer + ResolverUpdated, V1 NewOwner +
        // NameRenewed) go out as one multi-row statement per column instead of
        // one per name. The batches run after the loop, so a name's expiry still
        // lands after its unwrap/wrapper-state writes, as in the per-row path.
        var owner_rows: std.ArrayList(bulk_entities.NameAddressUpdate) = .empty;
        defer owner_rows.deinit(self.allocator);
        var expiry_rows: std.ArrayList(bulk_entities.NameExpiryUpdate) = .empty;
        defer expiry_rows.deinit(self.allocator);
        var registrant_rows: std.ArrayList(bulk_entities.NameAddressUpdate) = .empty;
        defer registrant_rows.deinit(self.allocator);
        var resolver_rows: std.ArrayList(bulk_entities.NameAddressUpdate) = .empty;
        defer resolver_rows.deinit(self.allocator);

        var it = self.names.iterator();
        while (it.next()) |entry| {
            const bn = entry.value_ptr;

            if (bn.is_new) {
                // Record has all updates already applied; strings stay owned by
                // the buffer until the map is cleared after the batch insert.
                try new_names.append(self.allocator, .{ .seq = bn.seq, .name = bn.record.? });
            } else {
                // Apply individual updates to existing DB record
                const namehash = Hash{ .bytes = entry.key_ptr.namehash };
                const key_protocol = entry.key_ptr.protocol;
                const batched_only = bn.migrated_to == null and bn.wrapper_state == null and
                    !bn.unwrap and bn.fuses_update == null and bn.wrapper_expiry_update == null and
                    bn.wrapper_renewal == null and (bn.owner != null or bn.registrant != null or bn.resolver != null or bn.expiry != null);
                if (batched_only) {
                    if (bn.owner) |owner| try owner_rows.append(self.allocator, .{ .protocol = key_protocol, .namehash = namehash, .value = owner });
                    if (bn.expiry) |expiry| try expiry_rows.append(self.allocator, .{ .namehash = namehash, .expires = expiry });
                    if (bn.registrant) |registrant| try registrant_rows.append(self.allocator, .{ .protocol = key_protocol, .namehash = namehash, .value = registrant });
                    if (bn.resolver) |resolver| try resolver_rows.append(self.allocator, .{ .protocol = key_protocol, .namehash = namehash, .value = resolver });
                    names_updated += 1;
                    continue;
                }

                // Unwrap must come before other wrapper updates
                if (bn.unwrap) {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.updateNameUnwrapperState(db, namehash);
                    op_ns[1] += zsys.nanoTimestamp() - t0;
                    op_count[1] += 1;
                }

                // Full wrapper state (from NameWrapped)
                if (bn.wrapper_state) |ws| {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.updateNameWrapperState(db, namehash, ws.fuses, ws.expiry);
                    op_ns[2] += zsys.nanoTimestamp() - t0;
                    op_count[2] += 1;
                }

                // Migration takes precedence over plain owner update — it sets
                // both `owner` and `migrated=true` in one statement.
                if (bn.migrated_to) |controller| {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.markNameMigrated(db, namehash, controller);
                    op_ns[3] += zsys.nanoTimestamp() - t0;
                    op_count[3] += 1;
                } else if (bn.owner) |owner| {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.updateNameOwner(db, key_protocol, namehash, owner);
                    op_ns[3] += zsys.nanoTimestamp() - t0;
                    op_count[3] += 1;
                }
                if (bn.registrant) |registrant| {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.updateNameRegistrant(db, key_protocol, namehash, registrant);
                    op_ns[8] += zsys.nanoTimestamp() - t0;
                    op_count[8] += 1;
                }
                if (bn.expiry) |expiry| try expiry_rows.append(self.allocator, .{ .namehash = namehash, .expires = expiry });
                if (bn.resolver) |resolver| {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.updateNameResolver(db, key_protocol, namehash, resolver);
                    op_ns[5] += zsys.nanoTimestamp() - t0;
                    op_count[5] += 1;
                }
                if (bn.fuses_update) |fuses| {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.updateNameWrapperFuses(db, namehash, fuses);
                    op_ns[6] += zsys.nanoTimestamp() - t0;
                    op_count[6] += 1;
                }
                if (bn.wrapper_expiry_update) |exp| {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.updateNameWrapperExpiry(db, namehash, exp);
                    op_ns[7] += zsys.nanoTimestamp() - t0;
                    op_count[7] += 1;
                }
                if (bn.wrapper_renewal) |exp| {
                    const t0 = zsys.nanoTimestamp();
                    try names_storage.updateV1WrapperRenewal(db, namehash, exp);
                    op_ns[7] += zsys.nanoTimestamp() - t0;
                    op_count[7] += 1;
                }
                names_updated += 1;
            }
        }
        if (new_names.items.len > 0) {
            std.mem.sort(SeqName, new_names.items, {}, struct {
                fn lessThan(_: void, a: SeqName, b: SeqName) bool {
                    return a.seq < b.seq;
                }
            }.lessThan);
            var ordered: std.ArrayList(models.Name) = .empty;
            defer ordered.deinit(self.allocator);
            try ordered.ensureTotalCapacity(self.allocator, new_names.items.len);
            for (new_names.items) |sn| ordered.appendAssumeCapacity(sn.name);
            const t0 = zsys.nanoTimestamp();
            try names_storage.insertNamesBatch(db, ordered.items);
            op_ns[0] += zsys.nanoTimestamp() - t0;
            op_count[0] += ordered.items.len;
            names_inserted = ordered.items.len;
        }
        if (owner_rows.items.len > 0) {
            const t0 = zsys.nanoTimestamp();
            try bulk_entities.updateNameAddressColumnBatch(db, .owner, owner_rows.items);
            op_ns[3] += zsys.nanoTimestamp() - t0;
            op_count[3] += owner_rows.items.len;
        }
        if (registrant_rows.items.len > 0) {
            const t0 = zsys.nanoTimestamp();
            try bulk_entities.updateNameAddressColumnBatch(db, .registrant, registrant_rows.items);
            op_ns[8] += zsys.nanoTimestamp() - t0;
            op_count[8] += registrant_rows.items.len;
        }
        if (expiry_rows.items.len > 0) {
            const t0 = zsys.nanoTimestamp();
            try bulk_entities.updateV1RenewalExpiryBatch(db, expiry_rows.items);
            op_ns[4] += zsys.nanoTimestamp() - t0;
            op_count[4] += expiry_rows.items.len;
        }
        if (resolver_rows.items.len > 0) {
            const t0 = zsys.nanoTimestamp();
            try bulk_entities.updateNameAddressColumnBatch(db, .resolver, resolver_rows.items);
            op_ns[5] += zsys.nanoTimestamp() - t0;
            op_count[5] += resolver_rows.items.len;
        }
        stats.inserted += names_inserted;
        stats.updated += names_updated;
        for (0..op_ns.len) |i| {
            stats.op_ns[i] += op_ns[i];
            stats.op_count[i] += op_count[i];
        }
    }

    fn flushRest(self: *WriteBuffer, db: *Database, timer: i64, names_inserted: usize, names_updated: usize, names_ms: i64, op_ns: [9]i128, op_count: [9]usize) !void {
        const wal_before = db.walFileSize() orelse 0;

        // 1b. Flush EAC roles — one deduped multi-row upsert (the map already
        // guarantees unique conflict keys, which Postgres requires within a
        // single INSERT ... ON CONFLICT statement) plus the rare buffered
        // deletes. See the `roles` field invariant: this only runs with the
        // reorg cursor disarmed, so no undo capture fires here — matching what
        // the direct path would have captured (nothing).
        var role_upserts: usize = 0;
        var role_deletes: usize = 0;
        if (self.roles.count() > 0) {
            var upserts: std.ArrayList(roles_storage.RoleUpsertRow) = .empty;
            defer upserts.deinit(self.allocator);
            try upserts.ensureTotalCapacity(self.allocator, self.roles.count());
            var role_it = self.roles.iterator();
            while (role_it.next()) |entry| {
                const r = entry.value_ptr;
                if (r.role_bitmap) |bitmap| {
                    upserts.appendAssumeCapacity(.{
                        .protocol = r.protocol,
                        .resource = r.resource,
                        .account = r.account,
                        .role_bitmap = bitmap,
                        .block_number = r.block_number,
                        .block_timestamp = r.block_timestamp,
                        .tx_hash = r.tx_hash,
                        .log_index = r.log_index,
                        .contract_address = r.contract_address,
                    });
                } else {
                    try roles_storage.deleteEACRole(db, r.protocol, r.resource, r.account, r.contract_address);
                    role_deletes += 1;
                }
            }
            if (upserts.items.len > 0) {
                // Chain order, not hash-map order: new rows get their serial
                // ids in (block, log_index) sequence, matching what the direct
                // per-event path would have assigned (the API tiebreaks equal
                // timestamps on id).
                std.mem.sort(roles_storage.RoleUpsertRow, upserts.items, {}, struct {
                    fn lessThan(_: void, a: roles_storage.RoleUpsertRow, b: roles_storage.RoleUpsertRow) bool {
                        if (a.block_number != b.block_number) return a.block_number < b.block_number;
                        return a.log_index < b.log_index;
                    }
                }.lessThan);
                try roles_storage.upsertEACRolesBatch(db, upserts.items);
                role_upserts = upserts.items.len;
            }
        }

        // 1c. Registrations in chain order (serial ids match the per-event
        // path), then the registrar economics by (protocol, namehash), then
        // Resolver entity bindings and account observations — each one
        // conflict-merging multi-row statement per chunk.
        const entities_timer = zsys.milliTimestamp();
        if (self.registrations.items.len > 0) {
            std.mem.sort(BufferedRegistration, self.registrations.items, {}, struct {
                fn lessThan(_: void, a: BufferedRegistration, b: BufferedRegistration) bool {
                    if (a.block_number != b.block_number) return a.block_number < b.block_number;
                    return a.log_index < b.log_index;
                }
            }.lessThan);
            var rows: std.ArrayList(bulk_entities.RegistrationRow) = .empty;
            defer rows.deinit(self.allocator);
            try rows.ensureTotalCapacity(self.allocator, self.registrations.items.len);
            for (self.registrations.items) |r| rows.appendAssumeCapacity(.{
                .protocol = r.protocol,
                .namehash = r.namehash,
                .label = r.label,
                .parent_name = r.parent_name,
                .registrant = r.registrant,
                .registered_at = r.registered_at,
                .expiry = r.expiry,
                .block_number = r.block_number,
                .tx_hash = r.tx_hash,
                .log_index = r.log_index,
                .event_type = r.event_type,
            });
            try bulk_entities.insertRegistrationsBatch(db, rows.items);
        }
        if (self.economics.count() > 0) {
            var rows: std.ArrayList(bulk_entities.EconomicsRow) = .empty;
            defer rows.deinit(self.allocator);
            try rows.ensureTotalCapacity(self.allocator, self.economics.count());
            var eit = self.economics.valueIterator();
            while (eit.next()) |e| rows.appendAssumeCapacity(.{
                .protocol = e.protocol,
                .namehash = e.namehash,
                .label_name = e.label_name,
                .base_cost = e.base_cost,
                .premium = e.premium,
                .referrer = e.referrer,
            });
            try bulk_entities.updateRegistrationEconomicsBatch(db, rows.items);
        }
        if (self.resolver_entities.items.len > 0) {
            var rows: std.ArrayList(bulk_entities.ResolverEntityRow) = .empty;
            defer rows.deinit(self.allocator);
            try rows.ensureTotalCapacity(self.allocator, self.resolver_entities.items.len);
            for (self.resolver_entities.items) |r| rows.appendAssumeCapacity(.{
                .protocol = r.protocol,
                .address = r.address,
                .name = r.name,
                .namehash = r.namehash,
                .block_number = r.block_number,
                .timestamp = r.timestamp,
            });
            try bulk_entities.upsertResolverEntitiesBatch(db, rows.items);
        }
        if (self.accounts.items.len > 0) {
            var rows: std.ArrayList(bulk_entities.AccountRow) = .empty;
            defer rows.deinit(self.allocator);
            try rows.ensureTotalCapacity(self.allocator, self.accounts.items.len);
            for (self.accounts.items) |a| rows.appendAssumeCapacity(.{
                .address = a.address,
                .seen_v1 = a.seen_v1,
                .seen_v2 = a.seen_v2,
                .first_seen_block = a.first_seen_block,
                .first_seen_timestamp = a.first_seen_timestamp,
            });
            try bulk_entities.upsertAccountsBatch(db, rows.items);
        }
        const entities_ms = zsys.milliTimestamp() - entities_timer;

        // 2. Repair placeholder-named buffered events before they land: the
        // mid-batch placeholder→real patch (updatePlaceholderEventsByName)
        // only reaches rows already in the table, so buffered events would
        // keep the "tokenId:…" denorm name and null namehash. The names table
        // is fully current at this point (names flushed above; V2 names write
        // direct), so one token-id lookup per placeholder event restores
        // byte-identical output vs the direct per-event path. A miss (or a
        // still-placeholder name) is left as-is — identical to direct mode
        // when no patch ever fired.
        // Registry-LESS resolution on purpose: the emitting contract of the
        // event is not necessarily the registry that owns the token (the
        // direct-mode patch matches by placeholder string, no registry).
        // Ambiguous tokens are absent from the map, so they conservatively
        // keep their placeholder. Batched: one IN-list sweep per protocol
        // instead of one point lookup per placeholder event (~7k per storm
        // batch) — exact, because nothing here writes the names table.
        var tokens_v1: std.ArrayList(u256) = .empty;
        defer tokens_v1.deinit(self.allocator);
        var tokens_v2: std.ArrayList(u256) = .empty;
        defer tokens_v2.deinit(self.allocator);
        for (self.events.items) |*event| {
            const placeholder = event.name orelse continue;
            if (!std.mem.startsWith(u8, placeholder, "tokenId:")) continue;
            const token = std.fmt.parseInt(u256, placeholder["tokenId:".len..], 10) catch continue;
            switch (event.protocol) {
                .v1 => try tokens_v1.append(self.allocator, token),
                .v2 => try tokens_v2.append(self.allocator, token),
            }
        }
        if (tokens_v1.items.len > 0 or tokens_v2.items.len > 0) {
            var res_v1 = try names_storage.resolveUniqueNamesByCanonicalIds(db, .v1, tokens_v1.items, self.allocator);
            defer names_storage.freeCanonicalNameResolutions(&res_v1, self.allocator);
            var res_v2 = try names_storage.resolveUniqueNamesByCanonicalIds(db, .v2, tokens_v2.items, self.allocator);
            defer names_storage.freeCanonicalNameResolutions(&res_v2, self.allocator);
            for (self.events.items) |*event| {
                const placeholder = event.name orelse continue;
                if (!std.mem.startsWith(u8, placeholder, "tokenId:")) continue;
                const token = std.fmt.parseInt(u256, placeholder["tokenId:".len..], 10) catch continue;
                const resolutions = switch (event.protocol) {
                    .v1 => &res_v1,
                    .v2 => &res_v2,
                };
                const found = resolutions.get(token_id_utils.getCanonicalId(token)) orelse continue;
                const real_name = found.name orelse continue;
                if (std.mem.startsWith(u8, real_name, "tokenId:")) continue;
                const dup = try self.allocator.dupe(u8, real_name);
                self.allocator.free(placeholder);
                event.name = dup;
                event.namehash = found.namehash;
            }
        }

        // Events still carrying a placeholder name land as such: keep the
        // ledger a superset of what is on disk.
        if (self.ledger) |ledger| {
            for (self.events.items) |event| {
                if (event.name) |n| ledger.noteName(n) catch {};
            }
        }

        // 3. Flush events — one multi-row conflict-ignoring INSERT per chunk.
        const events_timer = zsys.milliTimestamp();
        try events_storage.insertEventsBatch(db, self.events.items);
        try events_storage.insertEventAttributions(db, self.attributions.items);
        const events_ms = zsys.milliTimestamp() - events_timer;
        const wal_after = db.walFileSize() orelse wal_before;

        const elapsed = zsys.milliTimestamp() - timer;
        const entity_rows = self.registrations.items.len + self.economics.count() + self.resolver_entities.items.len + self.accounts.items.len;
        if (self.events.items.len > 0 or names_inserted > 0 or names_updated > 0 or role_upserts > 0 or role_deletes > 0 or entity_rows > 0) {
            if (names_ms > 5000) {
                const op_labels = [9][]const u8{ "ins", "unwrap", "wrapstate", "owner", "expiry", "resolver", "fuses", "wrapexp", "registrant" };
                for (op_labels, 0..) |label, i| {
                    if (op_count[i] > 0) {
                        std.log.info("    names breakdown: {s} {d} stmts in {d}ms", .{ label, op_count[i], @as(i64, @intCast(@divTrunc(op_ns[i], std.time.ns_per_ms))) });
                    }
                }
            }
            std.log.info("  Buffer flush: {d} events, {d} name inserts, {d} name updates, {d} role upserts, {d} role deletes, {d} registrations, {d} economics, {d} resolver entities, {d} accounts in {d}ms (names={d}ms entities={d}ms events={d}ms wal+={d}MB)", .{
                self.events.items.len,
                names_inserted,
                names_updated,
                role_upserts,
                role_deletes,
                self.registrations.items.len,
                self.economics.count(),
                self.resolver_entities.items.len,
                self.accounts.items.len,
                elapsed,
                names_ms,
                entities_ms,
                events_ms,
                (wal_after -| wal_before) / (1024 * 1024),
            });
        }

        // Reset for next chunk (frees all owned strings)
        self.reset();
    }

    // ========================================================================
    // HELPERS
    // ========================================================================

    /// Dupe all string fields of a Name so the buffer owns them.
    fn dupeName(allocator: std.mem.Allocator, name: models.Name) !models.Name {
        var result = name;

        result.name = if (name.name) |n| try allocator.dupe(u8, n) else null;
        errdefer if (result.name) |n| allocator.free(n);

        result.label = if (name.label) |l| try allocator.dupe(u8, l) else null;
        errdefer if (result.label) |l| allocator.free(l);

        result.parent_name = if (name.parent_name) |p| try allocator.dupe(u8, p) else null;
        errdefer if (result.parent_name) |p| allocator.free(p);

        result.wrapper_fuses = if (name.wrapper_fuses) |f| try allocator.dupe(u8, f) else null;
        errdefer if (result.wrapper_fuses) |f| allocator.free(f);

        result.v1_label_hash = if (name.v1_label_hash) |v| try allocator.dupe(u8, v) else null;

        return result;
    }

    /// Free all owned string fields of a Name record.
    fn freeNameStrings(allocator: std.mem.Allocator, name: *models.Name) void {
        if (name.name) |n| allocator.free(n);
        if (name.label) |l| allocator.free(l);
        if (name.parent_name) |p| allocator.free(p);
        if (name.wrapper_fuses) |f| allocator.free(f);
        if (name.v1_label_hash) |v| allocator.free(v);
        name.name = null;
        name.label = null;
        name.parent_name = null;
        name.wrapper_fuses = null;
        name.v1_label_hash = null;
    }
};

const testing = std.testing;

fn testAddr(n: u8) Address {
    var a: Address = .{ .bytes = [_]u8{0} ** 20 };
    a.bytes[19] = n;
    return a;
}

fn testV1Name(name: []const u8, label: []const u8, nh: Hash) models.Name {
    return .{ .name = name, .label = label, .parent_name = "eth", .namehash = nh, .protocol = .v1, .label_hash = Hash.zero, .parent_namehash = Hash.zero, .registry = testAddr(0), .owner = testAddr(1), .registrant = testAddr(1), .resolver = testAddr(0), .token_id = 0, .canonical_id = 0, .token_version = 0, .expiry = 100, .registry_locked = false, .migrated = false, .created_block = 0, .created_at = 0, .registered_at = 0, .updated_block = 0, .updated_at = 0, .is_wrapped = false, .wrapper_fuses = null, .wrapper_expiry = null, .is_v1_name = true, .v1_label_hash = null };
}

test "flushed renewal expiries are batched and still follow the same chunk's wrapper writes" {
    var database = try Database.init(testing.allocator, ":memory:");
    defer database.deinit();
    var wb = WriteBuffer.init(testing.allocator);
    defer wb.deinit();
    const wrapped_now = Hash{ .bytes = [_]u8{0xA1} ** 32 };
    const plain = Hash{ .bytes = [_]u8{0xB2} ** 32 };
    const unwrapped_now = Hash{ .bytes = [_]u8{0xC3} ** 32 };
    try database.insertName(testV1Name("a.eth", "a", wrapped_now));
    try database.insertName(testV1Name("b.eth", "b", plain));
    var c = testV1Name("c.eth", "c", unwrapped_now);
    c.is_wrapped = true;
    c.wrapper_expiry = 5_000;
    try database.insertName(c);

    // Wrapped in this chunk, then renewed: the renewal must see is_wrapped = 1.
    try wb.updateNameWrapperState(wrapped_now, 0, 5_000);
    try wb.updateV1RenewalExpiry(wrapped_now, 1_000);
    // A plain renewal next to an owner change: both go out batched.
    try wb.updateNameOwner(.v1, plain, testAddr(7));
    try wb.updateV1RenewalExpiry(plain, 2_000);
    // Unwrapped in this chunk, then renewed: no grace any more.
    try wb.clearNameWrapperState(unwrapped_now);
    try wb.updateV1RenewalExpiry(unwrapped_now, 3_000);
    try wb.flushNames(&database);

    var a = (try database.getNameByNamehash(wrapped_now)).?;
    defer a.deinit(database.allocator);
    try testing.expect(a.is_wrapped);
    try testing.expectEqual(@as(u64, 1_000 + 7_776_000), a.expiry);

    var b = (try database.getNameByNamehash(plain)).?;
    defer b.deinit(database.allocator);
    try testing.expectEqual(@as(u64, 2_000), b.expiry);
    try testing.expect(b.owner.eql(testAddr(7)));

    var cc = (try database.getNameByNamehash(unwrapped_now)).?;
    defer cc.deinit(database.allocator);
    try testing.expect(!cc.is_wrapped);
    try testing.expectEqual(@as(u64, 3_000), cc.expiry);
}

test "entity buffers dedupe and merge like the per-event writers" {
    var wb = WriteBuffer.init(testing.allocator);
    defer wb.deinit();
    const nh = Hash{ .bytes = [_]u8{7} ** 32 };
    const tx = Hash{ .bytes = [_]u8{9} ** 32 };

    // registrations: conflict key (protocol, tx, log_index) — a duplicate is dropped
    const row = bulk_entities.RegistrationRow{ .protocol = .v2, .namehash = nh, .label = "a", .parent_name = "eth", .registrant = testAddr(1), .registered_at = 1, .expiry = 2, .block_number = 10, .tx_hash = tx, .log_index = 3, .event_type = .label_registered };
    try wb.addRegistration(row);
    try wb.addRegistration(row);
    try testing.expectEqual(@as(usize, 1), wb.registrations.items.len);
    try testing.expectEqualStrings("a", wb.registrations.items[0].label);

    // economics: last write wins per (protocol, namehash)
    try wb.setEconomics(.v2, nh, "a", 100, 5, null);
    try wb.setEconomics(.v2, nh, "a", 200, 7, tx);
    try testing.expectEqual(@as(u32, 1), wb.economics.count());
    var eit = wb.economics.valueIterator();
    const econ = eit.next().?;
    try testing.expectEqual(@as(u256, 200), econ.base_cost);
    try testing.expect(econ.referrer != null);

    // resolver entities: first sighting wins
    try wb.addResolverEntity(.v2, "0xaa", "0x07", "a.eth", 10, 100);
    try wb.addResolverEntity(.v2, "0xaa", "0x07", "a.eth", 11, 101);
    try testing.expectEqual(@as(usize, 1), wb.resolver_entities.items.len);
    try testing.expectEqual(@as(u64, 10), wb.resolver_entities.items[0].block_number);

    // accounts: seen flags OR, first-seen MIN
    try wb.observeAccount(.v2, "0x01", 20, 2000);
    try wb.observeAccount(.v1, "0x01", 10, 1000);
    try wb.observeAccount(.v2, "0x02", 30, 3000);
    try testing.expectEqual(@as(usize, 2), wb.accounts.items.len);
    try testing.expect(wb.accounts.items[0].seen_v1 and wb.accounts.items[0].seen_v2);
    try testing.expectEqual(@as(u64, 10), wb.accounts.items[0].first_seen_block);
    try testing.expectEqual(@as(i64, 1000), wb.accounts.items[0].first_seen_timestamp);

    wb.reset();
    try testing.expectEqual(@as(usize, 0), wb.accounts.items.len);
    try testing.expectEqual(@as(u32, 0), wb.economics.count());
}

test "a direct row write discards buffered updates but not buffered inserts" {
    var wb = WriteBuffer.init(testing.allocator);
    defer wb.deinit();
    const nh = Hash{ .bytes = [_]u8{1} ** 32 };
    try wb.updateNameOwner(.v2, nh, testAddr(1));
    try wb.updateNameResolver(.v2, nh, testAddr(2));
    try testing.expectEqual(@as(u32, 1), wb.names.count());
    wb.discardPendingName(.v2, nh);
    try testing.expectEqual(@as(u32, 0), wb.names.count());

    const rec = models.Name{ .name = "x.eth", .label = "x", .parent_name = "eth", .namehash = nh, .protocol = .v1, .label_hash = Hash.zero, .parent_namehash = Hash.zero, .registry = testAddr(0), .owner = testAddr(1), .registrant = testAddr(1), .resolver = testAddr(0), .token_id = 0, .canonical_id = 0, .token_version = 0, .expiry = 0, .registry_locked = false, .migrated = false, .created_block = 0, .created_at = 0, .registered_at = 0, .updated_block = 0, .updated_at = 0, .is_wrapped = false, .wrapper_fuses = null, .wrapper_expiry = null, .is_v1_name = true, .v1_label_hash = null };
    try wb.insertName(rec);
    wb.discardPendingName(.v2, nh);
    try testing.expectEqual(@as(u32, 1), wb.names.count());
}
