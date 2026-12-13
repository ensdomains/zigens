const std = @import("std");
const zsys = @import("../../utils/system.zig");
const models = @import("../../types/models.zig");
const db = @import("../../storage/database.zig");
const Query = db.Query;
const Hash = @import("../../types/hash.zig").Hash;
const Address = @import("../../types/address.zig").Address;
const names_storage = @import("../../storage/names.zig");
const v1_names = @import("../../utils/v1_names.zig");
const ens_normalize = @import("../../utils/ens_normalize.zig");
const json = @import("../../utils/json.zig");
const LabelBackfill = @import("../label_backfill.zig").LabelBackfill;
const Indexer = @import("../indexer.zig").Indexer;

/// Backfill pre-migration names with labels from v1_labels table
/// This runs once after initial sync completes and v1_labels is populated
pub fn backfillPreMigrationNames(self: *Indexer) !void {
    // Check if backfill already completed
    {
        var check_q = Query.init(self.database, "SELECT completed FROM backfill_status WHERE task = 'pre_migration_names'") catch |err| {
            std.log.warn("Failed to check backfill status: {}", .{err});
            return;
        };
        defer check_q.deinit();
        // Best effort, like the init above: on Postgres a missing/!readable table
        // surfaces when the statement runs (Parse travels with Execute), not at init.
        if (check_q.step() catch false) {
            if (check_q.getInt(0) == 1) {
                std.log.info("Pre-migration names backfill already completed, skipping", .{});
                return;
            }
        }
    }

    std.log.info("Starting pre-migration names backfill...", .{});
    const count = try preMigrationPass(self, "");
    std.log.info("Pre-migration names backfill complete: {d} names created", .{count});

    // Mark backfill as completed
    mark: {
        const msql = self.database.upsertExprSql(
            self.database.allocator,
            "backfill_status",
            &.{ "task", "completed", "completed_at", "records_processed" },
            &.{ "'pre_migration_names'", "1", "?", "?" },
            .replace,
        ) catch break :mark;
        defer self.database.allocator.free(msql);
        var mq = Query.init(self.database, msql) catch break :mark;
        defer mq.deinit();
        mq.bindInt64(zsys.timestamp()) catch break :mark;
        mq.bindInt64(@intCast(count)) catch break :mark;
        mq.exec() catch {};
    }
}

/// The pre-migration pass without the completion marker, narrowed by `scope`
/// (SQL appended to the WHERE clause over `temp_pre_migration_names t`).
pub fn preMigrationPass(self: *Indexer, comptime scope: []const u8) !usize {
    // Query to join temp_pre_migration_names with v1_labels to resolve labels.
    // Only .eth-parented rows are reconstructible from a bare label: the Name
    // below is built as `<label>.eth` with its namehash recomputed against the
    // .eth node, so a temp row with any other parent (cross-parent labelhash
    // matches are possible) would be silently mis-attributed to `.eth`.
    const query_sql =
        \\SELECT t.namehash, t.label_hash, t.parent_node, t.owner, t.block_number,
        \\       t.tx_hash, t.log_index, t.created_at, v.label
        \\FROM temp_pre_migration_names t
        \\JOIN v1_labels v ON t.label_hash = v.token_id
        \\WHERE t.parent_node = '0x93cdeb708b7545dc668eb9280176169d1c33cfd8ed6f04690a0bcc88a93fc4ae'
    ++ scope;

    var q = try Query.init(self.database, query_sql);
    defer q.deinit();

    var count: usize = 0;
    while (try q.step()) {
        // Extract row data
        const block_number = q.getInt64(4);
        _ = q.getInt64(6); // log_index - not needed for name creation
        const created_at = q.getInt64(7);

        if (q.isNull(0) or q.isNull(1) or q.isNull(2) or
            q.isNull(3) or q.isNull(5) or q.isNull(8))
        {
            std.log.warn("Skipping row with null value in backfill", .{});
            continue;
        }

        const label = q.getTextSlice(8).?;
        const label_hash_str = q.getTextSlice(1).?;
        const owner_str = q.getTextSlice(3).?;

        // Allocate strings that will be owned by the Name struct
        const full_name = try std.fmt.allocPrint(self.allocator, "{s}.eth", .{label});
        errdefer self.allocator.free(full_name);

        const label_copy = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(label_copy);

        const parent_name_copy = try self.allocator.dupe(u8, "eth");
        errdefer self.allocator.free(parent_name_copy);

        // Compute hashes
        const namehash = v1_names.computeEthNamehash(label);
        const label_hash = v1_names.computeLabelHash(label);

        // ETH node hash (parent)
        const parent_namehash = try Hash.fromHex("93cdeb708b7545dc668eb9280176169d1c33cfd8ed6f04690a0bcc88a93fc4ae");

        // Parse addresses
        const owner = try Address.fromHex(owner_str);

        // ENS Registry contract address (where these NewOwner events came from)
        const registry = try Address.fromHex("00000000000C2E074eC69A0dFb2997BA6C7d2e1e");

        // Parse token_id from label_hash hex string to u256
        const token_id = try std.fmt.parseInt(u256, if (std.mem.startsWith(u8, label_hash_str, "0x")) label_hash_str[2..] else label_hash_str, 16);

        // Canonical ID is token_id with lower 32 bits cleared (for V1, just use token_id)
        const canonical_id = token_id;

        // V1 label hash for backfilling
        const v1_label_hash = try self.allocator.dupe(u8, label_hash_str);
        errdefer self.allocator.free(v1_label_hash);

        // Create the name entry
        var name = models.Name{
            .protocol = .v1,
            .name = full_name,
            .namehash = namehash,
            .label = label_copy,
            .label_hash = label_hash,
            .parent_name = parent_name_copy,
            .parent_namehash = parent_namehash,
            .registry = registry,
            .owner = owner,
            .registrant = owner, // Original registrant from backfilled data
            .resolver = Address.zero,
            .token_id = token_id,
            .canonical_id = canonical_id,
            .token_version = 1,
            .expiry = 0,
            .registry_locked = false,
            .migrated = false,
            .created_block = @intCast(block_number),
            .created_at = @intCast(created_at),
            .registered_at = @intCast(created_at),
            .updated_block = @intCast(block_number),
            .updated_at = @intCast(created_at),
            .is_wrapped = false,
            .wrapper_fuses = null,
            .wrapper_expiry = null,
            .is_v1_name = true,
            .v1_label_hash = v1_label_hash,
            // Provenance: every temp_pre_migration_names row came from the
            // legacy 0x314159 registry (the only pre-migration fetch source);
            // the default false mislabeled backfilled rows as new-registry.
            .is_legacy = true,
        };

        // Check if name already exists (from V1 events processed during sync)
        const existing_name = names_storage.getNameByNamehashAndProtocol(self.database, namehash, .v1) catch null;

        if (existing_name) |existing| {
            // Free the existing name record (we only needed to check existence)
            var existing_copy = existing;
            existing_copy.deinit(self.allocator);
            // Name exists from V1 events - only update creation date if ours is earlier
            names_storage.updateNameCreationDateIfEarlier(
                self.database,
                namehash,
                @intCast(block_number),
                @intCast(created_at),
            ) catch |err| {
                std.log.warn("Failed to update creation date for {s}: {}", .{ full_name, err });
                name.deinit(self.allocator);
                continue;
            };
            std.log.debug("Updated creation date for existing name: {s}", .{full_name});
        } else {
            // Name doesn't exist - create it
            self.insertName(name) catch |err| {
                std.log.warn("Failed to backfill name {s}: {}", .{ name.name.?, err });
                name.deinit(self.allocator);
                continue;
            };
            std.log.debug("Created new name from backfill: {s}", .{full_name});
        }

        // Record migration history entry
        const tx_hash_str = q.getTextSlice(5).?;
        const namehash_hex = try namehash.toHex(self.allocator);

        history: {
            const hsql = self.database.upsertExprSql(
                self.database.allocator,
                "name_history",
                &.{ "protocol", "namehash", "name", "change_type", "old_value", "new_value", "block_number", "tx_hash", "log_index", "timestamp" },
                &.{ "?", "?", "?", "'migration'", "NULL", "'Migrated from temporary registrar'", "?", "?", "0", "?" },
                .ignore,
            ) catch break :history;
            defer self.database.allocator.free(hsql);
            var hq = Query.init(self.database, hsql) catch break :history;
            defer hq.deinit();
            hq.bindText("v1") catch break :history;
            hq.bindText(namehash_hex) catch break :history;
            hq.bindText(full_name) catch break :history;
            hq.bindInt64(@intCast(block_number)) catch break :history;
            hq.bindText(tx_hash_str) catch break :history;
            hq.bindInt64(created_at) catch break :history;
            hq.exec() catch {
                std.log.warn("Failed to insert migration history for {s}", .{full_name});
            };
        }

        self.allocator.free(namehash_hex);

        // Free allocated memory
        name.deinit(self.allocator);

        count += 1;
        if (count % 100 == 0) {
            std.log.info("Backfilled {d} pre-migration names...", .{count});
        }
    }

    return count;
}

/// Retroactive recovery for .eth 2LD names that were missed during initial indexing.
/// When BaseRegistrar NameRegistered fires before the ETH Controller event (cross-chunk race),
/// the handler stores the event but skips name creation because the label isn't in v1_labels yet.
/// Once the label is later resolved (by ETH Controller NameRegistered/NameRenewed), this function
/// finds v1_labels entries without corresponding name records and creates them.
pub fn backfillMissingEth2LDNames(self: *Indexer) !void {
    // Idempotent: rerun on every sync-complete to catch chunk-boundary races at the indexing head.
    std.log.info("Starting missing .eth 2LD names backfill...", .{});

    // Find v1_labels entries that don't have a corresponding name record
    const query_sql =
        \\SELECT l.token_id, l.label, l.namehash, l.first_seen_block, l.first_seen_tx, l.source
        \\FROM v1_labels l
        \\LEFT JOIN names n ON l.namehash = n.namehash AND n.protocol = 'v1'
        \\WHERE n.namehash IS NULL
    ;

    var q = try Query.init(self.database, query_sql);
    defer q.deinit();

    var total_found: usize = 0;
    var created_count: usize = 0;
    const tx = @import("../../storage/transactions.zig");

    // Use transaction for bulk insert speed (individual auto-commits are very slow)
    try tx.beginTransaction(self.database);

    while (try q.step()) {
        const token_id_str = q.getTextSlice(0) orelse continue;
        const label = q.getTextSlice(1) orelse continue;
        const namehash_hex = q.getTextSlice(2) orelse continue;
        const first_seen_block = q.getInt64(3);

        total_found += 1;

        // Verify this is an .eth 2LD by checking the namehash matches computeEthNamehash(label)
        const computed_namehash = v1_names.computeChildNamehash(self.root_node, label);
        const stored_namehash = Hash.fromHex(namehash_hex) catch continue;

        if (!std.mem.eql(u8, &computed_namehash.bytes, &stored_namehash.bytes)) {
            // Not an .eth 2LD (subdomain with different parent) - skip
            continue;
        }

        // This is an .eth 2LD - try to find owner and expiry from events table
        var owner = Address.zero;
        var expiry: u64 = 0;
        var reg_timestamp: i64 = zsys.timestamp();
        var reg_block: i64 = first_seen_block;

        // Registration events for this name (ETH Controller events have namehash set):
        // the first one dates the name, the latest one carries its current owner/expiry.
        // `data` is parsed here rather than with json_extract, which Postgres lacks.
        event_lookup: {
            var eq = Query.init(self.database,
                \\SELECT data, timestamp, block_number
                \\FROM events
                \\WHERE namehash = ? AND event_type = 'NameRegistered' AND protocol = 'v1'
                \\ORDER BY block_number ASC, log_index ASC
            ) catch {
                std.log.debug("Failed to query events for owner/expiry, using defaults", .{});
                break :event_lookup;
            };
            defer eq.deinit();
            eq.bindText(namehash_hex) catch break :event_lookup;

            var first = true;
            while (eq.step() catch false) {
                if (first) {
                    reg_timestamp = eq.getInt64(1);
                    reg_block = eq.getInt64(2);
                    first = false;
                }
                const data = eq.getTextSlice(0) orelse continue;
                if (json.extractStringField(data, "owner")) |owner_hex| {
                    owner = Address.fromHex(owner_hex) catch owner;
                }
                if (json.extractIntField(data, "expires")) |exp| {
                    if (exp >= 0) expiry = @intCast(exp);
                }
            }
        }

        // Parse token_id from hex string to u256
        const clean_token_id = if (std.mem.startsWith(u8, token_id_str, "0x")) token_id_str[2..] else token_id_str;
        const token_id = std.fmt.parseInt(u256, clean_token_id, 16) catch continue;

        // Compute derived values
        const label_hash = v1_names.computeLabelHash(label);
        const parent_namehash = self.root_node;
        const registry = self.config.v1_contracts.ens_registry;

        // Allocate owned strings for the Name struct
        const full_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ label, self.root_name });
        const label_copy = try self.allocator.dupe(u8, label);
        const parent_name_copy = try self.allocator.dupe(u8, self.root_name);
        const v1_label_hash = try self.allocator.dupe(u8, token_id_str);

        var name = models.Name{
            .protocol = .v1,
            .name = full_name,
            .namehash = stored_namehash,
            .label = label_copy,
            .label_hash = label_hash,
            .parent_name = parent_name_copy,
            .parent_namehash = parent_namehash,
            .registry = registry,
            .owner = owner,
            .registrant = owner,
            .resolver = Address.zero,
            .token_id = token_id,
            .canonical_id = token_id, // V1 doesn't use versioning
            // Match the LIVE registrar path and the replay arm, which both write
            // token_version = 0 for registrar 2LDs — a heal-created row must be
            // byte-identical to the row live indexing would have produced. (The
            // pre-migration backfill above keeps 1 for its temp-registrar rows.)
            .token_version = 0,
            .expiry = expiry,
            .registry_locked = false,
            .migrated = false,
            .created_block = @intCast(reg_block),
            .created_at = reg_timestamp,
            .registered_at = reg_timestamp,
            .updated_block = @intCast(reg_block),
            .updated_at = zsys.timestamp(),
            .is_wrapped = false,
            .wrapper_fuses = null,
            .wrapper_expiry = null,
            .is_v1_name = true,
            .v1_label_hash = v1_label_hash,
        };
        defer name.deinit(self.allocator);

        self.insertName(name) catch |err| {
            std.log.warn("Failed to create missing .eth 2LD name {s}: {}", .{ full_name, err });
            continue;
        };

        std.log.debug("Created missing .eth 2LD name: {s}", .{full_name});
        created_count += 1;

        if (created_count % 50_000 == 0) {
            // Periodic commit to bound WAL size (cursor stays valid within same connection)
            tx.commitTransaction(self.database) catch |err| {
                std.log.err("Failed to commit batch: {}", .{err});
            };
            try tx.beginTransaction(self.database);
            std.log.info("Created {d} missing .eth 2LD names...", .{created_count});
        } else if (created_count % 1000 == 0) {
            std.log.info("Created {d} missing .eth 2LD names...", .{created_count});
        }
    }

    // Commit final batch
    tx.commitTransaction(self.database) catch |err| {
        std.log.err("Failed to commit final batch: {}", .{err});
    };

    std.log.info("Missing .eth 2LD backfill complete: found {d} labels without names, created {d} records", .{ total_found, created_count });
}

/// Replace a `.eth` 2LD's `[labelhash]` placeholder with `label` and carry the new name
/// down to its subnames and onto its registrations. A no-op unless the row exists and
/// still holds a placeholder. The caller guarantees `namehash` is `label` under the
/// root node. Returns whether it healed the row.
pub fn healEth2LDPlaceholder(self: *Indexer, namehash: Hash, label: []const u8) !bool {
    var existing = (try names_storage.getNameByNamehashAndProtocol(self.database, namehash, .v1)) orelse return false;
    defer existing.deinit(self.allocator);
    const current = existing.label orelse return false;
    if (current.len == 0 or current[0] != '[') return false;

    const full_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ label, self.root_name });
    defer self.allocator.free(full_name);
    try names_storage.updateNameLabel(self.database, .v1, namehash, label, full_name, ens_normalize.nameIsNormalized(self.allocator, full_name));
    _ = try names_storage.renameDescendants(self.database, self.allocator, .v1, namehash, full_name, ens_normalize.nameIsNormalized);
    try self.database.fillRegistrationLabelName(.v1, namehash, label);
    return true;
}

/// Heal every `.eth` 2LD that still holds a `[labelhash]` placeholder although
/// v1_labels has its label. Only a controller registration and a NameWrapper wrap
/// write a learned label onto an existing row, so a name whose label arrived some
/// other way stayed a placeholder: an auction-era name known only by hash until a
/// controller renewal named it, renewed during a bulk sync (which skips the live
/// heal), or labelled by `backfillPreMigrationNames`, which only re-dates a row that
/// already exists. Runs at every sync completion (bulk or not, since a small-gap start
/// still buffers V1 writes) and after a V1 replay. Idempotent: a healed row drops out
/// of the candidate set.
pub fn healEth2LDPlaceholders(self: *Indexer) !void {
    try self.database.namesBarrier();
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Candidate = struct { namehash: Hash, label: []const u8 };
    var candidates: std.ArrayList(Candidate) = .empty;
    {
        var q = try Query.init(self.database,
            \\SELECT l.namehash, l.label
            \\FROM v1_labels l
            \\JOIN names n ON n.namehash = l.namehash AND n.protocol = 'v1'
            \\WHERE substr(n.label, 1, 1) = '['
        );
        defer q.deinit();
        while (try q.step()) {
            const namehash = (try q.getHash(0)) orelse continue;
            const label = q.getTextSlice(1) orelse continue;
            if (!v1_names.computeChildNamehash(self.root_node, label).eql(namehash)) continue;
            try candidates.append(a, .{ .namehash = namehash, .label = try a.dupe(u8, label) });
        }
    }
    if (candidates.items.len == 0) return;

    try self.database.beginTransaction();
    errdefer self.database.rollbackTransaction();
    var healed: usize = 0;
    for (candidates.items) |c| {
        if (try healEth2LDPlaceholder(self, c.namehash, c.label)) healed += 1;
    }
    try self.database.commitTransaction();
    std.log.info("Healed {d} .eth 2LD placeholder name(s) from v1_labels", .{healed});
}

/// Apply the V1→V2 migration carry-over to V2 rows indexed before their V1 source row
/// existed. When V1 and V2 share a database but V1 syncs later (or lags behind), V2's
/// LabelRegistered handler finds no V1 row and leaves `v1_label_hash` (and, for LOCKED
/// migrations of wrapped names, the wrapper fuses/expiry) unset. Mirrors the carry-over
/// in handleLabelRegistered and the V2 replay: the migration kind is the `sender` of the
/// name's latest LabelRegistered event. One statement for every candidate; idempotent,
/// since a linked row drops out of the candidate set.
pub fn relinkMigratedV2Names(self: *Indexer) !void {
    const database = self.database;
    try database.namesBarrier();

    // Not block-owned, so never captured: a V2 indexer sharing the database may
    // have its cursor armed, and a captured row would be replayed back to its
    // unlinked state by the next V2 reorg.
    const reorg_undo = @import("../../storage/reorg_undo.zig");
    try database.beginTransaction();
    errdefer database.rollbackTransaction();
    try reorg_undo.suppressCapture(database);

    var q = try Query.init(database, if (database.isPostgres()) RELINK_PG else RELINK_SQLITE);
    defer q.deinit();
    const c = self.config.v1_contracts;
    for (0..4) |_| try bindController(&q, c.locked_migration_controller);
    try bindController(&q, c.unlocked_migration_controller);
    try q.exec();
    const relinked = q.changes();
    database.noteNamesBulkWrite();

    try reorg_undo.resumeCapture(database);
    try database.commitTransaction();
    if (relinked > 0) std.log.info("Relinked {d} migrated V2 name(s) to their V1 source rows", .{relinked});
}

/// A disabled (zero) controller binds NULL so it matches no sender, like
/// getMigrationKind's isActiveContract guard.
fn bindController(q: *Query, controller: Address) !void {
    if (controller.isZero()) return q.bindNull();
    var buf: [42]u8 = undefined;
    try q.bindText(controller.toHexBuf(&buf));
}

fn RelinkSql(comptime sender_expr: []const u8) type {
    return struct {
        const locked_wrapped = "c.sender = LOWER(?) AND v.is_wrapped = 1";
        const sql =
            "WITH c AS (SELECT n.namehash AS namehash, LOWER((SELECT " ++ sender_expr ++
            " FROM events e WHERE e.protocol = 'v2' AND e.namehash = n.namehash AND e.event_type = 'LabelRegistered'" ++
            " ORDER BY e.block_number DESC, e.log_index DESC LIMIT 1)) AS sender" ++
            " FROM names n WHERE n.protocol = 'v2' AND n.migrated = 1 AND n.v1_label_hash IS NULL)" ++
            " UPDATE names SET v1_label_hash = v.label_hash," ++
            " is_wrapped = CASE WHEN " ++ locked_wrapped ++ " THEN 1 ELSE names.is_wrapped END," ++
            " wrapper_fuses = CASE WHEN " ++ locked_wrapped ++ " THEN v.wrapper_fuses ELSE names.wrapper_fuses END," ++
            " wrapper_expiry = CASE WHEN " ++ locked_wrapped ++ " THEN v.wrapper_expiry ELSE names.wrapper_expiry END" ++
            " FROM c JOIN names v ON v.protocol = 'v1' AND v.namehash = c.namehash" ++
            " WHERE names.protocol = 'v2' AND names.namehash = c.namehash" ++
            " AND (c.sender = LOWER(?) OR c.sender = LOWER(?))";
    };
}

// `json_extract` is SQLite-only; the Postgres form matches dialect.jsonExtract.
const RELINK_SQLITE = RelinkSql("json_extract(e.data, '$.sender')").sql;
const RELINK_PG = RelinkSql("(e.data::jsonb ->> 'sender')").sql;

/// Backfill unknown subdomain labels from transaction calldata
/// This runs after initial sync completes to resolve labels that weren't in events
pub fn backfillUnknownLabels(self: *Indexer) !void {
    // Get statistics first
    var label_backfill = LabelBackfill.init(self.allocator, self.v1_client, self.database, if (self.rainbow != null) &self.rainbow.? else null);
    const stats = try label_backfill.getStats();

    if (stats.total == 0) {
        std.log.info("No unknown labels to backfill", .{});
        return;
    }

    std.log.info("Starting unknown labels backfill...", .{});
    std.log.info("  Total unknown labels: {d}", .{stats.total});
    std.log.info("  Pending (0 attempts): {d}", .{stats.pending});
    std.log.info("  Retrying (1-2 attempts): {d}", .{stats.retrying});
    std.log.info("  Failed (3+ attempts): {d}", .{stats.failed});

    const resolved = try label_backfill.backfillAll();

    std.log.info("Unknown labels backfill complete: {d} labels resolved", .{resolved});

    // Get final stats
    const final_stats = try label_backfill.getStats();
    if (final_stats.total > 0) {
        std.log.warn("  Remaining unknown labels: {d}", .{final_stats.total});
        std.log.warn("  Failed after 3 attempts: {d}", .{final_stats.failed});
    }
}
