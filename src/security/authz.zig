//! Authorization policies: route guards beyond OAuth scopes.
//!
//! Scopes say what a *client* may do; policies decide whether *this caller*
//! may act on *this resource* (role checks, ownership, tenant isolation).
//! A policy is a predicate over the request. Wrap it with `policy` to get a
//! route dependency that answers 403 (and emits an `http_forbidden` audit
//! event) when the predicate returns false:
//!
//! ```zig
//! fn ownsOrder(req: *zigmund.Request) !bool {
//!     const user = req.dependency("zigmund.auth.subject") orelse return false;
//!     return orders.ownerOf(req.param("id").?) eql user;
//! }
//!
//! try app.addDependency("user", currentUser);             // authenticates (401)
//! try app.addDependency("owns_order", zigmund.authz.policy(ownsOrder));
//! try app.delete("/orders/{id}", deleteOrder, .{ .dependencies = &.{
//!     .{ .name = "user" },
//!     .{ .name = "owns_order", .depends_on = &.{"user"} },
//! } });
//! try app.addDependency("admins", zigmund.authz.requireAnyRole(&.{"admin"}));
//! ```
//!
//! Roles come from the `zigmund.auth.roles` dependency (space separated).
//! `JwtBearer` fills it from the token's `roles` claim (configurable), and
//! `setRoles` lets any authentication dependency provide them.
const std = @import("std");
const Request = @import("../http/request.zig").Request;

pub const roles_dependency_key = "zigmund.auth.roles";

pub const Predicate = fn (*Request) anyerror!bool;
pub const DependencyFn = fn (*Request, std.mem.Allocator) anyerror!?[]const u8;

/// A dependency that allows the request when `check` returns true and fails
/// with `error.Forbidden` (403) otherwise. Errors from `check` propagate
/// (so a check may itself return `error.Unauthorized`).
pub fn policy(comptime check: Predicate) DependencyFn {
    return struct {
        fn run(req: *Request, allocator: std.mem.Allocator) anyerror!?[]const u8 {
            _ = allocator;
            if (!try check(req)) return error.Forbidden;
            return "allow";
        }
    }.run;
}

/// All of the policies must allow.
pub fn allOf(comptime checks: []const *const Predicate) DependencyFn {
    return policy(struct {
        fn check(req: *Request) anyerror!bool {
            inline for (checks) |c| if (!try c(req)) return false;
            return true;
        }
    }.check);
}

/// At least one of the policies must allow.
pub fn anyOf(comptime checks: []const *const Predicate) DependencyFn {
    return policy(struct {
        fn check(req: *Request) anyerror!bool {
            inline for (checks) |c| if (try c(req)) return true;
            return false;
        }
    }.check);
}

/// The caller must hold at least one of `roles`.
pub fn requireAnyRole(comptime roles: []const []const u8) DependencyFn {
    return policy(struct {
        fn check(req: *Request) anyerror!bool {
            inline for (roles) |role| if (hasRole(req, role)) return true;
            return false;
        }
    }.check);
}

/// The caller must hold every one of `roles`.
pub fn requireAllRoles(comptime roles: []const []const u8) DependencyFn {
    return policy(struct {
        fn check(req: *Request) anyerror!bool {
            inline for (roles) |role| if (!hasRole(req, role)) return false;
            return true;
        }
    }.check);
}

/// Record the caller's roles (space separated) for role policies.
pub fn setRoles(req: *Request, roles_space_separated: []const u8) !void {
    try req.setDependencyValue(roles_dependency_key, roles_space_separated);
}

pub fn hasRole(req: *const Request, role: []const u8) bool {
    const raw = req.dependency(roles_dependency_key) orelse return false;
    var it = std.mem.tokenizeScalar(u8, raw, ' ');
    while (it.next()) |have| {
        if (std.mem.eql(u8, have, role)) return true;
    }
    return false;
}

test "policy helpers allow and deny" {
    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/", "");
    defer req.deinit();

    const admin_only = requireAnyRole(&.{"admin"});
    try std.testing.expectError(error.Forbidden, admin_only(&req, std.testing.allocator));

    try setRoles(&req, "reader admin");
    try std.testing.expect(hasRole(&req, "admin"));
    try std.testing.expect(!hasRole(&req, "adm"));
    _ = try admin_only(&req, std.testing.allocator);

    const both = requireAllRoles(&.{ "reader", "writer" });
    try std.testing.expectError(error.Forbidden, both(&req, std.testing.allocator));

    const Checks = struct {
        fn yes(_: *Request) anyerror!bool {
            return true;
        }
        fn no(_: *Request) anyerror!bool {
            return false;
        }
    };
    _ = try anyOf(&.{ Checks.no, Checks.yes })(&req, std.testing.allocator);
    try std.testing.expectError(error.Forbidden, allOf(&.{ Checks.yes, Checks.no })(&req, std.testing.allocator));
}
