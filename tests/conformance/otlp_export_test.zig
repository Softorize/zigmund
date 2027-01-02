const std = @import("std");
const zigmund = @import("zigmund");
const tnet = zigmund.testing.net;

var received_mutex: std.Io.Mutex = .init;
var received_body: std.ArrayList(u8) = .empty;
var received_auth: [64]u8 = undefined;
var received_auth_len: usize = 0;
var batches: std.atomic.Value(u32) = .init(0);

fn collectorHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    const io = zigmund.runtime.io.get();
    received_mutex.lockUncancelable(io);
    defer received_mutex.unlock(io);
    try received_body.appendSlice(std.heap.smp_allocator, req.body);
    const auth = req.header("authorization") orelse "";
    received_auth_len = @min(auth.len, received_auth.len);
    @memcpy(received_auth[0..received_auth_len], auth[0..received_auth_len]);
    _ = batches.fetchAdd(1, .monotonic);
    return zigmund.Response.json(allocator, .{});
}

fn orderHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .ok = true });
}

const ServeCtx = struct { app: *zigmund.App, cfg: zigmund.ServerConfig };
fn serveThread(ctx: *ServeCtx) void {
    ctx.app.serve(ctx.cfg) catch |err| std.log.err("serve failed: {s}", .{@errorName(err)});
}

test "OTLP exporter ships server spans with parent links to a collector" {
    const port = try tnet.reservePort();
    var collector = try zigmund.App.init(std.heap.smp_allocator, .{ .title = "collector", .version = "1" });
    defer collector.deinit();
    try collector.post("/v1/traces", collectorHandler, .{});
    var ctx: ServeCtx = .{ .app = &collector, .cfg = .{
        .host = "127.0.0.1",
        .port = port,
        .accept_poll_interval_ms = 10,
        .install_signal_handlers = false,
        .shutdown_grace_period_ms = 100,
    } };
    const thread = try std.Thread.spawn(.{}, serveThread, .{&ctx});
    defer {
        collector.requestShutdown();
        thread.join();
        received_body.deinit(std.heap.smp_allocator);
        received_body = .empty;
    }
    var probe = try tnet.connectWithRetry(try tnet.address("127.0.0.1", port));
    probe.close();

    var endpoint_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "http://127.0.0.1:{d}", .{port});
    const exporter = try zigmund.otlp.Exporter.init(std.heap.smp_allocator, .{
        .endpoint = endpoint,
        .service_name = "orders-api",
        .background = false,
        .headers = &.{.{ .name = "authorization", .value = "Bearer otlp-key" }},
    });
    defer exporter.deinit();

    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "api", .version = "1" });
    defer app.deinit();
    try app.get("/orders/{id}", orderHandler, .{});
    try exporter.install(&app);

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    var r1 = try client.requestWithHeaders(.GET, "/orders/7", "", &.{
        .{ .name = "traceparent", .value = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01" },
    });
    defer r1.deinit(std.testing.allocator);
    var r2 = try client.get("/missing");
    defer r2.deinit(std.testing.allocator);

    try exporter.flush();
    try std.testing.expectEqual(@as(u64, 2), exporter.exported());
    try std.testing.expectEqual(@as(u32, 1), batches.load(.monotonic));

    const io = zigmund.runtime.io.get();
    received_mutex.lockUncancelable(io);
    defer received_mutex.unlock(io);
    const body = received_body.items;
    try std.testing.expectEqualStrings("Bearer otlp-key", received_auth[0..received_auth_len]);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"traceId\":\"4bf92f3577b34da6a3ce929d0e0e4736\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"parentSpanId\":\"00f067aa0ba902b7\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"GET /orders/{id}\"") != null);
    // Unmatched routes get a method-only span name (no raw, high-cardinality paths).
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"GET\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "/missing") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stringValue\":\"orders-api\"") != null);
}
