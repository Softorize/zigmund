//! In-process background job queue and TTL cache.
//!
//! `JobQueue` runs jobs on a pool of worker tasks, off the request path:
//! bounded capacity (back-pressure instead of unbounded memory), retries with
//! exponential backoff, and graceful drain on `deinit`.
//!
//! ```zig
//! var jobs = try zigmund.JobQueue.init(allocator, .{ .workers = 4 });
//! defer jobs.deinit(); // drains queued jobs
//! try jobs.enqueue(SendEmail, .{ .to = "a@example.com" });
//! ```
//! A job type has `pub fn run(self: *const @This()) !void`; its value is copied
//! into the queue (own any heap data it points to).
const std = @import("std");
const zio = @import("../runtime/io.zig");

pub const JobQueueOptions = struct {
    workers: usize = 4,
    capacity: usize = 10_000,
    max_attempts: u8 = 3,
    retry_backoff_ms: u64 = 100,
};

pub const EnqueueError = error{ QueueFull, QueueClosed, OutOfMemory };

const Job = struct {
    context: *anyopaque,
    run_fn: *const fn (*anyopaque) anyerror!void,
    free_fn: *const fn (*anyopaque, std.mem.Allocator) void,
    name: []const u8,
    attempts: u8 = 0,
};

pub const JobQueue = struct {
    allocator: std.mem.Allocator,
    options: JobQueueOptions,
    mutex: zio.Mutex = .{},
    cond: zio.Condition = .{},
    jobs: std.Deque(Job) = .empty,
    closed: bool = false,
    workers: []std.Thread = &.{},
    stats: Stats = .{},

    pub const Stats = struct {
        enqueued: std.atomic.Value(u64) = .init(0),
        succeeded: std.atomic.Value(u64) = .init(0),
        failed: std.atomic.Value(u64) = .init(0),
        retried: std.atomic.Value(u64) = .init(0),
    };

    /// Heap-allocates the queue (workers hold a stable pointer).
    pub fn init(allocator: std.mem.Allocator, options: JobQueueOptions) !*JobQueue {
        const self = try allocator.create(JobQueue);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .options = options };
        self.workers = try allocator.alloc(std.Thread, @max(options.workers, 1));
        var spawned: usize = 0;
        errdefer {
            self.shutdown();
            for (self.workers[0..spawned]) |t| t.join();
            allocator.free(self.workers);
        }
        for (self.workers) |*t| {
            t.* = try std.Thread.spawn(.{}, workerLoop, .{self});
            spawned += 1;
        }
        return self;
    }

    /// Stop accepting jobs, finish everything queued, join workers, free.
    pub fn deinit(self: *JobQueue) void {
        self.shutdown();
        for (self.workers) |t| t.join();
        self.allocator.free(self.workers);
        while (self.jobs.popFront()) |job| job.free_fn(job.context, self.allocator);
        self.jobs.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn shutdown(self: *JobQueue) void {
        self.mutex.lock();
        self.closed = true;
        self.mutex.unlock();
        self.cond.broadcast();
    }

    pub fn pending(self: *JobQueue) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.jobs.len;
    }

    pub fn enqueue(self: *JobQueue, comptime T: type, value: T) EnqueueError!void {
        const Adapter = struct {
            fn run(ctx: *anyopaque) anyerror!void {
                const typed: *T = @ptrCast(@alignCast(ctx));
                return typed.run();
            }
            fn free(ctx: *anyopaque, allocator: std.mem.Allocator) void {
                const typed: *T = @ptrCast(@alignCast(ctx));
                if (@hasDecl(T, "deinit")) typed.deinit(allocator);
                allocator.destroy(typed);
            }
        };
        const ctx = try self.allocator.create(T);
        errdefer self.allocator.destroy(ctx);
        ctx.* = value;

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed) return error.QueueClosed;
        if (self.jobs.len >= self.options.capacity) return error.QueueFull;
        try self.jobs.pushBack(self.allocator, .{
            .context = ctx,
            .run_fn = Adapter.run,
            .free_fn = Adapter.free,
            .name = @typeName(T),
        });
        _ = self.stats.enqueued.fetchAdd(1, .monotonic);
        self.cond.signal();
    }

    fn workerLoop(self: *JobQueue) void {
        while (true) {
            self.mutex.lock();
            while (self.jobs.len == 0 and !self.closed) self.cond.timedWait(&self.mutex, 50 * std.time.ns_per_ms) catch {};
            var job = self.jobs.popFront() orelse {
                self.mutex.unlock();
                return; // closed and drained
            };
            self.mutex.unlock();

            while (true) {
                job.attempts += 1;
                job.run_fn(job.context) catch |err| {
                    if (job.attempts < self.options.max_attempts) {
                        _ = self.stats.retried.fetchAdd(1, .monotonic);
                        const backoff = self.options.retry_backoff_ms * (@as(u64, 1) << @intCast(@min(job.attempts - 1, 10)));
                        zio.sleep(backoff * std.time.ns_per_ms);
                        continue;
                    }
                    _ = self.stats.failed.fetchAdd(1, .monotonic);
                    std.log.err("job {s} failed after {d} attempt(s): {s}", .{ job.name, job.attempts, @errorName(err) });
                    break;
                };
                _ = self.stats.succeeded.fetchAdd(1, .monotonic);
                break;
            }
            job.free_fn(job.context, self.allocator);
        }
    }
};

/// Thread-safe in-memory cache with per-entry TTL and a size cap (oldest
/// entries evicted first). Keys and values are copied.
pub const TtlCache = struct {
    allocator: std.mem.Allocator,
    max_entries: usize,
    default_ttl_ms: u64,
    mutex: zio.Mutex = .{},
    map: std.StringHashMapUnmanaged(Item) = .empty,

    const Item = struct { value: []u8, expires_ns: u64, inserted_ns: u64 };

    pub fn init(allocator: std.mem.Allocator, options: struct { max_entries: usize = 10_000, default_ttl_ms: u64 = 60_000 }) TtlCache {
        return .{ .allocator = allocator, .max_entries = options.max_entries, .default_ttl_ms = options.default_ttl_ms };
    }

    pub fn deinit(self: *TtlCache) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.value);
        }
        self.map.deinit(self.allocator);
    }

    /// Copies the cached value into `allocator`, or null when absent/expired.
    pub fn get(self: *TtlCache, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const item = self.map.get(key) orelse return null;
        if (zio.monotonicNs() >= item.expires_ns) {
            self.removeLocked(key);
            return null;
        }
        return try allocator.dupe(u8, item.value);
    }

    pub fn put(self: *TtlCache, key: []const u8, value: []const u8, ttl_ms: ?u64) !void {
        const now = zio.monotonicNs();
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.map.getPtr(key)) |existing| {
            self.allocator.free(existing.value);
            existing.* = .{ .value = owned_value, .expires_ns = now + (ttl_ms orelse self.default_ttl_ms) * std.time.ns_per_ms, .inserted_ns = now };
            return;
        }
        if (self.map.count() >= self.max_entries) self.evictLocked(now);
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.map.put(self.allocator, owned_key, .{ .value = owned_value, .expires_ns = now + (ttl_ms orelse self.default_ttl_ms) * std.time.ns_per_ms, .inserted_ns = now });
    }

    pub fn remove(self: *TtlCache, key: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.removeLocked(key);
    }

    fn removeLocked(self: *TtlCache, key: []const u8) void {
        if (self.map.fetchRemove(key)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.value);
        }
    }

    fn evictLocked(self: *TtlCache, now: u64) void {
        var oldest: ?[]const u8 = null;
        var oldest_at: u64 = std.math.maxInt(u64);
        var expired: ?[]const u8 = null;
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (now >= e.value_ptr.expires_ns) {
                expired = e.key_ptr.*;
                break;
            }
            if (e.value_ptr.inserted_ns < oldest_at) {
                oldest_at = e.value_ptr.inserted_ns;
                oldest = e.key_ptr.*;
            }
        }
        if (expired orelse oldest) |k| self.removeLocked(k);
    }
};

var test_runs: std.atomic.Value(u32) = .init(0);
var test_flaky: std.atomic.Value(u32) = .init(0);

const CountJob = struct {
    pub fn run(_: *const CountJob) !void {
        _ = test_runs.fetchAdd(1, .monotonic);
    }
};

const FlakyJob = struct {
    pub fn run(_: *const FlakyJob) !void {
        if (test_flaky.fetchAdd(1, .monotonic) < 2) return error.Transient;
    }
};

test "job queue runs, retries and drains on deinit" {
    test_runs.store(0, .monotonic);
    test_flaky.store(0, .monotonic);
    const q = try JobQueue.init(std.testing.allocator, .{ .workers = 3, .retry_backoff_ms = 1 });
    var i: usize = 0;
    while (i < 100) : (i += 1) try q.enqueue(CountJob, .{});
    try q.enqueue(FlakyJob, .{});
    const stats = &q.stats;
    _ = stats;
    q.deinit(); // drains
    try std.testing.expectEqual(@as(u32, 100), test_runs.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 3), test_flaky.load(.monotonic));
}

test "job queue applies back-pressure" {
    const q = try JobQueue.init(std.testing.allocator, .{ .workers = 1, .capacity = 0 });
    defer q.deinit();
    try std.testing.expectError(error.QueueFull, q.enqueue(CountJob, .{}));
}

test "ttl cache expires and evicts" {
    var cache = TtlCache.init(std.testing.allocator, .{ .max_entries = 2, .default_ttl_ms = 60_000 });
    defer cache.deinit();
    try cache.put("a", "1", null);
    try cache.put("b", "2", 1);
    zio.sleep(5 * std.time.ns_per_ms);
    try std.testing.expect((try cache.get(std.testing.allocator, "b")) == null);
    try cache.put("c", "3", null);
    try cache.put("d", "4", null); // evicts oldest ("a")
    try std.testing.expect((try cache.get(std.testing.allocator, "a")) == null);
    const d = (try cache.get(std.testing.allocator, "d")).?;
    defer std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("4", d);
}
