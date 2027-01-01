const std = @import("std");
const ServerConfig = @import("config.zig").ServerConfig;
const Request = @import("../http/request.zig").Request;

pub const ProxyInfo = struct {
    client_ip: ?[]const u8 = null,
    proto: ?[]const u8 = null,
    host: ?[]const u8 = null,
};

const ProxyHeaderTrust = struct {
    forwarded: bool = true,
    x_forwarded: bool = true,
};

pub fn extractProxyInfo(req: *const Request) ProxyInfo {
    return extractProxyInfoWithTrust(req, .{});
}

pub fn extractProxyInfoWithConfig(req: *const Request, cfg: ServerConfig) ProxyInfo {
    if (!shouldTrustProxyHeaders(req, cfg)) return .{};
    var info = extractProxyInfoWithTrust(req, .{
        .forwarded = cfg.trusted_proxy_forwarded_header,
        .x_forwarded = cfg.trusted_proxy_x_forwarded_headers,
    });
    // With an explicit proxy allowlist, the client is the right-most
    // X-Forwarded-For hop that is *not* a trusted proxy. The left-most value
    // is fully client-controlled and must not be used for trust decisions.
    if (cfg.trusted_proxy_cidrs.len != 0 and cfg.trusted_proxy_x_forwarded_headers) {
        if (rightmostUntrustedHop(req.header("x-forwarded-for"), cfg.trusted_proxy_cidrs)) |hop| {
            if (req.header("forwarded") == null or !cfg.trusted_proxy_forwarded_header) info.client_ip = hop;
        }
    }
    return info;
}

fn rightmostUntrustedHop(raw: ?[]const u8, cidrs: []const []const u8) ?[]const u8 {
    const value = raw orelse return null;
    var end: usize = value.len;
    var last_seen: ?[]const u8 = null;
    while (end > 0) {
        const start = if (std.mem.lastIndexOfScalar(u8, value[0..end], ',')) |idx| idx + 1 else 0;
        const hop = std.mem.trim(u8, value[start..end], " \t");
        if (hop.len != 0) {
            last_seen = hop;
            const parsed = std.Io.net.IpAddress.parse(hop, 0) catch return hop;
            if (!addressInCidrs(parsed, cidrs)) return hop;
        }
        if (start == 0) break;
        end = start - 1;
    }
    return last_seen;
}

fn extractProxyInfoWithTrust(req: *const Request, trust: ProxyHeaderTrust) ProxyInfo {
    var out: ProxyInfo = .{};

    if (trust.forwarded) {
        const forwarded = parseForwardedHeader(req.header("forwarded"));
        out.client_ip = forwarded.client_ip;
        out.proto = forwarded.proto;
        out.host = forwarded.host;
    }

    if (trust.x_forwarded) {
        if (out.client_ip == null) out.client_ip = firstValue(req.header("x-forwarded-for"));
        if (out.proto == null) out.proto = firstValue(req.header("x-forwarded-proto"));
        if (out.host == null) out.host = firstValue(req.header("x-forwarded-host"));
    }

    return out;
}

fn shouldTrustProxyHeaders(req: *const Request, cfg: ServerConfig) bool {
    if (!cfg.trusted_proxy_headers) return false;
    if (cfg.trusted_proxy_cidrs.len == 0) return true;

    const peer = req.peerAddress() orelse return false;
    return addressInCidrs(peer, cfg.trusted_proxy_cidrs);
}

fn addressInCidrs(address: std.Io.net.IpAddress, cidrs: []const []const u8) bool {
    for (cidrs) |raw_cidr| {
        if (addressInCidr(address, raw_cidr)) return true;
    }
    return false;
}

fn addressInCidr(address: std.Io.net.IpAddress, raw_cidr: []const u8) bool {
    const cidr = std.mem.trim(u8, raw_cidr, " \t");
    if (cidr.len == 0) return false;

    const slash = std.mem.indexOfScalar(u8, cidr, '/');
    const ip_text = std.mem.trim(u8, cidr[0 .. slash orelse cidr.len], " \t");
    if (ip_text.len == 0) return false;

    const network = std.Io.net.IpAddress.parse(ip_text, 0) catch return false;

    return switch (address) {
        .ip4 => |addr4| blk: {
            if (network != .ip4) break :blk false;
            const prefix_bits = parsePrefixBits(cidr, slash, 32) orelse break :blk false;
            if (prefix_bits > 32) break :blk false;
            break :blk prefixBitsMatch(addr4.bytes[0..], network.ip4.bytes[0..], prefix_bits);
        },
        .ip6 => |addr6| blk: {
            if (network != .ip6) break :blk false;
            const prefix_bits = parsePrefixBits(cidr, slash, 128) orelse break :blk false;
            if (prefix_bits > 128) break :blk false;
            break :blk prefixBitsMatch(addr6.bytes[0..], network.ip6.bytes[0..], prefix_bits);
        },
    };
}

fn parsePrefixBits(cidr: []const u8, slash: ?usize, default_value: usize) ?usize {
    if (slash == null) return default_value;
    const raw = std.mem.trim(u8, cidr[slash.? + 1 ..], " \t");
    if (raw.len == 0) return null;
    return std.fmt.parseInt(usize, raw, 10) catch null;
}

fn prefixBitsMatch(address_bytes: []const u8, network_bytes: []const u8, prefix_bits: usize) bool {
    const full_bytes = prefix_bits / 8;
    const partial_bits = prefix_bits % 8;

    if (full_bytes > address_bytes.len or full_bytes > network_bytes.len) return false;
    if (!std.mem.eql(u8, address_bytes[0..full_bytes], network_bytes[0..full_bytes])) return false;
    if (partial_bits == 0) return true;

    if (full_bytes >= address_bytes.len or full_bytes >= network_bytes.len) return false;

    const shift: u3 = @intCast(8 - partial_bits);
    const mask: u8 = @as(u8, 0xff) << shift;
    return (address_bytes[full_bytes] & mask) == (network_bytes[full_bytes] & mask);
}

fn firstValue(raw: ?[]const u8) ?[]const u8 {
    const value = raw orelse return null;
    if (std.mem.indexOfScalar(u8, value, ',')) |idx| {
        return std.mem.trim(u8, value[0..idx], " \t");
    }
    return std.mem.trim(u8, value, " \t");
}

fn parseForwardedHeader(raw: ?[]const u8) ProxyInfo {
    const value = raw orelse return .{};
    const element = firstForwardedElement(value) orelse return .{};

    var out: ProxyInfo = .{};
    var it = std.mem.splitScalar(u8, element, ';');
    while (it.next()) |part| {
        const token = std.mem.trim(u8, part, " \t");
        if (token.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, token, '=') orelse continue;
        const key = std.mem.trim(u8, token[0..eq], " \t");
        const raw_value = std.mem.trim(u8, token[eq + 1 ..], " \t");
        const parsed_value = trimOptionalQuotes(raw_value);
        if (parsed_value.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(key, "for")) {
            out.client_ip = normalizeForwardedFor(parsed_value);
        } else if (std.ascii.eqlIgnoreCase(key, "proto")) {
            out.proto = parsed_value;
        } else if (std.ascii.eqlIgnoreCase(key, "host")) {
            out.host = parsed_value;
        }
    }

    return out;
}

fn firstForwardedElement(raw: []const u8) ?[]const u8 {
    var in_quotes = false;
    var idx: usize = 0;
    while (idx < raw.len) : (idx += 1) {
        const ch = raw[idx];
        if (ch == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (ch == ',' and !in_quotes) {
            return std.mem.trim(u8, raw[0..idx], " \t");
        }
    }
    return std.mem.trim(u8, raw, " \t");
}

fn trimOptionalQuotes(value: []const u8) []const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        return value[1 .. value.len - 1];
    }
    return value;
}

fn normalizeForwardedFor(value: []const u8) ?[]const u8 {
    const candidate = std.mem.trim(u8, value, " \t");
    if (candidate.len == 0) return null;

    if (candidate[0] == '[') {
        const end = std.mem.indexOfScalar(u8, candidate, ']') orelse return candidate;
        if (end <= 1) return null;
        return candidate[1..end];
    }

    // Strip optional host:port for IPv4 values.
    if (std.mem.indexOfScalar(u8, candidate, ':')) |colon_idx| {
        if (std.mem.indexOfScalar(u8, candidate, '.')) |_| {
            return candidate[0..colon_idx];
        }
    }

    return candidate;
}

test "extract first forwarded value" {
    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/", "");
    defer req.deinit();
    // synthetic requests do not have raw headers; this validates null behavior.
    const info = extractProxyInfo(&req);
    try std.testing.expect(info.client_ip == null);
}

test "forwarded header extraction supports for/proto and precedence over x-forwarded headers" {
    const headers = [_]std.http.Header{
        .{ .name = "forwarded", .value = "for=203.0.113.43;proto=https;host=api.example.com, for=198.51.100.17;proto=http" },
        .{ .name = "x-forwarded-for", .value = "198.51.100.10" },
        .{ .name = "x-forwarded-proto", .value = "http" },
        .{ .name = "x-forwarded-host", .value = "edge.example.net" },
    };

    var req = try Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();

    const info = extractProxyInfo(&req);
    try std.testing.expectEqualStrings("203.0.113.43", info.client_ip.?);
    try std.testing.expectEqualStrings("https", info.proto.?);
    try std.testing.expectEqualStrings("api.example.com", info.host.?);
}

test "proxy extraction supports independent trust toggles for forwarded and x-forwarded header families" {
    const headers = [_]std.http.Header{
        .{ .name = "forwarded", .value = "for=203.0.113.43;proto=https;host=api.example.com" },
        .{ .name = "x-forwarded-for", .value = "198.51.100.10" },
        .{ .name = "x-forwarded-proto", .value = "http" },
        .{ .name = "x-forwarded-host", .value = "edge.example.net" },
    };

    var req = try Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();

    const forwarded_disabled = extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_forwarded_header = false,
        .trusted_proxy_x_forwarded_headers = true,
    });
    try std.testing.expectEqualStrings("198.51.100.10", forwarded_disabled.client_ip.?);
    try std.testing.expectEqualStrings("http", forwarded_disabled.proto.?);
    try std.testing.expectEqualStrings("edge.example.net", forwarded_disabled.host.?);

    const x_forwarded_disabled = extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_forwarded_header = true,
        .trusted_proxy_x_forwarded_headers = false,
    });
    try std.testing.expectEqualStrings("203.0.113.43", x_forwarded_disabled.client_ip.?);
    try std.testing.expectEqualStrings("https", x_forwarded_disabled.proto.?);
    try std.testing.expectEqualStrings("api.example.com", x_forwarded_disabled.host.?);

    const all_disabled = extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_forwarded_header = false,
        .trusted_proxy_x_forwarded_headers = false,
    });
    try std.testing.expect(all_disabled.client_ip == null);
    try std.testing.expect(all_disabled.proto == null);
    try std.testing.expect(all_disabled.host == null);
}

test "forwarded header extraction handles quoted bracketed ipv6 and port" {
    const headers = [_]std.http.Header{
        .{ .name = "forwarded", .value = "for=\"[2001:db8:cafe::17]:4711\";proto=\"https\"" },
    };

    var req = try Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();

    const info = extractProxyInfo(&req);
    try std.testing.expectEqualStrings("2001:db8:cafe::17", info.client_ip.?);
    try std.testing.expectEqualStrings("https", info.proto.?);
}

test "cidr trust accepts only allowed peer ranges" {
    const headers = [_]std.http.Header{
        .{ .name = "x-forwarded-for", .value = "203.0.113.10" },
        .{ .name = "x-forwarded-proto", .value = "https" },
    };

    var req = try Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();

    req.setPeerAddress(.{ .ip4 = .{ .bytes = .{ 198, 51, 100, 7 }, .port = 44321 } });

    const denied = extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"10.0.0.0/8"},
    });
    try std.testing.expect(denied.client_ip == null);
    try std.testing.expect(denied.proto == null);

    const allowed = extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"198.51.100.0/24"},
    });
    try std.testing.expectEqualStrings("203.0.113.10", allowed.client_ip.?);
    try std.testing.expectEqualStrings("https", allowed.proto.?);
}

test "cidr trust supports ipv6 peers and exact host matching" {
    const headers = [_]std.http.Header{
        .{ .name = "x-forwarded-for", .value = "2001:db8::1234" },
        .{ .name = "x-forwarded-proto", .value = "https" },
    };

    var req = try Request.initSyntheticWithHeaders(std.testing.allocator, .GET, "/", "", &headers);
    defer req.deinit();

    req.setPeerAddress(try std.Io.net.IpAddress.parse("2001:db8::42", 443));

    const allowed_cidr = extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"2001:db8::/64"},
    });
    try std.testing.expectEqualStrings("2001:db8::1234", allowed_cidr.client_ip.?);
    try std.testing.expectEqualStrings("https", allowed_cidr.proto.?);

    const denied_cidr = extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"2001:db9::/64"},
    });
    try std.testing.expect(denied_cidr.client_ip == null);
    try std.testing.expect(denied_cidr.proto == null);

    const allowed_exact = extractProxyInfoWithConfig(&req, .{
        .trusted_proxy_headers = true,
        .trusted_proxy_cidrs = &.{"2001:db8::42"},
    });
    try std.testing.expectEqualStrings("2001:db8::1234", allowed_exact.client_ip.?);
}
