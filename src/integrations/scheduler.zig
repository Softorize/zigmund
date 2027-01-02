//! Periodic jobs: fixed intervals and cron expressions.
//!
//! ```zig
//! var sched = zigmund.Scheduler.init(allocator, .{ .lock_store = redis.store() });
//! defer sched.deinit();
//! try sched.every("refresh-rates", 60_000, refreshRates);
//! try sched.cron("nightly-report", "30 2 * * *", nightlyReport); // 02:30 UTC
//! try sched.start();
//! ```
//!
//! Cron expressions have five fields (minute hour day-of-month month
//! day-of-week, UTC) with `*`, lists (`1,15`), ranges (`1-5`) and steps
//! (`*/10`, `0-30/5`). Day-of-week is 0-6 with Sunday = 0 (7 is also Sunday).
//! When both day fields are restricted, a day matches if either does (as in
//! Vixie cron).
//!
//! With `lock_store` set, each run first claims a key in the shared store, so
//! with N replicas a job runs once per tick instead of N times. Each job has
//! its own thread, so a slow job never delays another; a job that is still
//! running when its next tick comes is skipped, not run concurrently. Cron
//! minutes missed while a job was running are caught up with one run.
const std = @import("std");
const zio = @import("../runtime/io.zig");
const kv_store = @import("kv_store.zig");

pub const JobFn = *const fn () anyerror!void;

pub const Options = struct {
    /// Shared store used to elect one runner per tick across replicas.
    lock_store: ?kv_store.KvStore = null,
    /// Scheduler resolution.
    tick_ms: u64 = 1_000,
};

pub const CronError = error{InvalidCron};

/// A parsed 5-field cron expression (bit sets of allowed values).
pub const Cron = struct {
    minutes: u64,
    hours: u32,
    days: u32, // bit d for day-of-month d (1-31)
    months: u16, // bit m for month m (1-12)
    weekdays: u8, // bit w for weekday w (0-6, Sunday = 0)
    days_restricted: bool,
    weekdays_restricted: bool,

    pub fn parse(expr: []const u8) CronError!Cron {
        var fields: [5][]const u8 = undefined;
        var it = std.mem.tokenizeAny(u8, expr, " \t");
        var n: usize = 0;
        while (it.next()) |f| : (n += 1) {
            if (n == 5) return error.InvalidCron;
            fields[n] = f;
        }
        if (n != 5) return error.InvalidCron;
        var weekdays: u64 = try parseField(fields[4], 0, 7);
        if (weekdays & (1 << 7) != 0) weekdays |= 1; // 7 = Sunday
        return .{
            .minutes = try parseField(fields[0], 0, 59),
            .hours = @intCast(try parseField(fields[1], 0, 23)),
            .days = @intCast(try parseField(fields[2], 1, 31)),
            .months = @intCast(try parseField(fields[3], 1, 12)),
            .weekdays = @intCast(weekdays & 0x7f),
            // Vixie cron: a day field starting with "*" (e.g. "*/2") is unrestricted.
            .days_restricted = fields[2][0] != '*',
            .weekdays_restricted = fields[4][0] != '*',
        };
    }

    fn parseField(field: []const u8, min: u6, max: u6) CronError!u64 {
        var bits: u64 = 0;
        var parts = std.mem.splitScalar(u8, field, ',');
        while (parts.next()) |part| {
            if (part.len == 0) return error.InvalidCron;
            var range = part;
            var step: u6 = 1;
            if (std.mem.indexOfScalar(u8, part, '/')) |slash| {
                range = part[0..slash];
                step = std.fmt.parseInt(u6, part[slash + 1 ..], 10) catch return error.InvalidCron;
                if (step == 0) return error.InvalidCron;
            }
            var lo: u6 = min;
            var hi: u6 = max;
            if (!std.mem.eql(u8, range, "*")) {
                if (std.mem.indexOfScalar(u8, range, '-')) |dash| {
                    lo = std.fmt.parseInt(u6, range[0..dash], 10) catch return error.InvalidCron;
                    hi = std.fmt.parseInt(u6, range[dash + 1 ..], 10) catch return error.InvalidCron;
                } else {
                    lo = std.fmt.parseInt(u6, range, 10) catch return error.InvalidCron;
                    // "5/10" means 5, 15, 25, ...
                    hi = if (std.mem.indexOfScalar(u8, part, '/') != null) max else lo;
                }
            }
            if (lo < min or hi > max or lo > hi) return error.InvalidCron;
            var v: u7 = lo;
            while (v <= hi) : (v += step) bits |= @as(u64, 1) << @intCast(v);
        }
        return bits;
    }

    /// Does the minute starting at `unix_seconds` (UTC) match?
    pub fn matches(self: Cron, unix_seconds: i64) bool {
        if (unix_seconds < 0) return false;
        const es = std.time.epoch.EpochSeconds{ .secs = @intCast(unix_seconds) };
        const day = es.getEpochDay();
        const yd = day.calculateYearDay();
        const md = yd.calculateMonthDay();
        const ds = es.getDaySeconds();
        const minute = ds.getMinutesIntoHour();
        const hour = ds.getHoursIntoDay();
        const dom: u5 = @intCast(md.day_index + 1);
        const month: u4 = @intCast(@backingInt(md.month));
        const weekday: u3 = @intCast((day.day + 4) % 7); // 1970-01-01 was a Thursday
        if (self.minutes & (@as(u64, 1) << minute) == 0) return false;
        if (self.hours & (@as(u32, 1) << hour) == 0) return false;
        if (self.months & (@as(u16, 1) << month) == 0) return false;
        const dom_ok = self.days & (@as(u32, 1) << dom) != 0;
        const dow_ok = self.weekdays & (@as(u8, 1) << weekday) != 0;
        if (self.days_restricted and self.weekdays_restricted) return dom_ok or dow_ok;
        return dom_ok and dow_ok;
    }
};

const Schedule = union(enum) {
    every_ms: u64,
    cron: Cron,
};

const Job = struct {
    name: []const u8,
    schedule: Schedule,
    func: JobFn,
    next_due_ms: i64 = 0,
    last_cron_minute: i64 = -1,
    running: std.atomic.Value(bool) = .init(false),
    runs: std.atomic.Value(u64) = .init(0),
    failures: std.atomic.Value(u64) = .init(0),
};

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    options: Options,
    jobs: std.ArrayList(*Job) = .empty,
    stop_flag: std.atomic.Value(bool) = .init(false),
    threads: std.ArrayList(std.Thread) = .empty,
    started: bool = false,

    pub fn init(allocator: std.mem.Allocator, options: Options) Scheduler {
        return .{ .allocator = allocator, .options = options };
    }

    pub fn deinit(self: *Scheduler) void {
        self.stop();
        for (self.jobs.items) |job| self.allocator.destroy(job);
        self.jobs.deinit(self.allocator);
        self.threads.deinit(self.allocator);
    }

    /// Run `func` every `interval_ms` (first run one interval after start).
    pub fn every(self: *Scheduler, name: []const u8, interval_ms: u64, func: JobFn) !void {
        if (interval_ms == 0) return error.InvalidInterval;
        try self.add(name, .{ .every_ms = interval_ms }, func);
    }

    /// Run `func` when the UTC time matches a 5-field cron expression.
    pub fn cron(self: *Scheduler, name: []const u8, expr: []const u8, func: JobFn) !void {
        try self.add(name, .{ .cron = try Cron.parse(expr) }, func);
    }

    fn add(self: *Scheduler, name: []const u8, schedule: Schedule, func: JobFn) !void {
        if (self.started) return error.SchedulerRunning;
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        job.* = .{ .name = name, .schedule = schedule, .func = func };
        try self.jobs.append(self.allocator, job);
    }

    pub fn start(self: *Scheduler) !void {
        if (self.started) return;
        const now = zio.milliTimestamp();
        for (self.jobs.items) |job| switch (job.schedule) {
            .every_ms => |ms| job.next_due_ms = now + @as(i64, @intCast(ms)),
            .cron => job.last_cron_minute = @divFloor(now, 60_000), // don't fire for the current minute retroactively
        };
        self.stop_flag.store(false, .release);
        self.started = true;
        errdefer self.stop();
        for (self.jobs.items) |job| {
            try self.threads.append(self.allocator, try std.Thread.spawn(.{}, jobLoop, .{ self, job }));
        }
    }

    /// Stop scheduling and wait for running jobs to finish.
    pub fn stop(self: *Scheduler) void {
        self.stop_flag.store(true, .release);
        for (self.threads.items) |t| t.join();
        self.threads.clearRetainingCapacity();
        self.started = false;
    }

    pub fn runCount(self: *Scheduler, name: []const u8) u64 {
        for (self.jobs.items) |job| if (std.mem.eql(u8, job.name, name)) return job.runs.load(.monotonic);
        return 0;
    }

    fn jobLoop(self: *Scheduler, job: *Job) void {
        while (!self.stop_flag.load(.acquire)) {
            self.tickJob(job, zio.milliTimestamp());
            zio.sleep(self.options.tick_ms * std.time.ns_per_ms);
        }
    }

    /// Check every job once at `now_ms` (used by tests; threads call tickJob).
    fn tick(self: *Scheduler, now_ms: i64) void {
        for (self.jobs.items) |job| self.tickJob(job, now_ms);
    }

    fn tickJob(self: *Scheduler, job: *Job, now_ms: i64) void {
        var slot: i64 = undefined;
        switch (job.schedule) {
            .every_ms => |ms| {
                if (now_ms < job.next_due_ms) return;
                slot = @divFloor(now_ms, @as(i64, @intCast(ms)));
                job.next_due_ms = now_ms + @as(i64, @intCast(ms));
            },
            .cron => |c| {
                const minute = @divFloor(now_ms, 60_000);
                if (minute <= job.last_cron_minute) return;
                // Catch up on minutes missed while the job (or the host) was busy,
                // but run at most once, for the latest matching minute (look back <= 1 day).
                var m = @max(job.last_cron_minute + 1, minute - 24 * 60);
                var matched: ?i64 = null;
                while (m <= minute) : (m += 1) {
                    if (c.matches(m * 60)) matched = m;
                }
                job.last_cron_minute = minute;
                slot = matched orelse return;
            },
        }
        self.runJob(job, slot);
    }

    fn runJob(self: *Scheduler, job: *Job, slot: i64) void {
        if (job.running.swap(true, .acq_rel)) {
            std.log.warn("scheduled job {s} still running; skipping this tick", .{job.name});
            return;
        }
        defer job.running.store(false, .release);
        if (self.options.lock_store) |store| {
            var key_buf: [160]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "cron:{s}:{d}", .{ job.name[0..@min(job.name.len, 120)], slot }) catch return;
            const won = store.putIfAbsent(key, "1", 3600) catch |err| {
                std.log.warn("scheduled job {s}: lock store unavailable ({s}); skipping", .{ job.name, @errorName(err) });
                return;
            };
            if (!won) return; // another replica runs this tick
        }
        _ = job.runs.fetchAdd(1, .monotonic);
        job.func() catch |err| {
            _ = job.failures.fetchAdd(1, .monotonic);
            std.log.warn("scheduled job {s} failed: {s}", .{ job.name, @errorName(err) });
        };
    }
};

test "cron parsing and matching" {
    const every_5 = try Cron.parse("*/5 * * * *");
    try std.testing.expect(every_5.matches(1_700_000_100)); // 22:15 UTC
    try std.testing.expect(!every_5.matches(1_700_000_160)); // 22:16
    const nightly = try Cron.parse("30 2 * * *");
    try std.testing.expect(nightly.matches(1_699_929_000)); // 2023-11-14 02:30 UTC
    try std.testing.expect(!nightly.matches(1_699_929_060));
    const weekdays = try Cron.parse("0 9 * * 1-5");
    try std.testing.expect(weekdays.matches(1_699_952_400)); // Tue 2023-11-14 09:00
    try std.testing.expect(!weekdays.matches(1_700_384_400)); // Sun 2023-11-19 09:00
    const sunday7 = try Cron.parse("0 9 * * 7");
    try std.testing.expect(sunday7.matches(1_700_384_400));
    // Either day field matches when both are restricted.
    const first_or_monday = try Cron.parse("0 0 1 * 1");
    try std.testing.expect(first_or_monday.matches(1_700_438_400)); // Mon 2023-11-20
    try std.testing.expect(first_or_monday.matches(1_698_796_800)); // Wed 2023-11-01

    for ([_][]const u8{ "", "* * * *", "60 * * * *", "* 24 * * *", "*/0 * * * *", "5-1 * * * *", "a * * * *", "* * * * * *" }) |bad| {
        try std.testing.expectError(error.InvalidCron, Cron.parse(bad));
    }
}

var test_runs: std.atomic.Value(u32) = .init(0);
fn testJob() anyerror!void {
    _ = test_runs.fetchAdd(1, .monotonic);
}

test "interval jobs run and shared locks elect one runner per tick" {
    test_runs.store(0, .monotonic);
    var mem = kv_store.MemoryStore.init(std.testing.allocator, 100);
    defer mem.deinit();

    var a = Scheduler.init(std.testing.allocator, .{ .lock_store = mem.store() });
    defer a.deinit();
    var b = Scheduler.init(std.testing.allocator, .{ .lock_store = mem.store() });
    defer b.deinit();
    try a.every("sync", 1_000, testJob);
    try b.every("sync", 1_000, testJob);

    // Drive ticks by hand: both replicas reach the same slot; only one runs.
    for ([_]*Scheduler{ &a, &b }) |s| for (s.jobs.items) |job| {
        job.next_due_ms = 0;
    };
    a.tick(5_000);
    b.tick(5_000);
    try std.testing.expectEqual(@as(u32, 1), test_runs.load(.monotonic));
    a.tick(6_000);
    b.tick(6_000);
    try std.testing.expectEqual(@as(u32, 2), test_runs.load(.monotonic));
}

test "cron catches up missed minutes once and treats */n day fields as unrestricted" {
    test_runs.store(0, .monotonic);
    var s = Scheduler.init(std.testing.allocator, .{});
    defer s.deinit();
    try s.cron("nightly", "30 2 * * *", testJob);
    const job = s.jobs.items[0];
    // Last checked at 02:00; next check happens at 03:10 (a long job blocked us).
    job.last_cron_minute = @divFloor(1_699_927_200, 60); // 2023-11-14 02:00
    s.tick(1_699_931_400 * 1000); // 03:10
    try std.testing.expectEqual(@as(u32, 1), test_runs.load(.monotonic));
    s.tick(1_699_931_460 * 1000); // 03:11: nothing due
    try std.testing.expectEqual(@as(u32, 1), test_runs.load(.monotonic));

    // "*/2" day-of-month with a weekday restriction: AND semantics (Vixie cron).
    const c = try Cron.parse("0 0 */2 * 1");
    try std.testing.expect(!c.matches(1_698_796_800)); // Wed 2023-11-01: odd day, not Monday
    try std.testing.expect(!c.matches(1_700_438_400)); // Mon 2023-11-20: Monday, even day
    try std.testing.expect(c.matches(1_699_833_600)); // Mon 2023-11-13: odd day and Monday
}
