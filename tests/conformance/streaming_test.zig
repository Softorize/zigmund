//! Real chunked streaming and live Server-Sent Events.
const std = @import("std");
const zigmund = @import("zigmund");
const tnet = zigmund.testing.net;
const zio = zigmund.runtime.io;

const Ticker = struct {
    count: u32,
    delay_ms: u64,

    pub fn write(self: *Ticker, w: *std.Io.Writer) !void {
        var i: u32 = 0;
        var id_buf: [16]u8 = undefined;
        while (i < self.count) : (i += 1) {
            const id = try std.fmt.bufPrint(&id_buf, "{d}", .{i});
            try zigmund.Response.writeSseEvent(w, .{ .id = id, .event = "tick", .data = "hello\nworld" });
            try w.flush();
            if (self.delay_ms != 0) zio.sleep(self.delay_ms * std.time.ns_per_ms);
        }
    }
};

var ticker_delay_ms: u64 = 0;

fn sseHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    const ctx = try allocator.create(Ticker);
    ctx.* = .{ .count = 3, .delay_ms = ticker_delay_ms };
    return zigmund.Response.eventStreamLive(allocator, Ticker, ctx);
}

const ServeCtx = struct { app: *zigmund.App, cfg: zigmund.ServerConfig };

fn serveThread(ctx: *ServeCtx) void {
    ctx.app.serve(ctx.cfg) catch |err| std.log.err("serve failed: {s}", .{@errorName(err)});
}

test "streaming response is materialized by TestClient" {
    ticker_delay_ms = 0;
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.get("/events", sseHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.get("/events");
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expect(std.mem.startsWith(u8, response.content_type, "text/event-stream"));
    try std.testing.expectEqualStrings(
        "id: 0\nevent: tick\ndata: hello\ndata: world\n\n" ++
            "id: 1\nevent: tick\ndata: hello\ndata: world\n\n" ++
            "id: 2\nevent: tick\ndata: hello\ndata: world\n\n",
        response.body,
    );
}

test "SSE events are delivered incrementally over chunked transfer encoding" {
    ticker_delay_ms = 150;
    defer ticker_delay_ms = 0;
    const port = try tnet.reservePort();
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.get("/events", sseHandler, .{});

    var ctx: ServeCtx = .{ .app = &app, .cfg = .{
        .host = "127.0.0.1",
        .port = port,
        .accept_poll_interval_ms = 10,
        .shutdown_grace_period_ms = 2_000,
        .install_signal_handlers = false,
    } };
    const thread = try std.Thread.spawn(.{}, serveThread, .{&ctx});
    defer {
        app.requestShutdown();
        thread.join();
    }

    var stream = try tnet.connectWithRetry(try tnet.address("127.0.0.1", port));
    defer stream.close();
    try stream.writeAll("GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");

    // The first event must arrive well before the whole stream (3 × 150ms) is done.
    const started = zio.monotonicNs();
    try std.testing.expect(try tnet.waitReadable(stream.handle, 2_000));
    var buf: [4096]u8 = undefined;
    const n = try stream.read(&buf);
    const first_ms = (zio.monotonicNs() - started) / std.time.ns_per_ms;
    const head = buf[0..n];
    try std.testing.expect(std.mem.indexOf(u8, head, "200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, head, "transfer-encoding: chunked") != null);
    try std.testing.expect(std.mem.indexOf(u8, head, "text/event-stream") != null);
    try std.testing.expect(first_ms < 300);

    // Drain the rest and check all events and the terminating chunk arrived.
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(std.testing.allocator);
    try all.appendSlice(std.testing.allocator, head);
    while (try tnet.waitReadable(stream.handle, 2_000)) {
        const m = stream.read(&buf) catch break;
        if (m == 0) break;
        try all.appendSlice(std.testing.allocator, buf[0..m]);
    }
    try std.testing.expect(std.mem.indexOf(u8, all.items, "id: 2\r\n") != null or std.mem.indexOf(u8, all.items, "id: 2\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, all.items, "0\r\n\r\n"));
}
