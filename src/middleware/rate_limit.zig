const std = @import("std");
const zio = @import("../runtime/io.zig");
const App = @import("../core/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const kv_store = @import("../integrations/kv_store.zig");

pub const RateLimitOptions = struct {
    /// Maximum requests per window.
    max_requests: u32 = 100,
    /// Window size in seconds.
    window_seconds: u32 = 60,
    /// Function to extract the client key. Defaults to the client IP: the
    /// proxy-resolved address when `trusted_proxy_headers` is enabled for a
    /// trusted peer, otherwise the TCP peer address. Raw forwarding headers are
    /// never used directly (they are client-controlled).
    key_func: ?*const fn (*Request) []const u8 = null,
    /// Upper bound on tracked client keys. Expired windows are swept first;
    /// if still full, the oldest window is evicted.
    max_tracked_keys: usize = 100_000,
    /// Shared counter store (e.g. `zigmund.redis.RedisStore.store()`), so the
    /// limit holds across replicas. Null keeps counters in this process.
    store: ?kv_store.KvStore = null,
    /// When the shared store is unreachable: true lets requests through
    /// (logged), false rejects them with 503.
    fail_open: bool = true,
};

const WindowEntry = struct {
    count: u32,
    window_start: i64,
};

const RateLimitObservation = struct {
    limit: u32,
    remaining: u32,
    reset: i64,
    exceeded: bool,
};

const RateLimitState = struct {
    allocator: std.mem.Allocator,
    options: RateLimitOptions,
    store: std.StringHashMap(WindowEntry),
    mutex: zio.Mutex = .{},

    fn init(allocator: std.mem.Allocator, options: RateLimitOptions) !*RateLimitState {
        const state = try allocator.create(RateLimitState);
        errdefer allocator.destroy(state);

        state.* = .{
            .allocator = allocator,
            .options = options,
            .store = std.StringHashMap(WindowEntry).init(allocator),
        };
        return state;
    }

    fn deinit(self: *RateLimitState) void {
        var iter = self.store.keyIterator();
        while (iter.next()) |key| {
            self.allocator.free(key.*);
        }
        self.store.deinit();
        self.allocator.destroy(self);
    }

    fn evictLocked(self: *RateLimitState, now: i64, window_seconds: i64) void {
        // Sweep expired windows.
        var expired: std.ArrayList([]const u8) = .empty;
        defer expired.deinit(self.allocator);
        var it = self.store.iterator();
        var oldest_key: ?[]const u8 = null;
        var oldest_start: i64 = std.math.maxInt(i64);
        while (it.next()) |entry| {
            if (now - entry.value_ptr.window_start >= window_seconds) {
                expired.append(self.allocator, entry.key_ptr.*) catch break;
            } else if (entry.value_ptr.window_start < oldest_start) {
                oldest_start = entry.value_ptr.window_start;
                oldest_key = entry.key_ptr.*;
            }
        }
        for (expired.items) |key| {
            if (self.store.fetchRemove(key)) |kv| self.allocator.free(kv.key);
        }
        if (self.store.count() < self.options.max_tracked_keys) return;
        if (oldest_key) |key| {
            if (self.store.fetchRemove(key)) |kv| self.allocator.free(kv.key);
        }
    }

    fn observe(self: *RateLimitState, req: *Request) !RateLimitObservation {
        var key_buf: [64]u8 = undefined;
        const key = getClientKey(self.options, req, &key_buf);
        const now = currentTimestamp();
        const window_seconds = @as(i64, self.options.window_seconds);

        if (self.options.store) |store| {
            var full_buf: [160]u8 = undefined;
            const full_key = std.fmt.bufPrint(&full_buf, "rl:{s}", .{key[0..@min(key.len, 150)]}) catch unreachable;
            const counted = store.incrWindow(full_key, self.options.window_seconds) catch |err| {
                std.log.warn("rate limit store unavailable ({s}); {s}", .{ @errorName(err), if (self.options.fail_open) "allowing request" else "rejecting request" });
                if (!self.options.fail_open) return error.StoreUnavailable;
                return .{ .limit = self.options.max_requests, .remaining = self.options.max_requests, .reset = now + window_seconds, .exceeded = false };
            };
            const count: u32 = @intCast(@min(counted.count, std.math.maxInt(u32)));
            return .{
                .limit = self.options.max_requests,
                .remaining = remainingRequests(self.options.max_requests, count),
                .reset = now + counted.reset_in_seconds,
                .exceeded = count > self.options.max_requests,
            };
        }

        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.store.getPtr(key)) |entry| {
            if (now - entry.window_start >= window_seconds) {
                entry.count = 1;
                entry.window_start = now;
            } else {
                entry.count += 1;
            }

            return .{
                .limit = self.options.max_requests,
                .remaining = remainingRequests(self.options.max_requests, entry.count),
                .reset = entry.window_start + window_seconds,
                .exceeded = entry.count > self.options.max_requests,
            };
        }

        if (self.store.count() >= self.options.max_tracked_keys) {
            self.evictLocked(now, window_seconds);
        }

        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);

        try self.store.put(owned_key, .{
            .count = 1,
            .window_start = now,
        });

        return .{
            .limit = self.options.max_requests,
            .remaining = remainingRequests(self.options.max_requests, 1),
            .reset = now + window_seconds,
            .exceeded = false,
        };
    }
};

pub fn configure(_: std.mem.Allocator, _: RateLimitOptions) void {}

fn clientKeyBuf(req: *Request, buf: []u8) []const u8 {
    if (req.dependency("zigmund.proxy.client_ip")) |ip| return ip;
    if (req.peerAddress()) |peer| {
        // Key on the host part only (ignore the ephemeral source port).
        return switch (peer) {
            .ip4 => |a| std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }) catch "unknown",
            .ip6 => |a| std.fmt.bufPrint(buf, "{x}", .{a.bytes}) catch "unknown",
        };
    }
    return "unknown";
}

pub fn deinit() void {}

fn getClientKey(options: RateLimitOptions, req: *Request, buf: []u8) []const u8 {
    if (options.key_func) |kf| return kf(req);
    return clientKeyBuf(req, buf);
}

fn currentTimestamp() i64 {
    return zio.timestamp();
}

fn remainingRequests(limit: u32, count: u32) u32 {
    if (count >= limit) return 0;
    return limit - count;
}

fn writeObservation(req: *Request, observation: RateLimitObservation) !void {
    var limit_buf: [20]u8 = undefined;
    var remaining_buf: [20]u8 = undefined;
    var reset_buf: [20]u8 = undefined;

    const limit_str = try std.fmt.bufPrint(&limit_buf, "{d}", .{observation.limit});
    const remaining_str = try std.fmt.bufPrint(&remaining_buf, "{d}", .{observation.remaining});
    const reset_str = try std.fmt.bufPrint(&reset_buf, "{d}", .{observation.reset});

    try req.setDependencyValue("_rate_limit", limit_str);
    try req.setDependencyValue("_rate_remaining", remaining_str);
    try req.setDependencyValue("_rate_reset", reset_str);

    if (observation.exceeded) {
        try req.setDependencyValue("_rate_exceeded", "true");
    }
}

pub fn requestHook(req: *Request, allocator: std.mem.Allocator) !void {
    _ = req;
    _ = allocator;
}

fn requestHookWithContext(req: *Request, allocator: std.mem.Allocator, context: ?*anyopaque) !void {
    _ = allocator;
    const state = contextToState(context) orelse return;
    const observation = state.observe(req) catch |err| switch (err) {
        error.StoreUnavailable => {
            var response = Response.text("{\"detail\":\"Rate limiter unavailable\"}").withStatus(.service_unavailable);
            response.content_type = "application/json";
            req.respondEarly(response);
            return;
        },
        else => return err,
    };
    try writeObservation(req, observation);
    if (observation.exceeded) {
        // Reject before the handler runs; the response hook adds headers.
        var response = Response.text("{\"detail\":\"Rate limit exceeded\"}").withStatus(.too_many_requests);
        response.content_type = "application/json";
        req.respondEarly(response);
    }
}

pub fn responseHook(req: *Request, response: *Response, allocator: std.mem.Allocator) !void {
    _ = req;
    _ = response;
    _ = allocator;
}

fn responseHookWithContext(
    req: *Request,
    response: *Response,
    allocator: std.mem.Allocator,
    context: ?*anyopaque,
) !void {
    const limit = req.dependency("_rate_limit") orelse return;
    const remaining = req.dependency("_rate_remaining") orelse return;
    const reset = req.dependency("_rate_reset") orelse return;

    try response.setHeader(allocator, "X-RateLimit-Limit", limit);
    try response.setHeader(allocator, "X-RateLimit-Remaining", remaining);
    try response.setHeader(allocator, "X-RateLimit-Reset", reset);

    if (req.dependency("_rate_exceeded")) |_| {
        const state = contextToState(context) orelse return;
        var retry_buf: [20]u8 = undefined;
        const retry_after = std.fmt.bufPrint(&retry_buf, "{d}", .{state.options.window_seconds}) catch "60";
        try response.setHeader(allocator, "Retry-After", retry_after);
    }
}

fn deinitContext(context: ?*anyopaque, allocator: std.mem.Allocator) void {
    _ = allocator;
    const state = contextToState(context) orelse return;
    state.deinit();
}

fn contextToState(context: ?*anyopaque) ?*RateLimitState {
    const ptr = context orelse return null;
    return @ptrCast(@alignCast(ptr));
}

/// Create a Middleware struct ready to register with the app.
pub fn middleware(allocator: std.mem.Allocator, options: RateLimitOptions) App.Middleware {
    const state = RateLimitState.init(allocator, options) catch @panic("failed to initialize rate limit middleware");
    return .{
        .name = "rate_limit",
        .context = @ptrCast(state),
        .request_hook_with_context = &requestHookWithContext,
        .response_hook_with_context = &responseHookWithContext,
        .deinit_hook = &deinitContext,
    };
}
