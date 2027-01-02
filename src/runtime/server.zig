//! HTTP/1.1 connection runtime built on `std.Io`.
//!
//! Concurrency model: one or more acceptor tasks share a listening socket and
//! spawn each accepted connection as its own concurrent task in an `Io.Group`.
//! A slow or idle keep-alive client therefore only occupies its own task and
//! can never starve other connections (the previous design dedicated one
//! worker thread per connection, so N idle sockets took the server down).
//!
//! Per-connection protections:
//! * header/TLS-handshake receive timeout (`header_timeout_ms`) is armed
//!   *before* any bytes are read, bounding slowloris-style clients;
//! * body/write timeouts while a request is being processed;
//! * idle keep-alive timeout, checked in slices so graceful shutdown closes
//!   idle connections promptly;
//! * rejection of requests carrying both Content-Length and Transfer-Encoding;
//! * `max_connections` admission control with `503 + Retry-After`.
const std = @import("std");
const stats = @import("stats.zig");
const Io = std.Io;
const ServerConfig = @import("config.zig").ServerConfig;
const tls_openssl = @import("tls_openssl.zig");
const zio = @import("io.zig");
const socket_io = @import("socket_io.zig");

pub const PeerAddress = Io.net.IpAddress;

pub const DispatchFn = *const fn (
    ctx: *anyopaque,
    raw_request: *std.http.Server.Request,
    peer_address: PeerAddress,
    socket_fd: std.posix.fd_t,
) anyerror!void;
pub const ShouldStopFn = *const fn (ctx: *anyopaque) bool;

const ServeState = struct {
    should_stop_ctx: ?*anyopaque = null,
    should_stop_fn: ?ShouldStopFn = null,
    active_connections: std.atomic.Value(usize) = .init(0),
    force_stop: std.atomic.Value(bool) = .init(false),
    /// Set once the acceptors stopped: connections without a request in
    /// flight (idle, or still sending headers) are closed immediately.
    draining: std.atomic.Value(bool) = .init(false),
};

const ConnCtx = struct {
    cfg: *const ServerConfig,
    ctx: *anyopaque,
    dispatch: DispatchFn,
    state: *ServeState,
    tls_ctx: ?*const tls_openssl.Context,
};

pub fn serve(
    ctx: *anyopaque,
    cfg: ServerConfig,
    dispatch: DispatchFn,
    should_stop_ctx: ?*anyopaque,
    should_stop_fn: ?ShouldStopFn,
) anyerror!void {
    const io = zio.get();
    stats.markStarted();

    var tls_ctx_storage: ?tls_openssl.Context = null;
    defer {
        if (tls_ctx_storage) |*tls_ctx| tls_ctx.deinit();
    }
    if (cfg.tls) |tls_cfg| {
        tls_ctx_storage = try tls_openssl.Context.init(tls_cfg);
    }
    const tls_ctx: ?*const tls_openssl.Context = if (tls_ctx_storage) |*ctx_ptr| ctx_ptr else null;

    const address = try resolveListenAddress(io, cfg.host, cfg.port);
    var listener = try address.listen(io, .{
        .reuse_address = cfg.reuse_address,
        .kernel_backlog = cfg.kernel_backlog,
    });
    defer listener.deinit(io);

    var state: ServeState = .{
        .should_stop_ctx = should_stop_ctx,
        .should_stop_fn = should_stop_fn,
    };

    const acceptors = cfg.resolvedWorkerCount();
    const scheme: []const u8 = if (cfg.tls != null) "https" else "http";
    std.log.info("zigmund listening on {s}://{s}:{d} ({d} acceptor(s), max_connections={d})", .{
        scheme,
        cfg.host,
        listener.socket.address.getPort(),
        acceptors,
        cfg.max_connections,
    });

    const conn_ctx: ConnCtx = .{
        .cfg = &cfg,
        .ctx = ctx,
        .dispatch = dispatch,
        .state = &state,
        .tls_ctx = tls_ctx,
    };

    var connections: Io.Group = .init;
    var acceptor_group: Io.Group = .init;

    // Extra acceptors share the listening socket; the calling task is acceptor #0.
    var extra: usize = 1;
    while (extra < acceptors) : (extra += 1) {
        acceptor_group.concurrent(io, acceptLoop, .{ &listener, &conn_ctx, &connections }) catch break;
    }
    acceptLoop(&listener, &conn_ctx, &connections);
    acceptor_group.await(io) catch {};
    state.draining.store(true, .release);

    // Graceful drain: wait for in-flight connections up to the grace period,
    // then cancel whatever remains.
    drain(&state, cfg);
    state.force_stop.store(true, .release);
    connections.cancel(io);
}

fn resolveListenAddress(io: Io, host: []const u8, port: u16) !Io.net.IpAddress {
    if (std.mem.eql(u8, host, "localhost")) return Io.net.IpAddress.parse("127.0.0.1", port);
    return Io.net.IpAddress.parse(host, port) catch Io.net.IpAddress.resolve(io, host, port);
}

fn drain(state: *ServeState, cfg: ServerConfig) void {
    if (cfg.shutdown_grace_period_ms == 0) return;
    const started = zio.monotonicNs();
    const grace_ns = cfg.shutdown_grace_period_ms * std.time.ns_per_ms;
    while (state.active_connections.load(.acquire) != 0) {
        if (zio.monotonicNs() - started >= grace_ns) {
            std.log.warn("shutdown grace period elapsed with {d} active connection(s); cancelling", .{
                state.active_connections.load(.acquire),
            });
            return;
        }
        zio.sleep(5 * std.time.ns_per_ms);
    }
}

fn acceptLoop(listener: *Io.net.Server, conn: *const ConnCtx, connections: *Io.Group) void {
    const io = zio.get();
    const cfg = conn.cfg;
    const state = conn.state;
    while (true) {
        if (state.force_stop.load(.acquire) or shutdownRequested(state)) return;

        const ready = pollReadable(listener.socket.handle, cfg.accept_poll_interval_ms) catch |err| {
            std.log.err("accept poll failed: {s}", .{@errorName(err)});
            zio.sleep(10 * std.time.ns_per_ms);
            continue;
        };
        if (!ready) continue;

        const stream = listener.accept(io) catch |err| switch (err) {
            error.WouldBlock, error.ConnectionAborted => continue,
            error.Canceled => return,
            else => {
                std.log.err("accept failed: {s}", .{@errorName(err)});
                // Back off on fd exhaustion instead of spinning.
                zio.sleep(10 * std.time.ns_per_ms);
                continue;
            },
        };

        if (shutdownRequested(state)) {
            _ = stats.connections_rejected_total.fetchAdd(1, .monotonic);
            sendShuttingDownResponse(stream.socket.handle, cfg.overload_retry_after_seconds);
            stream.close(io);
            return;
        }

        if (cfg.max_connections != 0 and state.active_connections.load(.acquire) >= cfg.max_connections) {
            _ = stats.connections_rejected_total.fetchAdd(1, .monotonic);
            sendOverloadedResponse(stream.socket.handle, cfg.overload_retry_after_seconds);
            stream.close(io);
            continue;
        }

        _ = state.active_connections.fetchAdd(1, .acq_rel);
        connections.concurrent(io, connectionTask, .{ stream, conn }) catch {
            _ = state.active_connections.fetchSub(1, .acq_rel);
            sendOverloadedResponse(stream.socket.handle, cfg.overload_retry_after_seconds);
            stream.close(io);
            continue;
        };
    }
}

fn connectionTask(stream: Io.net.Stream, conn: *const ConnCtx) void {
    defer _ = conn.state.active_connections.fetchSub(1, .acq_rel);
    _ = stats.connections_accepted_total.fetchAdd(1, .monotonic);
    _ = stats.connections_active.fetchAdd(1, .monotonic);
    defer _ = stats.connections_active.fetchSub(1, .monotonic);
    handleConnection(stream, conn) catch |err| {
        std.log.debug("connection closed: {s}", .{@errorName(err)});
    };
}

fn handleConnection(stream: Io.net.Stream, conn: *const ConnCtx) !void {
    const io = zio.get();
    const cfg = conn.cfg;
    const peer_address = stream.socket.address;
    const fd = stream.socket.handle;
    defer stream.close(io);

    // Connection buffers come from the C allocator: hot path, always freed below.
    const recv_buf = try std.heap.c_allocator.alloc(u8, cfg.recv_buffer_size);
    defer std.heap.c_allocator.free(recv_buf);
    const send_buf = try std.heap.c_allocator.alloc(u8, cfg.send_buffer_size);
    defer std.heap.c_allocator.free(send_buf);

    if (conn.tls_ctx) |tls_context| {
        // OpenSSL drives the fd directly, so TLS uses kernel socket timeouts.
        // Arm them before the handshake so a silent client cannot pin this task.
        try setSocketRecvTimeout(fd, cfg.header_timeout_ms);
        try setSocketSendTimeout(fd, cfg.write_timeout_ms);
        var tls_conn = try tls_openssl.Connection.init(tls_context, fd, recv_buf, send_buf);
        defer tls_conn.deinit();

        var server = std.http.Server.init(&tls_conn.reader, &tls_conn.writer);
        try serveRequests(&server, fd, conn, peer_address, null);
        return;
    }

    // Plain TCP: deadline-aware reader/writer (total header/body deadlines).
    var sock = socket_io.Connection.init(fd, recv_buf, send_buf);
    sock.write_timeout_ms = cfg.write_timeout_ms;
    var server = std.http.Server.init(&sock.reader, &sock.writer);
    try serveRequests(&server, fd, conn, peer_address, &sock);
}

/// Clears read/write deadlines for a long-lived upgraded connection (WebSocket).
pub fn clearConnectionDeadlines(raw_request: *std.http.Server.Request) void {
    if (socket_io.Connection.fromReader(raw_request.server.reader.in)) |sock| {
        sock.clearDeadlines();
    }
}

fn serveRequests(
    server: *std.http.Server,
    socket_fd: std.posix.fd_t,
    conn: *const ConnCtx,
    peer_address: PeerAddress,
    sock: ?*socket_io.Connection,
) !void {
    const cfg = conn.cfg;
    const state = conn.state;
    var first_request = true;
    while (server.reader.state == .ready) {
        // Keep-alive: wait for the next request unless bytes are already
        // buffered (pipelining). Wait in slices so shutdown is noticed.
        if (server.reader.in.bufferedLen() == 0) {
            const wait_budget = if (first_request) cfg.header_timeout_ms else cfg.idle_timeout_ms;
            if (!try waitReadable(socket_fd, wait_budget, cfg.accept_poll_interval_ms, state, true)) return;
        }

        if (sock) |s| {
            s.setReadTimeout(cfg.header_timeout_ms);
            // No request is in flight until the head is complete.
            s.abort_on = &state.draining;
        } else try setSocketRecvTimeout(socket_fd, cfg.header_timeout_ms);
        var raw_request = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            error.HttpHeadersOversize => {
                sendSimpleResponse(socket_fd, "431 Request Header Fields Too Large", "request header too large", 0);
                return;
            },
            error.HttpHeadersInvalid => {
                sendSimpleResponse(socket_fd, "400 Bad Request", "malformed request", 0);
                return;
            },
            else => return err,
        };
        first_request = false;

        // RFC 9112 §6.3 rule 7: a request without Content-Length or
        // Transfer-Encoding has an empty body. std.http.Server would otherwise
        // read until EOF (and asserts in safe builds), stalling keep-alive.
        if (raw_request.head.method.requestHasBody() and
            raw_request.head.content_length == null and
            raw_request.head.transfer_encoding == .none)
        {
            raw_request.head.content_length = 0;
        }

        if (cfg.max_header_bytes != 0 and requestHeaderBytes(&raw_request) > cfg.max_header_bytes) {
            raw_request.respond("request header too large", .{
                .status = .request_header_fields_too_large,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                },
            }) catch {};
            return;
        }

        if (hasConflictingFraming(&raw_request)) {
            // RFC 9112 §6.1: a request with both Transfer-Encoding and
            // Content-Length is a smuggling vector; reject and close.
            raw_request.respond("ambiguous request framing or duplicate singleton header", .{
                .status = .bad_request,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                },
            }) catch {};
            return;
        }

        if (sock) |s| {
            s.abort_on = null; // the request is in flight: let its body finish
            s.setReadTimeout(cfg.body_timeout_ms);
            s.write_timeout_ms = cfg.write_timeout_ms;
        } else try setSocketRecvTimeout(socket_fd, cfg.body_timeout_ms);

        conn.dispatch(conn.ctx, &raw_request, peer_address, socket_fd) catch |err| {
            // Log the path only: query strings may carry credentials.
            const target = raw_request.head.target;
            const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
            std.log.err("request dispatch failed for {s}: {s}", .{ target[0..path_end], @errorName(err) });
            raw_request.respond("internal server error", .{
                .status = .internal_server_error,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                },
            }) catch {};
            return;
        };

        // During graceful shutdown, close after finishing the active request.
        if (shutdownRequested(state)) return;
    }
}

/// Waits until `fd` is readable. Returns false when the connection should be
/// closed (budget elapsed, or shutdown requested while `close_on_shutdown`).
fn waitReadable(
    fd: std.posix.fd_t,
    budget_ms: i32,
    slice_ms_cfg: i32,
    state: *ServeState,
    close_on_shutdown: bool,
) !bool {
    const slice_ms: i32 = if (slice_ms_cfg > 0) slice_ms_cfg else 250;
    const started = zio.monotonicNs();
    while (true) {
        if (state.force_stop.load(.acquire)) return false;
        if (close_on_shutdown and (state.draining.load(.acquire) or shutdownRequested(state))) return false;
        var wait_ms = slice_ms;
        if (budget_ms >= 0) {
            const elapsed_ms: i64 = @intCast((zio.monotonicNs() - started) / std.time.ns_per_ms);
            const remaining = @as(i64, budget_ms) - elapsed_ms;
            if (remaining <= 0) return false;
            wait_ms = @intCast(@min(remaining, @as(i64, slice_ms)));
        }
        if (try pollReadable(fd, wait_ms)) return true;
    }
}

/// RFC 9112 §6.3 / RFC 9110 §7.2: rejects ambiguous framing and duplicated
/// singleton headers, the classic request-smuggling and cache-poisoning
/// vectors when a proxy and this server disagree on which copy wins.
fn hasConflictingFraming(raw_request: *std.http.Server.Request) bool {
    var has_te = false;
    var content_length: ?[]const u8 = null;
    var host_count: usize = 0;
    var headers = raw_request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) has_te = true;
        if (std.ascii.eqlIgnoreCase(header.name, "host")) host_count += 1;
        if (std.ascii.eqlIgnoreCase(header.name, "content-length")) {
            const value = std.mem.trim(u8, header.value, " \t");
            if (content_length) |previous| {
                if (!std.mem.eql(u8, previous, value)) return true;
            }
            content_length = value;
        }
    }
    if (host_count > 1) return true;
    return has_te and content_length != null;
}

fn pollReadable(fd: std.posix.fd_t, timeout_ms: i32) !bool {
    var pfd = [1]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = undefined,
    }};

    const ready_count = try std.posix.poll(&pfd, timeout_ms);
    if (ready_count == 0) return false;

    const revents = pfd[0].revents;
    if (revents & std.posix.POLL.IN != 0) return true;
    if (revents & std.posix.POLL.HUP != 0) return true;
    if (revents & std.posix.POLL.ERR != 0) return true;
    return false;
}

fn requestHeaderBytes(raw_request: *std.http.Server.Request) usize {
    var total: usize = @tagName(raw_request.head.method).len +
        1 +
        raw_request.head.target.len +
        " HTTP/1.1\r\n".len;

    var headers = raw_request.iterateHeaders();
    while (headers.next()) |header| {
        total += header.name.len + 2 + header.value.len + 2;
    }

    total += 2;
    return total;
}

fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rc = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (rc <= 0) return;
        offset += @intCast(rc);
    }
}

fn sendSimpleResponse(fd: std.posix.fd_t, status_line: []const u8, body: []const u8, retry_after_seconds: u32) void {
    var response_buf: [768]u8 = undefined;
    var retry_after_buf: [48]u8 = undefined;
    const retry_after: []const u8 = if (retry_after_seconds == 0)
        ""
    else
        std.fmt.bufPrint(&retry_after_buf, "retry-after: {d}\r\n", .{retry_after_seconds}) catch "";
    const response = std.fmt.bufPrint(
        &response_buf,
        "HTTP/1.1 {s}\r\n" ++
            "content-type: text/plain; charset=utf-8\r\n" ++
            "content-length: {d}\r\n" ++
            "connection: close\r\n" ++
            "{s}" ++
            "\r\n" ++
            "{s}",
        .{ status_line, body.len, retry_after, body },
    ) catch return;
    writeAllFd(fd, response);
}

fn sendOverloadedResponse(fd: std.posix.fd_t, retry_after_seconds: u32) void {
    sendSimpleResponse(fd, "503 Service Unavailable", "server overloaded", retry_after_seconds);
}

fn sendShuttingDownResponse(fd: std.posix.fd_t, retry_after_seconds: u32) void {
    sendSimpleResponse(fd, "503 Service Unavailable", "server shutting down", retry_after_seconds);
}

fn setSocketTimeout(fd: std.posix.fd_t, comptime opt: u32, timeout_ms: i32) !void {
    // Negative means "no timeout" (0 disables SO_*TIMEO).
    const ms: u64 = if (timeout_ms < 0) 0 else @intCast(timeout_ms);
    const timeout = std.posix.timeval{
        .sec = @intCast(ms / 1000),
        .usec = @intCast((ms % 1000) * 1000),
    };
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, opt, std.mem.asBytes(&timeout));
}

pub fn setSocketRecvTimeout(fd: std.posix.fd_t, timeout_ms: i32) !void {
    return setSocketTimeout(fd, std.posix.SO.RCVTIMEO, timeout_ms);
}

pub fn setSocketSendTimeout(fd: std.posix.fd_t, timeout_ms: i32) !void {
    return setSocketTimeout(fd, std.posix.SO.SNDTIMEO, timeout_ms);
}

fn shutdownRequested(state: *const ServeState) bool {
    const should_stop_fn = state.should_stop_fn orelse return false;
    const stop_ctx = state.should_stop_ctx orelse return false;
    return should_stop_fn(stop_ctx);
}

const TestPair = struct {
    listener: Io.net.Server,
    client: Io.net.Stream,
    accepted: Io.net.Stream,

    fn init() !TestPair {
        const io = std.testing.io;
        const bind_address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try bind_address.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        const client = try listener.socket.address.connect(io, .{ .mode = .stream });
        errdefer client.close(io);
        const accepted = try listener.accept(io);
        return .{ .listener = listener, .client = client, .accepted = accepted };
    }

    fn deinit(self: *TestPair) void {
        const io = std.testing.io;
        self.accepted.close(io);
        self.client.close(io);
        self.listener.deinit(io);
    }

    fn readClient(self: *TestPair, buf: []u8) !usize {
        const rc = std.c.read(self.client.socket.handle, buf.ptr, buf.len);
        if (rc < 0) return error.ReadFailed;
        return @intCast(rc);
    }
};

test "sendOverloadedResponse writes 503 payload" {
    var pair = try TestPair.init();
    defer pair.deinit();

    sendOverloadedResponse(pair.accepted.socket.handle, 1);

    var read_buf: [512]u8 = undefined;
    const n = try pair.readClient(&read_buf);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "503 Service Unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "retry-after: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "server overloaded") != null);
}

test "sendOverloadedResponse omits retry-after when disabled" {
    var pair = try TestPair.init();
    defer pair.deinit();

    sendOverloadedResponse(pair.accepted.socket.handle, 0);

    var read_buf: [512]u8 = undefined;
    const n = try pair.readClient(&read_buf);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "503 Service Unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "retry-after:") == null);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "server overloaded") != null);
}

test "sendShuttingDownResponse writes explicit shutdown payload" {
    var pair = try TestPair.init();
    defer pair.deinit();

    sendShuttingDownResponse(pair.accepted.socket.handle, 2);

    var read_buf: [512]u8 = undefined;
    const n = try pair.readClient(&read_buf);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "503 Service Unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "retry-after: 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, read_buf[0..n], "server shutting down") != null);
}
