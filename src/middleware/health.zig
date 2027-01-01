const std = @import("std");
const zio = @import("../runtime/io.zig");

/// Default per-check budget for readiness probes.
pub const default_check_timeout_ms: u64 = 2_000;

const CheckTask = struct {
    check: HealthCheckFn,
    result: anyerror!void = error.Timeout,
    done: std.Io.Event = .unset,

    fn run(task: *CheckTask) void {
        task.result = task.check();
        task.done.set(zio.get());
    }
};

/// Runs every check concurrently, each bounded by `timeout_ms`; a check that
/// does not finish in time is canceled and reported as `error.Timeout`.
/// Cancelation takes effect at the check's next `std.Io` call; a check stuck
/// in blocking C I/O (e.g. a driver without timeouts) delays the probe until
/// it returns, so give such clients their own socket timeouts.
fn runChecks(allocator: std.mem.Allocator, checks: []const HealthCheckEntry, timeout_ms: u64) ![]anyerror!void {
    const io = zio.get();
    const tasks = try allocator.alloc(CheckTask, checks.len);
    defer allocator.free(tasks);
    const futures = try allocator.alloc(?std.Io.Future(void), checks.len);
    defer allocator.free(futures);
    const results = try allocator.alloc(anyerror!void, checks.len);
    errdefer allocator.free(results);

    for (checks, 0..) |entry, i| {
        tasks[i] = .{ .check = entry.check };
        futures[i] = io.concurrent(CheckTask.run, .{&tasks[i]}) catch null;
        if (futures[i] == null) tasks[i].run(); // no spare concurrency: run inline
    }
    const started = zio.monotonicNs();
    for (tasks, 0..) |*task, i| {
        if (futures[i]) |*future| {
            const elapsed_ms = (zio.monotonicNs() - started) / std.time.ns_per_ms;
            const remaining = if (elapsed_ms >= timeout_ms) 0 else timeout_ms - elapsed_ms;
            zio.waitEvent(&task.done, remaining) catch {
                const finished_in_time = task.done.isSet();
                future.cancel(io);
                results[i] = if (finished_in_time) task.result else error.Timeout;
                continue;
            };
            future.await(io);
        }
        results[i] = task.result;
    }
    return results;
}

/// Function type for health check probes.
pub const HealthCheckFn = *const fn () anyerror!void;

/// A named health check entry.
pub const HealthCheckEntry = struct {
    name: []const u8,
    check: HealthCheckFn,
};

/// Result for a single check within the readiness probe.
const CheckResult = struct {
    name: []const u8,
    ok: bool,
    err_msg: ?[]const u8 = null,
};

/// Build the liveness JSON response (always healthy).
pub fn liveResponse(allocator: std.mem.Allocator) !LiveResponse {
    const body =
        \\{"status":"alive"}
    ;
    const owned = try allocator.dupe(u8, body);
    return .{ .body = owned, .status = .ok };
}

/// Build the readiness JSON response by running all registered checks.
pub fn readyResponse(allocator: std.mem.Allocator, checks: []const HealthCheckEntry) !ReadyResult {
    return readyResponseWithTimeout(allocator, checks, default_check_timeout_ms);
}

pub fn readyResponseWithTimeout(allocator: std.mem.Allocator, checks: []const HealthCheckEntry, timeout_ms: u64) !ReadyResult {
    var all_ok = true;
    const outcomes = try runChecks(allocator, checks, timeout_ms);
    defer allocator.free(outcomes);

    // Build the checks JSON object
    var parts: std.ArrayList(u8) = .empty;
    defer parts.deinit(allocator);

    try parts.appendSlice(allocator, "{\"status\":");

    // First pass: run all checks and collect results
    var results: std.ArrayList(CheckResult) = .empty;
    defer {
        for (results.items) |r| {
            if (r.err_msg) |msg| allocator.free(msg);
        }
        results.deinit(allocator);
    }

    for (checks, outcomes) |entry, outcome| {
        outcome catch |err| {
            all_ok = false;
            const msg = try std.fmt.allocPrint(allocator, "failed: {s}", .{@errorName(err)});
            try results.append(allocator, .{ .name = entry.name, .ok = false, .err_msg = msg });
            continue;
        };
        try results.append(allocator, .{ .name = entry.name, .ok = true });
    }

    if (all_ok) {
        try parts.appendSlice(allocator, "\"healthy\"");
    } else {
        try parts.appendSlice(allocator, "\"unhealthy\"");
    }

    // Build checks object
    try parts.appendSlice(allocator, ",\"checks\":{");
    for (results.items, 0..) |r, i| {
        if (i > 0) try parts.append(allocator, ',');
        try parts.append(allocator, '"');
        try parts.appendSlice(allocator, r.name);
        try parts.appendSlice(allocator, "\":\"");
        if (r.ok) {
            try parts.appendSlice(allocator, "ok");
        } else {
            // Escape the error message for JSON
            if (r.err_msg) |msg| {
                for (msg) |c| {
                    switch (c) {
                        '"' => try parts.appendSlice(allocator, "\\\""),
                        '\\' => try parts.appendSlice(allocator, "\\\\"),
                        else => try parts.append(allocator, c),
                    }
                }
            }
        }
        try parts.append(allocator, '"');
    }
    try parts.appendSlice(allocator, "}}");

    const body = try allocator.dupe(u8, parts.items);
    const status: std.http.Status = if (all_ok) .ok else .service_unavailable;
    return .{ .body = body, .status = status };
}

pub const LiveResponse = struct {
    body: []u8,
    status: std.http.Status,
};

pub const ReadyResult = struct {
    body: []u8,
    status: std.http.Status,
};
