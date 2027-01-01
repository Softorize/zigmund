//! Outbound HTTP client for service-to-service calls.
//!
//! Wraps `std.http.Client` (connection pooling, TLS) with:
//! * a per-request deadline (the call is canceled and `error.Timeout` returned);
//! * retries with exponential backoff for idempotent methods on connection
//!   errors and 502/503/504;
//! * W3C trace-context and request-id propagation from the inbound request;
//! * an optional base URL.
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
};

pub const SendOptions = struct {
    body: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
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
        const code = @intFromEnum(self.status);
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
        const url = if (self.options.base_url != null and std.mem.startsWith(u8, path_or_url, "/"))
            try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ std.mem.trimEnd(u8, self.options.base_url.?, "/"), path_or_url })
        else
            try self.allocator.dupe(u8, path_or_url);
        defer self.allocator.free(url);

        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(self.allocator);
        try headers.appendSlice(self.allocator, opts.headers);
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
                error.Timeout, error.OutOfMemory => false,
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
        var future = io.concurrent(Attempt.run, .{&task}) catch return self.fetchOnce(method, url, headers, opts);
        task.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake } }) catch {
            future.cancel(io);
            if (task.result) |r| {
                var discarded = r;
                discarded.deinit();
            } else |_| {}
            return error.Timeout;
        };
        future.await(io);
        return task.result;
    }

    fn fetchOnce(self: *HttpClient, method: std.http.Method, url: []const u8, headers: []const std.http.Header, opts: SendOptions) anyerror!ClientResponse {
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body.deinit();
        const result = try self.inner.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = opts.body,
            .response_writer = &body.writer,
            .headers = .{
                .user_agent = .{ .override = self.options.user_agent },
                .content_type = if (opts.content_type) |ct| .{ .override = ct } else .default,
            },
            .extra_headers = headers,
        });
        if (body.written().len > self.options.max_response_bytes) return error.ResponseTooLarge;
        return .{
            .allocator = self.allocator,
            .status = result.status,
            .body = try body.toOwnedSlice(),
            .attempts = 1,
        };
    }
};
