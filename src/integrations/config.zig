//! Typed configuration from the environment (12-factor), with file-based
//! secrets.
//!
//! ```zig
//! const Config = struct {
//!     port: u16 = 8000,
//!     database_url: []const u8,            // DATABASE_URL or DATABASE_URL_FILE
//!     log_level: enum { debug, info, warn } = .info,
//!     allowed_origins: []const []const u8 = &.{}, // comma separated
//!     redis: struct { host: []const u8 = "localhost", port: u16 = 6379 } = .{}, // REDIS_HOST ...
//! };
//! const cfg = try zigmund.loadConfig(Config, arena, .{ .prefix = "APP_" });
//! ```
//!
//! Each field `foo_bar` reads `<PREFIX>FOO_BAR`. If unset, `<PREFIX>FOO_BAR_FILE`
//! names a file whose contents (trailing newline trimmed) are used, the
//! convention for Docker/Kubernetes secrets. Otherwise the field default
//! applies; optionals become null; anything else is an error naming the
//! variable. Strings are allocated in `arena`.
const std = @import("std");
const reflect = @import("../core/reflect.zig");
const builtin = @import("builtin");
const zio = @import("../runtime/io.zig");

pub const LoadOptions = struct {
    prefix: []const u8 = "",
    /// Read from this map instead of the process environment (tests, CLIs).
    env_map: ?*const std.process.Environ.Map = null,
    /// Receives the offending variable name on error.
    diagnostics: ?*Diagnostics = null,
    /// Upper bound for `*_FILE` secrets.
    max_file_bytes: usize = 64 * 1024,
};

pub const Diagnostics = struct {
    variable: [128]u8 = undefined,
    variable_len: usize = 0,

    pub fn name(self: *const Diagnostics) []const u8 {
        return self.variable[0..self.variable_len];
    }

    fn set(self: *Diagnostics, variable: []const u8) void {
        self.variable_len = @min(variable.len, self.variable.len);
        @memcpy(self.variable[0..self.variable_len], variable[0..self.variable_len]);
    }
};

pub const LoadError = error{
    MissingConfig,
    InvalidConfigValue,
    ConfigFileUnreadable,
    OutOfMemory,
};

pub fn loadConfig(comptime T: type, arena: std.mem.Allocator, options: LoadOptions) LoadError!T {
    if (@typeInfo(T) != .@"struct") @compileError("loadConfig expects a struct type");
    return loadStruct(T, arena, options, options.prefix);
}

fn loadStruct(comptime T: type, arena: std.mem.Allocator, options: LoadOptions, prefix: []const u8) LoadError!T {
    var out: T = undefined;
    inline for (reflect.fields(T)) |field| {
        const var_name = try envName(arena, prefix, field.name);
        const FieldType = field.type;
        if (comptime isNestedStruct(FieldType)) {
            const nested_prefix = try arena.print("{s}_", .{var_name});
            @field(out, field.name) = try loadStruct(FieldType, arena, options, nested_prefix);
        } else if (try lookup(arena, options, var_name)) |raw| {
            @field(out, field.name) = parseValue(FieldType, arena, raw) catch {
                if (options.diagnostics) |d| d.set(var_name);
                return error.InvalidConfigValue;
            };
        } else if (field.defaultValue()) |default| {
            @field(out, field.name) = default;
        } else if (@typeInfo(FieldType) == .optional) {
            @field(out, field.name) = null;
        } else {
            if (options.diagnostics) |d| d.set(var_name);
            return error.MissingConfig;
        }
    }
    return out;
}

fn isNestedStruct(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and !@typeInfo(T).@"struct".is_tuple;
}

fn envName(arena: std.mem.Allocator, prefix: []const u8, field_name: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, prefix.len + field_name.len);
    @memcpy(out[0..prefix.len], prefix);
    for (field_name, 0..) |c, i| out[prefix.len + i] = std.ascii.toUpper(c);
    return out;
}

fn envGet(arena: std.mem.Allocator, options: LoadOptions, name: []const u8) !?[]const u8 {
    if (options.env_map) |map| return map.get(name);
    if (!builtin.link_libc) return null;
    const name_z = try arena.dupeSentinel(u8, name, 0);
    const raw = std.c.getenv(name_z.ptr) orelse return null;
    return try arena.dupe(u8, std.mem.span(raw));
}

fn lookup(arena: std.mem.Allocator, options: LoadOptions, name: []const u8) LoadError!?[]const u8 {
    if (try envGet(arena, options, name)) |value| return value;
    const file_var = try arena.print("{s}_FILE", .{name});
    const path = (try envGet(arena, options, file_var)) orelse return null;
    const contents = zio.readFileAlloc(arena, path, options.max_file_bytes) catch {
        if (options.diagnostics) |d| d.set(file_var);
        return error.ConfigFileUnreadable;
    };
    return std.mem.trimEnd(u8, contents, "\r\n");
}

fn parseValue(comptime T: type, arena: std.mem.Allocator, raw: []const u8) !T {
    const trimmed = std.mem.trim(u8, raw, " \t");
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (trimmed.len == 0) return null;
            return try parseValue(opt.child, arena, raw);
        },
        .bool => {
            if (std.ascii.eqlIgnoreCase(trimmed, "true") or std.ascii.eqlIgnoreCase(trimmed, "yes") or
                std.ascii.eqlIgnoreCase(trimmed, "on") or std.mem.eql(u8, trimmed, "1")) return true;
            if (std.ascii.eqlIgnoreCase(trimmed, "false") or std.ascii.eqlIgnoreCase(trimmed, "no") or
                std.ascii.eqlIgnoreCase(trimmed, "off") or std.mem.eql(u8, trimmed, "0")) return false;
            return error.InvalidConfigValue;
        },
        .int => return std.fmt.parseInt(T, trimmed, 10),
        .float => return std.fmt.parseFloat(T, trimmed),
        .@"enum" => return std.meta.stringToEnum(T, trimmed) orelse error.InvalidConfigValue,
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("unsupported config field type " ++ @typeName(T));
            if (ptr.child == u8) return raw; // keep strings verbatim (secrets may have spaces)
            // Comma-separated list.
            var items: std.ArrayList(ptr.child) = .empty;
            var it = std.mem.splitScalar(u8, trimmed, ',');
            while (it.next()) |part| {
                const item = std.mem.trim(u8, part, " \t");
                if (item.len == 0) continue;
                try items.append(arena, try parseValue(ptr.child, arena, item));
            }
            return items.toOwnedSlice(arena);
        },
        else => @compileError("unsupported config field type " ++ @typeName(T)),
    }
}

test "loadConfig binds typed fields, nested structs, lists and *_FILE secrets" {
    const Level = enum { debug, info };
    const Config = struct {
        port: u16 = 8000,
        database_url: []const u8,
        level: Level = .info,
        debug: bool = false,
        origins: []const []const u8 = &.{},
        ratio: ?f64 = null,
        redis: struct { host: []const u8 = "localhost", port: u16 = 6379 } = .{},
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "db_url", .data = "postgres://u:p@db/app\n" });
    const secret_path = try tmp.dir.realPathFileAlloc(std.testing.io, "db_url", arena);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("APP_PORT", "9000");
    try env.put("APP_DATABASE_URL_FILE", secret_path);
    try env.put("APP_LEVEL", "debug");
    try env.put("APP_DEBUG", "yes");
    try env.put("APP_ORIGINS", "https://a.example, https://b.example");
    try env.put("APP_REDIS_PORT", "6380");

    const cfg = try loadConfig(Config, arena, .{ .prefix = "APP_", .env_map = &env });
    try std.testing.expectEqual(@as(u16, 9000), cfg.port);
    try std.testing.expectEqualStrings("postgres://u:p@db/app", cfg.database_url);
    try std.testing.expectEqual(Level.debug, cfg.level);
    try std.testing.expect(cfg.debug);
    try std.testing.expectEqual(@as(usize, 2), cfg.origins.len);
    try std.testing.expectEqualStrings("https://b.example", cfg.origins[1]);
    try std.testing.expect(cfg.ratio == null);
    try std.testing.expectEqualStrings("localhost", cfg.redis.host);
    try std.testing.expectEqual(@as(u16, 6380), cfg.redis.port);
}

test "loadConfig reports the missing or invalid variable" {
    const Config = struct { database_url: []const u8, port: u16 = 1 };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.MissingConfig, loadConfig(Config, arena_state.allocator(), .{ .env_map = &env, .diagnostics = &diag }));
    try std.testing.expectEqualStrings("DATABASE_URL", diag.name());
    try env.put("DATABASE_URL", "x");
    try env.put("PORT", "not-a-number");
    try std.testing.expectError(error.InvalidConfigValue, loadConfig(Config, arena_state.allocator(), .{ .env_map = &env, .diagnostics = &diag }));
    try std.testing.expectEqualStrings("PORT", diag.name());
}
