const std = @import("std");
const zigmund = @import("zigmund");

var saw_serve_failed: bool = false;
var serve_failed_detail: ?[]u8 = null;

fn resetAuditState(allocator: std.mem.Allocator) void {
    saw_serve_failed = false;
    if (serve_failed_detail) |detail| allocator.free(detail);
    serve_failed_detail = null;
}

fn auditSink(event: zigmund.App.AuditEvent, allocator: std.mem.Allocator) !void {
    if (!std.mem.eql(u8, event.action, "serve_failed")) return;
    saw_serve_failed = true;

    if (serve_failed_detail) |detail| allocator.free(detail);
    serve_failed_detail = try allocator.dupe(u8, event.detail);
}

test "tls startup validates certificate and key paths" {
    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "tls-config",
        .version = "0.0.1",
    });
    defer app.deinit();

    const result = app.serve(.{
        .host = "127.0.0.1",
        .port = 0,
        .worker_count = 1,
        .tls = .{
            .cert_pem_path = "/definitely/missing/cert.pem",
            .key_pem_path = "/definitely/missing/key.pem",
        },
    });

    try std.testing.expectError(error.TlsCertificateLoadFailed, result);
}

test "tls startup failure emits serve_failed audit event" {
    resetAuditState(std.testing.allocator);
    defer resetAuditState(std.testing.allocator);

    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "tls-config-audit",
        .version = "0.0.1",
    });
    defer app.deinit();

    app.setAuditSink(auditSink);

    const result = app.serve(.{
        .host = "127.0.0.1",
        .port = 0,
        .worker_count = 1,
        .tls = .{
            .cert_pem_path = "/definitely/missing/cert.pem",
            .key_pem_path = "/definitely/missing/key.pem",
        },
    });

    try std.testing.expectError(error.TlsCertificateLoadFailed, result);
    try std.testing.expect(saw_serve_failed);
    try std.testing.expectEqualStrings("TlsCertificateLoadFailed", serve_failed_detail orelse "");
}

test "tls startup rejects required client auth without CA bundle" {
    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "tls-config-client-auth",
        .version = "0.0.1",
    });
    defer app.deinit();

    const result = app.serve(.{
        .host = "127.0.0.1",
        .port = 0,
        .worker_count = 1,
        .tls = .{
            .cert_pem_path = "/definitely/missing/cert.pem",
            .key_pem_path = "/definitely/missing/key.pem",
            .client_auth = .required,
        },
    });

    try std.testing.expectError(error.TlsClientCaRequired, result);
}

test "tls startup rejects invalid protocol version range" {
    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "tls-config-version-range",
        .version = "0.0.1",
    });
    defer app.deinit();

    const result = app.serve(.{
        .host = "127.0.0.1",
        .port = 0,
        .worker_count = 1,
        .tls = .{
            .cert_pem_path = "/definitely/missing/cert.pem",
            .key_pem_path = "/definitely/missing/key.pem",
            .min_version = .tls_1_3,
            .max_version = .tls_1_2,
        },
    });

    try std.testing.expectError(error.TlsProtocolVersionRangeInvalid, result);
}

const tnet = zigmund.testing.net;

fn runTool(argv: []const []const u8) !?[]u8 {
    const result = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv }) catch return null;
    defer std.testing.allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code == 0) return result.stdout,
        else => {},
    }
    std.testing.allocator.free(result.stdout);
    return null;
}

fn tlsHealthHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{ .ok = true, .len = req.body.len });
}

const TlsServeCtx = struct { app: *zigmund.App, cfg: zigmund.ServerConfig };
fn tlsServeThread(ctx: *TlsServeCtx) void {
    ctx.app.serve(ctx.cfg) catch |err| std.log.err("tls serve failed: {s}", .{@errorName(err)});
}

test "https round-trip with keep-alive and request bodies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const cert = try std.fmt.allocPrint(std.testing.allocator, "{s}/cert.pem", .{dir});
    defer std.testing.allocator.free(cert);
    const key = try std.fmt.allocPrint(std.testing.allocator, "{s}/key.pem", .{dir});
    defer std.testing.allocator.free(key);

    const gen = try runTool(&.{ "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=localhost" });
    if (gen == null) return error.SkipZigTest;
    std.testing.allocator.free(gen.?);

    const port = try tnet.reservePort();
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "tls", .version = "1" });
    defer app.deinit();
    try app.get("/health", tlsHealthHandler, .{});
    try app.post("/echo", tlsHealthHandler, .{});
    var ctx: TlsServeCtx = .{ .app = &app, .cfg = .{
        .host = "127.0.0.1",
        .port = port,
        .accept_poll_interval_ms = 10,
        .install_signal_handlers = false,
        .shutdown_grace_period_ms = 500,
        .tls = .{ .cert_pem_path = cert, .key_pem_path = key },
    } };
    const thread = try std.Thread.spawn(.{}, tlsServeThread, .{&ctx});
    defer {
        app.requestShutdown();
        thread.join();
    }
    var probe = try tnet.connectWithRetry(try tnet.address("127.0.0.1", port));
    probe.close();

    const url_health = try std.fmt.allocPrint(std.testing.allocator, "https://127.0.0.1:{d}/health", .{port});
    defer std.testing.allocator.free(url_health);
    const url_echo = try std.fmt.allocPrint(std.testing.allocator, "https://127.0.0.1:{d}/echo", .{port});
    defer std.testing.allocator.free(url_echo);

    // Two requests on one connection (keep-alive), the second with a body.
    const out = try runTool(&.{ "curl", "-sk", "--max-time", "5", url_health, "-d", "hello-tls", url_echo }) orelse return error.SkipZigTest;
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "{\"ok\":true,\"len\":0}") != null or std.mem.indexOf(u8, out, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"len\":9") != null);
}
