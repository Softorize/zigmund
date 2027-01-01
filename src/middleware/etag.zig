//! Automatic ETags and conditional GET for dynamic responses.
//!
//! Successful `GET`/`HEAD` responses without an `ETag` get a weak validator
//! derived from the body; a matching `If-None-Match` turns the response into
//! `304 Not Modified` with no body, saving bandwidth for polling clients.
const std = @import("std");
const App = @import("../core/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

pub const EtagOptions = struct {
    /// Skip bodies larger than this (hashing cost).
    max_body_bytes: usize = 4 * 1024 * 1024,
};

var global_options: EtagOptions = .{};

fn ifNoneMatchMatches(header_value: []const u8, etag: []const u8) bool {
    const opaque_tag = std.mem.trimStart(u8, etag, "W/");
    var it = std.mem.splitScalar(u8, header_value, ',');
    while (it.next()) |raw| {
        const candidate = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, candidate, "*")) return true;
        // Weak comparison (RFC 9110 §13.1.2).
        if (std.mem.eql(u8, std.mem.trimStart(u8, candidate, "W/"), opaque_tag)) return true;
    }
    return false;
}

fn responseHook(req: *Request, response: *Response, allocator: std.mem.Allocator) !void {
    if (req.method != .GET and req.method != .HEAD) return;
    if (response.status != .ok or response.stream != null) return;
    if (response.body.len > global_options.max_body_bytes) return;

    var etag_buf: [24]u8 = undefined;
    const etag: []const u8 = if (response.header("etag")) |existing| existing else blk: {
        const hash = std.hash.Wyhash.hash(0x7a19, response.body);
        const value = try std.fmt.bufPrint(&etag_buf, "W/\"{x:0>16}\"", .{hash});
        try response.setHeader(allocator, "etag", value);
        break :blk value;
    };

    const inm = req.header("if-none-match") orelse return;
    if (!ifNoneMatchMatches(inm, etag)) return;
    response.status = .not_modified;
    if (response.owned_body) |buf| allocator.free(buf);
    response.owned_body = null;
    response.body = "";
}

pub fn middleware(options: EtagOptions) App.Middleware {
    global_options = options;
    return .{ .name = "etag", .response_hook = &responseHook };
}

test "weak etag comparison" {
    try std.testing.expect(ifNoneMatchMatches("W/\"abc\"", "W/\"abc\""));
    try std.testing.expect(ifNoneMatchMatches("\"x\", W/\"abc\"", "W/\"abc\""));
    try std.testing.expect(ifNoneMatchMatches("*", "W/\"abc\""));
    try std.testing.expect(!ifNoneMatchMatches("W/\"nope\"", "W/\"abc\""));
}
