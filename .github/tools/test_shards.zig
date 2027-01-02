//! Runs the unit tests in several processes of one test binary, as many as the machine has cores:
//! the suite is mostly waiting (peers that never answer, timeouts) and one core's work at a time.
//!
//!     test_shards <test binary> [its arguments]
//!     test_shards --names <test binary>
//!
//! The binary keeps Zig's own test runner. Each shard is a copy of it started with `--listen=-`
//! and told which test to run over that runner's protocol (`std.zig.Client`), as the build system
//! does, one test at a time. Here the next test goes to whichever shard is free, longest first by
//! what the last run on this machine measured (`.zig-cache/test-times`). A shard's stderr
//! is a file, read between its test's start and its result, so one test's output is never mixed
//! with another's.
//!
//! A failed test is shown as the stock runner shows it, `12/642 name...FAIL` and everything the
//! test wrote to stderr (the failed `expect`, the error return trace). Passing and skipped tests
//! say nothing; the last line counts them. A test that ends its shard (a panic, a signal) fails
//! with the shard's last words, and a new shard takes its place.
//!
//! Tests that cannot run beside each other run one after another (`serial`). One shard, or one
//! test (a `--test-filter`), runs the binary itself, as without this program.
//! `--names` only prints the binary's test names, one a line, as `.github/scripts/lint/test-files.sh`
//! compares them with the source's. ZIG_TEST_SHARDS=N sets the number of shards; the default is the
//! cores this process may use (`max_shards_tsan` at most under ThreadSanitizer), fewer where the
//! memory it may use (its cgroup's memory.max and those
//! above it, MemAvailable) holds fewer at what a shard needs (`shardsInMemory`; ZIG_TEST_SHARD_MB
//! sets that), and one line says which and why.
//! ZIG_TEST_PART=K/N runs only part K of N, so N machines share a suite (CI's native tests as root,
//! which run one at a time on each): the longest tests (`heavy`) are shared out by their measured
//! time, the others every N-th, starting at the K-th. ZIG_TEST_HEAVY_CHECK=<file> (CI's root
//! parts) writes there the tests whose share of the run is far from that table's (`checkHeavy`),
//! with the lines to write; a report for the job's warnings, never a failure.
//! `zig build test -Dshard-tests=false` runs the tests without it.
//! ZIG_TEST_TIMES=1 prints every test's wall time (`time: 1.234 s name`, longest first) and each
//! shard's busy time and test count before the totals line; off by default (only the five slowest
//! tests past 2 s are named). `ZIG_TEST_FULL=1` is read by the tests, not here: it runs their
//! exhaustive sweeps (CONTRIBUTING.md, "Run the tests").
//! ZIG_TEST_MIN_PASSED=N fails a run in which fewer tests passed, so tests that were lost, or that
//! skip where they should run, are noticed.
//!
//! A leak check, like the allocator's for memory, for the temporary directories `std.testing.tmpDir`
//! makes (`.zig-cache/tmp`, under the working directory): what is there after the run, and was not
//! before it, is a test's leftover. It is reported with its depth and its paths, the tests that were
//! running when it was made are named (one of them left it, the only one when the tests do not run
//! beside each other), the run fails, and it is removed, a chain too deep to name included, by names
//! relative to a directory descriptor from the bottom (`du` and file watchers crash on those). What
//! an earlier run left (killed in the middle, so nothing could clean up) and is older than
//! ZIG_TEST_SWEEP_AGE_S seconds (default 1800: another run may be using a newer one) is removed
//! at the start. `leaves_state` lists the tests that leave a directory on purpose, with why.
const std = @import("std");
const Io = std.Io;

const Request = std.zig.Client.Message.Header;
const Reply = std.zig.Server.Message.Header;
const Results = std.zig.Server.Message.TestResults;

/// The tests that cannot run beside each other: those that listen on fixed ports on the host, or
/// publish a service on one (services.zig: 5432, 16379, 47321, 47999), and those that look for what
/// a job can reach from the host's own listeners (Backend.zig: 17123, 17124, 17126; all named
/// "root runner"). As root, all the native backend's: a root job takes the first free slot of ids
/// and addresses on the host (`net.slots_dir`), and the tests that name its ids expect the first.
/// Rootless, they have a store and a directory of their own and run side by side.
fn serial(name: []const u8, root: bool) bool {
    return std.mem.indexOf(u8, name, "native.services.") != null or
        std.mem.indexOf(u8, name, "root runner") != null or
        root and std.mem.indexOf(u8, name, "native") != null;
}

/// The tests that take seconds, which start first: the run ends with its last test, so one that
/// starts late makes the others wait for it. Where an earlier run left its times (`times_path`),
/// they order the tests instead, and this list only stands for what they do not know (a test
/// added since, a cache that starts empty, as on CI's hosted runners). The first is work (6 s
/// alone, an allocation failure at a time over a whole job), the next two wait for a peer, then
/// workers on a store, and the rest are the root tests that took 10-18 s each in CI (the `slow:`
/// lines a run prints). They are also shared out among a run's parts on their own (ZIG_TEST_PART),
/// so no part gets most of them, as every N-th test did: one root part ran 162 s of tests where
/// its other took about 100. A test missing here only starts later than it could, and is shared
/// out with the others.
fn slow(name: []const u8) bool {
    const parts = [_][]const u8{
        "allocation failures",          "never answers",
        "slow to answer",               "store under load",
        "a job's own network",          "stay under the limit on their parent",
        "forks all through the ladder", "a container job's ports",
        // The live feed's, which first fill a peer that reads nothing, until a send waits 5 s.
        "a peer that reads nothing",    "drops the feed",
        // The native cancel-point sweeps, a minute each where native tests run beside each other.
        "at the end of any phase",      "job B cannot reach A's socket",
    };
    for (parts) |part| {
        if (std.mem.indexOf(u8, name, part) != null) return true;
    }
    return false;
}

/// The tests that take the longest in the root run (measured by ZIG_TEST_TIMES=1 on CI's hosted
/// runners, 2026-12-28, one merge queue run, x86_64 and arm64 averaged; the weight is
/// tenths of a second; the ones of 1 s and more, which together are 700 s of the 787 s the root
/// tests take). As root every native test runs alone, so a part takes the sum of its tests' times,
/// and sharing out every N-th test left one part with most of the long ones. These are shared out
/// first, each to the part with the least weight so far (longest first: the table stays sorted),
/// and the rest alternate as before: a deterministic split, the same in every process, needing no
/// file at run time. CI keeps it in view (ZIG_TEST_HEAVY_CHECK, `checkHeavy`): a test whose
/// time, scaled to this table's machine, is `drift_report_ns` or more off its weight here (none,
/// when it is not listed) is a warning on the root part, with the line to write. Refresh: run the
/// root part with ZIG_TEST_TIMES=1 (`time:` lines, longest first), and put the tests of 1 s and more here; a test missing or out of date only
/// makes the parts less equal, never drops or repeats a test.
const heavy = [_]struct { u32, []const u8 }{
    .{ 1329, "root runner: a native checkout and an action's fetch resolve through the job's resolver, as root and as the runner user, with a Zig seed below" },
    .{ 448, "a native job cancelled by the runner at the end of any phase leaves nothing and the next job runs" },
    .{ 369, "root runner: a step stalled at its job's memory limit is stopped, saying so, and the job goes on" },
    .{ 320, "root runner: a step that reads the same files again and again at its memory limit is told once, and goes on" },
    .{ 258, "a native job cancelled by GitHub at the end of any phase leaves nothing and the next job runs" },
    .{ 211, "native nft: a job's frames carry its veth's MAC, and cannot add or move entries of the bridge's table (#616)" },
    .{ 202, "native docker api: while job A is running, job B cannot reach A's socket, finds no other socket, and has an API of its own" },
    .{ 186, "root runner: a job's own network, out of reach of the host's services and other jobs" },
    .{ 186, "root runner: with the memory watch off, a thrashing step is never stopped for a stall" },
    .{ 184, "root runner: a native job resolves through a nameserver only another interface reaches, and reaches nothing else there" },
    .{ 167, "native nft: a job's packets carry its own source address, and nothing else of its use of the bridge changes" },
    .{ 165, "root runner: a step that fills its page cache at its memory limit is not stopped" },
    .{ 157, "native Zig local cache, no seed: a real Zig compile in a repo job builds and runs, as root and as the runner user, with the cargo target cache on and off (ZIG_RUNNER_TEST_ZIG)" },
    .{ 143, "native nft: a job reaches an instance Docker publishes, and a job cannot use the rule for anything else" },
    .{ 139, "root runner: all native jobs together stay under the limit on their parent" },
    .{ 109, "native store under load: with the deferred sync, jobs miss one another's pending layers" },
    .{ 108, "native store under load: processes share one store under a small cap" },
    .{ 106, "a native step that forks all through the ladder leaves nothing at its end" },
    .{ 106, "root runner: a step that leaves nothing running keeps no sandbox, and one whose output is held still ends" },
    .{ 103, "a container job's ports: published on the host, never another job's nor a bridge's, gone with the job; a taken port fails it; a bare one is the kernel's pick" },
    .{ 103, "native services: postgres and redis from real images (ZIG_RUNNER_SERVICE_IMAGES), as root and rootless" },
    .{ 90, "root runner: a native job's runaway is OOM-killed in its own cgroup, a fork bomb stops at pids.max" },
    .{ 81, "a native step that takes no SIGINT hears SIGTERM 7500 ms on, and its end counts as cancelled" },
    .{ 76, "root runner: an OOM kill takes every process of a step's cgroup, and the job goes on" },
    .{ 69, "native nft: a job's frames to a link-local group address reach nothing of the host's" },
    .{ 67, "native nft: a job reaches the internet but not the host's LAN, unless the operator allows it" },
    .{ 67, "root runner: out of memory in the sandbox a step left takes the step or what was left, and the job goes on" },
    .{ 66, "fetch retry: a fetch that printed and then goes quiet past the quiet limit is not stopped, an action's or a checkout's" },
    .{ 63, "root runner: a job the runner does not vouch for does not run where no total can hold" },
    .{ 62, "native services: the host and other jobs cannot reach a job's services (root runner)" },
    .{ 50, "root runner: a step cancelled in the sandbox an earlier one left goes alone, and the job's end takes the rest" },
    .{ 49, "native docker api: a container's health checks run in it as its user, again and again: starting, healthy, unhealthy; one past its timeout is killed" },
    .{ 48, "native services: health checks as Docker runs them: not before the interval, the start period's failures uncounted, retries honoured" },
    .{ 48, "root runner: a container job's --cpus 0.5 sets the job's cpu.max and throttles a busy loop, with no engine" },
    .{ 45, "fetch retry: an action fetch that never answers is stopped at the attempt's limit and tried again" },
    .{ 44, "root runner: with no swap a job past what the gate reserves is not held there" },
    .{ 43, "root runner: a job's source address pin is on the host while it runs, and gone after (#603)" },
    .{ 38, "each post script of a native job hears its own SIGINT at the job's limit" },
    .{ 35, "native cgroup: under pressure the lower job's steps are frozen and use no CPU, the higher job's go on, and the pause ends" },
    .{ 34, "a native step that ignores every signal is dead at the ladder's end, whatever it started" },
    .{ 34, "fetch retry: the job's budget ends the retries of a network that never answers" },
    .{ 33, "a Docker action that ignores every signal is dead at the ladder's end, whatever it started" },
    .{ 32, "on a root runner, a Docker action as the image's USER writes the workspace and file commands" },
    .{ 31, "root runner: steps in the sandbox an earlier one left: the runner user's, their secrets, hashFiles, and none stored" },
    .{ 27, "native hashFiles: calls that each hold memory and need more run in turn, none waits on another for good" },
    .{ 26, "fetch retry: a checkout that prints nothing is stopped at the quiet limit and tried again, and the step succeeds" },
    .{ 26, "native tool trees: a job's first step ends the epoch of the tool cache for those that have not checked yet" },
    .{ 25, "fetch retry: an action fetch that prints nothing is stopped at the quiet limit, well before the attempt's, and tried again" },
    .{ 24, "JavaScript actions natively: pre, main and post with their inputs, state, outputs and post-if" },
    .{ 24, "native eviction under a real job: a seed and a volume stay until it ends, and a seed built again is a new key" },
    .{ 24, "native services: a service has no docker.sock, whether or not the job has a Docker API, and no layer holds one" },
    .{ 24, "native step cache: with the deferred sync, a job that lost a key to another's pending layer keeps caching its later steps" },
    .{ 24, "root runner: a native step's fork bomb that ignores signals goes at the ladder's end" },
    .{ 24, "root runner: a step that ends the last process an earlier one left goes on, as do the steps after it" },
    .{ 24, "root runner: the sandbox a step left killed under a later step fails that one, and the next has its files" },
    .{ 23, "a container job's named volumes: kept between jobs, filled from the image once, apart by scope and repository, :ro read-only" },
    .{ 23, "native docker api: docker run -v binds the asking step's own paths, both ways: a file read, a directory written and seen by the next step with the same owners, :ro refused, a symlink resolved in the step's root, a missing -v source made and a missing --mount one refused" },
    .{ 23, "native services in a network and ids of the job's own, rootless as on a root runner: the service's own user, the host unreachable" },
    .{ 23, "native services: by name and on localhost, health checks and port probes, logs, teardown" },
    .{ 22, "native docker api: a step's docker build is built by the runner, its RUN without the socket, the image the job's for later steps" },
    .{ 22, "native services from a Gitea task: by name and on localhost, the task's own cmd, health check and teardown" },
    .{ 21, "a published port with no idle timeout keeps a quiet connection" },
    .{ 20, "download: a body that stops arriving is given up at read_idle, not at the whole download's limit" },
    .{ 20, "native cgroup: a job's directory left frozen is thawed when it is made again" },
    .{ 20, "native cgroup: an explicit --cpu-shares weight is written after the priority's, and so wins" },
    .{ 20, "native oci pull: requests per job for a cached image, by reference form (#551)" },
    .{ 20, "the tests' runaway and fork bomb end by themselves, with no limit on them" },
    .{ 18, "native docker api: docker buildx build with the docker driver, as build-push-action runs it: --load with its labels, args and ignore file, docker build through it, --push with its provenance, by the digests buildx reports" },
    .{ 17, "a container job's ports, volumes and options given by expressions: evaluated as the job starts, held to what literal ones are" },
    .{ 17, "native trust: a fork's pull request on a runner that vouches for pull requests reaches nothing a trusted job reads or replays" },
    .{ 17, "root runner: a step that meets the kept sandbox as it ends runs in one of its own, on its files" },
    .{ 16, "native cargo target cache: a repo job finds the target directories the last one left, in its workspace as cargo leaves them, rm -rf and CARGO_TARGET_DIR as without it, untrusted jobs apart" },
    .{ 16, "native tool trees: an installing step replays while its tree is held, not once changed" },
    .{ 16, "root runner: each native step's log says its memory peak, the next step's its own" },
    .{ 15, "native eviction: jobs racing collects never lose a tree they hold, and make one at a time" },
    .{ 15, "native eviction: jobs racing collects never lose a volume they hold" },
    .{ 15, "on a root runner, what a Docker action writes in the workspace is the runner user's" },
    .{ 15, "root runner: what a step leaves running lives until the job ends, with its files, sockets, pid and memory" },
    .{ 14, "native docker api: a step that made a request beyond ping, version and info is not stored, even one it never read the answer of; the next runs uncached" },
    .{ 14, "native docker api: docker buildx build --cache-from and --cache-to type=gha are the layer store's, in the job's trust scope: a fork's build never gives a layer to the repository's; other caches skipped with a warning" },
    .{ 14, "native hashFiles: many links to one long chain follow it once" },
    .{ 13, "native eviction under a real job: its rootfs and image are its overlay's lowers, and stay" },
    .{ 13, "native services see a step's connections from the job's address, by name and on localhost, and their own from their loopback (#901)" },
    .{ 13, "native services: an image given by an expression is the matrix leg's, evaluated when the service starts" },
    .{ 13, "native services: setuid programs work as in Docker, reaching the job's root and no more; no-new-privileges, health checks and root steps keep the flag" },
    .{ 13, "native step cache: a checkout with submodules never replays one without, or with fewer" },
    .{ 13, "root runner: a job the runner does not vouch for reaches nothing a trusted job reads or replays" },
    .{ 13, "the native checkout's submodules: `true` the first level, `recursive` all, `false` none" },
    .{ 12, "a task's cancel that lands in a sink's write of a native step's output is not lost" },
    .{ 12, "native docker api: a job container volume or --tmpfs around the socket's path gives the job no API, and the job still runs" },
    .{ 12, "native hashFiles: steps read the files the steps before them left, replayed or run, and a changed file is not served a stale replay" },
    .{ 12, "native nft: rules made by several makers at once are all made, none lost to the others" },
    .{ 12, "native services: a health check inherits no descriptor the runner was started with" },
    .{ 12, "native services: options carried out in the service's own sandbox: env, workdir, entrypoint, hostname, tmpfs" },
    .{ 12, "native step cache: two jobs with one key at once run it once; the other replays it" },
    .{ 11, "download: a 429 or 5xx is tried again (Retry-After honoured), a persistent one gives up, a 404 is not retried" },
    .{ 11, "native docker api: docker exec runs in a running container: its namespaces, cgroup, capabilities and filter, -e, -w, -u, stdin, exit code, -t and -d; the exec goes with the container, and a stopped one is refused" },
    .{ 11, "native hashFiles: a directory of thousands of entries costs its entries, not the matching of each" },
    .{ 11, "root runner: an action's files are the step user's, who may change them, and its tree is kept per user" },
    .{ 10, "native docker api: a buildx build FROM a private image has the client's docker login, through its session; the credentials reach the token service alone and stay nowhere, and a job without them is refused the image" },
    .{ 10, "native oci pull: a registry that answers 429 gives the last known digest; a first pull waits out Retry-After" },
    .{ 10, "native oci pull: with a record, a 401, a 403 and a 404 are errors; a 503, 429 and no answer fall back; an evicted image does not; a bad record is not trusted" },
    .{ 10, "native step cache: a sparse checkout never replays a full one, nor the reverse" },
    .{ 10, "native store: a job that announced its end and never settled does not hold a batch for longer than the window, and is withdrawn" },
};

fn heavyWeight(name: []const u8) ?u32 {
    for (heavy) |h| if (std.mem.endsWith(u8, name, h[1])) return h[0];
    return null;
}

/// How far a test's time may be from its weight in `heavy` (0 when it is not there), in this
/// machine's time scaled to the table's (`checkHeavy`), before CI's root parts report it
/// (ZIG_TEST_HEAVY_CHECK): far past what a test's time varies between runs (the longest, 2 min, by
/// 20 s between x86_64 and arm64), and short of what unbalances the parts (a sweep of 106 s and a
/// test of 147 s, both unlisted, made one part 446 s and its other 187 s). A report, never a
/// failure: a clock says when the table is worth refreshing, not whether the code works.
const drift_report_ns = 60 * std.time.ns_per_s;

/// The table line a test that passed in `took_ns` (scaled to the table's machine) should have, when
/// its weight in `heavy` is `drift_report_ns` or more off (or, unlisted, it took that long); null
/// when the table holds.
fn heavyDrift(name: []const u8, took_ns: u64) ?u32 {
    const listed_ns = @as(u64, heavyWeight(name) orelse 0) * (std.time.ns_per_s / 10);
    const off = if (took_ns > listed_ns) took_ns - listed_ns else listed_ns - took_ns;
    if (off < drift_report_ns) return null;
    return @intCast(@min((took_ns + std.time.ns_per_s / 20) / (std.time.ns_per_s / 10), std.math.maxInt(u32)));
}

/// ZIG_TEST_HEAVY_CHECK=<file> (CI's root parts): each test that passed and is `heavyDrift`, as a
/// line `<took s>\t<table s>\t<the line heavy should have>`, which the job turns into a warning;
/// the run's result is not touched. Times are relative: each is scaled by how the listed tests that
/// passed here compare with their weights (a machine twice as slow, as the Pi is, halves them), so
/// only a test whose share of the run has moved is named. A skipped or failed test's time says
/// nothing of its weight.
fn checkHeavy(arena: std.mem.Allocator, run: *const Run) ![]const u8 {
    var listed_ns: u128 = 0;
    var took_ns: u128 = 0;
    for (run.names, run.took_ns, run.ok) |name, ns, ok| {
        if (!ok) continue;
        const w = heavyWeight(name) orelse continue;
        listed_ns += @as(u128, w) * (std.time.ns_per_s / 10);
        took_ns += ns;
    }
    var out: std.ArrayList(u8) = .empty;
    for (run.names, run.took_ns, run.ok) |name, ns, ok| {
        if (!ok) continue;
        const scaled: u64 = if (listed_ns == 0 or took_ns == 0) ns else @intCast(@min(@as(u128, ns) * listed_ns / took_ns, std.math.maxInt(u64)));
        const weight = heavyDrift(name, scaled) orelse continue;
        const test_name = if (std.mem.indexOf(u8, name, ".test.")) |at| name[at + ".test.".len ..] else name;
        try out.print(arena, "{d:.1}\t{d:.1}\t.{{ {d}, \"{s}\" }},\n", .{
            @as(f64, @floatFromInt(scaled)) / std.time.ns_per_s,
            @as(f64, @floatFromInt(heavyWeight(name) orelse 0)) / 10,
            weight,
            test_name,
        });
    }
    return out.items;
}

/// Where ZIG_TEST_HEAVY_CHECK asks `checkHeavy`'s lines to go, or null.
fn heavyCheckPath(environ_map: *const std.process.Environ.Map) ?[]const u8 {
    const v = environ_map.get("ZIG_TEST_HEAVY_CHECK") orelse return null;
    return if (v.len == 0) null else v;
}

/// Tests that are single-threaded and exhaustive (every bit of a seed flipped, every allocation
/// failed in turn): ThreadSanitizer, which reports races between threads, has nothing to find in
/// them, and slows them about tenfold. Under it (ZIG_TEST_SANITIZE_THREAD=1, zig-test.sh) they
/// are skipped, saying so; the Tests jobs run them without it. Measured in a database part under
/// ThreadSanitizer: 69 s, 51 s and 35 s, the rest of the part's tests 20 s.
///
/// The allocation-failure tests here start no thread, and neither does the code they call. They
/// held zr-rock's Database tests for over 300 s each, four shards at once, until the jobs' shared
/// 5.7 GB was reached and the step was killed (2026-12-26). Those whose code runs on threads stay
/// under ThreadSanitizer: the Store's (its fsync threads), a layer applied (a piped decompress),
/// OCI manifests (a prefetch group), the test registry's and the network library's (a server).
const untouched_by_tsan = [_][]const u8{
    "zstd decoders: every bit of the small seeds flipped",
    "native oci zstd: a stream that is wrong is refused with a reason, never read out of bounds",
    "allocation failures: the job message",
    "allocation failures: action metadata, valid and not",
    "allocation failures: with no stack traces the sample falls back to a stride, and with them it follows the sites",
    "allocation failures: a leak after one failure is found",
    "allocation failures: YAML",
    "allocation failures: expressions",
    "allocation failures: regular expressions",
    "allocation failures: HPACK",
    "allocation failures: hashFiles patterns and the walk",
    "allocation failures: the broker's messages",
    "allocation failures: OCI image references and registry challenges",
    "allocation failures: tar headers, GNU long names and PAX records",
    "allocation failures: a task is converted or fails with OutOfMemory, never leaks",
    "allocation failures: the state saved and loaded",
    "allocation failures: a response's string",
    "allocation failures: a matcher file loaded, with a pattern refused and a file that is not one",
    "allocation failures: a container's options, ports and volumes",
    "allocation failures: a Dockerfile parsed, substituted and planned",
    "allocation failures: hashFiles over layers, links and exclusions",
    "allocation failures: a directory's lock file",
    "allocation failures: a directory made where a dead runner left a half-made one",
    "allocation failures: libzstd's reader, its state and its buffers",
    "allocation failures: zlib-ng's reader, its state and its buffers",
    "allocation failures: the Zig zstd decoder, from its state to a window grown for a frame",
};

fn skippedUnderTsan(name: []const u8) bool {
    for (untouched_by_tsan) |t| if (std.mem.endsWith(u8, name, t)) return true;
    return false;
}

/// Tests that leave their temporary directory behind on purpose, because a later test reads it,
/// each with why. None does.
const leaves_state = [_][]const u8{};

/// Past this the shards only compete with each other: what is left to wait for is the slowest test.
const max_shards = 32;
/// Under ThreadSanitizer more are slower and bigger. One build on two machines (2027-01-02): with 16
/// CPUs, 8 shards took 114-131 s and 3.7 GB, 12 took 77 s and 5.2 GB, 16 took 65-67 s and 6.5 GB;
/// with 32, 16 shards took 57-68 s and 7.4 GB, 24 took 73 s and 9.5 GB, 32 took 69-93 s and 12.4 GB.
const max_shards_tsan = 16;

const Run = struct {
    io: Io,
    gpa: std.mem.Allocator,
    argv: []const []const u8,
    names: []const []const u8,
    /// The indexes of the tests that run on any shard, and of those that run one at a time.
    free: []const u32,
    alone: []const u32,
    next_free: std.atomic.Value(usize) = .init(0),
    next_alone: std.atomic.Value(usize) = .init(0),
    /// Held by the shard that is running the serial tests.
    alone_lock: Io.Mutex = .init,
    /// Held while a test's result is told, so that two are not mixed.
    say_lock: Io.Mutex = .init,
    passed: std.atomic.Value(usize) = .init(0),
    skipped: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
    /// How long each test took, by index: each is run once, by one shard, and read after the
    /// shards are joined.
    took_ns: []u64,
    /// Which shard ran each test, by index, for ZIG_TEST_TIMES.
    shard_of: []u8,
    /// Whether each passed, by index, for ZIG_TEST_HEAVY_CHECK.
    ok: []bool,
    /// When each began and ended, by index, on the real clock (a directory's creation time is on it).
    began_ns: []i128,
    ended_ns: []i128,
    /// When the test now running on its shard began, by index, in milliseconds of the awake
    /// clock; 0 while it is not running. Read by `watch` while the shards run.
    running_ms: []std.atomic.Value(i64),
    /// Set once the shards are joined: `watch` ends.
    done: std.atomic.Value(bool) = .init(false),
};

/// A test that runs longer than this is named in the log (ZIG_TEST_STALL_S): a job cut off by its
/// timeout (the Database tests job's 20 minutes, on #698) printed nothing of the test it waited on.
const stall_s_default = 300;

fn stallSeconds(environ_map: *const std.process.Environ.Map) u64 {
    const v = environ_map.get("ZIG_TEST_STALL_S") orelse return stall_s_default;
    // At most a year: a larger value means "never", and its milliseconds must fit an i64.
    return @min(std.fmt.parseInt(u64, v, 10) catch stall_s_default, 365 * std.time.s_per_day);
}

fn awakeMs(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.awake.now(io).toNanoseconds(), std.time.ns_per_ms));
}

/// Names each test still running `stall_s` after it began, once, with its shard: the line a run
/// that never ends (a test waiting on a peer, a lock) leaves in the log before it is killed.
fn watch(run: *Run, stall_s: u64, named: []bool) void {
    const stall_ms: i64 = @intCast(stall_s * std.time.ms_per_s);
    while (!run.done.load(.acquire)) {
        run.io.sleep(.fromSeconds(1), .awake) catch return;
        const now = awakeMs(run.io);
        for (run.running_ms, named, 0..) |*since, *was_named, i| {
            const began = since.load(.acquire);
            if (began == 0 or was_named.* or now - began < stall_ms) continue;
            was_named.* = true;
            std.debug.print("still running after {d} s (shard {d}): {s}\n", .{
                @divFloor(now - began, std.time.ms_per_s), run.shard_of[i], run.names[i],
            });
        }
    }
}

/// What the shards run with: this process's environment, and where the build copied the runner
/// binary the native tests start, unless told otherwise. The build cannot give that path as an
/// environment variable of this step: a step's variables are fixed when the build is configured
/// (and cached with it), the whole environment included, so a ZIG_TEST_FULL or a PG* variable set
/// later never reached the tests (found 2026-11-16: ZIG_TEST_FULL=1 ran as the 0 it had at the
/// first configure). Without its own map the step passes the live environment on.
var child_env: ?*const std.process.Environ.Map = null;
const native_step_exe = ".zig-cache/native-step/runner";

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    {
        const env = try arena.create(std.process.Environ.Map);
        env.* = try init.environ_map.clone(arena);
        if (env.get("ZIG_RUNNER_TEST_EXE") == null) try env.put("ZIG_RUNNER_TEST_EXE", native_step_exe);
        child_env = env;
    }
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: test_shards [--names] <test binary> [its arguments]\n", .{});
        return 2;
    }
    if (std.mem.eql(u8, args[1], "--names")) {
        if (args.len != 3) {
            std.debug.print("usage: test_shards --names <test binary>\n", .{});
            return 2;
        }
        var shard = try Shard.start(arena, io, &.{ args[2], "--listen=-" });
        defer shard.stop(io);
        var out_buf: [4096]u8 = undefined;
        var out: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
        for (try shard.testNames(arena)) |name| try out.interface.print("{s}\n", .{name});
        try out.interface.flush();
        return 0;
    }
    const tsan = if (init.environ_map.get("ZIG_TEST_SANITIZE_THREAD")) |v| std.mem.eql(u8, v, "1") else false;
    const wanted = try shardsInMemory(arena, io, init.environ_map, try shardCount(init.environ_map, tsan), tsan);
    const part = try partOf(init.environ_map);
    const least = try leastPassed(init.environ_map);
    const age_s = ageOf(init.environ_map);
    // What the sweep and the leak check say goes to a buffer, printed here: their own tests read it
    // instead, and stay silent (a test step that writes to stderr is shown as `run test w` with a
    // `failed command:` line even when it passes, and was taken for a failure).
    var report: Io.Writer.Allocating = .init(arena);
    sweepStale(arena, io, tmp_path, age_s, .all, &report.writer) catch |err|
        std.debug.print("test_shards: the sweep's report was cut short: {t}\n", .{err});
    std.debug.print("{s}", .{report.written()});
    report.clearRetainingCapacity();
    const kept = tmpNames(arena, io, tmp_path);
    const listening = try std.mem.concat(arena, []const u8, &.{
        args[1..2], &.{"--listen=-"}, args[2..],
    });

    // The first shard tells what the tests are.
    var first = try Shard.start(arena, io, listening);
    const names = try first.testNames(arena);
    // A filter that names nothing, or a file that nothing imports any more: a pass here would say
    // the tests ran.
    if (names.len == 0) {
        first.stop(io);
        std.debug.print("test_shards: {s} holds no tests: does its --test-filter name one?\n", .{args[1]});
        return 1;
    }
    const shards = @max(1, @min(wanted, names.len));
    // A part is chosen here, test by test: the binary itself would run them all. One shard is no
    // exception: the leak check is made here, and the binary ends with the last test.
    const root = std.os.linux.geteuid() == 0;
    var free: std.ArrayList(u32) = .empty;
    var alone: std.ArrayList(u32) = .empty;
    var tsan_skipped: usize = 0;
    const in_part = try inPart(arena, names, part);
    for ([_]bool{ true, false }) |slow_first| {
        for (names, 0..) |name, i| {
            if (!in_part[i]) continue;
            if (tsan and skippedUnderTsan(name)) {
                if (slow_first) {
                    tsan_skipped += 1;
                    std.debug.print("{d}/{d} {s}...SKIP (single-threaded: nothing for ThreadSanitizer to find; the Tests jobs run it)\n", .{ i + 1, names.len, name });
                }
                continue;
            }
            if (slow(name) == slow_first)
                try (if (serial(name, root)) &alone else &free).append(arena, @intCast(i));
        }
    }
    // Longest first, by what the last run here measured: the run ends with its last test, and a
    // long one that starts late makes the others wait for it. A test it did not see keeps its place.
    const last_ms = loadTimes(arena, io, times_path);
    longestFirst(names, free.items, last_ms);
    longestFirst(names, alone.items, last_ms);
    var run: Run = .{
        .io = io,
        .gpa = std.heap.smp_allocator,
        .argv = listening,
        .names = names,
        .free = free.items,
        .alone = alone.items,
        .took_ns = try arena.alloc(u64, names.len),
        .shard_of = try arena.alloc(u8, names.len),
        .ok = try arena.alloc(bool, names.len),
        .began_ns = try arena.alloc(i128, names.len),
        .ended_ns = try arena.alloc(i128, names.len),
        .running_ms = try arena.alloc(std.atomic.Value(i64), names.len),
    };
    for (run.running_ms) |*r| r.* = .init(0);
    const named = try arena.alloc(bool, names.len);
    @memset(named, false);
    @memset(run.began_ns, 0);
    @memset(run.ended_ns, 0);
    _ = run.skipped.fetchAdd(tsan_skipped, .monotonic);
    @memset(run.took_ns, 0);
    @memset(run.shard_of, 0);
    @memset(run.ok, false);
    const started = Io.Clock.awake.now(io);
    const threads = try arena.alloc(std.Thread, shards);
    // Before the shards: a watcher that does not start leaves no shard unjoined.
    const watcher = try std.Thread.spawn(.{}, watch, .{ &run, stallSeconds(init.environ_map), named });
    for (threads, 0..) |*t, i|
        t.* = try std.Thread.spawn(.{}, work, .{ &run, @as(u8, @intCast(i)), if (i == 0) first else null });
    for (threads) |t| t.join();
    run.done.store(true, .release);
    watcher.join();
    leakCheck(arena, &run, tmp_path, kept, .all, &report.writer) catch |err|
        std.debug.print("test_shards: the leak report was cut short: {t}\n", .{err});
    std.debug.print("{s}", .{report.written()});
    saveTimes(arena, io, times_path, &run, last_ms);
    if (heavyCheckPath(init.environ_map)) |path| {
        // Said here, and written for the job's warnings; the run's result stays the tests'.
        const lines = checkHeavy(arena, &run) catch "";
        if (lines.len > 0) std.debug.print("test_shards: the `heavy` table is out of date (took s, table s, the line to write):\n{s}", .{lines});
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = lines }) catch |err|
            std.debug.print("test_shards: could not write {s}: {t}\n", .{ path, err });
    }

    const failed = run.failed.load(.monotonic);
    const took = started.durationTo(Io.Clock.awake.now(io));
    const seconds = @as(f64, @floatFromInt(took.toNanoseconds())) / std.time.ns_per_s;
    if (timesWanted(init.environ_map)) printTimes(arena, &run, shards) else printSlowest(arena, &run);
    std.debug.print("{d} passed; {d} skipped; {d} failed ({d} shards, {d:.1} s).\n", .{
        run.passed.load(.monotonic), run.skipped.load(.monotonic), failed, shards, seconds,
    });
    const passed = run.passed.load(.monotonic);
    if (passed < least)
        std.debug.print("{d} tests passed, fewer than the {d} expected: tests were removed, or skip where they should run. If that is meant, lower the number and say why in the pull request.\n", .{ passed, least });
    return if (failed == 0 and passed >= least) 0 else 1;
}

/// ZIG_TEST_MIN_PASSED, or 0.
fn leastPassed(environ_map: *const std.process.Environ.Map) !usize {
    const text = environ_map.get("ZIG_TEST_MIN_PASSED") orelse return 0;
    return std.fmt.parseUnsigned(usize, text, 10) catch {
        std.debug.print("ZIG_TEST_MIN_PASSED={s}: a number of tests\n", .{text});
        return error.InvalidMinPassed;
    };
}

test "ZIG_TEST_MIN_PASSED is the fewest tests that must pass, none when unset" {
    var environ_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ_map.deinit();
    try std.testing.expectEqual(0, try leastPassed(&environ_map));
    try environ_map.put("ZIG_TEST_MIN_PASSED", "3");
    try std.testing.expectEqual(3, try leastPassed(&environ_map));
}

/// Where each test's time is kept between runs, for `longestFirst`: in the build's cache, never
/// committed, so it is this machine's own and corrects itself every run. Without it (an empty
/// cache, CI's hosted runners) the order is `slow`'s.
const times_path = ".zig-cache/test-times";

/// A test's time, in milliseconds, by name, as `saveTimes` wrote them: a line each, `<ms> <name>`.
/// Empty when there is no file or it cannot be read; a line that does not parse is passed over.
fn loadTimes(arena: std.mem.Allocator, io: Io, path: []const u8) std.StringHashMapUnmanaged(u32) {
    var times: std.StringHashMapUnmanaged(u32) = .empty;
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch return times;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const ms = std.fmt.parseUnsigned(u32, line[0..space], 10) catch continue;
        times.put(arena, line[space + 1 ..], ms) catch return times;
    }
    return times;
}

/// Sorts `order` (indexes into `names`) by the time each took last (`last_ms`), longest first; a
/// test with no time keeps its place after those with one, so `slow`'s order stands for them.
fn longestFirst(names: []const []const u8, order: []u32, last_ms: std.StringHashMapUnmanaged(u32)) void {
    const Ctx = struct {
        names: []const []const u8,
        last_ms: std.StringHashMapUnmanaged(u32),
        fn longer(c: @This(), a: u32, b: u32) bool {
            const ta = c.last_ms.get(c.names[a]) orelse return false;
            const tb = c.last_ms.get(c.names[b]) orelse return true;
            return ta > tb;
        }
    };
    std.mem.sort(u32, order, Ctx{ .names = names, .last_ms = last_ms }, Ctx.longer);
}

/// Writes each test's time for the next run's `longestFirst`: this run's, and the earlier ones of
/// tests it did not run (a part, a filter). Through a file of its own, renamed over the old, so that
/// two runs at once never leave half a file. Best effort: a file that cannot be written only leaves
/// the next run in `slow`'s order.
fn saveTimes(
    arena: std.mem.Allocator,
    io: Io,
    path: []const u8,
    run: *const Run,
    last_ms: std.StringHashMapUnmanaged(u32),
) void {
    var times = last_ms.clone(arena) catch return;
    for (run.names, run.took_ns, run.began_ns) |name, ns, began| {
        if (began == 0) continue; // not run here
        if (std.mem.indexOfScalar(u8, name, '\n') != null) continue;
        const ms: u32 = @intCast(@min(ns / std.time.ns_per_ms, std.math.maxInt(u32)));
        times.put(arena, name, ms) catch return;
    }
    var text: std.ArrayList(u8) = .empty;
    var it = times.iterator();
    while (it.next()) |e| text.print(arena, "{d} {s}\n", .{ e.value_ptr.*, e.key_ptr.* }) catch return;
    var random: [8]u8 = undefined;
    io.random(&random);
    const tmp = std.fmt.allocPrint(arena, "{s}.{x}", .{ path, random }) catch return;
    const cwd = Io.Dir.cwd();
    cwd.writeFile(io, .{ .sub_path = tmp, .data = text.items, .flags = .{ .exclusive = true } }) catch return;
    // The times only order the next run: one that cannot be kept is said, not fatal.
    cwd.rename(tmp, cwd, path, io) catch {
        cwd.deleteFile(io, tmp) catch |err| std.debug.print("test_shards: {s} is left over: {t}\n", .{ tmp, err });
    };
}

test "the times of one run order the next, longest first, and the tests it did not see keep their place" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/times", .{tmp.sub_path});
    const names = [_][]const u8{ "quick", "new slow", "long", "new", "longest" };
    // No file yet: no times, and the order stays.
    var last = loadTimes(arena, io, path);
    try std.testing.expectEqual(@as(u32, 0), last.count());
    // A run of all but the two new ones; and an earlier time of a test since gone, which is kept.
    var run = try testRun(arena);
    run.names = &names;
    run.took_ns = try arena.dupe(u64, &.{ 5 * std.time.ns_per_ms, 0, 900 * std.time.ns_per_ms, 0, 3 * std.time.ns_per_s });
    run.began_ns = try arena.dupe(i128, &.{ 1, 0, 1, 0, 1 });
    try last.put(arena, "gone", 7);
    saveTimes(arena, io, path, &run, last);
    last = loadTimes(arena, io, path);
    try std.testing.expectEqual(@as(u32, 4), last.count());
    try std.testing.expectEqual(@as(?u32, 3000), last.get("longest"));
    try std.testing.expectEqual(@as(?u32, 7), last.get("gone"));
    var order = [_]u32{ 1, 0, 2, 3, 4 };
    longestFirst(&names, &order, last);
    try std.testing.expectEqualSlices(u32, &.{ 4, 2, 0, 1, 3 }, &order);
    // A line that does not parse is passed over; the rest are read.
    try tmp.dir.writeFile(io, .{ .sub_path = "times", .data = "12 long\nnot a time\n\n40x quick\n" });
    last = loadTimes(arena, io, path);
    try std.testing.expectEqual(@as(u32, 1), last.count());
    try std.testing.expectEqual(@as(?u32, 12), last.get("long"));
}

/// Which of `names` are in `part` (all of them without one): the heavy ones to the part with the
/// least weight so far, longest first (the table's order); every N-th of the other slow ones, and
/// every N-th of the rest, each counted on its own, so the slow ones are spread over the parts.
/// Each test is in exactly one of the N parts.
fn inPart(arena: std.mem.Allocator, names: []const []const u8, part: ?Part) ![]bool {
    const in_part = try arena.alloc(bool, names.len);
    const heavy_load = try arena.alloc(u64, if (part) |p| p.of else 0);
    @memset(heavy_load, 0);
    if (part) |p| {
        @memset(in_part, false);
        for (heavy) |h| for (names, 0..) |name, i| {
            if (!std.mem.endsWith(u8, name, h[1])) continue;
            var least: usize = 0;
            for (heavy_load, 0..) |load, k| {
                if (load < heavy_load[least]) least = k;
            }
            heavy_load[least] += h[0];
            in_part[i] = least == p.index;
        };
    }
    var slow_seen: usize = 0;
    var other_seen: usize = 0;
    for (names, in_part) |name, *in| {
        const p = part orelse {
            in.* = true;
            continue;
        };
        if (heavyWeight(name) != null) continue;
        const seen = if (slow(name)) &slow_seen else &other_seen;
        in.* = seen.* % p.of == p.index;
        seen.* += 1;
    }
    return in_part;
}

test "every test is in exactly one part, the heavy ones shared by weight" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    for (heavy) |h| try names.append(arena, try std.fmt.allocPrint(arena, "native.X.test.{s}", .{h[1]}));
    for (0..50) |i| {
        try names.append(arena, try std.fmt.allocPrint(arena, "native.Y.test.small {d}", .{i}));
        if (i % 7 == 0) try names.append(arena, try std.fmt.allocPrint(arena, "native.Y.test.a container job's ports {d}", .{i}));
    }
    for ([_]usize{ 1, 2, 3, 4 }) |of| {
        const counts = try arena.alloc(u8, names.items.len);
        @memset(counts, 0);
        for (0..of) |k| {
            const in = try inPart(arena, names.items, .{ .index = k, .of = of });
            for (in, counts) |x, *c| c.* += @intFromBool(x);
        }
        for (counts) |c| try std.testing.expectEqual(@as(u8, 1), c);
    }
    // CI's four parts: the heavy tests' weights differ by less than the lightest of them.
    var weight: [4]u32 = @splat(0);
    for (&weight, 0..) |*w, k| {
        const in = try inPart(arena, names.items, .{ .index = k, .of = weight.len });
        for (names.items, in) |name, x| {
            if (x) w.* += heavyWeight(name) orelse 0;
        }
    }
    try std.testing.expect(std.mem.max(u32, &weight) - std.mem.min(u32, &weight) < 20);
}

test "the heavy table is longest first, and a time far off its weight is reported" {
    // `inPart` shares the table out in its order: longest first is what makes it even.
    for (heavy[0 .. heavy.len - 1], heavy[1..]) |a, b| try std.testing.expect(a[0] >= b[0]);
    const s = std.time.ns_per_s;
    const listed = "native.X.test." ++ heavy[0][1];
    const listed_ns = @as(u64, heavy[0][0]) * (s / 10);
    // Within the margin either way: the table holds.
    try std.testing.expectEqual(@as(?u32, null), heavyDrift(listed, listed_ns + 59 * s));
    try std.testing.expectEqual(@as(?u32, null), heavyDrift(listed, listed_ns - 59 * s));
    try std.testing.expectEqual(@as(?u32, null), heavyDrift("native.Y.test.not listed", 59 * s));
    // Past it: the line the table should have, in tenths of a second, rounded.
    try std.testing.expectEqual(@as(?u32, heavy[0][0] + 600), heavyDrift(listed, listed_ns + 60 * s));
    try std.testing.expectEqual(@as(?u32, 0), heavyDrift(listed, 0));
    try std.testing.expectEqual(@as(?u32, 612), heavyDrift("native.Y.test.not listed", 61 * s + s / 5 - 1));
    // Only the tests that passed are weighed, and only reported: the run does not fail.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var run = try testRun(arena);
    run.names = &.{ "native.Y.test.not listed", "native.Y.test.skipped", "native.Y.test.quick", listed };
    run.took_ns = try arena.dupe(u64, &.{ 70 * s, 90 * s, s, listed_ns });
    run.ok = try arena.dupe(bool, &.{ true, false, true, true });
    try std.testing.expectEqualStrings("70.0\t0.0\t.{ 700, \"not listed\" },\n", try checkHeavy(arena, &run));
    try std.testing.expectEqual(@as(usize, 0), run.failed.load(.monotonic));
    // A machine twice as slow, every test twice as long: nothing moved, nothing named. The test
    // not listed is 70 s of the table's machine, as above.
    run.took_ns = try arena.dupe(u64, &.{ 140 * s, 180 * s, 2 * s, 2 * listed_ns });
    try std.testing.expectEqualStrings("70.0\t0.0\t.{ 700, \"not listed\" },\n", try checkHeavy(arena, &run));
    run.took_ns = try arena.dupe(u64, &.{ 2 * s, 180 * s, 2 * s, 2 * listed_ns });
    try std.testing.expectEqualStrings("", try checkHeavy(arena, &run));
}

test "every test is in exactly one part when the heavy table is stale or names repeat" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    // Only every third heavy test still exists: the table's other entries match nothing.
    for (heavy, 0..) |h, i| {
        if (i % 3 != 0) continue;
        const name = try std.fmt.allocPrint(arena, "native.X.test.{s}", .{h[1]});
        try names.append(arena, name);
        // The same name twice (two modules with a test of one name), and a longer name that ends
        // with a heavy entry's text, so it matches that entry too.
        if (i % 2 == 0) try names.append(arena, name);
        try names.append(arena, try std.fmt.allocPrint(arena, "native.Z.test.also {s}", .{h[1]}));
    }
    for (0..20) |i| {
        const small = try std.fmt.allocPrint(arena, "native.Y.test.small {d}", .{i});
        try names.append(arena, small);
        if (i % 4 == 0) try names.append(arena, small);
    }
    for ([_]usize{ 1, 2, 3, 4 }) |of| {
        const counts = try arena.alloc(u8, names.items.len);
        @memset(counts, 0);
        for (0..of) |k| {
            const in = try inPart(arena, names.items, .{ .index = k, .of = of });
            for (in, counts) |x, *c| c.* += @intFromBool(x);
        }
        for (counts) |c| try std.testing.expectEqual(@as(u8, 1), c);
    }
}

/// The tests that took longest, up to `slowest_shown` of those past `slowest_min_ns`: what holds
/// a run, or a part of one (ZIG_TEST_PART), back.
fn printSlowest(arena: std.mem.Allocator, run: *const Run) void {
    const order = arena.alloc(u32, run.took_ns.len) catch return;
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, run.took_ns, struct {
        fn longer(took: []const u64, a: u32, b: u32) bool {
            return took[a] > took[b];
        }
    }.longer);
    for (order[0..@min(slowest_shown, order.len)]) |i| {
        const ns = run.took_ns[i];
        if (ns < slowest_min_ns) break;
        const seconds = @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
        std.debug.print("slow: {d:.1} s {s}\n", .{ seconds, run.names[i] });
    }
}

/// ZIG_TEST_TIMES=1: every test's time and each shard's busy time, instead of the five slowest.
fn timesWanted(environ_map: *const std.process.Environ.Map) bool {
    const v = environ_map.get("ZIG_TEST_TIMES") orelse return false;
    return std.mem.eql(u8, v, "1");
}

fn printTimes(arena: std.mem.Allocator, run: *const Run, shards: usize) void {
    const order = arena.alloc(u32, run.took_ns.len) catch return;
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, run.took_ns, struct {
        fn longer(took: []const u64, a: u32, b: u32) bool {
            return took[a] > took[b];
        }
    }.longer);
    const busy = arena.alloc(u64, shards) catch return;
    const count = arena.alloc(usize, shards) catch return;
    @memset(busy, 0);
    @memset(count, 0);
    var total: u64 = 0;
    for (order) |i| {
        const ns = run.took_ns[i];
        if (ns == 0 and run.began_ns[i] == 0) continue; // not run here (a part, ThreadSanitizer)
        busy[run.shard_of[i]] += ns;
        count[run.shard_of[i]] += 1;
        total += ns;
        std.debug.print("time: {d:.3} s {s}\n", .{ @as(f64, @floatFromInt(ns)) / std.time.ns_per_s, run.names[i] });
    }
    for (busy, count, 0..) |b, c, s| {
        std.debug.print("shard {d}: {d:.1} s busy, {d} tests\n", .{ s + 1, @as(f64, @floatFromInt(b)) / std.time.ns_per_s, c });
    }
    std.debug.print("tests total: {d:.1} s summed\n", .{@as(f64, @floatFromInt(total)) / std.time.ns_per_s});
}

const slowest_shown = 5;
const slowest_min_ns = 2 * std.time.ns_per_s;

const Part = struct {
    /// 0-based: part K of N is index K-1.
    index: usize,
    of: usize,
};

/// ZIG_TEST_PART=K/N (1 <= K <= N), or null to run every test.
fn partOf(environ_map: *const std.process.Environ.Map) !?Part {
    const text = environ_map.get("ZIG_TEST_PART") orelse return null;
    if (text.len == 0) return null;
    bad: {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse break :bad;
        const k = std.fmt.parseUnsigned(usize, text[0..slash], 10) catch break :bad;
        const n = std.fmt.parseUnsigned(usize, text[slash + 1 ..], 10) catch break :bad;
        if (k == 0 or k > n) break :bad;
        return .{ .index = k - 1, .of = n };
    }
    std.debug.print("ZIG_TEST_PART={s}: K/N, with 1 <= K <= N\n", .{text});
    return error.InvalidPart;
}

/// ZIG_TEST_SHARDS, or the cores this process may use, no more than `max_shards_tsan` under
/// ThreadSanitizer. Twice as many as the cores were faster (on 4 cores of an
/// arm64 VM, native tests skipped: 27 s with 4 shards, 15 s with 8; on 4 x86_64 CPUs with them,
/// rootless: 88 s and 56 s), but native tests fail beside so many: the step cache's (a layer
/// missed that the test takes as durable) in 2 runs of 10, and on main a forked step's cancel in
/// 1 of 4. Measured 2026-12-14; none failed with as many shards as cores.
fn shardCount(environ_map: *const std.process.Environ.Map, tsan: bool) !Wanted {
    if (environ_map.get("ZIG_TEST_SHARDS")) |text| {
        const n = std.fmt.parseUnsigned(usize, text, 10) catch 0;
        if (n == 0) {
            std.debug.print("ZIG_TEST_SHARDS={s}: a number of shards, 1 or more\n", .{text});
            return error.InvalidShards;
        }
        return .{ .n = n, .why = "ZIG_TEST_SHARDS" };
    }
    return wantedOn(std.Thread.getCpuCount() catch 1, tsan);
}

/// How many shards to run if memory allows, and what says so.
const Wanted = struct { n: usize, why: []const u8 = "CPUs" };

fn wantedOn(cpus: usize, tsan: bool) Wanted {
    if (tsan and cpus > max_shards_tsan) return .{ .n = max_shards_tsan, .why = "at most under ThreadSanitizer" };
    return .{ .n = @min(cpus, max_shards) };
}

// The shards that fit in memory.

/// What a shard is taken to need, in MB, unless ZIG_TEST_SHARD_MB says. Under ThreadSanitizer
/// (ZIG_TEST_SANITIZE_THREAD=1, CI's Database tests job), each test process carries its shadow
/// memory and race history. The tests alone, compiled already, peaked at 0.82, 1.12 and 1.87 GB
/// with 1, 2 and 4 shards (zr-test2, 2026-12-19): 0.35 GB a shard over 0.45 GB, and 14 shards come
/// to 5.35 GB, past the 5.2 GB at which zr-rock's job was killed four seconds into its run. The
/// compile is one `zig test` and two `zig build-exe` whatever the cores, so only the run grows
/// with them. Whole steps need more: kingfisher's, compile and run, peaked at 14.4-15.1 GB with 32
/// shards (0.46 GB a shard), and zr-rock's was killed at 5.2 GB with 10 (#847, 2026-12-20), which
/// 384 MB a shard would still have chosen. At 512 MB it got 9 at 5.7 GB, with the job's Postgres
/// service and the compile's page cache beside them, and stalled at its limit (#851, 2026-12-20):
/// 5.72 GB for 9 shards is 0.64 GB each, all told. 640 MB gives it 7.
/// Without it, 32 shards' resident sets peaked at 1.2 GB together (Tests (x86_64), 2026-12-20).
const shard_mb_tsan = 640;
const shard_mb_plain = 128;
/// Kept back from the limit for what shares it beside the shards: this process, the job's other
/// processes (a database service), and the step's page cache that is slow to give back.
const reserve_mb = 1024;

/// The tightest memory this process may use, and where that came from.
const Memory = struct {
    mb: u64,
    /// "memory.max" (a cgroup's, this process's or one above it) or "MemAvailable".
    source: []const u8,
    /// What other cgroups under that memory.max held already (their anonymous memory), taken off
    /// `mb`: the other jobs of a runner whose jobs share one total.
    others_mb: u64 = 0,
};

/// `anon` of /sys/fs/cgroup<at>/memory.stat in bytes: memory the kernel cannot reclaim without
/// swap, unlike the page cache. Null when it cannot be read.
fn anonBytes(arena: std.mem.Allocator, io: Io, root: Io.Dir, at: []const u8) ?u64 {
    const file = std.fmt.allocPrint(arena, "sys/fs/cgroup{s}/memory.stat", .{if (std.mem.eql(u8, at, "/")) "" else at}) catch return null;
    const text = readProcFile(arena, io, root, file) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "anon ")) continue;
        return std.fmt.parseUnsigned(u64, std.mem.trim(u8, line["anon ".len..], " "), 10) catch null;
    }
    return null;
}

/// The tightest of `memory.max` up this process's cgroup path (cgroup v2: the line `0::/path` of
/// /proc/self/cgroup, then /sys/fs/cgroup/<path>/memory.max and each parent's), and of
/// /proc/meminfo's MemAvailable. `root` is `/`, or a test's directory of fixture files. Null when
/// none can be read.
fn memoryLimit(arena: std.mem.Allocator, io: Io, root: Io.Dir) ?Memory {
    var best: ?Memory = null;
    if (readProcFile(arena, io, root, "proc/self/cgroup")) |text| {
        if (cgroupPath(text)) |path| {
            var at = path;
            // The anonymous memory of the cgroup on this process's path one level down: what a
            // level holds beyond it is its other children's (other jobs beside this one, as on a
            // runner whose jobs share one total), and not this process's to have.
            var below_anon: ?u64 = null;
            while (true) {
                const here_anon = anonBytes(arena, io, root, at);
                const others: u64 = if (here_anon != null and below_anon != null) here_anon.? -| below_anon.? else 0;
                below_anon = here_anon;
                const file = std.fmt.allocPrint(arena, "sys/fs/cgroup{s}/memory.max", .{at}) catch break;
                if (readProcFile(arena, io, root, file)) |max| {
                    const bytes = std.fmt.parseUnsigned(u64, std.mem.trim(u8, max, " \n"), 10) catch null;
                    if (bytes) |b| {
                        const room = (b -| others) / bytes_per_mb;
                        if (best == null or room < best.?.mb) {
                            best = .{
                                .mb = room,
                                .source = if (others >= bytes_per_mb) "memory.max, less what other jobs hold," else "memory.max",
                                .others_mb = others / bytes_per_mb,
                            };
                        }
                    }
                } else |_| {}
                if (at.len <= 1) break;
                const slash = std.mem.lastIndexOfScalar(u8, at, '/') orelse break;
                at = if (slash == 0) "/" else at[0..slash];
            }
        }
    } else |_| {}
    if (readProcFile(arena, io, root, "proc/meminfo")) |text| {
        if (memAvailableMb(text)) |avail| if (best == null or avail < best.?.mb) {
            best = .{ .mb = avail, .source = "MemAvailable" };
        };
    } else |_| {}
    return best;
}

const bytes_per_mb = 1 << 20;

/// A file of /proc or /sys, read to its end: they report a size of 0, which `readFileAlloc` takes
/// at its word.
fn readProcFile(arena: std.mem.Allocator, io: Io, root: Io.Dir, path: []const u8) ![]u8 {
    const file = try root.openFile(io, path, .{});
    defer file.close(io);
    var buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(arena, .limited(64 << 10));
}

/// The cgroup v2 path in /proc/self/cgroup's text (`0::/a/b`), or null (cgroup v1 alone).
fn cgroupPath(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "0::/")) return line["0::".len..];
    }
    return null;
}

/// MemAvailable in /proc/meminfo's text (`MemAvailable:   4328000 kB`), in MB.
fn memAvailableMb(text: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemAvailable:")) continue;
        var words = std.mem.tokenizeScalar(u8, line["MemAvailable:".len..], ' ');
        const kb = std.fmt.parseUnsigned(u64, words.next() orelse return null, 10) catch return null;
        return kb / 1024;
    }
    return null;
}

/// The shards that fit: no more than `wanted` (`Wanted`), and no more than
/// the memory left after `reserve_mb` holds at `shard_mb` each; one at least, however little
/// there is, as a job fails only where there is no room for the tests at all. Unknown memory
/// leaves `wanted`.
fn fitShards(wanted: usize, memory: ?Memory, shard_mb: u64) usize {
    const m = memory orelse return wanted;
    const room = if (m.mb > reserve_mb) m.mb - reserve_mb else 0;
    const fit = room / @max(shard_mb, 1);
    return @max(1, @min(wanted, fit));
}

/// The MB a shard is taken to need: ZIG_TEST_SHARD_MB, or by whether the tests run under
/// ThreadSanitizer.
fn shardMb(environ_map: *const std.process.Environ.Map, tsan: bool) !u64 {
    if (environ_map.get("ZIG_TEST_SHARD_MB")) |text| {
        const n = std.fmt.parseUnsigned(u64, text, 10) catch 0;
        if (n == 0) {
            std.debug.print("ZIG_TEST_SHARD_MB={s}: the memory one shard needs, in MB, 1 or more\n", .{text});
            return error.InvalidShardMb;
        }
        return n;
    }
    return if (tsan) shard_mb_tsan else shard_mb_plain;
}

/// `wanted` shards (`shardCount`) cut to the memory there is, with one line saying what was
/// chosen and why. ZIG_TEST_SHARDS is taken as asked: it is said when it does not fit.
fn shardsInMemory(
    arena: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    wanted: Wanted,
    tsan: bool,
) !usize {
    const shard_mb = try shardMb(environ_map, tsan);
    var root = Io.Dir.cwd().openDir(io, "/", .{}) catch null;
    defer if (root) |*r| r.close(io);
    const memory = if (root) |r| memoryLimit(arena, io, r) else null;
    const fit = fitShards(wanted.n, memory, shard_mb);
    const asked = environ_map.get("ZIG_TEST_SHARDS") != null;
    const chosen = if (asked) wanted.n else fit;
    var buf: [256]u8 = undefined;
    std.debug.print("test shards: {s}\n", .{describeShards(&buf, chosen, wanted, asked, memory, shard_mb)});
    return chosen;
}

/// The line `shardsInMemory` prints, after "test shards: ".
fn describeShards(buf: []u8, chosen: usize, wanted: Wanted, asked: bool, memory: ?Memory, shard_mb: u64) []const u8 {
    const m = memory orelse
        return std.fmt.bufPrint(buf, "{d} ({d} {s}; memory unknown)", .{ chosen, wanted.n, wanted.why }) catch "";
    const fit = fitShards(wanted.n, memory, shard_mb);
    const gb_limit = @as(f64, @floatFromInt(m.mb)) / 1024;
    const gb_shard = @as(f64, @floatFromInt(shard_mb)) / 1024;
    const gb_reserve = @as(f64, @floatFromInt(reserve_mb)) / 1024;
    if (fit >= wanted.n)
        return std.fmt.bufPrint(buf, "{d} ({d} {s}; {d:.1} GB {s} has room for them at {d:.2} GB a shard, {d:.1} GB kept back)", .{
            chosen, wanted.n, wanted.why, gb_limit, m.source, gb_shard, gb_reserve,
        }) catch "";
    if (asked)
        return std.fmt.bufPrint(buf, "{d} (ZIG_TEST_SHARDS, as asked, though {d:.1} GB {s} has room for {d} at {d:.2} GB a shard, {d:.1} GB kept back)", .{
            chosen, gb_limit, m.source, fit, gb_shard, gb_reserve,
        }) catch "";
    return std.fmt.bufPrint(buf, "{d} ({d} {s}, {d:.1} GB {s} at {d:.2} GB a shard, {d:.1} GB kept back)", .{
        chosen, wanted.n, wanted.why, gb_limit, m.source, gb_shard, gb_reserve,
    }) catch "";
}

/// Fixture files under `dir`, as `memoryLimit` reads them: `files` is path, contents, ...
fn writeFixture(dir: Io.Dir, files: []const [2][]const u8) !void {
    const io = std.testing.io;
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
}

test "memoryLimit takes the tightest memory.max up the cgroup path, or MemAvailable below it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // zr-rock's Database tests: the step's cgroup unlimited, the job's 5.2 GB, all jobs' 5.7 GB.
    try writeFixture(tmp.dir, &.{
        .{ "proc/self/cgroup", "0::/system.slice/zr.service/jobs/j1/steps\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/j1/steps/memory.max", "max\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/j1/memory.max", "5583457484\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/memory.max", "6120328396\n" },
        .{ "sys/fs/cgroup/system.slice/memory.max", "max\n" },
        .{ "proc/meminfo", "MemTotal:       24000000 kB\nMemAvailable:   20000000 kB\n" },
    });
    const job = memoryLimit(arena, io, tmp.dir).?;
    try std.testing.expectEqual(@as(u64, 5324), job.mb);
    try std.testing.expectEqualStrings("memory.max", job.source);
    // A parent tighter than the job's own cgroup wins.
    try writeFixture(tmp.dir, &.{.{ "sys/fs/cgroup/system.slice/memory.max", "3221225472\n" }});
    try std.testing.expectEqual(@as(u64, 3072), memoryLimit(arena, io, tmp.dir).?.mb);
    // The host's available memory below every limit wins.
    try writeFixture(tmp.dir, &.{.{ "proc/meminfo", "MemTotal:       24000000 kB\nMemAvailable:    2097152 kB\n" }});
    const host = memoryLimit(arena, io, tmp.dir).?;
    try std.testing.expectEqual(@as(u64, 2048), host.mb);
    try std.testing.expectEqualStrings("MemAvailable", host.source);
}

test "memoryLimit with no limit on the path is MemAvailable, and with nothing to read unknown" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(@as(?Memory, null), memoryLimit(arena, io, tmp.dir));
    // GitHub's hosted runner: a session's cgroup with no limits, 16 GB of memory.
    try writeFixture(tmp.dir, &.{
        .{ "proc/self/cgroup", "0::/user.slice/user-1001.slice/session-1.scope\n" },
        .{ "sys/fs/cgroup/user.slice/user-1001.slice/session-1.scope/memory.max", "max\n" },
        .{ "sys/fs/cgroup/user.slice/memory.max", "max\n" },
        .{ "proc/meminfo", "MemTotal:       16374000 kB\nMemFree:         9000000 kB\nMemAvailable:   14680064 kB\n" },
    });
    const m = memoryLimit(arena, io, tmp.dir).?;
    try std.testing.expectEqual(@as(u64, 14336), m.mb);
    try std.testing.expectEqualStrings("MemAvailable", m.source);
    // This machine's own files, which report a size of 0: MemAvailable at least is read.
    var root = try Io.Dir.cwd().openDir(io, "/", .{});
    defer root.close(io);
    try std.testing.expect(memoryLimit(arena, io, root).?.mb > 0);
    // cgroup v1 alone: no `0::` line, so no path to walk.
    try std.testing.expectEqual(@as(?[]const u8, null), cgroupPath("12:memory:/x\n1:cpu:/x\n"));
    try std.testing.expectEqualStrings("/", cgroupPath("0::/\n").?);
}

test "fitShards: the cores where memory is plenty, fewer where it is not, never none" {
    // kingfisher: 32 threads, the job's 28.2 GB.
    try std.testing.expectEqual(@as(usize, 32), fitShards(32, .{ .mb = 28876, .source = "memory.max" }, shard_mb_tsan));
    // GitHub's hosted runner: 4 CPUs, about 14 GB available of 16.
    try std.testing.expectEqual(@as(usize, 4), fitShards(4, .{ .mb = 14336, .source = "MemAvailable" }, shard_mb_tsan));
    // razorbill: 4 cores, the job's 3.1 GB: 3 under ThreadSanitizer.
    try std.testing.expectEqual(@as(usize, 4), fitShards(4, .{ .mb = 3174, .source = "memory.max" }, shard_mb_plain));
    try std.testing.expectEqual(@as(usize, 3), fitShards(4, .{ .mb = 3174, .source = "memory.max" }, shard_mb_tsan));
    // zr-rock: 14 vCPUs, under ThreadSanitizer: 6 at 5.2 GB and 7 at 5.7 GB, not the 14 or the 10 that
    // were killed, nor the 9 that stalled.
    try std.testing.expectEqual(@as(usize, 6), fitShards(14, .{ .mb = 5324, .source = "memory.max" }, shard_mb_tsan));
    try std.testing.expectEqual(@as(usize, 7), fitShards(14, .{ .mb = 5836, .source = "memory.max" }, shard_mb_tsan));
    // Without it, all 14.
    try std.testing.expectEqual(@as(usize, 14), fitShards(14, .{ .mb = 5324, .source = "memory.max" }, shard_mb_plain));
    // Less than the reserve: one shard still, the tests run.
    try std.testing.expectEqual(@as(usize, 1), fitShards(14, .{ .mb = 600, .source = "memory.max" }, shard_mb_tsan));
    // Unknown memory: the cores.
    try std.testing.expectEqual(@as(usize, 10), fitShards(10, null, shard_mb_tsan));
}

test "ThreadSanitizer's shards stop at the most that are faster, and the line says so" {
    try std.testing.expectEqual(@as(usize, 32), wantedOn(32, false).n);
    try std.testing.expectEqual(@as(usize, 4), wantedOn(4, true).n);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "16 (16 at most under ThreadSanitizer; 22.9 GB MemAvailable has room for them at 0.63 GB a shard, 1.0 GB kept back)",
        describeShards(&buf, 16, wantedOn(32, true), false, .{ .mb = 23450, .source = "MemAvailable" }, shard_mb_tsan),
    );
}

test "the shards line says what was chosen and why" {
    var buf: [256]u8 = undefined;
    const rock: Memory = .{ .mb = 5324, .source = "memory.max" };
    try std.testing.expectEqualStrings(
        "6 (14 CPUs, 5.2 GB memory.max at 0.63 GB a shard, 1.0 GB kept back)",
        describeShards(&buf, 6, .{ .n = 14 }, false, rock, shard_mb_tsan),
    );
    try std.testing.expectEqualStrings(
        "32 (32 CPUs; 28.2 GB memory.max has room for them at 0.63 GB a shard, 1.0 GB kept back)",
        describeShards(&buf, 32, .{ .n = 32 }, false, .{ .mb = 28876, .source = "memory.max" }, shard_mb_tsan),
    );
    try std.testing.expectEqualStrings(
        "14 (ZIG_TEST_SHARDS, as asked, though 5.2 GB memory.max has room for 6 at 0.63 GB a shard, 1.0 GB kept back)",
        describeShards(&buf, 14, .{ .n = 14, .why = "ZIG_TEST_SHARDS" }, true, rock, shard_mb_tsan),
    );
    try std.testing.expectEqualStrings("4 (4 CPUs; memory unknown)", describeShards(&buf, 4, .{ .n = 4 }, false, null, shard_mb_tsan));
}

test "ZIG_TEST_SHARD_MB sets a shard's memory, ThreadSanitizer's default otherwise" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(u64, shard_mb_plain), try shardMb(&env, false));
    try std.testing.expectEqual(@as(u64, shard_mb_tsan), try shardMb(&env, true));
    try env.put("ZIG_TEST_SHARD_MB", "800");
    try std.testing.expectEqual(@as(u64, 800), try shardMb(&env, true));
    try env.put("ZIG_TEST_SHARD_MB", "0");
    try std.testing.expectError(error.InvalidShardMb, shardMb(&env, false));
}

/// One shard's thread: tests until none are left. The first to find the serial tests free takes
/// them all, one after another, and then joins the others.
fn work(run: *Run, id: u8, started: ?Shard) void {
    var shard: ?Shard = started;
    defer if (shard) |*s| s.finish(run);
    while (true) {
        const index: u32 = i: {
            if (run.next_alone.load(.monotonic) < run.alone.len and run.alone_lock.tryLock()) {
                defer run.alone_lock.unlock(run.io);
                while (true) {
                    const n = run.next_alone.fetchAdd(1, .monotonic);
                    if (n >= run.alone.len) break;
                    runOne(run, &shard, id, run.alone[n]);
                }
            }
            const n = run.next_free.fetchAdd(1, .monotonic);
            if (n >= run.free.len) return;
            break :i run.free[n];
        };
        runOne(run, &shard, id, index);
    }
}

fn runOne(run: *Run, shard: *?Shard, id: u8, index: u32) void {
    run.shard_of[index] = id;
    run.running_ms[index].store(@max(1, awakeMs(run.io)), .release);
    defer run.running_ms[index].store(0, .release);
    if (shard.* == null) shard.* = Shard.start(run.gpa, run.io, run.argv) catch |e| {
        _ = run.failed.fetchAdd(1, .monotonic);
        say(run, index, "the test binary did not start: {t}\n", .{e});
        return;
    };
    const s = &shard.*.?;
    const t0 = Io.Clock.awake.now(run.io);
    run.began_ns[index] = Io.Clock.real.now(run.io).toNanoseconds();
    defer {
        run.took_ns[index] = @intCast(t0.durationTo(Io.Clock.awake.now(run.io)).toNanoseconds());
        run.ended_ns[index] = Io.Clock.real.now(run.io).toNanoseconds();
    }
    const results = s.run(index) catch {
        // The shard is gone, from a panic or a signal; what it said last is in its file.
        _ = run.failed.fetchAdd(1, .monotonic);
        const last = s.output(run.gpa, run.io) catch "";
        defer run.gpa.free(last);
        say(run, index, "the test ended its process ({s})\n{s}", .{ s.wait(run.io), last });
        shard.* = null;
        return;
    };
    const text = s.output(run.gpa, run.io) catch "";
    defer run.gpa.free(text);
    const flags = results.flags;
    // As the build system counts them: an error logged or memory leaked fails a test that passed.
    // So does a ThreadSanitizer report, which the sanitizer only prints (the process would end
    // with a status that `finish` checks, but a report belongs to the test that ran).
    const raced = std.mem.indexOf(u8, text, race_report) != null;
    if (flags.status == .fail or flags.log_err_count != 0 or flags.leak_count != 0 or raced) {
        _ = run.failed.fetchAdd(1, .monotonic);
        s.raced = s.raced or raced;
        say(run, index, "{s}{s}{s}{s}", .{
            text,
            if (flags.log_err_count != 0) "error(s) were logged\n" else "",
            if (flags.leak_count != 0) "memory leaked\n" else "",
            if (raced) "a data race was reported\n" else "",
        });
    } else if (flags.status == .skip) {
        _ = run.skipped.fetchAdd(1, .monotonic);
        // On one line, with why when the test said it (a native one that cannot make a sandbox).
        // One that did not is named too: a test that never runs anywhere has to be seen.
        const said = std.mem.trim(u8, text, " \r\n");
        const why = if (said.len > 0) said else "the test does not say why";
        {
            const line = run.gpa.dupe(u8, why) catch return;
            defer run.gpa.free(line);
            std.mem.replaceScalar(u8, line, '\n', ' ');
            run.say_lock.lockUncancelable(run.io);
            defer run.say_lock.unlock(run.io);
            std.debug.print("{d}/{d} {s}...SKIP ({s})\n", .{
                index + 1, run.names.len, run.names[index], line,
            });
        }
    } else {
        _ = run.passed.fetchAdd(1, .monotonic);
        run.ok[index] = true;
    }
}

/// What ThreadSanitizer prints for a race, on the shard's stderr.
const race_report = "WARNING: ThreadSanitizer";

/// A failed test: its place in the run and its name, as the stock runner says them, then `what`.
fn say(run: *Run, index: u32, comptime what: []const u8, args: anytype) void {
    run.say_lock.lockUncancelable(run.io);
    defer run.say_lock.unlock(run.io);
    const name = run.names[index];
    std.debug.print("{d}/{d} {s}...FAIL\n", .{ index + 1, run.names.len, name });
    std.debug.print(what, args);
}

/// A copy of the test binary serving the test runner's protocol on pipes, its stderr in a file.
const Shard = struct {
    child: std.process.Child,
    err: Io.File,
    err_at: u64 = 0,
    /// A test of this shard failed on a race report, which the process's own status repeats.
    raced: bool = false,
    reader: *Io.File.Reader,
    writer: *Io.File.Writer,

    fn start(gpa: std.mem.Allocator, io: Io, argv: []const []const u8) !Shard {
        // Unlinked at once: the child and this keep it open.
        var random: [8]u8 = undefined;
        io.random(&random);
        const path = try std.fmt.allocPrint(gpa, "/tmp/zig-test-shard-{x}", .{random});
        defer gpa.free(path);
        const err = try Io.Dir.cwd().createFile(io, path, .{ .read = true, .exclusive = true });
        errdefer err.close(io);
        Io.Dir.cwd().deleteFile(io, path) catch {};
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .{ .file = err },
            .environ_map = child_env,
        });
        errdefer child.kill(io);
        const reader = try gpa.create(Io.File.Reader);
        reader.* = .initStreaming(child.stdout.?, io, try gpa.alloc(u8, 4096));
        const writer = try gpa.create(Io.File.Writer);
        writer.* = .initStreaming(child.stdin.?, io, try gpa.alloc(u8, 64));
        var shard: Shard = .{ .child = child, .err = err, .reader = reader, .writer = writer };
        // Its first word is its Zig's version.
        const hello = try shard.header();
        if (hello.tag != .zig_version) return error.UnexpectedMessage;
        try reader.interface.discardAll(hello.bytes_len);
        return shard;
    }

    fn header(s: *Shard) !Reply {
        return s.reader.interface.takeStruct(Reply, .little);
    }

    /// The names of the binary's tests, in the order its indexes count them.
    fn testNames(s: *Shard, arena: std.mem.Allocator) ![]const []const u8 {
        const out = &s.writer.interface;
        try out.writeStruct(Request{ .tag = .query_test_metadata, .bytes_len = 0 }, .little);
        try out.flush();
        const hdr = try s.header();
        if (hdr.tag != .test_metadata) return error.UnexpectedMessage;
        const body = try arena.alloc(u8, hdr.bytes_len);
        try s.reader.interface.readSliceAll(body);
        const meta_len = @sizeOf(std.zig.Server.Message.TestMetadata);
        const meta = std.mem.bytesToValue(std.zig.Server.Message.TestMetadata, body[0..meta_len]);
        const strings = body[meta_len + 8 * meta.tests_len ..][0..meta.string_bytes_len];
        const names = try arena.alloc([]const u8, meta.tests_len);
        for (names, 0..) |*name, i| {
            const at = std.mem.readInt(u32, body[meta_len + 4 * i ..][0..4], .little);
            name.* = std.mem.sliceTo(strings[at..], 0);
        }
        return names;
    }

    /// Runs one test and waits for its result.
    fn run(s: *Shard, index: u32) !Results {
        const out = &s.writer.interface;
        try out.writeStruct(Request{ .tag = .run_test, .bytes_len = 4 }, .little);
        try out.writeInt(u32, index, .little);
        try out.flush();
        while (true) {
            const hdr = try s.header();
            switch (hdr.tag) {
                .test_started => try s.reader.interface.discardAll(hdr.bytes_len),
                .test_results => {
                    const results = try s.reader.interface.takeStruct(Results, .little);
                    if (results.index != index) return error.UnexpectedMessage;
                    return results;
                },
                else => return error.UnexpectedMessage,
            }
        }
    }

    /// What the shard wrote to stderr since the last call. Owned by the caller.
    fn output(s: *Shard, gpa: std.mem.Allocator, io: Io) ![]u8 {
        const size = (try s.err.stat(io)).size;
        const text = try gpa.alloc(u8, size - s.err_at);
        errdefer gpa.free(text);
        if (try s.err.readPositionalAll(io, text, s.err_at) != text.len) return error.EndOfStream;
        s.err_at += text.len;
        return text;
    }

    /// How a shard that ended ended.
    fn wait(s: *Shard, io: Io) []const u8 {
        const term = s.child.wait(io) catch return "unknown";
        s.err.close(io);
        return switch (term) {
            .exited => "exited",
            .signal => "killed by a signal",
            else => "stopped",
        };
    }

    /// Ends a shard that the run is done with, and fails the run if the process did not end well:
    /// ThreadSanitizer reports found after the last test (a thread still running, an exit-time
    /// check) leave it with a status, and its text is on stderr, unread until now.
    fn finish(s: *Shard, job: *Run) void {
        const term = s.end(job.io);
        const ok = if (term) |t| switch (t) {
            .exited => |code| code == 0,
            else => false,
        } else false;
        if (!ok and !s.raced) {
            _ = job.failed.fetchAdd(1, .monotonic);
            const rest = s.output(job.gpa, job.io) catch "";
            defer if (rest.len > 0) job.gpa.free(rest);
            job.say_lock.lockUncancelable(job.io);
            defer job.say_lock.unlock(job.io);
            std.debug.print("a test binary ended with a failing status after its last test\n{s}", .{rest});
        }
        s.err.close(job.io);
    }

    /// Asks the shard to exit and waits for it.
    fn end(s: *Shard, io: Io) ?std.process.Child.Term {
        s.writer.interface.writeStruct(Request{ .tag = .exit, .bytes_len = 0 }, .little) catch {};
        s.writer.interface.flush() catch {};
        s.child.stdin.?.close(io);
        s.child.stdin = null;
        return s.child.wait(io) catch null;
    }

    fn stop(s: *Shard, io: Io) void {
        _ = s.end(io);
        s.err.close(io);
    }
};

// The leak check.

const linux = std.os.linux;
const tmp_path = ".zig-cache/tmp";
const coarse_ns = 50 * std.time.ns_per_ms;

/// ZIG_TEST_SWEEP_AGE_S, default half an hour.
fn ageOf(environ_map: *const std.process.Environ.Map) i64 {
    const text = environ_map.get("ZIG_TEST_SWEEP_AGE_S") orelse return 1800;
    return std.fmt.parseInt(i64, text, 10) catch 1800;
}

/// The names in `tmp` (`tmp_path`, or a directory of a test's own); none when it is not there.
fn tmpNames(arena: std.mem.Allocator, io: Io, tmp: []const u8) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var dir = Io.Dir.cwd().openDir(io, tmp, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const name = arena.dupe(u8, e.name) catch return names.items;
        names.append(arena, name) catch return names.items;
    }
    return names.items;
}

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// What a directory held: how deep it went, and the first paths of it (to a depth of 6).
const Found = struct {
    depth: usize = 0,
    paths: std.ArrayList([]const u8) = .empty,
};

/// Removes the directory `name` of `parent`, and what is in it, however deep: from the bottom, by
/// names relative to a descriptor, going up through `..` (the full path of the deepest is too long
/// to name). Best effort: what cannot be removed stays, and is said.
fn wipe(arena: std.mem.Allocator, io: Io, parent: linux.fd_t, name: [:0]const u8, found: *Found) void {
    var names: std.ArrayList([:0]const u8) = .empty;
    var cur = openDirAt(parent, name) orelse return;
    defer _ = linux.close(cur);
    while (true) {
        const first: ?[:0]const u8 = first: {
            const again = openDirAt(cur, ".") orelse return;
            defer _ = linux.close(again);
            var d: Io.Dir = .{ .handle = again };
            var it = d.iterate();
            const e = (it.next(io) catch return) orelse break :first null;
            break :first arena.dupeSentinel(u8, e.name, 0) catch return;
        };
        if (first) |entry| {
            found.depth = @max(found.depth, names.items.len + 1);
            if (names.items.len < 6 and found.paths.items.len < 10) {
                var path: std.ArrayList(u8) = .empty;
                for (names.items) |n| path.print(arena, "{s}/", .{n}) catch return;
                path.appendSlice(arena, entry) catch return;
                found.paths.append(arena, path.items) catch return;
            }
            switch (linux.errno(linux.unlinkat(cur, entry, 0))) {
                .SUCCESS => continue,
                .ISDIR, .PERM => {},
                else => return,
            }
            const down = openDirAt(cur, entry) orelse return;
            _ = linux.close(cur);
            cur = down;
            names.append(arena, entry) catch return;
        } else {
            const dir_name = names.pop() orelse break;
            const up = openDirAt(cur, "..") orelse return;
            _ = linux.close(cur);
            cur = up;
            if (linux.errno(linux.unlinkat(cur, dir_name, linux.AT.REMOVEDIR)) != .SUCCESS) return;
        }
    }
    _ = linux.close(cur);
    cur = -1;
    _ = linux.unlinkat(parent, name, linux.AT.REMOVEDIR);
}

fn openDirAt(parent: linux.fd_t, name: [*:0]const u8) ?linux.fd_t {
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const rc = linux.openat(parent, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// Directories an earlier run left, older than `age_s`, removed: a run killed in the middle (a
/// timeout, the OOM killer) could not remove its own. Not one a process holds open (or may: see
/// `heldOpen`): a long test of another run is no leftover. Each removal is said on `out`.
fn sweepStale(arena: std.mem.Allocator, io: Io, tmp_dir: []const u8, age_s: i64, procs: Procs, out: *Io.Writer) Io.Writer.Error!void {
    var tmp = Io.Dir.cwd().openDir(io, tmp_dir, .{ .iterate = true }) catch return;
    defer tmp.close(io);
    const now_s = Io.Clock.real.now(io).toSeconds();
    for (tmpNames(arena, io, tmp_dir)) |name| {
        const st = tmp.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
        if (now_s - st.mtime.toSeconds() < age_s) continue;
        if (heldOpen(arena, io, tmp_dir, name, procs) != .no) continue;
        var found: Found = .{};
        const z = arena.dupeSentinel(u8, name, 0) catch continue;
        wipe(arena, io, tmp.handle, z, &found);
        try out.print("test_shards: removed {s}/{s}, left by an earlier run (depth {d})\n", .{ tmp_dir, name, found.depth });
    }
}

/// What the run left in `.zig-cache/tmp` beyond what was there at its start (`kept`): reported, its
/// owner among the tests that ran then named, and removed. The run fails. The report is on `out`.
fn leakCheck(arena: std.mem.Allocator, run: *Run, tmp_dir: []const u8, kept: []const []const u8, procs: Procs, out: *Io.Writer) Io.Writer.Error!void {
    const io = run.io;
    var tmp = Io.Dir.cwd().openDir(io, tmp_dir, .{ .iterate = true }) catch return;
    defer tmp.close(io);
    for (tmpNames(arena, io, tmp_dir)) |name| {
        if (inList(kept, name)) continue;
        // Another run's, in this directory at the same time, has a process holding it open. One
        // that may have (`heldOpen`: a test of another user, which /proc hides) is not this run's
        // to report either: whatever is new here was made after this run began, so nothing tells
        // whose it is. The check is then blind to that directory, which is said, not failed.
        switch (heldOpen(arena, io, tmp_dir, name, procs)) {
            .yes => continue,
            .maybe => {
                try out.print("test_shards: {s}/{s} is new, and a test of another user may hold it: not checked\n", .{ tmp_dir, name });
                continue;
            },
            .no => {},
        }
        const z = arena.dupeSentinel(u8, name, 0) catch continue;
        // When it was made: the tests running then, one of which left it.
        var born_ns: i128 = 0;
        var sx: linux.Statx = undefined;
        if (linux.errno(linux.statx(tmp.handle, z, linux.AT.SYMLINK_NOFOLLOW, .{ .BTIME = true }, &sx)) == .SUCCESS)
            born_ns = @as(i128, sx.btime.sec) * std.time.ns_per_s + sx.btime.nsec;
        var owners: std.ArrayList(u32) = .empty;
        // Set when memory ran out while listing them: the report then says its list is incomplete.
        var owners_short = false;
        for (0..run.names.len) |i| {
            if (run.began_ns[i] == 0) continue;
            // A creation time is the kernel's coarse clock, a few milliseconds behind this one.
            if (run.began_ns[i] - coarse_ns <= born_ns and born_ns <= run.ended_ns[i]) owners.append(arena, @intCast(i)) catch {
                owners_short = true;
            };
        }
        var found: Found = .{};
        wipe(arena, io, tmp.handle, z, &found);
        // A test that leaves its directory on purpose, and nothing else running then.
        var allowed = owners.items.len > 0 and !owners_short;
        for (owners.items) |i| {
            var listed = false;
            for (leaves_state) |t| listed = listed or std.mem.endsWith(u8, run.names[i], t);
            allowed = allowed and listed;
        }
        if (allowed) continue;
        _ = run.failed.fetchAdd(1, .monotonic);
        try out.print("LEAK {s}/{s}: left in the tests' temporary directory (depth {d}); removed. ", .{ tmp_dir, name, found.depth });
        if (owners.items.len == 0) {
            try out.print("No test was running when it was made.\n", .{});
        } else {
            try out.print("Made while {s}: ", .{if (owners.items.len == 1) "this ran" else "these ran, one left it"});
            for (owners.items) |i| try out.print("\n  {s}", .{run.names[i]});
            if (owners_short) try out.print("\n  (more, not listed: out of memory)", .{});
            try out.print("\n", .{});
        }
        for (found.paths.items) |p| try out.print("  {s}/{s}\n", .{ name, p });
    }
}

const Held = enum { no, yes, maybe };

/// Whose open directories `heldOpen` looks at: every process's (a run), or only this one's (the
/// tests here, whose answers must not depend on what else runs on the machine: a root job's tests
/// beside them, which /proc hides, made every new directory `maybe`, and the leak and sweep tests
/// failed on CI's Pi).
const Procs = enum { all, this };

/// Whether a process has `<tmp_dir>/<name>` open (or a directory in it): a test running, in
/// another run that shares this directory. `maybe` when a process whose fds /proc hides from this
/// one (another user's: a root container's tests) looks like a test run (`looksLikeTests`) and none
/// that can be read holds it.
fn heldOpen(arena: std.mem.Allocator, io: Io, tmp_dir: []const u8, name: []const u8, procs: Procs) Held {
    const needle = std.fmt.allocPrint(arena, "{s}/{s}", .{ tmp_dir, name }) catch return .yes;
    if (procs == .this) return switch (holds(arena, io, "self", needle)) {
        .yes => .yes,
        .no, .hidden => .no,
    };
    var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return .no;
    defer proc.close(io);
    var hidden = false;
    var pids = proc.iterate();
    while (pids.next(io) catch null) |p| {
        _ = std.fmt.parseInt(u32, p.name, 10) catch continue;
        switch (holds(arena, io, p.name, needle)) {
            .yes => return .yes,
            .no => {},
            .hidden => hidden = true,
        }
    }
    return if (hidden) .maybe else .no;
}

/// Whether the process `pid` (a directory of /proc) has a descriptor whose path holds `needle`;
/// `hidden` when its descriptors cannot be read and it looks like a test run.
fn holds(arena: std.mem.Allocator, io: Io, pid: []const u8, needle: []const u8) enum { yes, no, hidden } {
    const fd_path = std.fmt.allocPrint(arena, "/proc/{s}/fd", .{pid}) catch return .yes;
    var fds = Io.Dir.cwd().openDir(io, fd_path, .{ .iterate = true }) catch |e| {
        if (e == error.AccessDenied or e == error.PermissionDenied) {
            const cmd_path = std.fmt.allocPrint(arena, "/proc/{s}/cmdline", .{pid}) catch return .yes;
            var buf: [4096]u8 = undefined;
            const cmd = Io.Dir.cwd().readFile(io, cmd_path, &buf) catch return .no;
            if (looksLikeTests(cmd)) return .hidden;
        }
        return .no;
    };
    defer fds.close(io);
    var it = fds.iterate();
    while (it.next(io) catch null) |e| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = fds.readLink(io, e.name, &buf) catch continue;
        if (std.mem.indexOf(u8, buf[0..n], needle) != null) return .yes;
    }
    return .no;
}

/// Whether a command line (NUL-separated arguments) is a test run: the shard runner, or a test
/// binary of the build cache.
fn looksLikeTests(cmdline: []const u8) bool {
    return std.mem.indexOf(u8, cmdline, "test_shards") != null or
        std.mem.indexOf(u8, cmdline, ".zig-cache") != null or
        std.mem.indexOf(u8, cmdline, "--listen=-") != null;
}

// Tests. Each works in a directory of its own under `.zig-cache/tmp` (`std.testing.tmpDir`), named
// to the functions above as the tests' temporary directory.

fn testRun(arena: std.mem.Allocator) !Run {
    return .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .argv = &.{},
        .names = &.{},
        .free = &.{},
        .alone = &.{},
        .took_ns = try arena.alloc(u64, 0),
        .shard_of = try arena.alloc(u8, 0),
        .ok = try arena.alloc(bool, 0),
        .began_ns = try arena.alloc(i128, 0),
        .ended_ns = try arena.alloc(i128, 0),
        .running_ms = try arena.alloc(std.atomic.Value(i64), 0),
    };
}

/// `depth` nested directories "a" in `parent`'s directory `name`, made by names relative to a
/// descriptor (the path is too long to name).
fn makeChain(parent: linux.fd_t, name: [:0]const u8, depth: usize) !void {
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(parent, name, 0o755)));
    var cur = openDirAt(parent, name) orelse return error.TestUnexpectedResult;
    for (0..depth) |_| {
        // A filesystem that will not make a chain so deep (overlayfs) skips the test.
        if (linux.errno(linux.mkdirat(cur, "a", 0o755)) != .SUCCESS) return error.SkipZigTest;
        const down = openDirAt(cur, "a") orelse return error.TestUnexpectedResult;
        _ = linux.close(cur);
        cur = down;
    }
    _ = linux.close(cur);
}

test "wipe removes a chain of directories too deep to name" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeChain(tmp.dir.handle, "deep", 5000);
    var found: Found = .{};
    wipe(a.allocator(), std.testing.io, tmp.dir.handle, "deep", &found);
    try std.testing.expectEqual(@as(usize, 5000), found.depth);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "deep", .{}));
}

test "leakCheck flags a directory the tests left, names it, removes it, and fails the run" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const where = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDir(std.testing.io, "kept", .default_dir);
    const kept = tmpNames(arena, std.testing.io, where);
    try tmp.dir.createDir(std.testing.io, "leaked", .default_dir);
    try makeChain(tmp.dir.handle, "leaked-deep", 300);
    var run = try testRun(arena);
    var report: Io.Writer.Allocating = .init(arena);
    try leakCheck(arena, &run, where, kept, .this, &report.writer);
    // The two new ones are leaks (with no test running when they were made); `kept` is not. The
    // report names both, the deep one with its depth and its first paths.
    try std.testing.expectEqual(@as(usize, 2), run.failed.load(.monotonic));
    const said = report.written();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, said, "LEAK "));
    try std.testing.expect(std.mem.indexOf(u8, said, "/leaked: left in the tests' temporary directory (depth 0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "/leaked-deep: left in the tests' temporary directory (depth 300)") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "  leaked-deep/a/a/a/a/a/a\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "kept") == null);
    try tmp.dir.access(std.testing.io, "kept", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "leaked", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "leaked-deep", .{}));
    // Nothing new, nothing reported.
    report.clearRetainingCapacity();
    try leakCheck(arena, &run, where, tmpNames(arena, std.testing.io, where), .this, &report.writer);
    try std.testing.expectEqual(@as(usize, 2), run.failed.load(.monotonic));
    try std.testing.expectEqualStrings("", report.written());
}

test "heldOpen sees a directory a process has open, and sweepStale and leakCheck leave it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const where = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const kept = tmpNames(arena, io, where);
    try tmp.dir.createDir(io, "busy", .default_dir);
    try tmp.dir.createDir(io, "idle", .default_dir);
    // This process holds `busy`, found among all of them too; the answer for `idle` is no (among
    // all, maybe where a process hidden from this one looks like a test run: never yes).
    var busy = try tmp.dir.openDir(io, "busy", .{});
    try std.testing.expectEqual(Held.yes, heldOpen(arena, io, where, "busy", .this));
    try std.testing.expectEqual(Held.yes, heldOpen(arena, io, where, "busy", .all));
    try std.testing.expectEqual(Held.no, heldOpen(arena, io, where, "idle", .this));
    try std.testing.expect(heldOpen(arena, io, where, "idle", .all) != .yes);
    // Both are "old" at age 0, but the one held is left alone.
    var report: Io.Writer.Allocating = .init(arena);
    try sweepStale(arena, io, where, 0, .this, &report.writer);
    try tmp.dir.access(io, "busy", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "idle", .{}));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "test_shards: removed {s}/idle, left by an earlier run (depth 0)\n", .{where}), report.written());
    report.clearRetainingCapacity();
    var run = try testRun(arena);
    try leakCheck(arena, &run, where, kept, .this, &report.writer);
    try tmp.dir.access(io, "busy", .{});
    try std.testing.expectEqual(@as(usize, 0), run.failed.load(.monotonic));
    try std.testing.expectEqualStrings("", report.written());
    busy.close(io);
    // Closed, it is a leftover as any other.
    try sweepStale(arena, io, where, 0, .this, &report.writer);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "busy", .{}));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "test_shards: removed {s}/busy, left by an earlier run (depth 0)\n", .{where}), report.written());
}

test "a command line that is a test run, and one that is not" {
    try std.testing.expect(looksLikeTests("/w/.zig-cache/o/abc/test\x00--listen=-\x00"));
    try std.testing.expect(looksLikeTests("test_shards\x00/w/t"));
    try std.testing.expect(!looksLikeTests("/usr/bin/firefox\x00--new-tab\x00"));
}

test "memoryLimit takes off what other jobs under a shared memory.max hold, not this job's own" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // zr-rock's two jobs since #841: each job's memory.max is the whole 5.7 GB of all of them (#860).
    // Under jobs/ 3.0 GB is anonymous, 0.5 GB of it this job's: the other job holds 2.5 GB.
    try writeFixture(tmp.dir, &.{
        .{ "proc/self/cgroup", "0::/system.slice/zr.service/jobs/j1/steps\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/j1/steps/memory.max", "max\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/j1/steps/memory.stat", "anon 524288000\nfile 3000000000\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/j1/memory.max", "6120328396\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/j1/memory.stat", "anon 524288000\nfile 3000000000\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/memory.max", "6120328396\n" },
        .{ "sys/fs/cgroup/system.slice/zr.service/jobs/memory.stat", "anon 3145728000\nfile 4000000000\n" },
        .{ "sys/fs/cgroup/system.slice/memory.max", "max\n" },
        .{ "proc/meminfo", "MemTotal:       10000000 kB\nMemAvailable:    8000000 kB\n" },
    });
    const m = memoryLimit(arena, io, tmp.dir).?;
    // 5836 MB less the other job's 2500 MB; this job's own 500 MB and everyone's page cache are not taken off.
    try std.testing.expectEqual(@as(u64, 5836 - 2500), m.mb);
    try std.testing.expectEqual(@as(u64, 2500), m.others_mb);
    try std.testing.expectEqualStrings("memory.max, less what other jobs hold,", m.source);
    // Under ThreadSanitizer: 3 shards, not the 7 that the whole 5.7 GB would hold.
    try std.testing.expectEqual(@as(usize, 3), fitShards(14, m, shard_mb_tsan));
    // Alone under the total, the job gets all of it, as before.
    try writeFixture(tmp.dir, &.{.{ "sys/fs/cgroup/system.slice/zr.service/jobs/memory.stat", "anon 524288000\nfile 4000000000\n" }});
    const alone = memoryLimit(arena, io, tmp.dir).?;
    try std.testing.expectEqual(@as(u64, 5836), alone.mb);
    try std.testing.expectEqualStrings("memory.max", alone.source);
}
