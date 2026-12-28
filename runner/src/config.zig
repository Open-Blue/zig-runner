//! Runner configuration (SPEC §2). Environment variables, overridden by flags.
const std = @import("std");
const builtin = @import("builtin");
const zig_release = @import("zig_release.zig");
const metrics = @import("metrics.zig");
const logfmt = @import("logfmt.zig");
const pg = @import("pg.zig");
const admission = @import("admission.zig");
const pick = @import("gitea/pick.zig");
const trust = @import("trust.zig");
const app = @import("github/app.zig");
const NativeBackend = @import("native/Backend.zig");
const native_net = @import("native/net.zig");
const NativeStore = @import("native/Store.zig");
const native_evict = @import("native/evict.zig");
const native_cgroup = @import("native/cgroup.zig");
const native_memory_stall = @import("native/memory_stall.zig");
const native_publish = @import("native/publish.zig");
const hooks = @import("steps/hooks.zig");

pub const Scope = union(enum) {
    repo: struct { owner: []const u8, name: []const u8 },
    org: []const u8,

    pub fn parse(s: []const u8) error{InvalidScope}!Scope {
        if (std.mem.startsWith(u8, s, "org:")) {
            const name = s["org:".len..];
            if (name.len == 0) return error.InvalidScope;
            return .{ .org = name };
        }
        const slash = std.mem.indexOfScalar(u8, s, '/') orelse return error.InvalidScope;
        const owner = s[0..slash];
        const name = s[slash + 1 ..];
        if (owner.len == 0 or name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null)
            return error.InvalidScope;
        return .{ .repo = .{ .owner = owner, .name = name } };
    }
};

pub const JsRuntime = enum { bun, node };
/// The forge whose jobs this process takes: GitHub through its runner protocol (`github/`), or a
/// Gitea or Forgejo instance through theirs (`gitea/`). One per process for now (#520). Gitea and
/// Forgejo share the transport and differ in the fields of a few messages (`gitea/client.zig`);
/// the setting names which, not a probe of the instance, so what is sent never depends on a guess.
pub const Platform = enum { github, gitea, forgejo };
/// Who steps run as in the default image: `runner` (uid 1001, passwordless sudo), as on GitHub's
/// hosted runners, or root.
pub const StepUser = enum { runner, root };
/// The Zig release a Zig global-cache seed is built with (`RUNNER_ZIG_SEED=<version>=<sha256>`):
/// its version and the sha256 of its tarball for the machine's architecture, from
/// https://ziglang.org/download/index.json.
pub const ZigSeed = struct { version: []const u8, sha256: []const u8 };
/// A GitHub App the runner authenticates as to manage its registrations, in place of `GH_TOKEN`
/// (`github/app.zig`): `GH_APP_ID`, `GH_APP_PRIVATE_KEY_FILE` or `GH_APP_PRIVATE_KEY`, and
/// optionally `GH_APP_INSTALLATION_ID`.
pub const GhApp = struct {
    /// The App's ID or its Client ID: GitHub takes either as the JWT's issuer.
    id: []const u8,
    key: union(enum) { file: []const u8, pem: []const u8 },
    /// Found from the scope (`GET /repos/{owner}/{repo}/installation`, `/orgs/{org}/installation`)
    /// when unset.
    installation_id: ?u64 = null,
};

/// A Zig version's characters only: it goes into a URL and a shell script.
pub fn validZigVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > 64) return false;
    for (v) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, ".+-", ch) == null)
            return false;
    }
    return true;
}

pub const Config = struct {
    /// "" with a GitHub App (`gh_app`).
    gh_token: []const u8,
    scope: Scope,
    /// A GitHub App to manage registrations as, instead of `gh_token`; the two exclude each other.
    gh_app: ?GhApp = null,
    /// The App's installation tokens, set up by `main` from `gh_app`. Every runner-management call
    /// takes its token from here when set (`jitconfig`).
    app_auth: ?*app.Auth = null,
    /// GitHub's REST API, which runner management calls (`jitconfig`); a test server's in tests.
    github_api: []const u8 = "https://api.github.com",
    /// The longest one wait for GitHub's spent rate limit lasts (`loop.waitOutLimit`): as long as
    /// GitHub asks, which `ratelimit.limit` already bounds. Tests shorten it.
    rate_limit_wait_max_ms: i64 = std.math.maxInt(i64),
    labels: []const u8 = "self-hosted,linux,zig",
    platform: Platform = .github,
    /// With `platform` gitea: the instance's address (`https://gitea.example.com`, no path), and the
    /// registration token it gave (`RUNNER_GITEA_REGISTRATION_TOKEN`), needed only until the runner
    /// is registered: the state file keeps the runner's own credentials after that.
    gitea_url: []const u8 = "",
    gitea_registration_token: []const u8 = "",
    /// `RUNNER_GITHUB_REGISTRATIONS`: on GitHub, register each slot's runner once from a
    /// registration token, as actions/runner's `config.sh --token` does (#899), and keep it in the
    /// state directory (`github/registration.zig`), instead of a JIT runner per job through
    /// `GH_TOKEN` or a GitHub App: no API credential is needed, or kept. The token
    /// (`RUNNER_GITHUB_REGISTRATION_TOKEN`, an hour's) is needed only while a slot has no runner.
    github_registrations: bool = false,
    github_registration_token: []const u8 = "",
    /// Seconds between two `FetchTask` calls of a runner that finds nothing, and the longest the
    /// wait grows to while it keeps finding nothing (`gitea/poller.zig`): `act_runner`'s
    /// `fetch_interval` and `fetch_interval_max`.
    gitea_fetch_interval_secs: u32 = 2,
    gitea_fetch_interval_max_secs: u32 = 60,
    /// Forgejo only (`RUNNER_FORGEJO_JOB_PICK`, `gitea/pick.zig`): the runner looks at the jobs
    /// waiting for its labels before it takes one, and takes one the memory gate has room for by
    /// its handle, leaving the others. Where it looks: `repo:<owner>/<name>`, `org:<name>`, `user`
    /// or `admin`, the scope its registration token was made in. Empty: off, and a runner takes the
    /// job the instance hands it, as before.
    forgejo_job_pick: []const u8 = "",
    /// The Forgejo access token the job pick looks with (`RUNNER_FORGEJO_PEEK_TOKEN`): it reads the
    /// waiting jobs, their repositories and runs, never anything else. The runner's own token is not
    /// one the instance's REST API takes.
    forgejo_peek_token: []const u8 = "",
    /// A Gitea or Forgejo access token of an owner or admin of a scope, which `zig-runner token`
    /// makes registration tokens with (`RUNNER_GITEA_API_TOKEN`, `token_cmd.zig`). The runner itself
    /// sends it only to register, with `gitea_scope` set.
    gitea_api_token: []const u8 = "",
    /// Where the runner registers itself with `gitea_api_token` when it has no saved registration and
    /// no registration token (`RUNNER_GITEA_SCOPE`, #952): `repo:<owner>/<name>`, `org:<name>`,
    /// `user` or `admin`. Also `zig-runner token`'s scope when it is given none. Empty: it does not.
    gitea_scope: []const u8 = "",
    /// With the job pick, the machines picking from the same instance (`RUNNER_CLUSTER_PEERS`,
    /// `gitea/pick.zig` `Cluster`): `name:mb` or `name`, separated by commas, this machine among
    /// them as `cluster_name`. Empty: the pick knows of no other machine.
    cluster_peers: []const u8 = "",
    /// This machine's name in `cluster_peers` (`RUNNER_CLUSTER_NAME`); empty: `name_prefix`.
    cluster_name: []const u8 = "",
    /// Seconds a job no job of whose name ran here is left for a machine that ran one
    /// (`RUNNER_CLUSTER_COLD_DELAY`), at most `RUNNER_PRIORITY_AGE_SECS`; 0: taken at once.
    cluster_cold_delay_secs: u32 = 10,
    /// The scaler that the pool tells how it is doing, and that may ask it to take no new job
    /// (`RUNNER_CLUSTER_COORDINATOR`, `cluster.zig`): `http://<address>:<port>`. Empty: none.
    cluster_coordinator: []const u8 = "",
    /// The file of this machine's key there (`RUNNER_CLUSTER_KEY_FILE`).
    cluster_key_file: []const u8 = "",
    /// Where the runner keeps what must survive a restart: a Gitea runner's registration
    /// (`gitea/state.zig`). Empty: `/var/lib/zig-runner` for root, else the user's state directory.
    state_dir: []const u8 = "",
    runner_group_id: u64 = 1,
    name_prefix: []const u8 = "zig",
    /// `RUNNER_SCALE_SET`: take jobs as GitHub's runner scale set of this name (#231), made in
    /// `runner_group_id` if there is none, instead of registering a JIT runner per slot. One
    /// listener for the process is told of each job before any runner has it, and the memory gate
    /// decides on that job before it is acquired (`loop.Listener`). Empty: the classic path.
    scale_set: []const u8 = "",
    /// Absent means "log to stdout only" (StdoutSink).
    database_url: ?[]const u8 = null,
    /// Base image for jobs, used as is. Empty: the Ubuntu release that the runner's labels, or the
    /// job's, name (`loop/job_image.zig`), with GitHub's most used tools installed; the bare name
    /// of one (`ubuntu:24.04`) gives every job that one.
    image: []const u8 = "",
    log_flush_lines: u32 = 200,
    log_flush_ms: u32 = 500,
    /// What runs JavaScript actions (`runs.using: node*`). Bun by default; Node for exact Node
    /// behaviour.
    js_runtime: JsRuntime = .bun,
    /// Seconds between the health lines in the log (`admission.Admission.heartbeat`), said only
    /// while a job runs or waits. 0 turns them off.
    health_interval_secs: u32 = 60,
    /// Seconds between the `health: proc` lines said while no job runs or waits, so that growth
    /// between jobs shows (`admission.Admission.heartbeat`). Fifteen minutes; 0 turns them off.
    health_idle_interval_secs: u32 = 900,
    /// Where the pool's counts are served to Prometheus (`metrics.zig`, `RUNNER_METRICS_LISTEN`,
    /// `address:port`); null, the default, listens nowhere.
    metrics_listen: ?std.Io.net.IpAddress = null,
    /// The Docker API socket (from DOCKER_HOST when it is `unix://`).
    docker_socket: []const u8 = "/var/run/docker.sock",
    /// Mount persistent cache volumes at package managers' cache directories in every job.
    package_caches: bool = true,
    /// Check the tool cache's trees in "Set up job", before any step can write there, from lists
    /// kept in a volume no step mounts, and hand steps their digests (ZIG_RUNNER_TOOL_TREES), so a
    /// script that pins a tree's digest (install-zig.sh) need not read the tree again: 10-19 s of
    /// razorbill's Install Zig under load.
    tool_trees: bool = true,
    /// Pull the default image already provisioned (`steps/provisioned.zig`, from ghcr.io) instead
    /// of running `apt-get install` in it, when this build pins one; any failure to pull provisions
    /// with apt as before (`RUNNER_PROVISIONED_IMAGE`). Off for a host that must pull from nowhere
    /// but the Ubuntu mirrors.
    provisioned_image: bool = true,
    /// How long a native container job reuses what an image tag resolved to, without asking the
    /// registry (`RUNNER_IMAGE_TAG_TTL`, seconds; 0 asks on every job). A tag that moved is seen
    /// after this long; a registry that cannot answer falls back to the last known digest.
    image_tag_ttl_secs: u32 = 300,
    /// How long a registry that cannot answer (a 429, a 5xx, the network) is covered by a tag's last
    /// known digest, from when it was last confirmed by the registry (`RUNNER_IMAGE_TAG_MAX_STALE`,
    /// seconds; 0 never covers). Past it the job fails, so a tag deleted or replaced is refused.
    image_tag_max_stale_secs: u32 = 24 * 60 * 60,
    /// Reuse a step's result from an earlier run when its inputs are unchanged (steps that use
    /// secrets always run). A workflow can opt out with `ZIG_RUNNER_STEP_CACHE: false` in its env.
    step_cache: bool = true,
    /// Scripts run in every job's sandbox before and after it (`ACTIONS_RUNNER_HOOK_JOB_STARTED`,
    /// `ACTIONS_RUNNER_HOOK_JOB_COMPLETED`, `steps/hooks.zig`). Checked when the runner starts.
    hooks: hooks.Paths = .{},
    /// Who steps run as in the default image (`RUNNER_STEP_USER`).
    step_user: StepUser = .runner,
    /// The native backend's rootfs, the default image provisioned, used instead of pulling and
    /// provisioning it natively (`RUNNER_NATIVE_ROOTFS`; "" to pull it), and where jobs' layers,
    /// pulled images and provisioned rootfs go (`RUNNER_NATIVE_STORE`; "" for the default,
    /// `nativeStore`).
    native_rootfs: []const u8 = "",
    native_store: []const u8 = "",
    /// Native steps on a runner that is not root (`RUNNER_NATIVE_ROOTLESS`), with only root
    /// mapped inside (`Backend.Config.rootless`); off, such a runner cannot run jobs.
    native_rootless: bool = false,
    /// Whether a native job's last layer is renamed into the store before its data is on disk and
    /// made durable in the job's teardown (`RUNNER_NATIVE_DEFER_SYNC`, `Store.defer_sync`); off,
    /// every layer is synced before it is published.
    native_defer_sync: bool = true,
    /// How long the first of the native jobs ending together waits for the others, so that their
    /// last layers share one `syncfs` (`RUNNER_NATIVE_SETTLE_WINDOW_MS`, `Store.settleEnd`), in ms;
    /// 0: each job's end syncs its own, as before.
    native_settle_window_ms: u32 = NativeBackend.default_settle_window_ms,
    /// A Dockerfile's `ADD <url>` may fetch from private addresses (RFC1918, CGNAT and tailnet,
    /// unique-local): off by default, as loopback and link-local (cloud metadata) always are refused
    /// (`RUNNER_NATIVE_ADD_ALLOW_PRIVATE`, `Backend.Config.add_allow_private`).
    native_add_allow_private: bool = false,
    /// An `ADD <url>` by name may go through `HTTP(S)_PROXY`, which resolves the name itself, so
    /// the runner cannot check its address: off, such an ADD fails (`RUNNER_NATIVE_ADD_VIA_PROXY`
    /// trusts the proxy's own egress policy).
    native_add_via_proxy: bool = false,
    /// The first host id of the native jobs' ranges on a root runner
    /// (`RUNNER_NATIVE_SUBID_BASE`, `Backend.Config.subid_base`): at least
    /// `NativeBackend.min_subid_base`.
    native_subid_base: u32 = NativeBackend.default_subid_base,
    /// A native step's upper written through an idmapped mount, where the kernel allows it
    /// (`RUNNER_NATIVE_IDMAPPED_UPPER`, `Backend.Config.idmapped_upper`); off, each layer's ids are
    /// shifted after its step.
    native_idmapped_upper: bool = true,
    /// A native job's store upkeep run on a thread after its end returns
    /// (`RUNNER_NATIVE_DEFER_COLLECT`, `Backend.Config.defer_collect`); off, the job's end runs it
    /// before it returns, as it did.
    native_defer_collect: bool = true,
    /// The native jobs' network on a root runner (`RUNNER_NATIVE_SUBNET`, `net.Subnet.parse`).
    native_subnet: []const u8 = native_net.Subnet.default_text,
    /// The private addresses a native job may reach through the host's uplinks, which it may not
    /// otherwise (`net.lan_blocked`: the LAN, a tailnet, link-local): IPv4 prefixes separated by
    /// commas or spaces (`RUNNER_NATIVE_EGRESS_ALLOW`, `net.Prefix.parseList`). Every runner on a
    /// host makes the same table, so they must agree.
    native_egress_allow: []const u8 = "",
    /// The host addresses a native job container's `ports:` may be published on, colon- or
    /// comma-separated IPv4 (`RUNNER_NATIVE_PORT_ADDRESSES`, `native/publish.zig`); the first is
    /// where an entry with no address goes. Empty, the default: 127.0.0.1 alone.
    native_port_addresses: []const u8 = "",
    /// The host ports a native job container may name in its `ports:` (`8080:80`), `lo-hi`
    /// (`RUNNER_NATIVE_PORT_RANGE`, `native/publish.zig`). Empty, the default: 49152-65535.
    native_port_range: []const u8 = "",
    /// Seconds a published port's connection may be quiet before the relay closes it
    /// (`RUNNER_NATIVE_PORT_IDLE_TIMEOUT`, `native/forward.zig`); 0 never closes one for that.
    native_port_idle_timeout: u64 = 300,
    /// The ports of the runner's own endpoints, which no job publishes (`publish.reservedPorts`),
    /// as `main.zig` found them: its database's, and a `tcp://` Docker host's.
    native_reserved_ports: ?[]const u16 = null,
    /// The host directories a native job container's `volumes:` may bind, colon- or
    /// comma-separated (`RUNNER_NATIVE_HOST_PATHS`, `native/host_paths.zig`); empty, the default,
    /// allows none. Checked when the runner starts (`Backend.hostPathsOf`).
    native_host_paths: []const u8 = "",
    /// That list as `main.zig` checked it when the runner started (canonical, each entry's
    /// device and inode): what every job holds its list to (`Backend.configFor`). Null when it
    /// was not checked, which allows none.
    native_host_allowed: ?[]const NativeBackend.HostPathEntry = null,
    /// The host's devices native jobs may have, `kvm` and `nvidia` (`RUNNER_NATIVE_DEVICES`,
    /// `native/devices.zig`); empty, the default, allows none.
    native_devices: []const u8 = "",
    /// Host paths mounted with the host's ids where the kernel cannot idmap their filesystem
    /// (`RUNNER_NATIVE_HOST_PATHS_UNMAPPED`, `sandbox.bindHostIn`); off, such a step fails.
    native_host_paths_unmapped: bool = false,
    /// Every native job gets a Docker-compatible API on a socket of its own, at
    /// `/var/run/docker.sock` in its steps, with `DOCKER_HOST` set
    /// (`RUNNER_NATIVE_DOCKER_API`, `native/docker_api.zig`, #448). Off by default, and then a job is
    /// exactly as it was.
    native_docker_api: bool = false,
    /// The Docker API goes to jobs the runner does not vouch for, and to forks' pull requests, too
    /// (`RUNNER_NATIVE_DOCKER_API_UNTRUSTED`): off by default, such a job gets none and "Set up
    /// job" says why (`Backend.untrusted_api_why`).
    native_docker_api_untrusted: bool = false,
    /// Past this many MiB, the native step store's least recently used layers go
    /// (`RUNNER_NATIVE_STORE_MAX_MB`, `native/Store.zig`).
    native_store_max_mb: u64 = NativeStore.default_max_bytes / (1024 * 1024),
    /// Past this many MiB, the native cache volumes that went longest unused go
    /// (`RUNNER_NATIVE_VOLUMES_MAX_MB`, 0 for no cap, `native/evict.zig`).
    native_volumes_max_mb: u64 = native_evict.default_volumes_max_bytes / (1024 * 1024),
    /// Past this many MiB of images, provisioned rootfs and Zig cache seeds together, those that
    /// went longest unused go (`RUNNER_NATIVE_IMAGES_MAX_MB`, 0 for no cap, `native/evict.zig`).
    native_images_max_mb: u64 = native_evict.default_images_max_bytes / (1024 * 1024),
    /// With less than this percentage of the native store's filesystem free, what it keeps goes
    /// whatever the caps say (`RUNNER_NATIVE_MIN_FREE_PCT`, 0 for no floor, `native/evict.zig`).
    native_min_free_pct: u8 = native_evict.default_min_free_pct,
    /// Where native jobs' cgroups go (`RUNNER_NATIVE_CGROUP`: "", `self`, `none` or a cgroup's
    /// path), each job's limits (`RUNNER_NATIVE_MEMORY_MAX_MB`, null for all of the total
    /// and 0 for none; `RUNNER_NATIVE_PIDS_MAX`, 0 for none), all jobs' memory together
    /// (`RUNNER_NATIVE_MEMORY_TOTAL_MB`, null for what `cgroup.totalOf` leaves the machine and 0
    /// for none), and whether jobs may swap (`RUNNER_NATIVE_SWAP`). See `native/cgroup.zig`.
    native_cgroup: []const u8 = "",
    native_memory_max_mb: ?u32 = null,
    native_memory_total_mb: ?u32 = null,
    native_swap: bool = false,
    native_pids_max: u32 = native_cgroup.default_pids_max,
    /// A native step whose job stalls at its memory limit is stopped (`native/memory_stall.zig`):
    /// after `RUNNER_NATIVE_MEMORY_STALL_SECS` seconds (0 never) in which its processes spent
    /// `RUNNER_NATIVE_MEMORY_STALL_PCT` percent of the time or more waiting for memory (PSI
    /// `full`). Shorter or lower than `memory_stall.safe_min_*` stops healthy builds: `--check`
    /// fails on it unless `--accept-unsafe=memory-stall` accepts it.
    native_memory_stall_secs: u32 = native_memory_stall.default_secs,
    native_memory_stall_pct: u8 = native_memory_stall.default_pct,
    /// What a native job's `hashFiles()` may use: the MiB all of them may hold together in this
    /// process (`RUNNER_NATIVE_HASHFILES_MEMORY_MB`; null for the smaller of 1 GiB and an eighth of
    /// the machine's memory, 0 for no limit), and the seconds one may take
    /// (`RUNNER_NATIVE_HASHFILES_TIMEOUT_S`; GitHub's 120, 0 for no limit). See
    /// `native/hash_files.zig`.
    native_hashfiles_memory_mb: ?u32 = null,
    native_hashfiles_timeout_s: u32 = 120,

    /// Give a step that did not name a run-specific value (`GITHUB_SHA`, `GITHUB_RUN_ID`, the
    /// actor, the refs) a constant instead of the real one, so that a step which reads one
    /// indirectly cannot be replayed with an earlier run's value. On by default, and a deliberate
    /// divergence from GitHub's runner: see SPEC "Where this runner differs from GitHub's".
    enforce_volatile: bool = true,
    /// Where a job's log is spooled while it runs, so the copy the upload reads is not held in
    /// memory for the length of the job (see `sink.Spool` and docs/RELATED.md, "Streaming a step's
    /// output"). The files go in the runner's own directory under it, `zig-runner-<uid>`, mode 0700
    /// (`SpoolDir`). Empty keeps the lines in memory, as before. A directory the runner cannot use
    /// is reported once and then ignored, because logging must never fail a job.
    log_spool_dir: []const u8 = "/tmp",
    /// Put uv's project environment inside its cache volume, so uv can hardlink into it instead of
    /// copying every file (28.6 s against 0.2 s on a Raspberry Pi; see SPEC §6 "Package caches").
    /// The workspace gets a `.venv` symlink to it, so paths into `.venv` still work. Only in jobs
    /// whose steps are not cached (`step_cache` off, or the job opted out): a replayed `uv sync`
    /// writes nothing into the volume, so later steps would run against whatever environment
    /// another commit's job left there (#70). With step caching the environment stays in the
    /// workspace, part of each step's cached result.
    uv_env_in_cache: bool = true,
    /// Keep Zig's local cache (`.zig-cache`) between jobs, in a cache volume of its own: about 1.2 s
    /// off every `zig build test` of zig-runner itself, and 4-6 s when the previous build of the
    /// repository had the same source. On by default since the size limit below keeps it bounded;
    /// only the jobs the runner vouches for share it (`set_up.zigLocalShared`).
    zig_local_cache: bool = true,
    /// With `zig_local_cache`, the size in MB past which Zig's local cache starts over, whole, in a
    /// new generation of its volume (`set_up.zig`, `zig_local_roll_script`): Zig grows it by about
    /// 111 MB for every commit built, and a Zig cache must never lose part of itself. 0 lets it
    /// grow, in the volume's root as before.
    zig_local_cache_max_mb: u32 = 4096,
    /// Keep the cargo target directories a job's workspace has (`target/`, or wherever a build put
    /// one inside the workspace) between the jobs the runner vouches for, so cargo does not compile
    /// again what did not change (about 25 s of a zig-runner CI job). The workspace's `target/`
    /// stays a real directory with the output in it: the cache is a layer below the job's, moved in
    /// when the job starts and back when it ends (`Backend.takeCargoTargets`), so nothing a
    /// workflow does with `target/` changes. A workflow's own `CARGO_TARGET_DIR` wins, as it is
    /// never set.
    cargo_target_cache: bool = true,
    /// With `cargo_target_cache`, the size in MB past which a kept target directory starts over,
    /// whole, when a job ends: cargo never removes what it compiled for an older commit. 0 keeps
    /// it whatever its size.
    cargo_target_cache_max_mb: u32 = 4096,
    /// Seed Zig jobs' global cache with what every `zig build` compiles before it reads any
    /// project: the build runner, 104 s on one core and about 1 GB on the laptop (`set_up.zig`,
    /// "The Zig cache seed"). The Zig releases to seed, comma-separated, at most three
    /// (`zig_release.zig`): each tarball's minisign signature is checked against Zig's pinned key
    /// when the runner starts, and one that does not verify is not seeded. By default the Zig the
    /// runner itself is built with; empty seeds nothing.
    zig_seed_versions: []const u8 = builtin.zig_version_string,
    /// An explicit seed, `<version>=<sha256>`, used instead of `zig_seed_versions`: the digest is
    /// the operator's pin, so no signature is checked.
    zig_seed: ?ZigSeed = null,
    /// The seeds jobs get: `zig_seed`, or the verified `zig_seed_versions` (`zig_release.Registry`,
    /// set by `main`).
    zig_seeds: []const ZigSeed = &.{},
    /// The `zig_seed_versions` that did not verify (`zig_release.resolve`), for "Set up job".
    zig_seeds_unverified: []const []const u8 = &.{},
    /// Where the seeds live once the runner runs jobs: the configured ones, and the tool caches'
    /// Zig versions as they are found and verified (set by `main`; null with `zig_seed`).
    zig_seed_registry: ?*zig_release.Registry = null,
    /// Warm the native store (the default image's provisioned rootfs) in the background when the
    /// runner starts, so the first job does not spend that in "Set up job" (`loop.Warmer`).
    prewarm: bool = true,
    /// `RUNNER_PREWARM=before-listen`: with `prewarm`, the native store's warm finishes (or fails,
    /// or runs out of `loop.Warmer.before_listen_max_ms_default`) before any runner registers and
    /// polls, so a machine added to a pool takes jobs only once warm.
    prewarm_before_listen: bool = false,
    /// Refs a job must come from to run here, comma-separated, a trailing `*` matching any rest
    /// (`refs/heads/main,refs/tags/v*`): the run's ref and its workflow file's. Empty runs no job;
    /// `*` trusts every ref, only on a machine untrusted workflows may reach (see `trust.zig`).
    trusted_refs: []const u8 = "",
    /// The events a job may come from, as `trusted_refs`: `*` trusts every event, empty none.
    trusted_events: []const u8 = "push,workflow_dispatch",
    /// `RUNNER_REFUSE_FORKS`: refuse every job whose event names another repository as its code's
    /// head (a fork's pull request, or a `workflow_run` one set off), whatever the lists above
    /// trust (`trust.forkRefusal`). For a self-hosted pre-prod that takes only the repository's own
    /// branches' pull requests; off by default.
    refuse_forks: bool = false,
    dry_run: bool = false,
    /// Stop after one job (or one failed attempt), as an ephemeral runner process. Off by default:
    /// the runner registers again after each job.
    once: bool = false,
    /// Runners in this process, each serving jobs one after another, concurrently with the others.
    runners: u32 = 1,
    /// Ask for a job only while the machine has the memory for it (`admission.zig`, #126).
    admission: bool = true,
    /// One `request:` line per HTTP request to GitHub, Gitea or Forgejo (`RUNNER_LOG_REQUESTS`,
    /// `github/request_log.zig`).
    log_requests: bool = true,
    admission_limits: admission.Limits = .{},
    /// A file of priority rules (`priority.Policy`, `RUNNER_PRIORITY_POLICY`); empty for none. Read
    /// once at start: a rule that does not parse stops the runner, saying which.
    priority_policy: []const u8 = "",
    /// A root runner's gate counts what the other pools of the machine have reserved
    /// (`admission.Budget`).
    shared_memory_budget: bool = true,
    /// Seconds a running job may go on after a stop signal before the runner cancels it, as GitHub
    /// cancels one: its step stopped, `if: always()` steps and post scripts still run, the job
    /// reported cancelled. An update restarts the runner (docs/OPERATIONS.md) and expects jobs
    /// to finish, but a stop must not wait on a stuck one (#127). 0 cancels at once. The service's
    /// `TimeoutStopSec` leaves room for this and the cancel (`stop_cancel_ms` in loop/job.zig).
    stop_grace_secs: u32 = 600,
    /// Seconds with no job in any of the process's runners after which the runner stops as on a
    /// stop signal and exits with `loop.Exit.idle` (`RUNNER_IDLE_EXIT`, `loop/idle.zig`), so that
    /// the machine it runs on can be powered off until there is work again (docs/OPERATIONS.md,
    /// "Machines that run only when there is work"). 0, the default, never.
    idle_exit_secs: u32 = 0,
    /// Connect to the configured database, report what is there, and exit (no GitHub credentials
    /// needed).
    db_check: bool = false,
    /// Dev: run a saved acquirejob response through the executor without contacting GitHub.
    exec_job: ?[]const u8 = null,
    /// `--check`: check this machine for native jobs and exit (`check.zig`), with no credentials
    /// and changing nothing on the host.
    check: bool = false,
    /// `--check=pull`: the check also pulls the default image into its throwaway store and runs a
    /// step in it. Off, it needs no network.
    check_pull: bool = false,
    /// `--accept-unsafe=NAME[,NAME...]`: the unsafe findings the operator accepts, by name
    /// (`Unsafe`). Accepted, `--check` says them as warnings; not, each fails the check.
    accept_unsafe: std.EnumSet(Unsafe) = .empty,
    /// `--env-file=PATH`: the env file `main` read into the environment before loading (`env_file.zig`).
    env_file: ?[]const u8 = null,

    /// The flags that take no value (`modeFlag`), for the scan for `--env-file` before loading.
    pub const value_less_flags = [_][]const u8{ "--db-check", "--dry-run", "--once", "--check" };

    /// What `--check` finds that leaves the host or the jobs less protected or less bounded than
    /// the safe default (`check.zig`): each fails the check unless `--accept-unsafe` names it.
    /// The names are the flag's, and stable: operators write them into scripts.
    pub const Unsafe = enum {
        /// A rootless runner (`RUNNER_NATIVE_ROOTLESS=1`): steps share the host's network and have
        /// one id mapped. The setting says what the runner does; the flag acknowledges it.
        rootless,
        /// The host's FORWARD policy is ACCEPT, or it has none: with forwarding on, it routes for
        /// its neighbours.
        @"forward-policy",
        /// An iptables-legacy filter table, whose policy the check cannot read.
        @"iptables-legacy",
        /// Jobs without memory and process limits: `RUNNER_NATIVE_CGROUP=none`, a rootless
        /// runner with no cgroup delegated, or a limit set to 0.
        cgroups,
        /// A volumes or images cap of 0: only the disk's floor bounds them.
        @"disk-uncapped",
        /// A memory stall window or share so small that a native step only busy at its memory
        /// limit is stopped (`native/memory_stall.zig`, `RUNNER_NATIVE_MEMORY_STALL_SECS`, `_PCT`).
        @"memory-stall",
    };

    /// Why a memory stall setting is `Unsafe.memory-stall`, for the runner's warning and `--check`.
    pub const memory_stall_unsafe_why = std.fmt.comptimePrint("a native step is stopped after " ++
        "less than {d} s at its memory limit, or at less than {d}% of the time stalled there: " ++
        "builds that are only busy at their limit are stopped too", .{
        native_memory_stall.safe_min_secs,
        native_memory_stall.safe_min_pct,
    });

    /// `Unsafe`'s names, for the error that lists them.
    const unsafe_names = names: {
        var text: []const u8 = "";
        for (std.meta.fieldNames(Unsafe), 0..) |n, i| text = text ++ (if (i > 0) ", " else "") ++ n;
        break :names text;
    };

    pub const Error = error{
        MissingGhToken,
        /// `RUNNER_GITHUB_REGISTRATIONS` with `GH_TOKEN` or a GitHub App: one way to register.
        RegistrationsAndToken,
        /// `RUNNER_GITHUB_REGISTRATIONS` with `RUNNER_SCALE_SET`, which needs an API credential.
        RegistrationsAndScaleSet,
        GhTokenAndApp,
        MissingGhAppId,
        MissingGhAppKey,
        GhAppKeyTwice,
        InvalidGhAppId,
        MissingGhScope,
        InvalidScope,
        InvalidNumber,
        InvalidJsRuntime,
        InvalidPlatform,
        MissingGiteaUrl,
        InvalidGiteaUrl,
        InvalidStepUser,
        InvalidNativeRootfs,
        InvalidNativeSubnet,
        InvalidNativeEgressAllow,
        InvalidNativePortAddresses,
        InvalidNativePortRange,
        InvalidNativeMinFree,
        InvalidNativeMemoryStall,
        InvalidNativeSubidBase,
        InvalidNativeCgroup,
        DaggerRemoved,
        InvalidBool,
        InvalidZigSeed,
        UnknownFlag,
        MissingFlagValue,
        ProdTrustsNoRef,
        InvalidCheck,
        CheckWithOtherMode,
        UnknownUnsafe,
        AcceptUnsafeWithoutCheck,
        InvalidScaleSet,
        InvalidMetricsListen,
        InvalidForgejoJobPick,
        InvalidGiteaScope,
        MissingForgejoPeekToken,
        InvalidClusterPeers,
        InvalidClusterCoordinator,
    };

    /// What to tell the operator for an error whose name does not say how to fix it.
    pub fn explain(e: Error) ?[]const u8 {
        return switch (e) {
            error.ProdTrustsNoRef => "RUNNER_LABELS includes prod, but RUNNER_TRUSTED_REFS is " ++
                "not set, so this runner would fail every job. Set it to the refs prod may run " ++
                "(RUNNER_TRUSTED_REFS=refs/heads/main,refs/tags/v*), or to * to trust every ref " ++
                "(docs/OPERATIONS.md, \"Environments\").",
            error.DaggerRemoved => "The Dagger backend is gone: zig-runner runs every job's steps " ++
                "natively, with no engine. Remove RUNNER_BACKEND, RUNNER_ENGINE and " ++
                "RUNNER_DAGGER_NESTING (or --backend, --engine, --dagger-nesting) from this " ++
                "runner's settings, and give it what the native backend needs " ++
                "(docs/native-backend.md). Jobs native cannot run fail in Set up job, saying why.",
            error.InvalidNativeRootfs => "RUNNER_NATIVE_ROOTFS is a directory's absolute path: " ++
                "overlay takes it as a layer from the job's directory.",
            error.InvalidNativePortAddresses => "RUNNER_NATIVE_PORT_ADDRESSES is a list of IPv4 " ++
                "addresses (0.0.0.0 for every address of the host), separated by commas or " ++
                "colons; empty is 127.0.0.1 alone.",
            error.InvalidNativePortRange => "RUNNER_NATIVE_PORT_RANGE is the host ports a job " ++
                "container may name, lo-hi with 1024 <= lo <= hi <= 65535; empty is 49152-65535.",
            error.InvalidNativeMinFree => "RUNNER_NATIVE_MIN_FREE_PCT is a percentage, 0 to 100",
            error.InvalidNativeMemoryStall => "RUNNER_NATIVE_MEMORY_STALL_PCT is a percentage, " ++
                "1 to 100: the share of RUNNER_NATIVE_MEMORY_STALL_SECS a job's processes spend " ++
                "waiting for memory at its limit before its step is stopped (0 seconds turns it off).",
            error.InvalidNativeSubnet => "RUNNER_NATIVE_SUBNET is an IPv4 network a.b.c.d/p " ++
                "with no host bits set and a prefix of 8 to 23 bits (room for every job's " ++
                "address), by default " ++ native_net.Subnet.default_text ++ ".",
            error.InvalidNativeEgressAllow => "RUNNER_NATIVE_EGRESS_ALLOW is up to " ++
                std.fmt.comptimePrint("{d}", .{native_net.max_egress_allow}) ++ " IPv4 prefixes a.b.c.d/p " ++
                "(a bare address is a /32) with no host bits set, separated by commas or spaces.",
            error.InvalidNativeSubidBase => "RUNNER_NATIVE_SUBID_BASE is at least 100000, " ++
                "above every id a host's users and groups have.",
            error.InvalidNativeCgroup => "RUNNER_NATIVE_CGROUP is `self` (the runner's own " ++
                "cgroup, delegated to it), `none`, or a cgroup's path under /sys/fs/cgroup.",
            error.MissingGhToken => "No GitHub credentials: set GH_TOKEN, or a GitHub App with " ++
                "GH_APP_ID and GH_APP_PRIVATE_KEY_FILE (or GH_APP_PRIVATE_KEY) " ++
                "(deploy/runner.env.example). `zig-runner --check` checks this machine without " ++
                "them.",
            error.RegistrationsAndToken => "RUNNER_GITHUB_REGISTRATIONS registers from a " ++
                "registration token alone: unset GH_TOKEN and GH_APP_*, or the setting.",
            error.RegistrationsAndScaleSet => "RUNNER_SCALE_SET needs GH_TOKEN or a GitHub App " ++
                "to make its runners; RUNNER_GITHUB_REGISTRATIONS registers without one, as " ++
                "classic runners.",
            error.MissingGhScope => "GH_SCOPE is not set: owner/repo for a repository, or " ++
                "org:NAME for an organization (deploy/runner.env.example).",
            error.InvalidScope => "GH_SCOPE is owner/repo for a repository, or org:NAME for an " ++
                "organization (a bare name is neither).",
            error.UnknownFlag, error.MissingFlagValue => "A flag is --name=value or --name " ++
                "value; the ones with no value are --version, --dry-run, --once, --db-check and " ++
                "--check (or --check=pull). --env-file=PATH reads settings from an env file, and " ++
                "--accept-unsafe=NAME accepts an unsafe finding of --check. " ++
                "There is no --help: the settings are environment variables, each described in " ++
                "deploy/runner.env.example.",
            error.InvalidPlatform => "RUNNER_PLATFORM is github, gitea or forgejo.",
            error.InvalidCheck => "--check takes no value, or =pull to pull the default image " ++
                "and run a step in it too.",
            error.UnknownUnsafe => "--accept-unsafe takes the names of --check's unsafe findings, " ++
                "separated by commas: " ++ unsafe_names ++ " (docs/OPERATIONS.md, \"Checking a machine\").",
            error.AcceptUnsafeWithoutCheck => "--accept-unsafe only goes with --check: the runner " ++
                "itself refuses nothing it names.",
            error.InvalidMetricsListen => "RUNNER_METRICS_LISTEN is an IP address of this machine " ++
                "and a port, as in 127.0.0.1:9464 or [::1]:9464; empty serves no metrics.",
            error.InvalidScaleSet => "RUNNER_SCALE_SET is a scale set's name: 1 to 64 letters, " ++
                "digits, '-', '_' or '.'. It is for GitHub (not Gitea or Forgejo), and not with " ++
                "--once, whose one job is the classic path's.",
            error.InvalidForgejoJobPick => "RUNNER_FORGEJO_JOB_PICK is for RUNNER_PLATFORM=forgejo " ++
                "(Gitea cannot take a job by its handle, nor GitHub's classic runner), and names where " ++
                "the runner looks for waiting jobs: repo:<owner>/<name>, org:<name>, user or admin.",
            error.InvalidGiteaScope => "RUNNER_GITEA_SCOPE is for RUNNER_PLATFORM=gitea or forgejo, and " ++
                "names where the runner registers itself: repo:<owner>/<name>, org:<name>, user or admin.",
            error.MissingForgejoPeekToken => "RUNNER_FORGEJO_JOB_PICK needs RUNNER_FORGEJO_PEEK_TOKEN, " ++
                "a Forgejo access token that may read that scope's runners and jobs (docs/GITEA.md).",
            error.InvalidClusterPeers => "RUNNER_CLUSTER_PEERS goes with RUNNER_FORGEJO_JOB_PICK, and " ++
                "names the machines picking from the instance, separated by commas, each name:mb or name " ++
                "(1 to 64 letters, digits, '.', '_' or '-'; each once), this one among them as " ++
                "RUNNER_CLUSTER_NAME (or RUNNER_NAME_PREFIX).",
            error.InvalidClusterCoordinator => "RUNNER_CLUSTER_COORDINATOR is the scaler's address " ++
                "(http://<address>:<port>, its SCALE_LISTEN) and goes with RUNNER_CLUSTER_KEY_FILE, the " ++
                "file of this machine's key there, and with the memory gate (RUNNER_ADMISSION), " ++
                "which knows what there is room for.",
            error.CheckWithOtherMode => "--check is a mode of its own: drop --dry-run, " ++
                "--exec-job and --db-check.",
            error.MissingGiteaUrl => "RUNNER_PLATFORM=gitea or forgejo needs RUNNER_GITEA_URL, the " ++
                "instance's address (https://gitea.example.com).",
            error.InvalidGiteaUrl => "RUNNER_GITEA_URL is the instance's address, http:// or " ++
                "https:// and a host, with no path (https://gitea.example.com).",
            error.GhTokenAndApp => "Both GH_TOKEN and a GitHub App (GH_APP_*) are set: the " ++
                "runner uses one or the other. Remove GH_TOKEN to use the App.",
            error.MissingGhAppId => "GH_APP_* is set but GH_APP_ID is not: set it to the App's " ++
                "ID or Client ID.",
            error.MissingGhAppKey => "GH_APP_ID is set but no private key: set " ++
                "GH_APP_PRIVATE_KEY_FILE to the App's PEM file, or GH_APP_PRIVATE_KEY to the PEM.",
            error.GhAppKeyTwice => "GH_APP_PRIVATE_KEY_FILE and GH_APP_PRIVATE_KEY are both " ++
                "set: give the key one way.",
            error.InvalidGhAppId => "GH_APP_ID is the App's ID (digits) or its Client ID " ++
                "(letters and digits, Iv23...).",
            error.InvalidZigSeed => "RUNNER_ZIG_SEED is <version>=<sha256>: a Zig version and " ++
                "the sha256 of its Linux tarball for this machine's architecture, from " ++
                "https://ziglang.org/download/index.json.",
            else => null,
        };
    }

    /// Values are borrowed from `environ` / `args`, which must outlive the Config.
    pub fn load(environ: *const std.process.Environ.Map, args: []const [:0]const u8) Error!Config {
        var creds: Credentials = .{
            .token = nonEmpty(environ.get("GH_TOKEN")),
            .scope = environ.get("GH_SCOPE"),
        };
        var c: Config = .{ .gh_token = "", .scope = undefined };
        try c.fromEnviron(environ);

        var i: usize = 1; // args[0] is the program name
        while (i < args.len) : (i += 1) {
            const arg: []const u8 = args[i];
            if (c.modeFlag(arg)) continue;
            if (!std.mem.startsWith(u8, arg, "--")) return error.UnknownFlag;
            var key = arg[2..];
            var val: []const u8 = undefined;
            if (std.mem.indexOfScalar(u8, key, '=')) |eq| {
                val = key[eq + 1 ..];
                key = key[0..eq];
            } else {
                i += 1;
                if (i >= args.len) return error.MissingFlagValue;
                val = args[i];
            }
            try c.applyFlag(key, val, &creds);
        }
        if (c.native_rootfs.len > 0 and !std.fs.path.isAbsolutePosix(c.native_rootfs))
            return error.InvalidNativeRootfs;
        _ = try native_net.Subnet.parse(c.native_subnet);
        try native_net.Prefix.checkList(c.native_egress_allow);
        if (!native_publish.validAddresses(c.native_port_addresses)) return error.InvalidNativePortAddresses;
        if (native_publish.parseRange(c.native_port_range) == null) return error.InvalidNativePortRange;
        if (c.check and (c.dry_run or c.exec_job != null or c.db_check)) return error.CheckWithOtherMode;
        if (!c.check and c.accept_unsafe.count() > 0) return error.AcceptUnsafeWithoutCheck;
        if (c.native_subid_base < NativeBackend.min_subid_base) return error.InvalidNativeSubidBase;
        // A window is a pause in every job's end, while it waits for jobs that may not come: a day's
        // worth of it is a typo, not a setting.
        if (c.native_settle_window_ms > NativeBackend.max_settle_window_ms) {
            logfmt.warn("config", "setting=RUNNER_NATIVE_SETTLE_WINDOW_MS value={d} max={d} using={d} detail=\"over the most allowed\"", .{
                c.native_settle_window_ms, NativeBackend.max_settle_window_ms, NativeBackend.max_settle_window_ms,
            });
            c.native_settle_window_ms = NativeBackend.max_settle_window_ms;
        }
        // The runner runs with it, as with every unsafe setting (`Unsafe`); `--check` fails on it.
        if (native_memory_stall.unsafe(c.native_memory_stall_secs, c.native_memory_stall_pct))
            logfmt.warn("config", "setting=RUNNER_NATIVE_MEMORY_STALL_SECS value={d} pct={d} unsafe=true detail={f}", .{
                c.native_memory_stall_secs, c.native_memory_stall_pct, logfmt.q(memory_stall_unsafe_why),
            });
        if (c.native_cgroup.len > 0 and !std.mem.eql(u8, c.native_cgroup, "self") and
            !std.mem.eql(u8, c.native_cgroup, "none") and !native_cgroup.within(c.native_cgroup))
            return error.InvalidNativeCgroup;

        if (c.scale_set.len > 0 and
            (!validScaleSet(c.scale_set) or c.platform != .github or c.once))
            return error.InvalidScaleSet;
        if (c.forgejo_job_pick.len > 0) {
            if (c.platform != .forgejo or !validForgejoJobPick(c.forgejo_job_pick))
                return error.InvalidForgejoJobPick;
            if (c.forgejo_peek_token.len == 0) return error.MissingForgejoPeekToken;
        }
        if (c.gitea_scope.len > 0 and (c.platform == .github or !validForgejoJobPick(c.gitea_scope)))
            return error.InvalidGiteaScope;
        if (c.cluster_peers.len > 0) {
            if (c.forgejo_job_pick.len == 0 or !pick.Cluster.valid(c.cluster_peers, c.clusterName()))
                return error.InvalidClusterPeers;
        }
        if (c.cluster_coordinator.len > 0 or c.cluster_key_file.len > 0) {
            if (!validGiteaUrl(c.cluster_coordinator) or c.cluster_key_file.len == 0 or !c.admission)
                return error.InvalidClusterCoordinator;
        }
        if (c.platform != .github) {
            // The runner's own credentials come from the state file once it has registered; the
            // registration token is asked for then, not here (`gitea/state.zig`).
            if (c.gitea_url.len == 0) return error.MissingGiteaUrl;
            if (!validGiteaUrl(c.gitea_url)) return error.InvalidGiteaUrl;
            if (c.gitea_fetch_interval_secs == 0 or
                c.gitea_fetch_interval_max_secs < c.gitea_fetch_interval_secs)
                return error.InvalidNumber;
            c.scope = .{ .org = "gitea" };
            return c;
        }
        if (c.exec_job != null or c.db_check) {
            // Offline mode: no GitHub credentials needed.
            c.gh_token = creds.token orelse "";
            c.scope = .{ .org = "offline" };
            return c;
        }
        // A runner that says it is prod and trusts nothing is a configuration slip (a lost
        // `EnvironmentFile` line, a typo), not a choice: say so now, not in every job's log (#105).
        if (trust.prodLabel(c.labels) and trust.none(c.trusted_refs)) return error.ProdTrustsNoRef;
        if (c.check) {
            // A machine is checked before it has credentials: none is needed, and a token given is
            // never used. The App's and the scope's settings, where given, must still be right.
            if (try ghApp(environ) != null and creds.token != null) return error.GhTokenAndApp;
            if (creds.scope) |s| _ = try Scope.parse(s);
            c.scope = .{ .org = "offline" };
            return c;
        }
        c.gh_app = try ghApp(environ);
        if (c.gh_app != null and creds.token != null) return error.GhTokenAndApp;
        if (c.github_registrations) {
            if (c.gh_app != null or creds.token != null) return error.RegistrationsAndToken;
            if (c.scale_set.len > 0) return error.RegistrationsAndScaleSet;
            c.gh_token = "";
        } else if (c.gh_app == null) c.gh_token = creds.token orelse return error.MissingGhToken;
        c.scope = try Scope.parse(creds.scope orelse return error.MissingGhScope);
        return c;
    }

    /// The GitHub App from `GH_APP_*`, or null when none of them is set. Empty counts as unset,
    /// as the example env file leaves the variables it does not use empty (`GH_TOKEN=`).
    fn ghApp(environ: *const std.process.Environ.Map) Error!?GhApp {
        const id = nonEmpty(environ.get("GH_APP_ID"));
        const file = nonEmpty(environ.get("GH_APP_PRIVATE_KEY_FILE"));
        const pem = nonEmpty(environ.get("GH_APP_PRIVATE_KEY"));
        const installation = nonEmpty(environ.get("GH_APP_INSTALLATION_ID"));
        if (id == null and file == null and pem == null and installation == null) return null;
        const app_id = id orelse return error.MissingGhAppId;
        // It goes into the JWT's JSON as it is.
        for (app_id) |ch| if (!std.ascii.isAlphanumeric(ch)) return error.InvalidGhAppId;
        if (file != null and pem != null) return error.GhAppKeyTwice;
        return .{
            .id = app_id,
            .key = if (file) |f| .{ .file = f } else .{
                .pem = pem orelse return error.MissingGhAppKey,
            },
            .installation_id = if (installation) |v| try num(u64, v) else null,
        };
    }

    fn nonEmpty(v: ?[]const u8) ?[]const u8 {
        const s = v orelse return null;
        return if (s.len == 0) null else s;
    }

    /// `GH_TOKEN` and `GH_SCOPE` as given, by variable or flag, before they are required — a mode
    /// that runs offline needs neither.
    const Credentials = struct { token: ?[]const u8, scope: ?[]const u8 };

    /// Every setting the environment can give (SPEC.md §2's table).
    fn fromEnviron(c: *Config, environ: *const std.process.Environ.Map) Error!void {
        if (environ.get("RUNNER_LABELS")) |v| c.labels = v;
        if (environ.get("RUNNER_PLATFORM")) |v| c.platform = try parsePlatform(v);
        if (environ.get("RUNNER_GITEA_URL")) |v| c.gitea_url = v;
        if (environ.get("RUNNER_GITEA_REGISTRATION_TOKEN")) |v| c.gitea_registration_token = v;
        if (environ.get("RUNNER_GITHUB_REGISTRATIONS")) |v| c.github_registrations = try boolean(v);
        if (environ.get("RUNNER_GITHUB_REGISTRATION_TOKEN")) |v| c.github_registration_token = v;
        if (environ.get("RUNNER_GITEA_FETCH_INTERVAL")) |v| c.gitea_fetch_interval_secs = try secs(v);
        if (environ.get("RUNNER_GITEA_FETCH_INTERVAL_MAX")) |v|
            c.gitea_fetch_interval_max_secs = try secs(v);
        if (environ.get("RUNNER_FORGEJO_JOB_PICK")) |v| c.forgejo_job_pick = v;
        if (environ.get("RUNNER_FORGEJO_PEEK_TOKEN")) |v| c.forgejo_peek_token = v;
        if (environ.get("RUNNER_GITEA_API_TOKEN")) |v| c.gitea_api_token = v;
        if (environ.get("RUNNER_GITEA_SCOPE")) |v| c.gitea_scope = v;
        if (environ.get("RUNNER_CLUSTER_PEERS")) |v| c.cluster_peers = v;
        if (environ.get("RUNNER_CLUSTER_NAME")) |v| c.cluster_name = v;
        if (environ.get("RUNNER_CLUSTER_COORDINATOR")) |v| c.cluster_coordinator = v;
        if (environ.get("RUNNER_CLUSTER_KEY_FILE")) |v| c.cluster_key_file = v;
        if (environ.get("RUNNER_CLUSTER_COLD_DELAY")) |v| c.cluster_cold_delay_secs = try num(u32, v);
        if (environ.get("RUNNER_STATE_DIR")) |v| c.state_dir = v;
        if (environ.get("RUNNER_GROUP_ID")) |v| c.runner_group_id = try num(u64, v);
        if (environ.get("RUNNER_NAME_PREFIX")) |v| c.name_prefix = v;
        if (environ.get("RUNNER_SCALE_SET")) |v| c.scale_set = v;
        if (environ.get("DATABASE_URL")) |v| c.database_url = v;
        if (environ.get("DAGGER_CMD")) |v| daggerIgnored("DAGGER_CMD", v);
        if (environ.get("RUNNER_IMAGE")) |v| c.image = v;
        if (environ.get("LOG_FLUSH_LINES")) |v| c.log_flush_lines = try num(u32, v);
        if (environ.get("LOG_FLUSH_MS")) |v| c.log_flush_ms = try num(u32, v);
        if (environ.get("RUNNER_JS_RUNTIME")) |v| c.js_runtime = try jsRuntime(v);
        if (environ.get("RUNNER_ENGINE")) |v| try daggerSetting("RUNNER_ENGINE", v, "none");
        if (environ.get("RUNNER_ENGINE_CONTAINER")) |v| daggerIgnored("RUNNER_ENGINE_CONTAINER", v);
        if (environ.get("RUNNER_ENGINE_HOST")) |v| daggerIgnored("RUNNER_ENGINE_HOST", v);
        if (environ.get("RUNNER_ENGINE_SILENCE_TIMEOUT")) |v|
            daggerIgnored("RUNNER_ENGINE_SILENCE_TIMEOUT", v);
        if (environ.get("RUNNER_HEALTH_INTERVAL")) |v| c.health_interval_secs = try secs(v);
        if (environ.get("RUNNER_HEALTH_IDLE_INTERVAL")) |v| c.health_idle_interval_secs = try secs(v);
        if (environ.get("RUNNER_METRICS_LISTEN")) |v| c.metrics_listen = try metricsListen(v);
        if (environ.get("DOCKER_HOST")) |v| if (std.mem.startsWith(u8, v, "unix://")) {
            c.docker_socket = v["unix://".len..];
        };
        if (environ.get("RUNNER_DAGGER_NESTING")) |v| try daggerNesting("RUNNER_DAGGER_NESTING", v);
        if (environ.get("RUNNER_PACKAGE_CACHES")) |v| c.package_caches = try boolean(v);
        if (environ.get("RUNNER_TOOL_TREES")) |v| c.tool_trees = try boolean(v);
        if (environ.get("RUNNER_PROVISIONED_IMAGE")) |v| c.provisioned_image = try boolean(v);
        if (environ.get("RUNNER_IMAGE_TAG_TTL")) |v| c.image_tag_ttl_secs = try secs(v);
        if (environ.get("RUNNER_IMAGE_TAG_MAX_STALE")) |v| c.image_tag_max_stale_secs = try secs(v);
        if (environ.get("RUNNER_STEP_CACHE")) |v| c.step_cache = try boolean(v);
        c.hooks = .{
            .started = environ.get(hooks.Which.started.setting()) orelse "",
            .completed = environ.get(hooks.Which.completed.setting()) orelse "",
        };
        if (environ.get("RUNNER_STEP_USER")) |v| c.step_user = try stepUser(v);
        if (environ.get("RUNNER_BACKEND")) |v| try daggerSetting("RUNNER_BACKEND", v, "native");
        if (environ.get("RUNNER_NATIVE_ROOTFS")) |v| c.native_rootfs = v;
        if (environ.get("RUNNER_NATIVE_STORE")) |v| c.native_store = v;
        if (environ.get("RUNNER_NATIVE_ROOTLESS")) |v| c.native_rootless = try boolean(v);
        if (environ.get("RUNNER_NATIVE_DEFER_SYNC")) |v| c.native_defer_sync = try boolean(v);
        if (environ.get("RUNNER_NATIVE_SETTLE_WINDOW_MS")) |v| c.native_settle_window_ms = try num(u32, v);
        if (environ.get("RUNNER_NATIVE_ADD_ALLOW_PRIVATE")) |v| c.native_add_allow_private = try boolean(v);
        if (environ.get("RUNNER_NATIVE_ADD_VIA_PROXY")) |v| c.native_add_via_proxy = try boolean(v);
        if (environ.get("RUNNER_NATIVE_SUBID_BASE")) |v| c.native_subid_base = try num(u32, v);
        if (environ.get("RUNNER_NATIVE_IDMAPPED_UPPER")) |v| c.native_idmapped_upper = try boolean(v);
        if (environ.get("RUNNER_NATIVE_DEFER_COLLECT")) |v| c.native_defer_collect = try boolean(v);
        if (environ.get("RUNNER_NATIVE_SUBNET")) |v| c.native_subnet = v;
        if (environ.get("RUNNER_NATIVE_EGRESS_ALLOW")) |v| c.native_egress_allow = v;
        if (environ.get("RUNNER_NATIVE_PORT_ADDRESSES")) |v| c.native_port_addresses = v;
        if (environ.get("RUNNER_NATIVE_PORT_RANGE")) |v| c.native_port_range = v;
        if (environ.get("RUNNER_NATIVE_PORT_IDLE_TIMEOUT")) |v| c.native_port_idle_timeout = try num(u64, v);
        if (environ.get("RUNNER_NATIVE_HOST_PATHS")) |v| c.native_host_paths = v;
        if (environ.get("RUNNER_NATIVE_DEVICES")) |v| c.native_devices = v;
        if (environ.get("RUNNER_NATIVE_HOST_PATHS_UNMAPPED")) |v| c.native_host_paths_unmapped = try boolean(v);
        if (environ.get("RUNNER_NATIVE_DOCKER_API")) |v| c.native_docker_api = try boolean(v);
        if (environ.get("RUNNER_NATIVE_DOCKER_API_UNTRUSTED")) |v| c.native_docker_api_untrusted = try boolean(v);
        if (environ.get("RUNNER_NATIVE_STORE_MAX_MB")) |v| c.native_store_max_mb = try num(u64, v);
        if (environ.get("RUNNER_NATIVE_VOLUMES_MAX_MB")) |v| c.native_volumes_max_mb = try num(u64, v);
        if (environ.get("RUNNER_NATIVE_IMAGES_MAX_MB")) |v| c.native_images_max_mb = try num(u64, v);
        if (environ.get("RUNNER_NATIVE_MIN_FREE_PCT")) |v| c.native_min_free_pct = try minFree(v);
        if (environ.get("RUNNER_NATIVE_CGROUP")) |v| c.native_cgroup = v;
        if (environ.get("RUNNER_NATIVE_MEMORY_MAX_MB")) |v| c.native_memory_max_mb = try num(u32, v);
        if (environ.get("RUNNER_NATIVE_MEMORY_TOTAL_MB")) |v|
            c.native_memory_total_mb = try num(u32, v);
        if (environ.get("RUNNER_NATIVE_SWAP")) |v| c.native_swap = try boolean(v);
        if (environ.get("RUNNER_NATIVE_PIDS_MAX")) |v| c.native_pids_max = try num(u32, v);
        if (environ.get("RUNNER_NATIVE_MEMORY_STALL_SECS")) |v|
            c.native_memory_stall_secs = try num(u32, v);
        if (environ.get("RUNNER_NATIVE_MEMORY_STALL_PCT")) |v|
            c.native_memory_stall_pct = try stallPct(v);
        if (environ.get("RUNNER_NATIVE_HASHFILES_MEMORY_MB")) |v|
            c.native_hashfiles_memory_mb = try num(u32, v);
        if (environ.get("RUNNER_NATIVE_HASHFILES_TIMEOUT_S")) |v|
            c.native_hashfiles_timeout_s = try num(u32, v);

        if (environ.get("RUNNER_OUTPUT_KEYS")) |v| daggerIgnored("RUNNER_OUTPUT_KEYS", v);
        if (environ.get("RUNNER_ENFORCE_VOLATILE")) |v| c.enforce_volatile = try boolean(v);
        if (environ.get("RUNNER_LOG_SPOOL_DIR")) |v| c.log_spool_dir = v;
        if (environ.get("RUNNER_UV_ENV_IN_CACHE")) |v| c.uv_env_in_cache = try boolean(v);
        if (environ.get("RUNNER_ZIG_LOCAL_CACHE")) |v| c.zig_local_cache = try boolean(v);
        if (environ.get("RUNNER_ZIG_LOCAL_CACHE_MAX_MB")) |v|
            c.zig_local_cache_max_mb = try num(u32, v);
        if (environ.get("RUNNER_CARGO_TARGET_CACHE")) |v| c.cargo_target_cache = try boolean(v);
        if (environ.get("RUNNER_CARGO_TARGET_CACHE_MAX_MB")) |v|
            c.cargo_target_cache_max_mb = try num(u32, v);
        if (environ.get("RUNNER_ZIG_SEED")) |v| c.zig_seed = try zigSeed(v);
        if (environ.get("RUNNER_ZIG_SEED_VERSIONS")) |v| c.zig_seed_versions = v;
        if (environ.get("RUNNER_PREWARM")) |v| try c.setPrewarm(v);
        if (environ.get("RUNNER_OUTPUT_KEYS_MAX_MS")) |v| daggerIgnored("RUNNER_OUTPUT_KEYS_MAX_MS", v);
        if (environ.get("RUNNER_OUTPUT_KEYS_DAYS")) |v| daggerIgnored("RUNNER_OUTPUT_KEYS_DAYS", v);
        if (environ.get("RUNNER_ONCE")) |v| c.once = try boolean(v);
        if (environ.get("RUNNER_COUNT")) |v| c.runners = try count(v);
        if (environ.get("RUNNER_ADMISSION")) |v| c.admission = try boolean(v);
        if (environ.get("RUNNER_LOG_REQUESTS")) |v| c.log_requests = try boolean(v);
        if (environ.get("RUNNER_SHARED_MEMORY_BUDGET")) |v| c.shared_memory_budget = try boolean(v);
        const l = &c.admission_limits;
        if (environ.get("RUNNER_MIN_MEM_AVAILABLE_MB")) |v| l.min_available_mb = try num(u32, v);
        if (environ.get("RUNNER_MEM_PER_JOB_MB")) |v| memPerJobIgnored("RUNNER_MEM_PER_JOB_MB", v);
        if (environ.get("RUNNER_NATIVE_MEM_PER_JOB_MB")) |v|
            l.native_per_job_mb = try num(u32, v);
        if (environ.get("RUNNER_MEM_MARGIN_PERCENT")) |v| l.margin_percent = try percent(v);
        if (environ.get("RUNNER_MAX_MEM_PRESSURE")) |v| l.max_pressure = try percent(v);
        if (environ.get("RUNNER_MAX_SWAP_GROWTH_MB")) |v| l.max_swap_growth_mb = try num(u32, v);
        if (environ.get("RUNNER_MIN_ENGINE_HEADROOM_MB")) |v|
            daggerIgnored("RUNNER_MIN_ENGINE_HEADROOM_MB", v);
        const pr = &l.priority;
        if (environ.get("RUNNER_PRIORITY_POLICY")) |v| c.priority_policy = v;
        if (environ.get("RUNNER_PRIORITY_DEFAULT")) |v| pr.default = try level(v);
        if (environ.get("RUNNER_PRIORITY_ENV_MAX")) |v| pr.env_max = try level(v);
        if (environ.get("RUNNER_PRIORITY_AGE_SECS")) |v| pr.age_step_ms = try secs(v) *| std.time.ms_per_s;
        if (environ.get("RUNNER_PRIORITY_FREEZE")) |v| pr.freeze = try boolean(v);
        if (environ.get("RUNNER_PRIORITY_FREEZE_PRESSURE")) |v| pr.freeze_pressure = try percent(v) * 100;
        if (environ.get("RUNNER_PRIORITY_FREEZE_MAX_SECS")) |v| pr.freeze_max_ms = try secs(v) *| std.time.ms_per_s;
        if (environ.get("RUNNER_ENGINE_CGROUP")) |v| daggerIgnored("RUNNER_ENGINE_CGROUP", v);
        if (environ.get("RUNNER_STOP_GRACE_SECS")) |v| c.stop_grace_secs = try secs(v);
        if (environ.get("RUNNER_IDLE_EXIT")) |v| c.idle_exit_secs = try duration(v);
        if (environ.get("RUNNER_TRUSTED_REFS")) |v| c.trusted_refs = v;
        if (environ.get("RUNNER_TRUSTED_EVENTS")) |v| c.trusted_events = v;
        if (environ.get("RUNNER_REFUSE_FORKS")) |v| c.refuse_forks = try boolean(v);
    }

    /// The flags that take no value and choose what the process does. True when `arg` was one.
    fn modeFlag(c: *Config, arg: []const u8) bool {
        if (std.mem.eql(u8, arg, "--db-check")) c.db_check = true //
        else if (std.mem.eql(u8, arg, "--dry-run")) c.dry_run = true //
        else if (std.mem.eql(u8, arg, "--once")) c.once = true //
        else if (std.mem.eql(u8, arg, "--check")) c.check = true //
        else return false;
        return true;
    }

    /// One `--key value` flag (SPEC.md §2's flag list); flags override the environment.
    fn applyFlag(c: *Config, key: []const u8, val: []const u8, creds: *Credentials) Error!void {
        const eq = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        const l = &c.admission_limits;
        if (eq(key, "token")) creds.token = val //
        else if (eq(key, "scope")) creds.scope = val //
        else if (eq(key, "exec-job")) c.exec_job = val //
        else if (eq(key, "check")) {
            if (!eq(val, "pull")) return error.InvalidCheck;
            c.check = true;
            c.check_pull = true;
        } else if (eq(key, "accept-unsafe")) {
            var names = std.mem.splitScalar(u8, val, ',');
            while (names.next()) |raw| {
                const n = std.mem.trim(u8, raw, " ");
                if (n.len == 0) continue;
                c.accept_unsafe.insert(std.meta.stringToEnum(Unsafe, n) orelse return error.UnknownUnsafe);
            }
        } else if (eq(key, "env-file")) c.env_file = val //
        else if (eq(key, "labels")) c.labels = val //
        else if (eq(key, "platform")) c.platform = try parsePlatform(val) //
        else if (eq(key, "gitea-url")) c.gitea_url = val //
        else if (eq(key, "gitea-registration-token")) c.gitea_registration_token = val //
        else if (eq(key, "gitea-fetch-interval")) c.gitea_fetch_interval_secs = try secs(val) //
        else if (eq(key, "gitea-fetch-interval-max")) c.gitea_fetch_interval_max_secs = try secs(val) //
        else if (eq(key, "forgejo-job-pick")) c.forgejo_job_pick = val //
        else if (eq(key, "forgejo-peek-token")) c.forgejo_peek_token = val //
        else if (eq(key, "gitea-api-token")) c.gitea_api_token = val //
        else if (eq(key, "gitea-scope")) c.gitea_scope = val //
        else if (eq(key, "cluster-peers")) c.cluster_peers = val //
        else if (eq(key, "cluster-name")) c.cluster_name = val //
        else if (eq(key, "cluster-coordinator")) c.cluster_coordinator = val //
        else if (eq(key, "cluster-key-file")) c.cluster_key_file = val //
        else if (eq(key, "cluster-cold-delay")) c.cluster_cold_delay_secs = try num(u32, val) //
        else if (eq(key, "state-dir")) c.state_dir = val //
        else if (eq(key, "group-id")) c.runner_group_id = try num(u64, val) //
        else if (eq(key, "name-prefix")) c.name_prefix = val //
        else if (eq(key, "scale-set")) c.scale_set = val //
        else if (eq(key, "database-url")) c.database_url = val //
        else if (eq(key, "dagger-cmd")) daggerIgnored("--dagger-cmd", val) //
        else if (eq(key, "image")) c.image = val //
        else if (eq(key, "log-flush-lines")) c.log_flush_lines = try num(u32, val) //
        else if (eq(key, "log-flush-ms")) c.log_flush_ms = try num(u32, val) //
        else if (eq(key, "js-runtime")) c.js_runtime = try jsRuntime(val) //
        else if (eq(key, "engine")) try daggerSetting("--engine", val, "none") //
        else if (eq(key, "engine-container")) daggerIgnored("--engine-container", val) //
        else if (eq(key, "engine-host")) daggerIgnored("--engine-host", val) //
        else if (eq(key, "engine-silence-timeout")) daggerIgnored("--engine-silence-timeout", val) //
        else if (eq(key, "health-interval")) c.health_interval_secs = try secs(val) //
        else if (eq(key, "health-idle-interval")) c.health_idle_interval_secs = try secs(val) //
        else if (eq(key, "metrics-listen")) c.metrics_listen = try metricsListen(val) //
        else if (eq(key, "dagger-nesting")) try daggerNesting("--dagger-nesting", val) //
        else if (eq(key, "package-caches")) c.package_caches = try boolean(val) //
        else if (eq(key, "tool-trees")) c.tool_trees = try boolean(val) //
        else if (eq(key, "provisioned-image")) c.provisioned_image = try boolean(val) //
        else if (eq(key, "image-tag-ttl")) c.image_tag_ttl_secs = try secs(val) //
        else if (eq(key, "image-tag-max-stale")) c.image_tag_max_stale_secs = try secs(val) //
        else if (eq(key, "step-cache")) c.step_cache = try boolean(val) //
        else if (eq(key, "step-user")) c.step_user = try stepUser(val) //
        else if (eq(key, "backend")) try daggerSetting("--backend", val, "native") //
        else if (eq(key, "native-rootfs")) c.native_rootfs = val //
        else if (eq(key, "native-store")) c.native_store = val //
        else if (eq(key, "native-rootless")) c.native_rootless = try boolean(val) //
        else if (eq(key, "native-defer-sync")) c.native_defer_sync = try boolean(val) //
        else if (eq(key, "native-settle-window-ms")) c.native_settle_window_ms = try num(u32, val) //
        else if (eq(key, "native-add-allow-private")) c.native_add_allow_private = try boolean(val) //
        else if (eq(key, "native-add-via-proxy")) c.native_add_via_proxy = try boolean(val) //
        else if (eq(key, "native-subid-base")) c.native_subid_base = try num(u32, val) //
        else if (eq(key, "native-idmapped-upper")) c.native_idmapped_upper = try boolean(val) //
        else if (eq(key, "native-defer-collect")) c.native_defer_collect = try boolean(val) //
        else if (eq(key, "native-subnet")) c.native_subnet = val //
        else if (eq(key, "native-egress-allow")) c.native_egress_allow = val //
        else if (eq(key, "native-port-addresses")) c.native_port_addresses = val //
        else if (eq(key, "native-port-range")) c.native_port_range = val //
        else if (eq(key, "native-port-idle-timeout")) c.native_port_idle_timeout = try num(u64, val) //
        else if (eq(key, "native-host-paths")) c.native_host_paths = val //
        else if (eq(key, "native-devices")) c.native_devices = val //
        else if (eq(key, "native-host-paths-unmapped")) c.native_host_paths_unmapped = try boolean(val) //
        else if (eq(key, "native-docker-api")) c.native_docker_api = try boolean(val) //
        else if (eq(key, "native-docker-api-untrusted")) c.native_docker_api_untrusted = try boolean(val) //
        else if (eq(key, "native-store-max-mb")) c.native_store_max_mb = try num(u64, val) //
        else if (eq(key, "native-volumes-max-mb")) c.native_volumes_max_mb = try num(u64, val) //
        else if (eq(key, "native-images-max-mb")) c.native_images_max_mb = try num(u64, val) //
        else if (eq(key, "native-min-free-pct")) c.native_min_free_pct = try minFree(val) //
        else if (eq(key, "native-cgroup")) c.native_cgroup = val //
        else if (eq(key, "native-memory-max-mb")) c.native_memory_max_mb = try num(u32, val) //
        else if (eq(key, "native-memory-total-mb")) c.native_memory_total_mb = try num(u32, val) //
        else if (eq(key, "native-swap")) c.native_swap = try boolean(val) //
        else if (eq(key, "native-pids-max")) c.native_pids_max = try num(u32, val) //
        else if (eq(key, "native-memory-stall-secs")) c.native_memory_stall_secs = try num(u32, val) //
        else if (eq(key, "native-memory-stall-pct")) c.native_memory_stall_pct = try stallPct(val) //
        else if (eq(key, "native-hashfiles-memory-mb")) c.native_hashfiles_memory_mb = try num(u32, val) //
        else if (eq(key, "native-hashfiles-timeout-s")) c.native_hashfiles_timeout_s = try num(u32, val) //

        else if (eq(key, "uv-env-in-cache")) c.uv_env_in_cache = try boolean(val) //
        else if (eq(key, "zig-local-cache")) c.zig_local_cache = try boolean(val) //
        else if (eq(key, "zig-local-cache-max-mb")) c.zig_local_cache_max_mb = try num(u32, val) //
        else if (eq(key, "cargo-target-cache")) c.cargo_target_cache = try boolean(val) //
        else if (eq(key, "cargo-target-cache-max-mb")) c.cargo_target_cache_max_mb = try num(u32, val) //
        else if (eq(key, "zig-seed")) c.zig_seed = try zigSeed(val) //
        else if (eq(key, "zig-seed-versions")) c.zig_seed_versions = val //
        else if (eq(key, "prewarm")) try c.setPrewarm(val) //
        else if (eq(key, "output-keys-max-ms")) daggerIgnored("--output-keys-max-ms", val) //
        else if (eq(key, "log-spool-dir")) c.log_spool_dir = val //
        else if (eq(key, "enforce-volatile")) c.enforce_volatile = try boolean(val) //
        else if (eq(key, "output-keys")) daggerIgnored("--output-keys", val) //
        else if (eq(key, "output-keys-days")) daggerIgnored("--output-keys-days", val) //
        else if (eq(key, "runners")) c.runners = try count(val) //
        else if (eq(key, "admission")) c.admission = try boolean(val) //
        else if (eq(key, "shared-memory-budget")) c.shared_memory_budget = try boolean(val) //
        else if (eq(key, "min-mem-available-mb")) l.min_available_mb = try num(u32, val) //
        else if (eq(key, "mem-per-job-mb")) memPerJobIgnored("--mem-per-job-mb", val) //
        else if (eq(key, "native-mem-per-job-mb")) l.native_per_job_mb = try num(u32, val) //
        else if (eq(key, "mem-margin-percent")) l.margin_percent = try percent(val) //
        else if (eq(key, "max-mem-pressure")) l.max_pressure = try percent(val) //
        else if (eq(key, "max-swap-growth-mb")) l.max_swap_growth_mb = try num(u32, val) //
        else if (eq(key, "min-engine-headroom-mb")) daggerIgnored("--min-engine-headroom-mb", val) //
        else if (eq(key, "priority-policy")) c.priority_policy = val //
        else if (eq(key, "priority-default")) l.priority.default = try level(val) //
        else if (eq(key, "priority-env-max")) l.priority.env_max = try level(val) //
        else if (eq(key, "priority-age-secs")) l.priority.age_step_ms = try secs(val) *| std.time.ms_per_s //
        else if (eq(key, "priority-freeze")) l.priority.freeze = try boolean(val) //
        else if (eq(key, "priority-freeze-pressure")) l.priority.freeze_pressure = try percent(val) * 100 //
        else if (eq(key, "priority-freeze-max-secs")) l.priority.freeze_max_ms = try secs(val) *| std.time.ms_per_s //
        else if (eq(key, "engine-cgroup")) daggerIgnored("--engine-cgroup", val) //
        else if (eq(key, "stop-grace-secs")) c.stop_grace_secs = try secs(val) //
        else if (eq(key, "idle-exit")) c.idle_exit_secs = try duration(val) //
        else if (eq(key, "trusted-refs")) c.trusted_refs = val //
        else if (eq(key, "trusted-events")) c.trusted_events = val //
        else if (eq(key, "refuse-forks")) c.refuse_forks = try boolean(val) //
        else return error.UnknownFlag;
    }

    /// Where logs and run state go: `DATABASE_URL` / `--database-url`, else the standard PG*
    /// variables. Null means the runner logs to stdout only (StdoutSink).
    pub fn pgConfig(
        c: *const Config,
        arena: std.mem.Allocator,
        environ: *const std.process.Environ.Map,
    ) pg.ParseError!?pg.Config {
        if (c.database_url) |u| return try pg.parseUrl(arena, u);
        return pg.fromEnv(environ);
    }

    /// How many `secrets` there can be.
    pub const secrets_max = 6;

    /// Secrets that must never appear in output (SPEC §9).
    pub fn secrets(c: *const Config, buf: *[secrets_max][]const u8) []const []const u8 {
        buf[0] = c.gh_token;
        var n: usize = 1;
        if (c.database_url) |u| {
            buf[n] = u;
            n += 1;
        }
        if (c.gitea_registration_token.len > 0) {
            buf[n] = c.gitea_registration_token;
            n += 1;
        }
        if (c.forgejo_peek_token.len > 0) {
            buf[n] = c.forgejo_peek_token;
            n += 1;
        }
        if (c.gitea_api_token.len > 0) {
            buf[n] = c.gitea_api_token;
            n += 1;
        }
        if (c.github_registration_token.len > 0) {
            buf[n] = c.github_registration_token;
            n += 1;
        }
        return buf[0..n];
    }

    /// Where the runner's persistent state lives: `state_dir`, else under /var/lib for root and the
    /// user's state directory otherwise.
    pub fn stateDir(
        c: *const Config,
        arena: std.mem.Allocator,
        environ: *const std.process.Environ.Map,
    ) ![]const u8 {
        if (c.state_dir.len > 0) return c.state_dir;
        if (std.os.linux.geteuid() == 0) return "/var/lib/zig-runner";
        if (environ.get("XDG_STATE_HOME")) |d| if (d.len > 0)
            return std.fmt.allocPrint(arena, "{s}/zig-runner", .{d});
        const home = environ.get("HOME") orelse "/tmp";
        return std.fmt.allocPrint(arena, "{s}/.local/state/zig-runner", .{home});
    }

    /// This machine's name among `cluster_peers`.
    pub fn clusterName(c: *const Config) []const u8 {
        return if (c.cluster_name.len > 0) c.cluster_name else c.name_prefix;
    }

    /// `RUNNER_FORGEJO_JOB_PICK`'s and `RUNNER_GITEA_SCOPE`'s scope: `user`, `admin`, `org:<name>` or `repo:<owner>/<name>`,
    /// each name 1 to 100 of `[A-Za-z0-9._-]`, as it goes into a URL's path unescaped.
    pub fn validForgejoJobPick(v: []const u8) bool {
        if (std.mem.eql(u8, v, "user") or std.mem.eql(u8, v, "admin")) return true;
        if (std.mem.startsWith(u8, v, "org:")) return validForgeName(v["org:".len..]);
        if (!std.mem.startsWith(u8, v, "repo:")) return false;
        const rest = v["repo:".len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
        return validForgeName(rest[0..slash]) and validForgeName(rest[slash + 1 ..]);
    }

    fn validForgeName(name: []const u8) bool {
        if (name.len == 0 or name.len > 100) return false;
        for (name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._-", ch) == null)
                return false;
        }
        return !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
    }

    /// A scale set's name as it goes into the service's query unescaped: 1 to 64 of
    /// `[A-Za-z0-9._-]`.
    fn validScaleSet(name: []const u8) bool {
        if (name.len == 0 or name.len > 64) return false;
        for (name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._-", ch) == null)
                return false;
        }
        return true;
    }

    fn parsePlatform(s: []const u8) error{InvalidPlatform}!Platform {
        return std.meta.stringToEnum(Platform, s) orelse error.InvalidPlatform;
    }

    /// `http://` or `https://`, a host, and no path: the RPC paths are appended to it.
    pub fn validGiteaUrl(u: []const u8) bool {
        const rest = if (std.mem.startsWith(u8, u, "https://"))
            u["https://".len..]
        else if (std.mem.startsWith(u8, u, "http://"))
            u["http://".len..]
        else
            return false;
        return rest.len > 0 and std.mem.indexOfAny(u8, rest, "/?# ") == null;
    }

    /// `RUNNER_ENGINE`, `RUNNER_BACKEND`: settings of the Dagger backend, which is gone. The one
    /// value that names what the runner now does anyway (`none`, `native`) is taken, with a
    /// warning to remove it; any other is refused, so that a pool set up for Dagger does not start
    /// natively without its operator knowing (`error.DaggerRemoved`, `explain`).
    fn daggerSetting(name: []const u8, val: []const u8, native: []const u8) error{DaggerRemoved}!void {
        if (!std.mem.eql(u8, val, native)) return error.DaggerRemoved;
        daggerDefault(name, val);
    }

    /// `RUNNER_DAGGER_NESTING`: off is taken, with a warning to remove it; on is refused, as there
    /// is no engine for a step's `dagger call` (`daggerSetting`).
    fn daggerNesting(name: []const u8, val: []const u8) error{ DaggerRemoved, InvalidBool }!void {
        if (try boolean(val)) return error.DaggerRemoved;
        daggerDefault(name, val);
    }

    fn daggerDefault(name: []const u8, val: []const u8) void {
        logfmt.warn("config", "setting={f} value={f} detail={f}", .{
            logfmt.q(name),
            logfmt.q(val),
            logfmt.q("how every runner runs now that the Dagger backend is gone; the setting can be removed"),
        });
    }

    /// A setting only the Dagger backend read (its engine, its output keys, the admission gate's
    /// hold on the engine's memory): ignored, with a warning to remove it, as it changes nothing
    /// a native runner does (unlike `daggerSetting`'s, which would change what runs).
    fn daggerIgnored(name: []const u8, val: []const u8) void {
        logfmt.warn("config", "setting={f} value={f} ignored=true detail={f}", .{
            logfmt.q(name),
            logfmt.q(val),
            logfmt.q("a setting of the Dagger backend, which is gone; it can be removed"),
        });
    }

    /// `RUNNER_MEM_PER_JOB_MB`: what the memory gate reserved for a job on the Dagger backend's
    /// engine. Every job is native, and reserves `RUNNER_NATIVE_MEM_PER_JOB_MB` (#732): ignored,
    /// with a warning that says which setting does it now.
    fn memPerJobIgnored(name: []const u8, val: []const u8) void {
        logfmt.warn("config", "setting={f} value={f} ignored=true detail={f}", .{
            logfmt.q(name),
            logfmt.q(val),
            logfmt.q("the memory gate's reservation for a job on the Dagger backend, which is gone; it can be " ++
                "removed. A job reserves RUNNER_NATIVE_MEM_PER_JOB_MB (--native-mem-per-job-mb) until it is learned"),
        });
    }

    fn minFree(s: []const u8) error{InvalidNativeMinFree}!u8 {
        const n = std.fmt.parseInt(u8, s, 10) catch return error.InvalidNativeMinFree;
        return if (n <= 100) n else error.InvalidNativeMinFree;
    }

    fn stallPct(s: []const u8) error{InvalidNativeMemoryStall}!u8 {
        const n = std.fmt.parseInt(u8, s, 10) catch return error.InvalidNativeMemoryStall;
        return if (n >= 1 and n <= 100) n else error.InvalidNativeMemoryStall;
    }

    fn stepUser(s: []const u8) error{InvalidStepUser}!StepUser {
        return std.meta.stringToEnum(StepUser, s) orelse error.InvalidStepUser;
    }

    /// Where the native backend keeps jobs' layers: `native_store`, else under /var/lib for root
    /// and the user's cache directory otherwise.
    pub fn nativeStore(
        c: *const Config,
        arena: std.mem.Allocator,
        environ: *const std.process.Environ.Map,
    ) ![]const u8 {
        if (c.native_store.len > 0) return c.native_store;
        return defaultNativeStore(arena, environ);
    }

    /// `nativeStore` with no setting: for the commands that read the store without a configuration.
    pub fn defaultNativeStore(
        arena: std.mem.Allocator,
        environ: *const std.process.Environ.Map,
    ) ![]const u8 {
        if (environ.get("RUNNER_NATIVE_STORE")) |v| if (v.len > 0) return v;
        if (std.os.linux.geteuid() == 0) return "/var/lib/zig-runner/native";
        if (environ.get("XDG_CACHE_HOME")) |d| if (d.len > 0)
            return std.fmt.allocPrint(arena, "{s}/zig-runner/native", .{d});
        const home = environ.get("HOME") orelse "/tmp";
        return std.fmt.allocPrint(arena, "{s}/.cache/zig-runner/native", .{home});
    }

    /// `<version>=<sha256>`, or empty for none. Both go into a URL and a shell script, so only a
    /// version's characters and 64 lowercase hex digits pass.
    fn zigSeed(s: []const u8) error{InvalidZigSeed}!?ZigSeed {
        if (s.len == 0) return null;
        const at = std.mem.indexOfScalar(u8, s, '=') orelse return error.InvalidZigSeed;
        const version = s[0..at];
        const sha256 = s[at + 1 ..];
        if (!validZigVersion(version) or sha256.len != 64) return error.InvalidZigSeed;
        for (sha256) |ch| {
            if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return error.InvalidZigSeed;
        }
        return .{ .version = version, .sha256 = sha256 };
    }

    fn jsRuntime(s: []const u8) error{InvalidJsRuntime}!JsRuntime {
        return std.meta.stringToEnum(JsRuntime, s) orelse error.InvalidJsRuntime;
    }

    fn num(comptime T: type, s: []const u8) error{InvalidNumber}!T {
        return std.fmt.parseInt(T, s, 10) catch error.InvalidNumber;
    }

    const max_count = 1024;

    fn metricsListen(v: []const u8) error{InvalidMetricsListen}!?std.Io.net.IpAddress {
        if (v.len == 0) return null;
        return metrics.parseListen(v) orelse error.InvalidMetricsListen;
    }

    /// Seconds, up to a day.
    fn secs(s: []const u8) error{InvalidNumber}!u32 {
        const n = try num(u32, s);
        if (n > std.time.s_per_day) return error.InvalidNumber;
        return n;
    }

    /// A duration in seconds, up to a day: a number with an optional unit, `s`, `m` or `h`
    /// (`90`, `90s`, `15m`, `1h`). `0` is none.
    pub fn duration(s: []const u8) error{InvalidNumber}!u32 {
        if (s.len == 0) return error.InvalidNumber;
        const unit: u32 = switch (s[s.len - 1]) {
            's' => 1,
            'm' => std.time.s_per_min,
            'h' => std.time.s_per_hour,
            else => return secs(s),
        };
        const n = try num(u32, s[0 .. s.len - 1]);
        const total = std.math.mul(u32, n, unit) catch return error.InvalidNumber;
        if (total > std.time.s_per_day) return error.InvalidNumber;
        return total;
    }

    /// A priority level: `low`, `normal`, `high` or a digit 0 to 9 (`priority.parseLevel`).
    fn level(s: []const u8) error{InvalidNumber}!u8 {
        return @import("priority.zig").parseLevel(s) orelse error.InvalidNumber;
    }

    /// A count (of runners, of days): 1 to 1024.
    fn count(s: []const u8) error{InvalidNumber}!u32 {
        const n = try num(u32, s);
        if (n < 1 or n > max_count) return error.InvalidNumber;
        return n;
    }

    /// A percentage, 0 to 100; 0 turns the limit off.
    fn percent(s: []const u8) error{InvalidNumber}!u32 {
        const n = try num(u32, s);
        if (n > 100) return error.InvalidNumber;
        return n;
    }

    /// `true`, `false`, or `before-listen` (on, and the native warm first, before listening).
    fn setPrewarm(c: *Config, v: []const u8) error{InvalidBool}!void {
        c.prewarm_before_listen = std.ascii.eqlIgnoreCase(v, "before-listen");
        c.prewarm = c.prewarm_before_listen or try boolean(v);
    }

    fn boolean(s: []const u8) error{InvalidBool}!bool {
        if (std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1")) return true;
        if (std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0")) return false;
        return error.InvalidBool;
    }
};

test "scope parsing" {
    const r = try Scope.parse("octo/repo");
    try std.testing.expectEqualStrings("octo", r.repo.owner);
    try std.testing.expectEqualStrings("repo", r.repo.name);
    try std.testing.expectEqualStrings("acme", (try Scope.parse("org:acme")).org);
    try std.testing.expectError(error.InvalidScope, Scope.parse("nope"));
    try std.testing.expectError(error.InvalidScope, Scope.parse("org:"));
    try std.testing.expectError(error.InvalidScope, Scope.parse("a/b/c"));
}

test "load: env then flag override" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try env.put("LOG_FLUSH_MS", "10");
    const args = [_][:0]const u8{ "runner", "--labels=a,b", "--log-flush-ms", "20", "--dry-run" };
    const c = try Config.load(&env, &args);
    try std.testing.expectEqualStrings("a,b", c.labels);
    try std.testing.expectEqual(@as(u32, 20), c.log_flush_ms);
    try std.testing.expect(c.dry_run);
}

test "load: missing token" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectError(error.MissingGhToken, Config.load(&env, &.{"runner"}));
}

test "DOCKER_HOST" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectEqualStrings("/var/run/docker.sock", (try Config.load(&env, &.{"runner"})).docker_socket);
    try env.put("DOCKER_HOST", "unix:///run/user/1000/docker.sock");
    try std.testing.expectEqualStrings("/run/user/1000/docker.sock", (try Config.load(&env, &.{"runner"})).docker_socket);
}

test "Dagger's settings: what the runner does anyway is taken, anything else refused" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    // A pool already set up natively keeps starting (with a warning to drop the settings).
    try env.put("RUNNER_BACKEND", "native");
    try env.put("RUNNER_ENGINE", "none");
    try env.put("RUNNER_DAGGER_NESTING", "false");
    _ = try Config.load(&env, &.{ "runner", "--backend=native", "--engine=none", "--dagger-nesting=0" });
    // A pool set up for Dagger stops at start, rather than running its jobs natively unasked.
    for ([_][2][]const u8{
        .{ "RUNNER_BACKEND", "dagger" },
        .{ "RUNNER_ENGINE", "direct" },
        .{ "RUNNER_ENGINE", "cli" },
        .{ "RUNNER_DAGGER_NESTING", "true" },
    }) |kv| {
        var e = try env.clone(std.testing.allocator);
        defer e.deinit();
        try e.put(kv[0], kv[1]);
        try std.testing.expectError(error.DaggerRemoved, Config.load(&e, &.{"runner"}));
    }
    for ([_][:0]const u8{ "--backend=dagger", "--engine=direct", "--engine=cli", "--dagger-nesting=true" }) |flag|
        try std.testing.expectError(error.DaggerRemoved, Config.load(&env, &.{ "runner", flag }));
    try env.put("RUNNER_DAGGER_NESTING", "maybe");
    try std.testing.expectError(error.InvalidBool, Config.load(&env, &.{"runner"}));
    // The operator is told what changed, and what to do about it.
    const why = Config.explain(error.DaggerRemoved).?;
    for ([_][]const u8{ "Dagger backend is gone", "Remove RUNNER_BACKEND, RUNNER_ENGINE and RUNNER_DAGGER_NESTING", "fail in Set up job" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, why, part) != null);
}

test "--runners and RUNNER_COUNT" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectEqual(@as(u32, 1), (try Config.load(&env, &.{"runner"})).runners);
    try env.put("RUNNER_COUNT", "8");
    try std.testing.expectEqual(@as(u32, 8), (try Config.load(&env, &.{"runner"})).runners);
    try std.testing.expectEqual(@as(u32, 20), (try Config.load(&env, &.{ "runner", "--runners=20" })).runners);
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{ "runner", "--runners", "0" }));
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--once" })).once);
}

test "--db-check needs no GitHub credentials" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const c = try Config.load(&env, &.{ "runner", "--db-check" });
    try std.testing.expect(c.db_check);
}

test "--check needs no credentials, and still stops on a bad setting" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const c = try Config.load(&env, &.{ "runner", "--check" });
    try std.testing.expect(c.check and !c.check_pull);
    // A token given is never used.
    try env.put("GH_TOKEN", "a-token");
    try std.testing.expectEqualStrings("", (try Config.load(&env, &.{ "runner", "--check" })).gh_token);
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--check=pull" })).check_pull);
    try std.testing.expectError(error.InvalidCheck, Config.load(&env, &.{ "runner", "--check=online" }));
    // A setting the runner would refuse at start, the check refuses too.
    try env.put("RUNNER_NATIVE_SUBNET", "10.0.0.1/8");
    try std.testing.expectError(error.InvalidNativeSubnet, Config.load(&env, &.{ "runner", "--check" }));
    _ = env.swapRemove("RUNNER_NATIVE_SUBNET");
    try env.put("RUNNER_LABELS", "self-hosted,prod");
    try std.testing.expectError(error.ProdTrustsNoRef, Config.load(&env, &.{ "runner", "--check" }));
    _ = env.swapRemove("RUNNER_LABELS");
    // The App's and the scope's settings, where given, are checked as at start.
    try std.testing.expectError(error.InvalidScope, Config.load(&env, &.{ "runner", "--check", "--scope=nope" }));
    try env.put("GH_APP_ID", "123");
    try std.testing.expectError(error.MissingGhAppKey, Config.load(&env, &.{ "runner", "--check" }));
    try env.put("GH_APP_PRIVATE_KEY_FILE", "/etc/zig-runner/app.pem");
    try std.testing.expectError(error.GhTokenAndApp, Config.load(&env, &.{ "runner", "--check" }));
    try env.put("GH_TOKEN", "");
    _ = try Config.load(&env, &.{ "runner", "--check" });
    // Unsafe findings are accepted by name, comma-separated or flag by flag; an unknown name is
    // refused, and so is the flag without --check.
    const accepted = (try Config.load(&env, &.{ "runner", "--check", "--accept-unsafe=rootless,cgroups", "--accept-unsafe", "forward-policy" })).accept_unsafe;
    try std.testing.expectEqual(@as(usize, 3), accepted.count());
    try std.testing.expect(accepted.contains(.rootless) and accepted.contains(.cgroups) and accepted.contains(.@"forward-policy"));
    try std.testing.expectError(error.UnknownUnsafe, Config.load(&env, &.{ "runner", "--check", "--accept-unsafe=rootles" }));
    try std.testing.expect(std.mem.indexOf(u8, Config.explain(error.UnknownUnsafe).?, "rootless, forward-policy, iptables-legacy, cgroups, disk-uncapped") != null);
    try std.testing.expectError(error.AcceptUnsafeWithoutCheck, Config.load(&env, &.{ "runner", "--dry-run", "--accept-unsafe=rootless" }));
    // It is a mode of its own.
    for ([_][:0]const u8{ "--dry-run", "--db-check", "--exec-job=job.json" }) |other|
        try std.testing.expectError(error.CheckWithOtherMode, Config.load(&env, &.{ "runner", "--check", other }));
    // Gitea and Forgejo runners have no token to check either, and their settings are checked.
    try env.put("RUNNER_PLATFORM", "forgejo");
    try std.testing.expectError(error.MissingGiteaUrl, Config.load(&env, &.{ "runner", "--check" }));
    try env.put("RUNNER_GITEA_URL", "https://forgejo.example.com");
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--check" })).check);
}

test "--env-file is taken as a flag, and found before loading" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const args = [_][:0]const u8{ "runner", "--check", "--env-file", "/etc/zig-runner.env" };
    try std.testing.expectEqualStrings("/etc/zig-runner.env", (try Config.load(&env, &args)).env_file.?);
    const found = try @import("env_file.zig").path(&args, &Config.value_less_flags);
    try std.testing.expectEqualStrings("/etc/zig-runner.env", found.?);
}

test "JavaScript actions run on Bun unless Node is asked for" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectEqual(JsRuntime.bun, (try Config.load(&env, &.{"runner"})).js_runtime);
    try env.put("RUNNER_JS_RUNTIME", "node");
    try std.testing.expectEqual(JsRuntime.node, (try Config.load(&env, &.{"runner"})).js_runtime);
    try std.testing.expectEqual(JsRuntime.bun, (try Config.load(&env, &.{ "runner", "--js-runtime=bun" })).js_runtime);
    try env.put("RUNNER_JS_RUNTIME", "deno");
    try std.testing.expectError(error.InvalidJsRuntime, Config.load(&env, &.{"runner"}));
}

test "enforce_volatile: on by default, the variable turns it off, the flag overrides" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).enforce_volatile);
    try env.put("RUNNER_ENFORCE_VOLATILE", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).enforce_volatile);
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--enforce-volatile=true" })).enforce_volatile);
}

test "the Dagger backend's other settings are ignored, whatever their value" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    const plain = try Config.load(&env, &.{"runner"});
    // Nothing a native runner does depends on them, so a pool's old settings do not stop it, even
    // a value they would once have refused.
    for ([_][]const u8{
        "DAGGER_CMD",                    "RUNNER_ENGINE_CONTAINER",       "RUNNER_ENGINE_HOST",
        "RUNNER_ENGINE_SILENCE_TIMEOUT", "RUNNER_OUTPUT_KEYS",            "RUNNER_OUTPUT_KEYS_MAX_MS",
        "RUNNER_OUTPUT_KEYS_DAYS",       "RUNNER_MIN_ENGINE_HEADROOM_MB", "RUNNER_ENGINE_CGROUP",
    }) |name| try env.put(name, "not a number");
    const c = try Config.load(&env, &.{
        "runner",                 "--dagger-cmd=x",             "--engine-container=x",
        "--engine-host=x",        "--engine-silence-timeout=x", "--output-keys=x",
        "--output-keys-max-ms=x", "--output-keys-days=x",       "--min-engine-headroom-mb=x",
        "--engine-cgroup=x",
    });
    try std.testing.expectEqual(plain.admission_limits, c.admission_limits);
}

test "the stop grace: ten minutes by default, in seconds, 0 for none, at most a day" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectEqual(@as(u32, 600), (try Config.load(&env, &.{"runner"})).stop_grace_secs);
    try env.put("RUNNER_STOP_GRACE_SECS", "0");
    try std.testing.expectEqual(@as(u32, 0), (try Config.load(&env, &.{"runner"})).stop_grace_secs);
    try std.testing.expectEqual(@as(u32, 90), (try Config.load(&env, &.{ "runner", "--stop-grace-secs=90" })).stop_grace_secs);
    try env.put("RUNNER_STOP_GRACE_SECS", "86401");
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{"runner"}));
}

test "the idle exit: off by default, a duration with s, m or h, at most a day" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectEqual(@as(u32, 0), (try Config.load(&env, &.{"runner"})).idle_exit_secs);
    for ([_]struct { []const u8, u32 }{
        .{ "15m", 900 }, .{ "90", 90 }, .{ "90s", 90 }, .{ "1h", 3600 }, .{ "0", 0 }, .{ "24h", 86400 },
    }) |case| {
        try env.put("RUNNER_IDLE_EXIT", case[0]);
        try std.testing.expectEqual(case[1], (try Config.load(&env, &.{"runner"})).idle_exit_secs);
    }
    try std.testing.expectEqual(@as(u32, 120), (try Config.load(&env, &.{ "runner", "--idle-exit=2m" })).idle_exit_secs);
    for ([_][]const u8{ "", "m", "15x", "-1m", "25h", "1.5h", "99999999999h" }) |bad| {
        try env.put("RUNNER_IDLE_EXIT", bad);
        try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{"runner"}));
    }
}

test "the health interval: a minute by default, in seconds, 0 turns it off" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    var c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(u32, 60), c.health_interval_secs);
    try env.put("RUNNER_HEALTH_INTERVAL", "0");
    c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(u32, 0), c.health_interval_secs);
    c = try Config.load(&env, &.{ "runner", "--health-interval=15" });
    try std.testing.expectEqual(@as(u32, 15), c.health_interval_secs);
    try env.put("RUNNER_HEALTH_INTERVAL", "often");
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{"runner"}));
}

test "the idle health interval: fifteen minutes by default, in seconds, 0 turns it off" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    var c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(u32, 900), c.health_idle_interval_secs);
    try env.put("RUNNER_HEALTH_IDLE_INTERVAL", "0");
    c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(u32, 0), c.health_idle_interval_secs);
    c = try Config.load(&env, &.{ "runner", "--health-idle-interval=60" });
    try std.testing.expectEqual(@as(u32, 60), c.health_idle_interval_secs);
    try env.put("RUNNER_HEALTH_IDLE_INTERVAL", "often");
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{"runner"}));
}

test "the metrics address: none by default, an IP address and a port, by setting or flag" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).metrics_listen == null);
    try env.put("RUNNER_METRICS_LISTEN", "127.0.0.1:9464");
    try std.testing.expectEqual(@as(u16, 9464), (try Config.load(&env, &.{"runner"})).metrics_listen.?.getPort());
    const flagged = try Config.load(&env, &.{ "runner", "--metrics-listen=[::1]:9465" });
    try std.testing.expect(flagged.metrics_listen.? == .ip6 and flagged.metrics_listen.?.getPort() == 9465);
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--metrics-listen=" })).metrics_listen == null);
    // A name, no port, or a port left to the kernel: nothing a scraper could be pointed at.
    for ([_][]const u8{ "9464", "localhost:9464", "127.0.0.1", "127.0.0.1:0", "127.0.0.1:70000", ":9464" }) |bad| {
        try env.put("RUNNER_METRICS_LISTEN", bad);
        try std.testing.expectError(error.InvalidMetricsListen, Config.load(&env, &.{"runner"}));
    }
}

test "the native hashFiles() limits: GitHub's 120 seconds and a share of memory, or what is set" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(?u32, null), c.native_hashfiles_memory_mb);
    try std.testing.expectEqual(@as(u32, 120), c.native_hashfiles_timeout_s);
    try env.put("RUNNER_NATIVE_HASHFILES_MEMORY_MB", "256");
    try env.put("RUNNER_NATIVE_HASHFILES_TIMEOUT_S", "600");
    const set = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(?u32, 256), set.native_hashfiles_memory_mb);
    try std.testing.expectEqual(@as(u32, 600), set.native_hashfiles_timeout_s);
    const flag = try Config.load(&env, &.{ "runner", "--native-hashfiles-timeout-s=0" });
    try std.testing.expectEqual(@as(u32, 0), flag.native_hashfiles_timeout_s);
}

test "the native memory stall: two minutes at half the time by default, 0 off, a share is a percentage" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(u32, 120), c.native_memory_stall_secs);
    try std.testing.expectEqual(@as(u8, 50), c.native_memory_stall_pct);
    try env.put("RUNNER_NATIVE_MEMORY_STALL_SECS", "0");
    try env.put("RUNNER_NATIVE_MEMORY_STALL_PCT", "80");
    const set = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(u32, 0), set.native_memory_stall_secs);
    try std.testing.expectEqual(@as(u8, 80), set.native_memory_stall_pct);
    const flag = try Config.load(&env, &.{ "runner", "--native-memory-stall-secs=300", "--native-memory-stall-pct=90" });
    try std.testing.expectEqual(@as(u32, 300), flag.native_memory_stall_secs);
    try std.testing.expectEqual(@as(u8, 90), flag.native_memory_stall_pct);
    for ([_][]const u8{ "0", "101", "half" }) |v| {
        try env.put("RUNNER_NATIVE_MEMORY_STALL_PCT", v);
        try std.testing.expectError(error.InvalidNativeMemoryStall, Config.load(&env, &.{"runner"}));
    }
    try std.testing.expect(Config.explain(error.InvalidNativeMemoryStall) != null);
}

test "the native jobs' cgroups and limits: defaults, settings, and parents that are refused" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("", c.native_cgroup);
    try std.testing.expectEqual(@as(?u32, null), c.native_memory_max_mb);
    try std.testing.expectEqual(@as(?u32, null), c.native_memory_total_mb);
    try std.testing.expect(!c.native_swap);
    try std.testing.expectEqual(native_cgroup.default_pids_max, c.native_pids_max);
    try env.put("RUNNER_NATIVE_CGROUP", "self");
    try env.put("RUNNER_NATIVE_MEMORY_MAX_MB", "0");
    try env.put("RUNNER_NATIVE_MEMORY_TOTAL_MB", "2048");
    try env.put("RUNNER_NATIVE_SWAP", "true");
    try env.put("RUNNER_NATIVE_PIDS_MAX", "512");
    const set = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("self", set.native_cgroup);
    try std.testing.expectEqual(@as(?u32, 0), set.native_memory_max_mb);
    try std.testing.expectEqual(@as(?u32, 2048), set.native_memory_total_mb);
    try std.testing.expect(set.native_swap);
    try std.testing.expectEqual(@as(u32, 512), set.native_pids_max);
    try std.testing.expectEqualStrings("/sys/fs/cgroup/zr.slice", (try Config.load(&env, &.{
        "runner",
        "--native-cgroup=/sys/fs/cgroup/zr.slice",
    })).native_cgroup);
    for ([_][]const u8{ "/tmp/x", "/sys/fs/cgroup/../x", "/sys/fs/cgroup", "selfish" }) |bad| {
        try env.put("RUNNER_NATIVE_CGROUP", bad);
        try std.testing.expectError(error.InvalidNativeCgroup, Config.load(&env, &.{"runner"}));
    }
}

test "the native port idle timeout: 300 s by default, 0 for none" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectEqual(@as(u64, 300), (try Config.load(&env, &.{"runner"})).native_port_idle_timeout);
    try env.put("RUNNER_NATIVE_PORT_IDLE_TIMEOUT", "0");
    try std.testing.expectEqual(@as(u64, 0), (try Config.load(&env, &.{"runner"})).native_port_idle_timeout);
    try env.put("RUNNER_NATIVE_PORT_IDLE_TIMEOUT", "soon");
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{"runner"}));
}

test "the native subnet and ids: defaults, and values that are refused" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("10.211.0.0/16", c.native_subnet);
    try std.testing.expectEqual(NativeBackend.default_subid_base, c.native_subid_base);
    try env.put("RUNNER_NATIVE_VOLUMES_MAX_MB", "2048");
    try env.put("RUNNER_NATIVE_IMAGES_MAX_MB", "1024");
    try env.put("RUNNER_NATIVE_MIN_FREE_PCT", "5");
    const limited = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(@as(u64, 2048), limited.native_volumes_max_mb);
    try std.testing.expectEqual(@as(u64, 1024), limited.native_images_max_mb);
    try std.testing.expectEqual(@as(u8, 5), limited.native_min_free_pct);
    try env.put("RUNNER_NATIVE_MIN_FREE_PCT", "101");
    try std.testing.expectError(error.InvalidNativeMinFree, Config.load(&env, &.{"runner"}));
    _ = env.swapRemove("RUNNER_NATIVE_MIN_FREE_PCT");
    try env.put("RUNNER_NATIVE_SUBNET", "10.88.0.0/24");
    try std.testing.expectError(error.InvalidNativeSubnet, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_NATIVE_EGRESS_ALLOW", "192.168.1.0/16");
    try std.testing.expectError(error.InvalidNativeSubnet, Config.load(&env, &.{"runner"}));
    _ = env.swapRemove("RUNNER_NATIVE_SUBNET");
    // Host bits set: refused, naming the setting.
    try std.testing.expectError(error.InvalidNativeEgressAllow, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_NATIVE_EGRESS_ALLOW", "192.168.1.5, 10.0.0.0/8");
    try std.testing.expectEqualStrings("192.168.1.5, 10.0.0.0/8", (try Config.load(&env, &.{"runner"})).native_egress_allow);
    _ = env.swapRemove("RUNNER_NATIVE_EGRESS_ALLOW");
    try env.put("RUNNER_NATIVE_SUBNET", "10.88.0.0/24");
    try std.testing.expectEqualStrings("172.30.0.0/20", (try Config.load(&env, &.{
        "runner",
        "--native-subnet=172.30.0.0/20",
    })).native_subnet);
    _ = env.swapRemove("RUNNER_NATIVE_SUBNET");
    // The addresses a job container's ports may be published on: IPv4 only, checked at load.
    try env.put("RUNNER_NATIVE_PORT_ADDRESSES", "0.0.0.0,192.168.1.5");
    try std.testing.expectEqualStrings("0.0.0.0,192.168.1.5", (try Config.load(&env, &.{"runner"})).native_port_addresses);
    try env.put("RUNNER_NATIVE_PORT_ADDRESSES", "localhost");
    try std.testing.expectError(error.InvalidNativePortAddresses, Config.load(&env, &.{"runner"}));
    try std.testing.expectError(error.InvalidNativePortAddresses, Config.load(&env, &.{
        "runner",
        "--native-port-addresses=::1",
    }));
    _ = env.swapRemove("RUNNER_NATIVE_PORT_ADDRESSES");
    // The host ports a job may name: lo-hi, checked at load.
    try env.put("RUNNER_NATIVE_PORT_RANGE", "30000-39999");
    try std.testing.expectEqualStrings("30000-39999", (try Config.load(&env, &.{"runner"})).native_port_range);
    for ([_][]const u8{ "80-90", "8080", "9000-8000" }) |bad| {
        try env.put("RUNNER_NATIVE_PORT_RANGE", bad);
        try std.testing.expectError(error.InvalidNativePortRange, Config.load(&env, &.{"runner"}));
    }
    _ = env.swapRemove("RUNNER_NATIVE_PORT_RANGE");
    // The idmapped upper: on unless asked off.
    try std.testing.expect((try Config.load(&env, &.{"runner"})).native_idmapped_upper);
    try env.put("RUNNER_NATIVE_IDMAPPED_UPPER", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).native_idmapped_upper);
    _ = env.swapRemove("RUNNER_NATIVE_IDMAPPED_UPPER");
    // The store's upkeep after a job's end: on unless asked off, and a value that is no boolean fails.
    try std.testing.expect((try Config.load(&env, &.{"runner"})).native_defer_collect);
    try env.put("RUNNER_NATIVE_DEFER_COLLECT", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).native_defer_collect);
    try env.put("RUNNER_NATIVE_DEFER_COLLECT", "maybe");
    try std.testing.expectError(error.InvalidBool, Config.load(&env, &.{"runner"}));
    _ = env.swapRemove("RUNNER_NATIVE_DEFER_COLLECT");
    // The window of the shared settle: its default, 0 for none, and a value that is no number fails.
    try std.testing.expectEqual(NativeBackend.default_settle_window_ms, (try Config.load(&env, &.{"runner"})).native_settle_window_ms);
    try env.put("RUNNER_NATIVE_SETTLE_WINDOW_MS", "0");
    try std.testing.expectEqual(@as(u32, 0), (try Config.load(&env, &.{"runner"})).native_settle_window_ms);
    try env.put("RUNNER_NATIVE_SETTLE_WINDOW_MS", "1000");
    try std.testing.expectEqual(@as(u32, 1000), (try Config.load(&env, &.{"runner"})).native_settle_window_ms);
    // Over the most: lowered to it, by the environment and by the flag alike.
    try env.put("RUNNER_NATIVE_SETTLE_WINDOW_MS", "4000000000");
    try std.testing.expectEqual(NativeBackend.max_settle_window_ms, (try Config.load(&env, &.{"runner"})).native_settle_window_ms);
    try std.testing.expectEqual(NativeBackend.max_settle_window_ms, (try Config.load(&env, &.{ "runner", "--native-settle-window-ms=1001" })).native_settle_window_ms);
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).native_add_allow_private);
    try env.put("RUNNER_NATIVE_ADD_ALLOW_PRIVATE", "1");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).native_add_allow_private);
    _ = env.swapRemove("RUNNER_NATIVE_ADD_ALLOW_PRIVATE");
    // The Docker API for untrusted jobs: off unless the operator says so, by either way.
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).native_docker_api_untrusted);
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--native-docker-api-untrusted=true" })).native_docker_api_untrusted);
    try env.put("RUNNER_NATIVE_DOCKER_API_UNTRUSTED", "true");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).native_docker_api_untrusted);
    _ = env.swapRemove("RUNNER_NATIVE_DOCKER_API_UNTRUSTED");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).native_add_via_proxy);
    try env.put("RUNNER_NATIVE_ADD_VIA_PROXY", "true");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).native_add_via_proxy);
    _ = env.swapRemove("RUNNER_NATIVE_ADD_VIA_PROXY");
    try env.put("RUNNER_NATIVE_SETTLE_WINDOW_MS", "soon");
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{"runner"}));
    _ = env.swapRemove("RUNNER_NATIVE_SETTLE_WINDOW_MS");
    try env.put("RUNNER_NATIVE_SUBID_BASE", "99999");
    try std.testing.expectError(error.InvalidNativeSubidBase, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_NATIVE_SUBID_BASE", "100000");
    try std.testing.expectEqual(@as(u32, 100000), (try Config.load(&env, &.{"runner"})).native_subid_base);
}

test "the pre-warm is on by default and can be turned off" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).prewarm);
    try std.testing.expect(!(try Config.load(&env, &.{ "runner", "--prewarm=false" })).prewarm);
    try env.put("RUNNER_PREWARM", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).prewarm);
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).prewarm_before_listen);
    try env.put("RUNNER_PREWARM", "before-listen");
    const bl = try Config.load(&env, &.{"runner"});
    try std.testing.expect(bl.prewarm and bl.prewarm_before_listen);
    const flag = try Config.load(&env, &.{ "runner", "--prewarm=true" });
    try std.testing.expect(flag.prewarm and !flag.prewarm_before_listen);
    try env.put("RUNNER_PREWARM", "maybe");
    try std.testing.expectError(error.InvalidBool, Config.load(&env, &.{"runner"}));
}

test "package caches are on by default and can be turned off" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).package_caches);
    try std.testing.expect(!(try Config.load(&env, &.{ "runner", "--package-caches=false" })).package_caches);
    try env.put("RUNNER_PACKAGE_CACHES", "0");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).package_caches);
}

test "Zig seeding is on by default, for the runner's own Zig; RUNNER_ZIG_SEED_VERSIONS picks others or none" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectEqualStrings(builtin.zig_version_string, (try Config.load(&env, &.{"runner"})).zig_seed_versions);
    try env.put("RUNNER_ZIG_SEED_VERSIONS", "0.17.0,0.16.0");
    try std.testing.expectEqualStrings("0.17.0,0.16.0", (try Config.load(&env, &.{"runner"})).zig_seed_versions);
    try std.testing.expectEqualStrings("", (try Config.load(&env, &.{ "runner", "--zig-seed-versions=" })).zig_seed_versions);
}

test "RUNNER_ZIG_SEED, the explicit override, names a version and a sha256" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).zig_seed == null);
    const sum = "1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026";
    try env.put("RUNNER_ZIG_SEED", "0.17.0=" ++ sum);
    const seed = (try Config.load(&env, &.{"runner"})).zig_seed.?;
    try std.testing.expectEqualStrings("0.17.0", seed.version);
    try std.testing.expectEqualStrings(sum, seed.sha256);
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--zig-seed=" })).zig_seed == null);
    // Both end up in a shell script and a URL: nothing but a version and hex gets through.
    for ([_][]const u8{
        "0.17.0",
        "=" ++ sum,
        "0.17.0=" ++ sum[1..],
        "0.17.0=" ++ sum[1..] ++ "G",
        "0.17.0;rm=" ++ sum,
        "0.17.0 =" ++ sum,
    }) |bad| {
        try env.put("RUNNER_ZIG_SEED", bad);
        try std.testing.expectError(error.InvalidZigSeed, Config.load(&env, &.{"runner"}));
    }
}

test "Zig's local cache and cargo's target cache are kept unless turned off, and uv's setting is read" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).zig_local_cache);
    try std.testing.expect(!(try Config.load(&env, &.{ "runner", "--zig-local-cache=false" })).zig_local_cache);
    try env.put("RUNNER_ZIG_LOCAL_CACHE", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).zig_local_cache);
    try std.testing.expectEqual(@as(u32, 4096), (try Config.load(&env, &.{"runner"})).zig_local_cache_max_mb);
    try env.put("RUNNER_ZIG_LOCAL_CACHE_MAX_MB", "0");
    try std.testing.expectEqual(@as(u32, 0), (try Config.load(&env, &.{"runner"})).zig_local_cache_max_mb);
    try std.testing.expect((try Config.load(&env, &.{"runner"})).cargo_target_cache);
    try std.testing.expect(!(try Config.load(&env, &.{ "runner", "--cargo-target-cache=false" })).cargo_target_cache);
    try env.put("RUNNER_CARGO_TARGET_CACHE", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).cargo_target_cache);
    try std.testing.expectEqual(@as(u32, 4096), (try Config.load(&env, &.{"runner"})).cargo_target_cache_max_mb);
    try env.put("RUNNER_CARGO_TARGET_CACHE_MAX_MB", "0");
    try std.testing.expectEqual(@as(u32, 0), (try Config.load(&env, &.{"runner"})).cargo_target_cache_max_mb);
    try std.testing.expectEqual(@as(u32, 9), (try Config.load(&env, &.{ "runner", "--cargo-target-cache-max-mb=9" })).cargo_target_cache_max_mb);
    try env.put("RUNNER_UV_ENV_IN_CACHE", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).uv_env_in_cache);
}

test "the tool cache's trees are checked in Set up job unless turned off" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).tool_trees);
    try std.testing.expect(!(try Config.load(&env, &.{ "runner", "--tool-trees=false" })).tool_trees);
    try env.put("RUNNER_TOOL_TREES", "0");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).tool_trees);
}

test "the provisioned image is on by default and can be turned off" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).provisioned_image);
    try std.testing.expect(!(try Config.load(&env, &.{ "runner", "--provisioned-image=false" })).provisioned_image);
    try env.put("RUNNER_PROVISIONED_IMAGE", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).provisioned_image);
    try std.testing.expectEqual(@as(u32, 300), (try Config.load(&env, &.{"runner"})).image_tag_ttl_secs);
    try env.put("RUNNER_IMAGE_TAG_TTL", "0");
    try std.testing.expectEqual(@as(u32, 0), (try Config.load(&env, &.{"runner"})).image_tag_ttl_secs);
    try std.testing.expectEqual(@as(u32, 60), (try Config.load(&env, &.{ "runner", "--image-tag-ttl=60" })).image_tag_ttl_secs);
    try std.testing.expectEqual(@as(u32, 86400), (try Config.load(&env, &.{"runner"})).image_tag_max_stale_secs);
    try env.put("RUNNER_IMAGE_TAG_MAX_STALE", "0");
    try std.testing.expectEqual(@as(u32, 0), (try Config.load(&env, &.{"runner"})).image_tag_max_stale_secs);
    try std.testing.expectEqual(@as(u32, 600), (try Config.load(&env, &.{ "runner", "--image-tag-max-stale=600" })).image_tag_max_stale_secs);
}

test "step caching is on by default and can be turned off" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).step_cache);
    try std.testing.expect(!(try Config.load(&env, &.{ "runner", "--step-cache=false" })).step_cache);
    try env.put("RUNNER_STEP_CACHE", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).step_cache);
}

test "RUNNER_TRUSTED_REFS and RUNNER_TRUSTED_EVENTS" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    const unset = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("", unset.trusted_refs);
    try std.testing.expectEqualStrings("push,workflow_dispatch", unset.trusted_events);
    try env.put("RUNNER_TRUSTED_REFS", "refs/heads/main,refs/tags/v*");
    try env.put("RUNNER_TRUSTED_EVENTS", "push");
    const set = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("refs/heads/main,refs/tags/v*", set.trusted_refs);
    try std.testing.expectEqualStrings("push", set.trusted_events);
    const flag = try Config.load(&env, &.{ "runner", "--trusted-refs", "refs/heads/main" });
    try std.testing.expectEqualStrings("refs/heads/main", flag.trusted_refs);
    // Empty is kept as empty, which trusts no ref (`trust.refusal`); `*` is every ref.
    try env.put("RUNNER_TRUSTED_REFS", "");
    try env.put("RUNNER_TRUSTED_EVENTS", "");
    const empty = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("", empty.trusted_refs);
    try std.testing.expectEqualStrings("", empty.trusted_events);
    try env.put("RUNNER_TRUSTED_REFS", "*");
    try env.put("RUNNER_TRUSTED_EVENTS", "*");
    const all = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("*", all.trusted_refs);
    try std.testing.expectEqualStrings("*", all.trusted_events);
}

test "the job hooks are read from the runner's environment, and empty is none" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).hooks.any());
    try env.put("ACTIONS_RUNNER_HOOK_JOB_STARTED", "/etc/hooks/started.sh");
    try env.put("ACTIONS_RUNNER_HOOK_JOB_COMPLETED", "");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("/etc/hooks/started.sh", c.hooks.of(.started));
    try std.testing.expectEqualStrings("", c.hooks.of(.completed));
}

test "RUNNER_REFUSE_FORKS: off unless set, and a value that is not a boolean is refused" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).refuse_forks);
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--refuse-forks=true" })).refuse_forks);
    try env.put("RUNNER_REFUSE_FORKS", "true");
    try std.testing.expect((try Config.load(&env, &.{"runner"})).refuse_forks);
    try env.put("RUNNER_REFUSE_FORKS", "0");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).refuse_forks);
    try env.put("RUNNER_REFUSE_FORKS", "same-repo");
    try std.testing.expectError(error.InvalidBool, Config.load(&env, &.{"runner"}));
}

test "a prod runner with no trusted refs refuses to start; with * or a list it starts" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try env.put("RUNNER_LABELS", "self-hosted,linux,zig,prod");
    const refused = error.ProdTrustsNoRef;
    try std.testing.expectError(refused, Config.load(&env, &.{"runner"}));
    try std.testing.expect(Config.explain(refused) != null);
    try env.put("RUNNER_TRUSTED_REFS", " , ");
    try std.testing.expectError(refused, Config.load(&env, &.{"runner"}));
    // A flag can leave it empty too.
    const flag = [_][:0]const u8{ "runner", "--trusted-refs=" };
    try env.put("RUNNER_TRUSTED_REFS", "refs/heads/main");
    try std.testing.expectError(refused, Config.load(&env, &flag));
    _ = try Config.load(&env, &.{"runner"});
    try env.put("RUNNER_TRUSTED_REFS", "*");
    _ = try Config.load(&env, &.{"runner"});
    // Not prod: no refs is allowed (every job fails, and the log says why).
    try env.put("RUNNER_TRUSTED_REFS", "");
    try env.put("RUNNER_LABELS", "self-hosted,linux,zig,pre-prod");
    _ = try Config.load(&env, &.{"runner"});
}

test "the memory gate is on by default, with limits from the environment or flags" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    const d = try Config.load(&env, &.{"runner"});
    try std.testing.expect(d.admission);
    try std.testing.expectEqual(admission.Limits{}, d.admission_limits);
    try std.testing.expectEqual(@as(u32, 256), d.admission_limits.native_per_job_mb);
    try env.put("RUNNER_MIN_MEM_AVAILABLE_MB", "2048");
    // The Dagger engine's reservation, ignored whatever its value.
    try env.put("RUNNER_MEM_PER_JOB_MB", "not a number");
    try env.put("RUNNER_NATIVE_MEM_PER_JOB_MB", "128");
    try env.put("RUNNER_MAX_MEM_PRESSURE", "20");
    try env.put("RUNNER_MEM_MARGIN_PERCENT", "15");
    try env.put("RUNNER_MAX_SWAP_GROWTH_MB", "128");
    const set = try Config.load(&env, &.{ "runner", "--max-mem-pressure=5" });
    try std.testing.expectEqual(admission.Limits{
        .min_available_mb = 2048,
        .max_pressure = 5,
        .max_swap_growth_mb = 128,
        .native_per_job_mb = 128,
        .margin_percent = 15,
    }, set.admission_limits);
    const native = try Config.load(&env, &.{ "runner", "--native-mem-per-job-mb=0", "--mem-per-job-mb=x" });
    try std.testing.expectEqual(@as(u32, 0), native.admission_limits.native_per_job_mb);
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{ "runner", "--max-mem-pressure=101" }));
    try env.put("RUNNER_ADMISSION", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).admission);
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--admission=true" })).admission);
    try std.testing.expect(d.shared_memory_budget);
    try env.put("RUNNER_SHARED_MEMORY_BUDGET", "false");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).shared_memory_budget);
    try std.testing.expect((try Config.load(&env, &.{ "runner", "--shared-memory-budget=true" })).shared_memory_budget);
    try std.testing.expect(d.log_requests);
    try env.put("RUNNER_LOG_REQUESTS", "0");
    try std.testing.expect(!(try Config.load(&env, &.{"runner"})).log_requests);
}

test "load: GH_TOKEN or a GitHub App, not both and not neither" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_SCOPE", "o/r");
    try env.put("GH_TOKEN", "");
    try std.testing.expectError(error.MissingGhToken, Config.load(&env, &.{"runner"}));

    try env.put("GH_APP_ID", "5561426");
    try std.testing.expectError(error.MissingGhAppKey, Config.load(&env, &.{"runner"}));
    try env.put("GH_APP_PRIVATE_KEY_FILE", "/run/secrets/app.pem");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("5561426", c.gh_app.?.id);
    try std.testing.expectEqualStrings("/run/secrets/app.pem", c.gh_app.?.key.file);
    try std.testing.expectEqual(@as(?u64, null), c.gh_app.?.installation_id);
    try std.testing.expectEqualStrings("", c.gh_token);

    try env.put("GH_TOKEN", "t");
    try std.testing.expectError(error.GhTokenAndApp, Config.load(&env, &.{"runner"}));
    try env.put("GH_TOKEN", "");
    const flag = [_][:0]const u8{ "runner", "--token=t" };
    try std.testing.expectError(error.GhTokenAndApp, Config.load(&env, &flag));

    try env.put("GH_APP_PRIVATE_KEY", "-----BEGIN ...");
    try std.testing.expectError(error.GhAppKeyTwice, Config.load(&env, &.{"runner"}));
    try env.put("GH_APP_PRIVATE_KEY_FILE", "");
    try env.put("GH_APP_ID", "Iv23liJ9gsvCyFqhKLrM");
    try env.put("GH_APP_INSTALLATION_ID", "99");
    const d = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("Iv23liJ9gsvCyFqhKLrM", d.gh_app.?.id);
    try std.testing.expectEqualStrings("-----BEGIN ...", d.gh_app.?.key.pem);
    try std.testing.expectEqual(@as(?u64, 99), d.gh_app.?.installation_id);

    try env.put("GH_APP_ID", "1\",\"x");
    try std.testing.expectError(error.InvalidGhAppId, Config.load(&env, &.{"runner"}));
    try env.put("GH_APP_ID", "");
    try std.testing.expectError(error.MissingGhAppId, Config.load(&env, &.{"runner"}));
}

test "RUNNER_GITHUB_REGISTRATIONS registers from a registration token alone, and with no API credential" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_SCOPE", "o/r");
    try env.put("RUNNER_GITHUB_REGISTRATIONS", "true");
    // No token yet is no error here: a slot that has a saved runner needs none.
    const none = try Config.load(&env, &.{"runner"});
    try std.testing.expect(none.github_registrations);
    try std.testing.expectEqualStrings("", none.gh_token);
    try env.put("RUNNER_GITHUB_REGISTRATION_TOKEN", "AREG-secret");
    const c = try Config.load(&env, &.{"runner"});
    // Redacted wherever the runner writes.
    var buf: [Config.secrets_max][]const u8 = undefined;
    const listed = c.secrets(&buf);
    try std.testing.expectEqualStrings("AREG-secret", listed[listed.len - 1]);
    // One way to register.
    try env.put("GH_TOKEN", "ghp_x");
    try std.testing.expectError(error.RegistrationsAndToken, Config.load(&env, &.{"runner"}));
    _ = env.swapRemove("GH_TOKEN");
    try env.put("GH_APP_ID", "7");
    try env.put("GH_APP_PRIVATE_KEY_FILE", "/k.pem");
    try std.testing.expectError(error.RegistrationsAndToken, Config.load(&env, &.{"runner"}));
    _ = env.swapRemove("GH_APP_ID");
    _ = env.swapRemove("GH_APP_PRIVATE_KEY_FILE");
    // A scale set's runners are made through the API.
    try env.put("RUNNER_SCALE_SET", "zig-set");
    try std.testing.expectError(error.RegistrationsAndScaleSet, Config.load(&env, &.{"runner"}));
    _ = env.swapRemove("RUNNER_SCALE_SET");
    // Off, the API credential is asked for as before.
    try env.put("RUNNER_GITHUB_REGISTRATIONS", "false");
    try std.testing.expectError(error.MissingGhToken, Config.load(&env, &.{"runner"}));
}

test "RUNNER_PLATFORM=gitea needs the instance's address, and no GitHub credentials" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("RUNNER_PLATFORM", "gitea");
    try std.testing.expectError(error.MissingGiteaUrl, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_GITEA_URL", "gitea.example.com");
    try std.testing.expectError(error.InvalidGiteaUrl, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_GITEA_URL", "https://gitea.example.com/sub");
    try std.testing.expectError(error.InvalidGiteaUrl, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_GITEA_URL", "http://127.0.0.1:3300");
    try env.put("RUNNER_GITEA_REGISTRATION_TOKEN", "reg-secret");
    try env.put("RUNNER_GITEA_FETCH_INTERVAL", "5");
    try env.put("RUNNER_GITEA_FETCH_INTERVAL_MAX", "4");
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_GITEA_FETCH_INTERVAL_MAX", "30");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqual(Platform.gitea, c.platform);
    try env.put("RUNNER_PLATFORM", "forgejo");
    try std.testing.expectEqual(Platform.forgejo, (try Config.load(&env, &.{"runner"})).platform);
    try env.put("RUNNER_PLATFORM", "gitea");
    try std.testing.expectEqual(@as(u32, 5), c.gitea_fetch_interval_secs);
    try std.testing.expectEqualStrings("http://127.0.0.1:3300", c.gitea_url);
    // The registration token is redacted wherever the runner writes.
    var buf: [Config.secrets_max][]const u8 = undefined;
    try std.testing.expectEqualStrings("reg-secret", c.secrets(&buf)[1]);
    // Flags override, and GitHub stays the default.
    const flag = [_][:0]const u8{ "runner", "--platform=github", "--token=t", "--scope=o/r" };
    try std.testing.expectEqual(Platform.github, (try Config.load(&env, &flag)).platform);
    try env.put("RUNNER_PLATFORM", "gitlab");
    try std.testing.expectError(error.InvalidPlatform, Config.load(&env, &.{"runner"}));
}

test "priority settings from the environment and flags" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    const d = try Config.load(&env, &.{"runner"});
    const defaults: admission.Limits = .{};
    try std.testing.expectEqual(defaults.priority, d.admission_limits.priority);
    try std.testing.expectEqualStrings("", d.priority_policy);
    try env.put("RUNNER_PRIORITY_POLICY", "/etc/zig-runner/priority");
    try env.put("RUNNER_PRIORITY_DEFAULT", "low");
    try env.put("RUNNER_PRIORITY_ENV_MAX", "8");
    try env.put("RUNNER_PRIORITY_AGE_SECS", "30");
    try env.put("RUNNER_PRIORITY_FREEZE", "true");
    try env.put("RUNNER_PRIORITY_FREEZE_PRESSURE", "15");
    try env.put("RUNNER_PRIORITY_FREEZE_MAX_SECS", "45");
    const c = try Config.load(&env, &.{ "runner", "--priority-age-secs=0" });
    try std.testing.expectEqualStrings("/etc/zig-runner/priority", c.priority_policy);
    try std.testing.expectEqual(@as(u8, 1), c.admission_limits.priority.default);
    try std.testing.expectEqual(@as(u8, 8), c.admission_limits.priority.env_max);
    try std.testing.expectEqual(@as(u32, 0), c.admission_limits.priority.age_step_ms);
    try std.testing.expect(c.admission_limits.priority.freeze);
    try std.testing.expectEqual(@as(u32, 1500), c.admission_limits.priority.freeze_pressure);
    try std.testing.expectEqual(@as(u32, 45_000), c.admission_limits.priority.freeze_max_ms);
    try env.put("RUNNER_PRIORITY_DEFAULT", "urgent");
    try std.testing.expectError(error.InvalidNumber, Config.load(&env, &.{"runner"}));
}

test "a missing or malformed GH_SCOPE, or a bad flag, says what is wanted" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try std.testing.expectError(error.MissingGhScope, Config.load(&env, &.{"runner"}));
    // A bare name is not an organization (deploy/runner.env.example once said it was).
    for ([_][]const u8{ "", "my-org" }) |scope| {
        try env.put("GH_SCOPE", scope);
        try std.testing.expectError(error.InvalidScope, Config.load(&env, &.{"runner"}));
    }
    try env.put("GH_SCOPE", "org:my-org");
    _ = try Config.load(&env, &.{"runner"});
    for ([_]Config.Error{ error.MissingGhScope, error.InvalidScope }) |e|
        try std.testing.expect(std.mem.indexOf(u8, Config.explain(e).?, "org:NAME") != null);
    // `--help` is taken as a flag missing its value: say there is none.
    const help = [_][:0]const u8{ "runner", "--help" };
    try std.testing.expectError(error.MissingFlagValue, Config.load(&env, &help));
    const why = Config.explain(error.MissingFlagValue).?;
    try std.testing.expect(std.mem.indexOf(u8, why, "no --help") != null);
}

test "RUNNER_GITEA_API_TOKEN, which zig-runner token makes registration tokens with, is a secret (#949)" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("RUNNER_PLATFORM", "gitea");
    try env.put("RUNNER_GITEA_URL", "http://127.0.0.1:3300");
    try env.put("RUNNER_GITEA_REGISTRATION_TOKEN", "reg-secret");
    try env.put("RUNNER_FORGEJO_PEEK_TOKEN", "peek-secret");
    try env.put("RUNNER_GITEA_API_TOKEN", "api-secret");
    try env.put("DATABASE_URL", "postgres://u:p@h/db");
    // GitHub's, read whatever the platform: one more secret the buffer must hold.
    try env.put("RUNNER_GITHUB_REGISTRATION_TOKEN", "areg-secret");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("api-secret", c.gitea_api_token);
    // Every secret there can be, at once: the buffer holds them all.
    var buf: [Config.secrets_max][]const u8 = undefined;
    const secrets = c.secrets(&buf);
    try std.testing.expectEqual(@as(usize, Config.secrets_max), secrets.len);
    try std.testing.expectEqualStrings("api-secret", secrets[secrets.len - 2]);
    try std.testing.expectEqualStrings("areg-secret", secrets[secrets.len - 1]);
    const flag = try Config.load(&env, &.{ "runner", "--gitea-api-token=from-flag" });
    try std.testing.expectEqualStrings("from-flag", flag.gitea_api_token);
}

test "RUNNER_GITEA_SCOPE names a scope of Gitea or Forgejo, and GitHub has none (#952)" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("RUNNER_GITEA_URL", "http://127.0.0.1:3300");
    for ([_][]const u8{ "gitea", "forgejo" }) |platform| {
        try env.put("RUNNER_PLATFORM", platform);
        for ([_][]const u8{ "repo:o/r", "org:acme", "user", "admin" }) |ok| {
            try env.put("RUNNER_GITEA_SCOPE", ok);
            try std.testing.expectEqualStrings(ok, (try Config.load(&env, &.{"runner"})).gitea_scope);
        }
        for ([_][]const u8{ "o/r", "org:", "repo:../x", "org:a?b" }) |bad| {
            try env.put("RUNNER_GITEA_SCOPE", bad);
            try std.testing.expectError(error.InvalidGiteaScope, Config.load(&env, &.{"runner"}));
        }
    }
    const flag = try Config.load(&env, &.{ "runner", "--gitea-scope=org:flag" });
    try std.testing.expectEqualStrings("org:flag", flag.gitea_scope);
    try env.put("RUNNER_GITEA_SCOPE", "admin");
    try env.put("RUNNER_PLATFORM", "github");
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectError(error.InvalidGiteaScope, Config.load(&env, &.{"runner"}));
}

test "RUNNER_FORGEJO_JOB_PICK is Forgejo's alone, names a scope, needs a peek token, and the token is a secret (#231)" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("RUNNER_PLATFORM", "forgejo");
    try env.put("RUNNER_GITEA_URL", "http://127.0.0.1:3300");
    try std.testing.expectEqualStrings("", (try Config.load(&env, &.{"runner"})).forgejo_job_pick);
    try env.put("RUNNER_FORGEJO_JOB_PICK", "repo:zradmin/main");
    try std.testing.expectError(error.MissingForgejoPeekToken, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_FORGEJO_PEEK_TOKEN", "peek-secret");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("repo:zradmin/main", c.forgejo_job_pick);
    var buf: [Config.secrets_max][]const u8 = undefined;
    const secrets = c.secrets(&buf);
    try std.testing.expectEqualStrings("peek-secret", secrets[secrets.len - 1]);
    for ([_][]const u8{ "org:zr", "user", "admin" }) |ok| {
        try env.put("RUNNER_FORGEJO_JOB_PICK", ok);
        _ = try Config.load(&env, &.{"runner"});
    }
    for ([_][]const u8{ "repo:zradmin", "repo:a/b/c", "org:", "org:a?b", "everything", "repo:../x" }) |bad| {
        try env.put("RUNNER_FORGEJO_JOB_PICK", bad);
        try std.testing.expectError(error.InvalidForgejoJobPick, Config.load(&env, &.{"runner"}));
    }
    // Gitea hands out the oldest job that matches and cannot take one by its handle.
    try env.put("RUNNER_FORGEJO_JOB_PICK", "user");
    try env.put("RUNNER_PLATFORM", "gitea");
    try std.testing.expectError(error.InvalidForgejoJobPick, Config.load(&env, &.{"runner"}));
}

test "RUNNER_CLUSTER_PEERS goes with the job pick and names this machine once among the others" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("RUNNER_PLATFORM", "forgejo");
    try env.put("RUNNER_GITEA_URL", "http://127.0.0.1:3300");
    try env.put("RUNNER_CLUSTER_PEERS", "a:8800,b");
    try env.put("RUNNER_CLUSTER_NAME", "a");
    // Without the pick there is nothing to rank.
    try std.testing.expectError(error.InvalidClusterPeers, Config.load(&env, &.{"runner"}));
    try env.put("RUNNER_FORGEJO_JOB_PICK", "user");
    try env.put("RUNNER_FORGEJO_PEEK_TOKEN", "peek-secret");
    const c = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("a", c.clusterName());
    try std.testing.expectEqual(@as(u32, 10), c.cluster_cold_delay_secs);
    try env.put("RUNNER_CLUSTER_COLD_DELAY", "0");
    try std.testing.expectEqual(@as(u32, 0), (try Config.load(&env, &.{"runner"})).cluster_cold_delay_secs);
    // RUNNER_NAME_PREFIX is the name when RUNNER_CLUSTER_NAME is not set.
    _ = env.swapRemove("RUNNER_CLUSTER_NAME");
    try env.put("RUNNER_NAME_PREFIX", "b");
    _ = try Config.load(&env, &.{"runner"});
    for ([_][]const u8{ "a,c", "b,b", "b:x", "b:", ":1,b", "b,,a", "b,a/c" }) |bad| {
        try env.put("RUNNER_CLUSTER_PEERS", bad);
        try std.testing.expectError(error.InvalidClusterPeers, Config.load(&env, &.{"runner"}));
    }
}

test "RUNNER_CLUSTER_COORDINATOR goes with a key and the memory gate, on every forge" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    for ([_][]const u8{ "github", "gitea" }) |platform| {
        try env.put("RUNNER_PLATFORM", platform);
        try env.put("RUNNER_GITEA_URL", "http://127.0.0.1:3300");
        try env.put("GH_TOKEN", "t");
        try env.put("GH_SCOPE", "o/r");
        try env.put("RUNNER_CLUSTER_COORDINATOR", "http://192.0.2.7:8590");
        _ = env.swapRemove("RUNNER_CLUSTER_KEY_FILE");
        try std.testing.expectError(error.InvalidClusterCoordinator, Config.load(&env, &.{"runner"}));
        try env.put("RUNNER_CLUSTER_KEY_FILE", "/etc/zig-runner-cluster.key");
        const c = try Config.load(&env, &.{"runner"});
        try std.testing.expectEqualStrings("http://192.0.2.7:8590", c.cluster_coordinator);
        try std.testing.expectEqualStrings("/etc/zig-runner-cluster.key", c.cluster_key_file);
        try env.put("RUNNER_ADMISSION", "0");
        try std.testing.expectError(error.InvalidClusterCoordinator, Config.load(&env, &.{"runner"}));
        _ = env.swapRemove("RUNNER_ADMISSION");
        for ([_][]const u8{ "", "192.0.2.7:8590", "http://192.0.2.7:8590/v1" }) |bad| {
            try env.put("RUNNER_CLUSTER_COORDINATOR", bad);
            try std.testing.expectError(error.InvalidClusterCoordinator, Config.load(&env, &.{"runner"}));
        }
    }
}

test "RUNNER_SCALE_SET names a GitHub scale set; a bad name, Gitea or --once is refused (#231)" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try std.testing.expectEqualStrings("", (try Config.load(&env, &.{"runner"})).scale_set);
    try env.put("RUNNER_SCALE_SET", "zig-prod.arm64_1");
    const named = try Config.load(&env, &.{"runner"});
    try std.testing.expectEqualStrings("zig-prod.arm64_1", named.scale_set);
    const flagged = try Config.load(&env, &.{ "runner", "--scale-set=other" });
    try std.testing.expectEqualStrings("other", flagged.scale_set);
    try std.testing.expectError(error.InvalidScaleSet, Config.load(&env, &.{ "runner", "--once" }));
    const long: [65]u8 = @splat('x');
    for ([_][]const u8{ "has space", "a&b=c", &long }) |bad| {
        try env.put("RUNNER_SCALE_SET", bad);
        try std.testing.expectError(error.InvalidScaleSet, Config.load(&env, &.{"runner"}));
    }
    try env.put("RUNNER_SCALE_SET", "zig");
    try env.put("RUNNER_PLATFORM", "gitea");
    try env.put("RUNNER_GITEA_URL", "https://gitea.example.com");
    try std.testing.expectError(error.InvalidScaleSet, Config.load(&env, &.{"runner"}));
}
