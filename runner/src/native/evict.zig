//! Eviction of what sits beside the layers: the cache volumes under `volumes/`, and the images,
//! provisioned rootfs and Zig cache seeds under `oci/`, `rootfs/` and `seeds/`, which
//! `Store.collect` runs after each job, under its `gc.lock`, so one runner at a time does this and
//! another finding it busy goes on.
//!
//! Each entry is a directory with a lock file beside it (`<dir>.lock`), which a job holds shared
//! until it ends. The file's mtime is the entry's last use, and `<dir>.size` its bytes when last
//! measured. An entry goes only under its lock taken exclusively and non-blocking, and only by
//! one rename to `.dead-<n>` beside the others, synced before anything of it is deleted: so a job
//! finds it whole or not at all, and a crash at any point leaves it where it was or under a dead
//! name. The lock file goes after the rename, so whoever takes a lock checks it is the file the
//! path names (`Store.sameFile`), as `Store.lockKey` does for `keys/`.
//!
//! Nothing here blocks a job. A job waits on an entry's lock only for the moment of the rename,
//! and on nothing else: the walks and the deletes hold no entry's lock. All of it runs at a job's
//! end, within a budget of time (`Limits.budget_ms`), which starts after the sync of what is dead,
//! as that takes what the disk takes: what a deadline cut short stays under its
//! dead name, the next job's collect goes on with it, and nothing more is evicted until it is
//! gone. So what eviction has freed is known before it frees more.
//!
//! A job writes what is inside a volume, so nothing in there is believed or followed. The walk never
//! looks into a volume, sizes and the locks it goes by are in directories no job can reach, and
//! what is opened there is opened through no symlink and without waiting on a FIFO. The one thing
//! an eviction must look for inside a volume is the lock of a volume inside it (`innerLock`).
//!
//! What an honest job loses is a rebuild, and not on a loop: an entry used in the last day
//! (`Limits.idle_s`) stays though the store is over its cap, so a store whose working set is over
//! the cap goes over it rather than throw away what the next job needs. Pull requests'
//! own volumes (`Entry.pull_request`) have half the cap between them, as each brings more and
//! a day of many would fill the disk. What stops the rest growing
//! is the disk: with less than `Limits.min_free_pct` of it free, layers (`Store.collect`), then
//! blobs, then entries go, the least recently used first, until that much is free, whatever the
//! caps say and however recently they were used: only what a running job holds stays (its layers,
//! its images and its volumes, by their locks). Each time the store goes under its floor it says
//! so, once, and once when it is back above (`report`). The floor is looked at during the
//! runner's own writes too, every `disk.check_every` bytes (`watch`), not only at a job's end.

const std = @import("std");
const logfmt = @import("../logfmt.zig");
const builtin = @import("builtin");
const linux = std.os.linux;
const Store = @import("Store.zig");
const reaper = @import("reaper.zig");
const disk = @import("disk.zig");
const tool_trees = @import("tool_trees.zig");

const Allocator = std.mem.Allocator;

pub const default_volumes_max_bytes: u64 = 16 * 1024 * 1024 * 1024;
pub const default_images_max_bytes: u64 = 8 * 1024 * 1024 * 1024;
/// Tests: no floor. How full the disk they run on is must not decide what their stores keep; a
/// test of the floor sets its own.
pub const default_min_free_pct: u8 = if (builtin.is_test) 0 else shipped_min_free_pct;
const shipped_min_free_pct: u8 = 10;

/// What `run` keeps to (`Store.limits`). A cap of 0 is no cap, as it is for the disk's floor:
/// such a store keeps what it has.
pub const Limits = struct {
    /// Past this many bytes of cache volumes, the least recently used go
    /// (`RUNNER_NATIVE_VOLUMES_MAX_MB`).
    volumes_max_bytes: u64 = default_volumes_max_bytes,
    /// Past this many bytes of blobs, images, provisioned rootfs and Zig cache seeds together,
    /// the blobs go, then those least recently used (`RUNNER_NATIVE_IMAGES_MAX_MB`).
    images_max_bytes: u64 = default_images_max_bytes,
    /// With less than this percentage of the store's filesystem free, entries go whatever the
    /// caps say (`RUNNER_NATIVE_MIN_FREE_PCT`).
    min_free_pct: u8 = default_min_free_pct,
    /// Tests: an entry used this recently stays under a cap. Under the disk's floor it does not.
    idle_s: i64 = 24 * 60 * 60,
    /// How long one job's end may spend deleting. Each entry costs a measure on top (`measureOne`).
    budget_ms: i64 = 1500,
    /// Tests: the pass's clock stands still at this reading (ms), so that the budget runs out
    /// only when `budget_ms` says it is already out, whatever the load does to the time a pass
    /// takes; null, the awake clock, for a test of the budget itself. Always null outside tests.
    budget_clock_ms: ?i64 = if (builtin.is_test) 0 else null,
    /// How often a volume in use is walked again: its size only steers eviction, and a walk is
    /// what the eviction must not cost more than. Tests: 0.
    remeasure_s: i64 = 60 * 60,
    /// How long a dead tree that would not go is left alone before it is tried again: each try
    /// costs a `syncfs` at a job's end, before its result is reported. Tests: shorter.
    stuck_retry_ms: i64 = 60 * 60 * 1000,
};

/// How long a walk of an entry may take: the first, of one never measured, and any later one. A
/// walk cut short records what it saw: too small, and only ever too small.
const measure_new_ms = 10_000;
const measure_again_ms = 1000;
/// What a pass gives to measuring pull requests' volumes, and the most to one: the rest is for evicting.
const measure_build_ms = 500;
/// What a pass removes of a dead tree however late it is.
const least_removed = 64;
/// What a walk may keep in memory of the directories' paths.
const measure_max_stack = 16 * 1024 * 1024;
/// What a walk cut short keeps of the directories it has yet to enter, beside the size, so the
/// next one goes on from there; more than this and the next starts over.
const resume_max_bytes = 256 * 1024;
/// A walk cut short is gone on with for this long, then started over.
const resume_max_age_s = 7 * 24 * 60 * 60;
/// The most entries of an area looked at, so a store's size bounds the pass's memory.
const max_entries = 16 * 1024;
/// How deep a key goes, from `<owner>`, 0: `<owner>/<repository>/<scope>/<name>/<image>/runner`.
const max_key_depth = 5;
/// The name a step user's volume adds below its key (`job_steps.runner_user`): the only volume that
/// can be inside another's directory (`volumes.plan`).
pub const nested = "runner";

const lock_sh: i32 = 1;
const lock_ex: i32 = 2;
const lock_nb: i32 = 4;

fn flock(f: std.Io.File, how: i32) bool {
    return linux.errno(linux.flock(f.handle, how)) == .SUCCESS;
}

/// The directories of trees: made once under a key and published by a rename.
const tree_areas = [_][]const u8{ "rootfs", "oci/images", "seeds" };
const all_areas = tree_areas ++ [_][]const u8{"volumes"};

/// How much sooner a rootfs goes than the image it was made from, which every job using it pulls
/// just before: a rootfs shares its files with its image, whose eviction would move their ctimes
/// (so `Store.rootfsFingerprint`, and every layer's key on it, at the next restart) and cost the
/// next job a pull it would not otherwise need.
const image_grace_s = 60 * 60;
/// How much later a repository-scope volume goes than an untrusted one used as long ago: the
/// untrusted scope is what a fork's pull request fills (`set_up.packageCacheScope`), and its
/// growth must not take the room of a volume the repository's own jobs rely on. Past it, the
/// longest unused goes first as ever.
const trusted_grace_s = 7 * 24 * 60 * 60;
/// The scope of the key (`<owner>/<repository>/<scope>/...`) whose volumes are untrusted jobs'.
const untrusted_scope = "untrusted";

const Entry = struct {
    /// The directory's path. A `.lock` and a `.size` are beside it.
    dir: []const u8,
    /// `all_areas`' name it is under, where its dead name goes.
    area: []const u8,
    /// A volume can hold a volume (`nested`), and is a job's: the tree areas hold neither.
    volume: bool,
    /// Its last use, in seconds: the lock file's mtime.
    used_s: i64,
    /// What the order of eviction goes by: its last use, and `image_grace_s` for an image,
    /// `trusted_grace_s` for a volume outside the untrusted scope.
    rank_s: i64,
    /// When it was last measured, 0 when it never was: the size file's mtime.
    measured_s: i64 = 0,
    /// Its bytes when last measured.
    bytes: u64 = 0,
    /// A walk cut short: what it had counted, and the directories (paths below `dir`) it had
    /// yet to enter. Empty when the last walk was whole.
    walked: u64 = 0,
    pending: []const []const u8 = &.{},
    /// A dead runner's private copy (`volumes.open`), which only takes room.
    private: bool = false,
    /// One pull request's own (`set_up.sharedPrefix`).
    pull_request: bool = false,
};

/// The file in `jobs/<id>/` that says the job holds what it uses of the tree areas to its end. A
/// runner from before those locks leaves none (`jobsInTheWay`).
pub const job_mark = "holds-trees";
/// Past this many directories in `jobs/` a pass stops looking and takes one to be an older job.
const max_jobs = 4096;

/// One pass, under `gc.lock`, which looks at the disk's floor itself.
pub fn run(s: Store, io: std.Io) void {
    var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer a.deinit();
    runFloor(s, io, FloorPass.begin(a.allocator(), io, s));
}

/// One pass, `fp` what the disk was short of when `Store.collect` began and what its layers freed
/// of it (null: not short). What it did under the floor is said, if the store has just gone under
/// it, and that it is back above, if it is (`report`).
pub fn runFloor(s: Store, io: std.Io, fp: ?FloorPass) void {
    var pass: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer pass.deinit();
    const arena = pass.allocator();
    var floor_pass = fp;
    evictPass(arena, s, io, if (floor_pass) |*p| p else null);
    report(arena, s, if (floor_pass) |*p| p else null);
}

fn evictPass(arena: Allocator, s: Store, io: std.Io, fp: ?*FloorPass) void {
    const lim = s.limits;
    // What a deadline left first: nothing more goes until what already went is gone. Synced first,
    // and once: a runner that died may not have synced it, and a slow disk must not take what the
    // pass has for deleting, or the worse the disk the less would ever go.
    var synced = syncDead(arena, io, s.root);
    if (!synced) return;
    var budget: Budget = .initAt(io, lim.budget_ms, lim.budget_clock_ms);
    for (all_areas) |a| if (!removeDead(arena, io, s.root, a, &budget, lim.stuck_retry_ms)) return;
    const vols = listVolumes(arena, io, s.root) catch return;
    const waited = treesWait(arena, io, s.root);
    var trees: []Entry = if (waited) &.{} else listTrees(arena, io, s.root, &budget) catch return;
    const walks: Budget = .initAt(io, @min(lim.budget_ms, measure_build_ms), lim.budget_clock_ms);
    for (vols) |*e| if (e.pull_request) measureBuild(arena, io, e, &walks);
    measureOne(arena, io, vols, lim.remeasure_s);
    measureOne(arena, io, trees, lim.remeasure_s);
    var blobs: Blobs = if (waited) .{} else listBlobs(arena, io, s.root) catch return;
    var evicted = capped(arena, io, s.root, vols, lim.volumes_max_bytes, 0, lim, &budget, &synced, "volumes");
    if (!synced) return;
    // Again: the walks take seconds, and a job started in them would be seen by nothing else.
    if (test_after_walks) |f| f();
    const wait = waited or treesWait(arena, io, s.root);
    if (wait) {
        trees = &.{};
        blobs = .{};
    }
    // A blob only saves a download, of an image already unpacked or not wanted since.
    var tree_bytes: u64 = 0;
    for (trees) |e| tree_bytes +|= e.bytes;
    const over_by = (tree_bytes +| blobs.bytes) -| lim.images_max_bytes;
    // An image unpacking has the blobs: it may be what took the area over, so wait for its end.
    if (lim.images_max_bytes > 0 and over_by > 0 and blobs.evict(arena, io, s.root, over_by))
        evicted = capped(arena, io, s.root, trees, lim.images_max_bytes, blobs.bytes, lim, &budget, &synced, "images") or evicted;
    if (!synced) return;
    if (fp) |p| if (p.left() > 0) {
        const before = blobs.bytes;
        if (!blobs.evict(arena, io, s.root, p.left())) p.blobs_held = blobs.bytes;
        p.blob_bytes += before - blobs.bytes;
        const all = std.mem.concat(arena, Entry, &.{ vols, trees }) catch return;
        evicted = floor(arena, io, s.root, all, p, &budget, &synced) or evicted;
    };
    if (evicted) {
        if (!wait) dropRefs(arena, io, s.root);
        if (synced) for (all_areas) |a| if (!removeDead(arena, io, s.root, a, &budget, lim.stuck_retry_ms)) return;
    }
}

/// What the disk is short of: `shortBy` by the store's limit. Nothing while evicted layers are
/// still being deleted (`reaper`): their room is not back yet, and counting the disk short now
/// would evict what the cap does not ask for.
pub fn shortOf(arena: Allocator, io: std.Io, s: Store) ?u64 {
    if (reaper.pending(io)) return null;
    return shortBy(arena, s.root, s.limits.min_free_pct);
}

/// One collect's work under the disk's floor: what it was short of and what each part freed, or
/// could not as a job held it, for the line that says so (`report`).
pub const FloorPass = struct {
    /// Bytes short of the floor when the pass began.
    short: u64,
    /// The filesystem then.
    fs: disk.Space,
    pct: u8,
    layers: u32 = 0,
    layer_bytes: u64 = 0,
    blob_bytes: u64 = 0,
    entries: u32 = 0,
    entry_bytes: u64 = 0,
    /// What a running job held, so stayed: layers and entries (images, rootfs, seeds, volumes)
    /// tried, and the blobs while an image unpacks.
    held: u32 = 0,
    held_bytes: u64 = 0,
    blobs_held: u64 = 0,

    /// The pass's start, when the disk is short (`shortOf`).
    pub fn begin(arena: Allocator, io: std.Io, s: Store) ?FloorPass {
        const short = shortOf(arena, io, s) orelse return null;
        const fs = fsOf(arena, s.root) orelse return null;
        return .{ .short = short, .fs = fs, .pct = s.limits.min_free_pct };
    }

    pub fn layerGone(p: *FloorPass, bytes: u64) void {
        p.layers += 1;
        p.layer_bytes += bytes;
    }

    pub fn layerHeld(p: *FloorPass, bytes: u64) void {
        p.held += 1;
        p.held_bytes += bytes;
    }

    fn freed(p: FloorPass) u64 {
        return p.layer_bytes +| p.blob_bytes +| p.entry_bytes;
    }

    /// What the disk is still short of, as far as this pass knows.
    pub fn left(p: FloorPass) u64 {
        return p.short -| p.freed();
    }
};

/// Entries evicted, the least recently used first, until `fp` is short of nothing; whether any
/// was. However recently an entry was used it goes: what stays is what a job holds
/// (`evictEntry`), counted in `fp`. A size not known is measured first: an upgrade on a nearly
/// full disk finds nothing measured, and counting those as 0 would take them all. What a walk
/// cut short is the last to go in this pass, as how much it freed is not known. The deadline
/// counts from the first walk: each costs up to `measure_again_ms`.
fn floor(arena: Allocator, io: std.Io, root: []const u8, entries: []Entry, fp: *FloorPass, budget: *const Budget, synced: *bool) bool {
    std.mem.sort(Entry, entries, {}, olderFirst);
    var evicted = false;
    for (entries) |*e| {
        if (fp.left() == 0 or !synced.* or (evicted and budget.late())) break;
        if (e.private) continue;
        // No time left to walk it: the next may be known.
        if (e.measured_s == 0 and budget.late()) continue;
        const whole = e.measured_s != 0 or measure(arena, io, e, measure_again_ms);
        if (!evictEntry(arena, io, root, e.*, synced)) {
            fp.held += 1;
            fp.held_bytes += e.bytes;
            continue;
        }
        evicted = true;
        fp.entries += 1;
        fp.entry_bytes += e.bytes;
        if (!whole) break;
    }
    return evicted;
}

/// Whether the store is under its floor, as last said (`report`): one line going under, one
/// coming back, not one a pass.
var below = std.atomic.Value(bool).init(false);
/// Whether, under the floor, a pass that could free nothing has been said.
var said_stuck = std.atomic.Value(bool).init(false);
/// Tests: the lines `report` says, as well as the log.
var test_log: ?*std.Io.Writer.Allocating = null;

/// After a pass: under the floor, said once as the store goes under it, with what the pass
/// evicted and what it could not as a job held it, and once more if a later pass can free
/// nothing; back above it, said once.
fn report(arena: Allocator, s: Store, fp: ?*const FloorPass) void {
    const mib = 1024 * 1024;
    if (fp) |p| {
        const floor_bytes = p.fs.total / 100 * p.pct;
        const first = !below.swap(true, .acq_rel);
        if (first) said_stuck.store(false, .release);
        const stuck = p.freed() == 0;
        // What is left when nothing could be freed: held by running jobs, or nothing to evict.
        const left: []const u8 = if (!stuck) "-" else if (p.held > 0 or p.blobs_held > 0) "held" else "nothing";
        if (first) {
            warnLine("store_below_floor", "path={f} free_mib={d} floor_pct={d} floor_mib={d} " ++
                "evicted_layers={d} evicted_layer_mib={d} evicted_blob_mib={d} evicted_entries={d} " ++
                "evicted_entry_mib={d} freed_mib={d} short_mib={d} held={d} held_mib={d} " ++
                "blobs_held_mib={d} stuck={s}", .{
                logfmt.q(s.root),    p.fs.available / mib, p.pct,              floor_bytes / mib,
                p.layers,            p.layer_bytes / mib,  p.blob_bytes / mib, p.entries,
                p.entry_bytes / mib, p.freed() / mib,      p.short / mib,      p.held,
                p.held_bytes / mib,  p.blobs_held / mib,   left,
            });
            if (stuck) said_stuck.store(true, .release);
        } else if (stuck and !said_stuck.swap(true, .acq_rel)) {
            warnLine("store_still_below_floor", "path={f} free_mib={d} floor_pct={d} stuck={s} held={d} held_mib={d}", .{
                logfmt.q(s.root), p.fs.available / mib, p.pct, left, p.held, p.held_bytes / mib,
            });
        }
        return;
    }
    if (!below.load(.acquire)) return;
    // Not short by `shortOf`, which says nothing while the reaper deletes: by the disk alone.
    if (shortBy(arena, s.root, s.limits.min_free_pct) != null) return;
    if (!below.swap(false, .acq_rel)) return;
    const fs = fsOf(arena, s.root);
    say(arena, "native: the store's filesystem ({s}) is back above its floor of {d}%: {d} MiB free", .{
        s.root, s.limits.min_free_pct, if (fs) |f| f.available / mib else 0,
    });
}

/// A warning in the runner's format (`logfmt`), and in `test_log` as it is logged.
fn warnLine(comptime kind: []const u8, comptime fmt: []const u8, args: anytype) void {
    logfmt.warn(kind, fmt, args);
    if (builtin.is_test) if (test_log) |w| logfmt.line(&w.writer, .warn, kind, fmt, args) catch return;
}

/// An info line, and in `test_log` too.
fn say(arena: Allocator, comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.allocPrint(arena, fmt, args) catch return;
    std.log.info("{s}", .{line});
    if (builtin.is_test) if (test_log) |w| w.writer.print("{s}\n", .{line}) catch return;
}

/// The store whose floor the runner's own writes look at (`disk.grew`): the first a runner's job
/// gives (`Backend.init`), whose root and limits every job of the process shares. Tests watch
/// nothing unless one says so (`test_watch`).
const Watched = struct {
    root_buf: [linux.PATH_MAX]u8 = undefined,
    root_len: usize = 0,
    max_bytes: u64 = 0,
    limits: Limits = .{},
    io: std.Io = undefined,
};
var watched: Watched = .{};
/// 0 nothing watched, 1 being set, 2 set: written once, then only read.
var watched_state = std.atomic.Value(u8).init(0);
/// Whether a look at the floor is running: the writes of other threads go on meanwhile.
var checking = std.atomic.Value(bool).init(false);
/// Tests: `watch` takes the store given.
var test_watch = false;

/// `s`'s floor looked at every `disk.check_every` bytes the runner writes into it.
pub fn watch(io: std.Io, s: Store) void {
    if (builtin.is_test and !test_watch) return;
    if (s.root.len == 0 or s.root.len > linux.PATH_MAX) return;
    if (watched_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) return;
    @memcpy(watched.root_buf[0..s.root.len], s.root);
    watched.root_len = s.root.len;
    watched.max_bytes = s.max_bytes;
    watched.limits = s.limits;
    watched.io = io;
    watched_state.store(2, .release);
    disk.onGrowth(checkFloor);
}

/// The watched store's floor: if the disk is short, a collect (`Store.collect`, which reports);
/// if not, whether it is back above. Skipped while another thread's look runs, and a collect
/// another runner or thread is running (`gc.lock`) is left to do it.
fn checkFloor() void {
    if (watched_state.load(.acquire) != 2) return;
    if (checking.swap(true, .acquire)) return;
    defer checking.store(false, .release);
    var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer a.deinit();
    const arena = a.allocator();
    const s: Store = .{
        .root = watched.root_buf[0..watched.root_len],
        .max_bytes = watched.max_bytes,
        .limits = watched.limits,
        .defer_delete = true,
    };
    if (shortOf(arena, watched.io, s) == null) return report(arena, s, null);
    s.collect(arena, watched.io);
}

fn now(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

/// A deadline in the awake clock, cheap enough to ask at every entry.
pub const Budget = struct {
    io: std.Io,
    deadline_ms: i64,
    /// Tests: the reading the clock stands at, when it does not run.
    frozen_ms: ?i64 = null,
    /// What removal takes whatever the clock says, so that a pass always frees something.
    least: u32,

    /// A deadline `ms` from now. Past it from the start (`ms` negative) it leaves removal nothing.
    pub fn init(io: std.Io, ms: i64) Budget {
        return initAt(io, ms, null);
    }

    /// As `init`, with the clock standing at `frozen_ms` if given.
    pub fn initAt(io: std.Io, ms: i64, frozen_ms: ?i64) Budget {
        var b: Budget = .{ .io = io, .deadline_ms = 0, .frozen_ms = frozen_ms, .least = if (ms < 0) 0 else least_removed };
        b.deadline_ms = b.reading() + ms;
        return b;
    }

    fn reading(b: Budget) i64 {
        return b.frozen_ms orelse std.Io.Clock.awake.now(b.io).toMilliseconds();
    }

    pub fn late(b: Budget) bool {
        return b.reading() >= b.deadline_ms;
    }

    /// Whether removal should stop.
    fn spent(b: Budget) bool {
        return b.least == 0 and b.late();
    }

    fn took(b: *Budget) void {
        b.least -|= 1;
    }
};

fn olderFirst(_: void, a: Entry, b: Entry) bool {
    return a.rank_s < b.rank_s;
}

/// `entries` evicted, the longest unused first, until they and `other` bytes are under `max`;
/// whether any was. One not measured yet is left, as what taking it would free is not known. A dead
/// runner's private copy goes first, cap or no cap. Each eviction syncs a directory, so the budget
/// counts here too.
fn capped(arena: Allocator, io: std.Io, root: []const u8, entries: []Entry, max: u64, other: u64, lim: Limits, budget: *const Budget, synced: *bool, what: []const u8) bool {
    var total: u64 = other;
    for (entries) |e| total +|= e.bytes;
    var evicted = false;
    for (entries) |e| if (synced.* and e.private and evictEntry(arena, io, root, e, synced)) {
        total -|= e.bytes;
        evicted = true;
    };
    if (max == 0) return evicted;
    std.mem.sort(Entry, entries, {}, olderFirst);
    var built: u64 = 0;
    for (entries) |e| built +|= if (e.pull_request) e.bytes else 0;
    for (entries) |e| {
        if (built <= max / 2 or !synced.* or (evicted and budget.late())) break;
        if (!e.pull_request or e.private or e.measured_s == 0 or !evictEntry(arena, io, root, e, synced)) continue;
        built -|= e.bytes;
        total -|= e.bytes;
        evicted = true;
    }
    if (total <= max) return evicted;
    const t = now(io);
    for (entries) |e| {
        if (total <= max or !synced.* or (evicted and budget.late())) break;
        if (e.private or e.measured_s == 0 or t - e.used_s < lim.idle_s) continue;
        if (!evictEntry(arena, io, root, e, synced)) continue;
        total -|= e.bytes;
        evicted = true;
    }
    if (total > max) std.log.info("native: the {s} hold {d} MiB, over their cap of {d} MiB: " ++
        "what is left is in use or was used today", .{ what, total >> 20, max >> 20 });
    return evicted;
}

/// How many bytes the store's filesystem is short of `pct` percent free; null when it is not, or
/// when no one can tell.
fn shortBy(arena: Allocator, root: []const u8, pct: u8) ?u64 {
    if (pct == 0) return null;
    const fs = fsOf(arena, root) orelse return null;
    const want = fs.total / 100 * pct;
    if (fs.available >= want) return null;
    return want - fs.available;
}

/// The store's filesystem as the floor sees it: `test_fs` in a test that gives one.
fn fsOf(arena: Allocator, root: []const u8) ?Space {
    if (builtin.is_test) if (test_fs) |f| return f;
    return space(arena, root);
}

/// Tests: the store's filesystem as `shortBy` reads it, in place of `statfs`'s.
var test_fs: ?Space = null;

/// The filesystem at a path, in bytes, as `shortBy` sees it: for `zig-runner --check`'s look at
/// whether the store's caps and floor fit it (`capsFit`).
pub const Space = disk.Space;
pub const overlayfs_magic = disk.overlayfs_magic;
pub const space = disk.space;

/// Whether the store's caps (`RUNNER_NATIVE_STORE_MAX_MB`, `_VOLUMES_MAX_MB`, `_IMAGES_MAX_MB`)
/// and the disk's floor (`RUNNER_NATIVE_MIN_FREE_PCT`) fit the filesystem the store is on, and
/// if not, by how much: what `zig-runner --check` refuses as overallocation. The caps together
/// with the floor must fit the whole filesystem; and where the store is not made yet, what is
/// free now (the rest is someone else's). A cap of volumes or images of 0 is none: then only
/// the floor bounds them, and with no floor nothing does.
const Fit = union(enum) {
    fits,
    /// The caps and the floor are more than the filesystem: `need` bytes against `room`.
    over_total: struct { need: u64, room: u64 },
    /// The caps and the floor are more than is free now, on a filesystem whose store is not made
    /// yet: what is there is someone else's.
    over_free: struct { need: u64, room: u64 },
    /// Less than the floor is free already: every job's end would evict to get back to it.
    under_floor: struct { free: u64, floor: u64 },
    /// A cap of 0 and no floor: nothing bounds what the store may take.
    unbounded,
    /// A cap of 0 with a floor: only the floor bounds the uncapped part. The rest fits.
    floor_only,
};

pub fn capsFit(store_max: u64, lim: Limits, fs: Space, store_made: bool) Fit {
    const floor_bytes = fs.total / 100 * lim.min_free_pct;
    if (fs.available < floor_bytes) return .{ .under_floor = .{ .free = fs.available, .floor = floor_bytes } };
    const uncapped = lim.volumes_max_bytes == 0 or lim.images_max_bytes == 0;
    if (uncapped and lim.min_free_pct == 0) return .unbounded;
    const need = store_max +| lim.volumes_max_bytes +| lim.images_max_bytes +| floor_bytes;
    if (need > fs.total) return .{ .over_total = .{ .need = need, .room = fs.total } };
    // The floor is counted against all the filesystem holds; what is free now must take the
    // caps on top of it.
    if (!store_made and need -| floor_bytes > fs.available -| floor_bytes)
        return .{ .over_free = .{ .need = need -| floor_bytes, .room = fs.available -| floor_bytes } };
    return if (uncapped) .floor_only else .fits;
}

test "the store's caps and floor fit its filesystem, or how they do not" {
    const gb: u64 = 1 << 30;
    const defaults: Limits = .{ .min_free_pct = shipped_min_free_pct };
    const store_max = Store.default_max_bytes;
    // The defaults (10 + 16 + 8 GiB, and 10%) on a 100 GiB disk, half free.
    const big: Space = .{ .total = 100 * gb, .available = 50 * gb, .fs_type = 0 };
    try std.testing.expectEqual(Fit.fits, capsFit(store_max, defaults, big, false));
    // On a 32 GiB one they are overallocated: 34 GiB of caps and 3.2 of floor.
    const small: Space = .{ .total = 32 * gb, .available = 30 * gb, .fs_type = 0 };
    const over = capsFit(store_max, defaults, small, true);
    try std.testing.expectEqual(34 * gb + small.total / 100 * 10, over.over_total.need);
    try std.testing.expectEqual(small.total, over.over_total.room);
    // Lowered to fit, they do.
    const lowered: Limits = .{ .volumes_max_bytes = 8 * gb, .images_max_bytes = 4 * gb, .min_free_pct = shipped_min_free_pct };
    try std.testing.expectEqual(Fit.fits, capsFit(4 * gb, lowered, small, true));
    // A disk whose other files leave the caps no room: refused before the store is made...
    const full: Space = .{ .total = 100 * gb, .available = 20 * gb, .fs_type = 0 };
    const no_room = capsFit(store_max, defaults, full, false);
    try std.testing.expectEqual(34 * gb, no_room.over_free.need);
    try std.testing.expectEqual(10 * gb, no_room.over_free.room);
    // ...and not once it is, whose own files are in what is used.
    try std.testing.expectEqual(Fit.fits, capsFit(store_max, defaults, full, true));
    // Under the floor already.
    const short: Space = .{ .total = 100 * gb, .available = 5 * gb, .fs_type = 0 };
    try std.testing.expectEqual(5 * gb, capsFit(store_max, defaults, short, true).under_floor.free);
    // No cap on volumes: the floor alone bounds them, and without it nothing does.
    try std.testing.expectEqual(Fit.floor_only, capsFit(store_max, .{ .volumes_max_bytes = 0, .min_free_pct = shipped_min_free_pct }, big, true));
    try std.testing.expectEqual(Fit.unbounded, capsFit(store_max, .{ .volumes_max_bytes = 0, .min_free_pct = 0 }, big, true));
}

/// The entries of the tree areas, what dead runners left of a tree they were making, and stray
/// lock files and sizes removed on the way: `.tmp-<key>` (`ensure`), `<name>.new-<n>`
/// (`volumes.adoptSeed`), each under the entry's lock, which its maker holds while it lives.
fn listTrees(arena: Allocator, io: std.Io, root: []const u8, budget: *Budget) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (tree_areas) |a| {
        const dir_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, a });
        var d = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (try it.next(io)) |e| try names.append(arena, try arena.dupe(u8, e.name));
        for (names.items) |n| {
            const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, n });
            if (std.mem.startsWith(u8, n, ".dead-")) continue;
            if (std.mem.startsWith(u8, n, ".tmp-")) {
                const key = n[".tmp-".len..];
                dropUnfinished(arena, io, full, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, key }), budget);
            } else if (std.mem.indexOf(u8, n, ".new-")) |at| {
                dropUnfinished(arena, io, full, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, n[0..at] }), budget);
            } else if (std.mem.endsWith(u8, n, ".lock")) {
                const entry = full[0 .. full.len - ".lock".len];
                if (!isDir(entry)) dropStray(arena, io, entry);
            } else if (std.mem.endsWith(u8, n, ".size")) {
                if (!isDir(full[0 .. full.len - ".size".len])) std.Io.Dir.cwd().deleteFile(io, full) catch {};
            } else if (isDir(full) and isFile(try std.fmt.allocPrint(arena, "{s}.lock", .{full}))) {
                if (out.items.len >= max_entries) return out.items;
                var e = try entryOf(arena, io, full, a, false, false);
                if (std.mem.eql(u8, a, "oci/images")) e.rank_s += image_grace_s;
                try out.append(arena, e);
            }
        }
    }
    return out.items;
}

/// `tree`, a dead maker's, removed if the lock of the entry it was for is free: as far as the
/// budget goes, and the next pass finds the rest.
fn dropUnfinished(arena: Allocator, io: std.Io, tree: []const u8, entry: []const u8, budget: *Budget) void {
    const lock_path = std.fmt.allocPrint(arena, "{s}.lock", .{entry}) catch return;
    const lock = Store.lockBeside(arena, io, lock_path) catch return;
    defer lock.close(io);
    if (!flock(lock, lock_ex | lock_nb) or !Store.sameFile(lock, lock_path)) return;
    _ = removeSome(arena, tree, io, budget);
}

/// The blobs, with what they take, and their lock's file: they have no job holding them, so an
/// eviction takes `oci/blobs.lock` exclusively, non-blocking, which an unpack holds shared.
const Blobs = struct {
    const Blob = struct { path: []const u8, used_s: i64, bytes: u64 };
    list: []Blob = &.{},
    bytes: u64 = 0,

    /// Blobs evicted, the oldest first, until `over` bytes of them are gone, what a dead runner
    /// left half fetched among them. False when an unpack holds them.
    fn evict(b: *Blobs, arena: Allocator, io: std.Io, root: []const u8, over: u64) bool {
        if (b.list.len == 0) return true;
        const path = std.fmt.allocPrint(arena, "{s}/oci/blobs.lock", .{root}) catch return false;
        const lock = Store.lockBeside(arena, io, path) catch return false;
        defer lock.close(io);
        if (!flock(lock, lock_ex | lock_nb)) return false;
        std.mem.sort(Blob, b.list, {}, struct {
            fn lt(_: void, x: Blob, y: Blob) bool {
                return x.used_s < y.used_s;
            }
        }.lt);
        var freed: u64 = 0;
        for (b.list) |blob| {
            if (freed >= over) break;
            std.Io.Dir.cwd().deleteFile(io, blob.path) catch continue;
            freed += blob.bytes;
        }
        b.bytes -|= freed;
        return true;
    }
};

fn listBlobs(arena: Allocator, io: std.Io, root: []const u8) !Blobs {
    const dir_path = try std.fmt.allocPrint(arena, "{s}/oci/blobs/sha256", .{root});
    var d = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return .{};
    defer d.close(io);
    var out: std.ArrayList(Blobs.Blob) = .empty;
    var total: u64 = 0;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (out.items.len >= max_entries) break;
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, e.name });
        var st: linux.Statx = undefined;
        const z = try arena.dupeSentinel(u8, path, 0);
        const mask: linux.STATX = .{ .TYPE = true, .MTIME = true, .BLOCKS = true };
        if (linux.errno(linux.statx(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, mask, &st)) != .SUCCESS) continue;
        // A temporary file goes as a blob does, oldest first: only a live unpack holds one, and
        // none does while the lock is taken.
        const bytes = st.blocks * 512;
        total += bytes;
        try out.append(arena, .{ .path = path, .used_s = st.mtime.sec, .bytes = bytes });
    }
    return .{ .list = out.items, .bytes = total };
}

const Wait = enum { older_job, too_many_jobs, job_unreadable };

/// Whether the tree half of this pass waits (`jobsInTheWay`), said once if so.
fn treesWait(arena: Allocator, io: std.Io, root: []const u8) bool {
    const wait = jobsInTheWay(arena, io, root) orelse return false;
    std.log.info("native: no tree or blob goes this pass: {s}", .{switch (wait) {
        .older_job => "a job of an older runner is running",
        .too_many_jobs => "jobs/ has too many directories to look at, so one may be an older job",
        .job_unreadable => "a job could not be looked at, so it may be an older one",
    }});
    return true;
}

/// Whether `e`, listed in `parent`, is a directory, looked at when the listing does not say, as on
/// a filesystem that reports DT_UNKNOWN: a job skipped there would be a job not seen.
pub fn isDirEntry(arena: Allocator, parent: []const u8, e: std.Io.Dir.Entry) bool {
    return switch (if (test_unknown_kinds) .unknown else e.kind) {
        .directory => true,
        .unknown => isDir(std.fmt.allocPrint(arena, "{s}/{s}", .{ parent, e.name }) catch return true),
        else => false,
    };
}

/// Whether a job in `jobs/` may be using trees and blobs with nothing to show for it: a runner
/// from before their locks holds none of them, and its unpack not `oci/blobs.lock`, so all of
/// that half of the store waits for its job. Volumes do not: it holds those.
///
/// A job with no mark counts while its lock is held, by the runner that is running it. Free or
/// not there, the job has ended or its runner died, as nothing else lets go of the lock, and
/// `Backend.sweep` removes the directory at the next job's start: an age would only guess at
/// that, and a job may run for days. `.new-` directories do not count: no job uses a tree from
/// one, and nothing removes them. A job that cannot be looked at counts.
fn jobsInTheWay(arena: Allocator, io: std.Io, root: []const u8) ?Wait {
    const cwd = std.Io.Dir.cwd();
    const jobs = std.fmt.allocPrint(arena, "{s}/jobs", .{root}) catch return .job_unreadable;
    var d = cwd.openDir(io, jobs, .{ .iterate = true }) catch |e|
        return if (e == error.FileNotFound) null else .job_unreadable;
    defer d.close(io);
    var seen: usize = 0;
    var it = d.iterate();
    while (it.next(io) catch return .job_unreadable) |e| {
        if (!isDirEntry(arena, jobs, e) or std.mem.startsWith(u8, e.name, ".new-")) continue;
        seen += 1;
        if (seen > max_jobs) return .too_many_jobs;
        const mark = std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ jobs, e.name, job_mark }) catch return .job_unreadable;
        if (isFile(mark)) continue;
        const path = std.fmt.allocPrint(arena, "{s}/{s}/lock", .{ jobs, e.name }) catch return .job_unreadable;
        const lock = cwd.openFile(io, path, .{}) catch |err| {
            if (err == error.FileNotFound) continue;
            return .job_unreadable;
        };
        defer lock.close(io);
        if (!flock(lock, lock_sh | lock_nb)) return .older_job;
    }
    return null;
}

/// What a pinned index's record names when its image is gone: only a shortcut past the registry,
/// which a job would find leads nowhere, and `oci/refs/` would keep for ever.
fn dropRefs(arena: Allocator, io: std.Io, root: []const u8) void {
    const refs = std.fmt.allocPrint(arena, "{s}/oci/refs", .{root}) catch return;
    var d = std.Io.Dir.cwd().openDir(io, refs, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        const p = std.fmt.allocPrint(arena, "{s}/{s}", .{ refs, e.name }) catch return;
        const text = std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(512)) catch continue;
        // A tag's record names the manifest first, then the digest the tag gave and when.
        var words = std.mem.tokenizeAny(u8, text, " \n");
        const manifest = words.next() orelse continue;
        if (!std.mem.startsWith(u8, manifest, "sha256:")) continue;
        const hex = manifest["sha256:".len..];
        const base = std.fmt.allocPrint(arena, "{s}/oci/images/{s}", .{ root, hex }) catch return;
        const rootless = std.fmt.allocPrint(arena, "{s}.rootless", .{base}) catch return;
        if (!isDir(base) and !isDir(rootless)) std.Io.Dir.cwd().deleteFile(io, p) catch {};
    }
}

/// The volumes, stray lock files removed on the way.
fn listVolumes(arena: Allocator, io: std.Io, root: []const u8) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    try walkKeys(arena, io, try std.fmt.allocPrint(arena, "{s}/volumes", .{root}), &out, 0, false, false);
    return out.items;
}

/// The volumes under `dir`, a directory of a key's upper parts. A directory with a lock beside it
/// is a volume, a job's own content, which is never looked into: a volume inside it goes with it
/// (`innerLock`). One without is a part of a key, which no job can reach, so it must look like one:
/// the runner's own, and where a key has parts. Below the name, only an image's and the step user's.
fn walkKeys(arena: Allocator, io: std.Io, dir: []const u8, out: *std.ArrayList(Entry), depth: u32, untrusted: bool, pull_request: bool) !void {
    if (depth > max_key_depth) return;
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (std.mem.startsWith(u8, e.name, ".dead-")) continue;
        try names.append(arena, try arena.dupe(u8, e.name));
    }
    for (names.items) |n| {
        if (depth == max_key_depth and !std.mem.startsWith(u8, n, nested)) continue;
        const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, n });
        // The name is the key's fourth part (`set_up.sharedPrefix`).
        const built = pull_request or (untrusted and depth == 3 and std.mem.startsWith(u8, n, "pr-"));
        // By what it is: a repository may be named `x.lock`.
        if (!isDir(full)) {
            if (std.mem.endsWith(u8, n, ".lock")) {
                const v = full[0 .. full.len - ".lock".len];
                if (!isDir(v)) dropStray(arena, io, v);
            } else if (std.mem.endsWith(u8, n, ".size")) {
                // A crash between the two removals of `forget`.
                if (!isDir(full[0 .. full.len - ".size".len])) std.Io.Dir.cwd().deleteFile(io, full) catch {};
            }
            continue;
        }
        if (!isFile(try std.fmt.allocPrint(arena, "{s}.lock", .{full}))) {
            if (runners(full)) {
                // The scope is the key's third part: the directory listed at depth 2.
                const in_untrusted = untrusted or (depth == 2 and std.mem.eql(u8, n, untrusted_scope));
                try walkKeys(arena, io, full, out, depth + 1, in_untrusted, built);
            }
            continue;
        }
        if (out.items.len >= max_entries) return;
        var e = try entryOf(arena, io, full, "volumes", true, std.mem.indexOf(u8, n, ".private-") != null);
        e.pull_request = built;
        if (!untrusted) e.rank_s += trusted_grace_s;
        try out.append(arena, e);
    }
}

fn entryOf(arena: Allocator, io: std.Io, dir: []const u8, area: []const u8, volume: bool, private: bool) !Entry {
    const used_s = mtime(try std.fmt.allocPrint(arena, "{s}.lock", .{dir})) orelse 0;
    var e: Entry = .{
        .dir = dir,
        .area = area,
        .volume = volume,
        .used_s = used_s,
        .rank_s = used_s,
        .private = private,
    };
    const size = try std.fmt.allocPrint(arena, "{s}.size", .{dir});
    e.measured_s = mtime(size) orelse 0;
    if (e.measured_s == 0) return e;
    const f = Store.openPlain(arena, size) orelse return e;
    defer f.close(io);
    var text: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (text.items.len < resume_max_bytes + buf.len) {
        const got = linux.read(f.handle, &buf, buf.len);
        if (linux.errno(got) != .SUCCESS or got == 0) break;
        text.appendSlice(arena, buf[0..got]) catch return e;
    }
    var lines = std.mem.tokenizeScalar(u8, text.items, '\n');
    e.bytes = std.fmt.parseInt(u64, std.mem.trim(u8, lines.next() orelse return e, " "), 10) catch 0;
    const walk = lines.next() orelse return e;
    if (!std.mem.startsWith(u8, walk, "walk ") or now(io) - e.measured_s > resume_max_age_s) return e;
    const walked = std.fmt.parseInt(u64, walk["walk ".len..], 10) catch return e;
    var pending: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |l| {
        // A path is kept with a `/` before it, the walk's root being the one with nothing after.
        if (l[0] != '/') return e;
        pending.append(arena, l[1..]) catch return e;
    }
    e.walked = walked;
    e.pending = pending.items;
    return e;
}

/// Whether `p` is the runner's own: a volume's root is the volumes' range on a root runner.
fn runners(p: []const u8) bool {
    var st: linux.Statx = undefined;
    return lstat(p, &st) and st.uid == linux.geteuid();
}

/// Allocates nothing: `isDir` and `isFile` are asked whether to delete a stray, and an allocation
/// that failed said "no".
fn lstat(p: []const u8, st: *linux.Statx) bool {
    var buf: [linux.PATH_MAX]u8 = undefined;
    const z = Store.cPath(&buf, p) orelse return false;
    const mask: linux.STATX = .{ .TYPE = true, .MTIME = true, .UID = true };
    return linux.errno(linux.statx(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, mask, st)) == .SUCCESS;
}

const isDir = Store.isDir;

fn isFile(p: []const u8) bool {
    var st: linux.Statx = undefined;
    return lstat(p, &st) and st.mode & linux.S.IFMT == linux.S.IFREG;
}

fn mtime(p: []const u8) ?i64 {
    var st: linux.Statx = undefined;
    return if (lstat(p, &st)) st.mtime.sec else null;
}

/// A lock file whose directory is gone, removed so `volumes/` does not keep every key it ever
/// had: under the lock, as a job that opened it just before checks (`volumes.open`).
fn dropStray(arena: Allocator, io: std.Io, dir: []const u8) void {
    const lock = lockOf(arena, io, dir) orelse return;
    defer lock.close(io);
    if (!flock(lock, lock_ex | lock_nb)) return;
    const path = std.fmt.allocPrint(arena, "{s}.lock", .{dir}) catch return;
    if (!Store.sameFile(lock, path) or isDir(dir)) return;
    forget(arena, io, dir);
}

/// The lock file and the size beside `dir` removed, its lock held.
fn forget(arena: Allocator, io: std.Io, dir: []const u8) void {
    for ([_][]const u8{ "lock", "size" }) |what| {
        const p = std.fmt.allocPrint(arena, "{s}.{s}", .{ dir, what }) catch return;
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
    }
}

fn lockOf(arena: Allocator, io: std.Io, dir: []const u8) ?std.Io.File {
    _ = io;
    const path = std.fmt.allocPrint(arena, "{s}.lock", .{dir}) catch return null;
    return Store.openPlain(arena, path);
}

/// What an eviction finds of the volume that may be inside the one it takes.
const Inner = union(enum) {
    /// A job holds it: the outer one stays.
    held,
    /// No job can: its lock's name is taken by a directory, or the volume's own by something else,
    /// and `volumes.open` could make no lock there either.
    none,
    locked: linux.fd_t,
};

/// The lock of the volume that may be inside the volume `dir` is open on, taken exclusively. It
/// goes with the rename, so a job holding it must keep the volume, and one starting now must wait,
/// find the path gone and start over: it is taken even when no such volume is there, made if
/// need be. All this in a directory a job could write, and could have left anything in: through
/// the descriptor, opening no symlink and not waiting on a FIFO, and what is not a regular file
/// is removed, as `volumes.open` would remove it. No job has been using the volume since its own
/// lock was taken, so what is there stays there.
fn innerLock(dir: linux.fd_t) Inner {
    const name: [:0]const u8 = nested ++ ".lock";
    var flags: linux.O = .{
        .ACCMODE = .RDONLY,
        .CREAT = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    };
    for (0..3) |_| {
        const refused = test_no_inodes and flags.CREAT;
        const rc = if (refused) 0 else linux.openat(dir, name, flags, 0o644);
        switch (if (refused) linux.E.NOSPC else linux.errno(rc)) {
            .SUCCESS => {},
            // A symlink.
            .LOOP => {
                _ = linux.unlinkat(dir, name, 0);
                continue;
            },
            // A step may have left the volume's root read-only.
            .ACCES => {
                _ = linux.fchmod(dir, 0o700);
                continue;
            },
            // No room to make it, so it is not there, or `O_CREAT` would have opened it: looked
            // for without. One that cannot be made either, a job cannot have made.
            .NOSPC, .DQUOT => {
                flags.CREAT = false;
                continue;
            },
            .NOENT => if (flags.CREAT) return .held else return .none,
            .ISDIR, .NOTDIR => return .none,
            // Whatever else, a job may hold it for all this can tell: out of descriptors, say.
            else => return .held,
        }
        const fd = std.math.cast(linux.fd_t, rc) orelse return .held;
        var st: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .INO = true };
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &st)) != .SUCCESS or
            st.mode & linux.S.IFMT != linux.S.IFREG)
        {
            _ = linux.close(fd);
            _ = linux.unlinkat(dir, name, 0);
            continue;
        }
        if (linux.errno(linux.flock(fd, lock_ex | lock_nb)) != .SUCCESS) {
            _ = linux.close(fd);
            return .held;
        }
        var named: linux.Statx = undefined;
        if (linux.errno(linux.statx(dir, name, linux.AT.SYMLINK_NOFOLLOW, mask, &named)) == .SUCCESS and
            named.ino == st.ino) return .{ .locked = fd };
        _ = linux.close(fd);
    }
    return .held;
}

/// The directory that holds `dir`, a path under `root`, opened a part at a time through no
/// symlink, or null, also when any part is a volume: what is in one is a job's. All it does to the
/// entry goes through this, so nothing it saw can be swapped under it for another path.
fn openHolder(arena: Allocator, root: []const u8, dir: []const u8) ?linux.fd_t {
    if (dir.len <= root.len or !std.mem.startsWith(u8, dir, root)) return null;
    var fd = Store.openRoot(arena, root) catch return null;
    var parts = std.mem.splitScalar(u8, std.fs.path.dirname(dir[root.len + 1 ..]) orelse "", '/');
    while (parts.next()) |part| {
        const up = fd;
        defer _ = linux.close(up);
        var lock: std.ArrayList(u8) = .empty;
        lock.print(arena, "{s}.lock\x00", .{part}) catch return null;
        const z = lock.items[0 .. lock.items.len - 1 :0];
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(up, z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .SUCCESS) return null;
        fd = Store.openDirAt(up, (arena.dupeSentinel(u8, part, 0) catch return null).ptr) catch return null;
    }
    return fd;
}

/// Evicts one entry no job holds: under its lock, with the lock of the volume inside it if it can
/// have one, renamed away and the rename synced, each through a descriptor. False when a job holds
/// it, or it went already. The tree itself is `removeDead`'s, after the locks are let go: a job
/// starting now has to wait for the rename, not for the delete. `synced` goes false when the
/// rename may not be on disk, so nothing of it is deleted until a sync says it is.
fn evictEntry(arena: Allocator, io: std.Io, root: []const u8, e: Entry, synced: *bool) bool {
    const from = openHolder(arena, root, e.dir) orelse return false;
    defer _ = linux.close(from);
    const area = Store.openRoot(arena, std.fmt.allocPrint(arena, "{s}/{s}", .{ root, e.area }) catch return false) catch return false;
    defer _ = linux.close(area);
    const base = arena.dupeSentinel(u8, std.fs.path.basename(e.dir), 0) catch return false;
    const lock_name = std.fmt.allocPrintSentinel(arena, "{s}.lock", .{base}, 0) catch return false;
    const size_name = std.fmt.allocPrintSentinel(arena, "{s}.size", .{base}, 0) catch return false;
    const lock = Store.openPlainAt(from, lock_name) orelse return false;
    defer lock.close(io);
    if (!flock(lock, lock_ex | lock_nb)) return false;
    // On the file the name is now, and it not used since the walk.
    var held: linux.Statx = undefined;
    var named: linux.Statx = undefined;
    const mask: linux.STATX = .{ .INO = true, .MTIME = true };
    if (linux.errno(linux.statx(lock.handle, "", linux.AT.EMPTY_PATH, mask, &held)) != .SUCCESS or
        linux.errno(linux.statx(from, lock_name, linux.AT.SYMLINK_NOFOLLOW, mask, &named)) != .SUCCESS or
        held.ino != named.ino or named.mtime.sec != e.used_s) return false;
    const fd = Store.openDirAt(from, base) catch return false;
    defer _ = linux.close(fd);
    const inner: Inner = if (e.volume) innerLock(fd) else .none;
    defer switch (inner) {
        .locked => |l| _ = linux.close(l),
        else => {},
    };
    if (inner == .held) return false;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    var dead: [32:0]u8 = undefined;
    const dead_name = std.fmt.bufPrintSentinel(&dead, ".dead-{s}", .{&std.fmt.bytesToHex(raw, .lower)}, 0) catch return false;
    var moved = linux.errno(linux.renameat(from, base, area, dead_name));
    // A step may have left the volume's root read-only, and a move to another directory writes
    // its `..`. Only then: a rename that fails must not change a volume that stays.
    if (moved == .ACCES) {
        _ = linux.fchmod(fd, 0o700);
        moved = linux.errno(linux.renameat(from, base, area, dead_name));
    }
    if (moved != .SUCCESS) return false;
    for ([_]linux.fd_t{ from, area }) |d| if (test_sync_fails or linux.errno(linux.fsync(d)) != .SUCCESS) {
        logfmt.warn("evict_sync_failed", "path={f} what=directory", .{logfmt.q(root)});
        synced.* = false;
    };
    if (e.volume) dropLists(arena, io, root, e.dir);
    _ = linux.unlinkat(from, lock_name, 0);
    _ = linux.unlinkat(from, size_name, 0);
    if (e.pull_request) {
        // Up to the key's fourth part, below `volumes/<owner>/<repository>/untrusted`.
        var part = std.fs.path.dirname(e.dir).?;
        while (std.mem.countScalar(u8, part[root.len + 1 ..], '/') >= 4) : (part = std.fs.path.dirname(part).?)
            dropPart(arena, io, part);
    }
    return true;
}

/// The lists of a tool cache's trees, which go with it, and those of the volume inside it. Before its
/// lock does: the next job to open the volume makes them again.
fn dropLists(arena: Allocator, io: std.Io, root: []const u8, dir: []const u8) void {
    const inner = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, nested }) catch return;
    for ([_][]const u8{ dir, inner }) |volume| {
        const lists = tool_trees.listsDir(arena, root, volume) catch return;
        std.Io.Dir.cwd().deleteTree(io, lists) catch |e|
            logfmt.warn("tool_lists_not_removed", "path={f} err={t}", .{ logfmt.q(lists), e });
    }
}

/// A part of a pull request's key above its volume, removed if it is empty: no other has its name.
/// Under its lock, as a job may be making it a volume too (`nested`).
fn dropPart(arena: Allocator, io: std.Io, part: []const u8) void {
    const path = std.fmt.allocPrintSentinel(arena, "{s}.lock", .{part}, 0) catch return;
    if (isFile(path)) return;
    const lock = Store.lockBeside(arena, io, path) catch return;
    defer lock.close(io);
    if (!flock(lock, lock_ex | lock_nb) or !Store.sameFile(lock, path)) return;
    _ = linux.rmdir((arena.dupeSentinel(u8, part, 0) catch return).ptr);
    _ = linux.unlink(path);
}

/// How long `syncDead` takes on top of the sync, and how many it made. Tests.
var test_sync_ms: i64 = 0;
var test_syncs: u32 = 0;
/// Every sync here fails, as on a disk that fails writes. Tests.
var test_sync_fails = false;
/// `innerLock` can make no file, as on a filesystem with no inodes left. Tests.
var test_no_inodes = false;
/// Called between the walks and the tree half of a pass. Tests.
var test_after_walks: ?*const fn () void = null;
/// Every removal fails, as of a tree a mount holds or a file the filesystem will not unlink. Tests.
var test_stuck = false;
/// A walk (`usage`) stops after this many directories, as on a volume too big for its second. Tests.
var test_dirs_max: u32 = 0;
/// Directories the last walk (`usage`) took up to list. Tests: a bound on work that no clock can.
/// Atomic: collects racing below the floor all walk, and each writes it.
var test_dirs_walked = std.atomic.Value(u32).init(0);
/// Levels `removeSome` went down. Tests.
var test_descents: u32 = 0;
/// A directory listing says no entry's kind, as on a filesystem that reports DT_UNKNOWN. Tests.
pub var test_unknown_kinds = false;

/// The filesystem synced if anything is under a dead name, so that a rename it was given by is on
/// disk before anything of it is deleted: the runner that renamed it may have died before it
/// synced (`evictEntry`), and which directory it came from is not known here. Once, a pass; it
/// takes what the disk takes, which no budget can bound. Whether it is safe to delete.
fn syncDead(arena: Allocator, io: std.Io, root: []const u8) bool {
    for (all_areas) |a| {
        const dir_path = std.fmt.allocPrint(arena, "{s}/{s}", .{ root, a }) catch return false;
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (!std.mem.startsWith(u8, e.name, ".dead-")) continue;
            // One that would not go is not worth a sync.
            const p = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, e.name }) catch return false;
            if (Stuck.waiting(io, p)) continue;
            if (test_sync_ms > 0) io.sleep(.fromMilliseconds(test_sync_ms), .awake) catch {};
            test_syncs += 1;
            if (!test_sync_fails and linux.errno(linux.syncfs(dir.handle)) == .SUCCESS) return true;
            logfmt.warn("evict_sync_failed", "path={f} what=dead", .{logfmt.q(dir_path)});
            return false;
        }
    }
    return true;
}

/// The dead trees that would not go, kept in memory for `Limits.stuck_retry_ms`: until then a pass
/// neither tries one again nor syncs the filesystem for it, which a job's end would pay every time,
/// before its result is reported. Not on disk: a restart tries them once, and a tree that
/// stays costs one sync an hour at most. Paths are kept by hash, so a full table costs no memory.
const Stuck = struct {
    const slots = 8;
    var mu: std.Io.Mutex = .init;
    var hashes: [slots]u64 = @splat(0);
    var until_ms: [slots]i64 = @splat(0);

    fn waiting(io: std.Io, path: []const u8) bool {
        const h = std.hash.Wyhash.hash(0, path);
        const t = std.Io.Clock.awake.now(io).toMilliseconds();
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        for (hashes, until_ms) |x, until| if (x == h and t < until) return true;
        return false;
    }

    /// `path` left alone for `ms`; when the table is full, the one that is up soonest is forgotten.
    fn add(io: std.Io, path: []const u8, ms: i64) void {
        const h = std.hash.Wyhash.hash(0, path);
        const t = std.Io.Clock.awake.now(io).toMilliseconds();
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        var pick: usize = 0;
        for (hashes, until_ms, 0..) |x, until, i| {
            if (x == h) {
                pick = i;
                break;
            }
            if (until < until_ms[pick]) pick = i;
        }
        hashes[pick] = h;
        until_ms[pick] = t +| ms;
    }
};

/// Every `.dead-` entry of the area removed, as far as the budget goes. False only when the budget
/// stopped it, which tells the pass to free no more yet: one that cannot be removed is logged and
/// stops nothing, or it would stop every eviction for good; it is left alone for `retry_ms`.
fn removeDead(arena: Allocator, io: std.Io, root: []const u8, name: []const u8, budget: *Budget, retry_ms: i64) bool {
    const dir_path = std.fmt.allocPrint(arena, "{s}/{s}", .{ root, name }) catch return false;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return true;
    defer dir.close(io);
    var dead: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, ".dead-")) continue;
        dead.append(arena, arena.dupe(u8, e.name) catch return false) catch return false;
    }
    for (dead.items) |n| {
        const p = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, n }) catch return false;
        if (Stuck.waiting(io, p)) continue;
        switch (if (test_stuck) .stuck else removeSome(arena, p, io, budget)) {
            .gone => {},
            .spent => return false,
            .stuck => {
                logfmt.warn("evict_not_removed", "path={f}", .{logfmt.q(p)});
                Stuck.add(io, p, retry_ms);
            },
        }
    }
    return true;
}

const Removal = enum { gone, spent, stuck };

/// How many directories `removeSome` keeps open on its way down.
const max_chain = 32;

/// As much of the tree `path` removed as `budget` allows, a directory's entries before it, to any
/// depth, through no symlink. It goes down by name and back by the descriptors it came through, up
/// to `max_chain` of them, never by `..`: so nothing it does can reach above the tree, whatever is
/// moved meanwhile, though nothing should touch a dead tree. Deeper than that, the directory it
/// is about to enter moves up to the tree's top under a name of its own, and the walk goes on from
/// there: what the budget leaves stays under the dead name for a later call, which starts at the
/// top, so a chain deeper than a pass can walk loses some of itself every pass. The name is random,
/// as a job can read its inodes and plant any name it can work out. A name that is no directory
/// just goes.
///
/// Going down a level counts against the least a pass removes, as removing an entry does (F4: a
/// chain of directories with no files removes nothing on the way down, so a pass walked all of it
/// whatever the clock said). A call the budget stops in the middle of a chain also moves the
/// directory it had reached up to the tree's top, so that the next call, which starts there, does
/// not walk the same levels again.
fn removeSome(arena: Allocator, path: []const u8, io: std.Io, budget: *Budget) Removal {
    const up_path = std.fs.path.dirname(path) orelse return .stuck;
    const up = Store.openRoot(arena, up_path) catch return .stuck;
    defer _ = linux.close(up);
    const base = arena.dupeSentinel(u8, std.fs.path.basename(path), 0) catch return .stuck;
    switch (linux.errno(linux.unlinkat(up, base, 0))) {
        .SUCCESS, .NOENT => return .gone,
        .ISDIR, .PERM => {},
        else => return .stuck,
    }
    chmodDir(up, base);
    var chain: [max_chain]linux.fd_t = undefined;
    chain[0] = Store.openDirAt(up, base) catch return .stuck;
    var held: usize = 1;
    defer for (chain[0..held]) |fd| {
        _ = linux.close(fd);
    };
    var name: [256:0]u8 = undefined;
    // The name each directory of the chain has in the one above it, from `chain[1]`.
    var names: [max_chain][256:0]u8 = undefined;
    while (true) {
        const cur = chain[held - 1];
        const down = emptyOut(io, cur, &name, budget) catch |e| {
            if (e == error.Spent) {
                // At held 2 it is a level below the top already.
                if (held > 2) _ = cutUp(io, chain[held - 2], &names[held - 1], chain[0]);
                return .spent;
            }
            logfmt.warn("evict_not_removed", "path={f} err={t}", .{ logfmt.q(path), e });
            return .stuck;
        };
        if (down) |n| {
            const child = Store.openDirAt(cur, n) catch return .stuck;
            budget.took();
            // Wrapping: a counter for tests that a runner doing millions of descents a day would
            // overflow in `ReleaseSafe`, which panics, taking every job of the process with it.
            test_descents +%= 1;
            if (held == max_chain) {
                if (!cutUp(io, cur, n, chain[0])) {
                    _ = linux.close(child);
                    return .stuck;
                }
                for (chain[1..held]) |fd| _ = linux.close(fd);
                held = 1;
            }
            chain[held] = child;
            @memcpy(names[held][0 .. n.len + 1], name[0 .. n.len + 1]);
            held += 1;
            continue;
        }
        if (held == 1) break;
        // Empty now: the listing of the directory above finds it so, and removes it.
        held -= 1;
        _ = linux.close(chain[held]);
    }
    return if (linux.errno(linux.unlinkat(up, base, linux.AT.REMOVEDIR)) == .SUCCESS) .gone else .stuck;
}

/// The directory `name` in `from` moved to the tree's top, `top`, under a random name.
fn cutUp(io: std.Io, from: linux.fd_t, name: [*:0]const u8, top: linux.fd_t) bool {
    for (0..4) |_| {
        var raw: [8]u8 = undefined;
        io.random(&raw);
        var cut: [32:0]u8 = undefined;
        const to = std.fmt.bufPrintSentinel(&cut, ".cut-{s}", .{&std.fmt.bytesToHex(raw, .lower)}, 0) catch return false;
        switch (linux.errno(linux.renameat2(from, name, top, to, .{ .NOREPLACE = true }))) {
            .SUCCESS => return true,
            .EXIST => {},
            else => return false,
        }
    }
    return false;
}

/// The directory `name` in `dir` given its owner's permissions back, so it can be emptied: a step
/// may have left it so, or a rootless runner's. Never through a symlink: through a descriptor on
/// the name itself, which a symlink refuses.
fn chmodDir(dir: linux.fd_t, name: [*:0]const u8) void {
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const rc = linux.openat(dir, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd = std.math.cast(linux.fd_t, rc) orelse return;
    defer _ = linux.close(fd);
    var buf: [32:0]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch return;
    _ = linux.chmod(p, 0o700);
}

/// The directory `fd`'s files unlinked and its empty directories removed, until the first
/// directory with something in it, whose name is returned to go into (`name` holds it); null when
/// nothing is left. `error.Spent` when the budget ran out.
fn emptyOut(io: std.Io, fd: linux.fd_t, name: *[256:0]u8, budget: *Budget) !?[:0]const u8 {
    if (budget.spent()) return error.Spent;
    var it = (std.Io.Dir{ .handle = fd }).iterate();
    var seen: u32 = 0;
    var failed = false;
    while (try it.next(io)) |e| {
        seen +%= 1;
        if (seen % 64 == 0 and budget.spent()) return error.Spent;
        if (e.name.len > 255) return error.NameTooLong;
        @memcpy(name[0..e.name.len], e.name);
        name[e.name.len] = 0;
        const z = name[0..e.name.len :0];
        switch (linux.errno(linux.unlinkat(fd, z, 0))) {
            .SUCCESS, .NOENT => {
                budget.took();
                continue;
            },
            .ISDIR, .PERM => {},
            else => {
                failed = true;
                continue;
            },
        }
        switch (linux.errno(linux.unlinkat(fd, z, linux.AT.REMOVEDIR))) {
            .SUCCESS, .NOENT => {
                budget.took();
                continue;
            },
            .NOTEMPTY, .ACCES, .PERM => {
                chmodDir(fd, z);
                return z;
            },
            else => failed = true,
        }
    }
    if (failed) return error.NotRemoved;
    return null;
}

/// One entry measured, the one that has waited longest: never measured first, then one used
/// since it was measured over `remeasure_s` ago.
fn measureOne(arena: Allocator, io: std.Io, entries: []Entry, remeasure: i64) void {
    var pick: ?*Entry = null;
    const t = now(io);
    for (entries) |*e| {
        if (e.private or e.pull_request) continue;
        const stale = e.measured_s == 0 or e.pending.len > 0 or
            (e.used_s >= e.measured_s and t - e.measured_s >= remeasure);
        if (!stale) continue;
        if (pick == null or e.measured_s < pick.?.measured_s) pick = e;
    }
    const e = pick orelse return;
    _ = measure(arena, io, e, if (e.measured_s == 0) measure_new_ms else measure_again_ms);
}

/// A pull request's volume, measured after every use, as it may have no other: several are new at
/// a job's end. Not while a job holds it, whose output is not in it yet, and a size a job began to
/// use meanwhile is forgotten.
fn measureBuild(arena: Allocator, io: std.Io, e: *Entry, budget: *const Budget) void {
    if (e.private or budget.late()) return;
    if (e.measured_s > e.used_s and e.pending.len == 0) return;
    if (!idle(arena, io, e.*)) return;
    _ = measure(arena, io, e, measure_build_ms);
    if (idle(arena, io, e.*)) return;
    const size = std.fmt.allocPrintSentinel(arena, "{s}.size", .{e.dir}, 0) catch return;
    _ = linux.unlink(size);
}

/// Whether no job holds the volume `e`, or has opened it since it was listed.
fn idle(arena: Allocator, io: std.Io, e: Entry) bool {
    const path = std.fmt.allocPrint(arena, "{s}.lock", .{e.dir}) catch return false;
    const f = Store.openPlain(arena, path) orelse return false;
    defer f.close(io);
    return flock(f, lock_ex | lock_nb) and mtime(path) == e.used_s;
}

/// `e` walked for up to `ms` and the size kept beside it; whether the walk was whole. A walk cut
/// short keeps the directories it has yet to enter beside the size, and the next goes on from
/// there: a volume too big to walk in one pass is counted over several, not for ever by its
/// first second.
fn measure(arena: Allocator, io: std.Io, e: *Entry, ms: i64) bool {
    const from: Walk = if (e.pending.len > 0)
        .{ .bytes = e.walked, .whole = false, .pending = e.pending }
    else
        .{ .bytes = 0, .whole = false };
    const seen = usage(arena, io, e.dir, .init(io, ms), from);
    // Cut short, it is too small: what it saw before, if more, is the better guess.
    e.bytes = if (seen.whole) seen.bytes else @max(seen.bytes, e.bytes);
    e.walked = seen.bytes;
    e.pending = seen.pending;
    e.measured_s = now(io);
    const p = std.fmt.allocPrintSentinel(arena, "{s}.size", .{e.dir}, 0) catch return seen.whole;
    var text: std.ArrayList(u8) = .empty;
    text.print(arena, "{d}\n", .{e.bytes}) catch return seen.whole;
    if (e.pending.len > 0) {
        text.print(arena, "walk {d}\n", .{e.walked}) catch return seen.whole;
        for (e.pending) |l| text.print(arena, "/{s}\n", .{l}) catch return seen.whole;
    }
    // Not synced: lost, it is measured again. Never trusted further than that.
    const flags: linux.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    };
    const rc = linux.open(p, flags, 0o644);
    if (linux.errno(rc) != .SUCCESS) return seen.whole;
    const fd = std.math.cast(linux.fd_t, rc) orelse return seen.whole;
    defer _ = linux.close(fd);
    var done: usize = 0;
    while (done < text.items.len) {
        const w = linux.write(fd, text.items[done..].ptr, text.items.len - done);
        if (linux.errno(w) != .SUCCESS or w == 0) break;
        done += w;
    }
    return seen.whole;
}

/// What a walk found: the bytes on disk so far, whether it saw the whole tree, and when it did
/// not, the directories (below the tree's top) it had yet to enter, if few enough to keep.
const Walk = struct { bytes: u64, whole: bool, pending: []const []const u8 = &.{} };

/// The bytes on disk of the tree `dir`, a file with several links shared among them, through no
/// symlink and to any depth, in a tree jobs may be writing: what vanishes is passed over. Not whole
/// when `budget` or `measure_max_stack` cut it short, or a directory is too deep to name (a path
/// of `PATH_MAX`, which the kernel resolves one component at a time, each directory costing its
/// depth: a chain of directories with no files would overrun any budget that a check every few
/// entries lets through). It goes on from `from`'s directories, counting from its bytes. The
/// clock is asked at every directory, and a directory cut short is left to the next walk whole.
/// What is kept for the next walk is in `out`.
fn usage(out: Allocator, io: std.Io, dir: []const u8, budget: Budget, from: Walk) Walk {
    var pass: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer pass.deinit();
    const a = pass.allocator();
    const root = Store.openRoot(a, dir) catch return .{ .bytes = 0, .whole = false };
    defer _ = linux.close(root);
    var stack: std.ArrayList([]const u8) = .empty;
    var held: usize = 0;
    if (from.pending.len == 0) {
        stack.append(a, "") catch return .{ .bytes = 0, .whole = false };
    } else for (from.pending) |p| {
        held += p.len + @sizeOf([]const u8);
        stack.append(a, a.dupe(u8, p) catch return .{ .bytes = from.bytes, .whole = false }) catch
            return .{ .bytes = from.bytes, .whole = false };
    }
    var total: u64 = from.bytes;
    var whole = true;
    var seen: u32 = 0;
    var dirs: u32 = 0;
    defer test_dirs_walked.store(dirs, .monotonic);
    var name: [256:0]u8 = undefined;
    while (stack.pop()) |rel| {
        // The directory not yet listed is the first to be, next time.
        const before_total = total;
        const before_len = stack.items.len;
        dirs +%= 1;
        if (budget.late() or (test_dirs_max != 0 and dirs > test_dirs_max)) return stopped(out, total, &stack, rel, before_len);
        const fd = if (rel.len == 0) root else Store.openRel(a, root, rel) catch continue;
        defer if (fd != root) {
            _ = linux.close(fd);
        };
        var it = (std.Io.Dir{ .handle = fd }).iterate();
        while (it.next(io) catch null) |e| {
            seen +%= 1;
            if (seen % 64 == 0 and budget.late()) return stopped(out, before_total, &stack, rel, before_len);
            if (e.name.len > 255) continue;
            @memcpy(name[0..e.name.len], e.name);
            name[e.name.len] = 0;
            const z = name[0..e.name.len :0];
            var st: linux.Statx = undefined;
            const mask: linux.STATX = .{ .TYPE = true, .BLOCKS = true, .NLINK = true };
            if (linux.errno(linux.statx(fd, z, linux.AT.SYMLINK_NOFOLLOW, mask, &st)) != .SUCCESS) continue;
            const is_dir = st.mode & linux.S.IFMT == linux.S.IFDIR;
            total +|= st.blocks * 512 / (if (is_dir) 1 else @max(st.nlink, 1));
            if (!is_dir) continue;
            const sub = (if (rel.len == 0)
                a.dupe(u8, e.name)
            else
                std.fmt.allocPrint(a, "{s}/{s}", .{ rel, e.name })) catch return stopped(out, before_total, &stack, rel, before_len);
            if (sub.len >= linux.PATH_MAX - 1) {
                whole = false;
                continue;
            }
            held += sub.len + @sizeOf([]const u8);
            if (held > measure_max_stack) return stopped(out, before_total, &stack, rel, before_len);
            stack.append(a, sub) catch return stopped(out, before_total, &stack, rel, before_len);
        }
    }
    return .{ .bytes = total, .whole = whole };
}

/// A walk stopped in the directory `rel`, to be listed again whole: the bytes counted before it
/// and the directories it had yet to enter (`stack`, cut back to `len` entries, with `rel` put
/// on it), kept in `out` unless they are too many for the size file or a name in them has a line
/// break, in which case the next walk starts over.
fn stopped(out: Allocator, total: u64, stack: *std.ArrayList([]const u8), rel: []const u8, len: usize) Walk {
    stack.shrinkRetainingCapacity(len);
    stack.appendAssumeCapacity(rel);
    var bytes: usize = 0;
    for (stack.items) |p| {
        bytes += p.len + 2;
        if (bytes > resume_max_bytes or std.mem.indexOfScalar(u8, p, '\n') != null)
            return .{ .bytes = total, .whole = false };
    }
    const kept = out.alloc([]const u8, stack.items.len) catch return .{ .bytes = total, .whole = false };
    for (stack.items, kept) |p, *k| k.* = out.dupe(u8, p) catch return .{ .bytes = total, .whole = false };
    return .{ .bytes = total, .whole = false, .pending = kept };
}

// --- tests ---

const testing = std.testing;
const volumes = @import("volumes.zig");

const Fixture = struct {
    a: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    /// The temporary directory's path, which `s.root` may leave for a test of its own.
    home: []const u8,
    s: Store,

    fn init() !*Fixture {
        const f = try testing.allocator.create(Fixture);
        f.a = .init(testing.allocator);
        f.tmp = testing.tmpDir(.{});
        const root = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.a.allocator());
        f.s = .{ .root = root };
        f.home = root;
        return f;
    }

    /// Whatever the test left, a chain of directories too deep to name among it, is removed (an
    /// fd-relative walk from the bottom), and the test's directory must be gone at the end: a
    /// failed or timed-out test leaves nothing for `du` or a file watcher to choke on.
    fn deinit(f: *Fixture) void {
        wipeTree(f.a.allocator(), testing.io, f.home);
        f.tmp.cleanup();
        const gone = if (std.Io.Dir.cwd().statFile(testing.io, f.home, .{})) |_| false else |_| true;
        if (!gone) std.debug.panic("a test's directory is left behind: {s}", .{f.home});
        f.a.deinit();
        testing.allocator.destroy(f);
    }

    fn arena(f: *Fixture) Allocator {
        return f.a.allocator();
    }

    /// A volume with `bytes` in a file, measured, last used `days` ago, let go.
    fn volume(f: *Fixture, name: []const u8, bytes: usize, days: i64) ![]const u8 {
        const v = try f.hold(name);
        defer v.release(testing.io);
        try f.fill(v.dir, bytes);
        try f.age(v.dir, days);
        return v.dir;
    }

    /// As `volume`, in `scope` of the repository.
    fn scoped(f: *Fixture, scope: []const u8, name: []const u8, bytes: usize, days: i64) ![]const u8 {
        const v = try f.holdIn(scope, name);
        defer v.release(testing.io);
        try f.fill(v.dir, bytes);
        try f.age(v.dir, days);
        return v.dir;
    }

    fn hold(f: *Fixture, name: []const u8) !volumes.Volume {
        return f.holdIn("repo", name);
    }

    fn holdIn(f: *Fixture, scope: []const u8, name: []const u8) !volumes.Volume {
        const key = [_][]const u8{ "o", "r", scope, name };
        return volumes.open(f.arena(), testing.io, f.s.root, &key, .shared, null);
    }

    fn fill(f: *Fixture, dir: []const u8, bytes: usize) !void {
        const arena_ = f.arena();
        const data = try arena_.alloc(u8, bytes);
        @memset(data, 'v');
        const cwd = std.Io.Dir.cwd();
        try cwd.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena_, "{s}/f", .{dir}), .data = data });
        try cwd.writeFile(testing.io, .{
            .sub_path = try std.fmt.allocPrint(arena_, "{s}.size", .{dir}),
            .data = try std.fmt.allocPrint(arena_, "{d}\n", .{bytes}),
        });
    }

    fn age(f: *Fixture, dir: []const u8, days: i64) !void {
        try f.back(try std.fmt.allocPrint(f.arena(), "{s}.lock", .{dir}), days * 24 * 60 * 60);
    }

    /// The file `path` as written `secs` ago.
    fn back(f: *Fixture, path: []const u8, secs: i64) !void {
        const p = try f.arena().dupeSentinel(u8, path, 0);
        const sec = now(testing.io) - secs;
        const t = [2]linux.timespec{ .{ .sec = sec, .nsec = 0 }, .{ .sec = sec, .nsec = 0 } };
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, p, &t, 0)));
    }

    fn there(_: *Fixture, dir: []const u8) bool {
        return isDir(dir);
    }

    fn deadLeft(f: *Fixture) !usize {
        var d = try f.tmp.dir.openDir(testing.io, "volumes", .{ .iterate = true });
        defer d.close(testing.io);
        var n: usize = 0;
        var it = d.iterate();
        while (try it.next(testing.io)) |e| n += @intFromBool(std.mem.startsWith(u8, e.name, ".dead-"));
        return n;
    }
};

test "native eviction: the volumes unused longest go, down to the cap, and leave nothing" {
    const f = try Fixture.init();
    defer f.deinit();
    const oldest = try f.volume("oldest", 6000, 30);
    const old = try f.volume("old", 6000, 20);
    const newer = try f.volume("newer", 6000, 10);
    f.s.limits = .{ .volumes_max_bytes = 13_000, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(!f.there(oldest));
    try testing.expect(f.there(old) and f.there(newer));
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
    // Its lock and size went with it: a key no job uses again leaves no trace.
    try testing.expect(mtime(try std.fmt.allocPrint(f.arena(), "{s}.lock", .{oldest})) == null);
    try testing.expect(mtime(try std.fmt.allocPrint(f.arena(), "{s}.size", .{oldest})) == null);
}

test "native eviction: untrusted volumes go before a repository's, however long that one has been idle" {
    const f = try Fixture.init();
    defer f.deinit();
    // The repository's volume is the longest unused, by two days.
    const trusted = try f.scoped("repo", "cargo", 6000, 5);
    const fork_old = try f.scoped("untrusted", "a", 6000, 3);
    const fork_new = try f.scoped("untrusted", "b", 6000, 2);
    // Over the cap by one volume: the longer unused of the forks' goes, not the repository's.
    f.s.limits = .{ .volumes_max_bytes = 13_000, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(f.there(trusted));
    try testing.expect(!f.there(fork_old));
    try testing.expect(f.there(fork_new));
    // Past the grace it is the longest unused as ever.
    const stale = try f.scoped("repo", "stale", 6000, 30);
    run(f.s, testing.io);
    try testing.expect(!f.there(stale));
    try testing.expect(f.there(trusted));
}

test "native eviction: untrusted growth leaves a repository's volume alone within its grace" {
    const f = try Fixture.init();
    defer f.deinit();
    const trusted = try f.scoped("repo", "npm", 6000, 2);
    const fork_names = [_][]const u8{ "a", "b", "c" };
    var forks: [3][]const u8 = undefined;
    for (&forks, fork_names, [_]i64{ 10, 11, 12 }) |*d, name, days| d.* = try f.scoped("untrusted", name, 6000, days);
    f.s.limits = .{ .volumes_max_bytes = 13_000, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(f.there(trusted));
    // The cap is met by the forks' alone: the longest unused two.
    try testing.expect(!f.there(forks[2]) and !f.there(forks[1]));
    try testing.expect(f.there(forks[0]));
}

test "native eviction: untrusted growth in named volumes leaves a repository's named volume alone" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    var dirs: [3][]const u8 = undefined;
    // The repository's volume is the longest unused, by two days.
    for (&dirs, [_][]const u8{ "repo", "untrusted", "untrusted" }, [_][]const u8{ "data", "data", "other" }, [_]i64{ 5, 3, 2 }) |*d, scope, name, days| {
        var v = try volumes.openNamed(arena, testing.io, f.s.root, try volumes.namedKey(arena, "o/r", scope, name), null);
        try v.share();
        try f.fill(v.dir, 6000);
        try f.age(v.dir, days);
        d.* = v.dir;
        v.release(testing.io);
    }
    // Over the cap by one volume: the fork's longer unused goes, not the repository's.
    f.s.limits = .{ .volumes_max_bytes = 13_000, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(f.there(dirs[0]));
    try testing.expect(!f.there(dirs[1]));
    try testing.expect(f.there(dirs[2]));
}

test "native eviction: a volume a job holds stays, and one used today stays over the cap" {
    const f = try Fixture.init();
    defer f.deinit();
    const held = try f.hold("held");
    defer held.release(testing.io);
    try f.fill(held.dir, 6000);
    try f.age(held.dir, 30);
    const today = try f.volume("today", 6000, 0);
    const stale = try f.volume("stale", 6000, 20);
    f.s.limits = .{ .volumes_max_bytes = 1000, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(f.there(held.dir));
    try testing.expect(f.there(today));
    try testing.expect(!f.there(stale));
    // A job's own file is where it left it.
    _ = try std.Io.Dir.cwd().statFile(testing.io, try std.fmt.allocPrint(f.arena(), "{s}/f", .{held.dir}), .{});
}

test "native eviction: what pull requests built keeps to half the cap though used today, and leaves no empty directory" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    // Over the cap on its own and used today: nothing of it can go, and the builds are not for that.
    const trusted = try f.volume("npm", 30_000, 0);
    const shared = try f.scoped("untrusted", "npm", 6000, 0);
    var builds: [4][]const u8 = undefined;
    for (&builds, [_][]const []const u8{
        &.{ "o", "r", "untrusted", "pr-0-toolcache", "pr-image", "runner" },
        try volumes.buildCacheKey(arena, "o/r", "untrusted", "pr-1-", "/c"),
        try volumes.buildCacheKey(arena, "o/r", "untrusted", "pr-2-", "/c"),
        &.{ "o", "r", "untrusted", "pr-3-cargo-target", "runner-0" },
    }, [_]i64{ 300, 240, 180, 120 }) |*d, key, age| {
        const v = try volumes.open(arena, testing.io, f.s.root, key, .shared, null);
        defer v.release(testing.io);
        try f.fill(v.dir, 6000);
        try f.back(try std.fmt.allocPrint(arena, "{s}.lock", .{v.dir}), age);
        d.* = v.dir;
    }
    const lists = try tool_trees.listsDir(arena, f.s.root, builds[0]);
    try std.Io.Dir.cwd().createDirPath(testing.io, lists);
    f.s.limits = .{ .volumes_max_bytes = 24_000, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(f.there(trusted) and f.there(shared));
    var left: u32 = 0;
    for (builds) |d| {
        left += @intFromBool(f.there(d));
        try testing.expectEqual(f.there(d), isDir(std.fs.path.dirname(d).?));
    }
    try testing.expectEqual(@as(u32, 2), left);
    const tools = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/untrusted/pr-0-toolcache", .{f.s.root});
    try testing.expect(!isDir(tools) and !isDir(lists));
}

test "native eviction: what a pull request built stays while its size is not known" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const new = try f.scoped("untrusted", "pr-7-zig-local", 6000, 2);
    const big = try f.scoped("untrusted", "pr-8-zig-local", 6000, 1);
    try std.Io.Dir.cwd().deleteFile(testing.io, try std.fmt.allocPrint(arena, "{s}.size", .{new}));
    var synced = true;
    const budget: Budget = .init(testing.io, 1000);
    try testing.expect(capped(arena, testing.io, f.s.root, try listVolumes(arena, testing.io, f.s.root), 2000, 0, .{}, &budget, &synced, "volumes"));
    try testing.expect(f.there(new) and !f.there(big));
}

test "native eviction: what a pull request built is measured once its job let go, however soon after the last time" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const key = [_][]const u8{ "o", "r", "untrusted", "pr-7-cargo-target", "runner-0" };
    const v = try volumes.open(arena, testing.io, f.s.root, &key, .shared, null);
    const size = try std.fmt.allocPrint(arena, "{s}.size", .{v.dir});
    f.s.limits = .{ .volumes_max_bytes = 2000, .min_free_pct = 0 };
    // Another job's end: the volume is still empty, and would count so for good.
    run(f.s, testing.io);
    try testing.expect(!isFile(size));
    try f.fill(v.dir, 6000);
    // As a pass before this job measured it: small, and just now.
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = size, .data = "1\n" });
    v.release(testing.io);
    try f.back(size, 60);
    run(f.s, testing.io);
    try testing.expect(!f.there(v.dir));
}

test "native eviction: a volume evicted is a new, empty one to the next job" {
    const f = try Fixture.init();
    defer f.deinit();
    const dir = try f.volume("npm", 6000, 30);
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(!f.there(dir));
    const again = try f.hold("npm");
    defer again.release(testing.io);
    try testing.expectEqualStrings(dir, again.dir);
    try testing.expect(f.there(dir));
    var d = try std.Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    try testing.expect(try it.next(testing.io) == null);
}

test "native eviction: a job container's named volume goes as a cache volume does, unless in use" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const key = try volumes.namedKey(arena, "o/r", "repo", "data");
    var v = try volumes.openNamed(arena, testing.io, f.s.root, key, null);
    try v.share();
    try f.fill(v.dir, 6000);
    try f.age(v.dir, 30);
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0 };
    // In use: it stays, whatever the cap says.
    run(f.s, testing.io);
    try testing.expect(f.there(v.dir));
    v.release(testing.io);
    // Unused for long, it goes, and the next job gets it new, to fill from its image again.
    run(f.s, testing.io);
    try testing.expect(!f.there(v.dir));
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
    var again = try volumes.openNamed(arena, testing.io, f.s.root, key, null);
    defer again.release(testing.io);
    try testing.expect(again.new);
    try again.share();
}

test "native eviction: the disk's floor spares what a job holds, not what was used a moment ago" {
    const f = try Fixture.init();
    defer f.deinit();
    defer resetFloor();
    const today = try f.volume("today", 6000, 0);
    const yesterday = try f.volume("yesterday", 6000, 1);
    const held = try f.hold("held");
    defer held.release(testing.io);
    try f.fill(held.dir, 6000);
    try f.age(held.dir, 30);
    // No cap, and a floor no disk meets: only the disk asks for room.
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 100 };
    run(f.s, testing.io);
    try testing.expect(!f.there(today));
    try testing.expect(!f.there(yesterday));
    try testing.expect(f.there(held.dir));
}

/// A volume as `Fixture.volume` makes it, last used `s` seconds ago.
fn usedAgo(f: *Fixture, name: []const u8, bytes: usize, s: i64) ![]const u8 {
    const dir = try f.volume(name, bytes, 0);
    const p = try std.fmt.allocPrintSentinel(f.arena(), "{s}.lock", .{dir}, 0);
    const sec = now(testing.io) - s;
    const t = [2]linux.timespec{ .{ .sec = sec, .nsec = 0 }, .{ .sec = sec, .nsec = 0 } };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, p, &t, 0)));
    return dir;
}

/// A pass short of `short` bytes, as `floor` takes it.
fn testPass(short: u64) FloorPass {
    return .{ .short = short, .fs = .{ .total = 0, .available = 0, .fs_type = 0 }, .pct = 0 };
}

/// What the floor's tests leave: no filesystem of their own, no lines kept, and the store taken
/// to be above its floor, as a process starts.
fn resetFloor() void {
    test_fs = null;
    test_log = null;
    below.store(false, .release);
    said_stuck.store(false, .release);
}

test "native eviction: under the disk's floor the least recently used go, though all were used minutes ago, until it is above" {
    const f = try Fixture.init();
    defer f.deinit();
    defer resetFloor();
    // A busy hour: everything used in the last ten minutes.
    const m10 = try usedAgo(f, "m10", 6000, 10 * 60);
    const m5 = try usedAgo(f, "m5", 6000, 5 * 60);
    const m3 = try usedAgo(f, "m3", 6000, 3 * 60);
    const m1 = try usedAgo(f, "m1", 6000, 60);
    // A 10% floor on 100,000 bytes, 3,000 free: 7,000 short, which two of them cover.
    test_fs = .{ .total = 100_000, .available = 3_000, .fs_type = 0 };
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 10 };
    run(f.s, testing.io);
    try testing.expect(!f.there(m10) and !f.there(m5));
    try testing.expect(f.there(m3) and f.there(m1));
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
}

test "native eviction: under the disk's floor what a running job holds stays: its volume and its image" {
    const f = try Fixture.init();
    defer f.deinit();
    defer resetFloor();
    const io = testing.io;
    const held = try f.hold("held");
    defer held.release(io);
    try f.fill(held.dir, 6000);
    try f.age(held.dir, 30);
    const image = try testTree(f, "oci/images", "i1", 6000, 30);
    const image_lock = (try OciStore.holdDir(f.arena(), io, image)).?;
    defer image_lock.close(io);
    try f.age(image, 30);
    const free_image = try testTree(f, "oci/images", "i2", 6000, 20);
    const recent = try usedAgo(f, "recent", 6000, 60);
    // Short of more than the store holds: everything that can go goes.
    test_fs = .{ .total = 1 << 30, .available = 0, .fs_type = 0 };
    f.s.limits = .{ .volumes_max_bytes = 0, .images_max_bytes = 0, .min_free_pct = 10 };
    run(f.s, io);
    try testing.expect(f.there(held.dir) and f.there(image));
    try testing.expect(!f.there(free_image) and !f.there(recent));
    // The job's own file is where it left it.
    _ = try std.Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(f.arena(), "{s}/f", .{held.dir}), .{});
    // Again, as every pass under the floor will: still there.
    run(f.s, io);
    try testing.expect(f.there(held.dir) and f.there(image));
}

test "native eviction: going under the floor is said once, with what went and what a job held, and coming back once" {
    const f = try Fixture.init();
    defer f.deinit();
    defer resetFloor();
    const io = testing.io;
    var log: std.Io.Writer.Allocating = .init(f.arena());
    resetFloor();
    test_log = &log;
    const gib: u64 = 1 << 30;
    const old = try usedAgo(f, "old", 6000, 10 * 60);
    const held = try f.hold("held");
    defer held.release(io);
    try f.fill(held.dir, 6000);
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 10 };
    // 1 GiB free of 100: 9 GiB short of the floor.
    test_fs = .{ .total = 100 * gib, .available = gib, .fs_type = 0 };
    run(f.s, io);
    try testing.expect(!f.there(old) and f.there(held.dir));
    const first = log.written();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, first, "\n"));
    try testing.expect(std.mem.startsWith(u8, first, "warn: kind=store_below_floor path="));
    try testing.expect(std.mem.indexOf(u8, first, " free_mib=1024 floor_pct=10 floor_mib=10240 ") != null);
    try testing.expect(std.mem.indexOf(u8, first, " evicted_entries=1 evicted_entry_mib=0 ") != null);
    try testing.expect(std.mem.indexOf(u8, first, " short_mib=9216 held=1 ") != null);
    // Still under it, with only the held volume left: said once that nothing more can go.
    run(f.s, io);
    run(f.s, io);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, log.written(), "\n"));
    try testing.expect(std.mem.indexOf(u8, log.written(), "warn: kind=store_still_below_floor path=") != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), " free_mib=1024 floor_pct=10 stuck=held held=1 ") != null);
    // Room again: said once.
    test_fs = .{ .total = 100 * gib, .available = 50 * gib, .fs_type = 0 };
    run(f.s, io);
    run(f.s, io);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, log.written(), "\n"));
    try testing.expect(std.mem.endsWith(u8, log.written(), "is back above its floor of 10%: 51200 MiB free\n"));
    // And under it again: said again.
    test_fs = .{ .total = 100 * gib, .available = gib, .fs_type = 0 };
    run(f.s, io);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, log.written(), "\n"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, log.written(), "warn: kind=store_below_floor "));
}

test "native eviction: the runner's writes into the store look at the floor between jobs' ends" {
    const f = try Fixture.init();
    defer f.deinit();
    defer resetFloor();
    const io = testing.io;
    try f.tmp.dir.createDirPath(io, "layers");
    const recent = try usedAgo(f, "recent", 6000, 60);
    test_fs = .{ .total = 100_000, .available = 3_000, .fs_type = 0 };
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 10 };
    test_watch = true;
    watch(io, f.s);
    defer {
        disk.onGrowth(null);
        watched_state.store(0, .release);
        test_watch = false;
    }
    // Less than an interval written since the last look: no look.
    const at = disk.testWritten() % disk.check_every;
    if (at + 1 < disk.check_every) {
        disk.grew(1);
        try testing.expect(f.there(recent));
    }
    // An interval written, as a pull's blobs are, with no job's end in between: it goes.
    disk.grew(disk.check_every);
    reaper.drain(io);
    try testing.expect(!f.there(recent));
}

/// Writes zeros into `path` until the filesystem says it is full; the bytes written.
fn fillDisk(path: [:0]const u8) !u64 {
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o644);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd = std.math.cast(linux.fd_t, rc) orelse return error.Unexpected;
    defer _ = linux.close(fd);
    var chunk: [64 * 1024]u8 = @splat(0);
    var total: u64 = 0;
    while (true) {
        const w = linux.write(fd, &chunk, chunk.len);
        switch (linux.errno(w)) {
            .SUCCESS => total += w,
            .NOSPC => return total,
            else => |e| {
                std.debug.print("unexpected {t} while filling the disk\n", .{e});
                return error.Unexpected;
            },
        }
    }
}

// Needs a small filesystem that really fills, which no test can make without privilege: run in a
// mount namespace of its own, as `.github/scripts/test/full-disk-test.sh` does, which sets
// ZIG_RUNNER_FULL_DISK to a directory on it. Skipped everywhere else.
test "native eviction: the disk's floor frees room on a disk that is really full" {
    const f = try Fixture.init();
    defer f.deinit();
    var env = try testing.environ.createMap(f.arena());
    const dir = env.get("ZIG_RUNNER_FULL_DISK") orelse return error.SkipZigTest;
    const arena = f.arena();
    f.s.root = try std.fmt.allocPrint(arena, "{s}/store-{d}", .{ dir, now(testing.io) });
    try std.Io.Dir.cwd().createDirPath(testing.io, f.s.root);
    // Four volumes of 12 MiB, the newest used today, the others days ago; the second never
    // measured (its size file is written when the disk has no room, and may not be).
    const mib = 1024 * 1024;
    const day3 = try f.volume("d3", 12 * mib, 3);
    const day2 = try f.volume("d2", 12 * mib, 2);
    const day1 = try f.volume("d1", 12 * mib, 1);
    const today = try f.volume("today", 12 * mib, 0);
    try std.Io.Dir.cwd().deleteFile(testing.io, try std.fmt.allocPrint(arena, "{s}.size", .{day2}));
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fmt.allocPrint(arena, "{s}/layers", .{f.s.root}));
    const ballast = try std.fmt.allocPrintSentinel(arena, "{s}/ballast", .{f.s.root}, 0);
    const wrote = try fillDisk(ballast);
    var st: linux.Statx = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, ballast, 0, .{ .SIZE = true }, &st)));
    try testing.expectEqual(wrote, st.size);
    // Really full: a file cannot grow, and the floor sees the shortage.
    try testing.expect(shortBy(arena, f.s.root, 20) != null);
    // The job's result cannot be written yet.
    if (std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/early", .{f.s.root}), .data = "x" })) |_| return error.TestUnexpectedResult else |_| {}
    // No cap: only the floor asks for room, a fifth of the disk.
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 20 };
    // As a job's end runs it (`Backend.deinit`): layers first, then these, with the gc lock
    // made on the full disk.
    f.s.collect(arena, testing.io);
    try testing.expect(shortBy(arena, f.s.root, 20) == null);
    // One volume is a little short of a fifth of the disk: the two longest unused go, the one never
    // measured among them (a walk finds its size, though its file could not be written).
    try testing.expect(!f.there(day3) and !f.there(day2));
    try testing.expect(f.there(day1) and f.there(today));
    // Room again: the store takes writes.
    f.s.limits.min_free_pct = 0;
    try f.fill(day1, 1000);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/result", .{f.s.root}), .data = "done" });
}

test "native eviction: a dead runner's private copy goes, a running job's stays" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const key = [_][]const u8{ "o", "r", "repo", "npm" };
    const first = try volumes.open(arena, io, f.s.root, &key, .locked, null);
    defer first.release(io);
    const live = try volumes.open(arena, io, f.s.root, &key, .private, null);
    defer live.release(io);
    try testing.expect(live.private);
    // Its runner gone: the copy and its lock are there, and no one holds the lock.
    const died = try volumes.open(arena, io, f.s.root, &key, .private, null);
    died.lock.close(io);
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(f.there(live.dir) and f.there(first.dir));
    try testing.expect(!f.there(died.dir));
}

test "native eviction: a lock file with no volume goes, and the walk never enters a volume" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const v = try f.volume("npm", 10, 0);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "volumes/o/r/repo/gone.lock", .data = "" });
    // A job's files that look like entries: not the store's.
    const inner = try std.fmt.allocPrint(arena, "{s}/x", .{v});
    try std.Io.Dir.cwd().createDirPath(testing.io, inner);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/x.lock", .{v}), .data = "" });
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "volumes/o/r/repo/gone.lock", .{}));
    try testing.expect(f.there(inner));
}

test "native eviction: a volume inside another goes with it only when neither is in use" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const outer = try f.volume("npm", 6000, 30);
    const key = [_][]const u8{ "o", "r", "repo", "npm", "runner" };
    const v = try volumes.open(arena, io, f.s.root, &key, .shared, null);
    try f.fill(v.dir, 10);
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(f.there(outer) and f.there(v.dir));
    v.release(io);
    // Opening the inner volume counted as a use of the outer one (`volumes.openWaiting` stamps its
    // lock, so that a root user's epoch sees the open), which is the outer one's age too.
    try f.age(outer, 30);
    try f.age(v.dir, 30);
    run(f.s, io);
    try testing.expect(!f.there(v.dir));
}

test "native eviction: a deadline leaves a dead tree for the next pass, and no more goes meanwhile" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const dir = try f.volume("big", 10, 30);
    for (0..300) |i| {
        const d = try std.fmt.allocPrint(arena, "{s}/d{d}", .{ dir, i });
        try std.Io.Dir.cwd().createDirPath(io, d);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/f", .{d}), .data = "x" });
    }
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0, .budget_ms = -1 };
    run(f.s, io);
    try testing.expect(!f.there(dir));
    try testing.expectEqual(@as(usize, 1), try f.deadLeft());
    const next = try f.volume("next", 6000, 20);
    run(f.s, io);
    try testing.expect(f.there(next));
    f.s.limits.budget_ms = 60_000;
    run(f.s, io);
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
}

test "native eviction: removal gets past a tree a step left unreadable, and through a symlink never" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const outside = try std.fmt.allocPrint(arena, "{s}/outside", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(io, outside);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/kept", .{outside}), .data = "k" });
    const dir = try std.fmt.allocPrint(arena, "{s}/tree", .{f.s.root});
    const deep = try std.fmt.allocPrint(arena, "{s}/a/b", .{dir});
    try std.Io.Dir.cwd().createDirPath(io, deep);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/f", .{deep}), .data = "x" });
    try std.Io.Dir.cwd().symLink(io, outside, try std.fmt.allocPrint(arena, "{s}/link", .{deep}), .{});
    for ([_][]const u8{ deep, try std.fmt.allocPrint(arena, "{s}/a", .{dir}) }) |d|
        _ = linux.chmod(try arena.dupeSentinel(u8, d, 0), 0);
    var budget: Budget = .init(io, 60_000);
    try testing.expectEqual(Removal.gone, removeSome(f.arena(), dir, io, &budget));
    try testing.expect(!f.there(dir));
    _ = try std.Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(arena, "{s}/kept", .{outside}), .{});
}

test "native eviction: a volume is measured when new, its size kept beside it" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const v = try f.hold("npm");
    defer v.release(io);
    const data = try arena.alloc(u8, 64 * 1024);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/f", .{v.dir}), .data = data });
    try flushFile(arena, try std.fmt.allocPrint(arena, "{s}/f", .{v.dir}));
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.size", .{v.dir}), arena, .limited(32));
    try testing.expect(try std.fmt.parseInt(u64, std.mem.trim(u8, text, "\n"), 10) >= 60 * 1024);
}

/// Workers racing a store's collects (each worker's after each of its jobs), each doing `one`.
const Race = struct {
    s: Store,
    deadline_ms: i64,
    faults: std.atomic.Value(u32) = .init(0),
    fresh: std.atomic.Value(u32) = .init(0),

    fn fault(r: *Race, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("native eviction race: " ++ fmt ++ "\n", args);
        _ = r.faults.fetchAdd(1, .monotonic);
    }

    fn go(r: *Race, comptime one: fn (*Race, Allocator, usize, usize) anyerror!void) !void {
        var threads: [6]std.Thread = undefined;
        for (&threads, 0..) |*t, i| t.* = try .spawn(.{}, run1, .{ r, one, i });
        for (threads) |t| t.join();
        try testing.expectEqual(@as(u32, 0), r.faults.load(.monotonic));
        try testing.expect(r.fresh.load(.monotonic) > 0);
    }

    fn run1(r: *Race, comptime one: fn (*Race, Allocator, usize, usize) anyerror!void, i: usize) void {
        const io = testing.io;
        var n: usize = 0;
        while (std.Io.Clock.awake.now(io).toMilliseconds() < r.deadline_ms) : (n += 1) {
            var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer a.deinit();
            one(r, a.allocator(), i, n) catch |e| r.fault("worker {d} round {d}: {t}", .{ i, n, e });
            r.s.collect(a.allocator(), io);
        }
    }
};

fn raceVolume(r: *Race, arena: Allocator, i: usize, n: usize) !void {
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const names = [_][]const u8{ "a", "b", "c" };
    const name = names[(i + n) % names.len];
    const v = try volumes.open(arena, io, r.s.root, &.{ "o", "r", "repo", name }, .shared, null);
    defer v.release(io);
    // What a pass will measure, left by the first job to find the volume empty.
    const base = try std.fmt.allocPrint(arena, "{s}/base", .{v.dir});
    if (cwd.access(io, base, .{})) |_| {} else |_| {
        _ = r.fresh.fetchAdd(1, .monotonic);
        cwd.writeFile(io, .{ .sub_path = base, .data = &(@as([8192]u8, @splat('b'))) }) catch |e|
            return r.fault("the volume {s} went while its job writes it: {t}", .{ name, e });
    }
    const own = try std.fmt.allocPrint(arena, "{s}/w{d}-{d}", .{ v.dir, i, n });
    try cwd.writeFile(io, .{ .sub_path = own, .data = "mine" });
    try io.sleep(.fromMilliseconds(std.math.cast(i64, n % 4).?), .awake);
    const back = cwd.readFileAlloc(io, own, arena, .limited(16)) catch |e|
        return r.fault("the volume {s} lost a job's file while it held it: {t}", .{ name, e });
    if (!std.mem.eql(u8, back, "mine")) r.fault("a job's file changed in the volume {s}", .{name});
    try cwd.deleteFile(io, own);
}

test "native eviction: jobs racing collects never lose a volume they hold" {
    const f = try Fixture.init();
    defer f.deinit();
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0, .idle_s = 0, .remeasure_s = 0 };
    try Store.prepare(f.arena(), testing.io, f.s.root, .{ .check_parents = false });
    var r: Race = .{ .s = f.s, .deadline_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 1500 };
    try r.go(raceVolume);
    f.s.limits.budget_ms = 60_000;
    run(f.s, testing.io);
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
}

// --- what a job can do to the directories it can write ---

const Hostile = struct {
    fn p(f: *Fixture, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(f.arena(), fmt, args) catch @panic("out of memory");
    }

    fn write(path: []const u8, data: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(f: *Fixture, path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, f.arena(), .limited(1 << 20));
    }

    fn mkfifo(f: *Fixture, path: []const u8) !void {
        const z = try f.arena().dupeSentinel(u8, path, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, z, linux.S.IFIFO | 0o644, 0)));
    }

    fn mode(f: *Fixture, path: []const u8) !u32 {
        const z = try f.arena().dupeSentinel(u8, path, 0);
        var st: linux.Statx = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .MODE = true }, &st)));
        return st.mode & 0o7777;
    }

    fn agedLink(f: *Fixture, target: []const u8, path: []const u8) !void {
        try std.Io.Dir.cwd().symLink(testing.io, target, path, .{});
        const z = try f.arena().dupeSentinel(u8, path, 0);
        const t = [2]linux.timespec{ .{ .sec = 1, .nsec = 0 }, .{ .sec = 1, .nsec = 0 } };
        _ = linux.utimensat(linux.AT.FDCWD, z, &t, linux.AT.SYMLINK_NOFOLLOW);
    }

    const Pass = struct {
        s: Store,
        done: std.atomic.Value(bool) = .init(false),
        fn go(h: *Pass) void {
            run(h.s, testing.io);
            h.done.store(true, .release);
        }
    };

    /// `run` to its end, failing if it is still blocked after a minute, when the FIFO is opened for
    /// it so that the test can end. Only a pass that hangs waits that long: one that does not is as
    /// slow as the disk, and beside a build it took more than the 3 s it once had.
    fn endsDespite(s: Store, fifo: []const u8) !void {
        var h: Pass = .{ .s = s };
        const t = try std.Thread.spawn(.{}, Pass.go, .{&h});
        const start = std.Io.Clock.awake.now(testing.io).toMilliseconds();
        while (!h.done.load(.acquire) and std.Io.Clock.awake.now(testing.io).toMilliseconds() - start < 60_000)
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        const stuck = !h.done.load(.acquire);
        // Off the stack: with this frame's `Pass` (a `Store` by value) a 4 KiB buffer takes it past a
        // page, and Zig's stack probe at its entry is a read below the stack pointer, which memcheck
        // reports (the nightly's Valgrind job from 11-15).
        const z = try testing.allocator.dupeSentinel(u8, fifo, 0);
        defer testing.allocator.free(z);
        while (!h.done.load(.acquire)) {
            const rc = linux.open(z, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, 0);
            if (linux.errno(rc) != .SUCCESS) continue;
            _ = linux.close(std.math.cast(linux.fd_t, rc).?);
            break;
        }
        t.join();
        try testing.expect(!stuck);
    }
};

test "native eviction: a FIFO a job left at runner.lock in its volume does not hang the pass" {
    const f = try Fixture.init();
    defer f.deinit();
    const dir = try f.volume("victim", 6000, 30);
    const fifo = Hostile.p(f, "{s}/runner.lock", .{dir});
    try Hostile.mkfifo(f, fifo);
    f.s.limits = .{ .volumes_max_bytes = 1000, .min_free_pct = 0 };
    try Hostile.endsDespite(f.s, fifo);
    // Nor does it keep the volume.
    try testing.expect(!f.there(dir));
}

test "native eviction: a FIFO a job left at runner.size in its volume does not hang the pass" {
    const f = try Fixture.init();
    defer f.deinit();
    const v = try f.hold("victim");
    defer v.release(testing.io);
    try std.Io.Dir.cwd().createDirPath(testing.io, Hostile.p(f, "{s}/runner", .{v.dir}));
    try Hostile.write(Hostile.p(f, "{s}/runner.lock", .{v.dir}), "");
    const fifo = Hostile.p(f, "{s}/runner.size", .{v.dir});
    try Hostile.mkfifo(f, fifo);
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 0 };
    try Hostile.endsDespite(f.s, fifo);
}

test "native eviction: a job's symlink at runner.size does not get a file outside the store written" {
    const f = try Fixture.init();
    defer f.deinit();
    const victim = Hostile.p(f, "{s}/host-file", .{f.s.root});
    try Hostile.write(victim, "precious");
    const v = try f.hold("job-writable");
    defer v.release(testing.io);
    // mkdir runner; touch runner.lock; ln -s /host/file runner.size; touch -h -d @1 runner.size
    try std.Io.Dir.cwd().createDirPath(testing.io, Hostile.p(f, "{s}/runner", .{v.dir}));
    try Hostile.write(Hostile.p(f, "{s}/runner.lock", .{v.dir}), "");
    try Hostile.write(Hostile.p(f, "{s}/runner/x", .{v.dir}), "x");
    try Hostile.agedLink(f, victim, Hostile.p(f, "{s}/runner.size", .{v.dir}));
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 0, .remeasure_s = 0 };
    for (0..3) |_| run(f.s, testing.io);
    try testing.expectEqualStrings("precious", try Hostile.read(f, victim));
}

test "native eviction: what a job plants in its volume is no entry of the store" {
    const f = try Fixture.init();
    defer f.deinit();
    const v = try f.hold("job-writable");
    defer v.release(testing.io);
    try std.Io.Dir.cwd().createDirPath(testing.io, Hostile.p(f, "{s}/runner", .{v.dir}));
    try Hostile.write(Hostile.p(f, "{s}/runner.lock", .{v.dir}), "");
    for (try listVolumes(f.arena(), testing.io, f.s.root)) |e|
        try testing.expect(!std.mem.endsWith(u8, e.dir, "/runner"));
}

test "native eviction: a job's symlink at runner.lock neither pins its volume nor makes a file outside" {
    const f = try Fixture.init();
    defer f.deinit();
    const outside = Hostile.p(f, "{s}/outside", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(testing.io, outside);
    const dir = try f.volume("pinned", 6000, 30);
    try std.Io.Dir.cwd().symLink(testing.io, Hostile.p(f, "{s}/new-file", .{outside}), Hostile.p(f, "{s}/runner.lock", .{dir}), .{});
    f.s.limits = .{ .volumes_max_bytes = 1000, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(!f.there(dir));
    try testing.expect(!isFile(Hostile.p(f, "{s}/new-file", .{outside})));
}

test "native eviction: sizes a job wrote count for nothing, however large" {
    const f = try Fixture.init();
    defer f.deinit();
    const neighbour = try f.volume("neighbour", 1000, 30);
    const v = try f.hold("job-writable");
    defer v.release(testing.io);
    try std.Io.Dir.cwd().createDirPath(testing.io, Hostile.p(f, "{s}/runner", .{v.dir}));
    try Hostile.write(Hostile.p(f, "{s}/runner.lock", .{v.dir}), "");
    try Hostile.write(Hostile.p(f, "{s}/runner.size", .{v.dir}), "18446744073709551615\n");
    f.s.limits = .{ .volumes_max_bytes = 1 << 34, .min_free_pct = 0 };
    run(f.s, testing.io);
    try testing.expect(f.there(neighbour));
}

test "native eviction: sizes that do not fit a u64 when added up do not panic" {
    const f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "a", "b" }) |n| {
        const d = try f.volume(n, 10, 0);
        try Hostile.write(Hostile.p(f, "{s}.size", .{d}), "18446744073709551615\n");
    }
    f.s.limits = .{ .volumes_max_bytes = 1 << 34, .min_free_pct = 0 };
    run(f.s, testing.io);
}

test "native eviction: a dead name that is no directory goes, and one that will not go stops nothing" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const outside = Hostile.p(f, "{s}/outside", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(io, outside);
    _ = linux.chmod(try f.arena().dupeSentinel(u8, outside, 0), 0o755);
    const old = try f.volume("old", 6000, 30);
    try std.Io.Dir.cwd().symLink(io, outside, Hostile.p(f, "{s}/volumes/.dead-link", .{f.s.root}), .{});
    try Hostile.write(Hostile.p(f, "{s}/volumes/.dead-file", .{f.s.root}), "x");
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0, .budget_ms = 60_000 };
    run(f.s, io);
    try testing.expectEqual(@as(u32, 0o755), try Hostile.mode(f, outside));
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
    try testing.expect(!f.there(old));
}

/// One level more of a chain, or the test skipped where the filesystem will not make one so deep
/// (overlayfs): a job on it cannot plant the chain either.
/// The tests below build chains of directories tens of thousands deep. Overlayfs refuses them
/// (NAMETOOLONG once the path inside it is too long), and only after building most of the chain: a
/// run in a container spent over nine minutes on the two longest before they were skipped by
/// `goDown`. So they skip at the start there, and say why.
/// Everything below `root` removed, however deep: from the bottom, by names relative to a
/// directory descriptor (the full path is too long to name), one step at a time through `..`.
/// `root` itself stays. Best effort: what cannot be removed is left for the caller to find.
fn wipeTree(arena: Allocator, io: std.Io, root: []const u8) void {
    var names: std.ArrayList([:0]const u8) = .empty;
    const rz = arena.dupeSentinel(u8, root, 0) catch return;
    var cur = Store.openDirAt(linux.AT.FDCWD, rz) catch return;
    defer _ = linux.close(cur);
    while (true) {
        const first: ?[:0]const u8 = first: {
            const again = Store.openDirAt(cur, ".") catch return;
            defer _ = linux.close(again);
            var d: std.Io.Dir = .{ .handle = again };
            var it = d.iterate();
            const e = (it.next(io) catch return) orelse break :first null;
            break :first arena.dupeSentinel(u8, e.name, 0) catch return;
        };
        if (first) |name| {
            switch (linux.errno(linux.unlinkat(cur, name, 0))) {
                .SUCCESS => continue,
                .ISDIR, .PERM => {},
                else => return,
            }
            const down = Store.openDirAt(cur, name) catch return;
            _ = linux.close(cur);
            cur = down;
            names.append(arena, name) catch return;
        } else {
            const name = names.pop() orelse return;
            const up = Store.openDirAt(cur, "..") catch return;
            _ = linux.close(cur);
            cur = up;
            if (linux.errno(linux.unlinkat(cur, name, linux.AT.REMOVEDIR)) != .SUCCESS) return;
        }
    }
}

fn needsDeepDirs(f: *Fixture, depth: usize) !void {
    // Valgrind takes half an hour over the cleanup of a tree this deep, past its job's limit.
    if (depth > 8000 and std.valgrind.runningOnValgrind() != 0) {
        std.debug.print("test skipped: a chain this deep outlasts Valgrind's limit\n", .{});
        return error.SkipZigTest;
    }
    const overlayfs = 0x794c7630;
    var st: [120]u8 align(8) = undefined;
    const fd = std.math.cast(usize, f.tmp.dir.handle) orelse return;
    if (linux.errno(linux.syscall2(.fstatfs, fd, @intFromPtr(&st))) != .SUCCESS) return;
    if (std.mem.readInt(u64, st[0..8], .little) == overlayfs) {
        std.debug.print("test skipped: overlayfs refuses a chain of directories this deep\n", .{});
        return error.SkipZigTest;
    }
}

fn goDown(fd: linux.fd_t) !void {
    const e = linux.errno(linux.mkdirat(fd, "a", 0o755));
    if (e == .NAMETOOLONG) return error.SkipZigTest;
    try testing.expectEqual(linux.E.SUCCESS, e);
}

fn deepChain(f: *Fixture, depth: usize) !void {
    try needsDeepDirs(f, depth);
    const io = testing.io;
    try std.Io.Dir.cwd().createDirPath(io, Hostile.p(f, "{s}/volumes", .{f.s.root}));
    const vz = try f.arena().dupeSentinel(u8, Hostile.p(f, "{s}/volumes", .{f.s.root}), 0);
    const vfd = try Store.openDirAt(linux.AT.FDCWD, vz);
    defer _ = linux.close(vfd);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(vfd, ".dead-chain", 0o755)));
    var fd = try Store.openDirAt(vfd, ".dead-chain");
    defer _ = linux.close(fd);
    for (0..depth) |_| {
        try goDown(fd);
        const n = try Store.openDirAt(fd, "a");
        _ = linux.close(fd);
        fd = n;
    }
}

/// The limits of the long-chain tests, and how many levels. By default the clock stands still and
/// the budget is out from the start, so that a pass removes what the floor says (`least_removed`
/// steps) and no more, whatever the load: a pass that is exactly as long on every machine, which a
/// run's passes can be counted against, and a chain of 2500 levels, which no path can name
/// (PATH_MAX holds 2048 of them). ZIG_TEST_FULL=1: the real clock, a pass of `real_ms` (a loaded
/// machine gets less done in each), and `full_depth` levels.
fn chainLimits(full: bool, real_ms: i64) Limits {
    return .{
        .volumes_max_bytes = 1,
        .min_free_pct = 0,
        .budget_ms = if (full) real_ms else 0,
        .budget_clock_ms = if (full) null else 0,
    };
}

test "native eviction: a chain of directories deeper than a pass gets through goes, a pass at a time" {
    const full = @import("../testing/alloc_failures.zig").full();
    const depth: usize = if (full) 30_000 else 2_500;
    const f = try Fixture.init();
    defer f.deinit();
    try deepChain(f, depth);
    const old = try f.volume("old", 6000, 30);
    f.s.limits = chainLimits(full, 60);
    // The count of passes is bounded whatever the load, so it is the bound that is waited for
    // (not a deadline, which a loaded machine ran past): a pass takes at least `least_removed`
    // steps whatever the clock says, and a level of the chain costs two (a descent and a removal),
    // so no pass gets through fewer than least_removed / 2 levels. What a pass leaves above the
    // level it reached (up to `max_chain` of them) the next descends again, so a level can cost
    // three steps, and the order the cuts are found in varies: 128 to 190 passes of 4000 levels,
    // with the clock still. The most is the bound the test of a chain too deep to name has, a
    // pass for every 16 levels, and a walk whose work per pass grew with the depth would take
    // more. A removal that is stuck fails at the bound.
    const most = depth / 16;
    var passes: usize = 0;
    while (passes <= most and try f.deadLeft() > 0) : (passes += 1) run(f.s, testing.io);
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
    try testing.expect(passes <= most);
    run(f.s, testing.io);
    try testing.expect(!f.there(old));
}

test "native eviction: under the floor, a volume never measured is measured before more go" {
    const f = try Fixture.init();
    defer f.deinit();
    var dirs: [8][]const u8 = undefined;
    for (&dirs, 0..) |*d, i| {
        d.* = try f.volume(Hostile.p(f, "v{d}", .{i}), 4096, 30 + std.math.cast(i64, i).?);
        try std.Io.Dir.cwd().deleteFile(testing.io, Hostile.p(f, "{s}.size", .{d.*}));
        // Each far larger than anything the disk could be short by.
        const big = try std.Io.Dir.cwd().createFile(testing.io, Hostile.p(f, "{s}/big", .{d.*}), .{});
        defer big.close(testing.io);
        try big.writeStreamingAll(testing.io, &(@as([65536]u8, @splat('x'))));
    }
    const short: u64 = 60 * 1024;
    var left = testPass(short);
    var synced = true;
    var budget: Budget = .init(testing.io, 5000);
    _ = floor(f.arena(), testing.io, f.s.root, try listVolumes(f.arena(), testing.io, f.s.root), &left, &budget, &synced);
    var there: usize = 0;
    for (dirs) |d| there += @intFromBool(f.there(d));
    try testing.expectEqual(@as(usize, 7), there);
}

test "native eviction: a pass stops evicting when its budget is spent" {
    const f = try Fixture.init();
    defer f.deinit();
    for (0..50) |i| _ = try f.volume(Hostile.p(f, "v{d}", .{i}), 16, 30);
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0, .budget_ms = -1 };
    run(f.s, testing.io);
    try testing.expectEqual(@as(usize, 1), try f.deadLeft());
}

test "native eviction: a volume used since the walk saw it stays" {
    const f = try Fixture.init();
    defer f.deinit();
    const dir = try f.volume("v", 6000, 30);
    const entries = try listVolumes(f.arena(), testing.io, f.s.root);
    try f.age(dir, 0);
    try testing.expect(!evictOne(f, entries[0]));
    try testing.expect(f.there(dir));
}

test "native eviction: a repository named like a lock or a size is counted" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const key = [_][]const u8{ "o", "r.lock", "repo", "npm" };
    const v = try volumes.open(arena, testing.io, f.s.root, &key, .shared, null);
    v.release(testing.io);
    const size = [_][]const u8{ "o", "r.size", "repo", "npm" };
    const w = try volumes.open(arena, testing.io, f.s.root, &size, .shared, null);
    w.release(testing.io);
    try testing.expectEqual(@as(usize, 2), (try listVolumes(arena, testing.io, f.s.root)).len);
}

test "native eviction: a job planting something where a volume's lock goes does not stop a job" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const outer = try f.volume("npm", 10, 0);
    const key = [_][]const u8{ "o", "r", "repo", "npm", "runner" };
    try Hostile.mkfifo(f, Hostile.p(f, "{s}/runner.lock", .{outer}));
    const v = try volumes.open(f.arena(), io, f.s.root, &key, .shared, null);
    v.release(io);
    try testing.expect(isFile(Hostile.p(f, "{s}/runner.lock", .{outer})));
}

test "native eviction: a volume's path that a job turned into a symlink is not followed" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const outside = Hostile.p(f, "{s}/outside", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(io, outside);
    const outer = try f.volume("npm", 10, 0);
    try std.Io.Dir.cwd().symLink(io, outside, Hostile.p(f, "{s}/runner", .{outer}), .{});
    const key = [_][]const u8{ "o", "r", "repo", "npm", "runner" };
    const v = try volumes.open(f.arena(), io, f.s.root, &key, .shared, null);
    defer v.release(io);
    try testing.expect(f.there(v.dir));
}

fn evictOne(f: *Fixture, e: Entry) bool {
    var synced = true;
    return evictEntry(f.arena(), testing.io, f.s.root, e, &synced);
}

test "native eviction: a key's part named like a lock is no sibling's lock" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const key = [_][]const u8{ "o", "r", "repo", "toolcache", "foo" };
    const v = try volumes.open(arena, testing.io, f.s.root, &key, .shared, null);
    defer v.release(testing.io);
    // A job's image is its to name: `…:t` and `…:t.lock`.
    const twin = [_][]const u8{ "o", "r", "repo", "toolcache", "foo.lock" };
    const w = try volumes.open(arena, testing.io, f.s.root, &twin, .shared, null);
    w.release(testing.io);
    try testing.expect(isFile(Hostile.p(f, "{s}.lock", .{v.dir})));
    const again = try volumes.open(arena, testing.io, f.s.root, &key, .shared, null);
    again.release(testing.io);
    for ([_][]const u8{ "x.size", ".dead-1", "y.private-0123456789abcdef" }) |bad| {
        const n = try volumes.component(arena, bad);
        try testing.expect(!std.mem.endsWith(u8, n, ".size") and n[0] != '.');
        try testing.expect(std.mem.indexOf(u8, n, ".private-") == null);
    }
}

test "native eviction: a volume's path holding a file is an error unless a job can have left it" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const key = [_][]const u8{ "o", "r", "repo", "npm" };
    const dir = Hostile.p(f, "{s}/volumes/o/r/repo/npm", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(testing.io, Hostile.p(f, "{s}/volumes/o/r/repo", .{f.s.root}));
    try Hostile.write(dir, "someone's file");
    try testing.expectError(error.VolumeNotMade, volumes.open(arena, testing.io, f.s.root, &key, .shared, null));
    try testing.expectEqualStrings("someone's file", try Hostile.read(f, dir));
}

test "native eviction: a directory with no lock beside it is walked only as a key's part" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const cwd = std.Io.Dir.cwd();
    const key = [_][]const u8{ "o", "r", "repo", "toolcache", "foo" };
    const v = try volumes.open(arena, testing.io, f.s.root, &key, .shared, null);
    defer v.release(testing.io);
    // Its lock file lost, whatever lost it, and what its job left in it.
    try cwd.createDirPath(testing.io, Hostile.p(f, "{s}/sub/npm", .{v.dir}));
    try Hostile.write(Hostile.p(f, "{s}/sub/npm.lock", .{v.dir}), "");
    try cwd.deleteFile(testing.io, Hostile.p(f, "{s}.lock", .{v.dir}));
    for (try listVolumes(arena, testing.io, f.s.root)) |e|
        try testing.expect(!std.mem.endsWith(u8, e.dir, "/npm"));
}

test "native eviction: a symlink swapped into a key's part does not reach another repository" {
    const f = try Fixture.init();
    defer f.deinit();
    const cwd = std.Io.Dir.cwd();
    const other = try f.volume("npm", 10, 30);
    const job = Hostile.p(f, "{s}/volumes/o/mine/repo/name", .{f.s.root});
    try cwd.createDirPath(testing.io, job);
    try cwd.symLink(testing.io, std.fs.path.dirname(other).?, Hostile.p(f, "{s}/sub", .{job}), .{});
    // What the walk would have seen before the swap.
    const used_s = mtime(Hostile.p(f, "{s}.lock", .{other})).?;
    const e: Entry = .{
        .dir = Hostile.p(f, "{s}/sub/npm", .{job}),
        .area = "volumes",
        .volume = true,
        .used_s = used_s,
        .rank_s = used_s,
        .measured_s = 1,
    };
    try testing.expect(!evictOne(f, e));
    try testing.expect(f.there(other));
}

test "native eviction: the descents counter wraps instead of panicking the runner" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    try deepChain(f, 8);
    const dead = Hostile.p(f, "{s}/volumes/.dead-chain", .{f.s.root});
    var budget: Budget = .init(io, 0);
    test_descents = std.math.maxInt(u32);
    // A chain this short may be removed whole: either way the counter wrapped, not panicked.
    _ = removeSome(f.arena(), dead, io, &budget);
    try testing.expect(test_descents < 16);
    test_descents = 0;
}

test "native eviction: a chain of directories with no files is bounded by the budget, and keeps its progress" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const depth = 4000;
    try deepChain(f, depth);
    const dead = Hostile.p(f, "{s}/volumes/.dead-chain", .{f.s.root});
    // A budget that is late already, with the least a pass removes: removing nothing on the way
    // down, the chain used to be walked to its end whatever the clock said.
    var budget: Budget = .init(io, 0);
    test_descents = 0;
    try testing.expectEqual(Removal.spent, removeSome(f.arena(), dead, io, &budget));
    try testing.expect(test_descents <= least_removed);
    // Each call goes on from where the one before stopped, not from the top of the same levels:
    // a level costs a descent and a removal, so a pass of 64 clears about 32.
    var passes: usize = 1;
    while (passes < depth) : (passes += 1) {
        budget = .init(io, 0);
        if (removeSome(f.arena(), dead, io, &budget) == .gone) break;
    }
    try testing.expect(passes <= depth / 16);
    try testing.expect(!f.there(dead));
}

test "native eviction: names a job planted under a dead tree do not stop the removal" {
    const full = @import("../testing/alloc_failures.zig").full();
    const depth: usize = if (full) 20_000 else 2_500;
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const cwd = std.Io.Dir.cwd();
    try needsDeepDirs(f, depth);
    const dead = Hostile.p(f, "{s}/volumes/.dead-9", .{f.s.root});
    const build = Hostile.p(f, "{s}/build", .{f.s.root});
    try cwd.createDirPath(testing.io, dead);
    try cwd.createDirPath(testing.io, build);
    var fd = try Store.openRoot(arena, build);
    const df = try Store.openRoot(arena, dead);
    defer _ = linux.close(df);
    for (0..depth) |_| {
        try goDown(fd);
        const n = try Store.openDirAt(fd, "a");
        _ = linux.close(fd);
        fd = n;
        // A job reads its own inodes.
        var st: linux.Statx = undefined;
        _ = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st);
        var name: [40:0]u8 = undefined;
        const z = try std.fmt.bufPrintSentinel(&name, ".cut-{d}", .{st.ino}, 0);
        const made = linux.openat(df, z, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        _ = linux.close(std.math.cast(linux.fd_t, made).?);
    }
    _ = linux.close(fd);
    try cwd.rename(Hostile.p(f, "{s}/a", .{build}), cwd, Hostile.p(f, "{s}/a", .{dead}), testing.io);
    const old = try f.volume("old", 6000, 30);
    f.s.limits = chainLimits(full, 15);
    // Bounded by passes, not by time: a pass removes at least `least_removed` steps whatever the
    // load, and a level costs a descent, a removal and the planted name, so a loaded machine
    // (the ThreadSanitizer suite's twelve shards, a reviewer's run at load 30, which ran a
    // wall-clock deadline of 120 s out with the tree still there) takes as many passes as any
    // other, only more slowly. A removal that is stuck fails at the bound.
    const most = depth / 12 + 16;
    var passes: usize = 0;
    while (passes <= most and (try f.deadLeft() > 0 or f.there(old))) : (passes += 1) run(f.s, testing.io);
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
    try testing.expect(!f.there(old));
}

test "native eviction: a slow sync does not eat what a pass may delete" {
    const f = try Fixture.init();
    defer f.deinit();
    const dead = Hostile.p(f, "{s}/volumes/.dead-9", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(testing.io, dead);
    for (0..2000) |i| try Hostile.write(Hostile.p(f, "{s}/f{d}", .{ dead, i }), "x");
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 0, .budget_ms = 300, .budget_clock_ms = null };
    test_sync_ms = 400;
    defer test_sync_ms = 0;
    // Each pass gets its time after the sync, so a busy machine only takes more of them: a sync
    // that ate the budget would leave the tree whole for good. Bounded by passes, which every
    // pass's floor of `least_removed` steps limits whatever the load (2000 files and the
    // directory are 32 passes at the least; twice that is allowed), not by a deadline that a loaded machine runs past.
    var passes: usize = 0;
    while (passes < (2001 / least_removed + 1) * 2 and try f.deadLeft() > 0) : (passes += 1) run(f.s, testing.io);
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
}

test "native eviction: an entry no sync can see is left, with descriptors short" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const outer = try f.hold("name");
    outer.release(testing.io);
    const key = [_][]const u8{ "o", "r", "repo", "name", "runner" };
    const inner = try volumes.open(arena, testing.io, f.s.root, &key, .shared, null);
    defer inner.release(testing.io);
    try f.age(outer.dir, 30);
    var e: ?Entry = null;
    for (try listVolumes(arena, testing.io, f.s.root)) |x| {
        if (std.mem.endsWith(u8, x.dir, "/name")) e = x;
    }
    const probe = linux.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
    const free: u64 = probe;
    _ = linux.close(std.math.cast(linux.fd_t, probe).?);
    var old: linux.rlimit = undefined;
    _ = linux.getrlimit(.NOFILE, &old);
    defer _ = linux.setrlimit(.NOFILE, &old);
    // However many descriptors it can have, it must not take the inner volume a job holds.
    for (1..10) |room| {
        const tight: linux.rlimit = .{ .cur = free + room, .max = old.max };
        _ = linux.setrlimit(.NOFILE, &tight);
        const went = evictOne(f, e.?);
        _ = linux.setrlimit(.NOFILE, &old);
        try testing.expect(!went);
        try testing.expect(f.there(inner.dir));
    }
}

test "native eviction: a directory moved out of a dead tree takes no removal out with it" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const outside = Hostile.p(f, "{s}/outside", .{f.s.root});
    try cwd.createDirPath(io, outside);
    try Hostile.write(Hostile.p(f, "{s}/keep", .{outside}), "not in the tree");
    const root = Hostile.p(f, "{s}/volumes/.dead-5", .{f.s.root});
    const c = Hostile.p(f, "{s}/a/b/c", .{root});
    try cwd.createDirPath(io, c);
    for (0..20000) |i| try Hostile.write(Hostile.p(f, "{s}/f{d}", .{ c, i }), "");
    const Mover = struct {
        from: []const u8,
        to: []const u8,
        fn go(m: @This()) void {
            testing.io.sleep(.fromMilliseconds(2), .awake) catch {};
            std.Io.Dir.cwd().rename(m.from, std.Io.Dir.cwd(), m.to, testing.io) catch {};
        }
    };
    const t = try std.Thread.spawn(.{}, Mover.go, .{Mover{ .from = Hostile.p(f, "{s}/a/b", .{root}), .to = Hostile.p(f, "{s}/b", .{outside}) }});
    var budget: Budget = .init(io, 60_000);
    _ = removeSome(f.arena(), root, io, &budget);
    t.join();
    try testing.expectEqualStrings("not in the tree", try Hostile.read(f, Hostile.p(f, "{s}/keep", .{outside})));
}

test "native eviction: giving a directory its permissions back follows no symlink" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const outside = Hostile.p(f, "{s}/outside", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(testing.io, outside);
    _ = linux.chmod(try arena.dupeSentinel(u8, outside, 0), 0o755);
    try std.Io.Dir.cwd().symLink(testing.io, outside, Hostile.p(f, "{s}/link", .{f.s.root}), .{});
    const dir = try Store.openRoot(arena, f.s.root);
    defer _ = linux.close(dir);
    chmodDir(dir, "link");
    try testing.expectEqual(@as(u32, 0o755), try Hostile.mode(f, outside));
    try std.Io.Dir.cwd().createDirPath(testing.io, Hostile.p(f, "{s}/real", .{f.s.root}));
    _ = linux.chmod(try arena.dupeSentinel(u8, Hostile.p(f, "{s}/real", .{f.s.root}), 0), 0);
    chmodDir(dir, "real");
    try testing.expectEqual(@as(u32, 0o700), try Hostile.mode(f, Hostile.p(f, "{s}/real", .{f.s.root})));
}

test "native eviction: past its deadline the floor measures nothing more" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    var dirs: [3][]const u8 = undefined;
    for (&dirs, 0..) |*d, i| {
        d.* = try f.volume(Hostile.p(f, "v{d}", .{i}), 10, 30);
        try std.Io.Dir.cwd().deleteFile(testing.io, Hostile.p(f, "{s}.size", .{d.*}));
    }
    var left = testPass(1 << 40);
    var synced = true;
    var budget: Budget = .init(testing.io, -1);
    try testing.expect(!floor(arena, testing.io, f.s.root, try listVolumes(arena, testing.io, f.s.root), &left, &budget, &synced));
    for (dirs) |d| try testing.expect(!isFile(Hostile.p(f, "{s}.size", .{d})));
}

const OciStore = @import("oci/Store.zig");

const TreeMaker = struct {
    fn make(_: *anyopaque, dir: []const u8) anyerror!void {
        var buf: [4096]u8 = undefined;
        const p = try std.fmt.bufPrint(&buf, "{s}/f", .{dir});
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = p, .data = &(@as([8192]u8, @splat('t'))) });
    }
};

fn testTree(f: *Fixture, kind: []const u8, key: []const u8, bytes: u64, days: i64) ![]const u8 {
    const oci: OciStore = .{ .root = f.s.root };
    try oci.prepare(f.arena(), testing.io);
    try f.tmp.dir.createDirPath(testing.io, kind);
    var unused: u8 = 0;
    const r = try oci.ensure(f.arena(), testing.io, kind, key, .{ .ptr = &unused, .makeFn = TreeMaker.make });
    r.lock.close(testing.io);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fmt.allocPrint(f.arena(), "{s}.size", .{r.dir}),
        .data = try std.fmt.allocPrint(f.arena(), "{d}\n", .{bytes}),
    });
    try f.age(r.dir, days);
    return r.dir;
}

test "native eviction: trees go past their cap, a held one stays, and a rootfs goes before its image" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const old_rootfs = try testTree(f, "rootfs", "r1", 6000, 30);
    // Pulled moments after the rootfs was last used, as every job using it does.
    const its_image = try testTree(f, "oci/images", "i1", 6000, 30);
    const in_use = try testTree(f, "rootfs", "r2", 6000, 40);
    const seed = try testTree(f, "seeds", "x86_64-0.16.0-root", 6000, 20);
    const held = (try OciStore.holdDir(f.arena(), io, in_use)).?;
    defer held.close(io);
    // `holdDir` touched its lock: a pass goes by that, so make it old again, as if used long ago.
    try f.age(in_use, 40);
    f.s.limits = .{ .images_max_bytes = 19_000, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(f.there(in_use));
    try testing.expect(!f.there(old_rootfs));
    try testing.expect(f.there(its_image) and f.there(seed));
    f.s.limits.images_max_bytes = 13_000;
    run(f.s, io);
    try testing.expect(!f.there(its_image));
    try testing.expect(f.there(seed));
    // And the seed goes to the cap too, and to the next job's build.
    f.s.limits.images_max_bytes = 7000;
    run(f.s, io);
    try testing.expect(!f.there(seed));
    // A key used today stays, whatever the cap: the base image is not thrown away on a loop.
    const base = try testTree(f, "oci/images", "i2", 6000, 0);
    f.s.limits.images_max_bytes = 1;
    for (0..3) |_| run(f.s, io);
    try testing.expect(f.there(base));
}

test "native eviction: what a dead maker left goes, what a live one is making stays" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const cwd = std.Io.Dir.cwd();
    const oci: OciStore = .{ .root = f.s.root };
    try oci.prepare(arena, io);
    try cwd.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/seeds", .{f.s.root}));
    for ([_][]const u8{ "rootfs/.tmp-dead", "rootfs/.tmp-live", "seeds/z.new-00" }) |d|
        try f.tmp.dir.createDirPath(io, d);
    const live = try OciStore.lockDir(arena, io, try std.fmt.allocPrint(arena, "{s}/rootfs/live", .{f.s.root}), 2);
    defer live.close(io);
    f.s.limits = .{ .images_max_bytes = 0, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "rootfs/.tmp-dead", .{}));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "seeds/z.new-00", .{}));
    try f.tmp.dir.access(io, "rootfs/.tmp-live", .{});
    // And the locks those dead makers' sweeps took or made go next time.
    run(f.s, io);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "rootfs/dead.lock", .{}));
    try f.tmp.dir.access(io, "rootfs/live.lock", .{});
}

test "native eviction: the blobs go first, the oldest first, and not while an image unpacks" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const oci: OciStore = .{ .root = f.s.root };
    try oci.prepare(arena, io);
    const image = try testTree(f, "oci/images", "i1", 1000, 30);
    const names = [_][]const u8{ "old", "new" };
    for (names, [_]i64{ 1000, 2000 }) |n, sec| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/oci/blobs/sha256/{s}", .{ f.s.root, n }, 0);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = &(@as([40960]u8, @splat('b'))) });
        const t = [2]linux.timespec{ .{ .sec = sec, .nsec = 0 }, .{ .sec = sec, .nsec = 0 } };
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, p, &t, 0)));
    }
    f.s.limits = .{ .images_max_bytes = 50_000, .volumes_max_bytes = 0, .min_free_pct = 0 };
    const unpacking = try std.Io.Dir.cwd().createFile(io, try oci.blobsLock(arena), .{ .truncate = false });
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(unpacking.handle, 1)));
    run(f.s, io);
    try f.tmp.dir.access(io, "oci/blobs/sha256/old", .{});
    unpacking.close(io);
    run(f.s, io);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "oci/blobs/sha256/old", .{}));
    try f.tmp.dir.access(io, "oci/blobs/sha256/new", .{});
    try testing.expect(f.there(image));
}

test "native eviction: a pin's record goes with its image, and one whose image is here stays" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const hex_gone: [64]u8 = @splat('a');
    const hex_kept: [64]u8 = @splat('b');
    const oci: OciStore = .{ .root = f.s.root };
    try oci.prepare(arena, io);
    const gone = try testTree(f, "oci/images", &hex_gone, 1000, 30);
    _ = try testTree(f, "oci/images", &hex_kept, 1000, 0);
    for ([_][]const u8{ &hex_gone, &hex_kept }) |h|
        try f.tmp.dir.writeFile(io, .{
            .sub_path = try std.fmt.allocPrint(arena, "oci/refs/{s}.amd64", .{h}),
            .data = try std.fmt.allocPrint(arena, "sha256:{s}", .{h}),
        });
    f.s.limits = .{ .images_max_bytes = 1500, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(!f.there(gone));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "oci/refs/" ++ hex_gone ++ ".amd64", .{}));
    try f.tmp.dir.access(io, "oci/refs/" ++ hex_kept ++ ".amd64", .{});
}

test "native eviction: a tag's record (manifest, digest, time: over 128 bytes) goes with its image too" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const hex_gone: [64]u8 = @splat('a');
    const hex_kept: [64]u8 = @splat('b');
    const oci: OciStore = .{ .root = f.s.root };
    try oci.prepare(arena, io);
    const gone = try testTree(f, "oci/images", &hex_gone, 1000, 30);
    _ = try testTree(f, "oci/images", &hex_kept, 1000, 0);
    for ([_][]const u8{ &hex_gone, &hex_kept }) |h| {
        const text = try std.fmt.allocPrint(arena, "sha256:{s} sha256:{s} 1700000000\n", .{ h, h });
        try testing.expect(text.len > 128);
        try f.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "oci/refs/tag-{s}.amd64", .{h}), .data = text });
    }
    f.s.limits = .{ .images_max_bytes = 1500, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(!f.there(gone));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "oci/refs/tag-" ++ hex_gone ++ ".amd64", .{}));
    try f.tmp.dir.access(io, "oci/refs/tag-" ++ hex_kept ++ ".amd64", .{});
}

fn raceTree(r: *Race, arena: Allocator, i: usize, n: usize) !void {
    const io = testing.io;
    const oci: OciStore = .{ .root = r.s.root };
    const keys = [_][]const u8{ "a", "b", "c" };
    const key = keys[(i + n) % keys.len];
    const got = try oci.ensure(arena, io, "rootfs", key, .{ .ptr = r, .makeFn = TreeMaker.make });
    defer got.lock.close(io);
    if (got.made) _ = r.fresh.fetchAdd(1, .monotonic);
    const file = try std.fmt.allocPrint(arena, "{s}/f", .{got.dir});
    for (0..2) |_| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(16 << 10)) catch |e|
            return r.fault("the tree {s} went while a job held it: {t}", .{ key, e });
        if (text.len != 8192) r.fault("the tree {s} is {d} bytes", .{ key, text.len });
        try io.sleep(.fromMilliseconds(std.math.cast(i64, n % 3).?), .awake);
    }
}

test "native eviction: a rootfs's fingerprint does not move while a sibling sharing its files goes" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const store = f.s.root;
    const r1 = try std.fmt.allocPrint(arena, "{s}/rootfs/k/rootfs", .{store});
    const dead = try std.fmt.allocPrint(arena, "{s}/rootfs/.dead-1", .{store});
    try cwd.createDirPath(io, r1);
    try cwd.createDirPath(io, dead);
    for (0..2000) |i| {
        const src = try std.fmt.allocPrintSentinel(arena, "{s}/f{d}", .{ r1, i }, 0);
        const lnk = try std.fmt.allocPrintSentinel(arena, "{s}/f{d}", .{ dead, i }, 0);
        try cwd.writeFile(io, .{ .sub_path = src, .data = "x" });
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.link(src, lnk)));
    }
    const first = try Store.rootfsFingerprint(arena, io, r1, store);
    // A pass cut short, as often as it takes.
    while (true) {
        var budget: Budget = .init(io, 1);
        if (removeSome(arena, dead, io, &budget) == .gone) break;
        try testing.expectEqualSlices(u8, &first, &try Store.rootfsFingerprint(arena, io, r1, store));
    }
    try testing.expectEqualSlices(u8, &first, &try Store.rootfsFingerprint(arena, io, r1, store));
}

test "native eviction: jobs racing collects never lose a tree they hold, and make one at a time" {
    const f = try Fixture.init();
    defer f.deinit();
    const oci: OciStore = .{ .root = f.s.root };
    try oci.prepare(f.arena(), testing.io);
    f.s.limits = .{ .images_max_bytes = 1, .volumes_max_bytes = 0, .min_free_pct = 0, .idle_s = 0, .remeasure_s = 0 };
    try Store.prepare(f.arena(), testing.io, f.s.root, .{ .check_parents = false });
    var r: Race = .{ .s = f.s, .deadline_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 1500 };
    try r.go(raceTree);
}

test "native eviction: a job that waited on a lock an eviction removed does not hold what is there now" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const oci: OciStore = .{ .root = f.s.root };
    try oci.prepare(arena, io);
    const dir = try testTree(f, "rootfs", "k", 10, 0);
    const lock_path = try std.fmt.allocPrint(arena, "{s}.lock", .{dir});
    // An eviction under way: the lock held exclusively, the job waiting on it.
    const eviction = try OciStore.lockDir(arena, io, dir, lock_ex);
    const Job = struct {
        got: ?std.Io.File = null,
        fn run1(j: *@This(), path: []const u8) void {
            var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer a.deinit();
            j.got = OciStore.holdDir(a.allocator(), testing.io, path) catch null;
        }
    };
    var job: Job = .{};
    const t: std.Thread = try .spawn(.{}, Job.run1, .{ &job, dir });
    try io.sleep(.fromMilliseconds(100), .awake);
    // It renames the tree, removes the lock file and lets go, and another runner makes the key
    // again meanwhile, with a lock file of its own.
    try std.Io.Dir.cwd().deleteFile(io, lock_path);
    const again = try OciStore.lockDir(arena, io, dir, 1);
    defer again.close(io);
    eviction.close(io);
    t.join();
    defer job.got.?.close(io);
    try testing.expect(Store.sameFile(job.got.?, lock_path));
}

test "native eviction: a pass syncs the filesystem once, however many areas have something dead" {
    const f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "volumes", "rootfs", "oci/images", "seeds" }) |a|
        try std.Io.Dir.cwd().createDirPath(testing.io, Hostile.p(f, "{s}/{s}/.dead-1", .{ f.s.root, a }));
    f.s.limits = .{ .volumes_max_bytes = 0, .images_max_bytes = 0, .min_free_pct = 0 };
    test_syncs = 0;
    run(f.s, testing.io);
    try testing.expectEqual(@as(u32, 1), test_syncs);
    for ([_][]const u8{ "rootfs", "oci/images", "seeds" }) |a|
        try testing.expect(!f.there(Hostile.p(f, "{s}/{s}/.dead-1", .{ f.s.root, a })));
}

test "native eviction: a rootfs an operator keeps under the store is fingerprinted as any other" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const op = Hostile.p(f, "{s}/rootfs", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(testing.io, Hostile.p(f, "{s}/usr/bin", .{op}));
    const deep = Hostile.p(f, "{s}/usr/bin/tool", .{op});
    try Hostile.write(deep, "v1");
    const stamp = try arena.dupeSentinel(u8, Hostile.p(f, "{s}/{s}", .{ op, Store.rootfs_stamp }), 0);
    try Hostile.write(stamp, "");
    const was = try Store.testCtime(stamp);
    const before = try Store.rootfsFingerprint(arena, testing.io, op, f.s.root);
    try Hostile.write(deep, "v2");
    // Touched as the recipe does, until its ctime shows it (`Store.testChangeUntilCtimeMoves`).
    const touch = struct {
        fn touch(path: [:0]const u8) anyerror!void {
            try Hostile.write(path, "");
        }
    }.touch;
    try Store.testChangeUntilCtimeMoves(stamp, was, touch);
    try testing.expect(!std.mem.eql(u8, &before, &try Store.rootfsFingerprint(arena, testing.io, op, f.s.root)));
}

test "native eviction: a sync that fails stops the pass: nothing more goes until what went is gone" {
    const f = try Fixture.init();
    defer f.deinit();
    const dirs = [_][]const u8{
        try f.volume("v0", 6000, 30),
        try f.volume("v1", 6000, 20),
        try f.volume("v2", 6000, 10),
    };
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0 };
    test_sync_fails = true;
    defer test_sync_fails = false;
    // The rename's own sync fails: it stops at the one, and deletes nothing of it.
    run(f.s, testing.io);
    try testing.expectEqual(@as(usize, 1), try f.deadLeft());
    try testing.expect(!f.there(dirs[0]) and f.there(dirs[1]) and f.there(dirs[2]));
    // And a pass that cannot sync what is dead does nothing, however often it runs.
    for (0..4) |_| run(f.s, testing.io);
    try testing.expectEqual(@as(usize, 1), try f.deadLeft());
    try testing.expect(f.there(dirs[1]) and f.there(dirs[2]));
    test_sync_fails = false;
    run(f.s, testing.io);
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
}

test "native eviction: with no inodes left, a volume with no inner lock can still go" {
    const f = try Fixture.init();
    defer f.deinit();
    const dir = try f.volume("v", 6000, 30);
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0 };
    test_no_inodes = true;
    defer test_no_inodes = false;
    run(f.s, testing.io);
    try testing.expect(!f.there(dir));
}

test "native eviction: with no inodes left, a held inner volume still keeps the outer" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const outer = try f.volume("name", 6000, 30);
    const key = [_][]const u8{ "o", "r", "repo", "name", "runner" };
    const inner = try volumes.open(arena, testing.io, f.s.root, &key, .shared, null);
    defer inner.release(testing.io);
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0 };
    test_no_inodes = true;
    defer test_no_inodes = false;
    run(f.s, testing.io);
    try testing.expect(f.there(outer) and f.there(inner.dir));
}

test "native eviction: a late floor passes over a volume never measured for one it knows" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    const unknown = try f.volume("unknown", 10, 40);
    try std.Io.Dir.cwd().deleteFile(testing.io, Hostile.p(f, "{s}.size", .{unknown}));
    const known = try f.volume("known", 10, 30);
    var left = testPass(1 << 40);
    var synced = true;
    var budget: Budget = .init(testing.io, -1);
    try testing.expect(floor(arena, testing.io, f.s.root, try listVolumes(arena, testing.io, f.s.root), &left, &budget, &synced));
    try testing.expect(f.there(unknown) and !f.there(known));
    try testing.expect(!isFile(Hostile.p(f, "{s}.size", .{unknown})));
}

test "native eviction: repositories whose names were rewritten do not share a volume" {
    const f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena();
    for ([_][2][]const u8{ .{ "x.lock", "x.lock_" }, .{ ".github", "_.github" }, .{ "a.private-b", "a-private-b" } }) |p| {
        const v = try volumes.open(arena, testing.io, f.s.root, &.{ "o", p[0], "repo", "zig-local" }, .shared, null);
        defer v.release(testing.io);
        const w = try volumes.open(arena, testing.io, f.s.root, &.{ "o", p[1], "repo", "zig-local" }, .shared, null);
        defer w.release(testing.io);
        try testing.expect(!std.mem.eql(u8, v.dir, w.dir));
    }
}

test "native eviction: no two repository names are one directory, and none reads as the store's" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // A repository's name is letters, digits, `.`, `-` and `_`: every way of putting together what
    // a rewrite looks for, and what a rewrite could have made.
    const tokens = [_][]const u8{ ".", "-", "_", "a", ".lock", ".size", ".private-", "private-", ".dead-", "lock", "size" };
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(arena, "");
    var from: usize = 0;
    for (0..4) |_| {
        const to = names.items.len;
        for (from..to) |i| for (tokens) |t| try names.append(arena, try std.mem.concat(arena, u8, &.{ names.items[i], t }));
        from = to;
    }
    for (names.items) |n| {
        const c = try volumes.component(arena, n);
        try testing.expect(c.len > 0 and c[0] != '.' and std.mem.indexOfScalar(u8, c, '/') == null);
        try testing.expect(!std.mem.endsWith(u8, c, ".lock") and !std.mem.endsWith(u8, c, ".size"));
        try testing.expect(std.mem.indexOf(u8, c, ".private-") == null);
        const got = try seen.getOrPut(arena, c);
        if (got.found_existing and !std.mem.eql(u8, got.value_ptr.*, n)) {
            std.debug.print("{s} and {s} are both {s}\n", .{ got.value_ptr.*, n, c });
            return error.TestUnexpectedResult;
        }
        got.value_ptr.* = n;
    }
}

/// A job's directory as `Backend.initWhy` leaves it, or with no mark as a runner before the mark
/// does; its lock taken, as its runner holds it until its end.
fn testJob(f: *Fixture, id: []const u8, marked: bool) !std.Io.File {
    const io = testing.io;
    try f.tmp.dir.createDirPath(io, try std.fmt.allocPrint(f.arena(), "jobs/{s}/W", .{id}));
    if (marked) try f.tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(f.arena(), "jobs/{s}/{s}", .{ id, job_mark }),
        .data = "",
    });
    const lock = try f.tmp.dir.createFile(io, try std.fmt.allocPrint(f.arena(), "jobs/{s}/lock", .{id}), .{});
    try testing.expect(flock(lock, lock_ex | lock_nb));
    return lock;
}

test "native eviction: an older runner's job keeps the trees and blobs, and volumes still go" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const tree = try testTree(f, "rootfs", "r1", 6000, 30);
    const volume = try f.volume("v", 6000, 30);
    try f.tmp.dir.createDirPath(io, "oci/blobs/sha256");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "oci/blobs/sha256/old", .data = "blob" });
    // What the tree half tidies is left too: an older maker takes a lock without looking again.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "rootfs/making.lock", .data = "" });
    try f.tmp.dir.createDirPath(io, "oci/refs");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "oci/refs/gone", .data = "sha256:gone\n" });
    const job = try testJob(f, "old", false);
    defer job.close(io);
    f.s.limits = .{ .images_max_bytes = 1, .volumes_max_bytes = 1, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(!f.there(volume));
    try testing.expect(f.there(tree));
    try f.tmp.dir.access(io, "oci/blobs/sha256/old", .{});
    try f.tmp.dir.access(io, "rootfs/making.lock", .{});
    try f.tmp.dir.access(io, "oci/refs/gone", .{});
}

test "native eviction: a disk short of room takes volumes, not trees, past an older runner's job" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const tree = try testTree(f, "rootfs", "r1", 6000, 30);
    const volume = try f.volume("v", 6000, 30);
    try f.tmp.dir.createDirPath(io, "oci/blobs/sha256");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "oci/blobs/sha256/old", .data = "blob" });
    const job = try testJob(f, "old", false);
    defer job.close(io);
    f.s.limits = .{ .images_max_bytes = 0, .volumes_max_bytes = 0, .min_free_pct = 100 };
    run(f.s, io);
    try testing.expect(!f.there(volume));
    try testing.expect(f.there(tree));
    try f.tmp.dir.access(io, "oci/blobs/sha256/old", .{});
}

test "native eviction: a tree goes once the older runner's job has gone" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const tree = try testTree(f, "rootfs", "r1", 6000, 30);
    const job = try testJob(f, "old", false);
    f.s.limits = .{ .images_max_bytes = 1, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(f.there(tree));
    try f.tmp.dir.deleteTree(io, "jobs/old");
    job.close(io);
    run(f.s, io);
    try testing.expect(!f.there(tree));
}

test "native eviction: an older runner that died does not stop trees going, nor what is half made" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const tree = try testTree(f, "rootfs", "r1", 6000, 30);
    const job = try testJob(f, "old", false);
    // Its removal left no lock, and a `.new-` no job is in yet may never go.
    try f.tmp.dir.createDirPath(io, "jobs/removed/W");
    const making = try testJob(f, ".new-old", false);
    defer making.close(io);
    f.s.limits = .{ .images_max_bytes = 1, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(f.there(tree));
    // Killed: the kernel lets go of its lock, and its directory stays until a job's sweep.
    job.close(io);
    run(f.s, io);
    try testing.expect(!f.there(tree));
    try f.tmp.dir.access(io, "jobs/old/W", .{});
}

test "native eviction: a job of this runner's does not stop trees going, whatever it is doing" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const tree = try testTree(f, "rootfs", "r1", 6000, 30);
    const job = try testJob(f, "new", true);
    defer job.close(io);
    f.s.limits = .{ .images_max_bytes = 1, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(!f.there(tree));
}

test "native eviction: past the jobs a pass looks at, trees wait, the safe side" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const tree = try testTree(f, "rootfs", "r1", 6000, 30);
    for (0..max_jobs + 1) |i|
        try f.tmp.dir.createDirPath(io, try std.fmt.allocPrint(f.arena(), "jobs/{d}", .{i}));
    f.s.limits = .{ .images_max_bytes = 1, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(f.there(tree));
    try testing.expectEqual(Wait.too_many_jobs, jobsInTheWay(f.arena(), io, f.s.root).?);
}

test "native eviction: a job of an older runner that starts during the walks keeps the trees" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const tree = try testTree(f, "rootfs", "r1", 6000, 30);
    const volume = try f.volume("v", 6000, 30);
    const late = struct {
        var fixture: *Fixture = undefined;
        var job: ?std.Io.File = null;
        fn start() void {
            job = testJob(fixture, "late", false) catch null;
        }
    };
    late.fixture = f;
    test_after_walks = late.start;
    defer test_after_walks = null;
    defer if (late.job) |j| j.close(io);
    f.s.limits = .{ .images_max_bytes = 1, .volumes_max_bytes = 1, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(late.job != null);
    try testing.expect(!f.there(volume));
    try testing.expect(f.there(tree));
}

test "native eviction: an older runner's job is seen where a listing does not say what is a directory" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const tree = try testTree(f, "rootfs", "r1", 6000, 30);
    const job = try testJob(f, "old", false);
    defer job.close(io);
    test_unknown_kinds = true;
    defer test_unknown_kinds = false;
    f.s.limits = .{ .images_max_bytes = 1, .volumes_max_bytes = 0, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(f.there(tree));
}

test "native eviction: a volume left read-only with a lock for its inner volume still goes" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const dir = try f.volume("v", 6000, 30);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(f.arena(), "{s}/{s}.lock", .{ dir, nested }),
        .data = "",
    });
    const z = try f.arena().dupeSentinel(u8, dir, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(z, 0o500)));
    defer _ = linux.chmod(z, 0o700);
    f.s.limits = .{ .volumes_max_bytes = 1, .min_free_pct = 0 };
    run(f.s, io);
    try testing.expect(!f.there(dir));
    try testing.expectEqual(@as(usize, 0), try f.deadLeft());
}

test "native eviction: a walk of a chain of directories too deep to name ends at once, not after its budget" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const depth = 10_000;
    const dir = try f.volume("deep", 6000, 30);
    try needsDeepDirs(f, depth);
    var fd = try Store.openDirAt(linux.AT.FDCWD, try f.arena().dupeSentinel(u8, dir, 0));
    for (0..depth) |_| {
        try goDown(fd);
        const n = try Store.openDirAt(fd, "a");
        _ = linux.close(fd);
        fd = n;
    }
    _ = linux.close(fd);
    // Each directory below a path's length used to cost its depth to open, and the clock was asked
    // every 64 of them: 11 s over a budget of 1 s at 60,000 deep, and minutes with more. The clock
    // stands still here: the walk ends of itself, never by the budget, however loaded the machine.
    // A walk that ran away (a chain taken to its end, or each directory listed again) would hang
    // to the shard's timeout, not fail: so the work is counted, and bounded by what a path can name
    // (one "a/" per two bytes), a third of the chain's depth, whatever the machine's speed.
    const walk_budget: Budget = .initAt(io, 5000, 0);
    const seen = usage(f.arena(), io, dir, walk_budget, .{ .bytes = 0, .whole = false });
    try testing.expect(!walk_budget.late());
    const walked = test_dirs_walked.load(.monotonic);
    try testing.expect(walked >= 1000);
    try testing.expect(walked <= linux.PATH_MAX / 2 + 8);
    try testing.expect(walked * 3 < depth);
    try testing.expect(!seen.whole);
    try testing.expect(seen.bytes > 6000);
    // The chain is removed as a pass removes one: the test directory's own cleanup would take minutes.
    var budget: Budget = .init(io, 60_000);
    while (removeSome(f.arena(), dir, io, &budget) == .spent) budget = .init(io, 60_000);
}

/// The file `path` written out to the disk. The blocks of a file whose data is dirty are not
/// settled: the disk allocates them as the machine gets to it, and a walk that meets that moment
/// counts them differently from one after it (a file's, 8192 bytes, on a hosted runner, and under
/// a loop of `sync` here, 2 runs in 3000). A test that compares two walks' counts of a
/// tree it has just written flushes the files first.
fn flushFile(arena: Allocator, path: []const u8) !void {
    const z = try arena.dupeSentinel(u8, path, 0);
    const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd = std.math.cast(linux.fd_t, rc) orelse return error.Unexpected;
    defer _ = linux.close(fd);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fsync(fd)));
}

test "native eviction: a volume too big for a pass's walk is counted over several, from where the last stopped" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena();
    const dir = try f.volume("big", 10, 30);
    const payload: [5000]u8 = @splat('x');
    for (0..40) |i| {
        const d = try std.fmt.allocPrint(arena, "{s}/d{d}/s", .{ dir, i });
        try std.Io.Dir.cwd().createDirPath(io, d);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/f", .{d}), .data = &payload });
        try flushFile(arena, try std.fmt.allocPrint(arena, "{s}/f", .{d}));
    }
    try flushFile(arena, try std.fmt.allocPrint(arena, "{s}/f", .{dir}));
    const all = usage(arena, io, dir, .init(io, 60_000), .{ .bytes = 0, .whole = false });
    try testing.expect(all.whole);
    // Nine directories a walk: 81 of them need nine walks, each from the size file the one
    // before left.
    test_dirs_max = 9;
    defer test_dirs_max = 0;
    var walks: usize = 0;
    var last: u64 = 0;
    while (walks < 50) {
        var e = try entryOf(arena, io, dir, "volumes", true, false);
        _ = measure(arena, io, &e, 60_000);
        try testing.expect(e.bytes >= last);
        last = e.bytes;
        walks += 1;
        if (e.pending.len == 0) break;
    }
    try testing.expect(walks > 3 and walks < 50);
    const done = try entryOf(arena, io, dir, "volumes", true, false);
    try testing.expectEqual(all.bytes, done.bytes);
    try testing.expectEqual(@as(usize, 0), done.pending.len);
    // A later walk starts over from the top, and ends in the same place.
    test_dirs_max = 0;
    var again = done;
    try testing.expect(measure(arena, io, &again, 60_000));
    try testing.expectEqual(all.bytes, again.bytes);
}

test "native eviction: a dead tree that will not go costs a sync once, not at every job's end" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const first = Hostile.p(f, "{s}/volumes/.dead-stuck-1", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(io, first);
    f.s.limits = .{ .volumes_max_bytes = 0, .min_free_pct = 0, .stuck_retry_ms = 600_000 };
    test_stuck = true;
    defer test_stuck = false;
    test_syncs = 0;
    for (0..5) |_| run(f.s, io);
    try testing.expectEqual(@as(u32, 1), test_syncs);
    // Another dead tree is still synced for, and one whose time is up is tried again.
    const second = Hostile.p(f, "{s}/volumes/.dead-stuck-2", .{f.s.root});
    try std.Io.Dir.cwd().createDirPath(io, second);
    f.s.limits.stuck_retry_ms = 1;
    run(f.s, io);
    try testing.expectEqual(@as(u32, 2), test_syncs);
    try io.sleep(.fromMilliseconds(20), .awake);
    run(f.s, io);
    try testing.expectEqual(@as(u32, 3), test_syncs);
    // Whatever stopped it gone, it goes, and the first, still waiting, is left to its time.
    test_stuck = false;
    try io.sleep(.fromMilliseconds(20), .awake);
    run(f.s, io);
    try testing.expect(!f.there(second));
    try testing.expect(f.there(first));
}
