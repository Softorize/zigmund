//! Offset pagination helpers with validation and RFC 8288 `Link` headers.
//!
//! ```zig
//! fn listOrders(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
//!     const page = try zigmund.pagination.params(req, .{ .max_limit = 100 });
//!     const rows = try db.orders(page.offset, page.limit);
//!     return zigmund.pagination.response(allocator, req, rows, total, page);
//! }
//! ```
//! Response: `{"items":[...],"total":N,"limit":L,"offset":O}` plus
//! `Link: <...?offset=..&limit=..>; rel="next"` / `rel="prev"` and `X-Total-Count`.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

pub const Options = struct {
    default_limit: u32 = 50,
    max_limit: u32 = 200,
    limit_param: []const u8 = "limit",
    offset_param: []const u8 = "offset",
};

pub const Page = struct {
    limit: u32,
    offset: u64,
    limit_param: []const u8 = "limit",
    offset_param: []const u8 = "offset",
};

/// Parses and validates `limit`/`offset` query parameters. Invalid values are
/// recorded as validation issues and return `error.ValidationFailed` (422).
pub fn params(req: *Request, options: Options) !Page {
    var page: Page = .{
        .limit = options.default_limit,
        .offset = 0,
        .limit_param = options.limit_param,
        .offset_param = options.offset_param,
    };
    var failed = false;
    if (req.queryParam(options.limit_param)) |raw| {
        const limit = std.fmt.parseInt(u32, raw, 10) catch null;
        if (limit == null or limit.? == 0 or limit.? > options.max_limit) {
            try req.addValidationIssue(.{
                .location = .query,
                .field = options.limit_param,
                .message = "limit must be an integer between 1 and max_limit",
                .issue_type = "less_than_equal",
                .input = raw,
            });
            failed = true;
        } else page.limit = limit.?;
    }
    if (req.queryParam(options.offset_param)) |raw| {
        if (std.fmt.parseInt(u64, raw, 10)) |offset| page.offset = offset else |_| {
            try req.addValidationIssue(.{
                .location = .query,
                .field = options.offset_param,
                .message = "offset must be a non-negative integer",
                .issue_type = "int_parsing",
                .input = raw,
            });
            failed = true;
        }
    }
    if (failed) return error.ValidationFailed;
    return page;
}

/// Builds the paginated JSON envelope with `Link` and `X-Total-Count`.
pub fn response(allocator: std.mem.Allocator, req: *const Request, items: anytype, total: ?u64, page: Page) !Response {
    var out = try Response.json(allocator, .{
        .items = items,
        .total = total,
        .limit = page.limit,
        .offset = page.offset,
    });
    errdefer out.deinit(allocator);

    const count = items.len;
    const has_next = if (total) |t| page.offset +| count < t else count == page.limit;
    var links: std.ArrayList(u8) = .empty;
    defer links.deinit(allocator);
    if (has_next) try appendLink(allocator, &links, req, page, page.offset +| page.limit, "next");
    if (page.offset > 0) {
        const prev = if (page.offset > page.limit) page.offset - page.limit else 0;
        try appendLink(allocator, &links, req, page, prev, "prev");
    }
    if (links.items.len != 0) try out.setHeader(allocator, "link", links.items);
    if (total) |t| {
        var buf: [24]u8 = undefined;
        try out.setHeader(allocator, "x-total-count", try std.fmt.bufPrint(&buf, "{d}", .{t}));
    }
    return out;
}

/// Appends `bytes`, percent-encoding everything except RFC 3986 unreserved
/// characters and the delimiters in `keep`. Neutralizes `<`, `>`, `"`, `;`,
/// `,` and whitespace, so attacker-controlled paths cannot inject Link entries.
fn appendEncoded(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, keep: []const u8) !void {
    for (bytes) |c| {
        const unreserved = std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
        if (unreserved or std.mem.indexOfScalar(u8, keep, c) != null) {
            try out.append(allocator, c);
        } else if (c == '%' and keep.len != 0) {
            // Keep existing escapes in already-encoded request targets.
            try out.append(allocator, c);
        } else {
            try out.print(allocator, "%{X:0>2}", .{c});
        }
    }
}

fn appendLink(allocator: std.mem.Allocator, links: *std.ArrayList(u8), req: *const Request, page: Page, offset: u64, rel: []const u8) !void {
    if (links.items.len != 0) try links.appendSlice(allocator, ", ");
    // The original target keeps root_path/mount prefixes that `req.path`
    // drops while the handler runs.
    const target_path = req.target[0 .. std.mem.indexOfScalar(u8, req.target, '?') orelse req.target.len];
    try links.append(allocator, '<');
    try appendEncoded(allocator, links, target_path, "/%");
    try links.append(allocator, '?');
    // Preserve other query parameters (filters, sort) in the link.
    var it = std.mem.splitScalar(u8, req.query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const name = pair[0 .. std.mem.indexOfScalar(u8, pair, '=') orelse pair.len];
        if (std.mem.eql(u8, name, page.limit_param) or std.mem.eql(u8, name, page.offset_param)) continue;
        try appendEncoded(allocator, links, pair, "=%+");
        try links.append(allocator, '&');
    }
    try links.print(allocator, "{s}={d}&{s}={d}>; rel=\"{s}\"", .{ page.offset_param, offset, page.limit_param, page.limit, rel });
}

test "pagination links and validation" {
    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/orders?status=open&limit=2&offset=2", "");
    defer req.deinit();
    const page = try params(&req, .{});
    try std.testing.expectEqual(@as(u32, 2), page.limit);
    try std.testing.expectEqual(@as(u64, 2), page.offset);
    const items = [_]u32{ 3, 4 };
    var resp = try response(std.testing.allocator, &req, items[0..], 10, page);
    defer resp.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"total\":10") != null);
    const link = resp.header("link").?;
    try std.testing.expect(std.mem.indexOf(u8, link, "</orders?status=open&offset=4&limit=2>; rel=\"next\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, link, "</orders?status=open&offset=0&limit=2>; rel=\"prev\"") != null);
    try std.testing.expectEqualStrings("10", resp.header("x-total-count").?);

    var bad = try Request.initSynthetic(std.testing.allocator, .GET, "/orders?limit=5000", "");
    defer bad.deinit();
    try std.testing.expectError(error.ValidationFailed, params(&bad, .{}));
}

test "pagination links cannot be injected and survive huge offsets" {
    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/u/x%3E;rel=%22preload%22?q=a%22b&offset=18446744073709551615", "");
    defer req.deinit();
    const page = try params(&req, .{});
    const items = [_]u8{1};
    var resp = try response(std.testing.allocator, &req, items[0..], null, page);
    defer resp.deinit(std.testing.allocator);
    if (resp.header("link")) |link| {
        try std.testing.expect(std.mem.indexOf(u8, link, "\"preload\"") == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, link, ">;"));
    }
}
