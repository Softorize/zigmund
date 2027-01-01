//! Plain-TCP `std.Io.Reader` / `std.Io.Writer` over a connected socket with
//! real deadlines.
//!
//! `std.Io.Threaded` treats `EAGAIN` from a socket read as a programmer error,
//! so `SO_RCVTIMEO` cannot be combined with `std.Io.net.Stream.Reader`. This
//! implementation polls for readiness against an absolute monotonic deadline
//! before every read/write instead, which also gives *total* header/body
//! deadlines (a client trickling one byte per second cannot extend them).
const std = @import("std");
const Io = std.Io;
const zio = @import("io.zig");

pub const Connection = struct {
    fd: std.posix.fd_t,
    reader: Io.Reader,
    writer: Io.Writer,
    /// Absolute monotonic deadline (ns) for reads; null = no deadline.
    read_deadline_ns: ?u64 = null,
    /// Per-write readiness timeout in ms; negative = none.
    write_timeout_ms: i32 = -1,
    /// When set and true, pending reads give up (checked every 100 ms). Used to
    /// drop connections that are still sending their request head on shutdown.
    abort_on: ?*const std.atomic.Value(bool) = null,
    err: ?Error = null,

    pub const Error = error{ Timeout, ConnectionResetByPeer, BrokenPipe, Unexpected };

    const reader_vtable: Io.Reader.VTable = .{
        .stream = streamImpl,
        .readVec = readVec,
    };
    const writer_vtable: Io.Writer.VTable = .{
        .drain = drain,
    };

    pub fn init(fd: std.posix.fd_t, recv_buffer: []u8, send_buffer: []u8) Connection {
        return .{
            .fd = fd,
            .reader = .{
                .vtable = &reader_vtable,
                .buffer = recv_buffer,
                .seek = 0,
                .end = 0,
            },
            .writer = .{
                .vtable = &writer_vtable,
                .buffer = send_buffer,
                .end = 0,
            },
        };
    }

    /// Set a read deadline `timeout_ms` from now; negative clears it.
    pub fn setReadTimeout(self: *Connection, timeout_ms: i32) void {
        if (timeout_ms < 0) {
            self.read_deadline_ns = null;
            return;
        }
        self.read_deadline_ns = zio.monotonicNs() + @as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    }

    pub fn clearDeadlines(self: *Connection) void {
        self.read_deadline_ns = null;
        self.write_timeout_ms = -1;
    }

    /// Recover the connection from a reader created by this module, if any.
    pub fn fromReader(r: *Io.Reader) ?*Connection {
        if (r.vtable != &reader_vtable) return null;
        return @alignCast(@fieldParentPtr("reader", r));
    }

    fn waitFor(self: *Connection, events: i16, timeout_ms: i32) Error!void {
        var pfd = [1]std.posix.pollfd{.{ .fd = self.fd, .events = events, .revents = 0 }};
        while (true) {
            const n = std.posix.poll(&pfd, timeout_ms) catch return error.Unexpected;
            if (n == 0) return error.Timeout;
            return;
        }
    }

    fn remainingReadMs(self: *const Connection) Error!i32 {
        const deadline = self.read_deadline_ns orelse return -1;
        const now = zio.monotonicNs();
        if (now >= deadline) return error.Timeout;
        const remaining_ms = (deadline - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        return @intCast(@min(remaining_ms, @as(u64, std.math.maxInt(i32))));
    }

    fn readSome(self: *Connection, dest: []u8) Error!usize {
        while (true) {
            var timeout_ms = try self.remainingReadMs();
            if (self.abort_on) |flag| {
                if (flag.load(.acquire)) return error.Timeout;
                const slice: i32 = 100;
                if (timeout_ms < 0 or timeout_ms > slice) {
                    self.waitFor(std.posix.POLL.IN, slice) catch |err| switch (err) {
                        error.Timeout => continue,
                        else => return err,
                    };
                    timeout_ms = -1;
                }
            }
            if (timeout_ms >= 0) try self.waitFor(std.posix.POLL.IN, timeout_ms);
            const rc = std.c.read(self.fd, dest.ptr, dest.len);
            if (rc >= 0) return @intCast(rc);
            switch (std.posix.errno(rc)) {
                .INTR, .AGAIN => continue,
                .CONNRESET => return error.ConnectionResetByPeer,
                else => return error.Unexpected,
            }
        }
    }

    fn writeAll(self: *Connection, bytes: []const u8) Error!void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const rc = std.c.write(self.fd, bytes[offset..].ptr, bytes.len - offset);
            if (rc >= 0) {
                offset += @intCast(rc);
                continue;
            }
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                .AGAIN => try self.waitFor(std.posix.POLL.OUT, if (self.write_timeout_ms < 0) -1 else self.write_timeout_ms),
                .PIPE => return error.BrokenPipe,
                .CONNRESET => return error.ConnectionResetByPeer,
                else => return error.Unexpected,
            }
        }
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const self: *Connection = @alignCast(@fieldParentPtr("reader", io_r));
        var iovecs_buffer: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        if (dest_n == 0) return 0;
        const dest = iovecs_buffer[0];
        const n = self.readSome(dest) catch |err| {
            self.err = err;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            io_r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Connection = @alignCast(@fieldParentPtr("writer", io_w));
        const buffered = io_w.buffered();
        var transferred: usize = 0;
        if (buffered.len != 0) {
            self.writeAll(buffered) catch |err| {
                self.err = err;
                return error.WriteFailed;
            };
            transferred += buffered.len;
        }
        for (data[0 .. data.len - 1]) |chunk| {
            if (chunk.len == 0) continue;
            self.writeAll(chunk) catch |err| {
                self.err = err;
                return error.WriteFailed;
            };
            transferred += chunk.len;
        }
        const pattern = data[data.len - 1];
        if (pattern.len != 0) {
            var i: usize = 0;
            while (i < splat) : (i += 1) {
                self.writeAll(pattern) catch |err| {
                    self.err = err;
                    return error.WriteFailed;
                };
                transferred += pattern.len;
            }
        }
        return io_w.consume(transferred);
    }
};

test "socket connection reads with deadline and times out" {
    const io = std.testing.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);

    var rbuf: [64]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var conn = Connection.init(accepted.socket.handle, &rbuf, &wbuf);

    _ = std.c.write(client.socket.handle, "hello", 5);
    conn.setReadTimeout(1000);
    const got = try conn.reader.take(5);
    try std.testing.expectEqualStrings("hello", got);

    conn.setReadTimeout(30);
    try std.testing.expectError(error.ReadFailed, conn.reader.take(1));
    try std.testing.expectEqual(Connection.Error.Timeout, conn.err.?);

    try conn.writer.writeAll("pong");
    try conn.writer.flush();
    var cbuf: [8]u8 = undefined;
    const n = std.c.read(client.socket.handle, &cbuf, cbuf.len);
    try std.testing.expectEqualStrings("pong", cbuf[0..@intCast(n)]);
}
