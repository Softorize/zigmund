//! HTTP semantics: 405/Allow, HEAD, OPTIONS, percent-decoding, enums, 400s.
const std = @import("std");
const zigmund = @import("zigmund");

fn itemHandler(item_id: zigmund.Path([]const u8, .{ .alias = "item_id" }), allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{ .item_id = item_id.value.? });
}

const Color = enum { red, green, blue };

fn colorHandler(color: zigmund.Query(Color, .{ .alias = "color" }), allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{ .color = @tagName(color.value.?) });
}

fn echoHeaderHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = allocator;
    // Body borrows request memory: must survive TestClient's request teardown.
    return zigmund.Response.text(req.header("x-echo") orelse "none");
}

fn header(response: *const zigmund.Response, name: []const u8) ?[]const u8 {
    for (response.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

fn newApp() !zigmund.App {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    errdefer app.deinit();
    try app.get("/items/{item_id}", itemHandler, .{});
    try app.delete("/items/{item_id}", itemHandler, .{});
    try app.get("/colors", colorHandler, .{});
    try app.get("/echo", echoHeaderHandler, .{});
    return app;
}

test "method mismatch returns 405 with Allow" {
    var app = try newApp();
    defer app.deinit();
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.post("/items/1", "");
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.method_not_allowed, response.status);
    const allow = header(&response, "allow").?;
    try std.testing.expect(std.mem.indexOf(u8, allow, "GET") != null);
    try std.testing.expect(std.mem.indexOf(u8, allow, "DELETE") != null);
    try std.testing.expect(std.mem.indexOf(u8, allow, "HEAD") != null);
}

test "unknown path is still 404" {
    var app = try newApp();
    defer app.deinit();
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.get("/nope");
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.not_found, response.status);
}

test "HEAD is served by the GET handler" {
    var app = try newApp();
    defer app.deinit();
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.request(.HEAD, "/items/7", "");
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, response.status);
}

test "OPTIONS is answered automatically with Allow" {
    var app = try newApp();
    defer app.deinit();
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.request(.OPTIONS, "/items/7", "");
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.no_content, response.status);
    try std.testing.expect(header(&response, "allow") != null);
}

test "path parameters are percent-decoded per segment" {
    var app = try newApp();
    defer app.deinit();
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.get("/items/caf%C3%A9%2Fbar");
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "café/bar") != null);
}

test "enum query parameters validate" {
    var app = try newApp();
    defer app.deinit();
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var ok = try client.get("/colors?color=green");
    defer ok.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, ok.status);
    try std.testing.expect(std.mem.indexOf(u8, ok.body, "green") != null);
    var bad = try client.get("/colors?color=purple");
    defer bad.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unprocessable_entity, bad.status);
}

test "response bodies borrowing request memory survive TestClient" {
    var app = try newApp();
    defer app.deinit();
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.requestWithHeaders(.GET, "/echo", "", &.{.{ .name = "x-echo", .value = "still-here" }});
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("still-here", response.body);
}

test "openapi documents zig enum parameters as closed enums" {
    var app = try newApp();
    defer app.deinit();
    const doc = try app.openapi();
    try std.testing.expect(std.mem.indexOf(u8, doc, "\"enum\":[\"red\",\"green\",\"blue\"]") != null);
}
