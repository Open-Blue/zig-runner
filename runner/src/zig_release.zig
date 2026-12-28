//! The Zig releases Zig jobs' global cache is seeded from (`set_up.zig`, "The Zig cache seed"),
//! each checked here, in the runner and outside any job, before it is used: the tarball is
//! downloaded from ziglang.org with its `.minisig`, the signature and its trusted comment are
//! verified against Zig's pinned public key (`minisign.zig`), and only then is the tarball's
//! sha256 handed to the seed build, whose exec checks the tarball it downloads against it. The seed
//! stays a function of the version and that digest, so the engine still caches it by its recipe.
//!
//! Which versions are seeded is configuration (`Config.zig_seed_versions`), never a job's choice,
//! and even a list a job could influence would only pick which official, signed release is seeded,
//! never what is in it. A few at most (`max_versions`): each costs a download, once, a seed
//! build per engine and about 60 MB in every Zig job's global cache.
const std = @import("std");
const logfmt = @import("logfmt.zig");
const Sha256 = @import("sha256.zig").Sha256;
const builtin = @import("builtin");
const config = @import("config.zig");
const minisign = @import("minisign.zig");
const net_client = @import("net_client.zig");
const Blake2b512 = std.crypto.hash.blake2.Blake2b512;

/// Zig's minisign public key, as https://ziglang.org/download/ publishes it ("Files are signed with
/// minisign using this public key"), checked there on 2026-10-31.
pub const public_key = "RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U";

const max_versions = 3;

/// The release tarball for this machine's architecture (the engine's: they share a host). A
/// development build is under `builds/`, a release under `download/<version>/`.
pub fn tarballUrl(arena: std.mem.Allocator, version: []const u8) ![]const u8 {
    const name = try tarballName(arena, version);
    return if (std.mem.indexOf(u8, version, "-dev.") != null)
        std.fmt.allocPrint(arena, "https://ziglang.org/builds/{s}", .{name})
    else
        std.fmt.allocPrint(arena, "https://ziglang.org/download/{s}/{s}", .{ version, name });
}

fn tarballName(arena: std.mem.Allocator, version: []const u8) ![]const u8 {
    const arch = @tagName(builtin.cpu.arch);
    return std.fmt.allocPrint(arena, "zig-{s}-linux-{s}.tar.xz", .{ arch, version });
}

/// The versions in a comma-separated list, each once, in order, up to `max_versions`. One with a
/// character a version does not have (it goes into a URL and a shell script) is left out.
pub fn versions(arena: std.mem.Allocator, list: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |item| {
        const v = std.mem.trim(u8, item, " ");
        if (!config.validZigVersion(v)) {
            logfmt.warn("zig_seed", "what=skipped version={f} why=not_a_version", .{logfmt.q(v)});
            continue;
        }
        for (out.items) |seen| {
            if (std.mem.eql(u8, seen, v)) break;
        } else {
            if (out.items.len == max_versions) {
                logfmt.warn("zig_seed", "what=skipped version={f} why=too_many max={d}", .{ logfmt.q(v), max_versions });
                continue;
            }
            try out.append(arena, v);
        }
    }
    return out.items;
}

const CheckError = minisign.Error || error{WrongFile};

/// The seed for `version` when `minisig` is a valid signature of `tarball` by `pk` whose trusted
/// comment names this release's file (so another release's signed tarball cannot stand in).
pub fn check(
    arena: std.mem.Allocator,
    pk: minisign.PublicKey,
    version: []const u8,
    tarball: []const u8,
    minisig: []const u8,
) (CheckError || std.mem.Allocator.Error)!config.ZigSeed {
    var d: Digests = .{};
    d.update(tarball);
    return checkDigests(arena, pk, version, d.final(), minisig);
}

/// The two digests of a tarball, taken as it streams in.
const Digests = struct {
    blake: Blake2b512 = .init(.{}),
    sha: Sha256 = .init(.{}),
    bytes: u64 = 0,

    fn update(d: *Digests, data: []const u8) void {
        d.blake.update(data);
        d.sha.update(data);
        d.bytes += data.len;
    }

    const Final = struct { blake: [Blake2b512.digest_length]u8, sha: [32]u8 };

    fn final(d: *Digests) Final {
        var out: Final = undefined;
        d.blake.final(&out.blake);
        d.sha.final(&out.sha);
        return out;
    }
};

/// `check` for a tarball that was never held: its digests taken as it was downloaded.
fn checkDigests(
    arena: std.mem.Allocator,
    pk: minisign.PublicKey,
    version: []const u8,
    digests: Digests.Final,
    minisig: []const u8,
) (CheckError || std.mem.Allocator.Error)!config.ZigSeed {
    const trusted = try minisign.verifyDigest(pk, digests.blake, minisig);
    const file = try std.mem.concat(arena, u8, &.{ "file:", try tarballName(arena, version) });
    var words = std.mem.tokenizeAny(u8, trusted, " \t");
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, file)) break;
    } else return error.WrongFile;
    return .{
        .version = try arena.dupe(u8, version),
        .sha256 = try arena.dupe(u8, &std.fmt.bytesToHex(digests.sha, .lower)),
    };
}

pub const Resolved = struct {
    seeds: []const config.ZigSeed,
    /// The versions that could not be downloaded or did not verify, for "Set up job".
    unverified: []const []const u8,
};

/// The seeds for `list` (`versions`), each downloaded and checked (`check`). One that cannot be
/// downloaded or does not verify is said and left out, so its jobs run unseeded, their global cache
/// still their own.
pub fn resolve(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    list: []const u8,
) !Resolved {
    const pk = minisign.PublicKey.parse(public_key) catch unreachable;
    var out: std.ArrayList(config.ZigSeed) = .empty;
    var unverified: std.ArrayList([]const u8) = .empty;
    for (try versions(arena, list)) |v| {
        // The tarball (about 50 MB) is never held: it is hashed as it arrives, and only its
        // digests are kept (`download`).
        var tmp: std.heap.ArenaAllocator = .init(gpa);
        defer tmp.deinit();
        const url = try tarballUrl(tmp.allocator(), v);
        var digests: Digests = .{};
        download(tmp.allocator(), io, url, &digests) catch |e| {
            // A cancel says nothing of the release: it is returned, not recorded as unverified.
            if (e == error.Canceled) return error.Canceled;
            logfmt.warn("zig_seed", "what=not_seeded version={f} url={f} err={t}", .{ logfmt.q(v), logfmt.q(url), e });
            try unverified.append(arena, v);
            continue;
        };
        const sig_url = try std.mem.concat(tmp.allocator(), u8, &.{ url, ".minisig" });
        const sig = downloadSmall(tmp.allocator(), io, sig_url) catch |e| {
            if (e == error.Canceled) return error.Canceled;
            logfmt.warn("zig_seed", "what=not_seeded version={f} url={f} err={t}", .{ logfmt.q(v), logfmt.q(sig_url), e });
            try unverified.append(arena, v);
            continue;
        };
        const seed = checkDigests(arena, pk, v, digests.final(), sig) catch |e| {
            logfmt.err("zig_seed", "what=signature_bad version={f} err={t}", .{ logfmt.q(v), e });
            try unverified.append(arena, v);
            continue;
        };
        std.log.info("Zig seed: {s} verified against Zig's signing key", .{v});
        try out.append(arena, seed);
    }
    return .{ .seeds = out.items, .unverified = unverified.items };
}

/// The file of the runner's state directory (`Config.stateDir`) where the seeds `resolve` verified
/// are kept between starts: a line `<version> <sha256>` each. Without it every start downloaded each
/// release's tarball (about 57 MB) again before it took a job, and a slow ziglang.org held a
/// restart for minutes (#935). A release's tarball never changes, so what one start verified
/// stands for the next. The file is the runner's own, written by it alone (mode 0600, replaced as
/// a whole), as trusted as a `RUNNER_ZIG_SEED` pin: the seed build still checks the tarball it
/// downloads against the digest.
const kept_file = "zig-seeds";

/// The seeds of a kept file's text. A line that is not a version and a sha256 is left out, so a
/// damaged file costs a download, never a wrong seed's name.
fn parseKept(arena: std.mem.Allocator, text: []const u8) ![]const config.ZigSeed {
    var out: std.ArrayList(config.ZigSeed) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const version = words.next() orelse continue;
        const sha = words.next() orelse continue;
        if (words.next() != null or !config.validZigVersion(version) or !isSha256(sha)) continue;
        try out.append(arena, .{ .version = version, .sha256 = sha });
    }
    return out.items;
}

/// 64 lowercase hex digits, as `checkDigests` writes a sha256.
fn isSha256(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

fn findKept(kept: []const config.ZigSeed, version: []const u8) ?config.ZigSeed {
    for (kept) |k| if (std.mem.eql(u8, k.version, version)) return k;
    return null;
}

/// The kept file's seeds in `state_dir`, or none: one that is missing is a first start, and one
/// that cannot be read is said and verified again.
fn loadKept(arena: std.mem.Allocator, io: std.Io, state_dir: []const u8) error{Canceled}![]const config.ZigSeed {
    const path = std.fs.path.join(arena, &.{ state_dir, kept_file }) catch return &.{};
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024)) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        error.Canceled => return error.Canceled,
        else => {
            logfmt.warn("zig_seed", "what=kept_unreadable path={f} err={t}", .{ logfmt.q(path), e });
            return &.{};
        },
    };
    return parseKept(arena, text) catch &.{};
}

/// Writes `seeds` to the kept file in `state_dir` (mode 0600), replacing it whole.
fn saveKept(arena: std.mem.Allocator, io: std.Io, state_dir: []const u8, seeds: []const config.ZigSeed) !void {
    var body: std.Io.Writer.Allocating = .init(arena);
    for (seeds) |k| body.writer.print("{s} {s}\n", .{ k.version, k.sha256 }) catch return error.OutOfMemory;
    try std.Io.Dir.cwd().createDirPath(io, state_dir);
    var dir = try std.Io.Dir.cwd().openDir(io, state_dir, .{});
    defer dir.close(io);
    var suffix: [4]u8 = undefined;
    io.random(&suffix);
    const tmp = try std.fmt.allocPrint(arena, "{s}.{x}.tmp", .{ kept_file, suffix });
    // Created, never opened: nothing already at the name is written through.
    var f = try dir.createFile(io, tmp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer dir.deleteFile(io, tmp) catch |e| logfmt.warn("zig_seed", "what=kept_temp_not_removed path={f} err={t}", .{ logfmt.q(tmp), e });
    {
        defer f.close(io);
        try f.writeStreamingAll(io, body.writer.buffered());
    }
    try dir.rename(tmp, dir, kept_file, io);
}

/// How `resolve` is passed: tests have one that downloads nothing.
const Resolver = *const fn (std.mem.Allocator, std.mem.Allocator, std.Io, []const u8) anyerror!Resolved;

/// How many seeds the kept file holds at most: the newest, whatever the tool caches had.
const max_kept = 16;

/// `resolve` for `list`, but a version verified earlier (the kept file in `state_dir`) is taken
/// from there, downloading nothing; only the others are downloaded and checked, and what they gave
/// is kept, with what the file had. The seeds are in `list`'s order.
fn resolveKept(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    list: []const u8,
    state_dir: []const u8,
    resolver: Resolver,
) !Resolved {
    const wanted = try versions(arena, list);
    const kept = try loadKept(arena, io, state_dir);
    var todo: std.ArrayList([]const u8) = .empty;
    for (wanted) |v| if (findKept(kept, v) == null) try todo.append(arena, v);
    const got: Resolved = if (todo.items.len == 0)
        .{ .seeds = &.{}, .unverified = &.{} }
    else
        try resolver(arena, gpa, io, try std.mem.join(arena, ",", todo.items));
    var seeds: std.ArrayList(config.ZigSeed) = .empty;
    for (wanted) |v| {
        if (findKept(kept, v)) |k| {
            std.log.info("Zig seed: {s} verified at an earlier start ({s}/{s})", .{ v, state_dir, kept_file });
            try seeds.append(arena, k);
        } else if (findKept(got.seeds, v)) |k| try seeds.append(arena, k);
    }
    var keep: std.ArrayList(config.ZigSeed) = .empty;
    try keep.appendSlice(arena, seeds.items);
    for (kept) |k| if (keep.items.len < max_kept and findKept(keep.items, k.version) == null) try keep.append(arena, k);
    if (got.seeds.len > 0) saveKept(arena, io, state_dir, keep.items) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        // Not kept: the next start downloads it again, as before.
        logfmt.warn("zig_seed", "what=kept_not_saved dir={f} err={t}", .{ logfmt.q(state_dir), e });
    };
    return .{ .seeds = seeds.items, .unverified = got.unverified };
}

/// The seeds jobs get, shared by the process's runners: the configured releases (`configured`), and
/// the Zig versions `repo` jobs' tool caches hold (`discover`, from the tool cache's check in "Set
/// up job", `native/tool_trees.zig`), each verified before any job is seeded from it.
///
/// Nothing waits for that: a seed only saves a job time, and the download is the 50 MB of a mirror
/// that may be slow. A task of the registry's own verifies them, a job gets those verified by then
/// (`forJob`), and the pre-warm builds the new ones (`passOn`).
///
/// Every version tried counts against `max_versions`, verified or not, so a tool cache full of
/// made-up versions costs a few failed downloads, once each, and no more. Only `repo` jobs add to
/// it: an untrusted job cannot choose what trusted jobs are seeded from, even among official
/// releases.
pub const Registry = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// Whether it may download (`verify`); some tests have none.
    online: bool,
    /// Where what was verified is kept for the next start (`resolveKept`), or null.
    state_dir: ?[]const u8 = null,
    resolver: Resolver = resolve,
    mu: std.Io.Mutex = .init,
    seeds: std.ArrayList(config.ZigSeed) = .empty,
    unverified: std.ArrayList([]const u8) = .empty,
    pending: std.ArrayList([]const u8) = .empty,
    /// Taken from `pending` by `verify`.
    inflight: std.ArrayList([]const u8) = .empty,
    /// `verify`, running while `verifying`.
    task: ?std.Io.Future(void) = null,
    verifying: bool = false,
    /// How many of `seeds` the pre-warm has been told of, or was started with (`passOn`).
    passed: usize = 0,

    /// Ends a download under way, and frees what the registry holds in its own allocator, at the
    /// pool's end: its lists and their strings (`add`'s copies, and the versions queued).
    pub fn deinit(r: *Registry) void {
        if (r.task) |*t| t.cancel(r.io);
        for (r.seeds.items) |s| {
            r.gpa.free(s.version);
            r.gpa.free(s.sha256);
        }
        for (r.unverified.items) |v| r.gpa.free(v);
        for (r.pending.items) |v| r.gpa.free(v);
        for (r.inflight.items) |v| r.gpa.free(v);
        r.seeds.deinit(r.gpa);
        r.unverified.deinit(r.gpa);
        r.pending.deinit(r.gpa);
        r.inflight.deinit(r.gpa);
    }

    fn known(r: *Registry) usize {
        return r.seeds.items.len + r.unverified.items.len + r.pending.items.len +
            r.inflight.items.len;
    }

    fn has(r: *Registry, v: []const u8) bool {
        for (r.seeds.items) |s| if (std.mem.eql(u8, s.version, v)) return true;
        for (r.unverified.items) |u| if (std.mem.eql(u8, u, v)) return true;
        for (r.pending.items) |p| if (std.mem.eql(u8, p, v)) return true;
        for (r.inflight.items) |p| if (std.mem.eql(u8, p, v)) return true;
        return false;
    }

    /// The configured releases (`versions`), at the start: those verified at an earlier one, for the
    /// pre-warm to begin with. The others are verified while the runner takes jobs. `state_dir` must
    /// outlive the registry.
    pub fn configured(r: *Registry, arena: std.mem.Allocator, list: []const u8, state_dir: []const u8) !Resolved {
        const kept = try loadKept(arena, r.io, state_dir);
        var seeds: std.ArrayList(config.ZigSeed) = .empty;
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        r.state_dir = state_dir;
        for (try versions(arena, list)) |v| {
            if (findKept(kept, v)) |k| {
                try seeds.append(arena, k);
            } else try r.queue(v);
        }
        const found: Resolved = .{ .seeds = seeds.items, .unverified = &.{} };
        try r.add(found);
        r.passed = r.seeds.items.len;
        r.begin();
        return found;
    }

    /// `configured`, but every release is verified before it returns: for a runner that is to be
    /// warm before it listens.
    pub fn configuredNow(r: *Registry, arena: std.mem.Allocator, list: []const u8, state_dir: []const u8) !Resolved {
        const found = try resolveKept(arena, r.gpa, r.io, list, state_dir, r.resolver);
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        r.state_dir = state_dir;
        try r.add(found);
        r.passed = r.seeds.items.len;
        return found;
    }

    /// Queues a copy of `v`. `mu` is held.
    fn queue(r: *Registry, v: []const u8) !void {
        const copy = try r.gpa.dupe(u8, v);
        errdefer r.gpa.free(copy);
        try r.pending.append(r.gpa, copy);
    }

    /// Starts `verify` for what is queued, unless it runs. `mu` is held.
    fn begin(r: *Registry) void {
        if (!r.online or r.verifying or r.pending.items.len == 0) return;
        // One that ended: it does nothing more that needs `mu`.
        if (r.task) |*t| t.await(r.io);
        r.task = r.io.concurrent(verify, .{r}) catch |e| {
            // Still queued: the next job tries again.
            r.task = null;
            return logfmt.warn("zig_seed", "what=not_started err={t}", .{e});
        };
        r.verifying = true;
    }

    /// Verifies what is queued, until nothing is: a download each, outside the lock, once.
    fn verify(r: *Registry) void {
        while (true) {
            // What `resolve` makes on its way is freed here; `settle` keeps copies of the seeds.
            var scratch: std.heap.ArenaAllocator = .init(r.gpa);
            defer scratch.deinit();
            const taken = r.take(scratch.allocator()) orelse return;
            const got = r.resolveTaken(scratch.allocator(), taken) catch |e| failed: {
                // The pool's end (`deinit`), which frees what was in flight.
                if (e == error.Canceled) return;
                logfmt.warn("zig_seed", "what=not_seeded versions={d} err={t}", .{ taken.len, e });
                break :failed Resolved{ .seeds = &.{}, .unverified = taken };
            };
            r.settle(taken, got) catch |e| logfmt.warn("zig_seed", "what=not_kept versions={d} err={t}", .{ taken.len, e });
        }
    }

    /// What is queued, now in flight, or null when nothing is and `verify` ends.
    fn take(r: *Registry, arena: std.mem.Allocator) ?[]const []const u8 {
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        if (r.pending.items.len > 0) take: {
            const taken = arena.alloc([]const u8, r.pending.items.len) catch break :take;
            for (taken, r.pending.items) |*t, p| t.* = arena.dupe(u8, p) catch break :take;
            r.inflight.appendSlice(r.gpa, r.pending.items) catch break :take;
            r.pending.clearRetainingCapacity();
            return taken;
        }
        r.verifying = false;
        return null;
    }

    fn resolveTaken(r: *Registry, arena: std.mem.Allocator, taken: []const []const u8) !Resolved {
        const list = try std.mem.join(arena, ",", taken);
        const dir = r.state_dir orelse return r.resolver(arena, r.gpa, r.io, list);
        return resolveKept(arena, r.gpa, r.io, list, dir, r.resolver);
    }

    /// Tells `builds` (`Backend.SeedBuilds`) of the seeds verified since the last call, so the
    /// pre-warm builds each before a job wants it.
    pub fn passOn(r: *Registry, builds: anytype) void {
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        for (r.seeds.items[r.passed..]) |s| builds.want(s);
        r.passed = r.seeds.items.len;
    }

    /// Keeps what `resolve` found, copied into the registry's allocator: `resolved` may be freed
    /// after.
    pub fn add(r: *Registry, resolved: Resolved) !void {
        try r.seeds.ensureUnusedCapacity(r.gpa, resolved.seeds.len);
        try r.unverified.ensureUnusedCapacity(r.gpa, resolved.unverified.len);
        for (resolved.seeds) |s| {
            const version = try r.gpa.dupe(u8, s.version);
            errdefer r.gpa.free(version);
            r.seeds.appendAssumeCapacity(.{ .version = version, .sha256 = try r.gpa.dupe(u8, s.sha256) });
        }
        for (resolved.unverified) |v| r.unverified.appendAssumeCapacity(try r.gpa.dupe(u8, v));
    }

    /// After `resolve` returned for `taken` (taken from `pending` into `inflight`): each is no
    /// longer in flight, and what was found is kept (`add`).
    fn settle(r: *Registry, taken: []const []const u8, got: Resolved) !void {
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        for (taken) |v| for (r.inflight.items, 0..) |w, i| {
            if (std.mem.eql(u8, v, w)) {
                r.gpa.free(r.inflight.orderedRemove(i));
                break;
            }
        };
        try r.add(got);
    }

    /// Queues the Zig versions of the tool cache's trees (`DIGEST TREE` lines, TREE
    /// `<tool cache>/zig/<version>/...`) that it does not know, while there is room.
    pub fn discover(r: *Registry, tool_cache: []const u8, trees: []const u8) void {
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        var lines = std.mem.tokenizeScalar(u8, trees, '\n');
        while (lines.next()) |line| {
            const tree = line[(std.mem.indexOfScalar(u8, line, ' ') orelse continue) + 1 ..];
            const prefix_len = tool_cache.len + "/zig/".len;
            if (tree.len <= prefix_len or !std.mem.startsWith(u8, tree, tool_cache) or
                !std.mem.eql(u8, tree[tool_cache.len..prefix_len], "/zig/")) continue;
            const rest = tree[prefix_len..];
            const v = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
            if (!config.validZigVersion(v) or r.has(v) or r.known() >= max_versions) continue;
            r.queue(v) catch return;
            std.log.info("Zig seed: {s} found in a tool cache, to be verified", .{v});
        }
        r.begin();
    }

    /// The seeds verified by now, for a job, copied into `arena`. It never waits for one.
    pub fn forJob(r: *Registry, arena: std.mem.Allocator) !Resolved {
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        r.begin();
        return .{
            .seeds = try arena.dupe(config.ZigSeed, r.seeds.items),
            .unverified = try arena.dupe([]const u8, r.unverified.items),
        };
    }
};

const download_deadline: std.Io.Duration = .fromSeconds(300);
const max_download = 256 * 1024 * 1024;

/// The tarball at `url`, into `digests`, as it arrives: through the network library's stream, so
/// a 50 MB tarball costs the library's queue (1 MiB) and not its size. Redirects (GitHub's and
/// ziglang.org's mirrors) are followed by the library, which keeps credentials at their origin (there
/// are none here).
fn download(arena: std.mem.Allocator, io: std.Io, url: []const u8, digests: *Digests) !void {
    var s = try net_client.open(arena, io, .{
        .url = url,
        .total = download_deadline,
        .deadline = .fromSeconds(60),
        .read_idle = .fromSeconds(60),
        .max_response = max_download,
    });
    defer s.close();
    if (s.status != .ok) return error.HttpStatus;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try s.read(&buf);
        if (n == 0) return;
        digests.update(buf[0..n]);
    }
}

/// A small file (a `.minisig`) whole.
fn downloadSmall(arena: std.mem.Allocator, io: std.Io, url: []const u8) ![]const u8 {
    const r = try net_client.fetch(arena, io, .{ .url = url, .deadline = download_deadline, .max_response = 64 * 1024 });
    if (r.status != .ok) return error.HttpStatus;
    return r.body;
}

test "a registry frees what it holds: its lists and the versions it queued" {
    var r: Registry = .{ .io = std.testing.io, .gpa = std.testing.allocator, .online = false };
    defer r.deinit();
    const seeds = [_]config.ZigSeed{.{ .version = "0.17.0", .sha256 = "" }};
    try r.add(.{ .seeds = &seeds, .unverified = &.{"0.16.0"} });
    r.discover("/tc", "d /tc/zig/0.15.2/x\nd /tc/zig/0.14.1/y");
    try std.testing.expectEqual(@as(usize, 1), r.pending.items.len);
}

test "a version verified for a job leaves nothing behind: its queued copy is freed, the seed kept" {
    var r: Registry = .{ .io = std.testing.io, .gpa = std.testing.allocator, .online = false };
    defer r.deinit();
    r.discover("/tc", "d /tc/zig/0.16.0/x\nd /tc/zig/0.15.2/y");
    // As `forJob` takes them; then what `resolve` found, in an arena freed before the registry.
    const taken = try std.testing.allocator.dupe([]const u8, r.pending.items);
    defer std.testing.allocator.free(taken);
    try r.inflight.appendSlice(r.gpa, r.pending.items);
    r.pending.clearRetainingCapacity();
    {
        var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const seeds = try a.dupe(config.ZigSeed, &.{.{ .version = try a.dupe(u8, "0.16.0"), .sha256 = try a.dupe(u8, "ab") }});
        try r.settle(taken, .{ .seeds = seeds, .unverified = try a.dupe([]const u8, &.{try a.dupe(u8, "0.15.2")}) });
    }
    try std.testing.expectEqual(@as(usize, 0), r.inflight.items.len);
    try std.testing.expectEqualStrings("0.16.0", r.seeds.items[0].version);
    try std.testing.expectEqualStrings("ab", r.seeds.items[0].sha256);
    try std.testing.expectEqualStrings("0.15.2", r.unverified.items[0]);
}

test "versions: each once, in order, at most three, nothing that is not a version" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const got = try versions(arena, "0.17.0, 0.16.0,0.17.0,0.15.2,0.14.1,0.18.0-dev.1+abc");
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("0.17.0", got[0]);
    try std.testing.expectEqualStrings("0.16.0", got[1]);
    try std.testing.expectEqualStrings("0.15.2", got[2]);
    try std.testing.expectEqual(@as(usize, 1), (try versions(arena, "0.17.0;rm -rf /,0.17.0")).len);
    try std.testing.expectEqual(@as(usize, 0), (try versions(arena, "")).len);
}

test "tarballUrl: a release under download/, a development build under builds/" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arch = @tagName(builtin.cpu.arch);
    try std.testing.expectEqualStrings("https://ziglang.org/download/0.17.0/zig-" ++ arch ++ "-linux-0.17.0.tar.xz", try tarballUrl(a.allocator(), "0.17.0"));
    try std.testing.expectEqualStrings("https://ziglang.org/builds/zig-" ++ arch ++ "-linux-0.18.0-dev.5+abc.tar.xz", try tarballUrl(a.allocator(), "0.18.0-dev.5+abc"));
}

test "check: a signed tarball gives its sha256; a tampered one, or another release's, gives nothing" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(3));
    const tarball = "a fixture standing in for a Zig tarball";
    const file = try tarballName(arena, "0.17.0");
    const f = try minisign.testing.fixture(arena, kp, tarball, try std.fmt.allocPrint(arena, "timestamp:1\tfile:{s}\thashed", .{file}));
    const pk = try minisign.PublicKey.parse(&f.pk);
    const seed = try check(arena, pk, "0.17.0", tarball, f.minisig);
    try std.testing.expectEqualStrings("0.17.0", seed.version);
    var digest: [32]u8 = undefined;
    Sha256.hash(tarball, &digest, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), seed.sha256);
    try std.testing.expectError(error.BadSignature, check(arena, pk, "0.17.0", "a fixture standing in for a Zig tarbalL", f.minisig));
    // A genuine signature of another release's file, served as this one.
    try std.testing.expectError(error.WrongFile, check(arena, pk, "0.16.0", tarball, f.minisig));
    // Signed by another key (not Zig's).
    try std.testing.expectError(error.WrongKey, check(arena, try minisign.PublicKey.parse(public_key), "0.17.0", tarball, f.minisig));
}

test "Registry: tool cache versions are queued once each, within the cap, and only Zig's" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var r: Registry = .{ .io = std.testing.io, .gpa = arena, .online = false };
    try r.add(.{ .seeds = &.{.{ .version = "0.17.0", .sha256 = "00" }}, .unverified = &.{} });
    const tc = "/opt/hostedtoolcache";
    r.discover(tc, "d " ++ tc ++ "/zig/0.17.0/zig-x86_64-linux-0.17.0\n" ++
        "d " ++ tc ++ "/node/22.1.0/x64\n" ++
        "d " ++ tc ++ "/zig/0.16.0/zig-x86_64-linux-0.16.0\n" ++
        "d " ++ tc ++ "/zig/0.16.0/other\n" ++
        "d " ++ tc ++ "/zig/0.15.2/zig-x86_64-linux-0.15.2\n" ++
        "d " ++ tc ++ "/zig/0.14.1/zig-x86_64-linux-0.14.1\n" ++
        "d /elsewhere/zig/0.13.0/x");
    try std.testing.expectEqual(@as(usize, 2), r.pending.items.len);
    try std.testing.expectEqualStrings("0.16.0", r.pending.items[0]);
    try std.testing.expectEqualStrings("0.15.2", r.pending.items[1]);
    // Without a client nothing is verified, so nothing pending is seeded.
    const got = try r.forJob(arena);
    try std.testing.expectEqual(@as(usize, 1), got.seeds.len);
    try std.testing.expectEqualStrings("0.17.0", got.seeds[0].version);
}

/// `FakeResolve` behind a mirror that answers only once `open` is set, or never.
const SlowResolve = struct {
    var asked: std.Io.Event = .unset;
    var open: std.Io.Event = .unset;

    fn run(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, list: []const u8) anyerror!Resolved {
        asked.set(io);
        try open.wait(io);
        return FakeResolve.run(arena, gpa, io, list);
    }

    fn reset() void {
        asked = .unset;
        open = .unset;
        FakeResolve.calls = 0;
    }
};

test "no job and no start waits for a release to be verified: a slow mirror holds neither, and what it gives reaches the jobs after, the pre-warm and the next start" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const dir = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "state" });
    SlowResolve.reset();
    var builds: struct {
        got: [4][]const u8 = undefined,
        n: usize = 0,
        fn want(b: *@This(), s: config.ZigSeed) void {
            b.got[b.n] = s.version;
            b.n += 1;
        }
    } = .{};
    {
        var r: Registry = .{ .io = io, .gpa = std.testing.allocator, .online = true, .resolver = SlowResolve.run };
        defer r.deinit();
        // The mirror does not answer: were the start or a job to wait for it, this test would hang.
        const start = try r.configured(arena, "0.17.0", dir);
        try std.testing.expectEqual(@as(usize, 0), start.seeds.len);
        try SlowResolve.asked.wait(io);
        r.discover("/tc", "d /tc/zig/0.16.0/x\nd /tc/zig/0.15.2/y");
        const early = try r.forJob(arena);
        try std.testing.expectEqual(@as(usize, 0), early.seeds.len);
        try std.testing.expectEqual(@as(usize, 0), early.unverified.len);
        r.passOn(&builds);
        try std.testing.expectEqual(@as(usize, 0), builds.n);

        // It answers: the first is verified, then those a tool cache had, by the one task.
        SlowResolve.open.set(io);
        const late = while (true) {
            const got = try r.forJob(arena);
            if (got.seeds.len == 2 and got.unverified.len == 1) break got;
            try io.sleep(.fromMilliseconds(1), .awake);
        };
        try std.testing.expectEqualStrings("0.17.0", late.seeds[0].version);
        try std.testing.expectEqualStrings("0.16.0", late.seeds[1].version);
        try std.testing.expectEqualStrings("0.15.2", late.unverified[0]);
        try std.testing.expectEqual(@as(usize, 2), FakeResolve.calls);
        r.passOn(&builds);
        r.passOn(&builds);
        try std.testing.expectEqual(@as(usize, 2), builds.n);
    }
    // The next start has both, the tool cache's too, and downloads nothing.
    var next: Registry = .{ .io = io, .gpa = std.testing.allocator, .online = true, .resolver = SlowResolve.run };
    defer next.deinit();
    const again = try next.configured(arena, "0.17.0,0.16.0", dir);
    try std.testing.expectEqual(@as(usize, 2), again.seeds.len);
    try std.testing.expectEqual(@as(usize, 2), FakeResolve.calls);
    // The pre-warm starts with those: it is not told of them again.
    builds.n = 0;
    next.passOn(&builds);
    try std.testing.expectEqual(@as(usize, 0), builds.n);
}

test "a runner that stops does not wait for a release being downloaded" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    SlowResolve.reset();
    var r: Registry = .{ .io = std.testing.io, .gpa = std.testing.allocator, .online = true, .resolver = SlowResolve.run };
    r.discover("/tc", "d /tc/zig/0.17.0/x");
    try SlowResolve.asked.wait(std.testing.io);
    // Never opened: `deinit` returns because it ends the download, and frees what was queued.
    r.deinit();
    try std.testing.expectEqual(@as(usize, 0), FakeResolve.calls);
}

test "kept seeds: verifying one keeps the others the file had, the newest first and no more than the limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var old: std.Io.Writer.Allocating = .init(arena);
    for (0..max_kept) |i| try old.writer.print("0.18.0-dev.{d} {s}\n", .{ i, hex64('d') });
    try tmp.dir.writeFile(io, .{ .sub_path = kept_file, .data = old.written() });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    FakeResolve.calls = 0;
    const got = try resolveKept(arena, std.testing.allocator, io, "0.17.0", root, FakeResolve.run);
    try std.testing.expectEqual(@as(usize, 1), got.seeds.len);
    const kept = try loadKept(arena, io, root);
    try std.testing.expectEqual(@as(usize, max_kept), kept.len);
    try std.testing.expectEqualStrings("0.17.0", kept[0].version);
    try std.testing.expectEqualStrings("0.18.0-dev.0", kept[1].version);
}

/// 64 times `c`, at compile time: a sha256's length.
fn hex64(comptime c: u8) *const [64]u8 {
    const S = struct {
        const out: [64]u8 = @splat(c);
    };
    return &S.out;
}

/// `resolve` for the kept file's tests: 0.17.0 and 0.16.0 verify, any other version does not, and
/// each call's list is recorded.
const FakeResolve = struct {
    var asked: [4][]const u8 = undefined;
    var calls: usize = 0;
    const sha_a = hex64('a');
    const sha_b = hex64('b');

    fn run(arena: std.mem.Allocator, _: std.mem.Allocator, _: std.Io, list: []const u8) anyerror!Resolved {
        asked[calls] = try arena.dupe(u8, list);
        calls += 1;
        var seeds: std.ArrayList(config.ZigSeed) = .empty;
        var unverified: std.ArrayList([]const u8) = .empty;
        for (try versions(arena, list)) |v| {
            if (std.mem.eql(u8, v, "0.17.0")) {
                try seeds.append(arena, .{ .version = v, .sha256 = sha_a });
            } else if (std.mem.eql(u8, v, "0.16.0")) {
                try seeds.append(arena, .{ .version = v, .sha256 = sha_b });
            } else try unverified.append(arena, v);
        }
        return .{ .seeds = seeds.items, .unverified = unverified.items };
    }
};

test "kept seeds: a start downloads only what no earlier start verified, and keeps what it verified" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ root, "state" });
    FakeResolve.calls = 0;

    // The first start: nothing kept, so all three are resolved; the two that verify are kept.
    const first = try resolveKept(arena, std.testing.allocator, io, "0.17.0,0.15.2,0.16.0", dir, FakeResolve.run);
    try std.testing.expectEqual(@as(usize, 1), FakeResolve.calls);
    try std.testing.expectEqualStrings("0.17.0,0.15.2,0.16.0", FakeResolve.asked[0]);
    try std.testing.expectEqual(@as(usize, 2), first.seeds.len);
    try std.testing.expectEqualStrings("0.17.0", first.seeds[0].version);
    try std.testing.expectEqualStrings("0.16.0", first.seeds[1].version);
    try std.testing.expectEqualStrings("0.15.2", first.unverified[0]);
    const path = try std.fs.path.join(arena, &.{ dir, kept_file });
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, st.permissions.toMode()) & 0o777);

    // The next start: only the release that did not verify is tried again.
    const second = try resolveKept(arena, std.testing.allocator, io, "0.17.0,0.15.2,0.16.0", dir, FakeResolve.run);
    try std.testing.expectEqual(@as(usize, 2), FakeResolve.calls);
    try std.testing.expectEqualStrings("0.15.2", FakeResolve.asked[1]);
    try std.testing.expectEqual(@as(usize, 2), second.seeds.len);
    try std.testing.expectEqualStrings("0.17.0", second.seeds[0].version);
    try std.testing.expectEqualStrings(FakeResolve.sha_a, second.seeds[0].sha256);
    try std.testing.expectEqualStrings(FakeResolve.sha_b, second.seeds[1].sha256);

    // All kept: nothing is downloaded at all.
    const third = try resolveKept(arena, std.testing.allocator, io, "0.16.0, 0.17.0", dir, FakeResolve.run);
    try std.testing.expectEqual(@as(usize, 2), FakeResolve.calls);
    try std.testing.expectEqualStrings("0.16.0", third.seeds[0].version);
    try std.testing.expectEqualStrings("0.17.0", third.seeds[1].version);
    try std.testing.expectEqual(@as(usize, 0), third.unverified.len);
}

test "kept seeds: a line that is not a version and a sha256 is left out, and its release downloaded" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const good = "0.17.0 " ++ hex64('c');
    const text = good ++ "\n0.16.0 " ++ hex64('C') ++ "\n0.15.2 abc\n0.14.1 " ++ hex64('d') ++ " more\n;rm " ++
        hex64('e') ++ "\n\n0.13.0\n";
    const kept = try parseKept(arena, text);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("0.17.0", kept[0].version);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = kept_file, .data = "0.17.0 " ++ hex64('z') ++ "\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    FakeResolve.calls = 0;
    const got = try resolveKept(arena, std.testing.allocator, io, "0.17.0", root, FakeResolve.run);
    try std.testing.expectEqual(@as(usize, 1), FakeResolve.calls);
    try std.testing.expectEqualStrings(FakeResolve.sha_a, got.seeds[0].sha256);
}
