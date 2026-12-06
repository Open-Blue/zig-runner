//! Admission control (#126): a runner takes a new job only while the machine has the memory for
//! it. Four `zig build test` jobs taken at once on razorbill (a Raspberry Pi 5 with 8 GB, and 2 GB
//! of swap on an SD card) pushed the Dagger engine to its 4 GB cap and into swap, and the Pi
//! thrashed for hours. This is a soft gate: it decides whether to ask for the next job, and never
//! touches a job that is running.
//!
//! Three signals, each read from a file whose absence (another OS, a kernel without PSI) means
//! "no signal" rather than "hold":
//! - `MemAvailable` (/proc/meminfo), less a reservation for every job that may not show in it yet:
//!   one for each runner of the pool that is polling (it can be handed a job at any moment), one
//!   for each job started in the last `ramp_ms`, and one for the runner asking. Without the
//!   reservations, four idle runners all pass the check and are all handed a job in the same
//!   second, which is what happened.
//! - memory pressure (PSI, /proc/pressure/memory, `some avg10`): the share of the last 10 s in
//!   which some task waited on memory, reclaiming or reading back from swap. It sees what
//!   `MemAvailable` cannot: the engine's own cgroup swapping at its cap while the host still has
//!   memory to spare.
//! - swap growth (`SwapTotal - SwapFree`, as a rate): a machine writing to swap fast, for kernels
//!   without PSI. Swap in use is not a signal: pages stay there long after the burst that put them
//!   there, so it would hold a runner for days after one incident.
//!
//! `/proc/meminfo` and `/proc/pressure` are not namespaced: in a container they describe the whole
//! machine, which is what the gate needs, since the engine runs in a container next to the runner.
//!
//! The machine is not the only limit: the engine's container has its own memory cap (`Engine`).
//! Where the gate can find the engine's cgroup, it holds on that too, by the same reservations.
//!
//! A reservation is not the same for every job (#144). On razorbill a `zig build test` job raises
//! the engine's working set by about 1.6 GB within 45 s of starting, a uv job by 0.3 GB, and a flat
//! reservation held the next runner back for either as if it were the heavier. A runner cannot know
//! which job it will be handed, so a runner polling, or asking, reserves the worst case; once its
//! job is known (`Gate.assigned`), the job reserves what jobs of its name were seen to take
//! (`Learned`), measured from the engine's working set while they ran (`Admission.sample`).
//!
//! On a native pool the order is the other way round (#361). A native job is bounded by its own
//! cgroup and its parent's `memory.max`, and nothing of it runs until the runner has set it up, so
//! the room for it can be looked for after GitHub has handed it out and named it. A runner polling
//! reserves `native_per_job_mb`, not the heaviest job there was: with one `zig build test` learned
//! at 2.6 GB, six pollers reserved 15.8 GB on razorbill and held every small job behind a heavy
//! one that was not there. The job, once named, waits for room for its own estimate (`Gate.start`)
//! with the job's hold renewed, one job at a time under the lock so that a burst of heavy ones is
//! let through only as far as there is room. Nothing of this on the engine, where a job starts
//! the moment it is handed out and the poll is the only gate.
//!
//! A native job (`Gate.native`, docs/native-backend.md P4) is measured in a cgroup of its own, and
//! learned in a table of its own (`Admission.learned_native`): the engine's reading of a job is the
//! job plus whatever the engine grew by for it, so the two are not the same quantity, and a job
//! that runs natively one day and on Dagger the next would otherwise mix them. Native jobs have
//! their own default too (`Limits.native_per_job_mb`): razorbill's six native runners held e2e
//! jobs of a few MB for 87-150 s each behind 1.5 GB reserved per job not learned yet, sized for
//! `zig build test` on the engine. What lets a native default be low is the cgroup: a native job
//! that outgrows its estimate meets its `memory.high` (`nativeHighMb`) and is slowed and reclaimed
//! there, rather than taking memory its neighbours were admitted against; while the host has
//! memory to spare the limit moves out of its way (`Admission.growHigh`).
const proc_stats = @import("proc_stats.zig");
const std = @import("std");
const logfmt = @import("logfmt.zig");
const priority = @import("priority.zig");
const builtin = @import("builtin");

/// The thresholds (`RUNNER_MIN_MEM_AVAILABLE_MB` and the rest, see deploy/runner.env.example). 0
/// turns a check off.
pub const Limits = struct {
    /// `MemAvailable` that must be left once every job that may start has its `per_job_mb`.
    min_available_mb: u32 = 1536,
    /// Memory to reserve for a job that does not show in `MemAvailable` yet, and the least
    /// reserved for one whose name is not known yet (`Admission.unknown`). A job whose name has
    /// been seen reserves what it took instead (`Learned`).
    per_job_mb: u32 = 1024,
    /// PSI `some avg10`, in percent, at or above which no runner takes a job.
    max_pressure: u32 = 10,
    /// Swap growth, in MB a minute, at or above which no runner takes a job: the machine's, and
    /// the engine cgroup's.
    max_swap_growth_mb: u32 = 64,
    /// Room that must be left under the engine's memory cap once every job that may start has its
    /// `per_job_mb` (`Engine`).
    min_engine_headroom_mb: u32 = 256,
    /// `per_job_mb` for native jobs (`RUNNER_NATIVE_MEM_PER_JOB_MB`): what one whose name has not
    /// run natively yet reserves while it sets up (more where jobs cannot swap, below), and what a
    /// runner of a native pool reserves while it polls: the job it is handed is checked again once
    /// it is named, against its own estimate (`Gate.start`). A native job is measured in its own cgroup
    /// with nothing of the engine's in it. Where jobs can swap it is slowed at its `memory.high`
    /// (`nativeHighMb`) if it outgrows what it reserved; where they cannot, the default, one not
    /// learned yet reserves the most any native job took (`Gate.noHigh`). Either way this need not
    /// cover the very first heavy job the way `per_job_mb` does in the engine's one cgroup, whose
    /// `memory.max` holds it. 256 MB covers what the gate counts of a
    /// shell, checkout, uv or npm job (a few MB to about 300; page cache is not counted), and six
    /// runners' worth is razorbill's 1.5 GB floor. 0 reserves nothing for native jobs and sets no
    /// `memory.high`.
    native_per_job_mb: u32 = 256,
    /// Percent added to what a job's name is learned to take when it reserves (`RUNNER_MEM_MARGIN_PERCENT`),
    /// not to what is recorded: the last five runs' highest is a sample, and the next run may
    /// exceed it. Autopilot adds 10 to 15 percent to a limit learned from per-window peaks, and
    /// this is the low end, since the gate's floor (`min_available_mb`) is a margin too. Not on
    /// `per_job_mb` or `native_per_job_mb`, which are the operator's numbers. 0 turns it off.
    margin_percent: u32 = 10,
    /// Job priority (`priority.zig`): the order jobs waiting for room start in, and which are
    /// paused under pressure. With every job at the default level, the arrival order.
    priority: priority.Config = .{},
};

/// What a native job killed for memory (`memory.events` `oom_kill`) is learned to need, in
/// proportion to what it was reserved or took: its peak is a lower bound, since the kill cut the
/// run short, so the next run reserves half as much again (Borg raises a reservation at once, and
/// HTCondor retries a killed job with a larger request). Capped at the job's `memory.max` and the
/// machine's memory (`Admission.oomRaise`).
pub const oom_raise_num = 3;
pub const oom_raise_den = 2;

/// After a job is killed for memory, no big job starts beside others for this long
/// (`Admission.cooldownHold`): the kill frees memory at once, but the neighbours that ran when it
/// happened are still growing, and the ones started in the same minutes are not in `MemAvailable`
/// yet. oomd waits 15 s after an action; this is twice that, as a gate looks only every few
/// seconds (`Admission.recheck`). Not a setting.
pub const oom_cooldown_ms = 30 * std.time.ms_per_s;

/// The `memory.high` of a native job that reserves `est_mb` (learned, or `native_per_job_mb`):
/// twice the estimate, since a job varies with what it is given (a cache missed, a larger change),
/// plus `high_headroom_mb`, since `memory.high` counts the job's page cache and reclaimable slab,
/// which the estimate does not (`workingSetMb`): a checkout's or a build's file cache is reclaimed
/// there, cheaply, instead of growing until the host's memory runs short. Past it the kernel
/// reclaims the job's memory and then slows its allocations; it kills nothing, which stays
/// `memory.max`'s (`RUNNER_NATIVE_MEMORY_MAX_MB`) to do. A job not learned yet gets 1 GB. This is
/// where a job starts: `Admission.growHigh` raises it while the host has memory to spare. It takes
/// swap to work at all: with none it stops a job dead, and it is not set (`Gate.noHigh`).
pub fn nativeHighMb(est_mb: u32) u32 {
    return est_mb *| 2 +| high_headroom_mb;
}

pub const high_headroom_mb = 512;

/// How much a native job's `memory.high` grows at a time (`Admission.growHigh`), and how close to
/// it its working set comes first.
pub const high_step_mb = 256;
pub const high_grow_margin_mb = 256;

/// Where the signals are read; tests point these at fixtures.
pub const Paths = struct {
    meminfo: []const u8 = "/proc/meminfo",
    pressure: []const u8 = "/proc/pressure/memory",
    /// Read for the health line only (`Admission.heartbeat`), never by the gate.
    pressure_io: []const u8 = "/proc/pressure/io",
    loadavg: []const u8 = "/proc/loadavg",
    /// Where the cgroup v2 hierarchy is mounted: the paths in `/proc/<pid>/cgroup` are under it.
    cgroup_root: []const u8 = "/sys/fs/cgroup",
    /// The runner's own cgroup (`runnerMemory`).
    self_cgroup: []const u8 = "/proc/self/cgroup",
    /// What names the machine in the file the gate keeps (`Identity`).
    machine_id: []const u8 = "/etc/machine-id",
    hostname: []const u8 = "/proc/sys/kernel/hostname",
};

/// How long a job's memory takes to show in `MemAvailable`: `zig build test` reached the engine's
/// cap about 90 s after four started at once on razorbill.
pub const ramp_ms = 120 * std.time.ms_per_s;

/// Once held, a runner resumes only with this much more memory than it needed to be let through,
/// and with pressure and swap growth under half their limits, so that a machine sitting at a
/// threshold does not hold and resume runners on alternate checks.
pub const resume_margin_mb = 256;

/// A job whose name ran no longer than this in each of its last `Learned.kept` runs is expected to
/// finish soon: it may start beside a job waiting for room, if it fits without it (#415).
pub const short_run_ms = 60 * std.time.ms_per_s;

/// A job that went ahead of the one waiting for room and has run this long was not as short as it
/// was learned: no more go ahead on the strength of a learned run time while it runs.
pub const overdue_ms = 2 * short_run_ms;

/// The pool's shared view of memory: one per process, used by every runner's `Gate`.
pub const Admission = struct {
    mu: std.Io.Mutex = .init,
    io: std.Io,
    limits: Limits,
    paths: Paths = .{},
    /// How often a held runner looks again, at the latest: it looks at once when `changes` moves.
    recheck: std.Io.Duration = .fromSeconds(5),
    /// Counts what may have lowered a reservation (`Gate.leave`, `assigned`, `native`,
    /// `backToEngine`, `ended`), so that a held runner looks again when it happens instead of
    /// at the next `recheck`. A burst of short jobs went through one runner at a time, each
    /// waiting out the 5 s before it saw the reservation of the one before it drop (razorbill,
    /// 2026-11-05: seven jobs of 1 to 7 s each waited 4 to 12 s in the queue).
    epoch: std.atomic.Value(u32) = .init(0),
    /// Runners let through to poll for a job: each may be handed one at any moment.
    polling: u32 = 0,
    /// The pool runs steps natively (`RUNNER_BACKEND=native`): a runner polling reserves
    /// `native_per_job_mb`, and a job, once named, waits for room for what it took natively.
    native: bool = false,
    /// Counts the jobs that came to wait (`Slot.wait_seq`): the oldest is let through when
    /// nothing else runs, however little room there is.
    waits: u64 = 0,
    /// Where priorities come from besides a job's own marker (`RUNNER_PRIORITY_POLICY`).
    policy: priority.Policy = .{},
    /// Each runner's job, one entry per runner (`Gate.slot`): a runner runs one job at a time.
    slots: []Slot,
    /// What jobs took, by name: on the engine, and natively. Kept in a file between runs when
    /// `restore` was called (#407); without it a restart forgets them, and jobs reserve the worst
    /// case again until each has run once.
    learned: Learned = .{},
    learned_native: Learned = .{},
    swap: SwapGrowth = .{},
    engine: Engine = .{},
    /// Where `learned` and `learned_native` are kept between runs, after `restore`.
    persist: ?Persist = null,
    /// The record of reservations the pools of this machine share, if this one takes part
    /// (`Budget`, `RUNNER_SHARED_MEMORY_BUDGET`); and what the other pools had reserved at the last
    /// look (`refreshPeers`), which `reserved` counts beside this pool's own.
    budget: ?Budget = null,
    peers: Peers = .{},
    /// Until when (awake clock, ms) a job was last killed for memory holds big jobs back
    /// (`cooldownHold`).
    cooldown_until_ms: i64 = std.math.minInt(i64),
    /// How often `heartbeat` says how the machine and the gate are doing, in ms; 0 never
    /// (`Config.health_interval_secs`).
    health_interval_ms: u32 = 0,
    /// How often `heartbeat` says the runner process's own `health: proc` while no job runs or
    /// waits, in ms; 0 never (`Config.health_idle_interval_secs`).
    health_idle_interval_ms: u32 = 0,
    /// When the last health line was due (awake clock, ms); null before the first. Kept across idle
    /// stretches, so a stream of short jobs logs once per interval, not once per job.
    health_last_ms: ?i64 = null,
    /// What `memory.low` the jobs' parent cgroup holds for the protected jobs (`syncProtection`),
    /// in MB, and where: the kernel hands a child only what its parent is protected for, so a
    /// job's own `memory.low` does nothing until the parent has some.
    protected_mb: u64 = 0,
    protected_dir_buf: [256]u8 = @splat(0),
    protected_dir_len: usize = 0,

    /// One runner's job. Cleared when the job ends, so a job that is over reserves nothing,
    /// however soon it ended.
    pub const Slot = struct {
        /// When the job started (awake clock, ms).
        started_ms: i64 = std.math.minInt(i64),
        /// What the job reserves while it ramps up, in MB; null while its name is not known, for
        /// the worst case (`unknown`), whatever that has become since.
        est_mb: ?u32 = null,
        /// The job's identity (`jobKey`), once known.
        key: ?u64 = null,
        /// The engine's working set when the job's name became known, and the most it has been
        /// since, in MB: null without an engine signal, and nothing is learned from the job.
        base_mb: ?u64 = null,
        peak_mb: u64 = 0,
        /// A step was replayed from the step cache: not learned from (`Learned`).
        replayed: bool = false,
        /// How many other jobs on the engine ran at some point during this one while it was on
        /// the engine too: its peak is the engine's for all of them, an upper bound on its own
        /// (`Learned`). A native job is none of them (`Admission.shareEngine`).
        overlaps: u16 = 0,
        /// The job runs on the native backend (`Gate.native`): measured in its own cgroup, whose
        /// path is in `cgroup_buf` while it is there, from nothing, so never beside another job;
        /// and it takes nothing of the engine's cap.
        native: bool = false,
        cgroup_buf: [256]u8 = @splat(0),
        cgroup_len: usize = 0,
        /// The native job's `memory.high` in MB (`nativeHighMb`, then `Admission.growHigh`), null
        /// for none; and whether its cgroup went over it (memory.events `high`), read as the
        /// cgroup goes.
        high_mb: ?u32 = null,
        over_high: bool = false,
        /// The job is handed out and named but does not run yet: on a native pool it waits for
        /// room (`Gate.start`), holding the job GitHub gave it. The one that waits longest counts
        /// in the reservations of runners polling and of the jobs waiting behind it, at its
        /// estimate (`withHead`); the others do not, which would hold them for ever and small
        /// jobs behind them (#415); the order they came in is `wait_seq`.
        waiting: bool = false,
        wait_seq: u64 = 0,
        /// The job's priority (`priority.zig`), and when it began to wait (awake clock, ms): the
        /// line is ordered by the level it has risen to by waiting (`Admission.before`), then
        /// by `wait_seq`.
        level: priority.Level = priority.normal,
        queued_ms: i64 = 0,
        /// The job's steps are paused (`Admission.govern`), since when, and not again before.
        paused: bool = false,
        /// The job is being signalled or is over (`Gate.thaw`, `nativeDone`): `govern` does not
        /// pause it again, or the signal that follows the thaw would wait in a frozen cgroup.
        ending: bool = false,
        /// The last attempt to thaw it failed: it stays `paused`, and the next tick tries again.
        thaw_failed: bool = false,
        paused_since_ms: i64 = 0,
        /// What earlier pauses of the job added up to (awake clock, ms), the one under way not in
        /// it: a pause counts when it ends (`Admission.thaw`), `Gate.pausedMs` adds the current.
        paused_total_ms: i64 = 0,
        pause_ok_ms: i64 = std.math.minInt(i64),
        /// The job started although it did not fit beside the first in line, because it is
        /// expected to finish soon (`Admission.aheadOpen`, #415).
        ahead: bool = false,
        /// The native job's cgroup counted an OOM kill (`nativeDone`): what it took is a lower
        /// bound, and `oom_cap_mb` is the most a raised estimate may be (its `memory.max`; 0 if
        /// it had none).
        killed: bool = false,
        oom_cap_mb: u64 = 0,
        /// The job's name for the health line (`Gate.named`): printable ASCII, cut short.
        name_buf: [name_max]u8 = @splat(0),
        name_len: u8 = 0,

        pub const name_max = 20;

        fn cgroup(s: *const Slot) ?[]const u8 {
            return if (s.cgroup_len > 0) s.cgroup_buf[0..s.cgroup_len] else null;
        }

        fn running(s: *const Slot) bool {
            return s.started_ms != std.math.minInt(i64);
        }

        pub fn overlapped(s: *const Slot) bool {
            return s.overlaps > 0;
        }
    };

    /// `slots` must have one entry for each runner in the pool, plus one for the pool's pre-warm
    /// (`loop.Warmer`), which is a job to the gate, and each `Gate.slot` a different index into it.
    pub fn init(io: std.Io, limits: Limits, slots: []Slot) Admission {
        @memset(slots, .{});
        return .{ .io = io, .limits = limits, .slots = slots };
    }

    /// The count of events that may have lowered a reservation: a held runner looks again when
    /// it differs from what it read before its last look.
    pub fn changes(a: *const Admission) u32 {
        return a.epoch.load(.acquire);
    }

    fn changed(a: *Admission) void {
        _ = a.epoch.fetchAdd(1, .release);
        // Every change of a reservation is one the other pools should see.
        a.publish();
    }

    /// What the gate reads now: the machine's and the engine's memory, pressure and swap growth.
    /// With the lock held.
    fn signals(a: *Admission, now_ms: i64) Signals {
        a.refreshPeers();
        if (a.engine.dir == null) a.engine.find(a.io, a.paths, now_ms);
        const reading = read(a.io, a.paths, a.engine.dir);
        // Its files are gone: the engine's container was recreated, under a new cgroup. The jobs
        // running are not measured further: the new engine's working set is not theirs.
        if (a.engine.dir != null and reading.engine == null) {
            a.engine.lost();
            for (a.slots) |*s| if (!s.native) {
                s.base_mb = null;
            };
        }
        const swap_rate = if (reading.swap_used_mb) |u| a.swap.update(u, now_ms) else null;
        const engine_swap_rate = if (reading.engine_swap_mb) |u|
            a.engine.swap.update(u, now_ms)
        else
            null;
        return .{
            .available_mb = reading.available_mb,
            .pressure = reading.pressure,
            .swap_growth_mb = swap_rate,
            .engine = reading.engine,
            .engine_swap_growth_mb = engine_swap_rate,
        };
    }

    /// The waiting job `s` runs from `now_ms`: its estimate is reserved for the ramp from here,
    /// not from when it was handed out.
    fn admit(s: *Slot, now_ms: i64) void {
        s.waiting = false;
        s.started_ms = now_ms;
    }

    /// Holds a named job of `est_mb` while a kill for memory is recent (`oom_cooldown_ms`) and another
    /// job runs: the memory that the kill freed is spoken for by jobs still growing. Only a job
    /// bigger than `native_per_job_mb` waits; a small one cannot take a machine down. Never with
    /// nothing else running, so a job that waits for nothing is not kept waiting (`Gate.start`
    /// forces the first in line then, as for any hold).
    fn cooldownHold(a: *const Admission, slot: usize, est_mb: u64, now_ms: i64) ?Hold {
        if (now_ms >= a.cooldown_until_ms) return null;
        if (est_mb <= a.limits.native_per_job_mb) return null;
        for (a.slots, 0..) |s, i| {
            if (i != slot and !s.waiting and s.running())
                return .{ .cooldown = .{ .left_ms = std.math.lossyCast(u64, a.cooldown_until_ms - now_ms) } };
        }
        return null;
    }

    /// What a job killed for memory is to reserve next: its estimate and what it was seen to take
    /// (a lower bound), raised by `oom_raise_num`/`oom_raise_den`, up to `cap_mb` (its `memory.max`)
    /// and the machine's memory, but never below what it was seen to take.
    fn oomRaise(a: *const Admission, seen_mb: u32, estimate_mb: u32, cap_mb: u64) u32 {
        const base: u64 = @max(seen_mb, estimate_mb);
        var most: u64 = 1 << 20;
        if (cap_mb > 0) most = @min(most, cap_mb);
        var mem_buf: [4096]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(a.io, a.paths.meminfo, &mem_buf)) |text| {
            if (parseMeminfo(text).total_mb) |t| most = @min(most, t);
        } else |_| {}
        return std.math.lossyCast(u32, @max(seen_mb, @min(base * oom_raise_num / oom_raise_den, most)));
    }

    /// Whether the job in `slot` is the one waiting longest and no other job runs: the one that
    /// may start whatever the room (`Gate.start`). A job handed out and not named yet counts as
    /// running, for it may be a job that fits, or end at once.
    fn firstAlone(a: *const Admission, slot: usize, now_ms: i64) bool {
        // Another pool's job holds room on this machine: it frees it within `ramp_ms`, or when it
        // ends, so the first job here waits for that instead of starting into memory another pool
        // has taken (as `idleFor` does for a poll). Without this the budget held only polls back,
        // and an idle pool's first job went past every other pool's reservation.
        if (a.peers.jobs > 0) return false;
        const mine = &a.slots[slot];
        for (a.slots, 0..) |*s, i| {
            if (i == slot) continue;
            if (s.waiting) {
                if (a.before(s, mine, now_ms)) return false;
            } else if (s.running()) return false;
        }
        return true;
    }

    /// What a runner polling, or a job handed out and not named yet, reserves. On the engine,
    /// the worst case: it cannot be told apart from the job it may be handed, which is then
    /// started at once. On a native pool, `native_per_job_mb`: a job there is checked again once
    /// it is named, and waits for room for its own estimate (`Gate.start`), so reserving the
    /// heaviest job for every runner that polls only held small jobs behind a heavy one that was
    /// not there (#361).
    fn unknown(a: *const Admission) u32 {
        return if (a.native) a.limits.native_per_job_mb else a.worstCase(false);
    }

    /// A job's worst case on the engine, or natively: the configured `per_job_mb` (or
    /// `native_per_job_mb`), or the most any job took there if that is more, so that a job heavier
    /// than configured raises it. 0 (the setting off) reserves nothing, learned or not.
    fn worstCase(a: *const Admission, native: bool) u32 {
        const floor = if (native) a.limits.native_per_job_mb else a.limits.per_job_mb;
        if (floor == 0) return 0;
        const largest = if (native) a.learned_native.largest() else a.learned.largest();
        return @max(floor, a.margined(largest));
    }

    /// What a job learned to take reserves: `mb` and `Limits.margin_percent` more. Applied here,
    /// where the gate reserves, and not where a run is recorded, so that the margin can change
    /// without relearning and is never counted twice by a later run.
    fn margined(a: *const Admission, mb: u32) u32 {
        return mb +| std.math.lossyCast(u32, (@as(u64, mb) * a.limits.margin_percent + 99) / 100);
    }

    /// `mb` learned for a name, or null, as it reserves.
    fn reserve(a: *const Admission, learned: ?u32) ?u32 {
        return a.margined(learned orelse return null);
    }

    /// What a job of this name reserves once it runs natively: what it took natively, or
    /// `native_per_job_mb` for a name not seen there. Not the worst case, as on the engine: a
    /// native job that outgrows its estimate is slowed at its own `memory.high` (`nativeHighMb`)
    /// rather than taking its neighbours' memory. Where it has none, `Gate.noHigh` raises this. 0
    /// with the setting off.
    fn nativeEstimate(a: *Admission, key: ?u64) u32 {
        if (a.limits.native_per_job_mb == 0) return 0;
        const k = key orelse return a.limits.native_per_job_mb;
        return a.reserve(a.learned_native.estimate(k)) orelse a.limits.native_per_job_mb;
    }

    /// What may start without showing in the machine's or the engine's memory yet: what a runner
    /// polling reserves (`unknown`) for each of `polling` that may be handed a job, and each job
    /// started less than `ramp_ms` ago with its own estimate. A job without one reserves what
    /// a runner polling does while its name is not known, and its own backend's worst case once
    /// it is. A job waiting for room (`Slot.waiting`) reserves its estimate for as long as it
    /// waits, unless `waiters` is false: the jobs waiting do not count each other. On a native
    /// pool the runners polling reserve natively (`native_mb`): the job one is handed runs in its
    /// own cgroup and never in the engine, and one sent back to the engine reserves there from
    /// `Gate.backToEngine` on (#414).
    fn reserved(a: *const Admission, now_ms: i64, polling: u32, waiters: bool) Reservation {
        var r: Reservation = .{ .jobs = polling };
        r.mb = @as(u64, r.jobs) * a.unknown();
        if (a.native) r.native_mb = r.mb;
        // The other pools' jobs still ramping up take the machine's memory, not this engine's cap
        // (`peers`), so they are counted as native ones.
        r.jobs += a.peers.jobs;
        r.mb += a.peers.mb;
        r.native_mb += a.peers.mb;
        for (a.slots) |s| {
            if (s.waiting) {
                if (!waiters) continue;
            } else if (s.started_ms <= now_ms - ramp_ms) continue;
            const mb = a.slotMb(s);
            r.jobs += 1;
            r.mb += mb;
            if (s.native or s.waiting) r.native_mb += mb;
        }
        return r;
    }

    /// The job waiting longest for room: the next to start
    /// (`firstAlone`), whose room no other job may take (`withHead`). Null with none waiting.
    fn head(a: *const Admission, now_ms: i64) ?*const Slot {
        var first: ?*const Slot = null;
        for (a.slots) |*s| {
            if (!s.waiting) continue;
            if (first == null or a.before(s, first.?, now_ms)) first = s;
        }
        return first;
    }

    /// The level a waiting job ranks at: its own, risen by one for each `age_step_ms` it has waited
    /// (`priority.effective`).
    fn rank(a: *const Admission, s: *const Slot, now_ms: i64) priority.Level {
        return priority.effective(s.level, now_ms - s.queued_ms, a.limits.priority.age_step_ms);
    }

    /// Whether the waiting job `x` is ahead of `y` in the line: the higher rank, and at the same
    /// rank the one that came first (`wait_seq`). With every job at one level and no aging
    /// that is the arrival order. A job's rank only rises while it waits and is capped at
    /// `priority.max_level`, so no job is passed by later arrivals for more than
    /// `priority.starvationBoundMs` (then only the jobs that came before it are ahead).
    fn before(a: *const Admission, x: *const Slot, y: *const Slot, now_ms: i64) bool {
        const rx = a.rank(x, now_ms);
        const ry = a.rank(y, now_ms);
        if (rx != ry) return rx > ry;
        return x.wait_seq < y.wait_seq;
    }

    /// `r` and, if a job waits for room that is not the one in `slot`, what that job needs to
    /// start: a runner or a job is let through only while the job at the head of the line still has
    /// room to start with it (#415). The jobs behind the head are not counted, so a small job
    /// passes beside a heavy one waiting wherever there is room for both, and the head is never
    /// delayed by a job that began after it did.
    fn withHead(a: *const Admission, r: Reservation, slot: ?usize, now_ms: i64) Reservation {
        const h = a.head(now_ms) orelse return r;
        if (slot) |i| if (h == &a.slots[i]) return r;
        const mb: u64 = h.est_mb orelse a.unknown();
        return .{ .jobs = r.jobs + 1, .mb = r.mb + mb, .native_mb = r.native_mb + mb };
    }

    /// What a job in `s` reserves: its estimate, or what a runner polling reserves while its name
    /// is not known, and its backend's worst case once it is.
    fn slotMb(a: *const Admission, s: Slot) u64 {
        return s.est_mb orelse if (s.key == null) a.unknown() else a.worstCase(s.native);
    }

    /// How long jobs of this name ran, at the longest of their last `Learned.kept` runs, in either
    /// backend's table; null for a name that has not run (`Learned.longest`).
    fn runMs(a: *const Admission, key: ?u64) ?u32 {
        const k = key orelse return null;
        const native = a.learned_native.longest(k);
        const engine = a.learned.longest(k);
        if (native != null and engine != null) return @max(native.?, engine.?);
        return native orelse engine;
    }

    fn waitingCount(a: *const Admission) usize {
        var n: usize = 0;
        for (a.slots) |s| n += @intFromBool(s.waiting);
        return n;
    }

    /// Whether a runner polling, or a job named, that does not fit beside the first in line may
    /// start anyway (#415): the room is the first in line's, but what goes ahead is not expected
    /// to hold it for long. The caller checked that it fits if the first in line were not waiting
    /// and, for a named job, that its learned run time is at most `short_run_ms` (`runMs`; a name
    /// not learned is long). Open while:
    /// - the first in line does not fit even with every job that went ahead of it gone, so it
    ///   waits for jobs not expected to end soon. Once it would fit without them it waits for the
    ///   ones ahead, and no more go before it: a steady stream of short jobs cannot keep it
    ///   waiting, only the ones in flight can, each for as long as it was learned to run;
    /// - some job that did not go ahead runs. With only jobs that went ahead running, the first in
    ///   line is the one started whatever the room (`firstAlone`, #386) when they end;
    /// - no job that went ahead has run for more than `overdue_ms`: it was learned short and is
    ///   not, so no more go ahead on the word of a learned run time while it runs; when it ends
    ///   its run is learned (`Learned.recordRun`) and its name is long.
    fn aheadOpen(a: *const Admission, signal: Signals, now_ms: i64) bool {
        const h = a.head(now_ms) orelse return false;
        var r = a.reserved(now_ms, a.polling, false);
        var freed_mb: u64 = 0;
        var others_run = false;
        for (a.slots) |s| {
            if (s.waiting or !s.running()) continue;
            if (!s.ahead) {
                others_run = true;
                continue;
            }
            if (now_ms -| s.started_ms > overdue_ms) return false;
            const mb = a.slotMb(s);
            // In the reservation while it ramps up, in `available_mb` after.
            if (s.started_ms > now_ms - ramp_ms) {
                r.jobs -= 1;
                r.mb -= mb;
                if (s.native) r.native_mb -= mb;
            } else freed_mb += mb;
        }
        if (!others_run) return false;
        var without = signal;
        if (without.available_mb) |m| without.available_mb = m + freed_mb;
        const mb: u64 = h.est_mb orelse a.unknown();
        r.jobs += 1;
        r.mb += mb;
        r.native_mb += mb;
        return decide(a.limits, without, r, false) != null;
    }

    /// Whether a runner held for `hold` should poll anyway (#406): the hold is about room (the
    /// machine's, or an engine cap that is smaller than the reservation), nothing runs or waits, and no other runner polls, so no job will end and free any: the machine is as
    /// free as it gets, and a pool that never polls would never say why. Not for pressure or
    /// swap, which pass by themselves. `claimed` is whether the runner asking is counted in
    /// `polling`.
    fn idleFor(a: *const Admission, hold: Hold, claimed: bool) bool {
        switch (hold) {
            .memory => {},
            // The engine in use by others frees up by itself; a cap too small for the reservation
            // does not.
            .engine => |e| if (e.cap_mb >= e.floor_mb + (e.reserved.mb -| e.reserved.native_mb)) return false,
            else => return false,
        }
        if (a.polling != @intFromBool(claimed)) return false;
        for (a.slots) |s| if (s.waiting or s.running()) return false;
        // Another pool's job will free its reservation (within `ramp_ms`, or when it ends).
        if (a.peers.jobs > 0) return false;
        return true;
    }

    /// The job in `slot` begins (`join`) or stops sharing the engine with every other job on it
    /// now; returns how many those are. It begins as it starts, or as it comes back from native
    /// (`Gate.backToEngine`), and stops as it goes native (`Gate.native`): a job on the engine is
    /// not taken as beside a native job, which was on the engine only for its few seconds of
    /// set-up, before anything ran.
    fn shareEngine(a: *Admission, slot: usize, join: bool) u16 {
        var n: u16 = 0;
        for (a.slots, 0..) |*s, i| if (i != slot and s.running() and !s.native) {
            if (join) s.overlaps +|= 1 else s.overlaps -|= 1;
            n +|= 1;
        };
        return n;
    }

    /// The engine's working set now, as the job's baseline and peak there; where the engine is
    /// not seen, none, and nothing is learned of the job on the engine.
    fn engineBaseline(a: *Admission, s: *Slot) void {
        const dir = a.engine.dir orelse return;
        const e = readEngine(a.io, dir) orelse return;
        s.base_mb = e.used_mb;
        s.peak_mb = e.used_mb;
    }

    /// The health line for `buf`, when one is due: `health_interval_ms` have passed since the last
    /// and a job runs or waits. While none does, only the process's own `health: proc` line, once
    /// `health_idle_interval_ms` have passed since the last line of either kind (and never when
    /// `health_interval_ms` is 0: that turns every health line off); null otherwise. Only the
    /// stack and `buf` are used, so it can be said while the machine is out of memory. The
    /// machine's files are read here once per line, through the readers the gate uses.
    pub fn heartbeat(a: *Admission, buf: []u8) ?[]const u8 {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        var active = false;
        for (a.slots) |s| active = active or s.running();
        if (!active) {
            if (a.health_interval_ms == 0) return null;
            if (!idleHealthDue(a.health_idle_interval_ms, a.health_last_ms, now_ms)) return null;
            a.health_last_ms = now_ms;
            var w: std.Io.Writer = .fixed(buf);
            w.print("health: proc {f}", .{proc_stats.read()}) catch return w.buffered();
            return w.buffered();
        }
        if (!healthDue(a.health_interval_ms, a.health_last_ms, now_ms, active)) return null;
        a.health_last_ms = now_ms;
        const engine = if (a.engine.dir) |dir| readEngine(a.io, dir) else null;
        var snap = readHealth(a.io, a.paths);
        snap.proc = proc_stats.read();
        snap.reserved_mb = a.reserved(now_ms, a.polling, true).mb;
        var jobs: [max_health_jobs]HealthJob = undefined;
        var listed: usize = 0;
        var more: u32 = 0;
        for (a.slots) |*s| {
            if (!s.running()) continue;
            if (s.waiting) {
                snap.waiting += 1;
                continue;
            }
            snap.running += 1;
            if (listed == jobs.len) {
                more += 1;
                continue;
            }
            var j: HealthJob = .{ .elapsed_ms = now_ms -| s.started_ms };
            j.setName(s.name_buf[0..s.name_len]);
            if (s.native) {
                if (s.cgroup()) |dir| j.mb = workingSetMb(a.io, dir);
            } else if (engine) |e| {
                // One cgroup for every job on the engine: its working set, not the job's own.
                j.mb = e.used_mb;
                j.on_engine = true;
            }
            jobs[listed] = j;
            listed += 1;
        }
        var w: std.Io.Writer = .fixed(buf);
        // A line too long for the buffer is sent cut, not lost.
        writeHealth(&w, snap, jobs[0..listed], more) catch return w.buffered();
        return w.buffered();
    }

    /// Raises the peak of every job running, once a second, from the engine's working set, until
    /// cancelled with the pool. It reads nothing while no job is being measured.
    pub fn sample(a: *Admission) void {
        while (true) {
            a.io.sleep(.fromSeconds(1), .awake) catch return;
            a.tick();
        }
    }

    /// What `sample` does each second; the pool's own sampler (`loop.sampleAndReport`) also says
    /// the health line after it.
    pub fn tick(a: *Admission) void {
        a.samplePeaks();
        a.govern();
        a.syncProtection();
        a.persistNow(false);
    }

    /// A Dagger job's peak is the engine's, not its own: the engine is one cgroup for every job,
    /// so a job that overlaps another is charged for both (`Slot.overlapped`). A native job's is
    /// its own cgroup's (`Gate.native`). The engine is read once, and only for a job measured
    /// there.
    fn samplePeaks(a: *Admission) void {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        var engine: ?EngineMemory = null;
        var engine_read = false;
        for (a.slots) |*s| {
            if (s.base_mb == null) continue;
            if (s.native) {
                if (s.cgroup()) |dir| if (workingSetMb(a.io, dir)) |mb| {
                    s.peak_mb = @max(s.peak_mb, mb);
                    a.growHigh(s, dir, mb);
                };
                continue;
            }
            if (!engine_read) {
                engine_read = true;
                if (a.engine.dir) |dir| engine = readEngine(a.io, dir);
            }
            if (engine) |e| s.peak_mb = @max(s.peak_mb, e.used_mb);
        }
    }

    /// Pauses and resumes native jobs by priority under memory pressure (`priority.govern`), at
    /// most one a second. A job is paused by freezing its steps' cgroup (`setFrozen`): its
    /// memory stays, and so does the job at the gate and its renewal (the runner is in no job's
    /// cgroup), but it uses no CPU and takes no more memory until it goes on.
    fn govern(a: *Admission) void {
        const cfg = a.limits.priority;
        if (!cfg.freeze) return;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        // A thaw that failed is tried again; and a paused job that holds a lock another process
        // waits for goes on (`holdsContendedLock`), so a job is never held up behind one paused.
        for (a.slots) |*s| {
            if (!s.running() or !s.paused) continue;
            if (s.thaw_failed) {
                _ = a.thaw(s, "retry");
            } else if (s.cgroup() != null and a.holdsContendedLock(s)) {
                if (a.thaw(s, "lock")) s.pause_ok_ms = now_ms + lock_pause_backoff_ms;
            }
        }
        var cands: [64]priority.Candidate = undefined;
        var idx: [64]usize = undefined;
        var n: usize = 0;
        var top: priority.Level = 0;
        var any_paused = false;
        for (a.slots, 0..) |s, i| {
            if (!s.running()) continue;
            if (!s.paused) top = @max(top, s.level);
            if (!s.native or s.cgroup() == null or n == cands.len or s.ending) continue;
            any_paused = any_paused or s.paused;
            cands[n] = .{
                .level = s.level,
                .paused = s.paused,
                .paused_ms = if (s.paused) now_ms - s.paused_since_ms else 0,
                .pause_ok_ms = s.pause_ok_ms,
                .mb = a.slotMb(s),
            };
            idx[n] = i;
            n += 1;
        }
        // Nothing paused and nothing below the top: no reason to read the pressure.
        if (!any_paused) {
            var below = false;
            for (cands[0..n]) |c| below = below or c.level < top;
            if (!below) return;
        }
        const pressure = read(a.io, a.paths, null).pressure orelse 0;
        switch (priority.govern(cfg, cands[0..n], top, pressure, now_ms)) {
            .none => {},
            .pause => |k| {
                const s = &a.slots[idx[k]];
                // Not one that holds a lock another process waits for: it would hold that one up.
                if (a.holdsContendedLock(s)) {
                    s.pause_ok_ms = now_ms + lock_pause_backoff_ms;
                    return;
                }
                if (!a.setFrozen(s, true)) return;
                s.paused = true;
                s.paused_since_ms = now_ms;
                logfmt.warn("job_paused", "job={f} level={d} top={d} pressure={d}", .{
                    logfmt.q(s.name_buf[0..s.name_len]), s.level, top, pressure,
                });
            },
            .resume_job => |r| {
                const s = &a.slots[idx[r.i]];
                // A thaw that fails leaves it paused, and is tried again at the next tick.
                if (!a.thaw(s, if (r.expired) "expired" else "calm")) return;
                if (r.expired) s.pause_ok_ms = now_ms + cfg.freeze_max_ms;
            },
        }
    }

    /// Thaws the job's steps (`setFrozen`) and marks the slot unpaused, with the lock held. A
    /// thaw that fails is logged and leaves the slot paused with `thaw_failed`, which `govern`
    /// retries at its next tick. True when the slot is not paused any more.
    fn thaw(a: *Admission, s: *Slot, why: []const u8) bool {
        if (!s.paused) return true;
        if (!a.setFrozen(s, false)) {
            if (!s.thaw_failed) logfmt.warn("job_thaw_failed", "job={f} level={d} why={s}", .{
                logfmt.q(s.name_buf[0..s.name_len]), s.level, why,
            });
            s.thaw_failed = true;
            return false;
        }
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        logfmt.warn("job_resumed", "job={f} level={d} paused_ms={d} why={s}", .{
            logfmt.q(s.name_buf[0..s.name_len]), s.level, now_ms - s.paused_since_ms, why,
        });
        s.paused_total_ms +|= @max(0, now_ms - s.paused_since_ms);
        s.paused = false;
        s.thaw_failed = false;
        return true;
    }

    /// Whether a process of the job's steps holds a file lock (`flock`, `fcntl`: the step store's
    /// key and volume locks, zig's cache locks, a package manager's) that another process waits for
    /// (`/proc/locks`: a waiter is listed with `->` under the lock's number). Paused, it would
    /// hold the waiter, which may be a higher job, up for as long as the pause (priority inversion):
    /// so such a job is not paused, and a paused one that comes to hold such a lock is thawed.
    /// A lock the kernel does not list (a pidfile, a lock a Docker pull takes by its own protocol)
    /// is not seen; the pause is bounded by `freeze_max_ms` all the same.
    fn holdsContendedLock(a: *Admission, s: *const Slot) bool {
        const dir = s.cgroup() orelse return false;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const steps = std.fmt.bufPrint(&path_buf, "{s}/steps", .{dir}) catch return false;
        var procs_buf: [16384]u8 = undefined;
        const procs = readIn(a.io, steps, "cgroup.procs", &procs_buf) catch
            readIn(a.io, dir, "cgroup.procs", &procs_buf) catch return false;
        var locks_buf: [65536]u8 = undefined;
        const locks = std.Io.Dir.cwd().readFile(a.io, "/proc/locks", &locks_buf) catch return false;
        return contendedLockHeld(locks, procs);
    }

    /// The jobs' parent's `memory.low`: the estimates of the running native jobs that are
    /// protected (`priority.protectsMemory`), so that when the machine must reclaim, the
    /// pages it takes from the jobs are the lower ones'. Written when the sum changes, and back to
    /// 0 when no protected job is left. One pool's word: another pool or runner on the same
    /// parent writes its own sum there, and the last wins.
    fn syncProtection(a: *Admission) void {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        var sum_mb: u64 = 0;
        var dir: ?[]const u8 = null;
        for (a.slots) |*s| {
            if (!s.running() or !s.native or !priority.protectsMemory(s.level)) continue;
            const job_dir = s.cgroup() orelse continue;
            sum_mb += a.slotMb(s.*);
            dir = std.fs.path.dirname(job_dir);
        }
        if (sum_mb == a.protected_mb) return;
        const target = dir orelse a.protected_dir_buf[0..a.protected_dir_len];
        if (target.len == 0 or target.len > a.protected_dir_buf.len) return;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var text_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/memory.low", .{target}) catch return;
        const text = std.fmt.bufPrint(&text_buf, "{d}", .{sum_mb << 20}) catch return;
        std.Io.Dir.cwd().writeFile(a.io, .{ .sub_path = path, .data = text }) catch |e| {
            logfmt.warn("memory_low_not_set", "path={f} err={t}", .{ logfmt.q(path), e });
            a.protected_mb = sum_mb;
            return;
        };
        @memcpy(a.protected_dir_buf[0..target.len], target);
        a.protected_dir_len = target.len;
        a.protected_mb = sum_mb;
    }

    /// `cgroup.freeze` of the job's steps (`<cgroup>/steps`, or the job's own where the kernel
    /// lacks the split), and not of its services: a database or a cache a step talks to goes on
    /// answering its health checks. The runner and its helpers are in no job's cgroup, so they keep
    /// renewing the job with GitHub and streaming its log. Whether it was written.
    pub fn setFrozen(a: *Admission, s: *const Slot, frozen: bool) bool {
        const dir = s.cgroup() orelse return false;
        const text = if (frozen) "1" else "0";
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const steps = std.fmt.bufPrint(&path_buf, "{s}/steps/cgroup.freeze", .{dir}) catch return false;
        std.Io.Dir.cwd().writeFile(a.io, .{ .sub_path = steps, .data = text }) catch |e| switch (e) {
            error.FileNotFound => {
                const own = std.fmt.bufPrint(&path_buf, "{s}/cgroup.freeze", .{dir}) catch return false;
                std.Io.Dir.cwd().writeFile(a.io, .{ .sub_path = own, .data = text }) catch return false;
                return true;
            },
            else => return false,
        };
        return true;
    }

    /// A native job near its `memory.high` gets more of it while the host has the memory: the limit
    /// is there for the job's neighbours, and with none to protect it only harms. A build three
    /// times its limit, on a machine with 4 GB free, was reclaimed into compressed swap and
    /// took over an hour where the engine took 2 minutes (razorbill, 2026-11-05). What is left
    /// above the step is the floor every job was let in against, and what jobs still ramping up
    /// reserved; runners only polling reserve nothing here, as the gate holds them back itself
    /// once this shows in `MemAvailable`. Measured by working set, so a job full of page cache,
    /// which is cheap to reclaim, stays at its limit.
    fn growHigh(a: *Admission, s: *Slot, dir: []const u8, working_mb: u64) void {
        const high = s.high_mb orelse return;
        if (working_mb +| high_grow_margin_mb < high) return;
        const available = read(a.io, a.paths, null).available_mb orelse return;
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        a.refreshPeers();
        const others = a.reserved(now_ms, 0, true).mb;
        if (available < @as(u64, a.limits.min_available_mb) + others + high_step_mb) return;
        const next = high +| high_step_mb;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var text_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/memory.high", .{dir}) catch return;
        const text = std.fmt.bufPrint(&text_buf, "{d}", .{@as(u64, next) << 20}) catch return;
        std.Io.Dir.cwd().writeFile(a.io, .{ .sub_path = path, .data = text }) catch |e| {
            logfmt.warn("memory_high_not_raised", "path={f} err={t}", .{ logfmt.q(path), e });
            return;
        };
        s.high_mb = next;
    }

    /// Keeps the learned estimates at `path` (in the runner's state directory, `Config.nativeStore`)
    /// from here on, and reads what an earlier run left there (#407). A file written on another
    /// machine, by another backend or in another format, or one that does not parse, is not used
    /// (said in the result) and is replaced at the next write. Call once at start, before any runner
    /// polls; `path` must outlive the pool.
    pub fn restore(a: *Admission, path: []const u8) Restore {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const id: Identity = .read(a.io, a.paths, a.native);
        a.persist = .{ .path = path, .identity = id };
        var buf: [file_max_bytes]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(a.io, path, &buf) catch |e| return switch (e) {
            error.FileNotFound => .absent,
            else => .{ .ignored = "it cannot be read" },
        };
        if (text.len == buf.len) return .{ .ignored = "it is larger than the gate ever writes" };
        var tables: Tables = .{};
        var why: []const u8 = "";
        parseTables(text, id, &tables, &why) catch |e| return .{ .ignored = switch (e) {
            error.Format => "it is not a memory gate file, or is damaged",
            error.WrongVersion => "it is in another format version",
            error.Foreign => why,
        } };
        a.learned = tables.engine;
        a.learned_native = tables.native;
        return .{ .loaded = @truncate(tables.engine.len + tables.native.len) };
    }

    /// Writes the estimates if some changed since the last write, and not within
    /// `Persist.min_interval_ms` of it unless `force`. Nothing without `restore`. A failed write is
    /// warned of once and tried again at the next interval; what the runner knows is still in
    /// memory.
    fn persistNow(a: *Admission, force: bool) void {
        var tables: Tables = undefined;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var id: Identity = undefined;
        const path = p: {
            a.mu.lockUncancelable(a.io);
            defer a.mu.unlock(a.io);
            const persist = &(a.persist orelse return);
            if (!persist.dirty) return;
            const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
            // Saturating: `written_ms` starts at the least i64, so the first write after a start
            // goes ahead (v0.28.0 subtracted plainly, which overflowed and aborted the runner at
            // its first job's end on razorbill).
            if (!force and now_ms -| persist.written_ms < Persist.min_interval_ms) return;
            if (persist.path.len > path_buf.len) return;
            persist.dirty = false;
            persist.written_ms = now_ms;
            tables = .{ .engine = a.learned, .native = a.learned_native };
            id = persist.identity;
            @memcpy(path_buf[0..persist.path.len], persist.path);
            break :p path_buf[0..persist.path.len];
        };
        var buf: [file_max_bytes]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const written: anyerror!void = if (render(&w, id, &tables)) |_|
            writeFileAtomic(a.io, path, w.buffered())
        else |e|
            e;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const persist = &(a.persist orelse return);
        if (written) |_| {
            persist.warned = false;
        } else |e| {
            persist.dirty = true;
            if (!persist.warned) logfmt.warn(
                "memory_gate_estimates_not_saved",
                "path={f} err={t}",
                .{ logfmt.q(path), e },
            );
            persist.warned = true;
        }
    }

    /// Writes any estimate not yet written; at the pool's end.
    pub fn flush(a: *Admission) void {
        a.persistNow(true);
    }

    /// Whether one job could ever start on this machine (#406): its reservation plus the floor
    /// against the machine's memory, or the cgroup limit the runner is under if that is less, and on
    /// the engine against the engine's cap with its headroom. A pool that fails this holds every
    /// runner for ever. Null when it fits, or when nothing can be read to say.
    pub fn misfit(a: *Admission) ?Misfit {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const l = a.limits;
        const per = if (a.native) l.native_per_job_mb else l.per_job_mb;
        const per_name = if (a.native) "RUNNER_NATIVE_MEM_PER_JOB_MB" else "RUNNER_MEM_PER_JOB_MB";
        if (runnerMemory(a.io, a.paths)) |m| {
            if (@as(u64, per) + l.min_available_mb > m.mb and per + l.min_available_mb > 0) return .{
                .setting = per_name,
                .setting_mb = per,
                .floor_setting = "RUNNER_MIN_MEM_AVAILABLE_MB",
                .floor_mb = l.min_available_mb,
                .against = if (m.cgroup) "the memory limit the runner runs under is" else "the machine's memory is",
                .limit_mb = m.mb,
            };
        }
        // A native job never runs in the engine.
        if (a.native) return null;
        a.engine.find(a.io, a.paths, std.Io.Clock.awake.now(a.io).toMilliseconds());
        const dir = a.engine.dir orelse return null;
        const cap_mb = (readBytes(a.io, dir, "memory.max") orelse return null) >> 20;
        if (@as(u64, per) + l.min_engine_headroom_mb > cap_mb and per + l.min_engine_headroom_mb > 0) return .{
            .setting = per_name,
            .setting_mb = per,
            .floor_setting = "RUNNER_MIN_ENGINE_HEADROOM_MB",
            .floor_mb = l.min_engine_headroom_mb,
            .against = "the engine's memory cap is",
            .limit_mb = cap_mb,
        };
        return null;
    }

    /// How often the engine started again since the runner did (`Engine.returns`), or null while
    /// its cgroup has never been found and the gate cannot tell (the runner in a container of its
    /// own, as in deploy/compose.yaml).
    pub fn engineReturns(a: *Admission) ?u32 {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        return if (a.engine.seen) a.engine.returns else null;
    }

    /// What the gate has learned about the engine's cgroup since this was last asked (found, or
    /// not found and why), written into `buf`; null if nothing new. Each change is told once, to
    /// whichever runner asks first.
    pub fn engineNews(a: *Admission, buf: []u8) ?[]const u8 {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const e = &a.engine;
        if (e.told) return null;
        e.told = true;
        return switch (e.outcome) {
            .found => |cap_mb| std.fmt.bufPrint(
                buf,
                "the engine's cgroup is {s}, capped at {f}: the memory gate holds on it too",
                .{ e.dir.?, gb(cap_mb) },
            ),
            .missing => |err| std.fmt.bufPrint(
                buf,
                "the engine's cgroup was not found ({s}): the memory gate sees the machine's " ++
                    "memory only, and looks again every {d} s",
                .{ @errorName(err), Engine.retry_ms / std.time.ms_per_s },
            ),
        } catch null;
    }

    /// Reads what the other pools have reserved (`Budget.peers`) into `peers`, which `reserved`
    /// counts. With the lock held. Nothing is counted without a `budget`, or when it cannot be
    /// read.
    fn refreshPeers(a: *Admission) void {
        const b = &(a.budget orelse return);
        a.peers = b.peers(a.io, std.Io.Clock.real.now(a.io).toMilliseconds());
    }

    /// Writes this pool's reservations to the shared record (`Budget.publish`): one for each job
    /// started less than `ramp_ms` ago, as `reserved` counts them, with the time they stop
    /// counting. A job waiting for room has not started and reserves nothing there: the pools'
    /// pollers are not published either, since an engine pool's runners alone would reserve more
    /// than a small machine has. With the lock held.
    fn publish(a: *Admission) void {
        const b = &(a.budget orelse return);
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        const wall_ms = std.Io.Clock.real.now(a.io).toMilliseconds();
        var own: [Budget.max_own]Budget.Mine = undefined;
        var n: usize = 0;
        for (a.slots, 0..) |s, i| {
            if (n == own.len) break;
            if (s.waiting or !s.running() or s.started_ms <= now_ms - ramp_ms) continue;
            own[n] = .{
                .slot = @truncate(i),
                .mb = a.slotMb(s),
                .expiry_ms = wall_ms + (s.started_ms + ramp_ms - now_ms),
            };
            n += 1;
        }
        b.publish(a.io, wall_ms, own[0..n]);
    }

    /// Takes this pool's lines out of the shared record, at the pool's end: what a runner stopped
    /// no longer reserves.
    pub fn release(a: *Admission) void {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const b = &(a.budget orelse return);
        b.publish(a.io, std.Io.Clock.real.now(a.io).toMilliseconds(), &.{});
    }
};

/// How long a job that holds a contended lock is let alone for, ms, before `govern` looks at it again.
const lock_pause_backoff_ms = 5 * std.time.ms_per_s;

/// Whether one of `procs` (a `cgroup.procs`: one pid a line) holds a lock in `locks` (`/proc/locks`)
/// that a waiter is listed under. A line is `<n>: <TYPE> <ADVISORY|MANDATORY> <READ|WRITE> <pid>
/// <dev:inode> <start> <end>`; a waiter's is `<n>: -> <TYPE> ...`, with the number of the lock it waits for.
fn contendedLockHeld(locks: []const u8, procs: []const u8) bool {
    var held: [64]u64 = undefined;
    var n_held: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, locks, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const id_text = f.next() orelse continue;
        const id = std.fmt.parseInt(u64, std.mem.trimEnd(u8, id_text, ":"), 10) catch continue;
        const kind = f.next() orelse continue;
        if (std.mem.eql(u8, kind, "->")) continue;
        _ = f.next(); // ADVISORY
        _ = f.next(); // READ or WRITE
        const pid = f.next() orelse continue;
        var ps = std.mem.tokenizeScalar(u8, procs, '\n');
        const mine = while (ps.next()) |p| {
            if (std.mem.eql(u8, p, pid)) break true;
        } else false;
        if (mine and n_held < held.len) {
            held[n_held] = id;
            n_held += 1;
        }
    }
    if (n_held == 0) return false;
    lines = std.mem.tokenizeScalar(u8, locks, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const id_text = f.next() orelse continue;
        const id = std.fmt.parseInt(u64, std.mem.trimEnd(u8, id_text, ":"), 10) catch continue;
        if (!std.mem.eql(u8, f.next() orelse continue, "->")) continue;
        if (std.mem.indexOfScalar(u64, held[0..n_held], id) != null) return true;
    }
    return false;
}

/// One runner's place at the gate. The runner is counted in `Admission.polling` from the check that
/// lets it through until it leaves: when it takes a job, or its cycle ends.
/// How long a job has been paused in all (ms, monotonic, only ever growing): what a timeout's
/// deadline is moved by (`Gate.pausedMs`). A fake one is given in tests.
pub const PauseClock = union(enum) {
    /// A job's place at the gate: what it has been paused for.
    gate: *Gate,
    /// A total that something else keeps, in ms (the tests set it by hand).
    counter: *const std.atomic.Value(i64),

    pub fn total(c: PauseClock) i64 {
        return switch (c) {
            .gate => |g| g.pausedMs(),
            .counter => |n| n.load(.acquire),
        };
    }
};

pub const Gate = struct {
    pool: *Admission,
    /// This runner's entry in `pool.slots`.
    slot: usize = 0,
    /// Counted in `pool.polling`.
    claimed: bool = false,
    /// Held at the last check: the resume thresholds apply.
    holding: bool = false,
    /// Set by `check` when it let the runner through although the machine had not the room, because
    /// nothing else runs (`Admission.idleFor`): the hold it overrode. The caller says so.
    forced: ?Hold = null,
    /// The forced poll was logged, once for as long as it lasts.
    forced_told: bool = false,
    /// The hold was logged, so its end is logged too, once each.
    announced: bool = false,
    /// The pool's pre-warm (`loop.Warmer`), not a runner: it is never counted as polling, and it
    /// reserves against the jobs that run, not the runners polling. A pool is sized so that its
    /// idle pollers' worst cases fill the gate (16 on the laptop: 17 GB of 18), so against them
    /// it waited for ever, and precisely while the machine was idle. A job a poller is handed
    /// while the warm runs still counts the warm (`leave`).
    warm: bool = false,

    /// Null when the runner may poll for a job (and it is then counted as polling); otherwise why
    /// not. For the pre-warm (`warm`): whether it may start now. A runner polling reserves for the
    /// runners beside it and the jobs running, and for the one job that waits longest for room
    /// (`Admission.withHead`), not for the others waiting behind it (#415). When nothing runs and
    /// no other runner polls, the one asking polls even without room (`Admission.idleFor`,
    /// `forced`), so a machine that cannot fit a job says so and still works (#406).
    pub fn check(g: *Gate) ?Hold {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        const signal = a.signals(now_ms);
        // A runner asks beside every runner polling; the warm asks for itself alone.
        const asking = if (g.warm) 1 else a.polling + @intFromBool(!g.claimed);
        var r = a.withHead(a.reserved(now_ms, asking, false), null, now_ms);
        // The pre-warm is a job on the engine, not a native one, however it is counted.
        if (g.warm and a.native) r.native_mb -|= a.unknown();
        var hold = decide(a.limits, signal, r, g.holding);
        // A job waits for room and the runner would take it: it may still poll if it fits without
        // that job, since what it is handed is told at `start`, where a job that is not expected
        // to be short waits behind the first in line. The cost is the runner it holds, and no more
        // than half the pool's are let to (`Admission.aheadOpen`, #415).
        if (hold != null and !g.warm and a.head(now_ms) != null) {
            const no_head = a.reserved(now_ms, asking, false);
            if (decide(a.limits, signal, no_head, g.holding) == null and
                a.waitingCount() < a.slots.len / 2 and a.aheadOpen(signal, now_ms))
            {
                hold = null;
            }
        }
        g.forced = null;
        if (hold) |h| if (!g.warm and a.idleFor(h, g.claimed)) {
            g.forced = h;
            hold = null;
        };
        g.holding = hold != null;
        if (g.warm) return hold;
        if (hold == null and !g.claimed) a.polling += 1;
        if (hold != null and g.claimed) a.polling -= 1;
        g.claimed = hold == null;
        return hold;
    }

    /// Memory one layer download in flight takes: the write buffer (1 MiB), zr-net's body queue (1 MiB,
    /// up to 1.5 MiB with a read landing: call.rs's queue test) and the connection's buffers.
    pub const fetch_mb = 4;

    /// How many layers of an image the job downloads at once, chosen when the pull starts: as many as
    /// there are layers still to fetch and cores left by the pool's other running jobs (each counted
    /// as using one), at least 2 (a download waits on the network as much as it computes) and at
    /// most `cap`, then fewer while the gate's own signals (memory available, pressure, swap growth:
    /// `decide`) say the machine has not the room for that many at `fetch_mb` each, down to 1.
    /// `why` names what limited it, for the log.
    pub fn fetchConcurrency(g: *Gate, layers: usize, cores: u32, cap: u32, why: *[]const u8) u32 {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        var others: u32 = 0;
        for (a.slots, 0..) |*s, i| {
            if (i != g.slot and s.running()) others += 1;
        }
        const free = cores -| others;
        const wanted: u32 = @max(2, @min(free, cap));
        var n: u32 = @min(std.math.cast(u32, layers) orelse wanted, wanted);
        why.* = if (n == layers) "layers" else if (free < cap) "cores left by other jobs" else "cap";
        const signal = a.signals(std.Io.Clock.awake.now(a.io).toMilliseconds());
        while (n > 1 and decide(a.limits, signal, .{ .jobs = 0, .mb = @as(u64, n) * fetch_mb }, false) != null) n -= 1;
        if (n == 1 and layers > 1) why.* = "memory or pressure at the gate";
        return @max(1, n);
    }

    /// How a job named on a native pool fares at the gate (`Gate.start`).
    pub const Start = union(enum) {
        /// It may run: it reserves its estimate from now, for `ramp_ms` or until it ends.
        started,
        /// No room, and the job waits.
        wait: Hold,
        /// No room either, but nothing else runs, so none will come of waiting: the machine is
        /// as free as it gets. It runs, under its cgroup's `memory.max`, and the reason it would
        /// have waited is told.
        forced: Hold,
    };

    /// Whether the runner's job, handed out and named (`assigned`), runs now. A runner cannot
    /// know its job before GitHub hands it one, so a native pool's pollers reserve little
    /// (`Admission.unknown`) and the room is looked for here, for this job's estimate: what
    /// jobs of its name took, or the worst case for a name not seen. Decided under the lock, so
    /// that jobs named in the same moment pass one at a time, each counting the ones before it:
    /// a burst of heavy jobs gets as far as there is room for, and the rest wait, holding the
    /// jobs GitHub gave them (`Renewer`). Waiting jobs do not reserve against each other, which
    /// would hold them all for ever; a job that is not first in line leaves room for the one that
    /// is (`withHead`). When none else runs, the one that came first is let through
    /// however little room there is: the machine cannot get freer, and a job over `memory.max`
    /// is the kernel's to end. Always `started` for a job that does not wait: on the engine, or
    /// the pre-warm.
    pub fn start(g: *Gate) Start {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const s = &a.slots[g.slot];
        if (!s.waiting) return .started;
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        const signal = a.signals(now_ms);
        const est: u64 = s.est_mb orelse a.unknown();
        var r = a.withHead(a.reserved(now_ms, a.polling, false), g.slot, now_ms);
        r.jobs += 1;
        r.mb += est;
        r.native_mb += est;
        const decided = decide(a.limits, signal, r, g.holding);
        // After the room: a cooldown is no reason to ask for more room once it ends.
        g.holding = decided != null;
        const h = decided orelse a.cooldownHold(g.slot, est, now_ms) orelse {
            Admission.admit(s, now_ms);
            a.publish();
            return .started;
        };
        // No room beside the first in line, but room without it, and a name expected to be gone
        // soon: it goes ahead (#415). A name not learned is long, and waits its turn. Not in a
        // cooldown, which holds every big job, short or not.
        if (h != .cooldown and a.head(now_ms) != &a.slots[g.slot]) {
            const short = if (a.runMs(s.key)) |ms| ms <= short_run_ms else false;
            var no_head = a.reserved(now_ms, a.polling, false);
            no_head.jobs += 1;
            no_head.mb += est;
            no_head.native_mb += est;
            if (short and decide(a.limits, signal, no_head, false) == null and
                a.aheadOpen(signal, now_ms))
            {
                Admission.admit(s, now_ms);
                a.publish();
                s.ahead = true;
                g.holding = false;
                return .started;
            }
        }
        if (!a.firstAlone(g.slot, now_ms)) return .{ .wait = h };
        Admission.admit(s, now_ms);
        a.publish();
        g.holding = false;
        return .{ .forced = h };
    }

    /// The job runs whatever the room: GitHub cancelled it while it waited, and what is left to
    /// run is the steps that survive a cancel.
    pub fn startNow(g: *Gate) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const s = &a.slots[g.slot];
        if (s.waiting) {
            Admission.admit(s, std.Io.Clock.awake.now(a.io).toMilliseconds());
            a.publish();
        }
    }

    /// The runner stops polling; `took_job` when because it was handed a job, whose memory is then
    /// reserved for `ramp_ms`, or until the job ends (`ended`) if that is sooner: the worst case
    /// until its name is known (`assigned`).
    pub fn leave(g: *Gate, took_job: bool) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        defer a.changed();
        if (g.claimed) a.polling -= 1;
        g.claimed = false;
        if (!took_job) return;
        // Two jobs overlap exactly when one starts while the other runs, so marking both here
        // catches every overlap, however briefly the jobs shared the engine.
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        a.slots[g.slot] = .{ .started_ms = now_ms, .overlaps = a.shareEngine(g.slot, true) };
    }

    /// The runner's job has priority `level` (`priority.zig`), from the policy or its own
    /// marker. Called after `assigned` and before `start`: the line ahead of a job that is waiting
    /// is ordered by it, so a held runner looks again.
    pub fn prioritize(g: *Gate, level: priority.Level) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        defer a.changed();
        const s = &a.slots[g.slot];
        if (s.running()) s.level = @min(level, priority.max_level);
    }

    /// How long the job's steps have been paused so far, in ms on the awake clock (monotonic):
    /// every pause that ended, and the one under way. A step's and the job's timeouts are
    /// extended by what this gained while they ran, so a pause never eats a `timeout-minutes`.
    /// Pauses do not overlap (a slot is paused or not), so none is counted twice.
    pub fn pausedMs(g: *Gate) i64 {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const s = a.slots[g.slot];
        if (!s.paused) return s.paused_total_ms;
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        return s.paused_total_ms +| @max(0, now_ms - s.paused_since_ms);
    }

    /// `pausedMs` as a clock to hand to what enforces the timeouts.
    pub fn pauseClock(g: *Gate) PauseClock {
        return .{ .gate = g };
    }

    /// The runner's job's priority, and its estimate in MB (0 when not known).
    pub fn standing(g: *Gate) struct { level: priority.Level, est_mb: u32 } {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const s = a.slots[g.slot];
        return .{ .level = s.level, .est_mb = s.est_mb orelse 0 };
    }

    /// The runner's job is known as `key` (`jobKey`): it reserves what jobs of that name took, or
    /// the worst case for a name not seen yet, and is measured from here (`Admission.sample`). On
    /// a native pool it reserves what it took natively, or else on the engine (it went there
    /// last time, and likely will again), or else the native worst case, until it is known to run
    /// natively (`native`) or on the engine (`backToEngine`). It waits for room to start
    /// (`start`) from here; on the engine it does not wait.
    pub fn assigned(g: *Gate, key: u64) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        defer a.changed();
        const s = &a.slots[g.slot];
        std.debug.assert(s.running());
        s.key = key;
        s.level = a.limits.priority.default;
        // The pre-warm never waits here: `ready` let it through already. It reserves as on the
        // engine until the native store's warm makes its cgroup (`native`), and stays on the
        // engine for the engine's warm.
        if (a.native and !g.warm) {
            // Unlearned, the worst case, as `noHigh` has it where jobs cannot swap: until it is
            // native, and its estimate is what it is.
            s.est_mb = if (a.limits.native_per_job_mb == 0)
                0
            else
                a.reserve(a.learned_native.estimate(key)) orelse
                    a.reserve(a.learned.estimate(key)) orelse a.worstCase(true);
            // It waits for room (`start`) before anything of it runs.
            s.waiting = true;
            a.waits += 1;
            s.wait_seq = a.waits;
            s.queued_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        } else if (a.limits.per_job_mb > 0) s.est_mb = a.reserve(a.learned.estimate(key));
        // Measured on the engine until it goes native, so a job a native pool sends to Dagger is
        // learned there. Without the engine's cgroup (another OS, `RUNNER_ENGINE_CGROUP=none`)
        // nothing is measured on the engine, nothing learned, and every job there reserves
        // `per_job_mb`.
        a.engineBaseline(s);
    }

    /// The job's name, as the health line shows it (`Admission.heartbeat`). Not the gate's key: that
    /// is a hash, which says nothing to someone reading the log after an outage.
    pub fn named(g: *Gate, name: []const u8) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const s = &a.slots[g.slot];
        if (!s.running()) return;
        s.name_len = std.math.lossyCast(u8, copyPrintable(&s.name_buf, name));
    }

    /// The runner's job runs on the native backend, in the cgroup `dir` (`native/cgroup.zig`), or
    /// in none (null). It is measured in its cgroup, from nothing (the cgroup is new), instead of
    /// from the engine's working set, where it takes nothing; so it is never measured beside
    /// another job, and it does not count against the engine's cap. Without a cgroup it is not
    /// measured, as a job without an engine signal is not. It reserves what it took natively
    /// before, or `native_per_job_mb`. A job the gate was not told of (`leave`) is left alone.
    ///
    /// Returns the `memory.high` to give its cgroup, in MB (`nativeHighMb`), or null for none:
    /// without a cgroup, with `native_per_job_mb` off, or for a job the gate was not told of.
    pub fn native(g: *Gate, dir: ?[]const u8) ?u32 {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        defer a.changed();
        const s = &a.slots[g.slot];
        if (!s.running()) return null;
        s.waiting = false;
        if (!s.native) {
            _ = a.shareEngine(g.slot, false);
            s.overlaps = 0;
        }
        s.native = true;
        s.cgroup_len = 0;
        s.base_mb = null;
        s.high_mb = null;
        const est = a.nativeEstimate(s.key);
        s.est_mb = est;
        const d = dir orelse return null;
        if (d.len > s.cgroup_buf.len) return null;
        @memcpy(s.cgroup_buf[0..d.len], d);
        s.cgroup_len = d.len;
        s.base_mb = 0;
        s.peak_mb = workingSetMb(a.io, d) orelse 0;
        if (est > 0) s.high_mb = nativeHighMb(est);
        return s.high_mb;
    }

    /// The job's memory cannot be reclaimed (`cgroup.canSwap`), so it gets no `memory.high`, which
    /// would stop it instead of slowing it, and none is raised (`growHigh`): it is learned at what
    /// it took, and `memory.max` (`limit_mb`) ends it if it takes too much. With nothing to hold it
    /// to its estimate, a job not learned yet may be as heavy as any before it, so it reserves
    /// that while it ramps up, no more than it may take: `native_per_job_mb` would let in a burst
    /// of new heavy names at 256 MB each. It holds the jobs after it for `ramp_ms` at the most,
    /// and no job before it. The same worst case is what a job not learned yet asks for to start
    /// (`assigned`, `start`), so a burst of new names is let through one at a time.
    pub fn noHigh(g: *Gate, limit_mb: ?u64) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        defer a.changed();
        const s = &a.slots[g.slot];
        s.high_mb = null;
        const learned = if (s.key) |k| a.learned_native.estimate(k) else null;
        if (learned != null) return;
        const worst = a.worstCase(true);
        s.est_mb = if (limit_mb) |l| @min(worst, l) else worst;
    }

    /// The job's swap turned out above 0 (`--memory-swap`, `Backend.limitSwap`) after `noHigh` took
    /// its `memory.high` away: what it reserves goes back to its estimate, and `memory.high` is
    /// what the estimate gives (`nativeHighMb`), which is returned for the caller to set. Null
    /// when the job has no estimate to give one (`native_per_job_mb` 0), or is not running.
    pub fn restoreHigh(g: *Gate) ?u32 {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        defer a.changed();
        const s = &a.slots[g.slot];
        if (!s.running() or !s.native) return null;
        const est = a.nativeEstimate(s.key);
        s.est_mb = est;
        if (est == 0) return null;
        s.high_mb = nativeHighMb(est);
        return s.high_mb;
    }

    /// The job runs on the Dagger engine after all: a native pool's job that the native backend
    /// cannot run, or one whose native set-up (`native`) found it cannot run there. It takes the
    /// engine's cap again, reserves what it took on the engine (or the engine's worst case), and is
    /// measured there from now, so it is learned under the engine, beside the jobs it now shares
    /// the engine with, rather than from its native cgroup's few MB.
    pub fn backToEngine(g: *Gate) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        defer a.changed();
        const s = &a.slots[g.slot];
        if (!s.running()) return;
        s.waiting = false;
        if (s.native) s.overlaps = a.shareEngine(g.slot, true);
        s.native = false;
        s.cgroup_len = 0;
        s.high_mb = null;
        s.over_high = false;
        s.est_mb = null;
        if (a.limits.per_job_mb > 0) if (s.key) |k| {
            s.est_mb = a.reserve(a.learned.estimate(k));
        };
        s.base_mb = null;
        a.engineBaseline(s);
    }

    /// The runner's native job's cgroup is about to be removed: read a last time, then no more.
    pub fn nativeDone(g: *Gate) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const s = &a.slots[g.slot];
        s.ending = true;
        // Its processes are about to be removed with the cgroup, which a frozen one would hold up.
        _ = a.thaw(s, "ended");
        // A thaw that failed leaves it paused: what it was paused for still counts.
        if (s.paused) s.paused_total_ms +|= @max(0, std.Io.Clock.awake.now(a.io).toMilliseconds() - s.paused_since_ms);
        s.paused = false;
        s.thaw_failed = false;
        if (s.cgroup()) |dir| {
            if (workingSetMb(a.io, dir)) |mb| s.peak_mb = @max(s.peak_mb, mb);
            var buf: [512]u8 = undefined;
            if (readIn(a.io, dir, "memory.events", &buf)) |text| {
                s.over_high = (parseStat(text, "high") orelse 0) > 0;
                // A kill took a process of the job: what it took is a lower bound (`ended`), and
                // big jobs wait a while (`cooldownHold`).
                if ((parseStat(text, "oom_kill") orelse 0) > 0) {
                    s.killed = true;
                    s.oom_cap_mb = (readBytes(a.io, dir, "memory.max") orelse 0) >> 20;
                    a.cooldown_until_ms = std.Io.Clock.awake.now(a.io).toMilliseconds() + oom_cooldown_ms;
                }
            } else |_| {}
        }
        s.cgroup_len = 0;
    }

    /// The runner's job replayed a step from the step cache: what it took is not learned.
    pub fn replayed(g: *Gate) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        a.slots[g.slot].replayed = true;
    }

    /// The runner's job is to be signalled, or is over (cancel, timeout, shutdown, its end): its
    /// steps must not be frozen then, or the signals wait in a frozen cgroup until `freeze_max_ms`
    /// lets it go. A failed thaw is logged and the caller goes on: the kernel's `cgroup.kill`
    /// ends a frozen cgroup anyway.
    pub fn thaw(g: *Gate) void {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        // Ending first, under the lock `govern` takes: it cannot freeze the job again between the
        // thaw and the signal that follows it.
        a.slots[g.slot].ending = true;
        _ = a.thaw(&a.slots[g.slot], "signal");
    }

    /// The runner's job is over: its memory is no longer reserved. Without this a job reserved its
    /// memory for the whole `ramp_ms` however short it was, so a burst of short jobs went through
    /// at most (available - floor) / per-job every two minutes: 1.5 jobs a minute on razorbill.
    /// What the job was seen to take is learned for its name, and returned when that changed what
    /// its name reserves, for the log. Null for a job not measured, or already ended.
    pub fn ended(g: *Gate) ?Learned.Change {
        const a = g.pool;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        defer a.changed();
        _ = a.thaw(&a.slots[g.slot], "ended");
        const s = a.slots[g.slot];
        a.slots[g.slot] = .{};
        const now_ms = std.Io.Clock.awake.now(a.io).toMilliseconds();
        if (s.replayed) return null;
        const key = s.key orelse return null;
        const base = s.base_mb orelse return null;
        // At most 1 TB, so that it fits the table's u32 and sums of them cannot overflow.
        var seen_mb: u32 = @intCast(@min(@max(s.peak_mb -| base, Learned.min_mb), 1 << 20));
        // A native job that outgrew its estimate and met its `memory.high` was held down there
        // (its allocations slowed, its pages reclaimed or swapped out), so what it was seen to take
        // is what the limit let it, not what it needed: learned as no less than the limit, its next
        // run's limit is twice as high, until a run fits under it.
        if (s.native and s.over_high and seen_mb > (s.est_mb orelse 0)) if (s.high_mb) |h| {
            seen_mb = @max(seen_mb, h);
        };
        // Separate tables: an engine reading is not a native one (the module's doc comment).
        const table = if (s.native) &a.learned_native else &a.learned;
        const before = table.estimate(key);
        // A native job killed for memory was cut short: what it took is a lower bound. It is
        // learned as the raised estimate, so the next run reserves room for more than it got, and
        // not as a small run that teaches a size too small to finish in.
        if (s.native and s.killed) {
            const raised = a.oomRaise(seen_mb, before orelse s.est_mb orelse 0, s.oom_cap_mb);
            logfmt.warn(
                "job_killed_for_memory",
                "key={x:0>16} seen_mb={d} next_mb={d}",
                .{ key, seen_mb, raised },
            );
            seen_mb = raised;
        }
        // A native job ran in a cgroup of its own: alone, whatever else ran.
        const alone = s.native or !s.overlapped();
        const after = table.record(key, seen_mb, alone);
        // How long it ran, for the jobs that may go ahead of one waiting for room (`aheadOpen`): not
        // a job that never started (cancelled while it waited), and not one that replayed steps,
        // which ran less than its next real run will (above).
        if (!s.waiting) table.recordRun(key, now_ms -| s.started_ms);
        if (a.persist) |*p| p.dirty = true;
        if (before == after) return null;
        return .{ .seen_mb = seen_mb, .estimate_mb = after, .alone = alone, .native = s.native };
    }
};

/// What jobs took, by name (`jobKey`): the engine's working set at its highest while each ran, less
/// what it was when the job's name became known. Fixed in size: the name least recently used makes
/// room for a new one. A job that replayed any step from the step cache is not learned from: it
/// ran little of its work and took far less than its next real run will, and re-runs of one commit
/// after a restart would otherwise teach an estimate that under-reserves the run that matters.
///
/// A run that shared the engine with another job (`Slot.overlapped`) measured both: an upper
/// bound on its own peak, not the peak. On razorbill the first `zig build test` runs overlapped
/// another and were learned at 2.9 and 3.1 GB, against 1.6 GB alone; kept as peaks, they doubled
/// zig's estimate and the worst case with it, and held runners for memory no job needed. So runs
/// alone and runs beside others are kept apart: a name reserves the most of its recent runs alone,
/// and only while it has none, the least of its recent runs beside others, still an upper bound.
pub const Learned = struct {
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    /// Counts uses, so that the entry least recently used has the smallest `used`.
    tick: u64 = 0,

    pub const capacity = 64;
    /// A job reserves the most it took in its last `kept` runs alone: a job that varies with what
    /// it is given (a cache missed, a larger change) is reserved for its heavier runs.
    pub const kept = 5;
    /// The least a job is seen to take: one that ran while another job freed memory can measure 0.
    pub const min_mb = 64;
    /// Each run recorded lowers a name's estimate by at most this fraction of it (`Entry.held`):
    /// without it the estimate fell in one step, from the heaviest of the last five runs to the
    /// next, the run after a rare heavy one left them. By 1/8 a run, the estimate halves in
    /// about five runs; counted in runs, not hours, as a job that runs rarely is also seen rarely.
    pub const decay_den = 8;
    /// The longest run kept: 12 days, so that it fits the table's u32 and the file.
    pub const max_run_ms = 1 << 30;

    const Entry = struct {
        key: u64,
        alone: Runs = .{},
        beside: Runs = .{},
        /// How long the last `kept` runs took, in ms, whatever they were beside (`recordRun`).
        ran: Runs = .{},
        used: u64 = 0,
        /// The least the estimate falls to when the run that set it leaves the last `kept`: it
        /// comes down by `1/decay_den` of itself with each run recorded (`record`), not in one
        /// step. Raised at once, lowered slowly (Autopilot, Borg). 0 in a file from before it.
        held: u32 = 0,

        fn window(e: *const Entry) u32 {
            if (e.alone.n > 0) return std.mem.max(u32, e.alone.slice());
            if (e.beside.n == 0) return 0;
            return std.mem.min(u32, e.beside.slice());
        }

        fn estimate(e: *const Entry) u32 {
            return @max(e.window(), e.held);
        }
    };

    /// The last `kept` runs' MB (or ms), oldest overwritten first.
    const Runs = struct {
        v: [kept]u32 = undefined,
        /// Runs in `mb`, up to `kept`, and where the next one goes.
        n: u8 = 0,
        next: u8 = 0,

        fn slice(r: *const Runs) []const u32 {
            return r.v[0..r.n];
        }

        fn push(r: *Runs, value: u32) void {
            r.v[r.next] = value;
            r.next = (r.next + 1) % kept;
            r.n = @min(r.n + 1, kept);
        }
    };

    /// A job's end that changed what its name reserves: what it took, whether it ran alone, and
    /// what is now reserved; natively (in its own cgroup) or on the engine.
    pub const Change = struct { seen_mb: u32, estimate_mb: u32, alone: bool, native: bool = false };

    /// What a job of this name reserves, or null for a name not seen.
    fn estimate(l: *Learned, key: u64) ?u32 {
        const e = l.find(key) orelse return null;
        l.tick += 1;
        e.used = l.tick;
        return e.estimate();
    }

    /// A run of `key` that took `seen_mb`, `alone` or beside other jobs; returns what its name now
    /// reserves.
    fn record(l: *Learned, key: u64, seen_mb: u32, alone: bool) u32 {
        const e = l.find(key) orelse e: {
            if (l.len < capacity) {
                l.len += 1;
            } else {
                var lru: usize = 0;
                for (l.entries, 0..) |x, i| if (x.used < l.entries[lru].used) {
                    lru = i;
                };
                // The last slot is the one reused: swapped in, so `entries[0..len]` stays whole.
                std.mem.swap(Entry, &l.entries[lru], &l.entries[capacity - 1]);
            }
            l.entries[l.len - 1] = .{ .key = key };
            break :e &l.entries[l.len - 1];
        };
        const prior = e.estimate();
        const runs = if (alone) &e.alone else &e.beside;
        runs.push(seen_mb);
        e.held = prior - prior / decay_den;
        l.tick += 1;
        e.used = l.tick;
        return e.estimate();
    }

    /// A run of `key` took `ms` from start to end; for a name `record` has seen (the job ended
    /// with its memory learned). A run is at least 1 ms and at most `max_run_ms`.
    fn recordRun(l: *Learned, key: u64, ms: i64) void {
        const e = l.find(key) orelse return;
        e.ran.push(std.math.lossyCast(u32, std.math.clamp(ms, 1, max_run_ms)));
    }

    /// How long the longest of the last `kept` runs of `key` took, in ms: not the mean, so that a
    /// job that is sometimes long is not taken for a short one. Null for a name with no run
    /// learned. Does not count as a use of the name.
    fn longest(l: *const Learned, key: u64) ?u32 {
        for (l.entries[0..l.len]) |*e| if (e.key == key) {
            return if (e.ran.n == 0) null else std.mem.max(u32, e.ran.slice());
        };
        return null;
    }

    /// The most any known name reserves; 0 with none known.
    fn largest(l: *const Learned) u32 {
        var most: u32 = 0;
        for (l.entries[0..l.len]) |*e| most = @max(most, e.estimate());
        return most;
    }

    fn find(l: *Learned, key: u64) ?*Entry {
        for (l.entries[0..l.len]) |*e| if (e.key == key) return e;
        return null;
    }
};

// ---- What jobs took, kept between runs (#407) ----

/// Where the learned estimates are kept between runs.
pub const Persist = struct {
    /// The file; its temp file is `path` + ".tmp".
    path: []const u8,
    identity: Identity,
    /// Something was learned since the last write.
    dirty: bool = false,
    written_ms: i64 = std.math.minInt(i64),
    /// A failed write was warned of already, until one succeeds.
    warned: bool = false,

    /// At most this often a change is written; a later one waits for the next look, and the pool's
    /// end writes what is left (`Admission.flush`).
    pub const min_interval_ms = 10 * std.time.ms_per_s;
};

/// What the estimates were measured on: a machine's memory accounting and a backend's reading of a
/// job differ, so a file written elsewhere or by another backend is wrong here (#407).
pub const Identity = struct {
    machine_buf: [64]u8 = undefined,
    machine_len: usize = 0,
    /// `MemTotal`, in MB; 0 when unknown.
    memory_mb: u64 = 0,
    native: bool = false,

    fn machine(i: *const Identity) []const u8 {
        return i.machine_buf[0..i.machine_len];
    }

    /// The machine id (`/etc/machine-id`), else the host name, else "unknown"; its memory; and the
    /// pool's backend.
    pub fn read(io: std.Io, paths: Paths, native: bool) Identity {
        var i: Identity = .{ .native = native };
        for ([_][]const u8{ paths.machine_id, paths.hostname }) |file| {
            var buf: [64]u8 = undefined;
            const text = std.Io.Dir.cwd().readFile(io, file, &buf) catch continue;
            const id = std.mem.trim(u8, text, " \n\t\r");
            if (id.len == 0 or std.mem.indexOfAny(u8, id, " \n\t\r") != null) continue;
            @memcpy(i.machine_buf[0..id.len], id);
            i.machine_len = id.len;
            break;
        }
        if (i.machine_len == 0) {
            @memcpy(i.machine_buf[0..7], "unknown");
            i.machine_len = 7;
        }
        var mem_buf: [4096]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(io, paths.meminfo, &mem_buf)) |text| {
            i.memory_mb = parseMeminfo(text).total_mb orelse 0;
        } else |_| {}
        return i;
    }

    /// Why a file written for `file` is no good for `i`, or null if it is.
    fn mismatch(i: *const Identity, file: Identity) ?[]const u8 {
        if (!std.mem.eql(u8, i.machine(), file.machine())) return "it was written on another machine";
        if (i.native != file.native) return "it was written by another backend";
        // MemTotal moves a little between boots (the kernel's own reservations); a different amount
        // of memory is another machine as far as the accounting goes (a resized VM).
        const diff = if (i.memory_mb > file.memory_mb) i.memory_mb - file.memory_mb else file.memory_mb - i.memory_mb;
        if (diff > @max(i.memory_mb, file.memory_mb) / 16) return "the machine's memory is not what it was";
        return null;
    }
};

/// What `Admission.restore` found.
pub const Restore = union(enum) {
    /// No file: a first start.
    absent,
    /// The estimates read, in both tables.
    loaded: u32,
    /// A file that is not used, and why; to be warned of.
    ignored: []const u8,
};

/// v3 adds `Entry.held` to each line. A v2 file is read as it was (held 0), so an upgrade keeps
/// what was learned; v3 is written, so an older runner reading it refuses it by its version and
/// learns again, as it does for any file it does not know.
const file_header = "zig-runner memory gate v3";
const file_header_v2 = "zig-runner memory gate v2";
const file_header_prefix = "zig-runner memory gate ";

/// Both tables, as the file holds them.
const Tables = struct { engine: Learned = .{}, native: Learned = .{} };

/// The tables as text: the header, the identity, then one line for each name, in the order the
/// tables hold them.
fn render(w: *std.Io.Writer, id: Identity, t: *const Tables) std.Io.Writer.Error!void {
    try w.print("{s}\nmachine {s}\nmemory_mb {d}\nbackend {s}\n", .{
        file_header,
        id.machine(),
        id.memory_mb,
        if (id.native) "native" else "dagger",
    });
    inline for (.{ "engine", "native" }) |name| {
        const table = &@field(t, name);
        for (table.entries[0..table.len]) |*e| {
            try w.print("e {s} {x:0>16} {d}", .{ name, e.key, e.used });
            inline for (.{ .{ 'A', "alone" }, .{ 'B', "beside" }, .{ 'R', "ran" } }) |run| {
                const runs = &@field(e, run[1]);
                try w.print(" {c} {d} {d}", .{ run[0], runs.n, runs.next });
                for (runs.slice()) |mb| try w.print(" {d}", .{mb});
            }
            try w.print(" H {d}\n", .{e.held});
        }
    }
}

const FileError = error{ Format, WrongVersion, Foreign };

/// The tables in `text` if it is a file for `id`: all of them or an error, for half a file would
/// teach estimates that are not any run's.
fn parseTables(text: []const u8, id: Identity, out: *Tables, why: *[]const u8) FileError!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return error.Format;
    const v2 = std.mem.eql(u8, first, file_header_v2);
    if (!v2 and !std.mem.eql(u8, first, file_header)) {
        return if (std.mem.startsWith(u8, first, file_header_prefix)) error.WrongVersion else error.Format;
    }
    var file: Identity = .{};
    for (0..3) |_| {
        var words = std.mem.tokenizeScalar(u8, lines.next() orelse return error.Format, ' ');
        const key = words.next() orelse return error.Format;
        const value = words.next() orelse return error.Format;
        if (words.next() != null) return error.Format;
        if (std.mem.eql(u8, key, "machine")) {
            if (value.len > file.machine_buf.len) return error.Format;
            @memcpy(file.machine_buf[0..value.len], value);
            file.machine_len = value.len;
        } else if (std.mem.eql(u8, key, "memory_mb")) {
            file.memory_mb = std.fmt.parseInt(u64, value, 10) catch return error.Format;
        } else if (std.mem.eql(u8, key, "backend")) {
            if (std.mem.eql(u8, value, "native")) {
                file.native = true;
            } else if (!std.mem.eql(u8, value, "dagger")) return error.Format;
        } else return error.Format;
    }
    if (id.mismatch(file)) |reason| {
        why.* = reason;
        return error.Foreign;
    }
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, words.next() orelse return error.Format, "e")) return error.Format;
        const which = words.next() orelse return error.Format;
        const table = if (std.mem.eql(u8, which, "engine"))
            &out.engine
        else if (std.mem.eql(u8, which, "native"))
            &out.native
        else
            return error.Format;
        if (table.len == Learned.capacity) return error.Format;
        var e: Learned.Entry = .{ .key = 0 };
        e.key = std.fmt.parseInt(u64, words.next() orelse return error.Format, 16) catch return error.Format;
        e.used = std.fmt.parseInt(u64, words.next() orelse return error.Format, 10) catch return error.Format;
        inline for (.{
            .{ "A", "alone", 1 << 20 },
            .{ "B", "beside", 1 << 20 },
            .{ "R", "ran", Learned.max_run_ms },
        }) |run| {
            const runs = &@field(e, run[1]);
            if (!std.mem.eql(u8, words.next() orelse return error.Format, run[0])) return error.Format;
            const n = std.fmt.parseInt(u8, words.next() orelse return error.Format, 10) catch return error.Format;
            const next = std.fmt.parseInt(u8, words.next() orelse return error.Format, 10) catch return error.Format;
            if (n > Learned.kept or next >= Learned.kept) return error.Format;
            // Filled from 0 until `kept` runs are there, then overwritten oldest first.
            if (n < Learned.kept and next != n) return error.Format;
            runs.n = n;
            runs.next = next;
            for (runs.v[0..n]) |*mb| {
                mb.* = std.fmt.parseInt(u32, words.next() orelse return error.Format, 10) catch return error.Format;
                if (mb.* > run[2]) return error.Format;
            }
        }
        if (!v2) {
            if (!std.mem.eql(u8, words.next() orelse return error.Format, "H")) return error.Format;
            e.held = std.fmt.parseInt(u32, words.next() orelse return error.Format, 10) catch return error.Format;
            if (e.held > 1 << 20) return error.Format;
        }
        if (words.next() != null) return error.Format;
        if (table.find(e.key) != null) return error.Format;
        table.entries[table.len] = e;
        table.len += 1;
        table.tick = @max(table.tick, e.used);
    }
}

/// Writes `data` to `path` so that a reader finds the old file or the whole new one: to a temp file
/// beside it, synced, renamed over it, and the directory synced for the rename.
pub fn writeFileAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    const linux = std.os.linux;
    const cwd = std.Io.Dir.cwd();
    var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path});
    const dir_path = std.fs.path.dirname(path) orelse ".";
    try cwd.createDirPath(io, dir_path);
    {
        const f = try cwd.createFile(io, tmp, .{});
        defer f.close(io);
        errdefer removeTemp(io, tmp);
        try f.writeStreamingAll(io, data);
        if (linux.errno(linux.fsync(f.handle)) != .SUCCESS) return error.Sync;
    }
    cwd.rename(tmp, cwd, path, io) catch |e| {
        removeTemp(io, tmp);
        return e;
    };
    var dir = try cwd.openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    if (linux.errno(linux.fsync(dir.handle)) != .SUCCESS) return error.Sync;
}

fn removeTemp(io: std.Io, tmp: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, tmp) catch |e| logfmt.warn(
        "memory_gate_temp_not_removed",
        "path={f} err={t}",
        .{ logfmt.q(tmp), e },
    );
}

/// A file of 128 names is about 28 KB.
const file_max_bytes = 48 * 1024;

// ---- A reservation that can never fit (#406) ----

/// A setting whose one job could never start on this machine.
pub const Misfit = struct {
    /// One job's reservation and the setting it comes from.
    setting: []const u8,
    setting_mb: u32,
    /// What must be left beyond it, and the setting it comes from.
    floor_setting: []const u8,
    floor_mb: u32,
    /// What they were compared with ("the machine has", "the engine's cap is"), and its size.
    against: []const u8,
    limit_mb: u64,

    pub fn format(m: Misfit, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print(
            "{s}={d} plus {s}={d} need {d} MB for one job, but {s} {d} MB: no job could ever " ++
                "start, and the memory gate would hold every runner for ever. Lower them, or " ++
                "turn the gate off with RUNNER_ADMISSION=false",
            .{
                m.setting,                           m.setting_mb, m.floor_setting, m.floor_mb,
                @as(u64, m.setting_mb) + m.floor_mb, m.against,    m.limit_mb,
            },
        );
    }
};

/// The memory this process can have at most, in MB: the machine's, or the least `memory.max` of the
/// cgroups the runner is in and above (a systemd `MemoryMax=`, a container's limit) if that is less.
/// Null when `MemTotal` cannot be read.
fn runnerMemory(io: std.Io, paths: Paths) ?struct { mb: u64, cgroup: bool } {
    var buf: [4096]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, paths.meminfo, &buf) catch return null;
    var least: u64 = parseMeminfo(text).total_mb orelse return null;
    var cgroup = false;
    var rel_buf: [4096]u8 = undefined;
    const own = std.Io.Dir.cwd().readFile(io, paths.self_cgroup, &rel_buf) catch return .{ .mb = least, .cgroup = false };
    const rel = parseProcCgroup(own) orelse return .{ .mb = least, .cgroup = false };
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var at: []const u8 = std.fmt.bufPrint(&dir_buf, "{s}{s}", .{ paths.cgroup_root, rel }) catch
        return .{ .mb = least, .cgroup = false };
    while (at.len > paths.cgroup_root.len) {
        if (readBytes(io, at, "memory.max")) |cap| if (cap >> 20 < least) {
            least = cap >> 20;
            cgroup = true;
        };
        at = std.fs.path.dirname(at) orelse break;
    }
    return .{ .mb = least, .cgroup = cgroup };
}

/// A job's identity across runs: its repository, its workflow file without the ref (a branch's
/// runs and main's are one job), and its name as GitHub shows it, a matrix leg's included. This is
/// the trusted scope's job: see `jobKeyIn`.
pub fn jobKey(repository: []const u8, workflow_ref: []const u8, name: []const u8) u64 {
    return jobKeyIn(true, repository, workflow_ref, name);
}

/// `jobKey` within a trust scope: what an untrusted job took is learned apart from what a trusted
/// job of the same name took (`job_steps.packageCacheScope`, the scope the backends keep volumes
/// apart by). Without the scope, a fork's pull request that edits only a workflow's body, with the
/// same file and job name, taught the heavy trusted job's estimate and run time its own tiny ones
/// (#465). The trusted key is the one the gate always had, so the entries a persisted file already
/// holds stay the trusted scope's (they were learned mostly from trusted jobs, and dropping them
/// would only send every job back to the worst case once); the file's format is unchanged.
pub fn jobKeyIn(trusted: bool, repository: []const u8, workflow_ref: []const u8, name: []const u8) u64 {
    const at = std.mem.lastIndexOfScalar(u8, workflow_ref, '@') orelse workflow_ref.len;
    var h: std.hash.Wyhash = .init(0);
    // Each ended by a 0 byte, so that no two different triples hash the same bytes.
    for ([_][]const u8{ repository, workflow_ref[0..at], name }) |part| {
        h.update(part);
        h.update(&.{0});
    }
    // Appended for the untrusted scope only, so that the trusted key does not change.
    if (!trusted) h.update("untrusted\x00");
    return h.final();
}

/// What may start without showing in memory yet: how many jobs, and what they reserve together;
/// `native_mb` of it for native jobs, which do not run in the engine (`Gate.native`).
pub const Reservation = struct { jobs: u32, mb: u64 = 0, native_mb: u64 = 0 };

/// Why a runner may not take a job, for the log.
pub const Hold = union(enum) {
    memory: struct { available_mb: u64, reserved: Reservation, floor_mb: u32 },
    /// Hundredths of a percent.
    pressure: struct { now: u32, limit: u32 },
    /// MB a minute.
    swap: struct { now: u64, limit: u32 },
    engine: struct { used_mb: u64, cap_mb: u64, reserved: Reservation, floor_mb: u32 },
    /// MB a minute.
    engine_swap: struct { now: u64, limit: u32 },
    /// A job was killed for memory a moment ago and others still run (`Admission.cooldownHold`).
    cooldown: struct { left_ms: u64 },

    pub fn format(h: Hold, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (h) {
            .memory => |m| try w.print(
                "{d} MB of memory available; {d} job(s) needing {f} would leave under {d} MB",
                .{ m.available_mb, m.reserved.jobs, gb(m.reserved.mb), m.floor_mb },
            ),
            .engine => |e| try w.print(
                "engine {f} of {f} in use; {d} job(s) needing {f} would leave under {d} MB of " ++
                    "its cap",
                .{ gb(e.used_mb), gb(e.cap_mb), e.reserved.jobs, gb(e.reserved.mb), e.floor_mb },
            ),
            .engine_swap => |s| try w.print(
                "engine swapping {d} MB/min (its cgroup's memory.swap.current), limit {d} MB/min",
                .{ s.now, s.limit },
            ),
            .pressure => |p| try w.print(
                "memory pressure {d}.{d:0>2}% (PSI some avg10), limit {d}%",
                .{ p.now / 100, p.now % 100, p.limit },
            ),
            .cooldown => |c| try w.print(
                "a job was killed for memory recently and others still run; big jobs wait " ++
                    "{d} s more",
                .{(c.left_ms + std.time.ms_per_s - 1) / std.time.ms_per_s},
            ),
            .swap => |s| try w.print("swap growing {d} MB/min, limit {d} MB/min", .{
                s.now,
                s.limit,
            }),
        }
    }
};

/// MB as GB with one decimal, for the log: "3.6 GB".
pub fn gb(mb: u64) Gb {
    return .{ .tenths = mb * 10 / 1024 };
}

const Gb = struct {
    tenths: u64,

    pub fn format(g: Gb, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d} GB", .{ g.tenths / 10, g.tenths % 10 });
    }
};

/// What the decision reads; null is "no signal".
pub const Signals = struct {
    available_mb: ?u64 = null,
    /// PSI `some avg10`, in hundredths of a percent.
    pressure: ?u32 = null,
    swap_growth_mb: ?u64 = null,
    engine: ?EngineMemory = null,
    engine_swap_growth_mb: ?u64 = null,
};

/// Whether one more job may be taken when the jobs `reserved` (this one included) may start
/// without showing in `available_mb` yet: null if so. `holding` applies the resume thresholds
/// instead (`resume_margin_mb`, half the pressure and swap limits).
pub fn decide(limits: Limits, s: Signals, reserved: Reservation, holding: bool) ?Hold {
    if (s.available_mb) |avail| {
        const margin: u64 = if (holding) resume_margin_mb else 0;
        const needed = limits.min_available_mb + reserved.mb;
        if (needed > 0 and avail < needed + margin) return .{ .memory = .{
            .available_mb = avail,
            .reserved = reserved,
            .floor_mb = limits.min_available_mb,
        } };
    }
    // The same reservations against the engine's cap, less the native ones (`native_mb`): a native
    // job runs in its own cgroup and takes nothing of it, and neither does a runner polling on a
    // native pool, whatever job it is handed (#414). Every other job taken runs in the engine.
    if (s.engine) |e| {
        const margin: u64 = if (holding) resume_margin_mb else 0;
        const needed = limits.min_engine_headroom_mb + (reserved.mb -| reserved.native_mb);
        if (needed > 0 and e.cap_mb -| e.used_mb < needed + margin) return .{ .engine = .{
            .used_mb = e.used_mb,
            .cap_mb = e.cap_mb,
            .reserved = reserved,
            .floor_mb = limits.min_engine_headroom_mb,
        } };
    }
    if (s.pressure) |p| if (limits.max_pressure > 0) {
        const limit = limits.max_pressure * 100;
        if (p >= if (holding) limit / 2 else limit)
            return .{ .pressure = .{ .now = p, .limit = limits.max_pressure } };
    };
    if (s.swap_growth_mb) |g| if (limits.max_swap_growth_mb > 0) {
        const limit = limits.max_swap_growth_mb;
        if (g >= if (holding) limit / 2 else limit)
            return .{ .swap = .{ .now = g, .limit = limit } };
    };
    if (s.engine_swap_growth_mb) |g| if (limits.max_swap_growth_mb > 0) {
        const limit = limits.max_swap_growth_mb;
        if (g >= if (holding) limit / 2 else limit)
            return .{ .engine_swap = .{ .now = g, .limit = limit } };
    };
    return null;
}

/// Swap growth as a rate over at least `window_ms`. Runners check at irregular times (before each
/// poll, about every 50 s, and every `Admission.recheck` while held), so the rate is measured
/// against a baseline at least that old, and kept between measurements.
pub const SwapGrowth = struct {
    base: ?struct { used_mb: u64, at_ms: i64 } = null,
    rate: ?u64 = null,

    pub const window_ms = 10 * std.time.ms_per_s;

    /// MB a minute, or null before there are two samples far enough apart. Swap that shrank is 0.
    pub fn update(s: *SwapGrowth, used_mb: u64, now_ms: i64) ?u64 {
        const base = s.base orelse {
            s.base = .{ .used_mb = used_mb, .at_ms = now_ms };
            return null;
        };
        const elapsed = now_ms - base.at_ms;
        if (elapsed < window_ms) return s.rate;
        s.rate = (used_mb -| base.used_mb) * std.time.ms_per_min / @as(u64, @intCast(elapsed));
        s.base = .{ .used_mb = used_mb, .at_ms = now_ms };
        return s.rate;
    }
};

/// The signals as the files give them now.
pub const Sample = struct {
    available_mb: ?u64 = null,
    swap_used_mb: ?u64 = null,
    /// PSI `some avg10`, in hundredths of a percent.
    pressure: ?u32 = null,
    engine: ?EngineMemory = null,
    engine_swap_mb: ?u64 = null,
};

/// Reads the machine's files, and those of the engine's cgroup `engine_dir`; one that cannot be
/// read, or reads as something else, gives no signal.
pub fn read(io: std.Io, paths: Paths, engine_dir: ?[]const u8) Sample {
    var s: Sample = .{};
    // /proc/meminfo is about 1.5 KB; the fields read are near the top.
    var mem_buf: [4096]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(io, paths.meminfo, &mem_buf)) |text| {
        const m = parseMeminfo(text);
        s.available_mb = m.available_mb;
        s.swap_used_mb = m.swap_used_mb;
    } else |_| {}
    var psi_buf: [256]u8 = undefined;
    // PSI compiled in but off (`psi=0`) fails the read with EOPNOTSUPP: no signal either.
    if (std.Io.Dir.cwd().readFile(io, paths.pressure, &psi_buf)) |text| {
        s.pressure = parsePressure(text);
    } else |_| {}
    if (engine_dir) |dir| if (readEngine(io, dir)) |e| {
        s.engine = e;
        // Without swap accounting (`swapaccount=0`) the file is not there: no signal.
        if (readBytes(io, dir, "memory.swap.current")) |b| s.engine_swap_mb = b >> 20;
    };
    return s;
}

/// The engine's cap, and its working set: `memory.current` less what the kernel reclaims first
/// and cheaply as the cgroup nears its cap, `inactive_file` and `slab_reclaimable`. The engine's
/// cache is file-backed and large (image layers, the step and package caches), and the reclaimable
/// slab is the dentries and inodes of the files it hashes and reads: the Zig tool cache's 19,505
/// files every job (docs/BENCHMARKS.md), 180-270 MB on razorbill at idle, where the gate charged 1.3 GB
/// for an engine whose own heap was about 650 MB. Counting either would hold runners, and raise a
/// job's learned size (#144), for memory the engine gives up the moment a job needs it (#126).
/// Active file pages stay counted: they are being read, dropping them turns into reads from the SD
/// card, and without them two unknown 1536 MB jobs would poll at idle on razorbill, the shape of
/// #144. `MemAvailable` leaves both out the same way, so the host's signal and the engine's agree
/// about the same bytes. Dirty and writeback pages sit inside `inactive_file` and are left out
/// although the card must take them first: the gate under-charges most during provisioning's
/// apt-get (622 MB written, and the dentries of every file unpacked), a known under-charge left for
/// its own change. `docker stats` and the kubelet subtract `inactive_file` only, so on the Pi they
/// read the reclaimable slab higher than the log. A key missing from memory.stat subtracts nothing,
/// so the gate can only charge more than meant. Null unless the cap is a number and usage is
/// readable (a cap removed is no longer a limit).
fn readEngine(io: std.Io, dir: []const u8) ?EngineMemory {
    const cap = readBytes(io, dir, "memory.max") orelse return null;
    return .{ .cap_mb = cap >> 20, .used_mb = workingSetMb(io, dir) orelse return null };
}

/// A cgroup's working set in MB, as `readEngine` counts the engine's: `memory.current` less
/// `inactive_file` and `slab_reclaimable`. A native job's own cgroup is read so too
/// (`Gate.native`), so what the gate learns of a job means the same on either backend.
pub fn workingSetMb(io: std.Io, dir: []const u8) ?u64 {
    const current = readBytes(io, dir, "memory.current") orelse return null;
    // memory.stat is about 1.3 KB (cgroup v2 on Linux 7.0), both keys in its first half. A longer
    // file is cut at the buffer, and a key past the cut is a missing one.
    var stat_buf: [8192]u8 = undefined;
    const reclaimable = if (readIn(io, dir, "memory.stat", &stat_buf)) |text|
        (parseStat(text, "inactive_file") orelse 0) +|
            (parseStat(text, "slab_reclaimable") orelse 0)
    else |_|
        0;
    return (current -| reclaimable) >> 20;
}

pub const readCgroupBytes = readBytes;

/// A cgroup file that holds one number of bytes; null for "max", or one that cannot be read.
fn readBytes(io: std.Io, dir: []const u8, name: []const u8) ?u64 {
    var buf: [32]u8 = undefined;
    const text = readIn(io, dir, name, &buf) catch return null;
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) catch null;
}

fn readIn(io: std.Io, dir: []const u8, name: []const u8, buf: []u8) ![]u8 {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name });
    return std.Io.Dir.cwd().readFile(io, path, buf);
}

/// One key of a cgroup's memory.stat ("inactive_file 65536"), in bytes.
pub fn parseStat(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len <= key.len or line[key.len] != ' ') continue;
        if (!std.mem.startsWith(u8, line, key)) continue;
        return std.fmt.parseInt(u64, line[key.len + 1 ..], 10) catch null;
    }
    return null;
}

/// The engine's memory, in MB.
pub const EngineMemory = struct { cap_mb: u64, used_mb: u64 };

/// The engine's own memory cap (#142). On razorbill the engine's container is capped at 4 GB of
/// the Pi's 8: four jobs' coinciding compiles pushed it to its cap and 1 GB into swap in 30 s,
/// while `MemAvailable` still showed 2 GB, and had shown 4.8 GB as each job was let through. The
/// machine's signals cannot see a cgroup's cap, so the gate reads the engine's cgroup too.
///
/// Found without Docker (the runner need not be in the docker group): the engine's unix socket is
/// connected to, and `SO_PEERCRED` names the process listening on it, in the runner's own PID
/// namespace. Its `/proc/<pid>/cgroup` names its cgroup, and the cap that binds is the nearest one
/// at or above it. `/proc/net/unix` cannot do this: the engine's socket is in its container's
/// network namespace, so the host's list does not show it. Where the engine's process is not
/// visible (the runner in a container of its own, as in deploy/compose.yaml), the PID comes back
/// 0, and the gate goes on with the machine's signals alone.
pub const Engine = struct {
    source: Source = .off,
    /// The cgroup whose cap binds, in `dir_buf`: null until found, and again once its files cannot
    /// be read (the engine's container was recreated, under a new cgroup).
    dir: ?[]const u8 = null,
    dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    /// When `find` last failed (awake clock, ms): it is tried again `retry_ms` later. At boot the
    /// runner can start before Docker has started the engine.
    failed_ms: ?i64 = null,
    swap: SwapGrowth = .{},
    /// What `find` last concluded, told once (`Admission.engineNews`).
    outcome: union(enum) { found: u64, missing: anyerror } = .{ .missing = error.NotLookedFor },
    told: bool = true,
    /// Found at least once: the runner can see the engine's process.
    seen: bool = false,
    /// How often it was found after it was looked for and not found, or lost: each is an engine
    /// that started (`loop.Warmer` pre-warms it again). Its first finding at startup is not one.
    returns: u32 = 0,

    pub const retry_ms = 60 * std.time.ms_per_s;

    /// Where the engine's cgroup is found (`RUNNER_ENGINE_CGROUP`, `RUNNER_ENGINE_HOST`).
    pub const Source = union(enum) {
        /// No engine signal, and nothing logged about it.
        off,
        /// A cgroup directory, given.
        cgroup: []const u8,
        /// The engine's address: a `unix://` one is followed to its listener's cgroup.
        host: []const u8,
    };

    fn find(e: *Engine, io: std.Io, paths: Paths, now_ms: i64) void {
        if (e.source == .off) return;
        if (e.failed_ms) |t| if (now_ms - t < retry_ms) return;
        if (locate(io, paths, e.source, &e.dir_buf)) |dir| {
            if (e.outcome == .missing and e.outcome.missing != error.NotLookedFor) e.returns += 1;
            e.seen = true;
            e.dir = dir;
            e.failed_ms = null;
            e.swap = .{};
            e.outcome = .{ .found = (readBytes(io, dir, "memory.max") orelse 0) >> 20 };
            e.told = false;
        } else |err| {
            e.failed_ms = now_ms;
            // Logged once, not at every minute's look.
            if (e.outcome == .missing and e.outcome.missing == err) return;
            e.outcome = .{ .missing = err };
            e.told = false;
        }
    }

    fn lost(e: *Engine) void {
        e.dir = null;
        e.failed_ms = null;
        e.outcome = .{ .missing = error.EngineCgroupGone };
        e.told = false;
    }
};

/// The engine's cgroup directory, written into `buf`: the nearest at or above the one `source`
/// names with a memory cap.
fn locate(io: std.Io, paths: Paths, source: Engine.Source, buf: []u8) ![]const u8 {
    var start_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const start = switch (source) {
        .off => unreachable,
        .cgroup => |dir| dir,
        .host => |host| s: {
            if (!std.mem.startsWith(u8, host, "unix://")) return error.EngineHostNotUnixSocket;
            const pid = try listenerPid(io, host["unix://".len..]);
            var proc_buf: [32]u8 = undefined;
            const proc = try std.fmt.bufPrint(&proc_buf, "/proc/{d}/cgroup", .{pid});
            var text_buf: [4096]u8 = undefined;
            const text = try std.Io.Dir.cwd().readFile(io, proc, &text_buf);
            const rel = parseProcCgroup(text) orelse return error.NoCgroupV2;
            break :s try std.fmt.bufPrint(&start_buf, "{s}{s}", .{ paths.cgroup_root, rel });
        },
    };
    return cappedAncestor(io, paths.cgroup_root, start, buf);
}

/// The process listening on the unix socket at `path`, as this process's PID namespace numbers
/// it. Connecting is enough: the listener's credentials are recorded when it calls listen().
fn listenerPid(io: std.Io, path: []const u8) !i32 {
    if (builtin.os.tag != .linux) return error.Unsupported;
    const linux = std.os.linux;
    const addr = try std.Io.net.UnixAddress.init(path);
    const stream = try addr.connect(io);
    defer stream.close(io);
    var cred: extern struct { pid: i32, uid: u32, gid: u32 } = undefined;
    var len: linux.socklen_t = @sizeOf(@TypeOf(cred));
    const rc = linux.getsockopt(
        stream.socket.handle,
        linux.SOL.SOCKET,
        linux.SO.PEERCRED,
        @ptrCast(&cred),
        &len,
    );
    if (linux.errno(rc) != .SUCCESS) return error.NoPeerCredentials;
    // 0: the listener is in a PID namespace this process cannot see into.
    if (cred.pid <= 0) return error.EngineProcessNotVisible;
    return cred.pid;
}

/// The cgroup v2 path in /proc/<pid>/cgroup ("0::/system.slice/docker-<id>.scope").
pub fn parseProcCgroup(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "0::/")) return line["0::".len..];
    }
    return null;
}

/// `start`, or the nearest cgroup above it, whose memory.max is a number, copied into `buf`. The
/// engine's own process can sit in a child of its container's cgroup, where the cap is not
/// (Docker-in-Docker style entrypoints move it into one to nest cgroups).
fn cappedAncestor(io: std.Io, root: []const u8, start: []const u8, buf: []u8) ![]const u8 {
    var dir = std.mem.trimEnd(u8, start, "/");
    var first = true;
    while (dir.len > root.len and std.mem.startsWith(u8, dir, root)) : (first = false) {
        var max_buf: [32]u8 = undefined;
        const text = readIn(io, dir, "memory.max", &max_buf) catch |err| switch (err) {
            // A cgroup given that is not there is worth saying so; past it, the root's lack.
            error.FileNotFound => if (first) return error.CgroupNotFound else break,
            else => return err,
        };
        if (std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10)) |_| {
            if (dir.len > buf.len) return error.NameTooLong;
            @memcpy(buf[0..dir.len], dir);
            return buf[0..dir.len];
        } else |_| {}
        dir = std.fs.path.dirname(dir) orelse break;
    }
    return error.NoMemoryCap;
}

/// `MemAvailable`, and swap in use, in MB.
pub fn parseMeminfo(text: []const u8) struct {
    available_mb: ?u64,
    swap_used_mb: ?u64,
    total_mb: ?u64,
    swap_free_mb: ?u64 = null,
} {
    var available: ?u64 = null;
    var total: ?u64 = null;
    var swap_total: ?u64 = null;
    var swap_free: ?u64 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        // "MemAvailable:    5632000 kB"
        var fields = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
        const kb = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        if (std.mem.eql(u8, key, "MemAvailable")) available = kb / 1024 //
        else if (std.mem.eql(u8, key, "MemTotal")) total = kb / 1024 //
        else if (std.mem.eql(u8, key, "SwapTotal")) swap_total = kb / 1024 //
        else if (std.mem.eql(u8, key, "SwapFree")) swap_free = kb / 1024;
    }
    const swap_used = if (swap_total != null and swap_free != null)
        swap_total.? -| swap_free.?
    else
        null;
    return .{
        .available_mb = available,
        .swap_used_mb = swap_used,
        .total_mb = total,
        .swap_free_mb = swap_free,
    };
}

/// `some avg10` from /proc/pressure/memory, in hundredths of a percent ("12.34" is 1234).
pub fn parsePressure(text: []const u8) ?u32 {
    return parsePressureKind(text, "some ");
}

/// `avg10` of the line starting with `kind` ("some " or "full ") in a PSI file, as `parsePressure`.
fn parsePressureKind(text: []const u8, kind: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, kind)) continue;
        var fields = std.mem.tokenizeScalar(u8, line[kind.len..], ' ');
        while (fields.next()) |field| {
            if (!std.mem.startsWith(u8, field, "avg10=")) continue;
            return hundredths(field["avg10=".len..]);
        }
    }
    return null;
}

/// "12.34" as 1234; the kernel prints two decimals.
fn hundredths(s: []const u8) ?u32 {
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
    const whole = std.fmt.parseInt(u32, s[0..dot], 10) catch return null;
    var frac: u32 = 0;
    if (dot < s.len) {
        const digits = s[dot + 1 ..];
        if (digits.len == 0 or digits.len > 2) return null;
        frac = std.fmt.parseInt(u32, digits, 10) catch return null;
        if (digits.len == 1) frac *= 10;
    }
    return whole * 100 + frac;
}

// ---- A memory budget shared by the pools of one machine ----

/// What the other pools of the machine have reserved and not yet used (`Budget.peers`).
pub const Peers = struct { jobs: u32 = 0, mb: u64 = 0 };

/// The record the pools of one machine keep of what each has reserved for jobs that do not show
/// in `MemAvailable` yet. Each pool's gate counts only its own reservations (`Admission.reserved`),
/// so two pools could each admit a job into the same free memory, and on razorbill (three pools,
/// 8 GB) a pool's job taking its first minutes of memory held the others back as swap growth
/// while none knew what the others had been promised. A pool writes one line for each job it has
/// admitted and that is within its ramp (`ramp_ms`), and a gate takes the other pools' lines from
/// what it considers available, as it does its own pool's reservations: the same rule, so a job
/// is reserved until it ends or its ramp is over, when its memory is in `MemAvailable`, and never
/// both.
///
/// The record is a text file in a directory only root writes (`default_path`; a runner that is not
/// root does not share one, see `Admission.budget`), updated under an exclusive `flock` and read
/// under a shared one. A line holds the pool's name, its process (pid and start time, so that a
/// pid that was reused is not taken for the process that wrote it), the runner's slot, the MB and
/// when the reservation expires (wall clock, ms: the pools do not share a monotonic clock). A line
/// whose process is gone or that has expired is ignored, and pruned at the next write: a runner
/// that crashed leaves its lines to expire, at most `ramp_ms` after they were written. A file
/// that is missing, damaged or locked for a second counts as no reservations: the gate is then as
/// it was before the pools shared one, which is the safe side for a runner and the worse side
/// for the machine, said once in the log.
pub const Budget = struct {
    path: []const u8,
    /// The pool's name (`RUNNER_NAME_PREFIX`, as a file name: no spaces).
    pool: []const u8,
    /// This process, as the lines name it.
    pid: i32,
    start: u64,
    /// Where `/proc/<pid>/stat` is read; tests point it at a fixture.
    proc: []const u8 = "/proc",
    /// Lines written and not yet taken back: a pool that never reserved leaves the file alone.
    wrote: bool = false,
    warned: bool = false,

    pub const default_path = "/run/zig-runner/memory-budget";
    const header = "zig-runner memory budget v1";
    const max_bytes = 32 * 1024;
    pub const max_own = 256;
    /// A line that expires later than this is not one a gate wrote.
    const max_expiry_ms = 2 * ramp_ms;

    /// One of this pool's reservations: a job started and still ramping up.
    pub const Mine = struct { slot: u32, mb: u64, expiry_ms: i64 };

    /// A budget for this process in the pool `pool`; null when its start time cannot be read, and
    /// the pools then do not share one.
    pub fn open(io: std.Io, path: []const u8, pool: []const u8) ?Budget {
        const pid = std.os.linux.getpid();
        const start = processStart(io, "/proc", pid) orelse return null;
        return .{ .path = path, .pool = pool, .pid = pid, .start = start };
    }

    /// The start time of `pid` in clock ticks since boot (field 22 of `<proc>/<pid>/stat`), or
    /// null when there is no such process. Whoever reuses the pid starts later.
    fn processStart(io: std.Io, proc: []const u8, pid: i32) ?u64 {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{d}/stat", .{ proc, pid }) catch return null;
        var buf: [1024]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(io, path, &buf) catch return null;
        // The command name, which may hold spaces and brackets, is the one thing that ends at the
        // last `)`; the fields after it are 3 (state) onwards.
        const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
        var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
        for (0..19) |_| _ = fields.next() orelse return null;
        const ticks = std.mem.trimEnd(u8, fields.next() orelse return null, "\n");
        return std.fmt.parseInt(u64, ticks, 10) catch null;
    }

    const Line = struct {
        pool: []const u8,
        pid: i32,
        start: u64,
        slot: u32,
        mb: u64,
        expiry_ms: i64,
    };

    fn parseLine(line: []const u8) ?Line {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        return .{
            .pool = f.next() orelse return null,
            .pid = std.fmt.parseInt(i32, f.next() orelse return null, 10) catch return null,
            .start = std.fmt.parseInt(u64, f.next() orelse return null, 10) catch return null,
            .slot = std.fmt.parseInt(u32, f.next() orelse return null, 10) catch return null,
            .mb = std.fmt.parseInt(u64, f.next() orelse return null, 10) catch return null,
            .expiry_ms = std.fmt.parseInt(i64, f.next() orelse return null, 10) catch return null,
        };
    }

    fn isMine(b: *const Budget, l: Line) bool {
        return l.pid == b.pid and l.start == b.start and std.mem.eql(u8, l.pool, b.pool);
    }

    /// Whether a line still reserves: not expired, and written by a process that is still the one
    /// running under that pid.
    fn live(b: *const Budget, io: std.Io, l: Line, now_ms: i64) bool {
        if (l.expiry_ms <= now_ms or l.expiry_ms > now_ms + max_expiry_ms) return false;
        if (b.isMine(l)) return true;
        return (processStart(io, b.proc, l.pid) orelse return false) == l.start;
    }

    /// The file locked as `how` says, waiting up to a second for another gate's update, which is
    /// a few lines long.
    fn lock(b: *const Budget, io: std.Io, how: std.Io.File.Lock, create: bool) !std.Io.File {
        const cwd = std.Io.Dir.cwd();
        if (create) try cwd.createDirPath(io, std.fs.path.dirname(b.path) orelse "/");
        const f = if (create)
            try cwd.createFile(io, b.path, .{
                .read = true,
                .truncate = false,
                .permissions = .fromMode(0o600),
            })
        else
            try cwd.openFile(io, b.path, .{ .mode = .read_write });
        errdefer f.close(io);
        for (0..50) |_| {
            if (try f.tryLock(io, how)) return f;
            try io.sleep(.fromMilliseconds(20), .awake);
        }
        return error.Locked;
    }

    /// What the other pools have reserved, live at `now_ms` (wall clock). None when the file is
    /// missing, damaged or cannot be locked.
    pub fn peers(b: *Budget, io: std.Io, now_ms: i64) Peers {
        const f = b.lock(io, .shared, false) catch |e| {
            if (e != error.FileNotFound) b.warn(e);
            return .{};
        };
        defer f.close(io);
        var buf: [max_bytes]u8 = undefined;
        const n = f.readPositionalAll(io, &buf, 0) catch |e| {
            b.warn(e);
            return .{};
        };
        if (n == buf.len) return .{};
        var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
        const first = lines.next() orelse return .{};
        if (!std.mem.eql(u8, first, header)) return .{};
        var p: Peers = .{};
        while (lines.next()) |text| {
            const l = parseLine(text) orelse continue;
            if (b.isMine(l) or !b.live(io, l, now_ms)) continue;
            p.jobs += 1;
            p.mb +|= l.mb;
        }
        return p;
    }

    /// Makes `own` this process's lines, in place of the ones it wrote before, and drops every
    /// line that is no longer live. With nothing to write and nothing written before, the file
    /// is not touched.
    pub fn publish(b: *Budget, io: std.Io, now_ms: i64, own: []const Mine) void {
        if (own.len == 0 and !b.wrote) return;
        b.write(io, now_ms, own) catch |e| {
            b.warn(e);
            return;
        };
        b.wrote = own.len > 0;
    }

    fn write(b: *Budget, io: std.Io, now_ms: i64, own: []const Mine) !void {
        const f = try b.lock(io, .exclusive, true);
        defer f.close(io);
        var old: [max_bytes]u8 = undefined;
        const n = try f.readPositionalAll(io, &old, 0);
        var out: [max_bytes]u8 = undefined;
        var w: std.Io.Writer = .fixed(&out);
        try w.print("{s}\n", .{header});
        // What other processes wrote stays while it is live; a file that is not ours to read (no
        // header, too large) is replaced.
        if (n < old.len) {
            var lines = std.mem.splitScalar(u8, old[0..n], '\n');
            if (std.mem.eql(u8, lines.next() orelse "", header)) while (lines.next()) |text| {
                const l = parseLine(text) orelse continue;
                if (b.isMine(l) or !b.live(io, l, now_ms)) continue;
                try w.print("{s}\n", .{text});
            };
        }
        for (own) |m| try w.print("{s} {d} {d} {d} {d} {d}\n", .{
            b.pool, b.pid, b.start, m.slot, m.mb, m.expiry_ms,
        });
        try f.setLength(io, 0);
        try f.writePositionalAll(io, w.buffered(), 0);
    }

    fn warn(b: *Budget, e: anyerror) void {
        if (b.warned) return;
        b.warned = true;
        logfmt.warn(
            "memory_gate_shared_budget_unused",
            "path={f} err={t}",
            .{ logfmt.q(b.path), e },
        );
    }
};

// ---- The health line (`Admission.heartbeat`) ----

/// Most jobs named in one health line; the rest are counted ("+3 more").
const max_health_jobs = 16;

/// A health line goes on a second line, `health: jobs ...`, once the first is this long.
const health_wrap = 160;

/// Whether the health line is due: the setting is on, a job runs or waits, and `interval_ms` have
/// passed since the last (or none was said yet).
pub fn healthDue(interval_ms: u32, last_ms: ?i64, now_ms: i64, active: bool) bool {
    if (interval_ms == 0 or !active) return false;
    const last = last_ms orelse return true;
    return now_ms - last >= interval_ms;
}

/// Whether the idle `health: proc` line is due: the setting is on and `interval_ms` have passed
/// since the last health line of any kind (or none was said yet).
pub fn idleHealthDue(interval_ms: u32, last_ms: ?i64, now_ms: i64) bool {
    if (interval_ms == 0) return false;
    const last = last_ms orelse return true;
    return now_ms - last >= interval_ms;
}

/// What the machine and the gate look like, for one health line. A field that could not be read
/// (another OS, a kernel without PSI) is null and prints as "?". PSI in hundredths of a percent.
pub const HealthSnapshot = struct {
    available_mb: ?u64 = null,
    swap_free_mb: ?u64 = null,
    mem_some: ?u32 = null,
    mem_full: ?u32 = null,
    io_some: ?u32 = null,
    /// The 1, 5 and 15 minute load averages, in hundredths.
    load: ?[3]u32 = null,
    reserved_mb: u64 = 0,
    running: u32 = 0,
    waiting: u32 = 0,
    /// The runner process's own (`proc_stats`); null in tests.
    proc: ?proc_stats.Stats = null,
};

/// A job running, for the health line.
pub const HealthJob = struct {
    name_buf: [Admission.Slot.name_max]u8 = @splat(0),
    name_len: u8 = 0,
    elapsed_ms: i64,
    /// Its working set; null if not readable.
    mb: ?u64 = null,
    /// `mb` is the engine's, shared by every job on it, not the job's own.
    on_engine: bool = false,

    fn setName(j: *HealthJob, name: []const u8) void {
        j.name_len = std.math.lossyCast(u8, copyPrintable(&j.name_buf, name));
    }
};

/// Copies up to `dest.len` bytes of `name`, each one that is not printable ASCII or is a space as
/// "_": a job's display name is the workflow author's, and the line is one for grep and one per
/// job. Returns the length.
fn copyPrintable(dest: []u8, name: []const u8) usize {
    const n = @min(dest.len, name.len);
    for (dest[0..n], name[0..n]) |*d, c| d.* = if (c > ' ' and c < 0x7f) c else '_';
    return n;
}

/// The machine's files for a health line: memory, swap, pressure and load. The gate's parsers on
/// the gate's paths, read into buffers on the stack.
pub fn readHealth(io: std.Io, paths: Paths) HealthSnapshot {
    var h: HealthSnapshot = .{};
    var mem_buf: [4096]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(io, paths.meminfo, &mem_buf)) |text| {
        const m = parseMeminfo(text);
        h.available_mb = m.available_mb;
        h.swap_free_mb = m.swap_free_mb;
    } else |_| {}
    var psi_buf: [256]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(io, paths.pressure, &psi_buf)) |text| {
        h.mem_some = parsePressureKind(text, "some ");
        h.mem_full = parsePressureKind(text, "full ");
    } else |_| {}
    if (std.Io.Dir.cwd().readFile(io, paths.pressure_io, &psi_buf)) |text| {
        h.io_some = parsePressureKind(text, "some ");
    } else |_| {}
    var load_buf: [128]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(io, paths.loadavg, &load_buf)) |text| h.load = parseLoadavg(text) else |_| {}
    return h;
}

/// The three load averages of /proc/loadavg ("0.52 0.40 0.35 1/234 5678"), in hundredths.
fn parseLoadavg(text: []const u8) ?[3]u32 {
    var fields = std.mem.tokenizeScalar(u8, text, ' ');
    var load: [3]u32 = undefined;
    for (&load) |*l| l.* = hundredths(fields.next() orelse return null) orelse return null;
    return load;
}

/// Hundredths as "12.34"; "?" for none.
const Hundredths = struct {
    v: ?u32,

    pub fn format(h: Hundredths, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v = h.v orelse return w.writeAll("?");
        try w.print("{d}.{d:0>2}", .{ v / 100, v % 100 });
    }
};

/// MB as "1234M"; "?" for none.
const Mb = struct {
    v: ?u64,

    pub fn format(m: Mb, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v = m.v orelse return w.writeAll("?");
        try w.print("{d}M", .{v});
    }
};

/// A duration in ms as "45s", "3m12s" or "2h05m".
const Elapsed = struct {
    ms: i64,

    pub fn format(e: Elapsed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s: u64 = std.math.lossyCast(u64, @max(e.ms, 0) / std.time.ms_per_s);
        if (s < 60) return w.print("{d}s", .{s});
        if (s < 3600) return w.print("{d}m{d:0>2}s", .{ s / 60, s % 60 });
        try w.print("{d}h{d:0>2}m", .{ s / 3600, s % 3600 / 60 });
    }
};

/// One health line, `health:` first so that it greps, and a second one when the jobs are many:
/// `health: mem_avail=2310M swap_free=1024M psi_mem=0.12/0.00 psi_io=1.50 load=0.52/0.40/0.35
/// reserved=3072M running=2 waiting=1 jobs=[build@3m12s=812M zig@45s=~1843M]`. A job's memory is
/// its cgroup's working set; with a `~` it is the engine's, shared by every job on it. `more` jobs
/// were not listed. Writes no newline at the end.
pub fn writeHealth(
    w: *std.Io.Writer,
    h: HealthSnapshot,
    jobs: []const HealthJob,
    more: u32,
) std.Io.Writer.Error!void {
    try writeHealthMachine(w, h, jobs, more);
    // The runner process's own, on a line of its own, so the job list keeps its place:
    // `health: proc rss=63M anon=60M thr=24 fds=71 mounts=29 zombies=0 heap=41984K/41200 rust=310K`.
    if (h.proc) |p| try w.print("\nhealth: proc {f}", .{p});
}

fn writeHealthMachine(
    w: *std.Io.Writer,
    h: HealthSnapshot,
    jobs: []const HealthJob,
    more: u32,
) std.Io.Writer.Error!void {
    try w.print("health: mem_avail={f} swap_free={f} psi_mem={f}/{f} psi_io={f} ", .{
        Mb{ .v = h.available_mb },
        Mb{ .v = h.swap_free_mb },
        Hundredths{ .v = h.mem_some },
        Hundredths{ .v = h.mem_full },
        Hundredths{ .v = h.io_some },
    });
    if (h.load) |l| try w.print("load={f}/{f}/{f}", .{
        Hundredths{ .v = l[0] },
        Hundredths{ .v = l[1] },
        Hundredths{ .v = l[2] },
    }) else try w.writeAll("load=?");
    try w.print(" reserved={f} running={d} waiting={d}", .{
        Mb{ .v = h.reserved_mb },
        h.running,
        h.waiting,
    });
    if (jobs.len == 0 and more == 0) return;
    try w.writeAll(" jobs=[");
    var line_start: usize = 0;
    for (jobs, 0..) |j, i| {
        if (i > 0) {
            if (w.end - line_start > health_wrap) {
                try w.writeAll("\nhealth: jobs ");
                line_start = w.end;
            } else try w.writeByte(' ');
        }
        try w.print("{s}@{f}={s}{f}", .{
            j.name_buf[0..j.name_len],
            Elapsed{ .ms = j.elapsed_ms },
            if (j.on_engine) "~" else "",
            Mb{ .v = j.mb },
        });
    }
    if (more > 0) try w.print(" +{d}more", .{more});
    try w.writeAll("]");
}

test "the health line: fixed inputs, exact text" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var build: HealthJob = .{ .elapsed_ms = 192_000, .mb = 812 };
    build.setName("build");
    var zig: HealthJob = .{ .elapsed_ms = 45_000, .mb = 1843, .on_engine = true };
    zig.setName("zig test");
    try writeHealth(&w, .{
        .available_mb = 2310,
        .swap_free_mb = 1024,
        .mem_some = 12,
        .mem_full = 0,
        .io_some = 150,
        .load = .{ 52, 40, 1035 },
        .reserved_mb = 3072,
        .running = 2,
        .waiting = 1,
    }, &.{ build, zig }, 0);
    try std.testing.expectEqualStrings(
        "health: mem_avail=2310M swap_free=1024M psi_mem=0.12/0.00 psi_io=1.50 " ++
            "load=0.52/0.40/10.35 reserved=3072M running=2 waiting=1 " ++
            "jobs=[build@3m12s=812M zig_test@45s=~1843M]",
        w.buffered(),
    );
}

test "the health line: the runner process's own stats follow on a line of their own" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHealth(&w, .{ .proc = .{
        .rss_kb = 64 * 1024,
        .anon_kb = 61 * 1024,
        .threads = 24,
        .fds = 71,
        .mounts = 29,
        .zombies = 0,
        .heap_bytes = 41 * 1024 * 1024,
        .heap_blocks = 41200,
    } }, &.{}, 0);
    try std.testing.expectEqualStrings(
        "health: mem_avail=? swap_free=? psi_mem=?/? psi_io=? load=? reserved=0M running=0 waiting=0\n" ++
            "health: proc rss=64M anon=61M thr=24 fds=71 mounts=29 zombies=0 heap=41984K/41200 rust=0K",
        w.buffered(),
    );
}

test "the health line: nothing readable, no jobs, long lists wrap" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHealth(&w, .{}, &.{}, 0);
    try std.testing.expectEqualStrings(
        "health: mem_avail=? swap_free=? psi_mem=?/? psi_io=? load=? reserved=0M running=0 waiting=0",
        w.buffered(),
    );
    w = .fixed(&buf);
    var jobs: [9]HealthJob = undefined;
    for (&jobs) |*j| {
        j.* = .{ .elapsed_ms = 7_500_000 };
        j.setName("a-job-name-of-20ch!");
    }
    try writeHealth(&w, .{ .running = 9 }, &jobs, 3);
    const text = w.buffered();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "\nhealth: jobs a-job-name-of-20ch!@2h05m=?") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, " +3more]"));
    // A line that does not fit the buffer is cut, not an error that loses it.
    var small: [40]u8 = undefined;
    var sw: std.Io.Writer = .fixed(&small);
    try std.testing.expectError(error.WriteFailed, writeHealth(&sw, .{}, &.{}, 0));
}

test "job names for the health line are one printable word" {
    var buf: [Admission.Slot.name_max]u8 = undefined;
    const n = copyPrintable(&buf, "test (zig)\nforged line, and more");
    try std.testing.expectEqualStrings("test_(zig)_forged_li", buf[0..n]);
}

test "the health line is due once per interval, and only while a job runs or waits" {
    const t = 1_000_000;
    // Off.
    try std.testing.expect(!healthDue(0, null, t, true));
    // Idle: quiet, however long it has been.
    try std.testing.expect(!healthDue(60_000, null, t, false));
    try std.testing.expect(!healthDue(60_000, t - 600_000, t, false));
    // The first line comes at once; then one per interval.
    try std.testing.expect(healthDue(60_000, null, t, true));
    try std.testing.expect(!healthDue(60_000, t - 59_999, t, true));
    try std.testing.expect(healthDue(60_000, t - 60_000, t, true));
}

test "the pool's heartbeat: quiet while idle, then one line per interval from the gate's readers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "meminfo",
        .data = "MemAvailable: 2365440 kB\nSwapTotal: 2097152 kB\nSwapFree: 1048576 kB\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "psi",
        .data = "some avg10=0.12 avg60=0.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "psi_io", .data = "some avg10=1.50 avg60=0 avg300=0 total=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "load", .data = "0.52 0.40 0.35 1/234 5678\n" });
    var dir_buf: [4][256]u8 = undefined;
    const sub = tmp.sub_path;
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(io, .{}, &slots);
    pool.paths = .{
        .meminfo = try std.fmt.bufPrint(&dir_buf[0], ".zig-cache/tmp/{s}/meminfo", .{sub}),
        .pressure = try std.fmt.bufPrint(&dir_buf[1], ".zig-cache/tmp/{s}/psi", .{sub}),
        .pressure_io = try std.fmt.bufPrint(&dir_buf[2], ".zig-cache/tmp/{s}/psi_io", .{sub}),
        .loadavg = try std.fmt.bufPrint(&dir_buf[3], ".zig-cache/tmp/{s}/load", .{sub}),
    };
    pool.health_interval_ms = 60_000;
    var buf: [1024]u8 = undefined;
    // Idle.
    try std.testing.expect(pool.heartbeat(&buf) == null);
    var gate: Gate = .{ .pool = &pool, .slot = 0 };
    try std.testing.expect(gate.check() == null);
    gate.leave(true);
    gate.named("build");
    const line = pool.heartbeat(&buf).?;
    try std.testing.expect(std.mem.startsWith(u8, line, "health: mem_avail=2310M swap_free=1024M " ++
        "psi_mem=0.12/0.00 psi_io=1.50 load=0.52/0.40/0.35 reserved="));
    try std.testing.expect(std.mem.indexOf(u8, line, " running=1 waiting=0 jobs=[build@") != null);
    // Not again until the interval has passed.
    try std.testing.expect(pool.heartbeat(&buf) == null);
    // The gate's own setting off: never.
    pool.health_last_ms = null;
    pool.health_interval_ms = 0;
    try std.testing.expect(pool.heartbeat(&buf) == null);
}

test "the idle health line is due on its own interval, since the last line of any kind" {
    const t: i64 = 10_000_000;
    const quarter_hour = 900_000;
    // Off.
    try std.testing.expect(!idleHealthDue(0, null, t));
    try std.testing.expect(!idleHealthDue(0, t - 10 * quarter_hour, t));
    // None said yet: now.
    try std.testing.expect(idleHealthDue(quarter_hour, null, t));
    try std.testing.expect(!idleHealthDue(quarter_hour, t - quarter_hour + 1, t));
    try std.testing.expect(idleHealthDue(quarter_hour, t - quarter_hour, t));
}

test "the pool's idle heartbeat: one health: proc line per idle interval, none with the setting off" {
    const io = std.testing.io;
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(io, .{}, &slots);
    pool.health_interval_ms = 60_000;
    pool.health_idle_interval_ms = 900_000;
    var buf: [512]u8 = undefined;
    // Idle: the first line is the baseline, and it is the process's line only.
    const first = pool.heartbeat(&buf).?;
    try std.testing.expect(std.mem.startsWith(u8, first, "health: proc rss="));
    try std.testing.expect(std.mem.indexOfScalar(u8, first, '\n') == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "mem_avail") == null);
    // Not again until the idle interval has passed...
    try std.testing.expect(pool.heartbeat(&buf) == null);
    const now = std.Io.Clock.awake.now(io).toMilliseconds();
    pool.health_last_ms = now - 899_000;
    try std.testing.expect(pool.heartbeat(&buf) == null);
    // ...and then again.
    pool.health_last_ms = now - 900_000;
    try std.testing.expect(std.mem.startsWith(u8, pool.heartbeat(&buf).?, "health: proc "));
    // Off: its own setting, or every health line's.
    pool.health_last_ms = null;
    pool.health_idle_interval_ms = 0;
    try std.testing.expect(pool.heartbeat(&buf) == null);
    pool.health_idle_interval_ms = 900_000;
    pool.health_interval_ms = 0;
    try std.testing.expect(pool.heartbeat(&buf) == null);
}

test "MemAvailable and swap in use from /proc/meminfo" {
    // Trimmed from razorbill at idle.
    const text = "MemTotal:        8245632 kB\n" ++
        "MemFree:          921344 kB\n" ++
        "MemAvailable:    5632000 kB\n" ++
        "Buffers:           12288 kB\n" ++
        "SwapCached:         4096 kB\n" ++
        "SwapTotal:       2097148 kB\n" ++
        "SwapFree:        1048572 kB\n" ++
        "Hugepagesize:       2048 kB\n";
    const m = parseMeminfo(text);
    try std.testing.expectEqual(@as(?u64, 5500), m.available_mb);
    try std.testing.expectEqual(@as(?u64, 1024), m.swap_used_mb);

    // A kernel without swap, and text that is not meminfo.
    const no_swap = parseMeminfo("MemAvailable: 1024 kB\n");
    try std.testing.expectEqual(@as(?u64, 1), no_swap.available_mb);
    try std.testing.expectEqual(@as(?u64, null), no_swap.swap_used_mb);
    const junk = parseMeminfo("MemAvailable: lots\nnonsense\n");
    try std.testing.expectEqual(@as(?u64, null), junk.available_mb);
}

test "PSI some avg10 from /proc/pressure/memory" {
    const text = "some avg10=12.34 avg60=3.10 avg300=0.80 total=123456789\n" ++
        "full avg10=9.00 avg60=2.00 avg300=0.50 total=98765432\n";
    try std.testing.expectEqual(@as(?u32, 1234), parsePressure(text));
    try std.testing.expectEqual(@as(?u32, 0), parsePressure(
        "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n",
    ));
    try std.testing.expectEqual(@as(?u32, 10000), parsePressure("some avg10=100.00 total=1\n"));
    try std.testing.expectEqual(@as(?u32, 50), parsePressure("some avg10=0.5\n"));
    // Only `full` (not a format the kernel writes), or nothing readable: no signal.
    try std.testing.expectEqual(@as(?u32, null), parsePressure("full avg10=9.00\n"));
    try std.testing.expectEqual(@as(?u32, null), parsePressure("some avg10=x\n"));
    try std.testing.expectEqual(@as(?u32, null), parsePressure(""));
}

test "missing files give no signal" {
    const s = read(
        std.testing.io,
        .{ .meminfo = "/nonexistent/m", .pressure = "/nonexistent/p" },
        "/nonexistent/engine",
    );
    try std.testing.expectEqual(Sample{}, s);
    try std.testing.expect(decide(.{}, .{}, flat(4), false) == null);
}

test "the defaults on razorbill: three jobs at once from idle, not four" {
    // Idle: about 5.5 GB available with the engine at 600 MB, no pressure.
    const idle: Signals = .{ .available_mb = 5500, .pressure = 0, .swap_growth_mb = 0 };
    try std.testing.expect(decide(.{}, idle, flat(3), false) == null);
    try std.testing.expect(decide(.{}, idle, flat(4), false).? == .memory);
    // Three heavy jobs in: about 1.1 GB each, the engine near its 4 GB cap.
    const busy: Signals = .{ .available_mb = 2200, .pressure = 0, .swap_growth_mb = 0 };
    try std.testing.expect(decide(.{}, busy, flat(1), false).? == .memory);
    // Three light jobs (200 MB each) past their ramp: a fourth is let through.
    const light: Signals = .{ .available_mb = 4900, .pressure = 0, .swap_growth_mb = 0 };
    try std.testing.expect(decide(.{}, light, flat(1), false) == null);
    // The incident: engine swapping at its cgroup cap while the host still has memory.
    const thrash: Signals = .{ .available_mb = 2100, .pressure = 4500, .swap_growth_mb = 400 };
    const none: Reservation = .{ .jobs = 1 };
    try std.testing.expect(decide(.{ .per_job_mb = 0 }, thrash, none, false).? == .pressure);
    const thrash_no_psi: Signals = .{ .available_mb = 2100, .swap_growth_mb = 400 };
    try std.testing.expect(decide(.{ .per_job_mb = 0 }, thrash_no_psi, none, false).? == .swap);
}

/// `jobs` jobs at the default `per_job_mb`, as every job reserved before #144.
/// The tests that measure the learned sizes themselves run without the margin; its own tests turn
/// it on.
const no_margin: Limits = .{ .margin_percent = 0 };

/// Records runs of `mb` for `key` until its estimate is `mb`, the number of runs that took; the
/// estimate may only fall by `1/Learned.decay_den` a run.
fn settle(l: *Learned, key: u64, mb: u32) usize {
    var runs: usize = 0;
    while (l.estimate(key).? != mb) : (runs += 1) {
        const before = l.estimate(key).?;
        const after = l.record(key, mb, true);
        std.debug.assert(after >= before - before / Learned.decay_den and after <= before);
        std.debug.assert(runs < 200);
    }
    return runs;
}

fn flat(jobs: u32) Reservation {
    return .{ .jobs = jobs, .mb = @as(u64, jobs) * (Limits{}).per_job_mb };
}

test "a held runner resumes only past the margins, so it does not flap at a threshold" {
    const limits: Limits = .{ .min_available_mb = 1000, .per_job_mb = 500 };
    const at500: Reservation = .{ .jobs = 1, .mb = 500 };
    // Needs 1500 MB to start, 1756 to resume.
    try std.testing.expect(decide(limits, .{ .available_mb = 1600 }, at500, false) == null);
    try std.testing.expect(decide(limits, .{ .available_mb = 1499 }, at500, false) != null);
    try std.testing.expect(decide(limits, .{ .available_mb = 1600 }, at500, true) != null);
    try std.testing.expect(decide(limits, .{ .available_mb = 1756 }, at500, true) == null);
    // Pressure: holds at 10%, resumes under 5%.
    try std.testing.expect(decide(limits, .{ .pressure = 999 }, at500, false) == null);
    try std.testing.expect(decide(limits, .{ .pressure = 1000 }, at500, false).? == .pressure);
    try std.testing.expect(decide(limits, .{ .pressure = 700 }, at500, true) != null);
    try std.testing.expect(decide(limits, .{ .pressure = 499 }, at500, true) == null);
    // Swap growth: holds at 64 MB/min, resumes under 32.
    try std.testing.expect(decide(limits, .{ .swap_growth_mb = 64 }, at500, false).? == .swap);
    try std.testing.expect(decide(limits, .{ .swap_growth_mb = 40 }, at500, true) != null);
    try std.testing.expect(decide(limits, .{ .swap_growth_mb = 31 }, at500, true) == null);
    // Every check off.
    const off: Limits = .{
        .min_available_mb = 0,
        .per_job_mb = 0,
        .max_pressure = 0,
        .max_swap_growth_mb = 0,
    };
    const worst: Signals = .{ .available_mb = 0, .pressure = 10000, .swap_growth_mb = 9999 };
    try std.testing.expect(decide(off, worst, .{ .jobs = 4 }, true) == null);
}

test "swap growth is a rate over at least ten seconds" {
    var g: SwapGrowth = .{};
    try std.testing.expectEqual(@as(?u64, null), g.update(100, 0));
    // Too soon to measure: still nothing.
    try std.testing.expectEqual(@as(?u64, null), g.update(500, 5_000));
    // 200 MB in 20 s: 600 MB a minute.
    try std.testing.expectEqual(@as(?u64, 600), g.update(300, 20_000));
    // Kept until the next measurement; shrinking swap is no growth.
    try std.testing.expectEqual(@as(?u64, 600), g.update(900, 25_000));
    try std.testing.expectEqual(@as(?u64, 0), g.update(250, 30_000));
}

test "the pool reserves memory for runners polling and jobs just started" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 5632000 kB\n" });
    var path_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});

    var slots: [4]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gates: [4]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    // 5500 MB: three runners may poll (1536 + 3 * 1024 = 4608), a fourth may not (5632).
    for (gates[0..3]) |*g| try std.testing.expect(g.check() == null);
    try std.testing.expectEqual(@as(u32, 3), pool.polling);
    try std.testing.expect(gates[3].check().? == .memory);
    // Looking again while counted does not count a runner twice.
    try std.testing.expect(gates[0].check() == null);
    try std.testing.expectEqual(@as(u32, 3), pool.polling);
    // A job taken stays reserved while it ramps up: the fourth is still held.
    gates[0].leave(true);
    try std.testing.expectEqual(@as(u32, 2), pool.polling);
    try std.testing.expect(gates[3].check() != null);
    // A cycle that ends without a job frees its place.
    gates[1].leave(false);
    gates[2].leave(false);
    try std.testing.expectEqual(@as(u32, 0), pool.polling);
    try std.testing.expect(gates[3].check() == null);
}

test "what may lower a reservation moves the count a held runner waits on" {
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, no_margin, &slots);
    var g: Gate = .{ .pool = &pool };
    var seen = pool.changes();
    g.leave(true);
    try std.testing.expect(pool.changes() != seen);
    seen = pool.changes();
    g.assigned(jobKey("o/r", "o/r/.github/workflows/w.yml", "j"));
    try std.testing.expect(pool.changes() != seen);
    seen = pool.changes();
    _ = g.native(null);
    try std.testing.expect(pool.changes() != seen);
    seen = pool.changes();
    g.backToEngine();
    try std.testing.expect(pool.changes() != seen);
    seen = pool.changes();
    _ = g.ended();
    try std.testing.expect(pool.changes() != seen);
    // A look moves nothing: held runners do not wake each other.
    seen = pool.changes();
    _ = g.check();
    try std.testing.expectEqual(seen, pool.changes());
}

test "a job that is over reserves nothing, however soon it ended" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 5632000 kB\n" });
    var path_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});

    var slots: [4]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gates: [4]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    // Three runners take a job each; while those ramp up, a fourth is held.
    for (gates[0..3]) |*g| {
        try std.testing.expect(g.check() == null);
        g.leave(true);
    }
    try std.testing.expect(gates[3].check() != null);
    // The jobs end at once (short jobs): their reservations go with them, well within ramp_ms.
    for (gates[0..3]) |*g| _ = g.ended();
    try std.testing.expect(gates[3].check() == null);
    // A runner's next job takes its own entry again, not another runner's.
    gates[3].leave(true);
    _ = gates[3].ended();
    try std.testing.expectEqual(std.math.minInt(i64), slots[3].started_ms);
}

/// What a test's memory.stat says, in bytes. `slab_reclaimable` null leaves its line out, as a
/// kernel without the key would.
const Stat = struct { inactive_file: u64 = 0, slab_reclaimable: ?u64 = 0 };

/// A cgroup directory under `tmp` with memory.max, memory.current, memory.stat and, if given,
/// memory.swap.current, in bytes.
fn writeCgroup(
    tmp: std.Io.Dir,
    sub: []const u8,
    max: []const u8,
    current: u64,
    stat: Stat,
    swap: ?u64,
) !void {
    const io = std.testing.io;
    try tmp.createDirPath(io, sub);
    var dir = try tmp.openDir(io, sub, .{});
    defer dir.close(io);
    var buf: [512]u8 = undefined;
    try dir.writeFile(io, .{
        .sub_path = "memory.max",
        .data = try std.fmt.bufPrint(&buf, "{s}\n", .{max}),
    });
    try dir.writeFile(io, .{
        .sub_path = "memory.current",
        .data = try std.fmt.bufPrint(&buf, "{d}\n", .{current}),
    });
    // Trimmed from a `docker run --memory 512m` container's memory.stat (Linux 7.0), the keys in
    // the kernel's order; slab is the sum of its two halves.
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("anon 53248\nfile 1216512\nkernel 352256\nshmem 0\nfile_mapped 847872\n" ++
        "inactive_anon 0\nactive_anon 53248\ninactive_file {d}\nactive_file 1150976\n" ++
        "unevictable 0\n", .{stat.inactive_file});
    if (stat.slab_reclaimable) |s| try w.print("slab_reclaimable {d}\n", .{s});
    const slab = (stat.slab_reclaimable orelse 0) + 81920;
    try w.print("slab_unreclaimable 81920\nslab {d}\n", .{slab});
    try dir.writeFile(io, .{ .sub_path = "memory.stat", .data = w.buffered() });
    if (swap) |s| try dir.writeFile(io, .{
        .sub_path = "memory.swap.current",
        .data = try std.fmt.bufPrint(&buf, "{d}\n", .{s}),
    });
}

const mib = 1 << 20;

test "the engine's cgroup: its cap, its use less inactive file cache and reclaimable slab, swap" {
    const stat = "anon 1\ninactive_file 65536\n";
    try std.testing.expectEqual(@as(?u64, 65536), parseStat(stat, "inactive_file"));
    // A key that only starts with the one asked for is another key.
    try std.testing.expectEqual(@as(?u64, null), parseStat("inactive_filex 3\n", "inactive_file"));
    try std.testing.expectEqual(@as(?u64, null), parseStat("", "inactive_file"));
    // The three slab keys sit together, in this order, and each is read as itself.
    const slabs = "slab_reclaimable 258312\nslab_unreclaimable 81920\nslab 340232\n";
    try std.testing.expectEqual(@as(?u64, 258312), parseStat(slabs, "slab_reclaimable"));
    try std.testing.expectEqual(@as(?u64, 81920), parseStat(slabs, "slab_unreclaimable"));
    try std.testing.expectEqual(@as(?u64, 340232), parseStat(slabs, "slab"));
    try std.testing.expectEqual(@as(?u64, null), parseStat("slab 7\n", "slab_reclaimable"));
    try std.testing.expectEqual(@as(?u64, null), parseStat("slab_reclaimable 1\n", "slab"));
    // A garbled value is no value: it subtracts nothing.
    const garbled = "slab_reclaimable x\n";
    try std.testing.expectEqual(@as(?u64, null), parseStat(garbled, "slab_reclaimable"));
    try std.testing.expectEqualStrings(
        "/system.slice/docker-ab12.scope",
        parseProcCgroup("0::/system.slice/docker-ab12.scope\n").?,
    );
    // A cgroup v1 machine names no unified hierarchy.
    try std.testing.expectEqual(@as(?[]const u8, null), parseProcCgroup("12:memory:/docker/a\n"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const none: Paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    // razorbill's engine mid-soak: 3.9 GB charged, 300 MB of it inactive cache, and swapping.
    try writeCgroup(tmp.dir, "engine", "4294967296", 3900 * mib, .{
        .inactive_file = 300 * mib,
    }, 512 * mib);
    var path_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    const s = read(io, none, dir);
    try std.testing.expectEqual(EngineMemory{ .cap_mb = 4096, .used_mb = 3600 }, s.engine.?);
    try std.testing.expectEqual(@as(?u64, 512), s.engine_swap_mb);

    // The same, and 200 MB of dentries and inodes: those are not charged either.
    try writeCgroup(tmp.dir, "reclaim", "4294967296", 3900 * mib, .{
        .inactive_file = 300 * mib,
        .slab_reclaimable = 200 * mib,
    }, null);
    const reclaim = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/reclaim", .{tmp.sub_path});
    try std.testing.expectEqual(@as(u64, 3400), read(io, none, reclaim).engine.?.used_mb);

    // A kernel whose memory.stat has no slab_reclaimable line charges as before.
    try writeCgroup(tmp.dir, "older", "4294967296", 3900 * mib, .{
        .inactive_file = 300 * mib,
        .slab_reclaimable = null,
    }, null);
    const older = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/older", .{tmp.sub_path});
    try std.testing.expectEqual(@as(u64, 3600), read(io, none, older).engine.?.used_mb);

    // A memory.stat longer than the 8 KB read is cut there: a key past the cut is missing, and
    // the engine is charged all of memory.current rather than anything less.
    try writeCgroup(tmp.dir, "oversize", "4294967296", 3900 * mib, .{}, null);
    var big: [8192 + 64]u8 = undefined;
    for (0..8192 / 4) |i| @memcpy(big[i * 4 ..][0..4], "x 0\n");
    const tail = try std.fmt.bufPrint(big[8192..], "inactive_file {d}\nslab_reclaimable {d}\n", .{
        300 * mib,
        200 * mib,
    });
    var oversize_dir = try tmp.dir.openDir(io, "oversize", .{});
    defer oversize_dir.close(io);
    try oversize_dir.writeFile(io, .{
        .sub_path = "memory.stat",
        .data = big[0 .. 8192 + tail.len],
    });
    const oversize = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/oversize", .{
        tmp.sub_path,
    });
    try std.testing.expectEqual(@as(u64, 3900), read(io, none, oversize).engine.?.used_mb);

    // No cap ("max"): no engine signal.
    try writeCgroup(tmp.dir, "uncapped", "max", 3900 * mib, .{}, null);
    const uncapped = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/uncapped", .{
        tmp.sub_path,
    });
    try std.testing.expectEqual(@as(?EngineMemory, null), read(io, none, uncapped).engine);
}

test "the engine's cap holds a runner the machine's memory would let through" {
    // The incident (#142): the machine shows 4.8 GB available and lets a job through; the
    // engine, 3.5 of its 4 GB in use, does not.
    const incident: Signals = .{
        .available_mb = 4800,
        .pressure = 0,
        .swap_growth_mb = 0,
        .engine = .{ .cap_mb = 4096, .used_mb = 3600 },
    };
    try std.testing.expect(decide(.{}, .{ .available_mb = 4800 }, flat(1), false) == null);
    const hold = decide(.{}, incident, flat(1), false).?;
    try std.testing.expect(hold == .engine);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "engine 3.5 GB of 4.0 GB in use; 1 job(s) needing 1.0 GB would leave under 256 MB " ++
            "of its cap",
        try std.fmt.bufPrint(&buf, "{f}", .{hold}),
    );
    // The engine at idle (600 MB): three jobs fit under its cap, as under the machine's; four not.
    const idle: Signals = .{ .engine = .{ .cap_mb = 4096, .used_mb = 600 } };
    try std.testing.expect(decide(.{}, idle, flat(3), false) == null);
    try std.testing.expect(decide(.{}, idle, flat(4), false).? == .engine);
    // Held, it resumes only with `resume_margin_mb` more: 1280 MB needed, 1536 to resume.
    const tight: Signals = .{ .engine = .{ .cap_mb = 4096, .used_mb = 4096 - 1400 } };
    try std.testing.expect(decide(.{}, tight, flat(1), false) == null);
    try std.testing.expect(decide(.{}, tight, flat(1), true).? == .engine);
    const freed: Signals = .{ .engine = .{ .cap_mb = 4096, .used_mb = 4096 - 1536 } };
    try std.testing.expect(decide(.{}, freed, flat(1), true) == null);
    // Over its cap (memory.current can pass memory.max for a moment): held, not an overflow.
    const over: Signals = .{ .engine = .{ .cap_mb = 4096, .used_mb = 4200 } };
    try std.testing.expect(decide(.{}, over, flat(1), false).? == .engine);
    // The engine swapping: held at 64 MB/min, resumed under 32, as for the machine's swap.
    const swapping: Signals = .{ .engine_swap_growth_mb = 64 };
    try std.testing.expect(decide(.{}, swapping, flat(1), false).? == .engine_swap);
    try std.testing.expect(decide(.{}, .{ .engine_swap_growth_mb = 40 }, flat(1), true) != null);
    try std.testing.expect(decide(.{}, .{ .engine_swap_growth_mb = 31 }, flat(1), true) == null);
}

test "the engine's cgroup is the nearest capped one at or above its process's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}/cg", .{tmp.sub_path});
    // The scope Docker made, capped, and a child its entrypoint moved the engine into, not.
    try writeCgroup(tmp.dir, "cg/system.slice/docker-e.scope", "4294967296", 0, .{}, null);
    try writeCgroup(tmp.dir, "cg/system.slice/docker-e.scope/init", "max", 0, .{}, null);
    try writeCgroup(tmp.dir, "cg/system.slice", "max", 0, .{}, null);
    var start_buf: [256]u8 = undefined;
    var buf: [256]u8 = undefined;
    const start = try std.fmt.bufPrint(&start_buf, "{s}/system.slice/docker-e.scope/init", .{root});
    const found = try cappedAncestor(io, root, start, &buf);
    try std.testing.expect(std.mem.endsWith(u8, found, "cg/system.slice/docker-e.scope"));
    // Nothing capped up to the root, or a cgroup that is not there.
    const slice = try std.fmt.bufPrint(&start_buf, "{s}/system.slice", .{root});
    try std.testing.expectError(error.NoMemoryCap, cappedAncestor(io, root, slice, &buf));
    const gone = try std.fmt.bufPrint(&start_buf, "{s}/system.slice/docker-x.scope", .{root});
    try std.testing.expectError(error.CgroupNotFound, cappedAncestor(io, root, gone, &buf));
}

test "the engine's cgroup is found through its socket's listener, or not, saying why once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // This test process stands in for the engine: its own cgroup, under a fixture root.
    var self_buf: [4096]u8 = undefined;
    const self = std.Io.Dir.cwd().readFile(io, "/proc/self/cgroup", &self_buf) catch
        return error.SkipZigTest;
    const own = parseProcCgroup(self) orelse return error.SkipZigTest;
    if (own.len < 2) return error.SkipZigTest;
    var sub_buf: [512]u8 = undefined;
    const sub = try std.fmt.bufPrint(&sub_buf, "cg{s}", .{own});
    try writeCgroup(tmp.dir, sub, "536870912", 0, .{}, null);
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}/cg", .{tmp.sub_path});
    // Relative: an absolute path into a worktree can pass a socket address's 108 bytes.
    var sock_buf: [128]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sock_buf, ".zig-cache/tmp/{s}/e.sock", .{tmp.sub_path});
    const addr = try std.Io.net.UnixAddress.init(sock);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var host_buf: [160]u8 = undefined;
    const host = try std.fmt.bufPrint(&host_buf, "unix://{s}", .{sock});

    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    const paths: Paths = .{
        .meminfo = "/nonexistent",
        .pressure = "/nonexistent",
        .cgroup_root = root,
    };
    pool.paths = paths;
    pool.engine.source = .{ .host = host };
    var gate: Gate = .{ .pool = &pool };
    _ = gate.check();
    try std.testing.expect(std.mem.endsWith(u8, pool.engine.dir.?, own));
    var buf: [512]u8 = undefined;
    const news = pool.engineNews(&buf).?;
    try std.testing.expect(std.mem.indexOf(u8, news, "capped at 0.5 GB") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), pool.engineNews(&buf));

    // No engine there: said once with why, and not looked for again for a minute.
    var none: Admission = .init(io, no_margin, &slots);
    none.paths = paths;
    none.engine.source = .{ .host = "unix:///nonexistent/engine.sock" };
    var g2: Gate = .{ .pool = &none };
    try std.testing.expect(g2.check() == null);
    try std.testing.expectEqual(@as(?[]const u8, null), none.engine.dir);
    try std.testing.expect(std.mem.indexOf(u8, none.engineNews(&buf).?, "FileNotFound") != null);
    _ = g2.check();
    try std.testing.expectEqual(@as(?[]const u8, null), none.engineNews(&buf));
    // An engine reached over TCP, or through Docker, has no socket to follow.
    var tcp: Admission = .init(io, no_margin, &slots);
    tcp.paths = paths;
    tcp.engine.source = .{ .host = "tcp://127.0.0.1:1234" };
    var g3: Gate = .{ .pool = &tcp };
    _ = g3.check();
    const why = tcp.engineNews(&buf).?;
    try std.testing.expect(std.mem.indexOf(u8, why, "EngineHostNotUnixSocket") != null);
    // Off: nothing looked for, nothing said.
    var off: Admission = .init(io, no_margin, &slots);
    off.paths = paths;
    var g4: Gate = .{ .pool = &off };
    _ = g4.check();
    try std.testing.expectEqual(@as(?[]const u8, null), off.engineNews(&buf));
}

test "an engine container recreated is looked for again, and counted as an engine that started" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeCgroup(tmp.dir, "cg/docker-a.scope", "4294967296", 1024 * mib, .{}, null);
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}/cg", .{tmp.sub_path});
    var dir_buf: [160]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "{s}/docker-a.scope", .{root});
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent", .cgroup_root = root };
    pool.engine.source = .{ .cgroup = dir };
    var gate: Gate = .{ .pool = &pool };
    // Never found: the gate cannot tell when the engine starts.
    try std.testing.expectEqual(@as(?u32, null), pool.engineReturns());
    try std.testing.expect(gate.check() == null);
    try std.testing.expect(pool.engine.dir != null);
    // Found at startup: not an engine that started since.
    try std.testing.expectEqual(@as(?u32, 0), pool.engineReturns());
    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, pool.engineNews(&buf).?, "capped at 4.0") != null);
    // Gone: forgotten and said, and looked for again at the next check, not a minute later.
    try tmp.dir.deleteTree(io, "cg/docker-a.scope");
    try std.testing.expect(gate.check() == null);
    try std.testing.expectEqual(@as(?[]const u8, null), pool.engine.dir);
    const gone = pool.engineNews(&buf).?;
    try std.testing.expect(std.mem.indexOf(u8, gone, "not found (EngineCgroupGone)") != null);
    try std.testing.expect(gate.check() == null);
    const news = pool.engineNews(&buf).?;
    try std.testing.expect(std.mem.indexOf(u8, news, "not found (CgroupNotFound)") != null);
    // Back, under the same name (`docker restart` keeps the container's ID).
    try writeCgroup(tmp.dir, "cg/docker-a.scope", "4294967296", 1024 * mib, .{}, null);
    pool.engine.failed_ms = null;
    try std.testing.expect(gate.check() == null);
    try std.testing.expect(pool.engine.dir != null);
    try std.testing.expectEqual(@as(?u32, 1), pool.engineReturns());
}

test "reservations add up what each job reserves, not a flat amount for each" {
    // razorbill idle (5.5 GB available): four jobs at the flat 1 GB do not fit, but three at the
    // worst case (polling, asking) and one light job ramping (300 MB) do.
    const idle: Signals = .{ .available_mb = 5500 };
    try std.testing.expect(decide(.{}, idle, flat(4), false).? == .memory);
    try std.testing.expect(decide(.{}, idle, .{ .jobs = 4, .mb = 3 * 1024 + 300 }, false) == null);
    const engine: Signals = .{ .engine = .{ .cap_mb = 4096, .used_mb = 3072 } };
    const hold = decide(.{}, engine, .{ .jobs = 2, .mb = 1024 + 2200 }, false).?;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "engine 3.0 GB of 4.0 GB in use; 2 job(s) needing 3.1 GB would leave under 256 MB " ++
            "of its cap",
        try std.fmt.bufPrint(&buf, "{f}", .{hold}),
    );
}

/// The engine's cgroup fixture, "engine" under `tmp`: `used` MB in use of a 4 GB cap.
fn setEngine(tmp: std.Io.Dir, used: u64) !void {
    try writeCgroup(tmp, "engine", "4294967296", used * mib, .{}, null);
}

test "a job known to be light lets the next runner through where the worst case would hold" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    try setEngine(tmp.dir, 600);
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    pool.engine.dir = dir;
    var gates: [2]Gate = .{ .{ .pool = &pool, .slot = 0 }, .{ .pool = &pool, .slot = 1 } };
    const uv = jobKey("o/r", "o/r/.github/workflows/ci.yml@refs/heads/main", "uv");

    // A uv job's first run: the worst case while it runs, and 300 MB learned when it ends.
    try std.testing.expect(gates[0].check() == null);
    gates[0].leave(true);
    gates[0].assigned(uv);
    try std.testing.expectEqual(@as(?u32, null), slots[0].est_mb);
    try setEngine(tmp.dir, 900);
    pool.samplePeaks();
    try setEngine(tmp.dir, 700);
    pool.samplePeaks();
    const learned = gates[0].ended().?;
    const change: Learned.Change = .{ .seen_mb = 300, .estimate_mb = 300, .alone = true };
    try std.testing.expectEqual(change, learned);

    // The engine at 1.8 GB, 2.3 GB under its cap. A job just handed out, its name not known
    // yet, and the runner asking: 2 x 1024 + 256 MB do not fit.
    try setEngine(tmp.dir, 1800);
    try std.testing.expect(gates[0].check() == null);
    gates[0].leave(true);
    try std.testing.expect(gates[1].check().? == .engine);
    // It is the uv job again: 300 + 1024 + 256 MB do, with the resume margin.
    gates[0].assigned(uv);
    try std.testing.expectEqual(@as(?u32, 300), slots[0].est_mb);
    try std.testing.expect(gates[1].check() == null);
    // It took less this time (the 64 MB floor): still 300 MB reserved, so nothing to say.
    try std.testing.expectEqual(@as(?Learned.Change, null), gates[0].ended());
}

test "a job's dentries and inodes are not learned as its size" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    try setEngine(tmp.dir, 600);
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    pool.engine.dir = dir;
    var gate: Gate = .{ .pool = &pool, .slot = 0 };
    const zig = jobKey("o/r", "o/r/.github/workflows/ci.yml@refs/heads/main", "test (zig)");

    // Hashing the tool cache grows the reclaimable slab by 200 MB while memory.current grows by
    // 1.5 GB: the job is learned at 1.3 GB, what the engine's heap took, as if the slab had not
    // moved.
    gate.leave(true);
    gate.assigned(zig);
    try writeCgroup(tmp.dir, "engine", "4294967296", 2100 * mib, .{
        .slab_reclaimable = 200 * mib,
    }, null);
    pool.samplePeaks();
    const change: Learned.Change = .{ .seen_mb = 1300, .estimate_mb = 1300, .alone = true };
    try std.testing.expectEqual(change, gate.ended().?);
}

test "a job heavier than configured raises what an unknown job reserves" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    try setEngine(tmp.dir, 600);
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    pool.engine.dir = dir;
    var gates: [2]Gate = .{ .{ .pool = &pool, .slot = 0 }, .{ .pool = &pool, .slot = 1 } };
    const workflow = "o/r/.github/workflows/ci.yml@refs/pull/7/merge";
    try std.testing.expectEqual(@as(u32, 1024), pool.unknown());

    // `zig build test`: 1.6 GB over the engine's use at its start.
    gates[0].leave(true);
    gates[0].assigned(jobKey("o/r", workflow, "test (zig)"));
    try setEngine(tmp.dir, 2200);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u32, 1600), gates[0].ended().?.estimate_mb);
    try std.testing.expectEqual(@as(u32, 1600), pool.unknown());

    // A name not seen yet, and a runner asking: both at the new worst case.
    gates[1].leave(true);
    gates[1].assigned(jobKey("o/r", workflow, "lint"));
    try std.testing.expectEqual(@as(?u32, null), slots[1].est_mb);
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectEqual(Reservation{ .jobs = 2, .mb = 3200 }, pool.reserved(now_ms, pool.polling + 1, true));
    // `per_job_mb` off reserves nothing, whatever was learned.
    pool.limits.per_job_mb = 0;
    try std.testing.expectEqual(@as(u64, 0), pool.reserved(now_ms, pool.polling + 1, true).mb);
}

test "a name reserves the most it took in its last five runs; a full table forgets the oldest" {
    var l: Learned = .{};
    try std.testing.expectEqual(@as(?u32, null), l.estimate(1));
    try std.testing.expectEqual(@as(u32, 1000), l.record(1, 1000, true));
    for (0..4) |_| try std.testing.expectEqual(@as(u32, 1000), l.record(1, 300, true));
    // A sixth run: the heavy one is no longer among the last five, and the estimate comes down
    // by an eighth of itself, not to 300 at once.
    try std.testing.expectEqual(@as(u32, 875), l.record(1, 300, true));
    try std.testing.expectEqual(@as(u32, 875), l.largest());
    _ = settle(&l, 1, 300);
    try std.testing.expectEqual(@as(u32, 300), l.largest());

    // Full: a new name takes the place of the one least recently used, name 3, since names 1
    // and 2 were just looked up.
    for (2..Learned.capacity + 1) |k| _ = l.record(k, 100, true);
    try std.testing.expectEqual(@as(usize, Learned.capacity), l.len);
    _ = l.estimate(1);
    _ = l.estimate(2);
    _ = l.record(Learned.capacity + 1, 2000, true);
    try std.testing.expectEqual(@as(usize, Learned.capacity), l.len);
    try std.testing.expectEqual(@as(?u32, null), l.estimate(3));
    try std.testing.expectEqual(@as(?u32, 300), l.estimate(1));
    try std.testing.expectEqual(@as(?u32, 100), l.estimate(2));
    try std.testing.expectEqual(@as(?u32, 2000), l.estimate(Learned.capacity + 1));
    try std.testing.expectEqual(@as(u32, 2000), l.largest());
}

test "sampling raises the peaks of jobs running only; a job seen to take nothing takes 64 MB" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    try setEngine(tmp.dir, 1000);
    var slots: [3]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    pool.engine.dir = dir;
    var running: Gate = .{ .pool = &pool, .slot = 0 };
    // Handed a job whose name is not known yet: not measured.
    var handed: Gate = .{ .pool = &pool, .slot = 1 };
    running.leave(true);
    running.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "build"));
    handed.leave(true);
    try setEngine(tmp.dir, 1500);
    pool.samplePeaks();
    try setEngine(tmp.dir, 1200);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u64, 1500), slots[0].peak_mb);
    try std.testing.expectEqual(@as(?u64, null), slots[1].base_mb);
    try std.testing.expectEqual(@as(u64, 0), slots[1].peak_mb);
    try std.testing.expectEqual(Admission.Slot{}, slots[2]);
    try std.testing.expectEqual(@as(?Learned.Change, null), handed.ended());
    try std.testing.expectEqual(@as(u32, 500), running.ended().?.seen_mb);

    // The engine's use fell while the job ran (another job ended): the floor is learned.
    running.leave(true);
    running.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "fmt"));
    try setEngine(tmp.dir, 400);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u32, Learned.min_mb), running.ended().?.estimate_mb);
}

test "a native job is measured in its own cgroup, alone, and not against the engine's cap" {
    // Two jobs at once, as on razorbill (#144): a Dagger job and a native one. The engine sees
    // only the Dagger job's growth; the native job's cgroup only its own.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const engine = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    var job_buf: [256]u8 = undefined;
    const job = try std.fmt.bufPrint(&job_buf, ".zig-cache/tmp/{s}/job", .{tmp.sub_path});
    try setEngine(tmp.dir, 1000);
    try writeCgroup(tmp.dir, "job", "max", 0, .{}, null);
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    pool.engine.dir = engine;
    var on_dagger: Gate = .{ .pool = &pool, .slot = 0 };
    var on_native: Gate = .{ .pool = &pool, .slot = 1 };
    on_dagger.leave(true);
    on_dagger.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "dagger"));
    on_native.leave(true);
    on_native.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "native"));
    // Both started on the engine as far as the gate knew; the native one was there only for its
    // set-up, so once it is known to be native neither is beside the other.
    try std.testing.expect(slots[0].overlapped() and slots[1].overlapped());
    try std.testing.expectEqual(@as(?u32, 1024), on_native.native(job));
    try std.testing.expect(!slots[0].overlapped());
    try setEngine(tmp.dir, 1700);
    try writeCgroup(tmp.dir, "job", "max", 900 * mib, .{}, null);
    pool.samplePeaks();
    try writeCgroup(tmp.dir, "job", "max", 300 * mib, .{}, null);
    pool.samplePeaks();
    // The engine's reservation leaves the native job out: with the engine at 1700 of 4096 MB,
    // the unknown Dagger job (1024 MB) and its headroom (256 MB) fit, the native one's 256 MB
    // (`native_per_job_mb`) beside.
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    const r = pool.reserved(now_ms, 0, true);
    try std.testing.expectEqual(@as(u64, 1024 + 256), r.mb);
    try std.testing.expectEqual(@as(u64, 256), r.native_mb);
    try std.testing.expect(decide(.{}, .{ .engine = .{ .cap_mb = 4096, .used_mb = 2800 } }, r, false) == null);
    try std.testing.expect(decide(.{}, .{ .engine = .{ .cap_mb = 4096, .used_mb = 2900 } }, r, false) != null);
    // Its cgroup goes before the job ends: read a last time, then left alone.
    try writeCgroup(tmp.dir, "job", "max", 950 * mib, .{}, null);
    on_native.nativeDone();
    try writeCgroup(tmp.dir, "job", "max", 4000 * mib, .{}, null);
    pool.samplePeaks();
    const native_learned = on_native.ended().?;
    try std.testing.expectEqual(@as(u32, 950), native_learned.seen_mb);
    try std.testing.expect(native_learned.alone and native_learned.native);
    // The Dagger job ran beside it, but not beside it on the engine: alone, its reading all its
    // own.
    const dagger_learned = on_dagger.ended().?;
    try std.testing.expectEqual(@as(u32, 700), dagger_learned.seen_mb);
    try std.testing.expect(dagger_learned.alone and !dagger_learned.native);

    // A native job without a cgroup is not measured: nothing is learned from it, and it has no
    // cgroup to give a memory.high.
    on_native.leave(true);
    on_native.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "uncounted"));
    try std.testing.expectEqual(@as(?u32, null), on_native.native(null));
    pool.samplePeaks();
    try std.testing.expectEqual(@as(?Learned.Change, null), on_native.ended());
}

test "a native job not learned yet reserves native_per_job_mb, and a native pool's poller the native worst case" {
    // razorbill's bench pool: six native runners, 5533 MB available. Before, three runners
    // asking reserved 1.5 GB each and were held ("3 job(s) needing 4.5 GB would leave under
    // 1536 MB"); natively, each reserves 256 MB.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 5665792 kB\n" });
    var path_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});
    var slots: [6]Admission.Slot = undefined;
    const limits: Limits = .{ .per_job_mb = 1536, .margin_percent = 0 };
    var dagger_pool: Admission = .init(io, limits, &slots);
    dagger_pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gates: [6]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &dagger_pool, .slot = i };
    for (gates[0..2]) |*g| try std.testing.expect(g.check() == null);
    try std.testing.expect(gates[2].check().? == .memory);

    var pool: Admission = .init(io, limits, &slots);
    pool.paths = dagger_pool.paths;
    pool.native = true;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    try std.testing.expectEqual(@as(u32, 256), pool.unknown());
    // Every runner polls: 1536 + 6 x 256 = 3072 MB.
    for (&gates) |*g| try std.testing.expect(g.check() == null);
    // A job handed out and named reserves 256 MB while it sets up, and once it runs natively.
    gates[0].leave(true);
    gates[0].assigned(jobKey("o/r", "o/r/.github/workflows/e2e.yml", "e2e (1)"));
    try std.testing.expectEqual(@as(?u32, 256), slots[0].est_mb);
    try std.testing.expectEqual(@as(?u32, null), gates[0].native(null));
    try std.testing.expectEqual(@as(?u32, 256), slots[0].est_mb);
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectEqual(
        Reservation{ .jobs = 6, .mb = 6 * 256, .native_mb = 6 * 256 },
        pool.reserved(now_ms, pool.polling, true),
    );
    _ = gates[0].ended();

    // The setting off: native jobs reserve nothing, and get no memory.high.
    pool.limits.native_per_job_mb = 0;
    try std.testing.expectEqual(@as(u32, 0), pool.unknown());
    gates[0].leave(true);
    gates[0].assigned(jobKey("o/r", "o/r/.github/workflows/e2e.yml", "e2e (1)"));
    try std.testing.expectEqual(@as(?u32, 0), slots[0].est_mb);
    try std.testing.expectEqual(@as(?u32, null), gates[0].native(null));
    try std.testing.expectEqual(@as(u64, 0), pool.reserved(now_ms, 0, true).mb);
}

/// A native pool of `slots.len` runners and `available_mb` of memory (floor 1536 MB), with one
/// heavy name (2600 MB, razorbill's `zig build test`) and one light (200 MB) learned.
fn burstPool(tmp: std.Io.Dir, sub_path: []const u8, slots: []Admission.Slot, available_mb: u64) !Admission {
    var text: [64]u8 = undefined;
    try tmp.writeFile(std.testing.io, .{
        .sub_path = "meminfo",
        .data = try std.fmt.bufPrint(&text, "MemAvailable: {d} kB\n", .{available_mb * 1024}),
    });
    const Paths_ = struct {
        var buf: [256]u8 = undefined;
    };
    const meminfo = try std.fmt.bufPrint(&Paths_.buf, ".zig-cache/tmp/{s}/meminfo", .{sub_path});
    var pool: Admission = .init(std.testing.io, no_margin, slots);
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    pool.native = true;
    _ = pool.learned_native.record(burst_heavy, 2600, true);
    _ = pool.learned_native.record(burst_light, 200, true);
    return pool;
}

const burst_heavy = jobKey("o/r", "o/r/.github/workflows/ci.yml", "test (zig)");
const burst_light = jobKey("o/r", "o/r/.github/workflows/ci.yml", "lint");
const StartTag = std.meta.Tag(Gate.Start);

test "a native pool's runners reserve native_per_job_mb while they poll, however heavy a job was learned (#361)" {
    var slots: [6]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 5400);
    const now_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    // razorbill: six pollers beside a learned 2.6 GB job reserved 15.8 GB, now 1.5 GB.
    try std.testing.expectEqual(
        Reservation{ .jobs = 6, .mb = 6 * 256, .native_mb = 6 * 256 },
        pool.reserved(now_ms, 6, true),
    );
    var gates: [6]Gate = undefined;
    for (&gates, 0..) |*g, i| {
        g.* = .{ .pool = &pool, .slot = i };
        try std.testing.expect(g.check() == null);
    }
    // The engine's pool keeps its worst case: a job there starts the moment it is handed out.
    var dagger_pool: Admission = .init(std.testing.io, no_margin, &slots);
    _ = dagger_pool.learned.record(burst_heavy, 1600, true);
    try std.testing.expectEqual(@as(u32, 1600), dagger_pool.unknown());
}

test "heavy jobs handed out together start as far as there is room, and the rest wait (#361)" {
    var slots: [7]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Room for two heavy jobs above the floor: 7400 - 1536 = 5864 of 2 x 2600 = 5200.
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 7400);
    var gates: [7]Gate = undefined;
    for (&gates, 0..) |*g, i| {
        g.* = .{ .pool = &pool, .slot = i };
        try std.testing.expect(g.check() == null);
    }
    // Six heavy jobs in the same moment, each named: they used to start, all six, because the
    // gate looked only when the runner polled.
    for (gates[0..6]) |*g| {
        g.leave(true);
        g.assigned(burst_heavy);
    }
    var started: usize = 0;
    for (gates[0..6]) |*g| {
        if (g.start() == .started) started += 1;
        const now_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
        // Whatever has started, the floor holds: nothing runs that would take the machine under it.
        try std.testing.expect(1536 + pool.reserved(now_ms, 0, false).mb <= 7400);
    }
    try std.testing.expectEqual(@as(usize, 2), started);
    try std.testing.expect(!slots[0].waiting and !slots[1].waiting and slots[2].waiting);
    // A light job named meanwhile waits for the first of the heavy ones, whose room it would take:
    // 1536 + 5200 + 2600 + 200 do not fit (#415 has it start beside them where they do).
    gates[6].leave(true);
    gates[6].assigned(burst_light);
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[6].start()));
    // The waiting jobs do not reserve against each other (the first in line is counted by those
    // that ask, `withHead`).
    const now_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    try std.testing.expectEqual(@as(u64, 2 * 2600 + 200 + 4 * 2600), pool.reserved(now_ms, 0, true).mb);
    // One heavy job ends, and the next in line starts; the others still wait.
    const epoch = pool.changes();
    _ = gates[0].ended();
    try std.testing.expect(pool.changes() != epoch);
    try std.testing.expectEqual(@as(StartTag, .started), std.meta.activeTag(gates[2].start()));
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[3].start()));
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[4].start()));
    // Cancelled while it waits, a job runs what survives a cancel, and is then reserved.
    gates[3].startNow();
    try std.testing.expect(!slots[3].waiting);
}

test "every runner holding a job that has no room starts them one at a time, oldest first (#361)" {
    var slots: [3]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Under the floor: nothing fits, and nothing is running to free anything.
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 1000);
    var gates: [3]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    // Handed out in the order 1, 2, 0.
    for ([_]usize{ 1, 2, 0 }) |i| {
        gates[i].leave(true);
        gates[i].assigned(burst_heavy);
    }
    // None runs: the oldest starts, with what it would have waited for told.
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[2].start()));
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[0].start()));
    try std.testing.expectEqual(@as(StartTag, .forced), std.meta.activeTag(gates[1].start()));
    try std.testing.expect(gates[1].start() == .started);
    // It runs, so the others wait for it, and are not all let through at once.
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[2].start()));
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[0].start()));
    _ = gates[1].ended();
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[0].start()));
    try std.testing.expectEqual(@as(StartTag, .forced), std.meta.activeTag(gates[2].start()));
    _ = gates[2].ended();
    try std.testing.expectEqual(@as(StartTag, .forced), std.meta.activeTag(gates[0].start()));
}

test "on the engine a job is never held after it is named, and a native pool's job unlearned asks for the worst case (#361)" {
    var slots: [2]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 1000);
    var gates: [2]Gate = .{ .{ .pool = &pool, .slot = 0 }, .{ .pool = &pool, .slot = 1 } };
    // A name not seen yet cannot be told from the heaviest, as `noHigh` has it where jobs
    // cannot swap.
    gates[0].leave(true);
    gates[0].assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "new"));
    try std.testing.expectEqual(@as(?u32, 2600), slots[0].est_mb);
    // The Dagger pool: no waiting, whatever the memory.
    pool.native = false;
    gates[1].leave(true);
    gates[1].assigned(burst_heavy);
    try std.testing.expect(!slots[1].waiting);
    try std.testing.expect(gates[1].start() == .started);
}

test "a native job is learned from its own cgroup under its name, apart from the same name on the engine" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const engine = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    var job_buf: [256]u8 = undefined;
    const job = try std.fmt.bufPrint(&job_buf, ".zig-cache/tmp/{s}/job", .{tmp.sub_path});
    try setEngine(tmp.dir, 1000);
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    pool.engine.dir = engine;
    pool.native = true;
    var gate: Gate = .{ .pool = &pool };
    const zig = jobKey("o/r", "o/r/.github/workflows/ci.yml@refs/heads/main", "test (zig)");

    // On the engine first (a native pool's job the native backend could not run): 1.6 GB of the
    // engine's growth, learned under the engine.
    gate.leave(true);
    gate.assigned(zig);
    gate.backToEngine();
    try std.testing.expectEqual(@as(?u32, null), slots[0].est_mb);
    try setEngine(tmp.dir, 2600);
    pool.samplePeaks();
    const on_engine = gate.ended().?;
    try std.testing.expectEqual(@as(u32, 1600), on_engine.estimate_mb);
    try std.testing.expect(!on_engine.native);
    try std.testing.expectEqual(@as(usize, 0), pool.learned_native.len);

    // Then natively: named, it reserves its engine estimate (where it went last time) until it
    // is known to run natively, and then what natively it has never taken: the native default.
    gate.leave(true);
    gate.assigned(zig);
    try std.testing.expectEqual(@as(?u32, 1600), slots[0].est_mb);
    try writeCgroup(tmp.dir, "job", "max", 0, .{}, null);
    try std.testing.expectEqual(@as(?u32, 1024), gate.native(job));
    try std.testing.expectEqual(@as(?u32, 256), slots[0].est_mb);
    // Its cgroup's working set, not the engine's (which moved for other reasons), is learned:
    // 700 MB of memory.current, 100 MB of it inactive file cache.
    try setEngine(tmp.dir, 3900);
    try writeCgroup(tmp.dir, "job", "max", 700 * mib, .{ .inactive_file = 100 * mib }, null);
    pool.samplePeaks();
    gate.nativeDone();
    const natively = gate.ended().?;
    const change: Learned.Change = .{ .seen_mb = 600, .estimate_mb = 600, .alone = true, .native = true };
    try std.testing.expectEqual(change, natively);
    try std.testing.expectEqual(@as(?u32, 1600), pool.learned.estimate(zig));
    try std.testing.expectEqual(@as(?u32, 600), pool.learned_native.estimate(zig));

    // Its next run reserves the 600 MB it took natively, its memory.high from that.
    gate.leave(true);
    gate.assigned(zig);
    try std.testing.expectEqual(@as(?u32, 600), slots[0].est_mb);
    try std.testing.expectEqual(@as(?u32, 2 * 600 + high_headroom_mb), gate.native(job));
    _ = gate.ended();
    // A native pool's poller reserves the native default however heavy a job was (#361), the
    // job itself what it took; the engine's own worst case is the engine's.
    try std.testing.expectEqual(@as(u32, 256), pool.unknown());
    try std.testing.expectEqual(@as(u32, 600), pool.worstCase(true));
    try std.testing.expectEqual(@as(u32, 1600), pool.worstCase(false));
}

test "a native job at its memory.high gets more while the host has memory to spare" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var job_buf: [256]u8 = undefined;
    const job = try std.fmt.bufPrint(&job_buf, ".zig-cache/tmp/{s}/job", .{tmp.sub_path});
    var mem_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(&mem_buf, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gate: Gate = .{ .pool = &pool };
    const available = struct {
        fn set(dir: std.Io.Dir, mb: u64) !void {
            var buf: [64]u8 = undefined;
            try dir.writeFile(std.testing.io, .{
                .sub_path = "meminfo",
                .data = try std.fmt.bufPrint(&buf, "MemAvailable: {d} kB\n", .{mb * 1024}),
            });
        }
    }.set;
    const high = struct {
        fn get(dir: std.Io.Dir) !u64 {
            var buf: [32]u8 = undefined;
            const text = try dir.readFile(std.testing.io, "job/memory.high", &buf);
            return try std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) >> 20;
        }
    }.get;

    gate.leave(true);
    gate.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "test (zig)"));
    try writeCgroup(tmp.dir, "job", "max", 0, .{}, null);
    try std.testing.expectEqual(@as(?u32, 1024), gate.native(job));
    try tmp.dir.writeFile(io, .{ .sub_path = "job/memory.high", .data = "1073741824\n" });
    // Past its ramp: what it took shows in MemAvailable now, and nothing else may start.
    pool.slots[0].started_ms = std.math.minInt(i64) + 1;
    pool.polling = 5;

    // Well under its limit: left alone.
    try available(tmp.dir, 6000);
    try writeCgroup(tmp.dir, "job", "max", 500 * mib, .{}, null);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u64, 1024), try high(tmp.dir));

    // At it, on an idle machine: a build a 1 GB limit would hold down for an hour (razorbill,
    // 2026-11-05). Idle runners reserve nothing here.
    try writeCgroup(tmp.dir, "job", "max", 900 * mib, .{}, null);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u64, 1024 + high_step_mb), try high(tmp.dir));
    try std.testing.expectEqual(@as(?u32, 1024 + high_step_mb), pool.slots[0].high_mb);

    // At it on page cache alone, which is cheap to reclaim: left alone.
    try writeCgroup(tmp.dir, "job", "max", 1200 * mib, .{ .inactive_file = 900 * mib }, null);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u64, 1024 + high_step_mb), try high(tmp.dir));

    // The host at its floor: the limit holds, as it must for the job's neighbours.
    try writeCgroup(tmp.dir, "job", "max", 1200 * mib, .{}, null);
    try available(tmp.dir, 1536 + high_step_mb - 1);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u64, 1024 + high_step_mb), try high(tmp.dir));

    // Above the floor but for another job still ramping up, which reserves its share.
    pool.slots[1].started_ms = std.math.maxInt(i64) / 2;
    pool.slots[1].est_mb = 512;
    try available(tmp.dir, 1536 + high_step_mb + 100);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u64, 1024 + high_step_mb), try high(tmp.dir));
    pool.slots[1] = .{};

    // A host it cannot read: the limit holds.
    pool.paths.meminfo = "/nonexistent";
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u64, 1024 + high_step_mb), try high(tmp.dir));
}

test "a native job not learned yet, with no memory.high, reserves the most any native job took" {
    const io = std.testing.io;
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: Gate = .{ .pool = &pool };
    const new = jobKey("o/r", "o/r/.github/workflows/ci.yml", "new");
    const light = jobKey("o/r", "o/r/.github/workflows/ci.yml", "light");
    const start = struct {
        fn native(g: *Gate, key: u64) void {
            g.leave(true);
            g.assigned(key);
            _ = g.native(null);
        }
    };
    // Nothing heavy seen: the default.
    start.native(&gate, new);
    gate.noHigh(3000);
    try std.testing.expectEqual(@as(?u32, 256), pool.slots[0].est_mb);
    pool.slots[0] = .{};
    // After a 3 GB job: what a burst of new names reserves, each.
    _ = pool.learned_native.record(jobKey("o/r", "x", "heavy"), 3000, true);
    _ = pool.learned_native.record(light, 100, true);
    start.native(&gate, new);
    gate.noHigh(3400);
    try std.testing.expectEqual(@as(?u32, 3000), pool.slots[0].est_mb);
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectEqual(@as(u64, 3000), pool.reserved(now_ms, 0, true).mb);
    // On a machine where a job may take less, it reserves no more than that.
    gate.noHigh(2000);
    try std.testing.expectEqual(@as(?u32, 2000), pool.slots[0].est_mb);
    // Once ramped up it reserves nothing: what it took shows in `MemAvailable`, and nothing after
    // it waits on this for good.
    try std.testing.expectEqual(@as(u64, 0), pool.reserved(now_ms + ramp_ms + 1, 0, true).mb);
    pool.slots[0] = .{};
    // A name that has run keeps what it took.
    start.native(&gate, light);
    const est = pool.slots[0].est_mb;
    gate.noHigh(3400);
    try std.testing.expectEqual(est, pool.slots[0].est_mb);
    pool.slots[0] = .{};
}

test "a native job that cannot swap gets no memory.high, and the gate raises none" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var meminfo_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(
        &meminfo_buf,
        ".zig-cache/tmp/{s}/meminfo",
        .{tmp.sub_path},
    );
    var job_buf: [256]u8 = undefined;
    const job = try std.fmt.bufPrint(&job_buf, ".zig-cache/tmp/{s}/job", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 6144000 kB\n" });
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gate: Gate = .{ .pool = &pool };
    gate.leave(true);
    gate.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "test (zig)"));
    try writeCgroup(tmp.dir, "job", "max", 0, .{}, null);
    try tmp.dir.writeFile(io, .{ .sub_path = "job/memory.high", .data = "max\n" });
    try std.testing.expectEqual(@as(?u32, 1024), gate.native(job));
    gate.noHigh(null);
    pool.slots[0].started_ms = std.math.minInt(i64) + 1;
    // At what would have been its limit, on an idle machine: a write here would stop the job.
    try writeCgroup(tmp.dir, "job", "max", 900 * mib, .{}, null);
    pool.samplePeaks();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("max\n", try tmp.dir.readFile(io, "job/memory.high", &buf));
    try std.testing.expectEqual(@as(?u32, null), pool.slots[0].high_mb);
    _ = gate.ended();
}

test "the gate's estimate for a job with swap 0 (no memory.high) and one that asked for swap (memory.high restored)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var meminfo_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(&meminfo_buf, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});
    var job_buf: [256]u8 = undefined;
    const job = try std.fmt.bufPrint(&job_buf, ".zig-cache/tmp/{s}/job", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 6144000 kB\n" });
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gate: Gate = .{ .pool = &pool };
    try writeCgroup(tmp.dir, "job", "max", 0, .{}, null);
    // Swap 0: `noHigh`, no memory.high, and it reserves the worst case while it is not learned.
    gate.leave(true);
    gate.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "no swap"));
    try std.testing.expectEqual(@as(?u32, 1024), gate.native(job));
    const own_est = pool.slots[0].est_mb.?;
    gate.noHigh(null);
    try std.testing.expectEqual(@as(?u32, null), pool.slots[0].high_mb);
    _ = gate.ended();
    // It asked for swap: the estimate and the limit go back to what a job with swap has.
    gate.leave(true);
    gate.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "swap"));
    try std.testing.expectEqual(@as(?u32, 1024), gate.native(job));
    gate.noHigh(null);
    pool.slots[0].est_mb = 99_999;
    try std.testing.expectEqual(@as(?u32, 1024), gate.restoreHigh());
    try std.testing.expectEqual(@as(?u32, 1024), pool.slots[0].high_mb);
    try std.testing.expectEqual(@as(?u32, own_est), pool.slots[0].est_mb);
    _ = gate.ended();
}

test "a native job held down at its memory.high is learned at no less than it, so its next limit is higher" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var job_buf: [256]u8 = undefined;
    const job = try std.fmt.bufPrint(&job_buf, ".zig-cache/tmp/{s}/job", .{tmp.sub_path});
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: Gate = .{ .pool = &pool };
    const zig = jobKey("o/r", "o/r/.github/workflows/ci.yml", "test (zig)");

    // A first run of `zig build test`, natively: its limit is 1 GB, and it is held near it, part of
    // it swapped out, so its working set reads 900 MB.
    gate.leave(true);
    gate.assigned(zig);
    try writeCgroup(tmp.dir, "job", "max", 0, .{}, null);
    try std.testing.expectEqual(@as(?u32, 1024), gate.native(job));
    try writeCgroup(tmp.dir, "job", "max", 900 * mib, .{}, null);
    try tmp.dir.writeFile(io, .{
        .sub_path = "job/memory.events",
        .data = "low 0\nhigh 4180\nmax 0\noom 0\noom_kill 0\noom_group_kill 0\n",
    });
    gate.nativeDone();
    const throttled = gate.ended().?;
    try std.testing.expectEqual(@as(u32, 1024), throttled.estimate_mb);
    gate.leave(true);
    gate.assigned(zig);
    try std.testing.expectEqual(@as(?u32, 2 * 1024 + high_headroom_mb), gate.native(job));
    _ = gate.ended();

    // Over memory.high on page cache alone (a checkout's files), its working set within its
    // estimate: learned as it read.
    const checkout = jobKey("o/r", "o/r/.github/workflows/ci.yml", "checkout");
    gate.leave(true);
    gate.assigned(checkout);
    try writeCgroup(tmp.dir, "job", "max", 0, .{}, null);
    _ = gate.native(job);
    try writeCgroup(tmp.dir, "job", "max", 1100 * mib, .{ .inactive_file = 1000 * mib }, null);
    gate.nativeDone();
    try std.testing.expectEqual(@as(u32, 100), gate.ended().?.estimate_mb);
}

test "without the engine's cgroup nothing is learned, and every job reserves per_job_mb" {
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: Gate = .{ .pool = &pool };
    try std.testing.expect(gate.check() == null);
    gate.leave(true);
    gate.assigned(jobKey("o/r", "o/r/.github/workflows/ci.yml", "build"));
    pool.samplePeaks();
    const now_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    try std.testing.expectEqual(Reservation{ .jobs = 2, .mb = 2048 }, pool.reserved(now_ms, pool.polling + 1, true));
    try std.testing.expectEqual(@as(?Learned.Change, null), gate.ended());
    try std.testing.expectEqual(@as(usize, 0), pool.learned.len);
}

test "a pre-warm is let through on an idle machine whose pollers fill the gate, and a job after it counts it" {
    // The laptop's pool: 16 runners, 18 GB available, 1 GB per job, 1.5 GB floor.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 18404352 kB\n" });
    var path_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});
    var slots: [17]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gates: [16]Gate = undefined;
    for (&gates, 0..) |*g, i| {
        g.* = .{ .pool = &pool, .slot = i };
        try std.testing.expect(g.check() == null);
    }
    try std.testing.expectEqual(@as(u32, 16), pool.polling);
    // One more runner would not fit beside the 16 pollers' worst cases.
    var extra: Gate = .{ .pool = &pool, .slot = 16 };
    try std.testing.expect(extra.check() != null);
    // The warm, in the same slot, asks against what runs: nothing. Not counted as polling.
    var warm: Gate = .{ .pool = &pool, .slot = 16, .warm = true };
    try std.testing.expect(warm.check() == null);
    try std.testing.expectEqual(@as(u32, 16), pool.polling);
    warm.leave(true);
    warm.assigned(jobKey("", "", "zig-runner pre-warm"));
    // A poller handed a job while the warm runs: both reserved, and both marked overlapped.
    gates[0].leave(true);
    try std.testing.expect(slots[16].overlapped() and slots[0].overlapped());
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectEqual(Reservation{ .jobs = 17, .mb = 17 * 1024 }, pool.reserved(now_ms, pool.polling, true));
    // So a poller that asks again is held, the warm counted: 14 polling, itself, 2 running.
    gates[1].leave(false);
    try std.testing.expect(gates[1].check() != null);
    _ = warm.ended();
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), slots[16].started_ms);
}

test "a job that replayed steps from the cache is not learned from, and still frees its slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    try setEngine(tmp.dir, 600);
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(io, no_margin, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    pool.engine.dir = dir;
    var gate: Gate = .{ .pool = &pool };
    const zig = jobKey("o/r", "o/r/.github/workflows/ci.yml@refs/heads/main", "test (zig)");
    // A re-run of one commit: its steps replayed, 100 MB where a real run takes 1.6 GB.
    gate.leave(true);
    gate.assigned(zig);
    try setEngine(tmp.dir, 700);
    pool.samplePeaks();
    gate.replayed();
    try std.testing.expectEqual(@as(?Learned.Change, null), gate.ended());
    try std.testing.expectEqual(Admission.Slot{}, slots[0]);
    try std.testing.expectEqual(@as(?u32, null), pool.learned.estimate(zig));
    // The next run is real: learned, and not flagged by the replay before it.
    gate.leave(true);
    gate.assigned(zig);
    try setEngine(tmp.dir, 2300);
    pool.samplePeaks();
    try std.testing.expectEqual(@as(u32, 1600), gate.ended().?.estimate_mb);
}

test "runs beside other jobs are upper bounds: the most alone, else the least beside others" {
    var l: Learned = .{};
    // razorbill's burst: zig's first runs overlapped another zig job.
    try std.testing.expectEqual(@as(u32, 2970), l.record(1, 2970, false));
    // Only runs beside others: the least of them, which still bounds the job's own peak.
    try std.testing.expectEqual(@as(u32, 2970), l.record(1, 3170, false));
    try std.testing.expectEqual(@as(u32, 2600), l.record(1, 2600, false));
    // A run alone replaces them, lower or not, as far as the estimate falls at a run: an eighth.
    try std.testing.expectEqual(@as(u32, 2275), l.record(1, 1600, true));
    _ = settle(&l, 1, 1600);
    try std.testing.expectEqual(@as(u32, 1600), l.largest());
    // Later runs beside others do not raise it.
    try std.testing.expectEqual(@as(u32, 1600), l.record(1, 3100, false));
    try std.testing.expectEqual(@as(u32, 1700), l.record(1, 1700, true));
}

test "jobs that share the engine at any moment are each marked as overlapped" {
    var slots: [3]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, no_margin, &slots);
    var gates: [3]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    // Alone, until another starts beside it: both marked, and the mark stays after it ends.
    gates[0].leave(true);
    try std.testing.expect(!slots[0].overlapped());
    gates[1].leave(true);
    try std.testing.expect(slots[0].overlapped() and slots[1].overlapped());
    _ = gates[1].ended();
    try std.testing.expect(slots[0].overlapped());
    _ = gates[0].ended();
    // The next job on an idle engine runs alone; a runner ending a cycle with no job is no job.
    gates[1].leave(false);
    gates[2].leave(true);
    try std.testing.expect(!slots[2].overlapped());
    _ = gates[2].ended();

    // A native job is on no engine: a job starting beside it is alone there, and so is one it
    // started beside, once it is known to be native.
    gates[0].leave(true);
    gates[1].leave(true);
    _ = gates[1].native(null);
    try std.testing.expect(!slots[0].overlapped());
    gates[2].leave(true);
    try std.testing.expect(slots[0].overlapped() and slots[2].overlapped());
    _ = gates[2].ended();
    _ = gates[0].ended();
    // Until it goes to the engine after all (`backToEngine`): from then it shares it.
    gates[0].leave(true);
    try std.testing.expect(!slots[0].overlapped());
    gates[1].backToEngine();
    try std.testing.expect(slots[0].overlapped() and slots[1].overlapped());
}

test "a job is the same job on any ref, and another under another name or workflow" {
    const main = jobKey("o/r", "o/r/.github/workflows/ci.yml@refs/heads/main", "test (zig)");
    const pr = jobKey("o/r", "o/r/.github/workflows/ci.yml@refs/pull/7/merge", "test (zig)");
    try std.testing.expectEqual(main, pr);
    const leg = jobKey("o/r", "o/r/.github/workflows/ci.yml@refs/heads/main", "test (uv)");
    try std.testing.expect(main != leg);
    const other = jobKey("o/r", "o/r/.github/workflows/cd.yml@refs/heads/main", "test (zig)");
    try std.testing.expect(main != other);
    // Where one part ends matters: "ab" and "c" are not "a" and "bc".
    try std.testing.expect(jobKey("ab", "c", "") != jobKey("a", "bc", ""));
}

test "a native pool's runners are not counted against the engine's cap, a Dagger pool's are (#414)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    // razorbill's bench pool: the engine busy at 2.4 GB of its 4 GB (another pool's Dagger jobs),
    // 1696 MB under the cap, and six runners polling at 256 MB each.
    try setEngine(tmp.dir, 2400);
    const limits: Limits = .{ .per_job_mb = 256, .native_per_job_mb = 256, .min_available_mb = 0, .margin_percent = 0 };

    var native_slots: [7]Admission.Slot = undefined;
    var native_pool: Admission = .init(io, limits, &native_slots);
    native_pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    native_pool.engine.dir = dir;
    native_pool.native = true;
    var native_gates: [6]Gate = undefined;
    // 6 x 256 + 256 MB of headroom is 1792: over the 1696 free, if the pollers were the engine's.
    for (&native_gates, 0..) |*g, i| {
        g.* = .{ .pool = &native_pool, .slot = i };
        try std.testing.expect(g.check() == null);
    }
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectEqual(
        Reservation{ .jobs = 6, .mb = 6 * 256, .native_mb = 6 * 256 },
        native_pool.reserved(now_ms, 6, true),
    );
    // A job that goes back to the engine reserves there from then on.
    native_gates[0].leave(true);
    native_gates[0].assigned(burst_heavy);
    try std.testing.expect(native_gates[0].start() == .started);
    try std.testing.expectEqual(@as(?u32, null), native_gates[0].native(null));
    native_gates[0].backToEngine();
    const back = native_pool.reserved(now_ms, 0, true);
    try std.testing.expectEqual(Reservation{ .jobs = 1, .mb = 256, .native_mb = 0 }, back);

    // The same numbers on a Dagger pool: its runners poll for jobs that run in the engine.
    var slots: [7]Admission.Slot = undefined;
    var pool: Admission = .init(io, limits, &slots);
    pool.paths = native_pool.paths;
    pool.engine.dir = dir;
    var gates: [6]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    for (gates[0..5]) |*g| try std.testing.expect(g.check() == null);
    try std.testing.expect(gates[5].check().? == .engine);
}

/// A native pool of `slots.len` runners, as `burstPool`, with `n` heavy jobs named at once and
/// waiting for room, in the order of their slots.
fn waitingHeavy(gates: []Gate, n: usize) void {
    for (gates[0..n]) |*g| {
        g.leave(true);
        g.assigned(burst_heavy);
    }
}

test "a poller passes beside waiting heavy jobs when the first of them still has room, not when it would take it (#415)" {
    var slots: [8]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Three heavy jobs (2600 MB each) named and waiting; nothing runs. The floor is 1536 MB.
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    var gates: [8]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    waitingHeavy(&gates, 3);
    for (gates[0..3]) |*g| try std.testing.expect(slots[g.slot].waiting);
    // Before, the poller reserved all three: 1536 + 3 x 2600 + 256 = 9592 MB, over 6500, and held.
    // Now it reserves the first: 1536 + 2600 + 256 = 4392 MB, and polls; the two behind it do not
    // hold it.
    try std.testing.expect(gates[6].check() == null);
    // A light job named meanwhile starts beside them, with room for it and the first.
    gates[7].leave(true);
    gates[7].assigned(burst_light);
    try std.testing.expectEqual(@as(StartTag, .started), std.meta.activeTag(gates[7].start()));
    // The poller is still counted; the first of the line starts at its next look, with the room
    // that was kept for it: 1536 + 200 + 256 (the poller) + 2600 = 4592 MB of 6500.
    try std.testing.expectEqual(@as(StartTag, .started), std.meta.activeTag(gates[0].start()));
    try std.testing.expect(!slots[0].waiting and slots[1].waiting and slots[2].waiting);
}

test "a poller or a job that would take the room of the first in line is held, and the first starts as soon as it fits (#415)" {
    var slots: [8]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 4200 MB: the first heavy job fits alone (1536 + 2600 = 4136), not beside a poller (4392) or
    // a light job (4336).
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 4200);
    var gates: [8]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    waitingHeavy(&gates, 3);
    try std.testing.expect(gates[6].check().? == .memory);
    try std.testing.expect(!gates[6].claimed);
    gates[7].leave(true);
    gates[7].assigned(burst_light);
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[7].start()));
    try std.testing.expect(slots[7].waiting);
    // The second in line does not start either, whatever it asks.
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[1].start()));
    // The first fits and starts, with the others waiting and a light job behind it.
    try std.testing.expectEqual(@as(StartTag, .started), std.meta.activeTag(gates[0].start()));
    // The next in line is now the first, and it waits for the room of the one that runs.
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[1].start()));
    // A job that began waiting after the first one never delayed it: the light job is still
    // waiting for the heavy one to end, then for the second's room.
    try std.testing.expectEqual(@as(StartTag, .wait), std.meta.activeTag(gates[7].start()));
    // The machine has a little more by now (a held job needs the resume margin more to go).
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "meminfo", .data = "MemAvailable: 4608000 kB\n" });
    _ = gates[0].ended();
    try std.testing.expectEqual(@as(StartTag, .started), std.meta.activeTag(gates[1].start()));
}

test "nothing fits and nothing runs: the first in line is forced and a poller is let through (#415, #406)" {
    var slots: [4]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Under the floor: not even the first fits.
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 1000);
    var gates: [4]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    waitingHeavy(&gates, 2);
    // A job waits, so a poller is held: the job is the one forced.
    try std.testing.expect(gates[2].check().? == .memory);
    try std.testing.expect(gates[2].forced == null);
    try std.testing.expectEqual(@as(StartTag, .forced), std.meta.activeTag(gates[0].start()));
}

test "with nothing running or named, one poller is let through however little room there is (#406)" {
    var slots: [4]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 1000 MB available, 1536 MB floor: a poller can never pass on room.
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 1000);
    var gates: [4]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    try std.testing.expect(gates[0].check() == null);
    try std.testing.expect(gates[0].forced.? == .memory);
    try std.testing.expect(gates[0].claimed);
    // Only one: the others hold, as the rest of the pool would otherwise take jobs at once.
    try std.testing.expect(gates[1].check().? == .memory);
    try std.testing.expect(gates[1].forced == null);
    // Looking again changes nothing for the one that polls.
    try std.testing.expect(gates[0].check() == null);
    try std.testing.expectEqual(@as(u32, 1), pool.polling);
    // It takes a job: now something runs, and the others wait for it.
    gates[0].leave(true);
    try std.testing.expect(gates[1].check().? == .memory);
    gates[0].assigned(burst_light);
    try std.testing.expect(gates[1].check().? == .memory);
    _ = gates[0].ended();
    // It ended: nothing runs again, and the next one is let through.
    try std.testing.expect(gates[1].check() == null);
    try std.testing.expect(gates[1].forced != null);
}

test "pressure and swap holds are not overridden when nothing runs (#406)" {
    var slots: [2]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 8000);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "pressure",
        .data = "some avg10=50.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n",
    });
    var path_buf: [256]u8 = undefined;
    pool.paths.pressure = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/pressure", .{tmp.sub_path});
    var gate: Gate = .{ .pool = &pool, .slot = 0 };
    try std.testing.expect(gate.check().? == .pressure);
    try std.testing.expect(gate.forced == null);
}

// ---- Jobs expected to finish soon go ahead of one waiting for room (#415) ----

const burst_novel = jobKey("o/r", "o/r/.github/workflows/ci.yml", "docs");
const burst_long = jobKey("o/r", "o/r/.github/workflows/ci.yml", "e2e long");

fn setAvailable(dir: std.Io.Dir, mb: u64) !void {
    var buf: [64]u8 = undefined;
    try dir.writeFile(std.testing.io, .{
        .sub_path = "meminfo",
        .data = try std.fmt.bufPrint(&buf, "MemAvailable: {d} kB\n", .{mb * 1024}),
    });
}

/// The runner of `g` is handed a job named `key`, and asks to start it.
fn named(g: *Gate, key: u64) StartTag {
    g.leave(true);
    g.assigned(key);
    return std.meta.activeTag(g.start());
}

/// What razorbill's pool has learned of these names: memory (`burstPool`), and how long each ran.
fn learnRuns(pool: *Admission) void {
    pool.learned_native.recordRun(burst_heavy, 270 * std.time.ms_per_s);
    pool.learned_native.recordRun(burst_light, 5 * std.time.ms_per_s);
    // Short memory-wise, and not short in time or not timed at all.
    _ = pool.learned_native.record(burst_long, 200, true);
    pool.learned_native.recordRun(burst_long, 180 * std.time.ms_per_s);
    _ = pool.learned_native.record(burst_novel, 200, true);
}

test "short jobs start beside a heavy one waiting for room; it starts when the heavy one running ends (#415)" {
    var slots: [12]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 6500 MB of 1536 floor: a heavy job (2600) running, ramping, and a second one waiting
    // (1536 + 2600 + 2600 = 6736) cannot start; a short one beside the first can (4336).
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    learnRuns(&pool);
    var gates: [12]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    try std.testing.expectEqual(StartTag.started, named(&gates[0], burst_heavy));
    try std.testing.expectEqual(StartTag.wait, named(&gates[1], burst_heavy));
    // The seven-job e2e burst: each starts at once, ahead of the heavy job waiting.
    for (gates[2..9]) |*g| try std.testing.expectEqual(StartTag.started, named(g, burst_light));
    for (slots[2..9]) |s| try std.testing.expect(s.ahead and !s.waiting);
    try std.testing.expect(slots[1].waiting);
    // Two runners poll for more: they are not held for the waiting job's room either.
    try std.testing.expect(gates[9].check() == null);
    try std.testing.expect(gates[10].check() == null);
    // The heavy job running ends: the waiting one starts at its next look, with the short jobs
    // still running (they were learned to take seconds, and do not hold what it needs).
    _ = gates[0].ended();
    try setAvailable(tmp.dir, 7600);
    try std.testing.expectEqual(StartTag.started, std.meta.activeTag(gates[1].start()));
    try std.testing.expect(!slots[1].waiting and slots[2].ahead);
}

test "a job not learned or learned long waits behind the first in line, and so does a short one with no room (#415)" {
    var slots: [12]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    learnRuns(&pool);
    var gates: [12]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    _ = named(&gates[0], burst_heavy);
    _ = named(&gates[1], burst_heavy);
    // Memory for each is there; the name never ran (so unknown, long), or ran for 180 s.
    try std.testing.expectEqual(StartTag.wait, named(&gates[2], burst_novel));
    try std.testing.expectEqual(StartTag.wait, named(&gates[3], burst_long));
    try std.testing.expect(slots[2].waiting and !slots[2].ahead and slots[3].waiting);
    // A short one starts beside them, and the first in line is still the first.
    try std.testing.expectEqual(StartTag.started, named(&gates[4], burst_light));
    // A short job that takes what is left of the room waits: 4336 + 200 + 200 x 10 > 6500.
    try setAvailable(tmp.dir, 4500);
    try std.testing.expectEqual(StartTag.wait, named(&gates[5], burst_light));
    try std.testing.expectEqual(@as(?*const Admission.Slot, &slots[1]), pool.head(std.Io.Clock.awake.now(std.testing.io).toMilliseconds()));
}

test "no short job goes ahead once the first in line would fit without the ones ahead: a stream cannot starve it (#415)" {
    var slots: [12]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 5200);
    learnRuns(&pool);
    var gates: [12]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    // A job of a name not timed runs (not ahead of anything), then the heavy one and the one
    // waiting for it; four short jobs go ahead.
    try std.testing.expectEqual(StartTag.started, named(&gates[6], burst_novel));
    try std.testing.expectEqual(StartTag.started, named(&gates[0], burst_heavy));
    try std.testing.expectEqual(StartTag.wait, named(&gates[1], burst_heavy));
    for (gates[2..6]) |*g| try std.testing.expectEqual(StartTag.started, named(g, burst_light));
    // The heavy job ends. The first in line needs 1536 + 200 + 4 x 200 + 2600 = 5136 MB and has
    // 4700, so it waits for the short jobs; without them it would fit (4336, and 256 more to
    // resume), so no more go before it: a stream of short jobs arrives and waits, each time one
    // of them ends.
    _ = gates[0].ended();
    try setAvailable(tmp.dir, 4700);
    try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[1].start()));
    for (0..4) |i| {
        try std.testing.expectEqual(StartTag.wait, named(&gates[7 + i], burst_light));
        try std.testing.expect(!slots[7 + i].ahead);
        if (i < 3) try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[1].start()));
        _ = gates[2 + i].ended();
    }
    // The last one ended: the first in line starts, ahead of the stream waiting behind it.
    try std.testing.expectEqual(StartTag.started, std.meta.activeTag(gates[1].start()));
    for (slots[7..11]) |s| try std.testing.expect(s.waiting);
}

test "with only jobs that went ahead running, the first in line is forced when they end, not kept waiting (#415, #386)" {
    var slots: [6]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    learnRuns(&pool);
    var gates: [6]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    _ = named(&gates[0], burst_heavy);
    _ = named(&gates[1], burst_heavy);
    try std.testing.expectEqual(StartTag.started, named(&gates[2], burst_light));
    _ = gates[0].ended();
    // The first in line does not fit (4136 needed), a short job would. Only the short job runs.
    try setAvailable(tmp.dir, 3000);
    try std.testing.expectEqual(StartTag.wait, named(&gates[3], burst_light));
    try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[1].start()));
    _ = gates[2].ended();
    try std.testing.expectEqual(StartTag.forced, std.meta.activeTag(gates[1].start()));
    try std.testing.expect(!slots[1].waiting);
}

test "a job learned short that runs long delays the first in line by that run, once, and is learned long (#415)" {
    var slots: [12]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    learnRuns(&pool);
    var gates: [12]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    // A job that is not short runs besides, so the first in line waits for more than the short one.
    try std.testing.expectEqual(StartTag.started, named(&gates[4], burst_novel));
    _ = named(&gates[0], burst_heavy);
    _ = named(&gates[1], burst_heavy);
    try std.testing.expectEqual(StartTag.started, named(&gates[2], burst_light));
    try std.testing.expectEqual(@as(?u32, 5 * std.time.ms_per_s), pool.runMs(burst_light));
    // It runs for ten minutes (it was 5 s each time before). The heavy job ends, and the machine
    // has what the first in line needs and not what the long job holds.
    const ten_minutes: i64 = 10 * 60 * std.time.ms_per_s;
    slots[2].started_ms -= ten_minutes;
    _ = gates[0].ended();
    try setAvailable(tmp.dir, 4100);
    try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[1].start()));
    // No more go ahead on the word of its learned time while it overruns.
    try std.testing.expectEqual(StartTag.wait, named(&gates[3], burst_light));
    try std.testing.expect(!slots[3].ahead);
    // It ends: the first in line starts, delayed by that run and no more, and the run is learned.
    slots[2].base_mb = 0;
    slots[2].peak_mb = 100;
    _ = gates[2].ended();
    try setAvailable(tmp.dir, 4700);
    try std.testing.expectEqual(StartTag.started, std.meta.activeTag(gates[1].start()));
    try std.testing.expect(pool.runMs(burst_light).? >= ten_minutes - 1000);
    try std.testing.expect(pool.runMs(burst_light).? > short_run_ms);
}

test "a poller is held while the pool's runners are half taken by waiting jobs (#415)" {
    var slots: [8]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    learnRuns(&pool);
    var gates: [8]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    _ = named(&gates[0], burst_heavy);
    // Four jobs wait (the first heavy, three not short): half the runners.
    _ = named(&gates[1], burst_heavy);
    for (gates[2..4]) |*g| _ = named(g, burst_novel);
    try std.testing.expect(gates[7].check() == null);
    gates[7].leave(false);
    _ = named(&gates[4], burst_novel);
    try std.testing.expect(gates[7].check().? == .memory);
}

/// Where the fixtures of a pool that keeps its estimates (#407) are: meminfo, machine-id and
/// hostname files and the gate's own file, all in `tmp`.
const KeptFixture = struct {
    meminfo: [256]u8 = undefined,
    machine_id: [256]u8 = undefined,
    hostname: [256]u8 = undefined,
    file: [256]u8 = undefined,
    sub_path: []const u8,

    fn path(f: *KeptFixture, buf: []u8, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/{s}", .{ f.sub_path, name }) catch "";
    }

    /// A pool on the machine `machine` with `mem_mb` of memory.
    fn pool(
        f: *KeptFixture,
        tmp: std.Io.Dir,
        slots: []Admission.Slot,
        machine: []const u8,
        mem_mb: u64,
        native: bool,
    ) !Admission {
        const io = std.testing.io;
        var text: [128]u8 = undefined;
        try tmp.writeFile(io, .{
            .sub_path = "meminfo",
            .data = try std.fmt.bufPrint(&text, "MemTotal: {d} kB\nMemAvailable: {d} kB\n", .{ mem_mb * 1024, mem_mb * 512 }),
        });
        try tmp.writeFile(io, .{ .sub_path = "machine-id", .data = machine });
        var p: Admission = .init(io, no_margin, slots);
        p.paths = .{
            .meminfo = f.path(&f.meminfo, "meminfo"),
            .pressure = "/nonexistent",
            .machine_id = f.path(&f.machine_id, "machine-id"),
            .hostname = "/nonexistent",
        };
        p.native = native;
        return p;
    }

    fn stateFile(f: *KeptFixture) []const u8 {
        return f.path(&f.file, "memory-gate");
    }
};

fn expectSameLearned(want: *const Learned, got: *const Learned) !void {
    try std.testing.expectEqual(want.len, got.len);
    try std.testing.expectEqual(want.tick, got.tick);
    for (want.entries[0..want.len], got.entries[0..got.len]) |w, g| {
        try std.testing.expectEqual(w.key, g.key);
        try std.testing.expectEqual(w.used, g.used);
        for ([_][2]*const Learned.Runs{ .{ &w.alone, &g.alone }, .{ &w.beside, &g.beside }, .{ &w.ran, &g.ran } }) |r| {
            try std.testing.expectEqual(r[0].n, r[1].n);
            try std.testing.expectEqual(r[0].next, r[1].next);
            try std.testing.expectEqualSlices(u32, r[0].slice(), r[1].slice());
        }
        try std.testing.expectEqual(w.estimate(), g.estimate());
    }
}

test "a restart keeps what jobs took, natively and on the engine, in the order they were used (#407)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fix: KeptFixture = .{ .sub_path = &tmp.sub_path };
    var slots: [2]Admission.Slot = undefined;
    var first = try fix.pool(tmp.dir, &slots, "abc123\n", 8000, true);
    try std.testing.expectEqual(Restore.absent, first.restore(fix.stateFile()));
    // Seven runs of one name (the last five count), a name seen beside others, and a native one.
    for ([_]u32{ 900, 1200, 600, 2600, 700, 800, 650 }) |mb| _ = first.learned_native.record(burst_heavy, mb, true);
    _ = first.learned.record(burst_light, 300, false);
    _ = first.learned.record(burst_heavy, 1600, true);
    // How long they ran: the longest of the last five counts, 270 s.
    for ([_]i64{ 90_000, 270_000, 4_000 }) |ms| first.learned_native.recordRun(burst_heavy, ms);
    first.learned.recordRun(burst_light, 2_500);
    // Used since: the light name is the one least recently used now.
    _ = first.learned.estimate(burst_heavy);
    first.persist.?.dirty = true;
    first.flush();
    try std.testing.expect(!first.persist.?.dirty);

    var second_slots: [2]Admission.Slot = undefined;
    var second = try fix.pool(tmp.dir, &second_slots, "abc123\n", 8000, true);
    try std.testing.expectEqual(Restore{ .loaded = 3 }, second.restore(fix.stateFile()));
    try expectSameLearned(&first.learned, &second.learned);
    try expectSameLearned(&first.learned_native, &second.learned_native);
    // The estimate that reserves: the most of the last five runs, 2600.
    try std.testing.expectEqual(@as(?u32, 2600), second.learned_native.estimate(burst_heavy));
    try std.testing.expectEqual(@as(u32, 2600), second.nativeEstimate(burst_heavy));
    try std.testing.expectEqual(@as(?u32, 270_000), second.runMs(burst_heavy));
    try std.testing.expectEqual(@as(?u32, 2_500), second.runMs(burst_light));
    // Least recently used goes first when the table is full, as before the restart.
    for (0..Learned.capacity - 1) |i| _ = second.learned.record(i, 100, true);
    try std.testing.expectEqual(@as(?u32, null), second.learned.estimate(burst_light));
    try std.testing.expect(second.learned.estimate(burst_heavy) != null);

    // A job's end marks the estimates changed, and the next write has them.
    var third_slots: [2]Admission.Slot = undefined;
    var third = try fix.pool(tmp.dir, &third_slots, "abc123\n", 8000, true);
    _ = third.restore(fix.stateFile());
    var gate: Gate = .{ .pool = &third, .slot = 0 };
    gate.leave(true);
    gate.assigned(burst_light);
    third.slots[0].base_mb = 0;
    third.slots[0].peak_mb = 500;
    third.slots[0].waiting = false;
    third.slots[0].started_ms -= 3_000;
    try std.testing.expect(!third.persist.?.dirty);
    _ = gate.ended();
    try std.testing.expect(third.persist.?.dirty);
    // The first write after a start goes ahead: `written_ms` is still its start value (v0.28.0
    // overflowed here and the runner panicked at its first job's end).
    third.persistNow(false);
    try std.testing.expect(!third.persist.?.dirty);
    third.persist.?.dirty = true;
    // Written at most every `min_interval_ms`; the pool's end writes the rest.
    third.persist.?.written_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    third.persistNow(false);
    try std.testing.expect(third.persist.?.dirty);
    third.flush();
    try std.testing.expect(!third.persist.?.dirty);
    var fourth_slots: [2]Admission.Slot = undefined;
    var fourth = try fix.pool(tmp.dir, &fourth_slots, "abc123\n", 8000, true);
    try std.testing.expectEqual(Restore{ .loaded = 3 }, fourth.restore(fix.stateFile()));
    try std.testing.expectEqual(@as(?u32, 500), fourth.learned.estimate(burst_light));
    // The job's run was learned too: at least the 3 s it was moved back by.
    try std.testing.expect(fourth.learned.longest(burst_light).? >= 3_000);
    try std.testing.expect(fourth.learned.longest(burst_light).? < 30_000);
}

/// One job of `key` that ran natively for `ms`, peaking at `mb`, through the gate as the loop
/// drives it (`leave`, `assigned`, `native`, `ended`).
fn runJob(g: *Gate, key: u64, mb: u64, ms: i64, refused: bool) ?Learned.Change {
    g.leave(true);
    g.assigned(key);
    _ = g.native("/cg");
    const s = &g.pool.slots[g.slot];
    s.base_mb = 0;
    s.peak_mb = mb;
    s.waiting = false;
    s.started_ms -= ms;
    // The loop's refusal (`trust.refusal`, or a `container:` it cannot run) comes after `assigned`.
    if (refused) g.replayed();
    return g.ended();
}

test "an untrusted job learns apart from the trusted job of its name, and a refused job learns nothing (#465)" {
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, no_margin, &slots);
    pool.native = true;
    var g: Gate = .{ .pool = &pool, .slot = 0 };
    const wf = "o/r/.github/workflows/ci.yml@refs/heads/main";
    const trusted = jobKeyIn(true, "o/r", wf, "test (zig)");
    const forged = jobKeyIn(false, "o/r", wf, "test (zig)");
    try std.testing.expect(trusted != forged);
    // The trusted scope is the key the gate always had, so a file kept before the scope existed
    // still holds the trusted job's entries.
    try std.testing.expectEqual(jobKey("o/r", wf, "test (zig)"), trusted);

    // (c) A trusted job learns as before.
    _ = runJob(&g, trusted, 2600, 270_000, false);
    try std.testing.expectEqual(@as(?u32, 2600), pool.learned_native.estimate(trusted));
    // `ended` measures on the clock, so a slow machine adds a millisecond or so to the run.
    const trusted_ms = pool.runMs(trusted).?;
    try std.testing.expect(trusted_ms >= 270_000 and trusted_ms < 271_000);

    // (a) Five tiny untrusted runs of the same name (the table keeps the last five) change
    // neither the trusted estimate nor its run time; they teach their own entry.
    for (0..5) |_| _ = runJob(&g, forged, 1, 2_000, false);
    try std.testing.expectEqual(@as(?u32, 2600), pool.learned_native.estimate(trusted));
    try std.testing.expectEqual(@as(?u32, trusted_ms), pool.runMs(trusted));
    try std.testing.expectEqual(@as(u32, 2600), pool.nativeEstimate(trusted));
    try std.testing.expectEqual(@as(?u32, Learned.min_mb), pool.learned_native.estimate(forged));
    try std.testing.expect(pool.runMs(forged).? < 60_000);

    // (b) A refused job records nothing, under any name, and its reservation is released.
    const refused = jobKeyIn(true, "o/r", wf, "refused");
    const before = pool.learned_native.len;
    try std.testing.expect(runJob(&g, refused, 5000, 90_000, true) == null);
    try std.testing.expectEqual(before, pool.learned_native.len);
    try std.testing.expectEqual(@as(?u32, null), pool.learned_native.estimate(refused));
    try std.testing.expectEqual(@as(?u32, null), pool.runMs(refused));
    try std.testing.expect(!pool.slots[0].running() and !pool.slots[0].waiting);
    const r = pool.reserved(std.Io.Clock.awake.now(pool.io).toMilliseconds(), 0, true);
    try std.testing.expectEqual(@as(u32, 0), r.jobs);
    try std.testing.expectEqual(@as(u64, 0), r.mb);
}

test "a file kept before job keys had a trust scope serves the trusted scope (#465)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fix: KeptFixture = .{ .sub_path = &tmp.sub_path };
    const wf = "o/r/.github/workflows/ci.yml";
    // The key as it was computed before the scope existed.
    var h: std.hash.Wyhash = .init(0);
    for ([_][]const u8{ "o/r", wf, "test (zig)" }) |part| {
        h.update(part);
        h.update(&.{0});
    }
    const old_key = h.final();
    var slots: [2]Admission.Slot = undefined;
    var writer = try fix.pool(tmp.dir, &slots, "abc123\n", 8000, true);
    _ = writer.restore(fix.stateFile());
    _ = writer.learned_native.record(old_key, 2600, true);
    writer.persist.?.dirty = true;
    writer.flush();
    var read_slots: [2]Admission.Slot = undefined;
    var reader = try fix.pool(tmp.dir, &read_slots, "abc123\n", 8000, true);
    try std.testing.expectEqual(Restore{ .loaded = 1 }, reader.restore(fix.stateFile()));
    try std.testing.expectEqual(@as(?u32, 2600), reader.learned_native.estimate(jobKeyIn(true, "o/r", wf, "test (zig)")));
    try std.testing.expectEqual(@as(?u32, null), reader.learned_native.estimate(jobKeyIn(false, "o/r", wf, "test (zig)")));
}

test "a file from another machine, memory, backend or format, or a damaged one, is not used (#407)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var fix: KeptFixture = .{ .sub_path = &tmp.sub_path };
    var slots: [2]Admission.Slot = undefined;
    var writer = try fix.pool(tmp.dir, &slots, "abc123\n", 8000, true);
    _ = writer.restore(fix.stateFile());
    _ = writer.learned_native.record(burst_heavy, 2600, true);
    writer.persist.?.dirty = true;
    writer.flush();
    var good: [file_max_bytes]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io, fix.stateFile(), &good);
    try std.testing.expect(std.mem.startsWith(u8, text, "zig-runner memory gate v3\nmachine abc123\nmemory_mb 8000\nbackend native\ne native "));

    const Case = struct { machine: []const u8, mem_mb: u64, native: bool, why: []const u8 };
    const cases = [_]Case{
        .{ .machine = "other", .mem_mb = 8000, .native = true, .why = "it was written on another machine" },
        .{ .machine = "abc123", .mem_mb = 16000, .native = true, .why = "the machine's memory is not what it was" },
        .{ .machine = "abc123", .mem_mb = 8000, .native = false, .why = "it was written by another backend" },
    };
    for (cases) |case| {
        var s: [2]Admission.Slot = undefined;
        var reader = try fix.pool(tmp.dir, &s, case.machine, case.mem_mb, case.native);
        const got = reader.restore(fix.stateFile());
        try std.testing.expectEqualStrings(case.why, got.ignored);
        try std.testing.expectEqual(@as(usize, 0), reader.learned_native.len + reader.learned.len);
    }
    // A little less memory after a boot is the same machine.
    var s: [2]Admission.Slot = undefined;
    var again = try fix.pool(tmp.dir, &s, "abc123\n", 7900, true);
    try std.testing.expectEqual(Restore{ .loaded = 1 }, again.restore(fix.stateFile()));

    const bad = [_]struct { []const u8, []const u8 }{
        // The last format, without the run times: not used, and warned of.
        .{ "zig-runner memory gate v1\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 1 1 5 B 0 0\n", "it is in another format version" },
        .{ "", "it is not a memory gate file, or is damaged" },
        // A run time over what is kept, and an entry without the run times.
        .{ "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 0 0 B 0 0 R 1 1 1073741825\n", "it is not a memory gate file, or is damaged" },
        .{ "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 0 0 B 0 0\n", "it is not a memory gate file, or is damaged" },
        .{ "not a gate file at all\n", "it is not a memory gate file, or is damaged" },
        .{ "zig-runner memory gate v2\nmachine abc123\n", "it is not a memory gate file, or is damaged" },
        .{ text[0 .. text.len - 9], "it is not a memory gate file, or is damaged" },
        .{ "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\ne native zz 1 A 0 0 B 0 0 R 0 0\n", "it is not a memory gate file, or is damaged" },
        .{ "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 6 0 B 0 0 R 0 0\n", "it is not a memory gate file, or is damaged" },
        .{ "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 1 0 1 B 0 0 R 0 0\n", "it is not a memory gate file, or is damaged" },
        .{ "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 1 1 5 B 0 0 R 0 0\ne native 0000000000000001 2 A 1 1 5 B 0 0 R 0 0\n", "it is not a memory gate file, or is damaged" },
        .{ "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 1 1 99999999999 B 0 0 R 0 0\n", "it is not a memory gate file, or is damaged" },
    };
    for (bad) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "memory-gate", .data = case[0] });
        var s2: [2]Admission.Slot = undefined;
        var reader = try fix.pool(tmp.dir, &s2, "abc123\n", 8000, true);
        const got = reader.restore(fix.stateFile());
        try std.testing.expectEqualStrings(case[1], got.ignored);
        // Nothing of a damaged file is kept, and the next write replaces it.
        try std.testing.expectEqual(@as(usize, 0), reader.learned_native.len);
        reader.persist.?.dirty = true;
        reader.flush();
        var s3: [2]Admission.Slot = undefined;
        var next = try fix.pool(tmp.dir, &s3, "abc123\n", 8000, true);
        try std.testing.expectEqual(Restore{ .loaded = 0 }, next.restore(fix.stateFile()));
    }
}

test "an atomic write leaves the old file or the whole new one, never half, and no temp file (#407)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/state/memory-gate", .{dir});
    // The directory is made, the file is whole.
    try writeFileAtomic(io, path, "old");
    var read_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("old", try std.Io.Dir.cwd().readFile(io, path, &read_buf));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "state/memory-gate.tmp", .{}));
    try writeFileAtomic(io, path, "new and longer");
    try std.testing.expectEqualStrings("new and longer", try std.Io.Dir.cwd().readFile(io, path, &read_buf));
    try writeFileAtomic(io, path, "short");
    try std.testing.expectEqualStrings("short", try std.Io.Dir.cwd().readFile(io, path, &read_buf));

    // The rename fails (the target is a directory that is not empty): the old thing is as it was,
    // and the temp file is gone.
    try tmp.dir.createDirPath(io, "state/blocked/inside");
    var blocked_buf: [256]u8 = undefined;
    const blocked = try std.fmt.bufPrint(&blocked_buf, "{s}/state/blocked", .{dir});
    try std.testing.expect(std.meta.isError(writeFileAtomic(io, blocked, "whole")));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "state/blocked.tmp", .{}));
    try std.testing.expect((try tmp.dir.statFile(io, "state/blocked/inside", .{})).kind == .directory);

    // The temp file cannot be made (a directory is in its place): the old file stands.
    try tmp.dir.createDirPath(io, "state/memory-gate.tmp");
    try std.testing.expect(std.meta.isError(writeFileAtomic(io, path, "lost")));
    try std.testing.expectEqualStrings("short", try std.Io.Dir.cwd().readFile(io, path, &read_buf));
}

test "a failed write is warned of once and tried again, and the estimates stay in memory (#407)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fix: KeptFixture = .{ .sub_path = &tmp.sub_path };
    var slots: [2]Admission.Slot = undefined;
    var pool = try fix.pool(tmp.dir, &slots, "abc123\n", 8000, true);
    _ = pool.restore(fix.stateFile());
    // Something is in the way of the temp file.
    try tmp.dir.createDirPath(std.testing.io, "memory-gate.tmp");
    _ = pool.learned_native.record(burst_heavy, 2600, true);
    pool.persist.?.dirty = true;
    pool.flush();
    try std.testing.expect(pool.persist.?.dirty);
    try std.testing.expect(pool.persist.?.warned);
    try std.testing.expectEqual(@as(?u32, 2600), pool.learned_native.estimate(burst_heavy));
    try tmp.dir.deleteDir(std.testing.io, "memory-gate.tmp");
    pool.flush();
    try std.testing.expect(!pool.persist.?.dirty);
    try std.testing.expect(!pool.persist.?.warned);
}

/// A pool with `MemTotal` of `total_mb`, for what one job needs against it (#406).
fn fitPool(tmp: std.Io.Dir, sub_path: []const u8, slots: []Admission.Slot, total_mb: u64, limits: Limits) !Admission {
    const Fix = struct {
        var buf: [256]u8 = undefined;
    };
    var text: [64]u8 = undefined;
    try tmp.writeFile(std.testing.io, .{
        .sub_path = "meminfo",
        .data = try std.fmt.bufPrint(&text, "MemTotal: {d} kB\nMemAvailable: {d} kB\n", .{ total_mb * 1024, total_mb * 1024 }),
    });
    var pool: Admission = .init(std.testing.io, limits, slots);
    pool.paths = .{
        .meminfo = try std.fmt.bufPrint(&Fix.buf, ".zig-cache/tmp/{s}/meminfo", .{sub_path}),
        .pressure = "/nonexistent",
        .self_cgroup = "/nonexistent",
    };
    return pool;
}

test "a reservation that can never fit is named at start, with the setting and the numbers (#406)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var slots: [2]Admission.Slot = undefined;
    // The laptop benchmark: RUNNER_NATIVE_MEM_PER_JOB_MB=24000 on a machine with 18.6 GB.
    var pool = try fitPool(tmp.dir, &tmp.sub_path, &slots, 19000, .{ .native_per_job_mb = 24000 });
    pool.native = true;
    const bad = pool.misfit().?;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "RUNNER_NATIVE_MEM_PER_JOB_MB=24000 plus RUNNER_MIN_MEM_AVAILABLE_MB=1536 need 25536 MB " ++
            "for one job, but the machine's memory is 19000 MB: no job could ever start, and the " ++
            "memory gate would hold every runner for ever. Lower them, or turn the gate off with " ++
            "RUNNER_ADMISSION=false",
        try std.fmt.bufPrint(&buf, "{f}", .{bad}),
    );
    // The floor alone can be the setting that does not fit.
    var floor = try fitPool(tmp.dir, &tmp.sub_path, &slots, 4000, .{ .min_available_mb = 4000, .native_per_job_mb = 256 });
    floor.native = true;
    try std.testing.expectEqualStrings("RUNNER_MIN_MEM_AVAILABLE_MB", floor.misfit().?.floor_setting);
    // The Dagger pool's setting.
    var dagger = try fitPool(tmp.dir, &tmp.sub_path, &slots, 2000, .{});
    try std.testing.expectEqualStrings("RUNNER_MEM_PER_JOB_MB", dagger.misfit().?.setting);
    // The defaults fit anywhere that runs jobs at all, and the gate off (0) never is a misfit.
    var fits = try fitPool(tmp.dir, &tmp.sub_path, &slots, 8000, .{});
    try std.testing.expectEqual(@as(?Misfit, null), fits.misfit());
    fits.native = true;
    try std.testing.expectEqual(@as(?Misfit, null), fits.misfit());
    var off = try fitPool(tmp.dir, &tmp.sub_path, &slots, 100, .{ .min_available_mb = 0, .per_job_mb = 0, .native_per_job_mb = 0 });
    try std.testing.expectEqual(@as(?Misfit, null), off.misfit());
}

test "the cgroup limit the runner runs under, and the engine's cap, are compared too (#406)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var slots: [2]Admission.Slot = undefined;
    var pool = try fitPool(tmp.dir, &tmp.sub_path, &slots, 8000, .{ .per_job_mb = 1600, .native_per_job_mb = 1600 });
    var root_buf: [256]u8 = undefined;
    var own_buf: [256]u8 = undefined;
    var self_buf: [256]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}/cg", .{tmp.sub_path});
    // A service with MemoryMax=2G: 1600 + 1536 MB do not fit in 2048.
    try tmp.dir.createDirPath(io, "cg/system.slice/runner.service");
    try tmp.dir.writeFile(io, .{ .sub_path = "cg/system.slice/memory.max", .data = "2147483648\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cg/system.slice/runner.service/memory.max", .data = "max\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "self-cgroup", .data = "0::/system.slice/runner.service\n" });
    pool.paths.cgroup_root = root;
    pool.paths.self_cgroup = try std.fmt.bufPrint(&self_buf, ".zig-cache/tmp/{s}/self-cgroup", .{tmp.sub_path});
    pool.native = true;
    const bad = pool.misfit().?;
    try std.testing.expectEqualStrings("the memory limit the runner runs under is", bad.against);
    try std.testing.expectEqual(@as(u64, 2048), bad.limit_mb);
    // No cap above it: the machine's 8000 MB it is.
    try tmp.dir.writeFile(io, .{ .sub_path = "cg/system.slice/memory.max", .data = "max\n" });
    try std.testing.expectEqual(@as(?Misfit, null), pool.misfit());

    // On the engine, one job and the headroom must fit under the engine's cap, 4096 MB.
    pool.native = false;
    pool.limits.per_job_mb = 4000;
    pool.engine.dir = try std.fmt.bufPrint(&own_buf, ".zig-cache/tmp/{s}/engine", .{tmp.sub_path});
    try setEngine(tmp.dir, 0);
    const engine_bad = pool.misfit().?;
    try std.testing.expectEqualStrings("the engine's memory cap is", engine_bad.against);
    try std.testing.expectEqual(@as(u64, 4096), engine_bad.limit_mb);
    try std.testing.expectEqualStrings("RUNNER_MIN_ENGINE_HEADROOM_MB", engine_bad.floor_setting);
    // A native job never runs in the engine: its cap is not the native pool's concern.
    pool.native = true;
    pool.limits.native_per_job_mb = 256;
    try std.testing.expectEqual(@as(?Misfit, null), pool.misfit());
}

// ---- The pools of a machine share one budget ----

const Shared = struct {
    tmp: std.testing.TmpDir,
    path_buf: [96]u8 = undefined,
    budget_path: []const u8 = "",
    proc_path: []const u8 = "",

    /// A machine with a fake /proc and a record file in a directory of its own.
    fn init(s: *Shared) !void {
        s.tmp = std.testing.tmpDir(.{});
        const name = s.tmp.sub_path;
        s.budget_path = try std.fmt.bufPrint(s.path_buf[0..48], ".zig-cache/tmp/{s}/budget", .{name});
        s.proc_path = try std.fmt.bufPrint(s.path_buf[48..], ".zig-cache/tmp/{s}/proc", .{name});
        try s.tmp.dir.createDirPath(std.testing.io, "proc");
    }

    fn deinit(s: *Shared) void {
        s.tmp.cleanup();
    }

    /// A process in the fake /proc that started at `start` ticks; the stat line has a command name
    /// with a space and a bracket, which is where parsing goes wrong.
    fn process(s: *Shared, pid: i32, start: u64) !void {
        var dir: [32]u8 = undefined;
        var text: [160]u8 = undefined;
        try s.tmp.dir.createDirPath(std.testing.io, try std.fmt.bufPrint(&dir, "proc/{d}", .{pid}));
        try s.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = try std.fmt.bufPrint(&dir, "proc/{d}/stat", .{pid}),
            .data = try std.fmt.bufPrint(
                &text,
                "{d} (zig run) ner) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 {d} 0 0\n",
                .{ pid, start },
            ),
        });
    }

    fn available(s: *Shared, mb: u64) !void {
        var buf: [64]u8 = undefined;
        try s.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "meminfo",
            .data = try std.fmt.bufPrint(&buf, "MemAvailable: {d} kB\n", .{mb * 1024}),
        });
    }

    /// A native pool `name` that is process `pid`, started at `start`, on this machine.
    fn pool(s: *Shared, name: []const u8, pid: i32, start: u64, slots: []Admission.Slot) !Admission {
        try s.process(pid, start);
        var a: Admission = .init(std.testing.io, .{}, slots);
        a.native = true;
        const meminfo = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/meminfo",
            .{s.tmp.sub_path},
        );
        a.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
        a.budget = .{
            .path = s.budget_path,
            .pool = name,
            .pid = pid,
            .start = start,
            .proc = s.proc_path,
        };
        return a;
    }

    fn free(a: *Admission) void {
        std.testing.allocator.free(a.paths.meminfo);
    }

    fn record(s: *Shared) ![]u8 {
        return s.tmp.dir.readFileAlloc(std.testing.io, "budget", std.testing.allocator, .limited(4096));
    }
};

/// The job in `slot` of `a` started now, reserving `mb`: handed out and past the gate.
fn startedJob(a: *Admission, slot: usize, mb: u32) void {
    a.mu.lockUncancelable(a.io);
    defer a.mu.unlock(a.io);
    a.slots[slot] = .{
        .started_ms = std.Io.Clock.awake.now(a.io).toMilliseconds(),
        .est_mb = mb,
        .native = true,
    };
    a.publish();
}

fn expectHeld(g: *Gate) !void {
    try std.testing.expect(g.check() != null);
}

test "another pool's reservation takes room from this one's gate, and is given back when its job ends" {
    var s: Shared = .{ .tmp = undefined };
    try s.init();
    defer s.deinit();
    var slots_a: [1]Admission.Slot = undefined;
    var slots_b: [1]Admission.Slot = undefined;
    var ci = try s.pool("ci", 100, 1000, &slots_a);
    defer Shared.free(&ci);
    var bench = try s.pool("bench", 200, 2000, &slots_b);
    defer Shared.free(&bench);
    var g: Gate = .{ .pool = &ci, .slot = 0 };
    var other: Gate = .{ .pool = &bench, .slot = 0 };
    // 1536 floor + 256 for the runner asking: 1792 is enough alone, 2792 is not.
    try s.available(2000);
    try std.testing.expect(g.check() == null);
    g.leave(false);
    startedJob(&bench, 0, 1000);
    const hold = g.check() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), hold.memory.reserved.jobs);
    try std.testing.expectEqual(@as(u64, 1256), hold.memory.reserved.mb);
    // The other pool's reservation is the machine's, not this engine's: its cap is untouched.
    try std.testing.expectEqual(hold.memory.reserved.mb, hold.memory.reserved.native_mb);
    // Idle here, and no room: without the other pool this poll would be forced through
    // (`idleFor`), but its job will free the room.
    try std.testing.expect(g.forced == null);
    // The job ends: its line goes at once, not at its expiry.
    _ = other.ended();
    try std.testing.expect(g.check() == null);
    try std.testing.expectEqual(@as(u64, 0), ci.peers.mb);
}

test "an idle pool's first job waits for another pool's reservation, and starts once it is given back" {
    var s: Shared = .{ .tmp = undefined };
    try s.init();
    defer s.deinit();
    var slots_a: [1]Admission.Slot = undefined;
    var slots_b: [1]Admission.Slot = undefined;
    var ci = try s.pool("ci", 100, 1000, &slots_a);
    defer Shared.free(&ci);
    var bench = try s.pool("bench", 200, 2000, &slots_b);
    defer Shared.free(&bench);
    var g: Gate = .{ .pool = &ci, .slot = 0 };
    var other: Gate = .{ .pool = &bench, .slot = 0 };
    // Room for one job beside the floor, and the other pool has just started one.
    try s.available(2000);
    startedJob(&bench, 0, 1000);
    // Alone in its pool, the job would be the first in line and start whatever the room; with
    // the other pool's job holding room it waits.
    try std.testing.expectEqual(StartTag.wait, named(&g, 0xc1));
    // That job ends and gives its room back: the first in line now goes, as before.
    _ = other.ended();
    try std.testing.expect(g.start() != .wait);
}

test "a pool does not count its own lines, and the record lists each job once" {
    var s: Shared = .{ .tmp = undefined };
    try s.init();
    defer s.deinit();
    var slots: [2]Admission.Slot = undefined;
    var ci = try s.pool("ci", 100, 1000, &slots);
    defer Shared.free(&ci);
    startedJob(&ci, 0, 500);
    startedJob(&ci, 1, 300);
    ci.refreshPeers();
    try std.testing.expectEqual(Peers{}, ci.peers);
    const text = try s.record();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, text, "zig-runner memory budget v1\nci 100 1000 0 500 "));
    // A restart of the pool is a new process: the old one's lines are another's, until it is gone.
    var again: Budget = ci.budget.?;
    again.pid = 101;
    again.start = 1001;
    try s.process(101, 1001);
    try std.testing.expectEqual(Peers{ .jobs = 2, .mb = 800 }, again.peers(std.testing.io, wallNow()));
}

fn wallNow() i64 {
    return std.Io.Clock.real.now(std.testing.io).toMilliseconds();
}

test "a line whose process is gone, that was reused, or that expired is not counted, and is pruned" {
    var s: Shared = .{ .tmp = undefined };
    try s.init();
    defer s.deinit();
    var slots: [1]Admission.Slot = undefined;
    var ci = try s.pool("ci", 100, 1000, &slots);
    defer Shared.free(&ci);
    try s.process(300, 3000); // alive
    try s.process(400, 4001); // the pid was reused: it started after the line's writer
    const now = wallNow();
    var text: [1024]u8 = undefined;
    const lines = try std.fmt.bufPrint(
        &text,
        "zig-runner memory budget v1\n" ++
            "live 300 3000 0 100 {[ok]d}\n" ++
            "gone 999 1 0 200 {[ok]d}\n" ++
            "reused 400 4000 0 400 {[ok]d}\n" ++
            "late 300 3000 1 800 {[old]d}\n" ++
            "far 300 3000 2 1600 {[far]d}\n" ++
            "torn 300 3000\n",
        .{ .ok = now + 60_000, .old = now - 1, .far = now + 10 * ramp_ms },
    );
    try s.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "budget", .data = lines });
    try std.testing.expectEqual(Peers{ .jobs = 1, .mb = 100 }, ci.budget.?.peers(std.testing.io, now));
    // The next write keeps the live line and drops the rest.
    startedJob(&ci, 0, 64);
    const kept = try s.record();
    defer std.testing.allocator.free(kept);
    try std.testing.expect(std.mem.indexOf(u8, kept, "live 300") != null);
    for ([_][]const u8{ "gone", "reused", "late", "far", "torn" }) |gone|
        try std.testing.expect(std.mem.indexOf(u8, kept, gone) == null);
}

test "a record that is missing or damaged leaves the gate as it was" {
    var s: Shared = .{ .tmp = undefined };
    try s.init();
    defer s.deinit();
    var slots: [1]Admission.Slot = undefined;
    var ci = try s.pool("ci", 100, 1000, &slots);
    defer Shared.free(&ci);
    var g: Gate = .{ .pool = &ci, .slot = 0 };
    try s.available(2000);
    try std.testing.expect(g.check() == null);
    g.leave(false);
    try std.testing.expectEqual(Peers{}, ci.peers);
    for ([_][]const u8{ "", "not a budget\nbench 200 2000 0 5000 99999999999999\n", "zig-runner memory budget v1\n\x00\xff\n" }) |data| {
        try s.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "budget", .data = data });
        try std.testing.expect(g.check() == null);
        g.leave(false);
    }
    // And a damaged file is replaced by the next write, not left to hold the pool's lines out.
    startedJob(&ci, 0, 64);
    const text = try s.record();
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "zig-runner memory budget v1\nci 100 1000 0 64 "));
}

test "a job that has started using memory is not counted twice, in the record or against another pool" {
    var s: Shared = .{ .tmp = undefined };
    try s.init();
    defer s.deinit();
    var slots_a: [1]Admission.Slot = undefined;
    var slots_b: [1]Admission.Slot = undefined;
    var ci = try s.pool("ci", 100, 1000, &slots_a);
    defer Shared.free(&ci);
    var bench = try s.pool("bench", 200, 2000, &slots_b);
    defer Shared.free(&bench);
    var g: Gate = .{ .pool = &ci, .slot = 0 };
    // bench's job started over `ramp_ms` ago: its memory is in MemAvailable (low now), so it is
    // not reserved on top of it, as in its own pool's gate.
    bench.slots[0] = .{
        .started_ms = std.Io.Clock.awake.now(bench.io).toMilliseconds() - ramp_ms - 1,
        .est_mb = 1000,
        .native = true,
    };
    bench.publish();
    try s.available(2000);
    try std.testing.expect(g.check() == null);
    try std.testing.expectEqual(Peers{}, ci.peers);
    // Within the ramp the line counts until the ramp is over: it expires with it.
    bench.slots[0].started_ms += 5_001;
    bench.publish();
    g.leave(false);
    try expectHeld(&g);
    try std.testing.expectEqual(@as(u32, 1), ci.peers.jobs);
    const text = try s.record();
    defer std.testing.allocator.free(text);
    var f = std.mem.tokenizeScalar(u8, text[std.mem.indexOfScalar(u8, text, '\n').? + 1 ..], ' ');
    for (0..5) |_| _ = f.next();
    const expiry = try std.fmt.parseInt(i64, std.mem.trimEnd(u8, f.next().?, "\n"), 10);
    try std.testing.expect(expiry > wallNow() and expiry <= wallNow() + 5_000);
}

test "a pool that stops takes its lines out, and a pool that never reserved leaves the file alone" {
    var s: Shared = .{ .tmp = undefined };
    try s.init();
    defer s.deinit();
    var slots_a: [1]Admission.Slot = undefined;
    var slots_b: [1]Admission.Slot = undefined;
    var ci = try s.pool("ci", 100, 1000, &slots_a);
    defer Shared.free(&ci);
    var bench = try s.pool("bench", 200, 2000, &slots_b);
    defer Shared.free(&bench);
    ci.publish();
    try std.testing.expectError(error.FileNotFound, s.tmp.dir.statFile(std.testing.io, "budget", .{}));
    startedJob(&bench, 0, 700);
    ci.refreshPeers();
    try std.testing.expectEqual(@as(u64, 700), ci.peers.mb);
    bench.release();
    ci.refreshPeers();
    try std.testing.expectEqual(Peers{}, ci.peers);
    const text = try s.record();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("zig-runner memory budget v1\n", text);
}

// ---- Sizing from published practice: margin, slow lowering, OOM kills ----

test "a learned size reserves its margin, rounded up, and the table keeps what was seen" {
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, .{}, &slots);
    try std.testing.expectEqual(@as(u32, 10), pool.limits.margin_percent);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    const zig = jobKey("o/r", "o/r/.github/workflows/ci.yml", "test (zig)");
    _ = pool.learned.record(zig, 1600, true);
    var gate: Gate = .{ .pool = &pool };
    gate.leave(true);
    gate.assigned(zig);
    // 1600 + 10 percent, reserved; 1600, recorded.
    try std.testing.expectEqual(@as(?u32, 1760), slots[0].est_mb);
    try std.testing.expectEqual(@as(?u32, 1600), pool.learned.estimate(zig));
    // The worst case an unknown job reserves is the margined largest, and never less than the floor.
    try std.testing.expectEqual(@as(u32, 1760), pool.worstCase(false));
    try std.testing.expectEqual(@as(u32, 1024), (Admission.init(std.testing.io, .{}, slots[1..]).worstCase(false)));
    // Rounded up: 1001 MB is 1102, not 1101.
    try std.testing.expectEqual(@as(u32, 1102), pool.margined(1001));
    try std.testing.expectEqual(@as(u32, 0), pool.margined(0));
    // A run is not recorded with the margin, so it is not compounded: the next run's record is
    // what it took, and the reservation again 10 percent over the table.
    _ = gate.ended();
    pool.limits.margin_percent = 0;
    gate.leave(true);
    gate.assigned(zig);
    try std.testing.expectEqual(@as(?u32, 1600), slots[0].est_mb);
    // The operator's numbers carry none: an unlearned job reserves per_job_mb as set.
    pool.limits.margin_percent = 15;
    try std.testing.expectEqual(@as(u32, 1024), pool.limits.per_job_mb);
    try std.testing.expectEqual(@as(u32, 1840), pool.margined(1600));
}

test "a native job learned reserves the margin too, and its memory.high follows the reservation" {
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, .{}, &slots);
    pool.native = true;
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    const zig = jobKey("o/r", "o/r/.github/workflows/ci.yml", "test (zig)");
    _ = pool.learned_native.record(zig, 1000, true);
    try std.testing.expectEqual(@as(u32, 1100), pool.nativeEstimate(zig));
    // A name not seen keeps the configured default.
    try std.testing.expectEqual(@as(u32, 256), pool.nativeEstimate(zig +% 1));
    var gate: Gate = .{ .pool = &pool };
    gate.leave(true);
    gate.assigned(zig);
    try std.testing.expectEqual(@as(?u32, nativeHighMb(1100)), gate.native(null) orelse nativeHighMb(1100));
    try std.testing.expectEqual(@as(?u32, 1100), slots[0].est_mb);
}

test "raised at once, lowered by an eighth a run: the estimate does not fall in a step" {
    var l: Learned = .{};
    try std.testing.expectEqual(@as(u32, 800), l.record(7, 800, true));
    // Higher than the estimate: it replaces it at once.
    try std.testing.expectEqual(@as(u32, 2000), l.record(7, 2000, true));
    for (0..4) |_| try std.testing.expectEqual(@as(u32, 2000), l.record(7, 500, true));
    // The 2000 leaves the last five; the estimate is 7/8 of itself, then 7/8 of that.
    try std.testing.expectEqual(@as(u32, 1750), l.record(7, 500, true));
    try std.testing.expectEqual(@as(u32, 1532), l.record(7, 500, true));
    // A rise during the fall is taken at once, and the fall starts again from there.
    try std.testing.expectEqual(@as(u32, 1900), l.record(7, 1900, true));
    try std.testing.expectEqual(@as(u32, 1900), l.record(7, 1900, true));
    // It ends at what the window says, and no lower.
    const runs = settle(&l, 7, 500);
    try std.testing.expect(runs >= 5 and runs < 40);
    try std.testing.expectEqual(@as(u32, 500), l.estimate(7).?);
    // The smallest size still falls, and stops at the window.
    try std.testing.expectEqual(@as(u32, 64), l.record(8, 64, true));
    try std.testing.expectEqual(@as(u32, 64), l.record(8, 64, true));
}

test "the held size is kept in the file, and a file from before it still loads as it was" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var fix: KeptFixture = .{ .sub_path = &tmp.sub_path };
    var slots: [2]Admission.Slot = undefined;
    var writer = try fix.pool(tmp.dir, &slots, "abc123\n", 8000, true);
    _ = writer.restore(fix.stateFile());
    _ = writer.learned_native.record(burst_heavy, 2600, true);
    for (0..5) |_| _ = writer.learned_native.record(burst_heavy, 300, true);
    // The heavy run left the window; 2275 is held, and kept.
    try std.testing.expectEqual(@as(?u32, 2275), writer.learned_native.estimate(burst_heavy));
    writer.persist.?.dirty = true;
    writer.flush();
    var s2: [2]Admission.Slot = undefined;
    var reader = try fix.pool(tmp.dir, &s2, "abc123\n", 8000, true);
    try std.testing.expectEqual(Restore{ .loaded = 1 }, reader.restore(fix.stateFile()));
    try std.testing.expectEqual(@as(?u32, 2275), reader.learned_native.estimate(burst_heavy));
    try std.testing.expectEqual(@as(u32, 2275), reader.learned_native.entries[0].held);

    // A v2 file, as v0.30.0 wrote it: loads, with nothing held, so it reserves what it did.
    try tmp.dir.writeFile(io, .{ .sub_path = "memory-gate", .data = "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\n" ++
        "e native 0000000000000001 1 A 2 2 2600 300 B 0 0 R 0 0\n" });
    var s3: [2]Admission.Slot = undefined;
    var old = try fix.pool(tmp.dir, &s3, "abc123\n", 8000, true);
    try std.testing.expectEqual(Restore{ .loaded = 1 }, old.restore(fix.stateFile()));
    try std.testing.expectEqual(@as(?u32, 2600), old.learned_native.estimate(1));
    try std.testing.expectEqual(@as(u32, 0), old.learned_native.entries[0].held);
    // It is rewritten as v3 at the next write, and then reads back the same.
    old.persist.?.dirty = true;
    old.flush();
    var buf: [file_max_bytes]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io, fix.stateFile(), &buf);
    try std.testing.expect(std.mem.startsWith(u8, text, "zig-runner memory gate v3\n"));
    try std.testing.expect(std.mem.endsWith(u8, text, " H 0\n"));

    // A v3 line without its held value, or with a v2 line's ending under v3, is damaged.
    const bad = [_][]const u8{
        "zig-runner memory gate v3\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 0 0 B 0 0 R 0 0\n",
        "zig-runner memory gate v3\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 0 0 B 0 0 R 0 0 H x\n",
        "zig-runner memory gate v3\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 0 0 B 0 0 R 0 0 H 1048577\n",
        "zig-runner memory gate v3\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 0 0 B 0 0 R 0 0 H 0 1\n",
        "zig-runner memory gate v2\nmachine abc123\nmemory_mb 8000\nbackend native\ne native 0000000000000001 1 A 0 0 B 0 0 R 0 0 H 0\n",
    };
    for (bad) |file| {
        try tmp.dir.writeFile(io, .{ .sub_path = "memory-gate", .data = file });
        var s4: [2]Admission.Slot = undefined;
        var r = try fix.pool(tmp.dir, &s4, "abc123\n", 8000, true);
        try std.testing.expectEqualStrings("it is not a memory gate file, or is damaged", r.restore(fix.stateFile()).ignored);
    }
}

/// A native job in a cgroup `job` under `tmp` that had `oom_kill` kills and read `working_mb` MB,
/// under a `memory.max` of `max`; `gate` is told of it, it is done, and the job ended.
fn killedJob(
    tmp: std.Io.Dir,
    sub_path: []const u8,
    gate: *Gate,
    key: u64,
    max: []const u8,
    working_mb: u64,
    oom_kill: u32,
) !?Learned.Change {
    var job_buf: [256]u8 = undefined;
    const job = try std.fmt.bufPrint(&job_buf, ".zig-cache/tmp/{s}/job", .{sub_path});
    gate.leave(true);
    gate.assigned(key);
    try writeCgroup(tmp, "job", max, 0, .{}, null);
    _ = gate.native(job);
    try writeCgroup(tmp, "job", max, working_mb * mib, .{}, null);
    var ev: [128]u8 = undefined;
    try tmp.writeFile(std.testing.io, .{
        .sub_path = "job/memory.events",
        .data = try std.fmt.bufPrint(&ev, "low 0\nhigh 0\nmax 3\noom 1\noom_kill {d}\noom_group_kill 0\n", .{oom_kill}),
    });
    gate.nativeDone();
    return gate.ended();
}

test "a native job killed for memory is learned at half as much again, up to what it may have" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "meminfo", .data = "MemTotal: 8192000 kB\n" });
    var mem_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(&mem_buf, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});
    var slots: [1]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, no_margin, &slots);
    pool.native = true;
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gate: Gate = .{ .pool = &pool };
    const zig = jobKey("o/r", "o/r/.github/workflows/ci.yml", "test (zig)");

    // Learned at 1000 and killed at its 1500 MB limit: the next run reserves 1500 (1000 x 1.5 is
    // 1500, and it was seen to take 1500), not the 1500 of a run cut short taken as its size.
    _ = pool.learned_native.record(zig, 1000, true);
    var change = (try killedJob(tmp.dir, &tmp.sub_path, &gate, zig, "1572864000", 1400, 1)).?;
    try std.testing.expectEqual(@as(u32, 1500), change.estimate_mb);
    try std.testing.expectEqual(@as(?u32, 1500), pool.learned_native.estimate(zig));

    // Killed again, at its limit of 1500: raised to what it may have, no more (1500 x 1.5 = 2250).
    // Seen at 1490, the cap is 1500.
    try std.testing.expectEqual(@as(?Learned.Change, null), try killedJob(tmp.dir, &tmp.sub_path, &gate, zig, "1572864000", 1490, 1));
    try std.testing.expectEqual(@as(?u32, 1500), pool.learned_native.estimate(zig));

    // Killed with a limit well above (a kill from the machine's memory): half as much again.
    change = (try killedJob(tmp.dir, &tmp.sub_path, &gate, zig, "max", 1500, 1)).?;
    try std.testing.expectEqual(@as(u32, 2250), change.estimate_mb);

    // The machine's memory caps it: 8000 MB.
    _ = pool.learned_native.record(zig, 6000, true);
    for (0..5) |_| _ = pool.learned_native.record(zig, 6000, true);
    change = (try killedJob(tmp.dir, &tmp.sub_path, &gate, zig, "max", 7000, 1)).?;
    try std.testing.expectEqual(@as(u32, 8000), change.estimate_mb);

    // A name never seen: its reservation, `native_per_job_mb`, and what it took, raised.
    const fresh = jobKey("o/r", "o/r/.github/workflows/ci.yml", "fresh");
    change = (try killedJob(tmp.dir, &tmp.sub_path, &gate, fresh, "max", 300, 2)).?;
    try std.testing.expectEqual(@as(u32, 450), change.estimate_mb);

    // No kill: learned as it was, as before.
    const calm = jobKey("o/r", "o/r/.github/workflows/ci.yml", "calm");
    change = (try killedJob(tmp.dir, &tmp.sub_path, &gate, calm, "max", 300, 0)).?;
    try std.testing.expectEqual(@as(u32, 300), change.estimate_mb);
}

test "a kill for memory holds big jobs back for a while when others run, and never when none does" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var slots: [4]Admission.Slot = undefined;
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 20000);
    var gates: [4]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    const now_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();

    // No kill yet: a heavy job starts beside a light one, with room for both.
    try std.testing.expectEqual(StartTag.started, named(&gates[0], burst_light));
    try std.testing.expectEqual(StartTag.started, named(&gates[1], burst_heavy));
    _ = gates[1].ended();

    // A job killed for memory: the light job beside it still runs.
    _ = try killedJob(tmp.dir, &tmp.sub_path, &gates[2], burst_novel, "max", 100, 1);
    try std.testing.expect(pool.cooldown_until_ms > now_ms);
    try std.testing.expect(pool.cooldown_until_ms <= now_ms + oom_cooldown_ms + 1000);

    // Another heavy job waits for the cooldown, for room it has; a light one is not held.
    gates[1].leave(true);
    gates[1].assigned(burst_heavy);
    const held = gates[1].start();
    try std.testing.expect(held == .wait and held.wait == .cooldown);
    try std.testing.expect(held.wait.cooldown.left_ms > 0 and held.wait.cooldown.left_ms <= oom_cooldown_ms);
    var text_buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text_buf);
    try held.wait.format(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "killed for memory") != null);
    try std.testing.expectEqual(StartTag.started, named(&gates[3], burst_light));
    _ = gates[3].ended();

    // The cooldown ends: it starts.
    pool.cooldown_until_ms = now_ms - 1;
    try std.testing.expectEqual(StartTag.started, std.meta.activeTag(gates[1].start()));
    _ = gates[1].ended();

    // In a cooldown with nothing else running, a big job starts at once: waiting would not help.
    _ = gates[0].ended();
    pool.cooldown_until_ms = now_ms + oom_cooldown_ms;
    try std.testing.expectEqual(StartTag.started, named(&gates[1], burst_heavy));
    // ... and so does the forced start of the first in line when there is no room either.
    _ = gates[1].ended();
    try setAvailable(tmp.dir, 100);
    try std.testing.expectEqual(StartTag.forced, named(&gates[1], burst_heavy));
    // With another running, a second one waits: for room, as before, and for the cooldown.
    gates[2].leave(true);
    gates[2].assigned(burst_heavy);
    try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[2].start()));
}

test "an image pull's downloads at once: the layers, the cores the other jobs leave, the cap, and the room at the gate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var mem_buf: [256]u8 = undefined;
    const meminfo = try std.fmt.bufPrint(&mem_buf, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});
    var slots: [12]Admission.Slot = undefined;
    for (&slots) |*s| s.* = .{};
    var pool: Admission = .init(io, .{ .min_available_mb = 1000, .margin_percent = 0 }, &slots);
    pool.paths = .{ .meminfo = meminfo, .pressure = "/nonexistent" };
    var gate: Gate = .{ .pool = &pool, .slot = 0 };
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 8388608 kB\n" });
    var why: []const u8 = "";
    // An idle machine: as many as there are layers, then the cap.
    try std.testing.expectEqual(@as(u32, 5), gate.fetchConcurrency(5, 12, 8, &why));
    try std.testing.expectEqualStrings("layers", why);
    try std.testing.expectEqual(@as(u32, 8), gate.fetchConcurrency(40, 12, 8, &why));
    try std.testing.expectEqualStrings("cap", why);
    // Nine other jobs running on 12 cores leave 3.
    for (slots[1..10]) |*s| s.started_ms = 1;
    try std.testing.expectEqual(@as(u32, 3), gate.fetchConcurrency(40, 12, 8, &why));
    try std.testing.expectEqualStrings("cores left by other jobs", why);
    // Every core taken: two still (a download waits on the network), never none.
    for (slots[10..]) |*s| s.started_ms = 1;
    try std.testing.expectEqual(@as(u32, 2), gate.fetchConcurrency(40, 4, 8, &why));
    // Little room: with 1010 MB available over a 1000 MB floor, 4 MB a download leaves two; with 1003,
    // one; with 2000, all eight.
    for (&slots) |*s| s.started_ms = std.math.minInt(i64);
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 2048000 kB\n" });
    try std.testing.expectEqual(@as(u32, 8), gate.fetchConcurrency(40, 12, 8, &why));
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 1034240 kB\n" });
    try std.testing.expectEqual(@as(u32, 2), gate.fetchConcurrency(40, 12, 8, &why));
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 1027072 kB\n" });
    try std.testing.expectEqual(@as(u32, 1), gate.fetchConcurrency(40, 12, 8, &why));
    try std.testing.expectEqualStrings("memory or pressure at the gate", why);
}

// ---- Job priority (#549) ----

test "priority: the job waiting longest is no longer first when a higher one waits; equal levels keep arrival order" {
    var slots: [6]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    var gates: [6]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    // One heavy job runs; three more come, low, normal, high, and wait for its room.
    try std.testing.expectEqual(StartTag.started, named(&gates[0], burst_heavy));
    for ([_]priority.Level{ priority.low, priority.normal, priority.high }, 1..) |level, i| {
        gates[i].leave(true);
        gates[i].assigned(burst_heavy);
        gates[i].prioritize(level);
        try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[i].start()));
    }
    const now_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    try std.testing.expectEqual(@as(?*const Admission.Slot, &slots[3]), pool.head(now_ms));
    // Room for one more heavy job: the low and normal ones that came first do not start, the high one does.
    _ = gates[0].ended();
    try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[1].start()));
    try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[2].start()));
    try std.testing.expectEqual(StartTag.started, std.meta.activeTag(gates[3].start()));
    // Then normal before low.
    _ = gates[3].ended();
    try std.testing.expectEqual(StartTag.wait, std.meta.activeTag(gates[1].start()));
    try std.testing.expectEqual(StartTag.started, std.meta.activeTag(gates[2].start()));
    _ = gates[2].ended();
    try std.testing.expectEqual(StartTag.started, std.meta.activeTag(gates[1].start()));
}

test "priority: with the default level everywhere the order is the arrival order, as before" {
    var slots: [4]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    var gates: [4]Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &pool, .slot = i };
    try std.testing.expectEqual(StartTag.started, named(&gates[0], burst_heavy));
    for (gates[1..]) |*g| try std.testing.expectEqual(StartTag.wait, named(g, burst_heavy));
    const now_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    try std.testing.expectEqual(@as(?*const Admission.Slot, &slots[1]), pool.head(now_ms));
}

test "priority: a low job waiting is passed by later high ones for at most the starvation bound" {
    const step: u32 = 1000;
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, .{ .priority = .{ .age_step_ms = step } }, &slots);
    // The low job came first, at time 0 (the awake clock is arbitrary; only differences count).
    const t0: i64 = 1_000_000;
    slots[0] = .{ .started_ms = t0, .waiting = true, .wait_seq = 1, .level = priority.low, .queued_ms = t0 };
    const bound = priority.starvationBoundMs(priority.low, step).?;
    // A fresh job of the highest level arrives every instant, as late and as high as can be: the
    // low job is ahead of it from the bound on, not before.
    var t: i64 = 0;
    while (t <= bound + 2 * step) : (t += step / 4) {
        slots[1] = .{ .started_ms = t0 + t, .waiting = true, .wait_seq = 2, .level = priority.max_level, .queued_ms = t0 + t };
        const low_first = pool.head(t0 + t) == &slots[0];
        try std.testing.expectEqual(t >= bound, low_first);
    }
    // And it is only ever passed by jobs that came after it while it ranks below the top: a job
    // of any level that came before it (lower `wait_seq`) stays ahead of it once both are at the top.
    slots[0].wait_seq = 3;
    slots[1] = .{ .started_ms = t0, .waiting = true, .wait_seq = 2, .level = priority.max_level, .queued_ms = t0 };
    try std.testing.expect(pool.head(t0 + 20 * step) == &slots[1]);
}

test "priority: with aging off the level alone decides, and a low job can be passed for ever" {
    var slots: [2]Admission.Slot = undefined;
    var pool: Admission = .init(std.testing.io, .{ .priority = .{ .age_step_ms = 0 } }, &slots);
    slots[0] = .{ .started_ms = 1, .waiting = true, .wait_seq = 1, .level = priority.low, .queued_ms = 0 };
    slots[1] = .{ .started_ms = 1, .waiting = true, .wait_seq = 2, .level = priority.normal, .queued_ms = 1 << 40 };
    try std.testing.expect(pool.head(1 << 41) == &slots[1]);
}

test "priority: under pressure the lower job's steps are frozen, and thawed when it passes; the higher job and the services are not" {
    var slots: [3]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = try burstPool(tmp.dir, &tmp.sub_path, &slots, 6500);
    pool.limits.priority = .{ .freeze = true, .freeze_pressure = 2000 };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const jobs = [_][]const u8{ "hi", "lo" };
    for (jobs, 0..) |name, i| {
        try tmp.dir.createDirPath(std.testing.io, name);
        try tmp.dir.createDirPath(std.testing.io, try std.fmt.allocPrint(arena, "{s}/steps", .{name}));
        const path = try std.fmt.bufPrint(&slots[i].cgroup_buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
        slots[i].cgroup_len = path.len;
        slots[i].started_ms = 1;
        slots[i].native = true;
        slots[i].level = if (i == 0) priority.high else priority.low;
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/steps/cgroup.freeze", .{name}), .data = "0" });
    }
    var path_buf: [256]u8 = undefined;
    pool.paths.pressure = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/pressure", .{tmp.sub_path});
    var out: [8]u8 = undefined;
    // Calm: nothing happens.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pressure", .data = "some avg10=1.00 avg60=0.00 avg300=0.00 total=0\n" });
    pool.govern();
    try std.testing.expectEqualStrings("0", try tmp.dir.readFile(std.testing.io, "lo/steps/cgroup.freeze", &out));
    // Pressed: the low job's steps freeze, the high job's do not.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pressure", .data = "some avg10=30.00 avg60=0.00 avg300=0.00 total=0\n" });
    pool.govern();
    try std.testing.expectEqualStrings("1", try tmp.dir.readFile(std.testing.io, "lo/steps/cgroup.freeze", &out));
    try std.testing.expectEqualStrings("0", try tmp.dir.readFile(std.testing.io, "hi/steps/cgroup.freeze", &out));
    try std.testing.expect(slots[1].paused and !slots[0].paused);
    // Still pressed a little (above half the line): it stays frozen.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pressure", .data = "some avg10=15.00 avg60=0.00 avg300=0.00 total=0\n" });
    pool.govern();
    try std.testing.expect(slots[1].paused);
    // Calm again: it goes on.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pressure", .data = "some avg10=2.00 avg60=0.00 avg300=0.00 total=0\n" });
    pool.govern();
    try std.testing.expectEqualStrings("0", try tmp.dir.readFile(std.testing.io, "lo/steps/cgroup.freeze", &out));
    try std.testing.expect(!slots[1].paused);
}

/// Two jobs' steps as directories of `tmp`, frozen, the lower one paused in `slots`.
fn frozenPair(tmp: *std.testing.TmpDir, slots: []Admission.Slot) !void {
    for ([_][]const u8{ "hi", "lo" }, 0..) |name, i| {
        try tmp.dir.createDirPath(std.testing.io, name);
        var steps: [16]u8 = undefined;
        try tmp.dir.createDirPath(std.testing.io, try std.fmt.bufPrint(&steps, "{s}/steps", .{name}));
        const path = try std.fmt.bufPrint(&slots[i].cgroup_buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
        slots[i].cgroup_len = path.len;
        slots[i].started_ms = 1;
        slots[i].native = true;
        slots[i].level = if (i == 0) priority.high else priority.low;
    }
    slots[1].paused = true;
    slots[1].paused_since_ms = 1;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "lo/steps/cgroup.freeze", .data = "1" });
}

test "priority: a cancel or shutdown thaws a frozen job before it signals it, and marks it unpaused" {
    var slots: [2]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool: Admission = .init(std.testing.io, .{ .priority = .{ .freeze = true } }, &slots);
    try frozenPair(&tmp, &slots);
    var gate: Gate = .{ .pool = &pool, .slot = 1 };
    gate.thaw();
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("0", try tmp.dir.readFile(std.testing.io, "lo/steps/cgroup.freeze", &out));
    try std.testing.expect(!slots[1].paused);
    // Not paused: nothing is written.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "lo/steps/cgroup.freeze", .data = "1" });
    gate.thaw();
    try std.testing.expectEqualStrings("1", try tmp.dir.readFile(std.testing.io, "lo/steps/cgroup.freeze", &out));
    // The job's end thaws too, so the removal of its cgroup is not held up by frozen processes.
    slots[1].paused = true;
    _ = gate.ended();
    try std.testing.expectEqualStrings("0", try tmp.dir.readFile(std.testing.io, "lo/steps/cgroup.freeze", &out));
}

test "priority: a job's paused time adds up over pauses, the one under way included, and stops growing when it is thawed" {
    var slots: [2]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool: Admission = .init(std.testing.io, .{ .priority = .{ .freeze = true } }, &slots);
    try frozenPair(&tmp, &slots);
    var gate: Gate = .{ .pool = &pool, .slot = 1 };
    const now = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    try std.testing.expectEqual(@as(i64, 0), slots[0].paused_total_ms);
    // A pause under way counts as far as it has got.
    slots[1].paused_since_ms = now - 5_000;
    const during = gate.pausedMs();
    try std.testing.expect(during >= 5_000 and during < 5_000 + 5_000);
    // Thawed: what it came to is kept, and does not grow with the clock.
    gate.thaw();
    try std.testing.expect(!slots[1].paused);
    const once = gate.pausedMs();
    try std.testing.expect(once >= during and once < during + 5_000);
    try std.testing.expectEqual(once, gate.pausedMs());
    // A second pause adds to the first; the clock handed out reads the same total.
    slots[1].paused = true;
    slots[1].ending = false;
    slots[1].paused_since_ms = now - 2_000;
    try std.testing.expect(gate.pauseClock().total() >= once + 2_000);
    _ = pool.thaw(&slots[1], "test");
    try std.testing.expect(slots[1].paused_total_ms >= once + 2_000);
    // A clock stepped back (or a bad stamp in the future) never takes time away.
    slots[1].paused = true;
    slots[1].paused_since_ms = now + 1_000_000;
    const before = slots[1].paused_total_ms;
    try std.testing.expectEqual(before, gate.pausedMs());
    _ = pool.thaw(&slots[1], "test");
    try std.testing.expectEqual(before, slots[1].paused_total_ms);
}

test "priority: a pause whose thaw failed at the job's end is still counted in what it was paused for" {
    var slots: [1]Admission.Slot = .{.{}};
    var pool: Admission = .init(std.testing.io, .{ .priority = .{ .freeze = true } }, &slots);
    var gate: Gate = .{ .pool = &pool };
    const now = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    // No cgroup to write to: the thaw fails.
    slots[0].paused = true;
    slots[0].paused_since_ms = now - 3_000;
    gate.nativeDone();
    try std.testing.expect(!slots[0].paused);
    try std.testing.expect(gate.pausedMs() >= 3_000);
}

test "priority: govern does not pause a job that is being signalled or has ended" {
    var slots: [2]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool: Admission = .init(std.testing.io, .{ .priority = .{ .freeze = true, .freeze_pressure = 2000 } }, &slots);
    try frozenPair(&tmp, &slots);
    var path_buf: [256]u8 = undefined;
    pool.paths.pressure = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/pressure", .{tmp.sub_path});
    // Pressed: the lower job is paused at a tick.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pressure", .data = "some avg10=30.00 avg60=0.00 avg300=0.00 total=0\n" });
    var gate: Gate = .{ .pool = &pool, .slot = 1 };
    gate.thaw();
    try std.testing.expect(slots[1].ending and !slots[1].paused);
    pool.govern();
    try std.testing.expect(!slots[1].paused);
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("0", try tmp.dir.readFile(std.testing.io, "lo/steps/cgroup.freeze", &out));
    // Control: the same tick pauses it when it is not ending.
    slots[1].ending = false;
    pool.govern();
    try std.testing.expect(slots[1].paused);
}

test "priority: a thaw that fails keeps the job paused, and the next tick tries again" {
    var slots: [2]Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool: Admission = .init(std.testing.io, .{ .priority = .{ .freeze = true } }, &slots);
    try frozenPair(&tmp, &slots);
    var path_buf: [256]u8 = undefined;
    pool.paths.pressure = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/pressure", .{tmp.sub_path});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pressure", .data = "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" });
    // Its cgroup is gone for now: the thaw cannot be written.
    try tmp.dir.rename("lo", tmp.dir, "away", std.testing.io);
    pool.govern();
    try std.testing.expect(slots[1].paused and slots[1].thaw_failed);
    // Back: the next tick thaws it.
    try tmp.dir.rename("away", tmp.dir, "lo", std.testing.io);
    pool.govern();
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("0", try tmp.dir.readFile(std.testing.io, "lo/steps/cgroup.freeze", &out));
    try std.testing.expect(!slots[1].paused and !slots[1].thaw_failed);
}

test "priority: a job holding a lock another process waits for is not paused, and is thawed if it comes to hold one" {
    const locks =
        "1: FLOCK  ADVISORY  WRITE 111 08:01:131 0 EOF\n" ++
        "2: POSIX  ADVISORY  READ  222 08:01:132 0 EOF\n" ++
        "2: -> POSIX  ADVISORY  WRITE 333 08:01:132 0 EOF\n";
    // 111 holds a lock nobody waits for; 222 holds one that 333 waits for.
    try std.testing.expect(!contendedLockHeld(locks, "111\n"));
    try std.testing.expect(contendedLockHeld(locks, "100\n222\n"));
    try std.testing.expect(!contendedLockHeld(locks, "333\n"));
    try std.testing.expect(!contendedLockHeld("", "222\n"));
}
