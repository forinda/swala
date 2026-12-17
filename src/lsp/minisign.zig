// SPDX-License-Identifier: MIT

//! minisign signatures checked (#263): a downloaded file is accepted only
//! with a good signature from a public key pinned in swala, as the Zig
//! project and zigtools sign their builds.
//!
//! A public key is base64 of `Ed` (2 bytes), a key id (8), an Ed25519 key
//! (32). A `.minisig` file is four lines: an untrusted comment, base64 of
//! the algorithm (`Ed`: the file signed; `ED`: its BLAKE2b-512 signed),
//! the key id and the signature (64), then `trusted comment: <text>` and
//! base64 of the global signature over the signature and that text. Both
//! signatures are checked, and the trusted comment must name the file
//! (`file:<name>`), so another file signed by the same key, an older
//! release say, isn't taken for this one.
//! https://jedisct1.github.io/minisign/

const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;
const Blake2b512 = std.crypto.hash.blake2.Blake2b512;
const b64 = std.base64.standard.Decoder;

pub const Error = error{
    /// Not a minisign key or signature file.
    Malformed,
    /// Signed by another key.
    WrongKey,
    /// The signature doesn't hold for this file, or its comment was
    /// changed, or it names another file.
    BadSignature,
};

pub const PublicKey = struct {
    id: [8]u8,
    key: Ed25519.PublicKey,

    /// From the base64 line minisign prints (`RW...`).
    pub fn parse(text: []const u8) Error!PublicKey {
        var raw: [42]u8 = undefined;
        if ((b64.calcSizeForSlice(text) catch return error.Malformed) != raw.len) return error.Malformed;
        b64.decode(&raw, text) catch return error.Malformed;
        if (!std.mem.eql(u8, raw[0..2], "Ed")) return error.Malformed;
        return .{ .id = raw[2..10].*, .key = Ed25519.PublicKey.fromBytes(raw[10..42].*) catch return error.Malformed };
    }
};

/// Checks `sig` (a `.minisig` file's text) for `data`, the file named
/// `name`, against `key`.
pub fn verify(key: PublicKey, sig: []const u8, data: []const u8, name: []const u8) Error!void {
    var lines = std.mem.splitScalar(u8, sig, '\n');
    const untrusted = lines.next() orelse return error.Malformed;
    if (!std.mem.startsWith(u8, untrusted, "untrusted comment: ")) return error.Malformed;
    var info: [74]u8 = undefined;
    try decode(&info, lines.next() orelse return error.Malformed);
    const trusted_line = lines.next() orelse return error.Malformed;
    const prefix = "trusted comment: ";
    if (!std.mem.startsWith(u8, trusted_line, prefix)) return error.Malformed;
    const comment = trusted_line[prefix.len..];
    var global: [64]u8 = undefined;
    try decode(&global, lines.next() orelse return error.Malformed);
    while (lines.next()) |rest| if (rest.len > 0) return error.Malformed;

    const alg = info[0..2];
    if (!std.mem.eql(u8, info[2..10], &key.id)) return error.WrongKey;
    const signature = Ed25519.Signature.fromBytes(info[10..74].*);
    if (std.mem.eql(u8, alg, "ED")) {
        var digest: [64]u8 = undefined;
        Blake2b512.hash(data, &digest, .{});
        signature.verify(&digest, key.key) catch return error.BadSignature;
    } else if (std.mem.eql(u8, alg, "Ed")) {
        signature.verify(data, key.key) catch return error.BadSignature;
    } else return error.Malformed;
    try verifyGlobal(key, info[10..74], comment, global);
    if (!names(comment, name)) return error.BadSignature;
}

/// The global signature: over the signature and the trusted comment.
fn verifyGlobal(key: PublicKey, signature: *const [64]u8, comment: []const u8, global: [64]u8) Error!void {
    var v = (Ed25519.Signature.fromBytes(global).verifier(key.key) catch return error.BadSignature);
    v.update(signature);
    v.update(comment);
    v.verify() catch return error.BadSignature;
}

/// Whether the trusted comment's tab-separated fields hold `file:<name>`.
fn names(comment: []const u8, name: []const u8) bool {
    var fields = std.mem.splitAny(u8, comment, "\t ");
    while (fields.next()) |f| {
        if (std.mem.startsWith(u8, f, "file:") and std.mem.eql(u8, f["file:".len..], name)) return true;
    }
    return false;
}

fn decode(out: []u8, line: []const u8) Error!void {
    const text = std.mem.trimEnd(u8, line, "\r");
    if ((b64.calcSizeForSlice(text) catch return error.Malformed) != out.len) return error.Malformed;
    b64.decode(out, text) catch return error.Malformed;
}

// --- tests

const testing = std.testing;

/// zigtools' key (https://github.com/zigtools/release-worker), as pinned in
/// `lsp/catalog.zig`.
const zigtools = "RWR+9B91GBZ0zOjh6Lr17+zKf5BoSuFvrx2xSeDE57uIYvnKBGmMjOex";

/// A `.minisig` for `data` by `kp`, as minisign writes one (tests).
pub fn sign(buf: []u8, kp: Ed25519.KeyPair, id: [8]u8, data: []const u8, comment: []const u8, prehash: bool) ![]const u8 {
    var info: [74]u8 = undefined;
    @memcpy(info[0..2], if (prehash) "ED" else "Ed");
    info[2..10].* = id;
    var digest: [64]u8 = undefined;
    Blake2b512.hash(data, &digest, .{});
    const s = try kp.sign(if (prehash) &digest else data, null);
    info[10..74].* = s.toBytes();
    var both: [64 + 256]u8 = undefined;
    @memcpy(both[0..64], info[10..74]);
    @memcpy(both[64..][0..comment.len], comment);
    const g = try kp.sign(both[0 .. 64 + comment.len], null);
    const e = std.base64.standard.Encoder;
    var w: std.Io.Writer = .fixed(buf);
    var t1: [100]u8 = undefined;
    var t2: [100]u8 = undefined;
    try w.print("untrusted comment: signature from minisign secret key\n{s}\ntrusted comment: {s}\n{s}\n", .{ e.encode(&t1, &info), comment, e.encode(&t2, &g.toBytes()) });
    return w.buffered();
}

pub fn testKey(kp: Ed25519.KeyPair, id: [8]u8) !PublicKey {
    var raw: [42]u8 = undefined;
    @memcpy(raw[0..2], "Ed");
    raw[2..10].* = id;
    raw[10..42].* = kp.public_key.toBytes();
    var text: [56]u8 = undefined;
    return PublicKey.parse(std.base64.standard.Encoder.encode(&text, &raw));
}

test "minisign (#263): a file signed, prehashed or not, checks; another file, another key, a changed comment or another name doesn't" {
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(7));
    const id: [8]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const key = try testKey(kp, id);
    var buf: [512]u8 = undefined;
    for ([_]bool{ true, false }) |prehash| {
        const sig = try sign(&buf, kp, id, "the build", "timestamp:1\tfile:zls.tar.xz\thashed", prehash);
        try verify(key, sig, "the build", "zls.tar.xz");
        try testing.expectError(error.BadSignature, verify(key, sig, "the build!", "zls.tar.xz"));
        // Signed for another file name (an older release, say).
        try testing.expectError(error.BadSignature, verify(key, sig, "the build", "zls-0.1.tar.xz"));
        // The trusted comment changed: the global signature fails.
        var changed: [512]u8 = undefined;
        @memcpy(changed[0..sig.len], sig);
        const at = std.mem.indexOf(u8, sig, "timestamp:1").? + "timestamp:".len;
        changed[at] = '2';
        try testing.expectError(error.BadSignature, verify(key, changed[0..sig.len], "the build", "zls.tar.xz"));
    }
    // Another key with the same id; another id.
    const other = try Ed25519.KeyPair.generateDeterministic(@splat(9));
    const sig = try sign(&buf, other, id, "the build", "file:zls.tar.xz", true);
    try testing.expectError(error.BadSignature, verify(key, sig, "the build", "zls.tar.xz"));
    const sig2 = try sign(&buf, kp, .{ 9, 9, 9, 9, 9, 9, 9, 9 }, "the build", "file:zls.tar.xz", true);
    try testing.expectError(error.WrongKey, verify(key, sig2, "the build", "zls.tar.xz"));
}

test "minisign (#263): zigtools' real signature of ZLS 0.15.1 holds under its pinned key (the global signature, which needs no file)" {
    const key = try PublicKey.parse(zigtools);
    const sig = "untrusted comment: signature from minisign secret key\n" ++
        "RUR+9B91GBZ0zM3rbpiDo4bry69YyeEnTi8fnKLmhc5lomMAqZlGVIlL5w/HfLNoicfypfrfFhVD4AglDEA3GIpV2Vb6Jg1J8AQ=\n" ++
        "trusted comment: timestamp:1764896799\tfile:zls-x86_64-linux-0.15.1.tar.xz\thashed\n" ++
        "oQ1Lh9nB5J8uPqeenvRl/36E4n2hUOpFTawWO6IUXn1o9AY0UuMtuoTdr/jD93gYBQ3yTP5lW72QUVOSTASZDg==\n";
    var info: [74]u8 = undefined;
    var global: [64]u8 = undefined;
    var lines = std.mem.splitScalar(u8, sig, '\n');
    _ = lines.next();
    try decode(&info, lines.next().?);
    const comment = lines.next().?["trusted comment: ".len..];
    try decode(&global, lines.next().?);
    try testing.expectEqualSlices(u8, &key.id, info[2..10]);
    try verifyGlobal(key, info[10..74], comment, global);
    // The file itself isn't here (3.5 MB): any other bytes are refused.
    try testing.expectError(error.BadSignature, verify(key, sig, "not the tarball", "zls-x86_64-linux-0.15.1.tar.xz"));
}

test "minisign (#263): malformed keys and files are refused, every prefix and byte flip without a crash" {
    try testing.expectError(error.Malformed, PublicKey.parse("RWR+"));
    try testing.expectError(error.Malformed, PublicKey.parse(""));
    const key = try PublicKey.parse(zigtools);
    const sig =
        \\untrusted comment: x
        \\RUR+9B91GBZ0zM3rbpiDo4bry69YyeEnTi8fnKLmhc5lomMAqZlGVIlL5w/HfLNoicfypfrfFhVD4AglDEA3GIpV2Vb6Jg1J8AQ=
        \\trusted comment: file:a
        \\oQ1Lh9nB5J8uPqeenvRl/36E4n2hUOpFTawWO6IUXn1o9AY0UuMtuoTdr/jD93gYBQ3yTP5lW72QUVOSTASZDg==
    ;
    for (0..sig.len) |n| _ = verify(key, sig[0..n], "", "a") catch {};
    var buf: [sig.len]u8 = sig.*;
    for (0..sig.len) |i| {
        buf[i] ^= 0x41;
        _ = verify(key, &buf, "", "a") catch {};
        buf[i] ^= 0x41;
    }
}
