//! Password hashing (Argon2id, PHC string format) and constant-time helpers.
//!
//! ```zig
//! const hash = try zigmund.password.hash(allocator, "hunter2", .{});
//! defer allocator.free(hash);
//! try zigmund.password.verify(allocator, hash, "hunter2"); // error.PasswordMismatch on failure
//! ```
const std = @import("std");
const zio = @import("../runtime/io.zig");
const argon2 = std.crypto.pwhash.argon2;

pub const Strength = enum {
    /// OWASP 2023 baseline (m=19 MiB, t=2, p=1): fast enough for login endpoints.
    owasp,
    /// libsodium "interactive" (m=64 MiB, t=2).
    interactive,
    /// libsodium "moderate" (m=256 MiB, t=3).
    moderate,

    fn params(self: Strength) argon2.Params {
        return switch (self) {
            .owasp => argon2.Params.owasp_2id,
            .interactive => argon2.Params.interactive_2id,
            .moderate => argon2.Params.moderate_2id,
        };
    }
};

pub const HashOptions = struct {
    strength: Strength = .owasp,
};

pub const VerifyError = error{PasswordMismatch} || std.mem.Allocator.Error;

/// Max length of an encoded Argon2id PHC string produced here.
pub const max_hash_len = 128;

/// Hash `password` with Argon2id and a random salt. Returns a PHC string
/// (`$argon2id$v=19$m=...,t=...,p=...$salt$hash`) owned by the caller.
pub fn hash(allocator: std.mem.Allocator, password: []const u8, options: HashOptions) ![]u8 {
    var buf: [max_hash_len]u8 = undefined;
    const encoded = try argon2.strHash(password, .{
        .allocator = allocator,
        .params = options.strength.params(),
        .mode = .argon2id,
    }, &buf, zio.get());
    return allocator.dupe(u8, encoded);
}

/// Verify `password` against a PHC string from `hash`. Comparison of the
/// derived key is constant-time.
pub fn verify(allocator: std.mem.Allocator, encoded_hash: []const u8, password: []const u8) VerifyError!void {
    argon2.strVerify(encoded_hash, password, .{ .allocator = allocator }, zio.get()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.PasswordMismatch,
    };
}

/// Constant-time equality for secrets of possibly different lengths (API
/// keys, tokens). Leaks only whether the lengths differ.
pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

test "argon2id hash and verify round-trip" {
    const allocator = std.testing.allocator;
    const encoded = try hash(allocator, "correct horse battery staple", .{});
    defer allocator.free(encoded);
    try std.testing.expect(std.mem.startsWith(u8, encoded, "$argon2id$"));
    try verify(allocator, encoded, "correct horse battery staple");
    try std.testing.expectError(error.PasswordMismatch, verify(allocator, encoded, "wrong"));
    try std.testing.expectError(error.PasswordMismatch, verify(allocator, "garbage", "x"));
}

test "constantTimeEql" {
    try std.testing.expect(constantTimeEql("abc", "abc"));
    try std.testing.expect(!constantTimeEql("abc", "abd"));
    try std.testing.expect(!constantTimeEql("abc", "abcd"));
}
