//! The native backend's layer store: the layers steps left, kept between jobs under the key of what
//! made them, so a step whose inputs are unchanged since an earlier job is replayed instead of run.
//! It does what BuildKit's cache would, and keeps the step cache's key: a step's key is its
//! parent's key, its script and its stable environment, never the volatile variables or the mounts'
//! content.
//!
//! On disk, under the store's directory (`RUNNER_NATIVE_STORE`, mode 0700):
//!
//!     layers/<key>/fs       the layer's tree, an overlay upper become a lower
//!     layers/<key>/log      the step's output as it was printed, markers and all
//!     layers/<key>/fc       its combined file commands (`scripts.writeCombinedFileCommands`)
//!     layers/<key>/meta     its format, kind, bytes on disk and record's lengths and sha256s
//!     layers/<key>/lock     held shared by every job using the layer; its mtime is its last use
//!     layers/<key>/digest   its deterministic digest, once asked for (`layerDigest`)
//!     keys/<key>.lock       held while a step with that key runs (`lockKey`)
//!     jobs/<id>/            the jobs running now (`Backend`)
//!
//! A layer is built under `layers/.tmp-<key>-<n>` and published by one rename, so a reader finds
//! it whole or not at all. Only a step that exited 0, is not always-run (it uses no secret) and
//! whose parent is in the store is published (`Backend.execScript`), so a failure is never
//! replayed (#69) and no layer or log holds a step's secrets.

const Store = @This();

const std = @import("std");
const logfmt = @import("../logfmt.zig");
const builtin = @import("builtin");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;
const Sha256 = @import("../sha256.zig").Sha256;
const job_steps = @import("../steps.zig");
const Eviction = @import("evict.zig");
const reaper = @import("reaper.zig");
const sync_choice = @import("sync_choice.zig");
const phases = @import("phases.zig");
const key_diff = @import("key_diff.zig");

/// The store's directory.
root: []const u8,
/// Past this many bytes of layers, the least recently used go (`collect`).
max_bytes: u64 = default_max_bytes,
/// What `collect` keeps the rest of the store to (`evict.zig`).
limits: Eviction.Limits = .{},
/// A descriptor on the store's filesystem, opened when the job began (`syncCursor`): `syncfs` on
/// it reports a write error since then even if another job's `syncfs` was told first, which one
/// opened at the publish would miss. Null: the publish's own.
sync_fd: ?linux.fd_t = null,
/// What the job's syncs have found, shared by every copy of this `Store` (`SyncLog`). Null:
/// nothing is tracked, and a failed sync fails only its own publish.
sync_log: ?*SyncLog = null,
/// Whether a publish leaves its layer's data to be synced later (`settlePending`): at the job's next
/// publish, or at its end after its result was reported. Needs `sync_log`, and a boot id to name.
/// Off by default: a publish then syncs before it renames, and the layer is durable when it is seen.
defer_sync: bool = false,
/// What the disk is doing, when a test says so; null reads the machine's (`sync_choice.read`).
sync_load: ?sync_choice.Load = null,
/// The boot this store takes itself to be in, when a test says so (a crash test replays a disk
/// inside one boot); null reads the kernel's (`epochOf`).
epoch: ?Epoch = null,
/// Whether an evicted layer's tree is deleted by `reaper`'s thread, after the job's end has
/// returned, rather than by `collect`. Off in tests that count what is left when it returns.
defer_delete: bool = false,
/// Whether a job's end hands its upkeep (the layers' directory synced, `collect`) to `collector`'s
/// thread, to run once the runner is polling again, instead of running it before it returns. A
/// store that may be over its cap runs it inline all the same (`lagFits`).
defer_collect: bool = false,
/// How long the first of the jobs ending together waits for the others' settles, so that they
/// share one `syncfs` (`settleEnd`), in ms; 0: each job's end settles its own (`settlePending`).
settle_window_ms: u32 = 0,

pub const default_max_bytes: u64 = 10 * 1024 * 1024 * 1024;

pub const Key = [Sha256.digest_length]u8;

pub fn hex(k: Key) [2 * Sha256.digest_length]u8 {
    return std.fmt.bytesToHex(k, .lower);
}

/// The store's format: what a layer and its record mean (the sandbox that made the tree, the
/// record's files and how they replay, the key's extras). Part of every base's parent
/// (`Backend.below`), so every key: bump it with any change to those, and a runner upgraded
/// finds none of the layers an older one left (`collect` removes them, as not whole).
pub const store_format = "zig-runner native store 6";

/// What a key is of: a job's base, a step's container (a `run:` step's exec, or a checkout's
/// fetch), or one keyed on what a step produced.
pub const Tag = enum(u64) { base = 0, step = 1, output_keyed = 2 };

/// A key, from its preimage (docs/decisions/0008-step-key-is-its-inputs.md; test vectors in
/// `native/testdata/step_keys.tsv`): the tag as a u64, then the parent's key, the
/// script's text, the count of stable bindings and each name and value (`core`), every field
/// prefixed with its length as a u64, little-endian, so two different lists of fields never hash
/// alike. The rest of what a key is made of (who runs it, where, the files kept) follows the
/// core (`Backend.keyFor`).
pub const KeyHasher = struct {
    h: Sha256,
    /// Tests: the preimage's bytes too.
    bytes: ?*std.Io.Writer = null,

    pub fn init(tag: Tag) KeyHasher {
        var k: KeyHasher = .{ .h = .init(.{}) };
        k.int(@backingInt(tag));
        return k;
    }

    /// A digest that is no key (a tree's, what lies below a base): no tag.
    pub fn plain(what: []const u8) KeyHasher {
        var k: KeyHasher = .{ .h = .init(.{}) };
        k.field(what);
        return k;
    }

    /// The core, after the tag: the parent's key, the script, and the stable env in the
    /// container's order (`stableEnv`), counted first.
    pub fn core(k: *KeyHasher, parent: Key, script: []const u8, env: anytype) void {
        k.field(&parent);
        k.field(script);
        var stable: u64 = 0;
        for (env) |e| stable += @intFromBool(stableEnv(e.name));
        k.int(stable);
        for (env) |e| if (stableEnv(e.name)) {
            k.field(e.name);
            k.field(e.value);
        };
    }

    pub fn field(k: *KeyHasher, b: []const u8) void {
        k.int(b.len);
        k.update(b);
    }

    pub fn int(k: *KeyHasher, v: u64) void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        k.update(&b);
    }

    /// A field's bytes in pieces, after its length (`int`).
    pub fn update(k: *KeyHasher, b: []const u8) void {
        k.h.update(b);
        if (k.bytes) |out| out.writeAll(b) catch {};
    }

    pub fn final(k: *KeyHasher) Key {
        return k.h.finalResult();
    }
};

/// Whether a container variable is part of a key. Not the run-specific ones
/// (`job_steps.volatile_env`), which steps are given withheld (`job_steps.volatile_sentinel`) unless
/// they always run, nor the runner's own per-job values, volatile too (the event, the
/// ran marker, the markers' secret), nor the secret aliases.
pub fn stableEnv(name: []const u8) bool {
    if (job_steps.isVolatile(name)) return false;
    for ([_][]const u8{ job_steps.event_env, job_steps.ran_env, job_steps.mark_env }) |n|
        if (std.mem.eql(u8, name, n)) return false;
    return !std.mem.startsWith(u8, name, "ZIG_SECRET_");
}

/// How `prepare` checks the store's place.
pub const Prepare = struct {
    /// Whether every directory above the store must be safe from other users (`unsafeParents`).
    /// Off only in tests, whose stores are under a checkout a non-root user owns.
    check_parents: bool = true,
};

/// The store's directories, made if missing, and the store made the runner's alone: owned by the
/// runner's user (root on a root runner, set through a descriptor opened through no symlink) and
/// mode 0700, with no directory above it another user can write (`unsafeParents`). On a root
/// runner its layers hold files with the canonical ids, so a job's set-uid-root file or file
/// capability is the host's root's on disk: whoever could reach the store, or replace a directory
/// on the way to it, would have the host's root. An error when the store is not so, after
/// logging why (`secure` returns the reason, for the probe to give it).
pub fn prepare(arena: Allocator, io: std.Io, root: []const u8, how: Prepare) !void {
    if (try secure(arena, io, root, how)) |why| {
        logfmt.err("store_unsafe", "path={f} why={f}", .{ logfmt.q(root), logfmt.q(why) });
        return error.StoreUnsafe;
    }
}

/// `prepare`'s work: null when the store is the runner's alone, else why it is not.
pub fn secure(arena: Allocator, io: std.Io, root: []const u8, how: Prepare) !?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    if (!std.fs.path.isAbsolute(root))
        return try std.fmt.allocPrint(arena, "the native store {s} is not an absolute path", .{root});
    // 0755, not the default 0777: under a umask of 002 (Ubuntu's for a user) the directories made
    // above the store would be writable by the user's group, and `unsafeParents` then refuses the
    // store the runner has just made (a rootless runner's default, ~/.cache/zig-runner).
    for ([_][]const u8{ "layers", "keys", "jobs", "steps" }) |d| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, d });
        _ = try cwd.createDirPathStatus(io, path, .fromMode(0o755));
    }
    const owner = linux.geteuid();
    if (how.check_parents) if (try unsafeParents(arena, io, root, owner)) |why| return why;
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const rc = linux.open(try arena.dupeSentinel(u8, root, 0), flags, 0);
    if (linux.errno(rc) != .SUCCESS) return try std.fmt.allocPrint(arena, "the native store {s} " ++
        "cannot be opened as a directory through no symlink", .{root});
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    if (owner == 0) _ = linux.fchown(fd, 0, 0);
    _ = linux.fchmod(fd, 0o700);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &st)) != .SUCCESS)
        return error.Stat;
    if (st.uid != owner or st.mode & 0o7777 != 0o700) return try std.fmt.allocPrint(
        arena,
        "the native store {s} is owned by uid {d} with mode {o}, not the runner's (uid {d}) " ++
            "with mode 700, and could not be made so",
        .{ root, st.uid, st.mode & 0o7777, owner },
    );
    return null;
}

/// Why a directory above `root` would let another user than `owner` (and root) replace the
/// store, or a directory on the way to it: one owned by another user, or writable by others (or by
/// its group, but for group root) without the sticky bit (which `/tmp` has: there only an entry's owner may rename
/// it). Checked along the path as given and along the path it resolves to, so a symlink on the
/// way is safe only where it cannot be changed and points somewhere that cannot either. Null
/// when none.
fn unsafeParents(arena: Allocator, io: std.Io, root: []const u8, owner: u32) !?[]const u8 {
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io, root, arena);
    for ([_][]const u8{ root, real }) |path|
        if (try unsafeFrom(arena, std.fs.path.dirname(path), root, owner)) |why| return why;
    return null;
}

/// `unsafeParents`' test of `first` and every directory above it, for the store at `root`.
fn unsafeFrom(arena: Allocator, first: ?[]const u8, root: []const u8, owner: u32) !?[]const u8 {
    var next = first;
    while (next) |up| : (next = std.fs.path.dirname(up)) {
        const z = try arena.dupeSentinel(u8, up, 0);
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .UID = true, .GID = true, .MODE = true }, &st)) != .SUCCESS)
            return try std.fmt.allocPrint(arena, "{s}, above the native store, cannot be read", .{up});
        if (st.uid != 0 and st.uid != owner) return try std.fmt.allocPrint(
            arena,
            "{s}, above the native store {s}, is owned by uid {d}, who could replace the " ++
                "store; its directories must be root's (or the rootless runner's own)",
            .{ up, root, st.uid },
        );
        // Group root's write is root's (a umask of 002 gives it to what root makes).
        const writable: u32 = if (st.gid == 0) 0o002 else 0o022;
        if (st.mode & writable != 0 and st.mode & linux.S.ISVTX == 0) return try std.fmt.allocPrint(
            arena,
            "{s}, above the native store {s}, is writable by its group or others (mode {o}) " ++
                "without the sticky bit, so another user could replace the store",
            .{ up, root, st.mode & 0o7777 },
        );
    }
    return null;
}

/// What `secure` would find of the store at `root`, found by reading only: no directory is made
/// and no owner or mode changed. For `zig-runner --check` (`check.zig`).
pub const Inspection = struct {
    /// Why the runner would refuse the store, as `secure` says it; null when it would not.
    unsafe: ?[]const u8 = null,
    /// The store is not there yet: the runner makes it, and the directories up to it, at its
    /// first job.
    missing: bool = false,
    /// The store's owner and mode when they are not the runner's and 0700, which `secure` makes
    /// them (a root runner may change the owner; a rootless one only the mode of its own).
    owner: ?u32 = null,
    mode: ?u32 = null,
    /// The store, or the nearest directory above it that exists: where its filesystem is seen.
    existing: []const u8 = "",
};

pub fn inspect(arena: Allocator, io: std.Io, root: []const u8, how: Prepare) !Inspection {
    if (!std.fs.path.isAbsolute(root)) return .{
        .unsafe = try std.fmt.allocPrint(arena, "the native store {s} is not an absolute path", .{root}),
    };
    const owner = linux.geteuid();
    var existing: []const u8 = root;
    while (!present(arena, existing)) existing = std.fs.path.dirname(existing) orelse "/";
    if (existing.len != root.len) {
        var found: Inspection = .{ .missing = true, .existing = existing };
        var st: linux.Statx = undefined;
        const z = try arena.dupeSentinel(u8, existing, 0);
        if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .TYPE = true }, &st)) != .SUCCESS or
            !linux.S.ISDIR(st.mode))
        {
            found.unsafe = try std.fmt.allocPrint(arena, "{s}, on the way to the native store {s}, " ++
                "is not a directory", .{ existing, root });
            return found;
        }
        if (how.check_parents) {
            // What the runner makes on the way is its own, mode 0755: only what is there counts.
            const real = try std.Io.Dir.cwd().realPathFileAlloc(io, existing, arena);
            for ([_][]const u8{ existing, real }) |path|
                if (try unsafeFrom(arena, path, root, owner)) |why| {
                    found.unsafe = why;
                    return found;
                };
        }
        if (linux.errno(linux.access(z, linux.W_OK)) != .SUCCESS)
            found.unsafe = try std.fmt.allocPrint(arena, "the native store {s} cannot be made: " ++
                "{s} is not writable by the runner (uid {d})", .{ root, existing, owner });
        return found;
    }
    var found: Inspection = .{ .existing = root };
    if (how.check_parents) if (try unsafeParents(arena, io, root, owner)) |why| {
        found.unsafe = why;
        return found;
    };
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const rc = linux.open(try arena.dupeSentinel(u8, root, 0), flags, 0);
    const fd = std.math.cast(linux.fd_t, rc) orelse -1;
    if (linux.errno(rc) != .SUCCESS or fd < 0) {
        found.unsafe = try std.fmt.allocPrint(arena, "the native store {s} cannot be opened as a " ++
            "directory through no symlink", .{root});
        return found;
    }
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &st)) != .SUCCESS)
        return error.Stat;
    if (st.uid != owner) {
        found.owner = st.uid;
        // Only root may give the store to itself (`secure`'s `fchown`).
        if (owner != 0) found.unsafe = try std.fmt.allocPrint(arena, "the native store {s} is " ++
            "owned by uid {d}, not the runner's (uid {d}), and the runner cannot make it its own", .{
            root, st.uid, owner,
        });
    }
    if (st.mode & 0o7777 != 0o700) found.mode = st.mode & 0o7777;
    return found;
}

/// Whether `path` names anything (a dangling symlink is nothing).
fn present(arena: Allocator, path: []const u8) bool {
    const z = arena.dupeSentinel(u8, path, 0) catch return false;
    return linux.errno(linux.access(z, linux.F_OK)) == .SUCCESS;
}

fn layerDir(s: Store, arena: Allocator, key: Key) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/layers/{s}", .{ s.root, &hex(key) });
}

const lock_sh: i32 = 1;
const lock_ex: i32 = 2;
const lock_nb: i32 = 4;

fn flock(f: std.Io.File, how: i32) bool {
    return linux.errno(linux.flock(f.handle, how)) == .SUCCESS;
}

/// Held while a step with this key runs, so two jobs sharing the store (a pool's runners, or two
/// jobs of one) never run one key at once: the second waits, then finds the first's layer.
/// Polled, so `stop` (a cancel or a timeout while it waits) ends the wait with `error.Stopped`;
/// the waiting task's own cancel ends it with `error.Canceled`.
/// A lock file `collect` removed while it was being taken is not trusted: the lock is taken only
/// on the file the path names.
pub fn lockKey(
    s: Store,
    arena: Allocator,
    io: std.Io,
    key: Key,
    stop: *const std.atomic.Value(bool),
) !std.Io.File {
    const path = try std.fmt.allocPrint(arena, "{s}/keys/{s}.lock", .{ s.root, &hex(key) });
    while (true) {
        const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        if (flock(f, lock_ex | lock_nb)) {
            if (sameFile(f, path)) return f;
            f.close(io);
            continue;
        }
        f.close(io);
        if (stop.load(.acquire)) return error.Stopped;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
}

/// Whether some process holds the key's lock (`lockKey`): this one's own holder too, as a lock
/// taken through another open of the file conflicts with it. The path is made on the stack: a
/// failed allocation answered "no one holds it", and the publish refused with `KeyNotLocked` for
/// memory it had run out of; a path too long for the stack names no lock file.
fn keyLocked(s: Store, io: std.Io, key: Key) bool {
    var buf: [linux.PATH_MAX]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/keys/{s}.lock", .{ s.root, &hex(key) }) catch return false;
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer f.close(io);
    return !flock(f, lock_ex | lock_nb);
}

/// A layer a job uses, held shared until the job ends: eviction takes the lock exclusively, so
/// it never removes a layer under a running job.
pub const Layer = struct {
    /// The layer's tree, an overlay lower.
    fs: []const u8,
    lock: std.Io.File,
    /// How many entries (files, directories, anything; a hard link's every name) the tree held when
    /// it was published: the walk that measured its bytes counted them (`treeSize`).
    entries: u64 = 0,
    run: Run = no_run,
};

/// Which run of its script made a step's layer: random, as two runs under one key may leave
/// different trees. `no_run` for a base or a fetched tree, the same whenever it is made.
pub const Run = [16]u8;
const no_run: Run = @splat(0);

/// The key of the state `run` left under `key`, for the keys of what goes on it: a layer made over
/// one run's tree is never replayed over another's.
pub fn stateKey(key: Key, run: Run) Key {
    if (std.mem.eql(u8, &run, &no_run)) return key;
    var h: KeyHasher = .plain("a run of a step");
    h.field(&key);
    h.field(&run);
    return h.final();
}

/// What made a layer, which says what its record must hold: a step's file commands end with its
/// ran marker; a base's and a checkout's fetch's are empty.
pub const Kind = enum { base, step, fetch };

/// A stored layer found: held, with its record.
pub const Hit = struct { layer: Layer, rec: Record };

/// The layer stored under `key`, held (`Layer`), checked whole (`readEntry`) and its last use now;
/// null when there is none. An entry that cannot be replayed (a part missing or cut short, a disk
/// that filled, a hand that changed it) is evicted, and then is a miss too; `error.Invalid` when
/// another job holds it, so it can be neither replayed nor replaced now.
pub fn open(s: Store, arena: Allocator, io: std.Io, key: Key) !?Hit {
    const dir = try s.layerDir(arena, key);
    const lock_path = try join(arena, dir, "lock");
    const f = std.Io.Dir.cwd().openFile(io, lock_path, .{}) catch return null;
    // Waits out an eviction under way, which then leaves the path naming nothing.
    if (!flock(f, lock_sh) or !sameFile(f, lock_path)) {
        f.close(io);
        return null;
    }
    const rec = s.readEntry(arena, io, dir) catch |e| {
        f.close(io);
        // Another job's layer not yet durable is a miss, and is that job's to make durable or poison.
        if (e == error.PendingOfAnotherJob) return null;
        // Out of memory says nothing of the entry: a whole layer was evicted for it.
        if (e == error.OutOfMemory) return e;
        if (s.evict(arena, io, &hex(key))) return null;
        return error.Invalid;
    };
    // Only a whole entry counts as used, so a broken one ages out.
    _ = linux.utimensat(f.handle, null, null, 0);
    return .{ .layer = .{ .fs = try join(arena, dir, "fs"), .lock = f, .run = rec.run }, .rec = rec };
}

/// Marks a job's chain of stored layers (`locks`, oldest first, each held) as used, the base last
/// and newest, so `collect`'s least-recently-used order evicts a child before its parent.
///
/// A step's layer is a diff over its parents' (an overlay lower each), and a job reaches a layer
/// only through every ancestor's `open` or `publish`, each earlier than its child's: left alone,
/// the ancestors are always the older and go first. A step's child kept without it is never
/// replayed again (`stateKey`), so the room it takes is lost until it is evicted too. Each ancestor a nanosecond newer keeps the order
/// exact where the clock is coarse. Nothing here stops an eviction: only the order changes, so the
/// cap and the disk's floor free the same bytes.
pub fn touchChain(io: std.Io, locks: []const std.Io.File) void {
    const now_ns = std.Io.Clock.real.now(io).toNanoseconds();
    for (locks, 0..) |l, i| {
        const ns = now_ns + @as(i128, locks.len - 1 - i);
        const t: linux.timespec = .{
            .sec = std.math.cast(@FieldType(linux.timespec, "sec"), @divFloor(ns, std.time.ns_per_s)) orelse return,
            .nsec = std.math.cast(@FieldType(linux.timespec, "nsec"), @mod(ns, std.time.ns_per_s)) orelse return,
        };
        _ = linux.utimensat(l.handle, null, &[2]linux.timespec{ t, t }, 0);
    }
}

/// What replaying a stored step needs: its output as printed, and its file commands.
pub const Record = struct {
    log: []const u8,
    fc: []const u8,
    /// The key's components (`key_diff.zig`), written beside the record for `key-diff`. Advisory:
    /// not in `meta`, never read to replay, so an entry without them is whole.
    components: []const u8 = "",
    /// Set when it is read (`Layer.run`).
    run: Run = no_run,
};

/// A step that printed more than this is not published: its replay would hold it all in memory.
/// The shared limit on a recorded output (`job_steps.max_recorded_bytes`).
pub const max_record_bytes = job_steps.max_recorded_bytes;

const combinedPart = @import("../steps/scripts.zig").combinedPart;

/// Why a record cannot be stored or replayed as a `kind`'s, or null when it can.
fn recordFault(kind: Kind, rec: Record) ?anyerror {
    if (rec.log.len > max_record_bytes or rec.fc.len > max_record_bytes)
        return error.RecordTooLarge;
    return switch (kind) {
        // Its file commands are whole, every part its length and the ran marker last
        // (`scripts.combinedPart`): otherwise they were cut short.
        .step => if (combinedPart(rec.fc, "ran") == null) error.ShortRecord else null,
        .base, .fetch => if (rec.fc.len > 0) error.ShortRecord else null,
    };
}

/// An entry's `meta`: the store's format, what made it, its bytes on disk, and its record's
/// files' lengths and sha256s, so a part cut short or changed is told from a whole one.
/// The kernel's id of this boot (a UUID: 36 characters), new at every boot and never reused, which
/// is why a layer whose data had not reached the disk can be told from one that had: a pending
/// layer (`Meta.pending`) of another boot is one a crash may have emptied.
const boot_id_len = 36;
const BootId = [boot_id_len]u8;
const pending_line = "pending ";

/// What a pending layer's page cache belongs to: the boot, and the mount of the store's filesystem
/// (`STATX_MNT_ID_UNIQUE`, never reused in a boot). The same boot with the filesystem unmounted and
/// mounted again, or its device lost and back, is another cache: what was in the old one may never
/// have reached the disk.
pub const Epoch = struct {
    boot: BootId,
    mnt: u64,
};

/// The epoch of the filesystem `path` is on, or null when the boot id or the mount's unique id
/// (Linux 6.8) cannot be read: a publish then syncs before it renames.
pub noinline fn epochOf(io: std.Io, path: []const u8) ?Epoch {
    const boot = bootId(io) orelse return null;
    var buf: [linux.PATH_MAX]u8 = undefined;
    const z = cPath(&buf, path) orelse return null;
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z, 0, .{ .MNT_ID_UNIQUE = true }, &st);
    if (linux.errno(rc) != .SUCCESS or !st.mask.MNT_ID_UNIQUE) return null;
    return .{ .boot = boot, .mnt = st.mnt_id };
}

/// This boot's id, or null when it cannot be read: a publish is then made synchronous, and a pending
/// layer is refused.
noinline fn bootId(io: std.Io) ?BootId {
    var buf: [64]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, "/proc/sys/kernel/random/boot_id", &buf) catch return null;
    const id = std.mem.trimEnd(u8, text, "\n");
    return if (id.len == boot_id_len) id[0..boot_id_len].* else null;
}

/// The epoch of the layers directory now, or null when it cannot be told. Made on the stack, as an
/// allocation that failed answered null, which `inThisBoot` read as another boot (and `open`
/// evicted the layer for it) and `deferEpoch` as a filesystem with no epoch.
fn nowEpoch(s: Store, io: std.Io) ?Epoch {
    if (s.epoch) |e| return e;
    var buf: [linux.PATH_MAX]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/layers", .{s.root}) catch return null;
    return epochOf(io, path);
}

fn inThisBoot(s: Store, io: std.Io, e: Epoch) bool {
    const now = s.nowEpoch(io) orelse return false;
    return now.mnt == e.mnt and std.mem.eql(u8, &now.boot, &e.boot);
}

const Meta = struct {
    /// Where a layer whose data was not yet synced was renamed in (`pending_line`); null once it was.
    pending: ?Epoch = null,
    kind: Kind,
    run: Run,
    bytes: u64,
    log_len: u64,
    fc_len: u64,
    log_sha: Key,
    fc_sha: Key,

    /// A pending layer's meta has the line `pending <boot id> <mount id>` right after its format: a meta cut
    /// short (it is not synced, so a crash may) can then never read as a durable one, whose lines are
    /// the same without it.
    fn write(m: Meta, arena: Allocator) ![]const u8 {
        const pending = if (m.pending) |e|
            try std.fmt.allocPrint(arena, "{s}{s} {d}\n", .{ pending_line, &e.boot, e.mnt })
        else
            "";
        return std.fmt.allocPrint(arena, "format {s}\n{s}kind {t}\nrun {s}\nbytes {d}\nlog {d} {s}\n" ++
            "fc {d} {s}\n", .{
            store_format,
            pending,
            m.kind,
            &std.fmt.bytesToHex(m.run, .lower),
            m.bytes,
            m.log_len,
            &hex(m.log_sha),
            m.fc_len,
            &hex(m.fc_sha),
        });
    }

    fn parse(text: []const u8) !Meta {
        var m: Meta = undefined;
        m.pending = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        const want = [_][]const u8{ "format", "kind", "run", "bytes", "log", "fc" };
        for (want) |name| {
            if (name[0] == 'k') if (lines.peek()) |next| if (std.mem.startsWith(u8, next, pending_line)) {
                const id = next[pending_line.len..];
                if (id.len < boot_id_len + 2 or id[boot_id_len] != ' ') return error.BadMeta;
                m.pending = .{
                    .boot = id[0..boot_id_len].*,
                    .mnt = std.fmt.parseInt(u64, id[boot_id_len + 1 ..], 10) catch return error.BadMeta,
                };
                _ = lines.next();
            };
            const line = lines.next() orelse return error.BadMeta;
            var f = std.mem.splitScalar(u8, line, ' ');
            if (!std.mem.eql(u8, f.next() orelse "", name)) return error.BadMeta;
            const v = f.rest();
            switch (name[0]) {
                'f' => if (name.len == 2) {
                    try parseFile(v, &m.fc_len, &m.fc_sha);
                } else if (!std.mem.eql(u8, v, store_format)) return error.BadMeta,
                'k' => m.kind = std.meta.stringToEnum(Kind, v) orelse return error.BadMeta,
                'r' => if (v.len != 2 * m.run.len) return error.BadMeta else {
                    _ = try std.fmt.hexToBytes(&m.run, v);
                },
                'b' => m.bytes = try std.fmt.parseInt(u64, v, 10),
                'l' => try parseFile(v, &m.log_len, &m.log_sha),
                else => unreachable,
            }
        }
        return m;
    }

    fn parseFile(v: []const u8, len: *u64, sha: *Key) !void {
        var f = std.mem.splitScalar(u8, v, ' ');
        len.* = try std.fmt.parseInt(u64, f.next() orelse return error.BadMeta, 10);
        _ = try std.fmt.hexToBytes(sha, f.next() orelse return error.BadMeta);
    }
};

/// Whether `dir` is the layer this job renamed in and has not yet made durable.
fn owns(s: Store, dir: []const u8) bool {
    const l = s.sync_log orelse return false;
    const key = l.pending orelse return false;
    return std.mem.eql(u8, std.fs.path.basename(dir), &hex(key));
}

/// The entry in `dir` read and checked whole: its tree there, its `meta` this format's, its
/// record's files of the lengths and sha256s it says, and the record one its kind may have.
fn readEntry(s: Store, arena: Allocator, io: std.Io, dir: []const u8) !Record {
    const m = try metaOf(arena, io, dir);
    // A pending layer is the publishing job's to read, from the page cache that holds what it
    // renamed in. Another boot's or mount's is refused: its data may never have reached the disk.
    // Another job of this boot gets a miss, not the layer, until it is durable: nothing vouches for
    // the page cache of a job that may fail its sync or be killed (`settlePending`).
    if (m.pending) |e| {
        if (!s.inThisBoot(io, e)) return error.PendingOfAnotherBoot;
        if (!s.owns(dir)) return error.PendingOfAnotherJob;
    }
    if (!isDir(try join(arena, dir, "fs"))) return error.NoTree;
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(max_record_bytes + 1);
    const rec: Record = .{
        .log = try cwd.readFileAlloc(io, try join(arena, dir, "log"), arena, limit),
        .fc = try cwd.readFileAlloc(io, try join(arena, dir, "fc"), arena, limit),
        .run = m.run,
    };
    if (rec.log.len != m.log_len or rec.fc.len != m.fc_len) return error.ShortRecord;
    var sha: Key = undefined;
    Sha256.hash(rec.log, &sha, .{});
    if (!std.mem.eql(u8, &sha, &m.log_sha)) return error.ChangedRecord;
    Sha256.hash(rec.fc, &sha, .{});
    if (!std.mem.eql(u8, &sha, &m.fc_sha)) return error.ChangedRecord;
    if (recordFault(m.kind, rec)) |e| return e;
    return rec;
}

/// The published entry `name` (under `layers/`) checked as a replay checks it (`readEntry`),
/// held shared meanwhile as `open` holds it, and its tree the bytes its meta counted: its bytes,
/// or null when it was evicted before it could be held. An error says what is wrong with it. For
/// the stress test (`store_stress.zig`), which checks every entry while jobs publish, replay and
/// evict around it.
pub fn checkEntry(s: Store, arena: Allocator, io: std.Io, name: []const u8) !?u64 {
    const dir = try std.fmt.allocPrint(arena, "{s}/layers/{s}", .{ s.root, name });
    const lock_path = try join(arena, dir, "lock");
    const f = std.Io.Dir.cwd().openFile(io, lock_path, .{}) catch |e| {
        // Published whole, so with its lock: gone since the listing, or broken.
        if (e == error.FileNotFound and !isDir(dir)) return null;
        return e;
    };
    defer f.close(io);
    if (!flock(f, lock_sh) or !sameFile(f, lock_path)) return null;
    const m = try metaOf(arena, io, dir);
    // A layer whose data is not yet synced counts what the page cache will take (`settle` counts it again).
    if (m.pending != null) return m.bytes;
    _ = try s.readEntry(arena, io, dir);
    const bytes = try treeBytes(arena, io, try join(arena, dir, "fs"));
    if (bytes != m.bytes) {
        std.debug.print("native store: {s}'s tree takes {d} bytes, its meta says {d}\n", .{ name, bytes, m.bytes });
        return error.TreeBytes;
    }
    return m.bytes;
}

/// The first job after a boot checks every layer's tree against the bytes its meta counted, and
/// evicts one that differs: nothing else compares a tree (`open` reads only its record, and
/// walking the tree there would cost every replay), and a crash, the one thing that could leave
/// a whole-looking entry with files short or empty, only shows across a boot. Later jobs read
/// the boot's id and stop. A job waits for the check, so no job holds a layer it could evict, and
/// a false difference is only a miss.
pub fn checkOncePerBoot(s: Store, arena: Allocator, io: std.Io) void {
    const cwd = std.Io.Dir.cwd();
    const mark = join(arena, s.root, "boot") catch return;
    // `readFile`, which reads to the end, and not `readFileAlloc`: a /proc file's size is 0, so
    // that read nothing, every boot matched the empty mark, and no boot after the first was ever
    // checked.
    var boot_buf: [64]u8 = undefined;
    const boot = cwd.readFile(io, "/proc/sys/kernel/random/boot_id", &boot_buf) catch return;
    if (boot.len == 0) return;
    if (checkedIn(arena, io, mark, boot)) return;
    const gc = cwd.createFile(io, join(arena, s.root, "gc.lock") catch return, .{
        .truncate = false,
    }) catch return;
    defer gc.close(io);
    if (!flock(gc, lock_ex)) return;
    if (checkedIn(arena, io, mark, boot)) return;

    const layers = join(arena, s.root, "layers") catch return;
    var dir = cwd.openDir(io, layers, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch |e| {
        // Unmarked, so the next job checks again; a cancel re-armed for what runs next.
        if (e == error.Canceled) io.recancel();
        return;
    }) |e| {
        if (e.name[0] == '.') continue;
        var pass: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer pass.deinit();
        const a = pass.allocator();
        const full = join(a, layers, e.name) catch return;
        // Out of memory ends the check, unmarked: the next job does it. It said nothing of the tree.
        if (s.treeAsCounted(a, io, full) catch return) continue;
        logfmt.warn("store_layer_tree_changed", "layer={f} evicted=true", .{logfmt.q(e.name)});
        _ = s.evict(a, io, e.name);
    }

    const tmp = std.fmt.allocPrint(arena, "{s}.tmp", .{mark}) catch return;
    const f = cwd.createFile(io, tmp, .{}) catch return;
    defer f.close(io);
    f.writeStreamingAll(io, boot) catch return;
    if (linux.errno(linux.fsync(f.handle)) != .SUCCESS) return;
    cwd.rename(tmp, cwd, mark, io) catch |e| {
        // It returns nothing: a cancel is re-armed for what runs next, and not said.
        if (e == error.Canceled) return io.recancel();
        logfmt.warn("store_check_not_marked", "path={f} err={t}", .{ logfmt.q(mark), e });
    };
}

fn checkedIn(arena: Allocator, io: std.Io, mark: []const u8, boot: []const u8) bool {
    const text = std.Io.Dir.cwd().readFileAlloc(io, mark, arena, .limited(64)) catch return false;
    return std.mem.eql(u8, text, boot);
}

fn treeAsCounted(s: Store, arena: Allocator, io: std.Io, dir: []const u8) error{OutOfMemory}!bool {
    const m = metaOf(arena, io, dir) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    // Pending: this boot's is a job's still being synced, its blocks not yet counted; another's is
    // evicted, which is what its mark is for.
    if (m.pending) |e| return s.inThisBoot(io, e);
    const fs = try join(arena, dir, "fs");
    return m.bytes == (treeBytes(arena, io, fs) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false);
}

fn metaOf(arena: Allocator, io: std.Io, dir: []const u8) !Meta {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, try join(arena, dir, "meta"), arena, .limited(1024));
    return Meta.parse(text);
}

/// The cheap half of `readEntry`, for `collect`, which looks at every entry after every job: the
/// meta, the tree, and the record's files' lengths, without reading them.
/// Null for one that does not, which `collect` evicts; out of memory is an error, not a null: it
/// said nothing of the entry, and a whole layer was evicted for it.
fn entryLooksWhole(arena: Allocator, io: std.Io, dir: []const u8) error{OutOfMemory}!?Meta {
    const m = metaOf(arena, io, dir) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (!isDir(try join(arena, dir, "fs"))) return null;
    for ([_]struct { []const u8, u64 }{ .{ "log", m.log_len }, .{ "fc", m.fc_len } }) |part| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, part[0] }, 0);
        var st: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .SIZE = true };
        if (linux.errno(linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, mask, &st)) !=
            .SUCCESS) return null;
        if (st.mode & linux.S.IFMT != linux.S.IFREG or st.size != part[1]) return null;
    }
    if (m.log_len > max_record_bytes or m.fc_len > max_record_bytes) return null;
    if (m.kind == .step and m.fc_len == 0) return null;
    return m;
}

/// Whether `p` is a directory (not a symlink to one). Allocates nothing: its callers take "no" for
/// a stray to delete or an entry to evict, and an allocation that failed said "no".
pub fn isDir(p: []const u8) bool {
    var buf: [linux.PATH_MAX]u8 = undefined;
    const z = cPath(&buf, p) orelse return false;
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
    return linux.errno(rc) == .SUCCESS and st.mode & linux.S.IFMT == linux.S.IFDIR;
}

/// Moves a finished upper (`upper`, in the job's directory) into the store under `key`, with its
/// record (`Record`, which must be one its `kind` may have and within `max_record_bytes`), and
/// holds it for the job. Built under a temporary name, written to disk (`writeBack`,
/// `syncEntries`) before it is visible, held before it is visible (so an eviction cannot take it at once), and published by
/// one rename that never replaces. On failure the upper is back where it was, or, if it cannot be
/// put back, left in the temporary entry and logged, never deleted.
///
/// The caller holds the key's lock (`lockKey`) until this returns: `collect` takes a temporary
/// entry whose key's lock is free for one a dead runner left, and removes it.
/// Refused (`error.KeyNotLocked`) when no one holds it, before
/// anything moves.
pub fn publish(
    s: Store,
    arena: Allocator,
    io: std.Io,
    key: Key,
    kind: Kind,
    upper: []const u8,
    rec: Record,
) !Layer {
    return s.publishTimed(arena, io, key, kind, upper, rec, null);
}

/// `publish`, its phases (the upper's size, its record written, the sync, the rename) sampled
/// into `ph` when given (`phases.zig`). The sync is one sample for the whole and one for each
/// part: the write-back wait, the entries' fsyncs, the meta, and the filesystem's `syncfs` when
/// the entry was past `sync_tree_max` or had a file that could not be opened.
pub fn publishTimed(
    s: Store,
    arena: Allocator,
    io: std.Io,
    key: Key,
    kind: Kind,
    upper: []const u8,
    rec: Record,
    ph: ?*phases.Phases,
) !Layer {
    // A failed sync fails this publish (the entry discarded, the upper back), and marks the job:
    // none of its later publishes is made (`SyncLog`).
    return s.publishStaged(arena, io, key, kind, upper, rec, ph) catch |e| {
        if (e == error.Sync) if (s.sync_log) |l| {
            l.failed = true;
        };
        return e;
    };
}

fn publishStaged(
    s: Store,
    arena: Allocator,
    io: std.Io,
    key: Key,
    kind: Kind,
    upper: []const u8,
    rec: Record,
    ph: ?*phases.Phases,
) !Layer {
    if (recordFault(kind, rec)) |e| return e;
    if (!s.keyLocked(io, key)) return error.KeyNotLocked;
    // After a failed sync nothing more is published by this job (`SyncLog`), before anything moves.
    if (s.sync_log) |l| if (l.failed) return error.Sync;
    // The job's previous layer, which this publish may not leave behind it unsynced: only the last
    // is left to the job's end.
    try s.settlePending(arena, io, ph);
    var t = phases.now();
    const cwd = std.Io.Dir.cwd();
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const tmp = try std.fmt.allocPrint(arena, "{s}/layers/.tmp-{s}-{s}", .{
        s.root,
        &hex(key),
        &std.fmt.bytesToHex(raw, .lower),
    });
    const fs_tmp = try join(arena, tmp, "fs");
    var moved = false;
    var lock: ?std.Io.File = null;
    try cwd.createDirPath(io, tmp);
    errdefer {
        if (lock) |l| l.close(io);
        const back = !moved or if (cwd.rename(fs_tmp, cwd, upper, io)) true else |e| no: {
            logfmt.warn("store_upper_not_restored", "path={f} from={f} err={t}", .{ logfmt.q(upper), logfmt.q(fs_tmp), e });
            break :no false;
        };
        if (back) removeTree(arena, io, tmp);
    }
    var m: Meta = .{
        .kind = kind,
        .run = no_run,
        .bytes = undefined,
        .log_len = rec.log.len,
        .fc_len = rec.fc.len,
        .log_sha = undefined,
        .fc_sha = undefined,
    };
    if (kind == .step) io.random(&m.run);
    Sha256.hash(rec.log, &m.log_sha, .{});
    Sha256.hash(rec.fc, &m.fc_sha, .{});
    try cwd.writeFile(io, .{ .sub_path = try join(arena, tmp, "log"), .data = rec.log });
    try cwd.writeFile(io, .{ .sub_path = try join(arena, tmp, "fc"), .data = rec.fc });
    if (rec.components.len > 0) cwd.writeFile(io, .{
        .sub_path = try join(arena, tmp, "components"),
        .data = rec.components,
    }) catch |e| {
        if (e == error.Canceled) return e;
        logfmt.warn("store_key_components_not_written", "err={t}", .{e});
    };
    lock = try cwd.createFile(io, try join(arena, tmp, "lock"), .{});
    if (!flock(lock.?, lock_sh)) return error.Locked;
    try cwd.rename(upper, cwd, fs_tmp, io);
    moved = true;
    if (ph) |p| t = p.since(arena, .record, t);
    // On disk before it is visible: a crash after the rename must not leave a whole-looking
    // entry whose files are empty or short. A small entry's own files and directories
    // (`writeBack`, `syncEntries`), so it never waits for the rest of the disk's writes; a large
    // one's whole filesystem, as each file's `fsync` costs a flush of the disk's cache.
    //
    // The tree's data goes first and the fsyncs last, with the meta written between them, so
    // that one journal commit takes the entry whole: fsyncs before the meta would make one
    // commit, the meta's fsync a second, and each costs a flush.
    //
    // Unless this layer is left for the job's next publish or its end (`defer_sync`): then the
    // entry is renamed in at once with a meta that says so, and what the sync is for holds by the
    // boot id (`Meta.pending`): after a crash nothing returns it.
    // Needs the job's descriptor, so the settle's `syncfs` reports a write error the page cache
    // lost track of (the superblock's, which outlives an evicted inode).
    const lazy = s.deferEpoch(io);
    const entry = try openRoot(arena, tmp);
    defer _ = linux.close(entry);
    // Directories its user cannot enter (`enter`), made enterable for the walks and put back before
    // the layer is published, or on any error.
    var entered: []const Entered = &.{};
    defer leave(arena, entry, entered);
    var whole_disk = false;
    var syncfs_ns: ?u64 = null;
    const todo = if (lazy != null) &.{} else writeBack(arena, io, entry, s.syncLimit(io)) catch |e| switch (e) {
        error.Unreadable, error.TooLarge => no: {
            whole_disk = true;
            break :no &.{};
        },
        error.Stat, error.OpenDir => no: {
            entered = try enter(arena, io, entry);
            whole_disk = true;
            break :no &.{};
        },
        else => return e,
    };
    const wb_ns = phases.now() -| t;
    t = phases.now();
    if (whole_disk) {
        try s.syncDisk(lock.?);
        syncfs_ns = phases.now() -| t;
    }
    t = phases.now();
    // Measured once written: a file the kernel is still writing back can show fewer blocks
    // than it takes (a block short, the stress test found, under other publishers' syncfs),
    // and the store would count less than it holds.
    // The same walk counts its entries, for the step's next upper (`Layer.entries`): synced or
    // not, as a deferred sync (`lazy`) walks nothing else.
    const size = treeSize(arena, io, fs_tmp) catch |e| switch (e) {
        error.Stat, error.OpenDir => no: {
            if (entered.len == 0) entered = try enter(arena, io, entry);
            break :no try treeSize(arena, io, fs_tmp);
        },
        else => return e,
    };
    if (entered.len > 0) {
        // Their modes back, and on disk with the rest: a crash must not leave the entered ones.
        leave(arena, entry, entered);
        entered = &.{};
        if (lazy == null) try s.syncDisk(lock.?);
    }
    m.bytes = size.bytes;
    m.pending = lazy;
    if (ph) |p| t = p.since(arena, .size, t);
    const meta = try cwd.createFile(io, try join(arena, tmp, "meta"), .{});
    defer meta.close(io);
    try meta.writeStreamingAll(io, try m.write(arena));
    // Its blocks allocated now, or its own fsync would need a commit of its own for them.
    if (lazy == null) _ = syncRange(meta.handle, sync_file_range_write);
    var meta_ns = phases.now() -| t;
    t = phases.now();
    var fsync_ns: u64 = 0;
    if (!whole_disk and lazy == null) {
        const unreadable = if (syncEntries(entry, todo)) |_| false else |e| switch (e) {
            error.Unreadable => true,
            else => return error.Sync,
        };
        fsync_ns = phases.now() -| t;
        if (unreadable) {
            t = phases.now();
            try s.syncDisk(lock.?);
            syncfs_ns = phases.now() -| t;
        }
    }
    t = phases.now();
    const meta_errno = if (lazy == null) linux.errno(linux.fsync(meta.handle)) else .SUCCESS;
    if (meta_errno != .SUCCESS) return syncError("fsync of the meta", meta_errno);
    meta_ns += phases.now() -| t;
    if (ph) |p| {
        p.add(arena, .sync, wb_ns + meta_ns + fsync_ns + (syncfs_ns orelse 0));
        p.add(arena, .sync_wb, wb_ns);
        p.add(arena, .sync_fsync, fsync_ns);
        p.add(arena, .sync_meta, meta_ns);
        if (syncfs_ns) |ns| p.add(arena, .syncfs, ns);
        t = phases.now();
    }
    const dir = try s.layerDir(arena, key);
    // Made before the rename: an error after it would give back an upper that is no longer there,
    // the layer being published, and `errdefer` could not put it back.
    const published: Layer = .{ .fs = try join(arena, dir, "fs"), .lock = lock.?, .entries = size.entries, .run = m.run };
    // One rename that never replaces: a layer published meanwhile stays, and this one is not.
    const rc = linux.renameat2(
        linux.AT.FDCWD,
        try arena.dupeSentinel(u8, tmp, 0),
        linux.AT.FDCWD,
        try arena.dupeSentinel(u8, dir, 0),
        .{ .NOREPLACE = true },
    );
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        // The key has an entry: another job's, which stays.
        .EXIST, .NOTEMPTY => return error.PublishLost,
        else => return error.Publish,
    }
    // Counted once the layer is in `layers/`, not before: a pass whose scan began meanwhile would
    // not see it and would also take what was added so far off (`collectLocked`), leaving it in
    // neither. Counted after, a pass that does see it only counts it twice, until the next.
    _ = added.fetchAdd(accounted(m), .monotonic);
    // The rename is not synced here: an entry whose rename a crash lost is only a miss, made
    // again. The job syncs the layers' directory once, at its end (`syncLayers`), and until then
    // the entry is in its log: one a failed sync leaves in doubt is evicted (`dropUnsynced`).
    s.noteRenamed(arena, key, lazy != null);
    if (ph) |p| _ = p.since(arena, .rename, t);
    return published;
}

/// The job's log told of the layer just renamed in, `pending` if its data is not yet synced.
fn noteRenamed(s: Store, arena: Allocator, key: Key, pending: bool) void {
    const l = s.sync_log orelse return;
    if (pending) l.pending = key;
    l.renamed(arena, key) catch {
        // Not tracked, so it could not be evicted if a sync fails: nothing more is published.
        logfmt.warn("store_publish_stopped", "err=OutOfMemory detail={f}", .{logfmt.q("noting a published layer; the job publishes no more")});
        l.failed = true;
    };
}

/// Where a publish beginning now may leave its layer's data unsynced (`defer_sync`), or null.
fn deferEpoch(s: Store, io: std.Io) ?Epoch {
    if (!s.defer_sync or s.sync_log == null or s.sync_fd == null) return null;
    return s.nowEpoch(io);
}

/// The most entries a layer may have for its own files to be synced one by one, for a sync beginning
/// now (`sync_choice`).
fn syncLimit(s: Store, io: std.Io) u64 {
    return sync_choice.limitFor(s.sync_load orelse sync_choice.read(io));
}

/// The filesystem's writes on disk, for an entry too large for its own fsyncs: through the
/// descriptor the job opened at its start (`sync_fd`), or `lock`, a descriptor on the same disk.
fn syncDisk(s: Store, lock: std.Io.File) !void {
    // The job's descriptor takes the superblock's error state at this call: before it, then.
    if (s.sync_fd != null) if (s.sync_log) |l| {
        l.sampled_ns = phases.now();
    };
    const e = linux.errno(linux.syncfs(s.sync_fd orelse lock.handle));
    if (e != .SUCCESS) return syncError("syncfs", e);
    // Everything renamed before it is on the disk now; this entry's own rename comes after.
    if (s.sync_log) |l| l.since.clearRetainingCapacity();
}

/// A failed sync call, logged with its errno, and the error a publish gives for it. Never
/// retried: a failed `fsync` or `syncfs` reports the error once and may have dropped the data it
/// could not write, so a second call on the same descriptor succeeding proves nothing.
fn syncError(what: []const u8, e: linux.E) error{Sync} {
    logfmt.warn("store_sync_failed", "what={f} err={t} published=false", .{ logfmt.q(what), e });
    return error.Sync;
}

/// The data of the tree `root` written to disk and waited for, and nothing else of its
/// filesystem: what a publish needs without waiting for every other write to the same disk
/// (another job's tool cache volume being filled, its workspace), which `syncfs` waited for.
/// Returns what `syncEntries` must then fsync: every file and directory. Only regular files and
/// directories hold anything to write: a symlink's, a device node's or a fifo's inode is
/// metadata, committed with its directory.
///
/// Writing the data back makes no journal commit, and allocates every block in one transaction,
/// so the fsyncs that follow have only that transaction to commit. It stops being cheap only
/// with the entries' own count: `error.TooLarge` past `max`, as soon as the walk sees it.
/// `error.Unreadable` when a file cannot be opened (a step's `chmod 000` on a rootless runner,
/// whose user is no one's superuser). The caller syncs the whole filesystem instead of either.
fn writeBack(arena: Allocator, io: std.Io, root: linux.fd_t, max: u64) ![]const Synced {
    var todo: std.ArrayList(Synced) = .empty;
    try todo.append(arena, .{ .dir = "", .name = "" });
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(arena, "");
    var started: [write_back_batch]linux.fd_t = undefined;
    var n_started: usize = 0;
    // On an early return: their writeback goes on, and nothing waits for it.
    defer for (started[0..n_started]) |f| {
        _ = linux.close(f);
    };
    var entries: u64 = 0;
    while (stack.pop()) |rel| {
        const fd = if (rel.len == 0) root else try openRel(arena, root, rel);
        defer if (fd != root) {
            _ = linux.close(fd);
        };
        for (try listDir(arena, io, fd)) |n| {
            entries += 1;
            if (entries > max) return error.TooLarge;
            switch (n.kind()) {
                linux.S.IFREG => {
                    try todo.append(arena, .{ .dir = rel, .name = n.name });
                    if (n.st.size == 0) continue;
                    if (n_started == started.len) {
                        const batch = started[0..n_started];
                        n_started = 0;
                        try waitWritten(batch);
                    }
                    const f = try openFileAt(fd, n.name);
                    _ = syncRange(f, sync_file_range_write);
                    started[n_started] = f;
                    n_started += 1;
                },
                linux.S.IFDIR => {
                    const sub = if (rel.len == 0)
                        try arena.dupe(u8, n.name)
                    else
                        try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, n.name });
                    try stack.append(arena, sub);
                    try todo.append(arena, .{ .dir = sub, .name = "" });
                },
                else => {},
            }
        }
    }
    const batch = started[0..n_started];
    n_started = 0;
    try waitWritten(batch);
    return todo.items;
}

/// Each descriptor's writeback finished, then closed. The wait's error must be taken here: it
/// is reported once for the file, so an `fsync` through a descriptor opened after it would not
/// see it. A kernel or filesystem without the call leaves it to the fsyncs.
fn waitWritten(fds: []const linux.fd_t) !void {
    var failed: ?linux.E = null;
    for (fds) |f| {
        switch (linux.errno(syncRange(f, sync_file_range_wait))) {
            .SUCCESS, .NOSYS, .INVAL, .OPNOTSUPP => {},
            else => |e| failed = failed orelse e,
        }
        _ = linux.close(f);
    }
    if (failed) |e| return syncError("write-back of a file", e);
}

fn syncRange(f: linux.fd_t, how: u32) usize {
    return linux.syscall4(.sync_file_range, @abs(f), 0, 0, how);
}

/// `SYNC_FILE_RANGE_WRITE`: writeback started, not waited for.
const sync_file_range_write = 2;
/// `SYNC_FILE_RANGE_WAIT_BEFORE | WRITE | WAIT_AFTER`: all of it written, and waited for.
const sync_file_range_wait = 7;

/// How many files `writeBack` has writing at once, each with a descriptor open until it is done.
const write_back_batch = 256;

/// Every file and directory of `todo` (`writeBack`) fsynced, from `sync_threads` threads at once:
/// one at a time, each `fsync` could be a journal commit and a flush of the disk's cache of its
/// own (a small layer's 15 took 86 ms on a laptop's NVMe, where `syncfs` took 15 ms), while fsyncs
/// that wait together share commits. Every one is still made, each promising its own file
/// whatever the filesystem; on ext4 the first commits the transaction and the rest find nothing
/// to do. `error.Unreadable` as for `writeBack`.
fn syncEntries(root: linux.fd_t, todo: []const Synced) !void {
    var work: SyncWork = .{ .root = root, .todo = todo };
    var threads: [sync_threads]?std.Thread = @splat(null);
    for (threads[0..@min(sync_threads, todo.len)]) |*t|
        t.* = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, SyncWork.run, .{&work}) catch null;
    // This thread too, so the work is done when no thread could be started.
    work.run();
    for (threads) |t| if (t) |th| th.join();
    return work.result();
}

/// How many threads `syncEntries` fsyncs from.
const sync_threads = 16;

/// What `syncEntries` fsyncs: the directory `dir` under its root when `name` is empty, else the file
/// `name` in it.
const Synced = struct { dir: []const u8, name: [:0]const u8 };

/// `syncEntries`' fsyncs, taken in turn by its threads.
const SyncWork = struct {
    root: linux.fd_t,
    todo: []const Synced,
    next: std.atomic.Value(usize) = .init(0),
    unreadable: std.atomic.Value(bool) = .init(false),
    /// The first failed `fsync`'s errno, 0 for none.
    failed: std.atomic.Value(u16) = .init(0),

    /// A failed `fsync` first: `error.Unreadable` sends the caller to `syncfs`, which may not
    /// report a write error an `fsync` has already taken, and the layer would be published.
    fn result(w: *const SyncWork) !void {
        const failed = w.failed.load(.acquire);
        if (failed != 0) return syncError("fsync", std.enums.fromInt(linux.E, failed) orelse .IO);
        if (w.unreadable.load(.acquire)) return error.Unreadable;
    }

    fn run(w: *SyncWork) void {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        while (true) {
            const i = w.next.fetchAdd(1, .monotonic);
            if (i >= w.todo.len) return;
            _ = arena_state.reset(.retain_capacity);
            w.one(arena_state.allocator(), w.todo[i]) catch |e| switch (e) {
                error.Unreadable => w.unreadable.store(true, .release),
                else => {},
            };
        }
    }

    fn one(w: *SyncWork, arena: Allocator, s: Synced) !void {
        const dir = if (s.dir.len == 0) w.root else openRel(arena, w.root, s.dir) catch
            return error.Unreadable;
        defer if (dir != w.root) {
            _ = linux.close(dir);
        };
        if (s.name.len == 0) {
            return w.fsynced(dir);
        }
        const f = try openFileAt(dir, s.name);
        defer _ = linux.close(f);
        return w.fsynced(f);
    }

    /// `fsync` of `fd`, its errno kept for `result` if it is the first to fail.
    fn fsynced(w: *SyncWork, fd: linux.fd_t) !void {
        const e = linux.errno(linux.fsync(fd));
        if (e == .SUCCESS) return;
        _ = w.failed.cmpxchgStrong(0, @backingInt(e), .acq_rel, .acquire);
        return error.Sync;
    }
};

/// The regular file `name` in `dir`, read-only, never through a symlink.
fn openFileAt(dir: linux.fd_t, name: [*:0]const u8) !linux.fd_t {
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true };
    const rc = linux.openat(dir, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Unreadable;
    return std.math.cast(linux.fd_t, rc) orelse error.Unreadable;
}

/// The most `settle_window_ms` is: a window is a pause in the end of every job that finds a batch
/// gathering, and a longer one is lowered to this (`Config.load` says so; the batch does too).
pub const max_settle_window_ms: u32 = 1000;

/// The most entries (files, directories, anything) of an upper whose own files a publish syncs
/// (`writeBack`, `syncEntries`); past it, it syncs the filesystem (`syncfs`), as fsyncs that share commits still
/// cost the disk's cache a flush each now and then.
///
/// The default: `sync_choice` moves it with the disk's load, a few dozen when it is quiet and a few thousand when it is busy, and
/// this is what it is where the kernel gives no load. A checkout of this repository is about 370 entries, and took `syncfs`, so it waited for
/// whatever else the disk was writing: twice as long beside a writer, on a laptop's NVMe. Around
/// 800 `syncfs` is twice as fast on a tree already written, and slower only on one just written
/// beside a writer.
pub const sync_tree_max = sync_choice.mid_limit;

/// The layers' directory synced, so the renames that published this job's layers outlive a
/// crash: once a job, at its end, rather than once a publish. A failure is logged: it loses only
/// entries, which are then misses.
/// `sync_fd` for a job beginning now, and when it took the superblock's error state in `log`
/// (`SyncLog.sampled_ns`); null when the store cannot be opened. The settle descriptor is opened
/// first, if this process has none on the store's filesystem (`end_batch`); with no window
/// (`settle_window_ms` 0) no job's end uses it, and none is opened.
pub fn syncCursor(arena: Allocator, io: std.Io, root: []const u8, log: ?*SyncLog, settle_window_ms: u32) ?linux.fd_t {
    if (settle_window_ms > 0) end_batch.ensure(arena, io, root, null);
    const t = phases.now();
    const fd = openRoot(arena, root) catch return null;
    if (log) |l| l.sampled_ns = t;
    // A filesystem mounted again since: a settle descriptor on this one, for the jobs after.
    if (settle_window_ms > 0) end_batch.ensure(arena, io, root, mountOf(fd));
    return fd;
}

/// A copy of this store for `collector`'s thread, all of it in `arena` so that the job's own can go:
/// the root, and the job's log as it stands (the layers renamed since the last good sync, which the
/// thread's `syncLayers` makes durable or `dropUnsynced` evicts). Null when `arena` has no room, and
/// for a job whose sync already failed: that one drops its layers before it returns, as it did.
pub fn detach(s: Store, arena: Allocator) ?Store {
    var c = s;
    c.root = arena.dupe(u8, s.root) catch return null;
    c.sync_fd = null;
    c.sync_log = null;
    if (s.sync_log) |l| {
        if (l.failed) return null;
        const copy = arena.create(SyncLog) catch return null;
        copy.* = .{};
        for (l.since.items) |name| copy.since.append(arena, arena.dupe(u8, name) catch return null) catch return null;
        c.sync_log = copy;
    }
    return c;
}

/// The layers' directory of `s` synced once for the jobs whose logs are `logs`: one descriptor, one
/// `fsync`, since an error is reported once per descriptor and a second job's fresh one would not
/// see what the first's found. A failure marks every log (`dropUnsynced` then evicts what each
/// renamed), a success clears them.
pub fn syncLayersBatch(s: Store, arena: Allocator, logs: []const *SyncLog) void {
    const p = join(arena, s.root, "layers") catch return markAll(logs);
    const opened: ?linux.fd_t = if (builtin.is_test and test_dir_fd != null) null else openRoot(arena, p) catch |e| {
        logfmt.warn("store_layers_sync_failed", "path={f} what=open err={t}", .{ logfmt.q(p), e });
        return markAll(logs);
    };
    defer if (opened) |f| {
        _ = linux.close(f);
    };
    const fd = opened orelse test_dir_fd.?;
    const e = linux.errno(linux.fsync(fd));
    if (e == .SUCCESS) {
        for (logs) |l| l.since.clearRetainingCapacity();
        return;
    }
    logfmt.warn("store_layers_sync_failed", "path={f} what=syncfs err={t}", .{ logfmt.q(p), e });
    markAll(logs);
}

fn markAll(logs: []const *SyncLog) void {
    for (logs) |l| l.failed = true;
}

pub fn syncLayers(s: Store, arena: Allocator) void {
    const p = join(arena, s.root, "layers") catch return;
    const fd = openRoot(arena, p) catch |e| {
        logfmt.warn("store_layers_sync_failed", "path={f} what=open err={t}", .{ logfmt.q(p), e });
        if (s.sync_log) |l| l.failed = true;
        return;
    };
    defer _ = linux.close(fd);
    s.syncLayersDir(fd, p);
}

/// `syncLayers` on the open directory `fd`, which `p` names. Once: a failure is logged and the job
/// is marked failed, so `dropUnsynced` evicts what the rename was to make durable.
fn syncLayersDir(s: Store, fd: linux.fd_t, p: []const u8) void {
    const e = linux.errno(linux.fsync(fd));
    if (e == .SUCCESS) {
        if (s.sync_log) |l| l.since.clearRetainingCapacity();
        return;
    }
    logfmt.warn("store_layers_sync_failed", "path={f} what=syncfs err={t}", .{ logfmt.q(p), e });
    if (s.sync_log) |l| l.failed = true;
}

/// What a job's syncs have found. A `syncfs` error is told once per descriptor and per filesystem
/// (Linux 5.8, errseq), and a failed `fsync` may have dropped the dirty data it could not write,
/// so after one failure nothing renamed since the last good sync (`syncDisk`, `syncLayers`) can be
/// vouched for, and nothing that follows can be either. The job's publishes are then refused, and
/// its layers renamed since are evicted at its end (`dropUnsynced`). One job's, so no lock: a job
/// publishes its steps one at a time.
pub const SyncLog = struct {
    /// A sync of this job failed.
    failed: bool = false,
    /// The names (`hex` of the key) of the layers this job renamed into `layers/` since the last
    /// successful `syncfs` or `syncLayers`.
    since: std.ArrayList([]const u8) = .empty,
    /// The layer renamed in with its data not yet synced (`Store.defer_sync`), at most one: the next
    /// publish and the job's end settle it first (`Store.settlePending`).
    pending: ?Key = null,
    /// A deferred layer's settle failed (`settlePending`), and whether the job was told (`Backend`).
    settle_failed: bool = false,
    settle_told: bool = false,
    /// When `sync_fd` last took the superblock's error state (opened, or a `syncfs` through it
    /// called), on `phases.now`'s clock: a `syncfs` on it would report any write error since. 0 for
    /// unknown, and the job's end then settles on its own (`settleEnd`).
    sampled_ns: u64 = 0,
    /// The job's end has begun with a layer pending, and its settle is not yet in a batch: counted
    /// in `end_batch.ending`, which a batch's first job waits for (`announceSettle`).
    announced: bool = false,

    fn renamed(l: *SyncLog, arena: Allocator, key: Key) !void {
        try l.since.append(arena, try arena.dupe(u8, &hex(key)));
    }
};

/// The job's layer renamed in with its data not yet on disk (`defer_sync`) made durable now: the
/// filesystem synced through the job's descriptor (`sync_fd`: the superblock's write error outlives
/// an inode the kernel evicted, a fresh descriptor's would not see it), and then its meta written
/// again without the pending mark (`meta.new` fsynced and renamed over `meta`, the entry's
/// directory fsynced). The mark comes last, so a crash leaves the layer pending (refused after the
/// boot, `readEntry`) or durable with its data on disk, never durable without it. The caller still
/// holds the layer, so an eviction cannot take it meanwhile. Called by the job's next publish, and by
/// its end, after its result was reported. Once: the layer is no longer pending, whatever the
/// outcome. A failure (`error.Sync`), or a job already failed, marks the job as any sync's does, and
/// poisons the layer at once (`poison`): a job that holds it keeps its mount, but no lookup returns
/// it, and its pages, clean after a failed write-back, may be dropped and read back from the disk.
pub noinline fn settlePending(s: Store, arena: Allocator, io: std.Io, ph: ?*phases.Phases) !void {
    const l = s.sync_log orelse return;
    const key = l.pending orelse return;
    l.pending = null;
    if (l.failed) {
        l.settle_failed = true;
        s.poison(arena, io, key);
        return error.Sync;
    }
    const t = phases.now();
    s.settle(arena, io, key, false) catch |e| {
        // A cancel failed nothing: the layer is still pending on disk, and the job's end (whose
        // cancels are blocked, `settleEnd`) settles it as any other.
        if (e == error.Canceled) {
            l.pending = key;
            return error.Canceled;
        }
        return s.settleFailed(arena, io, key, e);
    };
    if (ph) |p| _ = p.since(arena, .settle, t);
}

/// A settle that failed with `e`: the job marked, the layer poisoned (`settlePending`).
fn settleFailed(s: Store, arena: Allocator, io: std.Io, key: Key, e: anyerror) error{Sync} {
    const l = s.sync_log.?;
    l.failed = true;
    l.settle_failed = true;
    s.poison(arena, io, key);
    if (e != error.Sync) logfmt.warn("store_layer_not_durable", "layer={s} err={t} refused=true", .{ &hex(key), e });
    return error.Sync;
}

/// The job's end has begun with a layer to settle (`settleEnd`): a batch that starts meanwhile
/// waits for it, within `settle_window_ms`. Once a job, before anything slow of its teardown.
pub fn announceSettle(s: Store, io: std.Io) void {
    const l = s.sync_log orelse return;
    if (s.settle_window_ms == 0 or l.pending == null or l.failed or l.announced) return;
    end_batch.mu.lockUncancelable(io);
    defer end_batch.mu.unlock(io);
    end_batch.ending += 1;
    l.announced = true;
}

/// The job is no longer counted as coming (`announceSettle`), whatever became of its settle: its
/// end runs this in a `defer` after announcing, so a job that never reaches `settleEnd` does not
/// leave a batch waiting for it. A no-op for a job that joined or settled (`settleEnd` has left).
pub fn withdrawSettle(s: Store, io: std.Io) void {
    const l = s.sync_log orelse return;
    end_batch.leave(io, l);
}

/// `settlePending` for the job's end, its `syncfs` shared with the other jobs of this process whose
/// ends settle at the same time: those that come while a batch's first job waits for them (within
/// `settle_window_ms`, and only while a job has `announceSettle`d and not come), and those that
/// come while its `syncfs` runs, which wait for it and share the next. One `syncfs` through the
/// settle descriptor (`end_batch`) serves them all; each job then commits its own meta, as
/// `settlePending` does after its sync.
///
/// A job's descriptor is what makes its sync see a write error the page cache lost track of
/// (`settle`), and the settle descriptor stands in for each job's as long as it took the
/// superblock's error state no later than the job's did (`SyncLog.sampled_ns`): any error since the
/// job's is then one it reports, at this `syncfs` or at an earlier one, whose time it keeps
/// (`end_batch.failed_ns`). A failure marks every job of the batch, and each poisons its layer as
/// `settlePending` does, as does an earlier failure the job's descriptor would have reported. A
/// job whose descriptor is older than the settle descriptor, on another mount, or unknown, or a
/// full batch, settles on its own.
pub noinline fn settleEnd(s: Store, arena: Allocator, io: std.Io, ph: ?*phases.Phases) !void {
    const l = s.sync_log orelse return;
    defer end_batch.leave(io, l);
    const key = l.pending orelse return;
    const t = phases.now();
    const mnt = if (s.sync_fd) |fd| mountOf(fd) else null;
    const ok = if (s.settle_window_ms == 0 or l.failed or l.sampled_ns == 0 or mnt == null)
        null
    else
        end_batch.join(io, l, mnt.?, @min(s.settle_window_ms, max_settle_window_ms));
    const covered = ok orelse return s.settlePending(arena, io, ph);
    l.pending = null;
    if (!covered) return s.settleFailed(arena, io, key, error.Sync);
    // As after the job's own `syncfs` (`syncDisk`): everything renamed before it is on disk.
    l.since.clearRetainingCapacity();
    s.settle(arena, io, key, true) catch |e| return s.settleFailed(arena, io, key, e);
    if (ph) |p| _ = p.since(arena, .settle, t);
}

/// The unique id of the mount `fd` is on (Linux 6.8), or null.
fn mountOf(fd: linux.fd_t) ?u64 {
    var st: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .MNT_ID_UNIQUE = true }, &st);
    if (linux.errno(rc) != .SUCCESS or !st.mask.MNT_ID_UNIQUE) return null;
    return st.mnt_id;
}

/// The jobs' end settles of this process that share one `syncfs` (`settleEnd`), and the settle
/// descriptor it goes through: opened before any job's own (`syncCursor`), on the store's
/// filesystem, kept for the process. Under `mu`, but `syncs` and the test hooks.
const end_batch = struct {
    var mu: std.Io.Mutex = .init;
    var done: std.Io.Condition = .init;
    var fd: ?linux.fd_t = null;
    /// The unique id of `fd`'s mount, and when its open had returned.
    var mnt: u64 = 0;
    var opened_ns: u64 = 0;
    /// When the latest `syncfs` through `fd` that failed had returned, 0 for none: a job whose
    /// descriptor took the error state before it is one that error may concern.
    var failed_ns: u64 = 0;
    /// The jobs waiting for the next `syncfs`; whether a job leads one (gathering or syncing).
    var waiting: [max]*Ticket = undefined;
    var n_waiting: usize = 0;
    var leading = false;
    /// Jobs whose end has begun with a layer to settle and that have not joined (`announceSettle`).
    pub var ending: u32 = 0;
    /// Tests: the `syncfs` calls of batches, and an error to give in place of the next ones'.
    pub var syncs: std.atomic.Value(u32) = .init(0);
    var test_errno: ?linux.E = null;

    /// The most jobs one batch serves; one more settles on its own.
    const max = 64;

    const Ticket = struct {
        sampled_ns: u64,
        done: bool = false,
        ok: bool = false,
    };

    /// The settle descriptor opened on `root`'s filesystem if there is none, or, with `mnt` (a
    /// job's descriptor's mount), if it is on another mount and no batch uses it.
    fn ensure(arena: Allocator, io: std.Io, root: []const u8, job_mnt: ?u64) void {
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        if (fd != null) {
            const other = job_mnt orelse return;
            if (other == mnt or leading or n_waiting > 0) return;
            _ = linux.close(fd.?);
            fd = null;
        }
        const f = openRoot(arena, root) catch return;
        fd = f;
        mnt = mountOf(f) orelse 0;
        opened_ns = phases.now();
        failed_ns = 0;
    }

    /// `l` no longer counted as coming (`announceSettle`).
    fn leave(io: std.Io, l: *SyncLog) void {
        if (!l.announced) return;
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        leaveLocked(l);
    }

    fn leaveLocked(l: *SyncLog) void {
        if (!l.announced) return;
        l.announced = false;
        ending -= 1;
    }

    /// Waits for a `syncfs` through the settle descriptor that began after this call: whether it
    /// covered `l`'s job with no error the job's descriptor would have reported. Null when it
    /// cannot stand in for the job's (`settleEnd`): the job then settles on its own.
    fn join(io: std.Io, l: *SyncLog, job_mnt: u64, window_ms: u32) ?bool {
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        leaveLocked(l);
        if (fd == null or mnt != job_mnt or opened_ns > l.sampled_ns or n_waiting == max) return null;
        var ticket: Ticket = .{ .sampled_ns = l.sampled_ns };
        waiting[n_waiting] = &ticket;
        n_waiting += 1;
        while (!ticket.done) {
            if (leading) {
                done.waitUncancelable(io, &mu);
                continue;
            }
            lead(io, window_ms);
        }
        return ticket.ok;
    }

    /// Under `mu`, which it lets go while it waits and syncs: the jobs that come within the window
    /// joined while any announced one has not, then one `syncfs` for those waiting, and each told.
    fn lead(io: std.Io, window_ms: u32) void {
        leading = true;
        const start = phases.now();
        while (ending > 0 and phases.now() -| start < @as(u64, window_ms) * std.time.ns_per_ms) {
            mu.unlock(io);
            // Canceled (the teardown blocks it, so never here): the batch syncs now.
            const slept = if (io.sleep(.fromMilliseconds(1), .awake)) true else |_| false;
            mu.lockUncancelable(io);
            if (!slept) break;
        }
        var batch: [max]*Ticket = undefined;
        const n = n_waiting;
        @memcpy(batch[0..n], waiting[0..n]);
        n_waiting = 0;
        const f = fd.?;
        mu.unlock(io);
        const t = phases.now();
        const e = if (builtin.is_test and test_errno != null) test_errno.? else linux.errno(linux.syncfs(f));
        const after = phases.now();
        _ = syncs.fetchAdd(1, .monotonic);
        if (e != .SUCCESS) {
            logfmt.warn("store_batch_sync_failed", "jobs={d} err={t} refused=true", .{ n, e });
        } else std.log.info("native: one syncfs made {d} jobs' last layers durable: {d} ms", .{ n, (after -| t) / std.time.ns_per_ms });
        mu.lockUncancelable(io);
        if (e != .SUCCESS) failed_ns = after;
        for (batch[0..n]) |b| {
            b.ok = e == .SUCCESS and failed_ns < b.sampled_ns;
            b.done = true;
        }
        leading = false;
        done.broadcast(io);
    }
};

/// The layer `key` made unreadable to every lookup now, whoever holds it: its meta renamed to
/// `meta.bad`, so `open` finds a broken entry and evicts it when no job holds it, and `collect`
/// does too. If it cannot be renamed, the meta is removed; if not even that, it is logged.
fn poison(s: Store, arena: Allocator, io: std.Io, key: Key) void {
    // Short, and never left half done for a cancel: a layer whose sync failed is refused on disk
    // before anything else may look it up.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const cwd = std.Io.Dir.cwd();
    const dir = s.layerDir(arena, key) catch return;
    const meta = join(arena, dir, "meta") catch return;
    const bad = join(arena, dir, "meta.bad") catch return;
    cwd.rename(meta, cwd, bad, io) catch |e| {
        if (e == error.FileNotFound) return;
        cwd.deleteFile(io, meta) catch |e2| logfmt.warn("store_layer_not_poisoned", "layer={s} rename_err={t} delete_err={t} refused=true", .{ &hex(key), e, e2 });
    };
}

/// `synced`: the filesystem's `syncfs` already done for it, with no error that could concern this
/// job (`settleEnd`); only the meta is left.
fn settle(s: Store, arena: Allocator, io: std.Io, key: Key, synced: bool) !void {
    const cwd = std.Io.Dir.cwd();
    const dir = try s.layerDir(arena, key);
    const entry = try openRoot(arena, dir);
    defer _ = linux.close(entry);
    var m = try metaOf(arena, io, dir);
    if (m.pending == null) return;
    // Every dirty page of the filesystem, this layer's among them, through the job's descriptor.
    // The per-file way of a publish (`sync_choice`) would use fresh descriptors, which a lost write
    // error can miss (`defer_sync`).
    if (!synced) {
        const lock = try cwd.openFile(io, try join(arena, dir, "lock"), .{});
        defer lock.close(io);
        try s.syncDisk(lock);
    }
    // Measured once written, as a publish does: at the rename the blocks of what was only in the
    // page cache were not counted.
    // One this user cannot walk (`enter`) keeps the publish's count: its modes are not changed
    // while the job may have it mounted.
    m.bytes = treeBytes(arena, io, try join(arena, dir, "fs")) catch |e| switch (e) {
        error.Stat, error.OpenDir => m.bytes,
        else => return e,
    };
    m.pending = null;
    const new = try join(arena, dir, "meta.new");
    errdefer cwd.deleteFile(io, new) catch |e| logfmt.warn("store_file_not_removed", "path={f} err={t}", .{ logfmt.q(new), e });
    const f = try cwd.createFile(io, new, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, try m.write(arena));
    const e = linux.errno(linux.fsync(f.handle));
    if (e != .SUCCESS) return syncError("fsync of the meta", e);
    try cwd.rename(new, cwd, try join(arena, dir, "meta"), io);
    const d = linux.errno(linux.fsync(entry));
    if (d != .SUCCESS) return syncError("fsync of a layer's directory", d);
}

/// A log for a job beginning now; null when `arena` has no room, and the job is then not tracked.
pub fn newSyncLog(arena: Allocator) ?*SyncLog {
    const l = arena.create(SyncLog) catch return null;
    l.* = .{};
    return l;
}

/// After a failed sync, the layers this job renamed since the last good one evicted, so none of
/// them is a hit that a lost write could have emptied. Each one's own sync succeeded before its
/// rename, but the success of a `syncfs` or `fsync` that follows an error already taken is no
/// proof, so the store does not vouch for them. Called once the job holds none of its layers; one
/// another job holds stays, and is counted in the log. Nothing is done without a failure.
pub fn dropUnsynced(s: Store, arena: Allocator, io: std.Io) void {
    const l = s.sync_log orelse return;
    if (!l.failed or l.since.items.len == 0) return;
    var held: usize = 0;
    for (l.since.items) |name| if (!s.evict(arena, io, name)) {
        held += 1;
    };
    logfmt.warn("store_layers_evicted_after_failed_sync", "evicted={d} held={d}", .{ l.since.items.len - held, held });
    l.since.clearRetainingCapacity();
}

fn join(arena: Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
}

/// Keeps the store under `max_bytes`: the layers no job holds go, least recently used first.
/// Also removes what dead runners left (a layer half built, one half evicted) and the lock files
/// of keys no step is running, and keeps what is beside the layers within its own limits
/// (`evict.run`). One runner at a time collects; another finding it busy goes on.
pub fn collect(s: Store, arena: Allocator, io: std.Io) void {
    s.collectTimed(arena, io, null);
}

/// `collect`, its scan, its evictions and the rest sampled into `ph` when given (`phases.zig`).
pub fn collectTimed(s: Store, arena: Allocator, io: std.Io, ph: ?*phases.Phases) void {
    const t = phases.now();
    const cwd = std.Io.Dir.cwd();
    const gc = cwd.createFile(io, join(arena, s.root, "gc.lock") catch return, .{
        .truncate = false,
    }) catch return;
    defer gc.close(io);
    if (!flock(gc, lock_ex | lock_nb)) return;
    // The deletes of what this pass evicts start when it is done (`reaper.hold`).
    if (s.defer_delete) {
        reaper.hold(io);
        defer reaper.release(io);
        s.collectLocked(arena, io, ph, t);
    } else s.collectLocked(arena, io, ph, t);
}

/// What the layers added up to when the last `collect` had evicted what it would (`maxInt` before
/// any ran in this process), and the bytes published since one began: together what the store
/// holds, as far as a job's end knows without a scan (`lagFits`). The runner's own: another
/// process's layers show at its next collect.
var known_total: std.atomic.Value(u64) = .init(std.math.maxInt(u64));
var added: std.atomic.Value(u64) = .init(0);

/// How far past its cap the store may be before a job's end collects itself rather than leave it to
/// `collector`: a sixteenth, and at least 64 MiB, so a store that sits at its cap, as a busy one
/// does, is not collected inline for each job's layers.
fn lagMargin(max_bytes: u64) u64 {
    return @max(max_bytes / 16, 64 * 1024 * 1024);
}

/// What the store holds as far as a job's end knows (`lagFits`). Tests.
pub fn knownBytes() u64 {
    return known_total.load(.monotonic) +| added.load(.monotonic);
}

/// Tests: the store's total known, at zero, as a pass would leave an empty store. Until a pass has
/// run in the process it is unknown (the maximum), and what is added to it saturates.
pub fn testKnownEmpty() void {
    known_total.store(0, .monotonic);
    added.store(0, .monotonic);
}

/// Tests: `collectLocked` holds after its scan while `test_pause_after_scan` is set, and says it is
/// there in `test_scanned`, so a test can publish or open a layer in the middle of a pass.
pub var test_pause_after_scan: std.atomic.Value(bool) = .init(false);
pub var test_scanned: std.atomic.Value(bool) = .init(false);
/// Tests: the descriptor of the layers' directory that a batch's sync uses instead of opening it.
pub var test_dir_fd: ?linux.fd_t = null;

fn lagFitsOf(known: u64, extra: u64, max_bytes: u64) bool {
    return known +| extra <= max_bytes +| lagMargin(max_bytes);
}

/// Whether a collect may wait for `collector` (a job's end returns first): the store is not known
/// to be past its cap by more than `lagMargin`, the disk is not short, and a collect has run since
/// this process began. Collects lagging behind a burst of jobs show here as `added` growing until
/// it fails, and then the job's end collects, as it did.
pub fn lagFits(s: Store, arena: Allocator, io: std.Io) bool {
    if (!lagFitsOf(known_total.load(.monotonic), added.load(.monotonic), s.max_bytes)) return false;
    return (Eviction.shortOf(arena, io, s) orelse 0) == 0;
}

fn collectLocked(s: Store, arena: Allocator, io: std.Io, ph: ?*phases.Phases, start: u64) void {
    var t = start;
    const added_before = added.load(.monotonic);
    const cwd = std.Io.Dir.cwd();
    const layers = join(arena, s.root, "layers") catch return;
    var dir = cwd.openDir(io, layers, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const Entry = struct { name: []const u8, bytes: u64, used_ns: i128 };
    var entries: std.ArrayList(Entry) = .empty;
    var total: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const full = join(arena, layers, e.name) catch return;
        if (std.mem.startsWith(u8, e.name, ".dead-")) {
            // What a crash or a full queue left (`reaper`): the sweep of an evicted layer's tree.
            s.discard(arena, io, full);
            continue;
        }
        if (std.mem.startsWith(u8, e.name, ".tmp-")) {
            // Its publisher holds the key's lock while it builds; a free lock means it died.
            const key_hex = e.name[".tmp-".len..][0..@min(64, e.name.len - ".tmp-".len)];
            const lock_path = std.fmt.allocPrint(arena, "{s}/keys/{s}.lock", .{
                s.root,
                key_hex,
            }) catch return;
            const kl = cwd.createFile(io, lock_path, .{ .truncate = false }) catch continue;
            defer kl.close(io);
            if (flock(kl, lock_ex | lock_nb)) removeTree(arena, io, full);
            continue;
        }
        // An entry that cannot be replayed would only take room (`open` evicts it too).
        const meta = (entryLooksWhole(arena, io, full) catch return) orelse {
            _ = s.evict(arena, io, e.name);
            continue;
        };
        // Pending, with no job holding it (its lock is free): its job was killed, and nothing will make
        // it durable or refuse it. One a live job holds stays.
        if (meta.pending != null and s.evict(arena, io, e.name)) continue;
        const bytes = accounted(meta);
        var st: linux.Statx = undefined;
        const lock_z = arena.dupeSentinel(u8, join(arena, full, "lock") catch return, 0) catch
            return;
        const rc = linux.statx(linux.AT.FDCWD, lock_z, 0, .{ .MTIME = true }, &st);
        const used_ns: i128 = if (linux.errno(rc) == .SUCCESS)
            @as(i128, st.mtime.sec) * std.time.ns_per_s + st.mtime.nsec
        else
            0;
        total += bytes;
        entries.append(arena, .{
            .name = arena.dupe(u8, e.name) catch return,
            .bytes = bytes,
            .used_ns = used_ns,
        }) catch return;
    }
    if (ph) |p| t = p.since(arena, .collect_scan, t);
    if (builtin.is_test) {
        test_scanned.store(true, .release);
        while (test_pause_after_scan.load(.acquire)) io.sleep(.fromMilliseconds(1), .awake) catch break;
    }
    // The disk's floor counts here first: a layer is the cheapest thing the store has to make
    // again. So under it layers go as the rest does (`evict.floor`), the least recently used
    // first however recent, sparing only what a job holds, before anything else does.
    var floor_pass = Eviction.FloorPass.begin(arena, io, s);
    const keep = @min(s.max_bytes, total -| (if (floor_pass) |p| p.short else 0));
    const budget: Eviction.Budget = .initAt(io, s.limits.budget_ms, s.limits.budget_clock_ms);
    if (total > keep) {
        std.mem.sort(Entry, entries.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.used_ns < b.used_ns;
            }
        }.lt);
        var went = false;
        for (entries.items) |e| {
            if (total <= keep) break;
            // Under the cap only the disk asks, and a pass has its time for that: the next goes on.
            if (total <= s.max_bytes and went and budget.late()) continue;
            if (s.evict(arena, io, e.name)) {
                total -|= e.bytes;
                went = true;
                if (floor_pass) |*p| p.layerGone(e.bytes);
            } else if (floor_pass) |*p| p.layerHeld(e.bytes);
        }
    }
    if (ph) |p| t = p.since(arena, .collect_evict, t);
    // What this pass saw, less what it evicted: layers published after its scan are in `added`.
    known_total.store(total, .monotonic);
    _ = added.fetchSub(added_before, .monotonic);
    s.dropKeyLocks(arena, io);
    key_diff.sweep(arena, io, s.root);
    Eviction.runFloor(s, io, floor_pass);
    if (ph) |p| _ = p.since(arena, .collect_rest, t);
}

/// What an entry counts for against the cap: its tree, and its record, as a step that printed much
/// and changed little is no cheaper to keep. And `entry_overhead`: its `meta`, its directories and
/// their inodes, or keys of steps that change nothing would grow for ever under a cap that sees 0.
fn accounted(m: Meta) u64 {
    return m.bytes + m.log_len + m.fc_len + entry_overhead;
}

const entry_overhead = 16 * 1024;

/// Removes one layer no job holds: renamed away under its lock taken exclusively (no job can
/// take it after that: the path names nothing), then deleted. False when a job holds it.
fn evict(s: Store, arena: Allocator, io: std.Io, name: []const u8) bool {
    const full = std.fmt.allocPrint(arena, "{s}/layers/{s}", .{ s.root, name }) catch return false;
    // An entry without its lock file (a broken one) no job can hold.
    const lock: ?std.Io.File = std.Io.Dir.cwd().openFile(io, join(arena, full, "lock") catch return false, .{}) catch |e|
        if (e == error.FileNotFound) null else return false;
    defer if (lock) |l| l.close(io);
    return s.evictOpened(arena, io, name, lock);
}

/// `evict` once the entry's lock file is open (`lock`, null when it has none). The lock counts only
/// on the file the path names now, as in `open` and `lockKey`: an entry evicted by another runner
/// since the file was opened leaves it unlinked and free, and the rename by name would then take
/// the entry published there since, which a job holds.
fn evictOpened(s: Store, arena: Allocator, io: std.Io, name: []const u8, lock: ?std.Io.File) bool {
    const cwd = std.Io.Dir.cwd();
    const full = std.fmt.allocPrint(arena, "{s}/layers/{s}", .{ s.root, name }) catch return false;
    if (lock) |l| {
        if (!flock(l, lock_ex | lock_nb)) return false;
        if (!sameFile(l, join(arena, full, "lock") catch return false)) return false;
    }
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const dead = std.fmt.allocPrint(arena, "{s}/layers/.dead-{s}", .{
        s.root,
        &std.fmt.bytesToHex(raw, .lower),
    }) catch return false;
    cwd.rename(full, cwd, dead, io) catch return false;
    s.discard(arena, io, dead);
    return true;
}

/// Deletes the dead tree `path`: by the reaper's thread when the store defers, unless its queue
/// is full, and else here.
fn discard(s: Store, arena: Allocator, io: std.Io, path: []const u8) void {
    if (s.defer_delete and reaper.enqueue(io, path)) return;
    removeTree(arena, io, path);
}

/// The lock files of keys no step is running now, removed so `keys/` does not grow with every
/// key ever run. A runner that opened one just before is not misled (`lockKey`).
fn dropKeyLocks(s: Store, arena: Allocator, io: std.Io) void {
    const cwd = std.Io.Dir.cwd();
    const keys = join(arena, s.root, "keys") catch return;
    var dir = cwd.openDir(io, keys, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const full = join(arena, keys, e.name) catch return;
        const f = cwd.openFile(io, full, .{}) catch continue;
        defer f.close(io);
        if (!flock(f, lock_ex | lock_nb)) continue;
        cwd.deleteFile(io, full) catch {};
    }
}

/// The regular file `path`, read-only, or null: never through a symlink, and with no wait on a
/// FIFO, as a job may have left anything where one is looked for (`evict.zig`).
pub fn openPlain(arena: Allocator, path: []const u8) ?std.Io.File {
    const z = arena.dupeSentinel(u8, path, 0) catch return null;
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    const rc = linux.open(z, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    if (isRegular(fd)) return .{ .handle = fd, .flags = .{ .nonblocking = true } };
    _ = linux.close(fd);
    return null;
}

/// `openPlain`, of the name in `dir`.
pub fn openPlainAt(dir: linux.fd_t, name: [*:0]const u8) ?std.Io.File {
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    const rc = linux.openat(dir, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    if (isRegular(fd)) return .{ .handle = fd, .flags = .{ .nonblocking = true } };
    _ = linux.close(fd);
    return null;
}

fn isRegular(fd: linux.fd_t) bool {
    var st: linux.Statx = undefined;
    return linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) == .SUCCESS and
        st.mode & linux.S.IFMT == linux.S.IFREG;
}

/// The lock file `path`, made if it is not there, never through a symlink and with no wait on a
/// FIFO: a lock beside a volume may be in a directory a job could write (`evict.innerLock`). A
/// symlink or a FIFO there is no lock anyone holds, and is removed. A directory is an error,
/// `error.Locked`: it could hold anything, and is the outer volume's to lose. The lock counts only
/// once `sameFile` says so, as an eviction removes these.
pub fn lockBeside(arena: Allocator, io: std.Io, path: []const u8) !std.Io.File {
    const cwd = std.Io.Dir.cwd();
    const z = try arena.dupeSentinel(u8, path, 0);
    // Read-write, so a volume's open can hold a byte-range lock on it (`volumes.stampLock`); a
    // file the runner may only read (another user's) is a lock all the same, and the open that
    // finds it so shares nothing.
    var flags: linux.O = .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    };
    for (0..8) |_| {
        var rc = linux.open(z, flags, 0o644);
        switch (linux.errno(rc)) {
            .ACCES, .PERM, .ROFS => {
                flags.ACCMODE = .RDONLY;
                rc = linux.open(z, flags, 0o644);
            },
            else => {},
        }
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const fd = std.math.cast(linux.fd_t, rc) orelse return error.Locked;
                if (isRegular(fd)) return .{ .handle = fd, .flags = .{ .nonblocking = true } };
                _ = linux.close(fd);
            },
            .LOOP => {},
            .NOENT => return error.FileNotFound,
            else => return error.Locked,
        }
        cwd.deleteFile(io, path) catch {};
    }
    return error.Locked;
}

/// `p` as a C string in `buf`, or null when it is too long for the kernel: it names nothing.
/// The paths of the checks that answer yes or no go here and not to an arena, whose failure was
/// read as a no (see `sameFile`, `isDir`).
pub fn cPath(buf: *[linux.PATH_MAX]u8, p: []const u8) ?[:0]const u8 {
    if (p.len >= buf.len) return null;
    @memcpy(buf[0..p.len], p);
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

/// Whether `f` is the file `path` names now. The path is copied to the stack, not an arena: this
/// is asked in loops that go round again on "no" (`lockKey`, `oci.Store.lockDir`), and a "no" made
/// by an allocation that failed went round for ever, spinning. A path too long for the kernel
/// names nothing.
pub fn sameFile(f: std.Io.File, p: []const u8) bool {
    var held: linux.Statx = undefined;
    var named: linux.Statx = undefined;
    var buf: [linux.PATH_MAX]u8 = undefined;
    const z = cPath(&buf, p) orelse return false;
    const mask: linux.STATX = .{ .INO = true };
    if (linux.errno(linux.statx(f.handle, "", linux.AT.EMPTY_PATH, mask, &held)) != .SUCCESS)
        return false;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, mask, &named)) != .SUCCESS) return false;
    return held.ino == named.ino and held.dev_major == named.dev_major and
        held.dev_minor == named.dev_minor;
}

/// Removes a tree, giving its directories their owner's permissions back first if a plain
/// delete fails (a step's `chmod 000`, overlay's work directory). What still fails is logged.
pub fn removeTree(arena: Allocator, io: std.Io, p: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, p) catch |first| {
        // It returns nothing: a cancel is re-armed for what runs next, and the tree is left to
        // the sweep, as any a job left.
        if (first == error.Canceled) return io.recancel();
        chmodDirs(arena, io, p);
        cwd.deleteTree(io, p) catch |e| {
            if (e == error.Canceled) return io.recancel();
            logfmt.warn("store_file_not_removed", "path={f} err={t}", .{ logfmt.q(p), e });
        };
    };
}

/// Every directory under `p` given its owner's permissions, top down, with no limit on depth: a
/// directory is opened only once the ones above it are searchable again.
fn chmodDirs(arena: Allocator, io: std.Io, p: []const u8) void {
    const z = arena.dupeSentinel(u8, p, 0) catch return;
    _ = linux.chmod(z, 0o700);
    const root = openRoot(arena, p) catch return;
    defer _ = linux.close(root);
    var stack: std.ArrayList([]const u8) = .empty;
    stack.append(arena, "") catch return;
    while (stack.pop()) |rel| {
        const fd = if (rel.len == 0) root else openRel(arena, root, rel) catch continue;
        defer if (fd != root) {
            _ = linux.close(fd);
        };
        const nodes = listDir(arena, io, fd) catch continue;
        for (nodes) |n| {
            if (n.kind() != linux.S.IFDIR) continue;
            _ = linux.fchmodat(fd, n.name, 0o700);
            const sub = if (rel.len == 0)
                arena.dupe(u8, n.name) catch return
            else
                std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, n.name }) catch return;
            stack.append(arena, sub) catch return;
        }
    }
}

/// The directory `rel` under `root`, through no symlink and never above `root`: in one `openat2`
/// (`RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH`), or a component at a time, each `O_NOFOLLOW`, when
/// the kernel has no `openat2` (before 5.6) or the path is past its limit (a step can nest
/// directories deeper than PATH_MAX).
pub fn openRel(arena: Allocator, root: linux.fd_t, rel: []const u8) !linux.fd_t {
    if (rel.len < linux.PATH_MAX) {
        const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
        const how: OpenHow = .{
            .flags = @as(u32, @bitCast(flags)),
            .resolve = resolve_no_symlinks | resolve_beneath,
        };
        const rc = linux.syscall4(
            .openat2,
            @as(usize, @bitCast(@as(isize, root))),
            @intFromPtr((try arena.dupeSentinel(u8, rel, 0)).ptr),
            @intFromPtr(&how),
            @sizeOf(OpenHow),
        );
        switch (linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .NOSYS, .NAMETOOLONG => {},
            else => return error.OpenDir,
        }
    }
    var fd = root;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        const next = openDirAt(fd, try arena.dupeSentinel(u8, part, 0)) catch |e| {
            if (fd != root) _ = linux.close(fd);
            return e;
        };
        if (fd != root) _ = linux.close(fd);
        fd = next;
    }
    return fd;
}

const max_depth = 256;

/// `struct open_how`, for `openat2(2)`.
const OpenHow = extern struct {
    flags: u64,
    mode: u64 = 0,
    resolve: u64,
};
const resolve_no_symlinks = 0x04;
const resolve_beneath = 0x08;

// --- walking trees: sizes, digests, the rootfs's fingerprint ---

/// One entry of a directory, as `walk` sees it: never through a symlink.
const Node = struct {
    name: [:0]const u8,
    st: linux.Statx,

    fn kind(n: Node) u32 {
        return n.st.mode & linux.S.IFMT;
    }
};

const stat_mask: linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .UID = true,
    .GID = true,
    .SIZE = true,
    .MTIME = true,
    .CTIME = true,
    .INO = true,
    .BLOCKS = true,
    .NLINK = true,
};

/// The entries of the directory `fd`, sorted by name (as bytes), stat'ed without following
/// symlinks.
fn listDir(arena: Allocator, io: std.Io, fd: linux.fd_t) ![]Node {
    const dir: std.Io.Dir = .{ .handle = fd };
    var out: std.ArrayList(Node) = .empty;
    var it = dir.iterateAssumeFirstIteration();
    while (try it.next(io)) |e| {
        const name = try arena.dupeSentinel(u8, e.name, 0);
        var st: linux.Statx = undefined;
        const rc = linux.statx(fd, name, linux.AT.SYMLINK_NOFOLLOW, stat_mask, &st);
        if (linux.errno(rc) != .SUCCESS) return error.Stat;
        try out.append(arena, .{ .name = name, .st = st });
    }
    std.mem.sort(Node, out.items, {}, struct {
        fn lt(_: void, a: Node, b: Node) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return out.items;
}

/// A directory `enter` made searchable, and the mode it had. Only a tree no one else can see
/// (`publishStaged`'s, before its rename): a published layer is a lower other jobs mount, and a
/// crash in the middle leaves a staging tree, which the store's sweep of `.tmp-*` removes.
const Entered = struct { rel: []const u8, mode: u32 };

/// Gives every directory under `root` that its owner could not search (a `COPY --chmod=640` of a
/// directory, a step's `chmod 000`) u+rx, so a walk can read it, and returns what it changed in the
/// order it did (parents first). `leave` puts the modes back. A directory the caller does not own
/// is left as it is, and the walk fails there as it did.
fn enter(arena: Allocator, io: std.Io, root: linux.fd_t) ![]const Entered {
    var done: std.ArrayList(Entered) = .empty;
    errdefer leave(arena, root, done.items);
    var rst: linux.Statx = undefined;
    if (linux.errno(linux.statx(root, "", linux.AT.EMPTY_PATH, stat_mask, &rst)) != .SUCCESS) return error.Stat;
    if (rst.mode & 0o500 != 0o500 and linux.errno(linux.fchmod(root, (rst.mode & 0o7777) | 0o500)) == .SUCCESS)
        try done.append(arena, .{ .rel = "", .mode = rst.mode & 0o7777 });
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(arena, "");
    while (stack.pop()) |rel| {
        // The root again from its start: a listing is read once from a descriptor.
        const fd = try openRel(arena, root, if (rel.len == 0) "." else rel);
        defer _ = linux.close(fd);
        for (try listDir(arena, io, fd)) |n| {
            if (n.kind() != linux.S.IFDIR) continue;
            const sub = if (rel.len == 0) try arena.dupe(u8, n.name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, n.name });
            const mode = n.st.mode & 0o7777;
            // From the parent: a 0000 directory cannot be opened to be changed through its own descriptor.
            if (mode & 0o500 != 0o500 and chmodDirAt(arena, fd, n.name, mode | 0o500))
                try done.append(arena, .{ .rel = sub, .mode = mode });
            try stack.append(arena, sub);
        }
    }
    return done.items;
}

/// The modes `enter` changed, put back exactly, children before parents; each one that cannot be
/// is logged.
fn leave(arena: Allocator, root: linux.fd_t, done: []const Entered) void {
    var i = done.len;
    while (i > 0) {
        i -= 1;
        const fd = if (done[i].rel.len == 0) root else openRel(arena, root, done[i].rel) catch |e| {
            logfmt.warn("store_mode_not_restored", "path={f} mode={o} what=open err={t}", .{ logfmt.q(done[i].rel), done[i].mode, e });
            continue;
        };
        const rc = linux.fchmod(fd, done[i].mode);
        if (linux.errno(rc) != .SUCCESS) logfmt.warn("store_mode_not_restored", "path={f} mode={o} what=fchmod err={t}", .{
            logfmt.q(done[i].rel), done[i].mode, linux.errno(rc),
        });
        if (fd != root) _ = linux.close(fd);
    }
}

/// `name` of the directory `parent` given `mode`, only if it is a directory (never a link put there
/// since it was listed): through an `O_PATH` descriptor, which a directory nobody may open allows,
/// and its `/proc/self/fd` name.
fn chmodDirAt(arena: Allocator, parent: linux.fd_t, name: [*:0]const u8, mode: u32) bool {
    const flags: linux.O = .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const rc = linux.openat(parent, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    const fd: linux.fd_t = std.math.cast(linux.fd_t, rc) orelse return false;
    defer _ = linux.close(fd);
    const p = std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}", .{fd}, 0) catch return false;
    return linux.errno(linux.chmod(p, mode)) == .SUCCESS;
}

pub fn openDirAt(fd: linux.fd_t, name: [*:0]const u8) !linux.fd_t {
    const flags: linux.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    const rc = linux.openat(fd, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenDir;
    return @intCast(rc);
}

pub fn openRoot(arena: Allocator, p: []const u8) !linux.fd_t {
    return openDirAt(linux.AT.FDCWD, try arena.dupeSentinel(u8, p, 0));
}

/// The bytes a tree takes on disk, each inode counted once, with no limit on depth. An error when
/// any directory of it cannot be read: a count that left part out would let the store pass its
/// cap, so such a layer is not published.
pub fn treeBytes(arena: Allocator, io: std.Io, p: []const u8) !u64 {
    return (try treeSize(arena, io, p)).bytes;
}

/// Whether `ctx.holds(text)` is true of any file of the tree. A tree of more than `max` bytes of
/// files, or one that cannot all be read, is an error.
pub fn anyFile(arena: Allocator, io: std.Io, p: []const u8, max: u64, ctx: anytype) !bool {
    const root = try openRoot(arena, p);
    defer _ = linux.close(root);
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(arena, "");
    var left = max;
    while (stack.pop()) |rel| {
        const fd = if (rel.len == 0) root else try openRel(arena, root, rel);
        defer if (fd != root) {
            _ = linux.close(fd);
        };
        for (try listDir(arena, io, fd)) |n| switch (n.kind()) {
            linux.S.IFDIR => try stack.append(arena, if (rel.len == 0)
                try arena.dupe(u8, n.name)
            else
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, n.name })),
            linux.S.IFREG => {
                if (n.st.size > left) return error.TooLarge;
                left -= n.st.size;
                const f = openPlainAt(fd, n.name) orelse return error.Open;
                defer f.close(io);
                const text = try arena.alloc(u8, std.math.cast(usize, n.st.size) orelse return error.TooLarge);
                defer arena.free(text);
                var got: usize = 0;
                while (got < text.len) {
                    const r = linux.read(f.handle, text[got..].ptr, text.len - got);
                    if (linux.errno(r) != .SUCCESS or r == 0) return error.Read;
                    got += r;
                }
                if (ctx.holds(text)) return true;
            },
            else => {},
        };
    }
    return false;
}

const TreeSize = struct {
    /// Each inode counted once.
    bytes: u64 = 0,
    /// Each name: a hard link's every name, as a walk of the tree meets them.
    entries: u64 = 0,
};

/// `treeBytes`, and the tree's entries with them, in the one walk.
fn treeSize(arena: Allocator, io: std.Io, p: []const u8) !TreeSize {
    const root = try openRoot(arena, p);
    defer _ = linux.close(root);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(arena, "");
    var size: TreeSize = .{};
    while (stack.pop()) |rel| {
        const fd = if (rel.len == 0) root else try openRel(arena, root, rel);
        defer if (fd != root) {
            _ = linux.close(fd);
        };
        for (try listDir(arena, io, fd)) |n| {
            size.entries += 1;
            if (n.st.nlink > 1 and n.kind() != linux.S.IFDIR) {
                if ((try seen.getOrPut(arena, n.st.ino)).found_existing) continue;
            }
            size.bytes += n.st.blocks * 512;
            if (n.kind() != linux.S.IFDIR) continue;
            try stack.append(arena, if (rel.len == 0)
                try arena.dupe(u8, n.name)
            else
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, n.name }));
        }
    }
    return size;
}

/// How a job's namespace sees host ids: `base` onwards, `count` of them, as 0 onwards; any other
/// is the kernel's overflow id. A digest hashes ids so, never the host's.
pub const Ids = struct {
    base: u32 = 0,
    count: u32 = std.math.maxInt(u32),

    pub const host: Ids = .{};
    const overflow: u32 = 65534;

    /// `id` (a host id) as the namespace sees it; the overflow id when it is outside the range.
    pub fn inside(m: Ids, id: u32) u32 {
        if (id < m.base or id - m.base >= m.count) return overflow;
        return id - m.base;
    }
};

// --- canonical ids: a layer any slot can use ---

/// Gives every entry of the tree `p` (its root too) the ids the job's namespace saw it with
/// (`Ids.inside`): on a root runner, a layer a step left in its slot's host ids (`ids.base`
/// onwards) gets the canonical ids, 0 to 65535, which any slot's job sees as its own through an
/// idmapped mount (`sandbox.idmapLowers`); any other host id becomes the overflow id. So a layer
/// is the same whichever slot made it, and its digest with `ids` before is its digest with the
/// canonical ids after. Set-id bits, which `chown` clears, are put back; so are file capabilities
/// (also cleared), with their root's id shifted (one outside the range drops them); ACL entries'
/// ids are shifted. Through no symlink, with no limit on depth, each inode once. An error when
/// any entry cannot be read or changed: the layer must then not be published.
///
/// The invariant it relies on: nothing writes the tree while it runs. It is a step's upper after
/// the step ended (its PID namespace, and so every process of it, is gone) or the job's own
/// layers before a flatten, in the job's directory under the 0700 store. It is still careful, as
/// host root changing owners in a tree a job wrote must be: directories are opened beneath the
/// root through no symlink (`openRel`), and each entry is changed through an `O_PATH` descriptor
/// of its own, after checking it is the inode the walk saw, never by name.
pub fn unshift(arena: Allocator, io: std.Io, p: []const u8, ids: Ids) !void {
    const root = try openRoot(arena, p);
    defer _ = linux.close(root);
    return unshiftFrom(arena, io, root, ids);
}

/// `unshift` of the tree whose root is open as `root`.
pub fn unshiftFrom(arena: Allocator, io: std.Io, root: linux.fd_t, ids: Ids) !void {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(root, "", linux.AT.EMPTY_PATH, stat_mask, &st)) != .SUCCESS)
        return error.Stat;
    try unshiftAt(arena, root, st, ids);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(arena, "");
    while (stack.pop()) |rel| {
        const fd = if (rel.len == 0) root else try openRel(arena, root, rel);
        defer if (fd != root) {
            _ = linux.close(fd);
        };
        for (try listDir(arena, io, fd)) |n| {
            // A hard link's second name: its inode has its canonical ids already, which a second
            // shift would take for a host id outside the range.
            if (n.st.nlink > 1 and n.kind() != linux.S.IFDIR) {
                if ((try seen.getOrPut(arena, n.st.ino)).found_existing) continue;
            }
            try unshiftEntry(arena, fd, n.name, n.st, ids);
            if (n.kind() != linux.S.IFDIR) continue;
            try stack.append(arena, if (rel.len == 0)
                try arena.dupe(u8, n.name)
            else
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, n.name }));
        }
    }
}

const cap_xattr = "security.capability";
const acl_xattrs = [_][:0]const u8{ "system.posix_acl_access", "system.posix_acl_default" };

/// One entry, `name` in `dir`, shifted (`unshift`) through a descriptor of its own: opened
/// `O_PATH | O_NOFOLLOW` (a symlink is itself), and refused unless it is the inode `st` describes.
fn unshiftEntry(arena: Allocator, dir: linux.fd_t, name: [:0]const u8, st: linux.Statx, ids: Ids) !void {
    const flags: linux.O = .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true };
    const rc = linux.openat(dir, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Open;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var now: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, stat_mask, &now)) != .SUCCESS)
        return error.Stat;
    if (now.ino != st.ino or now.dev_major != st.dev_major or now.dev_minor != st.dev_minor or
        now.mode & linux.S.IFMT != st.mode & linux.S.IFMT) return error.Changed;
    try unshiftAt(arena, fd, now, ids);
}

/// The entry `fd` is (an `O_PATH` descriptor, or the tree's root), shifted: owner, set-id bits,
/// ACLs and capabilities, each through the descriptor.
fn unshiftAt(arena: Allocator, fd: linux.fd_t, st: linux.Statx, ids: Ids) !void {
    const kind = st.mode & linux.S.IFMT;
    if (kind == linux.S.IFLNK) {
        if (linux.errno(linux.fchownat(fd, "", ids.inside(st.uid), ids.inside(st.gid), linux.AT.EMPTY_PATH)) != .SUCCESS)
            return error.Chown;
        return;
    }
    // The magic link reaches the descriptor's inode, not a name: followed, it is that entry.
    const p = try std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}", .{fd}, 0);
    // Which of the three xattrs the entry has, in one call: each read through the magic link
    // makes the kernel resolve `/proc/self/fd/N` (3 µs, where `fgetxattr` on a descriptor takes
    // 0.4), and nearly every entry of a tree has none of them. `getxattrat` (Linux 6.13) would
    // read through the descriptor, but refuses an `O_PATH` one (`EBADF`).
    const has = try ownXattrs(p);
    // Read before the chown, which drops a file's capabilities.
    const cap = if (kind == linux.S.IFREG and has.cap) try ownXattr(arena, p, cap_xattr) else null;
    if (linux.errno(linux.fchownat(fd, "", ids.inside(st.uid), ids.inside(st.gid), linux.AT.EMPTY_PATH)) != .SUCCESS)
        return error.Chown;
    if (st.mode & (linux.S.ISUID | linux.S.ISGID) != 0) try chmodFd(fd, p, st.mode & 0o7777);
    for (acl_xattrs, has.acl) |acl, listed| {
        if (!listed) continue;
        const v = try ownXattr(arena, p, acl) orelse continue;
        const shifted = try arena.dupe(u8, v);
        unshiftAcl(shifted, ids);
        if (linux.errno(linux.setxattr(p, acl, shifted.ptr, shifted.len, 0)) != .SUCCESS)
            return error.SetXattr;
    }
    if (cap) |v| if (try unshiftCap(arena, v, ids)) |shifted| {
        if (linux.errno(linux.setxattr(p, cap_xattr, shifted.ptr, shifted.len, 0)) != .SUCCESS)
            return error.SetXattr;
    };
}

/// `mode` set on the entry `fd` is, never a symlink: `fchmodat2` (Linux 6.6) on the descriptor,
/// else `chmod` through its magic link `p`.
fn chmodFd(fd: linux.fd_t, p: [:0]const u8, mode: u32) !void {
    switch (linux.errno(linux.fchmodat2(fd, "", mode, linux.AT.EMPTY_PATH | linux.AT.SYMLINK_NOFOLLOW))) {
        .SUCCESS => return,
        .NOSYS, .INVAL, .OPNOTSUPP, .BADF => {},
        else => return error.Chmod,
    }
    if (linux.errno(linux.chmod(p, mode)) != .SUCCESS) return error.Chmod;
}

/// Which of the xattrs `unshiftAt` shifts an entry has (`cap`: `cap_xattr`; `acl`: as `acl_xattrs`).
const Listed = struct { cap: bool, acl: [2]bool };

/// The xattrs the entry `p` (a descriptor's magic link) has that `unshiftAt` looks for. All of
/// them when the list cannot be had (a filesystem that does not list them, or a list too long
/// for the buffer), so that each is then asked for, and an entry with none costs one call.
fn ownXattrs(p: [:0]const u8) !Listed {
    var buf: [64 * 1024]u8 = undefined;
    const got = linux.listxattr(p, &buf, buf.len);
    switch (linux.errno(got)) {
        .SUCCESS => {},
        .OPNOTSUPP => return .{ .cap = false, .acl = .{ false, false } },
        .RANGE => return .{ .cap = true, .acl = .{ true, true } },
        else => return error.GetXattr,
    }
    var listed: Listed = .{ .cap = false, .acl = .{ false, false } };
    var names = std.mem.splitScalar(u8, buf[0..got], 0);
    while (names.next()) |name| {
        if (std.mem.eql(u8, name, cap_xattr)) listed.cap = true;
        for (acl_xattrs, &listed.acl) |acl, *l| if (std.mem.eql(u8, name, acl)) {
            l.* = true;
        };
    }
    return listed;
}

/// An xattr's value, or null when the entry has none or its filesystem does not keep that kind.
/// `p` is a descriptor's magic link, followed to its inode.
fn ownXattr(arena: Allocator, p: [:0]const u8, name: [:0]const u8) !?[]const u8 {
    var buf: [64 * 1024]u8 = undefined;
    const got = linux.getxattr(p, name, &buf, buf.len);
    return switch (linux.errno(got)) {
        .SUCCESS => try arena.dupe(u8, buf[0..got]),
        .NODATA, .OPNOTSUPP => null,
        else => error.GetXattr,
    };
}

/// A POSIX ACL's xattr (a 4-byte header, then 8-byte entries of a u16 tag, a u16 permission and a
/// u32 id, little-endian) with its named users' and groups' ids shifted in place.
fn unshiftAcl(v: []u8, ids: Ids) void {
    const acl_user = 0x02;
    const acl_group = 0x08;
    var i: usize = 4;
    while (i + 8 <= v.len) : (i += 8) {
        const tag = std.mem.readInt(u16, v[i..][0..2], .little);
        if (tag != acl_user and tag != acl_group) continue;
        const id = std.mem.readInt(u32, v[i + 4 ..][0..4], .little);
        std.mem.writeInt(u32, v[i + 4 ..][0..4], ids.inside(id), .little);
    }
}

/// A file's capabilities (`vfs_ns_cap_data`) to set again after the chown: a v2 as it was; a v3,
/// whose root id is the host id of the namespace root they are for, as a v2 when that is the
/// job's root, or with its id shifted when it is another of the job's ids. Null, dropping them,
/// when that root is outside the job's range or the value is not one the kernel writes.
fn unshiftCap(arena: Allocator, v: []const u8, ids: Ids) !?[]const u8 {
    const revision_mask: u32 = 0xff000000;
    const revision_2: u32 = 0x02000000;
    const revision_3: u32 = 0x03000000;
    const v2_len = 20;
    if (v.len < 4) return null;
    const magic = std.mem.readInt(u32, v[0..4], .little);
    if (magic & revision_mask == revision_2 and v.len == v2_len) return v;
    if (magic & revision_mask != revision_3 or v.len != v2_len + 4) return null;
    const rootid = std.mem.readInt(u32, v[v2_len..][0..4], .little);
    if (rootid < ids.base or rootid - ids.base >= ids.count) return null;
    const inside = rootid - ids.base;
    if (inside != 0) {
        const out = try arena.dupe(u8, v);
        std.mem.writeInt(u32, out[v2_len..][0..4], inside, .little);
        return out;
    }
    const out = try arena.dupe(u8, v[0..v2_len]);
    std.mem.writeInt(u32, out[0..4], (magic & ~revision_mask) | revision_2, .little);
    return out;
}

/// What a digest covers of a regular file: its content (a layer's digest), or only its size and
/// mtime (the rootfs's fingerprint, where reading every byte of an image would cost seconds).
pub const Depth = enum { content, metadata };

/// A tree's digest: sha256 over a walk in byte order of names of each entry's path, type, mode,
/// owner as the job's namespace sees it (`ids`, so a layer made in one slot's range of ids
/// digests as one made in another's), the xattrs that say what it is (sorted; overlay's
/// bookkeeping, `origin`, `impure` and the like, left out), and its content: a file's bytes (or
/// its size and mtime, `Depth.metadata`), a symlink's target, a device's numbers (an overlay
/// whiteout among them). The same tree gives the same digest wherever and whenever it was made:
/// mtimes (but for `metadata`), inode numbers and link counts are not in it.
pub fn treeDigest(arena: Allocator, io: std.Io, p: []const u8, depth: Depth, ids: Ids) !Key {
    return treeDigestTo(arena, io, p, depth, ids, null);
}

/// `treeDigest`, with its preimage written to `bytes` when given: the layer vectors
/// (`key_vectors.zig`) check it against the fixed vectors in `testdata/step_keys.tsv`.
pub fn treeDigestTo(
    arena: Allocator,
    io: std.Io,
    p: []const u8,
    depth: Depth,
    ids: Ids,
    bytes: ?*std.Io.Writer,
) !Key {
    const fd = try openRoot(arena, p);
    defer _ = linux.close(fd);
    // Never `enter`s: a layer it is asked of may be published, used as a lower by other jobs, and
    // a chmod of it would be seen by them. A directory its user cannot search fails the walk.
    var h: KeyHasher = .{ .h = .init(.{}), .bytes = bytes };
    h.field("tree");
    try digestIn(arena, io, &h, fd, "", depth, ids, 0);
    return h.final();
}

fn digestIn(
    arena: Allocator,
    io: std.Io,
    h: *KeyHasher,
    fd: linux.fd_t,
    rel: []const u8,
    depth: Depth,
    ids: Ids,
    level: u32,
) !void {
    if (level > max_depth) return error.TooDeep;
    for (try listDir(arena, io, fd)) |n| {
        const sub_rel = try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, n.name });
        h.field(sub_rel);
        h.int(n.st.mode);
        h.int(ids.inside(n.st.uid));
        h.int(ids.inside(n.st.gid));
        try digestXattrs(arena, h, fd, n);
        // The rootfs's fingerprint: any write, chmod or touch since moves an entry's ctime,
        // which no tool can set back (a tar restoring mtimes does not restore it).
        if (depth == .metadata) {
            h.int(n.st.ino);
            // Seconds are signed (before 1970 is negative): hashed as their two's complement.
            h.int(@bitCast(n.st.ctime.sec));
            h.int(n.st.ctime.nsec);
        }
        switch (n.kind()) {
            linux.S.IFREG => switch (depth) {
                .metadata => {
                    h.int(n.st.size);
                    h.int(@bitCast(n.st.mtime.sec));
                    h.int(n.st.mtime.nsec);
                },
                .content => {
                    const flags: linux.O = .{
                        .ACCMODE = .RDONLY,
                        .NOFOLLOW = true,
                        .CLOEXEC = true,
                    };
                    const f = linux.openat(fd, n.name, flags, 0);
                    if (linux.errno(f) != .SUCCESS) return error.Open;
                    defer _ = linux.close(@intCast(f));
                    var fh: Sha256 = .init(.{});
                    var buf: [64 * 1024]u8 = undefined;
                    while (true) {
                        const got = linux.read(@intCast(f), &buf, buf.len);
                        if (linux.errno(got) != .SUCCESS) return error.Read;
                        if (got == 0) break;
                        fh.update(buf[0..got]);
                    }
                    h.field(&fh.finalResult());
                },
            },
            linux.S.IFLNK => {
                var buf: [linux.PATH_MAX]u8 = undefined;
                const got = linux.readlinkat(fd, n.name, &buf, buf.len);
                if (linux.errno(got) != .SUCCESS) return error.ReadLink;
                h.field(buf[0..got]);
            },
            linux.S.IFCHR, linux.S.IFBLK => {
                h.int(n.st.rdev_major);
                h.int(n.st.rdev_minor);
            },
            linux.S.IFDIR => {
                const sub = try openDirAt(fd, n.name);
                defer _ = linux.close(sub);
                try digestIn(arena, io, h, sub, sub_rel, depth, ids, level + 1);
                h.field("..");
            },
            else => {},
        }
    }
}

/// Whether an xattr says what an entry is (a digest covers it), rather than being overlay's
/// bookkeeping about where it came from.
fn digestedXattr(name: []const u8) bool {
    for ([_][]const u8{ "trusted.overlay.", "user.overlay." }) |prefix| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        const rest = name[prefix.len..];
        return std.mem.eql(u8, rest, "opaque") or std.mem.eql(u8, rest, "redirect") or
            std.mem.eql(u8, rest, "metacopy") or std.mem.eql(u8, rest, "whiteout");
    }
    return true;
}

/// Counted first, so the last xattr and the content after it cannot be told apart otherwise
/// (a symlink's target is a field like an xattr's name).
fn digestXattrs(arena: Allocator, h: *KeyHasher, dir: linux.fd_t, n: Node) !void {
    const p = try procPath(arena, dir, n.name);
    const names = try xattrNames(arena, p);
    var count: u64 = 0;
    for (names) |name| count += @intFromBool(digestedXattr(name));
    h.int(count);
    for (names) |name| {
        if (!digestedXattr(name)) continue;
        h.field(name);
        h.field(try xattrValue(arena, p, name) orelse "");
    }
}

/// A path to `name` in the directory `dir` for the `l*xattr` calls, which take no directory.
fn procPath(arena: Allocator, dir: linux.fd_t, name: []const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}/{s}", .{ dir, name }, 0);
}

/// The xattrs' names of `p` (not through a final symlink), sorted.
fn xattrNames(arena: Allocator, p: [:0]const u8) ![]const []const u8 {
    var buf: [64 * 1024]u8 = undefined;
    const got = linux.llistxattr(p, &buf, buf.len);
    switch (linux.errno(got)) {
        .SUCCESS => {},
        .OPNOTSUPP, .NODATA => return &.{},
        else => return error.ListXattr,
    }
    var out: std.ArrayList([]const u8) = .empty;
    var names = std.mem.splitScalar(u8, buf[0..got], 0);
    while (names.next()) |name| if (name.len > 0) try out.append(arena, try arena.dupe(u8, name));
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return out.items;
}

fn xattrValue(arena: Allocator, p: [:0]const u8, name: []const u8) !?[]const u8 {
    var buf: [64 * 1024]u8 = undefined;
    const got = linux.lgetxattr(p, try arena.dupeSentinel(u8, name, 0), &buf, buf.len);
    switch (linux.errno(got)) {
        .SUCCESS => return try arena.dupe(u8, buf[0..got]),
        .NODATA => return null,
        else => return error.GetXattr,
    }
}

/// A layer's digest (`treeDigest` of its tree), computed when first asked for and then kept
/// beside it: what output keys key on (`Backend.layerDigest`).
pub fn layerDigest(s: Store, arena: Allocator, io: std.Io, key: Key, ids: Ids) !Key {
    const dir = try s.layerDir(arena, key);
    const cwd = std.Io.Dir.cwd();
    const kept = try join(arena, dir, "digest");
    if (cwd.readFileAlloc(io, kept, arena, .limited(128))) |text| {
        var d: Key = undefined;
        const digest = std.mem.trim(u8, text, " \n");
        // Whole: `hexToBytes` takes an empty file too, and fills in nothing.
        if (digest.len == d.len * 2) {
            if (std.fmt.hexToBytes(&d, digest)) |_| return d else |_| {}
        }
    } else |_| {}
    const d = try treeDigest(arena, io, try join(arena, dir, "fs"), .content, ids);
    // Written aside and renamed, so a reader never sees half of it.
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const tmp = try std.fmt.allocPrint(arena, "{s}.{s}", .{
        kept,
        &std.fmt.bytesToHex(raw, .lower),
    });
    {
        const f = try cwd.createFile(io, tmp, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, &hex(d));
        // On disk before its name is. Kept only to save a walk: without it, it is walked again.
        if (linux.errno(linux.fsync(f.handle)) != .SUCCESS) {
            cwd.deleteFile(io, tmp) catch {};
            return d;
        }
    }
    cwd.rename(tmp, cwd, kept, io) catch cwd.deleteFile(io, tmp) catch {};
    return d;
}

/// The rootfs's fingerprint, for the base's parent (`Backend.below`): a rootfs made again gives
/// the jobs new keys. It is `treeDigest` of the metadata (ctimes and inodes among it), which a walk
/// of a whole image costs, so it is kept per process and checked again for every job against
/// what changes when the rootfs is replaced or touched: the root's inode and ctime, and the
/// provisioning stamp's (`rootfs_stamp`, which the recipe touches after changing the rootfs in
/// place). A change the stamp does not show, under a running runner, is found at its restart.
///
/// A rootfs in the store (`store`, its root; "" for none) is not walked: no one writes it, what it
/// holds is in its key, and only making it again gives it a new root. Its files' ctimes say nothing:
/// they share inodes with its image and siblings (`oci.Store.flatten`), so each file an eviction
/// removes from any of those would move this digest, a little at each pass.
pub fn rootfsFingerprint(arena: Allocator, io: std.Io, rootfs: []const u8, store: []const u8) !Key {
    if (storeTree(rootfs, store)) {
        var h: KeyHasher = .plain("a rootfs in the store");
        h.field(rootfs);
        h.field(&try rootIdentity(arena, rootfs));
        return h.final();
    }
    const seen = try rootfsSeen(arena, rootfs);
    fp_mu.lockUncancelable(io);
    defer fp_mu.unlock(io);
    if (fp_len > 0 and std.mem.eql(u8, fp_path[0..fp_len], rootfs) and
        std.mem.eql(u8, &fp_seen, &seen)) return fp_key;
    var h: KeyHasher = .plain("rootfs");
    h.field(&try treeDigest(arena, io, rootfs, .metadata, .host));
    h.field(&seen);
    const k = h.final();
    if (rootfs.len <= fp_path.len) {
        @memcpy(fp_path[0..rootfs.len], rootfs);
        fp_len = rootfs.len;
        fp_key = k;
        fp_seen = seen;
    }
    return k;
}

/// The file, in the rootfs, that says it was provisioned again: touched after changing it in place.
pub const rootfs_stamp = ".zig-runner-provisioned";

/// Whether `rootfs` is a tree the store made: `<store>/rootfs/<key>/rootfs` or
/// `<store>/oci/images/<key>/rootfs`, and not whatever an operator keeps under it
/// (`RUNNER_NATIVE_ROOTFS`), which changes in place and says so with its stamp.
fn storeTree(rootfs: []const u8, store: []const u8) bool {
    if (store.len == 0 or rootfs.len <= store.len + 1 or rootfs[store.len] != '/' or
        !std.mem.startsWith(u8, rootfs, store)) return false;
    const rel = rootfs[store.len + 1 ..];
    const end = "/rootfs";
    if (!std.mem.endsWith(u8, rel, end)) return false;
    for ([_][]const u8{ "rootfs/", "oci/images/" }) |area| {
        if (!std.mem.startsWith(u8, rel, area) or rel.len <= area.len + end.len) continue;
        return std.mem.indexOfScalar(u8, rel[area.len .. rel.len - end.len], '/') == null;
    }
    return false;
}

/// A rootfs's root directory: which inode, since when.
fn rootIdentity(arena: Allocator, rootfs: []const u8) !Key {
    const p = try arena.dupeSentinel(u8, rootfs, 0);
    var st: linux.Statx = undefined;
    const mask: linux.STATX = .{ .INO = true, .CTIME = true };
    if (linux.errno(linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, mask, &st)) != .SUCCESS)
        return error.RootfsUnreadable;
    var h: KeyHasher = .plain("rootfs root");
    h.int(st.ino);
    h.int(std.math.cast(u64, st.ctime.sec) orelse 0);
    h.int(st.ctime.nsec);
    return h.final();
}

/// What `rootfsFingerprint` checks for every job: the root's and the stamp's identity and ctime.
fn rootfsSeen(arena: Allocator, rootfs: []const u8) !Key {
    var h: KeyHasher = .plain("rootfs seen");
    for ([_][]const u8{ "", rootfs_stamp }) |name| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ rootfs, name }, 0);
        var st: linux.Statx = undefined;
        const mask: linux.STATX = .{ .INO = true, .CTIME = true };
        const rc = linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, mask, &st);
        if (linux.errno(rc) != .SUCCESS) {
            if (name.len == 0) return error.RootfsUnreadable;
            h.field("none");
            continue;
        }
        h.int(st.dev_major);
        h.int(st.dev_minor);
        h.int(st.ino);
        h.int(@bitCast(st.ctime.sec));
        h.int(st.ctime.nsec);
    }
    return h.final();
}

var fp_mu: std.Io.Mutex = .init;
var fp_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
var fp_len: usize = 0;
var fp_key: Key = undefined;
var fp_seen: Key = undefined;

// --- flattening ---

/// Merges overlay layers (`layers`, bottom first) into the new directory `out`, as overlay shows
/// them over what lies below: a later layer's entry replaces an earlier one's, its whiteout
/// deletes it (and is kept, to hide the rootfs below `out`), its opaque directory hides what
/// earlier ones had there (and stays opaque). Files are hard links, not copies, so a merge costs
/// directories and links, not bytes; directories are made with their owner, mode, xattrs and
/// times. `opaque_xattr` is overlay's (`trusted.overlay.opaque`, or `user.overlay.opaque` under
/// `userxattr`). Overlay's redirects and metacopy, which the runner never turns on, are refused.
pub fn flatten(
    arena: Allocator,
    io: std.Io,
    layers: []const []const u8,
    out: []const u8,
    opaque_xattr: [:0]const u8,
) !void {
    const out_z = try arena.dupeSentinel(u8, out, 0);
    if (linux.errno(linux.mkdir(out_z, 0o700)) != .SUCCESS) return error.MakeDir;
    const out_fd = try openRoot(arena, out);
    defer _ = linux.close(out_fd);
    var top: ?linux.fd_t = null;
    defer if (top) |t| {
        _ = linux.close(t);
    };
    for (layers) |l| {
        const src = try openRoot(arena, l);
        try merge(arena, io, src, out_fd, opaque_xattr, 0);
        if (top) |t| _ = linux.close(t);
        top = src;
    }
    // The root's own owner, mode and xattrs: the top layer's, as overlay shows them.
    if (top) |t| try copyDirMeta(arena, t, out_fd);
}

fn merge(
    arena: Allocator,
    io: std.Io,
    src: linux.fd_t,
    out: linux.fd_t,
    opaque_xattr: [:0]const u8,
    depth: u32,
) !void {
    if (depth > max_depth) return error.TooDeep;
    for (try listDir(arena, io, src)) |n| {
        var ost: linux.Statx = undefined;
        const rc = linux.statx(out, n.name, linux.AT.SYMLINK_NOFOLLOW, stat_mask, &ost);
        const exists = linux.errno(rc) == .SUCCESS;
        if (n.kind() != linux.S.IFDIR) {
            if (exists) try removeAt(arena, io, out, n.name, 0);
            // A whiteout too: kept, as it hides the rootfs's entry below.
            if (linux.errno(linux.linkat(src, n.name, out, n.name, 0)) != .SUCCESS)
                return error.Link;
            continue;
        }
        const p = try procPath(arena, src, n.name);
        for ([_][]const u8{ "redirect", "metacopy" }) |what| {
            const name = try std.fmt.allocPrint(arena, "{s}{s}", .{
                opaque_xattr[0 .. opaque_xattr.len - "opaque".len],
                what,
            });
            if (try xattrValue(arena, p, name) != null) return error.OverlayRedirectOrMetacopy;
        }
        const opaque_dir = if (try xattrValue(arena, p, opaque_xattr)) |v|
            std.mem.eql(u8, v, "y")
        else
            false;
        const merges = exists and (ost.mode & linux.S.IFMT) == linux.S.IFDIR and !opaque_dir;
        if (exists and !merges) try removeAt(arena, io, out, n.name, 0);
        if (!merges) {
            if (linux.errno(linux.mkdirat(out, n.name, 0o700)) != .SUCCESS) return error.MakeDir;
        } else _ = linux.fchmodat(out, n.name, 0o700);
        const s = try openDirAt(src, n.name);
        defer _ = linux.close(s);
        const o = try openDirAt(out, n.name);
        defer _ = linux.close(o);
        try merge(arena, io, s, o, opaque_xattr, depth + 1);
        try copyDirMeta(arena, s, o);
    }
}

/// Links what the directories `layers` hold (each open, bottom first) into the new directory `out`
/// as overlay shows them merged: `flatten`'s merge, except that `out` keeps no whiteout, as it is
/// a tree of its own and not a layer over a rootfs (what one deletes is simply not there). Files
/// are hard links, so it costs a link for each entry and nothing for its bytes; layers are never
/// written in place, so the files are as safely shared as `flatten`'s are. The layers must be on
/// `out`'s filesystem (`error.CrossDevice`). Overlay's redirects and metacopy, which the runner
/// never turns on, are refused.
pub fn linkMerge(
    arena: Allocator,
    io: std.Io,
    layers: []const linux.fd_t,
    out: []const u8,
    opaque_xattr: [:0]const u8,
) !void {
    const out_z = try arena.dupeSentinel(u8, out, 0);
    if (linux.errno(linux.mkdir(out_z, 0o700)) != .SUCCESS) return error.MakeDir;
    const out_fd = try openRoot(arena, out);
    defer _ = linux.close(out_fd);
    for (layers) |l| try linkInto(arena, io, l, out_fd, opaque_xattr, 0);
    // The root's own owner, mode and xattrs: the top layer's, as overlay shows them.
    if (layers.len > 0) try copyDirMeta(arena, layers[layers.len - 1], out_fd);
}

fn linkInto(
    arena: Allocator,
    io: std.Io,
    src: linux.fd_t,
    out: linux.fd_t,
    opaque_xattr: [:0]const u8,
    depth: u32,
) !void {
    if (depth > max_depth) return error.TooDeep;
    for (try listDir(arena, io, src)) |n| {
        var ost: linux.Statx = undefined;
        const rc = linux.statx(out, n.name, linux.AT.SYMLINK_NOFOLLOW, stat_mask, &ost);
        const exists = linux.errno(rc) == .SUCCESS;
        if (n.kind() != linux.S.IFDIR) {
            if (exists) try removeAt(arena, io, out, n.name, 0);
            if (!isWhiteout(n)) try linkEntry(src, n.name, out);
            continue;
        }
        const opaque_dir = try overlayDir(arena, src, n.name, opaque_xattr);
        const merges = exists and (ost.mode & linux.S.IFMT) == linux.S.IFDIR and !opaque_dir;
        if (exists and !merges) try removeAt(arena, io, out, n.name, 0);
        if (!merges) {
            if (linux.errno(linux.mkdirat(out, n.name, 0o700)) != .SUCCESS) return error.MakeDir;
        }
        const s = try openDirAt(src, n.name);
        defer _ = linux.close(s);
        const o = try openDirAt(out, n.name);
        defer _ = linux.close(o);
        try linkInto(arena, io, s, o, opaque_xattr, depth + 1);
        try copyDirMeta(arena, s, o);
    }
}

/// Moves what an overlay's `upper` made that the directory `into` (its lower) does not have into
/// it, by rename, and returns how many entries it moved: a cache volume's job-own upper
/// (`sandbox.overlayVolumeIn`) published into the volume at the job's end. Never replaces: a
/// name `into` has is left as it is there (another job may have it open or be running it), and
/// what the upper has under it is dropped, but a directory both have (and the upper's is not
/// opaque) is gone into, so a version that is new under a tool's existing directory is moved.
/// Deletions (whiteouts) are not carried over. Directories go before files in each directory, so a
/// marker beside a tree (the tool cache's `<arch>.complete`) appears after the tree, and a
/// directory where anything of the upper's was dropped (a name `into` has, an opaque directory,
/// or a drop below it) publishes none of its files after that: a marker the job wrote beside a
/// tree it reinstalled would otherwise land beside the volume's tree, which the job found broken
/// and did not replace. Each rename is atomic and `RENAME_NOREPLACE`, so a job that publishes the
/// same name at once loses, and its copy stays in its upper. `into` on another filesystem than the
/// upper (the volumes' root as the operator set it up) gets a copy instead (`copyInto`).
pub fn publishNew(
    arena: Allocator,
    io: std.Io,
    upper: linux.fd_t,
    into: linux.fd_t,
    opaque_xattr: [:0]const u8,
    depth: u32,
) !usize {
    return (try publishDir(arena, io, upper, into, opaque_xattr, depth)).moved;
}

const Published = struct { moved: usize = 0, dropped: bool = false };

fn publishDir(
    arena: Allocator,
    io: std.Io,
    upper: linux.fd_t,
    into: linux.fd_t,
    opaque_xattr: [:0]const u8,
    depth: u32,
) !Published {
    if (depth > max_depth) return error.TooDeep;
    const nodes = try listDir(arena, io, upper);
    var out: Published = .{};
    for ([_]bool{ true, false }) |dirs| for (nodes) |n| {
        if ((n.kind() == linux.S.IFDIR) != dirs or isWhiteout(n)) continue;
        // Nothing but directories once something here was dropped.
        if (!dirs and out.dropped) break;
        var ist: linux.Statx = undefined;
        switch (linux.errno(linux.statx(into, n.name, linux.AT.SYMLINK_NOFOLLOW, stat_mask, &ist))) {
            .SUCCESS => {
                // Opaque: the upper's replaces the lower's, which stays. A redirect or metacopy,
                // which the runner never turns on, is not gone into either.
                if (!dirs or (ist.mode & linux.S.IFMT) != linux.S.IFDIR or
                    (overlayDir(arena, upper, n.name, opaque_xattr) catch true))
                {
                    out.dropped = true;
                    continue;
                }
                const u = try openDirAt(upper, n.name);
                defer _ = linux.close(u);
                const v = try openDirAt(into, n.name);
                defer _ = linux.close(v);
                const below = try publishDir(arena, io, u, v, opaque_xattr, depth + 1);
                out.moved += below.moved;
                out.dropped = out.dropped or below.dropped;
            },
            .NOENT => switch (linux.errno(linux.renameat2(upper, n.name, into, n.name, .{ .NOREPLACE = true }))) {
                .SUCCESS => out.moved += 1,
                // Published meanwhile by another job: its copy stays.
                .EXIST, .NOTEMPTY => out.dropped = true,
                .XDEV => if (try copyInto(arena, io, upper, n, into)) {
                    out.moved += 1;
                } else {
                    out.dropped = true;
                },
                else => return error.Publish,
            },
            else => return error.Stat,
        }
    };
    return out;
}

/// `publishDir`'s rename across filesystems: the entry `n` of `upper` copied into `into` under a
/// name of its own (`.publish-<random>`, which no tool's is), synced, and renamed to its name with
/// `RENAME_NOREPLACE`, so it appears whole or not at all. False, with the copy removed, when the
/// name was taken meanwhile. Logged once per process: every publish of that store copies.
fn copyInto(arena: Allocator, io: std.Io, upper: linux.fd_t, n: Node, into: linux.fd_t) !bool {
    if (!cross_device_said.swap(true, .monotonic))
        std.log.info("native: the store's volumes are on another filesystem than its jobs: " ++
            "what a job installs in the tool cache is copied into the volume, not moved", .{});
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const tmp = try std.fmt.allocPrintSentinel(arena, ".publish-{s}", .{&std.fmt.bytesToHex(raw, .lower)}, 0);
    errdefer removeAt(arena, io, into, tmp, 0) catch |e|
        logfmt.warn("store_file_not_removed", "path={f} err={t}", .{ logfmt.q(tmp), e });
    try copyEntry(arena, io, upper, n, into, tmp, 0);
    if (linux.errno(linux.syncfs(into)) != .SUCCESS) return error.Sync;
    switch (linux.errno(linux.renameat2(into, tmp, into, n.name, .{ .NOREPLACE = true }))) {
        .SUCCESS => return true,
        .EXIST, .NOTEMPTY => {
            try removeAt(arena, io, into, tmp, 0);
            return false;
        },
        else => return error.Publish,
    }
}

var cross_device_said: std.atomic.Value(bool) = .init(false);

/// The entry `n` of `src` as `name` in `out`: a directory with what is in it, a regular file, or a
/// symlink, each with its owner, mode and modification time; a directory with its xattrs too
/// (`copyDirMeta`). Anything else (a whiteout, a device, a FIFO, a socket) is left out.
fn copyEntry(arena: Allocator, io: std.Io, src: linux.fd_t, n: Node, out: linux.fd_t, name: [*:0]const u8, depth: u32) !void {
    if (depth > max_depth) return error.TooDeep;
    switch (n.kind()) {
        linux.S.IFDIR => {
            if (linux.errno(linux.mkdirat(out, name, 0o700)) != .SUCCESS) return error.MakeDir;
            const s = try openDirAt(src, n.name);
            defer _ = linux.close(s);
            const o = try openDirAt(out, name);
            defer _ = linux.close(o);
            for (try listDir(arena, io, s)) |c| try copyEntry(arena, io, s, c, o, c.name, depth + 1);
            try copyDirMeta(arena, s, o);
        },
        linux.S.IFREG => {
            const in_rc = linux.openat(src, n.name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
            if (linux.errno(in_rc) != .SUCCESS) return error.Open;
            const in = std.math.cast(linux.fd_t, in_rc) orelse return error.Open;
            defer _ = linux.close(in);
            const out_rc = linux.openat(out, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
            if (linux.errno(out_rc) != .SUCCESS) return error.Open;
            const f = std.math.cast(linux.fd_t, out_rc) orelse return error.Open;
            defer _ = linux.close(f);
            // In the kernel where it can be; some pairs of filesystems refuse it, and are read and
            // written instead.
            var plain = false;
            while (!plain) {
                const rc = linux.copy_file_range(in, null, f, null, 1 << 30, 0);
                switch (linux.errno(rc)) {
                    .SUCCESS => if (rc == 0) break,
                    .XDEV, .INVAL, .OPNOTSUPP, .NOSYS => plain = true,
                    else => return error.Copy,
                }
            }
            if (plain) {
                var buf: [1 << 16]u8 = undefined;
                while (true) {
                    const got = linux.read(in, &buf, buf.len);
                    if (linux.errno(got) != .SUCCESS) return error.Copy;
                    if (got == 0) break;
                    var at: usize = 0;
                    while (at < got) {
                        const put = linux.write(f, buf[at..].ptr, got - at);
                        if (linux.errno(put) != .SUCCESS or put == 0) return error.Copy;
                        at += put;
                    }
                }
            }
            if (linux.errno(linux.fchown(f, n.st.uid, n.st.gid)) != .SUCCESS) return error.Chown;
            if (linux.errno(linux.fchmod(f, n.st.mode & 0o7777)) != .SUCCESS) return error.Chmod;
            _ = linux.utimensat(f, null, &mtimes(n.st), 0);
        },
        linux.S.IFLNK => {
            var buf: [linux.PATH_MAX]u8 = undefined;
            const rc = linux.readlinkat(src, n.name, &buf, buf.len - 1);
            if (linux.errno(rc) != .SUCCESS) return error.ReadLink;
            buf[rc] = 0;
            if (linux.errno(linux.symlinkat(buf[0..rc :0], out, name)) != .SUCCESS) return error.Symlink;
            if (linux.errno(linux.fchownat(out, name, n.st.uid, n.st.gid, linux.AT.SYMLINK_NOFOLLOW)) != .SUCCESS)
                return error.Chown;
            _ = linux.utimensat(out, name, &mtimes(n.st), linux.AT.SYMLINK_NOFOLLOW);
        },
        else => {},
    }
}

/// The layer directory `src` copied to the new directory `out`, the same but for its times, which are
/// now, as if its files were just written: a replayed checkout's. Git's packs and what is no file
/// (a whiteout) are hard links.
pub fn copyAsNew(arena: Allocator, io: std.Io, src: []const u8, out: []const u8) !void {
    if (linux.errno(linux.mkdir(try arena.dupeSentinel(u8, out, 0), 0o700)) != .SUCCESS) return error.MakeDir;
    const s = try openRoot(arena, src);
    defer _ = linux.close(s);
    const o = try openRoot(arena, out);
    defer _ = linux.close(o);
    try copyNewIn(arena, io, s, o, false, 0);
}

fn copyNewIn(arena: Allocator, io: std.Io, src: linux.fd_t, out: linux.fd_t, in_git: bool, depth: u32) !void {
    if (depth > max_depth) return error.TooDeep;
    for (try listDir(arena, io, src)) |n| {
        switch (n.kind()) {
            linux.S.IFDIR => {
                if (linux.errno(linux.mkdirat(out, n.name, 0o700)) != .SUCCESS) return error.MakeDir;
                const s = try openDirAt(src, n.name);
                defer _ = linux.close(s);
                const o = try openDirAt(out, n.name);
                defer _ = linux.close(o);
                try copyNewIn(arena, io, s, o, in_git or std.mem.eql(u8, n.name, ".git"), depth + 1);
            },
            linux.S.IFREG, linux.S.IFLNK => if (in_git and gitPack(n.name))
                try linkEntry(src, n.name, out)
            else {
                try copyEntry(arena, io, src, n, out, n.name, depth);
                if (linux.errno(linux.utimensat(out, n.name, null, linux.AT.SYMLINK_NOFOLLOW)) != .SUCCESS) return error.SetTime;
            },
            else => try linkEntry(src, n.name, out),
        }
    }
    try copyDirMeta(arena, src, out);
    if (linux.errno(linux.utimensat(out, null, null, 0)) != .SUCCESS) return error.SetTime;
}

fn gitPack(name: []const u8) bool {
    for ([_][]const u8{ ".pack", ".idx", ".rev" }) |end| if (std.mem.endsWith(u8, name, end)) return true;
    return false;
}

fn mtimes(st: linux.Statx) [2]linux.timespec {
    const t: linux.timespec = .{
        .sec = std.math.cast(isize, st.mtime.sec) orelse 0,
        .nsec = std.math.cast(isize, st.mtime.nsec) orelse 0,
    };
    return .{ t, t };
}

/// Fills the layer directory `upper` with what the directory `lower` (a layer below it) shows
/// that `upper` does not hide, as hard links: so `upper`, stored, holds the whole tree as the
/// merge showed it, and a replay of it needs nothing below (`Backend.fillCargoTargets`). What
/// `upper` has already, deletes (a whiteout, a file in a directory's place) or makes opaque
/// stays as it is. Directories it lacks are made with `lower`'s owner, mode and xattrs. The two
/// must be on one filesystem.
pub fn fillUnder(
    arena: Allocator,
    io: std.Io,
    lower: linux.fd_t,
    upper: linux.fd_t,
    opaque_xattr: [:0]const u8,
    depth: u32,
) !void {
    if (depth > max_depth) return error.TooDeep;
    for (try listDir(arena, io, lower)) |n| {
        if (isWhiteout(n)) continue;
        var ust: linux.Statx = undefined;
        const rc = linux.statx(upper, n.name, linux.AT.SYMLINK_NOFOLLOW, stat_mask, &ust);
        const exists = linux.errno(rc) == .SUCCESS;
        if (!exists) {
            if (n.kind() != linux.S.IFDIR) {
                try linkEntry(lower, n.name, upper);
                continue;
            }
            if (linux.errno(linux.mkdirat(upper, n.name, 0o700)) != .SUCCESS) return error.MakeDir;
        } else {
            // Upper's own entry, a deletion, or a directory below which nothing shows.
            if (n.kind() != linux.S.IFDIR or (ust.mode & linux.S.IFMT) != linux.S.IFDIR) continue;
            if (try overlayDir(arena, upper, n.name, opaque_xattr)) continue;
        }
        const l = try openDirAt(lower, n.name);
        defer _ = linux.close(l);
        const u = try openDirAt(upper, n.name);
        defer _ = linux.close(u);
        try fillUnder(arena, io, l, u, opaque_xattr, depth + 1);
        if (!exists) try copyDirMeta(arena, l, u);
    }
}

fn isWhiteout(n: Node) bool {
    return n.kind() == linux.S.IFCHR and n.st.rdev_major == 0 and n.st.rdev_minor == 0;
}

/// Whether the directory `name` of `dir` is opaque; overlay's redirects and metacopy, which the
/// runner never turns on, are refused.
fn overlayDir(arena: Allocator, dir: linux.fd_t, name: []const u8, opaque_xattr: [:0]const u8) !bool {
    const p = try procPath(arena, dir, name);
    for ([_][]const u8{ "redirect", "metacopy" }) |what| {
        const x = try std.fmt.allocPrint(arena, "{s}{s}", .{
            opaque_xattr[0 .. opaque_xattr.len - "opaque".len],
            what,
        });
        if (try xattrValue(arena, p, x) != null) return error.OverlayRedirectOrMetacopy;
    }
    const v = try xattrValue(arena, p, opaque_xattr) orelse return false;
    return std.mem.eql(u8, v, "y");
}

fn linkEntry(src: linux.fd_t, name: [*:0]const u8, out: linux.fd_t) !void {
    return switch (linux.errno(linux.linkat(src, name, out, name, 0))) {
        .SUCCESS => {},
        .XDEV => error.CrossDevice,
        else => error.Link,
    };
}

/// A directory's owner, mode, xattrs and times from `src` onto `out`. Xattrs are set, never
/// removed, so an opaque `out` stays opaque: a later layer's plain directory over an opaque one
/// still hides the rootfs's.
fn copyDirMeta(arena: Allocator, src: linux.fd_t, out: linux.fd_t) !void {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(src, "", linux.AT.EMPTY_PATH, stat_mask, &st)) != .SUCCESS)
        return error.Stat;
    // Through `.`, so the `l*xattr` calls see the directory, not the magic link to it.
    const sp = try std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}/.", .{src}, 0);
    for (try xattrNames(arena, sp)) |name| {
        if (!digestedXattr(name)) continue;
        const v = try xattrValue(arena, sp, name) orelse continue;
        const name_z = try arena.dupeSentinel(u8, name, 0);
        // An LSM's label (`security.selinux`) may be refused; the rest says what the entry is.
        if (linux.errno(linux.fsetxattr(out, name_z, v.ptr, v.len, 0)) != .SUCCESS and
            !std.mem.startsWith(u8, name, "security.")) return error.SetXattr;
    }
    if (linux.errno(linux.fchown(out, st.uid, st.gid)) != .SUCCESS) return error.Chown;
    if (linux.errno(linux.fchmod(out, st.mode & 0o7777)) != .SUCCESS) return error.Chmod;
    const times = [2]linux.timespec{
        .{ .sec = @intCast(st.mtime.sec), .nsec = @intCast(st.mtime.nsec) },
        .{ .sec = @intCast(st.mtime.sec), .nsec = @intCast(st.mtime.nsec) },
    };
    _ = linux.utimensat(out, null, &times, 0);
}

/// Removes `name` from the directory `dir`, a directory with everything in it.
fn removeAt(arena: Allocator, io: std.Io, dir: linux.fd_t, name: [*:0]const u8, depth: u32) !void {
    switch (linux.errno(linux.unlinkat(dir, name, 0))) {
        .SUCCESS, .NOENT => return,
        .ISDIR => {},
        else => return error.Unlink,
    }
    if (depth > max_depth) return error.TooDeep;
    _ = linux.fchmodat(dir, name, 0o700);
    const sub = try openDirAt(dir, name);
    {
        defer _ = linux.close(sub);
        for (try listDir(arena, io, sub)) |n| try removeAt(arena, io, sub, n.name, depth + 1);
    }
    if (linux.errno(linux.unlinkat(dir, name, linux.AT.REMOVEDIR)) != .SUCCESS)
        return error.Unlink;
}

// --- tests ---

/// A tree of `files` (paths relative to `root`, each holding its own path) made in `root`.
fn testTree(arena: Allocator, io: std.Io, root: []const u8, files: []const []const u8) !void {
    for (files) |f| {
        const p = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, f });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(p).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = f });
    }
}

fn testExists(arena: Allocator, root: []const u8, rel: []const u8) bool {
    var st: linux.Statx = undefined;
    const p = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ root, rel }, 0) catch return false;
    return linux.errno(linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .SUCCESS;
}

test "publishNew: a marker the job wrote beside a tree it reinstalled is not published beside the volume's broken tree" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const volume = try std.fmt.allocPrint(arena, "{s}/volume", .{base});
    const upper = try std.fmt.allocPrint(arena, "{s}/upper", .{base});
    // A job cancelled while it copied the tool: half the tree published, and no marker.
    try testTree(arena, io, volume, &.{"t/1/x64/half"});
    // The next job found no marker and installed it again, as tool-cache's `cacheDir` does: the
    // tree removed and made again (opaque in its upper), then the marker beside it.
    try testTree(arena, io, upper, &.{ "t/1/x64/half", "t/1/x64/rest", "t/1/x64.complete" });
    const x64 = try openRoot(arena, try std.fmt.allocPrint(arena, "{s}/t/1/x64", .{upper}));
    const opaque_xattr = "user.overlay.opaque";
    const set = linux.fsetxattr(x64, opaque_xattr, "y", 1, 0);
    _ = linux.close(x64);
    if (linux.errno(set) != .SUCCESS) return error.SkipZigTest; // no user xattrs here
    // A version that is new beside it is published all the same.
    try testTree(arena, io, upper, &.{ "t/2/x64/whole", "t/2/x64.complete" });
    const u = try openRoot(arena, upper);
    defer _ = linux.close(u);
    const v = try openRoot(arena, volume);
    defer _ = linux.close(v);
    _ = try publishNew(arena, io, u, v, opaque_xattr, 0);
    try std.testing.expect(!testExists(arena, volume, "t/1/x64.complete"));
    try std.testing.expect(!testExists(arena, volume, "t/1/x64/rest"));
    try std.testing.expect(testExists(arena, volume, "t/2/x64/whole"));
    try std.testing.expect(testExists(arena, volume, "t/2/x64.complete"));
}

test "publishNew: a volume on another filesystem than the upper gets a copy, whole, under the name" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const volume = try std.fmt.allocPrint(arena, "{s}/volume", .{base});
    try std.Io.Dir.cwd().createDirPath(io, volume);
    // The upper on /dev/shm, a tmpfs: another filesystem than the test's directory, if any is.
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const upper = try std.fmt.allocPrint(arena, "/dev/shm/zr-publish-{s}", .{&std.fmt.bytesToHex(raw, .lower)});
    std.Io.Dir.cwd().createDirPath(io, upper) catch return error.SkipZigTest;
    defer std.Io.Dir.cwd().deleteTree(io, upper) catch |e| std.debug.print("left {s}: {s}\n", .{ upper, @errorName(e) });
    var sv: linux.Statx = undefined;
    var su: linux.Statx = undefined;
    _ = linux.statx(linux.AT.FDCWD, try arena.dupeSentinel(u8, volume, 0), 0, .{ .TYPE = true }, &sv);
    _ = linux.statx(linux.AT.FDCWD, try arena.dupeSentinel(u8, upper, 0), 0, .{ .TYPE = true }, &su);
    if (sv.dev_major == su.dev_major and sv.dev_minor == su.dev_minor) return error.SkipZigTest;
    try testTree(arena, io, upper, &.{ "t/1/x64/bin/tool", "t/1/x64.complete" });
    const tool = try std.fmt.allocPrintSentinel(arena, "{s}/t/1/x64/bin/tool", .{upper}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(tool, 0o755)));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat("bin/tool", linux.AT.FDCWD, try std.fmt.allocPrintSentinel(arena, "{s}/t/1/x64/link", .{upper}, 0))));
    const u = try openRoot(arena, upper);
    defer _ = linux.close(u);
    const v = try openRoot(arena, volume);
    defer _ = linux.close(v);
    try std.testing.expectEqual(@as(usize, 1), try publishNew(arena, io, u, v, "user.overlay.opaque", 0));
    const got = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/t/1/x64/bin/tool", .{volume}), arena, .limited(64));
    try std.testing.expectEqualStrings("t/1/x64/bin/tool", got);
    var st: linux.Statx = undefined;
    _ = linux.statx(linux.AT.FDCWD, try std.fmt.allocPrintSentinel(arena, "{s}/t/1/x64/bin/tool", .{volume}, 0), 0, .{ .MODE = true }, &st);
    try std.testing.expectEqual(@as(u32, 0o755), st.mode & 0o7777);
    var buf: [64]u8 = undefined;
    const n = linux.readlinkat(linux.AT.FDCWD, try std.fmt.allocPrintSentinel(arena, "{s}/t/1/x64/link", .{volume}, 0), &buf, buf.len);
    try std.testing.expectEqualStrings("bin/tool", buf[0..n]);
    try std.testing.expect(testExists(arena, volume, "t/1/x64.complete"));
    // No copy left under a name of its own.
    var it = (std.Io.Dir{ .handle = v }).iterateAssumeFirstIteration();
    while (try it.next(io)) |e| try std.testing.expect(!std.mem.startsWith(u8, e.name, ".publish-"));
}

test "native store: inspecting the store makes nothing, and finds what the runner would refuse" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "open/shut");
    const open_dir = try std.fmt.allocPrintSentinel(arena, "{s}/open", .{base}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(open_dir, 0o777)));
    const shut = try std.fmt.allocPrintSentinel(arena, "{s}/open/shut", .{base}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(shut, 0o755)));

    // A store not made yet is left so, and seen from the directory it would be made in.
    const missing = try std.fmt.allocPrint(arena, "{s}/open/shut/a/store", .{base});
    const found = try inspect(arena, io, missing, .{ .check_parents = false });
    try std.testing.expect(found.missing and found.unsafe == null);
    try std.testing.expectEqualStrings(shut, found.existing);
    try std.testing.expect(!present(arena, try std.fmt.allocPrint(arena, "{s}/open/shut/a", .{base})));
    // A directory on the way that anyone may write, with no sticky bit, would let anyone replace
    // the store: refused, as `secure` refuses it.
    const refused = try inspect(arena, io, missing, .{});
    try std.testing.expect(std.mem.indexOf(u8, refused.unsafe.?, "writable by its group or others") != null);
    try std.testing.expect(!present(arena, try std.fmt.allocPrint(arena, "{s}/open/shut/a", .{base})));
    // A store there with another mode than 700 is said, and left as it is: the runner makes it so.
    const made = try std.fmt.allocPrintSentinel(arena, "{s}/open/shut/made", .{base}, 0);
    try tmp.dir.createDirPath(io, "open/shut/made");
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(made, 0o755)));
    const existing = try inspect(arena, io, made, .{ .check_parents = false });
    try std.testing.expect(!existing.missing and existing.unsafe == null);
    try std.testing.expectEqual(@as(?u32, 0o755), existing.mode);
    var st: linux.Statx = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, made, 0, .{ .MODE = true }, &st)));
    try std.testing.expectEqual(@as(u32, 0o755), st.mode & 0o7777);
    // A relative path is no store's.
    try std.testing.expect((try inspect(arena, io, "relative/store", .{})).unsafe != null);
}

test "native store: a tree's digest: the same tree anywhere digests alike; content, mode and xattrs count" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    // The same files, made in different orders at different times.
    for ([_][]const u8{ "x", "y" }) |top| {
        const order: []const []const u8 = if (top[0] == 'x')
            &.{ "a/b/one", "a/two", "three" }
        else
            &.{ "three", "a/two", "a/b/one" };
        for (order) |f| {
            const p = try std.fmt.allocPrint(arena, "{s}/{s}", .{ top, f });
            try d.createDirPath(io, std.fs.path.dirname(p).?);
            try d.writeFile(io, .{ .sub_path = p, .data = f });
        }
        try d.symLink(io, "three", try std.fmt.allocPrint(arena, "{s}/link", .{top}), .{});
    }
    const root = try d.realPathFileAlloc(io, ".", arena);
    const x = try std.fmt.allocPrint(arena, "{s}/x", .{root});
    const y = try std.fmt.allocPrint(arena, "{s}/y", .{root});
    const dx = try treeDigest(arena, io, x, .content, .host);
    try std.testing.expectEqualSlices(u8, &dx, &try treeDigest(arena, io, y, .content, .host));
    // The content counts.
    try d.writeFile(io, .{ .sub_path = "y/a/two", .data = "changed" });
    const changed = try treeDigest(arena, io, y, .content, .host);
    try std.testing.expect(!std.mem.eql(u8, &dx, &changed));
    try d.writeFile(io, .{ .sub_path = "y/a/two", .data = "a/two" });
    try std.testing.expectEqualSlices(u8, &dx, &try treeDigest(arena, io, y, .content, .host));
    // The mode counts.
    const two = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/a/two", .{y}), 0);
    var was: linux.Statx = undefined;
    _ = linux.statx(linux.AT.FDCWD, two, 0, .{ .MODE = true }, &was);
    _ = linux.chmod(two, 0o600);
    try std.testing.expect(!std.mem.eql(u8, &dx, &try treeDigest(arena, io, y, .content, .host)));
    _ = linux.chmod(two, was.mode & 0o7777);
    try std.testing.expectEqualSlices(u8, &dx, &try treeDigest(arena, io, y, .content, .host));
    // A user xattr counts, where the filesystem has them.
    if (linux.errno(linux.setxattr(two, "user.zr", "v", 1, 0)) == .SUCCESS)
        try std.testing.expect(!std.mem.eql(u8, &dx, &try treeDigest(arena, io, y, .content, .host)));
    // A metadata digest sees a touch the content digest does not.
    const mx = try treeDigest(arena, io, x, .metadata, .host);
    const one = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/a/b/one", .{x}), 0);
    const t = [2]linux.timespec{ .{ .sec = 1, .nsec = 0 }, .{ .sec = 1, .nsec = 0 } };
    _ = linux.utimensat(linux.AT.FDCWD, one, &t, 0);
    try std.testing.expect(!std.mem.eql(u8, &mx, &try treeDigest(arena, io, x, .metadata, .host)));
    try std.testing.expectEqualSlices(u8, &dx, &try treeDigest(arena, io, x, .content, .host));
}

test "native store: a copy as new has the same tree with the time it is now, git's packs and whiteouts linked" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const made = try std.process.run(arena, io, .{ .argv = &.{
        "sh", "-c",
        try std.fmt.allocPrint(arena,
            \\set -e; cd '{s}'; mkdir -p l/ws/.git/pack l/ws/sub; cd l/ws; echo a > file; chmod 755 file
            \\echo p > .git/pack/x.pack; echo h > .git/HEAD; echo u > x.pack; ln -s file link; mknod gone c 0 0 || true
            \\find . -exec touch -h -d @946684800 {{}} +
        , .{root}),
    } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, made.term);
    try copyAsNew(arena, io, try std.fmt.allocPrint(arena, "{s}/l", .{root}), try std.fmt.allocPrint(arena, "{s}/out", .{root}));
    const same = try std.process.run(arena, io, .{ .argv = &.{
        "sh", "-c",
        try std.fmt.allocPrint(arena,
            \\cd '{s}'; for d in l out; do (cd $d; find . -printf '%P %y %m %U:%G %l\n' | sort; find . -type f | sort | xargs cat) > $d.txt; done
            \\cmp l.txt out.txt && find out ! -newermt 2010-01-01 | sort | grep -v gone; [ ! -e l/ws/gone ] || test out/ws/gone -ef l/ws/gone
        , .{root}),
    } });
    try std.testing.expectEqualStrings("", same.stderr);
    try std.testing.expectEqualStrings("out/ws/.git/pack/x.pack\n", same.stdout);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, same.term);
}

test "native store: flattening layers: later entries win, whiteouts are kept, opaque directories hide" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    const files = [_][2][]const u8{
        .{ "l0/keep", "0" },       .{ "l0/replaced", "0" }, .{ "l0/dir/old", "0" },
        .{ "l0/merged/a", "0" },   .{ "l1/replaced", "1" }, .{ "l1/dir/new", "1" },
        .{ "l1/merged/b", "1" },   .{ "l2/gone", "2" },     .{ "l2/became-dir/x", "2" },
        .{ "l0/became-dir", "0" },
    };
    for (files) |f| {
        try d.createDirPath(io, std.fs.path.dirname(f[0]).?);
        try d.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    const root = try d.realPathFileAlloc(io, ".", arena);
    const opaque_name = "user.overlay.opaque";
    // l1's `dir` is opaque: l0's `dir/old` is hidden.
    const dir1 = try std.fmt.allocPrintSentinel(arena, "{s}/l1/dir", .{root}, 0);
    if (linux.errno(linux.setxattr(dir1, opaque_name, "y", 1, 0)) != .SUCCESS)
        return error.SkipZigTest; // no user xattrs here
    // l2 deletes `keep` with a whiteout; a whiteout needs CAP_MKNOD, so where it cannot be made
    // the case is left out.
    const wh = try std.fmt.allocPrintSentinel(arena, "{s}/l2/keep", .{root}, 0);
    const whiteout = linux.errno(linux.mknod(wh, linux.S.IFCHR | 0o000, 0)) == .SUCCESS;
    const layers = [_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/l0", .{root}),
        try std.fmt.allocPrint(arena, "{s}/l1", .{root}),
        try std.fmt.allocPrint(arena, "{s}/l2", .{root}),
    };
    const out = try std.fmt.allocPrint(arena, "{s}/out", .{root});
    try flatten(arena, io, &layers, out, opaque_name);
    const read = struct {
        fn f(ar: Allocator, dd: std.Io.Dir, p: []const u8) ?[]const u8 {
            return dd.readFileAlloc(std.testing.io, p, ar, .limited(64)) catch null;
        }
    }.f;
    try std.testing.expectEqualStrings("1", read(arena, d, "out/replaced").?);
    try std.testing.expectEqualStrings("1", read(arena, d, "out/dir/new").?);
    try std.testing.expect(read(arena, d, "out/dir/old") == null);
    try std.testing.expectEqualStrings("0", read(arena, d, "out/merged/a").?);
    try std.testing.expectEqualStrings("1", read(arena, d, "out/merged/b").?);
    try std.testing.expectEqualStrings("2", read(arena, d, "out/gone").?);
    try std.testing.expectEqualStrings("2", read(arena, d, "out/became-dir/x").?);
    // The opaque directory stays opaque, for the rootfs below.
    const out_dir = try std.fmt.allocPrintSentinel(arena, "{s}/out/dir", .{root}, 0);
    var v: [4]u8 = undefined;
    const got = linux.getxattr(out_dir, opaque_name, &v, v.len);
    try std.testing.expectEqualStrings("y", v[0..got]);
    if (whiteout) {
        var st: linux.Statx = undefined;
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/out/keep", .{root}, 0);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)));
        try std.testing.expectEqual(@as(u32, linux.S.IFCHR), st.mode & linux.S.IFMT);
    } else try std.testing.expectEqualStrings("0", read(arena, d, "out/keep").?);
    // Files are links to the layers' own, not copies.
    var s0: linux.Statx = undefined;
    var s1: linux.Statx = undefined;
    const a0 = try std.fmt.allocPrintSentinel(arena, "{s}/l1/replaced", .{root}, 0);
    const a1 = try std.fmt.allocPrintSentinel(arena, "{s}/out/replaced", .{root}, 0);
    _ = linux.statx(linux.AT.FDCWD, a0, 0, .{ .INO = true }, &s0);
    _ = linux.statx(linux.AT.FDCWD, a1, 0, .{ .INO = true }, &s1);
    try std.testing.expectEqual(s0.ino, s1.ino);
}

test "native store: after a boot a layer whose tree changed is evicted, once" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    const kept, const l1 = try testLayer(arena, io, tmp, &s, "kept");
    l1.lock.close(io);
    const cut, const l2 = try testLayer(arena, io, tmp, &s, "cut");
    l2.lock.close(io);
    // This boot's check passes both, and marks the store with this boot's id: a mark that came
    // out empty (the id read as 0 bytes, as /proc files are by their size) would match an empty
    // read on every later boot, and no boot would be checked again.
    s.checkOncePerBoot(arena, io);
    var id_buf: [64]u8 = undefined;
    const id = try std.Io.Dir.cwd().readFile(io, "/proc/sys/kernel/random/boot_id", &id_buf);
    try std.testing.expectEqual(@as(usize, 37), id.len);
    const mark = try tmp.dir.readFileAlloc(io, "store/boot", arena, .limited(64));
    try std.testing.expectEqualStrings(id, mark);
    (try s.open(arena, io, kept)).?.layer.lock.close(io);
    (try s.open(arena, io, cut)).?.layer.lock.close(io);

    // What a crash leaves: a file emptied under a whole-looking entry. `open` cannot see it.
    const file = try std.fmt.allocPrint(arena, "store/layers/{s}/fs/f", .{&hex(cut)});
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "" });
    (try s.open(arena, io, cut)).?.layer.lock.close(io);
    // In the same boot, nothing looks.
    s.checkOncePerBoot(arena, io);
    (try s.open(arena, io, cut)).?.layer.lock.close(io);

    // After another boot it is gone, and the whole one stays.
    try tmp.dir.writeFile(io, .{ .sub_path = "store/boot", .data = "another boot\n" });
    s.checkOncePerBoot(arena, io);
    try std.testing.expect(try s.open(arena, io, cut) == null);
    (try s.open(arena, io, kept)).?.layer.lock.close(io);
}

test "native store: a failed fsync is not lost to an unreadable file's fallback" {
    var w: SyncWork = .{ .root = -1, .todo = &.{} };
    try w.result();
    w.unreadable.store(true, .release);
    try std.testing.expectError(error.Unreadable, w.result());
    w.failed.store(@backingInt(linux.E.IO), .release);
    try std.testing.expectError(error.Sync, w.result());
}

/// The tree at `p` synced as a publish syncs it: what a test needs of `writeBack` and `syncEntries`.
fn testSync(arena: Allocator, io: std.Io, p: []const u8) !void {
    const root = try openRoot(arena, p);
    defer _ = linux.close(root);
    return syncEntries(root, try writeBack(arena, io, root, std.math.maxInt(u64)));
}

test "native store: a writeback's error is the publish's, which no later fsync would see" {
    // No such descriptor.
    const bad = [_]linux.fd_t{1 << 30};
    try std.testing.expectError(error.Sync, waitWritten(&bad));
    try waitWritten(&.{});
}

test "native store: a walk that passes the limit stops, and a large entry syncs the filesystem" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "t/d");
    // More files than `write_back_batch`, so a batch is waited for on the way.
    for (0..write_back_batch + 3) |i| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "t/d/f{d}", .{i}),
        .data = "x",
    });
    const t = try std.fmt.allocPrint(arena, "{s}/t", .{root});
    const entries = write_back_batch + 4;
    for ([_]u64{ entries, entries - 1 }) |max| {
        const fd = try openRoot(arena, t);
        defer _ = linux.close(fd);
        if (writeBack(arena, io, fd, max)) |todo| {
            // Each file and directory, and the tree's own root.
            try std.testing.expectEqual(entries, max);
            try std.testing.expectEqual(entries + 1, todo.len);
        } else |e| {
            try std.testing.expectEqual(error.TooLarge, e);
            try std.testing.expectEqual(entries - 1, max);
        }
    }

    // A descriptor that fails shows which sync a publish made: a small entry's own fsyncs never
    // touch it, a large one's `syncfs` must, and then nothing is published and the upper is back.
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}), .sync_fd = -1, .sync_load = .{} };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var never: std.atomic.Value(bool) = .init(false);
    var small_key: KeyHasher = .plain("small");
    const small = small_key.final();
    const small_lock = try s.lockKey(arena, io, small, &never);
    defer small_lock.close(io);
    try tmp.dir.createDirPath(io, "small");
    try tmp.dir.writeFile(io, .{ .sub_path = "small/f", .data = "s" });
    const small_upper = try std.fmt.allocPrint(arena, "{s}/small", .{root});
    const l = try s.publish(arena, io, small, .fetch, small_upper, .{ .log = "", .fc = "" });
    l.lock.close(io);
    var large_key: KeyHasher = .plain("large");
    const large = large_key.final();
    const large_lock = try s.lockKey(arena, io, large, &never);
    defer large_lock.close(io);
    for (0..sync_tree_max) |i| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "t/d/g{d}", .{i}),
        .data = "",
    });
    try std.testing.expectError(
        error.Sync,
        s.publish(arena, io, large, .fetch, t, .{ .log = "", .fc = "" }),
    );
    try tmp.dir.access(io, "t/d/g0", .{});
    try std.testing.expect(try s.open(arena, io, large) == null);
}

test "native store: after a failed sync the job publishes nothing more, and what it renamed since the last good sync is evicted" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = newSyncLog(arena).?;
    var s: Store = .{ .root = "", .sync_log = log, .sync_load = .{} };
    const first, const l1 = try testLayer(arena, io, tmp, &s, "first");
    l1.lock.close(io);
    try std.testing.expectEqual(@as(usize, 1), log.since.items.len);
    try std.testing.expect(!log.failed);

    // A large entry's `syncfs` on a descriptor that fails: the publish fails, the upper is back.
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "big");
    for (0..sync_tree_max + 1) |i| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "big/g{d}", .{i}),
        .data = "",
    });
    var bad = s;
    bad.sync_fd = -1;
    var never: std.atomic.Value(bool) = .init(false);
    var big_key: KeyHasher = .plain("big");
    const big = big_key.final();
    const big_lock = try s.lockKey(arena, io, big, &never);
    defer big_lock.close(io);
    const big_upper = try std.fmt.allocPrint(arena, "{s}/big", .{root});
    try std.testing.expectError(error.Sync, bad.publish(arena, io, big, .fetch, big_upper, .{ .log = "", .fc = "" }));
    try tmp.dir.access(io, "big/g0", .{});
    try std.testing.expect(try s.open(arena, io, big) == null);
    try std.testing.expect(log.failed);

    // Nothing more is published by the job, though this sync would work: not even a small entry,
    // and its upper stays where it was.
    try tmp.dir.createDirPath(io, "later");
    try tmp.dir.writeFile(io, .{ .sub_path = "later/f", .data = "x" });
    var later_key: KeyHasher = .plain("later");
    const later = later_key.final();
    const later_lock = try s.lockKey(arena, io, later, &never);
    defer later_lock.close(io);
    try std.testing.expectError(error.Sync, s.publish(arena, io, later, .fetch, try std.fmt.allocPrint(arena, "{s}/later", .{root}), .{ .log = "", .fc = "" }));
    try tmp.dir.access(io, "later/f", .{});

    // The layer renamed before the failure is a hit until the job's end, then it is not one.
    (try s.open(arena, io, first)).?.layer.lock.close(io);
    s.dropUnsynced(arena, io);
    try std.testing.expect(try s.open(arena, io, first) == null);
    try std.testing.expectEqual(@as(usize, 0), log.since.items.len);
}

test "native store: a layers directory that cannot be synced fails the job's layers since the last good sync, and a good one clears them" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = newSyncLog(arena).?;
    var s: Store = .{ .root = "", .sync_log = log };
    const synced, const l1 = try testLayer(arena, io, tmp, &s, "synced");
    l1.lock.close(io);
    s.syncLayers(arena);
    try std.testing.expectEqual(@as(usize, 0), log.since.items.len);
    try std.testing.expect(!log.failed);
    const doubtful, const l2 = try testLayer(arena, io, tmp, &s, "doubtful");
    l2.lock.close(io);
    // Without a failure nothing is evicted.
    s.dropUnsynced(arena, io);
    (try s.open(arena, io, doubtful)).?.layer.lock.close(io);
    // A descriptor that fails: the sync of the directory reports it, once.
    s.syncLayersDir(-1, "layers");
    try std.testing.expect(log.failed);
    s.dropUnsynced(arena, io);
    try std.testing.expect(try s.open(arena, io, doubtful) == null);
    (try s.open(arena, io, synced)).?.layer.lock.close(io);
}

/// A job's store that leaves its layers' data to be synced later, whatever the disk is doing.
fn lazyStore(arena: Allocator) Store {
    const log = newSyncLog(arena);
    return .{ .root = "", .sync_log = log, .defer_sync = true, .sync_load = .{}, .sync_fd = syncCursor(arena, std.testing.io, ".", log, 0) };
}

test "native store: a published layer counts its entries, its sync deferred or not (#487's step uppers)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var never: std.atomic.Value(bool) = .init(false);
    for ([_]bool{ false, true }) |deferred| {
        var s: Store = if (deferred) lazyStore(arena) else .{ .root = "", .sync_log = newSyncLog(arena) };
        s.root = try std.fmt.allocPrint(arena, "{s}/store-{}", .{ root, deferred });
        try prepare(arena, io, s.root, .{ .check_parents = false });
        // 90 files and a directory holding one more, and a hard link: 93 names.
        const name = try std.fmt.allocPrint(arena, "tree-{}", .{deferred});
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/d", .{name}));
        for (0..90) |i| try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/f{d}", .{ name, i }), .data = "x" });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/d/g", .{name}), .data = "y" });
        try tmp.dir.hardLink(try std.fmt.allocPrint(arena, "{s}/f0", .{name}), tmp.dir, try std.fmt.allocPrint(arena, "{s}/link", .{name}), io, .{});
        var kh: KeyHasher = .plain(name);
        const k = kh.final();
        const kl = try s.lockKey(arena, io, k, &never);
        defer kl.close(io);
        const l = try s.publish(arena, io, k, .fetch, try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, name }), .{ .log = "", .fc = "" });
        defer l.lock.close(io);
        try std.testing.expectEqual(@as(u64, 93), l.entries);
        // Deferred: renamed in pending, so nothing walked it for its sync.
        try std.testing.expectEqual(deferred, (try metaOf(arena, io, std.fs.path.dirname(l.fs).?)).pending != null);
    }
}

test "native store: a deferred publish is renamed in pending, this boot may use it, and settling makes it durable" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    var s = lazyStore(arena);
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    const dir = std.fs.path.dirname(l.fs).?;
    const log = s.sync_log.?;
    try std.testing.expect((try metaOf(arena, io, dir)).pending != null);
    try std.testing.expect(log.pending != null);
    // Used in this boot, from the page cache, before its data was synced.
    (try s.open(arena, io, k)).?.layer.lock.close(io);
    // The job's end: durable, the mark gone, the bytes counted again, no file left over.
    try s.settlePending(arena, io, null);
    try std.testing.expect(log.pending == null);
    const m = try metaOf(arena, io, dir);
    try std.testing.expect(m.pending == null);
    try std.testing.expectEqual(try treeBytes(arena, io, l.fs), m.bytes);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.fmt.allocPrint(arena, "store/layers/{s}/meta.new", .{hex(k)}), .{}));
    (try s.open(arena, io, k)).?.layer.lock.close(io);
    l.lock.close(io);
    // Again is nothing; and the whole entry still reads as it was published.
    try s.settlePending(arena, io, null);
    try std.testing.expect(!log.failed);
}

test "native store: a deferred layer with a directory its user cannot enter settles" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var s = lazyStore(arena);
    defer _ = linux.close(s.sync_fd.?);
    s.root = try std.fmt.allocPrint(arena, "{s}/store", .{root});
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var never: std.atomic.Value(bool) = .init(false);
    var fs: [2][]const u8 = undefined;
    // 0000 cannot be opened; what is in 0640 can be listed, not looked at.
    for ([_]u32{ 0, 0o640 }, &fs) |mode, *out| {
        const up = try std.fmt.allocPrint(arena, "{s}/up-{o}", .{ root, mode });
        try testTree(arena, io, up, &.{"d/sub/f"});
        const d = try std.fmt.allocPrintSentinel(arena, "{s}/d", .{up}, 0);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(d, mode)));
        var kh: KeyHasher = .plain(up);
        const k = kh.final();
        const kl = try s.lockKey(arena, io, k, &never);
        defer kl.close(io);
        // The second publish settles the first.
        const l = try s.publish(arena, io, k, .fetch, up, .{ .log = "", .fc = "" });
        l.lock.close(io);
        out.* = l.fs;
    }
    defer for (fs) |p| unlockForCleanup(arena, p);
    try s.settlePending(arena, io, null);
    try std.testing.expect(!s.sync_log.?.failed);
    for (fs, [_]u32{ 0, 0o640 }) |p, mode| {
        const m = try metaOf(arena, io, std.fs.path.dirname(p).?);
        try std.testing.expect(m.pending == null and m.bytes > 0);
        var st: linux.Statx = undefined;
        const d = try std.fmt.allocPrintSentinel(arena, "{s}/d", .{p}, 0);
        const rc = linux.statx(linux.AT.FDCWD, d, 0, stat_mask, &st);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        try std.testing.expectEqual(mode, st.mode & 0o7777);
    }
}

test "native store: a pending layer of another boot is refused and evicted, and one cut short is no durable layer" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    var s = lazyStore(arena);
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    l.lock.close(io);
    const dir = std.fs.path.dirname(l.fs).?;
    const meta_path = try join(arena, dir, "meta");
    const good = try std.Io.Dir.cwd().readFileAlloc(io, meta_path, arena, .limited(1024));
    // As a crash and a reboot leave it: the same meta naming a boot that has ended.
    var other = try arena.dupe(u8, good);
    const at = std.mem.indexOf(u8, other, pending_line).? + pending_line.len;
    other[at] = if (other[at] == '0') '1' else '0';
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_path, .data = other });
    try std.testing.expect(!try s.treeAsCounted(arena, io, dir));
    try std.testing.expect(try s.open(arena, io, k) == null);
    try tmp.dir.access(io, "store/layers", .{});
    try std.testing.expect(!isDir(dir));
    // The meta of a pending layer cut short at any length is never taken for a durable one's.
    for (0..good.len) |n| {
        const m = Meta.parse(good[0..n]) catch continue;
        try std.testing.expect(false or m.pending != null);
    }
    // A pending line that is not an id is a broken meta.
    try std.testing.expectError(error.BadMeta, Meta.parse("format " ++ store_format ++ "\npending abc\nkind step\nbytes 0\n"));
}

test "native store: the next publish settles the job's previous layer, and a failed settle evicts it and stops the job" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    var s = lazyStore(arena);
    // A quiet disk: past a few dozen entries a layer is synced with `syncfs`.
    s.sync_load = .{ .io_some = 0, .dirty_kib = 0 };
    const log = s.sync_log.?;
    const first, const l1 = try testLayer(arena, io, tmp, &s, "first");
    const first_dir = std.fs.path.dirname(l1.fs).?;
    try std.testing.expect((try metaOf(arena, io, first_dir)).pending != null);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var never: std.atomic.Value(bool) = .init(false);
    var second_key: KeyHasher = .plain("second");
    const second = second_key.final();
    try tmp.dir.createDirPath(io, "second");
    for (0..sync_choice.quiet_limit + 1) |i| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "second/g{d}", .{i}),
        .data = "",
    });
    const second_lock = try s.lockKey(arena, io, second, &never);
    defer second_lock.close(io);
    const l2 = try s.publish(arena, io, second, .fetch, try std.fmt.allocPrint(arena, "{s}/second", .{root}), .{ .log = "", .fc = "" });
    // Only the last is left.
    try std.testing.expect((try metaOf(arena, io, first_dir)).pending == null);
    try std.testing.expect((try metaOf(arena, io, std.fs.path.dirname(l2.fs).?)).pending != null);
    try std.testing.expectEqual(second, log.pending.?);
    l1.lock.close(io);
    // Its sync fails, on a descriptor that does: the next publish is refused before anything moves,
    // the job is marked, and the layer is evicted at its end.
    s.sync_fd = -1;
    var third_key: KeyHasher = .plain("third");
    const third = third_key.final();
    try tmp.dir.createDirPath(io, "third");
    try tmp.dir.writeFile(io, .{ .sub_path = "third/f", .data = "x" });
    const third_lock = try s.lockKey(arena, io, third, &never);
    defer third_lock.close(io);
    try std.testing.expectError(error.Sync, s.publish(arena, io, third, .fetch, try std.fmt.allocPrint(arena, "{s}/third", .{root}), .{ .log = "", .fc = "" }));
    try tmp.dir.access(io, "third/f", .{});
    try std.testing.expect(log.failed);
    try std.testing.expect(log.pending == null);
    l2.lock.close(io);
    s.dropUnsynced(arena, io);
    try std.testing.expect(try s.open(arena, io, second) == null);
    // `first` was made durable by a good `syncfs` before: not in doubt.
    (try s.open(arena, io, first)).?.layer.lock.close(io);
}

test "native store: another job gets a miss for a pending layer, and a layer whose settle failed is refused at once, held or not" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    var s = lazyStore(arena);
    const key, const l = try testLayer(arena, io, tmp, &s, "bad");
    const dir = std.fs.path.dirname(l.fs).?;
    // Another job of this boot: a miss, and the layer stays for its job to settle.
    const other: Store = .{ .root = s.root };
    try std.testing.expect(try other.open(arena, io, key) == null);
    try std.testing.expect((try metaOf(arena, io, dir)).pending != null);
    // Its own job holds it too, as a replayed step would.
    const held = (try s.open(arena, io, key)).?;
    // The settle fails (a failing descriptor stands for EIO).
    s.sync_fd = -1;
    try std.testing.expectError(error.Sync, s.settlePending(arena, io, null));
    // The job is told (`Backend.settleWarning`).
    try std.testing.expect(s.sync_log.?.settle_failed);
    // Refused now, though held: no lookup returns it, whoever holds it.
    const third: Store = .{ .root = s.root };
    try std.testing.expectError(error.Invalid, third.open(arena, io, key));
    try std.testing.expectError(error.Invalid, s.open(arena, io, key));
    // The holder keeps its tree.
    try tmp.dir.access(io, try std.fmt.allocPrint(arena, "store/layers/{s}/fs/f", .{hex(key)}), .{});
    held.layer.lock.close(io);
    l.lock.close(io);
    try std.testing.expect(try third.open(arena, io, key) == null);
}

/// Jobs of one store for the end-settle tests: each with its own log, its own descriptor opened
/// after the settle descriptor, and a pending layer it holds.
const EndJob = struct {
    s: Store,
    key: Key,
    layer: Layer,
    result: anyerror!void = {},

    fn make(arena: Allocator, io: std.Io, tmp: std.testing.TmpDir, root: []const u8, name: []const u8, window_ms: u32) !EndJob {
        const log = newSyncLog(arena).?;
        var s: Store = .{ .root = root, .sync_log = log, .defer_sync = true, .sync_load = .{}, .settle_window_ms = window_ms };
        s.sync_fd = syncCursor(arena, io, root, log, window_ms);
        const k, const l = try testLayer(arena, io, tmp, &s, name);
        try std.testing.expect(log.pending != null);
        return .{ .s = s, .key = k, .layer = l };
    }

    /// The job's end, on a thread of its own, after `delay_ms`.
    fn end(j: *EndJob, io: std.Io, delay_ms: u32) void {
        if (delay_ms > 0) io.sleep(.fromMilliseconds(delay_ms), .awake) catch |e| {
            j.result = e;
            return;
        };
        var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer a.deinit();
        j.result = j.s.settleEnd(a.allocator(), io, null);
    }

    fn durable(j: *const EndJob, arena: Allocator, io: std.Io) !bool {
        return (try metaOf(arena, io, std.fs.path.dirname(j.layer.fs).?)).pending == null;
    }

    fn close(j: *EndJob, io: std.Io) void {
        j.layer.lock.close(io);
        if (j.s.sync_fd) |fd| _ = linux.close(fd);
    }
};

/// The jobs' ends, each on its thread after its delay, all announced first (`announceSettle`).
fn endAll(io: std.Io, jobs: []EndJob, delays: []const u32) !void {
    for (jobs) |*j| j.s.announceSettle(io);
    var threads: [8]std.Thread = undefined;
    for (jobs, 0..) |*j, i| threads[i] = try std.Thread.spawn(.{}, EndJob.end, .{ j, io, delays[i] });
    for (threads[0..jobs.len]) |t| t.join();
}

fn endStore(arena: Allocator, io: std.Io, tmp: std.testing.TmpDir) ![]const u8 {
    const root = try std.fmt.allocPrint(arena, "{s}/store", .{try tmp.dir.realPathFileAlloc(io, ".", arena)});
    try prepare(arena, io, root, .{ .check_parents = false });
    return root;
}

test "native store: jobs ending together share one syncfs, and each one's last layer is durable" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    const root = try endStore(arena, io, tmp);
    var jobs: [4]EndJob = undefined;
    for (&jobs, 0..) |*j, i| j.* = try EndJob.make(arena, io, tmp, root, try std.fmt.allocPrint(arena, "j{d}", .{i}), 10_000);
    defer for (&jobs) |*j| j.close(io);
    const before = end_batch.syncs.load(.monotonic);
    // Their ends begin together and reach their settles at different times, within the window.
    try endAll(io, &jobs, &.{ 0, 5, 20, 40 });
    try std.testing.expectEqual(before + 1, end_batch.syncs.load(.monotonic));
    for (&jobs) |*j| {
        try j.result;
        try std.testing.expect(try j.durable(arena, io));
        try std.testing.expect(j.s.sync_log.?.pending == null and !j.s.sync_log.?.failed);
        try std.testing.expectEqual(@as(usize, 0), j.s.sync_log.?.since.items.len);
        // Durable: another job takes it now.
        const other: Store = .{ .root = root };
        (try other.open(arena, io, j.key)).?.layer.lock.close(io);
    }
}

test "native store: a failed shared syncfs poisons every job's layer, and a job's descriptor older than the failure is refused later too" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    const root = try endStore(arena, io, tmp);
    var jobs: [3]EndJob = undefined;
    for (&jobs, 0..) |*j, i| j.* = try EndJob.make(arena, io, tmp, root, try std.fmt.allocPrint(arena, "f{d}", .{i}), 10_000);
    defer for (&jobs) |*j| j.close(io);
    // Began before the failure, ends after it: its own descriptor would report that error.
    var late = try EndJob.make(arena, io, tmp, root, "late", 10_000);
    defer late.close(io);
    const before = end_batch.syncs.load(.monotonic);
    end_batch.test_errno = .IO;
    try endAll(io, &jobs, &.{ 0, 5, 10 });
    end_batch.test_errno = null;
    defer end_batch.failed_ns = 0;
    try std.testing.expectEqual(before + 1, end_batch.syncs.load(.monotonic));
    const other: Store = .{ .root = root };
    for (&jobs) |*j| {
        try std.testing.expectError(error.Sync, j.result);
        const l = j.s.sync_log.?;
        try std.testing.expect(l.failed and l.settle_failed and l.pending == null);
        // Poisoned at once, held or not, as `settlePending` does.
        try std.testing.expectError(error.Invalid, other.open(arena, io, j.key));
        try std.testing.expectError(error.Invalid, j.s.open(arena, io, j.key));
    }
    // The next batch's `syncfs` succeeds, and still the job whose descriptor took the error state
    // before the failure is refused.
    try endAll(io, (&late)[0..1], &.{0});
    try std.testing.expectError(error.Sync, late.result);
    try std.testing.expectError(error.Invalid, other.open(arena, io, late.key));
    // One that began after it is not.
    var fresh = try EndJob.make(arena, io, tmp, root, "fresh", 10_000);
    defer fresh.close(io);
    try endAll(io, (&fresh)[0..1], &.{0});
    try fresh.result;
    try std.testing.expect(try fresh.durable(arena, io));
}

test "native store: a job ending after the window starts a batch of its own, as does one past a running syncfs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    const root = try endStore(arena, io, tmp);
    var jobs: [2]EndJob = undefined;
    for (&jobs, 0..) |*j, i| j.* = try EndJob.make(arena, io, tmp, root, try std.fmt.allocPrint(arena, "w{d}", .{i}), 20);
    defer for (&jobs) |*j| j.close(io);
    const before = end_batch.syncs.load(.monotonic);
    // The second's end is announced but reaches its settle long after the first's window.
    try endAll(io, &jobs, &.{ 0, 500 });
    try std.testing.expectEqual(before + 2, end_batch.syncs.load(.monotonic));
    for (&jobs) |*j| {
        try j.result;
        try std.testing.expect(try j.durable(arena, io));
    }
    // A job ending alone waits for no window, and the window 0 is a job's own sync, as before.
    var alone = try EndJob.make(arena, io, tmp, root, "alone", 60_000);
    defer alone.close(io);
    const t = phases.now();
    try endAll(io, (&alone)[0..1], &.{0});
    try alone.result;
    try std.testing.expect(phases.now() -| t < 30 * std.time.ns_per_s);
    try std.testing.expectEqual(before + 3, end_batch.syncs.load(.monotonic));
    var own = try EndJob.make(arena, io, tmp, root, "own", 0);
    defer own.close(io);
    try endAll(io, (&own)[0..1], &.{0});
    try own.result;
    try std.testing.expect(try own.durable(arena, io));
    try std.testing.expectEqual(before + 3, end_batch.syncs.load(.monotonic));
    // A job whose descriptor is older than the settle descriptor settles on its own.
    var old = try EndJob.make(arena, io, tmp, root, "old", 10_000);
    defer old.close(io);
    old.s.sync_log.?.sampled_ns = 1;
    try endAll(io, (&old)[0..1], &.{0});
    try old.result;
    try std.testing.expect(try old.durable(arena, io));
    try std.testing.expectEqual(before + 3, end_batch.syncs.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), end_batch.ending);
}

test "native store: a job that announced its end and never settled does not hold a batch for longer than the window, and is withdrawn" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    const root = try endStore(arena, io, tmp);
    // A window of a minute is lowered to `max_settle_window_ms` by the batch itself.
    var jobs: [2]EndJob = undefined;
    for (&jobs, 0..) |*j, i| j.* = try EndJob.make(arena, io, tmp, root, try std.fmt.allocPrint(arena, "g{d}", .{i}), 60_000);
    defer for (&jobs) |*j| j.close(io);
    const ending_before = end_batch.ending;
    // The second announces and never comes (its teardown hung, or ended some other way).
    jobs[0].s.announceSettle(io);
    jobs[1].s.announceSettle(io);
    try std.testing.expectEqual(ending_before + 2, end_batch.ending);
    const t = phases.now();
    EndJob.end(&jobs[0], io, 0);
    const waited_ms = (phases.now() -| t) / std.time.ns_per_ms;
    try jobs[0].result;
    try std.testing.expect(try jobs[0].durable(arena, io));
    // It waited for the one that never came (a slow machine only waits longer), and then went on:
    // a batch that waited for it for good would hang here.
    try std.testing.expect(waited_ms >= max_settle_window_ms / 2);
    // The one that never came is still counted, until it is withdrawn, and withdrawing twice, or after
    // a settle, changes nothing.
    try std.testing.expectEqual(ending_before + 1, end_batch.ending);
    jobs[1].s.withdrawSettle(io);
    jobs[1].s.withdrawSettle(io);
    jobs[0].s.withdrawSettle(io);
    try std.testing.expectEqual(ending_before, end_batch.ending);
    // A withdrawn job settles on its own or with a batch, and leaves the count as it was.
    EndJob.end(&jobs[1], io, 0);
    try jobs[1].result;
    try std.testing.expect(try jobs[1].durable(arena, io));
    try std.testing.expectEqual(ending_before, end_batch.ending);
}

test "native store: with no window no settle descriptor is opened" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try endStore(arena, io, tmp);
    end_batch.mu.lockUncancelable(io);
    const was = end_batch.fd;
    end_batch.mu.unlock(io);
    const fd = syncCursor(arena, io, root, null, 0) orelse return error.SkipZigTest;
    defer _ = linux.close(fd);
    end_batch.mu.lockUncancelable(io);
    defer end_batch.mu.unlock(io);
    try std.testing.expectEqual(was, end_batch.fd);
}

test "native store: a job already failed poisons the pending layer it never settles" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    var s = lazyStore(arena);
    const key, const l = try testLayer(arena, io, tmp, &s, "up");
    // As after the note of the rename ran out of memory: failed, with a layer pending.
    s.sync_log.?.failed = true;
    try std.testing.expectError(error.Sync, s.settlePending(arena, io, null));
    try std.testing.expectError(error.Invalid, s.open(arena, io, key));
    l.lock.close(io);
    try std.testing.expect(try s.open(arena, io, key) == null);
}

test "native store: collect evicts a pending layer no job holds, a killed job's, and keeps a held one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    var s = lazyStore(arena);
    const key, const l = try testLayer(arena, io, tmp, &s, "up");
    const other: Store = .{ .root = s.root };
    other.collect(arena, io);
    try std.testing.expect(isDir(std.fs.path.dirname(l.fs).?));
    l.lock.close(io);
    other.collect(arena, io);
    try std.testing.expect(!isDir(std.fs.path.dirname(l.fs).?));
    try std.testing.expect(try other.open(arena, io, key) == null);
}

test "native store: a pending layer of another mount of this boot is refused, and no sync descriptor means no deferral" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const here = epochOf(io, ".") orelse return error.SkipZigTest;
    var s = lazyStore(arena);
    s.epoch = here;
    const key, const l = try testLayer(arena, io, tmp, &s, "up");
    l.lock.close(io);
    try std.testing.expect((try metaOf(arena, io, std.fs.path.dirname(l.fs).?)).pending != null);
    (try s.open(arena, io, key)).?.layer.lock.close(io);
    // The same boot, the store's filesystem mounted again.
    s.epoch = .{ .boot = here.boot, .mnt = here.mnt + 1 };
    try std.testing.expect(try s.open(arena, io, key) == null);
    // Without the job's descriptor a publish syncs before it renames.
    var t = lazyStore(arena);
    t.sync_fd = null;
    const key2, const l2 = try testLayer(arena, io, tmp, &t, "plain");
    l2.lock.close(io);
    try std.testing.expect((try metaOf(arena, io, try std.fmt.allocPrint(arena, "{s}/layers/{s}", .{ t.root, hex(key2) }))).pending == null);
}

test "native store: a publish without the setting syncs before it renames, as it did" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "", .sync_log = newSyncLog(arena) };
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    l.lock.close(io);
    try std.testing.expect((try metaOf(arena, io, std.fs.path.dirname(l.fs).?)).pending == null);
    try std.testing.expect(s.sync_log.?.pending == null);
    (try s.open(arena, io, k)).?.layer.lock.close(io);
}

test "native store: a publish's phases show the sync's parts, and syncfs only when it was taken" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}), .sync_load = .{} };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var never: std.atomic.Value(bool) = .init(false);
    var ph: phases.Phases = .{};
    for ([_]struct { name: []const u8, files: usize }{
        .{ .name = "under", .files = 3 },
        .{ .name = "over", .files = sync_tree_max + 1 },
    }) |c| {
        const dir = try std.fmt.allocPrint(arena, "{s}/up-{s}", .{ root, c.name });
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "up-{s}", .{c.name}));
        for (0..c.files) |i| try tmp.dir.writeFile(io, .{
            .sub_path = try std.fmt.allocPrint(arena, "up-{s}/f{d}", .{ c.name, i }),
            .data = "x",
        });
        var kh: KeyHasher = .plain(c.name);
        const k = kh.final();
        const kl = try s.lockKey(arena, io, k, &never);
        defer kl.close(io);
        const before = ph.mark();
        const l = try s.publishTimed(arena, io, k, .fetch, dir, .{ .log = "", .fc = "" }, &ph);
        l.lock.close(io);
        const line = try ph.text(arena, before, .steps);
        for ([_][]const u8{ "sync=", "sync_wb=", "sync_fsync=", "sync_meta=" }) |name| {
            try std.testing.expect(std.mem.indexOf(u8, line, name) != null);
        }
        const took = std.mem.indexOf(u8, line, "syncfs=") != null;
        try std.testing.expectEqual(c.files > sync_tree_max, took);
    }
}

test "native store: a checkout's size of entries is synced on its own, not with the whole disk" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "t/d");
    for (0..370) |i| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "t/d/f{d}", .{i}),
        .data = "x",
    });
    // A descriptor that fails: `syncfs` would refuse the publish, so it was not called.
    // Neither quiet nor busy: the limit is `sync_tree_max`.
    var s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}), .sync_fd = -1, .sync_load = .{} };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var kh: KeyHasher = .plain("checkout");
    const k = kh.final();
    var never: std.atomic.Value(bool) = .init(false);
    const kl = try s.lockKey(arena, io, k, &never);
    defer kl.close(io);
    const upper = try std.fmt.allocPrint(arena, "{s}/t", .{root});
    const l = try s.publish(arena, io, k, .fetch, upper, .{ .log = "", .fc = "" });
    l.lock.close(io);

    // The same on a quiet disk is past the limit of a few dozen: `syncfs`, which the descriptor refuses.
    s.sync_load = .{ .io_some = 0, .dirty_kib = 0 };
    try tmp.dir.createDirPath(io, "q");
    for (0..sync_choice.quiet_limit + 1) |i| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "q/f{d}", .{i}),
        .data = "x",
    });
    var qh: KeyHasher = .plain("quiet");
    const quiet = qh.final();
    const ql = try s.lockKey(arena, io, quiet, &never);
    defer ql.close(io);
    const q_upper = try std.fmt.allocPrint(arena, "{s}/q", .{root});
    try std.testing.expectError(error.Sync, s.publish(arena, io, quiet, .fetch, q_upper, .{ .log = "", .fc = "" }));

    // And on a busy disk 600 entries are synced file by file, which a failing descriptor never sees.
    const busy_log = newSyncLog(arena);
    s.sync_log = busy_log;
    s.sync_load = .{ .io_some = 2500 };
    for (sync_choice.quiet_limit + 1..600) |i| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "q/f{d}", .{i}),
        .data = "x",
    });
    const bl = try s.publish(arena, io, quiet, .fetch, q_upper, .{ .log = "", .fc = "" });
    bl.lock.close(io);
    try std.testing.expect(!busy_log.?.failed);
}

test "native store: a publish syncs the entry's own tree, and a file it cannot open falls back to the filesystem's" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // Nested directories, files with data and empty, a symlink and a fifo (never opened: one
    // would block), all synced.
    try tmp.dir.createDirPath(io, "t/a/b/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "t/a/b/c/f", .data = &@as([70000]u8, @splat('y')) });
    try tmp.dir.writeFile(io, .{ .sub_path = "t/empty", .data = "" });
    try tmp.dir.symLink(io, "a/b/c/f", "t/link", .{});
    const fifo = try std.fmt.allocPrint(arena, "{s}/t/a/fifo", .{root});
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(
        linux.AT.FDCWD,
        try arena.dupeSentinel(u8, fifo, 0),
        linux.S.IFIFO | 0o600,
        0,
    )));
    try testSync(arena, io, try std.fmt.allocPrint(arena, "{s}/t", .{root}));
    // A file nobody may read: the runner's root may open it anyway; its user may not, and then
    // the publish syncs the whole filesystem instead, and still publishes.
    try tmp.dir.writeFile(io, .{ .sub_path = "t/a/secret", .data = "s" });
    const secret = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/t/a/secret", .{root}), 0);
    _ = linux.chmod(secret, 0);
    if (testSync(arena, io, try std.fmt.allocPrint(arena, "{s}/t", .{root}))) |_| {
        try std.testing.expectEqual(@as(u32, 0), linux.geteuid());
    } else |e| try std.testing.expectEqual(error.Unreadable, e);
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}) };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var kh: KeyHasher = .plain("sync");
    const k = kh.final();
    var never: std.atomic.Value(bool) = .init(false);
    const kl = try s.lockKey(arena, io, k, &never);
    defer kl.close(io);
    const l = try s.publish(arena, io, k, .fetch, try std.fmt.allocPrint(arena, "{s}/t", .{root}), .{
        .log = "",
        .fc = "",
    });
    l.lock.close(io);
    const hit = (try s.open(arena, io, k)).?;
    hit.layer.lock.close(io);
    // The meta was written before the tree's fsyncs, and still counts what the tree takes.
    try std.testing.expectEqual(
        (try metaOf(arena, io, try s.layerDir(arena, k))).bytes,
        try treeBytes(arena, io, hit.layer.fs),
    );
    _ = linux.chmod(try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/a/secret", .{hit.layer.fs}), 0), 0o600);
}

/// `d` and `d/sub` under `base` back to 0700, in the order a walk needs, so a test's directory can be
/// removed by the user that made it.
fn unlockForCleanup(arena: Allocator, base: []const u8) void {
    for ([_][]const u8{ "d", "d/sub" }) |rel| {
        const at = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ base, rel }, 0) catch return;
        _ = linux.chmod(at, 0o700);
    }
}

test "native store: a tree with directories its user cannot enter (0640, 0000) publishes with its modes unchanged" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const tree = try std.fmt.allocPrint(arena, "{s}/t", .{root});
    try tmp.dir.createDirPath(io, "t/d/sub/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "t/d/f", .data = "f" });
    try tmp.dir.writeFile(io, .{ .sub_path = "t/d/sub/deep/g", .data = "g" });
    const modes = [_]struct { rel: []const u8, mode: u32 }{ .{ .rel = "d/sub", .mode = 0 }, .{ .rel = "d", .mode = 0o640 } };
    defer unlockForCleanup(arena, tree);
    // Inside out, as a user's `COPY --chmod` leaves them.
    for (modes) |m| {
        const at = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/{s}", .{ tree, m.rel }), 0);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(at, m.mode)));
    }
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}) };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var kh: KeyHasher = .plain("unenterable");
    const k = kh.final();
    var never: std.atomic.Value(bool) = .init(false);
    const kl = try s.lockKey(arena, io, k, &never);
    defer kl.close(io);
    const l = try s.publish(arena, io, k, .fetch, tree, .{ .log = "", .fc = "" });
    l.lock.close(io);
    const hit = (try s.open(arena, io, k)).?;
    hit.layer.lock.close(io);
    defer unlockForCleanup(arena, hit.layer.fs);
    // d/sub is beyond a path walk while d is 0640: d is looked at, then opened up to look at d/sub.
    for ([_]usize{ 1, 0 }) |at_mode| {
        const m = modes[at_mode];
        if (at_mode == 0) _ = linux.chmod(try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/d", .{hit.layer.fs}), 0), 0o700);
        var st: linux.Statx = undefined;
        const at = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/{s}", .{ hit.layer.fs, m.rel }), 0);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, at, 0, stat_mask, &st)));
        errdefer std.debug.print("{s}: mode {o}\n", .{ m.rel, st.mode & 0o7777 });
        try std.testing.expectEqual(m.mode, st.mode & 0o7777);
    }
    _ = linux.chmod(try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/d", .{hit.layer.fs}), 0), 0o640);
    var again: linux.Statx = undefined;
    const d0 = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/d", .{hit.layer.fs}), 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, d0, 0, stat_mask, &again)));
    try std.testing.expectEqual(@as(u32, 0o640), again.mode & 0o7777);
}

test "native store: digests of one tree walked together agree, and never change a mode (even where a directory cannot be entered)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "ok/a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "ok/a/b/f", .data = "f" });
    try tmp.dir.createDirPath(io, "locked/d");
    try tmp.dir.writeFile(io, .{ .sub_path = "locked/d/x", .data = "x" });
    const ok = try std.fmt.allocPrint(arena, "{s}/ok", .{root});
    const locked = try std.fmt.allocPrint(arena, "{s}/locked", .{root});
    const locked_d = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/d", .{locked}), 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked_d, 0o640)));
    defer _ = linux.chmod(locked_d, 0o700);
    const Walk = struct {
        fn run(path: []const u8, out: *[8]?Key) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            for (out) |*o| o.* = treeDigest(ar.allocator(), std.testing.io, path, .content, .{}) catch null;
        }
    };
    var r: [4][8]?Key = undefined;
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Walk.run, .{ if (i % 2 == 0) ok else locked, &r[i] });
    for (threads) |t| t.join();
    for (r[0]) |d| try std.testing.expect(d != null);
    for (r[0], r[2]) |x, y| try std.testing.expectEqual(x.?, y.?);
    // The unenterable tree has no digest (for a user; root enters it), and its directory is as it was.
    for (r[1]) |d| try std.testing.expectEqual(linux.geteuid() == 0, d != null);
    var st: linux.Statx = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, locked_d, 0, stat_mask, &st)));
    try std.testing.expectEqual(@as(u32, 0o640), st.mode & 0o7777);
}

test "native store: a published layer is found and held; eviction keeps under the cap, never a held one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}), .max_bytes = 0 };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var keys: [3]Key = undefined;
    var held: [3]?Layer = .{ null, null, null };
    defer for (held) |h| if (h) |l| l.lock.close(io);
    for (&keys, 0..) |*k, i| {
        var kh: KeyHasher = .plain("test");
        kh.int(i);
        k.* = kh.final();
        try std.testing.expect(try s.open(arena, io, k.*) == null);
        const upper = try std.fmt.allocPrint(arena, "{s}/up{d}", .{ root, i });
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "up{d}/d", .{i}));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "up{d}/d/f", .{i}), .data = &@as([5000]u8, @splat('x')) });
        var never: std.atomic.Value(bool) = .init(false);
        const kl = try s.lockKey(arena, io, k.*, &never);
        defer kl.close(io);
        const l = try s.publish(arena, io, k.*, .step, upper, .{ .log = "the log\n", .fc = "::zig-file-command::ran\nj1\n" });
        // The upper moved in.
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.fmt.allocPrint(arena, "up{d}", .{i}), .{}));
        held[i] = l;
        const hit = (try s.open(arena, io, k.*)).?;
        hit.layer.lock.close(io);
        try std.testing.expectEqualStrings("the log\n", hit.rec.log);
        try std.testing.expectEqualStrings("::zig-file-command::ran\nj1\n", hit.rec.fc);
    }
    // Over the cap (0), but every layer is held: nothing goes.
    s.collect(arena, io);
    for (keys) |k| {
        const h = (try s.open(arena, io, k)).?;
        h.layer.lock.close(io);
    }
    // Let the first two go: they are evicted, the held one stays, and a new open misses.
    for (held[0..2]) |*h| {
        h.*.?.lock.close(io);
        h.* = null;
    }
    s.collect(arena, io);
    try std.testing.expect(try s.open(arena, io, keys[0]) == null);
    try std.testing.expect(try s.open(arena, io, keys[1]) == null);
    const kept = (try s.open(arena, io, keys[2])).?.layer;
    kept.lock.close(io);
    // Its digest, kept once computed, is the tree's.
    const d1 = try s.layerDigest(arena, io, keys[2], .host);
    const d2 = try s.layerDigest(arena, io, keys[2], .host);
    try std.testing.expectEqualSlices(u8, &d1, &d2);
    try std.testing.expectEqualSlices(u8, &d1, &try treeDigest(arena, io, kept.fs, .content, .host));
    // The key locks of steps no longer running were dropped.
    var kd = try tmp.dir.openDir(io, "store/keys", .{ .iterate = true });
    defer kd.close(io);
    var it = kd.iterate();
    try std.testing.expect(try it.next(io) == null);
}

test "native store: a key's lock: a second taker waits, and a stop ends its wait" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = root };
    try prepare(arena, io, root, .{ .check_parents = false });
    var kh: KeyHasher = .plain("test");
    const k = kh.final();
    var never: std.atomic.Value(bool) = .init(false);
    const first = try s.lockKey(arena, io, k, &never);
    var stop: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Stopped, s.lockKey(arena, io, k, &stop));
    first.close(io);
    const second = try s.lockKey(arena, io, k, &never);
    second.close(io);
}

test "native store: a key's lock: the waiting task's cancel ends its wait" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = root };
    try prepare(arena, io, root, .{ .check_parents = false });
    var kh: KeyHasher = .plain("test");
    const k = kh.final();
    var never: std.atomic.Value(bool) = .init(false);
    const first = try s.lockKey(arena, io, k, &never);
    defer first.close(io);
    // Its own arena: the waiter allocates while this thread does not.
    var wa: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer wa.deinit();
    var waiter = try io.concurrent(lockKey, .{ s, wa.allocator(), io, k, &never });
    try std.testing.expectError(error.Canceled, waiter.cancel(io));
}

test "native store: a key's preimage is the model's: tag, parent, script, then the stable env counted" {
    // The vector `volatile-absent` (native/testdata/step_keys.tsv): GITHUB_RUN_ID is volatile, so
    // the env counts 2.
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // `init(.step)`, with the bytes seen from the tag on.
    var k: KeyHasher = .{ .h = .init(.{}), .bytes = &w };
    k.int(@backingInt(Tag.step));
    const Binding = struct { name: []const u8, value: []const u8 };
    k.core(@splat(0), ": step 1\nmake test", &[_]Binding{
        .{ .name = "PATH", .value = "/usr/bin:/bin" },
        .{ .name = "GITHUB_RUN_ID", .value = "123" },
        .{ .name = "HOME", .value = "/root" },
    });
    const want_hex = "01000000000000002000000000000000000000000000000000000000000000000000000000000000" ++
        "000000000000000012000000000000003a207374657020310a6d616b652074657374020000000000" ++
        "00000400000000000000504154480d000000000000002f7573722f62696e3a2f62696e0400000000" ++
        "000000484f4d4505000000000000002f726f6f74";
    var want: [want_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, want_hex);
    try std.testing.expectEqualSlices(u8, &want, w.buffered());
    var plain: [32]u8 = undefined;
    Sha256.hash(&want, &plain, .{});
    try std.testing.expectEqualSlices(u8, &plain, &k.final());
}

test "native store: a digest sees ids as the job's namespace does, never the host's" {
    try std.testing.expectEqual(@as(u32, 0), (Ids{ .base = 1000, .count = 1 }).inside(1000));
    try std.testing.expectEqual(@as(u32, 65534), (Ids{ .base = 1000, .count = 1 }).inside(0));
    try std.testing.expectEqual(@as(u32, 1001), (Ids{ .base = 1_900_000_000, .count = 65536 }).inside(1_900_001_001));
    try std.testing.expectEqual(@as(u32, 65534), (Ids{ .base = 1_900_000_000, .count = 65536 }).inside(1_900_065_536));
}

test "native store: made the runner's alone, refused under a directory another user can change" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    // Under /tmp (root's, sticky), not the checkout, whose directories a non-root user owns.
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const t = try std.fmt.allocPrint(arena, "/tmp/zig-runner-store-test-{s}", .{&std.fmt.bytesToHex(raw, .lower)});
    try cwd.createDirPath(io, t);
    defer cwd.deleteTree(io, t) catch {};
    _ = linux.chmod(try arena.dupeSentinel(u8, t, 0), 0o755);
    const me = linux.geteuid();
    const store = try std.fmt.allocPrint(arena, "{s}/a/store", .{t});
    const a_dir = try std.fmt.allocPrintSentinel(arena, "{s}/a", .{t}, 0);
    try cwd.createDirPath(io, store);
    _ = linux.chmod(a_dir, 0o755);
    // A store the runner made, in directories that are root's or its own: made 0700, and its own.
    _ = linux.chmod(try arena.dupeSentinel(u8, store, 0), 0o755);
    if (me == 0) _ = linux.chown(try arena.dupeSentinel(u8, store, 0), 1234, 1234);
    if (try secure(arena, io, store, .{})) |why| {
        std.debug.print("{s}\n", .{why});
        return error.TestUnexpectedResult;
    }
    var st: linux.Statx = undefined;
    _ = linux.statx(linux.AT.FDCWD, try arena.dupeSentinel(u8, store, 0), 0, .{ .UID = true, .MODE = true }, &st);
    try std.testing.expectEqual(me, st.uid);
    try std.testing.expectEqual(@as(u32, 0o700), st.mode & 0o7777);
    // A directory above it anyone can write: refused; with the sticky bit, as /tmp has: not.
    _ = linux.chmod(a_dir, 0o777);
    const why = (try secure(arena, io, store, .{})).?;
    try std.testing.expect(std.mem.indexOf(u8, why, "without the sticky bit") != null);
    _ = linux.chmod(a_dir, 0o1777);
    try std.testing.expect(try unsafeParents(arena, io, store, me) == null);
    // Reached through a symlink: the directories it resolves to are checked too.
    _ = linux.chmod(a_dir, 0o777);
    const link = try std.fmt.allocPrint(arena, "{s}/link", .{t});
    try cwd.symLink(io, "a", link, .{});
    try std.testing.expect(try unsafeParents(arena, io, try std.fmt.allocPrint(arena, "{s}/store", .{link}), me) != null);
    _ = linux.chmod(a_dir, 0o755);
    // The store itself a symlink: refused.
    try std.testing.expect(try secure(arena, io, link, .{}) != null);
    // As root: a directory above it another user owns.
    if (me == 0) {
        _ = linux.chown(a_dir, 1234, 1234);
        const other = (try unsafeParents(arena, io, store, me)).?;
        try std.testing.expect(std.mem.indexOf(u8, other, "owned by uid 1234") != null);
    }
}

test "native store: the directories made above it are not group-writable under a umask of 002" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const t = try std.fmt.allocPrint(arena, "/tmp/zig-runner-store-umask-{s}", .{
        &std.fmt.bytesToHex(raw, .lower),
    });
    try cwd.createDirPath(io, t);
    defer cwd.deleteTree(io, t) catch {};
    _ = linux.chmod(try arena.dupeSentinel(u8, t, 0), 0o755);
    // Ubuntu's umask for a user: what a rootless runner's first start made ~/.cache/zig-runner
    // with (mode 775), and then refused as a parent another user could write.
    const old = linux.syscall1(.umask, 0o002);
    defer _ = linux.syscall1(.umask, old);
    const store = try std.fmt.allocPrint(arena, "{s}/made/by/runner/native", .{t});
    if (try secure(arena, io, store, .{})) |why| {
        std.debug.print("{s}\n", .{why});
        return error.TestUnexpectedResult;
    }
    for ([_][]const u8{ "made", "made/by", "made/by/runner", "made/by/runner/native/layers" }) |d| {
        var st: linux.Statx = undefined;
        const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ t, d }, 0);
        _ = linux.statx(linux.AT.FDCWD, path, 0, .{ .MODE = true }, &st);
        try std.testing.expectEqual(@as(u32, 0o755), st.mode & 0o7777);
    }
}

test "native store: a layer shifted to canonical ids: owners, set-id bits, links, capabilities, ACLs, its digest" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const slot: Ids = .{ .base = 1_900_131_072, .count = 65536 };
    // Capabilities: a v3's root id is a host id; the job's root's become a v2, another of its ids
    // is shifted, one outside the range drops them.
    var v3: [24]u8 = @splat(0);
    std.mem.writeInt(u32, v3[0..4], 0x03000001, .little);
    std.mem.writeInt(u32, v3[4..8], 1 << 10, .little);
    std.mem.writeInt(u32, v3[20..24], slot.base, .little);
    const as_v2 = (try unshiftCap(arena, &v3, slot)).?;
    try std.testing.expectEqual(@as(usize, 20), as_v2.len);
    try std.testing.expectEqual(@as(u32, 0x02000001), std.mem.readInt(u32, as_v2[0..4], .little));
    try std.testing.expectEqualSlices(u8, v3[4..20], as_v2[4..20]);
    std.mem.writeInt(u32, v3[20..24], slot.base + 1001, .little);
    try std.testing.expectEqual(@as(u32, 1001), std.mem.readInt(u32, (try unshiftCap(arena, &v3, slot)).?[20..24], .little));
    std.mem.writeInt(u32, v3[20..24], 0, .little);
    try std.testing.expect(try unshiftCap(arena, &v3, slot) == null);
    try std.testing.expectEqualSlices(u8, as_v2, (try unshiftCap(arena, as_v2, slot)).?);
    // ACLs: named users' and groups' ids shifted, the rest (ACL_UNDEFINED_ID) as they were.
    var acl: [4 + 3 * 8]u8 = @splat(0);
    std.mem.writeInt(u32, acl[0..4], 2, .little);
    const entries = [_][2]u32{ .{ 0x01, 0xffffffff }, .{ 0x02, slot.base + 1001 }, .{ 0x08, 7 } };
    for (entries, 0..) |e, i| {
        std.mem.writeInt(u16, acl[4 + i * 8 ..][0..2], @intCast(e[0]), .little);
        std.mem.writeInt(u32, acl[8 + i * 8 ..][0..4], e[1], .little);
    }
    unshiftAcl(&acl, slot);
    try std.testing.expectEqual(@as(u32, 0xffffffff), std.mem.readInt(u32, acl[8..12], .little));
    try std.testing.expectEqual(@as(u32, 1001), std.mem.readInt(u32, acl[16..20], .little));
    try std.testing.expectEqual(@as(u32, 65534), std.mem.readInt(u32, acl[24..28], .little));

    // A tree as a step in that slot leaves it; changing owners needs the host's root.
    if (linux.geteuid() != 0) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const setup = try std.fmt.allocPrint(arena,
        \\set -e
        \\cd '{s}' && mkdir -p up/d
        \\echo x > up/d/mine && chown {d}:{d} up/d/mine
        \\cp /bin/true up/suid && chown {d}:{d} up/suid && chmod 4755 up/suid
        \\echo y > up/stranger && chown 12345:0 up/stranger
        \\ln up/d/mine up/twice
        \\ln -s d/mine up/link && chown -h {d}:{d} up/link
        \\chown {d}:{d} up up/d && chmod 2775 up/d
    , .{
        root,
        slot.base + 1001,
        slot.base + 1001,
        slot.base,
        slot.base,
        slot.base + 1001,
        slot.base + 1001,
        slot.base,
        slot.base,
    });
    const made = try std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", setup } });
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
    const up = try std.fmt.allocPrint(arena, "{s}/up", .{root});
    const before = try treeDigest(arena, io, up, .content, slot);
    // A v3 for the slot's root, as a step's `setcap` leaves it (its digest aside: a capability's
    // root id is a host id, digested raw).
    const suid = try std.fmt.allocPrintSentinel(arena, "{s}/suid", .{up}, 0);
    std.mem.writeInt(u32, v3[20..24], slot.base, .little);
    const capped = linux.errno(linux.lsetxattr(suid, cap_xattr, &v3, v3.len, 0)) == .SUCCESS;
    try unshift(arena, io, up, slot);
    // As the job's namespace saw them, now on disk.
    const want = [_]struct { []const u8, u32, u32 }{
        .{ "", 0, 0o755 },         .{ "d", 0, 0o2775 },    .{ "d/mine", 1001, 0o644 },
        .{ "twice", 1001, 0o644 }, .{ "suid", 0, 0o4755 }, .{ "stranger", 65534, 0o644 },
        .{ "link", 1001, 0o777 },
    };
    for (want) |w| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ up, w[0] }, 0);
        var st: linux.Statx = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true, .MODE = true }, &st));
        std.testing.expectEqual(w[1], st.uid) catch |e| {
            std.debug.print("{s}: uid {d}\n", .{ w[0], st.uid });
            return e;
        };
        if (st.mode & linux.S.IFMT != linux.S.IFLNK) try std.testing.expectEqual(w[2], st.mode & 0o7777);
    }
    if (capped) {
        var got: [64]u8 = undefined;
        const n = linux.lgetxattr(suid, cap_xattr, &got, got.len);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(n));
        try std.testing.expectEqualSlices(u8, as_v2, got[0..n]);
        _ = linux.lremovexattr(suid, cap_xattr);
    }
    // Its digest: the same tree as the namespace sees it, whichever ids it has on disk.
    const after = try treeDigest(arena, io, up, .content, .{ .base = 0, .count = 65536 });
    try std.testing.expectEqualSlices(u8, &before, &after);
}

/// For tests: `path`'s ctime.
pub fn testCtime(path: [:0]const u8) !linux.timespec {
    var st: linux.Statx = undefined;
    const mask: linux.STATX = .{ .CTIME = true };
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, mask, &st)) != .SUCCESS)
        return error.Unexpected;
    return .{ .sec = st.ctime.sec, .nsec = st.ctime.nsec };
}

/// For tests that change a file and need its ctime to show it: does `change` to `path`, and again
/// (1 ms apart, at most 5000 times) until the ctime is no longer `was`. Before Linux 6.13 a ctime
/// moves only with the clock tick, a few ms, so a change right after another may leave it as it
/// was (Debian 13's 6.12 did); the runner compares ctimes jobs apart, never that close.
pub fn testChangeUntilCtimeMoves(path: [:0]const u8, was: linux.timespec, change: *const fn ([:0]const u8) anyerror!void) !void {
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        try change(path);
        const now = try testCtime(path);
        if (now.sec != was.sec or now.nsec != was.nsec) return;
        if (tries == 5000) return error.CtimeNeverMoved;
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
    }
}

test "native store: the rootfs's fingerprint changes when the rootfs is changed in place" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "rootfs/usr/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "rootfs/usr/bin/tool", .data = "v1" });
    const rootfs = try tmp.dir.realPathFileAlloc(io, "rootfs", arena);
    const first = try rootfsFingerprint(arena, io, rootfs, "");
    try std.testing.expectEqualSlices(u8, &first, &try rootfsFingerprint(arena, io, rootfs, ""));
    // Provisioned again in place, as `tar -x` over it does: same size, mtime set back. The ctime
    // moved, but only a new walk sees it; the stamp, touched after, makes the next job walk.
    try tmp.dir.writeFile(io, .{ .sub_path = "rootfs/usr/bin/tool", .data = "v2" });
    const tool = try std.fmt.allocPrintSentinel(arena, "{s}/usr/bin/tool", .{rootfs}, 0);
    const t = [2]linux.timespec{ .{ .sec = 1, .nsec = 0 }, .{ .sec = 1, .nsec = 0 } };
    _ = linux.utimensat(linux.AT.FDCWD, tool, &t, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "rootfs/" ++ rootfs_stamp, .data = "" });
    const second = try rootfsFingerprint(arena, io, rootfs, "");
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
    // A walk sees an in-place change by its ctime even with the stamp untouched, as at a
    // restart, when nothing is kept.
    const again = struct {
        fn f(path: [:0]const u8) anyerror!void {
            const t1 = [2]linux.timespec{ .{ .sec = 1, .nsec = 0 }, .{ .sec = 1, .nsec = 0 } };
            _ = linux.utimensat(linux.AT.FDCWD, path, &t1, 0);
        }
    }.f;
    try testChangeUntilCtimeMoves(tool, try testCtime(tool), again);
    fp_len = 0;
    const third = try rootfsFingerprint(arena, io, rootfs, "");
    try std.testing.expect(!std.mem.eql(u8, &second, &third));
}

test "native store: a record that cannot be replayed is refused, and a broken entry is evicted" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}) };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    try tmp.dir.createDirPath(io, "up");
    const upper = try std.fmt.allocPrint(arena, "{s}/up", .{root});
    var kh: KeyHasher = .plain("test");
    const k = kh.final();
    const ran = "::zig-file-command::ran\nj1\n";
    // Refused without the key's lock, which `collect` would take for a dead publisher's.
    try std.testing.expectError(error.KeyNotLocked, s.publish(arena, io, k, .base, upper, .{ .log = "", .fc = "" }));
    try tmp.dir.access(io, "up", .{});
    var never: std.atomic.Value(bool) = .init(false);
    const kl = try s.lockKey(arena, io, k, &never);
    defer kl.close(io);
    // Refused, and the upper left where it was: a step's file commands without their ran marker
    // or empty, a base's with any, and file commands past the limit.
    const big = try arena.alloc(u8, max_record_bytes + 1);
    @memset(big, 'x');
    const refused = [_]struct { Kind, Record }{
        .{ .step, .{ .log = "", .fc = "::zig-file-command::env 4\nA=1\n\n" } },
        .{ .step, .{ .log = "", .fc = "" } },
        .{ .base, .{ .log = "", .fc = ran } },
        .{ .step, .{ .log = "", .fc = big } },
    };
    for (refused) |r| {
        try std.testing.expect(std.meta.isError(s.publish(arena, io, k, r[0], upper, r[1])));
        try tmp.dir.access(io, "up", .{});
    }
    // A base's empty record is whole.
    const base = try s.publish(arena, io, k, .base, upper, .{ .log = "", .fc = "" });
    base.lock.close(io);
    (try s.open(arena, io, k)).?.layer.lock.close(io);

    // A step's entry whose log was cut short afterwards: a miss, and evicted, so it can be
    // published again.
    var kh2: KeyHasher = .plain("test 2");
    const k2 = kh2.final();
    const kl2 = try s.lockKey(arena, io, k2, &never);
    defer kl2.close(io);
    try tmp.dir.createDirPath(io, "up2");
    const up2 = try std.fmt.allocPrint(arena, "{s}/up2", .{root});
    const l = try s.publish(arena, io, k2, .step, up2, .{ .log = "a whole log\n", .fc = ran });
    l.lock.close(io);
    const log_path = try std.fmt.allocPrint(arena, "store/layers/{s}/log", .{&hex(k2)});
    try tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = "a who" });
    try std.testing.expect(try s.open(arena, io, k2) == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, log_path, .{}));
    // `collect` removes one too, by its lengths, without reading it.
    try tmp.dir.createDirPath(io, "up3");
    const up3 = try std.fmt.allocPrint(arena, "{s}/up3", .{root});
    (try s.publish(arena, io, k2, .step, up3, .{ .log = "a whole log\n", .fc = ran })).lock.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = "a who" });
    s.collect(arena, io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, log_path, .{}));
}

test "native store: an eviction whose entry went meanwhile leaves the one published since" {
    // `collect` opened an entry's lock
    // file to evict it; another runner, finding the entry broken, evicted it first, and a job published the
    // key again and held it; `collect`'s LOCK_EX on the old, unlinked lock file succeeded, and its
    // rename by name took the new entry from under the job.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}) };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var kh: KeyHasher = .plain("test");
    const k = kh.final();
    // Each publish under the key's lock, as `publish` requires.
    var never: std.atomic.Value(bool) = .init(false);
    const kl = try s.lockKey(arena, io, k, &never);
    defer kl.close(io);
    try tmp.dir.createDirPath(io, "up1");
    const up1 = try std.fmt.allocPrint(arena, "{s}/up1", .{root});
    (try s.publish(arena, io, k, .base, up1, .{ .log = "", .fc = "" })).lock.close(io);
    const lock_path = try std.fmt.allocPrint(arena, "{s}/layers/{s}/lock", .{ s.root, &hex(k) });
    // `collect`'s eviction has the first entry's lock file open.
    const stale = try std.Io.Dir.cwd().openFile(io, lock_path, .{});
    defer stale.close(io);
    // Another runner evicts it, and a job publishes the key again and holds it until it ends.
    try std.testing.expect(s.evict(arena, io, &hex(k)));
    try tmp.dir.createDirPath(io, "up2");
    const up2 = try std.fmt.allocPrint(arena, "{s}/up2", .{root});
    const held = try s.publish(arena, io, k, .base, up2, .{ .log = "", .fc = "" });
    defer held.lock.close(io);
    // The old lock file is unlinked and free: the eviction must not take the new entry.
    try std.testing.expect(!s.evictOpened(arena, io, &hex(k), stale));
    try std.Io.Dir.cwd().access(io, held.fs, .{});
    const hit = (try s.open(arena, io, k)).?;
    hit.layer.lock.close(io);
}

test "native store: a tree's walk has no depth limit, and fails closed on what it cannot read" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 300 levels, past the old limit of 256, with a file at the bottom and the deepest
    // directories taken every permission from.
    var rel: std.ArrayList(u8) = .empty;
    try rel.appendSlice(arena, "deep");
    for (0..300) |_| try rel.appendSlice(arena, "/d");
    try tmp.dir.createDirPath(io, rel.items);
    try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/f", .{rel.items}),
        .data = &@as([8192]u8, @splat('x')),
    });
    const deep = try tmp.dir.realPathFileAlloc(io, "deep", arena);
    try std.testing.expect(try treeBytes(arena, io, deep) >= 8192);
    // Rootless, a directory it cannot open fails the count (root reads it anyway).
    const bottom = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{
        try tmp.dir.realPathFileAlloc(io, ".", arena),
        rel.items,
    }, 0);
    _ = linux.chmod(bottom, 0);
    if (linux.geteuid() != 0) try std.testing.expect(std.meta.isError(treeBytes(arena, io, deep)));
    // Removed whole all the same.
    removeTree(arena, io, deep);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "deep", .{}));
}

/// A store under `tmp`, and a step's layer published in it under `key` (held: the caller closes
/// it), with a 5000-byte file in its tree.
pub fn testLayer(arena: Allocator, io: std.Io, tmp: std.testing.TmpDir, s: *Store, name: []const u8) !struct { Key, Layer } {
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    if (s.root.len == 0) {
        s.root = try std.fmt.allocPrint(arena, "{s}/store", .{root});
        try prepare(arena, io, s.root, .{ .check_parents = false });
    }
    var kh: KeyHasher = .plain(name);
    const k = kh.final();
    try tmp.dir.createDirPath(io, name);
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/f", .{name}), .data = &@as([5000]u8, @splat('x')) });
    const upper = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, name });
    var never: std.atomic.Value(bool) = .init(false);
    const kl = try s.lockKey(arena, io, k, &never);
    defer kl.close(io);
    const l = try s.publish(arena, io, k, .step, upper, .{ .log = "a log\n", .fc = "::zig-file-command::ran\nj1\n" });
    return .{ k, l };
}

test "native store: collect keeps a whole layer no job holds while the store is at or under its cap" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    const bytes = accounted(try metaOf(arena, io, std.fs.path.dirname(l.fs).?));
    l.lock.close(io);
    // Exactly at the cap: nothing goes.
    s.max_bytes = bytes;
    s.collect(arena, io);
    (try s.open(arena, io, k)).?.layer.lock.close(io);
    // A byte under it: the layer goes, since no job holds it.
    s.max_bytes = bytes - 1;
    s.collect(arena, io);
    try std.testing.expect(try s.open(arena, io, k) == null);
}

test "native store: over its cap, collect evicts the least recently used layers until it fits, no more" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    var keys: [3]Key = undefined;
    var bytes: u64 = 0;
    for (&keys, [_][]const u8{ "up0", "up1", "up2" }) |*k, name| {
        k.*, const l = try testLayer(arena, io, tmp, &s, name);
        bytes = accounted(try metaOf(arena, io, std.fs.path.dirname(l.fs).?));
        l.lock.close(io);
    }
    // Used in the order 1, 0, 2 (an open is a use): room for two, so 1 goes, and only 1.
    for ([_]usize{ 1, 0, 2 }) |i| {
        (try s.open(arena, io, keys[i])).?.layer.lock.close(io);
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    s.max_bytes = 2 * bytes;
    s.collect(arena, io);
    try std.testing.expect(try s.open(arena, io, keys[1]) == null);
    (try s.open(arena, io, keys[0])).?.layer.lock.close(io);
    (try s.open(arena, io, keys[2])).?.layer.lock.close(io);
}

test "native eviction: over its cap, a chain loses its newest layer first, and the floor still frees all" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    // A job's chain, base to leaf, each held until its end as `Backend.chain` does.
    var keys: [3]Key = undefined;
    var locks: [3]std.Io.File = undefined;
    var bytes: u64 = 0;
    for (&keys, &locks, [_][]const u8{ "base", "mid", "leaf" }) |*k, *lock, name| {
        k.*, const l = try testLayer(arena, io, tmp, &s, name);
        lock.* = l.lock;
        bytes = accounted(try metaOf(arena, io, std.fs.path.dirname(l.fs).?));
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    // As published, the ancestors are the least recently used, and would go first.
    touchChain(io, &locks);
    for (locks) |l| l.close(io);
    // Room for two: the leaf goes, not the base or the layer between. A leaf is a diff over its
    // parents, so a parent kept without the leaf still serves every job up to the leaf's step.
    s.max_bytes = 2 * bytes;
    s.collect(arena, io);
    try std.testing.expect(try s.open(arena, io, keys[2]) == null);
    (try s.open(arena, io, keys[0])).?.layer.lock.close(io);
    (try s.open(arena, io, keys[1])).?.layer.lock.close(io);
    // The order is no shield: past the cap it goes on, ancestors and all, to nothing.
    s.max_bytes = 0;
    s.collect(arena, io);
    for (keys[0..2]) |k| try std.testing.expect(try s.open(arena, io, k) == null);
}

test "native store: a layer counts its record and its own files, not only its tree" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    const tree = try treeBytes(arena, io, l.fs);
    l.lock.close(io);
    s.max_bytes = tree + entry_overhead;
    s.collect(arena, io);
    try std.testing.expect(try s.open(arena, io, k) == null);
}

test "native store: under the disk's floor a layer goes though the store is under its cap and it was just used, not one a job holds" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    const old, const l0 = try testLayer(arena, io, tmp, &s, "up0");
    const lock = try arena.dupeSentinel(u8, try join(arena, std.fs.path.dirname(l0.fs).?, "lock"), 0);
    l0.lock.close(io);
    const new, const l1 = try testLayer(arena, io, tmp, &s, "up1");
    l1.lock.close(io);
    // Held by a running job, and the least recently used of all.
    const held, const l2 = try testLayer(arena, io, tmp, &s, "up2");
    defer l2.lock.close(io);
    const t = [2]linux.timespec{ .{ .sec = 1, .nsec = 0 }, .{ .sec = 1, .nsec = 0 } };
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, lock, &t, 0)));
    const held_lock = try arena.dupeSentinel(u8, try join(arena, std.fs.path.dirname(l2.fs).?, "lock"), 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, held_lock, &t, 0)));
    // A floor no disk meets.
    s.limits.min_free_pct = 100;
    s.collect(arena, io);
    try std.testing.expect(try s.open(arena, io, old) == null);
    try std.testing.expect(try s.open(arena, io, new) == null);
    (try s.open(arena, io, held)).?.layer.lock.close(io);
    try std.testing.expectEqual(@as(usize, 1), (try layerNames(arena, io, s)).len);
}

test "native store: under the disk's floor a pass takes what its budget allows of the layers" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    const t = [2]linux.timespec{ .{ .sec = 1, .nsec = 0 }, .{ .sec = 1, .nsec = 0 } };
    for (0..20) |i| {
        _, const l = try testLayer(arena, io, tmp, &s, try std.fmt.allocPrint(arena, "up{d}", .{i}));
        const lock = try arena.dupeSentinel(u8, try join(arena, std.fs.path.dirname(l.fs).?, "lock"), 0);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, lock, &t, 0)));
        l.lock.close(io);
    }
    s.limits.min_free_pct = 100;
    s.limits.budget_ms = 0;
    s.collect(arena, io);
    var left: usize = 0;
    var d = try std.Io.Dir.cwd().openDir(io, try join(arena, s.root, "layers"), .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |_| left += 1;
    try std.testing.expectEqual(@as(usize, 19), left);
}

/// What `layers/` holds, names only.
pub fn layerNames(arena: Allocator, io: std.Io, s: Store) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var d = try std.Io.Dir.cwd().openDir(io, try join(arena, s.root, "layers"), .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| try names.append(arena, try arena.dupe(u8, e.name));
    return names.items;
}

test "native store: an evicted layer is gone to every lookup at once, its tree deleted after by the reaper" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "", .defer_delete = true };
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    l.lock.close(io);
    s.max_bytes = 0;
    reaper.test_hold.store(true, .release);
    defer reaper.test_hold.store(false, .release);
    s.collect(arena, io);
    // The key finds nothing, though the tree is still on the disk under its dead name.
    try std.testing.expect(try s.open(arena, io, k) == null);
    try std.testing.expect(reaper.pending(io));
    const held = try layerNames(arena, io, s);
    try std.testing.expectEqual(@as(usize, 1), held.len);
    try std.testing.expect(std.mem.startsWith(u8, held[0], ".dead-"));
    reaper.test_hold.store(false, .release);
    reaper.drain(io);
    try std.testing.expectEqual(@as(usize, 0), (try layerNames(arena, io, s)).len);
}

test "native store: a dead tree left by a crash is deleted by the next collect, the sweep at start-up" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}), .defer_delete = true };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    try tmp.dir.createDirPath(io, "store/layers/.dead-0123456789abcdef/fs/a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "store/layers/.dead-0123456789abcdef/fs/a/b/f", .data = "x" });
    // A directory its owner took the permissions from, as a step's `chmod 000` leaves one.
    try tmp.dir.createDirPath(io, "store/layers/.dead-fedcba9876543210/fs/locked");
    const locked = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/store/layers/.dead-fedcba9876543210/fs/locked", .{root}), 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked, 0)));
    s.collect(arena, io);
    reaper.drain(io);
    try std.testing.expectEqual(@as(usize, 0), (try layerNames(arena, io, s)).len);
}

test "native store: a full queue is deleted inline, and the floor waits for what the reaper has" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "", .defer_delete = true };
    var keys: [20]Key = undefined;
    for (&keys, 0..) |*k, i| {
        k.*, const l = try testLayer(arena, io, tmp, &s, try std.fmt.allocPrint(arena, "up{d}", .{i}));
        l.lock.close(io);
    }
    s.max_bytes = 0;
    reaper.test_hold.store(true, .release);
    defer reaper.test_hold.store(false, .release);
    s.collect(arena, io);
    // The thread starts only after the pass, so 16 wait; the other four were deleted by `collect`, as they were
    // before the reaper, so a store evicting faster than the disk deletes is slowed, not grown.
    try std.testing.expectEqual(@as(usize, 16), (try layerNames(arena, io, s)).len);
    // The disk is short by any measure here, but its room is not back yet.
    s.limits.min_free_pct = 100;
    try std.testing.expect(Eviction.shortOf(arena, io, s) == null);
    reaper.test_hold.store(false, .release);
    reaper.drain(io);
    try std.testing.expectEqual(@as(usize, 0), (try layerNames(arena, io, s)).len);
    try std.testing.expect(Eviction.shortOf(arena, io, s) != null);
}

test "native store: a key published already stays, and the second upper is put back where it was" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    l.lock.close(io);
    try tmp.dir.createDirPath(io, "again");
    try tmp.dir.writeFile(io, .{ .sub_path = "again/g", .data = "second" });
    const again = try std.fmt.allocPrint(arena, "{s}/again", .{try tmp.dir.realPathFileAlloc(io, ".", arena)});
    var never: std.atomic.Value(bool) = .init(false);
    const kl = try s.lockKey(arena, io, k, &never);
    defer kl.close(io);
    try std.testing.expectError(error.PublishLost, s.publish(arena, io, k, .step, again, .{ .log = "b\n", .fc = "::zig-file-command::ran\nj2\n" }));
    // The upper is back, whole, and nothing of the attempt is left in the store.
    try tmp.dir.access(io, "again/g", .{});
    var layers = try tmp.dir.openDir(io, "store/layers", .{ .iterate = true });
    defer layers.close(io);
    var it = layers.iterate();
    var n: usize = 0;
    while (try it.next(io)) |e| : (n += 1) try std.testing.expectEqualStrings(&hex(k), e.name);
    try std.testing.expectEqual(@as(usize, 1), n);
    // The first layer is the one replayed.
    const hit = (try s.open(arena, io, k)).?;
    hit.layer.lock.close(io);
    try std.testing.expectEqualStrings("a log\n", hit.rec.log);
    // An upper that cannot be read fails before it moves: its temporary entry is removed.
    var other: KeyHasher = .plain("other");
    const missing = try std.fmt.allocPrint(arena, "{s}/missing", .{s.root});
    const k_other = other.final();
    const ol = try s.lockKey(arena, io, k_other, &never);
    defer ol.close(io);
    try std.testing.expect(std.meta.isError(s.publish(arena, io, k_other, .step, missing, .{ .log = "", .fc = "::zig-file-command::ran\n" })));
    var after = try tmp.dir.openDir(io, "store/layers", .{ .iterate = true });
    defer after.close(io);
    var it2 = after.iterate();
    n = 0;
    while (try it2.next(io)) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "native store: a key's tag is part of its preimage, output-keyed's as 2" {
    var buf: [8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var k: KeyHasher = .{ .h = .init(.{}), .bytes = &w };
    k.int(@backingInt(Tag.output_keyed));
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, w.buffered());
    var base: KeyHasher = .init(.base);
    var step: KeyHasher = .init(.step);
    var keyed: KeyHasher = .init(.output_keyed);
    const kb = base.final();
    const ks = step.final();
    const kk = keyed.final();
    try std.testing.expect(!std.mem.eql(u8, &kb, &ks) and !std.mem.eql(u8, &ks, &kk) and !std.mem.eql(u8, &kb, &kk));
}

test "native store: a step's log past the limit, or a base's file commands, are not published" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}) };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    try tmp.dir.createDirPath(io, "up");
    const upper = try std.fmt.allocPrint(arena, "{s}/up", .{root});
    var kh: KeyHasher = .plain("test");
    const k = kh.final();
    const big = try arena.alloc(u8, max_record_bytes + 1);
    @memset(big, 'x');
    const ran = "::zig-file-command::ran\nj1\n";
    var never: std.atomic.Value(bool) = .init(false);
    const kl = try s.lockKey(arena, io, k, &never);
    try std.testing.expectError(error.RecordTooLarge, s.publish(arena, io, k, .step, upper, .{ .log = big, .fc = ran }));
    try std.testing.expectError(error.ShortRecord, s.publish(arena, io, k, .base, upper, .{ .log = "", .fc = "x" }));
    try std.testing.expectError(error.ShortRecord, s.publish(arena, io, k, .fetch, upper, .{ .log = "", .fc = "x" }));
    try tmp.dir.access(io, "up", .{});
    // At the limit, both are: and a base, whose record is empty, is kept by `collect` too.
    const fc = try arena.alloc(u8, max_record_bytes);
    @memset(fc, 'x');
    @memcpy(fc[0..ran.len], ran);
    (try s.publish(arena, io, k, .step, upper, .{ .log = big[0..max_record_bytes], .fc = fc })).lock.close(io);
    kl.close(io);
    (try s.open(arena, io, k)).?.layer.lock.close(io);
    try tmp.dir.createDirPath(io, "base");
    var kb: KeyHasher = .plain("base");
    const k_base = kb.final();
    const base_up = try std.fmt.allocPrint(arena, "{s}/base", .{root});
    const bl = try s.lockKey(arena, io, k_base, &never);
    (try s.publish(arena, io, k_base, .base, base_up, .{ .log = "", .fc = "" })).lock.close(io);
    bl.close(io);
    s.collect(arena, io);
    (try s.open(arena, io, k_base)).?.layer.lock.close(io);
    (try s.open(arena, io, k)).?.layer.lock.close(io);
}

test "native store: a layer whose file commands or tree changed is not replayed" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    // The file commands changed in place, their length kept: a miss, and evicted.
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    l.lock.close(io);
    const fc = try std.fmt.allocPrint(arena, "store/layers/{s}/fc", .{&hex(k)});
    try tmp.dir.writeFile(io, .{ .sub_path = fc, .data = "::zig-file-command::ran\nj2\n" });
    try std.testing.expect(try s.open(arena, io, k) == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, fc, .{}));
    // The log, likewise.
    const k3, const l3 = try testLayer(arena, io, tmp, &s, "up3");
    l3.lock.close(io);
    const log = try std.fmt.allocPrint(arena, "store/layers/{s}/log", .{&hex(k3)});
    try tmp.dir.writeFile(io, .{ .sub_path = log, .data = "A log\n" });
    try std.testing.expect(try s.open(arena, io, k3) == null);
    // Its tree gone: a miss for `open`.
    const k4, const l4 = try testLayer(arena, io, tmp, &s, "up4");
    l4.lock.close(io);
    removeTree(arena, io, l4.fs);
    try std.testing.expect(try s.open(arena, io, k4) == null);
    // And `collect`, which reads no record, removes it too.
    const k2, const l2 = try testLayer(arena, io, tmp, &s, "up2");
    l2.lock.close(io);
    removeTree(arena, io, l2.fs);
    s.collect(arena, io);
    const dir2 = try std.fmt.allocPrint(arena, "store/layers/{s}", .{&hex(k2)});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, dir2, .{}));
}

test "native store: collect removes a half-built layer whose publisher died, not one still building" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}) };
    try prepare(arena, io, s.root, .{ .check_parents = false });
    var building: KeyHasher = .plain("building");
    var dead: KeyHasher = .plain("dead");
    const kb = building.final();
    const kd = dead.final();
    // A publisher holds its key's lock while it builds `.tmp-KEY-RANDOM`.
    var never: std.atomic.Value(bool) = .init(false);
    const held = try s.lockKey(arena, io, kb, &never);
    defer held.close(io);
    const tmp_b = try std.fmt.allocPrint(arena, "store/layers/.tmp-{s}-0123456789abcdef", .{&hex(kb)});
    const tmp_d = try std.fmt.allocPrint(arena, "store/layers/.tmp-{s}-0123456789abcdef", .{&hex(kd)});
    try tmp.dir.createDirPath(io, tmp_b);
    try tmp.dir.createDirPath(io, tmp_d);
    s.collect(arena, io);
    try tmp.dir.access(io, tmp_b, .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, tmp_d, .{}));
}

test "native store: sameFile tells the file a path names from another on the same disk" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two", .data = "2" });
    const f = try tmp.dir.openFile(io, "one", .{});
    defer f.close(io);
    const one = try std.fmt.allocPrint(arena, "{s}/one", .{root});
    try std.testing.expect(sameFile(f, one));
    try std.testing.expect(!sameFile(f, try std.fmt.allocPrint(arena, "{s}/two", .{root})));
    try std.testing.expect(!sameFile(f, try std.fmt.allocPrint(arena, "{s}/none", .{root})));
    // Replaced under the same name, as an eviction leaves it: no longer the file held.
    try tmp.dir.deleteFile(io, "one");
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "1" });
    try std.testing.expect(!sameFile(f, one));
}

test "native store: trees queued while a collect holds the reaper wait for its release" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const s: Store = .{ .root = root, .defer_delete = true };
    try tmp.dir.createDirPath(io, ".dead-0123456789abcdef/fs");
    try tmp.dir.writeFile(io, .{ .sub_path = ".dead-0123456789abcdef/fs/f", .data = "x" });
    const dead = try join(arena, root, ".dead-0123456789abcdef");
    reaper.hold(io);
    s.discard(arena, io, dead);
    // Queued, and no thread takes it while the pass goes on: its deletes would wait its renames.
    io.sleep(.fromMilliseconds(20), .awake) catch {};
    try std.testing.expect(reaper.pending(io));
    try tmp.dir.access(io, ".dead-0123456789abcdef/fs/f", .{});
    reaper.release(io);
    reaper.drain(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".dead-0123456789abcdef", .{}));
}

test "native store: the cap is held to within the margin, and a collect lagging past it is collected inline" {
    const gib: u64 = 1024 * 1024 * 1024;
    // The margin: a sixteenth, at least 64 MiB.
    try std.testing.expectEqual(@as(u64, 64 * 1024 * 1024), lagMargin(0));
    try std.testing.expectEqual(@as(u64, gib / 16 * 10), lagMargin(10 * gib));
    // A store at its cap, as a busy one sits, with a job's layers added, may wait for the thread.
    try std.testing.expect(lagFitsOf(10 * gib, 100 * 1024 * 1024, 10 * gib));
    // Burst of jobs while collects lag: `added` grows past the margin and the job's end collects.
    try std.testing.expect(!lagFitsOf(10 * gib, 10 * gib / 16 + 1, 10 * gib));
    // Unknown (no collect yet in this process) is never within the cap.
    try std.testing.expect(!lagFitsOf(std.math.maxInt(u64), 0, 10 * gib));
}

test "native store: a collect leaves what the store holds known, publishes add to it, and the disk's floor says inline" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .root = "" };
    const k, const l = try testLayer(arena, io, tmp, &s, "up");
    _ = k;
    l.lock.close(io);
    const bytes = accounted(try metaOf(arena, io, std.fs.path.dirname(l.fs).?));
    s.collect(arena, io);
    try std.testing.expectEqual(bytes, known_total.load(.monotonic));
    // The publish just after the scan is counted until the next collect has seen it.
    const before = added.load(.monotonic);
    const k2, const l2 = try testLayer(arena, io, tmp, &s, "up2");
    _ = k2;
    l2.lock.close(io);
    try std.testing.expectEqual(bytes, accounted(try metaOf(arena, io, std.fs.path.dirname(l2.fs).?)));
    try std.testing.expectEqual(before + bytes, added.load(.monotonic));
    // Known and under its cap, with the disk's room: the thread may have it. Past the margin, no.
    s.max_bytes = 100 * 1024 * 1024 * 1024;
    s.limits.min_free_pct = 0;
    try std.testing.expect(s.lagFits(arena, io));
    s.max_bytes = 0;
    _ = added.fetchAdd(lagMargin(0), .monotonic);
    try std.testing.expect(!s.lagFits(arena, io));
    _ = added.fetchSub(lagMargin(0), .monotonic);
    // The disk short by any measure (the floor at 100 percent): inline, whatever the cap says.
    s.max_bytes = 100 * 1024 * 1024 * 1024;
    s.limits.min_free_pct = 100;
    try std.testing.expect(!s.lagFits(arena, io));
    s.collect(arena, io);
}

test "allocation failures: a key's lock" {
    const af = @import("../testing/alloc_failures.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try tmp.dir.createDirPath(std.testing.io, "keys");
    const S = struct {
        /// Out of memory is an error to the caller, never a lock that is not the file's and is
        /// asked for again: that went round for ever.
        fn run(a: Allocator, root_: []const u8) !void {
            var arena: af.Scratch = .init(a);
            defer arena.deinit();
            const s: Store = .{ .root = root_ };
            var never: std.atomic.Value(bool) = .init(false);
            var kh: KeyHasher = .plain("alloc");
            const held = try s.lockKey(arena.allocator(), std.testing.io, kh.final(), &never);
            held.close(std.testing.io);
        }
    };
    try af.checkOne(S.run, .{root});
}

/// A tree for the allocation-failure tests: `f`, `d/g`, a hard link, a symlink.
fn failureTree(io: std.Io, base: []const u8, name: []const u8, arena: Allocator) ![]const u8 {
    const upper = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, name });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/d", .{upper}));
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/f", .{upper}), .data = "x" });
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/d/g", .{upper}), .data = "y" });
    try cwd.symLink(io, "d/g", try std.fmt.allocPrint(arena, "{s}/link", .{upper}), .{});
    try cwd.hardLink(try std.fmt.allocPrint(arena, "{s}/f", .{upper}), cwd, try std.fmt.allocPrint(arena, "{s}/hard", .{upper}), io, .{});
    return upper;
}

test "allocation failures: a layer published, found and settled" {
    const af = @import("../testing/alloc_failures.zig");
    const io = std.testing.io;
    var setup: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer setup.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (epochOf(io, ".") == null) return error.SkipZigTest;
    const root = try tmp.dir.realPathFileAlloc(io, ".", setup.allocator());
    const S = struct {
        var runs: usize = 0;

        /// The publish fails with `OutOfMemory`, the upper where it was and nothing under the key,
        /// or it is whole: found, replayable, and settled when it was deferred.
        fn run(a: Allocator, root_: []const u8, deferred: bool) !void {
            runs += 1;
            var made: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer made.deinit();
            const ma = made.allocator();
            const base = try std.fmt.allocPrint(ma, "{s}/run{d}", .{ root_, runs });
            var s: Store = if (deferred) lazyStore(ma) else .{ .root = "", .sync_log = newSyncLog(ma) };
            defer if (s.sync_fd) |fd| {
                _ = linux.close(fd);
            };
            s.root = try std.fmt.allocPrint(ma, "{s}/store", .{base});
            try prepare(ma, io, s.root, .{ .check_parents = false });
            const upper = try failureTree(io, base, "upper", ma);
            var kh: KeyHasher = .plain("failures");
            const key = kh.final();

            var scratch: af.Scratch = .init(a);
            defer scratch.deinit();
            const arena = scratch.allocator();
            var never: std.atomic.Value(bool) = .init(false);
            const key_lock = try s.lockKey(arena, io, key, &never);
            defer key_lock.close(io);
            const layer = s.publish(arena, io, key, .step, upper, .{ .log = "a log\n", .fc = "::zig-file-command::ran\nj1\n" }) catch |e| {
                if (e == error.OutOfMemory) {
                    try std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(ma, "{s}/f", .{upper}), .{});
                    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(ma, "{s}/layers/{s}", .{ s.root, &hex(key) }), .{}));
                }
                return e;
            };
            layer.lock.close(io);
            const hit = (try s.open(arena, io, key)) orelse return error.TestUnexpectedResult;
            hit.layer.lock.close(io);
            try std.testing.expectEqualStrings("a log\n", hit.rec.log);
            // The boot's check of the tree counts what was published, or has no answer: a false
            // "the tree differs" evicted the layer.
            try std.testing.expect(try s.treeAsCounted(arena, io, std.fs.path.dirname(hit.layer.fs).?));
            s.settlePending(arena, io, null) catch |e| {
                // A layer the log could not note is refused at the settle, the job being failed.
                if (e == error.Sync and s.sync_log.?.failed) return;
                return e;
            };
            const again = (try s.open(arena, io, key)) orelse return error.TestUnexpectedResult;
            again.layer.lock.close(io);
        }
    };
    // Each allocation failing alone: the publish notes a layer it cannot track (`noteRenamed`) by
    // publishing no more, on purpose, so a failure is not always an error to its caller.
    try af.checkEach(S.run, .{ root, false });
    try af.checkEach(S.run, .{ root, true });
}

test "allocation failures: a collect over the cap evicts, under it keeps" {
    const af = @import("../testing/alloc_failures.zig");
    const io = std.testing.io;
    var setup: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer setup.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", setup.allocator());
    const S = struct {
        var runs: usize = 0;

        /// A collect that cannot allocate does less: what it evicts is what it was told to, and
        /// what it did not is evicted by the next one. Never a layer under the cap.
        fn run(a: Allocator, root_: []const u8, over: bool) !void {
            runs += 1;
            var made: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer made.deinit();
            const ma = made.allocator();
            var s: Store = .{ .root = try std.fmt.allocPrint(ma, "{s}/run{d}/store", .{ root_, runs }) };
            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(s.root).?);
            try prepare(ma, io, s.root, .{ .check_parents = false });
            const upper = try failureTree(io, std.fs.path.dirname(s.root).?, "upper", ma);
            var kh: KeyHasher = .plain("collect");
            const key = kh.final();
            var never: std.atomic.Value(bool) = .init(false);
            {
                const key_lock = try s.lockKey(ma, io, key, &never);
                defer key_lock.close(io);
                const l = try s.publish(ma, io, key, .step, upper, .{ .log = "a log\n", .fc = "::zig-file-command::ran\nj1\n" });
                l.lock.close(io);
            }
            s.max_bytes = if (over) 1 else default_max_bytes;

            var scratch: af.Scratch = .init(a);
            defer scratch.deinit();
            s.collect(scratch.allocator(), io);
            if (!over) {
                const hit = (try s.open(ma, io, key)) orelse return error.EvictedUnderTheCap;
                hit.layer.lock.close(io);
                return;
            }
            // Whatever the failed pass left, the next one evicts.
            s.collect(ma, io);
            try std.testing.expect(try s.open(ma, io, key) == null);
        }
    };
    try af.checkEach(S.run, .{ root, true });
    try af.checkEach(S.run, .{ root, false });
}

test "allocation failures: a tree's size and digest, its ids shifted, layers flattened" {
    const af = @import("../testing/alloc_failures.zig");
    const io = std.testing.io;
    var setup: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer setup.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", setup.allocator());
    const S = struct {
        var runs: usize = 0;
        // The trees, made and written back once: a run measures them, with memory and without, and
        // flattens them into an `out` of its own. Made again for every run, as they were, the
        // `syncfs` that makes a size dependable took most of the test's 20 seconds, 300 times.
        var base: []const u8 = "";
        var setup_a: Allocator = undefined;
        var generation: usize = 0;
        /// What the trees held when made: a run that failed may have left them changed (an
        /// `unshift` that stopped half way), and the next finds that out here and makes them
        /// again, so that no run starts from a damaged one.
        var made_size: TreeSize = undefined;
        var made_digest: Key = undefined;
        var remade: usize = 0;
        var lower: []const u8 = "";
        var upper: []const u8 = "";

        fn makeTrees(ma: Allocator, root_: []const u8) !void {
            generation += 1;
            base = try std.fmt.allocPrint(ma, "{s}/trees{d}", .{ root_, generation });
            try std.Io.Dir.cwd().createDirPath(io, base);
            lower = try failureTree(io, base, "lower", ma);
            upper = try failureTree(io, base, "upper", ma);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(ma, "{s}/extra", .{upper}), .data = "z" });
            // Written back before anything is measured: a file the kernel is writing back shows
            // fewer blocks than it takes (as `publishStaged` notes), so a size taken while
            // these files were still in flight (writeback, from whatever started it) differed from the next
            // one by a block (CI, "expected 12288, found 16384"), with no allocation involved.
            const base_fd = try openRoot(ma, base);
            defer _ = linux.close(base_fd);
            try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.syncfs(base_fd)));
            made_size = try treeSize(ma, io, upper);
            made_digest = try treeDigest(ma, io, upper, .content, Ids.host);
        }

        /// Each answers as it does with memory, or runs out of it.
        fn run(a: Allocator, root_: []const u8) !void {
            runs += 1;
            var made: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer made.deinit();
            const ma = made.allocator();
            // What the trees measure now, with memory: a run before this one may have touched the
            // metadata (the ids set again), which the next is held to as it finds it.
            var want_size = try treeSize(ma, io, upper);
            var want_digest = try treeDigest(ma, io, upper, .content, Ids.host);
            if (!std.meta.eql(want_size, made_size) or !std.mem.eql(u8, &want_digest, &made_digest)) {
                remade += 1;
                try makeTrees(setup_a, root_);
                want_size = made_size;
                want_digest = made_digest;
            }
            const want_meta = try treeDigest(ma, io, upper, .metadata, Ids.host);

            var scratch: af.Scratch = .init(a);
            defer scratch.deinit();
            const arena = scratch.allocator();
            const size = try treeSize(arena, io, upper);
            try std.testing.expectEqual(want_size, size);
            try std.testing.expectEqualSlices(u8, &want_digest, &(try treeDigest(arena, io, upper, .content, Ids.host)));
            try std.testing.expectEqualSlices(u8, &want_meta, &(try treeDigest(arena, io, upper, .metadata, Ids.host)));
            // The ids as they are: nothing changes, the digest included.
            try unshift(arena, io, upper, Ids.host);
            try std.testing.expectEqualSlices(u8, &want_digest, &(try treeDigest(ma, io, upper, .content, Ids.host)));
            const out = try std.fmt.allocPrint(ma, "{s}/out{d}", .{ base, runs });
            const layers = [_][]const u8{ lower, upper };
            flatten(arena, io, &layers, out, "user.overlay.opaque") catch |e| {
                // Nothing half made is left for the next try to trip on.
                if (e == error.OutOfMemory) std.Io.Dir.cwd().deleteTree(io, out) catch {};
                return e;
            };
            try std.testing.expectEqualSlices(u8, &want_digest, &(try treeDigest(ma, io, out, .content, Ids.host)));
        }
    };
    S.setup_a = setup.allocator();
    try S.makeTrees(S.setup_a, root);
    try af.checkOne(S.run, .{root});
}
