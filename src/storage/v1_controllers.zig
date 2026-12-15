const std = @import("std");
const db_module = @import("database.zig");
const reorg_undo = @import("reorg_undo.zig");
const Database = db_module.Database;
const Query = db_module.Query;
const Address = @import("../types/address.zig").Address;

/// A partial mainnet sync may start after ControllerAdded. Never reactivate
/// a removed controller or seed these addresses on another chain.
pub fn seedMainnet(database: *Database) !void {
    try database.exec(
        \\INSERT INTO v1_controllers (controller_address, added_block_number, is_active, added_tx_hash) VALUES
        \\('0x4fe4e666be5752f1fdd210f4ab5de2cc26e3e0e8', 9380422, 1, '0xeec39f7b60f177691601b4c4f90ea31d7f27344824abceda3f4417772d7b715e'),
        \\('0x60c7c2a24b5e86c38639fd1586917a8fef66a56d', 9380466, 1, '0xbd27ed3473911a633d4df33f0666674f0d02906e812d30b4a0d08f00a0f8ba04'),
        \\('0xcf60916b6cb4753f58533808fa610fcbd4098ec0', 9381046, 1, '0x5c83b117a84e88341c70df551f8be393e2989a4f6ca0395f8089cc3a1e8439a1'),
        \\('0x6109dd117aa5486605fc85e040ab00163a75c662', 9411159, 1, '0x83e31c88aef44ba2ce964cec50141d7322d5c3e97c46ddf5dcc52cfdc53f9b0d'),
        \\('0x283af0b28c62c092c9727f1ee09c02ca627eb7f5', 9456489, 1, '0x4e1532fbb95ec440a816d3ff5e49280796a03117b703adbea82de0897850861f'),
        \\('0xd4416b13d2b3a9abae7acd5d6c2bbdbe25686401', 16996231, 1, '0x47fc32e0e2882dac1691464e3aa93126f6963ca8ae651c30b7721555c3aedc6d'),
        \\('0x59e16fccd424cc24e280be16e11bcd56fb0ce547', 23044126, 1, '0xa4da70aac93eeee2be6c74d3c496451a07195e46127be573dd218886caef505a')
        \\ON CONFLICT(controller_address) DO NOTHING
    );
}

/// Add a controller to the v1_controllers table
pub fn addController(
    database: *Database,
    controller_address: Address,
    block_number: u64,
    tx_hash: []const u8,
) !void {
    const existed = try reorg_undo.activeRowExists(database, "v1_controllers", "controller_address = ?", .{controller_address});
    if (existed) try reorg_undo.captureActiveWhere(database, "v1_controllers", "U", "controller_address = ?", .{controller_address});
    const sql =
        \\INSERT INTO v1_controllers (controller_address, added_block_number, is_active, added_tx_hash)
        \\VALUES (?, ?, 1, ?)
        \\ON CONFLICT(controller_address) DO UPDATE SET
        \\  is_active = 1,
        \\  removed_block_number = NULL,
        \\  removed_tx_hash = NULL
    ;

    var q = try Query.initCached(database, sql);
    defer q.deinit();

    try q.bindAddressBuf(controller_address);
    try q.bindInt64(@intCast(block_number));
    try q.bindText(tx_hash);

    try q.exec();
    if (!existed) try reorg_undo.captureActiveWhere(database, "v1_controllers", "I", "controller_address = ?", .{controller_address});
}

/// Remove a controller from the v1_controllers table (mark as inactive)
pub fn removeController(
    database: *Database,
    controller_address: Address,
    block_number: u64,
    tx_hash: []const u8,
) !void {
    try reorg_undo.captureActiveWhere(database, "v1_controllers", "U", "controller_address = ?", .{controller_address});
    const sql =
        \\UPDATE v1_controllers
        \\SET is_active = 0,
        \\    removed_block_number = ?,
        \\    removed_tx_hash = ?
        \\WHERE controller_address = ?
    ;

    var q = try Query.initCached(database, sql);
    defer q.deinit();

    try q.bindInt64(@intCast(block_number));
    try q.bindText(tx_hash);
    try q.bindAddressBuf(controller_address);

    try q.exec();
}

/// Get all active controller addresses
pub fn getActiveControllers(
    allocator: std.mem.Allocator,
    database: *Database,
) ![]Address {
    const sql =
        \\SELECT controller_address FROM v1_controllers
        \\WHERE is_active = 1
        \\ORDER BY added_block_number ASC
    ;

    var q = try Query.initCached(database, sql);
    defer q.deinit();

    var controllers: std.ArrayList(Address) = .empty;
    errdefer controllers.deinit(allocator);

    while (try q.step()) {
        const addr_hex = q.getTextSlice(0) orelse continue;
        const addr = try Address.fromHex(addr_hex);
        try controllers.append(allocator, addr);
    }

    return controllers.toOwnedSlice(allocator);
}
