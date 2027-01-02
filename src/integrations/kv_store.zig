//! Shared key-value store interface used by middleware that must agree
//! across replicas (rate limiting, idempotency keys).
//!
//! `MemoryStore` keeps state in-process (single instance, tests).
//! `zigmund.redis.RedisStore` shares it between instances.
const std = @import("std");
const zio = @import("../runtime/io.zig");

pub const Error = error{ StoreUnavailable, OutOfMemory };

pub const WindowCount = struct {
    /// Count in the current window, including this hit.
    count: u64,
    /// Seconds until the window resets.
    reset_in_seconds: i64,
};

pub const KvStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Increment `key`; when it doesn't exist create it with a TTL of
        /// `window_seconds` (fixed-window counter).
        incrWindow: *const fn (ptr: *anyopaque, key: []const u8, window_seconds: u32) Error!WindowCount,
        /// Get a copy of the value (caller frees with `allocator`), or null.
        get: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) Error!?[]u8,
        /// Set with a TTL in seconds (overwrites).
        put: *const fn (ptr: *anyopaque, key: []const u8, value: []const u8, ttl_seconds: u32) Error!void,
        /// Set only if absent, with a TTL. Returns true when it was set.
        putIfAbsent: *const fn (ptr: *anyopaque, key: []const u8, value: []const u8, ttl_seconds: u32) Error!bool,
        delete: *const fn (ptr: *anyopaque, key: []const u8) Error!void,
    };

    pub fn incrWindow(self: KvStore, key: []const u8, window_seconds: u32) Error!WindowCount {
        return self.vtable.incrWindow(self.ptr, key, window_seconds);
    }
    pub fn get(self: KvStore, allocator: std.mem.Allocator, key: []const u8) Error!?[]u8 {
        return self.vtable.get(self.ptr, allocator, key);
    }
    pub fn put(self: KvStore, key: []const u8, value: []const u8, ttl_seconds: u32) Error!void {
        return self.vtable.put(self.ptr, key, value, ttl_seconds);
    }
    pub fn putIfAbsent(self: KvStore, key: []const u8, value: []const u8, ttl_seconds: u32) Error!bool {
        return self.vtable.putIfAbsent(self.ptr, key, value, ttl_seconds);
    }
    pub fn delete(self: KvStore, key: []const u8) Error!void {
        return self.vtable.delete(self.ptr, key);
    }
};

/// In-process store with TTLs and a bound on the number of keys.
pub const MemoryStore = struct {
    allocator: std.mem.Allocator,
    mutex: zio.Mutex = .{},
    map: std.StringHashMapUnmanaged(Item) = .empty,
    max_keys: usize,

    const Item = struct { value: []u8, expires_at_ms: i64 };

    pub fn init(allocator: std.mem.Allocator, max_keys: usize) MemoryStore {
        return .{ .allocator = allocator, .max_keys = max_keys };
    }

    pub fn deinit(self: *MemoryStore) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.value);
        }
        self.map.deinit(self.allocator);
    }

    pub fn store(self: *MemoryStore) KvStore {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: KvStore.VTable = .{
        .incrWindow = incrWindow,
        .get = get,
        .put = put,
        .putIfAbsent = putIfAbsent,
        .delete = delete,
    };

    fn self_(ptr: *anyopaque) *MemoryStore {
        return @ptrCast(@alignCast(ptr));
    }

    /// Caller holds the mutex. Returns the live item or null (removing an expired one).
    fn liveLocked(self: *MemoryStore, key: []const u8, now: i64) ?*Item {
        const item = self.map.getPtr(key) orelse return null;
        if (item.expires_at_ms > now) return item;
        if (self.map.fetchRemove(key)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.value);
        }
        return null;
    }

    fn makeRoomLocked(self: *MemoryStore, now: i64) void {
        if (self.map.count() < self.max_keys) return;
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.allocator);
        var soonest_key: ?[]const u8 = null;
        var soonest: i64 = std.math.maxInt(i64);
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.expires_at_ms <= now) {
                doomed.append(self.allocator, e.key_ptr.*) catch break;
            } else if (e.value_ptr.expires_at_ms < soonest) {
                soonest = e.value_ptr.expires_at_ms;
                soonest_key = e.key_ptr.*;
            }
        }
        if (doomed.items.len == 0) if (soonest_key) |k| doomed.append(self.allocator, k) catch {};
        for (doomed.items) |k| {
            if (self.map.fetchRemove(k)) |kv| {
                self.allocator.free(kv.key);
                self.allocator.free(kv.value.value);
            }
        }
    }

    fn setLocked(self: *MemoryStore, key: []const u8, value: []const u8, expires_at_ms: i64) Error!void {
        const copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(copy);
        if (self.map.getPtr(key)) |item| {
            self.allocator.free(item.value);
            item.* = .{ .value = copy, .expires_at_ms = expires_at_ms };
            return;
        }
        self.makeRoomLocked(zio.milliTimestamp());
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.map.put(self.allocator, owned_key, .{ .value = copy, .expires_at_ms = expires_at_ms });
    }

    fn incrWindow(ptr: *anyopaque, key: []const u8, window_seconds: u32) Error!WindowCount {
        const self = self_(ptr);
        const now = zio.milliTimestamp();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.liveLocked(key, now)) |item| {
            const n = (std.fmt.parseInt(u64, item.value, 10) catch 0) + 1;
            var buf: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
            const copy = try self.allocator.dupe(u8, text);
            self.allocator.free(item.value);
            item.value = copy;
            return .{ .count = n, .reset_in_seconds = @divFloor(item.expires_at_ms - now + 999, 1000) };
        }
        try self.setLocked(key, "1", now + @as(i64, window_seconds) * 1000);
        return .{ .count = 1, .reset_in_seconds = window_seconds };
    }

    fn get(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) Error!?[]u8 {
        const self = self_(ptr);
        self.mutex.lock();
        defer self.mutex.unlock();
        const item = self.liveLocked(key, zio.milliTimestamp()) orelse return null;
        return try allocator.dupe(u8, item.value);
    }

    fn put(ptr: *anyopaque, key: []const u8, value: []const u8, ttl_seconds: u32) Error!void {
        const self = self_(ptr);
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.setLocked(key, value, zio.milliTimestamp() + @as(i64, ttl_seconds) * 1000);
    }

    fn putIfAbsent(ptr: *anyopaque, key: []const u8, value: []const u8, ttl_seconds: u32) Error!bool {
        const self = self_(ptr);
        const now = zio.milliTimestamp();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.liveLocked(key, now) != null) return false;
        try self.setLocked(key, value, now + @as(i64, ttl_seconds) * 1000);
        return true;
    }

    fn delete(ptr: *anyopaque, key: []const u8) Error!void {
        const self = self_(ptr);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.map.fetchRemove(key)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.value);
        }
    }
};

test "memory store counts windows, expires and bounds keys" {
    var mem = MemoryStore.init(std.testing.allocator, 2);
    defer mem.deinit();
    const s = mem.store();
    try std.testing.expectEqual(@as(u64, 1), (try s.incrWindow("a", 60)).count);
    try std.testing.expectEqual(@as(u64, 2), (try s.incrWindow("a", 60)).count);
    try std.testing.expect(try s.putIfAbsent("k", "v1", 60));
    try std.testing.expect(!try s.putIfAbsent("k", "v2", 60));
    const got = (try s.get(std.testing.allocator, "k")).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("v1", got);
    try s.put("x", "y", 60); // evicts one (bound 2)
    try std.testing.expect(mem.map.count() <= 2);
    try s.delete("x");
    try std.testing.expect((try s.get(std.testing.allocator, "x")) == null);
}
