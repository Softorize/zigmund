//! Embeddable command-line runner for Zigmund apps.
//!
//! ```zig
//! pub fn main(init: std.process.Init) !void {
//!     var app = try zigmund.App.init(init.gpa, .{ .title = "Orders", .version = "1.0.0" });
//!     defer app.deinit();
//!     try app.get("/orders/{id}", getOrder, .{});
//!     try zigmund.cli.run(init, &app);
//! }
//! ```
//! Commands: `serve` (default), `dev`, `routes [--json]`,
//! `openapi [--out F] [--diff F]`, `cloud`, `sbom`.
const std = @import("std");
const scaffold = @import("scaffold.zig");
const zigmund = @import("../zigmund.zig");
const zio = zigmund.runtime.io;
const builtin = @import("builtin");

/// Run the CLI against `app`, reading arguments from the process.
pub fn run(init: std.process.Init, app: *zigmund.App) !void {
    zio.set(init.io);
    const allocator = init.gpa;

    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();

    _ = args.next();
    const command = args.next() orelse "serve";

    if (std.mem.eql(u8, command, "new")) {
        try runNew(allocator, &args);
        return;
    }

    if (std.mem.eql(u8, command, "dev")) {
        try runDevMode(allocator, &args);
        return;
    }

    if (std.mem.eql(u8, command, "serve")) {
        var owned_serve_flags: ServeFlagsOwned = .{};
        defer owned_serve_flags.deinit(allocator);

        var cfg = zigmund.ServerConfig{};
        try parseServeFlags(allocator, &args, &cfg, &owned_serve_flags);

        try app.serve(cfg);
        return;
    }

    if (std.mem.eql(u8, command, "routes")) {
        const json_output = try parseRoutesFlags(&args);
        if (json_output) {
            try printRoutesJson(allocator, app);
        } else {
            try printRoutes(app);
        }
        return;
    }

    if (std.mem.eql(u8, command, "openapi")) {
        const opts = try parseOpenApiFlags(&args);
        try validateOpenApiCommandOptions(opts);
        if (opts.deterministic) {
            app.cfg.openapi_deterministic = true;
        }
        switch (opts.json_schema_dialect) {
            .none => {},
            .disabled => app.cfg.json_schema_dialect = null,
            .value => |dialect| app.cfg.json_schema_dialect = dialect,
        }

        const doc = try app.openapi();
        if (opts.diff_path) |path| {
            if (opts.diff_semantic) {
                try assertOpenApiSnapshotFileSemantic(allocator, doc, path);
            } else {
                try assertOpenApiSnapshotFile(allocator, doc, path);
            }
        }
        if (opts.out_path) |path| {
            try writeFile(path, doc);
        } else if (opts.diff_path == null) {
            try writeStdout(doc);
            try writeStdout("\n");
        }
        return;
    }

    if (std.mem.eql(u8, command, "cloud")) {
        const opts = try parseCloudFlags(&args);
        try validateCloudCommandOptions(opts);

        const plan = try renderCloudPlan(allocator, app, opts.provider);
        defer allocator.free(plan);

        if (opts.out_path) |path| {
            try writeFile(path, plan);
        } else {
            try writeStdout(plan);
            try writeStdout("\n");
        }

        if (opts.emit_dir) |dir| {
            try emitCloudScaffold(allocator, app, opts.provider, dir);
        }
        if (opts.execute) {
            try executeCloudDeploy(allocator, opts);
        }
        return;
    }

    if (std.mem.eql(u8, command, "sbom")) {
        const out_path = try parseOutputFlags(&args);
        const sbom = try renderSbom(allocator, app);
        defer allocator.free(sbom);

        if (out_path) |path| {
            try writeFile(path, sbom);
        } else {
            try writeStdout(sbom);
            try writeStdout("\n");
        }
        return;
    }

    try usage();
}

/// The built-in demo application used by the `zigmund` binary.
pub fn demoApp(allocator: std.mem.Allocator) !zigmund.App {
    var app = try zigmund.App.init(allocator, .{
        .title = "Zigmund",
        .version = "0.1.0",
        .servers = &.{"http://127.0.0.1:8000"},
    });

    try app.get("/health", healthHandler, .{
        .summary = "Liveness endpoint",
        .tags = &.{"health"},
    });

    try app.get("/items/{item_id}", getItemHandler, .{
        .summary = "Read one item",
        .tags = &.{"items"},
    });

    try app.websocket("/ws", wsEchoHandler, .{
        .summary = "WebSocket echo endpoint",
    });

    return app;
}

fn healthHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{
        .status = "ok",
    });
}

fn getItemHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    const id = req.param("item_id") orelse "unknown";
    return zigmund.Response.json(allocator, .{
        .item_id = id,
    });
}

fn wsEchoHandler(conn: *zigmund.runtime.websocket.Connection, allocator: std.mem.Allocator) !void {
    _ = allocator;
    const msg = conn.receiveSmall() catch return;
    if (msg.opcode == .text) {
        try conn.sendText(msg.data);
    } else {
        try conn.sendBinary(msg.data);
    }
}

const ServeFlagsOwned = struct {
    trusted_proxy_cidrs: std.ArrayListUnmanaged([]const u8) = .empty,

    fn deinit(self: *ServeFlagsOwned, allocator: std.mem.Allocator) void {
        for (self.trusted_proxy_cidrs.items) |cidr| allocator.free(cidr);
        self.trusted_proxy_cidrs.deinit(allocator);
    }
};

fn parseServeFlags(
    allocator: std.mem.Allocator,
    args: anytype,
    cfg: *zigmund.ServerConfig,
    owned: *ServeFlagsOwned,
) !void {
    var tls_cert: ?[]const u8 = null;
    var tls_key: ?[]const u8 = null;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--host")) {
            cfg.host = args.next() orelse return error.MissingHostValue;
            continue;
        }

        if (std.mem.eql(u8, arg, "--port")) {
            const value = args.next() orelse return error.MissingPortValue;
            cfg.port = try std.fmt.parseInt(u16, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--workers")) {
            const value = args.next() orelse return error.MissingWorkersValue;
            cfg.worker_count = try std.fmt.parseInt(usize, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--recv-buffer-bytes")) {
            const value = args.next() orelse return error.MissingRecvBufferBytesValue;
            cfg.recv_buffer_size = try std.fmt.parseInt(usize, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--send-buffer-bytes")) {
            const value = args.next() orelse return error.MissingSendBufferBytesValue;
            cfg.send_buffer_size = try std.fmt.parseInt(usize, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--max-body-bytes")) {
            const value = args.next() orelse return error.MissingMaxBodyBytesValue;
            cfg.max_body_bytes = try std.fmt.parseInt(usize, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--max-header-bytes")) {
            const value = args.next() orelse return error.MissingMaxHeaderBytesValue;
            cfg.max_header_bytes = try std.fmt.parseInt(usize, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--max-query-bytes")) {
            const value = args.next() orelse return error.MissingMaxQueryBytesValue;
            cfg.max_query_bytes = try std.fmt.parseInt(usize, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--max-connections")) {
            const value = args.next() orelse return error.MissingMaxConnectionsValue;
            cfg.max_connections = try std.fmt.parseInt(usize, value, 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "--overload-retry-after-seconds")) {
            const value = args.next() orelse return error.MissingOverloadRetryAfterValue;
            cfg.overload_retry_after_seconds = try std.fmt.parseInt(u32, value, 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-overload-retry-after")) {
            cfg.overload_retry_after_seconds = 0;
            continue;
        }

        if (std.mem.eql(u8, arg, "--idle-timeout-ms")) {
            const value = args.next() orelse return error.MissingIdleTimeoutValue;
            cfg.idle_timeout_ms = try std.fmt.parseInt(i32, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--accept-poll-ms")) {
            const value = args.next() orelse return error.MissingAcceptPollValue;
            cfg.accept_poll_interval_ms = try std.fmt.parseInt(i32, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--header-timeout-ms")) {
            const value = args.next() orelse return error.MissingHeaderTimeoutValue;
            cfg.header_timeout_ms = try std.fmt.parseInt(i32, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--body-timeout-ms")) {
            const value = args.next() orelse return error.MissingBodyTimeoutValue;
            cfg.body_timeout_ms = try std.fmt.parseInt(i32, value, 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "--write-timeout-ms")) {
            const value = args.next() orelse return error.MissingWriteTimeoutValue;
            cfg.write_timeout_ms = try std.fmt.parseInt(i32, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--shutdown-grace-ms")) {
            const value = args.next() orelse return error.MissingShutdownGraceValue;
            cfg.shutdown_grace_period_ms = try std.fmt.parseInt(u64, value, 10);
            continue;
        }

        if (std.mem.eql(u8, arg, "--reuse-address")) {
            cfg.reuse_address = true;
            continue;
        }

        if (std.mem.eql(u8, arg, "--no-reuse-address")) {
            cfg.reuse_address = false;
            continue;
        }

        if (std.mem.eql(u8, arg, "--trusted-proxy-headers")) {
            cfg.trusted_proxy_headers = true;
            continue;
        }

        if (std.mem.eql(u8, arg, "--no-trusted-proxy-headers")) {
            cfg.trusted_proxy_headers = false;
            continue;
        }

        if (std.mem.eql(u8, arg, "--trusted-proxy-forwarded-header")) {
            cfg.trusted_proxy_forwarded_header = true;
            continue;
        }

        if (std.mem.eql(u8, arg, "--no-trusted-proxy-forwarded-header")) {
            cfg.trusted_proxy_forwarded_header = false;
            continue;
        }

        if (std.mem.eql(u8, arg, "--trusted-proxy-x-forwarded-headers")) {
            cfg.trusted_proxy_x_forwarded_headers = true;
            continue;
        }

        if (std.mem.eql(u8, arg, "--no-trusted-proxy-x-forwarded-headers")) {
            cfg.trusted_proxy_x_forwarded_headers = false;
            continue;
        }

        if (std.mem.eql(u8, arg, "--trusted-proxy-cidrs")) {
            const raw_value = args.next() orelse return error.MissingTrustedProxyCidrsValue;
            var tokens = std.mem.splitScalar(u8, raw_value, ',');
            var appended: usize = 0;

            while (tokens.next()) |token_raw| {
                const token = std.mem.trim(u8, token_raw, " \t");
                if (token.len == 0) continue;

                const owned_cidr = try allocator.dupe(u8, token);
                errdefer allocator.free(owned_cidr);
                try owned.trusted_proxy_cidrs.append(allocator, owned_cidr);
                appended += 1;
            }

            if (appended == 0) return error.MissingTrustedProxyCidrsValue;
            cfg.trusted_proxy_cidrs = owned.trusted_proxy_cidrs.items;
            continue;
        }

        if (std.mem.eql(u8, arg, "--tls-cert")) {
            tls_cert = args.next() orelse return error.MissingTlsCertValue;
            continue;
        }

        if (std.mem.eql(u8, arg, "--tls-key")) {
            tls_key = args.next() orelse return error.MissingTlsKeyValue;
            continue;
        }

        std.log.err("unknown flag: {s}", .{arg});
        return error.UnknownFlag;
    }

    if (tls_cert == null and tls_key != null) return error.MissingTlsCertValue;
    if (tls_key == null and tls_cert != null) return error.MissingTlsKeyValue;
    if (tls_cert != null and tls_key != null) {
        cfg.tls = .{
            .cert_pem_path = tls_cert.?,
            .key_pem_path = tls_key.?,
        };
    }
}

fn parseRoutesFlags(args: anytype) !bool {
    var json_output = false;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json_output = true;
            continue;
        }
        std.log.err("unknown flag: {s}", .{arg});
        return error.UnknownFlag;
    }

    return json_output;
}

const OpenApiCommandOptions = struct {
    const JsonSchemaDialectOverride = union(enum) {
        none,
        disabled,
        value: []const u8,
    };

    out_path: ?[]const u8 = null,
    diff_path: ?[]const u8 = null,
    diff_semantic: bool = false,
    deterministic: bool = false,
    json_schema_dialect: JsonSchemaDialectOverride = .none,
};

const CloudProvider = enum {
    generic,
    docker,
    flyio,

    fn asString(self: CloudProvider) []const u8 {
        return switch (self) {
            .generic => "generic",
            .docker => "docker",
            .flyio => "flyio",
        };
    }
};

const CloudCommandOptions = struct {
    out_path: ?[]const u8 = null,
    provider: CloudProvider = .generic,
    emit_dir: ?[]const u8 = null,
    execute: bool = false,
    dry_run: bool = false,
    image_tag: []const u8 = "zigmund/app:latest",
};

fn parseOpenApiFlags(args: anytype) !OpenApiCommandOptions {
    var opts: OpenApiCommandOptions = .{};

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "--output")) {
            opts.out_path = args.next() orelse return error.MissingOutputPath;
            continue;
        }
        if (std.mem.eql(u8, arg, "--diff")) {
            opts.diff_path = args.next() orelse return error.MissingDiffPath;
            continue;
        }
        if (std.mem.eql(u8, arg, "--diff-semantic")) {
            opts.diff_semantic = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--deterministic")) {
            opts.deterministic = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json-schema-dialect")) {
            const value = args.next() orelse return error.MissingJsonSchemaDialectValue;
            opts.json_schema_dialect = .{ .value = value };
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-json-schema-dialect")) {
            opts.json_schema_dialect = .disabled;
            continue;
        }
        std.log.err("unknown flag: {s}", .{arg});
        return error.UnknownFlag;
    }

    return opts;
}

fn validateOpenApiCommandOptions(opts: OpenApiCommandOptions) !void {
    if (opts.diff_semantic and opts.diff_path == null) {
        return error.DiffSemanticRequiresDiffPath;
    }
}

fn parseOutputFlags(args: anytype) !?[]const u8 {
    var out_path: ?[]const u8 = null;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "--output")) {
            out_path = args.next() orelse return error.MissingOutputPath;
            continue;
        }
        std.log.err("unknown flag: {s}", .{arg});
        return error.UnknownFlag;
    }

    return out_path;
}

fn parseCloudFlags(args: anytype) !CloudCommandOptions {
    var opts: CloudCommandOptions = .{};

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "--output")) {
            opts.out_path = args.next() orelse return error.MissingOutputPath;
            continue;
        }
        if (std.mem.eql(u8, arg, "--provider")) {
            const value = args.next() orelse return error.MissingProviderValue;
            opts.provider = parseCloudProvider(value) orelse return error.InvalidCloudProvider;
            continue;
        }
        if (std.mem.eql(u8, arg, "--emit-dir")) {
            opts.emit_dir = args.next() orelse return error.MissingEmitDirValue;
            continue;
        }
        if (std.mem.eql(u8, arg, "--execute")) {
            opts.execute = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--dry-run")) {
            opts.dry_run = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--image") or std.mem.eql(u8, arg, "--image-tag")) {
            opts.image_tag = args.next() orelse return error.MissingImageTagValue;
            continue;
        }
        std.log.err("unknown flag: {s}", .{arg});
        return error.UnknownFlag;
    }

    return opts;
}

fn validateCloudCommandOptions(opts: CloudCommandOptions) !void {
    if (opts.dry_run and !opts.execute) return error.DryRunRequiresExecute;
}

fn parseCloudProvider(value: []const u8) ?CloudProvider {
    if (std.mem.eql(u8, value, "generic")) return .generic;
    if (std.mem.eql(u8, value, "docker")) return .docker;
    if (std.mem.eql(u8, value, "flyio")) return .flyio;
    return null;
}

fn printRoutes(app: *zigmund.App) !void {
    for (app.router.httpRoutes()) |route| {
        try writeStdout(route.method.asString());
        try writeStdout(" ");
        try writeStdout(route.path);
        try writeStdout("\n");
    }

    for (app.router.websocketRoutes()) |route| {
        try writeStdout("websocket ");
        try writeStdout(route.path);
        try writeStdout("\n");
    }
}

fn printRoutesJson(allocator: std.mem.Allocator, app: *zigmund.App) !void {
    const payload = try renderRoutesJson(allocator, app);
    defer allocator.free(payload);

    try writeStdout(payload);
    try writeStdout("\n");
}

fn renderRoutesJson(allocator: std.mem.Allocator, app: *zigmund.App) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    const writer = &out.writer;
    try writer.writeAll("[");

    var wrote: usize = 0;

    for (app.router.httpRoutes()) |route| {
        if (wrote != 0) try writer.writeAll(",");
        wrote += 1;

        var max_query_buf: [32]u8 = undefined;
        var max_body_buf: [32]u8 = undefined;
        var max_header_buf: [32]u8 = undefined;
        const strict_validation = jsonOptionalBool(route.options.strict_validation);
        const max_header = jsonOptionalUsize(max_header_buf[0..], route.options.max_header_bytes);
        const max_query = jsonOptionalUsize(max_query_buf[0..], route.options.max_query_bytes);
        const max_body = jsonOptionalUsize(max_body_buf[0..], route.options.max_body_bytes);

        try writer.print(
            "{{\"kind\":\"http\",\"method\":{f},\"path\":{f},\"include_in_schema\":{},\"operation_id\":{f},\"name\":{f},\"dependencies\":{d},\"injected_dependencies\":{d},\"dependencies_detail\":",
            .{
                std.json.fmt(route.method.asString(), .{}),
                std.json.fmt(route.path, .{}),
                route.options.include_in_schema,
                std.json.fmt(route.options.operation_id orelse "", .{}),
                std.json.fmt(route.options.name orelse "", .{}),
                route.options.dependencies.len,
                route.options.injected_dependencies.len,
            },
        );
        try writeDependencySpecsJson(writer, route.options.dependencies);
        try writer.writeAll(",\"injected_dependencies_detail\":");
        try writeDependencySpecsJson(writer, route.options.injected_dependencies);
        try writer.print(
            ",\"strict_validation\":{s},\"max_header_bytes\":{s},\"max_query_bytes\":{s},\"max_body_bytes\":{s}}}",
            .{
                strict_validation,
                max_header,
                max_query,
                max_body,
            },
        );
    }

    for (app.router.websocketRoutes()) |route| {
        if (wrote != 0) try writer.writeAll(",");
        wrote += 1;

        var idle_timeout_buf: [32]u8 = undefined;
        var ping_interval_buf: [32]u8 = undefined;
        var pong_timeout_buf: [32]u8 = undefined;
        var max_message_buf: [32]u8 = undefined;
        var max_pending_buf: [32]u8 = undefined;
        var send_timeout_buf: [32]u8 = undefined;

        const idle_timeout = jsonOptionalU64(idle_timeout_buf[0..], route.options.idle_timeout_ms);
        const ping_interval = jsonOptionalU64(ping_interval_buf[0..], route.options.ping_interval_ms);
        const pong_timeout = jsonOptionalU64(pong_timeout_buf[0..], route.options.pong_timeout_ms);
        const max_message = jsonOptionalUsize(max_message_buf[0..], route.options.max_message_bytes);
        const max_pending = jsonOptionalUsize(max_pending_buf[0..], route.options.max_pending_messages);
        const send_timeout = jsonOptionalU64(send_timeout_buf[0..], route.options.send_timeout_ms);

        try writer.print(
            "{{\"kind\":\"websocket\",\"path\":{f},\"operation_id\":{f},\"name\":{f},\"dependencies\":{d},\"injected_dependencies\":{d},\"dependencies_detail\":",
            .{
                std.json.fmt(route.path, .{}),
                std.json.fmt(route.options.operation_id orelse "", .{}),
                std.json.fmt(route.options.name orelse "", .{}),
                route.options.dependencies.len,
                route.injected_dependencies.len,
            },
        );
        try writeDependencySpecsJson(writer, route.options.dependencies);
        try writer.writeAll(",\"injected_dependencies_detail\":");
        try writeDependencySpecsJson(writer, route.injected_dependencies);
        try writer.print(
            ",\"allowed_origins\":{d},\"require_subprotocol\":{},\"subprotocols\":{d},\"idle_timeout_ms\":{s},\"auto_pong\":{},\"ping_interval_ms\":{s},\"pong_timeout_ms\":{s},\"max_message_bytes\":{s},\"max_pending_messages\":{s},\"send_timeout_ms\":{s}}}",
            .{
                route.options.allowed_origins.len,
                route.options.require_subprotocol,
                route.options.subprotocols.len,
                idle_timeout,
                route.options.auto_pong,
                ping_interval,
                pong_timeout,
                max_message,
                max_pending,
                send_timeout,
            },
        );
    }

    try writer.writeAll("]");
    return out.toOwnedSlice();
}

fn jsonOptionalBool(value: ?bool) []const u8 {
    if (value) |v| return if (v) "true" else "false";
    return "null";
}

fn jsonOptionalUsize(buf: []u8, value: ?usize) []const u8 {
    if (value) |v| {
        return std.fmt.bufPrint(buf, "{d}", .{v}) catch "null";
    }
    return "null";
}

fn jsonOptionalU64(buf: []u8, value: ?u64) []const u8 {
    if (value) |v| {
        return std.fmt.bufPrint(buf, "{d}", .{v}) catch "null";
    }
    return "null";
}

fn writeDependencySpecsJson(writer: anytype, deps: []const zigmund.DependencySpec) !void {
    try writer.writeAll("[");
    for (deps, 0..) |dep, idx| {
        if (idx != 0) try writer.writeAll(",");
        try writer.print(
            "{{\"name\":{f},\"required\":{},\"use_cache\":{},\"cache_scope\":{f},\"depends_on\":",
            .{
                std.json.fmt(dep.name, .{}),
                dep.required,
                dep.use_cache,
                std.json.fmt(switch (dep.cache_scope) {
                    .request => "request",
                    .app => "app",
                }, .{}),
            },
        );
        try writeStringArrayJson(writer, dep.depends_on);
        try writer.writeAll(",\"scopes\":");
        try writeStringArrayJson(writer, dep.scopes);
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
}

fn writeStringArrayJson(writer: anytype, values: []const []const u8) !void {
    try writer.writeAll("[");
    for (values, 0..) |value, idx| {
        if (idx != 0) try writer.writeAll(",");
        try writer.print("{f}", .{std.json.fmt(value, .{})});
    }
    try writer.writeAll("]");
}

fn renderCloudPlan(allocator: std.mem.Allocator, app: *zigmund.App, provider: CloudProvider) ![]u8 {
    const openapi = try app.openapi();

    const deploy_descriptor = switch (provider) {
        .generic => "{\"kind\":\"generic\",\"command\":\"zig build run -- serve\",\"artifact_files\":[],\"execute_supported\":false}",
        .docker => "{\"kind\":\"docker\",\"command\":\"docker build -t zigmund/app:latest -f Dockerfile .\",\"artifact_files\":[\"Dockerfile\"],\"execute_supported\":true}",
        .flyio => "{\"kind\":\"flyio\",\"command\":\"flyctl deploy\",\"artifact_files\":[\"Dockerfile\",\"fly.toml\"],\"execute_supported\":true}",
    };

    return allocator.print(
        "{{\"framework\":{f},\"provider\":{f},\"app_title\":{f},\"app_version\":{f},\"http_routes\":{d},\"websocket_routes\":{d},\"openapi_bytes\":{d},\"serve_hint\":{{\"command\":\"zig build run -- serve\",\"host\":\"127.0.0.1\",\"port\":8000}},\"deploy\":{s}}}",
        .{
            std.json.fmt("zigmund", .{}),
            std.json.fmt(provider.asString(), .{}),
            std.json.fmt(app.cfg.title, .{}),
            std.json.fmt(app.cfg.version, .{}),
            app.router.httpRoutes().len,
            app.router.websocketRoutes().len,
            openapi.len,
            deploy_descriptor,
        },
    );
}

fn executeCloudDeploy(allocator: std.mem.Allocator, opts: CloudCommandOptions) !void {
    const run_dir = opts.emit_dir orelse ".";

    switch (opts.provider) {
        .generic => return error.CloudDeployUnsupportedProvider,
        .docker => {
            const argv = [_][]const u8{
                "docker",
                "build",
                "-t",
                opts.image_tag,
                "-f",
                "Dockerfile",
                ".",
            };
            if (opts.dry_run) {
                const payload = try renderCloudDeployDryRun(allocator, run_dir, &argv);
                defer allocator.free(payload);
                try writeStdout(payload);
                try writeStdout("\n");
                return;
            }
            try runExternalCommand(allocator, run_dir, &argv);
        },
        .flyio => {
            const argv = [_][]const u8{
                "flyctl",
                "deploy",
            };
            if (opts.dry_run) {
                const payload = try renderCloudDeployDryRun(allocator, run_dir, &argv);
                defer allocator.free(payload);
                try writeStdout(payload);
                try writeStdout("\n");
                return;
            }
            try runExternalCommand(allocator, run_dir, &argv);
        },
    }
}

fn renderCloudDeployDryRun(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    argv: []const []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    const writer = &out.writer;
    try writer.writeAll("{\"cwd\":");
    try writer.print("{f}", .{std.json.fmt(cwd, .{})});
    try writer.writeAll(",\"argv\":[");
    for (argv, 0..) |part, idx| {
        if (idx != 0) try writer.writeAll(",");
        try writer.print("{f}", .{std.json.fmt(part, .{})});
    }
    try writer.writeAll("]}");

    return out.toOwnedSlice();
}

fn runExternalCommand(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    argv: []const []const u8,
) !void {
    _ = allocator;
    const io = zio.get();
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });

    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.CloudDeployFailed,
        else => return error.CloudDeployFailed,
    }
}

fn emitCloudScaffold(
    allocator: std.mem.Allocator,
    app: *zigmund.App,
    provider: CloudProvider,
    dir_path: []const u8,
) !void {
    if (provider == .generic) return;

    try std.Io.Dir.cwd().createDirPath(zio.get(), dir_path);

    const dockerfile_path = try allocator.print("{s}/Dockerfile", .{dir_path});
    defer allocator.free(dockerfile_path);
    try writeFile(dockerfile_path, dockerfileTemplate());

    if (provider == .flyio) {
        const app_slug = try cloudAppSlug(allocator, app.cfg.title);
        defer allocator.free(app_slug);

        const fly_toml = try renderFlyToml(allocator, app_slug);
        defer allocator.free(fly_toml);

        const fly_toml_path = try allocator.print("{s}/fly.toml", .{dir_path});
        defer allocator.free(fly_toml_path);
        try writeFile(fly_toml_path, fly_toml);
    }
}

fn dockerfileTemplate() []const u8 {
    return
    \\FROM alpine:3.20
    \\RUN apk add --no-cache libgcc libstdc++ openssl
    \\WORKDIR /app
    \\COPY zig-out/bin/zigmund /app/zigmund
    \\EXPOSE 8000
    \\ENTRYPOINT ["/app/zigmund", "serve", "--host", "0.0.0.0", "--port", "8000"]
    \\
    ;
}

fn renderFlyToml(allocator: std.mem.Allocator, app_slug: []const u8) ![]u8 {
    return allocator.print(
        "app = \"{s}\"\nprimary_region = \"iad\"\n\n[build]\n  dockerfile = \"Dockerfile\"\n\n[http_service]\n  internal_port = 8000\n  force_https = true\n  auto_start_machines = true\n  auto_stop_machines = \"stop\"\n  min_machines_running = 0\n  processes = [\"app\"]\n",
        .{app_slug},
    );
}

fn cloudAppSlug(allocator: std.mem.Allocator, title: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var last_dash = false;
    for (title) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            try out.append(allocator, std.ascii.toLower(c));
            last_dash = false;
            continue;
        }
        if (!last_dash and out.items.len != 0) {
            try out.append(allocator, '-');
            last_dash = true;
        }
    }

    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        _ = out.pop();
    }

    if (out.items.len == 0) {
        try out.appendSlice(allocator, "zigmund-app");
    }

    return out.toOwnedSlice(allocator);
}

fn runNew(allocator: std.mem.Allocator, args: anytype) !void {
    var opts: scaffold.Options = .{ .name = "" };
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--dir")) {
            opts.dir = args.next() orelse return error.MissingFlagValue;
        } else if (std.mem.eql(u8, arg, "--zigmund-path")) {
            opts.zigmund_path = args.next() orelse return error.MissingFlagValue;
        } else if (opts.name.len == 0) {
            opts.name = arg;
        } else return error.UnknownFlag;
    }
    if (!scaffold.isValidName(opts.name)) {
        try writeStdout("usage: zigmund new <name> [--dir <path>] [--zigmund-path <path>]\n  <name>: lowercase letters, digits and _ (a Zig identifier)\n");
        return error.InvalidProjectName;
    }
    const root = try scaffold.generate(allocator, opts);
    if (opts.zigmund_path == null) {
        // Add the dependency with its content hash.
        var child = std.process.spawn(zio.get(), .{
            .argv = &.{ "zig", "fetch", "--save=zigmund", opts.zigmund_url },
            .cwd = .{ .path = root },
            .stdin = .ignore,
        }) catch {
            try writeStdout("note: could not run `zig fetch`; add the dependency with: zig fetch --save=zigmund " ++ "git+https://github.com/Softorize/zigmund\n");
            return;
        };
        const term = child.wait(zio.get()) catch null;
        const ok = if (term) |t| t == .exited and t.exited == 0 else false;
        if (!ok) {
            try writeStdout("warning: `zig fetch` failed; add the dependency with: zig fetch --save=zigmund git+https://github.com/Softorize/zigmund\n");
        }
    }
    const msg = try allocator.print("created {s}/\n  cd {s} && zig build test && zig build run -- serve --port 8000\n", .{ root, root });
    defer allocator.free(msg);
    try writeStdout(msg);
}

fn usage() !void {
    try writeStdout(
        "Usage: zigmund <command> [options]\n" ++
            "Commands:\n" ++
            "  serve [--host <host>] [--port <port>] [--workers <n>] [--recv-buffer-bytes <n>] [--send-buffer-bytes <n>] [--reuse-address|--no-reuse-address] [--max-body-bytes <n>] [--max-header-bytes <n>] [--max-query-bytes <n>] [--max-connections <n>] [--overload-retry-after-seconds <n>|--no-overload-retry-after] [--idle-timeout-ms <n>] [--accept-poll-ms <n>] [--header-timeout-ms <n>] [--body-timeout-ms <n>] [--write-timeout-ms <n>] [--shutdown-grace-ms <n>] [--trusted-proxy-headers|--no-trusted-proxy-headers] [--trusted-proxy-forwarded-header|--no-trusted-proxy-forwarded-header] [--trusted-proxy-x-forwarded-headers|--no-trusted-proxy-x-forwarded-headers] [--trusted-proxy-cidrs <cidr[,cidr...]>] [--tls-cert <pem>] [--tls-key <pem>]\n" ++
            "  dev   [--watch-ms <n>] [--host <host>] [--port <port>] [--workers <n>] [--recv-buffer-bytes <n>] [--send-buffer-bytes <n>] [--reuse-address|--no-reuse-address] [--max-body-bytes <n>] [--max-header-bytes <n>] [--max-query-bytes <n>] [--max-connections <n>] [--overload-retry-after-seconds <n>|--no-overload-retry-after] [--idle-timeout-ms <n>] [--accept-poll-ms <n>] [--header-timeout-ms <n>] [--body-timeout-ms <n>] [--write-timeout-ms <n>] [--shutdown-grace-ms <n>] [--trusted-proxy-headers|--no-trusted-proxy-headers] [--trusted-proxy-forwarded-header|--no-trusted-proxy-forwarded-header] [--trusted-proxy-x-forwarded-headers|--no-trusted-proxy-x-forwarded-headers] [--trusted-proxy-cidrs <cidr[,cidr...]>] [--tls-cert <pem>] [--tls-key <pem>]\n" ++
            "  new <name> [--dir <path>] [--zigmund-path <path>]\n" ++
            "  routes [--json]\n" ++
            "  openapi [--deterministic] [--json-schema-dialect <uri>|--no-json-schema-dialect] [--out <path>] [--diff <path>] [--diff-semantic]\n" ++
            "  cloud [--provider <generic|docker|flyio>] [--out <path>] [--emit-dir <dir>] [--image <tag>] [--execute] [--dry-run]\n" ++
            "  sbom [--out <path>]\n",
    );
}

fn renderSbom(allocator: std.mem.Allocator, app: *zigmund.App) ![]u8 {
    return allocator.print(
        "{{\"bomFormat\":\"CycloneDX\",\"specVersion\":\"1.5\",\"version\":1,\"metadata\":{{\"component\":{{\"type\":\"application\",\"name\":{f},\"version\":{f},\"licenses\":[{{\"license\":{{\"id\":\"MIT\"}}}}]}}}},\"components\":[{{\"type\":\"framework\",\"name\":\"zig\",\"version\":{f}}},{{\"type\":\"library\",\"name\":\"openssl\",\"version\":\"runtime\"}},{{\"type\":\"library\",\"name\":\"zlib\",\"version\":\"runtime\"}},{{\"type\":\"library\",\"name\":\"translate-c\",\"version\":\"2.0.2\",\"scope\":\"excluded\",\"description\":\"build-time C header translation\"}}]}}",
        .{
            std.json.fmt(app.cfg.title, .{}),
            std.json.fmt(app.cfg.version, .{}),
            std.json.fmt(builtin.zig_version_string, .{}),
        },
    );
}

const DevConfig = struct {
    watch_interval_ms: u64 = 400,
    /// Run `zig build` before restarting (skipped outside a zig project).
    rebuild: bool = true,
    build_step: []const u8 = "",
    serve_args: [][]const u8,

    fn deinit(self: *DevConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.serve_args);
    }
};

const DevProcess = struct {
    child: std.process.Child,
    argv: [][]const u8,

    fn deinit(self: *DevProcess, allocator: std.mem.Allocator) void {
        allocator.free(self.argv);
    }
};

fn runDevMode(allocator: std.mem.Allocator, args: *std.process.Args.Iterator) !void {
    var cfg = try parseDevFlags(allocator, args);
    defer cfg.deinit(allocator);

    const exe_path = try std.process.executablePathAlloc(zio.get(), allocator);
    defer allocator.free(exe_path);

    var fingerprint = try workspaceFingerprint(allocator);
    var proc = try spawnServeProcess(allocator, exe_path, cfg.serve_args);
    defer {
        stopServeProcess(&proc);
        proc.deinit(allocator);
    }

    std.log.info("dev mode watching source tree (interval={d}ms)", .{cfg.watch_interval_ms});

    while (true) {
        zio.sleep(cfg.watch_interval_ms * std.time.ns_per_ms);

        const current = workspaceFingerprint(allocator) catch |err| {
            std.log.warn("dev watch fingerprint failed: {s}", .{@errorName(err)});
            continue;
        };
        if (current == fingerprint) continue;

        fingerprint = current;

        // Rebuild first (when run from a zig project) and keep the current
        // server running if the build fails, so a typo doesn't take dev down.
        if (cfg.rebuild and zio.pathExists("build.zig")) {
            std.log.info("change detected, rebuilding (zig build {s})", .{cfg.build_step});
            const argv = if (cfg.build_step.len == 0)
                &[_][]const u8{ "zig", "build" }
            else
                &[_][]const u8{ "zig", "build", cfg.build_step };
            runExternalCommand(allocator, ".", argv) catch {
                std.log.err("build failed; keeping the previous server running", .{});
                continue;
            };
        } else {
            std.log.info("change detected, restarting server", .{});
        }

        stopServeProcess(&proc);
        proc.deinit(allocator);
        // `zig build run -- dev` runs a binary from .zig-cache; after a rebuild
        // the fresh one is installed under zig-out/bin.
        const installed = try allocator.print("zig-out/bin/{s}", .{std.fs.path.basename(exe_path)});
        defer allocator.free(installed);
        const next_exe = if (cfg.rebuild and zio.pathExists(installed)) installed else exe_path;
        proc = try spawnServeProcess(allocator, next_exe, cfg.serve_args);
    }
}

fn parseDevFlags(allocator: std.mem.Allocator, args: *std.process.Args.Iterator) !DevConfig {
    var forwarded: std.ArrayList([]const u8) = .empty;
    errdefer forwarded.deinit(allocator);

    var watch_interval_ms: u64 = 400;
    var rebuild = true;
    var build_step: []const u8 = "";
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--no-rebuild")) {
            rebuild = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--build-step")) {
            build_step = args.next() orelse return error.MissingBuildStepValue;
            continue;
        }
        if (std.mem.eql(u8, arg, "--watch-ms")) {
            const raw = args.next() orelse return error.MissingWatchIntervalValue;
            watch_interval_ms = try std.fmt.parseInt(u64, raw, 10);
            continue;
        }
        try forwarded.append(allocator, arg);
    }

    if (watch_interval_ms == 0) watch_interval_ms = 50;

    return .{
        .watch_interval_ms = watch_interval_ms,
        .rebuild = rebuild,
        .build_step = build_step,
        .serve_args = try forwarded.toOwnedSlice(allocator),
    };
}

fn spawnServeProcess(
    allocator: std.mem.Allocator,
    exe_path: []const u8,
    serve_args: []const []const u8,
) !DevProcess {
    const argv = try allocator.alloc([]const u8, 2 + serve_args.len);
    errdefer allocator.free(argv);

    argv[0] = exe_path;
    argv[1] = "serve";
    @memcpy(argv[2..], serve_args);

    const child = try std.process.spawn(zio.get(), .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });

    return .{
        .child = child,
        .argv = argv,
    };
}

fn stopServeProcess(proc: *DevProcess) void {
    proc.child.kill(zio.get());
}

fn workspaceFingerprint(allocator: std.mem.Allocator) !u64 {
    const roots = [_][]const u8{
        "build.zig",
        "build.zig.zon",
        "src",
        "tests",
        "examples",
        "tools",
    };

    const io = zio.get();
    const cwd = std.Io.Dir.cwd();
    var hasher = std.hash.Wyhash.init(0);

    for (roots) |root| {
        const root_stat = cwd.statFile(io, root, .{}) catch continue;
        hasher.update(root);
        hashStat(&hasher, root_stat);

        if (root_stat.kind == .directory) {
            try hashDirectoryTree(allocator, root, &hasher);
        }
    }

    return hasher.final();
}

fn hashDirectoryTree(
    allocator: std.mem.Allocator,
    root: []const u8,
    hasher: *std.hash.Wyhash,
) !void {
    const io = zio.get();
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();

    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }

    while (try walker.next(io)) |entry| {
        const duped = try allocator.dupe(u8, entry.path);
        try paths.append(allocator, duped);
    }

    std.mem.sort([]u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    for (paths.items) |path| {
        hasher.update(root);
        hasher.update("/");
        hasher.update(path);

        const stat = dir.statFile(io, path, .{}) catch continue;
        hashStat(hasher, stat);
    }
}

fn hashStat(hasher: *std.hash.Wyhash, stat: std.Io.File.Stat) void {
    const size = stat.size;
    // Hash the value, not the struct bytes: Io.Timestamp holds an i96 whose
    // padding bytes are undefined and would make the fingerprint random.
    const mtime: i128 = stat.mtime.toNanoseconds();
    const kind_tag: u16 = @backingInt(stat.kind);

    hasher.update(std.mem.asBytes(&size));
    hasher.update(std.mem.asBytes(&mtime));
    hasher.update(std.mem.asBytes(&kind_tag));
}

fn writeStdout(bytes: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(zio.get(), &stdout_buffer);
    try stdout_writer.interface.writeAll(bytes);
    try stdout_writer.interface.flush();
}

fn writeFile(path: []const u8, bytes: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(zio.get(), .{
        .sub_path = path,
        .data = bytes,
    });
}

fn assertOpenApiSnapshotFile(
    allocator: std.mem.Allocator,
    actual: []const u8,
    snapshot_path: []const u8,
) !void {
    const expected = zio.readFileAlloc(
        allocator,
        snapshot_path,
        32 * 1024 * 1024,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.OpenApiSnapshotMissing,
        else => return err,
    };
    defer allocator.free(expected);

    assertOpenApiSnapshot(expected, actual) catch |err| switch (err) {
        error.OpenApiSnapshotMismatch => {
            const first_diff = firstDiffIndex(expected, actual) orelse @min(expected.len, actual.len);
            std.log.err(
                "openapi snapshot mismatch: path={s} expected_len={d} actual_len={d} first_diff={d}",
                .{ snapshot_path, expected.len, actual.len, first_diff },
            );
            return err;
        },
    };
}

fn assertOpenApiSnapshotFileSemantic(
    allocator: std.mem.Allocator,
    actual: []const u8,
    snapshot_path: []const u8,
) !void {
    const expected = zio.readFileAlloc(
        allocator,
        snapshot_path,
        32 * 1024 * 1024,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.OpenApiSnapshotMissing,
        else => return err,
    };
    defer allocator.free(expected);

    assertOpenApiSnapshotSemantic(allocator, expected, actual) catch |err| switch (err) {
        error.OpenApiSnapshotMismatch => {
            std.log.err(
                "openapi semantic snapshot mismatch: path={s}",
                .{snapshot_path},
            );
            return err;
        },
        else => return err,
    };
}

fn assertOpenApiSnapshot(
    expected: []const u8,
    actual: []const u8,
) !void {
    if (std.mem.eql(u8, expected, actual)) return;
    return error.OpenApiSnapshotMismatch;
}

fn assertOpenApiSnapshotSemantic(
    allocator: std.mem.Allocator,
    expected: []const u8,
    actual: []const u8,
) !void {
    const parsed_expected = try std.json.parseFromSlice(std.json.Value, allocator, expected, .{});
    defer parsed_expected.deinit();

    const parsed_actual = try std.json.parseFromSlice(std.json.Value, allocator, actual, .{});
    defer parsed_actual.deinit();

    if (jsonValuesEqual(parsed_expected.value, parsed_actual.value)) return;
    return error.OpenApiSnapshotMismatch;
}

fn jsonNumericValue(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |v| @as(f64, @floatFromInt(v)),
        .float => |v| v,
        .number_string => |v| std.fmt.parseFloat(f64, v) catch null,
        else => null,
    };
}

fn jsonValuesEqual(lhs: std.json.Value, rhs: std.json.Value) bool {
    if (jsonNumericValue(lhs)) |lhs_num| {
        if (jsonNumericValue(rhs)) |rhs_num| return lhs_num == rhs_num;
        return false;
    } else if (jsonNumericValue(rhs) != null) {
        return false;
    }

    return switch (lhs) {
        .null => rhs == .null,
        .bool => |lhs_value| switch (rhs) {
            .bool => |rhs_value| lhs_value == rhs_value,
            else => false,
        },
        .string => |lhs_value| switch (rhs) {
            .string => |rhs_value| std.mem.eql(u8, lhs_value, rhs_value),
            else => false,
        },
        .array => |lhs_value| switch (rhs) {
            .array => |rhs_value| blk: {
                if (lhs_value.items.len != rhs_value.items.len) break :blk false;
                for (lhs_value.items, rhs_value.items) |lhs_item, rhs_item| {
                    if (!jsonValuesEqual(lhs_item, rhs_item)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
        .object => |lhs_value| switch (rhs) {
            .object => |rhs_value| blk: {
                if (lhs_value.count() != rhs_value.count()) break :blk false;
                var it = lhs_value.iterator();
                while (it.next()) |entry| {
                    const rhs_item = rhs_value.get(entry.key_ptr.*) orelse break :blk false;
                    if (!jsonValuesEqual(entry.value_ptr.*, rhs_item)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
        .integer, .float, .number_string => unreachable,
    };
}

fn firstDiffIndex(expected: []const u8, actual: []const u8) ?usize {
    const min_len = @min(expected.len, actual.len);
    var idx: usize = 0;
    while (idx < min_len) : (idx += 1) {
        if (expected[idx] != actual[idx]) return idx;
    }

    if (expected.len == actual.len) return null;
    return min_len;
}

test "default app wires base routes" {
    var app = try demoApp(std.testing.allocator);
    defer app.deinit();

    try std.testing.expect(app.router.httpRoutes().len >= 2);
    try std.testing.expect(app.router.websocketRoutes().len >= 1);
}

test "routes json renderer includes http and websocket routes" {
    var app = try demoApp(std.testing.allocator);
    defer app.deinit();

    const payload = try renderRoutesJson(std.testing.allocator, &app);
    defer std.testing.allocator.free(payload);

    try std.testing.expect(std.mem.indexOf(u8, payload, "\"kind\":\"http\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"method\":\"get\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"include_in_schema\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"dependencies_detail\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"injected_dependencies_detail\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"strict_validation\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_header_bytes\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_query_bytes\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_body_bytes\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"kind\":\"websocket\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"path\":\"/ws\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"require_subprotocol\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"idle_timeout_ms\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"auto_pong\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"ping_interval_ms\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_message_bytes\":null") != null);
}

test "cloud plan renderer outputs route counts and openapi size" {
    var app = try demoApp(std.testing.allocator);
    defer app.deinit();

    const plan = try renderCloudPlan(std.testing.allocator, &app, .generic);
    defer std.testing.allocator.free(plan);

    try std.testing.expect(std.mem.indexOf(u8, plan, "\"framework\":\"zigmund\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan, "\"provider\":\"generic\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan, "\"http_routes\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan, "\"websocket_routes\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan, "\"openapi_bytes\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan, "\"deploy\":{\"kind\":\"generic\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan, "\"execute_supported\":false") != null);
}

test "cloud plan renderer supports docker and flyio providers" {
    var app = try demoApp(std.testing.allocator);
    defer app.deinit();

    const docker_plan = try renderCloudPlan(std.testing.allocator, &app, .docker);
    defer std.testing.allocator.free(docker_plan);
    try std.testing.expect(std.mem.indexOf(u8, docker_plan, "\"provider\":\"docker\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, docker_plan, "\"command\":\"docker build -t zigmund/app:latest -f Dockerfile .\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, docker_plan, "\"artifact_files\":[\"Dockerfile\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, docker_plan, "\"execute_supported\":true") != null);

    const flyio_plan = try renderCloudPlan(std.testing.allocator, &app, .flyio);
    defer std.testing.allocator.free(flyio_plan);
    try std.testing.expect(std.mem.indexOf(u8, flyio_plan, "\"provider\":\"flyio\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, flyio_plan, "\"command\":\"flyctl deploy\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, flyio_plan, "\"artifact_files\":[\"Dockerfile\",\"fly.toml\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, flyio_plan, "\"execute_supported\":true") != null);
}

test "parse cloud flags supports provider output and scaffold args" {
    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--provider flyio --out deploy-plan.json --emit-dir deploy",
    ));
    defer iter.deinit();

    const opts = try parseCloudFlags(&iter);
    try std.testing.expectEqual(CloudProvider.flyio, opts.provider);
    try std.testing.expectEqualStrings("deploy-plan.json", opts.out_path.?);
    try std.testing.expectEqualStrings("deploy", opts.emit_dir.?);
    try std.testing.expect(!opts.execute);
    try std.testing.expect(!opts.dry_run);
    try std.testing.expectEqualStrings("zigmund/app:latest", opts.image_tag);
}

test "parse cloud flags supports execute dry-run and image tag options" {
    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--provider docker --emit-dir deploy --execute --dry-run --image registry.example/zigmund:v1",
    ));
    defer iter.deinit();

    const opts = try parseCloudFlags(&iter);
    try std.testing.expectEqual(CloudProvider.docker, opts.provider);
    try std.testing.expectEqualStrings("deploy", opts.emit_dir.?);
    try std.testing.expect(opts.execute);
    try std.testing.expect(opts.dry_run);
    try std.testing.expectEqualStrings("registry.example/zigmund:v1", opts.image_tag);
}

test "cloud command validation requires --execute for --dry-run" {
    try std.testing.expectError(
        error.DryRunRequiresExecute,
        validateCloudCommandOptions(.{
            .provider = .docker,
            .dry_run = true,
        }),
    );

    try validateCloudCommandOptions(.{
        .provider = .docker,
        .execute = true,
        .dry_run = true,
    });
}

test "cloud deploy dry-run renderer includes cwd and argv" {
    const argv = [_][]const u8{
        "docker",
        "build",
        "-t",
        "zigmund/app:latest",
        "-f",
        "Dockerfile",
        ".",
    };
    const payload = try renderCloudDeployDryRun(std.testing.allocator, "deploy", &argv);
    defer std.testing.allocator.free(payload);

    try std.testing.expect(std.mem.indexOf(u8, payload, "\"cwd\":\"deploy\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"argv\":[\"docker\",\"build\",\"-t\",\"zigmund/app:latest\",\"-f\",\"Dockerfile\",\".\"]") != null);
}

test "cloud execute rejects unsupported generic provider" {
    try std.testing.expectError(
        error.CloudDeployUnsupportedProvider,
        executeCloudDeploy(std.testing.allocator, .{
            .provider = .generic,
            .execute = true,
        }),
    );
}

test "cloud app slug and scaffold templates are deterministic" {
    const slug = try cloudAppSlug(std.testing.allocator, "Zigmund API (Prod)");
    defer std.testing.allocator.free(slug);
    try std.testing.expectEqualStrings("zigmund-api-prod", slug);

    const fallback = try cloudAppSlug(std.testing.allocator, "____");
    defer std.testing.allocator.free(fallback);
    try std.testing.expectEqualStrings("zigmund-app", fallback);

    const dockerfile = dockerfileTemplate();
    try std.testing.expect(std.mem.indexOf(u8, dockerfile, "ENTRYPOINT") != null);
    try std.testing.expect(std.mem.indexOf(u8, dockerfile, "zig-out/bin/zigmund") != null);

    const fly_toml = try renderFlyToml(std.testing.allocator, "zigmund-api-prod");
    defer std.testing.allocator.free(fly_toml);
    try std.testing.expect(std.mem.indexOf(u8, fly_toml, "app = \"zigmund-api-prod\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fly_toml, "internal_port = 8000") != null);
}

test "emit cloud scaffold writes provider files" {
    var app = try demoApp(std.testing.allocator);
    defer app.deinit();

    const unique_id = zio.nanoTimestamp();
    const emit_dir = try std.testing.allocator.print("zig-cache/test-cloud-{d}", .{unique_id});
    defer std.testing.allocator.free(emit_dir);
    std.Io.Dir.cwd().deleteTree(zio.get(), emit_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(zio.get(), emit_dir) catch {};

    try emitCloudScaffold(std.testing.allocator, &app, .flyio, emit_dir);

    const dockerfile_path = try std.testing.allocator.print("{s}/Dockerfile", .{emit_dir});
    defer std.testing.allocator.free(dockerfile_path);
    const fly_toml_path = try std.testing.allocator.print("{s}/fly.toml", .{emit_dir});
    defer std.testing.allocator.free(fly_toml_path);

    const dockerfile = try zio.readFileAlloc(std.testing.allocator, dockerfile_path, 16 * 1024);
    defer std.testing.allocator.free(dockerfile);
    try std.testing.expect(std.mem.indexOf(u8, dockerfile, "ENTRYPOINT") != null);

    const fly_toml = try zio.readFileAlloc(std.testing.allocator, fly_toml_path, 16 * 1024);
    defer std.testing.allocator.free(fly_toml);
    try std.testing.expect(std.mem.indexOf(u8, fly_toml, "app = \"zigmund\"") != null);

    const generic_dir = try std.testing.allocator.print("zig-cache/test-cloud-generic-{d}", .{unique_id});
    defer std.testing.allocator.free(generic_dir);
    std.Io.Dir.cwd().deleteTree(zio.get(), generic_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(zio.get(), generic_dir) catch {};

    try emitCloudScaffold(std.testing.allocator, &app, .generic, generic_dir);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(zio.get(), generic_dir, .{}));
}

test "sbom renderer outputs cyclonedx metadata and component licenses" {
    var app = try demoApp(std.testing.allocator);
    defer app.deinit();

    const sbom = try renderSbom(std.testing.allocator, &app);
    defer std.testing.allocator.free(sbom);

    try std.testing.expect(std.mem.indexOf(u8, sbom, "\"bomFormat\":\"CycloneDX\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sbom, "\"specVersion\":\"1.5\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sbom, "\"licenses\":[{\"license\":{\"id\":\"MIT\"}}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, sbom, "\"name\":\"zig\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sbom, "\"name\":\"openssl\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sbom, "\"name\":\"zlib\"") != null);
}

test "openapi snapshot assertion passes when docs match" {
    try assertOpenApiSnapshot("{}", "{}");
}

test "openapi snapshot assertion fails when docs differ" {
    try std.testing.expectError(
        error.OpenApiSnapshotMismatch,
        assertOpenApiSnapshot("{\"a\":1}", "{\"a\":2}"),
    );
    try std.testing.expectEqual(@as(?usize, 5), firstDiffIndex("{\"a\":1}", "{\"a\":2}"));
}

test "openapi semantic snapshot assertion ignores object key ordering" {
    try assertOpenApiSnapshotSemantic(
        std.testing.allocator,
        "{\"a\":1,\"b\":{\"x\":true,\"y\":2}}",
        "{\"b\":{\"y\":2,\"x\":true},\"a\":1}",
    );
}

test "openapi semantic snapshot assertion fails on semantic mismatch" {
    try std.testing.expectError(
        error.OpenApiSnapshotMismatch,
        assertOpenApiSnapshotSemantic(
            std.testing.allocator,
            "{\"a\":1,\"b\":2}",
            "{\"a\":1,\"b\":3}",
        ),
    );
}

test "parse openapi flags supports deterministic out diff and json-schema dialect options" {
    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--deterministic --out openapi.json --diff baseline.json --json-schema-dialect https://example.com/schema",
    ));
    defer iter.deinit();

    const opts = try parseOpenApiFlags(&iter);
    try std.testing.expect(opts.deterministic);
    try std.testing.expectEqualStrings("openapi.json", opts.out_path.?);
    try std.testing.expectEqualStrings("baseline.json", opts.diff_path.?);
    switch (opts.json_schema_dialect) {
        .value => |value| try std.testing.expectEqualStrings("https://example.com/schema", value),
        else => return error.TestUnexpectedResult,
    }

    var disable_iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--no-json-schema-dialect",
    ));
    defer disable_iter.deinit();

    const disable_opts = try parseOpenApiFlags(&disable_iter);
    try std.testing.expect(disable_opts.json_schema_dialect == .disabled);

    var semantic_iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--diff baseline.json --diff-semantic",
    ));
    defer semantic_iter.deinit();
    const semantic_opts = try parseOpenApiFlags(&semantic_iter);
    try std.testing.expect(semantic_opts.diff_semantic);
    try std.testing.expectEqualStrings("baseline.json", semantic_opts.diff_path.?);

    try std.testing.expectError(
        error.DiffSemanticRequiresDiffPath,
        validateOpenApiCommandOptions(.{
            .diff_semantic = true,
        }),
    );
}

test "parse serve flags supports header timeout option" {
    var cfg = zigmund.ServerConfig{};
    var owned: ServeFlagsOwned = .{};
    defer owned.deinit(std.testing.allocator);

    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--header-timeout-ms 321 --body-timeout-ms 777 --write-timeout-ms 555 --idle-timeout-ms 654",
    ));
    defer iter.deinit();

    try parseServeFlags(std.testing.allocator, &iter, &cfg, &owned);
    try std.testing.expectEqual(@as(i32, 321), cfg.header_timeout_ms);
    try std.testing.expectEqual(@as(i32, 777), cfg.body_timeout_ms);
    try std.testing.expectEqual(@as(i32, 555), cfg.write_timeout_ms);
    try std.testing.expectEqual(@as(i32, 654), cfg.idle_timeout_ms);
}

test "parse serve flags supports max query bytes option" {
    var cfg = zigmund.ServerConfig{};
    var owned: ServeFlagsOwned = .{};
    defer owned.deinit(std.testing.allocator);

    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--max-query-bytes 4096",
    ));
    defer iter.deinit();

    try parseServeFlags(std.testing.allocator, &iter, &cfg, &owned);
    try std.testing.expectEqual(@as(usize, 4096), cfg.max_query_bytes);
}

test "parse serve flags supports overload retry-after options" {
    var cfg = zigmund.ServerConfig{};
    var owned: ServeFlagsOwned = .{};
    defer owned.deinit(std.testing.allocator);

    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--overload-retry-after-seconds 9",
    ));
    defer iter.deinit();

    try parseServeFlags(std.testing.allocator, &iter, &cfg, &owned);
    try std.testing.expectEqual(@as(u32, 9), cfg.overload_retry_after_seconds);

    var cfg_no_retry = zigmund.ServerConfig{};
    var owned_no_retry: ServeFlagsOwned = .{};
    defer owned_no_retry.deinit(std.testing.allocator);

    var iter_no_retry = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--no-overload-retry-after",
    ));
    defer iter_no_retry.deinit();

    try parseServeFlags(std.testing.allocator, &iter_no_retry, &cfg_no_retry, &owned_no_retry);
    try std.testing.expectEqual(@as(u32, 0), cfg_no_retry.overload_retry_after_seconds);
}

test "parse serve flags supports socket buffer and reuse-address options" {
    var cfg = zigmund.ServerConfig{};
    var owned: ServeFlagsOwned = .{};
    defer owned.deinit(std.testing.allocator);

    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--recv-buffer-bytes 32768 --send-buffer-bytes 65536 --no-reuse-address",
    ));
    defer iter.deinit();

    try parseServeFlags(std.testing.allocator, &iter, &cfg, &owned);
    try std.testing.expectEqual(@as(usize, 32768), cfg.recv_buffer_size);
    try std.testing.expectEqual(@as(usize, 65536), cfg.send_buffer_size);
    try std.testing.expect(!cfg.reuse_address);

    var cfg_second = zigmund.ServerConfig{ .reuse_address = false };
    var owned_second: ServeFlagsOwned = .{};
    defer owned_second.deinit(std.testing.allocator);
    var iter_second = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--reuse-address",
    ));
    defer iter_second.deinit();

    try parseServeFlags(std.testing.allocator, &iter_second, &cfg_second, &owned_second);
    try std.testing.expect(cfg_second.reuse_address);
}

test "parse serve flags supports trusted proxy header toggles" {
    var enabled_cfg = zigmund.ServerConfig{};
    var enabled_owned: ServeFlagsOwned = .{};
    defer enabled_owned.deinit(std.testing.allocator);
    var enabled_iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--trusted-proxy-headers",
    ));
    defer enabled_iter.deinit();

    try parseServeFlags(std.testing.allocator, &enabled_iter, &enabled_cfg, &enabled_owned);
    try std.testing.expect(enabled_cfg.trusted_proxy_headers);

    var disabled_cfg = zigmund.ServerConfig{ .trusted_proxy_headers = true };
    var disabled_owned: ServeFlagsOwned = .{};
    defer disabled_owned.deinit(std.testing.allocator);
    var disabled_iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--no-trusted-proxy-headers",
    ));
    defer disabled_iter.deinit();

    try parseServeFlags(std.testing.allocator, &disabled_iter, &disabled_cfg, &disabled_owned);
    try std.testing.expect(!disabled_cfg.trusted_proxy_headers);
}

test "parse serve flags supports independent forwarded and x-forwarded header toggles" {
    var cfg = zigmund.ServerConfig{};
    var owned: ServeFlagsOwned = .{};
    defer owned.deinit(std.testing.allocator);
    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--no-trusted-proxy-forwarded-header --trusted-proxy-x-forwarded-headers",
    ));
    defer iter.deinit();

    try parseServeFlags(std.testing.allocator, &iter, &cfg, &owned);
    try std.testing.expect(!cfg.trusted_proxy_forwarded_header);
    try std.testing.expect(cfg.trusted_proxy_x_forwarded_headers);

    var cfg_second = zigmund.ServerConfig{};
    var owned_second: ServeFlagsOwned = .{};
    defer owned_second.deinit(std.testing.allocator);
    var iter_second = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--trusted-proxy-forwarded-header --no-trusted-proxy-x-forwarded-headers",
    ));
    defer iter_second.deinit();

    try parseServeFlags(std.testing.allocator, &iter_second, &cfg_second, &owned_second);
    try std.testing.expect(cfg_second.trusted_proxy_forwarded_header);
    try std.testing.expect(!cfg_second.trusted_proxy_x_forwarded_headers);
}

test "parse serve flags supports trusted proxy cidr allowlist values" {
    var cfg = zigmund.ServerConfig{};
    var owned: ServeFlagsOwned = .{};
    defer owned.deinit(std.testing.allocator);

    var iter = (try std.process.Args.IteratorGeneral(.{}).init(
        std.testing.allocator,
        "--trusted-proxy-headers --trusted-proxy-cidrs 10.0.0.0/8,192.168.0.0/16 --trusted-proxy-cidrs 127.0.0.1/32",
    ));
    defer iter.deinit();

    try parseServeFlags(std.testing.allocator, &iter, &cfg, &owned);
    try std.testing.expect(cfg.trusted_proxy_headers);
    try std.testing.expectEqual(@as(usize, 3), cfg.trusted_proxy_cidrs.len);
    try std.testing.expectEqualStrings("10.0.0.0/8", cfg.trusted_proxy_cidrs[0]);
    try std.testing.expectEqualStrings("192.168.0.0/16", cfg.trusted_proxy_cidrs[1]);
    try std.testing.expectEqualStrings("127.0.0.1/32", cfg.trusted_proxy_cidrs[2]);
}

test "routes json renderer includes operation and dependency metadata" {
    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "routes-json-meta",
        .version = "0.0.1",
    });
    defer app.deinit();

    const auth_dep = struct {
        fn resolve(req: *zigmund.Request, allocator: std.mem.Allocator) !?[]const u8 {
            _ = req;
            _ = allocator;
            return "token";
        }
    };
    const ws_handler = struct {
        fn run(
            conn: *zigmund.runtime.websocket.Connection,
            auth: zigmund.Depends(auth_dep.resolve, .{ .name = "auth" }),
            allocator: std.mem.Allocator,
        ) !void {
            _ = conn;
            _ = auth;
            _ = allocator;
        }
    };

    try app.addDependency("auth", auth_dep.resolve);
    try app.get("/meta", healthHandler, .{
        .name = "meta_route",
        .operation_id = "get_meta",
        .strict_validation = true,
        .max_header_bytes = 512,
        .max_query_bytes = 1024,
        .max_body_bytes = 2048,
        .dependencies = &.{.{ .name = "auth" }},
    });
    try app.websocket("/ws-meta", ws_handler.run, .{
        .name = "meta_ws",
        .operation_id = "websocket_meta",
        .allowed_origins = &.{"https://example.com"},
        .subprotocols = &.{"chat.v1"},
        .require_subprotocol = true,
        .idle_timeout_ms = 45_000,
        .auto_pong = false,
        .ping_interval_ms = 5_000,
        .pong_timeout_ms = 1_500,
        .max_message_bytes = 8192,
        .max_pending_messages = 64,
        .send_timeout_ms = 2_000,
    });

    const payload = try renderRoutesJson(std.testing.allocator, &app);
    defer std.testing.allocator.free(payload);

    try std.testing.expect(std.mem.indexOf(u8, payload, "\"operation_id\":\"get_meta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"name\":\"meta_route\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"dependencies\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"dependencies_detail\":[{\"name\":\"auth\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"cache_scope\":\"request\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"depends_on\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"scopes\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"strict_validation\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_header_bytes\":512") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_query_bytes\":1024") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_body_bytes\":2048") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"operation_id\":\"websocket_meta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"injected_dependencies\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"injected_dependencies_detail\":[{\"name\":\"auth\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"require_subprotocol\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"allowed_origins\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"subprotocols\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"idle_timeout_ms\":45000") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"auto_pong\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"ping_interval_ms\":5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"pong_timeout_ms\":1500") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_message_bytes\":8192") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"max_pending_messages\":64") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"send_timeout_ms\":2000") != null);
}
