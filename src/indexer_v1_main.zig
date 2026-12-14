const std = @import("std");
const config = @import("config.zig");
const indexer = @import("indexer/indexer.zig");
const db = @import("storage/database.zig");
const db_open = @import("storage/db_open.zig");

// Configure logging: filter debug logs, use file redirection in production
// Run with: ./ensv2-indexer-v1 > logs/indexer.log 2>&1 &
pub const std_options: std.Options = .{
    .log_level = .info, // Only show info, warn, err (no debug)
};

const CliMode = enum { index, backfill, repair_ensjs };

fn printHelp() void {
    std.debug.print(
        \\ENSv2 V1 Indexer
        \\
        \\Usage: ensv2-indexer-v1 [OPTIONS]
        \\
        \\Options:
        \\  --from-block <BLOCK>    Start indexing from this block number
        \\  --to-block <BLOCK>      Stop indexing at this block number (default: continuous)
        \\  --backfill              Rebuild names table from stored events (no RPC needed)
        \\  --repair-ensjs FIRST LAST [--apply]
        \\                          Repair V1 history and legacy text keys from cached logs.
        \\                          Inclusive, max 10000 blocks. Rolls back unless --apply.
        \\  --help                  Show this help message
        \\
        \\Configuration is loaded from .env file. Command-line flags override .env values.
        \\
    , .{});
}

const CliArgs = struct { mode: CliMode, from_block: ?u64, repair_range: ?[2]u64 = null, apply: bool = false };

fn parseArgs(process_args: std.process.Args, cfg: *config.Config) !CliArgs {
    var args = process_args.iterate();

    var mode: CliMode = .index;
    var from_block: ?u64 = null;
    var repair_range: ?[2]u64 = null;
    var apply = false;
    var index_options = false;

    // Skip program name
    _ = args.skip();

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--backfill")) {
            if (repair_range != null) return error.InvalidArgument;
            mode = .backfill;
        } else if (std.mem.eql(u8, arg, "--repair-ensjs")) {
            if (mode != .index) return error.InvalidArgument;
            mode = .repair_ensjs;
            repair_range = .{
                try std.fmt.parseInt(u64, args.next() orelse return error.InvalidArgument, 10),
                try std.fmt.parseInt(u64, args.next() orelse return error.InvalidArgument, 10),
            };
        } else if (std.mem.eql(u8, arg, "--apply")) {
            apply = true;
        } else if (std.mem.eql(u8, arg, "--from-block")) {
            index_options = true;
            if (args.next()) |block_str| {
                from_block = try std.fmt.parseInt(u64, block_str, 10);
                cfg.start_block = from_block.?;
            } else {
                std.log.err("--from-block requires a block number", .{});
                return error.InvalidArgument;
            }
        } else if (std.mem.eql(u8, arg, "--to-block")) {
            index_options = true;
            if (args.next()) |block_str| {
                cfg.end_block = try std.fmt.parseInt(u64, block_str, 10);
            } else {
                std.log.err("--to-block requires a block number", .{});
                return error.InvalidArgument;
            }
        } else {
            std.log.err("Unknown argument: {s}", .{arg});
            return error.InvalidArgument;
        }
    }

    if ((apply and repair_range == null) or (index_options and repair_range != null)) return error.InvalidArgument;
    return .{ .mode = mode, .from_block = from_block, .repair_range = repair_range, .apply = apply };
}

const process_allocator = @import("utils/process_allocator.zig");

pub fn main(init: std.process.Init) !void {
    // Configure SQLite for thread safety BEFORE any other operations
    db.configureSqliteThreadSafety();

    // libc malloc, thread-safe and shared with sqlite3. `DebugAllocator`
    // cannot back a sync of any length: it pins a whole 128 KiB bucket per
    // surviving small allocation, so RSS grows linearly per batch with no
    // leak present while `total_requested_bytes` reports single-digit MB.
    // See utils/process_allocator.zig for the measurements. `ALLOCATOR=debug`
    // opts back into it for a bounded leak-hunting run.
    const allocator = process_allocator.init();
    defer if (process_allocator.deinit()) std.log.warn("allocator reported leaks at shutdown", .{});
    const io = init.io;

    // Load configuration from .env
    var cfg = try config.Config.fromEnv(allocator);
    defer cfg.deinit();

    // Parse command-line arguments (override .env values)
    const cli = try parseArgs(init.minimal.args, &cfg);
    const mode = cli.mode;

    if (cli.repair_range) |range| {
        var existing = db.Database{
            .allocator = allocator,
            .backend = try db_open.selectBackend(allocator, cfg.backend_kind, cfg.database_path, cfg.database_url),
        };
        defer existing.deinit();
        const root = try @import("types/hash.zig").namehash(allocator, cfg.network.rootName());
        std.log.info("V1 ENSjs repair: {s} blocks {d}-{d}", .{ cfg.network.toString(), range[0], range[1] });
        const result = try @import("indexer/v1/ensjs_repair.zig").run(&existing, root, cfg.v1_contracts.base_registrar, range[0], range[1], cli.apply);
        std.log.info("{s}: {d} cached logs, {d} registrar links, {d} address events, {d} text keys, {d} text events", .{
            if (cli.apply) "Committed" else "Dry run rolled back", result.logs, result.links, result.addresses, result.keys, result.texts,
        });
        return;
    }

    std.log.info("ENSv2 V1 Indexer starting...", .{});
    std.log.info("Network: {s}", .{cfg.network.toString()});
    std.log.info("Database: {s}", .{cfg.database_path});

    // Initialize database (backend selected by config: SQLite path or DATABASE_URL).
    var database = try db_open.openFromConfig(allocator, cfg);
    defer database.deinit();
    database.setChainId(cfg.network.chainId());

    switch (cfg.backend_kind) {
        .sqlite => std.log.info("Database initialized: sqlite {s}", .{cfg.database_path}),
        .postgres => std.log.info("Database initialized: postgres (via DATABASE_URL)", .{}),
    }

    // --from-block resets this protocol's cursor, mirroring the combined binary,
    // so all three binaries interpret the flag identically.
    if (cli.from_block) |fb| {
        std.log.info("Resetting sync state to block {d}...", .{fb});
        try database.setSyncState(.v1, fb);
    }

    // In backfill mode, disable status server and webhooks to avoid DB lock contention
    if (mode == .backfill) {
        cfg.status_port = null;
        cfg.webhooks_enabled = false;
    }

    // Initialize indexer with only V1 client
    var idx = try indexer.Indexer.initSingleProtocol(allocator, io, cfg, &database, .v1, cfg.end_block);
    defer idx.deinit();

    switch (mode) {
        .repair_ensjs => unreachable,
        .backfill => {
            std.log.info("Running in --backfill mode: rebuilding V1 from the stored raw logs", .{});
            // Close the GraphQL gate (storage/sync_readiness.zig) while V1 is cleared and
            // rebuilt; it stays closed if the rebuild fails part-way.
            try idx.database.setSyncReady(.v1, false);
            try idx.clearReplayStatus();
            // No accounts rebuild here: it would wipe the table a V2 indexer sharing this
            // database serves from. The replayed handlers re-record V1's observations, and
            // the combined binary's --backfill rebuilds accounts in full.
            try idx.replayEventsToRebuildNames();
            try idx.writeReplayStatus();
            try idx.database.setSyncReady(.v1, true);
            std.log.info("Backfill complete. Exiting.", .{});
        },
        .index => {
            std.log.info("V1 RPC: [CONFIGURED]", .{});
            std.log.info("Start block: {d}", .{cfg.start_block});
            if (cfg.end_block) |end| {
                std.log.info("End block: {d}", .{end});
            } else {
                std.log.info("End block: continuous (will index indefinitely)", .{});
            }
            std.log.info("Batch size: {d}", .{cfg.batch_size});
            std.log.info("RPC rate limit: {d} req/s (outbound)", .{cfg.rpc_rate_limit_per_second});

            std.log.info("V1 Indexer started - indexing blocks...", .{});
            try idx.startSingleProtocol(.v1);
        },
    }
}

test {
    std.testing.refAllDecls(@This());
}
