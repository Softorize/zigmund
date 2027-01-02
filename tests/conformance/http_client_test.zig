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

    const base = try std.testing.allocator.print("http://127.0.0.1:{d}", .{port});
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

fn authEchoHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{ .authorization = req.header("authorization") orelse "" });
}

var redirect_target_port: u16 = 0;

fn redirectHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    // 127.0.0.2 is a different origin (host) than 127.0.0.1.
    var buf: [64]u8 = undefined;
    const loc = try std.fmt.bufPrint(&buf, "http://localhost:{d}/auth", .{redirect_target_port});
    return zigmund.Response.redirect(allocator, loc, .found);
}

test "http client sends caller headers and never forwards them across a redirect" {
    const port = try tnet.reservePort();
    redirect_target_port = port;
    var app = try zigmund.App.init(std.heap.smp_allocator, .{ .title = "upstream", .version = "1" });
    defer app.deinit();
    try app.get("/redirect", redirectHandler, .{});
    try app.get("/auth", authEchoHandler, .{});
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

    var client = zigmund.HttpClient.init(std.heap.smp_allocator, .{ .timeout_ms = 2_000 });
    defer client.deinit();
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/redirect", .{port});
    defer std.testing.allocator.free(url);
    var res = client.send(null, .GET, url, .{ .headers = &.{.{ .name = "authorization", .value = "Bearer secret-token" }} }) catch |err| switch (err) {
        // localhost may not resolve in some sandboxes.
        error.UnknownHostName, error.NameServerFailure => return error.SkipZigTest,
        else => return err,
    };
    defer res.deinit();
    // With credentials attached the redirect is returned, not followed.
    try std.testing.expectEqual(std.http.Status.found, res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "secret-token") == null);

    // Caller headers do reach the intended upstream.
    const direct = try std.testing.allocator.print("http://127.0.0.1:{d}/auth", .{port});
    defer std.testing.allocator.free(direct);
    var echoed = try client.send(null, .GET, direct, .{ .headers = &.{.{ .name = "authorization", .value = "Bearer secret-token" }} });
    defer echoed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, echoed.body, "Bearer secret-token") != null);
}

var upstream_healthy: std.atomic.Value(bool) = .init(false);
var upstream_calls: std.atomic.Value(u32) = .init(0);

fn maybeDownHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    _ = upstream_calls.fetchAdd(1, .monotonic);
    if (!upstream_healthy.load(.monotonic)) return zigmund.Response.text("down").withStatus(.internal_server_error);
    return zigmund.Response.json(allocator, .{ .ok = true });
}

test "http client circuit breaker fails fast while open and recovers through a probe" {
    upstream_healthy.store(false, .monotonic);
    upstream_calls.store(0, .monotonic);
    const port = try tnet.reservePort();
    var app = try zigmund.App.init(std.heap.smp_allocator, .{ .title = "upstream", .version = "1" });
    defer app.deinit();
    try app.get("/maybe", maybeDownHandler, .{});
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

    const base = try std.testing.allocator.print("http://127.0.0.1:{d}", .{port});
    defer std.testing.allocator.free(base);
    var client = zigmund.HttpClient.init(std.heap.smp_allocator, .{
        .base_url = base,
        .max_retries = 0,
        .circuit_breaker = .{ .failure_threshold = 3, .open_ms = 200 },
    });
    defer client.deinit();

    for (0..3) |_| {
        var r = try client.send(null, .GET, "/maybe", .{});
        r.deinit();
    }
    try std.testing.expectEqual(zigmund.http_client.BreakerState.open, client.circuitState());
    const calls_when_opened = upstream_calls.load(.monotonic);
    try std.testing.expectError(error.CircuitOpen, client.send(null, .GET, "/maybe", .{}));
    try std.testing.expectEqual(calls_when_opened, upstream_calls.load(.monotonic));

    // After open_ms a single probe goes through; a healthy upstream closes the circuit.
    zigmund.runtime.io.sleep(250 * std.time.ns_per_ms);
    upstream_healthy.store(true, .monotonic);
    var ok = try client.send(null, .GET, "/maybe", .{});
    defer ok.deinit();
    try std.testing.expect(ok.isSuccess());
    try std.testing.expectEqual(zigmund.http_client.BreakerState.closed, client.circuitState());
}
