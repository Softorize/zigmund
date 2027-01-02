const std = @import("std");
const zigmund = @import("zigmund");

fn fakeAuth(req: *zigmund.Request, allocator: std.mem.Allocator) !?[]const u8 {
    _ = allocator;
    const user = req.header("x-user") orelse return error.Unauthorized;
    try zigmund.authz.setRoles(req, req.header("x-roles") orelse "");
    return user;
}

fn ownsResource(req: *zigmund.Request) !bool {
    const user = req.dependency("user") orelse return false;
    const owner = req.param("owner") orelse return false;
    return std.mem.eql(u8, user, owner);
}

fn okHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .ok = true });
}

var audit_forbidden: std.atomic.Value(u32) = .init(0);
fn auditSink(event: zigmund.App.AuditEvent, allocator: std.mem.Allocator) !void {
    _ = allocator;
    if (std.mem.eql(u8, event.action, "http_forbidden")) _ = audit_forbidden.fetchAdd(1, .monotonic);
}

test "authorization policies return 403 without a challenge and emit audit events" {
    audit_forbidden.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "authz", .version = "1" });
    defer app.deinit();
    app.setAuditSink(auditSink);

    try app.addDependency("user", fakeAuth);
    try app.addDependency("owner", zigmund.authz.policy(ownsResource));
    try app.addDependency("admin", zigmund.authz.requireAnyRole(&.{"admin"}));
    try app.get("/files/{owner}", okHandler, .{ .dependencies = &.{
        .{ .name = "user" },
        .{ .name = "owner", .depends_on = &.{"user"} },
    } });
    try app.get("/admin", okHandler, .{ .dependencies = &.{
        .{ .name = "user" },
        .{ .name = "admin", .depends_on = &.{"user"} },
    } });

    var client = zigmund.TestClient.init(std.testing.allocator, &app);

    var anon = try client.get("/files/alice");
    defer anon.deinit(std.testing.allocator);
    try std.testing.expectEqual(.unauthorized, anon.status);

    var own = try client.requestWithHeaders(.GET, "/files/alice", "", &.{.{ .name = "x-user", .value = "alice" }});
    defer own.deinit(std.testing.allocator);
    try std.testing.expectEqual(.ok, own.status);

    var other = try client.requestWithHeaders(.GET, "/files/alice", "", &.{.{ .name = "x-user", .value = "bob" }});
    defer other.deinit(std.testing.allocator);
    try std.testing.expectEqual(.forbidden, other.status);
    try std.testing.expect(other.header("www-authenticate") == null);

    var not_admin = try client.requestWithHeaders(.GET, "/admin", "", &.{
        .{ .name = "x-user", .value = "bob" },
        .{ .name = "x-roles", .value = "reader" },
    });
    defer not_admin.deinit(std.testing.allocator);
    try std.testing.expectEqual(.forbidden, not_admin.status);

    var admin = try client.requestWithHeaders(.GET, "/admin", "", &.{
        .{ .name = "x-user", .value = "root" },
        .{ .name = "x-roles", .value = "reader admin" },
    });
    defer admin.deinit(std.testing.allocator);
    try std.testing.expectEqual(.ok, admin.status);

    try std.testing.expectEqual(2, audit_forbidden.load(.monotonic));
}
