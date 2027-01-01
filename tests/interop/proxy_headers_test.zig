const std = @import("std");
const zigmund = @import("zigmund");

test "proxy extraction handles missing forwarded headers" {
    var req = try zigmund.Request.initSynthetic(std.testing.allocator, .GET, "/", "");
    defer req.deinit();

    const info = zigmund.runtime.extractProxyInfo(&req);
    try std.testing.expect(info.client_ip == null);
    try std.testing.expect(info.proto == null);
}

test "proxy extraction can be disabled by server config" {
    const headers = [_]std.http.Header{
        .{ .name = "x-forwarded-for", .value = "203.0.113.1" },
        .{ .name = "x-forwarded-proto", .value = "https" },
    };

    var req = try zigmund.Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();

    const disabled = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = false,
    });
    try std.testing.expect(disabled.client_ip == null);
    try std.testing.expect(disabled.proto == null);

    const enabled = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
    });
    try std.testing.expectEqualStrings("203.0.113.1", enabled.client_ip.?);
    try std.testing.expectEqualStrings("https", enabled.proto.?);
}

test "proxy extraction enforces trusted proxy cidr allowlist" {
    const headers = [_]std.http.Header{
        .{ .name = "x-forwarded-for", .value = "203.0.113.9, 198.51.100.44" },
        .{ .name = "x-forwarded-proto", .value = "https" },
    };

    var req = try zigmund.Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();
    req.setPeerAddress(.{ .ip4 = .{ .bytes = .{ 198, 51, 100, 44 }, .port = 18080 } });

    const denied = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"10.0.0.0/8"},
    });
    try std.testing.expect(denied.client_ip == null);
    try std.testing.expect(denied.proto == null);

    const allowed = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"198.51.100.0/24"},
    });
    try std.testing.expectEqualStrings("203.0.113.9", allowed.client_ip.?);
    try std.testing.expectEqualStrings("https", allowed.proto.?);
}

test "proxy extraction supports ipv6 trusted proxy cidr allowlist" {
    const headers = [_]std.http.Header{
        .{ .name = "x-forwarded-for", .value = "2001:db8::9, 2001:db8::44" },
        .{ .name = "x-forwarded-proto", .value = "https" },
    };

    var req = try zigmund.Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();
    req.setPeerAddress(try std.Io.net.IpAddress.parse("2001:db8::44", 18080));

    const denied = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"2001:db9::/64"},
    });
    try std.testing.expect(denied.client_ip == null);
    try std.testing.expect(denied.proto == null);

    const allowed = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"2001:db8::/64"},
    });
    try std.testing.expectEqualStrings("2001:db8::9", allowed.client_ip.?);
    try std.testing.expectEqualStrings("https", allowed.proto.?);
}

test "proxy extraction supports RFC forwarded header fields" {
    const headers = [_]std.http.Header{
        .{ .name = "forwarded", .value = "for=203.0.113.9;proto=https;host=api.example.com, for=198.51.100.44;proto=http" },
    };

    var req = try zigmund.Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();

    const info = zigmund.runtime.extractProxyInfo(&req);
    try std.testing.expectEqualStrings("203.0.113.9", info.client_ip.?);
    try std.testing.expectEqualStrings("https", info.proto.?);
    try std.testing.expectEqualStrings("api.example.com", info.host.?);
}

test "proxy extraction supports independent forwarded and x-forwarded trust policy" {
    const headers = [_]std.http.Header{
        .{ .name = "forwarded", .value = "for=203.0.113.9;proto=https;host=api.example.com" },
        .{ .name = "x-forwarded-for", .value = "198.51.100.44" },
        .{ .name = "x-forwarded-proto", .value = "http" },
        .{ .name = "x-forwarded-host", .value = "edge.example.net" },
    };

    var req = try zigmund.Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();

    const trust_x_only = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_forwarded_header = false,
        .trusted_proxy_x_forwarded_headers = true,
    });
    try std.testing.expectEqualStrings("198.51.100.44", trust_x_only.client_ip.?);
    try std.testing.expectEqualStrings("http", trust_x_only.proto.?);
    try std.testing.expectEqualStrings("edge.example.net", trust_x_only.host.?);

    const trust_forwarded_only = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_forwarded_header = true,
        .trusted_proxy_x_forwarded_headers = false,
    });
    try std.testing.expectEqualStrings("203.0.113.9", trust_forwarded_only.client_ip.?);
    try std.testing.expectEqualStrings("https", trust_forwarded_only.proto.?);
    try std.testing.expectEqualStrings("api.example.com", trust_forwarded_only.host.?);
}

test "proxy extraction applies trust policy to forwarded headers" {
    const headers = [_]std.http.Header{
        .{ .name = "forwarded", .value = "for=203.0.113.9;proto=https" },
    };

    var req = try zigmund.Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();
    req.setPeerAddress(.{ .ip4 = .{ .bytes = .{ 198, 51, 100, 44 }, .port = 18080 } });

    const denied = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"10.0.0.0/8"},
    });
    try std.testing.expect(denied.client_ip == null);
    try std.testing.expect(denied.proto == null);

    const allowed = zigmund.runtime.extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"198.51.100.0/24"},
    });
    try std.testing.expectEqualStrings("203.0.113.9", allowed.client_ip.?);
    try std.testing.expectEqualStrings("https", allowed.proto.?);
}
