const std = @import("std");
const zio = @import("../runtime/io.zig");
const App = @import("../core/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

pub const SessionOptions = struct {
    /// Name of the session cookie.
    cookie_name: []const u8 = "session_id",
    /// Session expiry in seconds (0 = browser session).
    max_age: u32 = 3600,
    /// Cookie path.
    cookie_path: []const u8 = "/",
    /// Cookie HttpOnly flag.
    http_only: bool = true,
    /// Cookie secure flag.
    secure: bool = false,
    /// Cookie SameSite.
    same_site: enum { strict, lax, none } = .lax,
};

/// Session data stored per session ID.
pub const SessionData = struct {
    values: std.StringHashMap([]const u8),
    created_at: i64,
    last_accessed: i64,
    modified: bool,

    fn init(allocator: std.mem.Allocator) SessionData {
        return .{
            .values = std.StringHashMap([]const u8).init(allocator),
            .created_at = zio.timestamp(),
            .last_accessed = zio.timestamp(),
            .modified = false,
        };
    }

    fn deinit(self: *SessionData) void {
        self.values.deinit();
    }
};

/// Pluggable session store interface.
pub const SessionStore = struct {
    ptr: *anyopaque,
    getFn: *const fn (*anyopaque, []const u8) ?*SessionData,
    putFn: *const fn (*anyopaque, []const u8) anyerror!*SessionData,
    removeFn: *const fn (*anyopaque, []const u8) void,
    /// Optional: atomically check that `id` exists and is not idle for more
    /// than `max_age` seconds (removing it if expired). Stores that implement
    /// this avoid reading session memory outside their lock.
    validateFn: ?*const fn (*anyopaque, []const u8, u32) bool = null,

    /// Returns true when `id` names a live session (and touches it).
    pub fn validate(self: SessionStore, id: []const u8, max_age: u32) bool {
        if (self.validateFn) |f| return f(self.ptr, id, max_age);
        const session = self.get(id) orelse return false;
        if (max_age != 0 and zio.timestamp() - session.last_accessed >= @as(i64, max_age)) {
            self.remove(id);
            return false;
        }
        return true;
    }

    pub fn get(self: SessionStore, id: []const u8) ?*SessionData {
        return self.getFn(self.ptr, id);
    }

    pub fn getOrCreate(self: SessionStore, id: []const u8) !*SessionData {
        return self.putFn(self.ptr, id);
    }

    pub fn remove(self: SessionStore, id: []const u8) void {
        self.removeFn(self.ptr, id);
    }
};

/// Default in-memory session store.
pub const InMemoryStore = struct {
    sessions: std.StringHashMap(*SessionData),
    allocator: std.mem.Allocator,
    mutex: zio.Mutex = .{},
    /// Hard cap on stored sessions. When reached, idle sessions older than
    /// `idle_ttl_seconds` are swept, then the least recently used is evicted.
    max_sessions: usize = 100_000,
    idle_ttl_seconds: i64 = 3600,

    pub fn init(allocator: std.mem.Allocator) InMemoryStore {
        return .{
            .sessions = std.StringHashMap(*SessionData).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *InMemoryStore) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var iter = self.sessions.iterator();
        while (iter.next()) |entry| {
            self.destroySession(entry.key_ptr.*, entry.value_ptr.*);
        }
        self.sessions.deinit();
    }

    pub fn store(self: *InMemoryStore) SessionStore {
        return .{
            .ptr = @ptrCast(self),
            .getFn = @ptrCast(&getFn),
            .putFn = @ptrCast(&putFn),
            .removeFn = @ptrCast(&removeFn),
            .validateFn = @ptrCast(&validateFn),
        };
    }

    fn validateFn(self: *InMemoryStore, id: []const u8, max_age: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const session = self.sessions.get(id) orelse return false;
        const now = zio.timestamp();
        if (max_age != 0 and now - session.last_accessed >= @as(i64, max_age)) {
            if (self.sessions.fetchRemove(id)) |entry| self.destroySession(entry.key, entry.value);
            return false;
        }
        session.last_accessed = now;
        return true;
    }

    /// Number of live sessions (for metrics / tests).
    pub fn count(self: *InMemoryStore) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sessions.count();
    }

    fn evictLocked(self: *InMemoryStore) void {
        const now = zio.timestamp();
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.allocator);
        var lru_key: ?[]const u8 = null;
        var lru_at: i64 = std.math.maxInt(i64);
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            const last = entry.value_ptr.*.last_accessed;
            if (now - last >= self.idle_ttl_seconds) {
                doomed.append(self.allocator, entry.key_ptr.*) catch break;
            } else if (last < lru_at) {
                lru_at = last;
                lru_key = entry.key_ptr.*;
            }
        }
        for (doomed.items) |key| {
            if (self.sessions.fetchRemove(key)) |entry| self.destroySession(entry.key, entry.value);
        }
        if (self.sessions.count() < self.max_sessions) return;
        if (lru_key) |key| {
            if (self.sessions.fetchRemove(key)) |entry| self.destroySession(entry.key, entry.value);
        }
    }

    fn getFn(self: *InMemoryStore, id: []const u8) ?*SessionData {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sessions.get(id);
    }

    fn putFn(self: *InMemoryStore, id: []const u8) !*SessionData {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.sessions.get(id)) |existing| {
            existing.last_accessed = zio.timestamp();
            return existing;
        }

        if (self.sessions.count() >= self.max_sessions) self.evictLocked();

        const owned_id = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned_id);

        const data = try self.allocator.create(SessionData);
        errdefer self.allocator.destroy(data);
        data.* = SessionData.init(self.allocator);

        try self.sessions.put(owned_id, data);
        return data;
    }

    fn removeFn(self: *InMemoryStore, id: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.sessions.fetchRemove(id)) |entry| {
            self.destroySession(entry.key, entry.value);
        }
    }

    fn destroySession(self: *InMemoryStore, key: []const u8, data: *SessionData) void {
        data.deinit();
        self.allocator.destroy(data);
        self.allocator.free(key);
    }
};

const SessionMiddlewareState = struct {
    allocator: std.mem.Allocator,
    options: SessionOptions,
    store: SessionStore,
    owned_memory_store: ?*InMemoryStore = null,

    fn init(
        allocator: std.mem.Allocator,
        options: SessionOptions,
        custom_store: ?SessionStore,
    ) !*SessionMiddlewareState {
        const state = try allocator.create(SessionMiddlewareState);
        errdefer allocator.destroy(state);

        state.* = .{
            .allocator = allocator,
            .options = options,
            .store = undefined,
        };

        if (custom_store) |store| {
            state.store = store;
            return state;
        }

        const memory_store = try allocator.create(InMemoryStore);
        errdefer allocator.destroy(memory_store);
        memory_store.* = InMemoryStore.init(allocator);

        state.owned_memory_store = memory_store;
        state.store = memory_store.store();
        return state;
    }

    fn deinit(self: *SessionMiddlewareState) void {
        if (self.owned_memory_store) |store| {
            store.deinit();
            self.allocator.destroy(store);
        }
        self.allocator.destroy(self);
    }
};

pub fn configure(_: std.mem.Allocator, _: SessionOptions, _: ?SessionStore) void {}

pub fn deinit() void {}

fn generateSessionId(allocator: std.mem.Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    zio.randomBytes(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return try allocator.dupe(u8, &hex);
}

fn extractCookieValue(cookies: []const u8, name: []const u8) ?[]const u8 {
    var iter = std.mem.splitSequence(u8, cookies, "; ");
    while (iter.next()) |pair| {
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            const key = std.mem.trim(u8, pair[0..eq], " ");
            if (std.mem.eql(u8, key, name)) {
                return pair[eq + 1 ..];
            }
        }
    }
    return null;
}

/// Server-generated IDs are 32 lowercase hex chars; anything else is rejected
/// without touching the store.
fn isWellFormedSessionId(id: []const u8) bool {
    if (id.len != 32) return false;
    for (id) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// Destroy the current session (e.g. on logout). A fresh session cookie is
/// issued on the response.
pub fn destroy(req: *Request, store: SessionStore) !void {
    if (req.dependency("_session_id")) |id| store.remove(id);
    try regenerateId(req, store, req.allocator);
}

/// Rotate the session ID (call after login / privilege change to prevent
/// session fixation). Data stored under the old ID is dropped.
pub fn regenerate(req: *Request, store: SessionStore) ![]const u8 {
    if (req.dependency("_session_id")) |id| store.remove(id);
    return regenerateId(req, store, req.allocator);
}

fn regenerateId(req: *Request, store: SessionStore, allocator: std.mem.Allocator) ![]const u8 {
    const new_id = try generateSessionId(allocator);
    defer allocator.free(new_id);
    _ = try store.getOrCreate(new_id);
    try req.setDependencyValue("_session_id", new_id);
    try req.setDependencyValue("_session_new", "true");
    return req.dependency("_session_id").?;
}

pub fn requestHook(req: *Request, allocator: std.mem.Allocator) !void {
    _ = req;
    _ = allocator;
}

fn requestHookWithContext(req: *Request, allocator: std.mem.Allocator, context: ?*anyopaque) !void {
    const state = contextToState(context) orelse return;
    const sess_store = state.store;
    const options = state.options;

    var session_id: ?[]const u8 = null;
    if (req.header("cookie")) |cookies| {
        session_id = extractCookieValue(cookies, options.cookie_name);
    }

    var is_new = false;
    var owned_id: ?[]u8 = null;

    if (session_id) |existing_id| {
        if (!isWellFormedSessionId(existing_id) or !sess_store.validate(existing_id, options.max_age)) {
            session_id = null;
        }
    }

    if (session_id == null) {
        owned_id = try generateSessionId(allocator);
        session_id = owned_id.?;
        is_new = true;
    }
    defer if (owned_id) |id| allocator.free(id);

    _ = try sess_store.getOrCreate(session_id.?);

    try req.setDependencyValue("_session_id", session_id.?);
    if (is_new) {
        try req.setDependencyValue("_session_new", "true");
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
    const state = contextToState(context) orelse return;
    const session_id = req.dependency("_session_id") orelse return;

    if (req.dependency("_session_new") != null) {
        const same_site_str: []const u8 = switch (state.options.same_site) {
            .strict => "Strict",
            .lax => "Lax",
            .none => "None",
        };

        var cookie_buf: std.ArrayList(u8) = .empty;
        try zio.listWriter(&cookie_buf, allocator).print("{s}={s}; Path={s}; SameSite={s}", .{
            state.options.cookie_name,
            session_id,
            state.options.cookie_path,
            same_site_str,
        });
        if (state.options.http_only) try cookie_buf.appendSlice(allocator, "; HttpOnly");
        if (state.options.secure) try cookie_buf.appendSlice(allocator, "; Secure");
        if (state.options.max_age > 0) {
            try zio.listWriter(&cookie_buf, allocator).print("; Max-Age={d}", .{state.options.max_age});
        }

        const cookie_str = try cookie_buf.toOwnedSlice(allocator);
        defer allocator.free(cookie_str);
        try response.setHeader(allocator, "Set-Cookie", cookie_str);
    }
}

fn deinitContext(context: ?*anyopaque, allocator: std.mem.Allocator) void {
    _ = allocator;
    const state = contextToState(context) orelse return;
    state.deinit();
}

fn contextToState(context: ?*anyopaque) ?*SessionMiddlewareState {
    const ptr = context orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn middlewareWithStore(
    allocator: std.mem.Allocator,
    options: SessionOptions,
    store: SessionStore,
) App.Middleware {
    const state = SessionMiddlewareState.init(allocator, options, store) catch @panic("failed to initialize session middleware");
    return .{
        .name = "session",
        .context = @ptrCast(state),
        .request_hook_with_context = &requestHookWithContext,
        .response_hook_with_context = &responseHookWithContext,
        .deinit_hook = &deinitContext,
    };
}

/// Create a Middleware struct ready to register with the app.
pub fn middleware(allocator: std.mem.Allocator, options: SessionOptions) App.Middleware {
    const state = SessionMiddlewareState.init(allocator, options, null) catch @panic("failed to initialize session middleware");
    return .{
        .name = "session",
        .context = @ptrCast(state),
        .request_hook_with_context = &requestHookWithContext,
        .response_hook_with_context = &responseHookWithContext,
        .deinit_hook = &deinitContext,
    };
}
