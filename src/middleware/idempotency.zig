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
//!
//! With `.store` (e.g. `zigmund.redis.RedisStore.store()`), keys are shared
//! by every replica: a retry routed to another instance is still replayed.
//! If the store is unreachable requests fail with 503 (`fail_open = false`),
//! since running a payment twice is worse than asking the client to retry.
const std = @import("std");
const zio = @import("../runtime/io.zig");
const App = @import("../core/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const kv_store = @import("../integrations/kv_store.zig");

pub const IdempotencyOptions = struct {
    header_name: []const u8 = "idempotency-key",
    ttl_seconds: i64 = 24 * 60 * 60,
    max_entries: usize = 10_000,
    /// Responses larger than this are not stored (the key is released).
    max_body_bytes: usize = 1024 * 1024,
    /// Reject unsafe requests that carry no key with `400`.
    require_key: bool = false,
    /// How long a request may hold a key "in progress" before a retry is
    /// allowed to take it over (covers lost responses / crashed handlers).
    in_progress_lease_seconds: i64 = 60,
    /// Scope keys per caller, e.g. by API key or user id. Defaults to none.
    scope_func: ?*const fn (*Request) []const u8 = null,
    /// Shared store for multi-replica deployments. Null keeps keys in process.
    store: ?kv_store.KvStore = null,
    /// When the shared store fails: false (default) answers 503, true lets
    /// the request through without idempotency protection.
    fail_open: bool = false,
};

const StoredHeader = struct { name: []u8, value: []u8 };

const Entry = struct {
    fingerprint: u64,
    created_at: i64,
    in_progress: bool = true,
    status: std.http.Status = .ok,
    content_type: []u8 = &.{},
    body: []u8 = &.{},
    headers: []StoredHeader = &.{},
};

/// Headers that describe the connection or this particular delivery, not the
/// stored result.
fn isReplayableHeader(name: []const u8) bool {
    const skip = [_][]const u8{ "connection", "keep-alive", "transfer-encoding", "content-length", "idempotent-replayed", "date", "x-request-id", "x-correlation-id", "traceresponse" };
    for (skip) |s| if (std.ascii.eqlIgnoreCase(s, name)) return false;
    return true;
}

const State = struct {
    allocator: std.mem.Allocator,
    options: IdempotencyOptions,
    mutex: zio.Mutex = .{},
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    fn freeEntry(self: *State, key: []const u8, entry: Entry) void {
        self.allocator.free(entry.content_type);
        self.allocator.free(entry.body);
        for (entry.headers) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.allocator.free(entry.headers);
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

    if (state.options.store) |store| return sharedRequest(state, store, req, allocator, scoped, fingerprint);

    state.mutex.lock();
    defer state.mutex.unlock();

    if (state.entries.getPtr(scoped)) |entry| {
        const lease_expired = entry.in_progress and now - entry.created_at >= state.options.in_progress_lease_seconds;
        if (now - entry.created_at >= state.options.ttl_seconds or lease_expired) {
            state.removeLocked(scoped);
        } else if (entry.fingerprint != fingerprint) {
            problem(req, .unprocessable_entity, "{\"detail\":\"Idempotency-Key was already used with a different request payload\"}");
            return;
        } else if (entry.in_progress) {
            problem(req, .conflict, "{\"detail\":\"A request with this Idempotency-Key is still being processed\"}");
            return;
        } else {
            // Replay: every byte is copied into memory owned by the response,
            // so it outlives both this request and the store entry.
            var response: Response = .{ .status = entry.status };
            errdefer response.deinit(allocator);
            const body = try allocator.dupe(u8, entry.body);
            response.body = body;
            response.owned_body = body;
            const content_type = try allocator.dupe(u8, entry.content_type);
            response.content_type = content_type;
            response.owned_content_type = content_type;
            for (entry.headers) |h| try response.setHeader(allocator, h.name, h.value);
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
    if (state.options.store) |store| return sharedResponse(state, store, req, response, scoped);

    state.mutex.lock();
    defer state.mutex.unlock();
    const entry = state.entries.getPtr(scoped) orelse return;

    // Deadline 504: the handler's side effects may have happened. Keep the key
    // locked until its lease expires instead of inviting a duplicate retry.
    if (req.deadline_exceeded) return;

    const retryable_status = switch (response.status) {
        .request_timeout, .conflict, .too_many_requests => true,
        else => @backingInt(response.status) >= 500,
    };
    // Only results the route handler produced are stored: rejections by
    // later middleware (auth, rate limit, CSRF) must not be replayed.
    const storable = req.handler_ran and !retryable_status and
        response.stream == null and
        response.body.len <= state.options.max_body_bytes;
    if (!storable) {
        state.removeLocked(scoped); // let the client retry
        return;
    }

    var headers: std.ArrayList(StoredHeader) = .empty;
    errdefer {
        for (headers.items) |h| {
            state.allocator.free(h.name);
            state.allocator.free(h.value);
        }
        headers.deinit(state.allocator);
    }
    for (response.headers.items) |h| {
        if (!isReplayableHeader(h.name)) continue;
        const name = try state.allocator.dupe(u8, h.name);
        errdefer state.allocator.free(name);
        const value = try state.allocator.dupe(u8, h.value);
        errdefer state.allocator.free(value);
        try headers.append(state.allocator, .{ .name = name, .value = value });
    }
    const body = try state.allocator.dupe(u8, response.body);
    errdefer state.allocator.free(body);
    const content_type = try state.allocator.dupe(u8, response.content_type);
    errdefer state.allocator.free(content_type);
    const stored_headers = try headers.toOwnedSlice(state.allocator);
    // Commit all-or-nothing so an OOM never leaves a half-filled entry.
    entry.body = body;
    entry.content_type = content_type;
    entry.headers = stored_headers;
    entry.status = response.status;
    entry.in_progress = false;
}

// ---- shared-store mode ------------------------------------------------------

const SharedRecord = struct {
    /// "p" = in progress, "c" = complete.
    s: []const u8,
    f: u64,
    st: u16 = 0,
    ct: []const u8 = "",
    h: []const [2][]const u8 = &.{},
    /// Base64 body.
    b: []const u8 = "",
};

fn isRetryableStatus(status: std.http.Status) bool {
    return switch (status) {
        .request_timeout, .conflict, .too_many_requests => true,
        else => @backingInt(status) >= 500,
    };
}

/// Store key: a hash of the scoped key (which holds NULs and user input).
fn sharedKey(buf: *[70]u8, scoped: []const u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(scoped, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.bufPrint(buf, "idem:{s}", .{&hex}) catch unreachable;
}

fn storeFailed(state: *State, req: *Request, err: anyerror) bool {
    std.log.warn("idempotency store unavailable: {s}", .{@errorName(err)});
    if (state.options.fail_open) return false;
    problem(req, .service_unavailable, "{\"detail\":\"Idempotency store unavailable, retry later\"}");
    return true;
}

fn sharedRequest(state: *State, store: kv_store.KvStore, req: *Request, allocator: std.mem.Allocator, scoped: []const u8, fingerprint: u64) !void {
    var key_buf: [70]u8 = undefined;
    const key = sharedKey(&key_buf, scoped);
    const lease: u32 = @intCast(std.math.clamp(state.options.in_progress_lease_seconds, 1, std.math.maxInt(u32)));
    var pending_buf: [64]u8 = undefined;
    const pending = std.fmt.bufPrint(&pending_buf, "{{\"s\":\"p\",\"f\":{d}}}", .{fingerprint}) catch unreachable;

    var attempts: u8 = 0;
    while (attempts < 2) : (attempts += 1) {
        const claimed = store.putIfAbsent(key, pending, lease) catch |err| {
            if (!storeFailed(state, req, err)) return;
            return;
        };
        if (claimed) {
            try req.setDependencyValue("_idempotency_key", key);
            return;
        }
        const raw = store.get(allocator, key) catch |err| {
            if (!storeFailed(state, req, err)) return;
            return;
        } orelse continue; // expired between the two calls: try to claim again
        defer allocator.free(raw);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const record = std.json.parseFromSliceLeaky(SharedRecord, arena.allocator(), raw, .{ .ignore_unknown_fields = true }) catch {
            problem(req, .conflict, "{\"detail\":\"A request with this Idempotency-Key is still being processed\"}");
            return;
        };
        if (record.f != fingerprint) {
            problem(req, .unprocessable_entity, "{\"detail\":\"Idempotency-Key was already used with a different request payload\"}");
            return;
        }
        if (!std.mem.eql(u8, record.s, "c")) {
            problem(req, .conflict, "{\"detail\":\"A request with this Idempotency-Key is still being processed\"}");
            return;
        }
        const status: std.http.Status = @fromBackingInt(@as(u10, @intCast(@min(record.st, 999))));
        var response: Response = .{ .status = status };
        errdefer response.deinit(allocator);
        const decoder = std.base64.standard.Decoder;
        const body = try allocator.alloc(u8, decoder.calcSizeForSlice(record.b) catch 0);
        response.body = body;
        response.owned_body = body;
        decoder.decode(body, record.b) catch {};
        const content_type = try allocator.dupe(u8, record.ct);
        response.content_type = content_type;
        response.owned_content_type = content_type;
        for (record.h) |pair| try response.setHeader(allocator, pair[0], pair[1]);
        try response.setHeader(allocator, "idempotent-replayed", "true");
        req.respondEarly(response);
        return;
    }
    problem(req, .conflict, "{\"detail\":\"A request with this Idempotency-Key is still being processed\"}");
}

fn sharedResponse(state: *State, store: kv_store.KvStore, req: *Request, response: *Response, key: []const u8) !void {
    // Deadline 504: side effects may have happened; the lease keeps the key locked.
    if (req.deadline_exceeded) return;
    const storable = req.handler_ran and !isRetryableStatus(response.status) and
        response.stream == null and response.body.len <= state.options.max_body_bytes;
    if (!storable) {
        store.delete(key) catch |err| std.log.warn("idempotency store delete failed: {s}", .{@errorName(err)});
        return;
    }

    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var headers: std.ArrayList([2][]const u8) = .empty;
    for (response.headers.items) |h| {
        if (isReplayableHeader(h.name)) try headers.append(a, .{ h.name, h.value });
    }
    const encoder = std.base64.standard.Encoder;
    const body64 = try a.alloc(u8, encoder.calcSize(response.body.len));
    _ = encoder.encode(body64, response.body);
    var f: u64 = 0;
    if (store.get(a, key) catch null) |raw| {
        if (std.json.parseFromSliceLeaky(SharedRecord, a, raw, .{ .ignore_unknown_fields = true })) |pending| f = pending.f else |_| {}
    }
    const record: SharedRecord = .{
        .s = "c",
        .f = f,
        .st = @backingInt(response.status),
        .ct = response.content_type,
        .h = headers.items,
        .b = body64,
    };
    const json = try a.print("{f}", .{std.json.fmt(record, .{})});
    const ttl: u32 = @intCast(std.math.clamp(state.options.ttl_seconds, 1, std.math.maxInt(u32)));
    store.put(key, json, ttl) catch |err| std.log.warn("idempotency store write failed: {s}", .{@errorName(err)});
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
