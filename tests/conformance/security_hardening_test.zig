//! Regression tests for the enterprise security hardening pass.
const std = @import("std");
const zigmund = @import("zigmund");

var handler_calls: std.atomic.Value(u32) = .init(0);

fn countingHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    _ = handler_calls.fetchAdd(1, .monotonic);
    var response = try zigmund.Response.json(allocator, .{ .ok = true });
    try response.setHeader(allocator, "set-cookie", "session=leaked");
    return response;
}

fn hasHeader(response: *const zigmund.Response, name: []const u8) bool {
    for (response.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    }
    return false;
}

test "CSRF rejection never runs the handler" {
    handler_calls.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.csrfMw(.{}));
    try app.post("/transfer", countingHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.post("/transfer", "{}");
    defer response.deinit(std.testing.allocator);

    try std.testing.expectEqual(std.http.Status.forbidden, response.status);
    try std.testing.expectEqual(@as(u32, 0), handler_calls.load(.monotonic));
}

test "CSRF token in query string is not accepted" {
    handler_calls.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.csrfMw(.{}));
    try app.post("/transfer", countingHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.requestWithHeaders(.POST, "/transfer?csrf_token=abc", "{}", &.{
        .{ .name = "cookie", .value = "csrf_token=abc" },
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.forbidden, response.status);
    try std.testing.expectEqual(@as(u32, 0), handler_calls.load(.monotonic));
}

test "rate limit rejection never runs the handler and ignores spoofed X-Forwarded-For" {
    handler_calls.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.rateLimitMw(std.testing.allocator, .{ .max_requests = 2, .window_seconds = 60 }));
    try app.get("/login", countingHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();

    const spoofed = [_][]const u8{ "1.1.1.1", "2.2.2.2", "3.3.3.3", "4.4.4.4" };
    var statuses: [4]std.http.Status = undefined;
    for (spoofed, 0..) |ip, i| {
        var response = try client.requestWithHeaders(.GET, "/login", "", &.{
            .{ .name = "x-forwarded-for", .value = ip },
        });
        defer response.deinit(std.testing.allocator);
        statuses[i] = response.status;
        if (i >= 2) {
            try std.testing.expect(!hasHeader(&response, "set-cookie"));
            try std.testing.expect(hasHeader(&response, "retry-after"));
        }
    }
    try std.testing.expectEqual(std.http.Status.ok, statuses[1]);
    try std.testing.expectEqual(std.http.Status.too_many_requests, statuses[2]);
    try std.testing.expectEqual(std.http.Status.too_many_requests, statuses[3]);
    try std.testing.expectEqual(@as(u32, 2), handler_calls.load(.monotonic));
}

test "trusted host rejection never runs the handler" {
    handler_calls.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.trustedHostMw(std.testing.allocator, .{ .allowed_hosts = &.{"api.example.com"} }));
    try app.post("/reset-password", countingHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.requestWithHeaders(.POST, "/reset-password", "", &.{
        .{ .name = "host", .value = "evil.example.net" },
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.bad_request, response.status);
    try std.testing.expectEqual(@as(u32, 0), handler_calls.load(.monotonic));
}

test "https redirect happens before the handler runs" {
    handler_calls.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.httpsRedirectMw(std.testing.allocator, .{}));
    try app.post("/pay", countingHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.requestWithHeaders(.POST, "/pay", "", &.{
        .{ .name = "host", .value = "shop.example.com" },
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.temporary_redirect, response.status);
    try std.testing.expectEqual(@as(u32, 0), handler_calls.load(.monotonic));
}

test "jinja filters and concatenation keep auto-escaping" {
    const Value = zigmund.JinjaValue;
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "{{ name|upper }}", .want = "&lt;SCRIPT&gt;" },
        .{ .src = "{{ \"Hi \" ~ name }}", .want = "Hi &lt;script&gt;" },
        .{ .src = "{{ name|replace(\"s\", \"S\") }}", .want = "&lt;Script&gt;" },
        .{ .src = "{{ name|truncate(3) }}", .want = "&lt;sc..." },
        .{ .src = "{{ name|safe }}", .want = "<script>" },
    };
    for (cases) |case| {
        const out = try zigmund.renderJinjaString(std.testing.allocator, case.src, &.{
            .{ "name", Value{ .string = "<script>" } },
        });
        defer std.testing.allocator.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
}

test "tojson is safe inside script blocks" {
    const Value = zigmund.JinjaValue;
    const out = try zigmund.renderJinjaString(std.testing.allocator, "{{ data|tojson }}", &.{
        .{ "data", Value{ .string = "</script><script>alert(1)</script>\"" } },
    });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "</script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\\u003c/script\\u003e") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\\\"") != null);
}

fn okHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .ok = true });
}

test "response headers reject CR/LF injection" {
    var response = zigmund.Response.text("x");
    defer response.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidHeaderValue, response.setHeader(std.testing.allocator, "location", "/a\r\nSet-Cookie: x=1"));
    try std.testing.expectError(error.InvalidHeaderValue, response.setHeader(std.testing.allocator, "location", "/a\nx"));
    try std.testing.expectError(error.InvalidHeaderName, response.setHeader(std.testing.allocator, "bad name", "v"));
    try std.testing.expectError(error.InvalidHeaderValue, response.setCookie(std.testing.allocator, "sid", "a; Domain=evil.com", .{}));
    try response.setCookie(std.testing.allocator, "sid", "abc", .{});
    try std.testing.expect(std.mem.indexOf(u8, response.headers.items[0].value, "SameSite=Lax") != null);
}

test "CORS never reflects arbitrary origins with credentials" {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.corsMw(.{ .allowed_origins = &.{"*"}, .allow_credentials = true }));
    try app.get("/me", okHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.requestWithHeaders(.GET, "/me", "", &.{.{ .name = "origin", .value = "https://evil.example" }});
    defer response.deinit(std.testing.allocator);
    try std.testing.expect(!hasHeader(&response, "access-control-allow-origin"));
    try std.testing.expect(!hasHeader(&response, "access-control-allow-credentials"));
}

test "CORS preflight is answered without running the handler" {
    handler_calls.store(0, .monotonic);
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.corsMw(.{ .allowed_origins = &.{"https://app.example"} }));
    try app.options("/items", countingHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.requestWithHeaders(.OPTIONS, "/items", "", &.{
        .{ .name = "origin", .value = "https://app.example" },
        .{ .name = "access-control-request-method", .value = "POST" },
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.no_content, response.status);
    try std.testing.expect(hasHeader(&response, "access-control-allow-methods"));
    try std.testing.expectEqual(@as(u32, 0), handler_calls.load(.monotonic));
}

test "slash redirect never produces a scheme-relative Location" {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.get("/{slug}", okHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.get("//evil.com/");
    defer response.deinit(std.testing.allocator);
    for (response.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "location")) {
            try std.testing.expect(!std.mem.startsWith(u8, h.value, "//"));
        }
    }
}

test "malicious request ids are not reflected" {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.get("/", okHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.requestWithHeaders(.GET, "/", "", &.{.{ .name = "x-request-id", .value = "abc\" injected {json}" }});
    defer response.deinit(std.testing.allocator);
    for (response.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "x-request-id")) {
            try std.testing.expect(std.mem.indexOf(u8, h.value, "injected") == null);
        }
    }
}

test "security headers middleware sets OWASP baseline and respects overrides" {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "t", .version = "1" });
    defer app.deinit();
    try app.addMiddleware(zigmund.securityHeadersMw(std.testing.allocator, .{
        .content_security_policy = "default-src 'self'",
    }));
    try app.get("/", okHandler, .{});
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    defer client.deinit();
    var response = try client.get("/");
    defer response.deinit(std.testing.allocator);
    const expected = [_][]const u8{ "strict-transport-security", "x-content-type-options", "x-frame-options", "referrer-policy", "content-security-policy", "cross-origin-opener-policy" };
    for (expected) |name| try std.testing.expect(hasHeader(&response, name));
}
