//! Comptime reflection helpers over Zig 0.17's struct-of-arrays `@typeInfo`.
//!
//! Zig 0.17 reports container fields as parallel arrays (`field_names`,
//! `field_types`, `field_attrs`). Most of Zigmund's reflection reads one field
//! at a time, so these helpers zip the arrays back into per-field records.
const std = @import("std");

/// One field of a struct or union.
pub const Field = struct {
    name: [:0]const u8,
    type: type,
    /// Type-erased pointer to the default value, or null (always null for unions).
    default_value_ptr: ?*const anyopaque = null,
    is_comptime: bool = false,

    /// Returns the field's default value, or null when it has none.
    pub inline fn defaultValue(comptime self: Field) ?self.type {
        const ptr: *const self.type = @ptrCast(@alignCast(self.default_value_ptr orelse return null));
        return ptr.*;
    }
};

/// One tag of an enum.
pub const EnumField = struct {
    name: [:0]const u8,
    value: comptime_int,
};

/// Fields of a struct or union type, in declaration order.
pub inline fn fields(comptime T: type) []const Field {
    return comptime blk: {
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                var out: [info.field_names.len]Field = undefined;
                for (info.field_names, info.field_types, info.field_attrs, 0..) |name, ty, attrs, idx| {
                    out[idx] = .{
                        .name = name,
                        .type = ty,
                        .default_value_ptr = attrs.default_value_ptr,
                        .is_comptime = attrs.@"comptime",
                    };
                }
                const final = out;
                break :blk &final;
            },
            .@"union" => |info| {
                var out: [info.field_names.len]Field = undefined;
                for (info.field_names, info.field_types, 0..) |name, ty, idx| {
                    out[idx] = .{ .name = name, .type = ty };
                }
                const final = out;
                break :blk &final;
            },
            else => @compileError("reflect.fields expects a struct or union, got " ++ @typeName(T)),
        }
    };
}

/// Tags of an enum type, in declaration order.
pub inline fn enumFields(comptime T: type) []const EnumField {
    return comptime blk: {
        const info = @typeInfo(T).@"enum";
        var out: [info.field_names.len]EnumField = undefined;
        for (info.field_names, info.field_values, 0..) |name, value, idx| {
            out[idx] = .{ .name = name, .value = value };
        }
        const final = out;
        break :blk &final;
    };
}

test "fields zips struct info" {
    const S = struct { a: u8, b: []const u8 = "x" };
    const fs = comptime fields(S);
    try std.testing.expectEqual(2, fs.len);
    try std.testing.expectEqualStrings("a", fs[0].name);
    try std.testing.expect(fs[0].default_value_ptr == null);
    try std.testing.expectEqualStrings("x", comptime fs[1].defaultValue().?);
}

test "enumFields lists tags" {
    const E = enum { red, green };
    const fs = comptime enumFields(E);
    try std.testing.expectEqualStrings("green", fs[1].name);
    try std.testing.expectEqual(1, fs[1].value);
}
