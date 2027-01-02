//! Outbound HTTP client for service-to-service calls.
//!
//! Wraps `std.http.Client` (connection pooling, TLS) with:
//! * a per-request deadline (the call is canceled and `error.Timeout` returned);
//! * retries with exponential backoff for idempotent methods on connection
//!   errors and 502/503/504;
//! * W3C trace-context and request-id propagation from the inbound request;
//! * an optional base URL;
//! * an optional circuit breaker (fail fast after consecutive failures, then a
//!   single half-open probe) and bulkhead (cap on concurrent calls).
//!
//! ```zig
//! var client = zigmund.HttpClient.init(allocator, .{ .base_url = "http://inventory:8080" });
//! defer client.deinit();
//! var res = try client.send(req, .GET, "/stock/42", .{});
//! defer res.deinit();
//! const stock = try res.json(Stock, arena);
//! ```
const std = @import("std");
const zio = @import("../runtime/io.zig");
const Request = @import("../http/request.zig").Request;

pub const ClientOptions = struct {
    base_url: ?[]const u8 = null,
    timeout_ms: u64 = 10_000,
    /// Extra attempts for idempotent requests (GET/HEAD/PUT/DELETE/OPTIONS).
    max_retries: u8 = 2,
    retry_backoff_ms: u64 = 100,
    /// Largest response body accepted.
    max_response_bytes: usize = 16 * 1024 * 1024,
    user_agent: []const u8 = "zigmund-http-client",
    /// Stop calling a failing upstream for a while (returns `error.CircuitOpen`).
    circuit_breaker: ?CircuitBreakerOptions = null,
    /// Reject calls beyond this many in flight (returns `error.BulkheadFull`).
    max_concurrent: ?u32 = null,
};

pub const CircuitBreakerOptions = struct {
    /// Consecutive failed calls (after retries) that open the circuit.
    failure_threshold: u32 = 5,
    /// How long the circuit stays open before a probe is allowed.
    open_ms: u64 = 30_000,
    /// 5xx statuses that count as failures (connection errors and timeouts always do).
    failure_statuses: []const std.http.Status = &.{ .internal_server_error, .bad_gateway, .service_unavailable, .gateway_timeout },
};

pub const BreakerState = enum { closed, open, half_open };

const Breaker = struct {
    mutex: zio.Mutex = .{},
    state: BreakerState = .closed,
    failures: u32 = 0,
    opened_at_ms: i64 = 0,
    probe_in_flight: bool = false,

    /// Returns false when the call must be rejected.
    fn admit(b: *Breaker, opts: CircuitBreakerOptions) bool {
        b.mutex.lock();
        defer b.mutex.unlock();
        switch (b.state) {
            .closed => return true,
            .open => {
                if (zio.milliTimestamp() - b.opened_at_ms < @as(i64, @intCast(opts.open_ms))) return false;
                b.state = .half_open;
                b.probe_in_flight = true;
                return true;
            },
            .half_open => {
                if (b.probe_in_flight) return false;
                b.probe_in_flight = true;
                return true;
            },
        }
    }

    fn record(b: *Breaker, opts: CircuitBreakerOptions, ok: bool) void {
        b.mutex.lock();
        defer b.mutex.unlock();
        if (ok) {
            b.state = .closed;
            b.failures = 0;
            b.probe_in_flight = false;
            return;
        }
        b.failures +|= 1;
        if (b.state == .half_open or b.failures >= opts.failure_threshold) {
            if (b.state != .open) std.log.warn("http client circuit opened after {d} consecutive failures", .{b.failures});
            b.state = .open;
            b.opened_at_ms = zio.milliTimestamp();
            b.probe_in_flight = false;
        }
    }
};

pub const SendOptions = struct {
    body: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    /// Extra request headers (Authorization, API keys...). When any are set,
    /// redirects are not followed, so credentials never reach another origin;
    /// the 3xx response is returned instead.
    headers: []const std.http.Header = &.{},
    /// Override the client-wide timeout for this call.
    timeout_ms: ?u64 = null,
};

pub const ClientResponse = struct {
    allocator: std.mem.Allocator,
    status: std.http.Status,
    body: []u8,
    attempts: u8,

    pub fn deinit(self: *ClientResponse) void {
        self.allocator.free(self.body);
        self.* = undefined;
    }

    pub fn isSuccess(self: *const ClientResponse) bool {
        const code = @backingInt(self.status);
        return code >= 200 and code < 300;
    }

    /// Parse the body as JSON into `T` (strings allocated in `arena`).
    pub fn json(self: *const ClientResponse, comptime T: type, arena: std.mem.Allocator) !T {
        return std.json.parseFromSliceLeaky(T, arena, self.body, .{ .ignore_unknown_fields = true });
    }
};

pub const HttpClient = struct {
    allocator: std.mem.Allocator,
    options: ClientOptions,
    inner: std.http.Client,
    breaker: Breaker = .{},
    in_flight: std.atomic.Value(u32) = .init(0),

    /// Current circuit-breaker state (always `.closed` when the breaker is disabled).
    pub fn circuitState(self: *HttpClient) BreakerState {
        self.breaker.mutex.lock();
        defer self.breaker.mutex.unlock();
        return self.breaker.state;
    }

    pub fn init(allocator: std.mem.Allocator, options: ClientOptions) HttpClient {
        return .{
            .allocator = allocator,
            .options = options,
            .inner = .{ .allocator = allocator, .io = zio.get() },
        };
    }

    pub fn deinit(self: *HttpClient) void {
        self.inner.deinit();
    }

    /// Send a request. `ctx` (the inbound request, optional) supplies trace
    /// context and request id for propagation.
    pub fn send(
        self: *HttpClient,
        ctx: ?*const Request,
        method: std.http.Method,
        path_or_url: []const u8,
        opts: SendOptions,
    ) !ClientResponse {
        if (self.options.max_concurrent) |cap| {
            if (self.in_flight.fetchAdd(1, .acq_rel) >= cap) {
                _ = self.in_flight.fetchSub(1, .acq_rel);
                return error.BulkheadFull;
            }
        }
        defer if (self.options.max_concurrent != null) {
            _ = self.in_flight.fetchSub(1, .acq_rel);
        };

        const cb = self.options.circuit_breaker orelse return self.sendUnguarded(ctx, method, path_or_url, opts);
        if (!self.breaker.admit(cb)) return error.CircuitOpen;
        const result = self.sendUnguarded(ctx, method, path_or_url, opts);
        const ok = if (result) |r| std.mem.indexOfScalar(std.http.Status, cb.failure_statuses, r.status) == null else |err| switch (err) {
            // Local problems say nothing about the upstream's health.
            error.OutOfMemory, error.Canceled => {
                self.breaker.mutex.lock();
                self.breaker.probe_in_flight = false;
                self.breaker.mutex.unlock();
                return result;
            },
            else => false,
        };
        self.breaker.record(cb, ok);
        return result;
    }

    fn sendUnguarded(
        self: *HttpClient,
        ctx: ?*const Request,
        method: std.http.Method,
        path_or_url: []const u8,
        opts: SendOptions,
    ) !ClientResponse {
        const url = if (self.options.base_url != null and std.mem.startsWith(u8, path_or_url, "/"))
            try self.allocator.print("{s}{s}", .{ std.mem.trimEnd(u8, self.options.base_url.?, "/"), path_or_url })
        else
            try self.allocator.dupe(u8, path_or_url);
        defer self.allocator.free(url);

        // Trace-context headers first; caller headers (which may carry
        // credentials) are appended in fetchOnce.
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(self.allocator);
        if (ctx) |inbound| {
            if (inbound.dependency("traceparent_out")) |tp| try headers.append(self.allocator, .{ .name = "traceparent", .value = tp });
            if (inbound.dependency("tracestate")) |ts| try headers.append(self.allocator, .{ .name = "tracestate", .value = ts });
            if (inbound.requestId()) |rid| try headers.append(self.allocator, .{ .name = "x-request-id", .value = rid });
        }

        const idempotent = switch (method) {
            .GET, .HEAD, .PUT, .DELETE, .OPTIONS => true,
            else => false,
        };
        const max_attempts: u8 = if (idempotent) self.options.max_retries + 1 else 1;
        var attempt_no: u8 = 0;
        var backoff = self.options.retry_backoff_ms;
        while (true) {
            attempt_no += 1;
            const result = self.attemptOnce(method, url, headers.items, opts);
            const retryable = if (result) |r| switch (r.status) {
                .bad_gateway, .service_unavailable, .gateway_timeout => true,
                else => false,
            } else |err| switch (err) {
                error.Timeout, error.OutOfMemory, error.ResponseTooLarge, error.Canceled => false,
                else => true,
            };
            if (!retryable or attempt_no >= max_attempts) {
                var response = try result;
                response.attempts = attempt_no;
                return response;
            }
            if (result) |r| {
                var discarded = r;
                discarded.deinit();
            } else |_| {}
            zio.sleep(backoff * std.time.ns_per_ms);
            backoff *= 2;
        }
    }

    const Attempt = struct {
        client: *HttpClient,
        method: std.http.Method,
        url: []const u8,
        headers: []const std.http.Header,
        opts: SendOptions,
        result: anyerror!ClientResponse = error.Timeout,
        done: std.Io.Event = .unset,

        fn run(a: *Attempt) void {
            a.result = a.client.fetchOnce(a.method, a.url, a.headers, a.opts);
            a.done.set(zio.get());
        }
    };

    fn attemptOnce(self: *HttpClient, method: std.http.Method, url: []const u8, headers: []const std.http.Header, opts: SendOptions) anyerror!ClientResponse {
        const io = zio.get();
        const timeout_ms = opts.timeout_ms orelse self.options.timeout_ms;
        var task: Attempt = .{ .client = self, .method = method, .url = url, .headers = headers, .opts = opts };
        var future = io.concurrent(Attempt.run, .{&task}) catch {
            std.log.warn("http client timeout not enforced: no concurrency available", .{});
            return self.fetchOnce(method, url, headers, opts);
        };
        zio.waitEvent(&task.done, timeout_ms) catch |err| {
            future.cancel(io);
            if (task.result) |r| {
                // Finished while cancelation was being delivered: keep it.
                if (err == error.Timeout) return r;
                var discarded = r;
                discarded.deinit();
            } else |_| {}
            if (err == error.Canceled) {
                io.recancel();
                return error.Canceled;
            }
            return error.Timeout;
        };
        future.await(io);
        return task.result;
    }

    fn fetchOnce(self: *HttpClient, method: std.http.Method, url: []const u8, headers: []const std.http.Header, opts: SendOptions) anyerror!ClientResponse {
        var body: CappedWriter = .init(self.allocator, self.options.max_response_bytes);
        defer body.deinit();

        // std.http.Client (0.17) never writes `privileged_headers` to the wire,
        // so caller headers go out as regular headers. To keep credentials from
        // following a redirect to another origin, redirects are then not
        // followed: the 3xx response is returned to the caller.
        var all_headers: std.ArrayList(std.http.Header) = .empty;
        defer all_headers.deinit(self.allocator);
        try all_headers.appendSlice(self.allocator, headers);
        try all_headers.appendSlice(self.allocator, opts.headers);
        const result = self.inner.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = opts.body,
            .response_writer = &body.writer,
            .headers = .{
                .user_agent = .{ .override = self.options.user_agent },
                .content_type = if (opts.content_type) |ct| .{ .override = ct } else .default,
            },
            .extra_headers = all_headers.items,
            .redirect_behavior = if (opts.headers.len != 0) .unhandled else null,
        }) catch |err| {
            if (body.overflowed) return error.ResponseTooLarge;
            return err;
        };
        if (body.overflowed) return error.ResponseTooLarge;
        return .{
            .allocator = self.allocator,
            .status = result.status,
            .body = try body.list.toOwnedSlice(self.allocator),
            .attempts = 1,
        };
    }
};

/// Response sink that fails as soon as the body exceeds `limit` bytes, so a
/// hostile upstream cannot make us buffer an unbounded body.
const CappedWriter = struct {
    allocator: std.mem.Allocator,
    limit: usize,
    list: std.ArrayList(u8) = .empty,
    overflowed: bool = false,
    writer: std.Io.Writer,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn init(allocator: std.mem.Allocator, limit: usize) CappedWriter {
        return .{ .allocator = allocator, .limit = limit, .writer = .{ .vtable = &vtable, .buffer = &.{} } };
    }

    fn deinit(self: *CappedWriter) void {
        self.list.deinit(self.allocator);
    }

    fn append(self: *CappedWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.list.items.len + bytes.len > self.limit) {
            self.overflowed = true;
            return error.WriteFailed;
        }
        self.list.appendSlice(self.allocator, bytes) catch return error.WriteFailed;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CappedWriter = @alignCast(@fieldParentPtr("writer", w));
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |chunk| {
            try self.append(chunk);
            written += chunk.len;
        }
        const pattern = data[data.len - 1];
        var i: usize = 0;
        while (i < splat) : (i += 1) {
            try self.append(pattern);
            written += pattern.len;
        }
        return written;
    }
};
