const std = @import("std");
const zsys = @import("../utils/system.zig");
const Conn = @import("../api/http_util.zig").Conn;

/// Seconds of this run's own indexing before the ETA is shown; a shorter sample
/// is dominated by startup and one or two chunks.
pub const ETA_MIN_ELAPSED_SECONDS: i64 = 60;

pub const IndexerStatus = struct {
    current_block: u64,
    target_block: u64,
    /// First block of the indexed range; progress is measured from here.
    start_block: u64,
    /// Block the process resumed from; the ETA rate is measured from here, so a
    /// restart mid-sync does not credit this run with the blocks earlier runs did.
    resume_block: u64,
    start_time: i64,
    /// When current_block last advanced. The ETA is rated up to this moment, not
    /// up to "now": blocks only land at checkpoints, so rating against a clock
    /// that keeps running made the ETA climb between checkpoints and snap back
    /// at each one. Set by advance(), which is the only writer of current_block
    /// once the run is under way.
    progress_time: i64 = 0,
    graphql_enabled: bool,
    api_enabled: bool,
    webhooks_enabled: bool,
    indexing_complete: bool,

    pub fn getProgress(self: IndexerStatus) f64 {
        if (self.target_block <= self.start_block) return 100.0;
        if (self.current_block >= self.target_block) return 100.0;
        if (self.current_block <= self.start_block) return 0.0;
        const total = self.target_block - self.start_block;
        const done = self.current_block - self.start_block;
        const progress = (@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total))) * 100.0;
        return @min(progress, 100.0);
    }

    pub fn advance(self: *IndexerStatus, block: u64, now: i64) void {
        self.current_block = block;
        self.progress_time = now;
    }

    pub fn getETA(self: IndexerStatus) ?i64 {
        return self.etaAt(zsys.timestamp());
    }

    /// Rate = seconds of this run up to the last checkpoint / blocks since the
    /// resume point. Between checkpoints the projection counts down with the
    /// clock and never climbs; a checkpoint re-rates it.
    pub fn etaAt(self: IndexerStatus, now: i64) ?i64 {
        if (self.indexing_complete) return null;
        if (self.current_block >= self.target_block) return null;
        if (self.current_block <= self.resume_block) return null;

        const sampled = self.progress_time - self.start_time;
        if (sampled < ETA_MIN_ELAPSED_SECONDS) return null;

        const blocks_done = self.current_block - self.resume_block;
        const blocks_remaining = self.target_block - self.current_block;
        const seconds_per_block = @as(f64, @floatFromInt(sampled)) / @as(f64, @floatFromInt(blocks_done));
        const projected: i64 = @intFromFloat(seconds_per_block * @as(f64, @floatFromInt(blocks_remaining)));
        return @max(projected - (now - self.progress_time), 0);
    }
};

fn formatEta(buf: []u8, status: *const IndexerStatus) ![]const u8 {
    if (status.indexing_complete) return std.fmt.bufPrint(buf, "Complete", .{});
    const seconds = status.getETA() orelse return std.fmt.bufPrint(buf, "Calculating...", .{});
    const hours = @divTrunc(seconds, 3600);
    const mins = @divTrunc(@rem(seconds, 3600), 60);
    const secs = @rem(seconds, 60);
    if (hours > 0) return std.fmt.bufPrint(buf, "{d}h {d}m {d}s", .{ hours, mins, secs });
    if (mins > 0) return std.fmt.bufPrint(buf, "{d}m {d}s", .{ mins, secs });
    return std.fmt.bufPrint(buf, "{d}s", .{secs});
}

pub const StatusServer = struct {
    allocator: std.mem.Allocator,
    status: *IndexerStatus,
    // Privately owned event loop: StatusServer.init keeps its (allocator, status,
    // port) signature, so callers never thread an io handle through.
    threaded: *std.Io.Threaded,
    io: std.Io,
    listener: std.Io.net.Server,
    thread: ?std.Thread,
    port: u16,
    running: std.atomic.Value(bool),

    pub fn init(allocator: std.mem.Allocator, status: *IndexerStatus, port: u16) !*StatusServer {
        const threaded = try allocator.create(std.Io.Threaded);
        errdefer allocator.destroy(threaded);
        threaded.* = std.Io.Threaded.init(allocator, .{});
        errdefer threaded.deinit();
        const io = threaded.io();

        const self = try allocator.create(StatusServer);
        errdefer allocator.destroy(self);
        const address = try std.Io.net.IpAddress.parse("0.0.0.0", port);

        self.* = StatusServer{
            .allocator = allocator,
            .status = status,
            .threaded = threaded,
            .io = io,
            .listener = try address.listen(io, .{ .reuse_address = true }),
            .thread = null,
            .port = port,
            .running = std.atomic.Value(bool).init(false),
        };
        return self;
    }

    pub fn start(self: *StatusServer) !void {
        self.running.store(true, .seq_cst);
        std.log.info("Status server listening on http://0.0.0.0:{d}/status", .{self.port});
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn stop(self: *StatusServer) void {
        self.running.store(false, .seq_cst);
        // Wake the blocked accept: shutdown(2) makes it fail with
        // error.SocketNotListening (which run() treats as stop) — without this,
        // join blocks until one more connection happens to arrive.
        _ = std.c.shutdown(self.listener.socket.handle, std.c.SHUT.RDWR);
        if (self.thread) |thread| {
            thread.join();
        }
        self.listener.deinit(self.io);
    }

    pub fn deinit(self: *StatusServer) void {
        self.stop();
        self.threaded.deinit();
        self.allocator.destroy(self.threaded);
        self.allocator.destroy(self);
    }

    fn run(self: *StatusServer) !void {
        while (self.running.load(.seq_cst)) {
            const stream = self.listener.accept(self.io) catch |err| {
                if (err == error.SocketNotListening) break;
                std.log.err("Failed to accept connection: {}", .{err});
                continue;
            };

            self.handleConnection(.{ .io = self.io, .stream = stream }) catch |err| {
                std.log.err("Failed to handle connection: {}", .{err});
            };
        }
    }

    fn handleConnection(self: *StatusServer, conn: Conn) !void {
        defer conn.close();

        var buf: [4096]u8 = undefined;
        const bytes_read = try conn.read(&buf);
        if (bytes_read == 0) return;

        const request = buf[0..bytes_read];

        // Parse request line
        var lines = std.mem.splitScalar(u8, request, '\n');
        const first_line = lines.next() orelse return;

        var parts = std.mem.splitScalar(u8, first_line, ' ');
        _ = parts.next(); // Method (GET)
        const path = std.mem.trim(u8, parts.next() orelse "/", &std.ascii.whitespace);

        if (std.mem.eql(u8, path, "/status")) {
            try self.serveStatusPage(conn);
        } else if (std.mem.eql(u8, path, "/status/api")) {
            try self.serveStatusAPI(conn);
        } else {
            try self.serve404(conn);
        }
    }

    fn serveStatusPage(self: *StatusServer, conn: Conn) !void {
        const html = try generateHTML(self.allocator, self.status);
        defer self.allocator.free(html);

        const response = try std.fmt.allocPrint(
            self.allocator,
            "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ html.len, html },
        );
        defer self.allocator.free(response);

        try conn.writeAll(response);
    }

    fn serveStatusAPI(self: *StatusServer, conn: Conn) !void {
        const json = try generateJSON(self.allocator, self.status);
        defer self.allocator.free(json);

        const response = try std.fmt.allocPrint(
            self.allocator,
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ json.len, json },
        );
        defer self.allocator.free(response);

        try conn.writeAll(response);
    }

    fn serve404(self: *StatusServer, conn: Conn) !void {
        const body = "404 Not Found\n";
        const response = try std.fmt.allocPrint(
            self.allocator,
            "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ body.len, body },
        );
        defer self.allocator.free(response);

        try conn.writeAll(response);
    }
};

fn generateHTML(allocator: std.mem.Allocator, status: *IndexerStatus) ![]const u8 {
    const progress = status.getProgress();
    var eta_buf: [64]u8 = undefined;
    const eta_str = try formatEta(&eta_buf, status);

    const html = try std.fmt.allocPrint(allocator,
        \\<!DOCTYPE html>
        \\<html>
        \\<head>
        \\  <meta charset="utf-8">
        \\  <meta name="viewport" content="width=device-width, initial-scale=1">
        \\  <title>ENSv2 Indexer Status</title>
        \\  <style>
        \\    * {{ margin: 0; padding: 0; box-sizing: border-box; }}
        \\    body {{ font-family: system-ui, -apple-system, sans-serif; background: #0a0a0a; color: #e0e0e0; padding: 40px 20px; }}
        \\    .container {{ max-width: 800px; margin: 0 auto; }}
        \\    h1 {{ font-size: 24px; font-weight: 600; margin-bottom: 32px; color: #fff; }}
        \\    .section {{ background: #1a1a1a; border: 1px solid #2a2a2a; border-radius: 8px; padding: 24px; margin-bottom: 20px; }}
        \\    .section-title {{ font-size: 14px; font-weight: 600; color: #a0a0a0; margin-bottom: 16px; text-transform: uppercase; letter-spacing: 0.5px; }}
        \\    .status-grid {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); gap: 16px; }}
        \\    .status-item {{ display: flex; align-items: center; gap: 12px; }}
        \\    .status-dot {{ width: 10px; height: 10px; border-radius: 50%; }}
        \\    .status-dot.active {{ background: #10b981; box-shadow: 0 0 8px #10b981; }}
        \\    .status-dot.inactive {{ background: #6b7280; }}
        \\    .status-label {{ font-size: 14px; color: #e0e0e0; }}
        \\    .progress-container {{ margin-top: 20px; }}
        \\    .progress-bar {{ height: 8px; background: #2a2a2a; border-radius: 4px; overflow: hidden; }}
        \\    .progress-fill {{ height: 100%; background: linear-gradient(90deg, #3b82f6, #8b5cf6); transition: width 0.3s ease; }}
        \\    .progress-info {{ display: flex; justify-content: space-between; margin-top: 12px; font-size: 14px; }}
        \\    .progress-label {{ color: #a0a0a0; }}
        \\    .progress-value {{ color: #fff; font-weight: 500; }}
        \\    .blocks-info {{ display: grid; grid-template-columns: repeat(3, 1fr); gap: 16px; margin-top: 16px; }}
        \\    .block-stat {{ text-align: center; }}
        \\    .block-label {{ font-size: 12px; color: #6b7280; margin-bottom: 4px; }}
        \\    .block-value {{ font-size: 18px; font-weight: 600; color: #fff; }}
        \\    .eta-badge {{ display: inline-block; background: #1e3a8a; color: #93c5fd; padding: 4px 12px; border-radius: 12px; font-size: 12px; font-weight: 500; }}
        \\    .synced-badge {{ display: inline-block; background: #065f46; color: #6ee7b7; padding: 4px 12px; border-radius: 12px; font-size: 12px; font-weight: 500; }}
        \\    .hidden {{ display: none; }}
        \\  </style>
        \\  <script>
        \\    setInterval(async () => {{
        \\      const res = await fetch('/status/api');
        \\      const data = await res.json();
        \\      document.getElementById('progress').style.width = Math.min(data.progress, 100).toFixed(1) + '%';
        \\      document.getElementById('progress-text').textContent = Math.min(data.progress, 100).toFixed(1);
        \\      document.getElementById('current-block').textContent = String(data.current_block);
        \\      document.getElementById('target-block').textContent = String(data.target_block);
        \\      const etaRow = document.getElementById('eta-row');
        \\      const syncedRow = document.getElementById('synced-row');
        \\      if (data.indexing_complete || data.progress >= 100) {{
        \\        etaRow.classList.add('hidden');
        \\        syncedRow.classList.remove('hidden');
        \\      }} else {{
        \\        etaRow.classList.remove('hidden');
        \\        syncedRow.classList.add('hidden');
        \\        document.getElementById('eta').textContent = data.eta;
        \\      }}
        \\    }}, 1000);
        \\  </script>
        \\</head>
        \\<body>
        \\  <div class="container">
        \\    <h1>ENSv2 Indexer Status</h1>
        \\
        \\    <div class="section">
        \\      <div class="section-title">Services</div>
        \\      <div class="status-grid">
        \\        <div class="status-item">
        \\          <div class="status-dot {s}"></div>
        \\          <div class="status-label">GraphQL API</div>
        \\        </div>
        \\        <div class="status-item">
        \\          <div class="status-dot {s}"></div>
        \\          <div class="status-label">REST API</div>
        \\        </div>
        \\        <div class="status-item">
        \\          <div class="status-dot {s}"></div>
        \\          <div class="status-label">Webhooks</div>
        \\        </div>
        \\      </div>
        \\    </div>
        \\
        \\    <div class="section">
        \\      <div class="section-title">Indexing Progress</div>
        \\      <div class="progress-container">
        \\        <div class="progress-bar">
        \\          <div class="progress-fill" id="progress" style="width: {d:.1}%"></div>
        \\        </div>
        \\        <div class="progress-info">
        \\          <div class="progress-label">Progress</div>
        \\          <div class="progress-value"><span id="progress-text">{d:.1}</span>%</div>
        \\        </div>
        \\        <div class="blocks-info">
        \\          <div class="block-stat">
        \\            <div class="block-label">Start</div>
        \\            <div class="block-value">{d}</div>
        \\          </div>
        \\          <div class="block-stat">
        \\            <div class="block-label">Current</div>
        \\            <div class="block-value" id="current-block">{d}</div>
        \\          </div>
        \\          <div class="block-stat">
        \\            <div class="block-label">Target</div>
        \\            <div class="block-value" id="target-block">{d}</div>
        \\          </div>
        \\        </div>
        \\        <div class="progress-info {s}" id="eta-row" style="margin-top: 16px;">
        \\          <div class="progress-label">ETA</div>
        \\          <div class="eta-badge" id="eta">{s}</div>
        \\        </div>
        \\        <div class="progress-info {s}" id="synced-row" style="margin-top: 16px;">
        \\          <div class="progress-label">Status</div>
        \\          <div class="synced-badge">Synced</div>
        \\        </div>
        \\      </div>
        \\    </div>
        \\  </div>
        \\</body>
        \\</html>
    , .{
        if (status.graphql_enabled) "active" else "inactive",
        if (status.api_enabled) "active" else "inactive",
        if (status.webhooks_enabled) "active" else "inactive",
        progress,
        progress,
        status.start_block,
        status.current_block,
        status.target_block,
        if (status.indexing_complete or progress >= 100.0) "hidden" else "",
        eta_str,
        if (status.indexing_complete or progress >= 100.0) "" else "hidden",
    });

    return html;
}

fn generateJSON(allocator: std.mem.Allocator, status: *IndexerStatus) ![]const u8 {
    const progress = status.getProgress();
    var eta_buf: [64]u8 = undefined;
    const eta_str = try formatEta(&eta_buf, status);

    const json = try std.fmt.allocPrint(allocator,
        \\{{"current_block":{d},"target_block":{d},"start_block":{d},"resume_block":{d},"progress":{d:.2},"eta":"{s}","graphql_enabled":{s},"api_enabled":{s},"webhooks_enabled":{s},"indexing_complete":{s}}}
    , .{
        status.current_block,
        status.target_block,
        status.start_block,
        status.resume_block,
        progress,
        eta_str,
        if (status.graphql_enabled) "true" else "false",
        if (status.api_enabled) "true" else "false",
        if (status.webhooks_enabled) "true" else "false",
        if (status.indexing_complete) "true" else "false",
    });

    return json;
}

fn testStatus(start: u64, resumed_at: u64, current: u64, target: u64) IndexerStatus {
    return .{
        .current_block = current,
        .target_block = target,
        .start_block = start,
        .resume_block = resumed_at,
        .start_time = 1_000,
        .progress_time = 1_000 + 120,
        .graphql_enabled = true,
        .api_enabled = true,
        .webhooks_enabled = false,
        .indexing_complete = false,
    };
}

test "progress spans the whole indexed range, not just this run" {
    const s = testStatus(3_327_417, 13_377_417, 13_427_417, 26_610_131);
    try std.testing.expectApproxEqAbs(@as(f64, 43.38), s.getProgress(), 0.01);
    try std.testing.expectEqual(@as(f64, 0.0), testStatus(100, 100, 100, 200).getProgress());
    try std.testing.expectEqual(@as(f64, 100.0), testStatus(100, 150, 200, 200).getProgress());
}

test "eta rate counts only blocks indexed since the resume point" {
    const s = testStatus(3_327_417, 13_377_417, 13_427_417, 26_610_131);
    const eta = s.etaAt(1_120).?;
    const expected: i64 = @intFromFloat(120.0 / 50_000.0 * @as(f64, @floatFromInt(26_610_131 - 13_427_417)));
    try std.testing.expectEqual(expected, eta);
}

test "eta counts down between checkpoints and never climbs" {
    var s = testStatus(3_327_417, 13_377_417, 13_427_417, 26_610_131);
    const at_checkpoint = s.etaAt(1_120).?;
    try std.testing.expectEqual(at_checkpoint - 30, s.etaAt(1_150).?);
    try std.testing.expectEqual(@as(i64, 0), s.etaAt(1_120 + at_checkpoint + 1).?);

    // The next checkpoint re-rates from the new sample: 60 s more for 10k blocks.
    s.advance(13_437_417, 1_180);
    const expected: i64 = @intFromFloat(180.0 / 60_000.0 * @as(f64, @floatFromInt(26_610_131 - 13_437_417)));
    try std.testing.expectEqual(expected, s.etaAt(1_180).?);
}

test "eta is withheld until the run has a usable sample" {
    var s = testStatus(3_327_417, 13_377_417, 13_427_417, 26_610_131);
    s.progress_time = 1_000 + ETA_MIN_ELAPSED_SECONDS - 1;
    try std.testing.expectEqual(@as(?i64, null), s.etaAt(5_000));
    s.progress_time = 1_000 + ETA_MIN_ELAPSED_SECONDS;
    try std.testing.expect(s.etaAt(5_000) != null);
    try std.testing.expectEqual(@as(?i64, null), testStatus(0, 500, 500, 1_000).etaAt(5_000));
    var done = testStatus(0, 500, 1_000, 1_000);
    try std.testing.expectEqual(@as(?i64, null), done.etaAt(5_000));
    done.indexing_complete = true;
    try std.testing.expectEqual(@as(?i64, null), done.etaAt(5_000));
}

test "json carries start and resume blocks" {
    var s = testStatus(3_327_417, 13_377_417, 13_427_417, 26_610_131);
    const json = try generateJSON(std.testing.allocator, &s);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"start_block\":3327417") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"resume_block\":13377417") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"progress\":43.38") != null);
}
