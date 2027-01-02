const std = @import("std");
const zigmund = @import("zigmund");
const tnet = zigmund.testing.net;
const jwt = zigmund.jwt;

// Throwaway 2048-bit RSA test key (the private half was discarded after signing).
// Payload: sub=svc-1, iss=https://idp.test, aud=api://orders, exp=2000000000,
// scp=["orders:read","orders:write"].
const rsa_jwks = "{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"rsa1\",\"use\":\"sig\",\"n\":\"oNzOkKX80YRQ0Pf6P25mllsiljWcttwMp9V1SiAW9FR1OsNWo3wKqhj7GS-HtgFl2lgreeoEupd8PEklOshcC2srDR85oIVo_PisdEczfi5WLVxr9_U432ZA7aMX7eVqq0Od_4NeDGLIlWFrjpFCuYXKBTYSZsYjOnaDW-U4ladoQ2GklwWSbR3BowvJ-8ANDQQ4sB-QPgrsIXeq94wVBI6p2CKUh5aoKRWkOe7_vPliGWopdJAgpOvJmUHy6b1cGVsEgu2WqclpqfgPK0hmdI6wLOAbGworwc4qSDNLYRdRHmMQINVYk-Ge1EN8uQiemw37yNd_EFMHncdh6jn-fw\",\"e\":\"AQAB\"}]}";
const rs256_token = "eyJhbGciOiJSUzI1NiIsImtpZCI6InJzYTEiLCJ0eXAiOiJKV1QifQ.eyJzdWIiOiJzdmMtMSIsImlzcyI6Imh0dHBzOi8vaWRwLnRlc3QiLCJhdWQiOiJhcGk6Ly9vcmRlcnMiLCJleHAiOjIwMDAwMDAwMDAsInNjcCI6WyJvcmRlcnM6cmVhZCIsIm9yZGVyczp3cml0ZSJdfQ.OnSVHVRi8fww_MLvePGrgaA3P4JGQaoN3zzeAorn1wYwLMs5RBwJ2QhsvnNIh2SsovAQMV2rc9gVyxT4D2SYwvjMEmhlSfyzvOzWvJoMV2KvP1BXh_T03c1U-9MCAzpfPy8L6ijmnUq2OfrmFbbx5ah8iYTY5voHRVwVaNAf3ZZzbix3DsZrkvS-wlztk9oAuaDV7Vah8-PjugGQL1RsnqywEREQhSlIXRCfKv7jv4OMP2eNUeu3MIiRrEPPsDqVniqYBJT4bZlL5_3Uzhc2u-CkZ4G29i-LPByCoMWwmXUlBzazVU7qHAft-3w_dZAG2WDrb5o5W1zC669loMzZWw";
const ps256_token = "eyJhbGciOiJQUzI1NiIsImtpZCI6InJzYTEiLCJ0eXAiOiJKV1QifQ.eyJzdWIiOiJzdmMtMSIsImlzcyI6Imh0dHBzOi8vaWRwLnRlc3QiLCJhdWQiOiJhcGk6Ly9vcmRlcnMiLCJleHAiOjIwMDAwMDAwMDAsInNjcCI6WyJvcmRlcnM6cmVhZCIsIm9yZGVyczp3cml0ZSJdfQ.AObIjyGiHGJMyPW9m8_tRYtS9ieJGkMoSYQ44wvNkBFbcbGW4-1lOf4eDjRqHZ1JDfRnU6cLzkzJGXewsvjidC4X_aX_ApcA5GdQyx7d6KOk1Q1QMQcD310uq3zTY58Tsq8xhOKbsawBdiwM0WZqEKSyLAgGdRvAwU9EH8KCcC5IVmPpO9__Qp8-pXm47kj5PjuzDOtnRy1iyTpgVK-1BdfMMEY5RHFQWWhKy6qdjDRMIoAQe5nNwKPtpHRDe-xsIbBfLTfJxIEwaEK_rk7xLCKiswjO-qVdu5BqMbNtzubc1QSJSrEuihUJtwCLxuM9joiN2K2CPyAXQmdhzFBqYA";
const now_s: i64 = 1_900_000_000;

test "RS256 and PS256 tokens verify against an RSA JWK" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var set = try jwt.KeySet.parse(std.testing.allocator, rsa_jwks);
    defer set.deinit();
    try std.testing.expectEqual(1, set.keys.len);

    const opts: jwt.VerifyOptions = .{ .validation = .{
        .current_time_seconds = now_s,
        .issuer = "https://idp.test",
        .audience = "api://orders",
    } };
    const claims = try set.verify(a, rs256_token, opts);
    try std.testing.expectEqualStrings("svc-1", claims.object.get("sub").?.string);
    _ = try set.verify(a, ps256_token, opts);

    // A PSS signature is not accepted under an RS256 header.
    const rs_header = rs256_token[0..std.mem.indexOfScalar(u8, rs256_token, '.').?];
    const swapped = try a.print("{s}{s}", .{ rs_header, ps256_token[std.mem.indexOfScalar(u8, ps256_token, '.').?..] });
    try std.testing.expectError(error.JwtSignatureMismatch, set.verify(a, swapped, opts));

    try std.testing.expectError(error.JwtAudienceMismatch, set.verify(a, rs256_token, .{ .validation = .{
        .current_time_seconds = now_s,
        .audience = "api://billing",
    } }));
    try std.testing.expectError(error.JwtUnsupportedAlgorithm, set.verify(a, rs256_token, .{
        .validation = .{ .current_time_seconds = now_s },
        .algorithms = &.{.ES256},
    }));
}

// ---- identity provider serving discovery + JWKS ----------------------------

var idp_issuer_buf: [64]u8 = undefined;
var idp_issuer: []const u8 = "";
var jwks_hits: std.atomic.Value(u32) = .init(0);

fn discoveryHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    const jwks_uri = try allocator.print("{s}/jwks", .{idp_issuer});
    return zigmund.Response.json(allocator, .{ .issuer = idp_issuer, .jwks_uri = jwks_uri });
}

fn jwksHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    _ = jwks_hits.fetchAdd(1, .monotonic);
    return zigmund.Response.json(allocator, std.json.parseFromSliceLeaky(std.json.Value, allocator, rsa_jwks, .{}) catch unreachable);
}

const ServeCtx = struct { app: *zigmund.App, cfg: zigmund.ServerConfig };
fn serveThread(ctx: *ServeCtx) void {
    ctx.app.serve(ctx.cfg) catch |err| std.log.err("serve failed: {s}", .{@errorName(err)});
}

fn startIdp(app: *zigmund.App, ctx: *ServeCtx, port: u16) !std.Thread {
    ctx.* = .{ .app = app, .cfg = .{
        .host = "127.0.0.1",
        .port = port,
        .accept_poll_interval_ms = 10,
        .install_signal_handlers = false,
        .shutdown_grace_period_ms = 100,
    } };
    const thread = try std.Thread.spawn(.{}, serveThread, .{ctx});
    var probe = try tnet.connectWithRetry(try tnet.address("127.0.0.1", port));
    probe.close();
    return thread;
}

var bearer: jwt.JwtBearer = undefined;

fn currentUser(req: *zigmund.Request, allocator: std.mem.Allocator) !?[]const u8 {
    _ = allocator;
    const principal = (try bearer.authenticate(req)) orelse return null;
    return principal.subject;
}

fn ordersHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{ .subject = req.dependency("zigmund.auth.subject") orelse "" });
}

test "JwtBearer with OIDC discovery protects routes and enforces token scopes" {
    jwks_hits.store(0, .monotonic);
    const port = try tnet.reservePort();
    idp_issuer = try std.fmt.bufPrint(&idp_issuer_buf, "http://127.0.0.1:{d}", .{port});

    var idp = try zigmund.App.init(std.heap.smp_allocator, .{ .title = "idp", .version = "1" });
    defer idp.deinit();
    try idp.get("/.well-known/openid-configuration", discoveryHandler, .{});
    try idp.get("/jwks", jwksHandler, .{});
    var ctx: ServeCtx = undefined;
    const thread = try startIdp(&idp, &ctx, port);
    defer {
        idp.requestShutdown();
        thread.join();
    }

    var keys = try jwt.RemoteKeySet.fromIssuer(std.heap.smp_allocator, idp_issuer, .{});
    defer keys.deinit();
    try keys.refresh();
    try std.testing.expectEqual(1, jwks_hits.load(.monotonic));

    bearer = .{
        .keys = .{ .remote = &keys },
        .validation = .{ .current_time_seconds = now_s, .issuer = "https://idp.test", .audience = "api://orders" },
    };

    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "api", .version = "1" });
    defer app.deinit();
    try app.addDependency("user", currentUser);
    try app.get("/orders", ordersHandler, .{ .dependencies = &.{.{ .name = "user", .scopes = &.{"orders:read"} }} });
    try app.get("/admin", ordersHandler, .{ .dependencies = &.{.{ .name = "user", .scopes = &.{"orders:admin"} }} });

    var client = zigmund.TestClient.init(std.testing.allocator, &app);

    var missing = try client.get("/orders");
    defer missing.deinit(std.testing.allocator);
    try std.testing.expectEqual(.unauthorized, missing.status);

    const auth_header = "Bearer " ++ rs256_token;
    var ok = try client.requestWithHeaders(.GET, "/orders", "", &.{.{ .name = "authorization", .value = auth_header }});
    defer ok.deinit(std.testing.allocator);
    try std.testing.expectEqual(.ok, ok.status);
    try std.testing.expect(std.mem.indexOf(u8, ok.body, "\"subject\":\"svc-1\"") != null);

    var forbidden = try client.requestWithHeaders(.GET, "/admin", "", &.{.{ .name = "authorization", .value = auth_header }});
    defer forbidden.deinit(std.testing.allocator);
    try std.testing.expectEqual(.forbidden, forbidden.status);

    var garbage = try client.requestWithHeaders(.GET, "/orders", "", &.{.{ .name = "authorization", .value = "Bearer a.b.c" }});
    defer garbage.deinit(std.testing.allocator);
    try std.testing.expectEqual(.unauthorized, garbage.status);

    // An unknown kid forces at most one (rate-limited) refresh, not one per request.
    const unknown_kid = comptime "Bearer eyJhbGciOiJSUzI1NiIsImtpZCI6Im5vcGUifQ" ++ rs256_token[(std.mem.indexOfScalar(u8, rs256_token, '.') orelse unreachable)..];
    const hits_before = jwks_hits.load(.monotonic);
    for (0..3) |_| {
        var r = try client.requestWithHeaders(.GET, "/orders", "", &.{.{ .name = "authorization", .value = unknown_kid }});
        defer r.deinit(std.testing.allocator);
        try std.testing.expectEqual(.unauthorized, r.status);
    }
    try std.testing.expect(jwks_hits.load(.monotonic) - hits_before <= 1);
}

test "OIDC discovery requires an exact issuer match" {
    const port = try tnet.reservePort();
    idp_issuer = try std.fmt.bufPrint(&idp_issuer_buf, "http://127.0.0.1:{d}", .{port});
    var idp = try zigmund.App.init(std.heap.smp_allocator, .{ .title = "idp", .version = "1" });
    defer idp.deinit();
    try idp.get("/.well-known/openid-configuration", discoveryHandler, .{});
    var ctx: ServeCtx = undefined;
    const thread = try startIdp(&idp, &ctx, port);
    defer {
        idp.requestShutdown();
        thread.join();
    }

    // The document says "X" but we asked for "X/": not an exact match.
    var slash_buf: [80]u8 = undefined;
    const with_slash = try std.fmt.bufPrint(&slash_buf, "{s}/", .{idp_issuer});
    try std.testing.expectError(error.OidcIssuerMismatch, jwt.RemoteKeySet.fromIssuer(std.heap.smp_allocator, with_slash, .{}));
}

var lax_bearer: jwt.JwtBearer = undefined;
fn laxUser(req: *zigmund.Request, allocator: std.mem.Allocator) !?[]const u8 {
    _ = allocator;
    const principal = (try lax_bearer.authenticate(req)) orelse return null;
    return principal.subject;
}

test "JwtBearer refuses to run without issuer and audience checks" {
    var set = try jwt.KeySet.parse(std.testing.allocator, rsa_jwks);
    defer set.deinit();
    lax_bearer = .{ .keys = .{ .static = &set }, .validation = .{ .current_time_seconds = now_s } };

    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "api", .version = "1" });
    defer app.deinit();
    try app.addDependency("user", laxUser);
    try app.get("/orders", ordersHandler, .{ .dependencies = &.{.{ .name = "user" }} });
    var client = zigmund.TestClient.init(std.testing.allocator, &app);

    // A validly signed token is still rejected: the bearer is misconfigured.
    var res = try client.requestWithHeaders(.GET, "/orders", "", &.{.{ .name = "authorization", .value = "Bearer " ++ rs256_token }});
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqual(.unauthorized, res.status);

    lax_bearer.allow_any_issuer = true;
    lax_bearer.allow_any_audience = true;
    var ok = try client.requestWithHeaders(.GET, "/orders", "", &.{.{ .name = "authorization", .value = "Bearer " ++ rs256_token }});
    defer ok.deinit(std.testing.allocator);
    try std.testing.expectEqual(.ok, ok.status);
}
