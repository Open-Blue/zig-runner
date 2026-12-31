//! The registry side of an image pull: image references, the distribution API's manifests and
//! blobs over HTTPS, and its token auth, with a private registry's credentials when the job gives
//! them (`container: credentials:`).
//!
//! Auth is the registry's challenge, answered once per pull: a request without credentials, a
//! `401` naming a `Bearer` realm (a token service, Docker Hub's `auth.docker.io`) or `Basic`, then
//! the token (asked for with the credentials, as Basic, when there are any) or the credentials
//! themselves on every request after. Authorization is a privileged header: the network library
//! (`rust/zr-net/src/client.rs`) drops it on a redirect to another origin (a blob's CDN), as
//! Docker does. Blobs stream: the body is hashed and written to its file as it arrives, through the
//! library's queue of a fixed size, so a layer of any size costs the same memory.
//!
//! Plain HTTP only to a registry on the loopback (`localhost`, `127.0.0.1`, `[::1]`), as Docker
//! allows by default; a token realm elsewhere must be HTTPS, since the credentials go to it.

const std = @import("std");
const net_client = @import("../../net_client.zig");

const Allocator = std.mem.Allocator;
const ratelimit = @import("../../github/ratelimit.zig");
const Sha256 = @import("../../sha256.zig").Sha256;
const Landing = @import("landing.zig");
const disk = @import("../disk.zig");

/// An image reference, normalized as Docker does: `ubuntu:24.04` is
/// `docker.io/library/ubuntu:24.04`, pulled from `registry-1.docker.io`.
pub const Ref = struct {
    /// Where credentials are looked up (the reference's first part when it names a host): `docker.io` for Docker Hub.
    registry: []const u8,
    /// The host the API is reached at.
    host: []const u8,
    repository: []const u8,
    tag: []const u8 = "latest",
    /// `sha256:<hex>` when pinned; the tag is then only what it was called.
    digest: ?[]const u8 = null,

    /// The digest, or else the tag: what the manifest is asked for by.
    pub fn reference(r: Ref) []const u8 {
        return r.digest orelse r.tag;
    }

    pub fn loopback(r: Ref) bool {
        const host = hostOnly(r.host);
        return std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or
            std.mem.eql(u8, host, "[::1]");
    }

    fn scheme(r: Ref) []const u8 {
        return if (r.loopback()) "http" else "https";
    }

    pub fn format(r: Ref, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.repository.len == 0) return w.writeAll(r.registry);
        try w.print("{s}/{s}", .{ r.registry, r.repository });
        if (r.digest) |d| try w.print("@{s}", .{d}) else try w.print(":{s}", .{r.tag});
    }
};

/// The registry a `docker login` names (`ghcr.io`, `https://index.docker.io/v1/`, or "" for Docker
/// Hub), as a reference to no repository of it.
pub fn parseServer(address: []const u8) error{InvalidImageReference}!Ref {
    const at = if (std.mem.indexOf(u8, address, "://")) |i| address[i + 3 ..] else address;
    const named = at[0 .. std.mem.indexOfScalar(u8, at, '/') orelse at.len];
    const hub = named.len == 0 or std.mem.eql(u8, named, "docker.io") or
        std.mem.eql(u8, named, "index.docker.io") or std.mem.eql(u8, named, "registry-1.docker.io");
    if (!hub and !validHost(named)) return error.InvalidImageReference;
    return .{
        .registry = if (hub) "docker.io" else named,
        .host = if (hub) "registry-1.docker.io" else named,
        .repository = "",
    };
}

fn hostOnly(host_port: []const u8) []const u8 {
    if (std.mem.startsWith(u8, host_port, "[")) {
        const end = std.mem.indexOfScalar(u8, host_port, ']') orelse return host_port;
        return host_port[0 .. end + 1];
    }
    return host_port[0 .. std.mem.indexOfScalar(u8, host_port, ':') orelse host_port.len];
}

/// Parses an image reference, refusing anything that is not one (its parts go into URLs).
pub fn parseRef(arena: Allocator, image: []const u8) !Ref {
    var rest = image;
    var digest: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        digest = rest[at + 1 ..];
        rest = rest[0..at];
        if (!validDigest(digest.?)) return error.InvalidImageReference;
    }
    var tag: []const u8 = "latest";
    const last_slash = std.mem.lastIndexOfScalar(u8, rest, '/') orelse 0;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| if (colon > last_slash) {
        tag = rest[colon + 1 ..];
        rest = rest[0..colon];
        if (!validTag(tag)) return error.InvalidImageReference;
    };
    var registry: []const u8 = "docker.io";
    var repository = rest;
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const first = rest[0..slash];
        if (std.mem.indexOfAny(u8, first, ".:") != null or std.mem.eql(u8, first, "localhost")) {
            registry = first;
            repository = rest[slash + 1 ..];
        }
    }
    if (std.mem.eql(u8, registry, "index.docker.io")) registry = "docker.io";
    const hub = std.mem.eql(u8, registry, "docker.io");
    if (hub and std.mem.indexOfScalar(u8, repository, '/') == null)
        repository = try std.fmt.allocPrint(arena, "library/{s}", .{repository});
    if (!validRepository(repository) or !validHost(registry)) return error.InvalidImageReference;
    return .{
        .registry = registry,
        .host = if (hub) "registry-1.docker.io" else registry,
        .repository = repository,
        .tag = tag,
        .digest = digest,
    };
}

pub fn validDigest(d: []const u8) bool {
    const hex = std.mem.cutPrefix(u8, d, "sha256:") orelse return false;
    if (hex.len != 64) return false;
    for (hex) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

fn validTag(t: []const u8) bool {
    if (t.len == 0 or t.len > 128 or t[0] == '.' or t[0] == '-') return false;
    for (t) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return false;
    return true;
}

fn validRepository(r: []const u8) bool {
    if (r.len == 0 or r.len > 255) return false;
    var it = std.mem.splitScalar(u8, r, '/');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        if (!std.ascii.isAlphanumeric(part[0]) or !std.ascii.isAlphanumeric(part[part.len - 1]))
            return false;
        for (part) |c| {
            const ok = std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '.' or c == '_' or c == '-';
            if (!ok) return false;
        }
    }
    return true;
}

fn validHost(h: []const u8) bool {
    if (h.len == 0) return false;
    for (h) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".-:[]", c) == null)
        return false;
    return true;
}

/// A registry user and password (or token), from the job's `container: credentials:` or a Docker
/// client's `X-Registry-Auth` (`parseRegistryAuth`).
pub const Credentials = struct {
    username: []const u8,
    password: []const u8,
    /// An OAuth2 refresh token in place of the password (`docker login` to a registry that gives
    /// one, Docker's `identitytoken`): exchanged at the token realm for an access token
    /// (`Client.token`), never sent to the registry itself.
    identity_token: []const u8 = "",
    /// A bearer token for the registry itself (Docker's `registrytoken`), sent as it is where the
    /// registry asks for a token: the token service is not asked.
    registry_token: []const u8 = "",
};

/// Where a token for a registry's `Bearer` challenge comes from when not from the token service:
/// a BuildKit session's client, which asks the token service itself with its `docker login`
/// (`Auth/FetchToken`, `buildkit.zig`), so the runner's requests never carry the credentials. Null
/// when it gives none (the client fetches no tokens): the token service is then asked with
/// `Client.creds`, as without a source.
///
/// An interface its implementation embeds and recovers itself from (`@fieldParentPtr`).
pub const TokenSource = struct {
    /// The token, or null; on an error, `why` says what the source said, when it said anything.
    fetchFn: *const fn (self: *TokenSource, arena: Allocator, req: TokenRequest, why: *[]const u8) anyerror!?[]const u8,
};

/// Where a pull gets the credentials of whoever asked for it, as it reaches each registry: a
/// BuildKit session's client, which serves its `docker login` (`Auth/Credentials`, and tokens by
/// `Auth/FetchToken`; `buildkit.zig`), for a build's `FROM` and `COPY --from`.
///
/// An interface its implementation embeds and recovers itself from (`@fieldParentPtr`).
pub const CredentialSource = struct {
    /// The credentials for `host` (`Ref.host`), or null for none: the pull is then anonymous.
    credentialsFn: *const fn (self: *CredentialSource, arena: Allocator, host: []const u8) anyerror!?Credentials,
    /// Tokens for a `Bearer` challenge, when there are credentials.
    tokens: TokenSource,
};

/// What a `TokenSource` is asked: BuildKit's `FetchTokenRequest`, less its client id.
pub const TokenRequest = struct {
    /// The registry's host, as `Ref.host` (`registry-1.docker.io` for Docker Hub).
    host: []const u8,
    realm: []const u8,
    service: []const u8,
    scopes: []const []const u8,
};

/// Every manifest type a pull takes, the platform-independent lists first.
const manifest_accept = "application/vnd.oci.image.index.v1+json, " ++
    "application/vnd.docker.distribution.manifest.list.v2+json, " ++
    "application/vnd.oci.image.manifest.v1+json, " ++
    "application/vnd.docker.distribution.manifest.v2+json";

/// containerd's limit for a manifest.
pub const max_manifest = 4 << 20;

/// One pull's or push's conversation with a registry: the auth it was asked for, kept for the next
/// request.
pub const Client = struct {
    arena: Allocator,
    io: std.Io,
    ref: Ref,
    creds: ?Credentials,
    /// What a token is asked for: pulling the repository, or pushing to it as well (`push`).
    access: Access = .pull,
    /// Repositories of the same registry a push mounts blobs from (`Blob.from`): its token is asked
    /// to pull them too, or the registry would not let it mount from them.
    mount_from: []const []const u8 = &.{},
    /// Where a `Bearer` challenge's token comes from before the token service is asked itself.
    tokens: ?*TokenSource = null,
    /// `Bearer <token>` or `Basic <base64>`, once the registry asked for it.
    authorization: ?[]const u8 = null,
    /// Why the last request failed, for the job's log.
    why: []const u8 = "",
    /// The first error of the last refusal, in the registry's own error format
    /// (`{"errors":[{"code":...,"message":...}]}`), when it had one.
    registry_error: ?RegistryError = null,
    /// The last response's.
    content_type: []const u8 = "",
    /// The last response's `Docker-Content-Digest`, "" when it had none.
    content_digest: []const u8 = "",
    /// The last response's `Location` (an upload's next URL), "" when it had none.
    location: []const u8 = "",
    /// What the last 429's `Retry-After` asked for.
    retry_ms: i64 = 0,
    /// The last request's HTTP status; 0 when none came (the network failed).
    status: u16 = 0,
    /// A 429 is waited out as its `Retry-After` asks (`ratelimit`), up to `max_waits` times; off
    /// when the pull has a last known digest to fall back on instead.
    wait_on_limit: bool = true,
    /// Addresses not connected to, the registry's, its token service's and any redirect's, judged
    /// on the address each connection is made to (`net_client.Options.deny`): a reference a job
    /// chose, on a runner whose jobs may not reach them (`api_run.Runs.push`). A name the
    /// environment's proxy resolves goes through it: its egress policy is the operator's.
    deny: net_client.Deny = .none,

    fn refusedAddress(c: *Client, what: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(c.arena, "{f}: {s} is on a loopback, link-local or unspecified " ++
            "address, or redirects to one, which this runner does not reach for a job{s}", .{
            c.ref,
            what,
            if (c.deny == .local) " (RUNNER_NATIVE_REGISTRY_LOOPBACK=true allows loopback)" else "",
        });
    }

    const Access = enum { pull, push, login };

    pub const Manifest = struct {
        bytes: []const u8,
        media_type: []const u8,
        /// Of `bytes`, as computed here (never the registry's say-so).
        digest: []const u8,
    };

    /// The manifest the reference names, or `reference` (a digest from an index) instead. Asked
    /// for by digest, its bytes must hash to it.
    pub fn manifest(c: *Client, reference: []const u8) !Manifest {
        const url = try std.fmt.allocPrint(c.arena, "{s}://{s}/v2/{s}/manifests/{s}", .{
            c.ref.scheme(), c.ref.host, c.ref.repository, reference,
        });
        var body: Body = .{ .memory = .{ .arena = c.arena, .limit = max_manifest } };
        const ct = try c.get(url, manifest_accept, &body);
        var sum: [32]u8 = undefined;
        Sha256.hash(body.memory.bytes.items, &sum, .{});
        const digest = try std.fmt.allocPrint(c.arena, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)});
        if (std.mem.startsWith(u8, reference, "sha256:") and !std.mem.eql(u8, digest, reference)) {
            c.why = try std.fmt.allocPrint(c.arena, "the manifest {s} hashes to {s}", .{ reference, digest });
            return error.DigestMismatch;
        }
        return .{ .bytes = body.memory.bytes.items, .media_type = ct, .digest = digest };
    }

    /// The digest the registry says a tag names, from a HEAD request: Docker Hub does not count it
    /// toward its pull limit (docs.docker.com/docker-hub/usage/pulls: "Using GET emulates a real pull
    /// and counts towards the limit. Using HEAD won't."). Null when the answer has no valid digest
    /// (the caller then fetches the manifest). Nothing here is hashed, so it is only ever compared
    /// with a digest whose bytes were checked when they were fetched.
    pub fn head(c: *Client, reference: []const u8) !?[]const u8 {
        const url = try std.fmt.allocPrint(c.arena, "{s}://{s}/v2/{s}/manifests/{s}", .{
            c.ref.scheme(), c.ref.host, c.ref.repository, reference,
        });
        var body: Body = .{ .memory = .{ .arena = c.arena, .limit = 4096 } };
        _ = try c.request(.{ .method = .HEAD, .url = url, .accept = manifest_accept }, &body);
        return if (validDigest(c.content_digest)) c.content_digest else null;
    }

    /// A blob into `file`, or with none through `landing`, checked against its digest and size as
    /// it arrives.
    pub fn blob(c: *Client, digest: []const u8, size: u64, file: ?std.Io.File, landing: ?*Landing) !void {
        const url = try std.fmt.allocPrint(c.arena, "{s}://{s}/v2/{s}/blobs/{s}", .{
            c.ref.scheme(), c.ref.host, c.ref.repository, digest,
        });
        var body: Body = .{ .file = .{
            .file = file,
            .limit = size,
            .landing = if (landing) |l| .{ .to = l, .io = c.io } else null,
        } };
        _ = try c.get(url, "*/*", &body);
        var sum: [32]u8 = undefined;
        body.file.hash.final(&sum);
        const got = std.fmt.bytesToHex(sum, .lower);
        if (body.file.written != size or !std.mem.eql(u8, &got, digest["sha256:".len..])) {
            c.why = try std.fmt.allocPrint(c.arena, "the blob {s} came as {d} bytes hashing to " ++
                "sha256:{s}, not {d}", .{ digest, body.file.written, &got, size });
            return error.DigestMismatch;
        }
    }

    /// A blob that fits in memory (an image's config), checked against its digest.
    pub fn smallBlob(c: *Client, digest: []const u8, limit: usize) ![]const u8 {
        const url = try std.fmt.allocPrint(c.arena, "{s}://{s}/v2/{s}/blobs/{s}", .{
            c.ref.scheme(), c.ref.host, c.ref.repository, digest,
        });
        var body: Body = .{ .memory = .{ .arena = c.arena, .limit = limit } };
        _ = try c.get(url, "*/*", &body);
        var sum: [32]u8 = undefined;
        Sha256.hash(body.memory.bytes.items, &sum, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), digest["sha256:".len..])) {
            c.why = try std.fmt.allocPrint(c.arena, "the blob {s} does not hash to its digest", .{digest});
            return error.DigestMismatch;
        }
        return body.memory.bytes.items;
    }

    /// Whether the last failure, `e`, says the registry cannot answer now (the network, a 429 or a
    /// 5xx), not that the answer is no: a reference that is not there, or credentials that are wrong.
    /// Nor is it a cancel, running out of memory or a certificate the runner does not accept: the
    /// first two are not the registry's, and the last is a registry whose identity is in doubt, which
    /// no stored image stands in for.
    pub fn unavailable(c: Client, e: anyerror) bool {
        switch (e) {
            error.AddressRefused, error.Canceled, error.OutOfMemory, error.TlsUnknownIssuer, error.TlsCertificateExpired, error.TlsNameMismatch, error.TlsCertificate => return false,
            else => {},
        }
        return c.status == 0 or c.status == 429 or c.status >= 500;
    }

    // --- the push ---

    /// Pushes an image: each of `layers` (bottom first) and `config`, the blobs, then the
    /// manifest naming them under the reference's tag. A blob the registry has already is not sent
    /// (a HEAD); one with a `from` on this registry is mounted from there when the registry lets
    /// it; any other goes up in an upload session (`pushBlob`). The progress tells of the layers
    /// alone, as Docker's does: the config is no layer to the client. The manifest's digest and
    /// size, as `docker push` reports them. On failure `why` says what the registry said.
    pub fn pushImage(c: *Client, layers: []const Blob, config: Blob, o: PushOptions) !Pushed {
        std.debug.assert(c.access == .push);
        if (c.ref.digest != null) {
            c.why = try std.fmt.allocPrint(c.arena, "{f}: a push names a tag, not a digest", .{c.ref});
            return error.InvalidImageReference;
        }
        for (layers) |l| try c.pushBlob(l, o);
        try c.pushBlob(config, .{ .chunk_bytes = o.chunk_bytes });
        const bytes = try manifestOf(c.arena, config, layers);
        const digest = try digestOf(c.arena, bytes);
        try c.putManifest(c.ref.tag, oci_manifest, bytes, digest);
        return .{ .digest = digest, .size = bytes.len };
    }

    /// One blob into the repository, unless it is there already: mounted from `b.from` when it
    /// names another repository of this registry (a `201` says it was; a `202` is a registry that
    /// would not, and gives an upload session instead), else uploaded (`upload`).
    pub fn pushBlob(c: *Client, b: Blob, o: PushOptions) !void {
        const short = shortDigest(b.digest);
        o.say(.{ .digest = short, .what = .preparing });
        if (try c.blobExists(b.digest)) return o.say(.{ .digest = short, .what = .exists });
        const base = try std.fmt.allocPrint(c.arena, "{s}/v2/{s}/blobs/uploads/", .{ try c.origin(), c.ref.repository });
        var none: Body = .{ .memory = .{ .arena = c.arena, .limit = 4096 } };
        if (b.from) |from| if (!std.mem.eql(u8, from, c.ref.repository)) {
            var url: std.Io.Writer.Allocating = .init(c.arena);
            url.writer.print("{s}?mount=", .{base}) catch return error.OutOfMemory;
            std.Uri.Component.percentEncode(&url.writer, b.digest, isQueryChar) catch return error.OutOfMemory;
            url.writer.writeAll("&from=") catch return error.OutOfMemory;
            std.Uri.Component.percentEncode(&url.writer, from, isQueryChar) catch return error.OutOfMemory;
            _ = try c.request(.{ .method = .POST, .url = url.written(), .payload = "", .ok = &.{ .created, .accepted } }, &none);
            if (c.status == 201) return o.say(.{ .digest = short, .what = .mounted, .from = from });
            return c.upload(try c.uploadUrl(), b, o);
        };
        _ = try c.request(.{ .method = .POST, .url = base, .payload = "", .ok = &.{.accepted} }, &none);
        return c.upload(try c.uploadUrl(), b, o);
    }

    /// Whether the repository has the blob: a HEAD answered `200`, or `404` when it has not.
    pub fn blobExists(c: *Client, digest: []const u8) !bool {
        const url = try std.fmt.allocPrint(c.arena, "{s}/v2/{s}/blobs/{s}", .{ try c.origin(), c.ref.repository, digest });
        var none: Body = .{ .memory = .{ .arena = c.arena, .limit = 4096 } };
        _ = c.request(.{ .method = .HEAD, .url = url }, &none) catch |e| switch (e) {
            error.NotFound => {
                c.why = "";
                return false;
            },
            else => return e,
        };
        return true;
    }

    /// The blob's bytes to the upload session at `session`: in one `PUT ?digest=` (Docker's
    /// monolithic upload, which every registry takes), or, with `o.chunk_bytes`, in `PATCH`es of
    /// that many bytes, each to the `Location` the one before gave, and an empty `PUT ?digest=`
    /// that closes the session. The registry checks the bytes against the digest; the `201`'s
    /// `Docker-Content-Digest`, when it has one, is checked here too.
    fn upload(c: *Client, session: []const u8, b: Blob, o: PushOptions) !void {
        const short = shortDigest(b.digest);
        var file: ?std.Io.File = null;
        defer if (file) |f| f.close(c.io);
        if (b.bytes == null) {
            const path = b.path orelse {
                c.why = try std.fmt.allocPrint(c.arena, "{f}: the blob {s} is not in the store, and " ++
                    "the registry has it in no repository it would mount it from", .{ c.ref, b.digest });
                return error.BlobUnavailable;
            };
            file = try std.Io.Dir.cwd().openFile(c.io, path, .{});
        }
        var url = session;
        var sent: u64 = 0;
        o.say(.{ .digest = short, .what = .pushing, .total = b.size });
        var none: Body = .{ .memory = .{ .arena = c.arena, .limit = 4096 } };
        if (o.chunk_bytes > 0) {
            while (sent < b.size) {
                const n = @min(o.chunk_bytes, b.size - sent);
                var src: Source = .{ .io = c.io, .file = file, .bytes = b.bytes, .offset = sent, .body = .{
                    .len = std.math.cast(usize, n) orelse return error.BlobTooLarge,
                    .writeFn = Source.write,
                } };
                const range = try std.fmt.allocPrint(c.arena, "{d}-{d}", .{ sent, sent + n - 1 });
                _ = try c.request(.{
                    .method = .PATCH,
                    .url = url,
                    .content_type = "application/octet-stream",
                    .content_range = range,
                    .upload = &src.body,
                    .ok = &.{.accepted},
                    .max_redirects = 0,
                    .deadline = uploadDeadline(n),
                }, &none);
                sent += n;
                url = try c.uploadUrl();
                o.say(.{ .digest = short, .what = .pushing, .bytes = sent, .total = b.size });
            }
            _ = try c.request(.{
                .method = .PUT,
                .url = try withDigest(c.arena, url, b.digest),
                .payload = "",
                .ok = &.{.created},
                .max_redirects = 0,
            }, &none);
        } else {
            var src: Source = .{ .io = c.io, .file = file, .bytes = b.bytes, .offset = 0, .body = .{
                .len = std.math.cast(usize, b.size) orelse return error.BlobTooLarge,
                .writeFn = Source.write,
            } };
            _ = try c.request(.{
                .method = .PUT,
                .url = try withDigest(c.arena, url, b.digest),
                .content_type = "application/octet-stream",
                .upload = &src.body,
                .ok = &.{.created},
                .max_redirects = 0,
                .deadline = uploadDeadline(b.size),
            }, &none);
        }
        if (c.content_digest.len > 0 and !std.mem.eql(u8, c.content_digest, b.digest)) {
            c.why = try std.fmt.allocPrint(c.arena, "{f}: the registry took the blob {s} as {s}", .{
                c.ref, b.digest, c.content_digest,
            });
            return error.DigestMismatch;
        }
        o.say(.{ .digest = short, .what = .pushed, .bytes = b.size, .total = b.size });
    }

    /// The manifest `bytes` (of type `media_type`, hashing to `digest`) under `reference`.
    pub fn putManifest(c: *Client, reference: []const u8, media_type: []const u8, bytes: []const u8, digest: []const u8) !void {
        const url = try std.fmt.allocPrint(c.arena, "{s}/v2/{s}/manifests/{s}", .{ try c.origin(), c.ref.repository, reference });
        var none: Body = .{ .memory = .{ .arena = c.arena, .limit = 4096 } };
        _ = try c.request(.{
            .method = .PUT,
            .url = url,
            .content_type = media_type,
            .payload = bytes,
            .ok = &.{.created},
            .max_redirects = 0,
        }, &none);
        if (c.content_digest.len > 0 and !std.mem.eql(u8, c.content_digest, digest)) {
            c.why = try std.fmt.allocPrint(c.arena, "{f}: the registry took the manifest {s} as {s}", .{
                c.ref, digest, c.content_digest,
            });
            return error.DigestMismatch;
        }
    }

    /// The last response's `Location` as a URL: a path is on the registry's origin; a URL
    /// elsewhere must be HTTPS (it gets the blob, though not the credentials: `once`).
    fn uploadUrl(c: *Client) ![]const u8 {
        const loc = c.location;
        if (std.mem.startsWith(u8, loc, "/") and !std.mem.startsWith(u8, loc, "//"))
            return std.fmt.allocPrint(c.arena, "{s}{s}", .{ try c.origin(), loc });
        if (loc.len > 0) if (std.Uri.parse(loc)) |u| {
            if (std.mem.eql(u8, u.scheme, "https") or c.sameOrigin(loc)) return loc;
        } else |_| {};
        c.why = try std.fmt.allocPrint(c.arena, "{f}: the registry gave the upload no usable " ++
            "location ({s})", .{ c.ref, if (loc.len > 0) loc else "none" });
        return error.BadLocation;
    }

    const max_waits = 2;

    /// Whether the registry takes `creds`, as Docker's daemon asks for a `docker login`: its API's
    /// root, answering the challenge. `why` says why not.
    pub fn login(c: *Client) !void {
        c.access = .login;
        var body: Body = .{ .memory = .{ .arena = c.arena, .limit = 64 * 1024 } };
        _ = try c.get(try std.fmt.allocPrint(c.arena, "{s}/v2/", .{try c.origin()}), "*/*", &body);
    }

    /// GET `url` into `body`, answering one auth challenge. The response's content type.
    fn get(c: *Client, url: []const u8, accept: []const u8, body: *Body) ![]const u8 {
        return c.request(.{ .url = url, .accept = accept }, body);
    }

    /// A request as `request` sends it. A pull's are GETs and HEADs answered 200; a push's send
    /// bodies and are answered 201 or 202.
    const Send = struct {
        method: std.http.Method = .GET,
        url: []const u8,
        accept: []const u8 = "*/*",
        /// The body's type, when it has one.
        content_type: ?[]const u8 = null,
        /// `Content-Range` of a chunk (`Client.upload`).
        content_range: ?[]const u8 = null,
        payload: ?[]const u8 = null,
        /// A body read as it is sent, in place of `payload`.
        upload: ?*const net_client.Body = null,
        /// The statuses that answer it; any other is a refusal.
        ok: []const std.http.Status = &.{.ok},
        max_redirects: u32 = max_redirects,
        deadline: std.Io.Duration = head_deadline,
    };

    /// `s`, answering one auth challenge, waiting out a 429 as it asks (`max_waits` times), and
    /// sending a body again on a connection of its own once, when the kept one it began on turned
    /// out to be closed. The response's content type.
    fn request(c: *Client, s: Send, body: *Body) ![]const u8 {
        var challenged = false;
        var fresh = false;
        var waits: u6 = 0;
        while (true) {
            var challenge: ?[]const u8 = null;
            c.retry_ms = 0;
            const ct = c.once(s, body, &challenge, fresh) catch |e| {
                if (e == error.HttpStatus and c.status == 429 and c.wait_on_limit and waits < max_waits) {
                    // What it asked for, else 1 s, 2 s: each wait is at most `ratelimit.max_wait_ms`, and there are at most `max_waits`.
                    const ms = if (c.retry_ms > 0) c.retry_ms else @as(i64, 1000) << waits;
                    waits += 1;
                    std.log.info("registry: {s} answered 429; waiting {d} ms", .{ c.ref.host, ms });
                    try c.io.sleep(.fromMilliseconds(ms), .awake);
                    continue;
                }
                if (e == error.StaleConnection and !fresh) {
                    fresh = true;
                    continue;
                }
                return e;
            };
            const ch = challenge orelse return ct;
            if (challenged) {
                c.why = try std.fmt.allocPrint(c.arena, "{f}: unauthorized{s}", .{
                    c.ref, if (c.creds == null) " (a private image needs `credentials:`)" else "",
                });
                return error.Unauthorized;
            }
            challenged = true;
            try c.answer(ch);
        }
    }

    /// One request, its redirects followed by the network library (up to `max_redirects`, which
    /// keeps `Authorization` for the registry's own origin only: never for where a redirect leads, a
    /// blob's CDN with a signed URL of its own). A 401 sets `challenge` (its `WWW-Authenticate`)
    /// and returns. The response's content type.
    ///
    /// A kept-alive connection the server closed (Docker Hub does, after about a minute idle: the
    /// runner's next pull, minutes or hours later, found it dead, razorbill 2026-11-01) is replaced
    /// by the library before anything is sent, or the request sent again on a new one when it was
    /// refused at once, so there is nothing to retry here but a body (`request`).
    ///
    /// `Authorization` goes only to the registry's own origin: an upload's `Location` may name
    /// another (a storage service with a signed URL), which gets the request without it.
    fn once(c: *Client, s: Send, body: *Body, challenge: *?[]const u8, fresh: bool) ![]const u8 {
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(c.arena, .{ .name = "Accept", .value = s.accept });
        if (c.authorization) |a| if (c.sameOrigin(s.url))
            try headers.append(c.arena, .{ .name = "Authorization", .value = a });
        if (s.content_type) |t| try headers.append(c.arena, .{ .name = "Content-Type", .value = t });
        if (s.content_range) |r| try headers.append(c.arena, .{ .name = "Content-Range", .value = r });
        c.status = 0;
        c.content_digest = "";
        c.location = "";
        c.registry_error = null;
        var stream = net_client.open(c.arena, c.io, .{
            .method = s.method,
            .url = s.url,
            .headers = headers.items,
            .payload = s.payload,
            .upload = s.upload,
            .fresh = fresh,
            .max_redirects = s.max_redirects,
            .max_response = body.limit(),
            .deadline = s.deadline,
            .read_idle = read_idle,
            .deny = c.deny,
            .deny_via_proxy = true,
        }) catch |e| {
            if (e == error.TooManyRedirects) c.why = try std.fmt.allocPrint(c.arena, "{s}: too many redirects", .{s.url});
            if (e == error.AddressRefused) c.why = try c.refusedAddress(c.ref.host);
            return e;
        };
        defer stream.close();
        const status = stream.status;
        c.status = @backingInt(status);
        c.content_type = "";
        if (stream.header("docker-content-digest")) |d| c.content_digest = try c.arena.dupe(u8, std.mem.trim(u8, d, " "));
        if (stream.header("location")) |l| c.location = try c.arena.dupe(u8, std.mem.trim(u8, l, " "));
        if (status == .too_many_requests) c.retry_ms = ratelimit.parse(
            status,
            stream.header("retry-after"),
            null,
            null,
            std.Io.Clock.real.now(c.io).toMilliseconds(),
        );
        if (stream.header("content-type")) |ct| {
            c.content_type = try c.arena.dupe(u8, std.mem.trim(u8, ct[0 .. std.mem.indexOfScalar(u8, ct, ';') orelse ct.len], " "));
        }
        if (status == .unauthorized) if (stream.header("www-authenticate")) |ch| {
            challenge.* = try c.arena.dupe(u8, ch);
            // Its small body is read, so that the connection is kept for the next request.
            _ = stream.discard(64 * 1024);
            return c.content_type;
        };
        if (std.mem.indexOfScalar(std.http.Status, s.ok, status) == null) {
            var err_body: Body = .{ .memory = .{ .arena = c.arena, .limit = 4096 } };
            // What cannot be read of the body is left out of the message; running out of memory is not.
            err_body.take(&stream) catch |e| {
                // Nor is a cancel: the job stops, and it is not the registry's answer.
                if (e == error.OutOfMemory or e == error.Canceled) return e;
                std.log.debug("registry: the error body was cut short: {t}", .{e});
            };
            const text = std.mem.trim(u8, err_body.memory.bytes.items, " \n");
            // The registry's own words when it gave them in its format, else the body as it is.
            c.registry_error = try parseRegistryError(c.arena, text);
            c.why = if (c.registry_error) |re|
                try std.fmt.allocPrint(c.arena, "{f}: HTTP {d} {s}{s}{s}", .{
                    c.ref, @backingInt(status), re.code, if (re.message.len > 0) ": " else "", re.message,
                })
            else
                try std.fmt.allocPrint(c.arena, "{f}: HTTP {d} {s}", .{ c.ref, @backingInt(status), text });
            return if (status == .not_found) error.NotFound else error.HttpStatus;
        }
        try body.take(&stream);
        return c.content_type;
    }

    /// `scheme://host` of the registry, as its URLs begin.
    fn origin(c: Client) ![]const u8 {
        return std.fmt.allocPrint(c.arena, "{s}://{s}", .{ c.ref.scheme(), c.ref.host });
    }

    /// Whether `url` is on the registry's own origin (its scheme, host and port).
    fn sameOrigin(c: Client, url: []const u8) bool {
        const rest = std.mem.cutPrefix(u8, url, c.ref.scheme()) orelse return false;
        const authority = std.mem.cutPrefix(u8, rest, "://") orelse return false;
        if (!std.ascii.startsWithIgnoreCase(authority, c.ref.host)) return false;
        const tail = authority[c.ref.host.len..];
        return tail.len == 0 or tail[0] == '/' or tail[0] == '?';
    }

    const max_redirects = 5;
    /// The head of a response, and a silence in a body: a registry that says nothing for this long
    /// is not going to (the pull's own deadline bounds the whole: `Backend.pull_deadline`).
    const head_deadline: std.Io.Duration = .fromSeconds(60);
    const read_idle: std.Io.Duration = .fromSeconds(60);

    /// Sets `authorization` from a 401's challenge.
    fn answer(c: *Client, challenge: []const u8) !void {
        const ch = try parseChallenge(c.arena, challenge);
        switch (ch.scheme) {
            .basic => {
                const cr = c.creds orelse {
                    c.why = try std.fmt.allocPrint(c.arena, "{f}: the registry asks for a " ++
                        "password (a private image needs `credentials:`)", .{c.ref});
                    return error.Unauthorized;
                };
                // A refresh token is for a token realm, and a registry token is a bearer token: a
                // registry of Basic auth takes neither.
                if (cr.identity_token.len > 0 or cr.registry_token.len > 0) {
                    c.why = try std.fmt.allocPrint(c.arena, "{f}: the registry asks for a " ++
                        "password, and the credentials are {s} token", .{
                        c.ref, if (cr.identity_token.len > 0) "an identity" else "a registry",
                    });
                    return error.Unauthorized;
                }
                c.authorization = try basic(c.arena, cr);
            },
            .bearer => {
                const given: []const u8 = if (c.creds) |cr| cr.registry_token else "";
                const t = if (given.len > 0) given else if (try c.sourced(ch)) |t| t else try c.token(ch);
                c.authorization = try std.fmt.allocPrint(c.arena, "Bearer {s}", .{t});
            },
        }
    }

    /// A token from `tokens`, for the scopes `token` would ask for; null when there is no source
    /// or it gives none.
    fn sourced(c: *Client, ch: Challenge) !?[]const u8 {
        const src = c.tokens orelse return null;
        var why: []const u8 = "";
        const got = src.fetchFn(src, c.arena, .{
            .host = c.ref.host,
            .realm = ch.realm,
            .service = ch.service orelse "",
            .scopes = try c.tokenScopes(),
        }, &why) catch |e| {
            if (e == error.OutOfMemory or e == error.Canceled) return e;
            c.why = if (why.len > 0)
                try std.fmt.allocPrint(c.arena, "{f}: the client's token: {s}", .{ c.ref, why })
            else
                try std.fmt.allocPrint(c.arena, "{f}: the client's token: {t}", .{ c.ref, e });
            return error.Unauthorized;
        };
        const t = got orelse return null;
        if (t.len == 0) return null;
        return t;
    }

    /// A token from the realm the challenge names, for this repository's `access` (and pulling
    /// those a push mounts from): asked for with the credentials as Basic, or, for an identity
    /// token, by OAuth2's refresh grant (a POST of the form Docker's client sends).
    fn token(c: *Client, ch: Challenge) ![]const u8 {
        const realm = std.Uri.parse(ch.realm) catch {
            c.why = try std.fmt.allocPrint(c.arena, "{f}: the registry's token realm is not a URL", .{c.ref});
            return error.Unauthorized;
        };
        if (!std.mem.eql(u8, realm.scheme, "https") and !c.ref.loopback()) {
            c.why = try std.fmt.allocPrint(c.arena, "{f}: the registry's token realm is not HTTPS", .{c.ref});
            return error.Unauthorized;
        }
        const scopes = try c.tokenScopes();
        const refresh: ?[]const u8 = if (c.creds) |cr|
            (if (cr.identity_token.len > 0) cr.identity_token else null)
        else
            null;
        const url = if (refresh != null) ch.realm else try tokenUrl(c.arena, ch, scopes);
        const auth: ?[]const u8 = if (refresh == null) if (c.creds) |cr| try basic(c.arena, cr) else null else null;
        const form: ?[]const u8 = if (refresh) |r| try oauthForm(c.arena, ch, scopes, r) else null;
        var headers: std.ArrayList(std.http.Header) = .empty;
        if (auth) |a| try headers.append(c.arena, .{ .name = "Authorization", .value = a });
        if (form != null) try headers.append(c.arena, .{
            .name = "Content-Type",
            .value = "application/x-www-form-urlencoded",
        });
        // No redirect is followed: the credentials would go with it (see `once`). The library
        // replaces a kept connection the token service had closed by itself.
        const res = net_client.fetch(c.arena, c.io, .{
            .method = if (form != null) .POST else .GET,
            .url = url,
            .headers = headers.items,
            .payload = form,
            .max_redirects = 0,
            .max_response = 1 << 20,
            .deny = c.deny,
            .deny_via_proxy = true,
        }) catch |e| {
            // A cancel is the job's, not the token service's refusal: it is returned as it is.
            if (e == error.OutOfMemory or e == error.Canceled) return e;
            if (e == error.AddressRefused) {
                c.why = try c.refusedAddress("its token service");
                return e;
            }
            c.why = try std.fmt.allocPrint(c.arena, "{f}: the token service: {s}", .{ c.ref, @errorName(e) });
            return error.Unauthorized;
        };
        if (res.status != .ok) {
            c.why = try std.fmt.allocPrint(c.arena, "{f}: the token service answered HTTP {d}{s}", .{
                c.ref,
                @backingInt(res.status),
                if (c.creds == null) " (a private image needs `credentials:`)" else " (are the credentials right?)",
            });
            return error.Unauthorized;
        }
        const T = struct { token: ?[]const u8 = null, access_token: ?[]const u8 = null };
        const t = std.json.parseFromSliceLeaky(T, c.arena, res.body, .{
            .ignore_unknown_fields = true,
        }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Unauthorized;
        return t.token orelse t.access_token orelse error.Unauthorized;
    }

    /// The scopes a token is asked for: `repository:<name>:pull` for a pull, `pull,push` for a
    /// push (Docker's order), and `pull` on each repository it mounts from.
    fn tokenScopes(c: Client) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (c.access == .login) return out.items;
        try out.append(c.arena, try std.fmt.allocPrint(c.arena, "repository:{s}:{s}", .{
            c.ref.repository, if (c.access == .push) "pull,push" else "pull",
        }));
        for (c.mount_from) |from| {
            if (std.mem.eql(u8, from, c.ref.repository)) continue;
            try out.append(c.arena, try std.fmt.allocPrint(c.arena, "repository:{s}:pull", .{from}));
        }
        return out.items;
    }
};

/// A blob of an image being pushed (`Client.pushImage`).
pub const Blob = struct {
    /// `sha256:<hex>` of its bytes, as stored.
    digest: []const u8,
    size: u64,
    media_type: []const u8,
    /// Its bytes, when they are in memory (an image's config); else
    bytes: ?[]const u8 = null,
    /// the file of the store holding exactly them. Null for neither: a blob only a mount, or the
    /// registry having it already, can put there.
    path: ?[]const u8 = null,
    /// Another repository of the same registry it may be mounted from (the base image's).
    from: ?[]const u8 = null,
};

pub const Pushed = struct {
    /// The manifest's digest: what the tag names now.
    digest: []const u8,
    size: usize,
};

pub const PushOptions = struct {
    /// A blob goes up in `PATCH`es of this many bytes; 0 for one `PUT`.
    chunk_bytes: u64 = 0,
    /// Told of each blob's progress, as `docker push` shows it.
    progress: ?Progress = null,

    fn say(o: PushOptions, e: Progress.Event) void {
        if (o.progress) |p| p.eventFn(p.ptr, e);
    }
};

/// What a push tells of each blob, in the order of Docker's push progress: `Preparing`, then
/// `Layer already exists`, `Mounted from <repo>`, or `Pushing` and `Pushed`.
pub const Progress = struct {
    ptr: *anyopaque,
    eventFn: *const fn (ptr: *anyopaque, e: Event) void,

    pub const Event = struct {
        /// The digest's first 12 hex digits, as Docker names a layer in its progress.
        digest: []const u8,
        what: What,
        /// The repository it was mounted from.
        from: []const u8 = "",
        bytes: u64 = 0,
        total: u64 = 0,
    };
    pub const What = enum { preparing, exists, mounted, pushing, pushed };
};

pub const oci_manifest = "application/vnd.oci.image.manifest.v1+json";
pub const oci_config = "application/vnd.oci.image.config.v1+json";
pub const oci_layer_gzip = "application/vnd.oci.image.layer.v1.tar+gzip";

/// An OCI image manifest of `config` and `layers` (bottom first): its bytes are what its digest is
/// of, so they are made once and sent as they are.
pub fn manifestOf(arena: Allocator, config: Blob, layers: []const Blob) Allocator.Error![]const u8 {
    const Desc = struct { mediaType: []const u8, digest: []const u8, size: u64 };
    const descs = try arena.alloc(Desc, layers.len);
    for (descs, layers) |*d, l| d.* = .{ .mediaType = l.media_type, .digest = l.digest, .size = l.size };
    const doc: struct { schemaVersion: u32, mediaType: []const u8, config: Desc, layers: []const Desc } = .{
        .schemaVersion = 2,
        .mediaType = oci_manifest,
        .config = .{ .mediaType = config.media_type, .digest = config.digest, .size = config.size },
        .layers = descs,
    };
    return std.json.Stringify.valueAlloc(arena, doc, .{});
}

/// `sha256:<hex>` of `bytes`.
pub fn digestOf(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var sum: [32]u8 = undefined;
    Sha256.hash(bytes, &sum, .{});
    return std.fmt.allocPrint(arena, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)});
}

fn shortDigest(digest: []const u8) []const u8 {
    const hex = std.mem.cutPrefix(u8, digest, "sha256:") orelse digest;
    return hex[0..@min(hex.len, 12)];
}

/// `url` with the `digest=` an upload is closed with, after its own query (`_state=` and the like).
fn withDigest(arena: Allocator, url: []const u8, digest: []const u8) Allocator.Error![]const u8 {
    const sep: u8 = if (std.mem.indexOfScalar(u8, url, '?') == null) '?' else '&';
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.print("{s}{c}digest=", .{ url, sep }) catch return error.OutOfMemory;
    std.Uri.Component.percentEncode(&out.writer, digest, isQueryChar) catch return error.OutOfMemory;
    return out.written();
}

/// How long one upload request may take: a request's deadline, and as long again for each
/// `upload_rate` bytes of it (a Raspberry Pi on a slow uplink), at most `upload_max`.
fn uploadDeadline(bytes: u64) std.Io.Duration {
    const s = Client.head_deadline.toSeconds() + std.math.lossyCast(i64, @min(bytes / upload_rate, upload_max_s));
    return .fromSeconds(@min(s, upload_max_s));
}

/// The slowest upload a blob's deadline allows for: 128 KiB/s, about 1 Mbit/s.
const upload_rate = 128 * 1024;
/// Six hours: the job's own timeout is what bounds a push, and it is less.
const upload_max_s = 6 * 3600;

/// A blob's bytes as the network library sends them: from memory, or read from its file at
/// `offset` (the chunk being sent), anew on each attempt.
const Source = struct {
    body: net_client.Body,
    io: std.Io,
    file: ?std.Io.File,
    bytes: ?[]const u8,
    offset: u64,

    fn write(b: *const net_client.Body, w: *std.Io.Writer) anyerror!void {
        const src: *const Source = @fieldParentPtr("body", b);
        if (src.bytes) |bytes| {
            const from = std.math.cast(usize, src.offset) orelse return error.BlobTooLarge;
            return w.writeAll(bytes[from..][0..b.len]);
        }
        var buf: [64 * 1024]u8 = undefined;
        var r = src.file.?.reader(src.io, &buf);
        r.seekTo(src.offset) catch |e| return r.err orelse e;
        // A read that failed for a cancel is the cancel, which the call returns as it is.
        r.interface.streamExact64(w, b.len) catch |e| return r.err orelse e;
    }
};

/// The first error of a registry's refusal: `{"errors":[{"code":"...","message":"..."}]}`
/// (the distribution spec's error format).
const RegistryError = struct { code: []const u8, message: []const u8 };

/// The first error of `body` in the registry's format, or null when it is not in it.
fn parseRegistryError(arena: Allocator, body: []const u8) Allocator.Error!?RegistryError {
    const E = struct { code: []const u8 = "", message: []const u8 = "" };
    const Doc = struct { errors: []const E = &.{} };
    const doc = std.json.parseFromSliceLeaky(Doc, arena, body, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (doc.errors.len == 0 or doc.errors[0].code.len == 0) return null;
    // Shown in a log line: a registry's text, so cut and never more than one line.
    const message = try arena.dupe(u8, doc.errors[0].message[0..@min(doc.errors[0].message.len, 512)]);
    std.mem.replaceScalar(u8, message, '\n', ' ');
    return .{ .code = doc.errors[0].code[0..@min(doc.errors[0].code.len, 64)], .message = message };
}

/// The credentials of a Docker client's `X-Registry-Auth` header: base64 (URL-safe, as the CLI
/// writes it, or standard; padded or not) of a JSON `AuthConfig`: `username` and `password`,
/// `auth` (base64 of `user:password`), `identitytoken`, or `registrytoken`. Null for none (`{}`,
/// or an empty header): an anonymous push. Nothing of it is ever logged; an error says only that
/// it is malformed.
pub fn parseRegistryAuth(arena: Allocator, header: []const u8) error{ OutOfMemory, BadRegistryAuth }!?Credentials {
    const text = std.mem.trim(u8, header, " ");
    if (text.len == 0) return null;
    return parseAuthConfig(arena, try decodeBase64(arena, text) orelse return error.BadRegistryAuth);
}

/// The same credentials from the JSON itself, as `docker login` sends it.
pub fn parseAuthConfig(arena: Allocator, json: []const u8) error{ OutOfMemory, BadRegistryAuth }!?Credentials {
    const A = struct {
        username: []const u8 = "",
        password: []const u8 = "",
        auth: []const u8 = "",
        identitytoken: []const u8 = "",
        registrytoken: []const u8 = "",
    };
    const a = std.json.parseFromSliceLeaky(A, arena, json, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else error.BadRegistryAuth;
    if (a.registrytoken.len > 0)
        return .{ .username = a.username, .password = "", .registry_token = a.registrytoken };
    if (a.identitytoken.len > 0) return .{ .username = a.username, .password = "", .identity_token = a.identitytoken };
    if (a.username.len > 0 or a.password.len > 0) return .{ .username = a.username, .password = a.password };
    if (a.auth.len > 0) {
        const plain = try decodeBase64(arena, a.auth) orelse return error.BadRegistryAuth;
        const colon = std.mem.indexOfScalar(u8, plain, ':') orelse return error.BadRegistryAuth;
        return .{ .username = plain[0..colon], .password = plain[colon + 1 ..] };
    }
    return null;
}

/// `text` decoded from any of base64's four common forms; null when it is none of them.
fn decodeBase64(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    for ([_]std.base64.Codecs{ std.base64.url_safe, std.base64.standard, std.base64.url_safe_no_pad, std.base64.standard_no_pad }) |codec| {
        const n = codec.Decoder.calcSizeForSlice(text) catch continue;
        const out = try arena.alloc(u8, n);
        codec.Decoder.decode(out, text) catch continue;
        return out;
    }
    return null;
}

/// The URL a token is asked at: the challenge's realm with the service and each scope.
fn tokenUrl(arena: Allocator, ch: Challenge, scopes: []const []const u8) Allocator.Error![]const u8 {
    var url: std.Io.Writer.Allocating = .init(arena);
    // Only `url` is written to, and a writer that allocates fails for one reason.
    writeTokenUrl(&url.writer, ch, scopes) catch return error.OutOfMemory;
    return url.written();
}

fn writeTokenUrl(w: *std.Io.Writer, ch: Challenge, scopes: []const []const u8) !void {
    try w.writeAll(ch.realm);
    try w.writeByte(if (std.mem.indexOfScalar(u8, ch.realm, '?') == null) '?' else '&');
    if (ch.service) |s| {
        try w.writeAll("service=");
        try std.Uri.Component.percentEncode(w, s, isQueryChar);
        try w.writeByte('&');
    }
    for (scopes, 0..) |scope, i| {
        if (i > 0) try w.writeByte('&');
        try w.writeAll("scope=");
        try std.Uri.Component.percentEncode(w, scope, isQueryChar);
    }
}

/// OAuth2's refresh grant, as Docker's client posts it to a token realm for an identity token.
fn oauthForm(arena: Allocator, ch: Challenge, scopes: []const []const u8, refresh: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeOauthForm(&out.writer, ch, scopes, refresh) catch return error.OutOfMemory;
    return out.written();
}

fn writeOauthForm(w: *std.Io.Writer, ch: Challenge, scopes: []const []const u8, refresh: []const u8) !void {
    try w.writeAll("grant_type=refresh_token&client_id=zig-runner&refresh_token=");
    try std.Uri.Component.percentEncode(w, refresh, isQueryChar);
    if (ch.service) |s| {
        try w.writeAll("&service=");
        try std.Uri.Component.percentEncode(w, s, isQueryChar);
    }
    try w.writeAll("&scope=");
    for (scopes, 0..) |scope, i| {
        if (i > 0) try w.writeAll("%20");
        try std.Uri.Component.percentEncode(w, scope, isQueryChar);
    }
}

fn isQueryChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~';
}

fn basic(arena: Allocator, cr: Credentials) ![]const u8 {
    const plain = try std.fmt.allocPrint(arena, "{s}:{s}", .{ cr.username, cr.password });
    const enc = std.base64.standard.Encoder;
    const out = try arena.alloc(u8, enc.calcSize(plain.len));
    return std.fmt.allocPrint(arena, "Basic {s}", .{enc.encode(out, plain)});
}

/// Where a response's body goes: memory up to a limit, or a file, hashed, up to the blob's size.
pub const Body = union(enum) {
    memory: struct { arena: Allocator, limit: usize, bytes: std.ArrayList(u8) = .empty },
    file: struct {
        file: ?std.Io.File,
        limit: u64,
        written: u64 = 0,
        hash: Sha256 = .init(.{}),
        /// Data waiting for its write (`write_batch`), allocated by `take` and freed by it.
        pending: []u8 = &.{},
        pending_len: usize = 0,
        /// Told of each write, for a reader of the file while it grows.
        landing: ?struct { to: *Landing, io: std.Io } = null,
    },

    /// The data of a file body that waits for its write, written.
    fn flush(b: *Body) !void {
        if (b.* != .file) return;
        const f = &b.file;
        if (f.pending_len == 0) return;
        const data = f.pending[0..f.pending_len];
        if (f.file) |file| {
            try writeAll(file, data);
            // Into the store: its floor is looked at every so often (`disk.grew`).
            disk.grew(data.len);
            if (f.landing) |l| l.to.add(l.io, data.len);
        } else if (f.landing) |l| try l.to.pass(l.io, data);
        f.pending_len = 0;
    }

    /// The most the body may have: the network library cuts a response off there.
    fn limit(b: Body) usize {
        return switch (b) {
            .memory => |m| m.limit,
            .file => |f| std.math.lossyCast(usize, f.limit),
        };
    }

    /// A file's data is written in pieces of this size, not in the 64 KiB the stream is read in: a
    /// layer is 16,000 `write`s a GiB less (a standalone benchmark of the receive paths measured a
    /// GiB at 24,900 to 38,000 system calls, half of them these writes).
    const write_batch = 1 << 20;

    pub fn take(b: *Body, stream: *net_client.Stream) !void {
        defer if (b.* == .file) {
            std.heap.page_allocator.free(b.file.pending);
            b.file.pending = &.{};
        };
        if (b.* == .file) b.file.pending = try std.heap.page_allocator.alloc(u8, write_batch);
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = stream.read(&buf) catch |e| switch (e) {
                // The library's limit is this one: the same error as before.
                error.BodyTooLarge => return error.ResponseTooLarge,
                else => return e,
            };
            if (n == 0) return b.flush();
            switch (b.*) {
                .memory => |*m| {
                    if (m.bytes.items.len + n > m.limit) return error.ResponseTooLarge;
                    try m.bytes.appendSlice(m.arena, buf[0..n]);
                },
                .file => |*f| {
                    if (f.written + n > f.limit) return error.ResponseTooLarge;
                    f.hash.update(buf[0..n]);
                    if (f.pending_len + n > f.pending.len) try b.flush();
                    @memcpy(f.pending[f.pending_len..][0..n], buf[0..n]);
                    f.pending_len += n;
                    f.written += n;
                },
            }
        }
    }
};

/// A refusal for room is that (`error.NoSpaceLeft`, `error.DiskQuota`), which the pull says as
/// such (`disk.noRoom`); any other failure is `WriteFailed`.
fn writeAll(file: std.Io.File, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = std.os.linux.write(file.handle, rest.ptr, rest.len);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            else => |e| return disk.roomError(e) orelse error.WriteFailed,
        }
    }
}

const Challenge = struct {
    scheme: enum { bearer, basic },
    realm: []const u8 = "",
    service: ?[]const u8 = null,
};

/// `Bearer realm="...",service="...",scope="..."` or `Basic realm="..."`.
pub fn parseChallenge(arena: Allocator, text: []const u8) !Challenge {
    const t = std.mem.trim(u8, text, " ");
    const sp = std.mem.indexOfScalar(u8, t, ' ') orelse t.len;
    const scheme = t[0..sp];
    var ch: Challenge = if (std.ascii.eqlIgnoreCase(scheme, "bearer"))
        .{ .scheme = .bearer }
    else if (std.ascii.eqlIgnoreCase(scheme, "basic"))
        .{ .scheme = .basic }
    else
        return error.UnsupportedAuth;
    var rest = t[sp..];
    while (true) {
        rest = std.mem.trimStart(u8, rest, " ,");
        if (rest.len == 0) break;
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse break;
        const key = std.mem.trim(u8, rest[0..eq], " ");
        rest = rest[eq + 1 ..];
        var value: []const u8 = undefined;
        if (rest.len > 0 and rest[0] == '"') {
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 1;
            while (i < rest.len and rest[i] != '"') : (i += 1) {
                if (rest[i] == '\\' and i + 1 < rest.len) i += 1;
                try out.append(arena, rest[i]);
            }
            value = out.items;
            rest = if (i < rest.len) rest[i + 1 ..] else "";
        } else {
            const end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
            value = std.mem.trim(u8, rest[0..end], " ");
            rest = rest[end..];
        }
        if (std.ascii.eqlIgnoreCase(key, "realm")) ch.realm = value;
        if (std.ascii.eqlIgnoreCase(key, "service")) ch.service = value;
    }
    if (ch.scheme == .bearer and ch.realm.len == 0) return error.UnsupportedAuth;
    return ch;
}

// --- tests ---

const testing = std.testing;

test "native oci references are normalized as Docker's, and anything else is refused" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const hex = "fe81560990fae86dc4743202b2cb4d3df98d0bcf949173cecef15ce1127ef852";
    const cases = [_]struct { in: []const u8, registry: []const u8, host: []const u8, repo: []const u8, ref: []const u8 }{
        .{ .in = "ubuntu:24.04", .registry = "docker.io", .host = "registry-1.docker.io", .repo = "library/ubuntu", .ref = "24.04" },
        .{ .in = "ubuntu", .registry = "docker.io", .host = "registry-1.docker.io", .repo = "library/ubuntu", .ref = "latest" },
        .{ .in = "ubuntu:24.04@sha256:" ++ hex, .registry = "docker.io", .host = "registry-1.docker.io", .repo = "library/ubuntu", .ref = "sha256:" ++ hex },
        .{ .in = "bitnami/postgresql:17", .registry = "docker.io", .host = "registry-1.docker.io", .repo = "bitnami/postgresql", .ref = "17" },
        .{ .in = "ghcr.io/acme/app/img:1.2", .registry = "ghcr.io", .host = "ghcr.io", .repo = "acme/app/img", .ref = "1.2" },
        .{ .in = "localhost:5000/db", .registry = "localhost:5000", .host = "localhost:5000", .repo = "db", .ref = "latest" },
        .{ .in = "docker.io/library/node:20", .registry = "docker.io", .host = "registry-1.docker.io", .repo = "library/node", .ref = "20" },
    };
    for (cases) |c| {
        const r = try parseRef(arena, c.in);
        try testing.expectEqualStrings(c.registry, r.registry);
        try testing.expectEqualStrings(c.host, r.host);
        try testing.expectEqualStrings(c.repo, r.repository);
        try testing.expectEqualStrings(c.ref, r.reference());
    }
    for ([_][]const u8{ "Ubuntu", "ubuntu:", "ubuntu@sha256:abc", "a/../b", "ghcr.io/a b", "x:t/../../y", "ghcr.io/acme/img:1?x", "" }) |bad|
        try testing.expectError(error.InvalidImageReference, parseRef(arena, bad));
    try testing.expect((try parseRef(arena, "127.0.0.1:5000/x")).loopback());
    try testing.expect(!(try parseRef(arena, "ghcr.io/x")).loopback());
}

test "native oci registry challenges: Bearer with its realm and service, Basic" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const ch = try parseChallenge(a.allocator(), "Bearer realm=\"https://auth.docker.io/token\",service=\"registry.docker.io\",scope=\"repository:library/ubuntu:pull\"");
    try testing.expect(ch.scheme == .bearer);
    try testing.expectEqualStrings("https://auth.docker.io/token", ch.realm);
    try testing.expectEqualStrings("registry.docker.io", ch.service.?);
    try testing.expect((try parseChallenge(a.allocator(), "Basic realm=\"x\"")).scheme == .basic);
    try testing.expectError(error.UnsupportedAuth, parseChallenge(a.allocator(), "Negotiate"));
    try testing.expectError(error.UnsupportedAuth, parseChallenge(a.allocator(), "Bearer service=\"x\""));
}

test "native oci registry auth: X-Registry-Auth in each of its forms, and nothing of it in an error" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const enc = std.base64.url_safe.Encoder;
    const forms = [_]struct { json: []const u8, user: []const u8, password: []const u8, token: []const u8, bearer: []const u8 = "" }{
        .{ .json = "{\"username\":\"u\",\"password\":\"p?>~\",\"serveraddress\":\"ghcr.io\"}", .user = "u", .password = "p?>~", .token = "" },
        .{ .json = "{\"auth\":\"dTpwOnE=\"}", .user = "u", .password = "p:q", .token = "" },
        .{ .json = "{\"username\":\"u\",\"identitytoken\":\"rt\"}", .user = "u", .password = "", .token = "rt" },
        .{ .json = "{\"registrytoken\":\"bt\"}", .user = "", .password = "", .token = "", .bearer = "bt" },
    };
    for (forms) |f| {
        const header = try arena.alloc(u8, enc.calcSize(f.json.len));
        _ = enc.encode(header, f.json);
        const cr = (try parseRegistryAuth(arena, header)).?;
        try testing.expectEqualStrings(f.user, cr.username);
        try testing.expectEqualStrings(f.password, cr.password);
        try testing.expectEqualStrings(f.token, cr.identity_token);
        try testing.expectEqualStrings(f.bearer, cr.registry_token);
        // The standard alphabet, unpadded, is taken too.
        const std_header = try arena.alloc(u8, std.base64.standard_no_pad.Encoder.calcSize(f.json.len));
        _ = std.base64.standard_no_pad.Encoder.encode(std_header, f.json);
        try testing.expectEqualStrings(f.password, (try parseRegistryAuth(arena, std_header)).?.password);
    }
    // No credentials: an anonymous push.
    try testing.expect(try parseRegistryAuth(arena, "") == null);
    try testing.expect(try parseRegistryAuth(arena, "e30=") == null);
    try testing.expectError(error.BadRegistryAuth, parseRegistryAuth(arena, "not base64!"));
    try testing.expectError(error.BadRegistryAuth, parseRegistryAuth(arena, "bm90IGpzb24="));
}

test "native oci registry errors: the registry's code and message, or nothing for a body in no such format" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const e = (try parseRegistryError(arena, "{\"errors\":[{\"code\":\"DENIED\",\"message\":\"no\\nway\",\"detail\":{}},{\"code\":\"X\"}]}")).?;
    try testing.expectEqualStrings("DENIED", e.code);
    try testing.expectEqualStrings("no way", e.message);
    try testing.expect(try parseRegistryError(arena, "<html>502</html>") == null);
    try testing.expect(try parseRegistryError(arena, "{\"errors\":[]}") == null);
}

const testregistry = @import("../../testing/testregistry.zig");
const request_log = @import("../../github/request_log.zig");

/// A push's blobs, in files of `dir` (layers) and in memory (the config).
const TestPush = struct {
    layers: []Blob,
    config: Blob,

    fn make(arena: Allocator, dir: std.Io.Dir, layer_bytes: []const []const u8) !TestPush {
        const io = testing.io;
        const root = try dir.realPathFileAlloc(io, ".", arena);
        const layers = try arena.alloc(Blob, layer_bytes.len);
        for (layers, layer_bytes, 0..) |*l, bytes, i| {
            const name = try std.fmt.allocPrint(arena, "layer{d}", .{i});
            try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
            l.* = .{
                .digest = try digestOf(arena, bytes),
                .size = bytes.len,
                .media_type = oci_layer_gzip,
                .path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, name }),
            };
        }
        const config = "{\"architecture\":\"amd64\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[]}}";
        return .{ .layers = layers, .config = .{
            .digest = try digestOf(arena, config),
            .size = config.len,
            .media_type = oci_config,
            .bytes = config,
        } };
    }
};

/// What a push said of its blobs, one line each: `<what> <digest> <from>`.
const Said = struct {
    arena: Allocator,
    lines: std.ArrayList(u8) = .empty,

    fn progress(s: *Said) Progress {
        return .{ .ptr = s, .eventFn = event };
    }

    fn event(ptr: *anyopaque, e: Progress.Event) void {
        const s: *Said = @ptrCast(@alignCast(ptr));
        if (e.what == .pushing) return;
        s.lines.print(s.arena, "{t} {s} {s}\n", .{ e.what, e.digest, e.from }) catch |err|
            std.debug.panic("the test's progress: {t}", .{err});
    }

    fn count(s: Said, what: []const u8) usize {
        return std.mem.count(u8, s.lines.items, what);
    }
};

fn pushClient(arena: Allocator, server: *const testregistry.PushRegistry, repo_tag: []const u8, creds: ?Credentials) !Client {
    return .{
        .arena = arena,
        .io = testing.io,
        .ref = try parseRef(arena, try server.image(arena, repo_tag)),
        .creds = creds,
        .access = .push,
    };
}

test "native oci push: a blob the registry has is not sent again; the rest go up, then the manifest, by their digests" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();

    const img = try TestPush.make(arena, tmp.dir, &.{ "the base layer", "the built layer, longer" });
    try server.seed("test/app", "the base layer");
    var said: Said = .{ .arena = arena };
    var c = try pushClient(arena, &server, "test/app:v1", null);
    const pushed = c.pushImage(img.layers, img.config, .{ .progress = said.progress() }) catch |e| {
        std.debug.print("push: {s}\n", .{c.why});
        return e;
    };
    // The base layer was asked about and skipped; the built layer and the config went up in a
    // session each, in one PUT.
    try testing.expectEqual(@as(u32, 3), server.blob_heads.load(.acquire));
    try testing.expectEqual(@as(u32, 2), server.sessions.load(.acquire));
    try testing.expectEqual(@as(u32, 2), server.puts.load(.acquire));
    try testing.expectEqual(@as(u32, 0), server.patches.load(.acquire));
    // Of the layers alone, as Docker says them: the config is no layer to the client.
    try testing.expectEqual(@as(usize, 1), said.count("exists "));
    try testing.expectEqual(@as(usize, 1), said.count("pushed "));
    try testing.expectEqual(@as(usize, 2), said.count("preparing "));
    try testing.expectEqualStrings("the built layer, longer", (try server.blob(arena, "test/app", img.layers[1].digest)).?);
    try testing.expectEqualStrings(img.config.bytes.?, (try server.blob(arena, "test/app", img.config.digest)).?);

    // The manifest is under the tag, and its digest is of the bytes the registry has.
    const m = (try server.manifest(arena, "test/app", "v1")).?;
    try testing.expectEqualStrings(try digestOf(arena, m), pushed.digest);
    try testing.expectEqual(m.len, pushed.size);
    try testing.expectEqualStrings(m, try manifestOf(arena, img.config, img.layers));
    const Doc = struct { schemaVersion: u32, mediaType: []const u8, config: struct { digest: []const u8, size: u64 }, layers: []const struct { mediaType: []const u8, digest: []const u8, size: u64 } };
    const doc = try std.json.parseFromSliceLeaky(Doc, arena, m, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(oci_manifest, doc.mediaType);
    try testing.expectEqualStrings(img.config.digest, doc.config.digest);
    try testing.expectEqualStrings(img.layers[0].digest, doc.layers[0].digest);
    try testing.expectEqual(@as(u64, "the built layer, longer".len), doc.layers[1].size);

    // Again: every blob is there, so none is sent; the manifest is put again.
    const before = server.sessions.load(.acquire);
    var again = try pushClient(arena, &server, "test/app:v1", null);
    try testing.expectEqualStrings(pushed.digest, (try again.pushImage(img.layers, img.config, .{})).digest);
    try testing.expectEqual(before, server.sessions.load(.acquire));
    try testing.expectEqual(@as(u32, 2), server.manifests_put.load(.acquire));
}

test "native oci push: a blob in chunks, each where the last one ended, and the upload closed by its digest" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();

    const bytes = "twenty bytes, exact." ++ "and nine.";
    const img = try TestPush.make(arena, tmp.dir, &.{bytes});
    var c = try pushClient(arena, &server, "test/app:chunked", null);
    _ = c.pushImage(img.layers, img.config, .{ .chunk_bytes = 10 }) catch |e| {
        std.debug.print("push: {s}\n", .{c.why});
        return e;
    };
    // The layer's 29 bytes in 3 PATCHes of at most 10, the config's as many as it takes; each
    // upload closed by an empty PUT.
    const config_chunks = std.math.lossyCast(u32, (img.config.size + 9) / 10);
    try testing.expectEqual(3 + config_chunks, server.patches.load(.acquire));
    try testing.expectEqual(@as(u32, 2), server.puts.load(.acquire));
    try testing.expectEqualStrings(bytes, (try server.blob(arena, "test/app", img.layers[0].digest)).?);
}

test "native oci push: a base layer is mounted from its repository, and uploaded when the registry will not mount it" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{ .private = true };
    try server.start();
    defer server.stop();

    const img = try TestPush.make(arena, tmp.dir, &.{ "the base's layer", "the build's layer" });
    try server.seed("library/base", "the base's layer");
    img.layers[0].from = "library/base";
    var said: Said = .{ .arena = arena };
    var c = try pushClient(arena, &server, "test/app:v1", .{ .username = "user", .password = "pass" });
    c.mount_from = &.{"library/base"};
    _ = c.pushImage(img.layers, img.config, .{ .progress = said.progress() }) catch |e| {
        std.debug.print("push: {s}\n", .{c.why});
        return e;
    };
    try testing.expectEqual(@as(u32, 1), server.mounts.load(.acquire));
    // The build's layer and the config only: the base's came by the mount.
    try testing.expectEqual(@as(u32, 2), server.sessions.load(.acquire));
    try testing.expectEqual(@as(usize, 1), said.count("mounted "));
    try testing.expect(std.mem.indexOf(u8, said.lines.items, " library/base\n") != null);
    try testing.expectEqualStrings("the base's layer", (try server.blob(arena, "test/app", img.layers[0].digest)).?);
    // The token was asked for pushing here and pulling where it mounts from.
    const seen = try server.seen(arena);
    try testing.expect(std.mem.indexOf(u8, seen[0], "scope=repository%3Atest%2Fapp%3Apull%2Cpush&scope=repository%3Alibrary%2Fbase%3Apull") != null);

    // A registry that will not mount answers with an upload session, which takes the blob.
    var refusing: testregistry.PushRegistry = .{ .no_mount = true };
    try refusing.start();
    defer refusing.stop();
    try refusing.seed("library/base", "the base's layer");
    var c2 = try pushClient(arena, &refusing, "test/app:v1", null);
    _ = c2.pushImage(img.layers, img.config, .{}) catch |e| {
        std.debug.print("push: {s}\n", .{c2.why});
        return e;
    };
    try testing.expectEqual(@as(u32, 1), refusing.mounts.load(.acquire));
    try testing.expectEqual(@as(u32, 3), refusing.puts.load(.acquire));
    try testing.expectEqualStrings("the base's layer", (try refusing.blob(arena, "test/app", img.layers[0].digest)).?);
}

test "native oci push: a 401, a token for push and pull, and the request again; an identity token by the refresh grant" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{ .private = true };
    try server.start();
    defer server.stop();
    const img = try TestPush.make(arena, tmp.dir, &.{"a layer"});

    // Without credentials: the token service refuses, and the push says so.
    var anon = try pushClient(arena, &server, "test/app:v1", null);
    try testing.expectError(error.Unauthorized, anon.pushImage(img.layers, img.config, .{}));
    try testing.expect(std.mem.indexOf(u8, anon.why, "token service answered HTTP 401") != null);
    try testing.expectEqual(@as(u32, 0), server.sessions.load(.acquire));

    const json = "{\"username\":\"user\",\"password\":\"pass\"}";
    var header: [64]u8 = undefined;
    const creds = (try parseRegistryAuth(arena, std.base64.url_safe.Encoder.encode(&header, json))).?;
    const unauthorized = server.unauthorized.load(.acquire);
    const tokens = server.tokens.load(.acquire);
    var c = try pushClient(arena, &server, "test/app:v1", creds);
    _ = c.pushImage(img.layers, img.config, .{}) catch |e| {
        std.debug.print("push: {s}\n", .{c.why});
        return e;
    };
    // One 401, one token, and every request after it with the token.
    try testing.expectEqual(unauthorized + 1, server.unauthorized.load(.acquire));
    try testing.expectEqual(tokens + 1, server.tokens.load(.acquire));
    try testing.expect((try server.manifest(arena, "test/app", "v1")) != null);
    try testing.expect(std.mem.indexOf(u8, (try server.seen(arena))[0], "scope=repository%3Atest%2Fapp%3Apull%2Cpush") != null);

    // An identity token is exchanged by a POST of the refresh grant, never sent as a password.
    var idc = try pushClient(arena, &server, "test/app:v2", .{ .username = "user", .password = "", .identity_token = "idtok" });
    _ = idc.pushImage(img.layers, img.config, .{}) catch |e| {
        std.debug.print("push: {s}\n", .{idc.why});
        return e;
    };
    const scopes = (try server.seen(arena))[0];
    try testing.expect(std.mem.indexOf(u8, scopes, "grant_type=refresh_token&client_id=zig-runner&refresh_token=idtok&service=test&scope=repository%3Atest%2Fapp%3Apull%2Cpush") != null);
}

test "native oci push: a registry token is sent to the registry as it is, the token service never asked; a wrong one is unauthorized" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{ .private = true };
    try server.start();
    defer server.stop();
    const img = try TestPush.make(arena, tmp.dir, &.{"a layer"});

    var c = try pushClient(arena, &server, "test/app:v1", .{ .username = "", .password = "", .registry_token = "tok" });
    _ = c.pushImage(img.layers, img.config, .{}) catch |e| {
        std.debug.print("push: {s}\n", .{c.why});
        return e;
    };
    try testing.expect((try server.manifest(arena, "test/app", "v1")) != null);
    try testing.expectEqual(@as(u32, 0), server.tokens.load(.acquire));

    var wrong = try pushClient(arena, &server, "test/app:v2", .{ .username = "", .password = "", .registry_token = "not-it" });
    try testing.expectError(error.Unauthorized, wrong.pushImage(img.layers, img.config, .{}));
    try testing.expectEqual(@as(u32, 0), server.tokens.load(.acquire));
    try testing.expect(std.mem.indexOf(u8, wrong.why, "not-it") == null);
    try testing.expect((try server.manifest(arena, "test/app", "v2")) == null);
}

test "native oci push: a registry on a denied address is never connected to, and the push says why" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    const img = try TestPush.make(arena, tmp.dir, &.{"a layer"});
    var c = try pushClient(arena, &server, "test/app:v1", null);
    c.deny = .local;
    try testing.expectError(error.AddressRefused, c.pushImage(img.layers, img.config, .{}));
    try testing.expect(std.mem.indexOf(u8, c.why, "is on a loopback, link-local or unspecified address") != null);
    try testing.expectEqual(@as(u32, 0), server.blob_heads.load(.acquire));
    try testing.expectEqual(@as(u32, 0), server.sessions.load(.acquire));
}

test "native oci: a token service on a denied address is never asked, and the error says it is the one" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: testregistry.PushRegistry = .{ .private = true };
    try server.start();
    defer server.stop();
    var c = try pushClient(arena, &server, "test/app:v1", null);
    c.access = .pull;
    c.deny = .local;
    const realm = try std.fmt.allocPrint(arena, "Bearer realm=\"http://127.0.0.1:{d}/token\"", .{server.port});
    try testing.expectError(error.AddressRefused, c.answer(realm));
    try testing.expect(std.mem.indexOf(u8, c.why, "its token service is on a loopback") != null);
    try testing.expectEqual(@as(u32, 0), server.tokens.load(.acquire));
}

test "native oci push: a registry's refusal is reported with its code and message" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    server.deny.store(true, .release);
    const img = try TestPush.make(arena, tmp.dir, &.{"a layer"});
    var c = try pushClient(arena, &server, "test/app:v1", null);
    try testing.expectError(error.HttpStatus, c.pushImage(img.layers, img.config, .{}));
    try testing.expectEqual(@as(u16, 403), c.status);
    try testing.expectEqualStrings("DENIED", c.registry_error.?.code);
    try testing.expectEqualStrings("requested access to the resource is denied", c.registry_error.?.message);
    try testing.expect(std.mem.endsWith(u8, c.why, ": HTTP 403 DENIED: requested access to the resource is denied"));
    try testing.expect((try server.manifest(arena, "test/app", "v1")) == null);

    // A blob the store no longer has, which nothing else can supply, is said to be missing.
    server.deny.store(false, .release);
    var gone = img.layers[0];
    gone.path = null;
    var c2 = try pushClient(arena, &server, "test/app:v1", null);
    try testing.expectError(error.BlobUnavailable, c2.pushBlob(gone, .{}));
    try testing.expect(std.mem.indexOf(u8, c2.why, "is not in the store") != null);
}

test "native oci push: a cancel in the middle of an upload is the cancel, with nothing said of a failure" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    server.hold.store(true, .release);
    const io = testing.io;
    const img = try TestPush.make(arena, tmp.dir, &.{"a layer the registry never answers for"});
    var said: Said = .{ .arena = arena };
    var c = try pushClient(arena, &server, "test/app:v1", null);
    const Run = struct {
        fn run(cl: *Client, p: TestPush, s: *Said) anyerror!Pushed {
            return cl.pushImage(p.layers, p.config, .{ .progress = s.progress() });
        }
    };
    var f = try io.concurrent(Run.run, .{ &c, img, &said });
    // Until the registry holds the upload: its signal, not a guess at how long that takes. Bounded,
    // so a push that never gets there fails the test rather than hanging it.
    var waited: u32 = 0;
    while (!server.holding.load(.acquire)) : (waited += 1) {
        if (waited > 60_000) {
            _ = f.cancel(io) catch |e| std.debug.print("push: {t}\n", .{e});
            return error.TestUnexpectedResult;
        }
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectError(error.Canceled, f.cancel(io));
    // Nothing for the job's log to call a failure: no reason, no blob said to be pushed.
    try testing.expectEqualStrings("", c.why);
    try testing.expectEqual(@as(usize, 0), said.count("pushed "));
    try testing.expect((try server.manifest(arena, "test/app", "v1")) == null);
}

test "native oci push: credentials reach the token service alone, and no log, message or progress" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: testregistry.PushRegistry = .{ .private = true };
    try server.start();
    defer server.stop();
    const img = try TestPush.make(arena, tmp.dir, &.{"a layer"});
    var captured: std.Io.Writer.Allocating = .init(arena);
    request_log.capture = &captured;
    request_log.enabled.store(true, .monotonic);
    defer {
        request_log.enabled.store(false, .monotonic);
        request_log.capture = null;
    }
    var said: Said = .{ .arena = arena };

    // A push that works, one refused for a wrong password, and one with an identity token.
    var ok = try pushClient(arena, &server, "test/app:v1", .{ .username = "user", .password = "pass" });
    _ = try ok.pushImage(img.layers, img.config, .{ .progress = said.progress() });
    var wrong = try pushClient(arena, &server, "test/app:v1", .{ .username = "user", .password = "s3cret-wrong" });
    try testing.expectError(error.Unauthorized, wrong.pushImage(img.layers, img.config, .{ .progress = said.progress() }));
    var id = try pushClient(arena, &server, "test/app:v1", .{ .username = "user", .password = "", .identity_token = "s3cret-idtok" });
    try testing.expectError(error.Unauthorized, id.pushImage(img.layers, img.config, .{ .progress = said.progress() }));

    const out = try std.mem.concat(arena, u8, &.{ captured.written(), said.lines.items, ok.why, wrong.why, id.why });
    try testing.expect(std.mem.indexOf(u8, captured.written(), "request: ") != null);
    for ([_][]const u8{ "pass", "dXNlcjpwYXNz", "s3cret", "Basic ", "Bearer " }) |secret| {
        if (std.mem.indexOf(u8, out, secret) != null) {
            std.debug.print("{s} in:\n{s}\n", .{ secret, out });
            return error.TestUnexpectedResult;
        }
    }
    // The registry's own API saw the token, never the password: Basic went to /token alone.
    const heads = (try server.seen(arena))[1];
    var requests = std.mem.splitSequence(u8, heads, "\r\n\r\n");
    while (requests.next()) |r| if (std.mem.indexOf(u8, r, "Basic ") != null)
        try testing.expect(std.mem.startsWith(u8, r, "GET /token?"));
}
