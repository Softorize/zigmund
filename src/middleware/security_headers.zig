//! Security response headers (OWASP Secure Headers Project baseline).
//!
//! ```zig
//! try app.addMiddleware(zigmund.securityHeadersMw(alloc, .{
//!     .content_security_policy = "default-src 'self'",
//! }));
//! ```
//! Headers already set by a handler are left untouched, so individual routes
//! can override any value.
const std = @import("std");
const App = @import("../core/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

pub const HstsOptions = struct {
    max_age_seconds: u32 = 31_536_000,
    include_subdomains: bool = true,
    preload: bool = false,
};

pub const SecurityHeadersConfig = struct {
    /// Strict-Transport-Security. Browsers ignore it over plain HTTP, so it is
    /// safe to send unconditionally; set null to disable.
    hsts: ?HstsOptions = .{},
    /// X-Content-Type-Options: nosniff.
    nosniff: bool = true,
    /// X-Frame-Options. Prefer `frame-ancestors` in CSP for new apps.
    frame_options: ?[]const u8 = "DENY",
    referrer_policy: ?[]const u8 = "strict-origin-when-cross-origin",
    /// Content-Security-Policy. Off by default because the bundled Swagger
    /// UI/ReDoc pages use inline scripts; set it for your own HTML.
    content_security_policy: ?[]const u8 = null,
    /// Send CSP as Content-Security-Policy-Report-Only instead.
    csp_report_only: bool = false,
    permissions_policy: ?[]const u8 = null,
    cross_origin_opener_policy: ?[]const u8 = "same-origin",
    cross_origin_resource_policy: ?[]const u8 = "same-origin",
    /// Cache-Control for responses that don't set one. null = leave alone.
    default_cache_control: ?[]const u8 = null,
};

const State = struct {
    config: SecurityHeadersConfig,
    hsts_value: ?[]u8,
};

fn hasHeader(response: *const Response, name: []const u8) bool {
    for (response.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    }
    return false;
}

fn setDefault(response: *Response, allocator: std.mem.Allocator, name: []const u8, value: ?[]const u8) !void {
    const v = value orelse return;
    if (hasHeader(response, name)) return;
    try response.setHeader(allocator, name, v);
}

fn responseHookWithContext(
    req: *Request,
    response: *Response,
    allocator: std.mem.Allocator,
    context: ?*anyopaque,
) !void {
    _ = req;
    const state: *State = @ptrCast(@alignCast(context orelse return));
    const cfg = state.config;
    try setDefault(response, allocator, "Strict-Transport-Security", state.hsts_value);
    if (cfg.nosniff) try setDefault(response, allocator, "X-Content-Type-Options", "nosniff");
    try setDefault(response, allocator, "X-Frame-Options", cfg.frame_options);
    try setDefault(response, allocator, "Referrer-Policy", cfg.referrer_policy);
    const csp_name = if (cfg.csp_report_only) "Content-Security-Policy-Report-Only" else "Content-Security-Policy";
    try setDefault(response, allocator, csp_name, cfg.content_security_policy);
    try setDefault(response, allocator, "Permissions-Policy", cfg.permissions_policy);
    try setDefault(response, allocator, "Cross-Origin-Opener-Policy", cfg.cross_origin_opener_policy);
    try setDefault(response, allocator, "Cross-Origin-Resource-Policy", cfg.cross_origin_resource_policy);
    try setDefault(response, allocator, "Cache-Control", cfg.default_cache_control);
}

fn deinitContext(context: ?*anyopaque, allocator: std.mem.Allocator) void {
    const state: *State = @ptrCast(@alignCast(context orelse return));
    if (state.hsts_value) |v| allocator.free(v);
    allocator.destroy(state);
}

pub fn middleware(allocator: std.mem.Allocator, config: SecurityHeadersConfig) App.Middleware {
    const state = allocator.create(State) catch @panic("failed to initialize security headers middleware");
    const hsts_value: ?[]u8 = if (config.hsts) |h|
        std.fmt.allocPrint(allocator, "max-age={d}{s}{s}", .{
            h.max_age_seconds,
            if (h.include_subdomains) "; includeSubDomains" else "",
            if (h.preload) "; preload" else "",
        }) catch @panic("failed to initialize security headers middleware")
    else
        null;
    state.* = .{ .config = config, .hsts_value = hsts_value };
    return .{
        .name = "security_headers",
        .context = @ptrCast(state),
        .response_hook_with_context = &responseHookWithContext,
        .deinit_hook = &deinitContext,
    };
}
