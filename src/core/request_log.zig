//! Request-scoped structured logging.
//!
//! ```zig
//! fn createOrder(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
//!     const log = zigmund.log.request(req);
//!     log.info("order created", .{ .order_id = id, .amount_cents = 1299 });
//!     log.warn("payment retry", .{ .attempt = 2, .card_token = token }); // card_token is redacted
//!     ...
//! }
//! ```
//!
//! Each call writes one JSON line:
//! `{"ts":"...","level":"info","msg":"order created","request_id":"...","trace_id":"...","span_id":"...","route":"/orders","order_id":42,...}`
//! so logs correlate with traces and access logs. Fields whose names look
//! like secrets (password, token, secret, authorization, cookie, api_key, ...)
//! are replaced with `"[redacted]"`. Set the level with `setLevel` and the
//! destination with `setSink` (defaults to stderr).
const std = @import("std");
const zio = @import("../runtime/io.zig");
const Request = @import("../http/request.zig").Request;
const http_date = @import("../http/http_date.zig");

pub const Level = enum(u8) {
    debug,
    info,
    warn,
    err,

    fn label(self: Level) []const u8 {
        return switch (self) {
            .debug => "debug",
            .info => "info",
            .warn => "warn",
            .err => "error",
        };
    }
};

pub const SinkFn = *const fn (line: []const u8) void;

var min_level: std.atomic.Value(u8) = .init(@backingInt(Level.info));
var sink: std.atomic.Value(?SinkFn) = .init(null);

/// Lowest level that is written (default `.info`). Safe to change at runtime.
pub fn setLevel(new_level: Level) void {
    min_level.store(@backingInt(new_level), .monotonic);
}

pub fn level() Level {
    return @fromBackingInt(min_level.load(.monotonic));
}

/// Where lines go (null = stderr). The sink receives one line without a newline.
pub fn setSink(fn_ptr: ?SinkFn) void {
    sink.store(fn_ptr, .monotonic);
}

/// Field names containing any of these (case-insensitive) are redacted.
pub const redacted_fragments = [_][]const u8{ "password", "passwd", "secret", "token", "authorization", "cookie", "api_key", "apikey", "access_key", "credential", "private_key", "jwt", "bearer", "session", "ssn", "card_number", "cvv", "iban" };

pub fn isSensitiveName(name: []const u8) bool {
    var lower_buf: [64]u8 = undefined;
    const n = @min(name.len, lower_buf.len);
    const lower = std.ascii.lowerString(lower_buf[0..n], name[0..n]);
    for (redacted_fragments) |frag| {
        if (std.mem.indexOf(u8, lower, frag) != null) return true;
    }
    return false;
}

pub const Logger = struct {
    request_id: []const u8 = "",
    trace_id: []const u8 = "",
    span_id: []const u8 = "",
    route: []const u8 = "",

    pub fn debug(self: Logger, msg: []const u8, fields: anytype) void {
        self.write(.debug, msg, fields);
    }
    pub fn info(self: Logger, msg: []const u8, fields: anytype) void {
        self.write(.info, msg, fields);
    }
    pub fn warn(self: Logger, msg: []const u8, fields: anytype) void {
        self.write(.warn, msg, fields);
    }
    pub fn err(self: Logger, msg: []const u8, fields: anytype) void {
        self.write(.err, msg, fields);
    }

    pub fn write(self: Logger, lvl: Level, msg: []const u8, fields: anytype) void {
        if (@backingInt(lvl) < min_level.load(.monotonic)) return;
        var buf: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buf);
        var out: std.Io.Writer.Allocating = .init(fixed.allocator());
        render(&out.writer, self, lvl, msg, fields) catch {
            // Line too long for the stack buffer: fall back to the heap.
            var heap: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
            defer heap.deinit();
            render(&heap.writer, self, lvl, msg, fields) catch return;
            emit(heap.written());
            return;
        };
        emit(out.written());
    }
};

fn emit(line: []const u8) void {
    if (sink.load(.monotonic)) |f| return f(line);
    var stderr_buf: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&stderr_buf);
    defer std.debug.unlockStderr();
    stderr.file_writer.interface.writeAll(line) catch return;
    stderr.file_writer.interface.writeAll("\n") catch return;
    stderr.file_writer.interface.flush() catch return;
}

fn render(w: *std.Io.Writer, self: Logger, lvl: Level, msg: []const u8, fields: anytype) !void {
    const now = zio.nanoTimestamp();
    const secs: i64 = @intCast(@divFloor(now, std.time.ns_per_s));
    const millis: u64 = @intCast(@divFloor(@mod(now, std.time.ns_per_s), std.time.ns_per_ms));
    try w.print("{{\"ts_unix_ms\":{d}{d:0>3},\"level\":\"{s}\",\"msg\":{f}", .{ secs, millis, lvl.label(), std.json.fmt(msg, .{}) });
    if (self.request_id.len != 0) try w.print(",\"request_id\":{f}", .{std.json.fmt(self.request_id, .{})});
    if (self.trace_id.len != 0) try w.print(",\"trace_id\":{f}", .{std.json.fmt(self.trace_id, .{})});
    if (self.span_id.len != 0) try w.print(",\"span_id\":{f}", .{std.json.fmt(self.span_id, .{})});
    if (self.route.len != 0) try w.print(",\"route\":{f}", .{std.json.fmt(self.route, .{})});
    const T = @TypeOf(fields);
    if (@typeInfo(T) == .@"struct") {
        inline for (@typeInfo(T).@"struct".field_names) |name| {
            try w.print(",{f}:", .{std.json.fmt(name, .{})});
            try writeField(w, name, @field(fields, name), 0);
        }
    }
    try w.writeAll("}");
}

/// Writes a value, redacting secret-looking field names at every nesting level.
fn writeField(w: *std.Io.Writer, comptime name: []const u8, value: anytype, comptime depth: u8) !void {
    if (comptime isSensitiveName(name)) return w.writeAll("\"[redacted]\"");
    const V = @TypeOf(value);
    switch (@typeInfo(V)) {
        .@"struct" => |info| if (!info.is_tuple and depth < 4 and !@hasDecl(V, "jsonStringify")) {
            try w.writeAll("{");
            inline for (info.field_names, 0..) |field_name, i| {
                if (i != 0) try w.writeAll(",");
                try w.print("{f}:", .{std.json.fmt(field_name, .{})});
                try writeField(w, field_name, @field(value, field_name), depth + 1);
            }
            return w.writeAll("}");
        },
        .optional => if (value) |inner| return writeField(w, name, inner, depth) else return w.writeAll("null"),
        .pointer => |ptr| if (ptr.size == .one and @typeInfo(ptr.child) == .@"struct") return writeField(w, name, value.*, depth),
        else => {},
    }
    try w.print("{f}", .{std.json.fmt(value, .{})});
}

/// A logger carrying the request's correlation ids and route.
pub fn request(req: *const Request) Logger {
    return .{
        .request_id = req.requestId() orelse "",
        .trace_id = req.dependency("trace_id") orelse "",
        .span_id = req.dependency("span_id") orelse "",
        .route = req.dependency("zigmund.route.path_template") orelse "",
    };
}

/// A logger with no request context (startup, background jobs).
pub fn global() Logger {
    return .{};
}

var test_lines: std.ArrayList(u8) = .empty;
fn testSink(line: []const u8) void {
    test_lines.appendSlice(std.testing.allocator, line) catch {};
    test_lines.append(std.testing.allocator, '\n') catch {};
}

test "request logger writes correlated JSON and redacts secrets" {
    defer {
        test_lines.deinit(std.testing.allocator);
        test_lines = .empty;
        setSink(null);
        setLevel(.info);
    }
    setSink(testSink);
    const log: Logger = .{ .request_id = "req-9", .trace_id = "4bf92f3577b34da6a3ce929d0e0e4736", .route = "/orders" };
    log.info("order created", .{ .order_id = 42, .api_token = "tok_live_abc", .note = "a \"quoted\" value" });
    log.info("login", .{ .form = .{ .user = "ann", .password = "hunter2" } });
    log.debug("hidden", .{});
    setLevel(.debug);
    log.debug("shown", .{});

    const out = test_lines.items;
    try std.testing.expect(std.mem.indexOf(u8, out, "\"msg\":\"order created\",\"request_id\":\"req-9\",\"trace_id\":\"4bf92f3577b34da6a3ce929d0e0e4736\",\"route\":\"/orders\",\"order_id\":42,\"api_token\":\"[redacted]\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tok_live_abc") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"form\":{\"user\":\"ann\",\"password\":\"[redacted]\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\\\"quoted\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "hidden") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"msg\":\"shown\"") != null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out, "\n"));
}
