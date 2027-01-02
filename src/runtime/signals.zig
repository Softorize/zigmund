//! SIGINT / SIGTERM handling for graceful shutdown.
//!
//! `App.serve` installs these handlers (unless
//! `ServerConfig.install_signal_handlers = false`). The first signal flips the
//! app's shutdown flag: the server stops accepting, `/health/ready` starts
//! failing, in-flight requests finish within `shutdown_grace_period_ms`, and
//! shutdown hooks run. A second signal exits immediately.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const max_targets = 8;
var targets: [max_targets]std.atomic.Value(?*std.atomic.Value(bool)) = @splat(.init(null));
var signal_count: std.atomic.Value(u32) = .init(0);
var installed: std.atomic.Value(bool) = .init(false);

pub const supported = posix.Sigaction != void and builtin.target.os.tag != .windows;

fn handler(_: posix.SIG) callconv(.c) void {
    const previous = signal_count.fetchAdd(1, .acq_rel);
    if (previous >= 1) std.process.exit(130);
    for (&targets) |*slot| {
        if (slot.load(.acquire)) |flag| flag.store(true, .release);
    }
}

/// Register `flag` to be set on SIGINT/SIGTERM. Returns false if no slot is free.
pub fn register(flag: *std.atomic.Value(bool)) bool {
    if (!supported) return false;
    installOnce();
    for (&targets) |*slot| {
        if (slot.cmpxchgStrong(null, flag, .acq_rel, .acquire) == null) return true;
    }
    return false;
}

pub fn unregister(flag: *std.atomic.Value(bool)) void {
    if (!supported) return;
    for (&targets) |*slot| {
        _ = slot.cmpxchgStrong(flag, null, .acq_rel, .acquire);
    }
}

/// Number of shutdown signals received so far (for tests/diagnostics).
pub fn receivedCount() u32 {
    return signal_count.load(.acquire);
}

fn installOnce() void {
    if (installed.swap(true, .acq_rel)) return;
    const act: posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.TERM, &act, null);
}

test "register and unregister shutdown flags" {
    if (!supported) return error.SkipZigTest;
    var flag: std.atomic.Value(bool) = .init(false);
    try std.testing.expect(register(&flag));
    unregister(&flag);
    for (&targets) |*slot| try std.testing.expect(slot.load(.acquire) != &flag);
}
