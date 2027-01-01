const std = @import("std");
const zio = @import("../runtime/io.zig");

/// Latency histogram bucket upper bounds in seconds (Prometheus defaults).
pub const duration_buckets_seconds = [_]f64{ 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 };
const bucket_bounds_us = blk: {
    var out: [duration_buckets_seconds.len]u64 = undefined;
    for (duration_buckets_seconds, 0..) |b, idx| out[idx] = @intFromFloat(b * 1_000_000);
    break :blk out;
};

/// Path label used for requests that matched no route, so scanners hitting
/// random URLs cannot explode label cardinality.
pub const unmatched_path_label = "<unmatched>";
/// Label used once `max_series` distinct series exist.
pub const overflow_path_label = "<overflow>";

pub const Registry = struct {
    allocator: std.mem.Allocator,
    mutex: zio.Mutex = .{},
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,
    /// Upper bound on distinct (method, path, status) series.
    max_series: usize = 10_000,

    const Entry = struct {
        method: std.http.Method,
        path: []u8,
        status: std.http.Status,
        key: []u8,
        requests_total: u64 = 0,
        latency_us_total: u128 = 0,
        latency_us_count: u64 = 0,
        /// Cumulative-at-render histogram counts; last slot is +Inf.
        buckets: [duration_buckets_seconds.len + 1]u64 = @splat(0),
    };

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.entries.items) |entry| {
            self.allocator.free(entry.path);
            self.allocator.free(entry.key);
        }
        self.entries.deinit(self.allocator);
        self.index.deinit(self.allocator);
    }

    fn seriesKey(buf: []u8, method: std.http.Method, path: []const u8, status: std.http.Status) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s} {d} {s}", .{ @tagName(method), @intFromEnum(status), path }) catch null;
    }

    pub fn observe(
        self: *Registry,
        method: std.http.Method,
        path_in: []const u8,
        status: std.http.Status,
        latency_us: u64,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var path = path_in;
        var key_buf: [512]u8 = undefined;
        var key = seriesKey(&key_buf, method, path, status) orelse blk: {
            path = overflow_path_label;
            break :blk seriesKey(&key_buf, method, path, status).?;
        };
        if (self.index.get(key) == null and self.entries.items.len >= self.max_series) {
            path = overflow_path_label;
            key = seriesKey(&key_buf, method, path, status).?;
        }

        const entry_index = self.index.get(key) orelse blk: {
            const owned_path = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(owned_path);
            const owned_key = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(owned_key);
            try self.entries.append(self.allocator, .{
                .method = method,
                .path = owned_path,
                .status = status,
                .key = owned_key,
            });
            errdefer _ = self.entries.pop();
            try self.index.put(self.allocator, owned_key, self.entries.items.len - 1);
            break :blk self.entries.items.len - 1;
        };

        const entry = &self.entries.items[entry_index];
        entry.requests_total += 1;
        entry.latency_us_total += latency_us;
        entry.latency_us_count += 1;
        var slot: usize = bucket_bounds_us.len;
        for (bucket_bounds_us, 0..) |bound, idx| {
            if (latency_us <= bound) {
                slot = idx;
                break;
            }
        }
        entry.buckets[slot] += 1;
    }

    pub fn renderPrometheus(self: *Registry, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var writer = zio.listWriter(&out, allocator);

        try writer.writeAll("# HELP zigmund_http_requests_total Total HTTP requests handled by Zigmund.\n");
        try writer.writeAll("# TYPE zigmund_http_requests_total counter\n");
        for (self.entries.items) |entry| {
            try writeMetricSample(&writer, "zigmund_http_requests_total", entry, entry.requests_total);
        }

        try writer.writeAll("# HELP zigmund_http_request_duration_seconds HTTP request latency.\n");
        try writer.writeAll("# TYPE zigmund_http_request_duration_seconds histogram\n");
        for (self.entries.items) |entry| {
            var cumulative: u64 = 0;
            for (duration_buckets_seconds, 0..) |bound, idx| {
                cumulative += entry.buckets[idx];
                try writeLabels(&writer, "zigmund_http_request_duration_seconds_bucket", entry);
                try writer.print(",le=\"{d}\"}} {d}\n", .{ bound, cumulative });
            }
            cumulative += entry.buckets[duration_buckets_seconds.len];
            try writeLabels(&writer, "zigmund_http_request_duration_seconds_bucket", entry);
            try writer.print(",le=\"+Inf\"}} {d}\n", .{cumulative});
            try writeLabels(&writer, "zigmund_http_request_duration_seconds_sum", entry);
            const sum_seconds = @as(f64, @floatFromInt(entry.latency_us_total)) / 1_000_000.0;
            try writer.print("}} {d}\n", .{sum_seconds});
            try writeMetricSample(&writer, "zigmund_http_request_duration_seconds_count", entry, entry.latency_us_count);
        }

        // Legacy counters (kept for dashboards built on earlier releases).
        try writer.writeAll("# HELP zigmund_http_request_latency_us_total Total accumulated request latency in microseconds.\n");
        try writer.writeAll("# TYPE zigmund_http_request_latency_us_total counter\n");
        for (self.entries.items) |entry| {
            try writeMetricSample(&writer, "zigmund_http_request_latency_us_total", entry, entry.latency_us_total);
        }

        try writer.writeAll("# HELP zigmund_http_request_latency_us_count Total number of request latency samples.\n");
        try writer.writeAll("# TYPE zigmund_http_request_latency_us_count counter\n");
        for (self.entries.items) |entry| {
            try writeMetricSample(&writer, "zigmund_http_request_latency_us_count", entry, entry.latency_us_count);
        }

        return out.toOwnedSlice(allocator);
    }
};

fn writeLabels(writer: anytype, name: []const u8, entry: Registry.Entry) !void {
    try writer.print("{s}{{method=\"{s}\",path=\"", .{ name, @tagName(entry.method) });
    try writeEscapedLabelValue(writer, entry.path);
    try writer.print("\",status=\"{d}\"", .{@intFromEnum(entry.status)});
}

fn writeMetricSample(writer: anytype, name: []const u8, entry: Registry.Entry, value: anytype) !void {
    try writer.print("{s}{{method=\"{s}\",path=\"", .{
        name,
        @tagName(entry.method),
    });
    try writeEscapedLabelValue(writer, entry.path);
    try writer.print("\",status=\"{d}\"}} {d}\n", .{
        @intFromEnum(entry.status),
        value,
    });
}

fn writeEscapedLabelValue(writer: anytype, value: []const u8) !void {
    for (value) |ch| {
        switch (ch) {
            '\\' => try writer.writeAll("\\\\"),
            '"' => try writer.writeAll("\\\""),
            '\n' => try writer.writeAll("\\n"),
            else => try writer.writeByte(ch),
        }
    }
}

test "metrics registry observes and renders prometheus text format" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();

    try registry.observe(.GET, "/ping", .ok, 120);
    try registry.observe(.GET, "/ping", .ok, 80);
    try registry.observe(.POST, "/items", .created, 200);

    const metrics_text = try registry.renderPrometheus(std.testing.allocator);
    defer std.testing.allocator.free(metrics_text);

    try std.testing.expect(std.mem.indexOf(
        u8,
        metrics_text,
        "zigmund_http_requests_total{method=\"GET\",path=\"/ping\",status=\"200\"} 2",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        metrics_text,
        "zigmund_http_request_latency_us_total{method=\"GET\",path=\"/ping\",status=\"200\"} 200",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        metrics_text,
        "zigmund_http_request_latency_us_count{method=\"POST\",path=\"/items\",status=\"201\"} 1",
    ) != null);
}

test "metrics registry renders histogram buckets and caps cardinality" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    registry.max_series = 2;

    try registry.observe(.GET, "/a", .ok, 3_000); // 3ms -> le=0.005
    try registry.observe(.GET, "/a", .ok, 700_000); // 0.7s -> le=1
    try registry.observe(.GET, "/b", .ok, 10);
    try registry.observe(.GET, "/c", .ok, 10); // over the cap -> <overflow>

    const text = try registry.renderPrometheus(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "zigmund_http_request_duration_seconds_bucket{method=\"GET\",path=\"/a\",status=\"200\",le=\"0.005\"} 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zigmund_http_request_duration_seconds_bucket{method=\"GET\",path=\"/a\",status=\"200\",le=\"1\"} 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zigmund_http_request_duration_seconds_bucket{method=\"GET\",path=\"/a\",status=\"200\",le=\"+Inf\"} 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "path=\"<overflow>\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "path=\"/c\"") == null);
}
