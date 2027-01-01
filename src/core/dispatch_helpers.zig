const std = @import("std");
const zio = @import("../runtime/io.zig");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

pub fn validationIssuesToResponse(
    allocator: std.mem.Allocator,
    issues: []const Request.ValidationIssue,
) !Response {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var writer = zio.listWriter(&out, allocator);
    try writer.writeAll("{\"detail\":[");

    for (issues, 0..) |issue, idx| {
        if (idx != 0) try writer.writeAll(",");

        try writer.writeAll("{\"loc\":[");
        try writeJsonString(&writer, issue.location.asString());
        // Nested body paths ("address.zip", "items.0.qty") become separate loc
        // elements, list indices as integers, as in FastAPI.
        if (issue.location == .body and std.mem.indexOfScalar(u8, issue.field, '.') != null) {
            var parts = std.mem.splitScalar(u8, issue.field, '.');
            var first = true;
            while (parts.next()) |part| {
                defer first = false;
                // Constraint paths are prefixed with "body"; loc already has it.
                if (first and std.mem.eql(u8, part, "body")) continue;
                try writer.writeAll(",");
                if (part.len != 0 and std.ascii.isDigit(part[0]) and (std.fmt.parseInt(u64, part, 10) catch null) != null) {
                    try writer.writeAll(part);
                } else {
                    try writeJsonString(&writer, part);
                }
            }
        } else {
            try writer.writeAll(",");
            try writeJsonString(&writer, issue.field);
        }
        try writer.writeAll("],");

        try writer.writeAll("\"msg\":");
        try writeJsonString(&writer, issue.message);
        try writer.writeAll(",");

        try writer.writeAll("\"type\":");
        try writeJsonString(&writer, issue.issue_type);

        if (issue.input) |input| {
            try writer.writeAll(",\"input\":");
            try writeJsonString(&writer, input);
        }

        try writer.writeAll("}");
    }

    try writer.writeAll("]}");

    const payload = try out.toOwnedSlice(allocator);
    return .{
        .status = .unprocessable_entity,
        .body = payload,
        .content_type = "application/json",
        .owned_body = payload,
    };
}

pub fn writeJsonString(writer: anytype, value: []const u8) !void {
    try writer.print("{f}", .{std.json.fmt(value, .{})});
}

/// Unbuffered adapter over `std.http.BodyWriter`: writes go straight to the
/// chunked body writer and `flush()` pushes everything to the client.
const FlushThroughWriter = struct {
    body: *std.http.BodyWriter,
    writer: std.Io.Writer,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain, .flush = flush };

    fn init(body: *std.http.BodyWriter) FlushThroughWriter {
        return .{ .body = body, .writer = .{ .vtable = &vtable, .buffer = &.{} } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FlushThroughWriter = @alignCast(@fieldParentPtr("writer", w));
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |chunk| {
            try self.body.writer.writeAll(chunk);
            written += chunk.len;
        }
        const pattern = data[data.len - 1];
        var i: usize = 0;
        while (i < splat) : (i += 1) {
            try self.body.writer.writeAll(pattern);
            written += pattern.len;
        }
        return written;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *FlushThroughWriter = @alignCast(@fieldParentPtr("writer", w));
        try self.body.writer.flush();
        self.body.flush() catch return error.WriteFailed;
    }
};

pub fn sendResponse(raw: *std.http.Server.Request, allocator: std.mem.Allocator, response: *const Response) !void {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(allocator);

    // A content-type set explicitly as a header wins over `content_type`.
    var has_content_type = false;
    for (response.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) has_content_type = true;
    }
    if (!has_content_type) {
        try headers.append(allocator, .{
            .name = "content-type",
            .value = response.content_type,
        });
    }

    for (response.headers.items) |h| {
        // Framing headers are owned by the runtime.
        if (std.ascii.eqlIgnoreCase(h.name, "content-length") or
            std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) continue;
        // Hop-by-hop header set by legacy SSE helpers; the runtime manages it.
        if (response.stream != null and std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
        try headers.append(allocator, h);
    }

    if (response.stream) |stream| {
        var buffer: [8 * 1024]u8 = undefined;
        var body = try raw.respondStreaming(&buffer, .{
            .respond_options = .{
                .status = response.status,
                .extra_headers = headers.items,
            },
        });
        if (!body.isEliding()) {
            // Hand the stream a writer whose flush() reaches the socket
            // (BodyWriter.writer.flush only drains into the connection buffer).
            var through: FlushThroughWriter = .init(&body);
            try stream.write_fn(stream.context, &through.writer);
            try through.writer.flush();
        }
        try body.end();
        return;
    }

    try raw.respond(response.body, .{
        .status = response.status,
        .extra_headers = headers.items,
    });
}

pub fn joinPaths(allocator: std.mem.Allocator, prefix: []const u8, path: []const u8) ![]u8 {
    const normalized_prefix = if (prefix.len == 0) "/" else prefix;
    if (normalized_prefix[0] != '/' or path.len == 0 or path[0] != '/') return error.InvalidPath;

    if (std.mem.eql(u8, normalized_prefix, "/")) {
        return allocator.dupe(u8, path);
    }

    const prefix_no_trailing = std.mem.trimEnd(u8, normalized_prefix, "/");
    if (std.mem.eql(u8, path, "/")) {
        return std.fmt.allocPrint(allocator, "{s}", .{prefix_no_trailing});
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix_no_trailing, path });
}

pub fn isJsonContentType(content_type: []const u8) bool {
    const media_type = std.mem.trim(u8, mediaTypeToken(content_type), " \t");
    if (std.ascii.eqlIgnoreCase(media_type, "application/json")) return true;
    return std.mem.endsWith(u8, media_type, "+json");
}

pub fn mediaTypeToken(raw: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    return raw[0..end];
}

pub fn isWebSocketOriginAllowed(origin_header: ?[]const u8, allowed_origins: []const []const u8) bool {
    if (allowed_origins.len == 0) return true;
    return isOriginInList(origin_header, allowed_origins);
}

/// Default WebSocket origin policy when a route has no `allowed_origins`:
/// non-browser clients (no Origin header) are allowed; browser clients must
/// be same-origin (Origin host equals Host). Blocks cross-site WebSocket
/// hijacking with ambient cookies.
pub fn isWebSocketOriginAllowedForHost(
    origin_header: ?[]const u8,
    host_header: ?[]const u8,
    allowed_origins: []const []const u8,
) bool {
    if (allowed_origins.len != 0) return isOriginInList(origin_header, allowed_origins);
    const origin = std.mem.trim(u8, origin_header orelse return true, " \t");
    if (origin.len == 0 or std.mem.eql(u8, origin, "null")) return false;
    const host = std.mem.trim(u8, host_header orelse return false, " \t");
    const scheme_end = std.mem.indexOf(u8, origin, "://") orelse return false;
    const origin_authority = origin[scheme_end + 3 ..];
    return std.ascii.eqlIgnoreCase(origin_authority, host);
}

fn isOriginInList(origin_header: ?[]const u8, allowed_origins: []const []const u8) bool {

    const origin = std.mem.trim(u8, origin_header orelse return false, " \t");
    if (origin.len == 0) return false;

    for (allowed_origins) |item| {
        const allowed = std.mem.trim(u8, item, " \t");
        if (allowed.len == 0) continue;
        if (std.mem.eql(u8, allowed, "*")) return true;
        if (std.ascii.eqlIgnoreCase(allowed, origin)) return true;
    }

    return false;
}

pub fn selectWebSocketSubprotocol(
    offered_header: ?[]const u8,
    supported_subprotocols: []const []const u8,
) ?[]const u8 {
    if (supported_subprotocols.len == 0) return null;
    const offered = offered_header orelse return null;

    var offered_tokens = std.mem.splitScalar(u8, offered, ',');
    while (offered_tokens.next()) |token_raw| {
        const token = std.mem.trim(u8, token_raw, " \t");
        if (token.len == 0) continue;

        for (supported_subprotocols) |supported_raw| {
            const supported = std.mem.trim(u8, supported_raw, " \t");
            if (supported.len == 0) continue;
            if (std.mem.eql(u8, token, supported)) return supported;
        }
    }

    return null;
}

test "websocket default origin policy is same-origin" {
    // Non-browser clients without Origin are allowed.
    try std.testing.expect(isWebSocketOriginAllowedForHost(null, "api.example.com", &.{}));
    try std.testing.expect(isWebSocketOriginAllowedForHost("https://api.example.com", "api.example.com", &.{}));
    try std.testing.expect(!isWebSocketOriginAllowedForHost("https://evil.example", "api.example.com", &.{}));
    try std.testing.expect(!isWebSocketOriginAllowedForHost("null", "api.example.com", &.{}));
    // Explicit allowlist wins.
    try std.testing.expect(isWebSocketOriginAllowedForHost("https://app.example", "api.example.com", &.{"https://app.example"}));
    try std.testing.expect(!isWebSocketOriginAllowedForHost("https://api.example.com", "api.example.com", &.{"https://app.example"}));
}
