//! `/info` endpoint: build and runtime facts for operators (like Spring
//! Boot's `/actuator/info`). Nothing secret goes in here: it is meant to be
//! readable by dashboards and deploy tooling.
//!
//! ```zig
//! const build_options = @import("build_options"); // e.g. commit from `git rev-parse`
//! try app.get("/info", zigmund.info.handler(.{
//!     .name = "orders-api",
//!     .version = "1.4.2",
//!     .commit = build_options.commit,
//! }), .{ .include_in_schema = false });
//! ```
const std = @import("std");
const builtin = @import("builtin");
const zio = @import("../runtime/io.zig");
const stats = @import("../runtime/stats.zig");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

pub const BuildInfo = struct {
    name: []const u8,
    version: []const u8,
    commit: ?[]const u8 = null,
    build_time: ?[]const u8 = null,
    environment: ?[]const u8 = null,
};

pub fn handler(comptime info: BuildInfo) fn (*Request, std.mem.Allocator) anyerror!Response {
    return struct {
        fn run(req: *Request, allocator: std.mem.Allocator) anyerror!Response {
            _ = req;
            const started = stats.startedAtUnix();
            const now = zio.timestamp();
            return Response.json(allocator, .{
                .name = info.name,
                .version = info.version,
                .commit = info.commit,
                .build_time = info.build_time,
                .environment = info.environment,
                .zig_version = builtin.zig_version_string,
                .optimize = @tagName(builtin.mode),
                .started_at_unix = if (started != 0) started else null,
                .uptime_seconds = if (started != 0) now - started else null,
            });
        }
    }.run;
}

test "info handler reports build facts" {
    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/info", "");
    defer req.deinit();
    const h = handler(.{ .name = "svc", .version = "1.0.0", .commit = "abc123" });
    var res = try h(&req, std.testing.allocator);
    defer res.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"commit\":\"abc123\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"zig_version\":\"" ++ builtin.zig_version_string ++ "\"") != null);
}
