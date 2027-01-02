//! Minimal Redis client (RESP2 over TCP) and a `KvStore` backed by it, so
//! rate limits and idempotency keys are shared by every replica.
//!
//! ```zig
//! var redis = try zigmund.redis.RedisStore.init(allocator, .{
//!     .host = "redis.internal",
//!     .port = 6379,
//!     .password = cfg.redis_password, // AUTH (Redis 6 ACL user via .username)
//!     .key_prefix = "orders-api:",
//! });
//! defer redis.deinit();
//! try app.addMiddleware(zigmund.rateLimitMw(allocator, .{ .max_requests = 100, .store = redis.store() }));
//! ```
//!
//! Connections are pooled (`pool_size`) and every command has a deadline
//! (`command_timeout_ms`). A connection that errors is discarded and
//! re-dialed on next use. TLS (`rediss://`) is not implemented: run a TLS
//! sidecar (stunnel, Envoy) or use a private network.
const std = @import("std");
const zio = @import("../runtime/io.zig");
const socket_io = @import("../runtime/socket_io.zig");
const kv = @import("kv_store.zig");

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 6379,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    database: u8 = 0,
    /// Prepended to every key (namespacing between services).
    key_prefix: []const u8 = "zigmund:",
    pool_size: usize = 8,
    connect_timeout_ms: u32 = 2_000,
    command_timeout_ms: u32 = 1_000,
};

pub const Reply = union(enum) {
    simple: []const u8,
    err: []const u8,
    integer: i64,
    bulk: ?[]const u8,
    array: ?[]Reply,
};

pub const CommandError = error{ RedisError, ProtocolError, Timeout, ConnectionFailed, OutOfMemory };

const Conn = struct {
    stream: std.Io.net.Stream,
    sock: socket_io.Connection,
    recv_buf: [16 * 1024]u8,
    send_buf: [4 * 1024]u8,

    fn close(self: *Conn) void {
        self.stream.close(zio.get());
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    options: Options,
    mutex: zio.Mutex = .{},
    idle: std.ArrayList(*Conn) = .empty,

    pub fn init(allocator: std.mem.Allocator, options: Options) Client {
        return .{ .allocator = allocator, .options = options };
    }

    pub fn deinit(self: *Client) void {
        for (self.idle.items) |c| {
            c.close();
            self.allocator.destroy(c);
        }
        self.idle.deinit(self.allocator);
    }

    const ConnectTask = struct {
        host: []const u8,
        port: u16,
        result: anyerror!std.Io.net.Stream = error.ConnectionFailed,
        done: std.Io.Event = .unset,

        fn run(t: *ConnectTask) void {
            t.result = connectBlocking(t.host, t.port);
            t.done.set(zio.get());
        }
    };

    fn connectBlocking(host_text: []const u8, port: u16) !std.Io.net.Stream {
        const io = zio.get();
        if (std.Io.net.IpAddress.parse(host_text, port)) |addr| {
            return addr.connect(io, .{ .mode = .stream });
        } else |_| {
            const host = try std.Io.net.HostName.init(host_text);
            return host.connect(io, port, .{ .mode = .stream });
        }
    }

    /// Connect with a deadline. (std's Io.Threaded does not implement connect
    /// timeouts yet, so the connect runs as a task that is canceled on timeout.)
    fn connectWithTimeout(self: *Client) CommandError!std.Io.net.Stream {
        const io = zio.get();
        var task: ConnectTask = .{ .host = self.options.host, .port = self.options.port };
        var future = io.concurrent(ConnectTask.run, .{&task}) catch {
            return connectBlocking(self.options.host, self.options.port) catch error.ConnectionFailed;
        };
        zio.waitEvent(&task.done, self.options.connect_timeout_ms) catch |err| {
            future.cancel(io);
            if (task.result) |stream| {
                if (err == error.Timeout) return stream; // finished while canceling
                stream.close(io);
            } else |_| {}
            if (err == error.Canceled) {
                io.recancel();
                return error.ConnectionFailed;
            }
            return error.Timeout;
        };
        future.await(io);
        return task.result catch error.ConnectionFailed;
    }

    fn dial(self: *Client) CommandError!*Conn {
        const io = zio.get();
        const stream = try self.connectWithTimeout();
        const c = self.allocator.create(Conn) catch {
            stream.close(io);
            return error.OutOfMemory;
        };
        c.stream = stream;
        c.sock = socket_io.Connection.init(stream.socket.handle, &c.recv_buf, &c.send_buf);
        c.sock.write_timeout_ms = @intCast(self.options.command_timeout_ms);
        errdefer {
            c.close();
            self.allocator.destroy(c);
        }

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        if (self.options.password) |pw| {
            const reply = if (self.options.username) |user|
                try self.roundTrip(c, scratch.allocator(), &.{ "AUTH", user, pw })
            else
                try self.roundTrip(c, scratch.allocator(), &.{ "AUTH", pw });
            if (reply == .err) return error.RedisError;
        }
        if (self.options.database != 0) {
            var db_buf: [4]u8 = undefined;
            const db = std.fmt.bufPrint(&db_buf, "{d}", .{self.options.database}) catch unreachable;
            const reply = try self.roundTrip(c, scratch.allocator(), &.{ "SELECT", db });
            if (reply == .err) return error.RedisError;
        }
        return c;
    }

    fn takePooled(self: *Client) ?*Conn {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.idle.pop();
    }

    fn release(self: *Client, c: *Conn, healthy: bool) void {
        if (healthy) {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.idle.items.len < self.options.pool_size) {
                if (self.idle.append(self.allocator, c)) |_| return else |_| {}
            }
        }
        c.close();
        self.allocator.destroy(c);
    }

    /// Send one command and return its reply (strings allocated in `arena`).
    /// A Redis error reply is returned as `.err`, not as a Zig error.
    pub fn command(self: *Client, arena: std.mem.Allocator, args: []const []const u8) CommandError!Reply {
        const replies = try self.pipeline(arena, &.{args});
        return replies[0];
    }

    /// Send several commands in one round trip.
    pub fn pipeline(self: *Client, arena: std.mem.Allocator, commands: []const []const []const u8) CommandError![]Reply {
        // A pooled connection may have been closed by the server, a load
        // balancer or NAT while idle; if it fails, retry once on a fresh dial.
        if (self.takePooled()) |c| {
            if (self.pipelineOn(c, arena, commands)) |replies| return replies else |err| switch (err) {
                error.ConnectionFailed => {},
                else => return err,
            }
        }
        return self.pipelineOn(try self.dial(), arena, commands);
    }

    fn pipelineOn(self: *Client, c: *Conn, arena: std.mem.Allocator, commands: []const []const []const u8) CommandError![]Reply {
        var healthy = false;
        defer self.release(c, healthy);
        const out = try arena.alloc(Reply, commands.len);
        for (commands) |args| try writeCommand(&c.sock.writer, args);
        c.sock.writer.flush() catch return error.ConnectionFailed;
        c.sock.setReadTimeout(@intCast(self.options.command_timeout_ms));
        for (out) |*r| r.* = readReply(&c.sock.reader, arena, 0) catch |err| return mapReadError(c, err);
        healthy = true;
        return out;
    }

    fn roundTrip(self: *Client, c: *Conn, arena: std.mem.Allocator, args: []const []const u8) CommandError!Reply {
        try writeCommand(&c.sock.writer, args);
        c.sock.writer.flush() catch return error.ConnectionFailed;
        c.sock.setReadTimeout(@intCast(self.options.command_timeout_ms));
        return readReply(&c.sock.reader, arena, 0) catch |err| mapReadError(c, err);
    }
};

fn mapReadError(c: *Conn, err: anyerror) CommandError {
    if (c.sock.err) |e| if (e == error.Timeout) return error.Timeout;
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ProtocolError => error.ProtocolError,
        else => error.ConnectionFailed,
    };
}

fn writeCommand(w: *std.Io.Writer, args: []const []const u8) CommandError!void {
    w.print("*{d}\r\n", .{args.len}) catch return error.ConnectionFailed;
    for (args) |a| {
        w.print("${d}\r\n", .{a.len}) catch return error.ConnectionFailed;
        w.writeAll(a) catch return error.ConnectionFailed;
        w.writeAll("\r\n") catch return error.ConnectionFailed;
    }
}

const max_bulk = 64 * 1024 * 1024;

fn readLine(r: *std.Io.Reader) ![]const u8 {
    const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.StreamTooLong => return error.ProtocolError,
        else => |e| return e,
    };
    if (line.len < 2 or line[line.len - 2] != '\r') return error.ProtocolError;
    return line[0 .. line.len - 2];
}

fn readReply(r: *std.Io.Reader, arena: std.mem.Allocator, depth: u8) anyerror!Reply {
    if (depth > 8) return error.ProtocolError;
    const line = try readLine(r);
    if (line.len == 0) return error.ProtocolError;
    const rest = line[1..];
    switch (line[0]) {
        '+' => return .{ .simple = try arena.dupe(u8, rest) },
        '-' => return .{ .err = try arena.dupe(u8, rest) },
        ':' => return .{ .integer = std.fmt.parseInt(i64, rest, 10) catch return error.ProtocolError },
        '$' => {
            const len = std.fmt.parseInt(i64, rest, 10) catch return error.ProtocolError;
            if (len < 0) return .{ .bulk = null };
            if (len > max_bulk) return error.ProtocolError;
            const n: usize = @intCast(len);
            const data = try arena.alloc(u8, n);
            try r.readSliceAll(data);
            const crlf = try r.takeArray(2);
            if (!std.mem.eql(u8, crlf, "\r\n")) return error.ProtocolError;
            return .{ .bulk = data };
        },
        '*' => {
            const len = std.fmt.parseInt(i64, rest, 10) catch return error.ProtocolError;
            if (len < 0) return .{ .array = null };
            if (len > 1024 * 1024) return error.ProtocolError;
            const items = try arena.alloc(Reply, @intCast(len));
            for (items) |*it| it.* = try readReply(r, arena, depth + 1);
            return .{ .array = items };
        },
        else => return error.ProtocolError,
    }
}

/// `KvStore` over Redis. Keys are prefixed with `Options.key_prefix`.
pub const RedisStore = struct {
    client: Client,

    pub fn init(allocator: std.mem.Allocator, options: Options) !RedisStore {
        return .{ .client = Client.init(allocator, options) };
    }

    pub fn deinit(self: *RedisStore) void {
        self.client.deinit();
    }

    pub fn store(self: *RedisStore) kv.KvStore {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Check connectivity (for readiness probes).
    pub fn ping(self: *RedisStore) bool {
        var arena = std.heap.ArenaAllocator.init(self.client.allocator);
        defer arena.deinit();
        const reply = self.client.command(arena.allocator(), &.{"PING"}) catch return false;
        return reply == .simple;
    }

    const vtable: kv.KvStore.VTable = .{
        .incrWindow = incrWindow,
        .get = get,
        .put = put,
        .putIfAbsent = putIfAbsent,
        .delete = delete,
    };

    fn self_(ptr: *anyopaque) *RedisStore {
        return @ptrCast(@alignCast(ptr));
    }

    fn fullKey(self: *RedisStore, arena: std.mem.Allocator, key: []const u8) kv.Error![]const u8 {
        return arena.print("{s}{s}", .{ self.client.options.key_prefix, key }) catch error.OutOfMemory;
    }

    fn run(self: *RedisStore, arena: std.mem.Allocator, commands: []const []const []const u8) kv.Error![]Reply {
        return self.client.pipeline(arena, commands) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => {
                std.log.warn("redis command failed: {s}", .{@errorName(err)});
                return error.StoreUnavailable;
            },
        };
    }

    fn incrWindow(ptr: *anyopaque, key: []const u8, window_seconds: u32) kv.Error!kv.WindowCount {
        const self = self_(ptr);
        var arena = std.heap.ArenaAllocator.init(self.client.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const k = try self.fullKey(a, key);
        var ttl_buf: [12]u8 = undefined;
        const ttl = std.fmt.bufPrint(&ttl_buf, "{d}", .{window_seconds}) catch unreachable;
        // Atomic: INCR, and set the expiry when the key is new or has lost
        // its TTL, so a counter can never outlive its window.
        const replies = try self.run(a, &.{&.{ "EVAL", incr_window_script, "1", k, ttl }});
        const arr = switch (replies[0]) {
            .array => |maybe| maybe orelse return error.StoreUnavailable,
            else => return error.StoreUnavailable,
        };
        if (arr.len != 2 or arr[0] != .integer or arr[1] != .integer) return error.StoreUnavailable;
        const remaining: i64 = if (arr[1].integer >= 0) arr[1].integer else window_seconds;
        return .{ .count = @intCast(@max(arr[0].integer, 0)), .reset_in_seconds = remaining };
    }

    const incr_window_script =
        \\local c = redis.call('INCR', KEYS[1])
        \\local t = redis.call('TTL', KEYS[1])
        \\if c == 1 or t < 0 then redis.call('EXPIRE', KEYS[1], ARGV[1]); t = tonumber(ARGV[1]) end
        \\return {c, t}
    ;

    fn get(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) kv.Error!?[]u8 {
        const self = self_(ptr);
        var arena = std.heap.ArenaAllocator.init(self.client.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const replies = try self.run(a, &.{&.{ "GET", try self.fullKey(a, key) }});
        return switch (replies[0]) {
            .bulk => |b| if (b) |bytes| try allocator.dupe(u8, bytes) else null,
            else => error.StoreUnavailable,
        };
    }

    fn put(ptr: *anyopaque, key: []const u8, value: []const u8, ttl_seconds: u32) kv.Error!void {
        const self = self_(ptr);
        var arena = std.heap.ArenaAllocator.init(self.client.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var ttl_buf: [12]u8 = undefined;
        const ttl = std.fmt.bufPrint(&ttl_buf, "{d}", .{@max(ttl_seconds, 1)}) catch unreachable;
        const replies = try self.run(a, &.{&.{ "SET", try self.fullKey(a, key), value, "EX", ttl }});
        if (replies[0] != .simple) return error.StoreUnavailable;
    }

    fn putIfAbsent(ptr: *anyopaque, key: []const u8, value: []const u8, ttl_seconds: u32) kv.Error!bool {
        const self = self_(ptr);
        var arena = std.heap.ArenaAllocator.init(self.client.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var ttl_buf: [12]u8 = undefined;
        const ttl = std.fmt.bufPrint(&ttl_buf, "{d}", .{@max(ttl_seconds, 1)}) catch unreachable;
        const replies = try self.run(a, &.{&.{ "SET", try self.fullKey(a, key), value, "EX", ttl, "NX" }});
        return switch (replies[0]) {
            .simple => true,
            .bulk => |b| b != null,
            else => error.StoreUnavailable,
        };
    }

    fn delete(ptr: *anyopaque, key: []const u8) kv.Error!void {
        const self = self_(ptr);
        var arena = std.heap.ArenaAllocator.init(self.client.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        _ = try self.run(a, &.{&.{ "DEL", try self.fullKey(a, key) }});
    }
};

test "RESP encoding and decoding" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeCommand(&out.writer, &.{ "SET", "k", "v a" });
    try std.testing.expectEqualStrings("*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$3\r\nv a\r\n", out.written());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r: std.Io.Reader = .fixed("+OK\r\n:42\r\n$-1\r\n$5\r\nhello\r\n*2\r\n$1\r\na\r\n:1\r\n-ERR bad\r\n");
    try std.testing.expectEqualStrings("OK", (try readReply(&r, arena.allocator(), 0)).simple);
    try std.testing.expectEqual(@as(i64, 42), (try readReply(&r, arena.allocator(), 0)).integer);
    try std.testing.expect((try readReply(&r, arena.allocator(), 0)).bulk == null);
    try std.testing.expectEqualStrings("hello", (try readReply(&r, arena.allocator(), 0)).bulk.?);
    const arr = (try readReply(&r, arena.allocator(), 0)).array.?;
    try std.testing.expectEqual(@as(usize, 2), arr.len);
    try std.testing.expectEqualStrings("ERR bad", (try readReply(&r, arena.allocator(), 0)).err);

    var bad: std.Io.Reader = .fixed("?x\r\n");
    try std.testing.expectError(error.ProtocolError, readReply(&bad, arena.allocator(), 0));
}
