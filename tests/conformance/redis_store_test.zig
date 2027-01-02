const std = @import("std");
const zigmund = @import("zigmund");
const tnet = zigmund.testing.net;
const zio = zigmund.runtime.io;

const password = "redis-test-only-pass";

const RedisServer = struct {
    child: std.process.Child,
    port: u16,

    fn start() !RedisServer {
        const port = try tnet.reservePort();
        var port_buf: [8]u8 = undefined;
        const port_text = try std.fmt.bufPrint(&port_buf, "{d}", .{port});
        const child = std.process.spawn(zio.get(), .{
            .argv = &.{ "redis-server", "--port", port_text, "--bind", "127.0.0.1", "--save", "", "--appendonly", "no", "--requirepass", password },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return error.SkipZigTest; // redis-server not installed
        var probe = tnet.connectWithRetry(try tnet.address("127.0.0.1", port)) catch return error.SkipZigTest;
        probe.close();
        return .{ .child = child, .port = port };
    }

    fn stop(self: *RedisServer) void {
        self.child.kill(zio.get());
    }
};

fn okHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .ok = true });
}

fn fixedKey(req: *zigmund.Request) []const u8 {
    return req.header("x-client") orelse "anon";
}

test "redis store shares rate limits across app instances" {
    var server = try RedisServer.start();
    defer server.stop();

    var redis = try zigmund.redis.RedisStore.init(std.heap.smp_allocator, .{
        .port = server.port,
        .password = password,
        .key_prefix = "zigmund-test:",
    });
    defer redis.deinit();
    try std.testing.expect(redis.ping());

    // Basic KvStore semantics against a real server.
    const store = redis.store();
    try store.delete("k");
    try std.testing.expect(try store.putIfAbsent("k", "first", 30));
    try std.testing.expect(!try store.putIfAbsent("k", "second", 30));
    const got = (try store.get(std.testing.allocator, "k")).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("first", got);

    var client_buf: [32]u8 = undefined;
    const client_id = try std.fmt.bufPrint(&client_buf, "c-{d}", .{zio.milliTimestamp()});

    // Two "replicas" with the same limit and the same shared store.
    var replicas: [2]zigmund.App = undefined;
    for (&replicas) |*app| {
        app.* = try zigmund.App.init(std.testing.allocator, .{ .title = "replica", .version = "1" });
        try app.get("/", okHandler, .{});
        try app.addMiddleware(zigmund.rateLimitMw(std.testing.allocator, .{ .max_requests = 3, .window_seconds = 30, .key_func = fixedKey, .store = store }));
    }
    defer for (&replicas) |*app| app.deinit();

    var statuses: [4]std.http.Status = undefined;
    for (&statuses, 0..) |*status, i| {
        var client = zigmund.TestClient.init(std.testing.allocator, &replicas[i % 2]);
        var res = try client.requestWithHeaders(.GET, "/", "", &.{.{ .name = "x-client", .value = client_id }});
        defer res.deinit(std.testing.allocator);
        status.* = res.status;
    }
    try std.testing.expectEqual(std.http.Status.ok, statuses[0]);
    try std.testing.expectEqual(std.http.Status.ok, statuses[1]);
    try std.testing.expectEqual(std.http.Status.ok, statuses[2]);
    try std.testing.expectEqual(std.http.Status.too_many_requests, statuses[3]);
}

test "redis store reports unavailability and the rate limiter fails open or closed" {
    var server = try RedisServer.start();
    const port = server.port;
    server.stop(); // kill also reaps the process

    var redis = try zigmund.redis.RedisStore.init(std.heap.smp_allocator, .{ .port = port, .password = password, .connect_timeout_ms = 300 });
    defer redis.deinit();
    try std.testing.expect(!redis.ping());

    var open_app = try zigmund.App.init(std.testing.allocator, .{ .title = "open", .version = "1" });
    defer open_app.deinit();
    try open_app.get("/", okHandler, .{});
    try open_app.addMiddleware(zigmund.rateLimitMw(std.testing.allocator, .{ .max_requests = 1, .store = redis.store() }));
    var c1 = zigmund.TestClient.init(std.testing.allocator, &open_app);
    var r1 = try c1.get("/");
    defer r1.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, r1.status);

    var closed_app = try zigmund.App.init(std.testing.allocator, .{ .title = "closed", .version = "1" });
    defer closed_app.deinit();
    try closed_app.get("/", okHandler, .{});
    try closed_app.addMiddleware(zigmund.rateLimitMw(std.testing.allocator, .{ .max_requests = 1, .store = redis.store(), .fail_open = false }));
    var c2 = zigmund.TestClient.init(std.testing.allocator, &closed_app);
    var r2 = try c2.get("/");
    defer r2.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.service_unavailable, r2.status);
}

test "redis AUTH failure is reported" {
    var server = try RedisServer.start();
    defer server.stop();
    var redis = try zigmund.redis.RedisStore.init(std.heap.smp_allocator, .{ .port = server.port, .password = "wrong-password" });
    defer redis.deinit();
    try std.testing.expect(!redis.ping());
    try std.testing.expectError(error.StoreUnavailable, redis.store().put("k", "v", 10));
}

var charge_count: std.atomic.Value(u32) = .init(0);

fn chargeHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    const n = charge_count.fetchAdd(1, .monotonic) + 1;
    var res = try zigmund.Response.json(allocator, .{ .charge = n });
    res = res.withStatus(.created);
    try res.setHeader(allocator, "location", "/charges/1");
    return res;
}

test "idempotency keys are shared across replicas through redis" {
    var server = try RedisServer.start();
    defer server.stop();
    charge_count.store(0, .monotonic);

    var redis = try zigmund.redis.RedisStore.init(std.heap.smp_allocator, .{ .port = server.port, .password = password, .key_prefix = "zigmund-idem-test:" });
    defer redis.deinit();

    var replicas: [2]zigmund.App = undefined;
    for (&replicas) |*app| {
        app.* = try zigmund.App.init(std.testing.allocator, .{ .title = "replica", .version = "1" });
        try app.post("/charges", chargeHandler, .{});
        try app.addMiddleware(zigmund.idempotencyMw(std.testing.allocator, .{ .store = redis.store() }));
    }
    defer for (&replicas) |*app| app.deinit();

    var key_buf: [40]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "pay-{d}", .{zio.milliTimestamp()});
    const headers = [_]std.http.Header{
        .{ .name = "idempotency-key", .value = key },
        .{ .name = "content-type", .value = "application/json" },
    };

    var c0 = zigmund.TestClient.init(std.testing.allocator, &replicas[0]);
    var first = try c0.requestWithHeaders(.POST, "/charges", "{\"amount\":100}", &headers);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.created, first.status);

    // The retry lands on the other replica and is replayed, not re-run.
    var c1 = zigmund.TestClient.init(std.testing.allocator, &replicas[1]);
    var retry = try c1.requestWithHeaders(.POST, "/charges", "{\"amount\":100}", &headers);
    defer retry.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.created, retry.status);
    try std.testing.expectEqualStrings("true", retry.header("idempotent-replayed").?);
    try std.testing.expectEqualStrings("/charges/1", retry.header("location").?);
    try std.testing.expectEqualStrings(first.body, retry.body);
    try std.testing.expectEqual(@as(u32, 1), charge_count.load(.monotonic));

    // Same key, different payload: 422 on either replica.
    var mismatch = try c1.requestWithHeaders(.POST, "/charges", "{\"amount\":999}", &headers);
    defer mismatch.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unprocessable_entity, mismatch.status);
}
