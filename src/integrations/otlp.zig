//! OpenTelemetry trace export over OTLP/HTTP (JSON encoding).
//!
//! Every request already gets a W3C server span (trace id, span id, parent).
//! The exporter turns those into OTLP spans and ships them in batches to an
//! OpenTelemetry Collector or any OTLP/HTTP endpoint (Jaeger, Tempo,
//! Honeycomb, Datadog, Grafana Cloud...).
//!
//! ```zig
//! var exporter = try zigmund.otlp.Exporter.init(allocator, .{
//!     .endpoint = "http://otel-collector:4318",
//!     .service_name = "orders-api",
//!     .service_version = "1.4.2",
//! });
//! defer exporter.deinit(); // flushes what is still queued
//! try exporter.install(&app);
//! ```
//!
//! Spans are queued in a bounded buffer and flushed by a background thread
//! every `flush_interval_ms` or when `batch_size` spans are waiting. When the
//! queue is full new spans are dropped (counted in `dropped()`), so a slow or
//! unreachable collector never backs up request handling. Metrics stay on the
//! Prometheus endpoint; the Collector's `prometheus` receiver can scrape it.
const std = @import("std");
const zio = @import("../runtime/io.zig");
const App = @import("../core/app.zig").App;
const http_client = @import("http_client.zig");

pub const Options = struct {
    /// Base URL of the OTLP/HTTP receiver; spans go to `<endpoint>/v1/traces`.
    endpoint: []const u8 = "http://localhost:4318",
    service_name: []const u8 = "zigmund",
    service_version: ?[]const u8 = null,
    /// `deployment.environment.name` resource attribute (e.g. "production").
    environment: ?[]const u8 = null,
    /// Extra headers, e.g. `{ .name = "authorization", .value = "Bearer ..." }`
    /// or a vendor API key header. Sent as privileged headers.
    headers: []const std.http.Header = &.{},
    max_queue: usize = 4096,
    batch_size: usize = 512,
    flush_interval_ms: u64 = 5_000,
    timeout_ms: u64 = 10_000,
    /// Set false to batch without a background thread (call `flush` yourself).
    background: bool = true,
};

const max_name = 160;
const max_target = 256;

const Span = struct {
    trace_id: [32]u8,
    span_id: [16]u8,
    parent_span_id: [16]u8,
    has_parent: bool,
    name_buf: [max_name]u8,
    name_len: u8,
    route_buf: [max_target]u8,
    route_len: u16,
    method: std.http.Method,
    status: u16,
    start_ns: i128,
    end_ns: i128,
    request_id_buf: [64]u8,
    request_id_len: u8,

    fn name(self: *const Span) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    fn route(self: *const Span) []const u8 {
        return self.route_buf[0..self.route_len];
    }
    fn requestId(self: *const Span) []const u8 {
        return self.request_id_buf[0..self.request_id_len];
    }
};

var active: std.atomic.Value(?*Exporter) = .init(null);

pub const Exporter = struct {
    allocator: std.mem.Allocator,
    options: Options,
    url: []u8,
    client: http_client.HttpClient,
    mutex: zio.Mutex = .{},
    cond: zio.Condition = .{},
    queue: std.ArrayList(Span) = .empty,
    dropped_count: std.atomic.Value(u64) = .init(0),
    exported_count: std.atomic.Value(u64) = .init(0),
    failed_batches: std.atomic.Value(u64) = .init(0),
    stopping: bool = false,
    thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, options: Options) !*Exporter {
        const self = try allocator.create(Exporter);
        errdefer allocator.destroy(self);
        const url = try allocator.print("{s}/v1/traces", .{std.mem.trimEnd(u8, options.endpoint, "/")});
        errdefer allocator.free(url);
        self.* = .{
            .allocator = allocator,
            .options = options,
            .url = url,
            .client = http_client.HttpClient.init(allocator, .{ .timeout_ms = options.timeout_ms, .max_retries = 1 }),
        };
        try self.queue.ensureTotalCapacity(allocator, options.max_queue);
        return self;
    }

    /// Route the app's server spans to this exporter and start the flusher.
    /// One exporter per process.
    pub fn install(self: *Exporter, app: *App) !void {
        if (active.cmpxchgStrong(null, self, .acq_rel, .acquire)) |existing| {
            if (existing != self) return error.ExporterAlreadyInstalled;
        }
        app.setTraceSink(traceSink);
        if (self.options.background and self.thread == null) {
            self.thread = try std.Thread.spawn(.{}, flushLoop, .{self});
        }
    }

    /// Stop the flusher, export what is queued, and free everything.
    pub fn deinit(self: *Exporter) void {
        // Detach first so no new spans are recorded into a dying exporter.
        // (Stop serving before deinit: a request already inside the sink may
        // still be running.)
        _ = active.cmpxchgStrong(self, null, .acq_rel, .acquire);
        self.mutex.lock();
        self.stopping = true;
        self.cond.signal();
        self.mutex.unlock();
        if (self.thread) |t| t.join();
        self.flush() catch {};
        self.queue.deinit(self.allocator);
        self.client.deinit();
        self.allocator.free(self.url);
        self.allocator.destroy(self);
    }

    pub fn dropped(self: *Exporter) u64 {
        return self.dropped_count.load(.monotonic);
    }
    pub fn exported(self: *Exporter) u64 {
        return self.exported_count.load(.monotonic);
    }

    /// Queue one span (called from the trace sink on the request path).
    pub fn record(self: *Exporter, event: App.TraceEvent) void {
        if (event.trace_id.len != 32 or event.span_id.len != 16) return;
        var span: Span = undefined;
        @memcpy(&span.trace_id, event.trace_id[0..32]);
        @memcpy(&span.span_id, event.span_id[0..16]);
        span.has_parent = event.parent_span_id.len == 16;
        if (span.has_parent) @memcpy(&span.parent_span_id, event.parent_span_id[0..16]);
        // OTel HTTP semantic conventions: span name is "{method} {route}", or just
        // the method when there is no route (keeps span names low-cardinality).
        const method_name = @tagName(event.method);
        const name_text = if (event.route) |r|
            std.fmt.bufPrint(&span.name_buf, "{s} {s}", .{ method_name, r[0..@min(r.len, max_name - method_name.len - 1)] }) catch method_name
        else
            std.fmt.bufPrint(&span.name_buf, "{s}", .{method_name}) catch method_name;
        span.name_len = @intCast(name_text.len);
        const route_text = event.route orelse "";
        span.route_len = @intCast(@min(route_text.len, max_target));
        @memcpy(span.route_buf[0..span.route_len], route_text[0..span.route_len]);
        span.request_id_len = @intCast(@min(event.request_id.len, span.request_id_buf.len));
        @memcpy(span.request_id_buf[0..span.request_id_len], event.request_id[0..span.request_id_len]);
        span.method = event.method;
        span.status = @backingInt(event.status);
        span.end_ns = if (event.start_unix_ns != 0) event.start_unix_ns + @as(i128, event.latency_us) * 1000 else zio.nanoTimestamp();
        span.start_ns = if (event.start_unix_ns != 0) event.start_unix_ns else span.end_ns - @as(i128, event.latency_us) * 1000;

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.queue.items.len >= self.options.max_queue) {
            _ = self.dropped_count.fetchAdd(1, .monotonic);
            return;
        }
        self.queue.appendAssumeCapacity(span);
        if (self.queue.items.len >= self.options.batch_size) self.cond.signal();
    }

    /// Export everything queued now, in batches.
    pub fn flush(self: *Exporter) !void {
        var batch: std.ArrayList(Span) = .empty;
        defer batch.deinit(self.allocator);
        while (true) {
            batch.clearRetainingCapacity();
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                const n = @min(self.queue.items.len, self.options.batch_size);
                if (n == 0) return;
                try batch.appendSlice(self.allocator, self.queue.items[0..n]);
                std.mem.copyForwards(Span, self.queue.items[0 .. self.queue.items.len - n], self.queue.items[n..]);
                self.queue.shrinkRetainingCapacity(self.queue.items.len - n);
            }
            self.exportBatch(batch.items) catch |err| {
                _ = self.failed_batches.fetchAdd(1, .monotonic);
                _ = self.dropped_count.fetchAdd(batch.items.len, .monotonic);
                std.log.warn("otlp export of {d} spans failed: {s}", .{ batch.items.len, @errorName(err) });
                return err;
            };
            _ = self.exported_count.fetchAdd(batch.items.len, .monotonic);
        }
    }

    fn flushLoop(self: *Exporter) void {
        while (true) {
            self.mutex.lock();
            if (!self.stopping and self.queue.items.len < self.options.batch_size) {
                self.cond.timedWait(&self.mutex, self.options.flush_interval_ms * std.time.ns_per_ms) catch {};
            }
            const stop = self.stopping;
            self.mutex.unlock();
            if (stop) return; // deinit flushes the rest
            self.flush() catch {};
        }
    }

    fn exportBatch(self: *Exporter, spans: []const Span) !void {
        const body = try encodeTraces(self.allocator, self.options, spans);
        defer self.allocator.free(body);
        var res = try self.client.send(null, .POST, self.url, .{
            .body = body,
            .content_type = "application/json",
            .headers = self.options.headers,
        });
        defer res.deinit();
        if (!res.isSuccess()) return error.OtlpRejected;
    }
};

fn traceSink(event: App.TraceEvent, allocator: std.mem.Allocator) !void {
    _ = allocator;
    if (active.load(.acquire)) |exp| exp.record(event);
}

fn writeStringAttr(w: anytype, first: *bool, key: []const u8, value: []const u8) !void {
    if (!first.*) try w.writeAll(",");
    first.* = false;
    try w.print("{{\"key\":{f},\"value\":{{\"stringValue\":{f}}}}}", .{ std.json.fmt(key, .{}), std.json.fmt(value, .{}) });
}

fn writeIntAttr(w: anytype, first: *bool, key: []const u8, value: i64) !void {
    if (!first.*) try w.writeAll(",");
    first.* = false;
    // OTLP/JSON encodes 64-bit integers as strings.
    try w.print("{{\"key\":{f},\"value\":{{\"intValue\":\"{d}\"}}}}", .{ std.json.fmt(key, .{}), value });
}

/// Encode spans as an `ExportTraceServiceRequest` (OTLP/JSON).
pub fn encodeTraces(allocator: std.mem.Allocator, options: Options, spans: []const Span) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll("{\"resourceSpans\":[{\"resource\":{\"attributes\":[");
    var first = true;
    try writeStringAttr(w, &first, "service.name", options.service_name);
    if (options.service_version) |v| try writeStringAttr(w, &first, "service.version", v);
    if (options.environment) |e| try writeStringAttr(w, &first, "deployment.environment.name", e);
    try writeStringAttr(w, &first, "telemetry.sdk.name", "zigmund");
    try writeStringAttr(w, &first, "telemetry.sdk.language", "zig");
    try w.writeAll("]},\"scopeSpans\":[{\"scope\":{\"name\":\"zigmund\"},\"spans\":[");
    for (spans, 0..) |*span, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"traceId\":\"{s}\",\"spanId\":\"{s}\"", .{ &span.trace_id, &span.span_id });
        if (span.has_parent) try w.print(",\"parentSpanId\":\"{s}\"", .{&span.parent_span_id});
        // kind 2 = SPAN_KIND_SERVER; times are nanosecond strings.
        try w.print(",\"name\":{f},\"kind\":2,\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\",\"attributes\":[", .{
            std.json.fmt(span.name(), .{}), span.start_ns, span.end_ns,
        });
        var attr_first = true;
        try writeStringAttr(w, &attr_first, "http.request.method", @tagName(span.method));
        try writeIntAttr(w, &attr_first, "http.response.status_code", span.status);
        if (span.route_len != 0) try writeStringAttr(w, &attr_first, "http.route", span.route());
        if (span.request_id_len != 0) try writeStringAttr(w, &attr_first, "zigmund.request_id", span.requestId());
        // Status: ERROR (2) for 5xx server spans, UNSET otherwise (OTel HTTP conventions).
        if (span.status >= 500) {
            try w.writeAll("],\"status\":{\"code\":2}}");
        } else {
            try w.writeAll("],\"status\":{}}");
        }
    }
    try w.writeAll("]}]}]}");
    return out.toOwnedSlice();
}

test "encodes server spans as OTLP JSON" {
    const exp = try Exporter.init(std.testing.allocator, .{ .background = false, .service_name = "svc", .service_version = "1.2" });
    defer exp.deinit();
    exp.record(.{
        .request_id = "req-1",
        .trace_context = "",
        .tracestate = "",
        .baggage = "",
        .trace_id = "4bf92f3577b34da6a3ce929d0e0e4736",
        .span_id = "00f067aa0ba902b7",
        .parent_span_id = "b7ad6b7169203331",
        .method = .GET,
        .path = "/orders/7",
        .route = "/orders/{id}",
        .status = .internal_server_error,
        .latency_us = 1500,
        .start_unix_ns = 1_700_000_000_000_000_000,
    });
    exp.mutex.lock();
    const body = try encodeTraces(std.testing.allocator, exp.options, exp.queue.items);
    exp.queue.clearRetainingCapacity(); // don't try to export in deinit
    exp.mutex.unlock();
    defer std.testing.allocator.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const span = parsed.value.object.get("resourceSpans").?.array.items[0].object.get("scopeSpans").?.array.items[0].object.get("spans").?.array.items[0];
    try std.testing.expectEqualStrings("GET /orders/{id}", span.object.get("name").?.string);
    try std.testing.expectEqualStrings("b7ad6b7169203331", span.object.get("parentSpanId").?.string);
    try std.testing.expectEqualStrings("1700000000001500000", span.object.get("endTimeUnixNano").?.string);
    try std.testing.expectEqual(@as(i64, 2), span.object.get("status").?.object.get("code").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"service.name\",\"value\":{\"stringValue\":\"svc\"}") != null);
}

test "queue is bounded and drops instead of blocking" {
    const exp = try Exporter.init(std.testing.allocator, .{ .background = false, .max_queue = 2, .batch_size = 10 });
    defer exp.deinit();
    const ev: App.TraceEvent = .{
        .request_id = "",
        .trace_context = "",
        .tracestate = "",
        .baggage = "",
        .trace_id = "4bf92f3577b34da6a3ce929d0e0e4736",
        .span_id = "00f067aa0ba902b7",
        .method = .GET,
        .path = "/",
        .status = .ok,
        .latency_us = 1,
    };
    for (0..5) |_| exp.record(ev);
    try std.testing.expectEqual(@as(u64, 3), exp.dropped());
    exp.mutex.lock();
    exp.queue.clearRetainingCapacity();
    exp.mutex.unlock();
}
