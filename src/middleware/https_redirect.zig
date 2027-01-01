const std = @import("std");
const App = @import("../core/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

pub const HttpsRedirectConfig = struct {
    /// HTTP status code for the redirect (default 307 Temporary Redirect).
    redirect_status: std.http.Status = .temporary_redirect,
    /// Port to redirect to (null = omit port, use default 443).
    https_port: ?u16 = null,
    /// Canonical host to redirect to. When null, the request Host is used,
    /// but only if it is a syntactically valid host name and (when set)
    /// listed in `allowed_hosts`. Prevents Host-header open redirects.
    redirect_host: ?[]const u8 = null,
    allowed_hosts: []const []const u8 = &.{},
};

fn isValidHostName(host: []const u8) bool {
    if (host.len == 0 or host.len > 253) return false;
    for (host) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '[', ']', ':' => {},
        else => return false,
    };
    return true;
}

const HttpsRedirectState = struct {
    config: HttpsRedirectConfig,

    fn init(allocator: std.mem.Allocator, config: HttpsRedirectConfig) !*HttpsRedirectState {
        const state = try allocator.create(HttpsRedirectState);
        state.* = .{ .config = config };
        return state;
    }

    fn deinit(self: *HttpsRedirectState, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }
};

fn requestHookWithContext(req: *Request, allocator: std.mem.Allocator, context: ?*anyopaque) !void {
    const state = contextToState(context) orelse return;

    // Already HTTPS? Only trust the scheme resolved from *trusted* proxy
    // headers (see ServerConfig.trusted_proxy_headers), never the raw header.
    if (req.tls_connection) return; // TLS terminated by this server
    if (req.dependency("zigmund.proxy.proto")) |proto| {
        if (std.ascii.eqlIgnoreCase(proto, "https")) return;
    }

    const host = if (state.config.redirect_host) |canonical| canonical else blk: {
        const host_raw = req.header("host") orelse return;
        // Strip any existing port from the host (handles IPv6 bracket notation).
        const stripped = stripPort(host_raw);
        if (!isValidHostName(stripped)) return rejectInvalidHost(req);
        if (state.config.allowed_hosts.len != 0) {
            for (state.config.allowed_hosts) |allowed| {
                if (std.ascii.eqlIgnoreCase(allowed, stripped)) break :blk stripped;
            }
            return rejectInvalidHost(req);
        }
        break :blk stripped;
    };

    // Build the URL into a stack buffer to avoid allocation.
    var buf: [4096]u8 = undefined;
    const url = if (state.config.https_port) |port| blk: {
        break :blk std.fmt.bufPrint(&buf, "https://{s}:{d}{s}", .{ host, port, req.target }) catch return;
    } else blk: {
        break :blk std.fmt.bufPrint(&buf, "https://{s}{s}", .{ host, req.target }) catch return;
    };

    // Redirect before the handler runs: a plaintext request must never be
    // processed when HTTPS is enforced.
    var response = Response.text("").withStatus(state.config.redirect_status);
    try response.setHeader(allocator, "location", url);
    req.respondEarly(response);
}

fn responseHookWithContext(
    req: *Request,
    response: *Response,
    allocator: std.mem.Allocator,
    context: ?*anyopaque,
) !void {
    _ = req;
    _ = response;
    _ = allocator;
    _ = context;
}

fn rejectInvalidHost(req: *Request) void {
    var response = Response.text("Invalid host header").withStatus(.bad_request);
    response.content_type = "text/plain";
    req.respondEarly(response);
}

fn deinitContext(context: ?*anyopaque, allocator: std.mem.Allocator) void {
    const state = contextToState(context) orelse return;
    state.deinit(allocator);
}

fn contextToState(context: ?*anyopaque) ?*HttpsRedirectState {
    const ptr = context orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn stripPort(host: []const u8) []const u8 {
    if (host.len > 0 and host[0] == '[') {
        if (std.mem.indexOfScalar(u8, host, ']')) |close| {
            return host[0 .. close + 1];
        }
        return host;
    }
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        const after = host[colon + 1 ..];
        if (after.len > 0) {
            for (after) |c| {
                if (c < '0' or c > '9') return host;
            }
            return host[0..colon];
        }
    }
    return host;
}

/// Create a Middleware struct ready to register with the app.
/// Behind a TLS-terminating proxy, enable `ServerConfig.trusted_proxy_headers`
/// (ideally with `trusted_proxy_cidrs`) so `X-Forwarded-Proto: https` is
/// honoured; otherwise every request is redirected.
pub fn middleware(allocator: std.mem.Allocator, config: HttpsRedirectConfig) App.Middleware {
    const state = HttpsRedirectState.init(allocator, config) catch @panic("failed to initialize https_redirect middleware");
    return .{
        .name = "https_redirect",
        .context = @ptrCast(state),
        .request_hook_with_context = &requestHookWithContext,
        .response_hook_with_context = &responseHookWithContext,
        .deinit_hook = &deinitContext,
    };
}
