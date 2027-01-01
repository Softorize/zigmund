//! Socket helpers for tests that talk to a real `App.serve` listener.
//! Mirrors the small subset of the pre-0.16 `std.net.Stream` API that
//! integration tests use (`handle`, `read`, `writeAll`, `close`).
const std = @import("std");
const zio = @import("../runtime/io.zig");
const Io = std.Io;

pub const Address = Io.net.IpAddress;

pub const Stream = struct {
    inner: Io.net.Stream,
    handle: std.posix.fd_t,

    pub fn read(self: Stream, buf: []u8) !usize {
        const rc = std.c.read(self.handle, buf.ptr, buf.len);
        if (rc < 0) {
            return switch (std.posix.errno(rc)) {
                .AGAIN => error.WouldBlock,
                .CONNRESET => error.ConnectionResetByPeer,
                else => error.ReadFailed,
            };
        }
        return @intCast(rc);
    }

    pub fn writeAll(self: Stream, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const rc = std.c.write(self.handle, bytes[offset..].ptr, bytes.len - offset);
            if (rc < 0) {
                return switch (std.posix.errno(rc)) {
                    .PIPE => error.BrokenPipe,
                    .CONNRESET => error.ConnectionResetByPeer,
                    else => error.WriteFailed,
                };
            }
            offset += @intCast(rc);
        }
    }

    pub fn close(self: Stream) void {
        self.inner.close(zio.get());
    }
};

/// Parse a numeric IP literal (`127.0.0.1`, `::1`) with a port.
pub fn address(host: []const u8, port: u16) !Address {
    return Address.parse(host, port);
}

/// Reserve an ephemeral port on 127.0.0.1 and release it.
pub fn reservePort() !u16 {
    const io = zio.get();
    const bind_address = try Address.parse("127.0.0.1", 0);
    var listener = try bind_address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

pub fn connect(addr: Address) !Stream {
    const stream = try addr.connect(zio.get(), .{ .mode = .stream });
    return .{ .inner = stream, .handle = stream.socket.handle };
}

/// Connect, retrying while the server under test is still binding.
pub fn connectWithRetry(addr: Address) !Stream {
    var attempt: usize = 0;
    while (attempt < 40) : (attempt += 1) {
        return connect(addr) catch |err| {
            if (attempt + 1 >= 40) return err;
            zio.sleep(25 * std.time.ns_per_ms);
            continue;
        };
    }
    return error.ConnectionFailed;
}

pub fn waitReadable(fd: std.posix.fd_t, timeout_ms: i32) !bool {
    var pfd = [1]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = undefined,
    }};
    const n = try std.posix.poll(&pfd, timeout_ms);
    if (n == 0) return false;
    return (pfd[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP)) != 0;
}
