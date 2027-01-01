//! Socket-level load: many concurrent keep-alive connections against a real
//! listener (the other perf families dispatch in-process).
const std = @import("std");
const zigmund = @import("zigmund");
const tnet = zigmund.testing.net;
const zio = zigmund.runtime.io;

const connections = 64;
const requests_per_connection = 200;

fn pingHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .ok = true });
}

const ServeCtx = struct { app: *zigmund.App, cfg: zigmund.ServerConfig };
fn serveThread(ctx: *ServeCtx) void {
    ctx.app.serve(ctx.cfg) catch |err| std.log.err("serve failed: {s}", .{@errorName(err)});
}

var failures: std.atomic.Value(u32) = .init(0);
var completed: std.atomic.Value(u32) = .init(0);

fn clientWorker(port: u16) void {
    var stream = tnet.connectWithRetry(tnet.address("127.0.0.1", port) catch return) catch {
        _ = failures.fetchAdd(1, .monotonic);
        return;
    };
    defer stream.close();
    var buf: [1024]u8 = undefined;
    var i: usize = 0;
    while (i < requests_per_connection) : (i += 1) {
        stream.writeAll("GET /ping HTTP/1.1\r\nHost: load\r\n\r\n") catch {
            _ = failures.fetchAdd(1, .monotonic);
            return;
        };
        // Responses are small; read until the JSON body terminator.
        var got: usize = 0;
        while (std.mem.indexOf(u8, buf[0..got], "{\"ok\":true}") == null) {
            if (!(tnet.waitReadable(stream.handle, 5_000) catch false)) {
                _ = failures.fetchAdd(1, .monotonic);
                return;
            }
            const n = stream.read(buf[got..]) catch 0;
            if (n == 0) {
                _ = failures.fetchAdd(1, .monotonic);
                return;
            }
            got += n;
        }
        if (std.mem.indexOf(u8, buf[0..got], "200 OK") == null) _ = failures.fetchAdd(1, .monotonic);
        _ = completed.fetchAdd(1, .monotonic);
    }
}

test "socket load: 64 concurrent keep-alive connections" {
    failures.store(0, .monotonic);
    completed.store(0, .monotonic);
    const port = try tnet.reservePort();
    // A production allocator: std.testing.allocator (DebugAllocator) serializes
    // every allocation behind one lock with stack-trace capture, which starves
    // the acceptor under 64 busy connections and measures the test harness
    // instead of the server.
    var app = try zigmund.App.init(std.heap.smp_allocator, .{ .title = "load", .version = "1" });
    defer app.deinit();
    try app.get("/ping", pingHandler, .{});
    var ctx: ServeCtx = .{ .app = &app, .cfg = .{
        .host = "127.0.0.1",
        .port = port,
        .accept_poll_interval_ms = 10,
        .install_signal_handlers = false,
        .shutdown_grace_period_ms = 2_000,
    } };
    const server = try std.Thread.spawn(.{}, serveThread, .{&ctx});
    defer {
        app.requestShutdown();
        server.join();
    }
    var probe = try tnet.connectWithRetry(try tnet.address("127.0.0.1", port));
    probe.close();

    var threads: [connections]std.Thread = undefined;
    const started = zio.monotonicNs();
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, clientWorker, .{port});
    for (threads) |t| t.join();
    const elapsed_s = @as(f64, @floatFromInt(zio.monotonicNs() - started)) / std.time.ns_per_s;
    const total = completed.load(.monotonic);
    const rps = @as(f64, @floatFromInt(total)) / elapsed_s;
    std.debug.print("PERF_SOCKET connections={d} requests={d} throughput_rps={d:.0} failures={d}\n", .{ connections, total, rps, failures.load(.monotonic) });

    try std.testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    try std.testing.expectEqual(@as(u32, connections * requests_per_connection), total);
    // Deliberately loose floor (shared CI runners, Debug builds).
    try std.testing.expect(rps > 500);
}
