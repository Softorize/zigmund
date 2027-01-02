const std = @import("std");
const zigmund = @import("zigmund");

fn legacy(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .v = 1 });
}

test "deprecated routes announce Deprecation, Sunset and Link headers and OpenAPI deprecated" {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "lifecycle", .version = "1" });
    defer app.deinit();
    try app.get("/v1/orders", legacy, .{
        .deprecation = .{
            .since_unix = 1_767_225_600, // 2026-01-01
            .sunset_unix = 1_798_761_600, // 2027-01-01
            .link = "https://docs.example.com/migrate-v2",
        },
    });
    try app.get("/v2/orders", legacy, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    var old = try client.get("/v1/orders");
    defer old.deinit(std.testing.allocator);
    try std.testing.expectEqual(.ok, old.status);
    try std.testing.expectEqualStrings("@1767225600", old.header("deprecation").?);
    try std.testing.expectEqualStrings("Fri, 01 Jan 2027 00:00:00 GMT", old.header("sunset").?);
    try std.testing.expectEqualStrings("<https://docs.example.com/migrate-v2>; rel=\"deprecation\"; type=\"text/html\"", old.header("link").?);

    var new = try client.get("/v2/orders");
    defer new.deinit(std.testing.allocator);
    try std.testing.expect(new.header("deprecation") == null);

    var spec = try client.get("/openapi.json");
    defer spec.deinit(std.testing.allocator);
    const v1 = std.mem.indexOf(u8, spec.body, "\"/v1/orders\"").?;
    const v2 = std.mem.indexOf(u8, spec.body, "\"/v2/orders\"").?;
    const v1_section = spec.body[v1..if (v2 > v1) v2 else spec.body.len];
    try std.testing.expect(std.mem.indexOf(u8, v1_section, "\"deprecated\":true") != null);
}
