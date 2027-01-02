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
//!
//! Keyset (cursor) pagination stays correct on large or changing tables,
//! where offsets skip or repeat rows:
//!
//! ```zig
//! const Key = struct { created_at: i64, id: u64 };
//! const page = try zigmund.pagination.cursorParams(req, .{ .signing_key = cfg.cursor_key });
//! const after = try page.decode(Key, arena); // null on the first page; 422 if tampered
//! const rows = try db.ordersAfter(after, page.limit + 1); // fetch one extra row
//! const more = rows.len > page.limit;
//! const shown = rows[0..@min(rows.len, page.limit)];
//! const next = if (more) try page.encode(arena, Key{ .created_at = shown[shown.len - 1].created_at, .id = shown[shown.len - 1].id }) else null;
//! return zigmund.pagination.cursorResponse(allocator, req, shown, next, page);
//! ```
//! Response: `{"items":[...],"next_cursor":"...","limit":L}` plus `Link: <...?cursor=..&limit=..>; rel="next"`.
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

pub const CursorOptions = struct {
    default_limit: u32 = 50,
    max_limit: u32 = 200,
    limit_param: []const u8 = "limit",
    cursor_param: []const u8 = "cursor",
    /// When set, cursors carry an HMAC-SHA256 tag and tampered cursors are
    /// rejected (422). Use a key of at least 32 random bytes.
    signing_key: ?[]const u8 = null,
    /// Keys being rotated out: cursors signed with them still decode.
    previous_signing_keys: []const []const u8 = &.{},
};

pub const CursorPage = struct {
    limit: u32,
    /// The raw cursor from the query string, or null on the first page.
    cursor: ?[]const u8,
    req: *Request,
    options: CursorOptions,

    /// Decode the cursor into `T` (strings allocated in `arena`). Returns null
    /// on the first page; records a 422 validation issue for a bad cursor.
    pub fn decode(self: CursorPage, comptime T: type, arena: std.mem.Allocator) !?T {
        const raw = self.cursor orelse return null;
        return decodeCursorRotating(T, arena, raw, self.options.signing_key, self.options.previous_signing_keys) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try self.req.addValidationIssue(.{
                    .location = .query,
                    .field = self.options.cursor_param,
                    .message = "Invalid pagination cursor",
                    .issue_type = "value_error",
                    .input = raw,
                });
                return error.ValidationFailed;
            },
        };
    }

    /// Encode `key` (the sort key of the last row shown) as the next cursor.
    pub fn encode(self: CursorPage, allocator: std.mem.Allocator, key: anytype) ![]u8 {
        return encodeCursor(allocator, key, self.options.signing_key);
    }
};

/// Parses `limit` and `cursor` query parameters (422 on an invalid limit).
pub fn cursorParams(req: *Request, options: CursorOptions) !CursorPage {
    var page: CursorPage = .{ .limit = options.default_limit, .cursor = null, .req = req, .options = options };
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
            return error.ValidationFailed;
        }
        page.limit = limit.?;
    }
    if (req.queryParam(options.cursor_param)) |raw| {
        if (raw.len != 0) page.cursor = raw;
    }
    return page;
}

const b64 = std.base64.url_safe_no_pad;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// `base64url(json(key))`, plus `.base64url(hmac)` when `signing_key` is set.
pub fn encodeCursor(allocator: std.mem.Allocator, key: anytype, signing_key: ?[]const u8) ![]u8 {
    const json = try allocator.print("{f}", .{std.json.fmt(key, .{})});
    defer allocator.free(json);
    const body_len = b64.Encoder.calcSize(json.len);
    const tag_len = if (signing_key != null) 1 + b64.Encoder.calcSize(HmacSha256.mac_length) else 0;
    const out = try allocator.alloc(u8, body_len + tag_len);
    const body = b64.Encoder.encode(out[0..body_len], json);
    if (signing_key) |k| {
        var mac: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&mac, body, k);
        out[body_len] = '.';
        _ = b64.Encoder.encode(out[body_len + 1 ..], &mac);
    }
    return out;
}

pub const CursorError = error{ InvalidCursor, OutOfMemory };

pub fn decodeCursor(comptime T: type, arena: std.mem.Allocator, raw: []const u8, signing_key: ?[]const u8) CursorError!T {
    if (raw.len > 2048) return error.InvalidCursor;
    var body = raw;
    if (signing_key) |k| {
        const dot = std.mem.lastIndexOfScalar(u8, raw, '.') orelse return error.InvalidCursor;
        body = raw[0..dot];
        var given: [HmacSha256.mac_length]u8 = undefined;
        const tag = raw[dot + 1 ..];
        if ((b64.Decoder.calcSizeForSlice(tag) catch return error.InvalidCursor) != given.len) return error.InvalidCursor;
        b64.Decoder.decode(&given, tag) catch return error.InvalidCursor;
        var expected: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&expected, body, k);
        if (!std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, given, expected)) return error.InvalidCursor;
    }
    const len = b64.Decoder.calcSizeForSlice(body) catch return error.InvalidCursor;
    const json = try arena.alloc(u8, len);
    b64.Decoder.decode(json, body) catch return error.InvalidCursor;
    return std.json.parseFromSliceLeaky(T, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCursor,
    };
}

/// `decodeCursor`, also accepting cursors signed with one of `previous` keys.
pub fn decodeCursorRotating(comptime T: type, arena: std.mem.Allocator, raw: []const u8, signing_key: ?[]const u8, previous: []const []const u8) CursorError!T {
    return decodeCursor(T, arena, raw, signing_key) catch |err| {
        if (err != error.InvalidCursor or signing_key == null) return err;
        for (previous) |k| {
            if (decodeCursor(T, arena, raw, k)) |v| return v else |_| {}
        }
        return err;
    };
}

/// Builds `{"items":[...],"next_cursor":...,"limit":L}` with a `rel="next"` Link.
pub fn cursorResponse(allocator: std.mem.Allocator, req: *const Request, items: anytype, next_cursor: ?[]const u8, page: CursorPage) !Response {
    var out = try Response.json(allocator, .{
        .items = items,
        .next_cursor = next_cursor,
        .limit = page.limit,
    });
    errdefer out.deinit(allocator);
    const next = next_cursor orelse return out;

    var link: std.ArrayList(u8) = .empty;
    defer link.deinit(allocator);
    const target_path = req.target[0 .. std.mem.indexOfScalar(u8, req.target, '?') orelse req.target.len];
    try link.append(allocator, '<');
    try appendEncoded(allocator, &link, target_path, "/%");
    try link.append(allocator, '?');
    var it = std.mem.splitScalar(u8, req.query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const name = pair[0 .. std.mem.indexOfScalar(u8, pair, '=') orelse pair.len];
        if (std.mem.eql(u8, name, page.options.limit_param) or std.mem.eql(u8, name, page.options.cursor_param)) continue;
        try appendEncoded(allocator, &link, pair, "=%+");
        try link.append(allocator, '&');
    }
    try link.print(allocator, "{s}=", .{page.options.cursor_param});
    try appendEncoded(allocator, &link, next, "");
    try link.print(allocator, "&{s}={d}>; rel=\"next\"", .{ page.options.limit_param, page.limit });
    try out.setHeader(allocator, "link", link.items);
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

test "cursor pagination round-trips signed cursors and rejects tampering" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Key = struct { created_at: i64, id: u64 };
    const key = "0123456789abcdef0123456789abcdef";

    const token = try encodeCursor(a, Key{ .created_at = 1700000000, .id = 42 }, key);
    const back = try decodeCursor(Key, a, token, key);
    try std.testing.expectEqual(@as(u64, 42), back.id);

    // Flip one character of the body: the tag no longer matches.
    const forged = try a.dupe(u8, token);
    forged[0] = if (forged[0] == 'e') 'f' else 'e';
    try std.testing.expectError(error.InvalidCursor, decodeCursor(Key, a, forged, key));
    try std.testing.expectError(error.InvalidCursor, decodeCursor(Key, a, "!!", null));

    const path = try a.print("/orders?status=open&limit=2&cursor={s}", .{token});
    var req = try Request.initSynthetic(std.testing.allocator, .GET, path, "");
    defer req.deinit();
    const page = try cursorParams(&req, .{ .signing_key = key });
    try std.testing.expectEqual(@as(u32, 2), page.limit);
    const after = (try page.decode(Key, a)).?;
    try std.testing.expectEqual(@as(i64, 1700000000), after.created_at);

    const next = try page.encode(a, Key{ .created_at = 1700000100, .id = 44 });
    const items = [_]u32{ 43, 44 };
    var resp = try cursorResponse(std.testing.allocator, &req, items[0..], next, page);
    defer resp.deinit(std.testing.allocator);
    const link = resp.header("link").?;
    try std.testing.expect(std.mem.startsWith(u8, link, "</orders?status=open&cursor="));
    try std.testing.expect(std.mem.endsWith(u8, link, "&limit=2>; rel=\"next\""));
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"next_cursor\":\"") != null);

    var bad_req = try Request.initSynthetic(std.testing.allocator, .GET, "/orders?cursor=bogus", "");
    defer bad_req.deinit();
    const bad_page = try cursorParams(&bad_req, .{ .signing_key = key });
    try std.testing.expectError(error.ValidationFailed, bad_page.decode(Key, a));
}
