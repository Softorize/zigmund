const std = @import("std");
const zio = @import("../runtime/io.zig");

pub const Response = struct {
    pub const CookieSameSite = enum {
        lax,
        strict,
        none,

        fn asHeaderValue(self: CookieSameSite) []const u8 {
            return switch (self) {
                .lax => "Lax",
                .strict => "Strict",
                .none => "None",
            };
        }
    };

    pub const CookieOptions = struct {
        path: ?[]const u8 = "/",
        domain: ?[]const u8 = null,
        max_age_seconds: ?i64 = null,
        expires: ?[]const u8 = null,
        secure: bool = false,
        http_only: bool = true,
        /// Lax by default (matches modern browser defaults and blocks most
        /// cross-site request forgery); set `.none` only together with `secure`.
        same_site: ?CookieSameSite = .lax,
    };

    pub const ServerSentEvent = struct {
        data: []const u8,
        id: ?[]const u8 = null,
        event: ?[]const u8 = null,
        retry_ms: ?u32 = null,
    };

    pub const RedirectPayload = struct {
        location: []const u8,
        status_code: std.http.Status = .temporary_redirect,
    };

    pub const FilePayload = struct {
        path: []const u8,
        content_type: ?[]const u8 = null,
    };

    pub const StreamPayload = struct {
        chunks: []const []const u8,
        content_type: []const u8 = "application/octet-stream",
    };

    pub const EventStreamPayload = struct {
        events: []const ServerSentEvent,
    };

    /// Incrementally produced body (chunked transfer encoding). When set,
    /// `body` is ignored by the runtime. See `streaming` / `eventStreamLive`.
    pub const BodyStream = struct {
        context: ?*anyopaque = null,
        /// Writes the body. Call `w.flush()` to push data to the client
        /// immediately (e.g. after each SSE event).
        write_fn: *const fn (context: ?*anyopaque, w: *std.Io.Writer) anyerror!void,
        /// Frees `context` (called from `Response.deinit`).
        deinit_fn: ?*const fn (context: ?*anyopaque, allocator: std.mem.Allocator) void = null,
    };

    status: std.http.Status = .ok,
    body: []const u8 = "",
    stream: ?BodyStream = null,
    /// Set when `content_type` was allocated for this response (freed in deinit).
    owned_content_type: ?[]u8 = null,
    content_type: []const u8 = "text/plain; charset=utf-8",
    headers: std.ArrayListUnmanaged(std.http.Header) = .empty,
    owned_body: ?[]u8 = null,

    pub fn text(body: []const u8) Response {
        return .{
            .status = .ok,
            .body = body,
            .content_type = "text/plain; charset=utf-8",
        };
    }

    pub fn html(body: []const u8) Response {
        return .{
            .status = .ok,
            .body = body,
            .content_type = "text/html; charset=utf-8",
        };
    }

    pub fn json(allocator: std.mem.Allocator, value: anytype) !Response {
        const payload = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(value, .{})});
        return .{
            .status = .ok,
            .body = payload,
            .content_type = "application/json",
            .owned_body = payload,
        };
    }

    pub fn notModified() Response {
        return Response.text("").withStatus(.not_modified);
    }

    pub fn redirect(allocator: std.mem.Allocator, location: []const u8, status: std.http.Status) !Response {
        var response = Response.text("").withStatus(status);
        try response.setHeader(allocator, "location", location);
        return response;
    }

    pub fn fileFromPath(allocator: std.mem.Allocator, path: []const u8) !Response {
        return fileFromPathWithContentType(allocator, path, null);
    }

    pub fn fileFromPathWithContentType(
        allocator: std.mem.Allocator,
        path: []const u8,
        content_type: ?[]const u8,
    ) !Response {
        const payload = try zio.readFileAlloc(allocator, path, 64 * 1024 * 1024);
        return .{
            .status = .ok,
            .body = payload,
            .content_type = content_type orelse guessContentType(path),
            .owned_body = payload,
        };
    }

    /// Stream a file from disk in 64 KiB chunks (bounded memory regardless of
    /// file size). The file is opened when the body is written.
    pub fn fileStream(allocator: std.mem.Allocator, path: []const u8, content_type: ?[]const u8) !Response {
        const FileBody = struct {
            path: []u8,

            pub fn write(self: *@This(), w: *std.Io.Writer) !void {
                const io = zio.get();
                var file = try std.Io.Dir.cwd().openFile(io, self.path, .{});
                defer file.close(io);
                var buf: [64 * 1024]u8 = undefined;
                var reader = file.reader(io, &buf);
                _ = try reader.interface.streamRemaining(w);
            }

            pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
                alloc.free(self.path);
            }
        };
        const ctx = try allocator.create(FileBody);
        errdefer allocator.destroy(ctx);
        ctx.* = .{ .path = try allocator.dupe(u8, path) };
        return streaming(FileBody, ctx, content_type orelse guessContentType(path));
    }

    /// Create a JSON Lines (NDJSON) response.
    /// Each item in the slice is serialized as a JSON object followed by a newline.
    /// Content-Type: application/x-ndjson
    pub fn jsonLines(allocator: std.mem.Allocator, items: anytype) !Response {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var writer = zio.listWriter(&out, allocator);
        for (items) |item| {
            try writer.print("{f}", .{std.json.fmt(item, .{})});
            try writer.writeByte('\n');
        }

        const payload = try out.toOwnedSlice(allocator);
        return .{
            .status = .ok,
            .body = payload,
            .content_type = "application/x-ndjson",
            .owned_body = payload,
        };
    }

    /// Create a JSON Lines response from pre-formatted lines.
    /// Each line should be a valid JSON string (newlines are added automatically).
    /// Content-Type: application/x-ndjson
    pub fn jsonLinesRaw(allocator: std.mem.Allocator, lines: []const []const u8) !Response {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var writer = zio.listWriter(&out, allocator);
        for (lines) |line| {
            try writer.writeAll(line);
            try writer.writeByte('\n');
        }

        const payload = try out.toOwnedSlice(allocator);
        return .{
            .status = .ok,
            .body = payload,
            .content_type = "application/x-ndjson",
            .owned_body = payload,
        };
    }

    pub fn streamChunks(
        allocator: std.mem.Allocator,
        chunks: []const []const u8,
        content_type: []const u8,
    ) !Response {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        for (chunks) |chunk| {
            try out.appendSlice(allocator, chunk);
        }

        const payload = try out.toOwnedSlice(allocator);
        return .{
            .status = .ok,
            .body = payload,
            .content_type = content_type,
            .owned_body = payload,
        };
    }

    /// A response whose body is produced while it is being sent, with bounded
    /// memory. `Context` is heap-allocated by the caller with `allocator`
    /// (or null) and is destroyed via `Context.deinit(allocator)` if present.
    ///
    /// ```zig
    /// const Ticker = struct {
    ///     n: u32,
    ///     pub fn write(self: *@This(), w: *std.Io.Writer) !void {
    ///         var i: u32 = 0;
    ///         while (i < self.n) : (i += 1) {
    ///             try zigmund.Response.writeSseEvent(w, .{ .data = "tick" });
    ///             try w.flush();
    ///         }
    ///     }
    /// };
    /// const ctx = try allocator.create(Ticker);
    /// ctx.* = .{ .n = 3 };
    /// return zigmund.Response.streaming(Ticker, ctx, "text/event-stream");
    /// ```
    pub fn streaming(comptime Context: type, context: *Context, content_type: []const u8) Response {
        const Adapter = struct {
            fn write(ctx: ?*anyopaque, w: *std.Io.Writer) anyerror!void {
                const typed: *Context = @ptrCast(@alignCast(ctx.?));
                return typed.write(w);
            }
            fn deinit(ctx: ?*anyopaque, allocator: std.mem.Allocator) void {
                const typed: *Context = @ptrCast(@alignCast(ctx.?));
                if (@hasDecl(Context, "deinit")) typed.deinit(allocator);
                allocator.destroy(typed);
            }
        };
        return .{
            .status = .ok,
            .content_type = content_type,
            .stream = .{ .context = context, .write_fn = Adapter.write, .deinit_fn = Adapter.deinit },
        };
    }

    /// Server-Sent Events stream. Sets `cache-control: no-cache` and disables
    /// proxy buffering (`x-accel-buffering: no`).
    pub fn eventStreamLive(allocator: std.mem.Allocator, comptime Context: type, context: *Context) !Response {
        var response = streaming(Context, context, "text/event-stream; charset=utf-8");
        errdefer response.deinit(allocator);
        try response.setHeader(allocator, "cache-control", "no-cache");
        try response.setHeader(allocator, "x-accel-buffering", "no");
        return response;
    }

    /// Writes one SSE event frame (`id:`, `event:`, `retry:`, `data:` lines).
    pub fn writeSseEvent(w: *std.Io.Writer, event: ServerSentEvent) !void {
        if (event.id) |value| try w.print("id: {s}\n", .{value});
        if (event.event) |value| try w.print("event: {s}\n", .{value});
        if (event.retry_ms) |value| try w.print("retry: {d}\n", .{value});
        try writeSseDataLines(w, event.data);
        try w.writeByte('\n');
    }

    /// Materialize a streaming body into `body` (used by TestClient and by
    /// middleware that needs the full payload).
    pub fn bufferStream(self: *Response, allocator: std.mem.Allocator) !void {
        const stream = self.stream orelse return;
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try stream.write_fn(stream.context, &out.writer);
        const payload = try out.toOwnedSlice();
        if (self.owned_body) |buf| allocator.free(buf);
        self.body = payload;
        self.owned_body = payload;
        if (stream.deinit_fn) |f| f(stream.context, allocator);
        self.stream = null;
    }

    pub fn eventStream(
        allocator: std.mem.Allocator,
        events: []const ServerSentEvent,
    ) !Response {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var writer = zio.listWriter(&out, allocator);
        for (events) |event| {
            if (event.id) |value| try writer.print("id: {s}\n", .{value});
            if (event.event) |value| try writer.print("event: {s}\n", .{value});
            if (event.retry_ms) |value| try writer.print("retry: {d}\n", .{value});
            try writeSseDataLines(&writer, event.data);
            try writer.writeByte('\n');
        }

        const payload = try out.toOwnedSlice(allocator);
        var response = Response{
            .status = .ok,
            .body = payload,
            .content_type = "text/event-stream; charset=utf-8",
            .owned_body = payload,
        };
        errdefer response.deinit(allocator);
        try response.setHeader(allocator, "cache-control", "no-cache");
        try response.setHeader(allocator, "connection", "keep-alive");
        return response;
    }

    /// Returns a copy of this response with the given status code.
    /// NOTE: Ownership of `owned_body` and `headers` transfers to the returned copy.
    /// The caller must NOT call `deinit` on the original after calling `withStatus`.
    /// This method is designed for chaining: `Response.text("ok").withStatus(.created)`.
    pub fn withStatus(self: Response, status: std.http.Status) Response {
        var next = self;
        next.status = status;
        return next;
    }

    pub const HeaderError = error{ InvalidHeaderName, InvalidHeaderValue };

    /// Rejects header names that are not RFC 9110 tokens and values containing
    /// CR, LF or NUL (response splitting / header injection).
    pub fn validateHeader(name: []const u8, value: []const u8) HeaderError!void {
        if (name.len == 0) return error.InvalidHeaderName;
        for (name) |c| {
            if (!isTokenChar(c)) return error.InvalidHeaderName;
        }
        for (value) |c| {
            if (c == '\r' or c == '\n' or c == 0) return error.InvalidHeaderValue;
        }
    }

    fn isTokenChar(c: u8) bool {
        return switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9' => true,
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
    }

    fn validateCookiePart(part: []const u8, is_name: bool) HeaderError!void {
        if (is_name and part.len == 0) return error.InvalidHeaderValue;
        for (part) |c| {
            if (c < 0x21 or c == 0x7f or c == ';' or c == ',') return error.InvalidHeaderValue;
            if (is_name and !isTokenChar(c)) return error.InvalidHeaderValue;
        }
    }

    pub fn setHeader(self: *Response, allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        try validateHeader(name, value);
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        const owned_value = try allocator.dupe(u8, value);
        errdefer allocator.free(owned_value);

        try self.headers.append(allocator, .{
            .name = owned_name,
            .value = owned_value,
        });
    }

    pub fn setCookie(
        self: *Response,
        allocator: std.mem.Allocator,
        name: []const u8,
        value: []const u8,
        opts: CookieOptions,
    ) !void {
        var builder: std.ArrayList(u8) = .empty;
        defer builder.deinit(allocator);

        try validateCookiePart(name, true);
        try validateCookiePart(value, false);
        if (opts.path) |path| try validateCookiePart(path, false);
        if (opts.domain) |domain| try validateCookiePart(domain, false);

        var writer = zio.listWriter(&builder, allocator);
        try writer.print("{s}={s}", .{ name, value });

        if (opts.path) |path| try writer.print("; Path={s}", .{path});
        if (opts.domain) |domain| try writer.print("; Domain={s}", .{domain});
        if (opts.max_age_seconds) |max_age| try writer.print("; Max-Age={d}", .{max_age});
        if (opts.expires) |expires| try writer.print("; Expires={s}", .{expires});
        if (opts.secure) try writer.writeAll("; Secure");
        if (opts.http_only) try writer.writeAll("; HttpOnly");
        if (opts.same_site) |same_site| try writer.print("; SameSite={s}", .{same_site.asHeaderValue()});

        const header_value = try builder.toOwnedSlice(allocator);
        defer allocator.free(header_value);

        try self.setHeader(allocator, "set-cookie", header_value);
    }

    pub fn deleteCookie(
        self: *Response,
        allocator: std.mem.Allocator,
        name: []const u8,
        opts: CookieOptions,
    ) !void {
        var delete_opts = opts;
        delete_opts.max_age_seconds = 0;
        delete_opts.expires = "Thu, 01 Jan 1970 00:00:00 GMT";
        try self.setCookie(allocator, name, "", delete_opts);
    }

    pub fn setEtag(self: *Response, allocator: std.mem.Allocator, etag: []const u8) !void {
        try self.setHeader(allocator, "etag", etag);
    }

    pub fn setLastModified(self: *Response, allocator: std.mem.Allocator, value: []const u8) !void {
        try self.setHeader(allocator, "last-modified", value);
    }

    pub fn conditionalNotModified(
        allocator: std.mem.Allocator,
        etag: ?[]const u8,
        last_modified: ?[]const u8,
        if_none_match: ?[]const u8,
        if_modified_since: ?[]const u8,
    ) !?Response {
        if (etag) |etag_value| {
            if (if_none_match) |if_none_match_value| {
                if (std.mem.eql(u8, std.mem.trim(u8, if_none_match_value, " \t"), etag_value)) {
                    var response = Response.notModified();
                    try response.setEtag(allocator, etag_value);
                    if (last_modified) |lm| try response.setLastModified(allocator, lm);
                    return response;
                }
            }
        }

        if (last_modified) |last_modified_value| {
            if (if_modified_since) |if_modified_since_value| {
                if (std.mem.eql(u8, std.mem.trim(u8, if_modified_since_value, " \t"), last_modified_value)) {
                    var response = Response.notModified();
                    if (etag) |etag_value| try response.setEtag(allocator, etag_value);
                    try response.setLastModified(allocator, last_modified_value);
                    return response;
                }
            }
        }

        return null;
    }

    pub fn header(self: *const Response, name: []const u8) ?[]const u8 {
        for (self.headers.items) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, name)) {
                return hdr.value;
            }
        }
        return null;
    }

    pub fn hasHeader(self: *const Response, name: []const u8) bool {
        return self.header(name) != null;
    }

    pub fn contentTypeForClassName(class_name: ?[]const u8) []const u8 {
        const name = class_name orelse return "application/json";

        if (std.ascii.eqlIgnoreCase(name, "PlainTextResponse")) return "text/plain; charset=utf-8";
        if (std.ascii.eqlIgnoreCase(name, "HTMLResponse")) return "text/html; charset=utf-8";
        if (std.ascii.eqlIgnoreCase(name, "FileResponse")) return "application/octet-stream";
        if (std.ascii.eqlIgnoreCase(name, "StreamingResponse")) return "application/octet-stream";
        if (std.ascii.eqlIgnoreCase(name, "EventSourceResponse")) return "text/event-stream; charset=utf-8";
        if (std.ascii.eqlIgnoreCase(name, "RedirectResponse")) return "text/plain; charset=utf-8";

        return "application/json";
    }

    /// Copy `content_type` into `allocator` so the response no longer
    /// borrows it (e.g. from request memory).
    pub fn ownContentType(self: *Response, allocator: std.mem.Allocator) !void {
        if (self.owned_content_type != null) return;
        const copy = try allocator.dupe(u8, self.content_type);
        self.content_type = copy;
        self.owned_content_type = copy;
    }

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        if (self.owned_content_type) |ct| {
            allocator.free(ct);
            self.owned_content_type = null;
        }
        if (self.stream) |stream| {
            if (stream.deinit_fn) |f| f(stream.context, allocator);
            self.stream = null;
        }
        if (self.owned_body) |buf| {
            allocator.free(buf);
            self.owned_body = null;
        }
        for (self.headers.items) |hdr| {
            allocator.free(hdr.name);
            allocator.free(hdr.value);
        }
        self.headers.deinit(allocator);
    }
};

fn guessContentType(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".json")) return "application/json";
    if (std.mem.endsWith(u8, path, ".html")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".txt")) return "text/plain; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js")) return "application/javascript";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, path, ".png")) return "image/png";
    if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, path, ".xml")) return "application/xml";
    if (std.mem.endsWith(u8, path, ".wasm")) return "application/wasm";
    if (std.mem.endsWith(u8, path, ".ico")) return "image/x-icon";
    if (std.mem.endsWith(u8, path, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, path, ".pdf")) return "application/pdf";
    if (std.mem.endsWith(u8, path, ".gif")) return "image/gif";
    if (std.mem.endsWith(u8, path, ".mp4")) return "video/mp4";
    return "application/octet-stream";
}

fn writeSseDataLines(writer: anytype, data: []const u8) !void {
    var start: usize = 0;
    while (start < data.len) {
        const rel_end = std.mem.indexOfScalar(u8, data[start..], '\n');
        const end = if (rel_end) |offset| start + offset else data.len;
        try writer.print("data: {s}\n", .{data[start..end]});
        if (end == data.len) break;
        start = end + 1;
    }
    if (data.len == 0) {
        try writer.writeAll("data:\n");
    }
}

test "json response" {
    var res = try Response.json(std.testing.allocator, .{ .ok = true });
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("application/json", res.content_type);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"ok\":true") != null);
}

test "redirect and cookies" {
    var res = try Response.redirect(std.testing.allocator, "/login", .temporary_redirect);
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/login", res.header("location").?);

    try res.setCookie(std.testing.allocator, "session", "abc", .{
        .secure = true,
        .same_site = .lax,
    });
    try std.testing.expect(res.header("set-cookie") != null);

    try res.deleteCookie(std.testing.allocator, "session", .{});
    try std.testing.expect(res.header("set-cookie") != null);
}

test "chunk streaming concatenates payload" {
    var res = try Response.streamChunks(
        std.testing.allocator,
        &.{ "hel", "lo", " ", "world" },
        "text/plain; charset=utf-8",
    );
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("hello world", res.body);
}

test "event stream response formats events and headers" {
    const events = [_]Response.ServerSentEvent{
        .{
            .id = "evt-1",
            .event = "message",
            .retry_ms = 1500,
            .data = "hello\nworld",
        },
        .{
            .data = "",
        },
    };

    var res = try Response.eventStream(std.testing.allocator, &events);
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("text/event-stream; charset=utf-8", res.content_type);
    try std.testing.expectEqualStrings("no-cache", res.header("cache-control").?);
    try std.testing.expectEqualStrings("keep-alive", res.header("connection").?);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "id: evt-1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "event: message\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "retry: 1500\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "data: hello\ndata: world\n\n") != null);
}

test "jsonLines serializes structs as newline-delimited JSON" {
    const Item = struct { id: u32, name: []const u8 };
    const items = [_]Item{
        .{ .id = 1, .name = "alpha" },
        .{ .id = 2, .name = "beta" },
    };

    var res = try Response.jsonLines(std.testing.allocator, &items);
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("application/x-ndjson", res.content_type);

    // Verify each line is valid JSON by splitting on newlines
    var line_iter = std.mem.splitScalar(u8, res.body, '\n');
    const line1 = line_iter.next().?;
    const line2 = line_iter.next().?;
    const trailing = line_iter.next().?;

    // After the last newline there should be nothing left (or empty)
    try std.testing.expectEqualStrings("", trailing);

    // Parse each line to verify it is valid JSON
    const parsed1 = try std.json.parseFromSlice(Item, std.testing.allocator, line1, .{});
    defer parsed1.deinit();
    try std.testing.expectEqual(@as(u32, 1), parsed1.value.id);
    try std.testing.expectEqualStrings("alpha", parsed1.value.name);

    const parsed2 = try std.json.parseFromSlice(Item, std.testing.allocator, line2, .{});
    defer parsed2.deinit();
    try std.testing.expectEqual(@as(u32, 2), parsed2.value.id);
    try std.testing.expectEqualStrings("beta", parsed2.value.name);
}

test "jsonLinesRaw joins pre-formatted lines with newlines" {
    const lines = [_][]const u8{
        "{\"status\":\"ok\"}",
        "{\"status\":\"done\"}",
    };

    var res = try Response.jsonLinesRaw(std.testing.allocator, &lines);
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("application/x-ndjson", res.content_type);
    try std.testing.expectEqualStrings("{\"status\":\"ok\"}\n{\"status\":\"done\"}\n", res.body);
}

test "conditionalNotModified returns 304 with cache validators" {
    var by_etag = (try Response.conditionalNotModified(
        std.testing.allocator,
        "\"v1\"",
        "Mon, 11 Mar 2024 10:00:00 GMT",
        "\"v1\"",
        null,
    )).?;
    defer by_etag.deinit(std.testing.allocator);
    try std.testing.expectEqual(.not_modified, by_etag.status);
    try std.testing.expectEqualStrings("\"v1\"", by_etag.header("etag").?);

    var by_last_modified = (try Response.conditionalNotModified(
        std.testing.allocator,
        "\"v2\"",
        "Tue, 12 Mar 2024 10:00:00 GMT",
        null,
        "Tue, 12 Mar 2024 10:00:00 GMT",
    )).?;
    defer by_last_modified.deinit(std.testing.allocator);
    try std.testing.expectEqual(.not_modified, by_last_modified.status);
    try std.testing.expectEqualStrings("Tue, 12 Mar 2024 10:00:00 GMT", by_last_modified.header("last-modified").?);

    try std.testing.expect((try Response.conditionalNotModified(
        std.testing.allocator,
        "\"v3\"",
        "Wed, 13 Mar 2024 10:00:00 GMT",
        "\"other\"",
        "Wed, 12 Mar 2024 10:00:00 GMT",
    )) == null);
}
