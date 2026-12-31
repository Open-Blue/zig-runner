//! Runner credentials and the OAuth client-credentials exchange (DESIGN §6 step 3).
//! Field names are from `actions/runner` source.
const std = @import("std");
const net_client = @import("../net_client.zig");
const zr_net = @import("../zr_net.zig");
const jitconfig = @import("jitconfig.zig");
const logfmt = @import("../logfmt.zig");

const Allocator = std.mem.Allocator;
const b64url = std.base64.url_safe_no_pad;
const b64 = std.base64.standard;

pub const Credentials = struct {
    client_id: []const u8,
    authorization_url: []const u8,
    /// The runner's RSA key, from `.credentials_rsaparams`.
    key: zr_net.RsaKey,
};

pub const Error = error{
    MissingFile,
    BadCredentials,
    UnsupportedScheme,
    TokenRejected,
    /// The token service does not know the runner's client: it was removed on GitHub.
    ClientUnknown,
    BadTokenResponse,
} ||
    Allocator.Error || net_client.Error || std.Io.Writer.Error || zr_net.SignError;

pub fn findFile(files: []const jitconfig.File, name: []const u8) ?[]const u8 {
    for (files) |f| if (std.mem.eql(u8, f.name, name)) return f.content;
    return null;
}

pub fn parseCredentials(arena: Allocator, files: []const jitconfig.File) Error!Credentials {
    const cred_json = findFile(files, ".credentials") orelse return error.MissingFile;
    const rsa_json = findFile(files, ".credentials_rsaparams") orelse return error.MissingFile;

    const Cred = struct {
        Scheme: []const u8,
        Data: struct { ClientId: []const u8, AuthorizationUrl: []const u8 },
    };
    const cred = std.json.parseFromSliceLeaky(
        Cred,
        arena,
        cred_json,
        .{ .ignore_unknown_fields = true },
    ) catch return error.BadCredentials;
    if (!std.ascii.eqlIgnoreCase(cred.Scheme, "OAuth")) return error.UnsupportedScheme;

    // .NET's RSAParameters, as actions/runner writes them; ring signs with the CRT values.
    const Rsa = struct {
        modulus: []const u8,
        exponent: []const u8,
        d: []const u8,
        p: []const u8,
        q: []const u8,
        dp: []const u8,
        dq: []const u8,
        inverseQ: []const u8,
    };
    const rsa = std.json.parseFromSliceLeaky(
        Rsa,
        arena,
        rsa_json,
        .{ .ignore_unknown_fields = true },
    ) catch return error.BadCredentials;

    return .{
        .client_id = cred.Data.ClientId,
        .authorization_url = cred.Data.AuthorizationUrl,
        .key = .{
            .n = try decodeB64(arena, rsa.modulus),
            .e = try decodeB64(arena, rsa.exponent),
            .d = try decodeB64(arena, rsa.d),
            .p = try decodeB64(arena, rsa.p),
            .q = try decodeB64(arena, rsa.q),
            .dp = try decodeB64(arena, rsa.dp),
            .dq = try decodeB64(arena, rsa.dq),
            .qinv = try decodeB64(arena, rsa.inverseQ),
        },
    };
}

fn decodeB64(arena: Allocator, s: []const u8) Error![]u8 {
    const buf = try arena.alloc(
        u8,
        b64.Decoder.calcSizeForSlice(s) catch return error.BadCredentials,
    );
    b64.Decoder.decode(buf, s) catch return error.BadCredentials;
    return buf;
}

/// How long a client assertion is valid: it is exchanged for a token at once.
const jwt_lifetime_secs = 300;

/// Builds an RS256 client-assertion JWT. `now` is unix seconds.
pub fn buildJwt(arena: Allocator, creds: Credentials, now: i64, jti: []const u8) Error![]const u8 {
    const claims = try std.fmt.allocPrint(
        arena,
        "{{\"sub\":\"{s}\",\"iss\":\"{s}\",\"aud\":\"{s}\"," ++
            "\"nbf\":{d},\"iat\":{d},\"exp\":{d},\"jti\":\"{s}\"}}",
        .{ creds.client_id, creds.client_id, creds.authorization_url, now, now, now + jwt_lifetime_secs, jti },
    );
    return signJwt(arena, claims, creds.key);
}

/// `claims` (a JSON object) as an RS256 JWT signed with `key` by ring (`zr_net.rs256Sign`): the
/// runner's client assertion here, and a GitHub App's JWT (`app.buildJwt`).
pub fn signJwt(
    arena: Allocator,
    claims: []const u8,
    key: zr_net.RsaKey,
) (Allocator.Error || zr_net.SignError)![]const u8 {
    const header = "{\"alg\":\"RS256\",\"typ\":\"JWT\"}";
    const h_len = b64url.Encoder.calcSize(header.len);
    const c_len = b64url.Encoder.calcSize(claims.len);
    var signing_input = try arena.alloc(u8, h_len + 1 + c_len);
    _ = b64url.Encoder.encode(signing_input[0..h_len], header);
    signing_input[h_len] = '.';
    _ = b64url.Encoder.encode(signing_input[h_len + 1 ..], claims);

    var sig_buf: [zr_net.rs256_max_len]u8 = undefined;
    const sig = try zr_net.rs256Sign(&sig_buf, key, signing_input);

    const sig_len = b64url.Encoder.calcSize(sig.len);
    const out = try arena.alloc(u8, signing_input.len + 1 + sig_len);
    @memcpy(out[0..signing_input.len], signing_input);
    out[signing_input.len] = '.';
    _ = b64url.Encoder.encode(out[signing_input.len + 1 ..], sig);
    return out;
}

/// Exchanges the JWT for an access token (`client_credentials` + `jwt-bearer` assertion). Only
/// OAuth's `invalid_client` is `error.ClientUnknown`, as actions/runner reads it
/// (`BrokerMessageListener.cs`): a clock that is off, a rate limit or a proxy answers 4xx too.
pub fn fetchAccessToken(
    arena: Allocator,
    io: std.Io,
    creds: Credentials,
    jwt: []const u8,
    status_out: *std.http.Status,
) Error![]const u8 {
    const form = try std.fmt.allocPrint(
        arena,
        "grant_type=client_credentials" ++
            "&client_assertion_type=urn%3Aietf%3Aparams%3Aoauth%3Aclient-assertion-type%3Ajwt-bearer" ++
            "&client_assertion={s}",
        .{jwt},
    );

    const result = try net_client.fetch(arena, io, .{
        .url = creds.authorization_url,
        .method = .POST,
        .payload = form,
        .headers = &.{
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
            .{ .name = "Accept", .value = "application/json" },
        },
    });
    status_out.* = result.status;
    if (result.status.class() != .success) {
        const Refused = struct { @"error": []const u8 = "", error_description: []const u8 = "" };
        const r = std.json.parseFromSliceLeaky(Refused, arena, result.body, .{ .ignore_unknown_fields = true }) catch Refused{};
        if (std.ascii.eqlIgnoreCase(r.@"error", "invalid_client")) return error.ClientUnknown;
        if (r.@"error".len > 0) logfmt.warn("token_refused", "http={d} err={f} message={f}", .{
            @backingInt(result.status),
            logfmt.q(r.@"error"),
            logfmt.q(r.error_description[0..@min(r.error_description.len, 200)]),
        });
        return error.TokenRejected;
    }
    return parseTokenResponse(arena, result.body);
}

fn parseTokenResponse(arena: Allocator, body: []const u8) Error![]const u8 {
    const R = struct { access_token: []const u8 };
    const r = std.json.parseFromSliceLeaky(
        R,
        arena,
        body,
        .{ .ignore_unknown_fields = true },
    ) catch return error.BadTokenResponse;
    return r.access_token;
}

test "parse credentials and build a verifiable JWT" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds: Credentials = .{
        .client_id = "cid",
        .authorization_url = "https://example.test/oauth2/token",
        .key = try testKey(arena),
    };
    const jwt = try buildJwt(arena, creds, 1000, "jti-1");

    var parts = std.mem.splitScalar(u8, jwt, '.');
    const h = parts.next().?;
    const c = parts.next().?;
    const s = parts.next().?;
    try std.testing.expect(parts.next() == null);

    var claims_buf: [256]u8 = undefined;
    const claims_len = try b64url.Decoder.calcSizeForSlice(c);
    try b64url.Decoder.decode(claims_buf[0..claims_len], c);
    try std.testing.expectEqualStrings(
        "{\"sub\":\"cid\",\"iss\":\"cid\",\"aud\":\"https://example.test/oauth2/token\",\"nbf\":1000,\"iat\":1000,\"exp\":1300,\"jti\":\"jti-1\"}",
        claims_buf[0..claims_len],
    );

    var sig: [256]u8 = undefined;
    try b64url.Decoder.decode(&sig, s);
    const pk = try std.crypto.Certificate.rsa.PublicKey.fromBytes(creds.key.e, creds.key.n);
    const signed = jwt[0 .. h.len + 1 + c.len];
    try std.crypto.Certificate.rsa.PKCS1v1_5Signature.verify(256, &sig, signed, pk, std.crypto.hash.sha2.Sha256);
    // RS256 is deterministic: the bytes `openssl dgst -sha256 -sign` makes with this key.
    try std.testing.expectEqualStrings(
        "hFIMM6NXR4tfUNMNNwRD3L1LfoiIz6yY4_4bccUDnWFDssAH4szkRx8xeFXXocO0joJW8vh3lbvm_B3TpZ9nyObzh_6ZeFS_sAAK" ++
            "ITIGG6WrNjxRqU_KfLXSzjS-8DIjSNQE4sl6-1wcHk3zd7SQ60jR1-YNxbR-Tcm0uNu8DIkTlnoI07QzxiKtbwX5qW3GR0B9zFB-" ++
            "V60ugRGt6LvG8NcbpNA1HbMn40GNRIrwGFkEjB5aKshldoZcS2vpk3ABsppEi2YvEuS44Q5TF_-NQww-HvBDFhChlDp7z8DIyU9J" ++
            "x4cuxl8avOk_Pd7fgCDVtKVim0PQm-M0skyq0WD2-A",
        s,
    );

    // A key whose parts do not agree is refused, not signed with.
    var bent = creds;
    bent.key.dp = bent.key.dq;
    try std.testing.expectError(error.InvalidKey, buildJwt(arena, bent, 1000, "jti-1"));
}

/// The test key (app.zig's `test_pkcs1`) as `.credentials_rsaparams` holds it: .NET pads `d` to
/// the modulus's length and the CRT values to half of it.
const test_rsaparams =
    \\{"d":"KDBiGyFKHstBk8AjzsHaYbo5XugxgXpVgPNEg8+cKUKoiany2dEstoMP+dMY2StYkV41NGD0ywYabS7QF3YNp/5n206zRYxN5H+ch8oMeGg4IzarL28adWbO6dSM6vCSnuBsJEQ/c1DdLvlOw2aEkgAkcBk43TIOfBMHWjI8x85AOGRW4+vKKoDFeKUsCga/sbZb4Mn0ueEy9//dq8yS4PTLuvdD+B54soESoM2/cc6H4TSLC7fwp8Z4cTTa4WVtND4xMypC9zuL3X+t3SPM6xGBjoebDdpmNJDkZcrjrbNg2qDVuagixosoBZNbAWzSB57mq71sc3DeqXBILePf4Q==",
    \\"dp":"wNgw2RkRDSbZIztb7HsjpC4ZN+C97O/kbB25nQgrTpTCZCttbEqvnXVMtnp8egHXlRrS9rdUlPlQAemivb9aL+7PmWTBnrDks8YiXjzKoCPaZXwdCI0AeewlaL6uPv22hm4Fd21xFIcnOqzlGUIIyBIIG4rA+0GK6RCju4ADe0E=",
    \\"dq":"Mynj640Av+gASgicWwR5QIjirLaKMFKtsDWkMMuJZ891T9e74F0RdFtwAOGabLF92792QRtZienEPsEIdCyTq1qcEUrjW23Z2H45/6XmzEpCmAM2X/VoJLTNZ1t5lNVigl0ogXM/173NTxI9WT4qsZZUZv2mfVUnYxIx2yHRvyE=",
    \\"exponent":"AQAB",
    \\"inverseQ":"g4PwFxQCEY1y4Hs49lCpg/n3Dn0+ToRJXEPfif2/ZcIkVwsqjfcMcm8A6SNv87ruD4+siEYnEsbv6ZN7F8/BROWZY/9l6Qb63w1XeHoIcPhI9ow0JuYBDaBmTUll9ifeFrwB9O03XQhfpcWkKTHi0RPfTy0H0CReqk0SlxvEejw=",
    \\"modulus":"qKSbUP8BFUxsKqVIduWxtUPxmBrB53nWKFXZXeyoYtptf9xGepuQAltOypTxWbq50u+/ydAXRn9aCtaukoIZmqMPAoAoMhXCL1zj5TndnlGjSAEF1kW6HZc7UHkDXkZPyLZzzLv4pkdorCZiXBMlBSiXl1G+NkU7VrwpyQRHGzudzIBVTC72ch/7xj21c8VceMMY9BVbE+T54cgHzG54AvBMCtCai4Mpj6A8BAFj691u4w8K+Fay0njjmbbLtBSE6Q39YUk5FovApzM6A6X5txRHetFf26TeJdkdUwKOOD2KOAIcRo+9OnV2giLQ3yMlNLqcP9EzwoMPypChbi+kIw==",
    \\"p":"0lUUSPsIcfCwdVWC8pEyEMbDUrHNrt9R4qEaMBCrDxllb50Yz70K+bcsUw7FSyWIVDI0frKToiAgsx1vCnj2JZkibNAGA2tGVXWC7sjJ5Yt615IgQ0FO3UEy1s+HeKwCEAnd3yfypdED2/UXpV5iriTPjqanGicV9fXlzrs/4tk=",
    \\"q":"zUJOEE/tJX8gIDvGY03LbJoAVqXX/XGNNXVpqP2nCqt1FQPx1cQaWXaqcRtBqm9901PG12f4j3jTQIWA9YxIlim8/VnV+cAlNUhAJ51PxJetSw+FMJOPE8KaZG7W4mWpnjVTeQnMhVqYJZplegmW8DhCJuVh9Waf2MjqZRqHaVs="}
;

/// The test key's parts, for tests elsewhere that sign (loop/job.zig).
pub fn testKey(arena: Allocator) Error!zr_net.RsaKey {
    if (!@import("builtin").is_test) @compileError("tests only");
    const files = [_]jitconfig.File{
        .{ .name = ".credentials", .content = "{\"Scheme\":\"OAuth\",\"Data\":{\"ClientId\":\"c\",\"AuthorizationUrl\":\"u\"}}" },
        .{ .name = ".credentials_rsaparams", .content = test_rsaparams },
    };
    return (try parseCredentials(arena, &files)).key;
}

test "parseCredentials from file contents" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const files = [_]jitconfig.File{
        .{ .name = ".credentials", .content = "{\"Scheme\":\"OAuth\",\"Data\":{\"ClientId\":\"abc\",\"AuthorizationUrl\":\"https://x/t\",\"RequireFipsCryptography\":\"False\"}}" },
        .{ .name = ".credentials_rsaparams", .content = "{\"d\":\"AQID\",\"modulus\":\"BAUG\",\"exponent\":\"AQAB\"," ++
            "\"p\":\"Bw==\",\"q\":\"CA==\",\"dp\":\"CQ==\",\"dq\":\"Cg==\",\"inverseQ\":\"Cw==\"}" },
    };
    const c = try parseCredentials(arena_state.allocator(), &files);
    try std.testing.expectEqualStrings("abc", c.client_id);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6 }, c.key.n);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 1 }, c.key.e);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, c.key.d);
    try std.testing.expectEqualSlices(u8, &.{7}, c.key.p);
    try std.testing.expectEqualSlices(u8, &.{11}, c.key.qinv);

    // The CRT values are needed: without them there is no key ring signs with.
    const old = [_]jitconfig.File{ files[0], .{ .name = ".credentials_rsaparams", .content = "{\"d\":\"AQID\",\"modulus\":\"BAUG\",\"exponent\":\"AQAB\"}" } };
    try std.testing.expectError(error.BadCredentials, parseCredentials(arena_state.allocator(), &old));
}

test "token response" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("T", try parseTokenResponse(a, "{\"access_token\":\"T\",\"expires_in\":3600}"));
    try std.testing.expectError(error.BadTokenResponse, parseTokenResponse(a, "{}"));
}
