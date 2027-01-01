//! Pydantic-style request body validation: all errors, nested paths.
const std = @import("std");
const zigmund = @import("zigmund");

const Line = struct { sku: []const u8, qty: u32 };
const Status = enum { draft, placed };
const Order = struct {
    customer: []const u8,
    status: Status = .draft,
    lines: []const Line,
    note: ?[]const u8 = null,
};
const StrictOrder = struct {
    pub const zigmund_forbid_extra = true;
    customer: []const u8,
};

fn createOrder(order: zigmund.Body(Order, .{}), allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{ .customer = order.get().customer, .lines = order.get().lines.len });
}
fn createStrict(order: zigmund.Body(StrictOrder, .{}), allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{ .customer = order.get().customer });
}

fn post(app: *zigmund.App, path: []const u8, body: []const u8) !zigmund.Response {
    var client = zigmund.TestClient.init(std.testing.allocator, app);
    defer client.deinit();
    return client.requestWithHeaders(.POST, path, body, &.{.{ .name = "content-type", .value = "application/json" }});
}

fn newApp() !zigmund.App {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    errdefer app.deinit();
    try app.post("/orders", createOrder, .{});
    try app.post("/strict", createStrict, .{});
    return app;
}

fn has(body: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, body, needle) != null;
}

test "valid body with unknown fields is accepted (extra fields ignored)" {
    var app = try newApp();
    defer app.deinit();
    var r = try post(&app, "/orders", "{\"customer\":\"acme\",\"lines\":[{\"sku\":\"a\",\"qty\":2}],\"tracking\":\"x\"}");
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, r.status);
}

test "all body errors are reported with nested locations" {
    var app = try newApp();
    defer app.deinit();
    var r = try post(&app, "/orders", "{\"status\":\"shipped\",\"lines\":[{\"sku\":\"a\",\"qty\":\"two\"},{\"qty\":1}]}");
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unprocessable_entity, r.status);
    try std.testing.expect(has(r.body, "\"loc\":[\"body\",\"customer\"],\"msg\":\"Field required\",\"type\":\"missing\""));
    try std.testing.expect(has(r.body, "\"loc\":[\"body\",\"status\"]"));
    try std.testing.expect(has(r.body, "\"type\":\"enum\""));
    try std.testing.expect(has(r.body, "\"loc\":[\"body\",\"lines\",0,\"qty\"]"));
    try std.testing.expect(has(r.body, "\"type\":\"int_type\""));
    try std.testing.expect(has(r.body, "\"loc\":[\"body\",\"lines\",1,\"sku\"]"));
}

test "malformed JSON is a single json_invalid error" {
    var app = try newApp();
    defer app.deinit();
    var r = try post(&app, "/orders", "{\"customer\":");
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unprocessable_entity, r.status);
    try std.testing.expect(has(r.body, "json_invalid"));
}

test "models can forbid extra fields" {
    var app = try newApp();
    defer app.deinit();
    var r = try post(&app, "/strict", "{\"customer\":\"acme\",\"admin\":true}");
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unprocessable_entity, r.status);
    try std.testing.expect(has(r.body, "\"loc\":[\"body\",\"admin\"],\"msg\":\"Extra inputs are not permitted\",\"type\":\"extra_forbidden\""));
}

test "openapi request body documents nested objects, enums and nullable fields" {
    var app = try newApp();
    defer app.deinit();
    const doc = try app.openapi();
    try std.testing.expect(has(doc, "\"lines\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"sku\":{\"type\":\"string\"},\"qty\":{\"type\":\"integer\",\"format\":\"int32\"}},\"required\":[\"sku\",\"qty\"]}}"));
    try std.testing.expect(has(doc, "\"status\":{\"type\":\"string\",\"enum\":[\"draft\",\"placed\"]}"));
    try std.testing.expect(has(doc, "\"note\":{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"null\"}]}"));
}
