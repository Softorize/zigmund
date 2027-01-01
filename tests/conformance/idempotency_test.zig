const std = @import("std");
const zigmund = @import("zigmund");

var charges: std.atomic.Value(u32) = .init(0);

fn chargeHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    const n = charges.fetchAdd(1, .monotonic) + 1;
    return (try zigmund.Response.json(allocator, .{ .charge = n, .bytes = req.body.len })).withStatus(.created);
}

fn post(client: *zigmund.TestClient, key: ?[]const u8, body: []const u8) !zigmund.Response {
    if (key) |k| return client.requestWithHeaders(.POST, "/charges", body, &.{.{ .name = "idempotency-key", .value = k }});
    return client.post("/charges", body);
}

fn hasHeader(response: *const zigmund.Response, name: []const u8) bool {
    for (response.headers.items) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}

test "idempotency keys replay the first response without re-running the handler" {
    charges.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.idempotencyMw(std.testing.allocator, .{}));
    try app.post("/charges", chargeHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();

    var first = try post(&client, "k-1", "{\"amount\":100}");
    defer first.deinit(std.testing.allocator);
    var replay = try post(&client, "k-1", "{\"amount\":100}");
    defer replay.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.created, first.status);
    try std.testing.expectEqual(std.http.Status.created, replay.status);
    try std.testing.expectEqualStrings(first.body, replay.body);
    try std.testing.expect(hasHeader(&replay, "idempotent-replayed"));
    try std.testing.expectEqual(@as(u32, 1), charges.load(.monotonic));

    var mismatch = try post(&client, "k-1", "{\"amount\":999}");
    defer mismatch.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unprocessable_entity, mismatch.status);

    var other = try post(&client, "k-2", "{\"amount\":100}");
    defer other.deinit(std.testing.allocator);
    var no_key = try post(&client, null, "{\"amount\":100}");
    defer no_key.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 3), charges.load(.monotonic));
}

test "idempotency can require a key" {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.idempotencyMw(std.testing.allocator, .{ .require_key = true }));
    try app.post("/charges", chargeHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try post(&client, null, "{}");
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.bad_request, response.status);
}

fn catalogHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .items = &[_][]const u8{ "a", "b" } });
}

test "etag middleware answers conditional GETs with 304" {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.etagMw(.{}));
    try app.get("/catalog", catalogHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var first = try client.get("/catalog");
    defer first.deinit(std.testing.allocator);
    const etag = first.header("etag").?;
    try std.testing.expect(std.mem.startsWith(u8, etag, "W/\""));
    var second = try client.requestWithHeaders(.GET, "/catalog", "", &.{.{ .name = "if-none-match", .value = etag }});
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.not_modified, second.status);
    try std.testing.expectEqual(@as(usize, 0), second.body.len);
}

fn createdWithLocation(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    _ = charges.fetchAdd(1, .monotonic);
    var response = (try zigmund.Response.json(allocator, .{ .id = 7 })).withStatus(.created);
    try response.setHeader(allocator, "location", "/orders/7");
    return response;
}

test "replays keep content type and headers, and survive request teardown" {
    charges.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.idempotencyMw(std.testing.allocator, .{}));
    try app.post("/orders", createdWithLocation, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var first = try client.requestWithHeaders(.POST, "/orders", "{}", &.{.{ .name = "idempotency-key", .value = "o-1" }});
    defer first.deinit(std.testing.allocator);
    var replay = try client.requestWithHeaders(.POST, "/orders", "{}", &.{.{ .name = "idempotency-key", .value = "o-1" }});
    defer replay.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("application/json", replay.content_type);
    try std.testing.expectEqualStrings("/orders/7", replay.header("location").?);
    try std.testing.expectEqual(@as(u32, 1), charges.load(.monotonic));
}

test "middleware rejections behind idempotency are not stored" {
    charges.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.idempotencyMw(std.testing.allocator, .{}));
    try app.addMiddleware(zigmund.rateLimitMw(std.testing.allocator, .{ .max_requests = 1, .window_seconds = 60 }));
    try app.post("/charges", chargeHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var a = try post(&client, "other", "{}");
    defer a.deinit(std.testing.allocator);
    var limited = try post(&client, "k-429", "{}");
    defer limited.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.too_many_requests, limited.status);
    // The 429 was not stored under k-429: the key is free again (not 409/replay).
    var again = try post(&client, "k-429", "{}");
    defer again.deinit(std.testing.allocator);
    try std.testing.expect(!hasHeader(&again, "idempotent-replayed"));
}
