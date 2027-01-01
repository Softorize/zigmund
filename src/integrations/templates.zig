const std = @import("std");
const zio = @import("../runtime/io.zig");
const Response = @import("../http/response.zig").Response;
const template = @import("../template/mod.zig");

pub const TemplateValue = union(enum) {
    /// Untrusted text: HTML-escaped on output.
    string: []const u8,
    /// Trusted, pre-rendered HTML inserted verbatim. Never pass user input here.
    raw: []const u8,
    integer: i64,
    unsigned: u64,
    float: f64,
    boolean: bool,
};

pub const TemplateBinding = struct {
    key: []const u8,
    value: TemplateValue,
};

pub const TemplatesIntegration = struct {
    allocator: std.mem.Allocator,
    templates_dir: []u8,

    pub fn init(allocator: std.mem.Allocator, templates_dir: []const u8) !TemplatesIntegration {
        const owned_dir = try allocator.dupe(u8, templates_dir);
        return .{
            .allocator = allocator,
            .templates_dir = owned_dir,
        };
    }

    pub fn deinit(self: *TemplatesIntegration) void {
        self.allocator.free(self.templates_dir);
        self.templates_dir = &.{};
    }

    pub fn render(
        self: *const TemplatesIntegration,
        template_name: []const u8,
        bindings: []const TemplateBinding,
    ) ![]u8 {
        if (!isSafeTemplatePath(template_name)) return error.InvalidTemplatePath;

        const template_path = try std.fs.path.join(self.allocator, &.{ self.templates_dir, template_name });
        defer self.allocator.free(template_path);

        const template_bytes = try zio.readFileAlloc(self.allocator, template_path, 16 * 1024 * 1024);
        defer self.allocator.free(template_bytes);
        return renderPlaceholders(self.allocator, template_bytes, bindings);
    }

    pub fn renderHtmlResponse(
        self: *const TemplatesIntegration,
        template_name: []const u8,
        bindings: []const TemplateBinding,
    ) !Response {
        const rendered = try self.render(template_name, bindings);
        return .{
            .status = .ok,
            .body = rendered,
            .content_type = "text/html; charset=utf-8",
            .owned_body = rendered,
        };
    }

    /// Render a template using the Jinja2-compatible engine.
    /// This provides full Jinja2 features: control flow, filters, inheritance, macros.
    pub fn renderJinja(
        self: *const TemplatesIntegration,
        template_name: []const u8,
        vars: []const struct { []const u8, template.Value },
    ) ![]u8 {
        var engine = template.Engine.init(self.allocator, self.templates_dir);
        defer engine.deinit();
        return try engine.render(template_name, vars);
    }

    /// Render a Jinja2 template and return it as an HTML response.
    pub fn renderJinjaHtmlResponse(
        self: *const TemplatesIntegration,
        template_name: []const u8,
        vars: []const struct { []const u8, template.Value },
    ) !Response {
        const rendered = try self.renderJinja(template_name, vars);
        return .{
            .status = .ok,
            .body = rendered,
            .content_type = "text/html; charset=utf-8",
            .owned_body = rendered,
        };
    }
};

/// Single pass over `source`: each `{{ key }}` is replaced by its binding
/// (strings HTML-escaped). Substituted text is never re-scanned, so values
/// cannot inject further placeholders. Unknown keys are left untouched.
pub fn renderPlaceholders(
    allocator: std.mem.Allocator,
    source: []const u8,
    bindings: []const TemplateBinding,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, "{{")) |open| {
        const close = std.mem.indexOfPos(u8, source, open + 2, "}}") orelse break;
        const key = std.mem.trim(u8, source[open + 2 .. close], " \t");
        const binding = for (bindings) |b| {
            if (std.mem.eql(u8, b.key, key)) break b;
        } else null;
        try out.appendSlice(allocator, source[cursor..open]);
        if (binding) |b| {
            switch (b.value) {
                .string => |text| try appendHtmlEscaped(&out, allocator, text),
                .raw => |html| try out.appendSlice(allocator, html),
                else => {
                    const text = try templateValueToOwnedString(allocator, b.value);
                    defer allocator.free(text);
                    try out.appendSlice(allocator, text);
                },
            }
        } else {
            try out.appendSlice(allocator, source[open .. close + 2]);
        }
        cursor = close + 2;
    }
    try out.appendSlice(allocator, source[cursor..]);
    return out.toOwnedSlice(allocator);
}

fn appendHtmlEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(allocator, "&amp;"),
        '<' => try out.appendSlice(allocator, "&lt;"),
        '>' => try out.appendSlice(allocator, "&gt;"),
        '"' => try out.appendSlice(allocator, "&#34;"),
        '\'' => try out.appendSlice(allocator, "&#39;"),
        else => try out.append(allocator, c),
    };
}

test "renderPlaceholders escapes strings and does not re-expand values" {
    const out = try renderPlaceholders(std.testing.allocator, "<p>{{ name }}</p>{{raw}}{{missing}}", &.{
        .{ .key = "name", .value = .{ .string = "<script>{{raw}}</script>" } },
        .{ .key = "raw", .value = .{ .raw = "<b>ok</b>" } },
    });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("<p>&lt;script&gt;{{raw}}&lt;/script&gt;</p><b>ok</b>{{missing}}", out);
}

fn isSafeTemplatePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.fs.path.isAbsolute(path)) return false;
    if (std.mem.indexOf(u8, path, "..")) |_| return false;
    if (std.mem.indexOfScalar(u8, path, '\\')) |_| return false;
    return true;
}

fn templateValueToOwnedString(allocator: std.mem.Allocator, value: TemplateValue) ![]u8 {
    return switch (value) {
        .string, .raw => |v| allocator.dupe(u8, v),
        .integer => |v| std.fmt.allocPrint(allocator, "{d}", .{v}),
        .unsigned => |v| std.fmt.allocPrint(allocator, "{d}", .{v}),
        .float => |v| std.fmt.allocPrint(allocator, "{d}", .{v}),
        .boolean => |v| allocator.dupe(u8, if (v) "true" else "false"),
    };
}


test "template rendering replaces placeholders" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "hello.html",
        .data = "Hello {{ name }} (#{{id}})!",
    });

    const templates_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(templates_dir);

    var templates = try TemplatesIntegration.init(std.testing.allocator, templates_dir);
    defer templates.deinit();

    const bindings = [_]TemplateBinding{
        .{ .key = "name", .value = .{ .string = "Toto" } },
        .{ .key = "id", .value = .{ .unsigned = 42 } },
    };

    const rendered = try templates.render("hello.html", &bindings);
    defer std.testing.allocator.free(rendered);

    try std.testing.expectEqualStrings("Hello Toto (#42)!", rendered);
}
