const std = @import("std");
const zigmund = @import("zigmund");
const tnet = zigmund.testing.net;

var flaky_calls: std.atomic.Value(u32) = .init(0);

fn echoTraceHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{
        .traceparent = req.header("traceparent") orelse "",
        .request_id = req.header("x-request-id") orelse "",
        .body = req.body,
    });
}

fn flakyHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    if (flaky_calls.fetchAdd(1, .monotonic) < 2) return zigmund.Response.text("busy").withStatus(.service_unavailable);
    return zigmund.Response.json(allocator, .{ .ok = true });
}

fn slowHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    zigmund.runtime.io.get().sleep(.fromMilliseconds(1_500), .awake) catch {};
    return zigmund.Response.json(allocator, .{ .ok = true });
}

const ServeCtx = struct { app: *zigmund.App, cfg: zigmund.ServerConfig };
fn serveThread(ctx: *ServeCtx) void {
    ctx.app.serve(ctx.cfg) catch |err| std.log.err("serve failed: {s}", .{@errorName(err)});
}

test "http client propagates trace context, retries 503 and enforces timeouts" {
    flaky_calls.store(0, .monotonic);
    const port = try tnet.reservePort();
    var app = try zigmund.App.init(std.heap.smp_allocator, .{ .title = "upstream", .version = "1" });
    defer app.deinit();
    try app.post("/echo", echoTraceHandler, .{});
    try app.get("/flaky", flakyHandler, .{});
    try app.get("/slow", slowHandler, .{});
    var ctx: ServeCtx = .{ .app = &app, .cfg = .{
        .host = "127.0.0.1",
        .port = port,
        .accept_poll_interval_ms = 10,
        .install_signal_handlers = false,
        .shutdown_grace_period_ms = 100,
    } };
    const thread = try std.Thread.spawn(.{}, serveThread, .{&ctx});
    defer {
        app.requestShutdown();
        thread.join();
    }
    var probe = try tnet.connectWithRetry(try tnet.address("127.0.0.1", port));
    probe.close();

    const base = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{port});
    defer std.testing.allocator.free(base);
    var client = zigmund.HttpClient.init(std.heap.smp_allocator, .{ .base_url = base, .timeout_ms = 300, .retry_backoff_ms = 10 });
    defer client.deinit();

    // Inbound request carrying a server span.
    var inbound = try zigmund.Request.initSynthetic(std.testing.allocator, .GET, "/", "");
    defer inbound.deinit();
    try inbound.setDependencyValue("traceparent_out", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");

    var echoed = try client.send(&inbound, .POST, "/echo", .{ .body = "ping", .content_type = "text/plain" });
    defer echoed.deinit();
    try std.testing.expect(echoed.isSuccess());
    try std.testing.expect(std.mem.indexOf(u8, echoed.body, "4bf92f3577b34da6a3ce929d0e0e4736") != null);
    try std.testing.expect(std.mem.indexOf(u8, echoed.body, "\"body\":\"ping\"") != null);

    var flaky = try client.send(null, .GET, "/flaky", .{});
    defer flaky.deinit();
    try std.testing.expectEqual(std.http.Status.ok, flaky.status);
    try std.testing.expectEqual(@as(u8, 3), flaky.attempts);

    try std.testing.expectError(error.Timeout, client.send(null, .GET, "/slow", .{ .timeout_ms = 100 }));
}
