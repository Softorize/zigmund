//! Idempotency keys for unsafe methods (the `Idempotency-Key` pattern used by
//! payment APIs, IETF draft-ietf-httpapi-idempotency-key-header).
//!
//! * First request with a key: runs the handler; the response is stored.
//! * Retry with the same key and payload: the stored response is replayed
//!   (`Idempotent-Replayed: true`) without running the handler again.
//! * Same key, different payload: `422`.
//! * Same key while the first request is still running: `409`.
//! * 5xx responses are not stored, so clients can retry after server errors.
//!
//! Keys are scoped by method + path + optional client identity, expire after
//! `ttl_seconds`, and the store is bounded by `max_entries`.
const std = @import("std");
const zio = @import("../runtime/io.zig");
const App = @import("../core/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

pub const IdempotencyOptions = struct {
    header_name: []const u8 = "idempotency-key",
    ttl_seconds: i64 = 24 * 60 * 60,
    max_entries: usize = 10_000,
    /// Responses larger than this are not stored (the key is released).
    max_body_bytes: usize = 1024 * 1024,
    /// Reject unsafe requests that carry no key with `400`.
    require_key: bool = false,
    /// Scope keys per caller, e.g. by API key or user id. Defaults to none.
    scope_func: ?*const fn (*Request) []const u8 = null,
};

const Entry = struct {
    fingerprint: u64,
    created_at: i64,
    in_progress: bool = true,
    status: std.http.Status = .ok,
    content_type: []u8 = &.{},
    body: []u8 = &.{},
};

const State = struct {
    allocator: std.mem.Allocator,
    options: IdempotencyOptions,
    mutex: zio.Mutex = .{},
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    fn freeEntry(self: *State, key: []const u8, entry: Entry) void {
        self.allocator.free(entry.content_type);
        self.allocator.free(entry.body);
        self.allocator.free(key);
    }

    fn removeLocked(self: *State, key: []const u8) void {
        if (self.entries.fetchRemove(key)) |kv| self.freeEntry(kv.key, kv.value);
    }

    fn evictLocked(self: *State, now: i64) void {
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.allocator);
        var oldest_key: ?[]const u8 = null;
        var oldest_at: i64 = std.math.maxInt(i64);
        var it = self.entries.iterator();
        while (it.next()) |e| {
            if (now - e.value_ptr.created_at >= self.options.ttl_seconds) {
                doomed.append(self.allocator, e.key_ptr.*) catch break;
            } else if (!e.value_ptr.in_progress and e.value_ptr.created_at < oldest_at) {
                oldest_at = e.value_ptr.created_at;
                oldest_key = e.key_ptr.*;
            }
        }
        for (doomed.items) |k| self.removeLocked(k);
        if (self.entries.count() >= self.options.max_entries) {
            if (oldest_key) |k| self.removeLocked(k);
        }
    }
};

fn isUnsafe(method: std.http.Method) bool {
    return switch (method) {
        .POST, .PATCH, .PUT, .DELETE => true,
        else => false,
    };
}

fn fingerprintOf(req: *const Request) u64 {
    var h = std.hash.Wyhash.init(0x1d3e);
    h.update(req.header("content-type") orelse "");
    h.update("\x00");
    h.update(req.body);
    return h.final();
}

fn scopedKey(buf: []u8, state: *State, req: *Request, key: []const u8) ?[]const u8 {
    const scope = if (state.options.scope_func) |f| f(req) else "";
    return std.fmt.bufPrint(buf, "{s}\x00{s}\x00{s}\x00{s}", .{ @tagName(req.method), req.path, scope, key }) catch null;
}

fn problem(req: *Request, status: std.http.Status, detail: []const u8) void {
    var response = Response.text(detail).withStatus(status);
    response.content_type = "application/json";
    req.respondEarly(response);
}

fn requestHookWithContext(req: *Request, allocator: std.mem.Allocator, context: ?*anyopaque) !void {
    const state: *State = @ptrCast(@alignCast(context orelse return));
    if (!isUnsafe(req.method)) return;
    const key = req.header(state.options.header_name) orelse {
        if (state.options.require_key) problem(req, .bad_request, "{\"detail\":\"Idempotency-Key header is required\"}");
        return;
    };
    if (key.len == 0 or key.len > 255) {
        problem(req, .bad_request, "{\"detail\":\"Idempotency-Key must be 1-255 characters\"}");
        return;
    }

    var key_buf: [1024]u8 = undefined;
    const scoped = scopedKey(&key_buf, state, req, key) orelse {
        problem(req, .bad_request, "{\"detail\":\"Idempotency-Key is too long\"}");
        return;
    };
    const fingerprint = fingerprintOf(req);
    const now = zio.timestamp();

    state.mutex.lock();
    defer state.mutex.unlock();

    if (state.entries.getPtr(scoped)) |entry| {
        if (now - entry.created_at >= state.options.ttl_seconds) {
            state.removeLocked(scoped);
        } else if (entry.fingerprint != fingerprint) {
            problem(req, .unprocessable_entity, "{\"detail\":\"Idempotency-Key was already used with a different request payload\"}");
            return;
        } else if (entry.in_progress) {
            problem(req, .conflict, "{\"detail\":\"A request with this Idempotency-Key is still being processed\"}");
            return;
        } else {
            // Replay: copies are owned by the response.
            const body = try allocator.dupe(u8, entry.body);
            errdefer allocator.free(body);
            var response: Response = .{
                .status = entry.status,
                .body = body,
                .owned_body = body,
                .content_type = "application/octet-stream",
            };
            // content_type must outlive the entry; keep it in the request arena.
            response.content_type = try req.arena.allocator().dupe(u8, entry.content_type);
            try response.setHeader(allocator, "idempotent-replayed", "true");
            req.respondEarly(response);
            return;
        }
    }

    if (state.entries.count() >= state.options.max_entries) state.evictLocked(now);
    if (state.entries.count() >= state.options.max_entries) {
        problem(req, .service_unavailable, "{\"detail\":\"Idempotency store is full\"}");
        return;
    }
    const owned_key = try state.allocator.dupe(u8, scoped);
    errdefer state.allocator.free(owned_key);
    try state.entries.put(state.allocator, owned_key, .{ .fingerprint = fingerprint, .created_at = now });
    try req.setDependencyValue("_idempotency_key", scoped);
}

fn responseHookWithContext(req: *Request, response: *Response, allocator: std.mem.Allocator, context: ?*anyopaque) !void {
    _ = allocator;
    const state: *State = @ptrCast(@alignCast(context orelse return));
    const scoped = req.dependency("_idempotency_key") orelse return;

    state.mutex.lock();
    defer state.mutex.unlock();
    const entry = state.entries.getPtr(scoped) orelse return;

    const storable = response.stream == null and
        @intFromEnum(response.status) < 500 and
        response.body.len <= state.options.max_body_bytes;
    if (!storable) {
        state.removeLocked(scoped); // let the client retry
        return;
    }
    entry.body = try state.allocator.dupe(u8, response.body);
    entry.content_type = try state.allocator.dupe(u8, response.content_type);
    entry.status = response.status;
    entry.in_progress = false;
}

fn deinitContext(context: ?*anyopaque, allocator: std.mem.Allocator) void {
    const state: *State = @ptrCast(@alignCast(context orelse return));
    var it = state.entries.iterator();
    while (it.next()) |e| state.freeEntry(e.key_ptr.*, e.value_ptr.*);
    state.entries.deinit(state.allocator);
    allocator.destroy(state);
}

pub fn middleware(allocator: std.mem.Allocator, options: IdempotencyOptions) App.Middleware {
    const state = allocator.create(State) catch @panic("failed to initialize idempotency middleware");
    state.* = .{ .allocator = allocator, .options = options };
    return .{
        .name = "idempotency",
        .context = @ptrCast(state),
        .request_hook_with_context = &requestHookWithContext,
        .response_hook_with_context = &responseHookWithContext,
        .deinit_hook = &deinitContext,
    };
}
