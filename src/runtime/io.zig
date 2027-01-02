//! Process-wide `std.Io` handle used by Zigmund internals.
//!
//! Zig 0.16 routes all I/O, clocks, synchronization, and entropy through an
//! `std.Io` implementation chosen by the application. Zigmund keeps a single
//! process-wide handle so framework internals (rate limiters, session stores,
//! metrics, static files, ...) can use it without threading `io` through every
//! public signature.
//!
//! Applications should install the `Io` they got from `main(init: std.process.Init)`
//! via `AppConfig.io` (or `zigmund.runtime.io.set`). When nothing is installed,
//! Zigmund lazily creates a multi-threaded `std.Io.Threaded` instance. In
//! tests, `std.testing.io` is used.
const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;

var installed: ?Io = null;
var default_threaded: Io.Threaded = undefined;
var default_state: std.atomic.Value(u8) = .init(0); // 0 = uninit, 1 = initializing, 2 = ready

/// Install the `Io` implementation Zigmund should use. Call once at startup,
/// before serving traffic.
pub fn set(io_impl: Io) void {
    installed = io_impl;
}

/// Returns the active `Io` implementation.
pub fn get() Io {
    if (installed) |io_impl| return io_impl;
    if (builtin.is_test) return std.testing.io;
    return defaultIo();
}

fn defaultIo() Io {
    if (default_state.load(.acquire) == 2) return default_threaded.io();
    if (default_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        default_threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
        default_state.store(2, .release);
    } else {
        while (default_state.load(.acquire) != 2) std.atomic.spinLoopHint();
    }
    return default_threaded.io();
}

/// Mutex that does not require callers to pass an `Io`. Lock acquisition is
/// uncancelable, matching the semantics of the pre-0.16 `std.Thread.Mutex`.
pub const Mutex = struct {
    inner: Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(get());
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(get());
    }
};

/// Condition variable paired with `Mutex`.
pub const Condition = struct {
    inner: Io.Condition = .init,

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(get(), &mutex.inner);
    }

    /// Waits with a timeout. May return early (spurious wakeup); callers must
    /// re-check their predicate in a loop, as with any condition variable.
    pub fn timedWait(self: *Condition, mutex: *Mutex, timeout_ns: u64) error{Timeout}!void {
        _ = self;
        if (timeout_ns == 0) return error.Timeout;
        mutex.unlock();
        sleep(@min(timeout_ns, std.time.ns_per_ms));
        mutex.lock();
    }

    pub fn signal(self: *Condition) void {
        self.inner.signal(get());
    }

    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(get());
    }
};

pub const WaitError = error{ Timeout, Canceled };

/// Waits until `event` is set or `timeout_ms` elapses. Unlike a single
/// `Event.waitTimeout`, spurious wakeups do not end the wait early, and the
/// caller's own cancelation is reported as `error.Canceled` (never as a
/// timeout) so it can be propagated.
pub fn waitEvent(event: *Io.Event, timeout_ms: u64) WaitError!void {
    const io = get();
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake });
    while (true) {
        event.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {
                if (event.isSet()) return;
                if (deadline.durationFromNow(io).raw.toNanoseconds() <= 0) return error.Timeout;
                continue;
            },
        };
        return;
    }
}

/// Wall-clock nanoseconds since the Unix epoch.
pub fn nanoTimestamp() i128 {
    return @intCast(Io.Timestamp.now(get(), .real).toNanoseconds());
}

/// Wall-clock milliseconds since the Unix epoch.
pub fn milliTimestamp() i64 {
    return Io.Timestamp.now(get(), .real).toMilliseconds();
}

/// Wall-clock seconds since the Unix epoch.
pub fn timestamp() i64 {
    return Io.Timestamp.now(get(), .real).toSeconds();
}

/// Monotonic nanoseconds since an unspecified point; use for measuring durations.
pub fn monotonicNs() u64 {
    const ns = Io.Timestamp.now(get(), .awake).toNanoseconds();
    return if (ns < 0) 0 else @intCast(ns);
}

/// Simple monotonic stopwatch (replacement for `std.time.Timer`).
pub const Timer = struct {
    started_ns: u64,

    pub fn start() Timer {
        return .{ .started_ns = monotonicNs() };
    }

    pub fn read(self: Timer) u64 {
        const now = monotonicNs();
        return if (now > self.started_ns) now - self.started_ns else 0;
    }

    pub fn reset(self: *Timer) void {
        self.started_ns = monotonicNs();
    }

    pub fn lap(self: *Timer) u64 {
        const now = monotonicNs();
        const elapsed = if (now > self.started_ns) now - self.started_ns else 0;
        self.started_ns = now;
        return elapsed;
    }
};

/// Sleep the current task for `ns` nanoseconds.
pub fn sleep(ns: u64) void {
    get().sleep(.fromNanoseconds(@intCast(ns)), .awake) catch {};
}

/// Fill `buffer` with cryptographically secure random bytes.
pub fn randomBytes(buffer: []u8) void {
    get().random(buffer);
}

/// Current working directory handle.
pub fn cwd() Io.Dir {
    return Io.Dir.cwd();
}

/// Read a whole file relative to the current working directory.
pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(get(), path, allocator, .limited(max_bytes));
}

/// Stat a file relative to the current working directory.
pub fn statFile(path: []const u8) !Io.File.Stat {
    return Io.Dir.cwd().statFile(get(), path, .{});
}

/// Returns true if `path` is accessible relative to the current working directory.
pub fn pathExists(path: []const u8) bool {
    Io.Dir.cwd().access(get(), path, .{}) catch return false;
    return true;
}

test "clock helpers are monotonic and sane" {
    const a = monotonicNs();
    const b = monotonicNs();
    try std.testing.expect(b >= a);
    try std.testing.expect(timestamp() > 1_600_000_000);
    try std.testing.expect(milliTimestamp() > 1_600_000_000_000);
}

test "mutex lock/unlock" {
    var m: Mutex = .{};
    m.lock();
    try std.testing.expect(!m.tryLock());
    m.unlock();
    try std.testing.expect(m.tryLock());
    m.unlock();
}

test "randomBytes fills buffer" {
    var buf: [32]u8 = @splat(0);
    randomBytes(&buf);
    var nonzero = false;
    for (buf) |b| if (b != 0) {
        nonzero = true;
    };
    try std.testing.expect(nonzero);
}

/// Writer adapter over `std.ArrayList(u8)` (replacement for the removed
/// `ArrayList.writer(allocator)` in Zig 0.16). Methods mirror `std.Io.Writer`.
pub const ListWriter = struct {
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub const Error = std.mem.Allocator.Error;

    pub fn writeAll(self: ListWriter, bytes: []const u8) Error!void {
        try self.list.appendSlice(self.allocator, bytes);
    }

    pub fn write(self: ListWriter, bytes: []const u8) Error!usize {
        try self.list.appendSlice(self.allocator, bytes);
        return bytes.len;
    }

    pub fn writeByte(self: ListWriter, byte: u8) Error!void {
        try self.list.append(self.allocator, byte);
    }

    pub fn writeByteNTimes(self: ListWriter, byte: u8, n: usize) Error!void {
        try self.list.appendNTimes(self.allocator, byte, n);
    }

    pub fn splatByteAll(self: ListWriter, byte: u8, n: usize) Error!void {
        try self.list.appendNTimes(self.allocator, byte, n);
    }

    pub fn print(self: ListWriter, comptime fmt: []const u8, args: anytype) Error!void {
        try self.list.print(self.allocator, fmt, args);
    }
};

pub fn listWriter(list: *std.ArrayList(u8), allocator: std.mem.Allocator) ListWriter {
    return .{ .list = list, .allocator = allocator };
}
