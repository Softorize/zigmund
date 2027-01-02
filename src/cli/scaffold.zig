//! `zigmund new <name>`: generate a production-shaped service skeleton.
//!
//! The project has health/readiness/metrics/info endpoints, structured
//! request logs, security headers, typed env config, a test, a multi-stage
//! Dockerfile and a CI workflow. The Zigmund dependency is added with
//! `zig fetch --save` (or as a local path with `--zigmund-path`).
const std = @import("std");
const zio = @import("../runtime/io.zig");

pub const Options = struct {
    name: []const u8,
    /// Directory to create (defaults to `name`).
    dir: ?[]const u8 = null,
    /// Use a local checkout instead of fetching (path relative to the new project).
    zigmund_path: ?[]const u8 = null,
    zigmund_url: []const u8 = "git+https://github.com/Softorize/zigmund",
    zig_version: []const u8 = "0.17.1",
};

pub fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (!std.ascii.isLower(name[0])) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return true;
}

fn fingerprint(name: []const u8) u64 {
    var id_bytes: [4]u8 = undefined;
    var id: u32 = 0;
    while (id == 0 or id == 0xffffffff) {
        zio.randomBytes(&id_bytes);
        id = std.mem.readInt(u32, &id_bytes, .little);
    }
    // Same layout as the package manager: packed { id: u32, checksum: u32 }.
    return (@as(u64, std.hash.Crc32.hash(name)) << 32) | id;
}

pub fn generate(allocator: std.mem.Allocator, opts: Options) ![]const u8 {
    if (!isValidName(opts.name)) return error.InvalidProjectName;
    if (opts.zigmund_path) |p| {
        // Written into a ZON string literal.
        if (std.mem.indexOfAny(u8, p, "\"\\\n\r") != null) return error.InvalidZigmundPath;
    }
    const root = opts.dir orelse opts.name;
    const io = zio.get();
    const cwd = std.Io.Dir.cwd();
    cwd.createDir(io, root, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return error.ProjectDirectoryExists,
        else => return err,
    };
    var dir = try cwd.openDir(io, root, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "src");
    try dir.createDirPath(io, ".github/workflows");

    const deps = if (opts.zigmund_path) |p|
        try allocator.print("        .zigmund = .{{ .path = \"{s}\" }},\n", .{p})
    else
        try allocator.dupe(u8, "");
    defer allocator.free(deps);

    const files = [_]struct { path: []const u8, body: []const u8 }{
        .{ .path = "build.zig.zon", .body = try allocator.print(zon_template, .{ opts.name, fingerprint(opts.name), deps }) },
        .{ .path = "build.zig", .body = try allocator.print(build_template, .{opts.name}) },
        .{ .path = "src/main.zig", .body = try allocator.print(main_template, .{ opts.name, opts.name, opts.name }) },
        .{ .path = "Dockerfile", .body = try allocator.print(dockerfile_template, .{ opts.zig_version, opts.name, opts.name, opts.name }) },
        .{ .path = ".dockerignore", .body = try allocator.dupe(u8, ".zig-cache\nzig-out\nzig-pkg\n.git\n") },
        .{ .path = ".gitignore", .body = try allocator.dupe(u8, ".zig-cache/\nzig-out/\nzig-pkg/\n.env\n") },
        .{ .path = ".github/workflows/ci.yml", .body = try allocator.print(ci_template, .{opts.zig_version}) },
        .{ .path = "README.md", .body = try allocator.print(readme_template, .{ opts.name, opts.name, opts.name, opts.name }) },
    };
    defer for (files) |f| allocator.free(f.body);
    for (files) |f| try dir.writeFile(io, .{ .sub_path = f.path, .data = f.body });
    return root;
}

const zon_template =
    \\.{{
    \\    .name = .{s},
    \\    .version = "0.1.0",
    \\    .fingerprint = 0x{x},
    \\    .minimum_zig_version = "0.17.0",
    \\    .dependencies = .{{
    \\{s}    }},
    \\    .paths = .{{ "build.zig", "build.zig.zon", "src" }},
    \\}}
    \\
;

const build_template =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {{
    \\    const target = b.standardTargetOptions(.{{}});
    \\    const optimize = b.standardOptimizeOption(.{{}});
    \\    const zigmund = b.dependency("zigmund", .{{ .target = target, .optimize = optimize }}).module("zigmund");
    \\
    \\    const mod = b.createModule(.{{
    \\        .root_source_file = b.path("src/main.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .imports = &.{{.{{ .name = "zigmund", .module = zigmund }}}},
    \\    }});
    \\    const exe = b.addExecutable(.{{ .name = "{s}", .root_module = mod }});
    \\    b.installArtifact(exe);
    \\
    \\    const run = b.addRunArtifact(exe);
    \\    run.addPassthruArgs();
    \\    b.step("run", "Run the service (e.g. zig build run -- serve --port 8000)").dependOn(&run.step);
    \\
    \\    const tests = b.addTest(.{{ .root_module = mod }});
    \\    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
    \\}}
    \\
;

const main_template =
    \\const std = @import("std");
    \\const zigmund = @import("zigmund");
    \\
    \\/// Configuration from the environment (APP_* variables, *_FILE for secrets).
    \\const Config = struct {{
    \\    environment: []const u8 = "development",
    \\    log_level: []const u8 = "info",
    \\}};
    \\
    \\fn hello(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {{
    \\    zigmund.log.request(req).info("hello called", .{{}});
    \\    return zigmund.Response.json(allocator, .{{ .message = "hello from {s}" }});
    \\}}
    \\
    \\pub fn buildApp(allocator: std.mem.Allocator) !zigmund.App {{
    \\    var app = try zigmund.App.init(allocator, .{{
    \\        .title = "{s}",
    \\        .version = "0.1.0",
    \\        .metrics_url = "/metrics",
    \\        .request_id_enabled = true,
    \\    }});
    \\    errdefer app.deinit();
    \\    try app.addMiddleware(zigmund.securityHeadersMw(allocator, .{{}}));
    \\    try app.get("/", hello, .{{ .summary = "Say hello" }});
    \\    try app.get("/info", zigmund.info.handler(.{{ .name = "{s}", .version = "0.1.0" }}), .{{ .include_in_schema = false }});
    \\    return app;
    \\}}
    \\
    \\pub fn main(init: std.process.Init) !void {{
    \\    var arena = std.heap.ArenaAllocator.init(init.gpa);
    \\    defer arena.deinit();
    \\    const cfg = try zigmund.loadConfig(Config, arena.allocator(), .{{ .prefix = "APP_", .env_map = init.environ_map }});
    \\    if (std.mem.eql(u8, cfg.log_level, "debug")) zigmund.log.setLevel(.debug);
    \\
    \\    var app = try buildApp(init.gpa);
    \\    defer app.deinit();
    \\    try zigmund.cli.run(init, &app);
    \\}}
    \\
    \\test "hello responds" {{
    \\    var app = try buildApp(std.testing.allocator);
    \\    defer app.deinit();
    \\    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    \\    var res = try client.get("/");
    \\    defer res.deinit(std.testing.allocator);
    \\    try std.testing.expectEqual(.ok, res.status);
    \\}}
    \\
;

const dockerfile_template =
    \\# syntax=docker/dockerfile:1
    \\FROM debian:bookworm-slim AS build
    \\RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils libssl-dev zlib1g-dev && rm -rf /var/lib/apt/lists/*
    \\ARG ZIG_VERSION={s}
    \\RUN curl -fsSL "https://ziglang.org/download/${{ZIG_VERSION}}/zig-$(uname -m)-linux-${{ZIG_VERSION}}.tar.xz" | tar -xJ -C /opt \
    \\ && ln -s /opt/zig-*/zig /usr/local/bin/zig
    \\WORKDIR /src
    \\COPY build.zig build.zig.zon ./
    \\RUN zig build --fetch
    \\COPY src ./src
    \\RUN zig build -Doptimize=ReleaseSafe
    \\
    \\FROM debian:bookworm-slim
    \\RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libssl3 zlib1g && rm -rf /var/lib/apt/lists/* \
    \\ && useradd --system --uid 10001 app
    \\COPY --from=build /src/zig-out/bin/{s} /usr/local/bin/{s}
    \\USER app
    \\EXPOSE 8000
    \\HEALTHCHECK CMD ["/bin/sh", "-c", "exec 3<>/dev/tcp/127.0.0.1/8000"]
    \\ENTRYPOINT ["/usr/local/bin/{s}", "serve", "--host", "0.0.0.0", "--port", "8000"]
    \\
;

const ci_template =
    \\name: CI
    \\on: [push, pull_request]
    \\jobs:
    \\  test:
    \\    runs-on: ubuntu-latest
    \\    steps:
    \\      - uses: actions/checkout@v4
    \\      - uses: mlugg/setup-zig@v2
    \\        with:
    \\          version: {s}
    \\      - run: sudo apt-get update && sudo apt-get install -y libssl-dev zlib1g-dev
    \\      - run: zig fmt --check src build.zig
    \\      - run: zig build test
    \\
;

const readme_template =
    \\# {s}
    \\
    \\A [Zigmund](https://github.com/Softorize/zigmund) service.
    \\
    \\```bash
    \\zig build run -- serve --port 8000     # run
    \\zig build run -- dev --port 8000       # rebuild + restart on change
    \\zig build test                         # tests
    \\docker build -t {s} . && docker run -p 8000:8000 {s}
    \\```
    \\
    \\Endpoints: `/` (hello), `/docs` (OpenAPI UI), `/openapi.json`, `/metrics` (Prometheus), `/info`.
    \\Configuration comes from `APP_*` environment variables (`APP_LOG_LEVEL=debug`); see `Config` in `src/main.zig`.
    \\
    \\Generated by `zigmund new {s}`.
    \\
;

test "project names are validated" {
    try std.testing.expect(isValidName("orders_api"));
    try std.testing.expect(!isValidName("Orders"));
    try std.testing.expect(!isValidName("1api"));
    try std.testing.expect(!isValidName("my-api"));
    try std.testing.expect(!isValidName(""));
}
