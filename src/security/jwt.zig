//! Asymmetric JWT verification: JWKS key sets, remote key caching and
//! OpenID Connect discovery.
//!
//! Identity providers (Okta, Entra ID, Auth0, Keycloak, Google, Cognito)
//! sign access tokens with RS256, PS256, ES256 or EdDSA and publish their
//! public keys as a JSON Web Key Set. This module verifies such tokens with
//! the Zig standard library's RSA, ECDSA and Ed25519 implementations.
//!
//! ```zig
//! var keys = try zigmund.jwt.RemoteKeySet.fromIssuer(allocator, "https://login.example.com/", .{});
//! defer keys.deinit();
//! const auth = zigmund.jwt.JwtBearer{
//!     .keys = .{ .remote = &keys },
//!     .validation = .{ .issuer = "https://login.example.com/", .audience = "api://orders" },
//! };
//!
//! fn currentUser(req: *zigmund.Request, _: std.mem.Allocator) !?zigmund.jwt.Principal {
//!     return auth.authenticate(req);
//! }
//! ```
//!
//! Security properties:
//! * The token's `alg` must be in `VerifyOptions.algorithms` (asymmetric
//!   algorithms only: `none` and HMAC are never accepted, which rules out
//!   algorithm-confusion attacks against public keys).
//! * A key is used only for algorithms matching its type, its `alg` (when the
//!   JWK declares one) and its `use` (when present, it must be `sig`).
//! * RSA keys must be 2048, 3072 or 4096 bits (RFC 7518 §3.3 minimum 2048).
//! * Registered claims (`exp`, `nbf`, `iss`, `aud`, scopes) are checked with
//!   the same rules as `validateHs256JwtToken`.
const std = @import("std");
const zio = @import("../runtime/io.zig");
const security = @import("mod.zig");
const authz = @import("authz.zig");
const Request = @import("../http/request.zig").Request;
const http_client = @import("../integrations/http_client.zig");

const rsa = std.crypto.Certificate.rsa;
const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const EcdsaP384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;
const Ed25519 = std.crypto.sign.Ed25519;
const b64 = std.base64.url_safe_no_pad;

pub const Algorithm = enum {
    RS256,
    RS384,
    RS512,
    PS256,
    PS384,
    PS512,
    ES256,
    ES384,
    EdDSA,

    pub fn fromString(name: []const u8) ?Algorithm {
        return std.meta.stringToEnum(Algorithm, name);
    }
};

/// Algorithms accepted by default. Covers what mainstream identity providers issue.
pub const default_algorithms = [_]Algorithm{ .RS256, .RS384, .RS512, .PS256, .PS384, .PS512, .ES256, .ES384, .EdDSA };

pub const Error = error{
    InvalidJwt,
    JwtUnsupportedAlgorithm,
    JwtHeaderTooLarge,
    JwtPayloadTooLarge,
    /// No key in the set matches the token's `kid` and algorithm.
    JwtUnknownKey,
    JwtSignatureMismatch,
    JwtExpired,
    JwtNotYetValid,
    JwtIssuerMismatch,
    JwtAudienceMismatch,
    JwtScopeMismatch,
    JwtMissingExpiration,
    OutOfMemory,
};

pub const KeySetError = error{ InvalidJwks, OutOfMemory };

const KeyMaterial = union(enum) {
    rsa: struct { key: rsa.PublicKey, modulus_len: usize },
    p256: EcdsaP256.PublicKey,
    p384: EcdsaP384.PublicKey,
    ed25519: Ed25519.PublicKey,
};

pub const Key = struct {
    kid: ?[]const u8,
    alg: ?Algorithm,
    material: KeyMaterial,

    fn supports(self: *const Key, alg: Algorithm) bool {
        if (self.alg) |declared| if (declared != alg) return false;
        return switch (alg) {
            .RS256, .RS384, .RS512, .PS256, .PS384, .PS512 => self.material == .rsa,
            .ES256 => self.material == .p256,
            .ES384 => self.material == .p384,
            .EdDSA => self.material == .ed25519,
        };
    }
};

/// A parsed JSON Web Key Set (RFC 7517). Keys that are not usable for
/// signature verification (encryption keys, symmetric `oct` keys, unknown
/// curves, undersized RSA moduli) are skipped rather than rejected, so one
/// odd key in a provider's set does not break verification with the others.
pub const KeySet = struct {
    arena: std.heap.ArenaAllocator,
    keys: []const Key,

    pub fn parse(allocator: std.mem.Allocator, jwks_json: []const u8) KeySetError!KeySet {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const root = std.json.parseFromSliceLeaky(std.json.Value, a, jwks_json, .{}) catch return error.InvalidJwks;
        if (root != .object) return error.InvalidJwks;
        const keys_value = root.object.get("keys") orelse return error.InvalidJwks;
        if (keys_value != .array) return error.InvalidJwks;

        var keys: std.ArrayList(Key) = .empty;
        for (keys_value.array.items) |jwk| {
            if (parseJwk(a, jwk)) |key| {
                try keys.append(a, key);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
        return .{ .arena = arena, .keys = try keys.toOwnedSlice(a) };
    }

    pub fn deinit(self: *KeySet) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Verify `token` against this key set and return its claims (allocated in `arena`).
    pub fn verify(self: *const KeySet, arena: std.mem.Allocator, token: []const u8, options: VerifyOptions) Error!std.json.Value {
        return verifyWithKeys(self.keys, arena, token, options);
    }
};

pub const VerifyOptions = struct {
    validation: security.JwtValidationOptions = .{},
    algorithms: []const Algorithm = &default_algorithms,
    /// Without a `kid`, try at most this many compatible keys.
    max_keys_without_kid: usize = 4,
};

const ParseJwkError = error{ Unsupported, OutOfMemory };

fn parseJwk(a: std.mem.Allocator, jwk: std.json.Value) ParseJwkError!Key {
    if (jwk != .object) return error.Unsupported;
    const kty = stringField(jwk, "kty") orelse return error.Unsupported;
    if (stringField(jwk, "use")) |use| if (!std.mem.eql(u8, use, "sig")) return error.Unsupported;
    if (jwk.object.get("key_ops")) |ops| {
        if (ops != .array) return error.Unsupported;
        var can_verify = false;
        for (ops.array.items) |op| {
            if (op == .string and std.mem.eql(u8, op.string, "verify")) can_verify = true;
        }
        if (!can_verify) return error.Unsupported;
    }

    var alg: ?Algorithm = null;
    if (stringField(jwk, "alg")) |name| alg = Algorithm.fromString(name) orelse return error.Unsupported;
    const kid: ?[]const u8 = if (stringField(jwk, "kid")) |k| try a.dupe(u8, k) else null;

    if (std.mem.eql(u8, kty, "RSA")) {
        var n_buf: [512]u8 = undefined;
        var e_buf: [8]u8 = undefined;
        const n = decodeInto(stringField(jwk, "n") orelse return error.Unsupported, &n_buf) orelse return error.Unsupported;
        const e = decodeInto(stringField(jwk, "e") orelse return error.Unsupported, &e_buf) orelse return error.Unsupported;
        const n_trim = std.mem.trimStart(u8, n, &.{0});
        const e_trim = std.mem.trimStart(u8, e, &.{0});
        const modulus_len = n_trim.len;
        if (modulus_len != 256 and modulus_len != 384 and modulus_len != 512) return error.Unsupported;
        const key = rsa.PublicKey.fromBytes(e_trim, n_trim) catch return error.Unsupported;
        return .{ .kid = kid, .alg = alg, .material = .{ .rsa = .{ .key = key, .modulus_len = modulus_len } } };
    }

    if (std.mem.eql(u8, kty, "EC")) {
        const crv = stringField(jwk, "crv") orelse return error.Unsupported;
        var x_buf: [48]u8 = undefined;
        var y_buf: [48]u8 = undefined;
        const x = decodeInto(stringField(jwk, "x") orelse return error.Unsupported, &x_buf) orelse return error.Unsupported;
        const y = decodeInto(stringField(jwk, "y") orelse return error.Unsupported, &y_buf) orelse return error.Unsupported;
        var sec1: [97]u8 = undefined;
        sec1[0] = 0x04;
        if (std.mem.eql(u8, crv, "P-256")) {
            if (x.len != 32 or y.len != 32) return error.Unsupported;
            @memcpy(sec1[1..33], x);
            @memcpy(sec1[33..65], y);
            const pk = EcdsaP256.PublicKey.fromSec1(sec1[0..65]) catch return error.Unsupported;
            return .{ .kid = kid, .alg = alg, .material = .{ .p256 = pk } };
        }
        if (std.mem.eql(u8, crv, "P-384")) {
            if (x.len != 48 or y.len != 48) return error.Unsupported;
            @memcpy(sec1[1..49], x);
            @memcpy(sec1[49..97], y);
            const pk = EcdsaP384.PublicKey.fromSec1(sec1[0..97]) catch return error.Unsupported;
            return .{ .kid = kid, .alg = alg, .material = .{ .p384 = pk } };
        }
        return error.Unsupported;
    }

    if (std.mem.eql(u8, kty, "OKP")) {
        const crv = stringField(jwk, "crv") orelse return error.Unsupported;
        if (!std.mem.eql(u8, crv, "Ed25519")) return error.Unsupported;
        var x_buf: [32]u8 = undefined;
        const x = decodeInto(stringField(jwk, "x") orelse return error.Unsupported, &x_buf) orelse return error.Unsupported;
        if (x.len != 32) return error.Unsupported;
        const pk = Ed25519.PublicKey.fromBytes(x[0..32].*) catch return error.Unsupported;
        return .{ .kid = kid, .alg = alg, .material = .{ .ed25519 = pk } };
    }

    return error.Unsupported;
}

fn verifyWithKeys(keys: []const Key, arena: std.mem.Allocator, token: []const u8, options: VerifyOptions) Error!std.json.Value {
    const first_dot = std.mem.indexOfScalar(u8, token, '.') orelse return error.InvalidJwt;
    const second_dot = std.mem.indexOfScalarPos(u8, token, first_dot + 1, '.') orelse return error.InvalidJwt;
    if (std.mem.indexOfScalarPos(u8, token, second_dot + 1, '.') != null) return error.InvalidJwt;

    const signing_input = token[0..second_dot];
    var header_buf: [1024]u8 = undefined;
    const header_raw = decodeInto(token[0..first_dot], &header_buf) orelse return error.JwtHeaderTooLarge;
    const header = std.json.parseFromSliceLeaky(std.json.Value, arena, header_raw, .{}) catch return error.InvalidJwt;
    if (header != .object) return error.InvalidJwt;
    // Critical header extensions we don't understand must be rejected (RFC 7515 §4.1.11).
    if (header.object.get("crit") != null) return error.JwtUnsupportedAlgorithm;
    const alg_name = stringField(header, "alg") orelse return error.JwtUnsupportedAlgorithm;
    const alg = Algorithm.fromString(alg_name) orelse return error.JwtUnsupportedAlgorithm;
    if (std.mem.indexOfScalar(Algorithm, options.algorithms, alg) == null) return error.JwtUnsupportedAlgorithm;
    const kid = stringField(header, "kid");
    var sig_buf: [512]u8 = undefined;
    const signature = decodeInto(token[second_dot + 1 ..], &sig_buf) orelse return error.InvalidJwt;

    var tried: usize = 0;
    var matched = false;
    for (keys) |*key| {
        if (!key.supports(alg)) continue;
        if (kid) |want| {
            const have = key.kid orelse continue;
            if (!std.mem.eql(u8, want, have)) continue;
        } else {
            if (tried >= options.max_keys_without_kid) break;
            tried += 1;
        }
        matched = true;
        if (verifySignature(key, alg, signing_input, signature)) {
            const payload_segment = token[first_dot + 1 .. second_dot];
            const payload_len = b64.Decoder.calcSizeForSlice(payload_segment) catch return error.InvalidJwt;
            if (payload_len > 64 * 1024) return error.JwtPayloadTooLarge;
            const payload_raw = try arena.alloc(u8, payload_len);
            b64.Decoder.decode(payload_raw, payload_segment) catch return error.InvalidJwt;
            const claims = std.json.parseFromSliceLeaky(std.json.Value, arena, payload_raw, .{}) catch return error.InvalidJwt;
            if (claims != .object) return error.InvalidJwt;
            security.validateJwtClaims(claims, options.validation) catch |err| return switch (err) {
                error.JwtExpired => error.JwtExpired,
                error.JwtNotYetValid => error.JwtNotYetValid,
                error.JwtIssuerMismatch => error.JwtIssuerMismatch,
                error.JwtAudienceMismatch => error.JwtAudienceMismatch,
                error.JwtScopeMismatch => error.JwtScopeMismatch,
                error.JwtMissingExpiration => error.JwtMissingExpiration,
                else => error.InvalidJwt,
            };
            return claims;
        }
        if (kid != null) break;
    }
    return if (matched) error.JwtSignatureMismatch else error.JwtUnknownKey;
}

fn verifySignature(key: *const Key, alg: Algorithm, msg: []const u8, sig: []const u8) bool {
    switch (key.material) {
        .rsa => |r| {
            if (sig.len != r.modulus_len) return false;
            return switch (r.modulus_len) {
                256 => rsaVerify(256, alg, sig, msg, r.key),
                384 => rsaVerify(384, alg, sig, msg, r.key),
                512 => rsaVerify(512, alg, sig, msg, r.key),
                else => false,
            };
        },
        .p256 => |pk| {
            if (sig.len != EcdsaP256.Signature.encoded_length) return false;
            const s = EcdsaP256.Signature.fromBytes(sig[0..EcdsaP256.Signature.encoded_length].*);
            s.verify(msg, pk) catch return false;
            return true;
        },
        .p384 => |pk| {
            if (sig.len != EcdsaP384.Signature.encoded_length) return false;
            const s = EcdsaP384.Signature.fromBytes(sig[0..EcdsaP384.Signature.encoded_length].*);
            s.verify(msg, pk) catch return false;
            return true;
        },
        .ed25519 => |pk| {
            if (sig.len != Ed25519.Signature.encoded_length) return false;
            const s = Ed25519.Signature.fromBytes(sig[0..Ed25519.Signature.encoded_length].*);
            s.verify(msg, pk) catch return false;
            return true;
        },
    }
}

fn rsaVerify(comptime len: usize, alg: Algorithm, sig: []const u8, msg: []const u8, key: rsa.PublicKey) bool {
    const s: *const [len]u8 = sig[0..len];
    const sha2 = std.crypto.hash.sha2;
    const result = switch (alg) {
        .RS256 => rsa.PKCS1v1_5Signature.verify(len, s, msg, key, sha2.Sha256),
        .RS384 => rsa.PKCS1v1_5Signature.verify(len, s, msg, key, sha2.Sha384),
        .RS512 => rsa.PKCS1v1_5Signature.verify(len, s, msg, key, sha2.Sha512),
        .PS256 => rsa.PSSSignature.verify(len, s, msg, key, sha2.Sha256),
        .PS384 => rsa.PSSSignature.verify(len, s, msg, key, sha2.Sha384),
        .PS512 => rsa.PSSSignature.verify(len, s, msg, key, sha2.Sha512),
        else => return false,
    };
    result catch return false;
    return true;
}

// ---------------------------------------------------------------------------
// Remote key sets
// ---------------------------------------------------------------------------

pub const RemoteOptions = struct {
    /// How long a fetched key set is used before it is refreshed.
    refresh_interval_ms: u64 = 10 * 60 * 1000,
    /// A token with an unknown `kid` forces a refresh (key rotation), but at
    /// most this often, so forged `kid`s cannot turn into a request flood.
    min_refresh_interval_ms: u64 = 30 * 1000,
    http: http_client.ClientOptions = .{ .timeout_ms = 5_000, .max_retries = 0, .max_response_bytes = 1024 * 1024 },
};

pub const FetchError = error{ JwksFetchFailed, InvalidJwks, OutOfMemory };

const SharedSet = struct {
    set: KeySet,
    refs: usize,
};

/// A JWKS fetched over HTTP(S) and cached. Safe to share across requests and
/// threads. Refreshes on a timer and when a token names an unknown `kid`; on a
/// failed refresh the last good key set stays in use.
pub const RemoteKeySet = struct {
    allocator: std.mem.Allocator,
    url: []u8,
    options: RemoteOptions,
    client: http_client.HttpClient,
    mutex: zio.Mutex = .{},
    fetch_mutex: zio.Mutex = .{},
    current: ?*SharedSet = null,
    fetched_at_ms: i64 = 0,
    last_attempt_ms: i64 = 0,
    /// Issuer this key set was discovered from (`fromIssuer`); `JwtBearer`
    /// pins it when `validation.issuer` is not set.
    issuer: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, jwks_url: []const u8, options: RemoteOptions) !RemoteKeySet {
        return .{
            .allocator = allocator,
            .url = try allocator.dupe(u8, jwks_url),
            .options = options,
            .client = http_client.HttpClient.init(allocator, options.http),
        };
    }

    /// Discover `jwks_uri` from `<issuer>/.well-known/openid-configuration`.
    pub fn fromIssuer(allocator: std.mem.Allocator, issuer: []const u8, options: RemoteOptions) !RemoteKeySet {
        var client = http_client.HttpClient.init(allocator, options.http);
        defer client.deinit();
        const jwks_uri = try discoverJwksUri(allocator, &client, issuer);
        defer allocator.free(jwks_uri);
        var set = try init(allocator, jwks_uri, options);
        errdefer set.deinit();
        set.issuer = try allocator.dupe(u8, issuer);
        return set;
    }

    pub fn deinit(self: *RemoteKeySet) void {
        if (self.current) |shared| {
            shared.set.deinit();
            self.allocator.destroy(shared);
        }
        self.client.deinit();
        self.allocator.free(self.url);
        if (self.issuer) |i| self.allocator.free(i);
        self.* = undefined;
    }

    /// Fetch the key set now (e.g. at startup, so the first request doesn't pay for it).
    pub fn refresh(self: *RemoteKeySet) FetchError!void {
        self.fetch_mutex.lock();
        defer self.fetch_mutex.unlock();
        try self.fetchLocked();
    }

    pub fn verify(self: *RemoteKeySet, arena: std.mem.Allocator, token: []const u8, options: VerifyOptions) (Error || FetchError)!std.json.Value {
        const now = zio.milliTimestamp();
        if (self.needsRefresh(now)) _ = self.tryRefresh(false);

        const shared = self.acquire() orelse blk: {
            // First use: fetch synchronously, but don't queue every request
            // behind a slow or failing IdP: at most one attempt per
            // min_refresh_interval_ms, others fail fast.
            if (!self.tryRefresh(true)) return error.JwksFetchFailed;
            break :blk self.acquire() orelse return error.JwksFetchFailed;
        };
        const first = verifyWithKeys(shared.set.keys, arena, token, options);
        self.release(shared);
        if (first) |claims| return claims else |err| {
            if (err != error.JwtUnknownKey) return err;
        }

        // Unknown kid: the provider may have rotated keys. Refresh (rate limited) and retry once.
        if (!self.tryRefresh(true)) return error.JwtUnknownKey;
        const updated = self.acquire() orelse return error.JwtUnknownKey;
        defer self.release(updated);
        return verifyWithKeys(updated.set.keys, arena, token, options);
    }

    fn needsRefresh(self: *RemoteKeySet, now: i64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.current == null) return false; // handled by the synchronous first fetch
        return now - self.fetched_at_ms >= @as(i64, @intCast(self.options.refresh_interval_ms));
    }

    /// Returns true when a fetch ran and succeeded.
    fn tryRefresh(self: *RemoteKeySet, forced: bool) bool {
        if (!self.fetch_mutex.tryLock()) return false; // someone else is fetching; keep using the current set
        defer self.fetch_mutex.unlock();
        const now = zio.milliTimestamp();
        self.mutex.lock();
        const since_attempt = now - self.last_attempt_ms;
        self.mutex.unlock();
        // Every attempt (timed or forced) is rate limited, so an IdP outage
        // costs one slow fetch per interval rather than one per request.
        _ = forced;
        if (self.last_attempt_ms != 0 and since_attempt < @as(i64, @intCast(self.options.min_refresh_interval_ms))) return false;
        self.fetchLocked() catch |err| {
            std.log.warn("jwks refresh from {s} failed: {s}", .{ self.url, @errorName(err) });
            return false;
        };
        return true;
    }

    /// Caller holds `fetch_mutex`.
    fn fetchLocked(self: *RemoteKeySet) FetchError!void {
        const now = zio.milliTimestamp();
        self.mutex.lock();
        self.last_attempt_ms = now;
        self.mutex.unlock();

        // No caller headers: HttpClient only follows redirects for header-less requests.
        var res = self.client.send(null, .GET, self.url, .{}) catch return error.JwksFetchFailed;
        defer res.deinit();
        if (!res.isSuccess()) return error.JwksFetchFailed;

        const shared = try self.allocator.create(SharedSet);
        errdefer self.allocator.destroy(shared);
        shared.* = .{ .set = try KeySet.parse(self.allocator, res.body), .refs = 0 };

        self.mutex.lock();
        const old = self.current;
        self.current = shared;
        self.fetched_at_ms = now;
        const free_old = if (old) |o| o.refs == 0 else false;
        if (old) |o| {
            if (!free_old) o.refs |= retired_bit;
        }
        self.mutex.unlock();
        if (free_old) {
            old.?.set.deinit();
            self.allocator.destroy(old.?);
        }
    }

    const retired_bit: usize = 1 << (@bitSizeOf(usize) - 1);

    fn acquire(self: *RemoteKeySet) ?*SharedSet {
        self.mutex.lock();
        defer self.mutex.unlock();
        const shared = self.current orelse return null;
        shared.refs += 1;
        return shared;
    }

    fn release(self: *RemoteKeySet, shared: *SharedSet) void {
        self.mutex.lock();
        shared.refs -= 1;
        const free_it = shared.refs == retired_bit;
        self.mutex.unlock();
        if (free_it) {
            shared.set.deinit();
            self.allocator.destroy(shared);
        }
    }
};

/// Fetch `<issuer>/.well-known/openid-configuration` and return its
/// `jwks_uri` (caller frees). The document's `issuer` must equal `issuer`
/// exactly (OpenID Connect Discovery 1.0 §4.3).
pub fn discoverJwksUri(allocator: std.mem.Allocator, client: *http_client.HttpClient, issuer: []const u8) ![]u8 {
    const base = std.mem.trimEnd(u8, issuer, "/");
    const url = try allocator.print("{s}/.well-known/openid-configuration", .{base});
    defer allocator.free(url);
    var res = client.send(null, .GET, url, .{}) catch return error.OidcDiscoveryFailed;
    defer res.deinit();
    if (!res.isSuccess()) return error.OidcDiscoveryFailed;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const Doc = struct { issuer: []const u8, jwks_uri: []const u8 };
    const doc = res.json(Doc, arena.allocator()) catch return error.OidcDiscoveryFailed;
    if (!std.mem.eql(u8, doc.issuer, issuer)) return error.OidcIssuerMismatch;
    // Keys fetched over plaintext could be swapped by anyone on the path, so an
    // https issuer must publish an https jwks_uri (http only for http issuers, i.e. dev).
    const https_ok = std.mem.startsWith(u8, doc.jwks_uri, "https://");
    const http_ok = std.mem.startsWith(u8, doc.jwks_uri, "http://") and std.mem.startsWith(u8, issuer, "http://");
    if (!https_ok and !http_ok) return error.OidcInsecureJwksUri;
    return allocator.dupe(u8, doc.jwks_uri);
}

// ---------------------------------------------------------------------------
// Bearer dependency
// ---------------------------------------------------------------------------

/// The authenticated caller, allocated in the request arena.
pub const Principal = struct {
    token: []const u8,
    subject: ?[]const u8,
    claims: std.json.Value,

    /// A string claim, e.g. `principal.claim("email")`.
    pub fn claim(self: Principal, name: []const u8) ?[]const u8 {
        return stringField(self.claims, name);
    }
};

pub const KeySource = union(enum) {
    static: *const KeySet,
    remote: *RemoteKeySet,
};

/// Verifies `Authorization: Bearer <jwt>` against a key set. On success the
/// token's `scope` (space separated) or `scp` (array or string) claim becomes
/// the request's granted scopes, so route `Security(..., scopes)` checks work,
/// and the subject is exposed as the `zigmund.auth.subject` dependency.
pub const JwtBearer = struct {
    keys: KeySource,
    validation: security.JwtValidationOptions = .{},
    algorithms: []const Algorithm = &default_algorithms,
    /// Return `error.Unauthorized` (401) instead of null when auth fails.
    auto_error: bool = true,
    /// Claim holding the caller's roles (array or space-separated string),
    /// exposed to `zigmund.authz` role policies. Entra ID and Keycloak
    /// realm exports use `roles`; Auth0 often a namespaced custom claim.
    roles_claim: ?[]const u8 = "roles",
    /// Signing keys are often shared by many tenants/clients of an IdP, so
    /// tokens must be checked for issuer and audience. Set these only if you
    /// deliberately accept any issuer/audience for these keys.
    allow_any_issuer: bool = false,
    allow_any_audience: bool = false,

    pub fn authenticate(self: *const JwtBearer, req: *Request) (security.ResolveError || error{OutOfMemory})!?Principal {
        const token = security.bearerTokenFromHeader(req.header("authorization")) orelse {
            if (self.auto_error) return error.Unauthorized;
            return null;
        };
        const arena = req.arena.allocator();
        var validation = self.validation;
        if (validation.issuer == null) {
            if (self.keys == .remote) {
                if (self.keys.remote.issuer) |iss| validation.issuer = iss;
            }
        }
        if ((validation.issuer == null and !self.allow_any_issuer) or (validation.audience == null and !self.allow_any_audience)) {
            std.log.warn("JwtBearer requires validation.issuer and validation.audience (or allow_any_issuer/allow_any_audience); rejecting token", .{});
            if (self.auto_error) return error.Unauthorized;
            return null;
        }
        const options: VerifyOptions = .{ .validation = validation, .algorithms = self.algorithms };
        const claims = switch (self.keys) {
            .static => |set| set.verify(arena, token, options),
            .remote => |remote| remote.verify(arena, token, options),
        } catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.JwtScopeMismatch => return error.InsufficientScope,
            else => {
                if (self.auto_error) return error.Unauthorized;
                return null;
            },
        };

        try applyScopes(req, arena, claims);
        if (self.roles_claim) |name| try applyRoles(req, arena, claims, name);
        const subject = stringField(claims, "sub");
        if (subject) |sub| try req.setDependencyValueBorrowed("zigmund.auth.subject", sub);
        return .{ .token = token, .subject = subject, .claims = claims };
    }
};

fn applyScopes(req: *Request, arena: std.mem.Allocator, claims: std.json.Value) !void {
    if (stringField(claims, "scope")) |raw| return security.setGrantedScopesRaw(req, raw);
    const scp = claims.object.get("scp") orelse return;
    switch (scp) {
        .string => |raw| try security.setGrantedScopesRaw(req, raw),
        .array => |items| {
            var joined: std.ArrayList(u8) = .empty;
            for (items.items) |item| {
                if (item != .string) continue;
                // A scope containing a space would split into two; skip it.
                if (std.mem.indexOfAny(u8, item.string, " \t") != null) continue;
                if (joined.items.len > 0) try joined.append(arena, ' ');
                try joined.appendSlice(arena, item.string);
            }
            try security.setGrantedScopesRaw(req, joined.items);
        },
        else => {},
    }
}

fn applyRoles(req: *Request, arena: std.mem.Allocator, claims: std.json.Value, name: []const u8) !void {
    const value = claims.object.get(name) orelse return;
    switch (value) {
        .string => |raw| try authz.setRoles(req, raw),
        .array => |items| {
            var joined: std.ArrayList(u8) = .empty;
            for (items.items) |item| {
                if (item != .string) continue;
                // A role containing a space cannot be represented; skip it rather than split it.
                if (std.mem.indexOfScalar(u8, item.string, ' ') != null) continue;
                if (joined.items.len > 0) try joined.append(arena, ' ');
                try joined.appendSlice(arena, item.string);
            }
            try authz.setRoles(req, joined.items);
        },
        else => {},
    }
}

fn stringField(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const item = value.object.get(key) orelse return null;
    return if (item == .string) item.string else null;
}

/// Base64url-decode `segment` into `buf`; null if invalid or too large.
fn decodeInto(segment: []const u8, buf: []u8) ?[]u8 {
    const len = b64.Decoder.calcSizeForSlice(segment) catch return null;
    if (len > buf.len) return null;
    b64.Decoder.decode(buf[0..len], segment) catch return null;
    return buf[0..len];
}

// ---------------------------------------------------------------------------
// Tests (ECDSA and Ed25519 sign with std; RSA fixtures are in tests/conformance)
// ---------------------------------------------------------------------------

fn testEncode(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try a.alloc(u8, b64.Encoder.calcSize(bytes.len));
    _ = b64.Encoder.encode(out, bytes);
    return out;
}

fn testToken(a: std.mem.Allocator, header: []const u8, payload: []const u8, signer: anytype) ![]u8 {
    const h = try testEncode(a, header);
    const p = try testEncode(a, payload);
    const input = try a.print("{s}.{s}", .{ h, p });
    const sig = try signer.sign(input);
    const s = try testEncode(a, &sig);
    return a.print("{s}.{s}", .{ input, s });
}

const TestEs256 = struct {
    kp: EcdsaP256.KeyPair,
    fn sign(self: TestEs256, msg: []const u8) ![EcdsaP256.Signature.encoded_length]u8 {
        return (try self.kp.sign(msg, null)).toBytes();
    }
};

const TestEd25519 = struct {
    kp: Ed25519.KeyPair,
    fn sign(self: TestEd25519, msg: []const u8) ![Ed25519.Signature.encoded_length]u8 {
        return (try self.kp.sign(msg, null)).toBytes();
    }
};

test "ES256 and EdDSA tokens verify against a JWKS; tampering and alg confusion fail" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ec = TestEs256{ .kp = EcdsaP256.KeyPair.generate(std.testing.io) };
    const ed = TestEd25519{ .kp = Ed25519.KeyPair.generate(std.testing.io) };
    const sec1 = ec.kp.public_key.toUncompressedSec1();
    const jwks = try a.print(
        \\{{"keys":[
        \\ {{"kty":"oct","k":"c2VjcmV0","kid":"hmac"}},
        \\ {{"kty":"EC","crv":"P-256","kid":"ec1","use":"sig","x":"{s}","y":"{s}"}},
        \\ {{"kty":"OKP","crv":"Ed25519","kid":"ed1","alg":"EdDSA","x":"{s}"}}
        \\]}}
    , .{ try testEncode(a, sec1[1..33]), try testEncode(a, sec1[33..65]), try testEncode(a, &ed.kp.public_key.toBytes()) });

    var set = try KeySet.parse(std.testing.allocator, jwks);
    defer set.deinit();
    try std.testing.expectEqual(2, set.keys.len); // the oct key is skipped

    const payload = "{\"sub\":\"u1\",\"exp\":2000000000,\"scope\":\"orders:read\"}";
    const opts: VerifyOptions = .{ .validation = .{ .current_time_seconds = 1_900_000_000 } };

    const es_token = try testToken(a, "{\"alg\":\"ES256\",\"kid\":\"ec1\"}", payload, ec);
    const claims = try set.verify(a, es_token, opts);
    try std.testing.expectEqualStrings("u1", stringField(claims, "sub").?);

    const ed_token = try testToken(a, "{\"alg\":\"EdDSA\",\"kid\":\"ed1\"}", payload, ed);
    _ = try set.verify(a, ed_token, opts);

    // No kid: compatible keys are tried.
    const no_kid = try testToken(a, "{\"alg\":\"ES256\"}", payload, ec);
    _ = try set.verify(a, no_kid, opts);

    // Tampered payload.
    const dot = std.mem.indexOfScalar(u8, es_token, '.').?;
    const last = std.mem.lastIndexOfScalar(u8, es_token, '.').?;
    const forged_payload = try testEncode(a, "{\"sub\":\"admin\",\"exp\":2000000000}");
    const tampered = try a.print("{s}.{s}{s}", .{ es_token[0..dot], forged_payload, es_token[last..] });
    try std.testing.expectError(error.JwtSignatureMismatch, set.verify(a, tampered, opts));

    // A key declared EdDSA is not used for ES256, and kid/alg mismatches are unknown keys.
    const wrong_kid = try testToken(a, "{\"alg\":\"ES256\",\"kid\":\"ed1\"}", payload, ec);
    try std.testing.expectError(error.JwtUnknownKey, set.verify(a, wrong_kid, opts));

    // HS256 and none are never accepted here.
    const hs = try a.print("{s}.{s}.x", .{ try testEncode(a, "{\"alg\":\"HS256\",\"kid\":\"hmac\"}"), try testEncode(a, payload) });
    try std.testing.expectError(error.JwtUnsupportedAlgorithm, set.verify(a, hs, opts));
    const none = try a.print("{s}.{s}.", .{ try testEncode(a, "{\"alg\":\"none\"}"), try testEncode(a, payload) });
    try std.testing.expectError(error.JwtUnsupportedAlgorithm, set.verify(a, none, opts));

    // Algorithm allowlist.
    try std.testing.expectError(error.JwtUnsupportedAlgorithm, set.verify(a, es_token, .{ .algorithms = &.{.RS256}, .validation = opts.validation }));

    // Claims are validated.
    try std.testing.expectError(error.JwtExpired, set.verify(a, es_token, .{ .validation = .{ .current_time_seconds = 2_100_000_000 } }));
    try std.testing.expectError(error.JwtAudienceMismatch, set.verify(a, es_token, .{ .validation = .{ .current_time_seconds = 1_900_000_000, .audience = "api" } }));

    // crit headers are rejected.
    const crit = try testToken(a, "{\"alg\":\"ES256\",\"kid\":\"ec1\",\"crit\":[\"b64\"]}", payload, ec);
    try std.testing.expectError(error.JwtUnsupportedAlgorithm, set.verify(a, crit, opts));
}

test "JWKS parsing rejects malformed documents and skips unusable keys" {
    try std.testing.expectError(error.InvalidJwks, KeySet.parse(std.testing.allocator, "not json"));
    try std.testing.expectError(error.InvalidJwks, KeySet.parse(std.testing.allocator, "{\"keys\":{}}"));
    var set = try KeySet.parse(std.testing.allocator,
        \\{"keys":[{"kty":"RSA","n":"AQAB","e":"AQAB"},{"kty":"EC","crv":"P-521","x":"AA","y":"AA"},{"kty":"EC","crv":"P-256","use":"enc","x":"AA","y":"AA"}]}
    );
    defer set.deinit();
    try std.testing.expectEqual(0, set.keys.len);
}
