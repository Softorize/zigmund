//! Process-wide runtime counters, exported on the Prometheus endpoint.
const std = @import("std");
const builtin = @import("builtin");
const zio = @import("io.zig");

pub var connections_active: std.atomic.Value(u64) = .init(0);
pub var connections_accepted_total: std.atomic.Value(u64) = .init(0);
/// Connections refused by admission control (`max_connections`) or shutdown.
pub var connections_rejected_total: std.atomic.Value(u64) = .init(0);
pub var requests_in_flight: std.atomic.Value(u64) = .init(0);
var start_unix: std.atomic.Value(i64) = .init(0);

/// Record the process start time (first call wins).
pub fn markStarted() void {
    _ = start_unix.cmpxchgStrong(0, zio.timestamp(), .monotonic, .monotonic);
}

pub fn startedAtUnix() i64 {
    return start_unix.load(.monotonic);
}

fn maxRssBytes() ?u64 {
    if (builtin.target.os.tag == .windows) return null;
    const usage = std.posix.getrusage(std.posix.rusage.SELF);
    const raw: u64 = if (usage.maxrss < 0) 0 else @intCast(usage.maxrss);
    // Linux reports KiB, macOS/BSD bytes.
    return if (builtin.target.os.tag == .linux) raw * 1024 else raw;
}

fn openFds() ?u64 {
    if (builtin.target.os.tag != .linux) return null;
    var dir = zio.cwd().openDir(zio.get(), "/proc/self/fd", .{ .iterate = true }) catch return null;
    defer dir.close(zio.get());
    var it = dir.iterate();
    var n: u64 = 0;
    while (it.next(zio.get()) catch return null) |_| n += 1;
    return n;
}

pub fn renderPrometheus(writer: anytype) !void {
    const gauges = [_]struct { name: []const u8, help: []const u8, kind: []const u8, value: u64 }{
        .{ .name = "zigmund_connections_active", .help = "Open client connections.", .kind = "gauge", .value = connections_active.load(.monotonic) },
        .{ .name = "zigmund_connections_accepted_total", .help = "Client connections accepted.", .kind = "counter", .value = connections_accepted_total.load(.monotonic) },
        .{ .name = "zigmund_connections_rejected_total", .help = "Client connections refused by admission control or shutdown.", .kind = "counter", .value = connections_rejected_total.load(.monotonic) },
        .{ .name = "zigmund_http_requests_in_flight", .help = "Requests currently being handled.", .kind = "gauge", .value = requests_in_flight.load(.monotonic) },
    };
    for (gauges) |g| {
        try writer.print("# HELP {s} {s}\n# TYPE {s} {s}\n{s} {d}\n", .{ g.name, g.help, g.name, g.kind, g.name, g.value });
    }
    const started = startedAtUnix();
    if (started != 0) {
        try writer.print("# HELP process_start_time_seconds Start time of the process since unix epoch in seconds.\n# TYPE process_start_time_seconds gauge\nprocess_start_time_seconds {d}\n", .{started});
    }
    if (maxRssBytes()) |rss| {
        try writer.print("# HELP zigmund_process_max_resident_memory_bytes Peak resident set size.\n# TYPE zigmund_process_max_resident_memory_bytes gauge\nzigmund_process_max_resident_memory_bytes {d}\n", .{rss});
    }
    if (openFds()) |fds| {
        try writer.print("# HELP process_open_fds Number of open file descriptors.\n# TYPE process_open_fds gauge\nprocess_open_fds {d}\n", .{fds});
    }
}
