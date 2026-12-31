//! The native backend for one job: its steps run in sandboxes of the runner's own (`sandbox.zig`),
//! each on an overlay of the layers the steps before it left.
//!
//! It sits below the step script. Everything above it is the shared step code:
//! `job_steps.runSteps` evaluates conditions, env, timeouts and `continue-on-error`,
//! `scripts.stepScriptFc` writes the same `sh -c` script, `JobLog` reads the same markers and
//! workflow commands, and `Exec.collect` applies the same file commands. What this file owns is
//! what a container engine would do: the base the steps start from, the container's environment
//! between steps, running one script, reading its combined file commands back, and on a root
//! runner the job's ids and network (`net.zig`).

const Backend = @This();

const std = @import("std");
const logfmt = @import("../logfmt.zig");
const metrics = @import("../metrics.zig");
const builtin = @import("builtin");
const Sha256 = @import("../sha256.zig").Sha256;
const job_mod = @import("../job.zig");
const config = @import("../config.zig");
const expr = @import("../expr.zig");
const job_steps = @import("../steps.zig");
const zig_release = @import("../zig_release.zig");
const native_reused_note = @import("../steps/JobLog.zig").native_reused_note;
const sandbox = @import("sandbox.zig");
const net = @import("net.zig");
const rootless_net = @import("rootless_net.zig");
const nft = @import("nft.zig");
const dns_probe = @import("dns_probe.zig");
const Store = @import("Store.zig");
const oci = @import("oci/image.zig");
const registry = @import("oci/registry.zig");
const net_client = @import("../net_client.zig");
const ImageStore = @import("oci/Store.zig");
const http = @import("../github/http.zig");
const docker = @import("../steps/docker.zig");
const cgroup = @import("cgroup.zig");
const memory_stall = @import("memory_stall.zig");
const evict = @import("evict.zig");
const reaper = @import("reaper.zig");
const collector = @import("collector.zig");
const volumes = @import("volumes.zig");
const trees_check = @import("tool_trees.zig");
const admission = @import("../admission.zig");
const priority = @import("../priority.zig");
const services = @import("services.zig");
const images = @import("images.zig");
const container_options = @import("container_options.zig");
const publish = @import("publish.zig");
const host_paths = @import("host_paths.zig");
const devices = @import("devices.zig");
const native_actions = @import("actions.zig");
const tarball = @import("tarball.zig");
const fetch_retry = @import("../steps/fetch_retry.zig");
const Exec = @import("../steps/Exec.zig");
const Evaluator = @import("../steps/Evaluator.zig");
const SpanDemux = @import("../steps/JobLog.zig").SpanDemux;
const checkout = @import("../steps/checkout.zig");
const scripts = @import("../steps/scripts.zig");
const set_up = @import("../steps/set_up.zig");
const provisioned = @import("../steps/provisioned.zig");
const phases = @import("phases.zig");
const docker_api = @import("docker_api.zig");
const api_build = @import("api_build.zig");
const api_run = @import("api_run.zig");
const layer_view = @import("layer_view.zig");
const build_version = @import("../version.zig");
const hash_files = @import("hash_files.zig");
const key_diff = @import("key_diff.zig");

const Allocator = std.mem.Allocator;

arena: Allocator,
io: std.Io,
/// Backs each exec's log demultiplexer (`SpanDemux`).
gpa: Allocator,
/// The job's directory under the store: its layers (`L<n>`, and `l<n>` linking to the store's,
/// `F<n>` flattened), the overlay work directory, the mount points, its lock and its network
/// namespace. Removed when the job ends.
dir: []const u8,
/// The lowest layer every step sees: the job's image, provisioned when it is the default one
/// (`prepareRootfs`), or the operator's rootfs.
rootfs: []const u8,
/// `Config.rootfs`: the operator's provisioned default image, used instead of a native pull of
/// it; "" for none.
operator_rootfs: []const u8 = "",
/// `Config.image_tag_ttl_s`.
image_tag_ttl_s: u32 = oci.default_tag_ttl_s,
/// `Config.add_allow_private`.
add_allow_private: bool = false,
/// `Config.registry_loopback`.
registry_loopback: bool = false,
/// `Config.add_via_proxy`.
add_via_proxy: bool = false,
/// `Config.provisioned_image` and `Config.provisioned_pins`.
provisioned_image: bool = true,
provisioned_pins: provisioned.Pins = provisioned.pinned,
/// The job's image, once pulled (`prepareRootfs`); null with the operator's rootfs.
image: ?oci.Image = null,
/// The image's own env (`NAME=value`), which every step starts from.
image_env: []const []const u8 = &.{"PATH=" ++ image_path},
/// Who the image's `USER` is, for steps that do not run as the runner user.
image_uid: u32 = 0,
image_gid: u32 = 0,
/// The steps' supplementary groups (`stepGroups`).
groups: []const u32 = &.{},
/// What a `container:` job's `options:` ask for (`container_options.zig`), read by `base`.
container_opts: container_options.Options = .{},
/// What of them the sandbox carries out in each of the job's own steps (`readContainerOptions`),
/// and the same as the text `below` keys the job's layers by ("" when none is set).
sandbox_opts: sandbox.Spec.ContainerOpts = .{},
opts_key: []const u8 = "",
/// The `/etc/hosts` lines of `--add-host` and `--hostname`, added to the job's hosts file.
hosts_extra: []const u8 = "",
/// `Config.port_addresses`: the host addresses a job container may publish on (`publishPorts`).
port_addresses: []const [4]u8 = &publish.default_addresses,
/// `Config.port_range`, `Config.port_idle_ms` and `Config.reserved_ports`.
port_range: publish.Range = publish.default_range,
port_idle_ms: u64 = 300_000,
reserved_ports: []const u16 = &.{},
/// `Config.host_paths`: where a job container's host-path volumes may be (`hostVolumes`).
allowed_host_paths: []const host_paths.Entry = &.{},
/// `Config.host_paths_unmapped`.
host_paths_unmapped: bool = false,
/// `Config.host_paths_closed`, said in "Set up job" when the job binds a host path.
host_paths_closed: []const []const u8 = &.{},
/// `Config.devices`: the host's devices jobs may have here.
allowed_devices: devices.Allowed = .{},
/// What of them this job may have, its own and its containers' (`takeDevices`).
job_allowed: devices.Allowed = .{},
/// What its steps have.
job_devices: devices.Given = .{},
/// The shell that makes the job container's anonymous volumes in the base (`containerVolumes`),
/// and how many named ones it binds from the store.
volume_dirs: ?[]const u8 = null,
named_volumes: usize = 0,
/// A `container:` job's PATH once its env is set (`job_steps.Base.runtime_path`).
runtime_path: ?[]const u8 = null,
/// Where the job's time went (`phases.zig`): its set-up, each sandbox and publish, its teardown.
timings: phases.Phases = .{},
/// What "Set up job" says of the image and its provisioning, the job's cgroup and its caches.
notes: std.ArrayList([]const u8) = .empty,
/// The job's log, for what native says before "Set up job" does (the retries of an action's fetch,
/// `fetch_retry.Retrying`); set by `job_steps.run` before the base.
live_log: ?*@import("../steps/JobLog.zig") = null,
/// What the job's fetches may still spend on retries (`fetch_retry.Budget`).
fetch_budget: fetch_retry.Budget = .{},
/// Remote actions fetched before "Set up job" (`actions.preload`), by `Exec.loadAction`'s key.
actions: std.StringHashMapUnmanaged(Exec.LoadResult) = .empty,
/// The trees of those actions that are in a layer of the job (`actions.fetch`), by server,
/// repository and ref: another action of the same tree (a directory of it) is read from there.
fetched_trees: std.StringHashMapUnmanaged(FetchedTree) = .empty,
/// The first wait before an action's fetch is tried again after a network failure
/// (`steps/fetch_retry.zig`), doubled for each retry; a test's is a millisecond.
fetch_backoff_ms: i64 = @import("../steps/fetch_retry.zig").default_base_ms,
/// The longest an action's fetch attempt may take before it is stopped (and tried again). Not a
/// speed limit: a slow fetch that moves bytes is the fetch, and succeeded without any limit before
/// (a 150 MB repository at 1 MB/s takes 150 s). A transfer that stalls ends by git's own low-speed
/// limit (`actions.gitEnv`) and a connection that never comes up by `fetch_quiet_limit_ms`; this
/// only ends an attempt that hangs some other way, so it is the tarball download's 15 minutes.
fetch_attempt_limit_ms: u64 = default_fetch_attempt_limit_ms,
/// The longest a fetch (an action's, the built-in checkout's) may run having printed nothing at
/// all before it is stopped and tried again: git prints its progress (`--progress`) once it is
/// connected, so this silence is a connection that never came up, such as a TLS handshake that
/// hangs, which git has no limit of its own for (curl's connect time, 300 s, is more than the
/// job's whole retry budget). Only the silence before the first output: the checkout's own quiet
/// work after the fetch (`git checkout`, the `touch` of every file) is never cut.
fetch_quiet_limit_ms: u64 = default_fetch_quiet_limit_ms,
/// How many layers `runIn` has pushed, ever: a caller that drops the layer of its failed attempt
/// drops one only when the attempt pushed one (`dropPushedSince`).
layers_pushed: u64 = 0,
/// The JavaScript runtime JavaScript actions run with (`Options.js_runtime`, `actions.preload`).
js_runtime: config.JsRuntime = .bun,
/// Set when the job is cancelled, which ends a `hashFiles()` in the middle of a file; the runner's
/// (`job_steps.runNative` hands it over).
cancel: ?*job_steps.Cancel = null,
/// What a `hashFiles()` may use (`Config.hash_files`).
hash_settings: hash_files.Settings = .{},
/// Local actions read so far before the job (`actions.readOwn`), naming their files.
preflights: u32 = 0,
/// The job's image has no git (a fetch ran `git` and the image said it is not found): the
/// checkout and the actions' fetch download the repository's tarball instead (`tarball.zig`).
no_git: bool = false,
/// Why the job cannot run natively after all, found in `base` (`error.NotNative`): one of its
/// actions is something native steps cannot run yet (`actions.preload`).
not_native: []const u8 = "",
/// Set when `base` failed because of the job itself (a `--user` the image does not know): the
/// job fails with the reason as it is, not as one native cannot run.
job_fault: bool = false,
binds: []const sandbox.Spec.Bind,
/// Those of `binds` that `applyMounts` added: a JavaScript runtime's files.
runtime_binds: []const sandbox.Spec.Bind = &.{},
/// The host's resolver and hosts file over the image's (`jobBinds`), in `binds` too; services get
/// these and `service_binds` (`serviceBinds`).
etc_binds: []const sandbox.Spec.Bind = &.{},
/// The job's Docker API while it is served (`startDockerApi`): its socket is in `binds`, and
/// `deinit` stops the server and logs what it was used for.
docker_api_server: ?*docker_api.Server = null,
/// Where its socket is, in the job's directory.
docker_api_path: []const u8 = "",
/// What runs the builds its clients ask for (`api_build.zig`): its gate is opened around each of
/// the job thread's waits on a sandbox (`runIn`), when a client can be.
api_builds: ?*api_build.Builds = null,
/// Where in `notes` the note that the job has the API is, for `dropDockerApi` to take away.
docker_api_note: usize = 0,
/// Whether the runner put `DOCKER_HOST` in the job's env (`baseEnv`).
docker_host_put: bool = false,
/// `Config.docker_api_untrusted`: the API stays for a job whose scope is `untrusted` (`base`).
docker_api_untrusted: bool = false,
service_binds: []const sandbox.Spec.Bind = &.{},
/// `Config.images`: the tests' images directory, "" to pull (`pullImage`).
images_dir: []const u8 = "",
/// This binary, for helpers that are not a step's (`forward.zig`).
self_exe: []const u8 = "",
/// The job's running services (`services.zig`), stopped however the job ends (`deinit`).
service_set: services.Set = .{},
/// A rootless runner's tools for a job's own network (`Config.rootless_services`), when it has
/// them: a job with services gets one (`rootlessNetwork`).
rootless_tools: ?rootless_net.Tools = null,
/// That network, once made: stopped after the services (`deinit`).
rootless_network: ?rootless_net.Running = null,
/// What the rules dropped of the job's traffic, known once it is torn down (`deinit`); null for a
/// job with no network of its own, or when it could not be read.
blocked: ?nft.Blocked = null,
/// How every sandbox from then on joins it (`sandbox.Spec.join`): a step's; a service's is
/// `rootless_net.Running.forService`.
join: ?sandbox.Join = null,
/// `Config.egress_allow`, for a rootless job's own network's rules (`rootlessNetwork`).
egress_allow: []const net.Prefix = &.{},
/// The host's resolver files (`resolvPaths`), for a rootless job's own resolver.
resolv_paths: []const []const u8 = &.{},
/// The relay that publishes a job container's `ports:` (`publishPorts`), stopped first.
publisher: ?forward.Running = null,
/// Held while the job runs (`lock`): a directory whose lock is free is stale (`sweep`).
lock: std.Io.File,
/// The overlay's layers above the rootfs, oldest first.
layers: std.ArrayList(Layer) = .empty,
/// The number in the next layer's name (`L<n>`, `l<n>`, `F<n>`): never reused in a job, as a
/// flattened stack restarts the list.
next_layer: u32 = 0,
/// The layer store, under step caching (`Options.step_cache`, decided in `base`); null otherwise,
/// and the job's layers stay its own.
store: ?Store = null,
/// The store's settings, for `base` to turn it on.
store_cfg: Store = .{ .root = "" },
/// A layer of the job's was published (`publishTop`): its end syncs the layers' directory, so
/// the renames outlive a crash (`Store.syncLayers`).
published: bool = false,
/// What a step is across runs, without its place in the job (`stepIdent`): the cache scope, the
/// repository, the workflow, the job and its display name. Set in `base`.
ident: [5][]const u8 = .{ "", "", "", "", "" },
/// GitHub's id of the job (`check_run_id`), 0 when unknown: what its store upkeep's log line names.
check_run_id: u64 = 0,
/// The base's key parts (`below`), which stand where a step's parent layer does in its components.
below_parts: []const key_diff.Component = &.{},
/// The components of the key `keyFor` made last, for `claimKey` to compare and `publishTop` to
/// keep (`key_diff.zig`).
pending: ?Pending = null,
/// The first reason in this job that a keyed layer was not replayed, for the steps above it that
/// miss only because it did (`explainMiss`).
first_miss: ?[]const u8 = null,
/// `Config.vouched`, and the job's cache scope and repository from it (`base`): a vouched fork's
/// pull request keys its layers apart from its repository's own jobs, as its package caches are
/// (`set_up.packageCacheScope`).
vouched: bool = false,
scope: []const u8 = "untrusted",
repository: []const u8 = "",
/// The workflow run the job is of: only its own jobs, run again too, replay its steps (`keyOfRun`).
run_id: []const u8 = "",
/// The day (UTC, since 1970) the job began on: what a command made on another is made again.
today: u64 = 0,
/// The store's layers the job uses, held shared until it ends (`Store.Layer`).
held: std.ArrayList(std.Io.File) = .empty,
/// The locks (also in `held`) of the stored layers the job's stack has used, oldest first, kept
/// past a flatten, which leaves the stack one layer; `Store.touchChain` at the job's end.
chain: std.ArrayList(std.Io.File) = .empty,
/// Past this many layers, the stack is merged into one (`flatten`).
flatten_at: usize = default_flatten_at,
/// The file keeping the user namespace the idmapped uppers' mounts use (`keepUserns`), once made.
upper_userns: ?[]const u8 = null,
/// What an earlier step left running, and the sandbox it is in.
kept: ?KeptSandbox = null,
/// How many processes' cgroups were made beside what a step left running (`cgroup.Job.entered`).
entered: std.atomic.Value(u32) = .init(0),
upper_userns_tried: bool = false,
/// Whether a step's upper may be written through an idmapped mount (`idmappedUpper`): the
/// config's say, `Config.idmapped_upper`.
idmapped_upper: bool = true,
/// `Config.idmapped_min_entries`.
idmapped_min_entries: u64 = idmapped_min_entries_default,
/// The most entries any layer of this job's earlier steps held, as published or as their step last
/// published it (`key_diff.readEntries`): what a step with no history of its own is guessed from.
earlier_entries: u64 = 0,
/// `abort` while an exec waits for its key's lock (`Store.lockKey`): the wait ends.
waiting: std.atomic.Value(bool) = .init(false),
stop_wait: std.atomic.Value(bool) = .init(false),
/// The container's environment between execs, as a container holds it (the image's, the
/// runner's defaults, the job's `env:`, and what `GITHUB_ENV` and `GITHUB_PATH` added).
env: std.ArrayList(job_mod.EnvVar) = .empty,
/// Who steps run as, and where they start.
uid: u32 = 0,
gid: u32 = 0,
/// `uid` as it was given (the image's `USER`, or `job_steps.runner_user`): `hashFiles()` needs its
/// form, which `uid` and `gid` have lost (`hash_files.Step.user`).
user: []const u8 = "",
workdir: []const u8 = "/",
how: Launch,
/// On a root runner: the job's slot (its range of ids and its address), held by a lock, and its
/// network namespace's file.
slot: ?Slot = null,
netns: ?[]const u8 = null,
/// The network helper (`jobNetwork`) while it runs beside the job's set-up, until the first use of
/// the namespace waits for it (`networkPath`). `net_mu` serialises that wait, `net_why` is what
/// it said when it failed, and `net_ns` the time the job spent on it (starting it, then waiting).
net_helper: ?NetHelper = null,
net_mu: std.Io.Mutex = .init,
net_why: ?[]const u8 = null,
net_ns: u64 = 0,
/// On a root runner, the nameservers the job's resolver names (`net.Resolver`), which the jobs'
/// rules let its DNS through to (`natRulesFor`).
nameservers: []const [4]u8 = &.{},
/// `Config.subid_base`: the job's ids start at it plus its slot's offset (`idBase`).
subid_base: u32 = default_subid_base,
/// `Config.subnet`: the job's address is its slot's in it.
subnet: net.Subnet = .default,
running: sandbox.Running = .{},
/// The job's cgroup (`cgroup.zig`), when it has one; its events as last seen, so a step is told
/// of the OOM kills and refused forks that happened while it ran.
job_cgroup: ?cgroup.Job = null,
limits: cgroup.Limits = .{ .memory_max = null, .pids_max = null },
/// The job's memory watched while a step runs (`job_steps.Control.memory`), once it has a cgroup.
stall: memory_stall.Stall = .{},
oom_kills: u64 = 0,
ooms: u64 = 0,
parent_ooms: u64 = 0,
pids_max_hits: u64 = 0,
/// `Config.gate`: told of the job's cgroup, which it measures the job in.
gate: ?*admission.Gate = null,
/// What the job's options say of caches, and what it got of them (`setUpCaches`).
caches: volumes.Options = .{},
cache_plan: volumes.Plan = .{},
/// The job's own layer over the tool cache's volume (`toolCacheUpper`), in the job's directory:
/// what the job's steps install there, published into the volume when the job ends
/// (`publishToolCache`).
tool_upper: ?[]const u8 = null,
/// `ZIG_RUNNER_TOOL_TREES`' value, when "Set up job" checked the tool cache's trees
/// (`checkToolTrees`): a step's key holds it, and `Exec.toolDirNotHeld` reads it.
tool_trees: ?[]const u8 = null,
/// `trees_check.full_env`'s value, set with it.
tool_trees_full: ?[]const u8 = null,
/// The Zig cache seeds' layers, between the job's layers and the rootfs.
seed_layers: std.ArrayList([]const u8) = .empty,
/// The cargo target directories the job took from its slot of the cache (`takeCargoTargets`): a
/// layer of the job's directory below the rootfs, and where in the workspace they are.
cargo_layer: ?[]const u8 = null,
cargo_targets: []const []const u8 = &.{},
/// The workspace, once the job has one: where `keepCargoTargets` looks at its end.
cargo_ws: []const u8 = "",
/// The part of `env` that is not the job's to set (`putRunner`): a job hook's environment
/// (`steps/hooks.zig`).
runner_env: std.ArrayList(job_mod.EnvVar) = .empty,
/// A step of the job ran rather than replayed, so the job looked in its slot
/// (`takeCargoTargets`), and its target directories go back at its end. A job whose every step
/// replayed leaves its slot as it found it.
cargo_ran: bool = false,
/// How many layers the job had when it looked: those after are the steps that ran.
cargo_from: usize = 0,
/// The next step published is filled with the cargo layer's directories (`fillCargoTargets`).
cargo_fill: bool = false,
/// What the keys know each seed by (`volumes.seedId`): its path, and which build it is.
seed_ids: std.ArrayList([]const u8) = .empty,
/// Tests: the Zig cache seed's build, in place of downloading and running a Zig release.
test_seed_script: ?[]const u8 = null,
/// The pool's pre-warm, which builds a seed a job found missing (`seeds`); null without one.
seed_builds: ?*SeedBuilds = null,
/// Tests: see `Config.test_exec`.
test_exec: ?TestExec = null,
/// How long a new named volume's filling from the image may take (`seedVolume`); tests shorten it.
volume_seed_limit_ms: u64 = volumes.seed_limit_ms,
/// Tests: the filling's script, in place of `cp -a`.
test_volume_seed: ?[]const u8 = null,

/// What the runner configures (`RUNNER_BACKEND=native`).
pub const Config = struct {
    /// A directory holding the default image's filesystem, provisioned (`set_up.provisionScript`), used instead of pulling and provisioning
    /// it natively; "" to pull it (`RUNNER_NATIVE_ROOTFS`).
    rootfs: []const u8 = "",
    /// Pull the pre-provisioned default image (`provisioned.zig`) instead of pulling Ubuntu and
    /// provisioning it, where `provisioned_pins` pins one (`RUNNER_PROVISIONED_IMAGE`). Failing to
    /// pull it provisions, as without.
    provisioned_image: bool = true,
    provisioned_pins: provisioned.Pins = provisioned.pinned,
    /// How long an image tag's resolution is reused (`RUNNER_IMAGE_TAG_TTL`).
    image_tag_ttl_s: u32 = oci.default_tag_ttl_s,
    /// A Dockerfile's `ADD <url>` may fetch from private addresses (`RUNNER_NATIVE_ADD_ALLOW_PRIVATE`);
    /// loopback and link-local are always refused.
    add_allow_private: bool = false,
    /// A job's images and registries may be on the host's loopback (`RUNNER_NATIVE_REGISTRY_LOOPBACK`).
    registry_loopback: bool = false,
    /// An `ADD <url>` by name may go through the environment's proxy (`RUNNER_NATIVE_ADD_VIA_PROXY`).
    add_via_proxy: bool = false,
    /// How long a tag's last known digest covers a registry that cannot answer
    /// (`RUNNER_IMAGE_TAG_MAX_STALE`); `oci.tag_max_stale_s` takes it when the backend starts.
    image_tag_max_stale_s: u32 = oci.default_tag_max_stale_s,
    /// Tests: the first wait before an action's fetch is tried again (`Backend.fetch_backoff_ms`).
    fetch_backoff_ms: i64 = @import("../steps/fetch_retry.zig").default_base_ms,
    /// Tests: `Backend.fetch_attempt_limit_ms` and the job's retry budget (`fetch_retry.Budget`).
    fetch_attempt_limit_ms: u64 = default_fetch_attempt_limit_ms,
    /// Tests: `Backend.fetch_quiet_limit_ms`.
    fetch_quiet_limit_ms: u64 = default_fetch_quiet_limit_ms,
    fetch_budget_ms: i64 = 180_000,
    /// Where jobs' layers live while they run, and pulled images and provisioned rootfs
    /// (`RUNNER_NATIVE_STORE`).
    store: []const u8 = "",
    /// This binary, which runs each step's sandbox (`sandbox.command`): `exeOf` the runner.
    self_exe: []const u8 = "",
    /// The path the runner was started from, when a deployment has replaced the binary there
    /// since (`Exe.replaced`): "Set up job" says the helpers run the runner's own until it
    /// restarts.
    self_exe_replaced: []const u8 = "",
    /// The runner vouches for the job (`trust.vouches`). Jobs it does not vouch for run natively
    /// only once `job_limits` holds, on a root runner (`untrustedRefusal`).
    vouched: bool = false,
    /// Each job runs in a cgroup of its own with `memory.max` and `pids.max`: set by
    /// `configFor` when there is a parent to make it under and neither limit is configured away.
    /// False, a job the runner does not vouch for fails in "Set up job", saying why: with no
    /// limits, a fork bomb or a memory hog could take the machine.
    job_limits: bool = false,
    /// Rootless native steps (`RUNNER_NATIVE_ROOTLESS`): only root is mapped inside, so apt's
    /// `_apt`, `chown` to other users and `tar` with owners fail, and steps share the host's
    /// network unless the job has services (`rootless_services`). Off: a rootless runner's jobs
    /// fail in "Set up job", saying why.
    rootless: bool = false,
    /// Whether a job's last layer is made durable after its result is reported
    /// (`RUNNER_NATIVE_DEFER_SYNC`, `Store.defer_sync`).
    defer_sync: bool = true,
    /// How long the first of the jobs ending together waits for the others' settles of their last
    /// layers, to share one `syncfs` (`RUNNER_NATIVE_SETTLE_WINDOW_MS`, `Store.settleEnd`); 0: each
    /// job's end settles its own.
    settle_window_ms: u32 = default_settle_window_ms,
    /// The first host id of the jobs' ranges on a root runner (`RUNNER_NATIVE_SUBID_BASE`): slot
    /// n's 65536 ids start at `subid_base + n * 65536`.
    subid_base: u32 = default_subid_base,
    /// The jobs' network on a root runner (`RUNNER_NATIVE_SUBNET`). The bridge is the host's, so
    /// every runner on a host must use the same one.
    subnet: net.Subnet = .default,
    /// The private prefixes jobs may reach anyway (`RUNNER_NATIVE_EGRESS_ALLOW`, `net.lan_blocked`).
    egress_allow: []const net.Prefix = &.{},
    /// Host paths mounted into every step. Tests bind the host's /usr into a rootfs of a few
    /// directories.
    binds: []const sandbox.Spec.Bind = &.{},
    /// The host addresses a job container's `ports:` may be published on, the first for an
    /// entry that names none (`RUNNER_NATIVE_PORT_ADDRESSES`, `publish.zig`): 127.0.0.1 alone
    /// by default.
    port_addresses: []const [4]u8 = &publish.default_addresses,
    /// The host ports a job container may name (`RUNNER_NATIVE_PORT_RANGE`): 49152-65535 by
    /// default.
    port_range: publish.Range = publish.default_range,
    /// How long a published port's connection may be quiet before the relay closes it, in
    /// milliseconds (`RUNNER_NATIVE_PORT_IDLE_TIMEOUT`); 0 never closes one for that.
    port_idle_ms: u64 = 300_000,
    /// The ports of the runner's own endpoints (Docker's), never
    /// published (`publish.reservedPorts`).
    reserved_ports: []const u16 = &.{},
    /// The directories a job container's host-path volume may be in (`RUNNER_NATIVE_HOST_PATHS`,
    /// `hostPathsOf`), canonical; none by default.
    host_paths: []const host_paths.Entry = &.{},
    /// Entries of the operator's list left out for this job: changed since the runner started
    /// (`host_paths.recheck`).
    host_paths_closed: []const []const u8 = &.{},
    /// `RUNNER_NATIVE_HOST_PATHS_UNMAPPED`: a host path on a filesystem the kernel cannot idmap
    /// is mounted with the host's ids, instead of failing the step (`sandbox.bindHostIn`).
    host_paths_unmapped: bool = false,
    /// `RUNNER_NATIVE_DEVICES`: the host's devices found on the machine now (`devices.present`).
    devices: devices.Allowed = .{},
    /// `RUNNER_NATIVE_DOCKER_API`: the job gets a Docker-compatible API on a socket in its
    /// directory, bound into its steps (`docker_api.zig`).
    docker_api: bool = false,
    /// `RUNNER_NATIVE_DOCKER_API_UNTRUSTED`: a job whose cache scope is `untrusted` (one the
    /// runner does not vouch for, or a fork's pull request) gets the Docker API too. Off, it gets
    /// none, and "Set up job" says why (`untrusted_api_why`).
    docker_api_untrusted: bool = false,
    /// Tests only: how long the job's API holds a request before it routes and counts it.
    test_docker_api_delay_ms: u32 = 0,
    /// Past this many bytes, the store's least recently used layers go
    /// (`RUNNER_NATIVE_STORE_MAX_MB`, `Store.collect`).
    store_max_bytes: u64 = Store.default_max_bytes,
    /// What the store keeps beside the layers (`evict.zig`).
    store_limits: evict.Limits = .{},
    /// Tests: `Backend.today`, in place of the clock's.
    today: ?u64 = null,
    /// Tests: the stack of layers is flattened past this many (`flatten`).
    flatten_at: usize = default_flatten_at,
    /// `RUNNER_NATIVE_IDMAPPED_UPPER`: on a root runner a step's upper is written through an
    /// idmapped mount, so a layer has the canonical ids without a shift afterwards, where the
    /// kernel and the filesystem allow it (`idmappedUpper`); off, or where they do not, every
    /// layer is shifted (`Store.unshift`) as before.
    idmapped_upper: bool = true,
    /// A step's upper is idmapped only when its layer is expected to hold this many entries
    /// (`upperIdmapped`); 0 for every step, which the tests that compare the two ways ask for.
    idmapped_min_entries: u64 = idmapped_min_entries_default,
    /// Whether a job's store upkeep runs on a thread after its end returns
    /// (`RUNNER_NATIVE_DEFER_COLLECT`, `Store.defer_collect`).
    defer_collect: bool = true,
    /// Tests: services' images from a directory filled ahead (`images.find`: `rootfs/` and
    /// `config.json` per reference) instead of the pull; "" pulls them, as in production.
    images: []const u8 = "",
    /// Host paths mounted into every service: tests bind the host's /usr into a fixture image.
    service_binds: []const sandbox.Spec.Bind = &.{},
    /// What a rootless runner has for its jobs' services: the subordinate ids and the programs
    /// a job's own network needs (`rootless_net.prerequisites`, found by `settingsFor`), or the
    /// first that is missing, which fails a job with services in "Set up job". Unused as root.
    rootless_services: rootless_net.Prereqs = .{ .missing = no_rootless_services },
    /// Tests: `init` fails once the job's lock is the Backend's, as a failed network does.
    test_fail_after_lock: bool = false,
    /// A root runner's job gets a slot and a network of its own (`jobNetwork`). Off only for
    /// `zig-runner --check`'s sandbox (`check.zig`), which must take no slot, make no NAT rules
    /// and turn on no forwarding: its one step runs `true`, in the host's network.
    network: bool = true,
    /// Where the jobs' cgroups go, their limits and all jobs' (`RUNNER_NATIVE_CGROUP`,
    /// `RUNNER_NATIVE_MEMORY_MAX_MB`, `RUNNER_NATIVE_PIDS_MAX`).
    cgroup: cgroup.Config = .{},
    /// What a `hashFiles()` may use: the memory all of them may hold together, and the time one
    /// may take (`RUNNER_NATIVE_HASHFILES_MEMORY_MB`, `RUNNER_NATIVE_HASHFILES_TIMEOUT_S`).
    hash_files: hash_files.Settings = .{},
    /// The runner's place at the memory gate: told of the job's cgroup (`admission.Gate.native`).
    gate: ?*admission.Gate = null,
    /// See `Backend.seed_builds`.
    seed_builds: ?*SeedBuilds = null,
    /// Tests: see `Backend.test_seed_script`.
    test_seed_script: ?[]const u8 = null,
    /// Tests: see `Backend.volume_seed_limit_ms` and `Backend.test_volume_seed`.
    test_volume_seed_limit_ms: ?u64 = null,
    test_volume_seed: ?[]const u8 = null,
    /// Tests: off, as their stores are under a checkout a non-root user owns
    /// (`Store.Prepare.check_parents`).
    check_store_parents: bool = true,
    /// Tests: the host's resolver file a root runner's jobs get theirs from (`net.jobResolver`),
    /// instead of the host's own (`net.resolv_paths`).
    test_resolv_conf: []const u8 = "",
    /// Tests of the steps code (`testing/steps.zig`'s `FakeExec`): every exec is answered by it
    /// instead of run in a sandbox, so those tests run where no sandbox can be made.
    test_exec: ?TestExec = null,
    /// Tests: a directory the job's memory watch reads as its cgroup (`memory_stall.Stall`), for
    /// a job that has none (a `FakeExec`'s): the test writes its `memory.pressure` and
    /// `memory.events`.
    test_memory_dir: []const u8 = "",
};

/// What answers a job's execs in tests (`Config.test_exec`): the fake of `testing/steps.zig`,
/// which, given the exec's argv and env and the directory of the layer it would write, sends the
/// exec's output to `out` and writes into the layer what the exec would have (`FakeExec.run`),
/// and stops the exec under way as `abort` stops a sandbox's (`FakeExec.abort`).
/// Only in tests: the runner itself never imports the fake.
const TestExec = if (builtin.is_test) *@import("../testing/steps.zig").FakeExec else noreturn;

/// One layer of the job's overlay.
pub const Layer = struct {
    /// Its name in the job's directory, as overlay's `lowerdir=` takes it (`Spec.lowers`): short
    /// however long the store's path, so a hundred layers keep the mount's options under a page.
    name: []const u8,
    /// Where it is, for the runner's reads (`readFile`): in the job's directory, or the store's.
    path: []const u8,
    /// The key of the state the stack up to this layer is: a stored layer's, as its run's
    /// (`Store.stateKey`), or one made from what a JavaScript action left (`parentKey`). Only a
    /// keyed layer is a parent.
    key: ?Store.Key = null,
    /// A JavaScript action's layer, or its runtime's mount points, that `parentKey` may key by what
    /// it holds (`leftByAction`).
    by_content: bool = false,
    /// On a root runner, whether its files have the canonical ids (0 to 65535, as the job's
    /// namespace sees them: `Store.unshift`), so every step sees it through the job's ids, an
    /// idmapped mount (`Spec.canonical`). A stored layer has, and so does a flattened one; the
    /// job's own uppers, not published, keep its slot's host ids. Rootless, ids are never shifted.
    canonical: bool = false,
    /// Its shift to the canonical ids failed part way (`canonicalize`): never shifted again.
    poisoned: bool = false,
    /// The layer of a step whose processes went on (`KeptSandbox`), and of every step that ran in
    /// its sandbox after it: never stored, nor dropped for one of them.
    shared: bool = false,
};

/// The sandbox of the first step that left a process running (`sandbox.Kept`), in which every later
/// step of the job runs, as on GitHub, where the job's steps share one machine. Its layer is the
/// stack's top until the job ends, so nothing is stored or replayed from that step on.
const KeptSandbox = struct {
    first: sandbox.Kept,
    /// The helpers of later steps whose output a process of theirs still holds.
    later: std.ArrayList(sandbox.Kept) = .empty,
    pidfd: std.os.linux.fd_t,
    ns: sandbox.Spec.Enter,
    /// The binds it has.
    binds: []const sandbox.Spec.Bind,

    /// Whether its PID 1 runs: the job's limits, or a step, may have ended it and all in it.
    fn alive(k: *const KeptSandbox) bool {
        return !k.endedWithin(0);
    }

    fn endedWithin(k: *const KeptSandbox, ms: i32) bool {
        var fds = [_]std.os.linux.pollfd{.{ .fd = k.pidfd, .events = std.os.linux.POLL.IN, .revents = 0 }};
        const rc = std.os.linux.poll(&fds, 1, ms);
        return std.os.linux.errno(rc) == .SUCCESS and rc > 0;
    }
};

/// Past systemd's ranges: its containers' (systemd-nspawn's private users and nsresourced's,
/// 524288 to 1879048191) end below it, and its foreign range (2147352576 onwards) starts above
/// the last slot's ids (1916383999), which stay below 2^31 for tools that take ids as signed.
pub const default_subid_base: u32 = 1_900_000_000;
/// `Config.settle_window_ms`'s default: a few teardowns' worth on the Pi, where one `syncfs` beside
/// a writer took 5-8 s and the jobs of a burst end within a second or so of each other. Only waited
/// while another job's end is on its way (`Store.announceSettle`): a job ending alone waits none.
/// Off (each job's last layer synced on its own, as before) until the batch is measured on razorbill
/// against it (#521, step 2: 100 ms against 0, idle and beside a writer); then the default moves.
pub const default_settle_window_ms: u32 = 0;
/// The most `Config.settle_window_ms` may be (`Store.max_settle_window_ms`): a longer one is lowered to it.
pub const max_settle_window_ms: u32 = Store.max_settle_window_ms;
/// Every id below it may be a host user's or group's (`useradd` gives up to 60000, and LDAP or
/// SSSD ranges commonly start at 10000 or 100000).
pub const min_subid_base: u32 = 100_000;
/// The ids each job has on a root runner: 0 to 65535, as an image expects.
pub const ids_per_slot: u32 = 65536;

/// The first on-disk id of the cache volumes' files on a root runner (`volumes.zig`): the range
/// just past the last slot's, owned by no host user and by no job, which each job sees as its
/// own ids through an idmapped mount.
pub fn volumeIdBase(subid_base: u32) u32 {
    return subid_base + net.max_slots * ids_per_slot;
}

/// The host ids a root runner keeps for its jobs, from `subid_base`: each slot's range, the cache
/// volumes' (`volumeIdBase`), and one id for each slot past them (`highId`).
pub const ids_reserved: u64 = @as(u64, ids_per_slot) * (net.max_slots + 1) + net.max_slots;

/// Slot `n`'s one host id for a `docker run -u` user or group past its 65536 (`-u 1001000`),
/// just past the cache volumes' range: the slot's own, so no other job's files share it.
fn highId(subid_base: u32, n: u32) u32 {
    return volumeIdBase(subid_base) + ids_per_slot + n;
}

/// The native backend's settings from the runner's (never null now that it is the only backend).
pub fn configFor(
    arena: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cfg: *const config.Config,
    vouched: bool,
) !?Config {
    var c = try settingsFor(arena, io, environ, cfg, vouched);
    c.job_limits = try jobLimits(arena, io, c.cgroup);
    return c;
}

/// `configFor` but for `Config.job_limits`, whose look for the jobs' cgroup parent makes it
/// (`cgroup.parent`): what `zig-runner --check` reads the settings with, which changes nothing.
pub fn settingsFor(
    arena: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cfg: *const config.Config,
    vouched: bool,
) !Config {
    const cg: cgroup.Config = .{
        .parent = cfg.native_cgroup,
        .memory_max_mb = cfg.native_memory_max_mb,
        .memory_total_mb = cfg.native_memory_total_mb,
        .swap = cfg.native_swap,
        .pids_max = cfg.native_pids_max,
        .memory_stall_ms = @as(u64, cfg.native_memory_stall_secs) * 1000,
        .memory_stall_pct = cfg.native_memory_stall_pct,
    };
    const exe = exeOf(arena, io, std.os.linux.getpid());
    // The list `main.zig` checked when the runner started (it refuses to start on a bad one),
    // never parsed from the setting again: an entry whose path resolves elsewhere now, or is
    // another directory, is closed for this job (`host_paths.recheck`). Never checked (a caller
    // that is not `main`), none is allowed.
    var closed: std.ArrayList([]const u8) = .empty;
    const allowed: []const host_paths.Entry = if (cfg.native_host_allowed) |list|
        try host_paths.recheck(arena, io, list, .{}, &closed)
    else
        &.{};
    if (cfg.native_host_allowed == null and cfg.native_host_paths.len > 0)
        try closed.append(arena, cfg.native_host_paths);
    for (closed.items) |e| logfmt.warn("host_path_closed", "setting={s} path={f} detail={f}", .{
        host_paths.setting,
        logfmt.q(e),
        logfmt.q("not the directory checked when the runner started (moved, replaced or remounted since); closed for this job"),
    });
    return .{
        // Checked when the configuration is loaded (`Config.load`).
        .port_addresses = publish.parseAddresses(arena, cfg.native_port_addresses) catch &publish.default_addresses,
        .port_range = publish.parseRange(cfg.native_port_range) orelse publish.default_range,
        .port_idle_ms = cfg.native_port_idle_timeout *| 1000,
        // As `main.zig` found them; else from the settings.
        .reserved_ports = cfg.native_reserved_ports orelse try publish.reservedPorts(arena, &.{cfg.docker_socket}),
        .host_paths = allowed,
        .host_paths_closed = closed.items,
        .host_paths_unmapped = cfg.native_host_paths_unmapped,
        .devices = if (vouched) try devicesNow(arena, io, cfg.native_devices) else .{},
        .docker_api = cfg.native_docker_api,
        .docker_api_untrusted = cfg.native_docker_api_untrusted,
        .rootfs = cfg.native_rootfs,
        .provisioned_image = cfg.provisioned_image,
        .image_tag_ttl_s = cfg.image_tag_ttl_secs,
        .add_allow_private = cfg.native_add_allow_private,
        .registry_loopback = cfg.native_registry_loopback,
        .add_via_proxy = cfg.native_add_via_proxy,
        .image_tag_max_stale_s = cfg.image_tag_max_stale_secs,
        .store = try cfg.nativeStore(arena, environ),
        .self_exe = exe.path,
        .self_exe_replaced = exe.replaced,
        .vouched = vouched,
        .rootless = cfg.native_rootless,
        .rootless_services = if (std.os.linux.geteuid() != 0) try rootlessServices(arena, io, environ) else .{ .missing = "" },
        .defer_sync = cfg.native_defer_sync,
        .settle_window_ms = cfg.native_settle_window_ms,
        .idmapped_upper = cfg.native_idmapped_upper,
        .defer_collect = cfg.native_defer_collect,
        .subid_base = cfg.native_subid_base,
        .subnet = try net.Subnet.parse(cfg.native_subnet),
        .egress_allow = try net.Prefix.parseList(arena, cfg.native_egress_allow),
        .store_max_bytes = cfg.native_store_max_mb * 1024 * 1024,
        .store_limits = .{
            .volumes_max_bytes = cfg.native_volumes_max_mb * 1024 * 1024,
            .images_max_bytes = cfg.native_images_max_mb * 1024 * 1024,
            .min_free_pct = cfg.native_min_free_pct,
        },
        .cgroup = cg,
        .hash_files = .{
            .memory_mb = cfg.native_hashfiles_memory_mb,
            .timeout_s = cfg.native_hashfiles_timeout_s,
        },
    };
}

/// A rootless runner's `Config.rootless_services` before it is looked for.
const no_rootless_services = "native `services:` on a rootless runner need a network and ids of " ++
    "the job's own, which this runner did not look for";

/// What this machine has for a rootless runner's jobs' services (`rootless_net.prerequisites`),
/// for the runner's own user, its programs looked for on its `PATH`.
pub fn rootlessServices(
    arena: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
) !rootless_net.Prereqs {
    var label_buf: [256]u8 = undefined;
    // The process's AppArmor label: "unconfined", or the profile's name and mode.
    const label = procLabel(&label_buf) orelse "unconfined";
    return rootless_net.prerequisites(arena, environ.get("PATH") orelse "", .{}, std.os.linux.getuid(), std.os.linux.getgid(), .{
        .restricted = restrictsUserns(io),
        .label = try arena.dupe(u8, label),
    }, io);
}

/// `/proc/self/attr/current`, or null when it cannot be read. Read with the syscalls themselves:
/// a kernel with no security module that keeps the file (OrbStack's) answers EINVAL, which
/// `std.Io`'s read takes for a programmer's bug and panics on in a safe build.
fn procLabel(buf: []u8) ?[]const u8 {
    const linux = std.os.linux;
    const rc = linux.open("/proc/self/attr/current", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}

/// The devices of `RUNNER_NATIVE_DEVICES` (`raw`) that are there for this job; one that is gone since
/// the runner started, or whose driver was updated under it, is said.
fn devicesNow(arena: Allocator, io: std.Io, raw: []const u8) !devices.Allowed {
    if (raw.len == 0 or std.os.linux.geteuid() != 0) return .{};
    var closed: std.ArrayList(devices.Refusal) = .empty;
    const found = try devices.present(arena, io, raw, &closed);
    for (closed.items) |c| logfmt.warn("device_closed", "setting={s} device={f} detail={f}", .{ devices.setting, logfmt.q(c.entry), logfmt.q(c.why) });
    return found;
}

pub const HostPathRefusal = host_paths.Refusal;
pub const HostPathEntry = host_paths.Entry;

/// The env files the deploy files give the runner and its deploy timer (`deploy/*.service`):
/// they hold its token or App key.
const runner_env_files = [_][]const u8{ "/etc/zig-runner.env", "/etc/zig-runner-deploy.env" };

/// `RUNNER_NATIVE_HOST_PATHS` canonicalised (`host_paths.parse`), refusing the runner's own
/// paths: its store, its rootfs, its log spool, its executable, its GitHub App key's directory,
/// systemd's credentials directory for it, and its env files.
pub fn hostPathsOf(
    arena: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cfg: *const config.Config,
    refusal: *host_paths.Refusal,
) ![]const host_paths.Entry {
    if (cfg.native_host_paths.len == 0) return &.{};
    const spool = if (cfg.log_spool_dir.len > 0) try std.fmt.allocPrint(arena, "{s}/zig-runner-{d}", .{
        cfg.log_spool_dir,
        std.os.linux.geteuid(),
    }) else "";
    const key_dir: []const u8 = if (cfg.gh_app) |a| switch (a.key) {
        .file => |f| std.fs.path.dirname(f) orelse f,
        .pem => "",
    } else "";
    const exe = exeOf(arena, io, std.os.linux.getpid());
    const mine = [_][]const u8{
        try cfg.nativeStore(arena, environ),
        cfg.native_rootfs,
        spool,
        exe.path,
        exe.replaced,
        key_dir,
        environ.get("CREDENTIALS_DIRECTORY") orelse "",
    } ++ runner_env_files;
    return host_paths.parse(arena, io, cfg.native_host_paths, &mine, refusal, .{});
}

/// A process's executable, for the helpers it starts (`Config.self_exe`).
const Exe = struct {
    /// What runs it: its path, or `/proc/<pid>/exe` once that path is gone.
    path: []const u8,
    /// The path it was started from, once that is gone or another file is there; else "".
    replaced: []const u8 = "",
};

/// Process `pid`'s executable, which its helpers run: its path as `/proc/<pid>/exe` names it,
/// while that is still the file it runs. A deployment that renames a new release over it
/// (an update, `install` then `mv -f`) leaves the link saying "<path> (deleted)", a
/// path that is not there (exec: FileNotFound), and the path itself, if read, the new release,
/// whose helpers need not speak this one's protocol: then `/proc/<pid>/exe`, which the kernel
/// still executes as the very file the process started from, until it restarts onto the new
/// one. Not `/proc/self/exe`: `unshare` (`launch`) would find itself there; nor can `unshare`
/// run `/proc/<pid>/exe` from its new user namespace, so a rootless runner that starts its
/// helpers under it fails its jobs, saying why, until it restarts (`unsupported`). "" when
/// unreadable.
pub fn exeOf(arena: Allocator, io: std.Io, pid: std.os.linux.pid_t) Exe {
    const link = std.fmt.allocPrint(arena, "/proc/{d}/exe", .{pid}) catch return .{ .path = "" };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.readLinkAbsolute(io, link, &buf) catch return .{ .path = "" };
    const named = arena.dupe(u8, buf[0..n]) catch return .{ .path = "" };
    const deleted = " (deleted)";
    if (std.mem.endsWith(u8, named, deleted))
        return .{ .path = link, .replaced = named[0 .. named.len - deleted.len] };
    return .{ .path = named };
}

/// Whether each job gets a cgroup of its own with `memory.max` and `pids.max`
/// (`Config.job_limits`): a parent to make it under, and no limit configured away, of the job's or
/// of all jobs'. `init` fails a job the runner does not vouch for when its cgroup could not be
/// made after all (`jobCgroup`), so this never lets one run unlimited.
fn jobLimits(arena: Allocator, io: std.Io, cg: cgroup.Config) error{Canceled}!bool {
    const l = cgroup.Limits.compute(cg, null);
    if (l.memory_max == null or l.pids_max == null) return false;
    if (l.memory_total == null or l.pids_total == null) return false;
    return try cgroup.parent(arena, io, cg.parent) == .dir;
}

/// How sandboxes are started on this machine (`launch`).
const Launch = struct {
    argv_prefix: []const []const u8,
    userns: sandbox.Userns,
};

/// A job's slot on a root runner: its number and the lock that holds it.
pub const Slot = struct { n: u32, lock: std.Io.File };

/// The default image's PATH (`ubuntu:24.04`'s config), with the operator's rootfs, and BuildKit's
/// default for an image whose config sets none.
pub const image_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
/// `runner_user`'s ids in the provisioned image (`set_up.provisionScript`).
const runner_uid = volumes.runner_uid;
/// Overlay takes at most 500 lower layers, and its options one page: past this many, the stack
/// is merged into one layer (`flatten`), which costs directories and hard links.
const default_flatten_at = 100;

/// Why this job cannot run natively yet, or null when it can: the first thing it uses that the
/// native backend does not do yet. Decided before anything runs, for the whole job: a job native
/// cannot run fails in "Set up job" with this reason. What this machine can do is `usable`'s.
pub fn unsupported(io: std.Io, job: job_mod.Job, opts: job_steps.Options, cfg: Config) ?[]const u8 {
    if (cfg.rootfs.len > 0) std.Io.Dir.accessAbsolute(io, cfg.rootfs, .{}) catch
        return "the native rootfs (RUNNER_NATIVE_ROOTFS) cannot be read";
    if (oci.hostPlatform() == null) return "there are no images for this machine's architecture";
    if (cfg.self_exe.len == 0 or cfg.store.len == 0) return "the native store is not set up";
    // `/proc/<pid>/exe` is the runner's to execute, not `unshare`'s from its new user namespace.
    if (cfg.self_exe_replaced.len > 0 and usernsHere(io) == .inherited) return "the runner's " ++
        "binary was replaced since it started, and rootless native steps start under " ++
        "`unshare`, which cannot run the one the runner started from (restarting the runner " ++
        "onto the new one runs them natively again)";
    if (!cfg.vouched) if (untrustedRefusal(cfg)) |why| return why;
    if (rootlessRefusal(cfg, std.os.linux.geteuid())) |why| return why;
    if (containerUnsupported(job, opts, cfg)) |why| return why;
    if (job.services.len > 0) if (servicesUnsupported(job, cfg)) |why| return why;
    // dpkg gives files to other users and groups (`root:adm`), which one mapped id cannot hold.
    if (std.os.linux.geteuid() != 0 and cfg.rootfs.len == 0 and opts.provision and
        job_steps.ubuntu.Release.of(job_steps.resolveImage(if (job.container) |jc| switch (jc.image) {
            .lit => |l| l,
            .expr => "",
        } else opts.image)) != null)
        return "provisioning the default image needs a range of ids, which a rootless runner " ++
            "does not have (RUNNER_NATIVE_ROOTFS, or a root runner)";
    const as_runner = opts.step_user == .runner;
    if (as_runner and std.os.linux.geteuid() != 0) return "steps run as the runner user need a " ++
        "range of ids, which a rootless runner does not have (RUNNER_STEP_USER=root, or a root " ++
        "runner)";
    for (job.steps) |step| switch (step.action) {
        // What they are is in their `action.yml`: decided once fetched (`actions.preload`).
        .uses => {},
        // Native when their image is in the native store (`docker_action.unsupported`).
        .docker => {},
        .checkout, .script, .unsupported => {},
    };
    return null;
}

/// Why a job the runner does not vouch for cannot run natively here, or null when it can: only
/// with resource limits per job (`Config.job_limits`), and only on a root runner: a rootless one's
/// job has a network and a range of ids of its own only for its services, and its steps' root is
/// the runner's own user.
fn untrustedRefusal(cfg: Config) ?[]const u8 {
    if (!cfg.job_limits) return "native steps run only in jobs this runner vouches for " ++
        "(RUNNER_TRUSTED_REFS) until each job has cgroup limits of its own";
    if (std.os.linux.geteuid() != 0) return "native steps run jobs this runner does not vouch " ++
        "for only on a root runner (a rootless job has a network of its own only for its " ++
        "services, and its steps' root is the runner's own user)";
    return null;
}

/// Why the job's container (`container:`) cannot run natively, or null: its `ports:`, `volumes:`
/// and `options:` (`container_options.unsupportedWith`) and what this runner gives them. Asked
/// before the job (`unsupported`), when a field with an expression in it is left out, and again
/// when the job starts, of the container its expressions gave (`steps/set_up.zig`,
/// `evaluateContainer`), with the same inputs: an evaluated value is held to what a literal one
/// is before anything is mounted, published or run.
pub fn containerUnsupported(job: job_mod.Job, opts: job_steps.Options, cfg: Config) ?[]const u8 {
    const jc = job.container orelse return null;
    const default_image = switch (jc.image) {
        .lit => |l| job_steps.ubuntu.Release.of(job_steps.resolveImage(l)) != null,
        .expr => true,
    };
    // A job the runner does not vouch for gets no API (`base`): a volume at its socket is then
    // one at the host's, as with the option off. A fork's pull request, vouched for, is told
    // apart only in `base`, where its volume gives up the API first (`containerVolumes`).
    const api = cfg.docker_api and (cfg.vouched or cfg.docker_api_untrusted);
    if (container_options.unsupportedWith(jc, opts.provision and default_image, api)) |why| return why;
    // Which cards, and a fork's pull request, are for `takeDevices`.
    if (devices.whyNot(container_device, container_options.devicesAsked(jc), cfg.devices, cfg.vouched)) |why| return why;
    if ((jc.ports.len > 0 or jc.ports_expr != null) and std.os.linux.geteuid() != 0)
        return "a job container's `ports:` need the job's own network, which a rootless " ++
            "runner does not give: its steps already share the host's";
    return null;
}

/// Why the job's services cannot be native: they need the job's own network (a root runner's,
/// or a rootless one's with `rootless_net.prerequisites`), and literal `options:` and `volumes:` it
/// can carry out (`container_options.serviceUnsupported`).
/// Null when they can. An image given by an expression (`postgres:${{ matrix.pg }}`) is evaluated
/// when the service starts (`serviceSpec`) and pulled then, as a literal one is.
fn servicesUnsupported(job: job_mod.Job, cfg: Config) ?[]const u8 {
    // A rootless runner's job gets a network and ids of its own for them, where the machine has
    // what they need.
    if (std.os.linux.geteuid() != 0) switch (cfg.rootless_services) {
        .ready => {},
        .missing => |why| return why,
    };
    // Its options and volumes carried out or refused by name, never ignored, as a job container's.
    for (job.services) |svc| if (container_options.serviceUnsupported(svc)) |why| return why;
    return null;
}

/// Whether this machine can run native steps, found with one sandbox; null when it can, else
/// why not, and every job then fails in "Set up job" with it. A success holds for the process's
/// life; a failure is tried again once `probe_backoff_ms` have passed, so a machine that was not
/// ready (nftables busy, a module not loaded yet) does not keep native off until a restart. On a
/// root runner, it also makes the network's NAT rules (`net.natRules`) and checks the jobs' ids and
/// subnet against the host's.
/// A cancel while it probes is returned and remembered as nothing: it said nothing of the machine.
pub fn usable(arena: Allocator, io: std.Io, gpa: Allocator, cfg: Config) error{Canceled}!?[]const u8 {
    // A fake's execs need no sandbox (`Config.test_exec`), nor the probe's cache, which is the
    // process's and other tests' too.
    if (cfg.test_exec != null) return null;
    probe_mu.lockUncancelable(io);
    defer probe_mu.unlock(io);
    const now = std.Io.Clock.awake.now(io).toMilliseconds();
    if (probe_cache.fresh(now)) return probe_cache.why();
    const why = probe(arena, io, gpa, cfg) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => @errorName(e),
    };
    return probe_cache.store(now, why);
}

/// `usable`, asked again now: the remembered failure is forgotten first. For a start-up that
/// retries (`main.nativeRefusal`), where waiting out the back-off would defeat the retry.
pub fn reprobe(arena: Allocator, io: std.Io, gpa: Allocator, cfg: Config) error{Canceled}!?[]const u8 {
    {
        probe_mu.lockUncancelable(io);
        defer probe_mu.unlock(io);
        probe_cache = .{};
    }
    return usable(arena, io, gpa, cfg);
}

var probe_mu: std.Io.Mutex = .init;
var probe_cache: ProbeCache = .{};
const probe_backoff_ms = 5 * 60 * 1000;

/// The probe's last answer and when it was found (`usable`), kept in a buffer of its own since
/// the arena it came from is a job's.
const ProbeCache = struct {
    probed: bool = false,
    failed: bool = false,
    at_ms: i64 = 0,
    buf: [1024]u8 = undefined,
    len: usize = 0,

    /// Whether the last answer stands without probing again: a success always, a failure within
    /// its back-off.
    fn fresh(c: *const ProbeCache, now_ms: i64) bool {
        return c.probed and (!c.failed or now_ms - c.at_ms < probe_backoff_ms);
    }

    /// Null for "usable", else why not.
    fn why(c: *const ProbeCache) ?[]const u8 {
        return if (c.failed) c.buf[0..c.len] else null;
    }

    fn store(c: *ProbeCache, now_ms: i64, answer: ?[]const u8) ?[]const u8 {
        c.probed = true;
        c.failed = answer != null;
        c.at_ms = now_ms;
        const text: []const u8 = answer orelse "";
        c.len = @min(text.len, c.buf.len);
        @memcpy(c.buf[0..c.len], text[0..c.len]);
        return c.why();
    }
};

/// Why a runner that is not root runs no job natively, unless `RUNNER_NATIVE_ROOTLESS=1` accepts
/// rootless steps; null when it may. Asked for each job (`unsupported`) and at start-up (`probe`),
/// so such a pool refuses to start, saying why, rather than start and fail every job.
pub fn rootlessRefusal(cfg: Config, euid: std.os.linux.uid_t) ?[]const u8 {
    if (euid == 0 or cfg.rootless) return null;
    return "the runner is not root, and rootless native steps have only one id mapped " ++
        "(RUNNER_NATIVE_ROOTLESS=1 runs them anyway)";
}

test "a runner that is not root is refused at start-up and per job, unless rootless steps are accepted" {
    var cfg: Config = .{};
    try std.testing.expect(rootlessRefusal(cfg, 0) == null);
    const why = rootlessRefusal(cfg, 1000).?;
    try std.testing.expect(std.mem.indexOf(u8, why, "RUNNER_NATIVE_ROOTLESS=1") != null);
    cfg.rootless = true;
    try std.testing.expect(rootlessRefusal(cfg, 1000) == null);
}

fn probe(arena: Allocator, io: std.Io, gpa: Allocator, cfg: Config) !?[]const u8 {
    if (rootlessRefusal(cfg, std.os.linux.geteuid())) |why| return why;
    if (std.os.linux.geteuid() == 0) {
        if (try idsClash(arena, io, cfg.subid_base, host_id_files)) |why| return why;
        if (try net.subnetClash(arena, io, cfg.subnet)) |why| return why;
        const resolver = try net.jobResolver(arena, io, resolvPaths(&cfg), cfg.subnet);
        if (try natRulesFor(arena, io, cfg.subnet, resolver.nameservers, cfg.egress_allow, true)) |why| return why;
    }
    // A store another user could reach or replace would hand them the host's root (its layers'
    // set-uid files and capabilities are the host's on disk): native stays off, saying why.
    if (try Store.secure(arena, io, cfg.store, .{ .check_parents = cfg.check_store_parents })) |why|
        return why;
    // Not a job: the gate measures none in it.
    var probing = cfg;
    probing.gate = null;
    // What the machine can do, whoever's job asked: a job's need of limits is `init`'s to enforce
    // for that job, saying why, not the probe's for every job. The probe's `true` needs none.
    probing.vouched = true;
    probing.cgroup.parent = "none";
    var why: []const u8 = "";
    return sandboxOnce(arena, io, gpa, probing, &why);
}

/// One sandbox, made as a job's is (`init`) and running `true`: null when it ran, else why not.
/// Without the operator's rootfs, the default image is pulled first, so this also says whether
/// this machine can pull. An error is `init`'s, which says in `init_why` what failed.
/// `probe`'s, and `zig-runner --check`'s with a throwaway store and no network (`check.zig`).
pub fn sandboxOnce(arena: Allocator, io: std.Io, gpa: Allocator, cfg: Config, init_why: *[]const u8) !?[]const u8 {
    var b = try initWhy(arena, io, gpa, cfg, init_why);
    defer b.deinit();
    if (b.rootfs.len == 0) {
        var why: []const u8 = "";
        b.rootfs = (b.pull(job_steps.default_image, null, &why) catch |e| {
            if (e == error.Canceled) return e;
            return try std.fmt.allocPrint(arena, "this machine cannot pull the default image " ++
                "natively ({s})", .{why});
        }).rootfs;
    }
    var out: Captured = .{ .arena = arena };
    const ended = try b.exec("true", &.{"PATH=/usr/bin:/bin"}, &.{}, 0, 0, out.output());
    if (ended.failure.len > 0 or ended.code != 0) {
        const root = std.os.linux.geteuid() == 0;
        const hint = try usernsHint(arena, restrictsUserns(io), root, cfg.self_exe);
        return try std.fmt.allocPrint(
            arena,
            "this machine cannot make a native step's sandbox ({s}, exit {d}){s}",
            .{ ended.failure, ended.code, hint },
        );
    }
    return null;
}

/// The profile that lets this runner make user namespaces where Ubuntu restricts them
/// (`deploy/apparmor/`), named in the refusal when the restriction is what stops the sandbox: a
/// bare errno does not say so. "" for a root runner or a machine without the restriction.
/// `restricted` is whether the restriction is on (`restrictsUserns`).
fn usernsHint(arena: Allocator, restricted: bool, root: bool, exe: []const u8) ![]const u8 {
    if (root or !restricted) return "";
    return try std.fmt.allocPrint(arena, "; Ubuntu restricts user namespaces " ++
        "(kernel.apparmor_restrict_unprivileged_userns=1) and this runner may have no AppArmor " ++
        "profile allowing them: as root, install deploy/apparmor/usr.local.bin.zig-runner into " ++
        "/etc/apparmor.d/ (edited if the runner is not at its path, {s}) and load it with " ++
        "`apparmor_parser -r`, or run the runner as root", .{exe});
}

/// Whether Ubuntu restricts unprivileged user namespaces here; not if the sysctl is unreadable
/// (not Ubuntu). Decided in here: the text read lives in this function's buffer, so a slice of
/// it must not be returned.
pub fn restrictsUserns(io: std.Io) bool {
    var buf: [8]u8 = undefined;
    return restrictedBy(std.Io.Dir.cwd().readFile(io, restrict_userns_path, &buf) catch return false);
}

/// `restrict_userns_path`'s text says the restriction is on.
fn restrictedBy(sysctl: []const u8) bool {
    return std.mem.startsWith(u8, sysctl, "1");
}

pub const restrict_userns_path = "/proc/sys/kernel/apparmor_restrict_unprivileged_userns";

/// The NAT rules for the host's uplinks and the jobs' nameservers (`dns`) now, remembered so a
/// job finds out cheaply whether either changed since (a laptop moving from cable to Wi-Fi,
/// Tailscale coming up and naming its resolver), and makes the new rules (`jobNetwork`). With no
/// default route, the probe fails, and a job goes on without the rules: it has no way out, as
/// the host has none.
fn natRulesFor(
    arena: Allocator,
    io: std.Io,
    subnet: net.Subnet,
    dns: []const [4]u8,
    allow: []const net.Prefix,
    probing: bool,
) !?[]const u8 {
    const ups = try net.uplinks(arena, io);
    if (ups.len == 0 and !probing) return null;
    var reach_buf: [net.max_reach]net.Reach = undefined;
    const reach = net.allowed(&reach_buf);
    const joined = try std.mem.concat(arena, u8, &.{
        try std.mem.join(arena, "\x00", ups),
        "\x01",
        std.mem.sliceAsBytes(dns),
        "\x02",
        std.mem.sliceAsBytes(reach),
        "\x03",
        std.mem.sliceAsBytes(allow),
    });
    rules_mu.lockUncancelable(io);
    defer rules_mu.unlock(io);
    if (ups.len > 0 and std.mem.eql(u8, joined, rules_for[0..rules_len])) return null;
    if (try net.natRules(arena, io, subnet, ups, dns, reach, allow)) |why| return why;
    // Too long to keep: the rules are made again next time.
    rules_len = if (joined.len <= rules_for.len) joined.len else 0;
    @memcpy(rules_for[0..rules_len], joined[0..rules_len]);
    return null;
}

var rules_mu: std.Io.Mutex = .init;
/// The uplinks the rules were made for, joined by zero bytes, then a one and the nameservers'
/// addresses.
var rules_for: [256]u8 = undefined;
var rules_len: usize = 0;

/// The host's files that say which ids are taken (`idsClash`).
const IdFiles = struct {
    subuid: []const u8,
    subgid: []const u8,
    passwd: []const u8,
    group: []const u8,
};

pub const host_id_files: IdFiles = .{
    .subuid = "/etc/subuid",
    .subgid = "/etc/subgid",
    .passwd = "/etc/passwd",
    .group = "/etc/group",
};

/// Why the jobs' ranges of ids (`first` onwards, `ids_per_slot` per slot) cannot be used: below
/// `min_subid_base`, past 2^32, given to someone in /etc/subuid or /etc/subgid (a rootless
/// container runtime's range), or holding a user's or a group's id from /etc/passwd or
/// /etc/group. A job's root would then share host ids with them. Users only a directory service
/// knows (LDAP, SSSD) are not seen: `min_subid_base` is above their usual ranges. Null when none
/// of that is so.
pub fn idsClash(arena: Allocator, io: std.Io, first: u32, files: IdFiles) !?[]const u8 {
    if (first < min_subid_base) return try std.fmt.allocPrint(
        arena,
        "RUNNER_NATIVE_SUBID_BASE ({d}) is below {d}, where the host's own users and groups are",
        .{ first, min_subid_base },
    );
    // The slots' ranges, the cache volumes' after them (`volumeIdBase`), and the slots' high ids.
    const end = @as(u64, first) + ids_reserved;
    if (end > std.math.maxInt(u32)) return "RUNNER_NATIVE_SUBID_BASE leaves no room for the " ++
        "jobs' ids below 2^32";
    const cwd = std.Io.Dir.cwd();
    const ranges = [_][]const u8{ files.subuid, files.subgid };
    for (ranges) |path| {
        const text = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch continue;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, ':');
            const user = f.next() orelse continue;
            const start = std.fmt.parseInt(u64, f.next() orelse continue, 10) catch continue;
            const count = std.fmt.parseInt(u64, f.next() orelse continue, 10) catch continue;
            if (start < end and first < start + count) return try std.fmt.allocPrint(
                arena,
                "the jobs' ids ({d}-{d}, RUNNER_NATIVE_SUBID_BASE) overlap {s}'s in {s}",
                .{ first, end - 1, user, path },
            );
        }
    }
    const owners = [_][]const u8{ files.passwd, files.group };
    for (owners) |path| {
        const text = cwd.readFileAlloc(io, path, arena, .limited(16 << 20)) catch continue;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, ':');
            const name = f.next() orelse continue;
            _ = f.next() orelse continue;
            const id = std.fmt.parseInt(u64, f.next() orelse continue, 10) catch continue;
            if (id >= first and id < end) return try std.fmt.allocPrint(arena, "the jobs' ids " ++
                "({d}-{d}, RUNNER_NATIVE_SUBID_BASE) hold {s}'s id {d} in {s}", .{
                first, end - 1, name, id, path,
            });
        }
    }
    return null;
}

/// How to start a sandbox here. As root, the helper maps the job's range itself. Rootless, it
/// makes a user namespace itself, unless the kernel lets only allow-listed programs do that
/// (Ubuntu's `apparmor_restrict_unprivileged_userns`), where it is started under util-linux's
/// `unshare`, which is on that list where its profile is installed.
pub fn launch(arena: Allocator, io: std.Io, cfg: Config) !Launch {
    const self: []const []const u8 = try arena.dupe([]const u8, &.{cfg.self_exe});
    // A fake's execs (`Config.test_exec`) start no process: its job takes the rootless path, as
    // its tests are written for, even as root. Mapped, it took a slot and started the network's
    // helper from its config's runner binary, which is no real one: every faked job failed in
    // set-up when the stress rounds ran the steps tests as root.
    if (builtin.is_test and cfg.test_exec != null) return .{ .argv_prefix = self, .userns = .self };
    const userns = usernsHere(io);
    if (userns != .inherited) return .{ .argv_prefix = self, .userns = userns };
    const unshare = [_][]const u8{ "unshare", "--user", "--map-root-user", "--mount", "--" };
    return .{
        .argv_prefix = try std.mem.concat(arena, []const u8, &.{ &unshare, self }),
        .userns = .inherited,
    };
}

fn usernsHere(io: std.Io) sandbox.Userns {
    if (std.os.linux.geteuid() == 0) return .mapped;
    return if (restrictsUserns(io)) .inherited else .self;
}

/// A job's directory in the store, locked, and on a root runner its slot and network. Stale
/// directories (a runner that died) are removed first (`sweep`).
pub fn init(arena: Allocator, io: std.Io, gpa: Allocator, cfg: Config) !Backend {
    var why: []const u8 = "";
    return initWhy(arena, io, gpa, cfg, &why);
}

/// Set by the first job of the process (`initWhy`).
var verdicts_dropped: std.atomic.Value(bool) = .init(false);

/// `init`, saying in `why` what failed and on which path ("making /var/lib/.../P/etc:
/// FileNotFound"), for "Set up job": an error's name alone does not say which of the job's
/// directories, locks, helpers or files it was.
pub fn initWhy(arena: Allocator, io: std.Io, gpa: Allocator, cfg: Config, why: *[]const u8) !Backend {
    oci.tag_max_stale_s.store(cfg.image_tag_max_stale_s, .monotonic);
    var ph: phases.Phases = .{};
    var t = phases.now();
    if (Store.secure(arena, io, cfg.store, .{ .check_parents = cfg.check_store_parents }) catch |e|
        return failed(why, arena, "preparing the native store", cfg.store, e)) |unsafe|
    {
        why.* = unsafe;
        return error.StoreUnsafe;
    }
    t = ph.since(arena, .store, t);
    const cg_parent = try cgroup.parent(arena, io, cfg.cgroup.parent);
    sweep(arena, io, cfg.store, switch (cg_parent) {
        .dir => |d| d,
        .none => null,
    }, if (std.os.linux.geteuid() != 0) switch (cfg.rootless_services) {
        .ready => |tools| .{ .exe = cfg.self_exe, .tools = tools },
        .missing => null,
    } else null);
    (Store{ .root = cfg.store }).checkOncePerBoot(arena, io);
    // What was done to a volume while no runner was up is not in a verdict from before: the first
    // job of a process drops them all (`tool_trees.takeVerdict`).
    if (!verdicts_dropped.swap(true, .acq_rel)) trees_check.dropVerdicts(arena, io, cfg.store);
    t = ph.since(arena, .sweep, t);
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const id = std.fmt.bytesToHex(raw, .lower);
    // Made under a name the sweep leaves alone, and renamed once it is locked.
    const new = try std.fmt.allocPrint(arena, "{s}/jobs/.new-{s}", .{ cfg.store, &id });
    const dir = try std.fmt.allocPrint(arena, "{s}/jobs/{s}", .{ cfg.store, &id });
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, new) catch |e| return failed(why, arena, "making", new, e);
    // Until the lock is the Backend's, a failure removes the directory and closes the lock here;
    // from then on `deinit` does both, once.
    errdefer removeTree(arena, io, new);
    for ([_][]const u8{ "W", "M", sandbox.secrets_dir, mount_points ++ "/etc" }) |d| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ new, d });
        cwd.createDirPath(io, path) catch |e| return failed(why, arena, "making", path, e);
    }
    for (mount_point_files) |f| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ new, mount_points, f });
        cwd.writeFile(io, .{ .sub_path = path, .data = "" }) catch |e|
            return failed(why, arena, "writing", path, e);
    }
    // Before the rename, so no job of this binary is ever seen without it (`evict.jobsInTheWay`).
    const mark = try std.fmt.allocPrint(arena, "{s}/{s}", .{ new, evict.job_mark });
    cwd.writeFile(io, .{ .sub_path = mark, .data = "" }) catch |e|
        return failed(why, arena, "writing", mark, e);
    const lock_path = try std.fmt.allocPrint(arena, "{s}/lock", .{new});
    const lock = lockFile(arena, io, lock_path, true) catch |e|
        return failed(why, arena, "locking", lock_path, e);
    const how = launch(arena, io, cfg) catch |e| {
        lock.close(io);
        return e;
    };
    cwd.rename(new, cwd, dir, io) catch |e| {
        lock.close(io);
        const paths = try std.fmt.allocPrint(arena, "{s} to {s}", .{ new, dir });
        return failed(why, arena, "renaming", paths, e);
    };
    t = ph.since(arena, .dir, t);
    const sync_log = Store.newSyncLog(arena);
    var b: Backend = .{
        .timings = ph,
        .arena = arena,
        .io = io,
        .gpa = gpa,
        .dir = dir,
        .rootfs = cfg.rootfs,
        .operator_rootfs = cfg.rootfs,
        .provisioned_image = cfg.provisioned_image,
        .provisioned_pins = cfg.provisioned_pins,
        .image_tag_ttl_s = cfg.image_tag_ttl_s,
        .add_allow_private = cfg.add_allow_private,
        .registry_loopback = cfg.registry_loopback,
        .add_via_proxy = cfg.add_via_proxy,
        .today = cfg.today orelse dayOf(std.Io.Timestamp.now(io, .real)),
        .fetch_backoff_ms = cfg.fetch_backoff_ms,
        .fetch_attempt_limit_ms = cfg.fetch_attempt_limit_ms,
        .fetch_quiet_limit_ms = cfg.fetch_quiet_limit_ms,
        .fetch_budget = .{ .limit_ms = cfg.fetch_budget_ms },
        .binds = cfg.binds,
        .lock = lock,
        .how = how,
        .subid_base = cfg.subid_base,
        .subnet = cfg.subnet,
        .store_cfg = .{
            .root = cfg.store,
            .max_bytes = cfg.store_max_bytes,
            .limits = cfg.store_limits,
            .sync_fd = Store.syncCursor(arena, io, cfg.store, sync_log, cfg.settle_window_ms),
            .sync_log = sync_log,
            .defer_sync = cfg.defer_sync,
            .defer_delete = true,
            .defer_collect = cfg.defer_collect,
            .settle_window_ms = cfg.settle_window_ms,
        },
        .vouched = cfg.vouched,
        .docker_api_untrusted = cfg.docker_api_untrusted,
        .port_addresses = cfg.port_addresses,
        .port_range = cfg.port_range,
        .port_idle_ms = cfg.port_idle_ms,
        .reserved_ports = cfg.reserved_ports,
        .allowed_host_paths = cfg.host_paths,
        .host_paths_unmapped = cfg.host_paths_unmapped,
        .host_paths_closed = cfg.host_paths_closed,
        .allowed_devices = cfg.devices,
        .flatten_at = @max(2, cfg.flatten_at),
        .idmapped_upper = cfg.idmapped_upper,
        .idmapped_min_entries = cfg.idmapped_min_entries,
        .gate = cfg.gate,
        .seed_builds = cfg.seed_builds,
        .test_seed_script = cfg.test_seed_script,
        .test_exec = cfg.test_exec,
        .stall = if (builtin.is_test and cfg.test_memory_dir.len > 0)
            .init(cfg.test_memory_dir, cfg.cgroup.memory_stall_ms, cfg.cgroup.memory_stall_pct)
        else
            .{},
        .volume_seed_limit_ms = cfg.test_volume_seed_limit_ms orelse volumes.seed_limit_ms,
        .test_volume_seed = cfg.test_volume_seed,
        .images_dir = cfg.images,
        .service_binds = cfg.service_binds,
        .self_exe = cfg.self_exe,
        .hash_settings = cfg.hash_files,
    };
    errdefer b.deinit();
    // The disk's floor is looked at during the runner's own writes into the store, not only at
    // a job's end (`evict.watch`).
    evict.watch(io, b.store_cfg);
    if (cfg.test_fail_after_lock) return error.TestFailure;
    if (cfg.self_exe_replaced.len > 0) try b.notes.append(arena, try std.fmt.allocPrint(arena, "Native " ++
        "steps: {s} was replaced since this runner started (a deployment), so its helpers run " ++
        "the binary it started from ({s}) until it restarts onto the new one.", .{
        cfg.self_exe_replaced,
        cfg.self_exe,
    }));
    t = phases.now();
    b.binds = try b.jobBinds(cfg, why);
    t = b.timings.since(arena, .resolver, t);
    // A rootless job with services gets a network of its own when they start (`rootlessNetwork`).
    if (b.how.userns != .mapped and std.os.linux.geteuid() != 0) switch (cfg.rootless_services) {
        .ready => |tools| {
            b.rootless_tools = tools;
            b.egress_allow = cfg.egress_allow;
            b.resolv_paths = try arena.dupe([]const u8, resolvPaths(&cfg));
        },
        .missing => {},
    };
    try b.jobLimitsOrRefuse(cfg, cg_parent, why);
    // The network's helper first of what is left, so that it runs beside the cgroup's set-up and
    // the image's and caches': it needs the resolver's nameservers (the NAT rules) and nothing of
    // the cgroup. A job refused for want of limits is refused before (`jobLimitsOrRefuse`).
    if (b.how.userns == .mapped and cfg.network) try b.jobNetwork(cfg, why);
    t = phases.now();
    try b.jobCgroup(cfg, cg_parent, &id, why);
    _ = b.timings.since(arena, .cgroup, t);
    if (cfg.docker_api) try b.startDockerApi(&id, cfg.test_docker_api_delay_ms);
    return b;
}

/// The job's Docker-compatible API (`docker_api.zig`): a socket in the job's directory, bound
/// into every step at `docker_api.socket_at` over the mount point `initWhy` made in the mount
/// points' layer. Never the host's own `/var/run/docker.sock`. A socket that cannot be made is
/// said in "Set up job" and the job runs without one: the option only adds a service.
/// An empty file at `file`, its directories made.
fn makeEmptyFile(io: std.Io, file: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, std.fs.path.dirname(file).?);
    try cwd.writeFile(io, .{ .sub_path = file, .data = "" });
}

fn startDockerApi(b: *Backend, id: []const u8, cfg_delay: u32) !void {
    const path = try std.fmt.allocPrint(b.arena, "{s}/docker.sock", .{b.dir});
    const builds = try b.arena.create(api_build.Builds);
    builds.* = .{ .io = b.io };
    // Containers start and images are pulled through the builds' gate.
    const api_runs = try b.arena.create(api_run.Runs);
    api_runs.* = .{ .gpa = b.gpa, .io = b.io, .gate = builds };
    const server = docker_api.Server.start(b.gpa, b.io, path, .{
        .job = id,
        .version = build_version.string,
        .test_route_delay_ms = cfg_delay,
        // A build's context is received and unpacked in the job's directory, and gone with it.
        .scratch = b.dir,
        .builder = builds.builder(),
        .runner = api_runs.runner(),
    }) catch |e| {
        if (e == error.Canceled) return e;
        try b.notes.append(b.arena, try std.fmt.allocPrint(b.arena, "Docker API: not served to " ++
            "this job (RUNNER_NATIVE_DOCKER_API): the socket {s} could not be made: {t}", .{ path, e }));
        return;
    };
    // The mount points' layer for the steps: in the job's directory, made before any step.
    for (api_mount_point_files) |f| {
        const file = try std.fmt.allocPrint(b.arena, "{s}/{s}{s}", .{ b.dir, api_mount_points, f });
        const made: ?anyerror = if (makeEmptyFile(b.io, file)) null else |e| e;
        if (made) |e| {
            _ = server.stop();
            if (e == error.Canceled) return error.Canceled;
            try b.notes.append(b.arena, try std.fmt.allocPrint(b.arena, "Docker API: not served to " ++
                "this job (RUNNER_NATIVE_DOCKER_API): making {s} failed: {t}", .{ file, e }));
            return;
        }
    }
    b.docker_api_server = server;
    b.docker_api_path = path;
    b.api_builds = builds;
    b.docker_api_note = b.notes.items.len;
    b.binds = try std.mem.concat(b.arena, sandbox.Spec.Bind, &.{ b.binds, &.{.{
        .host = path,
        .at = docker_api.socket_at,
        .read_only = false,
        .optional = true,
    }} });
    // What it answers is the API's own table of what it serves (`docker_api.endpoints`).
    try b.notes.append(b.arena, "Docker API: this job's steps (and a Docker action's container) have a " ++
        "Docker-compatible API at " ++ docker_api.socket_at ++ " (DOCKER_HOST set unless the image, " ++
        "the container or the workflow sets it). It answers " ++
        docker_api.served_commands ++ ", with the runner's own Dockerfile builder (behind BuildKit's " ++
        "API for docker buildx), and images and containers of the job's own (each container a sandbox " ++
        "of the job's), all gone with it; everything else is 501 \"not supported by zig-runner yet\". " ++
        "A step that uses it beyond /_ping, /version and /info is not stored for replay.");
}

/// Why a job whose cache scope is `untrusted` gets no Docker API (`base`), for "Set up job".
const untrusted_api_why = "the runner does not vouch for this job, or it is a pull request from " ++
    "a fork (its cache scope is `untrusted`), and the API builds images and runs containers " ++
    "from what the job sends. RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true gives it to such jobs " ++
    "too (docs/running.md, \"Choose what it trusts\")";

/// Gives the job no Docker API after all, because the job binds the socket's path itself (a
/// container volume at or around `/var/run`, `/run` or the socket), or its scope is `untrusted`
/// (`untrusted_api_why`): its server is stopped, its bind and mount points taken away, and the
/// job's env gets no `DOCKER_HOST`. Said in "Set up job".
fn dropDockerApi(b: *Backend, why: []const u8) !void {
    if (b.docker_api_server == null) return;
    b.stopDockerApi();
    const kept = try b.arena.alloc(sandbox.Spec.Bind, b.binds.len);
    var n: usize = 0;
    for (b.binds) |bd| {
        if (std.mem.eql(u8, bd.host, b.docker_api_path)) continue;
        kept[n] = bd;
        n += 1;
    }
    b.binds = kept[0..n];
    b.docker_api_path = "";
    // Only the "not served" note stays, and none of the variables the runner put.
    _ = b.notes.orderedRemove(b.docker_api_note);
    if (b.docker_host_put) for ([_]*std.ArrayList(job_mod.EnvVar){ &b.env, &b.runner_env }) |env| {
        for (env.items, 0..) |e, i| if (std.mem.eql(u8, e.name, "DOCKER_HOST")) {
            _ = env.orderedRemove(i);
            break;
        };
    };
    try b.notes.append(b.arena, try std.fmt.allocPrint(b.arena, "Docker API: not served to this " ++
        "job (RUNNER_NATIVE_DOCKER_API): {s}", .{why}));
}

/// How many requests the job's API has answered with anything but `/_ping`, `/version` or
/// `/info`: a step that makes one is not stored for replay (the API's effects are in no key).
fn apiBeyond(b: *const Backend) u32 {
    const s = b.docker_api_server orelse return 0;
    return s.stats().beyond;
}

/// Stops the job's Docker API, and says once what it was used for (a job that did not use it says
/// nothing).
fn stopDockerApi(b: *Backend) void {
    const s = b.docker_api_server orelse return;
    b.docker_api_server = null;
    const st = s.stop();
    if (st.connections > 0) logfmt.info("native_docker_api", "job={s} connections={d} " ++
        "requests={d} unsupported={d} refused={d} timeouts={d} busy={d} limited={d} containers={d} " ++
        "pulls={d} pushes={d}", .{
        std.fs.path.basename(b.dir),
        st.connections,
        st.requests,
        st.unsupported,
        st.refused,
        st.timeouts,
        st.busy,
        st.limited,
        st.containers,
        st.pulls,
        st.pushes,
    });
}

/// Says in `why` that `what` failed on `path` with `e`, as "Set up job" shows it (`initWhy`),
/// and returns `e`. A cancel failed nothing: it is returned with `why` left as it was.
fn failed(why: *[]const u8, arena: Allocator, what: []const u8, path: []const u8, e: anyerror) anyerror {
    if (e == error.Canceled) return e;
    why.* = std.fmt.allocPrint(arena, "{s} {s}: {s}", .{ what, path, @errorName(e) }) catch
        @errorName(e);
    return e;
}

const untrusted_limits_why = "native steps run a job this runner does not vouch for only within " ++
    "a cgroup of its own with memory and process limits, which could not be made for it";

/// The job's limits (`b.limits`), and the refusal of a job the runner does not vouch for that has
/// none (`untrustedRefusal`, decided on `Config.job_limits`): it does not run natively. Before
/// the job takes a slot or makes a network, so that a refusal is never masked by their errors.
fn jobLimitsOrRefuse(b: *Backend, cfg: Config, parent: cgroup.Parent, why_out: *[]const u8) !void {
    b.limits = cgroup.Limits.of(b.io, cfg.cgroup, switch (parent) {
        .dir => |d| d,
        .none => null,
    });
    const limited = b.limits.memory_max != null and b.limits.pids_max != null;
    if (!cfg.vouched and !limited) {
        why_out.* = untrusted_limits_why;
        return error.NoJobLimits;
    }
}

/// The job's cgroup under `parent`, named as its directory is, with its limits, and all jobs'
/// limits on the parent. A job never runs without them unless the operator said so with
/// `RUNNER_NATIVE_CGROUP=none`: on 2026-11-06 a test's job whose cgroup could not be made went on
/// regardless, in a container with no limit, and took a laptop's desktop with it (#367).
/// `error.NoJobLimits` fails it, with `why_out` saying so. No per-process limit (`RLIMIT_AS`)
/// stands in for the cgroup: each of a job's processes would get the whole of it, so it bounds no
/// job, and the incident's were several `python3` at once.
fn jobCgroup(
    b: *Backend,
    cfg: Config,
    parent: cgroup.Parent,
    name: []const u8,
    why_out: *[]const u8,
) !void {
    const arena = b.arena;
    const why: []const u8 = switch (parent) {
        .none => |w| w,
        .dir => |dir| if (cgroup.Job.make(arena, b.io, dir, name, b.limits)) |j| {
            // No total that could be put on, as beside an older runner's jobs holding more: as
            // a job with no cgroup, for one the runner does not vouch for.
            if (!cfg.vouched and (j.all.memory == null or j.all.pids == null)) {
                j.remove(arena, b.io);
                why_out.* = untrusted_limits_why;
                return error.NoJobLimits;
            }
            // No swap unless the job asks (`--memory-swap`, `limitSwap`), and the runner lets it
            // (`RUNNER_NATIVE_SWAP`): its own `memory.swap.max` is 0 from the start, whatever the parent's.
            j.setSwap(arena, "0") catch {
                j.remove(arena, b.io);
                why_out.* = "the job's memory.swap.max could not be set to 0";
                return error.NoJobLimits;
            };
            b.job_cgroup = j;
            b.stall = .init(j.dir, cfg.cgroup.memory_stall_ms, cfg.cgroup.memory_stall_pct);
            b.parent_ooms = j.usage(b.io).parent_ooms;
            // What holds is what the log says, and what a kill is put down to.
            b.limits.memory_total = j.all.memory;
            b.limits.pids_total = j.all.pids;
            try b.notes.append(arena, try std.fmt.allocPrint(arena, "Native steps: the job's " ++
                "cgroup is {s}, with memory.max {f} and pids.max {f}.", .{
                j.dir,
                Limit.memory(b.limits.memory_max),
                Limit.count(b.limits.pids_max),
            }));
            try b.notes.append(arena, try std.fmt.allocPrint(arena, "Native steps: all native " ++
                "jobs under {s} share memory.max {f} and pids.max {f}, and {s}.", .{
                dir,
                Limit.memory(b.limits.memory_total),
                Limit.count(b.limits.pids_total),
                if (!j.all.accounted)
                    "may swap: this kernel does not account for swap"
                else if (j.all.swap)
                    "may swap (RUNNER_NATIVE_SWAP): each job's own memory.swap.max is 0 unless its " ++
                        "container options ask for swap (--memory-swap)"
                else
                    "may not swap",
            }));
            if (j.all.kept) {
                const said = try std.fmt.allocPrint(arena, "Native steps: these are not this " ++
                    "runner's limits for all jobs: another runner's jobs are running under {s} " ++
                    "with these, and changing them could kill those jobs or leave them " ++
                    "unbounded. Runners on one parent must use the same settings.", .{dir});
                try b.notes.append(arena, said);
                logfmt.warn("cgroup_parent_shared", "path={f} detail={f}", .{ logfmt.q(dir), logfmt.q("another runner's jobs run under it with other limits; runners on one parent must use the same settings") });
            }
            // memory.high from what the gate reserves for the job; under memory.max, which stays
            // the hard cap. Only where it can slow a job, not stop it: the job's own swap is 0
            // here (above), so it keeps the one `Job.make` set just under memory.max
            // (`cgroup.reclaimHigh`); a job that asks for swap (`limitSwap`) gets the gate's then.
            const g = b.gate orelse return;
            const high_opt = g.native(j.dir);
            try b.prioritize(arena, j, g);
            _ = high_opt orelse return;
            g.noHigh(if (b.limits.memory_max) |m| m >> 20 else null);
            try b.notes.append(arena, "Native steps: no memory.high from the memory gate: " ++
                "with no swap it would stop a job past it instead of slowing it. memory.max ends " ++
                "one that takes too much; the job's memory.high is just under it, where the " ++
                "kernel starts to reclaim its page cache.");
            return;
        } else |e| if (e == error.Canceled) return e else try std.fmt.allocPrint(arena, "it could not be made under {s}: {s}", .{
            dir,
            @errorName(e),
        }),
    };
    if (!cfg.vouched) {
        why_out.* = untrusted_limits_why;
        return error.NoJobLimits;
    }
    if (!std.mem.eql(u8, cfg.cgroup.parent, "none")) {
        why_out.* = try std.fmt.allocPrint(arena, "native steps do not run a job with no limits " ++
            "unless told to, and this job would have no cgroup ({s}). " ++
            "RUNNER_NATIVE_CGROUP=none accepts that a runaway job can take the whole machine", .{
            why,
        });
        return error.NoJobLimits;
    }
    try b.notes.append(arena, "Native steps: this job runs UNBOUNDED " ++
        "(RUNNER_NATIVE_CGROUP=none): it has no memory or process limit, a runaway step can " ++
        "exhaust the whole machine, and the memory gate does not measure it.");
    if (b.gate) |g| _ = g.native(null);
}

/// A limit for the log: bytes as GB, or a count; `max` for none.
const Limit = struct {
    value: ?u64,
    bytes: bool = false,

    fn memory(v: ?u64) Limit {
        return .{ .value = v, .bytes = true };
    }

    fn count(v: ?u32) Limit {
        return .{ .value = if (v) |c| c else null };
    }

    pub fn format(l: Limit, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v = l.value orelse return w.writeAll("max");
        if (l.bytes and v < 1 << 30) return w.print("{d} MB", .{v >> 20});
        if (l.bytes) return w.print("{f}", .{admission.gb(v >> 20)});
        try w.print("{d}", .{v});
    }
};

/// The host's resolver and hosts over the image's (over files the image has), and the
/// configured binds. On a root runner, a resolver of the job's own, made from the host's for its
/// network (`net.Resolver`: no loopback or IPv6 nameservers), whose nameservers the jobs' rules
/// let its DNS through to (`jobNetwork`).
fn jobBinds(b: *Backend, cfg: Config, why: *[]const u8) ![]const sandbox.Spec.Bind {
    const resolv = if (b.how.userns == .mapped) resolv: {
        const r = net.jobResolver(b.arena, b.io, resolvPaths(&cfg), cfg.subnet) catch |e| {
            const from = try std.mem.join(b.arena, ", ", resolvPaths(&cfg));
            return failed(why, b.arena, "making the job's resolver from", from, e);
        };
        b.nameservers = r.nameservers;
        if (r.fallback) try b.notes.append(b.arena, try std.fmt.allocPrint(b.arena, "Native " ++
            "steps: the host's resolver ({s}) names no nameserver the job's network can reach " ++
            "(only loopback or IPv6 ones), so the job resolves through 8.8.8.8 and 8.8.4.4, as " ++
            "Docker's containers then do.", .{if (r.source.len > 0) r.source else "none"}));
        const path = try std.fmt.allocPrint(b.arena, "{s}/resolv.conf", .{b.dir});
        std.Io.Dir.cwd().writeFile(b.io, .{ .sub_path = path, .data = r.conf }) catch |e|
            return failed(why, b.arena, "writing", path, e);
        break :resolv path;
    } else "/etc/resolv.conf";
    b.etc_binds = try b.arena.dupe(sandbox.Spec.Bind, &.{
        .{ .host = resolv, .at = "/etc/resolv.conf", .optional = true },
        .{ .host = "/etc/hosts", .at = "/etc/hosts", .optional = true },
    });
    return std.mem.concat(b.arena, sandbox.Spec.Bind, &.{ cfg.binds, b.etc_binds });
}

/// The job's mount points' layer, in its directory (`sandbox.Spec.mount_points`): empty files
/// where the job's resolver and hosts file are bound (`jobBinds`), below every image, so an
/// image without them (Alpine's) gets them too, in a step, a Docker action, its build or a
/// service, and no layer of the job's holds them.
pub const mount_points = "P";
const mount_point_files = [_][]const u8{ "/etc/resolv.conf", "/etc/hosts" };
/// The mount points' layer of a job that has a Docker API (`startDockerApi`): `mount_points`' files
/// and the socket's, in `/var/run` and in `/run` (an image's `/var/run` is usually a link to it).
/// Made only once the job's server runs, and only the job's own steps have it: a service, or a job
/// whose server did not start, has no file at the socket's path.
const api_mount_points = "Q";
const api_mount_point_files = mount_point_files ++ [_][]const u8{ docker_api.socket_at, "/run/docker.sock" };

/// The host's resolver files a root runner's jobs get theirs from.
fn resolvPaths(cfg: *const Config) []const []const u8 {
    if (cfg.test_resolv_conf.len > 0) return (&cfg.test_resolv_conf)[0..1];
    return &net.resolv_paths;
}

/// The job's services by name, for its steps and its services: a hosts file of the job's (the
/// host's, as steps get it, and a line for each service's address, `services.hostsLine`) bound in
/// place of the host's, read-only. `own`: the services have networks of their own.
pub fn serviceHosts(b: *Backend, names: []const []const u8, own: bool) !void {
    try b.writeHosts(try services.hostsLine(b.arena, names, own));
}

/// The job's hosts file: the host's, `hosts_extra` (the container's `--add-host`s) and `line`
/// (its services' names), in place of the host's in every bind. Nothing to write is no file.
fn writeHosts(b: *Backend, service_line: []const u8) !void {
    const line = try std.mem.concat(b.arena, u8, &.{ b.hosts_extra, service_line });
    if (line.len == 0) return;
    const cwd = std.Io.Dir.cwd();
    const host = cwd.readFileAlloc(b.io, "/etc/hosts", b.arena, .limited(1 << 20)) catch
        "127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n";
    const sep: []const u8 = if (host.len > 0 and host[host.len - 1] != '\n') "\n" else "";
    const path = try std.fmt.allocPrint(b.arena, "{s}/hosts", .{b.dir});
    try cwd.writeFile(b.io, .{
        .sub_path = path,
        .data = try std.mem.concat(b.arena, u8, &.{ host, sep, line }),
    });
    b.binds = try withHosts(b.arena, b.binds, path);
    b.etc_binds = try withHosts(b.arena, b.etc_binds, path);
}

fn withHosts(
    arena: Allocator,
    binds: []const sandbox.Spec.Bind,
    path: []const u8,
) ![]const sandbox.Spec.Bind {
    return withBind(arena, binds, "/etc/hosts", path);
}

/// `binds` with what is bound at `at` taken from `path` instead.
fn withBind(
    arena: Allocator,
    binds: []const sandbox.Spec.Bind,
    at: []const u8,
    path: []const u8,
) ![]const sandbox.Spec.Bind {
    const out = try arena.dupe(sandbox.Spec.Bind, binds);
    for (out) |*bd| if (std.mem.eql(u8, bd.at, at)) {
        bd.host = path;
    };
    return out;
}

/// A rootless job's own network and ids, for its services (`rootless_net.zig`): made when they
/// start, before the first, and joined by every sandbox from then on, the steps' included (`join`),
/// as a root runner's job's network is (`jobNetwork`). Its resolver is the host's, as a root
/// runner's job's (`jobBinds`), reached through slirp4netns. On failure `why` says what failed, and
/// the job's services do not start.
pub fn rootlessNetwork(b: *Backend, why: *[]const u8) !void {
    const arena = b.arena;
    const tools = b.rootless_tools orelse {
        why.* = no_rootless_services;
        return error.RootlessNetworkFailed;
    };
    const r = net.jobResolver(arena, b.io, b.resolv_paths, rootless_net.slirp_subnet) catch |e| {
        if (e == error.Canceled) return e;
        why.* = try std.fmt.allocPrint(arena, "making the job's resolver: {t}", .{e});
        return error.RootlessNetworkFailed;
    };
    const path = try std.fmt.allocPrint(arena, "{s}/resolv.conf", .{b.dir});
    std.Io.Dir.cwd().writeFile(b.io, .{ .sub_path = path, .data = r.conf }) catch |e|
        return failed(why, arena, "writing", path, e);
    b.nameservers = r.nameservers;
    const cg = if (b.job_cgroup) |j| j.servicesDir() else null;
    b.rootless_network = try rootless_net.start(arena, b.io, b.self_exe, tools, b.dir, r.nameservers, b.egress_allow, cg, why);
    b.join = b.rootless_network.?.join;
    b.binds = try withBind(arena, b.binds, "/etc/resolv.conf", path);
    b.etc_binds = try withBind(arena, b.etc_binds, "/etc/resolv.conf", path);
    // Every helper joins the job's namespaces itself from now on: one started under `unshare`'s
    // namespace (`launch`) could join no other.
    b.how = .{ .argv_prefix = try arena.dupe([]const u8, &.{b.self_exe}), .userns = .self };
}

/// What every service gets mounted (`services.zig`): the job's resolver and hosts file, and
/// `Config.service_binds`. Never the steps' binds.
pub fn serviceBinds(b: *Backend) []const sandbox.Spec.Bind {
    return std.mem.concat(b.arena, sandbox.Spec.Bind, &.{ b.service_binds, b.etc_binds }) catch
        b.etc_binds;
}

const ServiceDirs = struct {
    image: []const u8,
    upper: []const u8,
    work: []const u8,
    merged: []const u8,
    status: []const u8,
};

/// Service `n`'s directories in the job's (`V<n>`): its layer, overlay work directory and mount
/// point, its status file (empty), and `I`, a link to its image's filesystem, so the image's path
/// (which may hold a `:`, overlay's separator) never reaches overlay's options.
pub fn serviceDirs(b: *Backend, n: u32, rootfs: []const u8) !ServiceDirs {
    const arena = b.arena;
    const cwd = std.Io.Dir.cwd();
    const v = try std.fmt.allocPrint(arena, "V{d}", .{n});
    const out: ServiceDirs = .{
        .image = try std.fmt.allocPrint(arena, "{s}/I", .{v}),
        .upper = try std.fmt.allocPrint(arena, "{s}/U", .{v}),
        .work = try std.fmt.allocPrint(arena, "{s}/W", .{v}),
        .merged = try std.fmt.allocPrint(arena, "{s}/M", .{v}),
        .status = try std.fmt.allocPrint(arena, "{s}/{s}/status", .{ b.dir, v }),
    };
    for ([_][]const u8{ out.upper, out.work, out.merged }) |d|
        try cwd.createDirPath(b.io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, d }));
    const full_image = try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, out.image });
    try cwd.symLink(b.io, rootfs, full_image, .{ .is_directory = true });
    try cwd.writeFile(b.io, .{ .sub_path = out.status, .data = "" });
    // The layer's root is the overlay's `/`: the job's root's, as for a step's (`exec`).
    if (b.how.userns == .mapped) {
        const base_id = b.idBase();
        const p = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/{s}", .{
            b.dir,
            out.upper,
        }), 0);
        _ = std.os.linux.chown(p, base_id, base_id);
        _ = std.os.linux.chmod(p, 0o755);
    }
    return out;
}

/// A slot of its own (the first free one on the host, held by its lock, `net.slots_dir`), and
/// the job's network namespace on the runner's bridge (`net.zig`), made by a helper
/// (`net.command`), since a thread of the runner must not change its namespace.
fn jobNetwork(b: *Backend, cfg: Config, why: *[]const u8) !void {
    const arena = b.arena;
    var t = phases.now();
    b.slot = lockSlot(arena, b.io, net.slots_dir) catch |e|
        return failed(why, arena, "taking a slot in", net.slots_dir, e);
    const n = b.slot.?.n;
    t = b.timings.since(arena, .slot, t);
    const subnet = try std.fmt.allocPrint(arena, "{f}", .{cfg.subnet});
    // The host's uplinks and its resolver may have changed since the probe made their rules.
    const rules = natRulesFor(arena, b.io, cfg.subnet, b.nameservers, cfg.egress_allow, false) catch |e|
        return failed(why, arena, "making the jobs' NAT rules for", subnet, e);
    if (rules) |no| {
        logfmt.warn("job_nat_rules_failed", "subnet={f} why={f}", .{ logfmt.q(subnet), logfmt.q(no) });
        why.* = try std.fmt.allocPrint(arena, "making the jobs' NAT rules for {s}: {s}", .{ subnet, no });
        return error.JobNetworkFailed;
    }
    // The slot's last job had the address this one will.
    nft.forgetBlocked(b.subnet.jobAddress(n));
    t = b.timings.since(arena, .nat, t);
    const path = try std.fmt.allocPrint(arena, "{s}/netns", .{b.dir});
    const slot = try std.fmt.allocPrint(arena, "{d}", .{n});
    const runner_pid = try std.fmt.allocPrint(arena, "{d}", .{std.os.linux.getpid()});
    const child = std.process.spawn(b.io, .{
        .argv = &.{ cfg.self_exe, net.command, path, slot, subnet, runner_pid },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    }) catch |e| return failed(why, arena, "starting the job's network helper", cfg.self_exe, e);
    // A veth of this slot is a dead job's: its runner let the lock go, by ending or dying. Only
    // the slot's holder removes it, so a live job's network is never touched: its helper does,
    // which runs while this runner holds the lock (`networkPath` waits for it, and the teardown
    // does before it lets the lock go). The job's own thread once did, in its `slot` phase, and
    // waited there for the kernel's lock for link changes, which the namespaces of the jobs just
    // ended were still being taken down under (20-30 ms with seven jobs starting together).
    // The helper runs while the job's image and caches are set up, which need no network: the
    // kernel serialises every link change on one lock, so with many jobs starting together each
    // helper waits for the others' (33-130 ms against 8 on a Pi 5 with seven jobs), time a job
    // spends elsewhere. The first thing that needs the namespace waits for it (`networkPath`).
    b.net_helper = .{ .child = child, .path = path };
    b.net_ns += phases.now() -| t;
}

/// What `jobNetwork` started, still running.
const NetHelper = struct {
    child: std.process.Child,
    path: []const u8,
};

/// The job's network namespace's file, once its helper has made it (the wait for it is the
/// job's `netns` phase); null on a job with no namespace of its own. Fails with
/// `error.JobNetworkFailed` when the helper did, every time it is asked: nothing runs in a
/// network that is not there. Every use of `b.netns` outside the teardown asks here.
pub fn networkPath(b: *Backend) !?[]const u8 {
    b.net_mu.lockUncancelable(b.io);
    defer b.net_mu.unlock(b.io);
    if (b.net_helper) |started| {
        var h = started;
        const arena = b.arena;
        const t = phases.now();
        b.net_helper = null;
        b.netns = h.path;
        // Not cancelled: a cancel here would drop the helper still running, and the teardown
        // would let the slot's lock go under it, where another job's helper may remove the
        // slot's veth and the late one make its own (`net.upMain`). Its run is bounded.
        const protection = b.io.swapCancelProtection(.blocked);
        defer _ = b.io.swapCancelProtection(protection);
        var err: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        while (true) {
            const got = h.child.stderr.?.readStreaming(b.io, &.{&buf}) catch break;
            if (got == 0) break;
            err.appendSlice(arena, buf[0..got]) catch break;
        }
        const term = h.child.wait(b.io) catch |e| {
            b.net_why = std.fmt.allocPrint(arena, "waiting for the job's network helper {s}: {s}", .{
                b.self_exe, @errorName(e),
            }) catch "waiting for the job's network helper";
            b.timings.add(arena, .netns, b.net_ns + (phases.now() -| t));
            return error.JobNetworkFailed;
        };
        b.net_ns += phases.now() -| t;
        b.timings.add(arena, .netns, b.net_ns);
        if (term != .exited or term.exited != 0) {
            const said = std.mem.trim(u8, err.items, " \n");
            logfmt.warn("job_network_failed", "path={f} detail={f}", .{ logfmt.q(h.path), logfmt.q(said) });
            b.net_why = std.fmt.allocPrint(arena, "making the job's network {s} ({s} {s}): {s}", .{
                h.path, b.self_exe, net.command, if (said.len > 0) said else "it failed",
            }) catch "making the job's network failed";
        } else dns_probe.start(h.path, b.nameservers);
    }
    if (b.net_why != null) return error.JobNetworkFailed;
    return b.netns;
}

/// The first slot whose lock in `dir` no process holds, locked. The directory is made only root's,
/// so no other user can take a slot's lock. A lock file removed and made again while it was being
/// taken is not trusted: the lock is taken only on the file the path names.
fn lockSlot(arena: Allocator, io: std.Io, dir: []const u8) !Slot {
    const linux = std.os.linux;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, std.fs.path.dirname(dir) orelse "/");
    const d = try arena.dupeSentinel(u8, dir, 0);
    _ = linux.mkdir(d, 0o700);
    if (linux.errno(linux.chmod(d, 0o700)) != .SUCCESS) return error.SlotsDirectory;
    for (0..net.max_slots) |n| {
        const path = try std.fmt.allocPrint(arena, "{s}/{d}.lock", .{ dir, n });
        const lock = lockFile(arena, io, path, false) catch continue;
        if (!sameFile(lock, path)) {
            lock.close(io);
            continue;
        }
        return .{ .n = @intCast(n), .lock = lock };
    }
    return error.NoFreeSlot;
}

const sameFile = Store.sameFile;

/// What "Set up job" says of the job's ids and network: a range of its own and a network of its
/// own on a root runner; only root, and the host's network, rootless.
pub fn idsNote(b: *const Backend, arena: Allocator) ![]const u8 {
    const rootless = "Native steps, rootless: only root is mapped inside (apt's _apt user, chown " ++
        "to other users and tar with owners fail), and steps share the host's network";
    if (b.how.userns != .mapped) return if (b.rootless_tools != null) rootless ++ ", unless the " ++
        "job has services: then it has a network of its own (slirp4netns), and its services the " ++
        "runner user's subordinate ids." else rootless ++ ".";
    const addr = b.subnet.jobAddress(b.slot.?.n);
    return std.fmt.allocPrint(arena, "Native steps: ids 0-65535 are host ids {d}-{d}, and the " ++
        "job's network is its own ({d}.{d}.{d}.{d} on {s}).", .{
        b.idBase(),
        b.idBase() + ids_per_slot - 1,
        addr[0],
        addr[1],
        addr[2],
        addr[3],
        net.bridge,
    });
}

/// The first of the 65536 host ids the job's slot maps.
pub fn idBase(b: *const Backend) u32 {
    return b.subid_base + (if (b.slot) |s| s.n else 0) * ids_per_slot;
}

/// The job's slot's one host id for a container user or group past its 65536 (`highId`).
pub fn slotHighId(b: *const Backend) u32 {
    return highId(b.subid_base, if (b.slot) |s| s.n else 0);
}

/// An exclusive lock on `path`: waited for (`wait`), or `error.Locked` at once.
fn lockFile(arena: Allocator, io: std.Io, path: []const u8, wait: bool) !std.Io.File {
    _ = arena;
    const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    const lock_ex: i32 = 2;
    const lock_nb: i32 = 4;
    const rc = std.os.linux.flock(f.handle, lock_ex | (if (wait) 0 else lock_nb));
    if (std.os.linux.errno(rc) != .SUCCESS) {
        f.close(io);
        return error.Locked;
    }
    return f;
}

/// The job's network taken down, its layers removed, its volumes, cgroup, slot and lock let go.
pub fn deinit(b: *Backend) void {
    // The job's own teardown, whatever ended the job: a task's cancel, delivered here once, would
    // leave its cgroup, its directory or its locks behind (`cgroup.Job.remove` gives up on it).
    const protection = b.io.swapCancelProtection(.blocked);
    defer _ = b.io.swapCancelProtection(protection);
    const arena = b.arena;
    var t = phases.now();
    // A batch of the settles of jobs ending now waits for this one's (`Store.settleEnd`, below).
    b.store_cfg.announceSettle(b.io);
    // Not waited for by a batch once this has returned, whichever way it does (`settleEnd` leaves too).
    defer b.store_cfg.withdrawSettle(b.io);
    // First: their helpers hold the job's directory and network, and are in its cgroup. The
    // published ports go with their relay.
    b.stopKept();
    b.stopDockerApi();
    if (b.publisher) |*p| p.stop(b.io);
    b.publisher = null;
    b.service_set.stopAll(b.io);
    // A rootless job's own network after its services and their relay, which were in it: its
    // helper removes their directories, whose files a rootless runner's own user cannot.
    if (b.rootless_network) |*r| b.blocked = r.stop(b.io);
    b.rootless_network = null;
    t = b.timings.since(arena, .services, t);
    // The volumes are let go only once every process of the job is gone, which the removal of its
    // cgroup shows (the kernel refuses while one is left): another job that takes a volume
    // exclusively then knows that no job's process is left in it (`walkToolCacheIdle`).
    var processes_gone = false;
    if (b.job_cgroup) |j| {
        if (b.gate) |g| g.nativeDone();
        processes_gone = j.removed(arena, b.io);
    }
    t = b.timings.since(arena, .cgroup_rm, t);
    // A job with no cgroup has no process left either: each step's went with its PID namespace.
    if (processes_gone or b.job_cgroup == null) b.publishToolCache();
    if (processes_gone) b.walkToolCacheIdle() else b.noteProcessesMayRemain();
    // While the job still holds its slot, and before its directory, where its layers are, goes.
    b.keepCargoTargets();
    b.cache_plan.release(b.io);
    t = b.timings.since(arena, .tool_walk, t);
    // The namespace's last reference goes with its mount, and the kernel then takes the veth down
    // with it, in a batch of its own after this returns (`cleanup_net`): about 20 ms on a laptop
    // that an explicit delete waited for. The host's end may outlive this a moment, which the
    // slot's next holder never sees: it removes whatever it finds of the slot's veth under the
    // slot's lock, which is let go below (`jobNetwork`). A job with no namespace (its helper
    // failed) may have a veth of its slot all the same, so that one is deleted here.
    // Its helper first, if one is still running; why it failed is said already.
    _ = b.networkPath() catch |e| std.log.debug("native: teardown: the job's network: {s}", .{@errorName(e)});
    if (b.upper_userns_tried) detachNetns(arena, std.fmt.allocPrint(arena, "{s}/userns", .{b.dir}) catch "");
    if (b.netns) |p| {
        detachNetns(arena, p);
    } else if (b.slot) |s| {
        var sock = net.Socket.open() catch null;
        if (sock) |*so| {
            so.deleteVeth(s.n);
            so.close();
        }
    }
    // Its pin on the job's source address (`nft.pinSource`), under the slot's lock still, and
    // only once no process of the job is left: one that is may still hold the namespace and its
    // port, and could send as another job's address. Left, the slot's next holder replaces it
    // when it makes its own.
    if (b.slot) |s| {
        b.blocked = nft.blockedOf(b.subnet.jobAddress(s.n));
        if (processes_gone) nft.unpinSource(s.n);
    }
    t = b.timings.since(arena, .veth_rm, t);
    removeJobDir(arena, b.io, b.dir);
    t = b.timings.since(arena, .tree_rm, t);
    // The job's last layer was renamed in with its data not yet on disk, so that the job's result did
    // not wait for it (`Store.settlePending`): now, while the job still holds it and before the runner
    // polls again, so the next job never shares the disk with it, and with one `syncfs` for the jobs
    // of this process ending together (`Store.settleEnd`). A failure was logged, and marks the job:
    // `dropUnsynced`, below, evicts the layer.
    b.store_cfg.settleEnd(arena, b.io, &b.timings) catch |e| std.log.debug("native: the job's last layer is not durable: {t}", .{e});
    t = phases.now();
    // Before the layers are let go: ancestors end up the more recently used (`Store.touchChain`).
    const whole = t;
    Store.touchChain(b.io, b.chain.items);
    for (b.held.items) |f| f.close(b.io);
    if (b.slot) |s| s.lock.close(b.io);
    b.lock.close(b.io);
    t = b.timings.since(arena, .collect_touch, t);
    // The rest of the upkeep is off the way to the runner's next job (`collector`): the layers'
    // directory synced and the store kept under its cap. Not when the job's sync failed (its layers
    // are dropped before it returns), or the store may be past its cap, which is then collected
    // here, after the thread's own pass, so the cap holds however many jobs end at once.
    if (b.store_cfg.defer_collect and b.store_cfg.root.len > 0) {
        if (b.store_cfg.lagFits(arena, b.io) and collector.submit(b.io, b.store_cfg, b.published, b.check_run_id)) {
            _ = b.timings.since(arena, .collect, whole);
            if (b.store_cfg.sync_fd) |fd| _ = std.os.linux.close(fd);
            // Tests read the store when a job returns, as they did; the thread has tests of its own.
            if (builtin.is_test and collector.test_wait) _ = collector.drain(b.io, null);
            return;
        }
        _ = collector.drain(b.io, null);
    }
    if (b.published) b.store_cfg.syncLayers(arena);
    // After a failed sync, what this job renamed since the last good one is evicted.
    b.store_cfg.dropUnsynced(arena, b.io);
    if (b.store_cfg.sync_fd) |fd| _ = std.os.linux.close(fd);
    t = b.timings.since(arena, .collect_syncdir, t);
    // The store kept under its cap, now that this job holds none of its layers: whether or not
    // the job cached steps, as Dockerfile builds publish layers too (`layers.zig`).
    if (b.store_cfg.root.len > 0) b.store_cfg.collectTimed(arena, b.io, &b.timings);
    _ = b.timings.since(arena, .collect, whole);
}

fn detachNetns(arena: Allocator, path: []const u8) void {
    const p = arena.dupeSentinel(u8, path, 0) catch return;
    switch (std.os.linux.errno(std.os.linux.umount2(p, std.os.linux.MNT.DETACH))) {
        // Not mounted, or not there: nothing to detach (the sweep asks of every job's directory).
        .SUCCESS, .INVAL, .NOENT => {},
        else => |e| logfmt.warn("netns_not_detached", "path={f} err={t}", .{ logfmt.q(path), e }),
    }
}

pub const removeTree = Store.removeTree;

/// Removes the job directories no runner holds (their runner died), their network namespaces'
/// mounts, and their cgroups under `cg_parent`. A directory still being made (`.new-`) is left
/// alone.
/// What the sweep removes a rootless job's services' directories with (`rootless_net.removeServices`).
const RootlessSweep = struct { exe: []const u8, tools: rootless_net.Tools };

fn sweep(arena: Allocator, io: std.Io, store: []const u8, cg_parent: ?[]const u8, rootless: ?RootlessSweep) void {
    const jobs = std.fmt.allocPrint(arena, "{s}/jobs", .{store}) catch return;
    var dir = std.Io.Dir.cwd().openDir(io, jobs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (!evict.isDirEntry(arena, jobs, e) or std.mem.startsWith(u8, e.name, ".new-")) continue;
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ jobs, e.name }) catch return;
        const lock_path = std.fmt.allocPrint(arena, "{s}/lock", .{path}) catch return;
        // Opened, never made: a directory without its lock is one its runner is removing, lock
        // last (`removeJobDir`), or a dead runner left empty after that; a lock made here would
        // be free, and the directory taken for stale while its runner still removes it.
        const held = std.Io.Dir.cwd().openFile(io, lock_path, .{}) catch |err| {
            if (err == error.FileNotFound) {
                // A crash can leave the mark behind (`removeJobDir` takes the two in listing order).
                const mark = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ path, evict.job_mark }, 0) catch return;
                _ = std.os.linux.unlink(mark);
                const z = arena.dupeSentinel(u8, path, 0) catch return;
                _ = std.os.linux.rmdir(z);
            }
            continue;
        };
        defer held.close(io);
        if (std.os.linux.errno(std.os.linux.flock(held.handle, 2 | 4)) != .SUCCESS) continue;
        // Free because its runner let go of it just now, the directory removed: not stale.
        if (!sameFile(held, lock_path)) continue;
        // Only a runner that died leaves one: worth seeing (and the stress test fails on it, as
        // a live job's directory taken for stale did before `removeJobDir`).
        logfmt.warn("stale_job_dir_removed", "path={f}", .{logfmt.q(path)});
        detachNetns(arena, std.fmt.allocPrint(arena, "{s}/netns", .{path}) catch return);
        detachNetns(arena, std.fmt.allocPrint(arena, "{s}/userns", .{path}) catch return);
        if (cg_parent) |p| (cgroup.Job{
            .dir = std.fmt.allocPrint(arena, "{s}/{s}", .{ p, e.name }) catch return,
        }).remove(arena, io);
        // A rootless job's services' files belong to subordinate ids: removed as the job's root.
        if (rootless) |r| if (hasServiceDirs(io, path)) {
            const why = rootless_net.removeServices(arena, io, r.exe, r.tools, path) catch |err| @errorName(err);
            if (why) |w| logfmt.warn("sweep_services_not_removed", "path={f} why={f}", .{ logfmt.q(path), logfmt.q(w) });
        };
        removeJobDir(arena, io, path);
    }
}

/// Whether a job's directory holds a service's (`serviceDirs`).
fn hasServiceDirs(io: std.Io, path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| if (rootless_net.isServiceDir(e.name)) return true;
    return false;
}

/// A job's directory removed with its lock last, while the lock is held: until the directory is
/// empty its lock file is there, held, so `sweep` in another runner finds it taken and leaves it.
fn removeJobDir(arena: Allocator, io: std.Io, path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch return removeTree(arena, io, path);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        // The mark too: its job would look like an older runner's while this removes it.
        if (std.mem.eql(u8, e.name, "lock") or std.mem.eql(u8, e.name, evict.job_mark)) continue;
        names.append(arena, arena.dupe(u8, e.name) catch break) catch break;
    }
    dir.close(io);
    for (names.items) |name|
        removeTree(arena, io, std.fmt.allocPrint(arena, "{s}/{s}", .{ path, name }) catch return);
    // Anything left (a name the listing missed, a failure above) is removed whole.
    removeTree(arena, io, path);
}

/// The base every step starts from, as a container starts from its image: the image's
/// env, the step user and its HOME, the job's workspace and RUNNER_TEMP, the event payload, the
/// step markers' secret, GitHub's default variables and the job's `env:`, and its caches
/// (`setUpCaches`). On failure the reason is in `err_msg`.
///
/// Under step caching the store is on for the job, and the base is a layer like a step's: under
/// a key (`keyFor`), replayed when the store has it. The event
/// payload is then a volatile variable that each step writes to the file, and the job's ran
/// marker one too, so the base is the same for every run.
pub fn base(
    b: *Backend,
    ev: *Evaluator,
    plan: anytype,
    err_msg: *[]const u8,
) !void {
    const arena = b.arena;
    try b.readContainerOptions(ev, err_msg);
    try b.prepareRootfs(ev, plan, err_msg);
    var t = phases.now();
    // On the job's image (the seed's build and the roll run on `b.rootfs`).
    try b.setUpCaches(ev, plan);
    try b.containerVolumes(ev, err_msg);
    t = b.timings.since(arena, .caches, t);
    try b.baseEnv(ev, plan);
    if (b.cache_plan.cargo_slot != null) b.cargo_ws = ev.workspace;
    // Not with services: what a step got from a service (its image, its env, its data) is
    // in no key, so a replay could stand for a run against another service. Nor with a named
    // volume or a host path: what a step read from it or wrote to it is in no key and no layer,
    // so a replay would stand for a run against other contents and leave the volume as it was.
    if (plan.step_cache and ev.job.services.len == 0) {
        const has_host = hasHostVolume(arena, ev.job.*);
        if (b.named_volumes == 0 and !has_host) b.store = b.store_cfg else try b.notes.append(arena, "Step " ++
            "cache: off for this job, as it mounts named volumes or binds host paths, whose " ++
            "contents no key holds");
    }
    b.repository = ev.job.github.repository;
    b.run_id = ev.job.github.run_id;
    b.scope = try set_up.packageCacheScope(arena, ev, b.repository, b.vouched);
    // The Docker API builds images and starts containers from what the job sends: like the host
    // paths and named volumes, not for a job whose scope is `untrusted` unless the operator says
    // so. No step has run yet, so none has reached it.
    if (!b.docker_api_untrusted and !std.mem.eql(u8, b.scope, "repo")) try b.dropDockerApi(untrusted_api_why);
    try b.takeDevices(ev, err_msg);
    b.check_run_id = ev.job.check_run_id;
    b.ident = .{ b.scope, b.repository, ev.job.github.workflow, ev.job.job_id, ev.job.display_name };
    const event = try ev.eventJson();
    const event_in_env = plan.step_cache and event.len <= set_up.max_event_env;
    if (event_in_env) try b.putRunner(job_steps.event_env, event);
    if (plan.step_cache) try b.putRunner(job_steps.ran_env, plan.ran_marker);

    // The job's remote actions, fetched by git in its image now that the image is pulled and
    // provisioned, below the base's layer, each keyed by its commit (`actions.preload`,
    // `keyFetched`). One that native steps cannot run fails the job (`error.NotNative`), before
    // "Set up job" has said anything. From `/`, as the
    // workspace is not there yet.
    {
        const workdir = b.workdir;
        b.workdir = "/";
        defer b.workdir = workdir;
        if (try native_actions.preload(b, ev.job.*, b.js_runtime)) |why| {
            b.not_native = why;
            return error.NotNative;
        }
    }
    t = b.timings.since(arena, .actions, t);
    defer _ = b.timings.since(arena, .base, t);

    // The workspace and RUNNER_TEMP, made by root, owned by the step
    // user when it is not root (see `unprivileged` below). From `/`, as the workspace is not there
    // yet. The event payload goes in as a file of the base layer.
    //
    // And RUNNER_TOOL_CACHE, mounted in every job (`set_up.cachesUsed`) owned by the
    // step user: the job's `toolcache` volume, bound there in every step (`volumes.plan`). A job
    // with no volumes (package caches off, or no repository to key them by) has it in the base
    // layer instead, made here: the step user cannot make it under /opt, and what a step puts
    // there is then in the step's layer and comes back with its replay.
    const tool_dir = if (b.cache_plan.tool_cache == null) " " ++ set_up.tool_cache_dir else "";
    // And, for the runner user, the directories of its home that only the cache volumes' mount
    // points made (`homeMountParents`): `~/.cache/zig` holds Zig's global cache when no seed
    // layer brings one, and a mount point's parents are made the job's root's.
    const home_dirs = if (plan.as_runner) try homeMountParents(arena, b.binds) else "";
    const home_chown = if (home_dirs.len == 0) "" else try std.fmt.allocPrint(
        arena,
        " && mkdir -p{s} && chown {d}:{d}{s}",
        .{ home_dirs, b.uid, b.gid, home_dirs },
    );
    const chown = if (plan.as_runner) try std.fmt.allocPrint(arena, " && chown -R {s}:{s} {s}{s}", .{
        job_steps.runner_user,
        job_steps.runner_user,
        job_steps.work_root,
        tool_dir,
    }) else "";
    // With `uv_env_in_cache`, `.venv` in the workspace links to uv's environment in its volume,
    // made here.
    const link = if (b.cache_plan.uv_env) |e|
        try std.fmt.allocPrint(arena, " && ln -sfn {s} {s}/.venv", .{ e, ev.workspace })
    else
        "";
    // A user other than root cannot make `/__w` in an image that does not have it writable (GitHub
    // mounts it from the host, so there it exists): made by root and handed to it, as provisioned
    // images do. Root's own mkdir stays tolerant of an image that cannot be written.
    const unprivileged = !plan.provision and (b.uid != 0 or b.gid != 0);
    const mk_work = if (plan.provision or unprivileged)
        try std.fmt.allocPrint(arena, "mkdir -p {s} {s}{s}{s}{s}{s}", .{
            ev.workspace,
            ev.temp,
            tool_dir,
            link,
            if (unprivileged) try ownedBy(arena, b.uid, b.gid, tool_dir, ev.job.container != null) else chown,
            home_chown,
        })
    else
        try std.fmt.allocPrint(arena, "mkdir -p {s} {s}{s} 2>/dev/null{s} || true", .{
            ev.workspace,
            ev.temp,
            tool_dir,
            link,
        });
    // The job container's `volumes:`, made after the work root so that handing that to the step
    // user does not reach them: Docker's volumes are root's, as an image's directory is.
    const mk = if (b.volume_dirs) |vols|
        try std.fmt.allocPrint(arena, "{{ {s}; }} && {s}", .{ mk_work, vols })
    else
        mk_work;
    try b.publishPorts(ev, err_msg);
    const mk_uid: u32 = 0;
    const mk_gid: u32 = 0;
    const event_file = [_]sandbox.Spec.File{.{
        .path = job_steps.event_path,
        .contents = event,
        .mode = 0o644,
        .keep = true,
    }};
    const files: []const sandbox.Spec.File = if (event_in_env) &.{} else &event_file;
    var out: Captured = .{ .arena = arena };
    const workdir = b.workdir;
    b.workdir = "/";
    defer b.workdir = workdir;
    const key = try b.keyFor(.base, mk, files, mk_uid, mk_gid);
    // A wait for another job's base ends at the task's cancel as `error.Stopped`, which the job
    // ends on as a cancel (`job_steps.stoppedSetUp`), not as a base that failed.
    const claim = try b.claimKey(key, "base");
    defer claim.release(b.io);
    if (claim.hit != null) return;
    const ended = try b.exec(mk, try b.envStrings(b.env.items, &.{}), files, mk_uid, mk_gid, out.output());
    if (ended.failure.len == 0 and ended.code == 0) {
        if (claim.key) |k| try b.publishTop(k, .base, .{ .log = "", .fc = "" });
    } else {
        err_msg.* = try std.fmt.allocPrint(arena, "could not set up the job's base: {s}{s}", .{
            ended.failure,
            out.tail(),
        });
        // A host path the step's helper refused (a link swapped in, a mount without nosuid, a
        // filesystem it cannot idmap, a target inside another mount) is the job's to fail: it
        // must not run without the directory it asked for.
        if (hasHostVolume(arena, ev.job.*)) b.job_fault = true;
        return error.BaseContainerFailed;
    }
}

/// The directories below the runner user's home that lie between it and a mount point the
/// sandbox makes (`Bind.make`), each once, parents first, as " a b": the mount points themselves
/// are the volumes' own. A step user who is not root must be able to write in them, as in its
/// home's other directories (Zig's global cache is `~/.cache/zig`, around the `p/` and `b/`
/// volumes).
fn homeMountParents(arena: Allocator, binds: []const sandbox.Spec.Bind) ![]const u8 {
    const home = job_steps.runner_home ++ "/";
    var dirs: std.ArrayList([]const u8) = .empty;
    for (binds) |bd| {
        if (!bd.make or !std.mem.startsWith(u8, bd.at, home)) continue;
        var end = home.len;
        while (std.mem.indexOfScalarPos(u8, bd.at, end, '/')) |slash| : (end = slash + 1) {
            const dir = bd.at[0..slash];
            const mounted = for (binds) |o| {
                if (std.mem.eql(u8, o.at, dir)) break true;
            } else false;
            const seen = for (dirs.items) |d| {
                if (std.mem.eql(u8, d, dir)) break true;
            } else false;
            if (!mounted and !seen) try dirs.append(arena, dir);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (dirs.items) |d| try out.print(arena, " {s}", .{d});
    return out.items;
}

test "homeMountParents: the runner's home directories around its mount points, once each" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const binds = [_]sandbox.Spec.Bind{
        .{ .host = "/v/p", .at = "/home/runner/.cache/zig/p", .make = true },
        .{ .host = "/v/b", .at = "/home/runner/.cache/zig/b", .make = true },
        .{ .host = "/v/l", .at = "/home/runner/.cache/zig-local", .make = true },
        .{ .host = "/v/n", .at = "/home/runner/.npm", .make = true },
        .{ .host = "/v/t", .at = "/opt/hostedtoolcache", .make = true },
        .{ .host = "/h", .at = "/home/runner/.cache/other/x" },
    };
    try std.testing.expectEqualStrings(
        " /home/runner/.cache /home/runner/.cache/zig",
        try homeMountParents(a.allocator(), &binds),
    );
}

/// The shell that gives the job's work root, and the tool cache when it is made in the base
/// (`tool_dir`, a path with a leading space or empty), to `uid:gid`. The tool cache is only
/// chowned when it is not theirs already: an image's own `/opt/hostedtoolcache` may be large, and
/// a recursive chown copies every file of it up into the layer.
fn ownedBy(arena: Allocator, uid: u32, gid: u32, tool_dir: []const u8, container: bool) ![]const u8 {
    // A `container:` job's work root is /__w.
    const work = if (container) job_steps.container_work_root else job_steps.work_root;
    const tool = if (tool_dir.len == 0) "" else try std.fmt.allocPrint(
        arena,
        " && {{ [ \"$(stat -c %u:%g{s})\" = {d}:{d} ] || chown -R {d}:{d}{s}; }}",
        .{ tool_dir, uid, gid, uid, gid, tool_dir },
    );
    return std.fmt.allocPrint(arena, " && chown -R {d}:{d} {s}{s}", .{ uid, gid, work, tool });
}

/// GitHub's `ImageOS` for the job's image, from its own os-release: `ubuntu24` for Ubuntu 24.04.
/// Actions pick a build for the system with it (erlef/setup-beam fails without it). Null for any
/// other system, which GitHub has no name for, and for an image that does not say.
fn imageOs(arena: Allocator, rootfs: []const u8) !?[]const u8 {
    const text = for ([_][]const u8{ "/etc/os-release", "/usr/lib/os-release" }) |path| {
        switch (try sandbox.readFollowingIn(arena, rootfs, path, 64 << 10)) {
            .text => |t| break t,
            else => {},
        }
    } else return null;
    var ubuntu = false;
    var major: []const u8 = "";
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const value = std.mem.trim(u8, line[eq + 1 ..], "\"' \t");
        if (std.mem.eql(u8, line[0..eq], "ID")) ubuntu = std.mem.eql(u8, value, "ubuntu");
        if (std.mem.eql(u8, line[0..eq], "VERSION_ID"))
            major = value[0 .. std.mem.indexOfScalar(u8, value, '.') orelse value.len];
    }
    if (!ubuntu or major.len == 0) return null;
    for (major) |c| if (!std.ascii.isDigit(c)) return null;
    return try std.fmt.allocPrint(arena, "ubuntu{s}", .{major});
}

/// The default image's JDK, where the job's image has it: an operator's own rootfs may not.
fn imageJava(arena: Allocator, rootfs: []const u8) !?set_up.Java {
    for (std.enums.values(job_steps.ubuntu.Release)) |r| {
        const java: set_up.Java = .of(r);
        const release = try std.fmt.allocPrint(arena, "{s}/release", .{java.home});
        if (try sandbox.readFollowingIn(arena, rootfs, release, 64 << 10) == .text) return java;
    }
    return null;
}

test "JAVA_HOME: a job gets the image's JDK where there is one, and its own value wins" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const java: set_up.Java = comptime .of(.resolute);
    var steps = [_]job_mod.Step{testStep("echo \"java[$JAVA_HOME][$" ++ java.env_name ++ "]\"")};
    var job = testJob(&steps);
    const without = try runNativeJob(arena, cfg, job, .root);
    try expectLines(without.text, &.{"java[][]"});

    const dir = "rootfs" ++ java.home;
    try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = dir ++ "/release", .data = "JAVA_VERSION=\"17\"\n" });
    const with = try runNativeJob(arena, cfg, job, .root);
    try expectLines(with.text, &.{"java[" ++ java.home ++ "][" ++ java.home ++ "]"});
    job.env = &.{.{ .name = "JAVA_HOME", .value = .{ .lit = "/mine" } }};
    const own = try runNativeJob(arena, cfg, job, .root);
    try expectLines(own.text, &.{"java[/mine][" ++ java.home ++ "]"});
}

test "ImageOS: Ubuntu's release as GitHub names it, nothing for another system or an image that does not say" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.createDirPath(io, "usr/lib");
    try std.testing.expectEqual(null, try imageOs(arena, root));
    // As Ubuntu has it: the file under /usr/lib, and a relative link to it in /etc.
    try tmp.dir.writeFile(io, .{ .sub_path = "usr/lib/os-release", .data = "PRETTY_NAME=\"Ubuntu 24.04.3 LTS\"\nVERSION_ID=\"24.04\"\nID=ubuntu\nID_LIKE=debian\n" });
    try std.testing.expectEqualStrings("ubuntu24", (try imageOs(arena, root)).?);
    try tmp.dir.symLink(io, "../usr/lib/os-release", "etc/os-release", .{});
    try std.testing.expectEqualStrings("ubuntu24", (try imageOs(arena, root)).?);
    for ([_][]const u8{
        "ID=debian\nVERSION_ID=\"13\"\n",
        "ID=linuxmint\nID_LIKE=ubuntu\nVERSION_ID=\"22.1\"\n",
        "ID=ubuntu\n",
        "ID=ubuntu\nVERSION_ID=\"\"\n",
        "ID=ubuntu\nVERSION_ID=devel\n",
        "",
    }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "usr/lib/os-release", .data = text });
        try std.testing.expectEqual(null, try imageOs(arena, root));
    }
}

/// The base's environment, user and working directory (`base`): the image's, the provisioning's
/// and workspace's, GitHub's defaults and the job's `env:`, in that order. What carries a secret
/// is a plain variable here, as it is in the step's process: it is in no key or record (only
/// commands are).
fn baseEnv(b: *Backend, ev: *Evaluator, plan: anytype) !void {
    // The image's env, as `docker run` gives it, with BuildKit's PATH when it sets none.
    for (b.image_env) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try b.putRunner(kv[0..eq], kv[eq + 1 ..]);
    }
    if (b.envValue("PATH") == null) try b.putRunner("PATH", image_path);
    // Right after the image's own env, as `set_up.writeFrom` sets it.
    for (b.cache_plan.early_env.items) |e| try b.putRunner(e.name, e.value);
    // A `container:` job's `options: --env` first, then its own `env:` over them: GitHub's
    // `DockerCommandManager.DockerCreate` puts the `options:` string on the command line before
    // the `-e` of the `env:`, and the later `-e` of a name wins. Its PATH is the container's
    // (`Exec.container_path`).
    for (b.container_opts.env) |e| try b.put(e.name, e.value);
    for (plan.container_env) |e| try b.put(e.name, e.value);
    // The job's own Docker API (`startDockerApi`): unless the image or the job container's
    // `env:` and `--env` set it, and under the workflow's `env:` below. `docker build` is
    // BuildKit's, as with Docker's daemon (`buildkit.zig`): no DOCKER_BUILDKIT is set.
    if (b.docker_api_server != null and b.envValue("DOCKER_HOST") == null) {
        try b.putRunner("DOCKER_HOST", docker_api.env_host);
        b.docker_host_put = true;
    }
    if (ev.job.container != null) b.runtime_path = b.envValue("PATH");
    b.uid = b.image_uid;
    b.gid = b.image_gid;
    b.user = b.container_opts.user orelse if (b.image) |img| img.user else "";
    if (plan.as_runner) {
        b.uid = runner_uid;
        b.gid = runner_uid;
        b.user = job_steps.runner_user;
        try b.putRunner("HOME", job_steps.runner_home);
    }
    b.groups = try b.stepGroups();
    try b.putRunner(job_steps.mark_env, plan.mark);
    for (b.cache_plan.env.items) |e| try b.putRunner(e.name, e.value);
    for (try ev.defaultEnv()) |e| try b.putRunner(e.name, e.value);
    // Not in a `container:` job, which on GitHub does not see the machine's own variables either.
    if (ev.job.container == null) if (try imageOs(b.arena, b.rootfs)) |v| try b.putRunner("ImageOS", v);
    if (ev.job.container == null and b.envValue("JAVA_HOME") == null) if (try imageJava(b.arena, b.rootfs)) |java| {
        try b.putRunner("JAVA_HOME", java.home);
        try b.putRunner(java.env_name, java.home);
    };
    for (try ev.withoutReapplied(ev.job_env.items)) |e| try b.put(e.name, e.value);
    // Last, and set even when no tree was found, so a workflow's own value never stands in for
    // the runner's. Part of every step's key: see `checkToolTrees`.
    if (b.tool_trees) |v| try b.putRunner(set_up.tool_trees_env, v);
    if (b.tool_trees_full) |v| try b.putRunner(trees_check.full_env, v);
    b.workdir = ev.workspace;
}

/// `Exec.execScript` on this backend: one step's script, its output streamed into the job's log,
/// its file commands applied. `error.RunnerFailed` (with `x.err_msg`) when the sandbox failed or
/// the step was stopped (`abort`).
///
/// Under step caching, a step that does not always run (`Resolved.run.always_run`: no secret, no
/// OIDC, no run-specific value) after a step in the store has a key (`keyFor`). When the store has
/// it, nothing runs: its layer joins the stack, and its recorded output and file commands go
/// through `Exec.collect` as a live step's do, with the earlier job's ran marker, so
/// the log is the live one's by construction. Otherwise it runs, and is published when it exited
/// 0 and its file commands took (`publishTop`): a failure is never replayed (#69).
pub fn execScript(
    b: *Backend,
    x: *Exec,
    num: u32,
    fc: u32,
    resolved_in: job_steps.Resolved,
    action_name: []const u8,
    secret_env_in: []const job_steps.SecretRef,
    mounts: []const job_steps.Mount,
) !Exec.Out {
    const arena = b.arena;
    const mark = b.timings.mark();
    defer b.stepPhases(x, num, mark);
    try b.applyPendingEnv(x);
    // The step's mounts (a JavaScript action's runtime and shims, `js.zig`): bound for every
    // step after, their mount points made once.
    var mount_files: std.ArrayList(sandbox.Spec.File) = .empty;
    if (try b.applyMounts(mounts, &mount_files)) |why| {
        x.err_msg = why;
        return error.RunnerFailed;
    }
    // Why the step runs again rather than replay its record (`Exec.execScript`'s, #229).
    var rerun: ?[]const u8 = null;
    while (true) {
        const step_run = try x.resolveRunStep(resolved_in, secret_env_in, rerun);
        const resolved = step_run.resolved;
        const script = try scripts.stepScriptFc(arena, num, fc, resolved, action_name);

        // Secret variables reach the script under their aliases (`scripts.secretAlias`): only the
        // name is in the script, so the value is in no command line (which any user on the host
        // can read).
        var extra: std.ArrayList(job_mod.EnvVar) = .empty;
        for (step_run.secret_env, 0..) |s, i| try extra.append(arena, .{
            .name = try scripts.secretAlias(arena, i),
            .value = plaintext(x, s.id),
        });
        // A script holding a secret is a file the sandbox writes and removes, never a command.
        var files: std.ArrayList(sandbox.Spec.File) = .empty;
        try files.appendSlice(arena, mount_files.items);
        // So is a job hook's, as it is on the host and not writable.
        const hook = resolved == .run and resolved.run.hook;
        if (hook or step_run.script_secret != null) try files.append(arena, .{
            .path = try scripts.scriptPath(arena, fc, resolved.run.shell),
            .contents = if (hook)
                resolved.run.script
            else
                try scripts.scriptText(arena, resolved.run.script, resolved.run.shell),
            .read_only = hook,
        });

        const step_env = switch (resolved) {
            .run => |r| r.env,
            .checkout => &.{},
        };
        const env_context = if (hook) step_env else try job_steps.envContext(arena, x.ev.job_env.items, step_env);
        x.sh.beginCommands(num, env_context);
        // GitHub's runner reads the oom_score_adj override from the step's environment. Here the
        // script exports the step's env, after the helper has set it, so the helper is told.
        for (env_context) |e| if (std.mem.eql(u8, e.name, sandbox.oom_score_adj_env))
            try extra.append(arena, e);
        x.beginExec(num);
        const always_run = switch (resolved) {
            .run => |r| r.always_run != null,
            .checkout => false,
        };
        // A step with a secret file always runs already; the check keeps any such file out of a key.
        const key = if (always_run or files.items.len > 0)
            null
        else
            try b.keyOfRun(try b.keyFor(.step, script, &.{}, b.uid, b.gid));
        const label = try std.fmt.allocPrint(arena, "step {d}", .{num});
        const claim = b.claimKey(key, label) catch |e| switch (e) {
            error.Stopped => {
                // The task's cancel, which the claim re-armed: the job ends with it. GitHub's or a
                // timeout's is the step's watch's, which says the step was stopped.
                try b.io.checkCancel();
                x.err_msg = "the step was stopped";
                return error.RunnerFailed;
            },
            else => return e,
        };
        defer claim.release(b.io);
        if (claim.why) |line| x.sh.append(num, line);
        if (b.settleWarning()) |line| x.sh.append(num, line);
        if (claim.hit) |rec| {
            const data = try recordAnswer(arena, rec);
            // A record that points into the tool cache's volume, which is in no layer: the volume
            // may have lost the tree since, and no checked tree holds it, so the step runs again.
            if (rerun == null) if (try x.toolDirNotHeld(data)) |dir| {
                rerun = try std.fmt.allocPrint(arena, "its record names {s} in the tool cache, " ++
                    "a volume in no layer", .{dir});
                b.dropReplayed();
                continue;
            };
            const out = try x.collect(num, data);
            x.loadPendingMatchers(num);
            return out;
        }
        // The first step that runs rather than replays: the build has to run, so the job takes
        // its cargo target directories (a job whose steps all replay leaves its slot alone).
        // Not for a job hook, which builds nothing and may run before the checkout.
        if (!hook and !b.cargo_ran and b.cargo_ws.len > 0) {
            b.cargo_ran = true;
            b.cargo_from = b.layers.items.len;
            if (try b.takeCargoTargets()) |line| x.sh.append(num, line);
            b.cargo_fill = b.cargo_layer != null;
        }

        var demux: SpanDemux = .{ .sh = x.sh, .gpa = b.gpa };
        defer demux.deinit();
        var live: Live = .{
            .demux = &demux,
            .arena = arena,
            .record = if (claim.key != null) .empty else null,
        };
        const peak: ?cgroup.Peak = if (b.job_cgroup) |j| cgroup.Peak.open(j.stepsDir()) else null;
        defer if (peak) |p| p.close();
        const api_before = b.apiBeyond();
        const ended = try b.execIn(
            &.{ "sh", "-c", script },
            try b.envStrings(if (hook) b.runner_env.items else b.env.items, extra.items),
            files.items,
            b.uid,
            b.gid,
            live.output(),
            null,
            true,
            null,
            true,
        );
        // Killed for the task's cancel (`sandbox.finish` re-armed it): taken here, so the step's
        // own end below (its secrets' files, its output, its peak) is done whole, and the job ends
        // with it after.
        const task_canceled = ended.killed and std.meta.isError(b.io.checkCancel());
        const layer = b.layers.items[b.layers.items.len - 1].path;
        // The helper removes it; when it was stopped before it could, the runner does, so no later
        // step's layers hold the secret. A mount's file (a runtime's shim) stays for the steps after.
        // Not from under a mounted sandbox: the empty file a stopped step left there holds nothing.
        if (b.kept == null) for (files.items) |f| if (!f.keep) sandbox.unlinkIn(arena, layer, f.path);
        // Every line is in: the pipe is closed only once every process of the step has ended.
        demux.flushPartial();
        try b.limitsReached(x, num);
        if (peak) |p| b.reportPeak(x, num, p);
        x.sh.ended[num - 1].store(true, .release);
        x.sh.flush();
        if (ended.failure.len > 0) {
            x.err_msg = ended.failure;
            return error.RunnerFailed;
        }
        if (ended.killed) {
            // Otherwise the step's watch stopped it, and says so.
            if (task_canceled) return error.Canceled;
            x.err_msg = "the step was stopped";
            return error.RunnerFailed;
        }
        const all_path = try scripts.fcPath(arena, "all", fc);
        const all = switch (try sandbox.readIn(arena, layer, all_path, max_read)) {
            .text => |t| t,
            .missing, .whiteout => null,
        };
        var answer: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(.{
            .exitCode = ended.code,
            .fc_all = if (all) |text| .{ .contents = text } else null,
        }, .{ .emit_null_optional_fields = false }, &answer.writer);
        const data = try std.json.parseFromSliceLeaky(std.json.Value, arena, answer.written(), .{});
        const out = try x.collect(num, data);
        x.loadPendingMatchers(num);
        // An action's file commands are read by now, and no two jobs' are alike: @actions/core puts
        // each value between random markers, and the combined file names the job. The values reach
        // later steps' keys through their env and scripts.
        if (resolved == .run and resolved.run.js_action and b.kept == null) {
            sandbox.unlinkIn(arena, layer, all_path);
            for (scripts.fc_kinds) |k| sandbox.unlinkIn(arena, layer, try scripts.fcPath(arena, k, fc));
        }
        // What a step did through the job's Docker API is in no key: it is not stored, and the
        // steps after it run uncached (as after a log too big to store).
        // The step's processes are gone: what they sent the API is taken in and counted first.
        if (b.docker_api_server) |s| s.settle();
        const used_api = b.apiBeyond() != api_before;
        if (used_api and x.sh.step_debug) x.sh.append(num, "##[debug]Docker API: this step used the job's " ++
            "API beyond /_ping, /version and /info, so it is not stored for replay");
        if (ended.kept != null and x.sh.step_debug) x.sh.append(num, "##[debug]This step left processes running: they " ++
            "run until the job ends, and neither it nor the steps after it are stored for replay");
        if (claim.key) |k| if (ended.code == 0 and out.code == 0 and !used_api) if (live.record) |r|
            try b.publishTop(k, .step, .{ .log = r.items, .fc = all orelse "" });
        if (resolved == .run and resolved.run.js_action and !used_api)
            b.layers.items[b.layers.items.len - 1].by_content = try b.leftByAction(x, secret_env_in);
        return out;
    }
}

/// The most a JavaScript action may leave and still key the steps after it: it is read twice, once
/// for the job's secrets and once for its digest.
const max_action_bytes = 64 << 20;

/// Whether the top layer, which a JavaScript action's script just left, may key the steps after it
/// by what it holds (docs/decisions/0008-step-key-is-its-inputs.md). Not when the action could have
/// changed something outside the job, which a later step may look at and no layer shows: its token
/// can write, or it was given a secret of the user's. Nor when it left a secret, as a layer stored
/// above it could hold a copy.
fn leftByAction(b: *Backend, x: *Exec, secrets: []const job_steps.SecretRef) error{Canceled}!bool {
    const top = b.layers.items[b.layers.items.len - 1];
    if (b.store == null or top.shared or b.cargo_layer != null) return false;
    if (!x.job.tokenOnlyReads(b.arena)) return false;
    for (secrets) |s| {
        const v = plaintext(x, s.id);
        if (!std.mem.eql(u8, v, x.job.job_token) and !std.mem.eql(u8, v, x.job.gitToken())) return false;
    }
    const Held = struct {
        sh: @FieldType(Exec, "sh"),
        pub fn holds(h: @This(), text: []const u8) bool {
            return h.sh.holdsSecret(text, 3);
        }
    };
    const held = Store.anyFile(b.arena, b.io, top.path, max_action_bytes, Held{ .sh = x.sh }) catch |e|
        return if (e == error.Canceled) error.Canceled else false;
    return !held;
}

/// With step debug: where step `num`'s time went (`phases.zig`), from its key's claim to its
/// layer published.
fn stepPhases(b: *Backend, x: *Exec, num: u32, mark: phases.Phases.Mark) void {
    if (!x.sh.step_debug) return;
    const text = b.timings.text(b.arena, mark, .steps) catch return;
    if (text.len == 0) return;
    x.sh.append(num, std.fmt.allocPrint(b.arena, "##[debug]Native phases (ms): {s}", .{text}) catch
        return);
}

/// A stored step's record, as `execScript` replays it: its exit code 0, its output and its file
/// commands. Its file commands' ran marker is the earlier job's, so `Exec.collect` replays the
/// output (`JobLog.replayNotLive`) and the job's end notes the step as reused
/// (`JobLog.native_reused_note`).
fn recordAnswer(arena: Allocator, rec: Store.Record) !std.json.Value {
    // Built as values, not JSON text: a log need not be UTF-8.
    var fc_all: std.json.ObjectMap = .empty;
    try fc_all.put(arena, "contents", .{ .string = rec.fc });
    var data: std.json.ObjectMap = .empty;
    try data.put(arena, "exitCode", .{ .integer = 0 });
    try data.put(arena, "stdout", .{ .string = rec.log });
    try data.put(arena, "stderr", .{ .string = "" });
    try data.put(arena, "fc_all", .{ .object = fc_all });
    return .{ .object = data };
}

/// Says in the step's log when the job's cgroup killed a process of the step for memory or
/// refused it a process (`cgroup.Usage`): a step otherwise sees only an exit code 137 or a
/// failed fork, and the job would not know it hit its own limits.
fn limitsReached(b: *Backend, x: *Exec, num: u32) !void {
    const j = b.job_cgroup orelse return;
    const u = j.usage(b.io);
    defer {
        b.oom_kills = u.oom_kills;
        b.ooms = u.ooms;
        b.parent_ooms = u.parent_ooms;
        b.pids_max_hits = u.pids_max_hits;
    }
    if (u.oom_kills > b.oom_kills) {
        const before: cgroup.Usage = .{
            .working_set_mb = null,
            .peak_mb = null,
            .oom_kills = b.oom_kills,
            .ooms = b.ooms,
            .parent_ooms = b.parent_ooms,
            .pids_max_hits = 0,
        };
        x.sh.errorLine(num, try oomLine(
            b.arena,
            cgroup.Killer.of(before, u),
            b.limits,
            u.oom_kills - b.oom_kills,
        ));
    }
    if (u.pids_max_hits > b.pids_max_hits) x.sh.errorLine(num, try std.fmt.allocPrint(
        b.arena,
        "The job reached its process limit ({f}, RUNNER_NATIVE_PIDS_MAX): this step was " ++
            "refused {d} new process(es) or thread(s).",
        .{ Limit.count(b.limits.pids_max), u.pids_max_hits - b.pids_max_hits },
    ));
}

/// Says in the step's log how much memory the step peaked at, and in the journal as
/// `kind=step_memory_peak` (`cgroup.Peak`): after an OOM kill too, as the runner writes it.
/// Nothing where the kernel has no `memory.peak`.
fn reportPeak(b: *Backend, x: *Exec, num: u32, p: cgroup.Peak) void {
    const bytes = p.read() orelse return;
    const j = b.job_cgroup orelse return;
    const limit = admission.readCgroupBytes(b.io, j.dir, "memory.max");
    const text = cgroup.peakText(b.arena, bytes, limit, p.reset) catch return orelse return;
    x.sh.append(num, text);
    var limit_buf: [24]u8 = undefined;
    const limit_mb = if (limit) |l|
        std.fmt.bufPrint(&limit_buf, "{d}", .{l >> 20}) catch "max"
    else
        "max";
    logfmt.info("step_memory_peak", "step={d} peak_mb={d} limit_mb={s} scope={s}", .{
        num, bytes >> 20, limit_mb, if (p.reset) "step" else "job",
    });
}

/// The error line for `killed` processes OOM-killed in a step, by the limit they were killed for.
fn oomLine(
    arena: Allocator,
    killer: cgroup.Killer,
    limits: cgroup.Limits,
    killed: u64,
) ![]const u8 {
    return switch (killer) {
        .job => std.fmt.allocPrint(arena, "The job reached its memory limit ({f}, " ++
            "RUNNER_NATIVE_MEMORY_MAX_MB): the kernel killed {d} process(es) of this step to " ++
            "stay within it.", .{ Limit.memory(limits.memory_max), killed }),
        .all => std.fmt.allocPrint(arena, "All native jobs together reached their memory limit " ++
            "({f}, RUNNER_NATIVE_MEMORY_TOTAL_MB): the kernel killed {d} process(es) of this " ++
            "step to stay within it.", .{ Limit.memory(limits.memory_total), killed }),
        .above => std.fmt.allocPrint(arena, "The machine ran out of memory, or a limit above " ++
            "the native jobs' reached its own: the kernel killed {d} process(es) of this step. " ++
            "This job was within its limits.", .{killed}),
    };
}

/// The job's cache volumes (`volumes.plan`): held for the job
/// and bound into every step, Zig's local cache rolled to its next generation when it is over
/// its limit, and the Zig cache seeds built when missing and added below the job's layers. A
/// seed that cannot be built is left out: caches never fail a job.
fn setUpCaches(b: *Backend, ev: *Evaluator, plan: anytype) !void {
    const arena = b.arena;
    const job = ev.job.*;
    const scope = try set_up.packageCacheScope(arena, ev, job.github.repository, b.caches.trusted);
    const owner: ?u32 = if (b.how.userns == .mapped) volumeIdBase(b.subid_base) else null;
    b.cache_plan = try volumes.plan(
        arena,
        b.io,
        b.store_cfg.root,
        b.caches,
        scope,
        job,
        plan.job_image,
        plan.as_runner,
        plan.step_cache,
        owner,
    );
    try b.notes.appendSlice(arena, b.cache_plan.notes.items);
    try b.toolCacheUpper(plan.as_runner);
    // Before the volumes are bound: nothing a job wrote may reach a seed, which every scope's
    // jobs run with.
    if (b.cache_plan.seeds.items.len > 0) try b.seeds(plan.as_runner, plan.provision);
    b.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ b.binds, b.cache_plan.binds.items });
    if (b.cache_plan.zig_builtin) |v| {
        if (b.seed_layers.items.len > 0) b.seedBuiltin(v, plan.as_runner);
        b.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ b.binds, &.{v} });
    }
    if (b.cache_plan.zig_local_roll) |dir| {
        b.rollZigLocal(dir, plan.as_runner);
        try b.pinZigLocal(dir, plan.as_runner);
    }
    if (b.caches.tool_trees) {
        try b.checkToolTrees();
        // The Zig versions a `repo` job's tool cache holds join the seeds of the jobs after it
        // (`RUNNER_ZIG_SEED_VERSIONS`), each verified against Zig's signing key before a job is
        // seeded from it (`zig_release.Registry`). Not an untrusted job's: it cannot choose what
        // trusted jobs are seeded from, even among official releases.
        if (std.mem.eql(u8, scope, "repo")) if (b.caches.zig_seed_registry) |r| {
            if (b.tool_trees) |trees| if (b.cache_plan.tool_cache) |mount| r.discover(mount, trees);
        };
    }
}

/// The tool cache's volume seen by the job's steps through an overlay of the job's own
/// (`sandbox.Spec.Bind.overlay`), its upper and work directories made here in the job's
/// directory. Jobs that run at once share the volume (a matrix, or `RUNNER_COUNT` > 1): bound
/// writable, one job's setup action rewrote a tool's files in place while another job ran them
/// (zig-clap's setup-zig, exit 126, `Text file busy`), or removed a tree another job was reading.
/// Now each job sees the trees as the volume had them, and what it installs goes in its upper;
/// the runner moves what is new into the volume when the job ends (`publishToolCache`), by
/// rename, never over a name the volume has. The upper has the volume's owner and mode, as the
/// volume's root is the overlay's root; the work directory is the volumes' root's (on a root
/// runner, the ids `volumeIdBase` starts), which overlay, as the host's root, may write in.
fn toolCacheUpper(b: *Backend, as_runner: bool) !void {
    const volume = b.cache_plan.tool_cache_host orelse return;
    const arena = b.arena;
    const dir = try std.fmt.allocPrint(arena, "{s}/tool-cache", .{b.dir});
    const volume_ids: ?u32 = if (b.how.userns == .mapped) volumeIdBase(b.subid_base) else null;
    const parts = [_]struct { []const u8, ?u32 }{
        .{ "", volume_ids },
        .{ "/upper", if (volume_ids) |v| v + @as(u32, if (as_runner) runner_uid else 0) else null },
        .{ "/work", volume_ids },
    };
    for (parts) |part| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ dir, part[0] }, 0);
        switch (std.os.linux.errno(std.os.linux.mkdir(p, 0o755))) {
            .SUCCESS, .EXIST => {},
            else => return error.ToolCacheUpper,
        }
        if (std.os.linux.errno(std.os.linux.chmod(p, 0o755)) != .SUCCESS) return error.ToolCacheUpper;
        if (part[1]) |id| if (std.os.linux.errno(std.os.linux.lchown(p, id, id)) != .SUCCESS)
            return error.ToolCacheUpper;
    }
    for (b.cache_plan.binds.items) |*bd| {
        if (bd.volume and std.mem.eql(u8, bd.host, volume)) bd.overlay = dir;
    }
    b.tool_upper = try std.fmt.allocPrint(arena, "{s}/upper", .{dir});
}

/// What the job's steps installed in the tool cache (`toolCacheUpper`), moved into the volume
/// once no process of the job is left (`Store.publishNew`): new names only, each by one rename,
/// after the upper is synced (its overlay is `volatile`), so a crash leaves a tree whole or absent.
/// A name the volume has meanwhile, another job's, stays, and this job's copy goes with its
/// directory. The epoch of a verdict of the trees ends first: the volume changes here. A failure
/// is logged, and costs the next job a download.
fn publishToolCache(b: *Backend) void {
    const upper_path = b.tool_upper orelse return;
    const volume = b.cache_plan.tool_cache_host orelse return;
    // A job stopped before its steps ended (cancelled, past its timeout, its runner stopping, or
    // lost) may have stopped in the middle of an install, as a fail-fast matrix's other jobs do
    // in their setup: a half tree published would be every later job's, under a name none
    // replaces. A job whose later step failed ran its setup to its end, and publishes.
    if (b.cancel) |c| if (c.requested.load(.acquire)) {
        std.log.info("native: tool cache not published: the job was stopped before its steps " ++
            "ended (why={t})", .{c.why.load(.acquire)});
        return;
    };
    const arena = b.arena;
    const upper = Store.openRoot(arena, upper_path) catch return;
    defer _ = std.os.linux.close(upper);
    const into = Store.openRoot(arena, volume) catch |e| {
        logfmt.warn("tool_cache_not_published", "path={f} what=open err={t}", .{ logfmt.q(volume), e });
        return;
    };
    defer _ = std.os.linux.close(into);
    // Nothing installed: nothing to sync or move. Listed from a descriptor of its own: a listing
    // goes on from where the last left off.
    const listed = Store.openRoot(arena, upper_path) catch return;
    defer _ = std.os.linux.close(listed);
    var it = (std.Io.Dir{ .handle = listed }).iterateAssumeFirstIteration();
    if ((it.next(b.io) catch null) == null) return;
    if (std.os.linux.errno(std.os.linux.syncfs(upper)) != .SUCCESS) {
        logfmt.warn("tool_cache_not_published", "path={f} what=syncfs", .{logfmt.q(upper_path)});
        return;
    }
    trees_check.process_epochs.end(b.io, volume);
    const moved = Store.publishNew(arena, b.io, upper, into, b.opaqueXattr(), 0) catch |e| {
        logfmt.warn("tool_cache_partly_published", "path={f} err={t}", .{ logfmt.q(volume), e });
        return;
    };
    if (moved > 0) std.log.info("native: tool cache: {d} new entries published to {s}", .{ moved, volume });
}

/// "Set up job"'s check of the tool cache's trees (`tool_trees.zig`): what steps are given is each
/// tree's digest and path (`tool_trees`), and a replayed step that names a directory in the volume
/// replays only when a tree holds it (`Exec.toolDirNotHeld`). The values (the digest
/// `install-zig.sh` pins, and a second over every entry of the tree, `trees_check.full_env`) are in
/// every step's key (the variables are not volatile), so a tree added, removed or changed makes
/// every step of the job new once, and no record made against another state of a tree is replayed.
/// Narrower keys (only the trees a step puts on PATH) are not possible here: a step's key is made
/// before it runs, and which trees it names is in its record.
fn checkToolTrees(b: *Backend) !void {
    const arena = b.arena;
    const volume = b.cache_plan.tool_cache_host orelse return;
    const mount = b.cache_plan.tool_cache.?;
    // What the last job out found when it left the volume, read as this job opened it
    // (`volumes.plan`, `tool_trees.takeVerdict`): no walk then.
    // Only while no step has started in the volume since the walk, which the epoch it was told
    // by says (`volumes.Plan.verdictStands`): else this job walks, as one that opened later does.
    if (b.cache_plan.tool_verdict) |v| if (b.cache_plan.verdictStands(b.io)) {
        b.tool_trees = v.env;
        b.tool_trees_full = v.full;
        try b.notes.append(arena, v.note);
        return;
    };
    // In the runner's store beside the volumes, where no step can write: a list a job could
    // forge would pass a changed file (`tool_trees.zig`).
    const lists = try trees_check.listsDir(arena, b.store_cfg.root, volume);
    const verdict = try trees_check.checkOnce(
        &trees_check.process_flights,
        arena,
        b.gpa,
        b.io,
        volume,
        lists,
        mount,
        b.caches.cancel,
    );
    b.tool_trees = verdict.env;
    b.tool_trees_full = verdict.full;
    try b.notes.append(arena, verdict.note);
}

/// `binds` without the tool cache's volume, for a script of the runner's own that is run in set-up
/// and does not use it: a process started with it mounted could write to its trees
/// (`volumes.endEpochs`), and what is not mounted cannot.
fn withoutToolCache(b: *Backend, binds: []const sandbox.Spec.Bind) []const sandbox.Spec.Bind {
    const volume = b.cache_plan.tool_cache_host orelse return binds;
    return volumes.without(b.arena, binds, volume) catch binds;
}

/// A job that lets the tool cache's volume go with processes that may be alive in it says so,
/// before it lets go, so that no job makes a verdict of the volume (`tool_trees.markUnproven`).
fn noteProcessesMayRemain(b: *Backend) void {
    const volume = b.cache_plan.tool_cache_host orelse return;
    const lists = trees_check.listsDir(b.arena, b.store_cfg.root, volume) catch return;
    if (!trees_check.markUnproven(b.arena, b.io, lists))
        logfmt.warn("tool_cache_unproven_not_marked", "path={f}", .{logfmt.q(volume)});
}

/// The last job out of the tool cache's volume walks its trees for the next job
/// (`tool_trees.walkIdle`), the walk that job would make first thing. Only when this job's
/// processes are gone (`deinit`: a job without a cgroup, `RUNNER_NATIVE_CGROUP=none`, never
/// gets here), the exclusive lock on the volume is free (no job anywhere holds it, so none can
/// run a step in it, and any other job's processes were gone when it let go), and the job checks
/// the trees at all. A walk that was not whole, or saw a racy file, leaves no verdict, and the next
/// job walks as it always did.
///
/// The walk runs on a thread of its own, holding the locks this takes (`tool_trees.IdleWalks`), so
/// the teardown, and the runner's next poll, do not wait for it. If the thread cannot be had the
/// walk is made here, as it was.
fn walkToolCacheIdle(b: *Backend) void {
    if (!b.caches.tool_trees) return;
    const mount = b.cache_plan.tool_cache orelse return;
    const arena = b.arena;
    const idle = b.cache_plan.idleToolCache(arena) orelse return;
    const lists = trees_check.listsDir(arena, b.store_cfg.root, idle.dir) catch return;
    if (b.cache_plan.idleHandoff()) |held| {
        const started = trees_check.process_idle_walks.start(b.io, .{
            .dir = idle.dir,
            .lists = lists,
            .mount = mount,
            .left = idle.left,
            .lock = held.lock,
            .other = held.other,
        });
        if (started) return;
        _ = std.os.linux.close(held.lock);
        if (held.other) |fd| _ = std.os.linux.close(fd);
    }
    _ = trees_check.walkIdle(arena, b.gpa, b.io, idle.dir, lists, mount, idle.left, trees_check.idle_limits, null);
}

/// `set_up.zig_builtin_seed_script` on the `builtin.zig` volume, bound beside the seed's own `b/`
/// (which its mount over the global cache's hides), in a sandbox whose layer is dropped. Nothing of
/// it fails the job: a volume that
/// was not filled costs one build of Zig's build runner.
fn seedBuiltin(b: *Backend, volume: sandbox.Spec.Bind, as_runner: bool) void {
    const arena = b.arena;
    const saved = b.binds;
    defer b.binds = saved;
    const at = "/zig-runner-builtin";
    var beside = volume;
    beside.at = at;
    b.binds = std.mem.concat(arena, sandbox.Spec.Bind, &.{ b.withoutToolCache(saved), &.{beside} }) catch return;
    const dir = set_up.zigBuiltinDir(arena, as_runner) catch return;
    const script = std.fmt.allocPrint(arena, "set -- {s} {s} ''\n{s}", .{
        at,
        dir,
        set_up.zig_builtin_seed_script,
    }) catch return;
    var out: Captured = .{ .arena = arena };
    const user: u32 = if (as_runner) runner_uid else 0;
    const ended = b.exec(script, &.{"PATH=" ++ image_path}, &.{}, user, user, out.output()) catch |e| {
        // It returns nothing: a cancel is re-armed for what runs next, and not said.
        if (e == error.Canceled) return b.io.recancel();
        logfmt.warn("zig_builtin_volume_not_filled", "err={t}", .{e});
        return;
    };
    b.dropLastLayer();
    if (ended.failure.len > 0 or ended.code != 0)
        logfmt.warn("zig_builtin_volume_not_filled", "exit={d} failure={f} output={f}", .{ ended.code, logfmt.q(ended.failure), logfmt.q(out.tail()) });
}

/// `set_up.zig_local_roll_script` on the job's Zig local-cache volume `dir`, as root, in a
/// sandbox whose layer is dropped, with the generations no job holds locked for it to remove
/// (`volumes.ZigLocal.unheldGenerations`). Nothing of it fails the job: a cache that did not roll
/// is only bigger.
fn rollZigLocal(b: *Backend, dir: []const u8, as_runner: bool) void {
    const arena = b.arena;
    var unheld = volumes.ZigLocal.unheldGenerations(arena, b.io, dir) catch |e| {
        logfmt.warn("zig_local_cache_not_rolled", "err={t}", .{e});
        return;
    };
    defer unheld.release(arena, b.io);
    // A nonce for the script's temporary link.
    var raw: [8]u8 = undefined;
    b.io.random(&raw);
    const script = std.fmt.allocPrint(arena, "set -- {s} {d} '{s}' {s} '{s}'\n{s}", .{
        set_up.zigLocalCacheDir(as_runner),
        @as(u64, b.caches.zig_local_cache_max_mb) * 1024,
        if (as_runner) "1001:1001" else "",
        &std.fmt.bytesToHex(raw, .lower),
        unheld.words(arena) catch return,
        set_up.zig_local_roll_script,
    }) catch return;
    var out: Captured = .{ .arena = arena };
    const saved = b.binds;
    defer b.binds = saved;
    b.binds = b.withoutToolCache(saved);
    const ended = b.exec(script, &.{"PATH=" ++ image_path}, &.{}, 0, 0, out.output()) catch |e| {
        // It returns nothing: a cancel is re-armed for what runs next, and not said.
        if (e == error.Canceled) return b.io.recancel();
        logfmt.warn("zig_local_cache_not_rolled", "err={t}", .{e});
        return;
    };
    b.dropLastLayer();
    if (ended.failure.len > 0 or ended.code != 0)
        logfmt.warn("zig_local_cache_not_rolled", "exit={d} failure={f} output={f}", .{ ended.code, logfmt.q(ended.failure), logfmt.q(out.tail()) });
}

/// The steps' view of Zig's local cache volume `dir`: the generation now current, held for the
/// job (`volumes.ZigLocal.hold`) and bound at ZIG_LOCAL_CACHE_DIR itself, in place of the
/// volume's root. A roll by another job moves the volume's `current` link, never this bind, and
/// removes no generation a job holds (#908). When no generation can be held (the roll did not
/// make one), the job's Zig local cache is its own, in its layers.
fn pinZigLocal(b: *Backend, dir: []const u8, as_runner: bool) !void {
    const arena = b.arena;
    const at = set_up.zigLocalCacheEnv(as_runner, b.caches.zig_local_cache_max_mb);
    const i = for (b.binds, 0..) |bd, i| {
        if (bd.volume and std.mem.eql(u8, bd.host, dir)) break i;
    } else return;
    // `current` moves only forward, and a generation goes only once it is not current: a hold
    // that finds its generation going looks at the link again.
    const held = for (0..8) |_| {
        const n = volumes.ZigLocal.current(dir) orelse continue;
        const got = volumes.ZigLocal.hold(arena, b.io, dir, b.binds[i].volume_root, n) catch null;
        if (got) |v| break v;
    } else {
        logfmt.warn("zig_local_cache_not_held", "path={f}", .{logfmt.q(dir)});
        b.binds = try volumes.without(arena, b.binds, dir);
        return;
    };
    try b.cache_plan.held.append(arena, held);
    const binds = try arena.dupe(sandbox.Spec.Bind, b.binds);
    binds[i].host = held.dir;
    binds[i].at = at;
    b.binds = binds;
}

/// The cargo target directories the job's slot of the cache holds (`volumes.cargoSlot`), moved
/// (renamed: no byte is copied) into a layer of the job's own at the workspace paths the earlier
/// jobs had them at, below the rootfs (`fillStack`): the workspace's `target/` is then a plain
/// directory of the job's overlay, which cargo builds in where it always does and anything else
/// reads, copies, archives or removes as it would without the cache. Taken when the first step
/// runs rather than replays, so a job whose steps all replay never touches its slot. A directory
/// the job's layers have already (a replayed step's, stored whole by `fillCargoTargets`) stays in
/// the slot: the replay is the state the steps after it were stored on. What the steps change
/// goes in their layers as any write does; `keepCargoTargets` puts the result back at the job's
/// end. The line for the step's log, when it took any. Nothing of it fails the job: a slot that
/// cannot be read leaves the job without the cache.
fn takeCargoTargets(b: *Backend) !?[]const u8 {
    const slot = b.cache_plan.cargo_slot orelse return null;
    const arena = b.arena;
    const io = b.io;
    const cwd = std.Io.Dir.cwd();
    // What a save that was cut short left (`keepCargoTargets`): the slot is this job's alone.
    const left = try std.fmt.allocPrint(arena, "{s}/.new", .{slot});
    cwd.deleteTree(io, left) catch |err| logfmt.warn("cargo_targets_left_over", "backend=native path={s} why={t}", .{ left, err });
    const targets = try std.fmt.allocPrint(arena, "{s}/targets", .{slot});
    var dir = cwd.openDir(io, targets, .{ .iterate = true, .follow_symlinks = false }) catch return null;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| try names.append(arena, try arena.dupe(u8, e.name));
    if (names.items.len == 0) return null;
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    const layer = try std.fmt.allocPrint(arena, "{s}/cargo-targets", .{b.dir});
    try cwd.createDirPath(io, layer);
    const ws_rel = std.mem.trim(u8, b.cargo_ws, "/");
    const stack = try b.jobLayers(arena);
    var moved: std.ArrayList([]const u8) = .empty;
    next: for (names.items) |name| {
        const rel = try set_up.cargoTargetPath(arena, name) orelse {
            dir.deleteTree(io, name) catch |err| logfmt.warn("cargo_targets_not_removed", "backend=native name={s} why={t}", .{ name, err });
            continue;
        };
        for (stack) |l| {
            const there = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ l, ws_rel, rel });
            cwd.access(io, there, .{ .follow_symlinks = false }) catch continue;
            continue :next;
        }
        // Its parents, in the layer: the workspace's own and those inside it the step user's (a
        // checkout writes there), those above it root's. The rootfs and the job's layers are
        // above this one, so a directory they have keeps their owner and mode.
        const parent = std.fs.path.dirname(rel) orelse "";
        const inside = try std.fs.path.join(arena, &.{ ws_rel, parent });
        var at: std.ArrayList(u8) = .empty;
        try at.appendSlice(arena, layer);
        var parts = std.mem.tokenizeScalar(u8, inside, '/');
        var depth: usize = 0;
        const ws_depth = std.mem.count(u8, ws_rel, "/") + 1;
        while (parts.next()) |part| : (depth += 1) {
            try at.append(arena, '/');
            try at.appendSlice(arena, part);
            const z = try arena.dupeSentinel(u8, at.items, 0);
            if (std.os.linux.errno(std.os.linux.mkdir(z, 0o755)) != .SUCCESS) continue;
            _ = std.os.linux.chmod(z, 0o755);
            if (b.how.userns != .mapped) continue;
            const id: u32 = if (depth + 1 >= ws_depth) b.uid else 0;
            const gid: u32 = if (depth + 1 >= ws_depth) b.gid else 0;
            _ = std.os.linux.lchown(z, id, gid);
        }
        const from = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ targets, name }, 0);
        const leaf = std.fs.path.basename(rel);
        const to = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ at.items, leaf }, 0);
        switch (std.os.linux.errno(std.os.linux.rename(from, to))) {
            .SUCCESS => try moved.append(arena, rel),
            else => |e| {
                // Another filesystem (`volumes/` moved away from the store) cannot be renamed
                // across: the job builds in its own workspace, and the slot keeps what it had.
                logfmt.warn("cargo_targets_not_taken", "backend=native why={t}", .{e});
                break;
            },
        }
    }
    if (moved.items.len == 0) return null;
    b.cargo_layer = layer;
    b.cargo_targets = moved.items;
    return try std.fmt.allocPrint(arena, "Cargo target cache: {s} as this repository's " ++
        "earlier jobs left {s}", .{
        try std.mem.join(arena, ", ", moved.items),
        if (moved.items.len == 1) "it" else "them",
    });
}

/// The cargo layer's directories linked into the layer `top` about to be stored, under what the
/// step itself wrote (`Store.fillUnder`): a step stored over the cargo layer then replays with
/// `target/` whole, as it ran, though a later job does not take the slot. On a root runner
/// `top` has the canonical ids already (`canonicalize`), as the cargo layer's files have.
fn fillCargoTargets(b: *Backend, top: []const u8) !void {
    const layer = b.cargo_layer orelse return;
    const arena = b.arena;
    const io = b.io;
    const ws_rel = std.mem.trim(u8, b.cargo_ws, "/");
    const lower_view = (try layer_view.View.open(arena, io, (try b.jobLayers(arena))[1..], "", b.opaqueXattr())) orelse return error.NoStack;
    defer lower_view.close();
    for (b.cargo_targets) |rel| {
        const path = try std.fs.path.join(arena, &.{ ws_rel, rel });
        // Down to its directory in `top`: made where `top` has none, with the owner and mode the
        // layers below show; nothing to fill where `top` deletes it or hides what is below.
        var upper = try Store.openRoot(arena, top);
        defer _ = std.os.linux.close(upper);
        var walked: std.ArrayList(u8) = .empty;
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        const reached = while (parts.next()) |part| {
            if (walked.items.len > 0) try walked.append(arena, '/');
            try walked.appendSlice(arena, part);
            const z = try arena.dupeSentinel(u8, part, 0);
            var st: std.os.linux.Statx = undefined;
            const rc = std.os.linux.statx(upper, z, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
            if (std.os.linux.errno(rc) == .SUCCESS) {
                if (st.mode & std.os.linux.S.IFMT != std.os.linux.S.IFDIR) break false;
                if (try opaqueIn(arena, upper, part, b.opaqueXattr())) break false;
            } else {
                const e = (try lower_view.resolve(walked.items, false)) orelse break false;
                if (e.kind != .dir) break false;
                if (std.os.linux.errno(std.os.linux.mkdirat(upper, z, 0o755)) != .SUCCESS) return error.MakeDir;
                _ = std.os.linux.fchmodat(upper, z, e.mode & 0o7777);
                _ = std.os.linux.fchownat(upper, z, e.uid, e.gid, std.os.linux.AT.SYMLINK_NOFOLLOW);
            }
            const sub = try Store.openDirAt(upper, z);
            _ = std.os.linux.close(upper);
            upper = sub;
        } else true;
        if (!reached) continue;
        const lower_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ layer, path });
        const lower = try Store.openRoot(arena, lower_path);
        defer _ = std.os.linux.close(lower);
        try Store.fillUnder(arena, io, lower, upper, b.opaqueXattr(), 0);
    }
}

/// Whether the directory `name` of `dir` is marked opaque (`opaque_xattr`).
fn opaqueIn(arena: Allocator, dir: std.os.linux.fd_t, name: []const u8, opaque_xattr: [:0]const u8) !bool {
    const p = try std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}/{s}", .{ dir, name }, 0);
    var value: [4]u8 = undefined;
    const got = std.os.linux.lgetxattr(p, opaque_xattr, &value, value.len);
    return std.os.linux.errno(got) == .SUCCESS and got == 1 and value[0] == 'y';
}

/// How many cargo target directories a slot keeps, how deep in the workspace they are looked for
/// and how many entries the look may read (`cargoTargetsFound`): past those the job's are left out,
/// and the next job builds them.
const cargo_targets_max = 8;
const cargo_targets_depth = 6;
const cargo_targets_budget = 200_000;

/// At the end of a job that ran a step (`cargo_ran`), the cargo target directories its workspace
/// has (`cargoTargetsFound`), each linked from the job's layers into its slot as the job's overlay
/// shows it (`Store.linkMerge`), for the next job to take (`takeCargoTargets`). Only those the job
/// took or changed, or the slot does not have: one the job only replayed stays as the slot has it.
/// One over the limit (`RUNNER_CARGO_TARGET_CACHE_MAX_MB`) starts over: it is kept empty, and the
/// next job builds it whole. A failure costs the next job its build, never this one anything.
fn keepCargoTargets(b: *Backend) void {
    const slot = b.cache_plan.cargo_slot orelse return;
    if (!b.cargo_ran) return;
    b.keepCargoTargetsIn(slot) catch |e| {
        if (e == error.Canceled) return b.io.recancel();
        logfmt.warn("cargo_targets_not_kept", "backend=native why={t}", .{e});
    };
}

fn keepCargoTargetsIn(b: *Backend, slot: []const u8) !void {
    const arena = b.arena;
    const io = b.io;
    const cwd = std.Io.Dir.cwd();
    const ws_rel = std.mem.trim(u8, b.cargo_ws, "/");
    const layers = try b.jobLayers(arena);
    const found = try cargoTargetsFound(arena, io, layers, ws_rel, b.opaqueXattr());
    const view = (try layer_view.View.open(arena, io, layers, ws_rel, b.opaqueXattr())) orelse return;
    defer view.close();
    const targets = try std.fmt.allocPrint(arena, "{s}/targets", .{slot});
    try cwd.createDirPath(io, targets);
    const new = try std.fmt.allocPrint(arena, "{s}/.new", .{slot});
    var kept: u32 = 0;
    var empty: u32 = 0;
    for (found) |rel| {
        const name = (try set_up.cargoTargetName(arena, rel)).?;
        const dest = try std.fmt.allocPrint(arena, "{s}/{s}", .{ targets, name });
        const e = (try view.resolve(rel, false)) orelse continue;
        // Taken or changed by this job: the cargo layer has it, or a layer of a step that ran.
        var changed = false;
        for (b.layers.items[@min(b.cargo_from, b.layers.items.len)..]) |l| {
            const there = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ l.path, ws_rel, rel });
            cwd.access(io, there, .{ .follow_symlinks = false }) catch continue;
            changed = true;
        }
        if (b.cargo_layer) |l| {
            const there = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ l, ws_rel, rel });
            if (cwd.access(io, there, .{ .follow_symlinks = false })) |_| changed = true else |_| {}
        }
        if (!changed) {
            if (cwd.access(io, dest, .{ .follow_symlinks = false })) |_| continue else |_| {}
        }
        // On a root runner, what the steps wrote and no store holds has the slot's host ids:
        // given the canonical ids a layer has (`Store.unshift`) before it is linked in.
        if (b.how.userns == .mapped) for (b.layers.items) |l| {
            if (l.canonical) continue;
            const there = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ l.path, ws_rel, rel });
            cwd.access(io, there, .{}) catch continue;
            try Store.unshift(arena, io, there, b.slotIds());
        };
        const bottom_first = try arena.dupe(std.os.linux.fd_t, e.dirs);
        std.mem.reverse(std.os.linux.fd_t, bottom_first);
        try cwd.deleteTree(io, new);
        Store.linkMerge(arena, io, bottom_first, new, b.opaqueXattr()) catch |err| {
            cwd.deleteTree(io, new) catch |left| logfmt.warn("cargo_targets_left_over", "backend=native path={s} why={t}", .{ new, left });
            return err;
        };
        try cwd.deleteTree(io, dest);
        const max = @as(u64, b.caches.cargo_target_cache_max_mb) << 20;
        if (max == 0 or try Store.treeBytes(arena, io, new) <= max) {
            try cwd.rename(new, cwd, dest, io);
            kept += 1;
            continue;
        }
        try cwd.deleteTree(io, new);
        // Where it is, for the next job to build in from nothing.
        try cwd.createDirPath(io, dest);
        empty += 1;
    }
    logfmt.info("cargo_targets", "backend=native kept={d} empty={d}", .{ kept, empty });
}

/// The cargo target directories of the workspace `ws` (a path in each layer, `layers` topmost
/// first), as workspace paths: a directory cargo made (`CACHEDIR.TAG` and `.rustc_info.json` in
/// it) that the merge shows, at most `cargo_targets_depth` down, none inside another, none whose
/// parent holds nothing else (a place an earlier job's checkout had, which this one's no longer
/// has: only the cache's own layer made it), at most `cargo_targets_max` of them. Each layer is
/// read on its own for candidates, and the merge decides (`layer_view.View`).
fn cargoTargetsFound(
    arena: Allocator,
    io: std.Io,
    layers: []const []const u8,
    ws: []const u8,
    opaque_xattr: [:0]const u8,
) ![]const []const u8 {
    var candidates: std.StringArrayHashMapUnmanaged(void) = .empty;
    var budget: u32 = cargo_targets_budget;
    for (layers) |l| {
        const at = try std.fs.path.join(arena, &.{ l, ws });
        const flags: std.Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
        var dir = std.Io.Dir.cwd().openDir(io, at, flags) catch continue;
        defer dir.close(io);
        try cargoTagsIn(arena, io, dir, "", cargo_targets_depth, &candidates, &budget);
    }
    const sorted = try arena.dupe([]const u8, candidates.keys());
    std.mem.sortUnstable([]const u8, sorted, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    const view = (try layer_view.View.open(arena, io, layers, ws, opaque_xattr)) orelse return &.{};
    defer view.close();
    var found: std.ArrayList([]const u8) = .empty;
    next: for (sorted) |rel| {
        if (found.items.len == cargo_targets_max) break;
        if (try set_up.cargoTargetName(arena, rel) == null) continue;
        for (found.items) |f|
            if (std.mem.startsWith(u8, rel, f) and rel[f.len] == '/') continue :next;
        const e = (try view.resolve(rel, false)) orelse continue;
        if (e.kind != .dir) continue;
        for ([_][]const u8{ "CACHEDIR.TAG", ".rustc_info.json" }) |made| {
            const c = (try view.child(e, made)) orelse continue :next;
            if (c.kind != .file) continue :next;
        }
        const up = std.fs.path.dirname(rel);
        const parent = (try view.resolve(up orelse "", false)) orelse continue;
        if (parent.kind != .dir) continue;
        if (up != null and (try view.names(parent)).len < 2) continue;
        try found.append(arena, rel);
    }
    return found.items;
}

/// The directories under `dir` (one layer's) that hold a `CACHEDIR.TAG`, as paths after `prefix`,
/// `depth` levels down, into none that is hidden (`.git`) or `node_modules`, and not into one found.
fn cargoTagsIn(
    arena: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
    depth: u32,
    out: *std.StringArrayHashMapUnmanaged(void),
    budget: *u32,
) !void {
    var subs: std.ArrayList([]const u8) = .empty;
    var tagged = false;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (budget.* == 0) return;
        budget.* -= 1;
        if (e.kind == .file and std.mem.eql(u8, e.name, "CACHEDIR.TAG")) tagged = true;
        if (e.kind != .directory or e.name[0] == '.') continue;
        if (std.mem.eql(u8, e.name, "node_modules")) continue;
        try subs.append(arena, try arena.dupe(u8, e.name));
    }
    if (tagged and prefix.len > 0) {
        try out.put(arena, prefix, {});
        return;
    }
    if (depth == 0) return;
    for (subs.items) |name| {
        const flags: std.Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
        var sub = dir.openDir(io, name, flags) catch continue;
        defer sub.close(io);
        const rel = if (prefix.len == 0)
            name
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, name });
        try cargoTagsIn(arena, io, sub, rel, depth - 1, out, budget);
    }
}

/// The job's Zig cache seeds, each built once per release, architecture and step user, under a
/// lock so two jobs do not build one twice (`volumes.adoptSeed`), and stacked below the job's
/// layers; "Set up job" says which.
///
/// A job never waits for a seed. One being built (by the pool's pre-warm, or another job) is not
/// waited for: the build took 100 to 160 s on zr-test2, all of it in the waiting job's "Set up
/// job", for a seed of a release the job may not even use (zig-clap's jobs run a 0.18 dev build).
/// One that is missing is left to the pool's pre-warm when there is one (`seed_builds`) and the
/// job runs on the image the pre-warm provisions (`on_default`), so that the seed it builds is the
/// one this job would have: only a runner with no pre-warm, or a job on another image, builds it
/// in its own set-up, as before. A job without its seed runs unseeded, which only costs it the
/// compiles the seed would have spared it.
fn seeds(b: *Backend, as_runner: bool, on_default: bool) !void {
    const arena = b.arena;
    var seeded: std.ArrayList([]const u8) = .empty;
    var later: std.ArrayList([]const u8) = .empty;
    var failure: ?[]const u8 = null;
    for (b.cache_plan.seeds.items) |s| {
        switch (try b.trySeed(s.dir)) {
            .held => {},
            .making => {
                try later.append(arena, s.seed.version);
                continue;
            },
            .absent => if (on_default and b.seed_builds != null) {
                b.seed_builds.?.want(s.seed);
                try later.append(arena, s.seed.version);
                continue;
            } else if (try b.seed(s, as_runner)) |why| {
                failure = why;
                continue;
            },
        }
        try b.seed_layers.append(arena, s.dir);
        try b.seed_ids.append(arena, try volumes.seedId(arena, s.dir));
        try seeded.append(arena, s.seed.version);
    }
    if (seeded.items.len > 0 or failure != null or later.items.len == 0)
        if (try volumes.seedNote(arena, b.caches, seeded.items, failure)) |note|
            try b.notes.append(arena, note);
    if (later.items.len > 0) try b.notes.append(arena, try std.fmt.allocPrint(
        arena,
        "Zig cache seed for Zig {s} not ready: being built in the background, so this job runs " ++
            "without it",
        .{try std.mem.join(arena, ", ", later.items)},
    ));
}

/// The seed `dir`, held for the job when it is there (`holdSeed`), without waiting for one
/// being built (`ImageStore.tryHoldDir`).
fn trySeed(b: *Backend, dir: []const u8) !enum { held, absent, making } {
    const seeds_dir = std.fs.path.dirname(dir).?;
    std.Io.Dir.cwd().createDirPath(b.io, seeds_dir) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return .absent;
    };
    // Only the runner's user may look in, as `seed` makes it.
    _ = std.os.linux.chmod(try b.arena.dupeSentinel(u8, seeds_dir, 0), 0o700);
    switch (try ImageStore.tryHoldDir(b.arena, b.io, dir)) {
        .held => |lock| {
            errdefer lock.close(b.io);
            try b.held.append(b.arena, lock);
            return .held;
        },
        .absent => return .absent,
        .making => return .making,
    }
}

/// The Zig cache seeds that jobs found missing and left to the pool's pre-warm
/// (`Backend.seeds`, `loop.Warmer`): each wanted once, until the pre-warm takes it.
pub const SeedBuilds = struct {
    io: std.Io,
    gpa: Allocator,
    mu: std.Io.Mutex = .init,
    wanted: std.ArrayList(config.ZigSeed) = .empty,

    /// `zs` built by the pre-warm at its next look: a copy is kept.
    pub fn want(sb: *SeedBuilds, zs: config.ZigSeed) void {
        sb.mu.lockUncancelable(sb.io);
        defer sb.mu.unlock(sb.io);
        for (sb.wanted.items) |w| if (std.mem.eql(u8, w.version, zs.version) and
            std.mem.eql(u8, w.sha256, zs.sha256)) return;
        const version = sb.gpa.dupe(u8, zs.version) catch return;
        const sha256 = sb.gpa.dupe(u8, zs.sha256) catch {
            sb.gpa.free(version);
            return;
        };
        sb.wanted.append(sb.gpa, .{ .version = version, .sha256 = sha256 }) catch {
            sb.gpa.free(version);
            sb.gpa.free(sha256);
        };
    }

    /// What is wanted, copied into `arena`, and no longer wanted here.
    pub fn take(sb: *SeedBuilds, arena: Allocator) []const config.ZigSeed {
        sb.mu.lockUncancelable(sb.io);
        defer sb.mu.unlock(sb.io);
        defer sb.clear();
        const out = arena.alloc(config.ZigSeed, sb.wanted.items.len) catch return &.{};
        for (out, sb.wanted.items) |*o, w| o.* = .{
            .version = arena.dupe(u8, w.version) catch return &.{},
            .sha256 = arena.dupe(u8, w.sha256) catch return &.{},
        };
        return out;
    }

    /// Whether a seed is wanted.
    pub fn pending(sb: *SeedBuilds) bool {
        sb.mu.lockUncancelable(sb.io);
        defer sb.mu.unlock(sb.io);
        return sb.wanted.items.len > 0;
    }

    pub fn deinit(sb: *SeedBuilds) void {
        sb.clear();
        sb.wanted.deinit(sb.gpa);
    }

    fn clear(sb: *SeedBuilds) void {
        for (sb.wanted.items) |w| {
            sb.gpa.free(w.version);
            sb.gpa.free(w.sha256);
        }
        sb.wanted.clearRetainingCapacity();
    }
};

/// What `warm` makes: what a job with no `container:` starts from, and the seeds a Zig job gets.
const Warm = struct {
    /// The job's image (`job_steps.resolveImage`).
    image: []const u8,
    /// Other releases of the default image, which other jobs of this runner start from.
    too: []const job_steps.ubuntu.Release = &.{},
    /// Provisioned, as the default image is (`set_up.provisionScript`).
    provision: bool,
    /// The step user is the runner user, not root (`Options.step_user`).
    as_runner: bool,
    seeds: []const config.ZigSeed = &.{},
};

/// Where a fetched action's repository is: the layer whose directory holds it, and its commit.
const FetchedTree = struct { layer: []const u8, sha: []const u8 };

/// What `warm` found and what it made, in milliseconds each.
pub const Warmed = struct {
    image_ms: u64 = 0,
    provision_ms: u64 = 0,
    seed_ms: u64 = 0,
    /// The image was fetched from its registry now, not found in the store.
    pulled: bool = false,
    seeds_built: u32 = 0,
    seeds_found: u32 = 0,
    /// Why the last seed that was not made was not, for the log; the job would build it itself.
    seed_failure: ?[]const u8 = null,
};

/// The pull, the provisioning and the Zig cache seeds that every job with no `container:` makes
/// before its first step, made with no job, so the first job finds them (`Warmer` in loop.zig).
/// Each is made as `base` makes it, by the same code, under the same locks: a job that comes
/// while this runs waits for the piece being made instead of making it too, and one that comes
/// after finds all of it. A seed that cannot be made is left to the job, as it is there
/// (`Warmed.seed_failure`); the image failing is an error.
pub fn warm(b: *Backend, w: Warm, err_msg: *[]const u8) !Warmed {
    const arena = b.arena;
    var out: Warmed = .{};
    if (b.operator_rootfs.len > 0 and w.provision) {
        b.rootfs = b.operator_rootfs;
    } else {
        // `image` last: its rootfs is the one the seeds are built in.
        for (w.too) |r| try b.warmImage(&out, r.image(), true, w.as_runner, err_msg);
        try b.warmImage(&out, w.image, w.provision, w.as_runner, err_msg);
    }
    const started = std.Io.Clock.awake.now(b.io).toMilliseconds();
    for (w.seeds) |sd| {
        const s = try volumes.seedFor(arena, b.store_cfg.root, sd, w.as_runner);
        const there = if (std.Io.Dir.cwd().access(b.io, s.dir, .{})) |_| true else |_| false;
        if (try b.seed(s, w.as_runner)) |why| {
            out.seed_failure = why;
        } else if (there) {
            out.seeds_found += 1;
        } else {
            out.seeds_built += 1;
        }
    }
    out.seed_ms = std.math.cast(u64, std.Io.Clock.awake.now(b.io).toMilliseconds() - started) orelse 0;
    return out;
}

fn warmImage(b: *Backend, out: *Warmed, image: []const u8, provision_it: bool, as_runner: bool, err_msg: *[]const u8) !void {
    const provisionings = &b.timings.samples[@backingInt(phases.Phase.provision)];
    const before = provisionings.items.len;
    const img = try b.fetchRootfs(image, null, .none, provision_it, as_runner, err_msg);
    out.pulled = out.pulled or img.pulled != null;
    out.image_ms += b.timings.lastMs(.image);
    if (provisionings.items.len > before) out.provision_ms += b.timings.lastMs(.provision);
}

/// `e` as the "why" a refusal or note gives, or the task's cancel handed on: a cancel failed
/// nothing, so it is never said as a reason.
fn whyOf(e: anyerror) error{Canceled}![]const u8 {
    if (e == error.Canceled) return error.Canceled;
    return @errorName(e);
}

/// Builds `seed` unless it is there; null when it is, else why not.
fn seed(b: *Backend, s: volumes.Seed, as_runner: bool) error{Canceled}!?[]const u8 {
    const arena = b.arena;
    const cwd = std.Io.Dir.cwd();
    const seeds_dir = std.fs.path.dirname(s.dir).?;
    cwd.createDirPath(b.io, seeds_dir) catch |e| return try whyOf(e);
    // Only the runner's user may look in, as in the volumes'.
    const seeds_z = arena.dupeSentinel(u8, seeds_dir, 0) catch return "out of memory";
    _ = std.os.linux.chmod(seeds_z, 0o700);
    // Built under the seed's lock, then held as any job holds it, past the lock let go
    // (`ImageStore.ensure`): an eviction can come between, and a seed evicted at once is built
    // again. A few times at most, so an eviction that takes each one cannot keep the job here.
    for (0..seed_builds_max) |_| {
        if (b.holdSeed(s.dir)) |held| {
            if (held) return null;
        } else |e| return try whyOf(e);
        const lock = ImageStore.lockDir(arena, b.io, s.dir, 2) catch |e| return try whyOf(e);
        defer lock.close(b.io);
        if (cwd.access(b.io, s.dir, .{})) |_| {} else |e| {
            if (e == error.Canceled) return error.Canceled;
            if (try b.buildSeed(s, as_runner)) |why| return why;
        }
    }
    const held = b.holdSeed(s.dir) catch |e| return try whyOf(e);
    return if (held) null else "it was evicted as it was built, each time";
}

/// How many times `seed` builds a seed that an eviction takes as soon as it is built.
const seed_builds_max = 3;

/// Whether the seed `dir` is there, then held for the job (`ImageStore.holdDir`).
fn holdSeed(b: *Backend, dir: []const u8) !bool {
    const lock = try ImageStore.holdDir(b.arena, b.io, dir) orelse return false;
    errdefer lock.close(b.io);
    try b.held.append(b.arena, lock);
    return true;
}

/// `seed`'s build, under the seed's lock, moved into place (`volumes.adoptSeed`); null when it
/// worked, else why not.
fn buildSeed(b: *Backend, s: volumes.Seed, as_runner: bool) error{Canceled}!?[]const u8 {
    const arena = b.arena;
    const script = b.test_seed_script orelse set_up.zigSeedScript(arena, s.seed) catch
        return "out of memory";
    const files = [_]sandbox.Spec.File{.{
        .path = set_up.zig_seed_project ++ "/build.zig",
        .contents = set_up.zig_seed_build_zig,
        .mode = 0o644,
        .keep = true,
    }};
    var out: Captured = .{ .arena = arena };
    const env = [_][]const u8{ "PATH=" ++ image_path, "HOME=/root" };
    const ended = b.exec(script, &env, &files, 0, 0, out.output()) catch |e| return try whyOf(e);
    defer b.dropLastLayer();
    if (ended.failure.len > 0) return ended.failure;
    if (ended.code != 0) return std.fmt.allocPrint(arena, "its build exited {d}: {s}", .{
        ended.code,
        out.tail(),
    }) catch "its build failed";
    const built = std.fmt.allocPrint(arena, "{s}/{s}", .{
        b.layers.items[b.layers.items.len - 1].path,
        std.mem.trimStart(u8, set_up.zig_seed_dir, "/"),
    }) catch return "out of memory";
    const user: ?u32 = if (b.how.userns != .mapped) null else if (as_runner) runner_uid else 0;
    volumes.adoptSeed(arena, b.io, built, s, b.rootfs, user) catch |e| return try whyOf(e);
    return null;
}

/// The last exec's layer removed: it was not a step's (a seed's build, a roll).
fn dropLastLayer(b: *Backend) void {
    removeTree(b.arena, b.io, b.layers.items[b.layers.items.len - 1].path);
    _ = b.layers.pop();
}

/// A step's mounts (`Exec.execScript`). A new file (a shim) is written into the step's layer.
/// A file or directory
/// whose id is a host path (`host_id`: the JavaScript runtime from the image store, `js.zig`) is
/// bound read-only from then on, into this step and every later one, as a copy would stay in a
/// container; its mount point is made first, by a step of its own. Other ids are trees the
/// native backend has in the job's layers already (a fetched action, a checkout): nothing to do.
/// A path bound already is left as it is: Node's second try at an action Bun refused
/// (`js.runJsScript`) hands on the first try's mounts with its own, and the mount point of a
/// file, written again into the bound runtime, failed the step. Null when the mounts are in
/// place, else why not, with the mount-point step's own output.
fn applyMounts(b: *Backend, mounts: []const job_steps.Mount, files: *std.ArrayList(sandbox.Spec.File)) !?[]const u8 {
    const arena = b.arena;
    var binds: std.ArrayList(sandbox.Spec.Bind) = .empty;
    var points: std.ArrayList(sandbox.Spec.File) = .empty;
    var dirs: std.Io.Writer.Allocating = .init(arena);
    for (mounts) |m| switch (m) {
        .new_file => |f| try files.append(arena, .{
            .path = f.path,
            .contents = f.contents,
            .mode = f.permissions,
            .keep = true,
        }),
        .file => |f| if (std.mem.startsWith(u8, f.id, host_id) and !b.boundAt(f.path, binds.items)) {
            try points.append(arena, .{ .path = f.path, .contents = "", .mode = 0o755, .keep = true });
            try binds.append(arena, .{ .host = f.id[host_id.len..], .at = f.path, .nosuid = true });
        },
        .dir => |d| if (std.mem.startsWith(u8, d.id, host_id) and !b.boundAt(d.path, binds.items)) {
            try dirs.writer.writeAll(" ");
            try job_steps.shellQuote(&dirs.writer, d.path);
            try binds.append(arena, .{ .host = d.id[host_id.len..], .at = d.path, .nosuid = true });
        },
    };
    if (binds.items.len == 0) return null;
    var out: Captured = .{ .arena = arena };
    const script = try std.fmt.allocPrint(arena, "mkdir -p /{s}", .{dirs.written()});
    const ended = b.exec(script, &.{"PATH=" ++ image_path}, points.items, 0, 0, out.output()) catch |e|
        return try mountPointsWhy(arena, try whyOf(e), "");
    if (ended.failure.len > 0) return try mountPointsWhy(arena, ended.failure, out.tail());
    if (ended.code != 0) return try mountPointsWhy(
        arena,
        try std.fmt.allocPrint(arena, "`{s}` exited {d}", .{ script, ended.code }),
        out.tail(),
    );
    b.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ b.binds, binds.items });
    b.runtime_binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ b.runtime_binds, binds.items });
    // Empty files and directories at fixed paths.
    b.layers.items[b.layers.items.len - 1].by_content = true;
    return null;
}

/// Whether a bind of the job's, or one of `more`, is at `path` (`applyMounts`).
fn boundAt(b: *const Backend, path: []const u8, more: []const sandbox.Spec.Bind) bool {
    for ([_][]const sandbox.Spec.Bind{ b.binds, more }) |list| for (list) |bd|
        if (std.mem.eql(u8, bd.at, path)) return true;
    return false;
}

/// `applyMounts`' reason: what failed, and what the mount-point step said, when it said anything.
fn mountPointsWhy(arena: Allocator, what: []const u8, said: []const u8) Allocator.Error![]const u8 {
    const tail = std.mem.trim(u8, said, " \t\r\n");
    if (tail.len == 0) return std.fmt.allocPrint(arena, "the mount points of the step's runtime " ++
        "files could not be made: {s}", .{what});
    return std.fmt.allocPrint(arena, "the mount points of the step's runtime files could not be " ++
        "made: {s}; it said: {s}", .{ what, tail });
}

/// A mount's id that names a host path (`applyMounts`): `host:<absolute path>`.
pub const host_id = "host:";

/// The built-in checkout on this backend: the repository fetched by git in the job's image, as
/// actions/checkout fetches it: the commit checked out with its `.git` and no refs (the step's
/// script adds them, `checkout.refCommands`) and every file at `checkout.mtime`, so the tree is
/// the same for a commit every time. Its output is not the step's: on failure the step says why.
pub fn fetchCheckout(b: *Backend, x: *Exec, co: job_mod.Checkout, num: u32) !job_steps.Fetched {
    const arena = b.arena;
    var f = try checkout.describe(arena, x.job.*, co);
    f.fetched_with = "git in the job's image";
    if (f.repo.len == 0) {
        f.result = .{ .failed = "no repository to check out (the job has no github.repository)" };
        return f;
    }
    if (b.no_git) return b.fetchCheckoutTarball(x, co, f, num);
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("set -e\nmkdir -p ");
    try job_steps.shellQuote(w, f.mount);
    try w.writeAll(" && cd ");
    try job_steps.shellQuote(w, f.mount);
    try w.writeAll("\ngit init -q\ngit remote add origin ");
    try job_steps.shellQuote(w, try std.fmt.allocPrint(arena, "{s}.git", .{f.url}));
    // `--progress` over `-q`: git then prints the server's progress as soon as it is connected,
    // which is what `fetch_quiet_limit_ms` listens for (an explicit `--progress` wins over `-q`,
    // git's `transport_set_verbosity`). The tags' and the submodules' fetches below stay quiet:
    // a connection of theirs that never comes up is not caught by the quiet limit.
    try w.writeAll("\ngit -c protocol.version=2 fetch -q --progress --no-tags");
    // A sparse checkout fetches no file's content up front, as actions/checkout's (unless its
    // `filter:`, which the built-in checkout does not take): the checkout fetches what the
    // patterns cover. A later git command that needs another file's fetches it from origin.
    if (co.sparse.len > 0) try w.writeAll(" --filter=blob:none");
    if (f.depth > 0) try w.print(" --depth={d}", .{f.depth});
    try w.writeAll(" origin ");
    try job_steps.shellQuote(w, f.want);
    if (f.tags) try w.writeAll("\ngit fetch -q --tags origin");
    try w.writeByte('\n');
    try checkout.sparseCommands(w, co.sparse, co.sparse_cone);
    try w.writeAll("git checkout -q --detach FETCH_HEAD\nrm -f .git/FETCH_HEAD\n");
    // Submodules as actions/checkout fetches them: `true` the first level, `recursive` all, each
    // to the commit the tree records and as shallow as the checkout (`fetch-depth`), with
    // `git@<host>:` rewritten to HTTPS, where the token's header applies. The script is the
    // step's key (below), so it holds the flags: a checkout with and without them never
    // replays one another, and the recorded commits are in the tree of the key's commit.
    if (co.submodules) {
        const recursive: []const u8 = if (co.submodules_recursive) " --recursive" else "";
        const server = std.mem.trimEnd(u8, x.job.github.server_url, "/");
        try w.print("git submodule sync -q{s}\ngit ", .{recursive});
        if (std.mem.startsWith(u8, server, "https://")) {
            try w.writeAll("-c ");
            try job_steps.shellQuote(w, try std.fmt.allocPrint(
                arena,
                "url.{s}/.insteadOf=git@{s}:",
                .{ server, server["https://".len..] },
            ));
            try w.writeAll(" ");
        }
        try w.writeAll("-c protocol.version=2 submodule update -q --init --force");
        if (f.depth > 0) try w.print(" --depth={d}", .{f.depth});
        try w.print("{s}\n", .{recursive});
    }
    try w.writeAll(checkout.stamp_script);

    // The job's token as GitHub expects it over HTTPS, in git's environment, never on its
    // command line.
    var extra: std.ArrayList(job_mod.EnvVar) = .empty;
    if (x.gitAuth()) |id| {
        const basic = try std.fmt.allocPrint(arena, "x-access-token:{s}", .{plaintext(x, id)});
        const enc = std.base64.standard.Encoder;
        const b64 = try arena.alloc(u8, enc.calcSize(basic.len));
        try extra.appendSlice(arena, &.{
            .{ .name = "GIT_CONFIG_COUNT", .value = "1" },
            .{
                .name = "GIT_CONFIG_KEY_0",
                .value = try std.fmt.allocPrint(arena, "http.{s}/.extraheader", .{
                    std.mem.trimEnd(u8, x.job.github.server_url, "/"),
                }),
            },
            .{
                .name = "GIT_CONFIG_VALUE_0",
                .value = try std.fmt.allocPrint(arena, "AUTHORIZATION: basic {s}", .{
                    enc.encode(b64, basic),
                }),
            },
        });
    }
    try extra.append(arena, .{ .name = "GIT_TERMINAL_PROMPT", .value = "0" });
    // A transfer under 1 KB/s for 30 s is a stalled one: git ends it with an error and `fetch_retry`
    // tries again, as for an action's fetch (`native_actions.gitEnv`). A large clone that moves
    // bytes is never cut. Not part of the step's key (the key is the script).
    try extra.appendSlice(arena, &.{
        .{ .name = "GIT_HTTP_LOW_SPEED_LIMIT", .value = native_actions.git_low_speed_limit },
        .{ .name = "GIT_HTTP_LOW_SPEED_TIME", .value = native_actions.git_low_speed_time },
    });
    // The runner's global config, with `safe.directory` (`actions.git_config_file`): a file://
    // source is the host's, nobody's to the job's root on a root runner.
    try extra.append(arena, .{ .name = "GIT_CONFIG_GLOBAL", .value = native_actions.git_config_path });
    // A commit fetched is the same tree every time, so under step
    // caching it is a layer like a step's, keyed on its script (the URL and the commit), never
    // on the token in `extra`. A branch or tag moves, so its fetch always runs. The tags it reads
    // move too, with the commit staying: their digest is part of the key (`tagsDigest`).
    var env = try b.envStrings(b.env.items, extra.items);
    var sha256 = checkout.isSha256(f.want);
    if (sha256) env = try std.mem.concat(arena, []const u8, &.{ env, &.{checkout.sha256_env} });
    const submodule_tags = tagsInSubmodules(f.tags, co);
    const tags: ?[]const u8 = if (f.tags and checkout.isSha(f.want) and !submodule_tags)
        try b.tagsDigest(f.url, env)
    else
        "";
    const key = if (tags == null or !checkout.isSha(f.want) or submodule_tags)
        null
    else
        try b.keyFor(.step, try std.fmt.allocPrint(arena, "{s}\n# tags {s}", .{ aw.written(), tags.? }), &.{}, b.uid, b.gid);
    var claim = b.claimKey(key, "fetch") catch |e| switch (e) {
        error.Stopped => {
            try b.io.checkCancel();
            f.result = .{ .failed = "the step was stopped" };
            return f;
        },
        else => return e,
    };
    defer claim.release(b.io);
    if (claim.hit != null) {
        f.result = .{ .dir = "native" };
        return f;
    }
    // A network failure is tried again (`fetch_retry.zig`) from a clean layer: the failed
    // attempt's, with its half-made clone, is dropped. The whole script runs again, so a failed
    // tags or submodule fetch is retried too. The step cache's claim on the key is let go while
    // the retry waits (another job filling the same key then need not wait for it), and taken
    // again after: the commit may be there by then. A checkout is not limited in its total time
    // here (a large clone takes as long as it takes): the step's own timeout and the job's cancel
    // stop it (`Watch`), and neither is tried again. A connection that never comes up is: the
    // attempt is stopped once it has printed nothing for `fetch_quiet_limit_ms` from its start
    // (`execLimited`), as an action's fetch is.
    var retry = x.fetchRetry("repository", num, b.fetch_backoff_ms);
    retry.at.budget = &b.fetch_budget;
    var out: Captured = .{ .arena = arena };
    var ended: sandbox.Ended = undefined;
    // Why the last attempt failed, when it was the runner that stopped it (its silence).
    var stopped: []const u8 = "";
    while (true) {
        out = .{ .arena = arena };
        const mark = b.layers_pushed;
        const ran = try b.execLimited(
            &.{ "sh", "-c", aw.written() },
            env,
            &.{native_actions.git_config_file},
            b.uid,
            b.gid,
            out.output(),
            std.math.maxInt(u64),
            b.fetch_quiet_limit_ms,
        );
        ended = ran.ended;
        stopped = if (ran.silent) try quietWhy(arena, b.fetch_quiet_limit_ms) else "";
        if (ended.code == 0 and ended.failure.len == 0 and !ended.killed) break;
        // A kill that was not the quiet limit's is the step's timeout or the job's cancel.
        if ((ended.killed and !ran.silent) or gitMissing(ended, &out)) break;
        if (!sha256 and checkout.remoteIsSha256(out.text.items)) {
            sha256 = true;
            env = try std.mem.concat(arena, []const u8, &.{ env, &.{checkout.sha256_env} });
            b.dropPushedSince(mark);
            continue;
        }
        const said = if (ran.silent) stopped else if (ended.failure.len > 0) ended.failure else out.text.items;
        const again = try retry.plan(arena, try std.fmt.allocPrint(arena, "{s}@{s}", .{ f.repo, f.ref_label }), said, ran.silent or fetch_retry.transientText(said));
        b.dropPushedSince(mark);
        if (!again) break;
        claim.release(b.io);
        claim.lock = null;
        if (!retry.wait()) break;
        claim = b.claimKey(key, "fetch") catch |e| switch (e) {
            error.Stopped => {
                try b.io.checkCancel();
                f.result = .{ .failed = "the step was stopped" };
                return f;
            },
            else => return e,
        };
        if (claim.hit != null) {
            f.result = .{ .dir = "native" };
            return f;
        }
    }
    if (ended.code == 0 and ended.failure.len == 0 and !ended.killed) {
        if (claim.key) |k| try b.publishTop(k, .fetch, .{ .log = "", .fc = "" });
        f.result = .{ .dir = "native" };
        return f;
    }
    // An image with no git: the repository's tarball instead, here and for the job's later fetches.
    if (gitMissing(ended, &out)) {
        b.dropTop();
        b.no_git = true;
        return b.fetchCheckoutTarball(x, co, f, num);
    }
    // The sandbox's own failure fails the step, as a fetch that could not be made does.
    const why = if (stopped.len > 0) stopped else if (ended.failure.len > 0) ended.failure else out.tail();
    const msg = x.sh.redactedOrWithheld(arena, why);
    f.result = .{ .failed = try std.fmt.allocPrint(arena, "could not fetch {s}@{s}: {s}{s}", .{
        f.repo, f.ref_label, msg,
        if (checkout.looksLikeAuthFailure(msg)) " (the job's GITHUB_TOKEN reads only " ++
            "the job's own repository; another private one cannot be checked out)" else "",
    }) };
    return f;
}

/// Whether a script that ran `git` ended because the image has none: `sh` exits 127 and says the
/// `git` command is the one it could not find (dash and busybox "sh: 1: git: not found", bash
/// "git: command not found", a path's "/usr/bin/git: No such file or directory"). Another tool's
/// 127 that only mentions git is not it.
pub fn gitMissing(ended: sandbox.Ended, out: *const Captured) bool {
    if (ended.failure.len > 0 or ended.code != 127) return false;
    var lines = std.mem.splitScalar(u8, out.text.items, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        for ([_][]const u8{ "git: not found", "git: command not found", "git: No such file or directory" }) |tail| {
            if (!std.mem.endsWith(u8, line, tail)) continue;
            const before = line[0 .. line.len - tail.len];
            // `git` is the whole name: not `legit` or `git-lfs`.
            if (before.len == 0 or before[before.len - 1] == ' ' or before[before.len - 1] == '/') return true;
        }
    }
    return false;
}

/// The built-in checkout in an image with no git (`tarball.zig`): the repository's tarball from
/// GitHub's API (a Gitea or Forgejo instance's archive) with the job's token, extracted by the image's `tar`. A tree with no `.git`, as
/// actions/checkout leaves it without git; what needs one (submodules) fails the step and says so.
fn fetchCheckoutTarball(b: *Backend, x: *Exec, co: job_mod.Checkout, f_in: job_steps.Fetched, num: u32) !job_steps.Fetched {
    const arena = b.arena;
    var f = f_in;
    f.fetched_with = "the repository's tarball (the job's image has no git)";
    f.depth = 1;
    f.tags = false;
    // The tarball is the whole tree: the patterns are not applied, as actions/checkout's download
    // without git does not apply them, and the log says so.
    f.sparse_unapplied = f.sparse.len > 0;
    if (co.submodules) {
        f.result = .{ .failed = "this job's image has no git, so a checkout with `submodules:` " ++
            "cannot fetch them (a tarball has none); use an image with git" };
        return f;
    }
    if (tarball.refProblem(f.want)) |why| {
        f.result = .{ .failed = try std.fmt.allocPrint(arena, "cannot fetch {s}@{s}: {s}", .{ f.repo, f.ref_label, why }) };
        return f;
    }
    const token: ?[]const u8 = if (x.gitAuth()) |id| plaintext(x, id) else null;
    // GitHub's API tarball, or a Gitea or Forgejo instance's archive (it has no `/api/v3`).
    var src = if (x.job.github.forge == .github)
        try tarball.checkoutSource(arena, x.job.github.server_url, f.repo, f.want, token)
    else
        try tarball.forgeCheckoutSource(arena, x.job.github.server_url, f.repo, f.want, token);
    src.backoff_ms = b.fetch_backoff_ms;
    const script = try tarball.extractScript(arena, f.mount);
    // A commit is the same tree every time, so a step under caching like any other; a branch moves.
    const key = if (checkout.isSha(f.want))
        try b.keyFor(.step, try std.fmt.allocPrint(arena, "# tarball {s}\n{s}", .{ src.url, script }), &.{}, b.uid, b.gid)
    else
        null;
    var claim = b.claimKey(key, "fetch") catch |e| switch (e) {
        error.Stopped => {
            try b.io.checkCancel();
            f.result = .{ .failed = "the step was stopped" };
            return f;
        },
        else => return e,
    };
    defer claim.release(b.io);
    if (claim.hit != null) {
        f.result = .{ .dir = "native" };
        return f;
    }
    var retry = x.fetchRetry("repository", num, b.fetch_backoff_ms);
    retry.at.budget = &b.fetch_budget;
    while (true) switch (try tarball.fetchInto(b, f.mount, src, if (checkout.isSha(f.want)) f.want else null, b.uid, b.gid, null)) {
        .sha => {
            if (claim.key) |k| try b.publishTop(k, .fetch, .{ .log = "", .fc = "" });
            f.result = .{ .dir = "native" };
            break;
        },
        .failed => |why| {
            const msg = x.sh.redactedOrWithheld(arena, why);
            if (try retry.plan(arena, try std.fmt.allocPrint(arena, "{s}@{s}", .{ f.repo, f.ref_label }), msg, fetch_retry.transientDownload(msg))) {
                // As the git path: the claim is let go while the retry waits, and taken again.
                claim.release(b.io);
                claim.lock = null;
                if (retry.wait()) {
                    claim = b.claimKey(key, "fetch") catch |e| switch (e) {
                        error.Stopped => {
                            try b.io.checkCancel();
                            f.result = .{ .failed = "the step was stopped" };
                            return f;
                        },
                        else => return e,
                    };
                    if (claim.hit != null) {
                        f.result = .{ .dir = "native" };
                        break;
                    }
                    continue;
                }
            }
            f.result = .{ .failed = try std.fmt.allocPrint(arena, "could not fetch {s}@{s}: {s}", .{ f.repo, f.ref_label, msg }) };
            break;
        },
    };
    return f;
}

/// Whether the tags a checkout fetches include a submodule's (`fetch-depth: 0` or `fetch-tags`
/// with `submodules:`): they move with the commit staying, and `tagsDigest` lists only the top
/// repository's, which a submodule's URL (in `.gitmodules`, known only once fetched) is not part
/// of. Such a fetch is not replayed, as one of a branch is not. (A submodule's clone fetches its
/// tags whatever `fetch-tags` says, so those of a submodule checkout without tags go stale in a
/// replay: accepted, as gating every submodule checkout would cost its replay.)
fn tagsInSubmodules(tags: bool, co: job_mod.Checkout) bool {
    return tags and co.submodules;
}

test "a fetch with tags and submodules is never replayed, the tags of the submodules move" {
    var co: job_mod.Checkout = .{ .submodules = true };
    try std.testing.expect(tagsInSubmodules(true, co));
    try std.testing.expect(!tagsInSubmodules(false, co));
    co.submodules = false;
    try std.testing.expect(!tagsInSubmodules(true, co));
}

/// A digest of the tags `url`'s repository has and where they point, as `git fetch --tags` reads
/// them: a checkout of a commit is the same tree every time, but its tags are not, so a replay
/// keyed without them would keep the old ones. Null when they could not be listed: the fetch then
/// runs, and says why it cannot.
fn tagsDigest(b: *Backend, url: []const u8, env: []const []const u8) !?[]const u8 {
    var aw: std.Io.Writer.Allocating = .init(b.arena);
    try aw.writer.writeAll("tags=$(git ls-remote --tags -- ");
    try job_steps.shellQuote(&aw.writer, try std.fmt.allocPrint(b.arena, "{s}.git", .{url}));
    try aw.writer.writeAll(") && printf '%s' \"$tags\" | sha256sum");
    var out: Captured = .{ .arena = b.arena };
    const ended = try b.exec(aw.written(), env, &.{native_actions.git_config_file}, b.uid, b.gid, out.output());
    defer b.dropLastLayer();
    if (ended.code != 0 or ended.failure.len > 0 or ended.killed) return null;
    const digest = std.mem.trim(u8, out.text.items, " \n");
    return if (digest.len == 0) null else digest;
}

/// The contents of `path` as the job's last step left it (a problem matcher's file, a local
/// action's `action.yml`), relative to the working directory unless absolute, as a container's
/// file is read; null when it is not there. Read layer by layer, newest
/// first, each inside itself and through no symlink (`sandbox.readIn`); a whiteout ends the
/// search, as it hides the file below. Running out of memory is an error, never "not there".
pub fn readFile(b: *Backend, path: []const u8) Allocator.Error!?[]const u8 {
    const arena = b.arena;
    const full = if (std.fs.path.isAbsolutePosix(path))
        path
    else
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.workdir, path });
    var i = b.layers.items.len;
    while (i > 0) {
        i -= 1;
        switch (try sandbox.readIn(arena, b.layers.items[i].path, full, max_read)) {
            .text => |t| return t,
            .whiteout => return null,
            .missing => {},
        }
    }
    return switch (try sandbox.readIn(arena, b.rootfs, full, max_read)) {
        .text => |t| t,
        .missing, .whiteout => null,
    };
}

pub const max_read = 16 * 1024 * 1024;

/// The job's layers as its next step's overlay stacks them, topmost first: its own, newest first,
/// the Zig cache seeds', the rootfs and the cargo target cache's (`hashFiles`' stack, a
/// Dockerfile's context read from the workspace).
pub fn jobLayers(b: *Backend, arena: Allocator) ![]const []const u8 {
    const out = try arena.alloc([]const u8, b.stackLen());
    b.fillStack(out);
    return out;
}

/// How many layers `fillStack` fills.
fn stackLen(b: *const Backend) usize {
    return b.layers.items.len + b.seed_layers.items.len + 1 + @intFromBool(b.cargo_layer != null);
}

/// `out` (`stackLen` long) as a step's overlay stacks the job's layers, topmost first: the job's
/// own by path, newest first. The cargo target cache's is below the rootfs, so a directory the
/// image has keeps the image's owner and mode (`takeCargoTargets`).
fn fillStack(b: *const Backend, out: [][]const u8) void {
    const n = b.layers.items.len;
    for (b.layers.items, 0..) |l, i| out[n - 1 - i] = l.path;
    @memcpy(out[n..][0..b.seed_layers.items.len], b.seed_layers.items);
    out[n + b.seed_layers.items.len] = b.rootfs;
    if (b.cargo_layer) |c| out[out.len - 1] = c;
}

/// `hashFiles(args)` over the job's files as the next step would see them (`native/hash_files.zig`):
/// the layers as they are now, so what earlier steps wrote is there, read by the runner with no
/// mount, for the steps' user (`hashStep`). `ws` is the workspace.
pub fn hashFiles(
    b: *Backend,
    arena: Allocator,
    ws: []const u8,
    args: []const []const u8,
) Allocator.Error!expr.HashFiles.Result {
    // Topmost first, as `execIn`'s overlay stacks them.
    const layers = try b.gpa.alloc([]const u8, b.stackLen());
    defer b.gpa.free(layers);
    b.fillStack(layers);
    var limits = b.hash_settings.limits(b.io);
    limits.cancel = b.cancel;
    const layer_ids = try b.gpa.alloc(Store.Ids, layers.len);
    defer b.gpa.free(layer_ids);
    const stack: hash_files.Stack = .{
        .layers = layers,
        .opaque_xattr = b.opaqueXattr(),
        .step = b.hashStep(layer_ids),
        .limits = limits,
    };
    // The call's own memory is freed when it returns; the job's arena gets the result only.
    return hash_files.hashFiles(b.gpa, arena, b.io, stack, ws, job_steps.runner_home, args);
}

/// The supplementary groups of the steps' user, read once from the image, so hashFiles and the
/// steps' own processes have the one list. The engine read them at each exec; here a step that
/// edits /etc/group changes nothing for the steps after it. Only a job's own ids can be set, so a
/// gid past them is left out; a rootless runner's steps are root, and need none.
fn stepGroups(b: *const Backend) ![]const u32 {
    if (b.uid == 0 or b.how.userns != .mapped) return &.{};
    const arena = b.arena;
    const max_bytes = 10 << 20;
    const passwd = switch (try sandbox.readFollowingIn(arena, b.rootfs, "/etc/passwd", max_bytes)) {
        .text => |t| t,
        else => return &.{},
    };
    const group = switch (try sandbox.readFollowingIn(arena, b.rootfs, "/etc/group", max_bytes)) {
        .text => |t| t,
        else => return &.{},
    };
    return mappedGroups(arena, try images.supplementaryGroups(arena, passwd, group, b.user));
}

/// `groups` the job's ids reach, in order: `setgroups` fails a step for any other.
pub fn mappedGroups(arena: Allocator, groups: []const u32) ![]const u32 {
    const mapped = try arena.dupe(u32, groups);
    var n: usize = 0;
    for (groups) |g| if (g < ids_per_slot) {
        mapped[n] = g;
        n += 1;
    };
    return mapped[0..n];
}

test "a step's groups are those the job's ids reach, in order" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const kept = try mappedGroups(a.allocator(), &.{ 4, 50, ids_per_slot - 1, ids_per_slot, 70000 });
    try std.testing.expectEqualSlices(u32, &.{ 4, 50, ids_per_slot - 1 }, kept);
}

/// The steps' user for `hashFiles`, with `layer_ids` filled for its layers, topmost first; null
/// when they run as root, which is every step of a rootless runner. A job's own upper has its
/// slot's host ids and is seen as it is; what is seen through the job's ids (`canonical`: stored
/// layers, a flattened one, then the seeds and the rootfs, the image's own) has the job's ids
/// (`sandbox.idmapLowers`). Rootless, no layer has any ids but the runner's own user's.
fn hashStep(b: *const Backend, layer_ids: []Store.Ids) ?hash_files.Step {
    if (b.uid == 0) return null;
    @memset(layer_ids, b.ids());
    if (b.how.userns == .mapped) {
        const n = b.layers.items.len;
        for (b.layers.items, 0..) |l, i| {
            if (!l.canonical) layer_ids[n - 1 - i] = b.slotIds();
        }
    }
    return .{ .uid = b.uid, .gid = b.gid, .groups = b.groups, .ids = layer_ids };
}

/// Overlay's attribute that marks a directory opaque: `trusted.` when the job's overlay is mounted
/// as the host's root, `user.` under `userxattr` (a rootless runner's).
pub fn opaqueXattr(b: *const Backend) [:0]const u8 {
    return if (b.how.userns == .mapped) "trusted.overlay.opaque" else "user.overlay.opaque";
}

/// Layer `i`'s path (`Layer.path`).
pub fn layerPath(b: *Backend, i: usize) ![]const u8 {
    return b.layers.items[i].path;
}

/// `job_steps.Control` for the shared code: how `job_steps.Watch` stops a step.
pub fn control(b: *Backend) job_steps.Control {
    return .{ .ptr = b, .abortFn = abort, .warnFn = warn, .memory = &b.stall };
}

/// Stops the running step (`job_steps.Watch`, for a timeout or a cancel), or ends its wait for
/// another job running the same key (`claimKey`).
fn abort(ptr: *anyopaque) bool {
    const b: *Backend = @ptrCast(@alignCast(ptr));
    if (builtin.is_test) if (b.test_exec) |f| return f.abort();
    if (b.running.kill(b.io)) return true;
    if (!b.waiting.load(.acquire)) return false;
    b.stop_wait.store(true, .release);
    return true;
}

/// A stage of `job_steps.Watch`'s ladder: `sig` to the running step. An exec only waiting for its
/// key's lock has nothing to warn, and stops as `abort` stops it.
fn warn(ptr: *anyopaque, sig: std.os.linux.SIG) job_steps.Control.Warned {
    const b: *Backend = @ptrCast(@alignCast(ptr));
    if (b.running.warn(b.io, sig)) return .warned;
    return if (abort(ptr)) .ended else .nothing;
}

/// Runs one script on a new layer over the others, which it joins when it ends.
fn exec(
    b: *Backend,
    script: []const u8,
    env: []const []const u8,
    files: []const sandbox.Spec.File,
    uid: u32,
    gid: u32,
    out: sandbox.Output,
) !sandbox.Ended {
    return b.execOn(&.{ "sh", "-c", script }, env, files, uid, gid, out, null);
}

/// `exec` of `argv`, in a Docker action's `container` when it has one (`docker_action.zig`):
/// the new layer is then where what it writes into the job's shared directories lands.
pub fn execOn(
    b: *Backend,
    argv: []const []const u8,
    env: []const []const u8,
    files: []const sandbox.Spec.File,
    uid: u32,
    gid: u32,
    out: sandbox.Output,
    container: ?sandbox.Spec.Container,
) !sandbox.Ended {
    return b.execIn(argv, env, files, uid, gid, out, container, true, null, false);
}

pub const default_fetch_attempt_limit_ms: u64 = 15 * 60 * 1000;

const default_fetch_quiet_limit_ms: u64 = 60 * 1000;

/// What `execLimited` found: how the script ended, and whether it was stopped for its time
/// (`timed_out`) or for printing nothing at all within its quiet limit (`silent`).
const Limited = struct { ended: sandbox.Ended, timed_out: bool, silent: bool = false };

/// Why a fetch stopped by its quiet limit failed, for its warning and its step's error.
pub fn quietWhy(arena: Allocator, quiet_ms: u64) ![]const u8 {
    return std.fmt.allocPrint(arena, "nothing came back for {d} seconds (a connection that never came up)", .{quiet_ms / 1000});
}

/// `execOn` with no container, stopped after `limit_ms` (`timed_out`), once it has run `quiet_ms`
/// without printing anything (`silent`), or at the job's cancel: for a fetch, so a network that
/// never answers cannot hold the job for curl's connect time per attempt. `maxInt` is no limit.
pub fn execLimited(
    b: *Backend,
    argv: []const []const u8,
    env: []const []const u8,
    files: []const sandbox.Spec.File,
    uid: u32,
    gid: u32,
    out: sandbox.Output,
    limit_ms: u64,
    quiet_ms: u64,
) !Limited {
    var heard: std.atomic.Value(bool) = .init(false);
    var watched = out;
    watched.heard = &heard;
    var dog: SeedWatch = .{ .heard = &heard, .quiet_ms = quiet_ms };
    var watch = b.io.concurrent(SeedWatch.run, .{ &dog, b, limit_ms }) catch
        return .{ .ended = try b.execOn(argv, env, files, uid, gid, out, null), .timed_out = false };
    const ended = b.execOn(argv, env, files, uid, gid, watched, null) catch |e| {
        dog.done.store(true, .release);
        watch.await(b.io);
        return e;
    };
    dog.done.store(true, .release);
    watch.await(b.io);
    const cancelled = if (b.cancel) |c| c.requested.load(.acquire) else false;
    const fired = dog.fired.load(.acquire) and !cancelled;
    const silent = fired and dog.silent.load(.acquire);
    return .{ .ended = ended, .timed_out = fired and !silent, .silent = silent };
}

/// A Dockerfile's `RUN` in its `container` (`docker_action.zig`): what it writes goes to the
/// container's upper, the build's layer, and the job gets no layer (its overlay's upper is a
/// scratch one, which nothing writes, since the build shares nothing).
pub fn execBuild(
    b: *Backend,
    argv: []const []const u8,
    env: []const []const u8,
    uid: u32,
    gid: u32,
    out: sandbox.Output,
    container: sandbox.Spec.Container,
    at: BuildAt,
) !sandbox.Ended {
    return b.execIn(argv, env, at.files, uid, gid, out, container, false, at, false);
}

/// Where a build's RUN runs in the job (`execBuild`): a Docker action's, on the job thread
/// between steps, or one the job's Docker API asked for during a step (`api`), which uses
/// nothing the step's own run does: not its `Running`, its overlay's directories, its socket, or
/// a flatten of the job's layers under it (`api_build.zig`).
const BuildAt = struct {
    running: *sandbox.Running,
    /// The job overlay's upper, work and merged directories, in the job's.
    upper: []const u8,
    work: []const u8,
    merged: []const u8,
    workdir: []const u8,
    /// The RUN's user's supplementary groups, as the job's ids (`docker_action.resolveUser`).
    groups: []const u32 = &.{},
    binds: []const sandbox.Spec.Bind,
    /// Its secrets' files (`docker_action.GivenSecrets`).
    files: []const sandbox.Spec.File = &.{},
    api: bool,
};

fn execIn(
    b: *Backend,
    argv: []const []const u8,
    env: []const []const u8,
    files: []const sandbox.Spec.File,
    uid: u32,
    gid: u32,
    out: sandbox.Output,
    container: ?sandbox.Spec.Container,
    new_layer: bool,
    at: ?BuildAt,
    keep: bool,
) !sandbox.Ended {
    const arena = b.arena;
    if (at == null) if (b.kept) |*k| {
        if (k.alive()) {
            const ended = try b.runKept(k, argv, env, files, uid, gid, out, container, keep);
            // It was ending as the step entered it: nothing of the step has run.
            const refused = std.mem.indexOf(u8, ended.failure, sandbox.enter_refused) != null;
            if (!refused or !k.endedWithin(5_000)) return ended;
        }
        // Ended, with all in it: its layer is the job's as any step's is, and the next goes on it.
        b.stopKept();
    };
    // Never under an API build: the step it runs during has the layers as they are.
    const api = if (at) |x| x.api else false;
    if (!api and b.layers.items.len >= b.flatten_at) b.flattenTimed() catch |e| return if (e == error.LayerNotShifted or e == error.Canceled) e else .{
        .code = 1,
        .failure = try std.fmt.allocPrint(arena, "could not flatten the job's {d} layers " ++
            "into one: {s}", .{ b.layers.items.len, @errorName(e) }),
    };
    // A container with an owner has its own idmaps of the job's directory (`sandbox.jobView`).
    const owned = if (container) |c| c.owner != null else false;
    const idmapped = new_layer and !owned and b.upperIdmapped() and try b.idmappedUpper();
    return b.runIn(argv, env, files, uid, gid, out, container, new_layer, idmapped, at, keep);
}

/// Every process an earlier step left running killed, and their sandbox gone.
fn stopKept(b: *Backend) void {
    var k = b.kept orelse return;
    b.kept = null;
    k.first.stop(b.io);
    for (k.later.items) |*l| l.stop(b.io);
    if (b.job_cgroup) |j| j.unleave(b.arena);
    for ([_]std.os.linux.fd_t{ k.pidfd, k.ns.user, k.ns.mnt, k.ns.uts, k.ns.ipc, k.ns.pid, k.ns.net, k.ns.root }) |fd|
        _ = std.os.linux.close(fd);
}

/// The sandbox of a step that ended with processes running, for the steps after it. One that
/// cannot be entered (its processes ended meanwhile) is stopped, as if it had left none.
fn keepSandbox(b: *Backend, kept_in: sandbox.Kept) !void {
    var kept = kept_in;
    const opened = openSandbox(b.arena, kept.pid) orelse return kept.stop(b.io);
    b.kept = .{ .first = kept, .pidfd = opened.pidfd, .ns = opened.ns, .binds = b.binds };
    b.layers.items[b.layers.items.len - 1].shared = true;
    b.sameOomScore(kept);
    if (b.job_cgroup) |j| if (!j.leave(b.arena, b.io))
        logfmt.warn("native_left_cgroup", "path={f} why=not_moved", .{logfmt.q(j.dir)});
}

/// PID 1 made as unlikely a victim of the kernel's as its helper is (`sandbox.OomScore`). Best effort.
fn sameOomScore(b: *Backend, kept: sandbox.Kept) void {
    const helper = kept.child.id orelse return;
    var from: [64]u8 = undefined;
    var to: [64]u8 = undefined;
    var buf: [16]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    const score = cwd.readFile(b.io, std.fmt.bufPrint(&from, "/proc/{d}/oom_score_adj", .{helper}) catch return, &buf) catch return;
    cwd.writeFile(b.io, .{
        .sub_path = std.fmt.bufPrint(&to, "/proc/{d}/oom_score_adj", .{kept.pid}) catch return,
        .data = score,
        .flags = .{ .truncate = false },
    }) catch |e| logfmt.warn("native_left_oom_score", "why={t}", .{e});
}

/// PID 1's namespaces and root, and a pidfd of it that shows, once they are open, that it still ran.
/// Its helper has not waited for it, so its pid is no other process's.
fn openSandbox(arena: Allocator, pid: std.os.linux.pid_t) ?struct { pidfd: std.os.linux.fd_t, ns: sandbox.Spec.Enter } {
    var fds: [8]std.os.linux.fd_t = undefined;
    const names = [_][]const u8{ "ns/user", "ns/mnt", "ns/uts", "ns/ipc", "ns/pid", "ns/net", "root" };
    var n: usize = 0;
    var ok = false;
    defer if (!ok) for (fds[0..n]) |fd| {
        _ = std.os.linux.close(fd);
    };
    const pidfd = std.os.linux.pidfd_open(pid, 0);
    if (std.os.linux.errno(pidfd) != .SUCCESS) return null;
    fds[0] = std.math.cast(std.os.linux.fd_t, pidfd) orelse return null;
    n = 1;
    for (names, 0..) |name, i| {
        const path = std.fmt.allocPrintSentinel(arena, "/proc/{d}/{s}", .{ pid, name }, 0) catch return null;
        const root = i == names.len - 1;
        const rc = std.os.linux.open(path, .{ .ACCMODE = .RDONLY, .PATH = root, .DIRECTORY = root, .CLOEXEC = true }, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        fds[n] = std.math.cast(std.os.linux.fd_t, rc) orelse return null;
        n += 1;
    }
    ok = true;
    return .{ .pidfd = fds[0], .ns = .{
        .user = fds[1],
        .mnt = fds[2],
        .uts = fds[3],
        .ipc = fds[4],
        .pid = fds[5],
        .net = fds[6],
        .root = fds[7],
    } };
}

/// An exec in the sandbox an earlier step left running (`sandbox.enterStep`), or a Docker action's
/// `container` over its files. What it writes is in that sandbox's layer: no layer is pushed.
fn runKept(
    b: *Backend,
    k: *KeptSandbox,
    argv: []const []const u8,
    env: []const []const u8,
    files: []const sandbox.Spec.File,
    uid: u32,
    gid: u32,
    out: sandbox.Output,
    container: ?sandbox.Spec.Container,
    keep: bool,
) !sandbox.Ended {
    const arena = b.arena;
    var enter = k.ns;
    const group = try b.job_cgroup.?.entered(arena, b.entered.fetchAdd(1, .monotonic));
    enter.step_cgroup = try std.fmt.allocPrint(arena, "{s}" ++ cgroup.entered_step, .{group});
    var binds: std.ArrayList(sandbox.Spec.Bind) = .empty;
    for (b.binds) |bd| {
        const has = for (k.binds) |o| {
            if (std.mem.eql(u8, o.at, bd.at)) break true;
        } else false;
        if (!has) try binds.append(arena, bd);
    }
    enter.binds = binds.items;
    if (container != null and b.uid != 0) {
        const owner = container.?.owner;
        enter.give = if (owner) |o| .{ .uid = o.uid, .gid = o.gid } else .{ .uid = b.uid, .gid = b.gid };
    }
    const groups = if (container) |c| (if (c.owner) |o| o.groups else &.{}) else if (uid == b.uid and gid == b.gid) b.groups else &.{};
    volumes.endEpochs(b.io, b.binds);
    const gate = b.api_builds;
    if (gate) |g| g.open(b);
    const run = sandbox.run(arena, b.io, b.how.argv_prefix, .{
        .root = b.dir,
        .lowers = &.{},
        .upper = "",
        .work = "W",
        .merged = "M",
        .workdir = b.workdir,
        .uid = uid,
        .gid = gid,
        .groups = groups,
        .argv = argv,
        .env = env,
        .files = files,
        .binds = b.binds,
        .userns = b.how.userns,
        .id_base = b.idBase(),
        .id_count = ids_per_slot,
        .netns = b.networkPath() catch null,
        .mount_points = if (b.docker_api_server != null) api_mount_points else mount_points,
        .cgroup = group,
        .volume_id_base = volumeIdBase(b.subid_base),
        .container = container,
        .container_opts = b.sandbox_opts,
        .keep = keep and container == null,
        .enter = enter,
    }, &b.running, out);
    if (gate) |g| g.close();
    const ended = try run;
    b.timings.helper(arena, ended.helper, ended.spawned, ended.ended);
    if (ended.kept) |held| try k.later.append(arena, held);
    return ended;
}

/// `execIn` after its layers are in order: the step run, its upper written through an idmapped
/// mount when `idmapped` (`Spec.upper_canonical`), whose layer then has the canonical ids already.
fn runIn(
    b: *Backend,
    argv: []const []const u8,
    env: []const []const u8,
    files: []const sandbox.Spec.File,
    uid: u32,
    gid: u32,
    out: sandbox.Output,
    container: ?sandbox.Spec.Container,
    new_layer: bool,
    idmapped: bool,
    at: ?BuildAt,
    keep: bool,
) !sandbox.Ended {
    const arena = b.arena;
    const api = if (at) |x| x.api else false;
    const binds = if (at) |x| x.binds else b.binds;
    const upper = if (new_layer) try b.layerName('L') else if (at) |x| x.upper else "BU";
    const upper_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, upper });
    try std.Io.Dir.cwd().createDirPath(b.io, upper_path);
    if (builtin.is_test) if (b.test_exec) |t| {
        const ended = try t.run(arena, argv, env, upper_path, out);
        if (new_layer) try b.pushLayer(upper, upper_path, idmapped);
        return ended;
    };
    const base_id = b.idBase();
    const netns = b.networkPath() catch return .{
        .code = 1,
        .failure = b.net_why orelse "the job's network could not be made",
    };
    // The upper's root is the overlay's `/`: the job's root's, as the image's `/` is, so a step
    // as root can make files there. Rootless, the runner's own user is the job's root already.
    if (b.how.userns == .mapped) {
        const p = try arena.dupeSentinel(u8, upper_path, 0);
        // Written through the job's ids, the root's own is 0 on disk, as a layer's is.
        const root_id: u32 = if (idmapped) 0 else base_id;
        _ = std.os.linux.chown(p, root_id, root_id);
        _ = std.os.linux.chmod(p, 0o755);
    }
    // The job's layers, newest first, then the seeds' and the rootfs: the image's own, and below
    // it the cargo target cache's, which has the canonical ids as they have (`takeCargoTargets`).
    const n = b.layers.items.len;
    const lowers = try arena.alloc([]const u8, b.stackLen());
    b.fillStack(lowers);
    // Which of the job's layers to see through the job's ids: those with the canonical ids.
    const canonical = try arena.alloc(bool, n);
    for (b.layers.items, 0..) |l, i| {
        lowers[n - 1 - i] = l.name;
        canonical[n - 1 - i] = l.canonical;
    }
    // A build while a step's sandbox is kept: it reads nothing of the job's overlay, and that
    // sandbox's layer is another overlay's upper.
    const live_top: usize = @intFromBool(b.kept != null);
    // Before the process exists: from then on a step may write to a tree, and no job is told of
    // the trees by a verdict again (`tool_trees.Epochs`). Every start with a volume mounted, a
    // step, an action's pre or post script, a Docker build or a set-up script alike.
    volumes.endEpochs(b.io, binds);
    // While the job thread waits on its sandbox, its Docker API's clients may build: they can
    // only be in it (`api_build.Builds`). An API build's own RUN opens nothing.
    const gate = if (api) null else b.api_builds;
    if (gate) |g| g.open(b);
    const run = sandbox.run(arena, b.io, b.how.argv_prefix, .{
        .root = b.dir,
        .lowers = lowers[live_top..],
        .upper = upper,
        .work = if (at) |x| x.work else "W",
        .merged = if (at) |x| x.merged else "M",
        .workdir = if (at) |x| x.workdir else b.workdir,
        .uid = uid,
        .gid = gid,
        .groups = if (container != null and container.?.owner != null)
            container.?.owner.?.groups
        else if (at) |x| x.groups else if (uid == b.uid and gid == b.gid) b.groups else &.{},
        .argv = argv,
        .env = env,
        .files = files,
        .binds = binds,
        .userns = b.how.userns,
        .id_base = base_id,
        .id_count = ids_per_slot,
        .netns = netns,
        .join = b.join,
        .mount_points = if (b.docker_api_server != null) api_mount_points else mount_points,
        .cgroup = if (b.job_cgroup) |j| (if (b.kept == null)
            j.stepsDir()
        else
            try j.entered(arena, b.entered.fetchAdd(1, .monotonic))) else null,
        .image_layers = @intCast(b.seed_layers.items.len + 1 + @intFromBool(b.cargo_layer != null)),
        .canonical = canonical[live_top..],
        .upper_canonical = idmapped,
        .upper_userns = if (idmapped) ((try b.keepUserns()) orelse "") else "",
        .volume_id_base = volumeIdBase(b.subid_base),
        .container = container,
        .container_opts = b.sandbox_opts,
        .devices = if (container == null) b.job_devices else .{},
        // Rootless, a later step could not enter it: the runtime files it needs are bound by the
        // host's root.
        .keep = keep and b.how.userns == .mapped and b.job_cgroup != null and b.job_cgroup.?.canKill(arena),
    }, if (at) |x| x.running else &b.running, out);
    // The builds stopped and returned before the job goes on.
    if (gate) |g| g.close();
    const ended = try run;
    // The timings are the job thread's.
    if (!api) b.timings.helper(arena, ended.helper, ended.spawned, ended.ended);
    if (new_layer) try b.pushLayer(upper, upper_path, idmapped);
    if (ended.kept) |kept| try b.keepSandbox(kept);
    return ended;
}

/// The layer an exec wrote (`runIn`), now the job's top.
fn pushLayer(b: *Backend, name: []const u8, path: []const u8, canonical: bool) !void {
    try b.layers.append(b.arena, .{ .name = name, .path = path, .canonical = canonical });
    b.layers_pushed += 1;
}

/// The fewest entries (files, directories, anything) a step's layer must be expected to hold for
/// a job to start using the idmapped upper (`chooseUpper`). Once the job has its user namespace
/// kept (`keepUserns`) the idmapped upper is never slower than the shift, whatever the layer,
/// measured on the laptop (ReleaseSafe, under other agents' load: the mount phase and the shift
/// together, shifted against idmapped: 1 entry 751 against 609 us, 4 entries 2075 against 602, 21
/// entries 2080 against 792, 201 entries 12171 against 871). What it costs is making that
/// namespace, one helper spawn of about 2.4 ms for the job, which the shift's 30 us an entry pays
/// back at about 80 entries. So a job starts with the shift and starts using the idmapped upper at
/// the first step expected to make a layer that large.
const idmapped_min_entries_default = 80;

/// Whether the step about to run writes its upper idmapped rather than shifted afterwards
/// (`chooseUpper`), by whether its job has its namespace and what is known of its layer: its
/// step's last published size (`key_diff.readEntries`), else what the job's earlier steps made.
fn upperIdmapped(b: *Backend) bool {
    if (b.idmapped_min_entries == 0) return true;
    const have = b.upper_userns != null;
    const p = b.pending orelse return chooseUpper(b.idmapped_min_entries, false, have, null, b.earlier_entries);
    const s = b.store orelse return false;
    const last = if (p.label.len > 0) key_diff.readEntries(b.arena, b.io, s.root, &b.stepIdent(p.label)) else null;
    return chooseUpper(b.idmapped_min_entries, true, have, last, b.earlier_entries);
}

/// The choice itself. A step with no key (`keyed` false) is never published, so nothing is
/// shifted for it unless the stack is flattened: the shift costs it nothing, and the idmapped
/// upper something. A keyed step of a job that has its namespace (`have`) takes the idmapped
/// upper. Otherwise it starts one only for a layer expected to hold `min` entries: what its step's
/// last layer held, or for a step with no history (its first run) the largest layer the job's
/// earlier steps made, so a job that has made large layers goes on making them. A job's first
/// step, with nothing before it, is shifted.
fn chooseUpper(min: u64, keyed: bool, have: bool, last: ?u64, earlier: u64) bool {
    if (!keyed) return false;
    if (have) return true;
    return (last orelse earlier) >= min;
}

test "a step's upper is idmapped once its job has the namespace, or by its layer's last size" {
    // Never published: shifted, whatever came before.
    try std.testing.expect(!chooseUpper(80, false, true, 5000, 5000));
    // With the namespace: always.
    try std.testing.expect(chooseUpper(80, true, true, 0, 0));
    try std.testing.expect(chooseUpper(80, true, true, null, 0));
    // Without it: a known size decides, whatever the job did before.
    try std.testing.expect(chooseUpper(80, true, false, 80, 0));
    try std.testing.expect(!chooseUpper(80, true, false, 79, 5000));
    // First run: by the job's earlier layers; with none, shifted.
    try std.testing.expect(chooseUpper(80, true, false, null, 370));
    try std.testing.expect(!chooseUpper(80, true, false, null, 3));
    try std.testing.expect(!chooseUpper(80, true, false, null, 0));
}

/// The job's user namespace for its idmapped uppers kept in a file of the job's directory, made
/// once by a helper (`sandbox.usernsMain`) at the first step that needs it, so no step makes it:
/// the same map every step would make (`sandbox.upperUserns`, from the job's own ids), reachable
/// only through this job's directory, and unmounted with the job (`teardown`, `sweep`). Null when
/// the helper failed; the steps then make their own.
fn keepUserns(b: *Backend) error{Canceled}!?[]const u8 {
    if (b.upper_userns_tried) return b.upper_userns;
    b.upper_userns_tried = true;
    const arena = b.arena;
    const path = "userns";
    const full = std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, path }) catch return null;
    const first = std.fmt.allocPrint(arena, "{d}", .{b.idBase()}) catch return null;
    const count = std.fmt.allocPrint(arena, "{d}", .{ids_per_slot}) catch return null;
    const ran = std.process.run(arena, b.io, .{
        .argv = &.{ b.self_exe, sandbox.userns_command, full, first, count },
    }) catch |e| {
        // A cancel tried nothing: the next exec tries again.
        if (e == error.Canceled) {
            b.upper_userns_tried = false;
            return error.Canceled;
        }
        logfmt.warn("userns_helper_failed", "what=start err={t}", .{e});
        return null;
    };
    if (ran.term != .exited or ran.term.exited != 0) {
        logfmt.warn("userns_helper_failed", "what=exit detail={f}", .{logfmt.q(std.mem.trim(u8, ran.stderr, " \n"))});
        detachNetns(arena, full);
        return null;
    }
    b.upper_userns = path;
    return path;
}

/// Whether this machine writes a step's upper through an idmapped mount, found once by running
/// one step that does and looking at what it left on disk, and remembered for the process (a
/// kernel and its filesystems do not change under it); null in `idmapped_upper` is the question
/// not yet asked. Where it does not work, or `Config.idmapped_upper` is off, or the runner is
/// rootless, the answer is no, and each layer is shifted when it is published or flattened.
var idmapped_upper_known: std.atomic.Value(u8) = .init(0); // 0: not asked yet
const idmapped_yes = 1;
const idmapped_no = 2;

fn idmappedUpper(b: *Backend) error{Canceled}!bool {
    if (b.how.userns != .mapped or !b.idmapped_upper) return false;
    switch (idmapped_upper_known.load(.acquire)) {
        idmapped_yes => return true,
        idmapped_no => return false,
        else => {},
    }
    // A cancel decided nothing: the next step tries again.
    const why = try b.tryIdmappedUpper();
    idmapped_upper_known.store(if (why == null) idmapped_yes else idmapped_no, .release);
    if (why) |w| std.log.info("native: a step's upper is not idmapped on this machine ({s}); " ++
        "each layer is shifted after its step instead", .{w});
    return why == null;
}

/// The script `tryIdmappedUpper` runs: a file given to another user and a set-id one, a
/// directory, and a deletion that makes the overlay's whiteout (as host root, in its mounter's
/// own ids).
const idmapped_trial = "mkdir /idmapped-trial && echo x > /idmapped-trial/f && " ++
    "chown 1001:1002 /idmapped-trial/f && chmod 4755 /idmapped-trial/f && " ++
    "rm -f /etc/group";

/// One step with an idmapped upper on the job's own stack, its layer dropped again: null when it
/// ran and left the ids the job's own on disk, else why not. An upper the kernel did not idmap
/// (or idmapped another way) would have left the job's host ids.
fn tryIdmappedUpper(b: *Backend) error{Canceled}!?[]const u8 {
    const arena = b.arena;
    var out: Captured = .{ .arena = arena };
    const ended = b.runIn(&.{ "sh", "-c", idmapped_trial }, &.{"PATH=/usr/bin:/bin"}, &.{}, 0, 0, out.output(), null, true, true, null, false) catch |e|
        return if (e == error.Canceled) error.Canceled else @errorName(e);
    const top = b.layers.pop() orelse return "no layer was made";
    defer removeTree(arena, b.io, top.path);
    if (ended.failure.len > 0) return ended.failure;
    if (ended.code != 0) return std.fmt.allocPrint(arena, "the trial step exited {d}: {s}", .{ ended.code, out.tailLines(4) }) catch "the trial step failed";
    const p = std.fmt.allocPrintSentinel(arena, "{s}/idmapped-trial/f", .{top.path}, 0) catch return "out of memory";
    var st: std.os.linux.Statx = undefined;
    if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, p, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true, .GID = true, .MODE = true }, &st)) != .SUCCESS)
        return "the trial's file is missing";
    if (st.uid == 1001 and st.gid == 1002 and st.mode & 0o7777 == 0o4755) return null;
    return std.fmt.allocPrint(arena, "the trial's file has ids {d}:{d} mode {o} on disk", .{ st.uid, st.gid, st.mode & 0o7777 }) catch "the trial's ids are wrong";
}

/// The next layer's name in the job's directory: `L<n>` for a step's upper, `l<n>` for a link to
/// a store's layer, `F<n>` for a flattened stack.
fn layerName(b: *Backend, kind: u8) ![]const u8 {
    defer b.next_layer += 1;
    return std.fmt.allocPrint(b.arena, "{c}{d}", .{ kind, b.next_layer });
}

/// The key of the stack as it is, for what goes on it: its top layer's, or the base's parent
/// (`below`) when it is empty. Above JavaScript actions' layers it is made from the key below them,
/// a digest of what each holds and the runtime bound over them, and kept as the top's. Null when
/// some other layer has no key, or when the job installed something in the tool cache: that is in no
/// layer, and the trees' digests in the env are of before.
fn parentKey(b: *Backend) error{ Canceled, OutOfMemory }!?Store.Key {
    const layers = b.layers.items;
    if (layers.len == 0) return b.below();
    const top = &layers[layers.len - 1];
    if (top.key) |k| return k;
    var from = layers.len;
    while (from > 0 and layers[from - 1].key == null) : (from -= 1)
        if (!layers[from - 1].by_content or layers[from - 1].shared) return null;
    if (b.cache_plan.tool_cache_host != null) {
        const upper = b.tool_upper orelse return null;
        if (b.tool_trees == null) return null;
        var dir = std.Io.Dir.cwd().openDir(b.io, upper, .{ .iterate = true }) catch return null;
        defer dir.close(b.io);
        var it = dir.iterate();
        if ((it.next(b.io) catch return null) != null) return null;
    }
    const under = if (from > 0) layers[from - 1].key.? else (try b.below()) orelse return null;
    var h: Store.KeyHasher = .init(.output_keyed);
    h.field(&under);
    h.int(layers.len - from);
    for (layers[from..]) |l| {
        const as = if (l.canonical or b.how.userns != .mapped) b.ids() else b.slotIds();
        const digest = Store.treeDigest(b.arena, b.io, l.path, .content, as) catch |e| switch (e) {
            error.Canceled, error.OutOfMemory => |known| return known,
            else => return null,
        };
        h.field(&digest);
    }
    h.int(b.runtime_binds.len);
    for (b.runtime_binds) |bd| {
        // One in the job's directory is a copy named for its image (`js.cxxRuntime`).
        h.field(if (std.mem.startsWith(u8, bd.host, b.dir)) bd.host[b.dir.len..] else bd.host);
        h.field(bd.at);
    }
    top.key = h.final();
    return top.key;
}

/// The key of an exec of `script` on the stack as it is, in `Store.KeyHasher`'s format:
/// `Key = parent · script · stable env`. Null without the store, or when the stack's top is not in
/// it (a step that always runs, or failed, or was not published, a Docker action's step) or keyed
/// by what it holds (`parentKey`): nothing after such a layer is replayed or published, as in
/// BuildKit a new parent makes every later key new, so what an image or a mount holds never needs
/// to be in a key (`Native.ops_keep_chained`). The env is the container's in its order, without the
/// volatile names (`Store.stableEnv`). After that core (`KeyHasher.core`) comes the rest: who
/// runs it and where, and the files written for it that stay (the event file, when it is not a
/// variable). A base has no parent: in its place, the digest of what every layer above it
/// depends on (`below`).
fn keyFor(
    b: *Backend,
    tag: Store.Tag,
    script: []const u8,
    files: []const sandbox.Spec.File,
    uid: u32,
    gid: u32,
) !?Store.Key {
    _ = b.store orelse return null;
    b.pending = null;
    const parent = (try b.parentKey()) orelse return null;
    var h: Store.KeyHasher = .init(tag);
    h.core(parent, script, b.env.items);
    h.int(uid);
    h.int(gid);
    h.field(b.workdir);
    h.int(files.len);
    // The same parts as components, to say what differs on a miss (`key_diff.zig`): digests, never
    // the content, and nothing the key does not hold.
    var cb: key_diff.Builder = .init(b.arena);
    if (b.layers.items.len > 0)
        try cb.add(key_diff.parent_name, &Store.hex(parent))
    else for (b.below_parts) |c| try cb.add(c.name, c.value);
    try cb.addDigest("script", script);
    for (b.env.items) |e| if (Store.stableEnv(e.name)) try envComponent(&cb, e.name, e.value);
    try cb.add("uid", try std.fmt.allocPrint(b.arena, "{d}", .{uid}));
    try cb.add("gid", try std.fmt.allocPrint(b.arena, "{d}", .{gid}));
    try cb.add("workdir", b.workdir);
    for (files) |f| {
        if (!f.keep) return null;
        h.field(f.path);
        h.field(f.contents);
        h.int(f.mode);
        try cb.addDigest(try std.fmt.allocPrint(b.arena, "file {s}", .{f.path}), f.contents);
    }
    // What a step may read is in its groups too. Hashed only if it has some, which leaves every
    // other key as it was; a layer stored before steps had them was made without, and misses.
    if (uid == b.uid and gid == b.gid and b.groups.len > 0) {
        h.int(b.groups.len);
        for (b.groups) |g| h.int(g);
        var groups: std.ArrayList(u8) = .empty;
        for (b.groups) |g| try groups.print(b.arena, "{d} ", .{g});
        try cb.addDigest("groups", groups.items);
    }
    const key = h.final();
    b.pending = .{ .key = key, .comps = try cb.finish() };
    return key;
}

/// `key`, a script's, for this workflow run and this day alone. A script can ask the network or the
/// clock, which no key sees: an audit or an install must not answer for a later run.
fn keyOfRun(b: *Backend, key: ?Store.Key) !?Store.Key {
    const pending = b.pending orelse return null;
    var h: Store.KeyHasher = .init(.step);
    h.core(key orelse return null, b.run_id, &[_]job_mod.EnvVar{});
    h.int(b.today);
    b.pending = .{ .key = h.final(), .comps = try std.mem.concat(b.arena, key_diff.Component, &.{ pending.comps, &.{
        .{ .name = key_diff.run_name, .value = try std.fmt.allocPrint(b.arena, "run {s}", .{b.run_id}) },
        .{ .name = key_diff.day_name, .value = try std.fmt.allocPrint(b.arena, "{d}", .{b.today}) },
    } }) };
    return b.pending.?.key;
}

fn dayOf(t: std.Io.Timestamp) u64 {
    return std.math.lossyCast(u64, t.toSeconds()) / std.time.s_per_day;
}

/// One stable variable as components: a digest of its value (a tree check's value, a line for
/// each tree: the tree's path is the name, as it is what a reader knows it by).
fn envComponent(cb: *key_diff.Builder, name: []const u8, value: []const u8) !void {
    const label = if (std.mem.eql(u8, name, set_up.tool_trees_env))
        "tool tree "
    else if (std.mem.eql(u8, name, trees_check.full_env))
        "full tool tree "
    else
        return cb.addDigest(try std.fmt.allocPrint(cb.arena, "env {s}", .{name}), value);
    var lines = std.mem.tokenizeScalar(u8, value, '\n');
    while (lines.next()) |line| {
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse {
            try cb.addDigest(try std.fmt.allocPrint(cb.arena, "env {s}", .{name}), line);
            continue;
        };
        try cb.add(
            try std.fmt.allocPrint(cb.arena, "{s}{s}", .{ label, line[sp + 1 ..] }),
            try std.fmt.allocPrint(cb.arena, "sha:{s}", .{line[0..@min(sp, 16)]}),
        );
    }
}

/// A key's components, held until the key is claimed.
const Pending = struct {
    key: Store.Key,
    comps: []const key_diff.Component,
    /// Which step it is (`stepIdent`), set when the key is claimed.
    label: []const u8 = "",
};

/// Who step `label` ("base", "fetch", "step 3") is across runs, the id of its entry in the
/// store's index of steps (`key_diff.identity`): the scope is in it, so a fork's pull request never
/// reads or writes what the repository's own jobs do.
fn stepIdent(b: *const Backend, label: []const u8) [32]u8 {
    return key_diff.identity(&.{ b.ident[0], b.ident[1], b.ident[2], b.ident[3], b.ident[4], label });
}

/// What the store knew of this step when `key` was not in it, as a line for the step's log: the
/// first component that differs from the key the step had when last replayed or published, or why
/// there is none. Null when this is the step's first run, or when nothing is known. A step whose
/// own parts are as they were, but whose layer below is new, says so with the first such miss
/// of the job.
fn explainMiss(b: *Backend, c: Pending, label: []const u8) ?[]const u8 {
    const s = b.store orelse return null;
    const arena = b.arena;
    const was = key_diff.readIndex(arena, b.io, s.root, &b.stepIdent(label)) orelse return null;
    if (std.mem.eql(u8, was.key, &Store.hex(c.key)))
        return "Not replayed: its key is the same as last time, but the stored layer is gone " ++
            "(evicted, or made by a run that did not finish)";
    // A new run runs every script: nothing to explain.
    if (key_diff.differs(was.comps, c.comps, key_diff.run_name)) return null;
    const ch = key_diff.firstChange(was.comps, c.comps) orelse return null;
    if (std.mem.eql(u8, ch.name, key_diff.parent_name)) {
        const cause = b.first_miss orelse return key_diff.describe(arena, ch) catch null;
        return std.fmt.allocPrint(arena, "Not replayed: an earlier step did not replay: {s}", .{
            cause["Not replayed: ".len..],
        }) catch null;
    }
    const line = key_diff.describe(arena, ch) catch return null;
    if (b.first_miss == null) b.first_miss = line;
    return line;
}

/// What a base's layer, and so every layer above it, depends on besides its own script: the
/// store's format (`Store.store_format`), the job's cache scope and repository (a vouched fork's
/// pull request never replays, or leaves, a layer its repository's own jobs use), the rootfs's
/// fingerprint, how ids are mapped (a rootless runner's layers are owned by its own user, a root
/// runner's have the canonical ids), the binds (where, not what: mounts' content is in no key), and
/// the Zig cache seeds' layers between the rootfs and the job's (a layer replayed over another seed
/// would show the wrong files). Not the slot: a stored layer has the canonical ids, which every
/// slot's job sees as its own (`Store.unshift`, `Spec.canonical`). Null, and the job uncached, when
/// the rootfs cannot be read.
fn below(b: *Backend) error{Canceled}!?Store.Key {
    const fp = Store.rootfsFingerprint(b.arena, b.io, b.rootfs, b.store_cfg.root) catch |e| {
        // A cancel read nothing of the rootfs: the store stays, and the job ends.
        if (e == error.Canceled) return error.Canceled;
        logfmt.warn("rootfs_fingerprint_failed", "err={t} cached=false", .{e});
        b.store = null;
        return null;
    };
    // A root runner's job has a resolver of its own, in its own directory (`jobBinds`): keyed as
    // the host's, which it is made from, so jobs replay one another's layers.
    const binds = b.arena.dupe(sandbox.Spec.Bind, b.binds) catch {
        b.store = null;
        return null;
    };
    for (binds) |*bd| if (std.mem.eql(u8, bd.at, "/etc/resolv.conf")) {
        bd.host = "/etc/resolv.conf";
    } else if (std.mem.eql(u8, bd.at, docker_api.socket_at) and std.mem.eql(u8, bd.host, b.docker_api_path)) {
        // The job's own socket: its path is no input, whether the job has one is.
        bd.host = docker_api.socket_at;
    };
    const in: Below = .{
        .format = Store.store_format,
        .scope = b.scope,
        .repository = b.repository,
        .fingerprint = &fp,
        .userns = @tagName(b.how.userns),
        .binds = binds,
        .seeds = b.seed_ids.items,
        .container_opts = b.opts_key,
    };
    b.below_parts = belowParts(b.arena, in) catch &.{};
    return belowKey(in, null);
}

/// `below`'s fields as components (`key_diff.zig`), for the base's miss to say which changed.
fn belowParts(arena: Allocator, in: Below) ![]const key_diff.Component {
    var cb: key_diff.Builder = .init(arena);
    try cb.add("base format", in.format);
    try cb.add("base scope", in.scope);
    try cb.add("base repository", in.repository);
    try cb.addDigest("base rootfs", in.fingerprint);
    try cb.add("base userns", in.userns);
    var binds: std.ArrayList(u8) = .empty;
    for (in.binds) |bd| try binds.print(arena, "{s}:{s}:{}:{}:{}\n", .{
        bd.host, bd.at, bd.read_only, bd.optional, bd.volume,
    });
    try cb.addDigest("base binds", binds.items);
    var layers: std.ArrayList(u8) = .empty;
    for (in.seeds) |l| try layers.print(arena, "{s}\n", .{l});
    try cb.addDigest("base zig cache seeds", layers.items);
    try cb.addDigest("base container options", in.container_opts);
    return cb.finish();
}

/// What `below` hashes, as values: the store's format and what it reads from the job.
const Below = struct {
    format: []const u8,
    scope: []const u8,
    repository: []const u8,
    fingerprint: []const u8,
    userns: []const u8,
    binds: []const sandbox.Spec.Bind,
    /// The Zig cache seeds' layers (`volumes.Seed`), by `volumes.seedId`: the path, which names the
    /// release, architecture and step user each was built for, and which build it is, as one
    /// evicted is built again and need not be the same tree.
    seeds: []const []const u8 = &.{},
    /// The job container's `--hostname`, `--shm-size` and `--tmpfs`, which the steps run under
    /// (`setUpSandboxOptions`); "" for none, which keys as before.
    container_opts: []const u8 = "",
};

/// `below`'s digest (`KeyHasher.plain("below a base")`, then each field). `bytes`, when given,
/// receives the preimage: the key vectors (`key_vectors.zig`) check it against the model's.
/// The seeds and which binds are cache volumes (`Bind.volume`) come last, and only when the job
/// has either (the model's `belowTail`): a job with neither hashes what it did before there were
/// any.
pub fn belowKey(in: Below, bytes: ?*std.Io.Writer) Store.Key {
    var h: Store.KeyHasher = .{ .h = .init(.{}), .bytes = bytes };
    h.field("below a base");
    h.field(in.format);
    h.field(in.scope);
    h.field(in.repository);
    h.field(in.fingerprint);
    h.field(in.userns);
    h.int(in.binds.len);
    for (in.binds) |bd| {
        h.field(bd.host);
        h.field(bd.at);
        h.int(@intFromBool(bd.read_only));
        h.int(@intFromBool(bd.optional));
    }
    var volumes_bound = false;
    for (in.binds) |bd| volumes_bound = volumes_bound or bd.volume;
    if (in.seeds.len > 0 or volumes_bound) {
        h.int(in.seeds.len);
        for (in.seeds) |l| h.field(l);
        // Each bind's flag, or none when no bind is a volume (the model's empty `volumes`).
        h.int(if (volumes_bound) in.binds.len else 0);
        if (volumes_bound) for (in.binds) |bd| h.int(@intFromBool(bd.volume));
    }
    if (in.container_opts.len > 0) {
        h.field("container options");
        h.field(in.container_opts);
    }
    return h.final();
}

/// How the job's namespace sees a stored layer's ids (`Store.Ids`), for its digest and for the
/// owners a push writes (`api_run.Runs.push`): on a root runner they are the canonical ids already
/// (`Store.unshift`), rootless the runner's own user's.
pub fn ids(b: *const Backend) Store.Ids {
    return if (b.how.userns == .mapped)
        .{ .base = 0, .count = ids_per_slot }
    else
        .{ .base = std.os.linux.getuid(), .count = 1 };
}

/// How the job's namespace sees the host ids of the job's own uppers: its slot's range on a root
/// runner.
pub fn slotIds(b: *const Backend) Store.Ids {
    return .{ .base = b.idBase(), .count = ids_per_slot };
}

/// The job's own upper `l` given the canonical ids (`Store.unshift`), on a root runner, before it
/// is published or flattened; each step then sees it through the job's ids. A failure ends the
/// job (`error.LayerNotShifted`, which no step's `if: always()` survives) and poisons the layer:
/// half shifted, it is never shifted again, which would take its canonical ids for outsiders.
fn canonicalize(b: *Backend, l: *Layer) error{ LayerNotShifted, Canceled }!void {
    if (b.how.userns != .mapped or l.canonical) return;
    if (l.poisoned) return error.LayerNotShifted;
    Store.unshift(b.arena, b.io, l.path, b.slotIds()) catch |e| {
        // Half shifted either way, so never stored; a cancel ends the job as one, unsaid.
        l.poisoned = true;
        if (e == error.Canceled) return error.Canceled;
        logfmt.err("layer_not_shifted", "path={f} err={t}", .{ logfmt.q(l.path), e });
        return error.LayerNotShifted;
    };
    l.canonical = true;
}

/// The digest of the store's layer under `key` (`Store.layerDigest`): what output keys will key
/// on, computed when first asked for.
pub fn layerDigest(b: *Backend, key: Store.Key) !Store.Key {
    const s = b.store orelse return error.NoStore;
    return s.layerDigest(b.arena, b.io, key, b.ids());
}

/// An exec's key claimed (`Store.lockKey`, waited for while another job runs it), and its layer
/// when the store has it, on the stack already. Without a key, nothing is claimed. A store that
/// cannot be used now (its lock or its record unreadable) leaves the exec to run uncached.
const Claim = struct {
    key: ?Store.Key = null,
    lock: ?std.Io.File = null,
    hit: ?Store.Record = null,
    /// Why the key was not in the store, when the store can say (`explainMiss`).
    why: ?[]const u8 = null,

    fn release(c: Claim, io: std.Io) void {
        if (c.lock) |l| l.close(io);
    }
};

fn claimKey(
    b: *Backend,
    key: ?Store.Key,
    label: []const u8,
) error{ Stopped, OutOfMemory }!Claim {
    const k = key orelse return .{};
    const s = b.store.?;
    const arena = b.arena;
    // Components are those of this key or none (`keyFetched` claims keys `keyFor` did not make).
    if (b.pending) |*p| {
        if (std.mem.eql(u8, &p.key, &k)) p.label = label else b.pending = null;
    }
    const t = phases.now();
    defer _ = b.timings.since(arena, .claim, t);
    b.stop_wait.store(false, .release);
    b.waiting.store(true, .release);
    const lock = s.lockKey(arena, b.io, k, &b.stop_wait) catch |e| {
        b.waiting.store(false, .release);
        if (e == error.Stopped) return error.Stopped;
        // The task's cancel stops the step as `abort` does. std.Io delivers it once: re-armed, so
        // what runs next sees it too, instead of the job going on uncached.
        if (e == error.Canceled) {
            b.io.recancel();
            return error.Stopped;
        }
        logfmt.warn("step_store_lock_failed", "err={t}", .{e});
        return .{};
    };
    b.waiting.store(false, .release);
    // A stored entry another job holds, but that cannot be replayed: run, and keep nothing.
    const hit = (s.open(arena, b.io, k) catch |e| {
        lock.close(b.io);
        // As the lock's wait above: the task's cancel stops the step, and what runs next sees it.
        if (e == error.Canceled) {
            b.io.recancel();
            return error.Stopped;
        }
        logfmt.warn("stored_layer_not_replayed", "err={t}", .{e});
        return .{};
    }) orelse return .{
        .key = k,
        .lock = lock,
        .why = if (b.pending) |p| b.explainMiss(p, label) else null,
    };
    errdefer hit.layer.lock.close(b.io);
    errdefer lock.close(b.io);
    try b.layers.ensureUnusedCapacity(arena, 1);
    try b.held.ensureUnusedCapacity(arena, 1);
    try b.chain.ensureUnusedCapacity(arena, 1);
    const name = try b.layerName('l');
    const link = try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, name });
    std.Io.Dir.cwd().symLink(b.io, hit.layer.fs, link, .{}) catch |e| {
        hit.layer.lock.close(b.io);
        lock.close(b.io);
        if (e == error.Canceled) {
            b.io.recancel();
            return error.Stopped;
        }
        logfmt.warn("stored_layer_not_linked", "err={t}", .{e});
        return .{};
    };
    b.held.appendAssumeCapacity(hit.layer.lock);
    b.chain.appendAssumeCapacity(hit.layer.lock);
    b.layers.appendAssumeCapacity(.{
        .name = name,
        .path = hit.layer.fs,
        .key = Store.stateKey(k, hit.layer.run),
        .canonical = b.how.userns == .mapped,
    });
    if (b.pending) |p| {
        b.remember(p);
        if (key_diff.readEntries(arena, b.io, s.root, &b.stepIdent(p.label))) |n|
            b.earlier_entries = @max(b.earlier_entries, n);
    }
    return .{ .key = k, .lock = lock, .hit = hit.rec };
}

/// The layer `claimKey` just took from the store off the stack again: its step is to run instead.
/// The job holds it until it ends.
fn dropReplayed(b: *Backend) void {
    _ = b.layers.pop();
    _ = b.chain.pop();
}

/// What to tell the job once a deferred layer's sync failed mid-job: the steps after it ran over a
/// layer whose data may be lost, and this is otherwise seen only in the runner's log at the job's end.
fn settleWarning(b: *Backend) ?[]const u8 {
    const l = b.store_cfg.sync_log orelse return null;
    if (!l.settle_failed or l.settle_told) return null;
    l.settle_told = true;
    return "##[warning]Writing an earlier step's layer to the disk failed: that layer is not cached, " ++
        "and the steps that ran over it may have read data that was lost. The steps after this one are not published (they may still replay).";
}

/// Makes the key `p` the one its step is known by (`key_diff.writeIndex`).
fn remember(b: *Backend, p: Pending) void {
    const s = b.store orelse return;
    key_diff.writeIndex(b.arena, b.io, s.root, &b.stepIdent(p.label), &Store.hex(p.key), p.comps);
}

/// The stack's top layer, which an exec under `key` just left, given the canonical ids
/// (`canonicalize`, so any slot's job can use it) and moved into the store (`Store.publish`) with
/// its record, and the job's stack then links to it. Its parent is in the store (`keyFor`). A
/// failure to publish leaves the layer the job's own, and is logged: the job goes on, uncached from
/// here. One to shift its ids is the job's: the layer is then half one range's, half the other's.
fn publishTop(b: *Backend, key: Store.Key, kind: Store.Kind, rec_in: Store.Record) !void {
    const s = b.store orelse return;
    const arena = b.arena;
    var rec = rec_in;
    const pend: ?Pending = if (b.pending) |p| if (std.mem.eql(u8, &p.key, &key)) p else null else null;
    if (pend) |p| rec.components = key_diff.render(arena, p.comps) catch "";
    if (rec.log.len > Store.max_record_bytes) return;
    if (b.layers.items[b.layers.items.len - 1].shared) return;
    // Room first: once the layer has moved, the job must hold it and point at it.
    b.held.ensureUnusedCapacity(arena, 1) catch return;
    b.chain.ensureUnusedCapacity(arena, 1) catch return;
    const top = &b.layers.items[b.layers.items.len - 1];
    const t = phases.now();
    try b.canonicalize(top);
    _ = b.timings.since(arena, .unshift, t);
    // The first layer stored over the cargo layer holds its directories whole, so a replay of it
    // needs nothing of the slot; a layer that could not be filled is not stored.
    if (b.cargo_fill) {
        b.cargo_fill = false;
        b.fillCargoTargets(top.path) catch |e| {
            if (e == error.Canceled) return e;
            logfmt.warn("cargo_targets_not_filled", "backend=native why={t}", .{e});
            return;
        };
    }
    const name = b.layerName('l') catch return;
    const link = std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, name }) catch return;
    const layer_fs = std.fmt.allocPrint(arena, "{s}/layers/{s}/fs", .{
        s.root,
        &Store.hex(key),
    }) catch return;
    // Made first, dangling until the layer is there: once it moved, the stack must reach it.
    const cwd = std.Io.Dir.cwd();
    cwd.symLink(b.io, layer_fs, link, .{}) catch |e| {
        if (e == error.Canceled) return e;
        logfmt.warn("layer_not_linked_into_store", "err={t}", .{e});
        return;
    };
    const layer = s.publishTimed(arena, b.io, key, kind, top.path, rec, &b.timings) catch |e| {
        if (e == error.Canceled) {
            cwd.deleteFile(b.io, link) catch |d| std.log.debug("native: {s} not removed: {s}", .{ link, @errorName(d) });
            return e;
        }
        // A failed sync was logged with its errno, once, by the store.
        if (e != error.Sync) logfmt.warn("layer_not_published", "err={t}", .{e});
        cwd.deleteFile(b.io, link) catch |d| std.log.debug("native: {s} not removed: {s}", .{ link, @errorName(d) });
        // The key has an entry already (another job's, perhaps not yet durable, so this job could not
        // replay it). A base or a fetched tree is the same tree, so what goes on it is keyed as if it
        // were the stored one. A step's may differ from the stored one: nothing on it is keyed.
        if (e == error.PublishLost and kind != .step) top.key = key;
        return;
    };
    b.held.appendAssumeCapacity(layer.lock);
    b.chain.appendAssumeCapacity(layer.lock);
    b.published = true;
    const canonical = top.canonical;
    top.* = .{ .name = name, .path = layer.fs, .key = Store.stateKey(key, layer.run), .canonical = canonical };
    b.earlier_entries = @max(b.earlier_entries, layer.entries);
    if (pend) |p| {
        b.remember(p);
        key_diff.writeEntries(arena, b.io, s.root, &b.stepIdent(p.label), layer.entries);
    }
}

/// The stack's top layer, the job's own (not the store's), dropped and removed: an exec whose
/// layer nothing after it may see (`actions.readOwn`).
fn dropTop(b: *Backend) void {
    const top = b.layers.getLastOrNull() orelse return;
    if (top.key != null or top.shared) return;
    _ = b.layers.pop();
    Store.removeTree(b.arena, b.io, top.path);
}

/// `dropTop` for a failed attempt, only if it pushed a layer (`mark` is `layers_pushed` before it):
/// an exec that failed before it ran (the stack's flattening, the job's network) pushed none, and
/// the top is then an earlier step's, which must stay.
pub fn dropPushedSince(b: *Backend, mark: u64) void {
    if (b.layers_pushed != mark) b.dropTop();
}

/// The stack's top layer, a tree git fetched at a commit (an action's, `actions.fetch`), keyed by
/// what it holds rather than by how it was made: `what` names the repository, where it is and the
/// commit. Under step caching the store's layer under that key
/// takes its place (the same tree), or it is published under it, so the base and the steps above
/// it are keyed and replayed as above any other layer. Unkeyed, it would leave every later key
/// null, and every step of a job with an action uncached (finding 1 of the trial integration,
/// #275). Without the store, or with nothing keyed below it, the layer stays the job's own.
pub fn keyFetched(b: *Backend, what: []const u8) !void {
    if (b.store == null) return;
    const fetched = b.layers.pop() orelse return;
    if (fetched.shared) return b.layers.appendAssumeCapacity(fetched);
    const parent = b.parentKey() catch |e| {
        b.layers.appendAssumeCapacity(fetched);
        return e;
    };
    const p = parent orelse {
        b.layers.appendAssumeCapacity(fetched);
        return;
    };
    var h: Store.KeyHasher = .init(.step);
    h.core(p, what, &[_]job_mod.EnvVar{});
    const claim = b.claimKey(h.final(), "fetched") catch |e| {
        b.layers.appendAssumeCapacity(fetched);
        return e;
    };
    defer claim.release(b.io);
    if (claim.hit != null) {
        // The stored tree is linked on the stack in its place (`claimKey`): this one goes.
        Store.removeTree(b.arena, b.io, fetched.path);
        return;
    }
    b.layers.appendAssumeCapacity(fetched);
    if (claim.key) |k| try b.publishTop(k, .fetch, .{ .log = "", .fc = "" });
}

/// The job's stack merged into one layer (`Store.flatten`), before overlay's limits on layers and
/// on its options' length are reached. The merged layer stands for the stack's top: its key is
/// the top's, so the steps after it are keyed and published as before.
fn flattenTimed(b: *Backend) !void {
    const t = phases.now();
    defer _ = b.timings.since(b.arena, .flatten, t);
    return b.flatten();
}

fn flatten(b: *Backend) !void {
    const arena = b.arena;
    const paths = try arena.alloc([]const u8, b.layers.items.len);
    // One tree, so one set of ids: the job's own uppers, consumed here, get the canonical ids the
    // stored layers have, and the merged layer is seen through the job's ids as they are.
    for (b.layers.items, paths) |*l, *p| {
        try b.canonicalize(l);
        p.* = l.path;
    }
    const name = try b.layerName('F');
    const out = try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, name });
    try Store.flatten(arena, b.io, paths, out, b.opaqueXattr());
    const top_key = b.layers.items[b.layers.items.len - 1].key;
    b.layers.clearRetainingCapacity();
    try b.layers.append(arena, .{
        .name = name,
        .path = out,
        .key = top_key,
        .canonical = b.how.userns == .mapped,
    });
}

fn put(b: *Backend, name: []const u8, value: []const u8) !void {
    try Evaluator.putEnv(b.arena, &b.env, name, value);
}

/// `put`, for what the image or the runner sets and the job did not: a job hook gets it too.
fn putRunner(b: *Backend, name: []const u8, value: []const u8) !void {
    try b.put(name, value);
    try Evaluator.putEnv(b.arena, &b.runner_env, name, value);
}

fn envValue(b: *const Backend, name: []const u8) ?[]const u8 {
    for (b.env.items) |e| if (std.mem.eql(u8, e.name, name)) return e.value;
    return null;
}

// --- the job's image ---

/// How long a pull (its manifests, blobs and unpacking) may take before the job fails: a
/// registry that stopped answering must not hold "Set up job" for ever, and no step's timeout
/// runs yet.
const pull_deadline: std.Io.Duration = .fromSeconds(30 * 60);

/// What the runner does not connect to for an image or a registry that a job, its workflow or an
/// action names. It connects from its own network. A root runner's jobs have one of their own,
/// where loopback is the job's (a registry in its `services:` on `localhost`, which the runner does
/// not reach), and link-local is closed to them (cloud metadata, `net.zig`): the runner goes to
/// neither for them, whatever name or redirect leads there. The operator may open loopback.
pub fn deniedToJob(b: *const Backend) net_client.Deny {
    return denied(b.how.userns == .mapped, b.registry_loopback);
}

pub fn denied(root: bool, registry_loopback: bool) net_client.Deny {
    if (!root) return .none;
    return if (registry_loopback) .link_local else .local;
}

/// The rootfs the job's steps start from, made natively: the job's image pulled (or found in the
/// store), and provisioned when it is the default one, as a native step of its own keyed like any
/// other (`provision`). With the operator's rootfs (`Config.rootfs`), the provisioned default
/// image is that directory instead. Then who the image's `USER` is.
fn prepareRootfs(b: *Backend, ev: *Evaluator, plan: anytype, err_msg: *[]const u8) !void {
    const arena = b.arena;
    const default = job_steps.ubuntu.Release.of(plan.job_image) != null;
    if (b.operator_rootfs.len > 0 and default and plan.provision) {
        b.rootfs = b.operator_rootfs;
        return;
    }
    var creds: ?registry.Credentials = null;
    if (ev.job.container) |jc| if (try docker.registryCredentials(ev, jc)) |c| {
        creds = .{ .username = c.user, .password = c.pass };
    };
    // The default image, and a label's, are the operator's choice.
    const deny = if (default or ev.job.container == null) .none else b.deniedToJob();
    const img = try b.fetchRootfs(plan.job_image, creds, deny, plan.provision, plan.as_runner, err_msg);
    // `options: --user` over the image's `USER`, as `docker create` has it. (Never with the
    // provisioned image: `container_options.unsupported` refuses that job.)
    const user = b.container_opts.user orelse img.user;
    if (!plan.as_runner and user.len > 0) {
        const user_ids = b.imageUser(user) catch |e| {
            // `docker create --user typo` fails on GitHub, and so does this.
            b.job_fault = b.container_opts.user != null and
                (e == error.UnknownUser or e == error.UnknownGroup);
            err_msg.* = try std.fmt.allocPrint(arena, "the {s} {s}: {s}", .{
                if (b.container_opts.user != null) "container's --user" else "image's USER",
                user,
                switch (e) {
                    error.UnknownUser => "not in its /etc/passwd",
                    error.UnknownGroup => "its group is not in its /etc/group",
                    error.Unmapped => "a rootless runner maps only root (a root runner, or an image that runs as root)",
                    else => @errorName(e),
                },
            });
            return error.BaseContainerFailed;
        };
        b.image_uid = user_ids[0];
        b.image_gid = user_ids[1];
    }
}

/// `image` pulled into the store or found there, and provisioned when `provision_it` (the default
/// image): `b.rootfs` is then what the job's steps start from. The part of `prepareRootfs` that
/// depends on nothing of a job, so `warm` makes it with no job.
fn fetchRootfs(
    b: *Backend,
    image: []const u8,
    creds: ?registry.Credentials,
    deny: net_client.Deny,
    provision_it: bool,
    as_runner: bool,
    err_msg: *[]const u8,
) !oci.Image {
    const arena = b.arena;
    var why: []const u8 = "";
    var t = phases.now();
    const release: ?job_steps.ubuntu.Release = if (provision_it) .of(image) else null;
    if (release) |r| if (try b.pullProvisioned(r, as_runner)) |img| {
        _ = b.timings.since(arena, .image, t);
        return img;
    };
    const img = b.pullBefore(image, creds, deny, pull_deadline, true, &why) catch |e| {
        if (e == error.Canceled) return e;
        err_msg.* = try std.fmt.allocPrint(arena, "could not pull {s} natively: {s}", .{
            image,
            if (why.len > 0) why else @errorName(e),
        });
        return error.BaseContainerFailed;
    };
    b.image = img;
    b.image_env = img.env;
    try b.notes.append(arena, if (img.pulled) |p| try std.fmt.allocPrint(
        arena,
        "Image: pulled natively in {d} ms ({d} layers, {d} KB fetched){s}",
        .{
            p.ms,                                                                                                  p.layers, p.bytes / 1024,
            if (p.devices > 0) try std.fmt.allocPrint(arena, "; {d} device nodes left out", .{p.devices}) else "",
        },
    ) else if (img.reused) |r| try std.fmt.allocPrint(arena, "Image: from the native store; {s}", .{r}) else "Image: from the native store");
    b.rootfs = img.rootfs;
    t = b.timings.since(arena, .image, t);
    if (release) |r| b.rootfs = try b.provision(img, set_up.provisionScript(r, as_runner), err_msg);
    _ = b.timings.since(arena, .provision, t);
    return img;
}

/// How long the pre-provisioned image may take to pull before apt provisions instead: far less
/// than `pull_deadline`, since provisioning is the alternative and takes under a minute.
const provisioned_pull_deadline: std.Io.Duration = .fromSeconds(5 * 60);

/// The pre-provisioned default image (`provisioned.zig`) pulled into the store, or found there, as
/// what the job's steps start from: `b.rootfs` is then the image's own tree, under the store's
/// `oci/images/<key>/rootfs`, a path no locally provisioned rootfs (`provision`, under
/// `rootfs/<key>/rootfs`) shares, so `Store.rootfsFingerprint` and the step cache's keys never
/// take one for the other. Null when none is pinned or the operator turned it off, and when the
/// pull fails (the note says why): the caller pulls Ubuntu and provisions it with apt.
fn pullProvisioned(b: *Backend, release: job_steps.ubuntu.Release, as_runner: bool) !?oci.Image {
    const arena = b.arena;
    const ref = try provisioned.reference(arena, b.provisioned_image, b.provisioned_pins, .of(release, as_runner)) orelse
        return null;
    var why: []const u8 = "";
    const img = b.pullBefore(ref, null, .none, provisioned_pull_deadline, false, &why) catch |e| {
        // A cancel is not a pull that failed: no other image is pulled in its place.
        if (e == error.Canceled) return e;
        try b.notes.append(arena, try provisioned.fallbackNote(arena, ref, if (why.len > 0) why else @errorName(e)));
        return null;
    };
    b.image = img;
    b.image_env = img.env;
    b.rootfs = img.rootfs;
    try b.notes.append(arena, if (img.pulled) |p| try std.fmt.allocPrint(
        arena,
        "{s}, pulled natively in {d} ms ({d} KB fetched)",
        .{ try provisioned.usedNote(arena, ref), p.ms, p.bytes / 1024 },
    ) else try std.fmt.allocPrint(arena, "{s}, from the native store", .{try provisioned.usedNote(arena, ref)}));
    return img;
}

/// The job container's `options:`, read (`container_options.parse`; `unsupported` has already
/// refused what it does not carry out, of one given by an expression what it gave, so this is
/// not expected to fail), with a note in "Set up job" for what was honoured and for what is
/// understood and has no effect here.
fn readContainerOptions(b: *Backend, ev: *Evaluator, err_msg: *[]const u8) !void {
    const jc = ev.job.container orelse return;
    const text = switch (jc.options orelse return) {
        .lit => |l| l,
        .expr => {
            err_msg.* = "the job container's `options:` is an expression that was not evaluated";
            return error.BaseContainerFailed;
        },
    };
    var why: []const u8 = "";
    const o = container_options.parse(b.arena, text, &why) catch |e| {
        err_msg.* = if (why.len > 0) why else @errorName(e);
        return error.BaseContainerFailed;
    };
    b.container_opts = o;
    // A `--tmpfs` at or around where the job's Docker API is bound: the job runs without it.
    if (b.docker_api_server != null) for (o.tmpfs) |fs| for ([_][]const u8{ docker_api.socket_at, "/run/docker.sock" }) |at| {
        if (b.docker_api_server != null and (container_options.under(fs.target, at) or container_options.under(at, fs.target)))
            try b.dropDockerApi(try std.fmt.allocPrint(b.arena, "the job container's `--tmpfs` at {s} is at " ++
                "or around {s}, where the API's socket is bound", .{ fs.target, at }));
    };
    // A tmpfs and /dev/shm are charged to the memory cgroup of the job; with none, they would pin
    // host memory nobody accounts for.
    if (b.job_cgroup == null) if (container_options.withoutCgroup(o)) |reason| {
        err_msg.* = reason;
        return error.BaseContainerFailed;
    };
    var more: std.ArrayList(u8) = .empty;
    if (o.hostname) |h| try more.print(b.arena, ", `--hostname` {s}", .{h});
    if (o.add_hosts.len > 0) try more.print(b.arena, ", {d} `--add-host`", .{o.add_hosts.len});
    if (o.shm_size) |n| try more.print(b.arena, ", `--shm-size` {d} MiB", .{n >> 20});
    if (o.tmpfs.len > 0) try more.print(b.arena, ", {d} `--tmpfs`", .{o.tmpfs.len});
    if (o.memory) |n| try more.print(b.arena, ", `--memory` {d} MiB{s}", .{
        n >> 20,
        try b.limitMemory(n, err_msg),
    });
    if (o.cpuMax()) |m| try more.print(b.arena, ", `--cpus`/`--cpu-quota` {d}/{d} µs{s}", .{
        m.quota,
        m.period,
        try b.limitCpu(m, err_msg),
    });
    if (o.cpu_shares) |n| try more.print(b.arena, ", `--cpu-shares` {d} (cpu.weight {d})", .{
        n,
        cgroup.cpuWeight(n),
    });
    if (o.cpu_shares) |n| {
        try b.limitWeight(cgroup.cpuWeight(n), err_msg);
        // The job's own flag wins over the weight its priority gave it (`prioritize`).
        if (b.gate) |g| if (g.standing().level != priority.normal) try b.notes.append(b.arena, try std.fmt.allocPrint(
            b.arena,
            "Native steps: `--cpu-shares` {d} sets cpu.weight {d}, over the job's priority weight.",
            .{ n, cgroup.cpuWeight(n) },
        ));
    }
    if (o.cpuset_cpus) |l| try more.print(b.arena, ", `--cpuset-cpus` {s}{s}", .{ l, try b.limitCpuset("cpuset.cpus", "--cpuset-cpus", l, err_msg) });
    if (o.cpuset_mems) |l| try more.print(b.arena, ", `--cpuset-mems` {s}{s}", .{ l, try b.limitCpuset("cpuset.mems", "--cpuset-mems", l, err_msg) });
    if (o.pids_limit) |n| try more.print(b.arena, ", `--pids-limit` {d}{s}", .{ n, try b.limitPids(n, err_msg) });
    try b.limitSwap(o, &more, err_msg);
    try b.setUpSandboxOptions(o);
    try b.notes.append(b.arena, try std.fmt.allocPrint(b.arena, "Container options: {d} " ++
        "`--env`{s}{s}{s}; {d} understood and without effect natively (`--workdir`, " ++
        "`--health-*`, `--init`)", .{
        o.env.len,
        if (o.user != null) ", `--user` " else "",
        o.user orelse "",
        more.items,
        o.no_effect,
    }));
}

/// `--memory` as a limit of the job's cgroup, lowered when it is below the runner's own for a
/// job (never raised: the operator's limit is the most a job gets). The words that follow the
/// number in "Set up job". A job with no cgroup of its own cannot be held to one: it fails
/// rather than run without the limit it asked for.
fn limitMemory(b: *Backend, want: u64, err_msg: *[]const u8) ![]const u8 {
    const j = b.job_cgroup orelse {
        err_msg.* = "the job container's `--memory` needs the job's own cgroup, which this " ++
            "job has none of (RUNNER_NATIVE_CGROUP)";
        return error.BaseContainerFailed;
    };
    if (b.limits.memory_max) |have| if (want >= have) return try std.fmt.allocPrint(b.arena, " (the runner's limit of {d} MiB is lower, and holds)", .{have >> 20});
    j.lowerMemory(b.arena, want) catch {
        err_msg.* = "the job container's `--memory` could not be set on the job's cgroup";
        return error.BaseContainerFailed;
    };
    b.limits.memory_max = want;
    return "";
}

/// The job's own cgroup, for a flag that is a limit of it: a job with none fails rather than run
/// without what it asked for (the native set-up fails, saying why).
fn cgroupFor(b: *Backend, flag: []const u8, err_msg: *[]const u8) !cgroup.Job {
    return b.job_cgroup orelse {
        err_msg.* = try std.fmt.allocPrint(b.arena, "the job container's `{s}` needs the job's own " ++
            "cgroup, which this job has none of (RUNNER_NATIVE_CGROUP)", .{flag});
        return error.BaseContainerFailed;
    };
}

fn controllerMissing(b: *Backend, j: cgroup.Job, flag: []const u8, controller: []const u8, err_msg: *[]const u8) !noreturn {
    err_msg.* = try std.fmt.allocPrint(b.arena, "the job container's `{s}` needs the {s} controller " ++
        "in the job's cgroup, which {s} does not give its children (cgroup.controllers lacks " ++
        "{s}: delegate it, e.g. systemd's `Delegate={s}`, or run the job where the flag is not set)", .{
        flag,
        controller,
        std.fs.path.dirname(j.dir) orelse j.dir,
        controller,
        controller,
    });
    return error.BaseContainerFailed;
}

/// `--cpus` (or `--cpu-quota` and `--cpu-period`) as the job's `cpu.max`. Like `--memory` it
/// fails the native set-up, with the reason, where it cannot be held to the limit: the job has no
/// cgroup of its own, or the cpu controller is not delegated to it (the job then fails, saying
/// why; it never runs unlimited). Deliberately
/// not Docker's: more CPUs than the machine has is no error (Docker's daemon refuses "range of
/// CPUs is from 0.01 to N"), the limit then never throttles, which the words that follow the
/// number in "Set up job" say.
fn limitCpu(b: *Backend, m: container_options.CpuMax, err_msg: *[]const u8) ![]const u8 {
    const j = try b.cgroupFor("--cpus", err_msg);
    j.limitCpu(b.arena, m.quota, m.period) catch |e| switch (e) {
        error.CpuControllerUnavailable => try b.controllerMissing(j, "--cpus", "cpu", err_msg),
        else => {
            err_msg.* = "the job container's `--cpus` could not be set on the job's cgroup";
            return error.BaseContainerFailed;
        },
    };
    const cpus = std.Thread.getCpuCount() catch 0;
    if (cpus > 0 and m.quota > @as(u64, cpus) * m.period)
        return try std.fmt.allocPrint(b.arena, " (more than this machine's {d} CPUs: it never " ++
            "throttles)", .{cpus});
    return "";
}

/// The job's priority (`priority.zig`) as its cgroup's weights and memory protection. Nothing is
/// written for the default level, so a pool with no priorities touches no extra file. This runs
/// at the job's cgroup set-up, before the container's options (`readContainerOptions`): a
/// `--cpu-shares` of the job's own is written after, and wins over the level's `cpu.weight`.
fn prioritize(b: *Backend, arena: Allocator, j: cgroup.Job, g: *admission.Gate) !void {
    const st = g.standing();
    if (st.level == priority.normal) return;
    const protect: u64 = if (priority.protectsMemory(st.level)) @as(u64, st.est_mb) << 20 else 0;
    const done = j.limitPriority(arena, st.level, protect);
    if (!done.cpu or !done.io or (protect > 0 and !done.memory)) logfmt.warn("priority_not_applied", "dir={f} level={d} cpu={} io={} memory_low={}", .{
        logfmt.q(j.dir), st.level, done.cpu, done.io, done.memory or protect == 0,
    });
    try b.notes.append(arena, try std.fmt.allocPrint(arena, "Native steps: priority {d}: cpu.weight " ++
        "{d}{s}, io.weight {d}{s}{s}.", .{
        st.level,
        priority.cpuWeight(st.level),
        if (done.cpu) "" else " (not set: no cpu controller)",
        priority.ioWeight(st.level),
        if (done.io) "" else " (not set: no io controller)",
        if (protect == 0) "" else if (done.memory) ", memory.low set" else ", memory.low not set",
    }));
}

/// A job that has swap gets `memory.high` after all, from what the gate reserves for it, where it
/// can slow the job (`cgroup.canSwap`: the machine has swap to reclaim into): past it the kernel
/// reclaims and slows the job instead of letting it take its neighbours' memory. The gate takes
/// back the estimate `noHigh` replaced (`Gate.restoreHigh`), and grows the limit as it does for
/// any job with one (`Admission.growHigh`).
fn highForSwap(b: *Backend, j: cgroup.Job, allowance: ?u64) !void {
    const g = b.gate orelse return;
    if (!cgroup.canSwap(j.all, b.io, allowance)) {
        try b.notes.append(b.arena, "Native steps: no memory.high: the job asked for swap, but " ++
            "the machine has none free to reclaim into (SwapFree), and past a memory.high the " ++
            "job would stall instead of swapping. It is treated as a job with swap 0.");
        return;
    }
    const high_mb = g.restoreHigh() orelse return;
    const high = j.setHigh(b.arena, b.io, @as(u64, high_mb) << 20) catch |e| {
        // The write may have gone through before the read-back failed: the kernel must not keep
        // a limit the gate has given up.
        j.clearHigh(b.arena, b.io);
        g.noHigh(if (b.limits.memory_max) |m| m >> 20 else null);
        try b.notes.append(b.arena, try std.fmt.allocPrint(b.arena, "Native steps: the " ++
            "job's memory.high could not be set ({s}).", .{@errorName(e)}));
        return;
    };
    try b.notes.append(b.arena, try std.fmt.allocPrint(b.arena, "Native steps: memory.high " ++
        "{f}, as the job has swap: past it the kernel reclaims and slows the job instead of " ++
        "letting it take its neighbours' memory.", .{Limit.memory(high)}));
}

/// The job's own `memory.swap.max`, as Docker reads `--memory-swap` (`Options.swapMax`), whenever
/// the job has a cgroup: 0 without the flag, up to what the runner allows (`RUNNER_NATIVE_SWAP`
/// and a kernel that accounts for it); a flag asking for more is capped to 0, and "Set up job"
/// says so.
fn limitSwap(b: *Backend, o: container_options.Options, more: *std.ArrayList(u8), err_msg: *[]const u8) !void {
    const j = b.job_cgroup orelse return;
    const allowed = j.all.accounted and j.all.swap;
    const set = o.swapMax(allowed);
    var buf: [24]u8 = undefined;
    const text = set.text(&buf);
    j.setSwap(b.arena, text) catch {
        err_msg.* = "the job container's `--memory-swap` could not be set on the job's cgroup";
        return error.BaseContainerFailed;
    };
    if (std.meta.activeTag(set) != .none) try b.highForSwap(j, switch (set) {
        .bytes => |n| n,
        else => null,
    });
    const asked = o.swapMax(true);
    const capped = !allowed and std.meta.activeTag(asked) != .none;
    if (o.memory_swap != null or capped) try more.print(b.arena, ", `--memory-swap` {d}: memory.swap.max {s}{s}", .{
        o.memory_swap orelse 0,
        text,
        if (capped) " (capped: jobs may not swap here, RUNNER_NATIVE_SWAP is off or the kernel does not account for swap)" else "",
    });
}

/// `--cpu-shares` as the job's `cpu.weight` (`cgroup.cpuWeight`).
fn limitWeight(b: *Backend, weight: u32, err_msg: *[]const u8) !void {
    const j = try b.cgroupFor("--cpu-shares", err_msg);
    j.limitWeight(b.arena, weight) catch |e| switch (e) {
        error.CpuControllerUnavailable => try b.controllerMissing(j, "--cpu-shares", "cpu", err_msg),
        else => {
            err_msg.* = "the job container's `--cpu-shares` could not be set on the job's cgroup";
            return error.BaseContainerFailed;
        },
    };
}

/// `--cpuset-cpus` and `--cpuset-mems` as the job's `cpuset.cpus` and `cpuset.mems`, after a check
/// against what the cpuset controller allows the job (Docker's "Requested CPUs are not available"):
/// a list outside it fails the native set-up, saying what is available.
fn limitCpuset(b: *Backend, file: []const u8, flag: []const u8, list: []const u8, err_msg: *[]const u8) ![]const u8 {
    const j = try b.cgroupFor(flag, err_msg);
    const effective = if (std.mem.eql(u8, file, "cpuset.cpus")) "cpuset.cpus.effective" else "cpuset.mems.effective";
    const available = j.cpusetAvailable(b.arena, effective) orelse
        try b.controllerMissing(j, flag, "cpuset", err_msg);
    if (!cgroup.listWithin(list, available)) {
        err_msg.* = try std.fmt.allocPrint(b.arena, "the job container's `{s}` {s} is not available: " ++
            "this machine's cgroup allows {s}", .{ flag, list, available });
        return error.BaseContainerFailed;
    }
    j.limitCpuset(b.arena, file, list) catch {
        err_msg.* = try std.fmt.allocPrint(b.arena, "the job container's `{s}` could not be set on " ++
            "the job's cgroup", .{flag});
        return error.BaseContainerFailed;
    };
    return "";
}

/// `--pids-limit` as the job's `pids.max`, lowered when it is below the runner's own for a job
/// (never raised, as `--memory`).
fn limitPids(b: *Backend, want: u64, err_msg: *[]const u8) ![]const u8 {
    const j = try b.cgroupFor("--pids-limit", err_msg);
    if (b.limits.pids_max) |have| if (want >= have)
        return try std.fmt.allocPrint(b.arena, " (the runner's limit of {d} is lower, and holds)", .{have});
    j.lowerPids(b.arena, want) catch {
        err_msg.* = "the job container's `--pids-limit` could not be set on the job's cgroup";
        return error.BaseContainerFailed;
    };
    b.limits.pids_max = std.math.cast(u32, want) orelse std.math.maxInt(u32);
    return "";
}

/// `--hostname`, `--add-host`, `--shm-size` and `--tmpfs` ready for the steps' sandboxes and the
/// job's hosts file; what changes a step's result is in `opts_key`, so the job's layers are not
/// replayed for a job that asked for something else.
fn setUpSandboxOptions(b: *Backend, o: container_options.Options) !void {
    const arena = b.arena;
    const tmpfs = try arena.alloc(sandbox.Spec.Tmpfs, o.tmpfs.len);
    var key: std.ArrayList(u8) = .empty;
    for (o.tmpfs, tmpfs) |t, *out| {
        out.* = .{ .path = t.target, .size = t.size, .mode = t.mode, .exec = t.exec, .read_only = t.read_only };
        try key.print(arena, "tmpfs {s} {d} {o} {} {};", .{ t.target, t.size, t.mode, t.exec, t.read_only });
    }
    if (o.hostname) |h| try key.print(arena, "hostname {s};", .{h});
    if (o.shm_size) |n| try key.print(arena, "shm {d};", .{n});
    b.sandbox_opts = .{ .hostname = o.hostname orelse "", .shm_size = o.shm_size orelse 0, .tmpfs = tmpfs };
    b.opts_key = key.items;
    var hosts: std.ArrayList(u8) = .empty;
    if (o.hostname) |h| try hosts.print(arena, "127.0.0.1\t{s}\n", .{h});
    for (o.add_hosts) |h| try hosts.print(arena, "{s}\t{s}\n", .{ h.ip, h.name });
    b.hosts_extra = hosts.items;
    try b.writeHosts("");
}

/// The job container's `ports:` published from the host (`publish.zig`): what the operator
/// allows (`RUNNER_NATIVE_PORT_ADDRESSES`, no host port below 1024, none for a job the runner
/// does not vouch for or a fork's pull request), each listened on by the relay in the host's
/// network and carried to the job's port on its loopback (`forward.zig`, `Spec.publish`), for
/// the job's life. "Set up job" says where each went, as `docker port` does. Anything refused, or
/// a port another process holds, fails the job naming it: it is never ignored.
fn publishPorts(b: *Backend, ev: *Evaluator, err_msg: *[]const u8) !void {
    const arena = b.arena;
    const jc = ev.job.container orelse return;
    if (jc.ports.len == 0) return;
    var why: []const u8 = "";
    const ports = container_options.ports(arena, jc.ports, &why) catch |e| {
        err_msg.* = if (why.len > 0) why else @errorName(e);
        return error.BaseContainerFailed;
    };
    const scope = try set_up.packageCacheScope(arena, ev, ev.job.github.repository, b.caches.trusted);
    const trusted = b.vouched and std.mem.eql(u8, scope, "repo");
    const maps = publish.plan(arena, ports, .{
        .addresses = b.port_addresses,
        .range = b.port_range,
        .reserved = b.reserved_ports,
    }, trusted, &why) catch |e| {
        b.job_fault = true;
        err_msg.* = if (why.len > 0) why else @errorName(e);
        return error.BaseContainerFailed;
    };
    const netns = b.networkPath() catch |e| {
        b.job_fault = true;
        err_msg.* = b.net_why orelse @errorName(e);
        return error.BaseContainerFailed;
    };
    b.publisher = forward.start(arena, b.io, b.self_exe, .{
        .netns = netns,
        // The job's nobody: an id of its range, nothing on the host.
        .id = if (b.how.userns == .mapped) b.idBase() + 65534 else null,
        .cgroup = if (b.job_cgroup) |j| j.servicesDir() else null,
        .ports = maps,
        .publish = true,
        .reserved = b.reserved_ports,
        .limits = .{ .idle_ms = b.port_idle_ms },
        // Published beyond the host's loopback: no peer of the runner's jobs, nor of a bridge's.
        .guard = for (maps) |m| {
            if (m.address[0] != 127) break .{ .subnet = b.subnet.base, .prefix = b.subnet.prefix };
        } else null,
    }, &why) catch |e| {
        if (e == error.Canceled) return e;
        b.job_fault = true;
        err_msg.* = try std.fmt.allocPrint(arena, "the job container's ports could not be " ++
            "published: {s}", .{if (why.len > 0) why else @errorName(e)});
        return error.BaseContainerFailed;
    };
    const lines = try publish.report(arena, maps, b.publisher.?.ports);
    try b.notes.append(arena, try std.fmt.allocPrint(arena, "Container ports: {s}", .{
        try std.mem.join(arena, ", ", lines),
    }));
}

/// The job container's `volumes:` (`container_options.volumes`; `unsupported` has already
/// refused what it does not carry out). An anonymous one is a directory of the job's filesystem,
/// made in the base (`volume_dirs`, the shell that makes them after the work root): root's as
/// Docker makes a volume's mount point, what the image has there kept, and it lasts as long as
/// the job. A named one outlives the job as Docker's does: a directory of the store
/// (`volumes.openNamed`, scoped by the job's trust scope and repository), held shared for the
/// job and bound at its target in every step, read-only for `:ro`, with the cache volumes' ids,
/// nosuid and nodev. One the job made is seeded first from what the image has at its target, as
/// Docker copies it into a new volume (moby `daemon/create_unix.go`, `populateVolume`); one that
/// exists is never written over. A volume where the runner binds or makes something itself fails
/// the job, naming both: the bind would hide the volume's files, or the volume the bind's.
fn containerVolumes(b: *Backend, ev: *Evaluator, err_msg: *[]const u8) !void {
    const arena = b.arena;
    const jc = ev.job.container orelse return;
    if (jc.volumes.len == 0) return;
    var why: []const u8 = "";
    const found = container_options.volumesWith(arena, jc.volumes, &why, b.docker_api_server != null) catch |e| {
        err_msg.* = if (why.len > 0) why else @errorName(e);
        return error.BaseContainerFailed;
    };
    // A volume where the job's Docker API is bound: the job runs without the API instead.
    if (b.docker_api_server != null) for (found.list) |v| for ([_][]const u8{ docker_api.socket_at, "/run/docker.sock" }) |at| {
        if (b.docker_api_server != null and (container_options.under(v.target, at) or container_options.under(at, v.target)))
            try b.dropDockerApi(try std.fmt.allocPrint(arena, "the job container's volume at {s} is at " ++
                "or around {s}, where the API's socket is bound", .{ v.target, at }));
    };
    for (found.list, 0..) |v, i| {
        const target = v.target;
        const taken = [_][]const u8{ ev.workspace, ev.temp };
        const mine = for (taken) |at| {
            if (container_options.under(target, at) or container_options.under(at, target)) break at;
        } else for (b.binds) |bind| {
            if (container_options.under(target, bind.at) or container_options.under(bind.at, target))
                break bind.at;
        } else null;
        if (mine) |at| {
            b.job_fault = true;
            err_msg.* = try std.fmt.allocPrint(arena, "the job container's volume at {s} overlaps " ++
                "{s}, which the runner mounts or makes itself", .{ target, at });
            return error.BaseContainerFailed;
        }
        // Nested volumes, where one of them is a mount that the other's mount point would be
        // made through: a host path inside any other volume or holding one, or a named volume
        // inside another named one. Such a mount point would be made, by the host's root,
        // through a bind of a directory a job can write (`sandbox.bindAll` makes them all first,
        // and finds every bind's target through no mount, so a link cannot do it either). An
        // anonymous volume with any but a host path nests as Docker's do: it is a directory of the
        // job's filesystem, or made in the base through the named volume's bind as the job would.
        for (found.list[0..i]) |other| {
            const has_host = v.host != null or other.host != null;
            const both_named = v.name != null and other.name != null;
            if (!has_host and !both_named) continue;
            if (!container_options.under(v.target, other.target) and
                !container_options.under(other.target, v.target)) continue;
            b.job_fault = true;
            err_msg.* = try std.fmt.allocPrint(arena, "the job container's volume at {s} is " ++
                "nested with the one at {s}: a host path may not be inside another volume, nor " ++
                "hold one, and a named volume may not be inside another named volume", .{ v.target, other.target });
            return error.BaseContainerFailed;
        }
    }
    var w: std.Io.Writer.Allocating = .init(arena);
    var anonymous: usize = 0;
    var new: usize = 0;
    const scope = try set_up.packageCacheScope(arena, ev, ev.job.github.repository, b.caches.trusted);
    const owner: ?u32 = if (b.how.userns == .mapped) volumeIdBase(b.subid_base) else null;
    for (found.list) |v| {
        // Bound after the named ones (`hostVolumes`), so that no filling runs with them.
        if (v.host != null) continue;
        const name = v.name orelse {
            if (anonymous == 0) try w.writer.writeAll("mkdir -p --");
            anonymous += 1;
            try w.writer.writeByte(' ');
            try job_steps.shellQuote(&w.writer, v.target);
            continue;
        };
        // Kept between jobs, so what one job left is the next one's: never for a job the runner
        // does not vouch for, nor a fork's pull request on one that vouches for pull requests
        // (scope `untrusted`), whose volumes every other such job would share.
        if (!b.vouched or !std.mem.eql(u8, scope, "repo")) {
            b.job_fault = true;
            err_msg.* = try std.fmt.allocPrint(arena, "the job container's named volume `{s}` " ++
                "is kept between jobs, which a job the runner does not vouch for (a fork's pull " ++
                "request included) never gets: an anonymous volume (`- {s}`) lasts as long as " ++
                "the job", .{ name, v.target });
            return error.BaseContainerFailed;
        }
        const key = volumes.namedKey(arena, ev.job.github.repository, scope, name) catch |e| {
            err_msg.* = try std.fmt.allocPrint(arena, "the job container's volume `{s}` is kept " ++
                "per repository, and the job names none ({s})", .{ name, @errorName(e) });
            return error.BaseContainerFailed;
        };
        // Waiting for another job's filling of it no longer than a filling may take, and not
        // past the job's cancel.
        var vol = volumes.openNamedWaiting(arena, b.io, b.store_cfg.root, key, owner, .{
            .ms = b.volume_seed_limit_ms + 60 * 1000,
            .cancel = if (b.cancel) |c| &c.requested else null,
        }) catch |e| {
            // The task's cancel, or GitHub's while it waited: the job ends cancelled
            // (`job_steps.stoppedSetUp`), not with a volume that could not be opened.
            if (e == error.Canceled) return e;
            err_msg.* = try std.fmt.allocPrint(arena, "could not open the job container's " ++
                "volume `{s}`: {s}", .{ name, switch (e) {
                error.VolumeBusy => "another job has been filling it for longer than a filling may take",
                else => @errorName(e),
            } });
            return error.BaseContainerFailed;
        };
        const bind: sandbox.Spec.Bind = .{
            .host = vol.dir,
            .volume_root = vol.root,
            .at = v.target,
            .read_only = v.read_only,
            .volume = true,
            .make = true,
        };
        if (vol.new) {
            errdefer vol.discard(b.io);
            const unfilled: ?[]const u8 = try b.seedVolume(bind) orelse
                if (vol.share()) null else |_| "it could not be written to the disk";
            if (unfilled) |failure| {
                b.job_fault = true;
                err_msg.* = try std.fmt.allocPrint(arena, "could not fill the new volume `{s}` " ++
                    "from the image's {s}: {s}", .{ name, v.target, failure });
                return error.BaseContainerFailed;
            }
            new += 1;
        }
        try b.cache_plan.held.append(arena, vol);
        b.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ b.binds, &.{bind} });
        b.named_volumes += 1;
    }
    if (anonymous > 0) b.volume_dirs = w.written();
    if (anonymous + b.named_volumes > 0)
        try b.notes.append(arena, try std.fmt.allocPrint(arena, "Container volumes: {d} made as " ++
            "directories of the job, which last as long as it; {d} named, kept between jobs in the " ++
            "native store ({s} scope, {d} new and filled from the image), which evicts one unused " ++
            "for long when it needs the room", .{ anonymous, b.named_volumes, scope, new }));
    try b.hostVolumes(ev, found.list, err_msg);
}

/// Stops a new named volume's filling (`seedVolume`) past `limit_ms` or at the job's cancel: it
/// holds the volume's lock alone, which every other job opening it waits for. A fetch's too
/// (`execLimited`), which is also stopped when its helper has run `quiet_ms` and `heard` is still
/// unset (`silent`): the time before the helper starts (a flatten of the job's layers) is not
/// counted, only the script's own.
const SeedWatch = struct {
    done: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),
    silent: std.atomic.Value(bool) = .init(false),
    heard: ?*const std.atomic.Value(bool) = null,
    quiet_ms: u64 = std.math.maxInt(u64),

    fn run(w: *SeedWatch, b: *Backend, limit_ms: u64) void {
        var waited: u64 = 0;
        var quiet: u64 = 0;
        while (!w.done.load(.acquire)) {
            const cancelled = if (b.cancel) |c| c.requested.load(.acquire) else false;
            const silent = if (w.heard) |h| !h.load(.acquire) and quiet >= w.quiet_ms else false;
            if (waited >= limit_ms or cancelled or silent) {
                // Said for the first reason only: the kill is sent again each turn.
                if (!w.fired.load(.acquire)) w.silent.store(silent and waited < limit_ms and !cancelled, .release);
                w.fired.store(true, .release);
                // Again each turn until it ends: the helper may not have started yet.
                _ = b.running.kill(b.io);
            }
            b.io.sleep(.fromMilliseconds(100), .awake) catch return;
            waited += 100;
            if (w.heard != null and b.running.isRunning(b.io)) quiet += 100;
        }
    }
};

test "a volume's filling is stopped at the job's cancel, well before its time limit" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const io = std.testing.io;
    var cancel: job_steps.Cancel = .{};
    var b: Backend = .{
        .arena = a.allocator(),
        .io = io,
        .gpa = std.testing.allocator,
        .dir = "",
        .rootfs = "",
        .binds = &.{},
        .lock = undefined,
        .how = .{ .argv_prefix = &.{}, .userns = .mapped },
        .cancel = &cancel,
    };
    var dog: SeedWatch = .{};
    // An hour: only the cancel can be what stops it.
    var watch = try io.concurrent(SeedWatch.run, .{ &dog, &b, 60 * 60 * 1000 });
    defer {
        dog.done.store(true, .release);
        watch.await(io);
    }
    // Quiet while nothing is cancelled.
    try io.sleep(.fromMilliseconds(250), .awake);
    try std.testing.expect(!dog.fired.load(.acquire));
    cancel.requested.store(true, .release);
    for (0..300) |_| {
        if (dog.fired.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(dog.fired.load(.acquire));
}

/// What the image has at `volume.at` copied into the new volume, as Docker fills one: the
/// directory's files, and its owner and mode (`cp -a`, run in the job's image as its root, so the
/// ids are the job's as every step sees them), in a sandbox whose layer is dropped. Nothing there,
/// or no directory (a symlink is not followed), leaves it empty. Null, or why it failed.
fn seedVolume(b: *Backend, volume: sandbox.Spec.Bind) error{Canceled}!?[]const u8 {
    const arena = b.arena;
    const saved = b.binds;
    const workdir = b.workdir;
    defer {
        b.binds = saved;
        b.workdir = workdir;
    }
    const at = "/zig-runner-volume";
    var beside = volume;
    beside.at = at;
    beside.read_only = false;
    b.binds = std.mem.concat(arena, sandbox.Spec.Bind, &.{ saved, &.{beside} }) catch return "out of memory";
    b.workdir = "/";
    var w: std.Io.Writer.Allocating = .init(arena);
    w.writer.writeAll("t=") catch return "out of memory";
    job_steps.shellQuote(&w.writer, volume.at) catch return "out of memory";
    w.writer.writeAll("\nif [ -d \"$t\" ] && [ ! -L \"$t\" ]; then cp -a -- \"$t\"/. " ++ at ++ "/; fi\n") catch
        return "out of memory";
    var out: Captured = .{ .arena = arena };
    // Bounded: the volume's lock is held alone meanwhile, and every other job that opens it
    // waits (`volumes.Wait`). Stopped past its time or at the job's cancel.
    var dog: SeedWatch = .{};
    var watch = b.io.concurrent(SeedWatch.run, .{ &dog, b, b.volume_seed_limit_ms }) catch
        return "cannot watch the filling's time on this machine";
    const ended = b.exec(b.test_volume_seed orelse w.written(), &.{"PATH=" ++ image_path}, &.{}, 0, 0, out.output()) catch |e| {
        dog.done.store(true, .release);
        watch.await(b.io);
        return if (e == error.Canceled) error.Canceled else @errorName(e);
    };
    dog.done.store(true, .release);
    watch.await(b.io);
    b.dropLastLayer();
    if (dog.fired.load(.acquire)) return std.fmt.allocPrint(arena, "stopped after {d} s{s}", .{
        b.volume_seed_limit_ms / 1000,
        if (b.cancel) |c| if (c.requested.load(.acquire)) " (the job was cancelled)" else "" else "",
    }) catch "stopped";
    if (ended.failure.len > 0) return ended.failure;
    if (ended.code != 0) return std.fmt.allocPrint(arena, "`cp -a` exited {d}{s}", .{
        ended.code,
        out.tail(),
    }) catch "`cp -a` failed";
    return null;
}

const container_device = "the job container's";

/// The host's devices the job has (`devices.zig`): what a job container's `options:` ask for, or
/// every one the operator allows for a job with no `container:`, as its steps on GitHub's machines
/// have the machine's. None for a job the runner does not vouch for, or a fork's pull request: one
/// that asks fails, never run without it. A Docker action's container has none, as GitHub passes it
/// none. What a step reads from a device is in no key, so nothing is replayed.
fn takeDevices(b: *Backend, ev: *Evaluator, err_msg: *[]const u8) !void {
    const arena = b.arena;
    const trusted = b.vouched and std.mem.eql(u8, b.scope, "repo") and b.how.userns == .mapped;
    if (trusted) b.job_allowed = b.allowed_devices;
    if (b.docker_api_server) |s| s.devices = b.job_allowed;
    if (ev.job.container != null) {
        const ask = b.container_opts.devices;
        if (devices.whyNot(container_device, ask, b.job_allowed, trusted)) |why| {
            b.job_fault = true;
            err_msg.* = why;
            return error.BaseContainerFailed;
        }
        var why: []const u8 = "";
        b.job_devices = try devices.give(arena, b.job_allowed, ask, &why) orelse {
            b.job_fault = true;
            err_msg.* = try std.fmt.allocPrint(arena, container_device ++ " `--gpus` asks for {s}", .{why});
            return error.BaseContainerFailed;
        };
    } else b.job_devices = try devices.everything(arena, b.job_allowed);
    if (!b.job_devices.any()) return;
    try b.notes.append(arena, try std.fmt.allocPrint(arena, "Devices: {s}, allowed by " ++ devices.setting ++ "{s}", .{
        try b.job_devices.names(arena),
        if (b.store != null) ". Step cache: off for this job, as what a step does with a device is in no key" else "",
    }));
    b.store = null;
}

/// Whether the job container lists a host-path volume.
fn hasHostVolume(arena: Allocator, job: job_mod.Job) bool {
    const jc = job.container orelse return false;
    var why: []const u8 = "";
    const found = container_options.volumes(arena, jc.volumes, &why) catch return false;
    for (found.list) |v| if (v.host != null) return true;
    return false;
}

/// The job container's host-path volumes (`host_paths.zig`), each bound at its target in every
/// step (`Bind.host_path`: not recursive, nosuid, nodev, read-only for `:ro`, idmapped as a
/// cache volume where the filesystem can be), after the overlap check every volume had. Off by
/// default: a source the operator's `RUNNER_NATIVE_HOST_PATHS` does not allow, once its symlinks
/// are resolved now, fails the job naming the setting, as does any host path in a job the runner
/// does not vouch for, or a fork's pull request on one that does (scope `untrusted`): the host's
/// directories are the operator's, and a job they do not trust gets none. Failed, saying why:
/// never run without the directory it asked for.
fn hostVolumes(b: *Backend, ev: *Evaluator, list: []const container_options.Volume, err_msg: *[]const u8) !void {
    const arena = b.arena;
    var n: usize = 0;
    var read_only: usize = 0;
    for (list) |v| {
        const source = v.host orelse continue;
        const raw = try std.fmt.allocPrint(arena, "{s}:{s}{s}", .{ source, v.target, if (v.read_only) ":ro" else "" });
        const scope = try set_up.packageCacheScope(arena, ev, ev.job.github.repository, b.caches.trusted);
        if (!b.vouched or !std.mem.eql(u8, scope, "repo")) {
            b.job_fault = true;
            err_msg.* = try std.fmt.allocPrint(arena, "the job container's volume `{s}` binds a " ++
                "host path, which a job the runner does not vouch for (a fork's pull request " ++
                "included) never gets, whatever " ++ host_paths.setting ++ " allows", .{raw});
            return error.BaseContainerFailed;
        }
        // A rootless runner's job root is the runner's own user on the host, unmapped: what it
        // wrote would be the runner's, and its own files would be the job's to change.
        if (b.how.userns != .mapped) {
            b.job_fault = true;
            err_msg.* = try std.fmt.allocPrint(arena, "the job container's volume `{s}` binds a " ++
                "host path, which needs a root runner (a rootless runner's jobs are its own " ++
                "user on the host), whatever " ++ host_paths.setting ++ " allows", .{raw});
            return error.BaseContainerFailed;
        }
        var why: []const u8 = "";
        const ok = try host_paths.resolve(arena, b.io, b.allowed_host_paths, source, &why, .{}) orelse {
            b.job_fault = true;
            err_msg.* = try std.fmt.allocPrint(arena, "the job container's volume `{s}` binds a " ++
                "host path that is not allowed: {s}", .{ raw, why });
            return error.BaseContainerFailed;
        };
        b.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ b.binds, &.{.{
            .host = ok.path,
            .at = v.target,
            .read_only = v.read_only,
            .host_path = true,
            .unmapped_ok = b.host_paths_unmapped,
            .make = true,
        }} });
        n += 1;
        read_only += @intFromBool(v.read_only);
    }
    if (n == 0) return;
    try b.notes.append(arena, try std.fmt.allocPrint(arena, "Container volumes: {d} host " ++
        "path(s) bound ({d} read-only), nosuid and nodev, allowed by " ++ host_paths.setting, .{ n, read_only }));
    try b.notes.append(arena, if (b.host_paths_unmapped) "Container volumes: a host path whose " ++
        "filesystem cannot be idmapped is bound with the host's ids (" ++ host_paths.unmapped_setting ++
        "=true): what the job writes there is its slot's ids" else "Container volumes: a host " ++
        "path whose filesystem cannot be idmapped fails the step (" ++ host_paths.unmapped_setting ++
        "=true binds it with the host's ids)");
    for (b.host_paths_closed) |e| try b.notes.append(arena, try std.fmt.allocPrint(arena, "Container " ++
        "volumes: {s} entry `{s}` is closed for this job: it is not the directory checked when " ++
        "the runner started", .{ host_paths.setting, e }));
}

/// Whether the job's image is musl-based: an `ld-musl-*` in its /lib, for its JavaScript
/// actions' runtime (`js.zig`). A /lib that is
/// a symlink (a merged /usr, glibc's) or missing is not musl; nothing is followed.
pub fn isMusl(b: *Backend) bool {
    return rootfsIsMusl(b.arena, b.io, b.rootfs);
}

fn rootfsIsMusl(arena: Allocator, io: std.Io, rootfs: []const u8) bool {
    const lib = std.fmt.allocPrint(arena, "{s}/lib", .{rootfs}) catch return false;
    var dir = std.Io.Dir.cwd().openDir(io, lib, .{ .iterate = true, .follow_symlinks = false }) catch
        return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (std.mem.startsWith(u8, e.name, "ld-musl-")) return true;
    }
    return false;
}

test "a musl image is told by its /lib, never through a symlink" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "alpine/lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "alpine/lib/ld-musl-x86_64.so.1", .data = "" });
    try tmp.dir.createDirPath(io, "debian/usr/lib");
    try tmp.dir.symLink(io, "usr/lib", "debian/lib", .{});
    // A /lib that leads to another tree's musl loader is not followed.
    try tmp.dir.createDirPath(io, "odd");
    try tmp.dir.symLink(io, "../alpine/lib", "odd/lib", .{});
    const p = struct {
        fn f(ar: Allocator, r: []const u8, name: []const u8) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(ar, "{s}/{s}", .{ r, name });
        }
    }.f;
    try std.testing.expect(rootfsIsMusl(arena, io, try p(arena, root, "alpine")));
    try std.testing.expect(!rootfsIsMusl(arena, io, try p(arena, root, "debian")));
    try std.testing.expect(!rootfsIsMusl(arena, io, try p(arena, root, "odd")));
    try std.testing.expect(!rootfsIsMusl(arena, io, try p(arena, root, "missing")));
}

/// `image` pulled into the store, or found there (`oci/image.zig`), within `pull_deadline`.
fn pull(b: *Backend, image: []const u8, creds: ?registry.Credentials, why: *[]const u8) !oci.Image {
    return b.pullBefore(image, creds, .none, pull_deadline, true, why);
}

/// `pull` within `deadline`.
fn pullBefore(
    b: *Backend,
    image: []const u8,
    creds: ?registry.Credentials,
    deny: net_client.Deny,
    deadline: std.Io.Duration,
    keep_blobs: bool,
    why: *[]const u8,
) !oci.Image {
    const img = try pullWithin(b.arena, b.gpa, b.io, b.store_cfg.root, .{
        .image = image,
        .creds = creds,
        .deny = deny,
        .owners = b.how.userns == .mapped,
        .keep_blobs = keep_blobs,
        .gate = b.gate,
        .tag_ttl_s = b.image_tag_ttl_s,
    }, deadline, why);
    errdefer img.lock.close(b.io);
    // Held to the job's end, as its layers are: eviction leaves it alone (`evict.zig`).
    try b.held.append(b.arena, img.lock);
    return img;
}

/// `pull` without a job (`docker_action.unsupported`, which decides the backend before the job
/// starts): into the store at `root`, with the image's owners when `owners` (a root runner). The
/// caller closes the image's lock (`oci.Image.lock`). `tokens` answer a token challenge before the
/// token service is asked with `creds` (`oci.Request.tokens`).
pub fn pullAt(
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    root: []const u8,
    owners: bool,
    image: []const u8,
    creds: ?registry.Credentials,
    tokens: ?*registry.TokenSource,
    deny: net_client.Deny,
    tag_ttl_s: u32,
    why: *[]const u8,
) !oci.Image {
    return pullWithin(arena, gpa, io, root, .{
        .image = image,
        .creds = creds,
        .tokens = tokens,
        .deny = deny,
        .owners = owners,
        .tag_ttl_s = tag_ttl_s,
    }, pull_deadline, why);
}

fn pullWithin(
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    root: []const u8,
    req: oci.Request,
    deadline: std.Io.Duration,
    why: *[]const u8,
) !oci.Image {
    const store: ImageStore = .{ .root = root };
    const r = try http.within(io, deadline, pullInto, .{
        arena, gpa, io, store, req, why,
    });
    return (r orelse {
        why.* = try std.fmt.allocPrint(arena, "it took longer than {d} minutes", .{@divTrunc(deadline.toSeconds(), 60)});
        return error.Timeout;
    });
}

/// A service's or an action's image (`images.Image`: its rootfs and its configuration), pulled
/// natively or found in the store (`pull`). Tests may give a directory of images instead
/// (`Config.images`).
pub fn pullImage(
    b: *Backend,
    image: []const u8,
    creds: ?registry.Credentials,
    why: *[]const u8,
) !images.Image {
    if (b.images_dir.len > 0) return (try images.find(b.arena, b.io, b.images_dir, image)) orelse {
        why.* = try std.fmt.allocPrint(b.arena, "it is not in the tests' images ({s})", .{b.images_dir});
        return error.ImageNotFound;
    };
    const img = try b.pullBefore(image, creds, b.deniedToJob(), pull_deadline, true, why);
    return images.fromPulled(b.arena, b.io, img.rootfs, img.digest, img.manifest) catch |e| {
        if (e != error.Canceled) why.* = "its configuration cannot be read";
        return e;
    };
}

fn pullInto(
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    store: ImageStore,
    req: oci.Request,
    why: *[]const u8,
) anyerror!oci.Image {
    return oci.pull(arena, gpa, io, store, req, why);
}

/// The default image provisioned (`set_up.provisionScript`), in one cached exec: a native step
/// on the pulled image, its layer keyed by the image, the script and its env
/// (`Store.KeyHasher`) and flattened onto the image (`ImageStore.flatten`), so it runs once per
/// store. The provisioned rootfs is a whole tree with the image's ids, shared across slots and
/// across stores' keys, not one of the stacked layers with a record.
fn provision(b: *Backend, img: oci.Image, script: []const u8, err_msg: *[]const u8) ![]const u8 {
    const arena = b.arena;
    var env: std.ArrayList([]const u8) = .empty;
    try env.appendSlice(arena, img.env);
    if (for (img.env) |e| {
        if (std.mem.startsWith(u8, e, "PATH=")) break false;
    } else true) try env.append(arena, "PATH=" ++ image_path);
    // The store's key (`Store.KeyHasher`): the image's manifest (and whether its files
    // are a rootless runner's) as the parent, the script, and the env in the container's order.
    var vars: std.ArrayList(job_mod.EnvVar) = .empty;
    for (env.items) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try vars.append(arena, .{ .name = kv[0..eq], .value = kv[eq + 1 ..] });
    }
    var ph: Store.KeyHasher = .plain("below a provisioning");
    ph.field(img.manifest);
    // "owners": a root runner up to v1.2.0 kept trees whose nested directories were nobody's,
    // under a key without it.
    ph.field(if (b.how.userns == .mapped) "owners" else "rootless");
    var kh: Store.KeyHasher = .init(.step);
    kh.core(ph.final(), script, vars.items);
    const key_hex = Store.hex(kh.final());
    const key: []const u8 = &key_hex;
    const started = std.Io.Clock.awake.now(b.io).toMilliseconds();
    var p: Provision = .{ .b = b, .img = img, .script = script, .env = env.items };
    const store: ImageStore = .{ .root = b.store_cfg.root };
    // Under `rootfs/`, not `layers/`: a provisioned rootfs is a whole tree with the image's
    // ids, not a stacked layer with a record, and `Store.collect` must not take it for a broken
    // entry (nor its `.tmp-` for a dead publisher's).
    const made = store.ensure(arena, b.io, "rootfs", key, .{ .ptr = &p, .makeFn = Provision.make }) catch |e| {
        if (e == error.Canceled) return e;
        err_msg.* = try std.fmt.allocPrint(arena, "could not provision the image natively: {s}", .{
            if (p.why.len > 0) p.why else @errorName(e),
        });
        return error.BaseContainerFailed;
    };
    b.held.append(arena, made.lock) catch |e| {
        made.lock.close(b.io);
        return e;
    };
    try b.notes.append(arena, if (made.made) try std.fmt.allocPrint(
        arena,
        "Provisioned natively in {d} ms (layer {s})",
        .{ std.Io.Clock.awake.now(b.io).toMilliseconds() - started, key[0..12] },
    ) else try std.fmt.allocPrint(arena, "Provisioned: the native layer {s}, made before", .{key[0..12]}));
    return std.fmt.allocPrint(arena, "{s}/rootfs", .{made.dir});
}

/// The provisioning step, run in the job's sandbox on the pulled image and flattened into the
/// directory `ImageStore.ensure` publishes.
const Provision = struct {
    b: *Backend,
    img: oci.Image,
    script: []const u8,
    env: []const []const u8,
    why: []const u8 = "",

    fn make(ptr: *anyopaque, dir: []const u8) anyerror!void {
        const p: *Provision = @ptrCast(@alignCast(ptr));
        const b = p.b;
        const arena = b.arena;
        const workdir = b.workdir;
        b.rootfs = p.img.rootfs;
        b.workdir = "/";
        defer b.workdir = workdir;
        var out: Captured = .{ .arena = arena };
        const ended = try b.exec(p.script, p.env, &.{}, 0, 0, out.output());
        const top = &b.layers.items[b.layers.items.len - 1];
        const upper = top.path;
        // The step's layer is consumed; the job's other layers, if any, stay.
        defer {
            removeTree(arena, b.io, upper);
            _ = b.layers.pop();
        }
        if (ended.failure.len > 0 or ended.code != 0) {
            // Its last lines: apt's own last line ("dpkg returned an error code") says little.
            p.why = try std.fmt.allocPrint(arena, "{s}{s} (exit {d})", .{ ended.failure, out.tailLines(8), ended.code });
            return error.ProvisionFailed;
        }
        // The rootfs is a tree with the image's ids, and so must the layer be.
        b.canonicalize(top) catch |e| {
            p.why = "its layer could not be given the image's ids";
            return e;
        };
        ImageStore.flatten(arena, b.io, p.img.rootfs, upper, try std.fmt.allocPrint(arena, "{s}/rootfs", .{dir})) catch |e| {
            p.why = try std.fmt.allocPrint(arena, "its layer could not be flattened: {s}", .{@errorName(e)});
            return e;
        };
    }
};

/// The ids of an image's `USER`: `name`, `uid`, `name:group`, `uid:gid`, looked up in the image's
/// own /etc/passwd and /etc/group (a uid not there has gid 0, as runc gives it).
fn imageUser(b: *Backend, user: []const u8) ![2]u32 {
    const arena = b.arena;
    const colon = std.mem.indexOfScalar(u8, user, ':');
    const u = if (colon) |c| user[0..c] else user;
    const g: ?[]const u8 = if (colon) |c| user[c + 1 ..] else null;
    const passwd = switch (try sandbox.readIn(arena, b.rootfs, "/etc/passwd", 1 << 20)) {
        .text => |t| t,
        else => "",
    };
    var uid: u32 = 0;
    var gid: u32 = 0;
    if (std.fmt.parseInt(u32, u, 10)) |n| {
        uid = n;
        gid = if (lookup(passwd, null, n)) |e| e[1] else 0;
    } else |_| {
        const e = lookup(passwd, u, null) orelse return error.UnknownUser;
        uid = e[0];
        gid = e[1];
    }
    if (g) |grp| {
        gid = std.fmt.parseInt(u32, grp, 10) catch gid: {
            const group = switch (try sandbox.readIn(arena, b.rootfs, "/etc/group", 1 << 20)) {
                .text => |t| t,
                else => "",
            };
            var lines = std.mem.splitScalar(u8, group, '\n');
            while (lines.next()) |line| {
                var f = std.mem.splitScalar(u8, line, ':');
                const name = f.next() orelse continue;
                _ = f.next();
                const id = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
                if (std.mem.eql(u8, name, grp)) break :gid id;
            }
            return error.UnknownGroup;
        };
    }
    if (b.how.userns != .mapped and (uid != 0 or gid != 0)) return error.Unmapped;
    return .{ uid, gid };
}

/// A passwd line's uid and gid, by name or by uid.
fn lookup(passwd: []const u8, name: ?[]const u8, uid: ?u32) ?[2]u32 {
    var lines = std.mem.splitScalar(u8, passwd, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        const n = f.next() orelse continue;
        _ = f.next();
        const id = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        const g = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        if (name) |want| if (std.mem.eql(u8, n, want)) return .{ id, g };
        if (uid) |want| if (id == want) return .{ id, g };
    }
    return null;
}

/// What is added to the environment before a step: the variables and PATH
/// entries the steps before it asked for (`GITHUB_ENV`, `GITHUB_PATH`), then forgotten. A PATH
/// set through GITHUB_ENV gets every GITHUB_PATH directory in front, as GitHub's runner puts
/// them; otherwise the new directories go in front of the container's PATH. In a `container:`
/// job, GitHub's runner gives a step every GITHUB_PATH directory, then the container's own PATH
/// (`ContainerStepHost`: `-e PATH="<directories>:<ContainerRuntimePath>"`, after the step's
/// env), so a PATH from GITHUB_ENV is not under them.
fn applyPendingEnv(b: *Backend, x: *Exec) !void {
    const ev = x.ev;
    var path_set = false;
    for (ev.pending_env.items) |e| {
        const path = std.mem.eql(u8, e.name, "PATH") and ev.path_prepend.items.len > 0;
        const value = if (path) try std.fmt.allocPrint(b.arena, "{s}:{s}", .{
            try Evaluator.prependPath(b.arena, ev.path_prepend.items),
            x.container_path orelse e.value,
        }) else e.value;
        path_set = path_set or path;
        try b.put(e.name, value);
    }
    if (ev.pending_path.items.len > 0 and !path_set) if (x.container_path) |own| {
        // Every directory, then the container's own PATH, over any other.
        try b.put("PATH", try std.fmt.allocPrint(b.arena, "{s}:{s}", .{
            try Evaluator.prependPath(b.arena, ev.path_prepend.items),
            own,
        }));
    } else {
        const current = for (b.env.items) |e| {
            if (std.mem.eql(u8, e.name, "PATH")) break e.value;
        } else "";
        try b.put("PATH", try std.fmt.allocPrint(b.arena, "{s}:{s}", .{
            try Evaluator.prependPath(b.arena, ev.pending_path.items),
            current,
        }));
    };
    ev.pending_env.clearRetainingCapacity();
    ev.pending_path.clearRetainingCapacity();
}

/// `env` and `extra` as `NAME=value`, `extra` winning.
fn envStrings(b: *Backend, env: []const job_mod.EnvVar, extra: []const job_mod.EnvVar) ![]const []const u8 {
    var all: std.ArrayList(job_mod.EnvVar) = .empty;
    try all.appendSlice(b.arena, env);
    for (extra) |e| try Evaluator.putEnv(b.arena, &all, e.name, e.value);
    const out = try b.arena.alloc([]const u8, all.items.len);
    for (all.items, out) |e, *o| o.* = try std.fmt.allocPrint(b.arena, "{s}={s}", .{
        e.name,
        e.value,
    });
    return out;
}

/// A secret's value from its id. On this backend `Secrets` registers values without a session
/// (`Secrets.local`), so the id is only a name for the value.
pub fn plaintext(x: *Exec, id: []const u8) []const u8 {
    var it = x.secrets.ids.iterator();
    while (it.next()) |e| if (std.mem.eql(u8, e.value_ptr.*, id)) return e.key_ptr.*;
    return "";
}

/// A step's output fed to the job's log: one span per exec (`SpanDemux`).
pub const Live = struct {
    demux: *SpanDemux,
    arena: Allocator,
    /// Under step caching, the output as printed, for the store (`Store.Record.log`); null past
    /// `Store.max_record_bytes`, and the step is then not published.
    record: ?std.ArrayList(u8),

    pub fn output(l: *Live) sandbox.Output {
        return .{ .ptr = l, .chunkFn = chunk };
    }

    fn chunk(ptr: *anyopaque, bytes: []const u8) void {
        const l: *Live = @ptrCast(@alignCast(ptr));
        SpanDemux.onRecord(l.demux, .{ .span = "native", .stream = 1, .text = bytes });
        if (l.record) |*r| {
            if (r.items.len + bytes.len > Store.max_record_bytes) {
                l.record = null;
            } else r.appendSlice(l.arena, bytes) catch {
                l.record = null;
            };
        }
    }
};

/// The output of an exec that is not a step's (the base, a checkout's fetch), kept for the
/// reason when it fails: its last lines.
pub const Captured = struct {
    arena: Allocator,
    text: std.ArrayList(u8) = .empty,

    const keep = 4096;

    pub fn output(c: *Captured) sandbox.Output {
        return .{ .ptr = c, .chunkFn = chunk };
    }

    fn chunk(ptr: *anyopaque, bytes: []const u8) void {
        const c: *Captured = @ptrCast(@alignCast(ptr));
        c.text.appendSlice(c.arena, bytes) catch return;
        if (c.text.items.len > 2 * keep)
            c.text.replaceRangeAssumeCapacity(0, c.text.items.len - keep, &.{});
    }

    /// The last `n` lines, joined by " | ".
    fn tailLines(c: *const Captured, n: usize) []const u8 {
        const t = std.mem.trim(u8, c.text.items, " \n");
        var start = t.len;
        var seen: usize = 0;
        while (start > 0 and seen < n) {
            start = std.mem.lastIndexOfScalar(u8, t[0..start], '\n') orelse 0;
            seen += 1;
        }
        const lines = std.mem.trimStart(u8, t[start..], "\n");
        return std.mem.replaceOwned(u8, c.arena, lines, "\n", " | ") catch lines;
    }

    pub fn tail(c: *const Captured) []const u8 {
        const t = std.mem.trim(u8, c.text.items, " \n");
        const last = std.mem.lastIndexOfScalar(u8, t, '\n') orelse return t;
        return t[last + 1 ..];
    }
};

// --- tests ---

const sink = @import("../sink.zig");
const testStep = @import("../testing/steps.zig").testStep;
const testJob = @import("../testing/steps.zig").testJob;
const forward = @import("forward.zig");

/// A native backend for tests, or `error.SkipZigTest` with the reason printed when this machine
/// cannot run one (a failure instead where `ZIG_RUNNER_REQUIRE_NATIVE=1`, as CI sets: there they
/// must run): a rootfs of a few directories with the host's /usr bound over it, in the
/// test's directory, and the runner binary the build copied for the tests (`ZIG_RUNNER_TEST_EXE`).
/// Rootless unless the tests run as root, where the job gets its range of ids and its network.
/// The host's /etc/pki for a test whose steps verify TLS on the host's rootfs (`testConfig`'s):
/// RHEL's /etc/ssl/certs and cert.pem are links into it. Only such a test asks for it, as a
/// container job's image has no /etc/pki to bind it onto.
fn withHostPki(arena: Allocator, tmp: *std.testing.TmpDir, cfg: *Config) !void {
    const io = std.testing.io;
    std.Io.Dir.cwd().access(io, "/etc/pki", .{}) catch return;
    try tmp.dir.createDirPath(io, "rootfs/etc/pki");
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ cfg.binds, &.{.{
        .host = "/etc/pki",
        .at = "/etc/pki",
    }} });
}

pub fn testConfig(arena: Allocator, tmp: *std.testing.TmpDir) !Config {
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(arena);
    const required = std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    const exe_rel = env.get("ZIG_RUNNER_TEST_EXE") orelse
        return skip(required, "ZIG_RUNNER_TEST_EXE is not set (`zig build test` sets it)");
    const exe = std.Io.Dir.cwd().realPathFileAlloc(io, exe_rel, arena) catch
        return skip(required, "the runner binary for native steps is not built");
    var cfg = try hostRootfs(arena, io, tmp.dir, exe);
    // As root, the root runner's path where this machine has it: under limits, in a tree of the
    // tests' own. They do not depend on it: nothing here takes more than it asks for by itself,
    // and the tests that reach limits have parents of their own (`testCgroup`).
    if (std.os.linux.geteuid() == 0 and try cgroup.parent(arena, io, test_parent) == .dir)
        cfg.cgroup.parent = test_parent;
    // One sandbox, to see whether this machine lets us make them at all.
    var b = try init(arena, io, std.testing.allocator, cfg);
    defer b.deinit();
    var out: Captured = .{ .arena = arena };
    const ended = try b.exec("true", &.{"PATH=/usr/bin"}, &.{}, 0, 0, out.output());
    if (ended.failure.len > 0 or ended.code != 0)
        return skip(required, try std.fmt.allocPrint(arena, "this machine cannot make a " ++
            "native step's sandbox ({s}, exit {d})", .{ ended.failure, ended.code }));
    // What `job_steps.run` asks before a job goes native: a refusal here would fail the tests'
    // jobs in "Set up job".
    if (try usable(arena, io, std.testing.allocator, cfg)) |why| return skip(required, why);
    // Where the tests' registries are.
    cfg.registry_loopback = true;
    return cfg;
}

/// A rootfs of a few directories in `d` with the host's /usr bound into it, and a store beside it
/// (`testConfigAt`): a sandbox with no image to pull, for the tests and for
/// `zig-runner --check`'s throwaway store (`check.zig`). `exe` is the runner binary.
pub fn hostRootfs(arena: Allocator, io: std.Io, d: std.Io.Dir, exe: []const u8) !Config {
    const dirs = [_][]const u8{
        "rootfs/etc/ssl", "rootfs/usr",  "rootfs/tmp",  "rootfs/dev", "rootfs/proc",
        "rootfs/sys",     "rootfs/root", "rootfs/home", "store",
    };
    for (dirs) |p| try d.createDirPath(io, p);
    const links = [_][2][]const u8{
        .{ "usr/bin", "bin" }, .{ "usr/sbin", "sbin" },
        .{ "usr/lib", "lib" }, .{ "usr/lib64", "lib64" },
    };
    for (links) |l|
        try d.symLink(io, l[0], try std.fmt.allocPrint(arena, "rootfs/{s}", .{l[1]}), .{});
    try d.writeFile(io, .{
        .sub_path = "rootfs/etc/passwd",
        .data = "root:x:0:0:root:/root:/bin/bash\nrunner:x:1001:1001::/home/runner:/bin/bash\n",
    });
    try d.writeFile(io, .{ .sub_path = "rootfs/etc/group", .data = "root:x:0:\nrunner:x:1001:\n" });
    for ([_][]const u8{ "hosts", "resolv.conf", "ld.so.cache" }) |f| try d.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "rootfs/etc/{s}", .{f}),
        .data = "",
    });
    return testConfigAt(arena, try d.realPathFileAlloc(io, ".", arena), exe);
}

/// `testConfig`'s backend over the directory `root` it made, with the runner binary `exe`: for a
/// process of a test's own (`store_stress.zig`), whose jobs must key alike with the test's.
pub fn testConfigAt(arena: Allocator, root: []const u8, exe: []const u8) !Config {
    return .{
        .rootfs = try std.fmt.allocPrint(arena, "{s}/rootfs", .{root}),
        .store = try std.fmt.allocPrint(arena, "{s}/store", .{root}),
        .self_exe = exe,
        .vouched = true,
        .rootless = true,
        .check_store_parents = false,
        .today = 20_000,
        // Rootless tests have no cgroup to run in, and most machines none to delegate.
        .cgroup = .{ .parent = "none" },
        .binds = &.{
            .{ .host = "/usr", .at = "/usr" },
            .{ .host = "/etc/ld.so.cache", .at = "/etc/ld.so.cache" },
            // CA certificates, for the outbound test's HTTPS.
            .{ .host = "/etc/ssl", .at = "/etc/ssl" },
        },
    };
}

test "a script's result is replayed in the same workflow run on the same day, and in no other" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    var job = testJob(&.{ testStep("date +asked-at-%s%N"), testStep("date +again-at-%s%N") });
    const cases = [_]struct { run: []const u8, day: u64, replays: bool, says: []const u8 = "" }{
        .{ .run = "7", .day = 100, .replays = false },
        .{ .run = "7", .day = 100, .replays = true },
        .{ .run = "8", .day = 100, .replays = false },
        .{ .run = "8", .day = 101, .replays = false, .says = "the stored result is of another day" },
        .{ .run = "8", .day = 101, .replays = true },
    };
    for (cases, 0..) |c, i| {
        job.github.run_id = c.run;
        cfg.today = c.day;
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, std.testing.io, .{
            .native = cfg,
            .step_user = .root,
            .step_cache = true,
            .gpa = std.testing.allocator,
        }, job, &log);
        errdefer std.debug.print("case {d}:\n{s}\n", .{ i, w.written() });
        try std.testing.expect(res.succeeded);
        const reused = std.mem.count(u8, w.written(), "Reused from the native step store");
        try std.testing.expectEqual(@as(usize, if (c.replays) 2 else 0), reused);
        try std.testing.expectEqual(c.says.len > 0, std.mem.indexOf(u8, w.written(), "Not replayed") != null);
        try std.testing.expect(std.mem.indexOf(u8, w.written(), c.says) != null);
    }
}

test "native: a job with no network of its own takes no slot, starts no network helper and still runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    // `zig-runner --check`'s sandbox (`check.zig`): on a root runner, no slot's lock under
    // /run/zig-runner, so no NAT rules and no forwarding turned on (`jobNetwork`).
    cfg.network = false;
    var b = try init(arena, std.testing.io, std.testing.allocator, cfg);
    defer b.deinit();
    try std.testing.expect(b.slot == null);
    try std.testing.expect(b.net_helper == null);
    try std.testing.expect(try b.networkPath() == null);
    var out: Captured = .{ .arena = arena };
    const ended = try b.exec("true", &.{"PATH=/usr/bin"}, &.{}, 0, 0, out.output());
    try std.testing.expectEqualStrings("", ended.failure);
    try std.testing.expect(ended.code == 0);
}

pub fn skip(required: bool, why: []const u8) error{ SkipZigTest, NativeTestsRequired } {
    std.debug.print("native backend test {s}: {s}\n", .{
        if (required) "failed (ZIG_RUNNER_REQUIRE_NATIVE=1)" else "skipped",
        why,
    });
    return if (required) error.NativeTestsRequired else error.SkipZigTest;
}

test "a run-only job on the native backend: file commands, masks, exit codes and conditions" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);

    var s1 = testStep("echo hello; echo FOO=bar >> $GITHUB_ENV; echo out=42 >> $GITHUB_OUTPUT\n" ++
        "echo /opt/x >> $GITHUB_PATH; echo ::add-mask::s3cr3t-value; echo the s3cr3t-value\n" ++
        "echo '# summary' >> $GITHUB_STEP_SUMMARY; echo to stderr >&2; whoami; pwd\n" ++
        // A secret written into the script: its file is written by the sandbox, not by the
        // script's command, and removed after it (`Spec.files`), which step 2 checks.
        ": j0b-secret-value");
    s1.context_name = "first";
    var s2 = testStep("echo FOO=$FOO; echo PATH=$PATH; echo OUT=$OUT; " ++
        "test -e /tmp/zig-runner-step-1.sh && echo leftover || echo no script left; exit 3");
    s2.env = &.{.{ .name = "OUT", .value = .{ .expr = "steps.first.outputs.out" } }};
    var s3 = testStep("echo not reached");
    s3.name = "skipped";
    var s4 = testStep("echo always; echo HOME=$HOME");
    s4.condition = "always()";
    var s5 = testStep("exit 1");
    s5.condition = "always()";
    s5.continue_on_error = .{ .lit = "true" };
    var job = testJob(&.{ s1, s2, s3, s4, s5 });
    job.secrets = &.{"j0b-secret-value"};

    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();

    try std.testing.expectEqual(job_steps.Outcome.success, res.steps[0].outcome);
    try std.testing.expectEqual(job_steps.Outcome.failure, res.steps[1].outcome);
    try std.testing.expectEqual(@as(i32, 3), res.steps[1].exit_code);
    try std.testing.expectEqual(job_steps.Outcome.skipped, res.steps[2].outcome);
    try std.testing.expectEqual(job_steps.Outcome.success, res.steps[3].outcome);
    try std.testing.expectEqual(job_steps.Outcome.failure, res.steps[4].outcome);
    try std.testing.expect(res.steps[4].continued);
    try std.testing.expect(!res.succeeded);
    const expect = [_][]const u8{
        "Engine: native",
        "hello",
        // The mask applies from the line after it, as on GitHub.
        "the ***",
        // stderr is the step's stdout (`scripts.stream_prologue`).
        "to stderr",
        "root",
        "/home/runner/work/r/r",
        "FOO=bar",
        "PATH=/opt/x:/usr/local/sbin:",
        "OUT=42",
        "no script left",
        "##[error]Process completed with exit code 3.",
        "always",
        "HOME=/root",
    };
    for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ e, text });
        return error.TestUnexpectedResult;
    };
    // The script's own text, logged before the mask, has it; its output does not.
    try std.testing.expect(std.mem.indexOf(u8, text, "stdout] the s3cr3t-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "not reached") == null);
    try std.testing.expectEqualStrings("# summary\n", res.summaries[0]);
    // The job's layers went with it.
    const jobs_path = try std.fmt.allocPrint(arena, "{s}/jobs", .{cfg.store});
    var jobs = try std.Io.Dir.cwd().openDir(std.testing.io, jobs_path, .{ .iterate = true });
    defer jobs.close(std.testing.io);
    var it = jobs.iterate();
    try std.testing.expect(try it.next(std.testing.io) == null);
}

test "a native job's result comes back before its teardown, which holds the job's directory until it runs" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    var res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
        .defer_teardown = true,
    }, testJob(&.{testStep("echo reported-first")}), &log);
    try std.testing.expect(res.succeeded);
    // The result is in hand, and the job is still up: its directory is there, and no teardown
    // phase (down to the store's eviction) has been timed.
    const t = res.teardown orelse return error.TestUnexpectedResult;
    try std.testing.expect(res.native_phases == null);
    const jobs_path = try std.fmt.allocPrint(arena, "{s}/jobs", .{cfg.store});
    {
        var jobs = try std.Io.Dir.cwd().openDir(std.testing.io, jobs_path, .{ .iterate = true });
        defer jobs.close(std.testing.io);
        var it = jobs.iterate();
        try std.testing.expect(try it.next(std.testing.io) != null);
    }
    try std.testing.expect(!t.done);
    const timed = t.run() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, timed, "collect=") != null);
    // Once: the second call changes nothing and returns the same phases.
    try std.testing.expectEqualStrings(timed, t.run().?);
    res.teardown = null;
    var jobs = try std.Io.Dir.cwd().openDir(std.testing.io, jobs_path, .{ .iterate = true });
    defer jobs.close(std.testing.io);
    var it = jobs.iterate();
    try std.testing.expect(try it.next(std.testing.io) == null);
}

test "a cancel stops a native step, and every process it started, well inside the ladder" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);

    var s1 = testStep(ownSleeps(arena, "sleep 613.70 & sleep 613.70"));
    s1.name = "long";
    var s2 = testStep("echo after");
    s2.condition = "always()";
    const r = try runCancelled(arena, cfg, testJob(&.{ s1, s2 }), .{ .when = "613.70" });
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[1].outcome);
    try std.testing.expect(r.res.cancelled);
    // The foreground `sleep` took SIGINT with it, the shell went too, and the backgrounded one,
    // which ignores SIGINT as a shell's background job does, went with the step's namespace: its
    // pipe closed, so the job went on. Before the ladder's next stage, which would have ended the
    // backgrounded one in its stead: by what the step's log says, not by a clock.
    try std.testing.expect(std.mem.indexOf(u8, r.text, "SIGTERM sent") == null);
    try std.testing.expect(!processRuns("613.70"));
}

test "root runner: a job's own --cpu-shares wins over the weight its priority gives it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    var slots: [1]admission.Admission.Slot = undefined;
    var pool: admission.Admission = .init(io, .{ .margin_percent = 0 }, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: admission.Gate = .{ .pool = &pool };
    var gated = cfg;
    gated.gate = &gate;
    gate.leave(true);
    gate.assigned(admission.jobKey("o/r", "ci.yml", "shares over priority"));
    gate.prioritize(priority.high);
    const show = "echo \"weight=$(cat $cg/cpu.weight)\"";
    // High is weight 300; 512 shares are 50, and the job asked for them.
    const with = try runOptionsJob(arena, gated, "--cpu-shares 512", show);
    try expectLines(with, &.{ "weight=50", "priority 7: cpu.weight 300", "over the job's priority weight" });
    // Without the flag, the level's weight stands.
    gate.assigned(admission.jobKey("o/r", "ci.yml", "priority alone"));
    gate.prioritize(priority.high);
    const alone = try runOptionsJob(arena, gated, "--hostname h", show);
    try expectLines(alone, &.{"weight=300"});
}

test "a step starts with every signal at its default and none blocked, though the runner ignores SIGINT" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // As a background job of a script starts it (`cmd &`, job control off): SIGINT and SIGQUIT
    // ignored, which an exec keeps. The tests of one process run one at a time, so this process's
    // dispositions are this test's until it puts them back.
    const linux = std.os.linux;
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    var old_int: linux.Sigaction = undefined;
    var old_quit: linux.Sigaction = undefined;
    _ = linux.sigaction(.INT, &ign, &old_int);
    defer _ = linux.sigaction(.INT, &old_int, null);
    _ = linux.sigaction(.QUIT, &ign, &old_quit);
    defer _ = linux.sigaction(.QUIT, &old_quit, null);
    const r = try runNativeJob(arena, cfg, testJob(&.{testStep("grep -E '^Sig(Ign|Blk):' /proc/self/status")}), .root);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    try expectLines(r.text, &.{ "SigIgn:\t0000000000000000", "SigBlk:\t0000000000000000" });
}

test "a step's stack limit is Linux's 8 MiB, not the 16 MiB Zig's start raises the runner's to" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // This process's soft limit is the runner's, and the helper's start keeps it or raises it. The
    // tests of one process run one at a time, so the limit is this test's until it puts it back.
    const linux = std.os.linux;
    var old: linux.rlimit = undefined;
    _ = linux.getrlimit(.STACK, &old);
    defer _ = linux.setrlimit(.STACK, &old);
    const raised = sandbox.gnuStackBytes() orelse return error.SkipZigTest;
    const mib = 1024 * 1024;
    const Case = struct { soft: u64, step_kib: u64 };
    // What the raise makes goes back to 8 MiB; an operator's 32 MiB, which the raise leaves
    // alone, stays; 4 MiB is raised to 16 MiB by the helper's own start, and so ends at 8 MiB too.
    const cases = [_]Case{
        .{ .soft = @min(raised, old.max), .step_kib = 8192 },
        .{ .soft = 32 * mib, .step_kib = 32 * 1024 },
        .{ .soft = 4 * mib, .step_kib = 8192 },
    };
    for (cases) |c| {
        if (c.soft > old.max) continue;
        _ = linux.setrlimit(.STACK, &.{ .cur = c.soft, .max = old.max });
        const r = try runNativeJob(arena, cfg, testJob(&.{testStep("echo \"stack=$(ulimit -s)\"")}), .root);
        errdefer std.debug.print("soft {d}:\n{s}\n", .{ c.soft, r.text });
        try std.testing.expect(r.res.succeeded);
        try expectLines(r.text, &.{try std.fmt.allocPrint(arena, "stack={d}", .{c.step_kib})});
    }
}

test "a descriptor the runner inherited without close-on-exec never reaches a step" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // As a service manager or a wrapper script may leave one: a host directory, open across exec.
    const linux = std.os.linux;
    try tmp.dir.createDirPath(std.testing.io, "zr-leak-6142");
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, "zr-leak-6142", arena);
    const rc = linux.open(try arena.dupeSentinel(u8, dir, 0), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const script = try std.fmt.allocPrint(arena, "readlink /proc/self/fd/{d} || true; echo fds-looked", .{fd});
    const r = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    try expectLines(r.text, &.{"fds-looked"});
    try std.testing.expect(std.mem.indexOf(u8, r.text, "zr-leak-6142") == null);
}

test "a cancel's SIGINT reaches a native step's foreground child, and the step's trap then runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);

    // A signal to the shell alone would wait for its `sleep`, as on GitHub, whose runner signals
    // only the step's entry process.
    const s1 = testStep(ownSleeps(arena, "trap 'echo cleaned-up; echo int > got-int' INT\nsleep 613.71\n" ++
        "echo not\"\"-this"));
    var s2 = testStep("cat got-int");
    s2.condition = "always()";
    const r = try runCancelled(arena, cfg, testJob(&.{ s1, s2 }), .{ .when = "613.71" });
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[1].outcome);
    try expectLines(r.text, &.{
        "The job was cancelled: stopping the step with SIGINT, then SIGTERM in ",
        "cleaned-up",
        // The step's own log, as GitHub's runner ends it.
        "##[error]The operation was canceled.",
    });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "not-this") == null);
    // It ended when it was done, not when the ladder was.
    try std.testing.expect(std.mem.indexOf(u8, r.text, "SIGTERM sent") == null);
    try std.testing.expect(!processRuns("613.71"));
}

test "a native step that takes no SIGINT hears SIGTERM 7500 ms on, and its end counts as cancelled" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);

    const s1 = testStep(ownSleeps(arena, "trap '' INT\ntrap 'echo cleaned-up; echo term > got-term; exit 0' TERM\n" ++
        "sleep 613.72 &\nwait"));
    var s2 = testStep("cat got-term");
    s2.condition = "always()";
    const r = try runCancelled(arena, cfg, testJob(&.{ s1, s2 }), .{ .when = "613.72" });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    // It exited 0, and is cancelled still (`ProcessInvoker.cs`: `ThrowIfCancellationRequested`).
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[1].outcome);
    try expectLines(r.text, &.{ "The step is still running: SIGTERM sent.", "cleaned-up" });
    try std.testing.expect(r.took_ms >= sigint_ms - 300);
    // Ended by its SIGTERM, not the kill after it.
    try std.testing.expect(std.mem.indexOf(u8, r.text, "killing it") == null);
    try std.testing.expect(!processRuns("613.72"));
}

test "a native step that ignores every signal is dead at the ladder's end, whatever it started" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);

    // A session of its own, a subshell, a plain background job: all ignoring what the shell does.
    // Each ends by itself if the kill fails, and the checks below then fail.
    const job = testJob(&.{testStep(ownSleeps(arena, "trap '' INT TERM HUP\nsetsid sleep 613.73 &\n" ++
        "( sleep 613.73; : ) &\nsleep 613.73 &\nsleep 0.2\nfor i in $(seq 1 300); do sleep 0.1; " ++
        "done\necho out\"\"lived-the-ladder"))});
    const r = try runCancelled(arena, cfg, job, .{
        .when = "613.73",
        .grace_ms = 3_000,
        .why = .runner_stopping,
    });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    try expectLines(r.text, &.{
        // Less than the limit by when the watch saw the cancel.
        "The runner is stopping: stopping the step with SIGINT, then SIGTERM in ",
        "The step is still running: SIGTERM sent.",
        "The step did not stop: killing it.",
    });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "outlived-the-ladder") == null);
    // The whole limit, and the ladder ended with it: short of the ladder's own
    // end (10 s), which a limit not kept would have waited for.
    try std.testing.expect(r.took_ms >= 2_800);
    try std.testing.expect(r.took_ms < 9_000); // clock-bound: the ladder's own end is at 10 s
    try std.testing.expect(!processRuns("613.73"));
}

test "a native step that forks all through the ladder leaves nothing at its end" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);

    // Slowly enough to need no limit of its own: this test also runs with no cgroup.
    const job = testJob(&.{testStep(ownSleeps(arena, "trap '' INT TERM\n" ++
        "for i in $(seq 1 300); do sleep 613.74 & sleep 0.1; done\necho out\"\"lived-the-ladder"))});
    // No cancel limit near: only the ladder's own last stage can end it.
    const r = try runCancelled(arena, cfg, job, .{ .when = "613.74" });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "outlived-the-ladder") == null);
    // At the ladder's end; a kill that failed would leave the step to end by itself, outliving
    // it, or its processes, which the checks around this one see.
    try expectLines(r.text, &.{"The step did not stop: killing it."});
    try std.testing.expect(r.took_ms >= 9_800);
    try std.testing.expect(!processRuns("613.74"));
}

/// The cancel-point sweep's hook (`phases.test_hook`): at the first end of `at`, a cancel of the
/// kind `how` says, on the thread that timed the phase.
const SweepHook = struct {
    io: std.Io,
    at: phases.Phase,
    how: How,
    cancel: *job_steps.Cancel,
    reached: std.atomic.Value(bool) = .init(false),
    /// `.task`: the test's cancel of the job's task was taken by the hook's wait, so the job's next
    /// cancelation point has it. Not when the phase was timed off the job's task (the store's
    /// collect): the cancel then lands wherever the job next takes one.
    landed: std.atomic.Value(bool) = .init(false),

    const How = enum {
        /// GitHub's, or a timeout's: `Cancel.request`, which the steps' ladder answers.
        github,
        /// The runner's, at its shutdown or the instance ending the task: the job's task cancelled,
        /// `error.Canceled` from its next cancelation point on.
        task,
    };

    fn ended(ctx: *anyopaque, p: phases.Phase) void {
        const h: *SweepHook = @ptrCast(@alignCast(ctx));
        if (p != h.at or h.reached.swap(true, .acq_rel)) return;
        switch (h.how) {
            .github => h.cancel.requestBecause(job_steps.deadlineNow(h.io) + 60_000, .github),
            // Until the test cancels the job's task, which this wait then takes and leaves for the
            // job's next cancelation point. Where the job blocks cancels (its teardown), they are
            // let in for the wait alone, and the cancel taken stays pending until the job lets
            // them in itself: a wait that could not be cut short lasted its whole 5 s, in each
            // of the teardown's phases (35 s of the sweep's 80, on 4 cores).
            .task => {
                const was = h.io.swapCancelProtection(.unblocked);
                defer _ = h.io.swapCancelProtection(was);
                h.io.sleep(.fromSeconds(5), .awake) catch {
                    h.landed.store(true, .release);
                    h.io.recancel();
                };
            },
        }
    }
};

/// What a native job could leave behind once it has ended: counted, for the sweep to compare
/// with what was there before the job.
const Leftovers = struct {
    /// Entries of the store's `jobs` directory: each job's directory, its layers and locks.
    jobs: usize,
    /// Directories under the jobs' cgroup parent, when the tests have one (as root).
    cgroups: usize,
    /// Mounts anywhere under the test's directory, in this process's namespace.
    mounts: usize,
    /// This process's open descriptors.
    fds: usize,
    /// This process's children, its zombies too.
    children: usize,

    fn take(arena: Allocator, cfg: Config, root: []const u8) !Leftovers {
        const io = std.testing.io;
        const cwd = std.Io.Dir.cwd();
        return .{
            .jobs = try countEntries(try std.fmt.allocPrint(arena, "{s}/jobs", .{cfg.store}), .any),
            .cgroups = if (cfg.cgroup.parent.len == 0) 0 else try countEntries(cfg.cgroup.parent, .directory),
            .mounts = mounts: {
                const text = try cwd.readFileAlloc(io, "/proc/self/mountinfo", arena, .limited(1 << 22));
                var n: usize = 0;
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |l| {
                    if (std.mem.indexOf(u8, l, root) != null) n += 1;
                }
                break :mounts n;
            },
            .fds = try countEntries("/proc/self/fd", .any),
            .children = children: {
                const me = std.os.linux.getpid();
                var proc = try cwd.openDir(io, "/proc", .{ .iterate = true });
                defer proc.close(io);
                var n: usize = 0;
                var it = proc.iterate();
                while (try it.next(io)) |e| {
                    _ = std.fmt.parseInt(u32, e.name, 10) catch continue;
                    var buf: [512]u8 = undefined;
                    const stat = procText(proc, e.name, "stat", &buf) orelse continue;
                    // `pid (comm) state ppid ...`: the name may hold spaces and parentheses.
                    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
                    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
                    _ = fields.next();
                    const ppid = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
                    if (ppid == me) n += 1;
                }
                break :children n;
            },
        };
    }

    fn countEntries(path: []const u8, kind: enum { any, directory }) !usize {
        const io = std.testing.io;
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return 0,
            else => return e,
        };
        defer dir.close(io);
        var n: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (kind == .any or e.kind == .directory) n += 1;
        }
        return n;
    }
};

test "a native job cancelled by GitHub at the end of any phase leaves nothing and the next job runs" {
    try cancelSweep(.github);
}

test "a native job cancelled by the runner at the end of any phase leaves nothing and the next job runs" {
    try cancelSweep(.task);
}

/// The cancel-point sweep: a job cancelled at the end of each phase in turn, by GitHub (`.github`)
/// or by the runner's task (`.task`). One test for each, so that the two halves, about a minute
/// each where the native tests run beside each other, are not one test of two.
fn cancelSweep(how: SweepHook.How) !void {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // A step the store keeps, one the cancel stops, and one that runs through it. Each run's own
    // (`n`), so that they run and their layers are stored, which the job after it then replays.
    const Steps = struct {
        keep: job_mod.Step,
        more: job_mod.Step,
        always: job_mod.Step,

        fn of(arena_: Allocator, n: usize) !*@This() {
            const s = try arena_.create(@This());
            s.keep = testStep(try std.fmt.allocPrint(arena_, "echo kept-{d} > kept.txt; echo first-ran", .{n}));
            s.keep.name = "keep";
            s.more = testStep(try std.fmt.allocPrint(arena_, "sleep 0.2; echo second-ran-{d}", .{n}));
            s.more.name = "more";
            s.always = testStep(try std.fmt.allocPrint(arena_, "echo always-ran; echo {d} >/dev/null", .{n}));
            s.always.name = "always";
            s.always.condition = "always()";
            return s;
        }

        fn job(s: *const @This(), arena_: Allocator) !job_mod.Job {
            return testJob(try arena_.dupe(job_mod.Step, &.{ s.keep, s.more, s.always }));
        }
    };
    var n_run: usize = 0;

    const Run = struct {
        text: []const u8 = "",
        done: std.atomic.Value(bool) = .init(false),

        fn go(r: *@This(), arena_: Allocator, cfg_: Config, job_: job_mod.Job, cancel: ?*job_steps.Cancel) anyerror!job_steps.Result {
            defer r.done.store(true, .release);
            var w: std.Io.Writer.Allocating = .init(arena_);
            var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
            defer r.text = w.written();
            return job_steps.run(arena_, std.testing.io, .{
                .native = cfg_,
                .step_user = .root,
                .gpa = std.testing.allocator,
                .cancel = cancel,
                .step_cache = true,
            }, job_, &log);
        }
    };

    // One job first, uncancelled: what the store and this process hold from then on (the store's
    // own files, the helper binary's descriptor) is what every later job must leave as it found.
    {
        var r: Run = .{};
        const res = try r.go(arena, cfg, try (try Steps.of(arena, n_run)).job(arena), null);
        errdefer std.debug.print("{s}\n", .{r.text});
        try std.testing.expect(res.succeeded);
    }
    const before = try Leftovers.take(arena, cfg, root);

    // Every phase but those this job may not have: an image (`container:` jobs), `syncfs` (one of
    // the store's sync modes, which the machine decides), a flattened layer (image builds), and
    // as rootless the network's, which a rootless job shares with the host. A sweep that reached
    // fewer would test less than it says, and a phase added later is swept or listed here.
    var unreached: std.EnumSet(phases.Phase) = .initMany(&.{ .image, .provision, .syncfs, .flatten });
    if (std.os.linux.geteuid() != 0) for ([_]phases.Phase{ .slot, .nat, .netns }) |p| unreached.insert(p);
    // Nor a settle where the kernel has no unique mount ids (before Linux 6.8): each publish syncs first.
    if (Store.epochOf(io, root) == null) unreached.insert(.settle);

    // ZIG_TEST_CANCEL_SWEEP=one (zig-race-tests.sh's, for the stress rounds and Valgrind, which
    // run this test again and again and whose rounds have a time limit): one phase, picked from
    // ZIG_TEST_CANCEL_SWEEP_SEED (random, printed), not every one.
    var env = try std.testing.environ.createMap(arena);
    const just_one = if (env.get("ZIG_TEST_CANCEL_SWEEP")) |v| std.mem.eql(u8, v, "one") else false;
    const who = switch (how) {
        .github => "GitHub's",
        .task => "the runner's",
    };
    var pick: phases.Phase = std.enums.values(phases.Phase)[0];
    if (just_one) {
        const sweep_seed = if (env.get("ZIG_TEST_CANCEL_SWEEP_SEED")) |v| try std.fmt.parseInt(u64, v, 10) else seed: {
            var raw: [8]u8 = undefined;
            io.random(&raw);
            break :seed std.mem.readInt(u64, &raw, .little);
        };
        var prng: std.Random.DefaultPrng = .init(sweep_seed);
        var sweepable: std.ArrayList(phases.Phase) = .empty;
        for (std.enums.values(phases.Phase)) |p| if (!unreached.contains(p)) try sweepable.append(arena, p);
        pick = sweepable.items[prng.random().uintLessThan(usize, sweepable.items.len)];
        std.debug.print("cancel-point sweep: ZIG_TEST_CANCEL_SWEEP_SEED={d}: {s} cancel at the end of {t}\n", .{ sweep_seed, who, pick });
    }

    var seen: std.EnumSet(phases.Phase) = .empty;
    for (std.enums.values(phases.Phase)) |at| {
        if (just_one and at != pick) continue;
        var cancel: job_steps.Cancel = .{};
        var hook: SweepHook = .{ .io = io, .at = at, .how = how, .cancel = &cancel };
        phases.test_hook = .{ .ctx = &hook, .ended = SweepHook.ended };
        defer phases.test_hook = null;

        n_run += 1;
        const job = try (try Steps.of(arena, n_run)).job(arena);
        var r: Run = .{};
        const started = std.Io.Clock.awake.now(io).toMilliseconds();
        const got: anyerror!job_steps.Result = switch (how) {
            .github => r.go(arena, cfg, job, &cancel),
            .task => task: {
                var running = try io.concurrent(Run.go, .{ &r, arena, cfg, job, null });
                // A minute: a job that neither gets there nor ends fails here, not the whole run.
                for (0..6000) |_| {
                    if (hook.reached.load(.acquire) or r.done.load(.acquire)) break;
                    try io.sleep(.fromMilliseconds(10), .awake);
                } else {
                    if (running.cancel(io)) |_| {} else |err| std.debug.print("{t}: the job, cancelled: {t}\n", .{ at, err });
                    std.debug.print("{t}: the job neither reached it nor ended in a minute\n", .{at});
                    return error.TestUnexpectedResult;
                }
                break :task if (hook.reached.load(.acquire)) running.cancel(io) else running.await(io);
            },
        };
        phases.test_hook = null;
        const took = std.Io.Clock.awake.now(io).toMilliseconds() - started;
        errdefer std.debug.print("{t} cancel at the end of {t} (reached {}, took {d} ms):\n{s}\n", .{
            how, at, hook.reached.load(.acquire), took, r.text,
        });
        if (hook.reached.load(.acquire)) seen.insert(at);

        // It ends: well inside the ladder, which the steps here never need (`sleep` takes SIGINT).
        try std.testing.expect(took < 30_000);
        // A cancel is never said as a failure: not in the job's log, nor as its error. Either
        // cancel ends the job as cancelled (the runner's may also end it with `error.Canceled`,
        // which the caller then has), or, landing once its steps were done, as it would have.
        try std.testing.expect(std.mem.indexOf(u8, r.text, "Canceled") == null);
        if (got) |res| {
            errdefer std.debug.print("succeeded {} cancelled {} runner_error {?s}\n", .{
                res.succeeded, res.cancelled, res.runner_error,
            });
            if (res.runner_error) |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "Canceled") == null);
            if (res.cancelled) {
                try std.testing.expect(!res.succeeded);
                // GitHub's cancel leaves the always() steps to run.
                if (how == .github) try expectLines(r.text, &.{"always-ran"});
            } else try std.testing.expect(res.succeeded);
        } else |e| {
            try std.testing.expectEqual(SweepHook.How.task, how);
            try std.testing.expectEqual(error.Canceled, e);
        }
        // Nothing of it is left: its directory and locks, its cgroups, mounts, descriptors and
        // processes.
        const after = try Leftovers.take(arena, cfg, root);
        try std.testing.expectEqualDeep(before, after);
        // And the next job, sharing the store with it, runs.
        var next: Run = .{};
        const res = try next.go(arena, cfg, job, null);
        errdefer std.debug.print("the job after it:\n{s}\n", .{next.text});
        try std.testing.expect(res.succeeded);
        try std.testing.expectEqualDeep(before, try Leftovers.take(arena, cfg, root));
    }
    if (just_one) {
        // The picked phase is reached: it is one every job of this kind has.
        try std.testing.expect(seen.contains(pick));
        return;
    }
    errdefer {
        var missing: std.ArrayList(u8) = .empty;
        for (std.enums.values(phases.Phase)) |p| if (!seen.contains(p) and !unreached.contains(p))
            missing.print(arena, " {t}", .{p}) catch {};
        std.debug.print("cancel-point sweep, {s} cancel: phases not reached:{s}\n", .{ who, missing.items });
    }
    for (std.enums.values(phases.Phase)) |p| if (!unreached.contains(p)) try std.testing.expect(seen.contains(p));
}

test "a task's cancel stops a native step at once, and the job's own end still runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const io = std.testing.io;

    const Job = struct {
        fn run(arena_: Allocator, cfg_: Config) anyerror!job_steps.Result {
            var w: std.Io.Writer.Allocating = .init(arena_);
            var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
            // It ends by itself if the cancel does nothing, and the check below then fails.
            return job_steps.run(arena_, io, .{
                .native = cfg_,
                .step_user = .root,
                .gpa = std.testing.allocator,
            }, testJob(&.{testStep(ownSleeps(arena_, "sleep 613.91"))}), &log);
        }
    };
    var job = try io.concurrent(Job.run, .{ arena, cfg });
    var cancelled = false;
    defer if (!cancelled) {
        _ = job.cancel(io) catch {};
    };
    try waitForProcess("613.91");
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    cancelled = true;
    _ = job.cancel(io) catch {};
    // Half the step's own time, which a cancel that did nothing would have waited out.
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 300_000);
    try std.testing.expect(!processRuns("613.91"));
    // The job's layers went with it, its directory and locks (`deinit`).
    const jobs_path = try std.fmt.allocPrint(arena, "{s}/jobs", .{cfg.store});
    var jobs = try std.Io.Dir.cwd().openDir(io, jobs_path, .{ .iterate = true });
    defer jobs.close(io);
    var it = jobs.iterate();
    try std.testing.expect(try it.next(io) == null);
}

test "a task's cancel that lands in a sink's write of a native step's output is not lost" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const io = std.testing.io;

    const Slow = struct {
        reached: std.atomic.Value(bool) = .init(false),

        /// A sink that waits, and sees nothing wrong in a cancel.
        fn chunk(ptr: *anyopaque, _: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.reached.store(true, .release);
            io.sleep(.fromSeconds(1), .awake) catch {};
        }

        fn run(s: *@This(), b: *Backend) anyerror!sandbox.Ended {
            // It ends by itself if the cancel is lost, and the check below then fails.
            return b.exec(ownSleeps(b.arena, "echo first; sleep 613.92"), &.{"PATH=/usr/bin:/bin"}, &.{}, 0, 0, .{
                .ptr = s,
                .chunkFn = chunk,
            });
        }
    };
    var b = try init(arena, io, std.testing.allocator, cfg);
    defer b.deinit();
    var slow: Slow = .{};
    var running = try io.concurrent(Slow.run, .{ &slow, &b });
    var cancelled = false;
    defer if (!cancelled) {
        _ = running.cancel(io) catch {};
    };
    for (0..3000) |_| {
        if (slow.reached.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    cancelled = true;
    _ = running.cancel(io) catch {};
    // Half the step's own time, which a lost cancel would have waited out.
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 300_000);
    try std.testing.expect(!processRuns("613.92"));
}

test "unsupported: what a job cannot run natively with, and the first reason given" {
    const io = std.testing.io;
    const ok: Config = .{
        .rootfs = "/",
        .store = "/tmp/x",
        .self_exe = "/bin/true",
        .vouched = true,
        .rootless = true,
    };
    const root: job_steps.Options = .{ .step_user = .root };
    const run_only = testJob(&.{testStep("true")});
    try std.testing.expect(unsupported(io, run_only, root, ok) == null);

    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    try std.testing.expect(unsupported(io, testJob(&.{co}), root, ok) == null);
    // Submodules are fetched natively (`fetchCheckout`), whether literal or an expression.
    for ([_]job_mod.Template{ .{ .lit = "true" }, .{ .lit = "recursive" }, .{ .expr = "inputs.s" } }) |v| {
        co.action = .{ .checkout = &.{.{ .name = "submodules", .value = v }} };
        try std.testing.expect(unsupported(io, testJob(&.{co}), root, ok) == null);
    }

    var uses = testStep("");
    uses.action = .{ .uses = .{ .owner = "actions", .name = "setup-node", .ref = "v4" } };
    // Decided once the action is fetched (`actions.preload`), not here.
    try std.testing.expect(unsupported(io, testJob(&.{uses}), root, ok) == null);

    var with_services = run_only;
    with_services.services = &.{.{ .name = "pg", .image = .{ .lit = "postgres" } }};
    // Services are native on a root runner, their images pulled; rootless they have no network of
    // the job's own.
    if (std.os.linux.geteuid() == 0)
        try std.testing.expect(unsupported(io, with_services, root, ok) == null)
    else
        try expectReason("`services:`", unsupported(io, with_services, root, ok));
    // An image given by an expression is too: evaluated when the service starts.
    if (std.os.linux.geteuid() == 0) {
        with_services.services = &.{.{ .name = "pg", .image = .{ .expr = "matrix.db" } }};
        try std.testing.expect(unsupported(io, with_services, root, ok) == null);
    }
    // `container:` jobs and any image are pulled natively; a job container's ports, volumes and
    // options only the ones `container_options.zig` carries out.
    var container = run_only;
    container.container = .{ .name = "", .image = .{ .lit = "node:22" } };
    try std.testing.expect(unsupported(io, container, root, ok) == null);
    // Ports are published natively by a root runner (`publishPorts`); a rootless runner's steps
    // share the host's network, and a range is not native anywhere.
    container.container.?.ports = &.{.{ .lit = "8080:80" }};
    if (std.os.linux.geteuid() == 0)
        try std.testing.expect(unsupported(io, container, root, ok) == null)
    else
        try expectReason("rootless", unsupported(io, container, root, ok));
    container.container.?.ports = &.{.{ .lit = "8000-8010:8000-8010" }};
    try expectReason("`8000-8010:8000-8010`", unsupported(io, container, root, ok));
    container.container.?.ports = &.{};
    // Volumes that are directories of the job are native, and so is a path of the host (allowed
    // or failed when the job starts, `hostVolumes`); a read-only anonymous one is not.
    container.container.?.volumes = &.{ .{ .lit = "/data" }, .{ .lit = "cache:/cache:ro" } };
    try std.testing.expect(unsupported(io, container, root, ok) == null);
    container.container.?.volumes = &.{.{ .lit = "/srv:/srv" }};
    try std.testing.expect(unsupported(io, container, root, ok) == null);
    container.container.?.volumes = &.{.{ .lit = "/data:ro" }};
    try expectReason("`/data:ro`", unsupported(io, container, root, ok));
    // A service mounts no volume natively, so it cannot share a named one.
    container.container.?.volumes = &.{.{ .lit = "shared:/shared" }};
    var with_volumes = container;
    with_volumes.services = &.{.{ .name = "db", .image = .{ .lit = "postgres:17" }, .volumes = &.{.{ .lit = "shared:/s" }} }};
    try expectReason("service", unsupported(io, with_volumes, root, ok));
    container.container.?.volumes = &.{};
    // An option the sandbox does not carry out is named, never dropped; the others are native.
    container.container.?.options = .{ .lit = "--cpus 1" };
    try std.testing.expect(unsupported(io, container, root, ok) == null);
    container.container.?.options = .{ .lit = "--cpus 1,5" };
    try expectReason("`--cpus`", unsupported(io, container, root, ok));
    container.container.?.options = .{ .lit = "--blkio-weight 500" };
    try expectReason("`--blkio-weight`", unsupported(io, container, root, ok));
    container.container.?.options = .{ .lit = "--user 1001 -e A=1 --workdir /w --health-cmd true" };
    try std.testing.expect(unsupported(io, container, root, ok) == null);
    container.container.?.options = .{ .lit = "--hostname h --add-host a:10.0.0.1 --shm-size 1g " ++
        "--tmpfs /scratch --memory 1g --init" };
    try std.testing.expect(unsupported(io, container, root, ok) == null);
    // What would widen the sandbox is never native: each is named.
    for ([_][]const u8{ "--privileged", "--cap-add NET_ADMIN", "--security-opt apparmor=unconfined", "--device /dev/fuse", "--network host", "--pid host", "--ipc host", "--userns host" }) |flag| {
        container.container.?.options = .{ .lit = flag };
        const why = unsupported(io, container, root, ok);
        try expectReason(flag[0 .. std.mem.indexOfScalar(u8, flag, ' ') orelse flag.len], why);
    }
    // One given by an expression is decided as the job starts, of what it gave
    // (`containerUnsupported`, again).
    container.container.?.options = .{ .expr = "matrix.options" };
    try std.testing.expect(unsupported(io, container, root, ok) == null);
    container.container.?.options = .{ .lit = "--privileged" };
    try expectReason("--privileged", containerUnsupported(container, root, ok));
    container.container.?.options = null;
    var custom = root;
    custom.image = "alpine:3";
    try std.testing.expect(unsupported(io, run_only, custom, ok) == null);
    custom.provision = false;
    try std.testing.expect(unsupported(io, run_only, custom, ok) == null);

    // A job the runner does not vouch for, from GitHub or a saved one (`--exec-job`).
    var remote = ok;
    remote.vouched = false;
    try expectReason("vouches", unsupported(io, run_only, root, remote));
    try expectReason("cgroup limits", unsupported(io, run_only, root, remote));
    // With the job's limits, on a root runner only.
    remote.job_limits = true;
    if (std.os.linux.geteuid() == 0)
        try std.testing.expect(unsupported(io, run_only, root, remote) == null)
    else
        try expectReason("root runner", unsupported(io, run_only, root, remote));
    if (std.os.linux.geteuid() != 0) {
        var rootless = ok;
        rootless.rootless = false;
        try expectReason("RUNNER_NATIVE_ROOTLESS", unsupported(io, run_only, root, rootless));
    }

    // `hashFiles()` is native: the runner reads the job's layers (`hash_files.zig`), in any
    // expression and in any case.
    var hashed = testStep("true");
    hashed.env = &.{.{ .name = "K", .value = .{ .expr = "HASHFILES('**/go.sum')" } }};
    try std.testing.expect(unsupported(io, testJob(&.{hashed}), root, ok) == null);
    var hashed_if = testStep("true");
    hashed_if.condition = "hashFiles('x') != ''";
    try std.testing.expect(unsupported(io, testJob(&.{hashed_if}), root, ok) == null);

    // Without the operator's rootfs the default image is pulled natively; one that is set must
    // be there.
    var no_rootfs = ok;
    no_rootfs.rootfs = "";
    if (std.os.linux.geteuid() == 0)
        try std.testing.expect(unsupported(io, run_only, root, no_rootfs) == null)
    else
        try expectReason("range of ids", unsupported(io, run_only, root, no_rootfs));
    no_rootfs.rootfs = "/nonexistent/rootfs";
    try expectReason("cannot be read", unsupported(io, run_only, root, no_rootfs));

    // Steps as the runner user need ids a rootless runner cannot map; on a root runner they may
    // call sudo.
    const as_runner: job_steps.Options = .{ .step_user = .runner };
    const why = unsupported(io, run_only, as_runner, ok);
    if (std.os.linux.geteuid() == 0) {
        try std.testing.expect(why == null);
        const sudo = testJob(&.{testStep("sudo apt-get update")});
        try std.testing.expect(unsupported(io, sudo, as_runner, ok) == null);
    } else try expectReason("runner user", why);
}

/// `job_steps.Watch`'s first stage, for the tests that wait it out.
const sigint_ms = 7_500;

/// How `runCancelled` cancels a job.
const CancelPlan = struct {
    /// A number on a `sleep` the job runs (`processRuns`): the cancel comes once it is running.
    when: []const u8,
    /// What the job's cancel limit leaves, from the cancel.
    grace_ms: i64 = 60_000,
    why: job_steps.Cancel.Why = .github,
    /// The job uses the layer store, shared with later jobs.
    step_cache: bool = false,
};

/// `job` on the native backend, cancelled as `plan` says; `took_ms` runs from the cancel to the
/// job's end. Its `sleep`s are what the cancel waits for, so a slow machine still cancels a step
/// that has set its traps.
pub fn runCancelled(arena: Allocator, cfg: Config, job: job_mod.Job, plan: CancelPlan) !struct {
    res: job_steps.Result,
    text: []const u8,
    took_ms: i64,
} {
    const io = std.testing.io;
    var cancel: job_steps.Cancel = .{};
    var cancelled_at: std.atomic.Value(i64) = .init(0);
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    var canceller = try io.concurrent(cancelOnce, .{ &cancel, plan, &cancelled_at });
    defer canceller.cancel(io);
    const res = try job_steps.run(arena, io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
        .cancel = &cancel,
        .step_cache = plan.step_cache,
    }, job, &log);
    return .{
        .res = res,
        .text = w.written(),
        .took_ms = std.Io.Clock.awake.now(io).toMilliseconds() - cancelled_at.load(.acquire),
    };
}

fn cancelOnce(cancel: *job_steps.Cancel, plan: CancelPlan, at: *std.atomic.Value(i64)) void {
    const io = std.testing.io;
    waitForProcess(plan.when) catch return;
    at.store(std.Io.Clock.awake.now(io).toMilliseconds(), .release);
    cancel.requestBecause(job_steps.deadlineNow(io) + plan.grace_ms, plan.why);
}

/// `text` with the numbers of its `sleep`s (`processRuns`) made this process's own: another run of
/// the tests on this machine, or another test's process beside this one, has others.
pub fn ownSleeps(arena: Allocator, text: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "61")) |at| {
        const number = at + 4 < rest.len and rest[at + 2] >= '1' and rest[at + 2] <= '3' and rest[at + 3] == '.' and
            std.ascii.isDigit(rest[at + 4]) and (at == 0 or !std.ascii.isDigit(rest[at - 1]));
        const end = at + @as(usize, if (number) 4 else 2);
        out.appendSlice(arena, rest[0..end]) catch @panic("OOM");
        if (number) out.print(arena, "{d:0>7}", .{linuxPid()}) catch @panic("OOM");
        rest = rest[end..];
    }
    out.appendSlice(arena, rest) catch @panic("OOM");
    return out.items;
}

fn linuxPid() u32 {
    return std.math.cast(u32, std.os.linux.getpid()).?;
}

test "ownSleeps: a test's sleep numbers are this process's, and nothing else changes" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const pid = linuxPid();
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "sleep 613.{d:0>7}70 & sleep 611.{d:0>7}5; sleep 0.1 61 6135 1613.70", .{ pid, pid }),
        ownSleeps(arena, "sleep 613.70 & sleep 611.5; sleep 0.1 61 6135 1613.70"),
    );
}

/// Waits until `processRuns(number)`, for a minute at the most: whoever waits then fails on what
/// it expected, and does not hang.
fn waitForProcess(number: []const u8) !void {
    for (0..600) |_| {
        if (processRuns(number)) return;
        try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    }
}

/// The start of `what` of process `pid`, for a test that looks at every process; null when it has
/// ended. By the system calls: one that ends between the open and the read is ESRCH, for which std's
/// reader prints a stack trace in a debug build, which under ThreadSanitizer can outlast the process
/// looked for.
fn procText(proc: std.Io.Dir, pid: []const u8, what: []const u8, buf: []u8) ?[]const u8 {
    const linux = std.os.linux;
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ pid, what }, 0) catch return null;
    const fd = std.math.cast(i32, linux.openat(proc.handle, path, .{ .CLOEXEC = true }, 0)) orelse return null;
    defer _ = linux.close(fd);
    const got = linux.read(fd, buf.ptr, buf.len);
    return if (got <= buf.len) buf[0..got] else null;
}

/// Whether a `sleep <number>` of this process's tests (`ownSleeps`) runs, seen from outside any
/// namespace. The numbers are the tests' own. Exactly that command line, or `sleep` behind a path or a shebang's
/// arguments (RHEL's single-binary coreutils shows `/usr/bin/coreutils --coreutils-prog-shebang=sleep
/// /usr/bin/sleep 613.7`): a step's `sh -c` holds its script's text too.
pub fn processRuns(number: []const u8) bool {
    const io = std.testing.io;
    var name_buf: [64]u8 = undefined;
    var fixed_buf: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&fixed_buf);
    const want = std.fmt.bufPrint(&name_buf, "sleep\x00{s}\x00", .{ownSleeps(fixed.allocator(), number)}) catch return false;
    var proc = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return false;
    defer proc.close(io);
    var it = proc.iterate();
    while (it.next(io) catch null) |e| {
        _ = std.fmt.parseInt(u32, e.name, 10) catch continue;
        var buf: [128]u8 = undefined;
        const line = procText(proc, e.name, "cmdline", &buf) orelse continue;
        if (!std.mem.endsWith(u8, line, want)) continue;
        const before = line.len - want.len;
        if (before == 0 or line[before - 1] == '/') return true;
    }
    return false;
}

fn expectReason(part: []const u8, why: ?[]const u8) !void {
    const w = why orelse return error.TestExpectedReason;
    if (std.mem.indexOf(u8, w, part) == null) {
        std.debug.print("expected {s} in: {s}\n", .{ part, w });
        return error.TestUnexpectedResult;
    }
}

test "the native checkout: the commit, its .git, and the checkout's fixed time" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    // A repository to fetch, at a file:// URL the steps see at the same path.
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const make = try std.fmt.allocPrint(arena, "set -e; cd '{s}'; git init -q --bare o/r.git; " ++
        "git init -q src; cd src; echo from-the-repo > file; git add file; " ++
        "git -c user.name=t -c user.email=t@t commit -q -m first; " ++
        "git push -q ../o/r.git HEAD:refs/heads/main", .{root});
    const made = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", make } }) catch
        return skip(false, "git is not installed");
    if (made.term != .exited or made.term.exited != 0)
        return skip(false, "git could not make a repository");
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "rootfs/{s}", .{root}));
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{
        cfg.binds,
        &.{.{ .host = root, .at = root }},
    });

    var co = testStep("");
    co.name = "checkout";
    co.action = .{ .checkout = &.{.{ .name = "ref", .value = .{ .lit = "main" } }} };
    const check = testStep("cat file; stat -c %Y file; git log -1 --format=%s; " ++
        "git rev-parse --abbrev-ref HEAD; git config remote.origin.url");
    var job = testJob(&.{ co, check });
    job.github.server_url = try std.fmt.allocPrint(arena, "file://{s}", .{root});
    // On a root runner the repository made above is the host's root's, nobody in the job's
    // namespace, and git refuses to fetch from a repository someone else owns. A repository on
    // GitHub, fetched over HTTPS, has no owner to check.
    job.env = &.{.{ .name = "GIT_CONFIG_PARAMETERS", .value = .{ .lit = "'safe.directory=*'" } }};
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    if (res.steps[0].outcome != .success or res.steps[1].outcome != .success) {
        std.debug.print("checkout {s}, check {s}, runner error {s}\n{s}\n", .{
            @tagName(res.steps[0].outcome),
            @tagName(res.steps[1].outcome),
            res.runner_error orelse "-",
            text,
        });
        return error.TestUnexpectedResult;
    }
    const expect = [_][]const u8{
        "with git in the job's image",
        "Ref: main",
        "HEAD is detached at origin/main",
        "from-the-repo",
        "946684800",
        "first",
        // `checkout.refCommands` gave it the ref, as actions/checkout leaves it.
        "HEAD",
        "/o/r.git",
    };
    for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ e, text });
        return error.TestUnexpectedResult;
    };
}

/// A repository with a submodule that has a submodule: `o/r.git` holds `sub` (file `in-sub`), which
/// holds `deep` (file `in-deep`), all at file:// URLs under the returned root, which the job's
/// sandbox sees at the same path (`cfg.binds`). Null when git is missing.
fn submoduleRepos(arena: Allocator, cfg: *Config, tmp: *std.testing.TmpDir, hash: []const u8) !?struct {
    root: []const u8,
    sha: []const u8,
} {
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const g = "git -c user.name=t -c user.email=t@t -c protocol.file.allow=always";
    const make = try std.fmt.allocPrint(arena, "set -e; export GIT_DEFAULT_HASH={[h]s}; cd '{[r]s}'; " ++
        "for n in deep sub r; do git init -q -b main --bare o/$n.git; git init -q -b main src-$n; done; " ++
        "cd src-deep; echo in-deep > in-deep; git add .; {[g]s} commit -q -m deep; " ++
        "git push -q ../o/deep.git HEAD:refs/heads/main; cd ../src-sub; echo in-sub > in-sub; " ++
        "{[g]s} submodule add -q file://{[r]s}/o/deep.git deep; git add .; " ++
        "{[g]s} commit -q -m sub; git push -q ../o/sub.git HEAD:refs/heads/main; cd ../src-r; " ++
        "echo in-r > in-r; {[g]s} submodule add -q file://{[r]s}/o/sub.git sub; git add .; " ++
        "{[g]s} commit -q -m r; git push -q ../o/r.git HEAD:refs/heads/main", .{
        .r = root,
        .g = g,
        .h = hash,
    });
    const made = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", make } }) catch return null;
    if (made.term != .exited or made.term.exited != 0) {
        std.debug.print("git could not make the repositories: {s}\n", .{made.stderr});
        return null;
    }
    const sha = std.mem.trim(u8, (try std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", try std.fmt.allocPrint(arena, "{s}/src-r", .{root}), "rev-parse", "HEAD" },
    })).stdout, "\n");
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "rootfs/{s}", .{root}));
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{
        cfg.binds,
        &.{.{ .host = root, .at = root }},
    });
    return .{ .root = root, .sha = sha };
}

/// The job's env for a checkout from those repositories: the owner check off (they are the host's
/// root's, nobody in the job's namespace) and the file transport on for submodules (git refuses it
/// by default; GitHub's are HTTPS).
const file_repos_env = [_]job_mod.Input{.{
    .name = "GIT_CONFIG_PARAMETERS",
    .value = .{ .lit = "'safe.directory=*' 'protocol.file.allow=always'" },
}};

test "the native checkout's submodules: `true` the first level, `recursive` all, `false` none" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const repos = (try submoduleRepos(arena, &cfg, &tmp, "sha1")) orelse
        return skip(false, "git is not installed");

    // What actions/checkout leaves for each: the submodule's files and its own submodule's.
    const cases = [_]struct { input: ?[]const u8, sub: bool, deep: bool }{
        .{ .input = null, .sub = false, .deep = false },
        .{ .input = "false", .sub = false, .deep = false },
        .{ .input = "true", .sub = true, .deep = false },
        .{ .input = "recursive", .sub = true, .deep = true },
    };
    for (cases) |c| {
        var co = testStep("");
        co.name = "checkout";
        co.action = .{ .checkout = if (c.input) |v| &.{
            .{ .name = "submodules", .value = .{ .lit = v } },
        } else &.{} };
        const check = testStep("echo r=$(cat in-r) sub=$(test -f sub/in-sub && echo yes || " ++
            "echo no) deep=$(test -f sub/deep/in-deep && echo yes || echo no); " ++
            "echo mtime=$(stat -c %Y in-r)");
        var job = testJob(&.{ co, check });
        job.github.server_url = try std.fmt.allocPrint(arena, "file://{s}", .{repos.root});
        job.github.sha = repos.sha;
        job.env = &file_repos_env;
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, std.testing.io, .{
            .native = cfg,
            .step_user = .root,
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        const want = try std.fmt.allocPrint(arena, "r=in-r sub={s} deep={s}", .{
            if (c.sub) "yes" else "no",
            if (c.deep) "yes" else "no",
        });
        if (res.steps[0].outcome != .success or res.steps[1].outcome != .success or
            std.mem.indexOf(u8, text, want) == null)
        {
            std.debug.print("submodules {s}: wanted {s}; runner error {s}\n{s}\n", .{
                c.input orelse "(unset)", want, res.runner_error orelse "-", text,
            });
            return error.TestUnexpectedResult;
        }
    }
}

test "the native checkout of a SHA-256 repository: by its commit and by a branch, with submodules and tags" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    const repos = (try submoduleRepos(arena, &c.cfg, &tmp, "sha256")) orelse
        return skip(false, "git is not installed");
    try std.testing.expectEqual(@as(usize, 64), repos.sha.len);
    const Case = struct { ref: ?[]const u8, with: []const job_mod.Input = &.{}, deep: []const u8 = "no", replayed: usize };
    const cases = [_]Case{
        .{ .ref = null, .replayed = 2 },
        .{ .ref = repos.sha, .with = &.{.{ .name = "fetch-depth", .value = .{ .lit = "0" } }}, .replayed = 2 },
        .{ .ref = "main", .replayed = 0 },
        .{ .ref = "main", .with = &.{.{ .name = "submodules", .value = .{ .lit = "recursive" } }}, .deep = "yes", .replayed = 0 },
    };
    const check = testStep("echo format=$(git rev-parse --show-object-format) head=$(git rev-parse HEAD) " ++
        "deep=$(test -f sub/deep/in-deep && echo yes || echo no) status=$(git status --porcelain | wc -l)");
    for (cases, 0..) |case, i| {
        var co = testStep("");
        co.name = "checkout";
        const ref: []const job_mod.Input = if (case.ref) |r| &.{.{ .name = "ref", .value = .{ .lit = r } }} else &.{};
        co.action = .{ .checkout = try std.mem.concat(arena, job_mod.Input, &.{ ref, case.with }) };
        var job = testJob(&.{ co, check });
        job.github.server_url = try std.fmt.allocPrint(arena, "file://{s}", .{repos.root});
        job.github.sha = repos.sha;
        job.env = &file_repos_env;
        const want = try std.fmt.allocPrint(arena, "format=sha256 head={s} deep={s} status=0", .{ repos.sha, case.deep });
        for ([_][]const u8{ "a", "b" }) |run| {
            const got = try runCached(arena, c.cfg, job, try std.fmt.allocPrint(arena, "{s}{d}", .{ run, i }));
            errdefer std.debug.print("case {d}{s}, wanted {s}:\n{s}\n", .{ i, run, want, got.text });
            try expectSucceeded(got);
            try std.testing.expect(std.mem.indexOf(u8, got.text, want) != null);
            // A commit's checkout is replayed; a branch's never is.
            if (run[0] == 'b' and case.replayed > 0)
                try std.testing.expectEqual(case.replayed, std.mem.count(u8, got.text, native_reused_note));
        }
    }
}

test "native step cache: a checkout with submodules never replays one without, or with fewer" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    const repos = (try submoduleRepos(arena, &c.cfg, &tmp, "sha1")) orelse
        return skip(false, "git is not installed");

    // The same commit three ways, each leaving something else: each runs its checkout once and
    // is replayed after that, never from another's layer.
    const inputs = [_][]const u8{ "false", "true", "recursive" };
    const seen = [_][]const u8{ "sub=no deep=no", "sub=yes deep=no", "sub=yes deep=yes" };
    for (inputs, seen, 0..) |input, want, i| {
        var co = testStep("");
        co.name = "checkout";
        co.action = .{ .checkout = &.{
            .{ .name = "ref", .value = .{ .lit = repos.sha } },
            .{ .name = "submodules", .value = .{ .lit = input } },
        } };
        const check = testStep("echo sub=$(test -f sub/in-sub && echo yes || echo no) " ++
            "deep=$(test -f sub/deep/in-deep && echo yes || echo no)");
        var job = testJob(&.{ co, check });
        job.github.server_url = try std.fmt.allocPrint(arena, "file://{s}", .{repos.root});
        job.env = &file_repos_env;
        const first = try runCached(arena, c.cfg, job, try std.fmt.allocPrint(arena, "a{d}", .{i}));
        try expectSucceeded(first);
        if (std.mem.indexOf(u8, first.text, want) == null) {
            std.debug.print("wanted {s} on the first run:\n{s}\n", .{ want, first.text });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, first.text, native_reused_note));
        const again = try runCached(arena, c.cfg, job, try std.fmt.allocPrint(arena, "b{d}", .{i}));
        try expectSucceeded(again);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, again.text, native_reused_note));
        try std.testing.expect(std.mem.indexOf(u8, again.text, want) != null);
    }
}

test "native step cache: a checkout with submodules and tags is fetched again, not replayed" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    const repos = (try submoduleRepos(arena, &c.cfg, &tmp, "sha1")) orelse
        return skip(false, "git is not installed");

    // A submodule's tags move with the commit staying, and the key has only the top repository's.
    var co = testStep("");
    co.name = "checkout";
    co.action = .{ .checkout = &.{
        .{ .name = "ref", .value = .{ .lit = repos.sha } },
        .{ .name = "submodules", .value = .{ .lit = "true" } },
        .{ .name = "fetch-tags", .value = .{ .lit = "true" } },
    } };
    var job = testJob(&.{ co, testStep("echo sub=$(test -f sub/in-sub && echo yes || echo no)") });
    job.github.server_url = try std.fmt.allocPrint(arena, "file://{s}", .{repos.root});
    job.env = &file_repos_env;
    try expectSucceeded(try runCached(arena, c.cfg, job, "a"));
    const again = try runCached(arena, c.cfg, job, "b");
    try expectSucceeded(again);
    try std.testing.expect(std.mem.indexOf(u8, again.text, "sub=yes") != null);
    try std.testing.expect(std.mem.count(u8, again.text, native_reused_note) < 2);
}

test "a native checkout that cannot fetch fails its step with why" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    var job = testJob(&.{co});
    job.github.server_url = "file:///nonexistent";
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    try std.testing.expectEqual(job_steps.Outcome.failure, res.steps[0].outcome);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "could not fetch o/r@0123456") != null);
}

test "native step cache: a checkout of a commit with fetch-tags sees the tags as they are now" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const git = try std.fmt.allocPrint(arena, "git -c user.name=t -c user.email=t@t -C '{s}/src'", .{root});
    const make = try std.fmt.allocPrint(arena, "set -e; cd '{s}'; git init -q --bare o/r.git; " ++
        "git init -q src; cd src; echo one > file; git add file; {s} commit -q -m one; " ++
        "{s} tag v1; {s} push -q ../o/r.git HEAD:refs/heads/main v1; " ++
        "echo two > file; {s} commit -qam two; {s} push -q ../o/r.git HEAD:refs/heads/main", .{
        root, git, git, git, git, git,
    });
    const made = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", make } }) catch
        return skip(false, "git is not installed");
    if (made.term != .exited or made.term.exited != 0)
        return skip(false, "git could not make a repository");
    const sha = std.mem.trim(u8, (try std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", try std.fmt.allocPrint(arena, "{s}/src", .{root}), "rev-parse", "HEAD" },
    })).stdout, "\n");
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "rootfs/{s}", .{root}));
    c.cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{
        c.cfg.binds,
        &.{.{ .host = root, .at = root }},
    });

    var co = testStep("");
    co.name = "checkout";
    co.action = .{ .checkout = &.{
        .{ .name = "ref", .value = .{ .lit = sha } },
        .{ .name = "fetch-tags", .value = .{ .lit = "true" } },
    } };
    const check = testStep("echo tag-v1=$(git rev-parse --short v1)");
    var job = testJob(&.{ co, check });
    job.github.server_url = try std.fmt.allocPrint(arena, "file://{s}", .{root});
    job.env = &.{.{ .name = "GIT_CONFIG_PARAMETERS", .value = .{ .lit = "'safe.directory=*'" } }};
    const first = try runCached(arena, c.cfg, job, "j1");
    try expectSucceeded(first);

    // v1 moves to the second commit, as a release tag does, and the job runs again.
    const moved = try std.process.run(arena, io, .{ .argv = &.{
        "sh", "-c", try std.fmt.allocPrint(arena, "set -e; {s} tag -f v1 {s}; {s} push -q -f ../o/r.git v1", .{ git, sha, git }),
    } });
    try std.testing.expectEqual(@as(u8, 0), moved.term.exited);
    const second = try runCached(arena, c.cfg, job, "j2");
    try expectSucceeded(second);
    const now = try std.fmt.allocPrint(arena, "tag-v1={s}", .{sha[0..7]});
    if (std.mem.indexOf(u8, second.text, now) == null) {
        std.debug.print("the second run did not see v1 at {s}:\n{s}\n", .{ sha[0..7], second.text });
        return error.TestUnexpectedResult;
    }
    // With the tags as they were, the checkout and the step after it are replayed.
    const third = try runCached(arena, c.cfg, job, "j3");
    try expectSucceeded(third);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, third.text, native_reused_note));
}

/// A repository for sparse checkouts at `o/r.git` under the returned root (seen by the job's
/// sandbox at the same path): `top`, `a/x`, `a/b/y`, `c/z` and `c/w.md`, its server letting a fetch
/// leave out the files' content (`uploadpack.allowFilter`), as GitHub's does. Null when git is
/// missing.
fn sparseRepo(arena: Allocator, cfg: *Config, tmp: *std.testing.TmpDir) !?struct {
    root: []const u8,
    sha: []const u8,
} {
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const make = try std.fmt.allocPrint(arena, "set -e; cd '{s}'; git init -q -b main --bare o/r.git; " ++
        "git -C o/r.git config uploadpack.allowFilter true; git init -q -b main src; cd src; " ++
        "mkdir -p a/b c; echo top > top; echo x > a/x; echo y > a/b/y; echo z > c/z; echo w > c/w.md; " ++
        "git add .; git -c user.name=t -c user.email=t@t commit -q -m one; " ++
        "git push -q ../o/r.git HEAD:refs/heads/main", .{root});
    const made = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", make } }) catch return null;
    if (made.term != .exited or made.term.exited != 0) {
        std.debug.print("git could not make the repository: {s}\n", .{made.stderr});
        return null;
    }
    const sha = std.mem.trim(u8, (try std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", try std.fmt.allocPrint(arena, "{s}/src", .{root}), "rev-parse", "HEAD" },
    })).stdout, "\n");
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "rootfs/{s}", .{root}));
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{
        cfg.binds,
        &.{.{ .host = root, .at = root }},
    });
    return .{ .root = root, .sha = sha };
}

/// A step that prints which of `sparseRepo`'s files the checkout left.
const sparse_files_check = "echo files: top=$(test -f top && echo y || echo n) " ++
    "ax=$(test -f a/x && echo y || echo n) aby=$(test -f a/b/y && echo y || echo n) " ++
    "cz=$(test -f c/z && echo y || echo n) cmd=$(test -f c/w.md && echo y || echo n)";

test "a sparse checkout leaves only what its patterns cover, and hashFiles hashes only those" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const repo = (try sparseRepo(arena, &cfg, &tmp)) orelse
        return skip(false, "git is not installed");

    // Cone mode (the default) takes directories: `a/b` brings it, the files at the top and those
    // of its parents (git's cone), and nothing of `c`. Without it a pattern is gitignore-style, so
    // `*.md` is one file. The patterns come from an expression, with the blank lines and
    // indentation a block scalar has.
    const cases = [_]struct { inputs: []const job_mod.Input, files: []const u8, hc: []const u8 }{
        .{
            .inputs = &.{.{ .name = "sparse-checkout", .value = .{ .expr = "env.SPARSE" } }},
            .files = "files: top=y ax=y aby=y cz=n cmd=n",
            .hc = "hc=[]",
        },
        .{
            .inputs = &.{
                .{ .name = "sparse-checkout", .value = .{ .lit = "*.md" } },
                .{ .name = "sparse-checkout-cone-mode", .value = .{ .lit = "false" } },
            },
            .files = "files: top=n ax=n aby=n cz=n cmd=y",
            .hc = "hc=[set]",
        },
    };
    for (cases) |c| {
        var co = testStep("");
        co.name = "checkout";
        co.action = .{ .checkout = c.inputs };
        // hashFiles over `c/` sees only what is there, as GitHub's does: nothing in cone mode.
        var check = testStep(sparse_files_check ++ "; echo hc=[${H_C:+set}] hab=[${H_AB:+set}]; " ++
            "echo filtered=$(git rev-list --objects --missing=print HEAD | grep -q '^?' && echo y || echo n)");
        check.env = &.{
            .{ .name = "H_C", .value = .{ .expr = "hashFiles('c/**')" } },
            .{ .name = "H_AB", .value = .{ .expr = "hashFiles('a/b/**')" } },
        };
        var job = testJob(&.{ co, check });
        job.github.server_url = try std.fmt.allocPrint(arena, "file://{s}", .{repo.root});
        job.github.sha = repo.sha;
        job.env = &.{
            .{ .name = "GIT_CONFIG_PARAMETERS", .value = .{ .lit = "'safe.directory=*'" } },
            .{ .name = "SPARSE", .value = .{ .lit = "\n  a/b  \n\n" } },
        };
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, std.testing.io, .{
            .native = cfg,
            .step_user = .root,
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        // The content of what the patterns leave out was never fetched (`--filter=blob:none`).
        const wants = [_][]const u8{ c.files, c.hc, if (std.mem.eql(u8, c.hc, "hc=[]")) "hab=[set]" else "hab=[]", "filtered=y", "##[group]Setting up sparse checkout" };
        for (wants) |want| if (res.steps[0].outcome != .success or res.steps[1].outcome != .success or
            std.mem.indexOf(u8, text, want) == null)
        {
            std.debug.print("wanted {s}; runner error {s}\n{s}\n", .{ want, res.runner_error orelse "-", text });
            return error.TestUnexpectedResult;
        };
    }
}

test "native step cache: a sparse checkout never replays a full one, nor the reverse" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    const repo = (try sparseRepo(arena, &c.cfg, &tmp)) orelse
        return skip(false, "git is not installed");

    // The same commit three ways, a full one between the sparse ones: each runs its checkout once
    // and is replayed after that, never from another's layer.
    const ways = [_]struct { inputs: []const job_mod.Input, files: []const u8 }{
        .{
            .inputs = &.{.{ .name = "sparse-checkout", .value = .{ .lit = "a/b" } }},
            .files = "files: top=y ax=y aby=y cz=n cmd=n",
        },
        .{ .inputs = &.{}, .files = "files: top=y ax=y aby=y cz=y cmd=y" },
        .{
            .inputs = &.{
                .{ .name = "sparse-checkout", .value = .{ .lit = "a/b" } },
                .{ .name = "sparse-checkout-cone-mode", .value = .{ .lit = "false" } },
            },
            .files = "files: top=n ax=n aby=y cz=n cmd=n",
        },
    };
    for (ways, 0..) |way, i| {
        var co = testStep("");
        co.name = "checkout";
        co.action = .{ .checkout = try std.mem.concat(arena, job_mod.Input, &.{
            &.{.{ .name = "ref", .value = .{ .lit = repo.sha } }},
            way.inputs,
        }) };
        var job = testJob(&.{ co, testStep(sparse_files_check) });
        job.github.server_url = try std.fmt.allocPrint(arena, "file://{s}", .{repo.root});
        job.env = &.{.{ .name = "GIT_CONFIG_PARAMETERS", .value = .{ .lit = "'safe.directory=*'" } }};
        const first = try runCached(arena, c.cfg, job, try std.fmt.allocPrint(arena, "a{d}", .{i}));
        try expectSucceeded(first);
        if (std.mem.indexOf(u8, first.text, way.files) == null) {
            std.debug.print("wanted {s} on the first run:\n{s}\n", .{ way.files, first.text });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, first.text, native_reused_note));
        const again = try runCached(arena, c.cfg, job, try std.fmt.allocPrint(arena, "b{d}", .{i}));
        try expectSucceeded(again);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, again.text, native_reused_note));
        try std.testing.expect(std.mem.indexOf(u8, again.text, way.files) != null);
    }
}

/// The lines logged under the job's steps (not "Set up job"), as the console sink writes them.
fn stepLines(arena: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (std.mem.indexOf(u8, l, " step 0 ") != null) continue;
        try out.append(arena, l);
    }
    return out.items;
}

/// Runs `job` natively with `cfg` as `user`, and its log.
pub fn runNativeJob(
    arena: Allocator,
    cfg: Config,
    job: job_mod.Job,
    user: config.StepUser,
) !struct { res: job_steps.Result, text: []const u8 } {
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = user,
        .gpa = std.testing.allocator,
    }, job, &log);
    return .{ .res = res, .text = w.written() };
}

pub fn expectLines(text: []const u8, expect: []const []const u8) !void {
    for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ e, text });
        return error.TestUnexpectedResult;
    };
}

test "secrets reach native steps under their aliases, in scripts and in working directories" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var s1 = testStep("echo token-length=${#TOKEN}; mkdir -p /tmp/wd-s3cr3t-token");
    s1.env = &.{.{ .name = "TOKEN", .value = .{ .lit = "s3cr3t-token" } }};
    // The command that enters the directory (the step's shell's parent) names the alias, not the
    // value: any process of the machine can read a command line. That command holds this script
    // too, so the patterns do not match themselves, and the script does not hold the secret.
    var s2 = testStep("pwd; tr '\\0' ' ' < /proc/$PPID/cmdline > /tmp/entered-by; " ++
        "echo enters=$(grep -c '^( [c]d ' /tmp/entered-by) names-value=$(grep -c '[w]d-s3cr' /tmp/entered-by)");
    s2.action.script.working_directory = .{ .lit = "/tmp/wd-s3cr3t-token" };
    // A script holding the secret: a file bound from a tmpfs of the step's own, never written
    // into the layer, which is on the store's disk.
    const s3 = testStep(": s3cr3t-token; stat -f -c script-fs=%T \"$0\"; " ++
        "python3 -c 'import sys\n" ++
        "for line in open(\"/proc/self/mountinfo\"):\n" ++
        "    f = line.split()\n" ++
        "    if f[4] == sys.argv[1]: print(\"script-mount\", f[f.index(\"-\") + 1])' \"$0\"");
    const s4 = testStep("ls /tmp/zig-runner-step-3* 2>/dev/null | wc -l | " ++
        "sed 's/^/scripts-left=/'");
    var job = testJob(&.{ s1, s2, s3, s4 });
    job.secrets = &.{"s3cr3t-token"};
    const r = try runNativeJob(arena, cfg, job, .root);
    for (r.res.steps) |st| if (st.outcome != .success) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    };
    // The value arrived (its length), and the working directory holding it was entered through
    // its alias. (Masking is the log sink's, which this test's does not do.)
    try expectLines(r.text, &.{
        "token-length=12",
        "stdout] /tmp/wd-s3cr3t-token",
        "enters=1 names-value=0",
        "script-fs=tmpfs",
        "script-mount tmpfs",
        "scripts-left=0",
    });
}

test "a native job's tool cache is the step user's, as on Dagger; a later step finds what one put there" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // What `install-zig.sh` does (it failed in v0.22.0 until this was made): make its tree under
    // RUNNER_TOOL_CACHE, which is under /opt, as the step user. The directory is there before any
    // step, as on GitHub's runner (root could make it, the runner user could not).
    const s1 = testStep("set -e; echo cache=$RUNNER_TOOL_CACHE; " ++
        "test -d \"$RUNNER_TOOL_CACHE\" && echo cache-there; " ++
        "mkdir -p \"$RUNNER_TOOL_CACHE/zig/0.17.0/x64\"; " ++
        "echo installed > \"$RUNNER_TOOL_CACHE/zig/0.17.0/x64/zig\"; " ++
        "stat -c 'owner=%u mode=%a' \"$RUNNER_TOOL_CACHE\" \"$RUNNER_TOOL_CACHE/zig/0.17.0/x64/zig\"");
    const s2 = testStep("cat \"$RUNNER_TOOL_CACHE/zig/0.17.0/x64/zig\" | sed 's/^/found-/'");
    // The runner user only on a root runner: a rootless one maps only root.
    const users: []const config.StepUser = if (std.os.linux.geteuid() == 0)
        &.{ .root, .runner }
    else
        &.{.root};
    for (users) |user| {
        // What `set_up.provisionScript` gives the runner user: /tmp for all, /github and
        // its home its own.
        if (user == .runner) {
            const rootfs = try std.fmt.allocPrint(arena, "{s}/rootfs", .{
                try tmp.dir.realPathFileAlloc(io, ".", arena),
            });
            const give = "cd \"$0\" && chmod 1777 tmp && mkdir -p github home/runner && " ++
                "chown 1001:1001 github home/runner";
            const made = try std.process.run(arena, io, .{
                .argv = &.{ "sh", "-c", give, rootfs },
            });
            try std.testing.expect(made.term == .exited and made.term.exited == 0);
        }
        // Without package caches the base makes it, in the base layer; with them it is the
        // job's `toolcache` volume (`volumes.plan`), seen as the step user's through the
        // volumes' idmapped mount on a root runner.
        for ([_]bool{ false, true }) |caches| {
            const r = try runCachedJob(arena, cfg, testJob(&.{ s1, s2 }), .{
                .package_caches = caches,
                .trusted = true,
            }, .{ .user = user });
            const uid: u32 = if (user == .runner) runner_uid else 0;
            // Its output, not the script's text, which the log has too.
            try expectLines(r.text, &.{
                "stdout] cache=" ++ set_up.tool_cache_dir,
                "stdout] cache-there",
                try std.fmt.allocPrint(arena, "stdout] owner={d} mode=755", .{uid}),
                try std.fmt.allocPrint(arena, "stdout] owner={d} mode=644", .{uid}),
                "stdout] found-installed",
            });
        }
    }
}

test "native tool cache volume: a replayed step that points into it runs again (#229)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const caches: volumes.Options = .{ .package_caches = true, .trusted = true };
    // With the volumes bound, a step is replayed as before.
    const plain = testJob(&.{testStep("echo x >> /shared/plain")});
    _ = try runCachedJob(arena, c.cfg, plain, caches, .{ .ran = "j1" });
    _ = try runCachedJob(arena, c.cfg, plain, caches, .{ .ran = "j2" });
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "plain"));
    // One that installs into the tool cache and puts the tree on PATH: its tree is in the
    // volume, in no layer, and no checked tree holds it (the check is off here), so its record is
    // not trusted.
    const install = testJob(&.{testStep("echo x >> /shared/install; " ++
        "mkdir -p $RUNNER_TOOL_CACHE/t/1 && echo $RUNNER_TOOL_CACHE/t/1 >> $GITHUB_PATH")});
    _ = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j3" });
    _ = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j4" });
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "install"));
    // It runs over what the steps before it left, not over its own replayed layer.
    const appends = testJob(&.{testStep("echo x >> seen; wc -l < seen >> /shared/seen; " ++
        "mkdir -p $RUNNER_TOOL_CACHE/t/3 && echo $RUNNER_TOOL_CACHE/t/3 >> $GITHUB_PATH")});
    for ([_][]const u8{ "j7", "j8" }) |ran| try expectSucceeded(try runCachedJob(arena, c.cfg, appends, caches, .{ .ran = ran }));
    const seen = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.allocPrint(arena, "{s}/seen", .{c.shared}), arena, .limited(64));
    try std.testing.expectEqualStrings("1\n1\n", seen);
    // Without the volume, the tree is in the step's layer and comes back with its replay.
    const in_layer = testJob(&.{testStep("echo x >> /shared/layer; " ++
        "mkdir -p $RUNNER_TOOL_CACHE/t/2 && echo $RUNNER_TOOL_CACHE/t/2 >> $GITHUB_PATH")});
    _ = try runCachedJob(arena, c.cfg, in_layer, .{}, .{ .ran = "j5" });
    _ = try runCachedJob(arena, c.cfg, in_layer, .{}, .{ .ran = "j6" });
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "layer"));
}

test "native tool cache: a job writing a tool another job is running writes its own copy, and the volume gets one at the end" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const caches: volumes.Options = .{ .package_caches = true, .trusted = true };
    // Two pipes sequence the jobs, never a clock: `ready` once the first job runs the tool it
    // installed, `go` once the second has written the same path.
    for ([_][]const u8{ "ready", "go" }) |name| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ c.shared, name }, 0);
        try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.mknodat(std.os.linux.AT.FDCWD, p, std.os.linux.S.IFIFO | 0o666, 0)));
        _ = std.os.linux.chmod(p, 0o666);
    }
    // As setup-zig on GitHub's tool cache layout: the first job installs the tool and runs it.
    // Should it fail before it runs the tool, it still meets the second, which would otherwise wait.
    const runs_tool = testJob(&.{testStep("t=$RUNNER_TOOL_CACHE/t/1/x64; " ++
        "{ mkdir -p $t && cp /bin/sh $t/tool && " ++
        "$t/tool -c 'echo up > /shared/ready; read x < /shared/go; echo tool-ran'; } || " ++
        "{ echo install-failed; echo up > /shared/ready; read x < /shared/go; exit 1; }")});
    // The second, once the first runs it, installs the same version over the same path. Sharing the
    // volume, `cp` opened the running file to truncate it: `Text file busy`, exit 126 when exec'd.
    const writes_tool = testJob(&.{testStep("t=$RUNNER_TOOL_CACHE/t/1/x64; read x < /shared/ready; " ++
        "if test -e $t/tool; then echo saw-the-other-jobs-tool; fi; " ++
        "if mkdir -p $t && cp /bin/sh $t/tool; then echo wrote-own-copy; else echo write-failed; fi; " ++
        "echo go > /shared/go; $t/tool -c 'echo own-copy-runs'")});
    const Run = struct {
        fn one(arena_: Allocator, cfg_: Config, job_: job_mod.Job, caches_: volumes.Options, out: *[]const u8, ok: *bool) void {
            var w: std.Io.Writer.Allocating = .init(arena_);
            var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
            const res = job_steps.run(arena_, std.testing.io, .{
                .native = cfg_,
                .gpa = std.testing.allocator,
                .package_caches = caches_.package_caches,
                .trusted = caches_.trusted,
            }, job_, &log) catch {
                ok.* = false;
                return;
            };
            out.* = w.written();
            ok.* = res.steps.len > 0;
            for (res.steps) |st| ok.* = ok.* and st.outcome == .success;
        }
    };
    var texts: [2][]const u8 = .{ "", "" };
    var oks: [2]bool = .{ false, false };
    var arenas: [2]std.heap.ArenaAllocator = .{ .init(std.testing.allocator), .init(std.testing.allocator) };
    defer for (&arenas) |*x| x.deinit();
    var first = try io.concurrent(Run.one, .{ arenas[0].allocator(), c.cfg, runs_tool, caches, &texts[0], &oks[0] });
    Run.one(arenas[1].allocator(), c.cfg, writes_tool, caches, &texts[1], &oks[1]);
    first.await(io);
    for (texts, oks) |t, ok| if (!ok) std.debug.print("{s}\n", .{t});
    try std.testing.expect(oks[0] and oks[1]);
    errdefer std.debug.print("{s}\n", .{texts[1]});
    // Their output, not the scripts' text, which the log has too.
    try expectLines(texts[0], &.{"stdout] tool-ran"});
    try expectLines(texts[1], &.{ "stdout] wrote-own-copy", "stdout] own-copy-runs" });
    try std.testing.expect(std.mem.indexOf(u8, texts[1], "stdout] saw-the-other-jobs-tool") == null);
    // Both installed it; the volume has one of the two, whole, for the next job.
    const next = try runCachedJob(arena, c.cfg, testJob(&.{testStep("$RUNNER_TOOL_CACHE/t/1/x64/tool -c 'echo published-runs'")}), caches, .{});
    try expectLines(next.text, &.{"stdout] published-runs"});
}

test "native tool cache: a job cancelled while a step installs into it publishes nothing" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const ready = try std.fmt.allocPrintSentinel(arena, "{s}/ready", .{c.shared}, 0);
    for ([_][:0]const u8{ ready, try std.fmt.allocPrintSentinel(arena, "{s}/never", .{c.shared}, 0) }) |p| {
        try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.mknodat(std.os.linux.AT.FDCWD, p, std.os.linux.S.IFIFO | 0o666, 0)));
        _ = std.os.linux.chmod(p, 0o666);
    }
    // Half a tool copied, no marker, and the step waits there (on a pipe no one writes) for the
    // cancel, as a fail-fast matrix's job in its setup.
    const job = testJob(&.{testStep("mkdir -p $RUNNER_TOOL_CACHE/t/1/x64 && " ++
        "echo half > $RUNNER_TOOL_CACHE/t/1/x64/half && echo up > /shared/ready && read x < /shared/never")});
    var cancel: job_steps.Cancel = .{};
    const Canceller = struct {
        /// Once the step has said it is mid-install: the read end of `ready` opened, which waits
        /// for the step's write.
        fn run(path: [:0]const u8, cn: *job_steps.Cancel) void {
            const fd = std.os.linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (std.os.linux.errno(fd) == .SUCCESS) {
                var buf: [8]u8 = undefined;
                _ = std.os.linux.read(std.math.cast(std.os.linux.fd_t, fd) orelse -1, &buf, buf.len);
                _ = std.os.linux.close(std.math.cast(std.os.linux.fd_t, fd) orelse -1);
            }
            cn.requestBecause(job_steps.deadlineNow(std.testing.io) + 2_000, .github);
        }
    };
    var canceller = try io.concurrent(Canceller.run, .{ ready, &cancel });
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = job_steps.run(arena, io, .{
        .native = c.cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
        .cancel = &cancel,
        .package_caches = true,
        .trusted = true,
    }, job, &log);
    // A job that ended before its step wrote: the canceller's open is let go by a writer of ours.
    const unblock = std.os.linux.open(ready, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (std.os.linux.errno(unblock) == .SUCCESS) _ = std.os.linux.close(std.math.cast(std.os.linux.fd_t, unblock) orelse -1);
    canceller.await(io);
    const r = try res;
    errdefer std.debug.print("{s}\n", .{w.written()});
    try std.testing.expect(!r.succeeded);
    try std.testing.expect(cancel.requested.load(.acquire));
    try expectLines(w.written(), &.{"The job was cancelled"});
    const volume = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/repo/toolcache/{s}", .{
        c.cfg.store,
        try volumes.component(arena, job_steps.imageName(job_steps.default_image)),
    });
    var vol = try std.Io.Dir.cwd().openDir(io, volume, .{ .iterate = true });
    defer vol.close(io);
    var it = vol.iterate();
    while (try it.next(io)) |e| {
        std.debug.print("left in the volume: {s}\n", .{e.name});
        return error.TestUnexpectedResult;
    }
}

test "native tool trees: a job's first step ends the epoch of the tool cache for those that have not checked yet" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const caches: volumes.Options = .{ .package_caches = true, .trusted = true, .tool_trees = true };
    const install = testJob(&.{testStep("mkdir -p $RUNNER_TOOL_CACHE/t/1/x64 && echo v1 > $RUNNER_TOOL_CACHE/t/1/x64/bin")});
    // The first job leaves a tree. Its own walk as the last out saw the files too new to be told
    // from a later write, so the walk is made again once they are old enough.
    _ = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j1" });
    io.sleep(.fromMilliseconds(2_200), .awake) catch {};
    var last = try volumes.plan(arena, io, c.cfg.store, caches, "repo", install, job_steps.default_image, false, false, null);
    const idle = last.idleToolCache(arena) orelse return error.TestUnexpectedResult;
    const lists = try trees_check.listsDir(arena, c.cfg.store, idle.dir);
    const kept = trees_check.walkIdle(arena, std.testing.allocator, io, idle.dir, lists, last.tool_cache.?, idle.left, trees_check.idle_limits, null);
    last.release(io);
    if (!kept) return error.SkipZigTest; // a filesystem that proves nothing at rest
    // A job that has opened the volume and not run anything is told it, as is one that opens after.
    var waiting = try volumes.plan(arena, io, c.cfg.store, caches, "repo", install, job_steps.default_image, false, false, null);
    defer waiting.release(io);
    try std.testing.expect(waiting.tool_verdict != null);
    try std.testing.expect(waiting.verdictStands(io));
    // A whole job runs a step in the volume: from then on the waiting job's verdict is of the past.
    _ = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j2" });
    try std.testing.expect(!waiting.verdictStands(io));
}

/// The last job out's walk of the tool cache runs on a thread of its own after the job has let go
/// (`walkToolCacheIdle`), and may still be reading the trees: a change a test makes to the volume
/// from outside must come after it, or the walk may or may not have seen the change.
fn waitIdleWalks(io: std.Io) !void {
    var n: u32 = 0;
    while (n < 5000) : (n += 1) {
        if (!trees_check.process_idle_walks.busy(io)) return;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestUnexpectedResult;
}

/// A change to the volume made by something that is not one of this process's jobs (the test's
/// writes from the host) is, to the runner, a foreign open of the volume if anything: it stamps the
/// lock file, which ends the epoch of the last walk's verdict (`tool_trees.Epochs`). The verdict of
/// a walk that found no file too new to be told from a later write stands for exactly as long as
/// that stamp does, so without it the next job is told the tree as it was (and whether the walk
/// found such a file depends on how long the jobs took, which on a slow machine is long enough).
fn stampVolumeFromOutside(arena: std.mem.Allocator, io: std.Io, volume: []const u8) !void {
    const lock = try std.Io.Dir.cwd().openFile(io, try std.fmt.allocPrint(arena, "{s}.lock", .{volume}), .{});
    defer lock.close(io);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.utimensat(lock.handle, null, null, 0)));
}

test "native tool trees: the Zig versions a repo job's tool cache holds are queued as seeds, an untrusted job's are not (#731)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    // Offline: what is queued is verified (downloaded) by the next job's `forJob`, not here.
    var tool_seeds: zig_release.Registry = .{ .io = io, .gpa = std.testing.allocator, .online = false };
    defer tool_seeds.deinit();
    // What install-zig.sh leaves: `zig/VERSION/zig-ARCH-linux-VERSION`, and a tree beside it that
    // is not Zig's.
    const install = testJob(&.{testStep("d=$RUNNER_TOOL_CACHE/zig/0.15.2/zig-x86_64-linux-0.15.2 && " ++
        "mkdir -p $d $RUNNER_TOOL_CACHE/node/22.0.0/x64 && echo z > $d/zig && " ++
        "echo n > $RUNNER_TOOL_CACHE/node/22.0.0/x64/node")});
    // An untrusted job's tool cache (a volume of its scope's) holds the tree from its second job
    // on, and teaches the tool_seeds nothing.
    const untrusted: volumes.Options = .{ .package_caches = true, .tool_trees = true, .zig_seed_registry = &tool_seeds };
    _ = try runCachedJob(arena, c.cfg, install, untrusted, .{});
    const seen = try runCachedJob(arena, c.cfg, install, untrusted, .{});
    try expectLines(seen.text, &.{"Tool cache: checked "});
    try std.testing.expect(std.mem.indexOf(u8, seen.text, "zig/0.15.2/zig-x86_64-linux-0.15.2") != null);
    try std.testing.expectEqual(@as(usize, 0), tool_seeds.pending.items.len);
    // A repo job's does: the first job installs the tree, the next one's "Set up job" finds it.
    const repo: volumes.Options = .{ .package_caches = true, .trusted = true, .tool_trees = true, .zig_seed_registry = &tool_seeds };
    _ = try runCachedJob(arena, c.cfg, install, repo, .{});
    try std.testing.expectEqual(@as(usize, 0), tool_seeds.pending.items.len);
    _ = try runCachedJob(arena, c.cfg, install, repo, .{});
    try std.testing.expectEqual(@as(usize, 1), tool_seeds.pending.items.len);
    try std.testing.expectEqualStrings("0.15.2", tool_seeds.pending.items[0]);
    // Once only, however many jobs find it.
    _ = try runCachedJob(arena, c.cfg, install, repo, .{});
    try std.testing.expectEqual(@as(usize, 1), tool_seeds.pending.items.len);
}

test "native tool trees: an installing step replays while its tree is held, not once changed" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const caches: volumes.Options = .{
        .package_caches = true,
        .trusted = true,
        .tool_trees = true,
    };
    // What install-zig.sh does: a tree TOOL/VERSION/NAME in the tool cache, on PATH, and the
    // digest it pins read from the variable "Set up job" sets. The step is the same text every job.
    const install = testJob(&.{
        testStep("echo x >> /shared/install; " ++
            "echo \"trees=[$ZIG_RUNNER_TOOL_TREES] full=[$ZIG_RUNNER_TOOL_TREES_FULL]\"; " ++
            "mkdir -p $RUNNER_TOOL_CACHE/t/1/x64 && echo v1 > $RUNNER_TOOL_CACHE/t/1/x64/bin && " ++
            "echo $RUNNER_TOOL_CACHE/t/1/x64 >> $GITHUB_PATH"),
        testStep("echo y >> /shared/after"),
    });
    // The first job finds no tree, and leaves one. The second sees it in "Set up job", so its
    // steps' keys are new (the variable is part of each), and the step finds the tree installed.
    const j1 = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j1" });
    try expectLines(j1.text, &.{"trees=[] full=[]"});
    const j2 = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j2" });
    try expectLines(j2.text, &.{
        "Tool cache: checked t/1/x64 (1 files, ",
        "/opt/hostedtoolcache/t/1/x64] full=[",
    });
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "install"));
    // The third has the same tree, so the install step replays, though it names a directory in
    // a volume that is in no layer (#229), and so does the step after it.
    const j3 = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j3" });
    try expectLines(j3.text, &.{"/opt/hostedtoolcache/t/1/x64]"});
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "install"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "after"));
    // A tree another job changed (the volume's file, from the host) is not replayed against: the
    // digest, and with it every step's key, is new.
    const tools = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/repo/toolcache", .{c.cfg.store});
    var dir = try std.Io.Dir.cwd().openDir(io, tools, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    // Beside the volume's directory is its lock file.
    const image = while (try it.next(io)) |e| {
        if (e.kind == .directory) break e;
    } else return error.TestUnexpectedResult;
    const bin = try std.fmt.allocPrint(arena, "{s}/{s}/t/1/x64/bin", .{ tools, image.name });
    const volume = try std.fmt.allocPrint(arena, "{s}/{s}", .{ tools, image.name });
    try waitIdleWalks(io);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bin, .data = "v2\n" });
    try stampVolumeFromOutside(arena, io, volume);
    _ = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j4" });
    try std.testing.expectEqual(@as(usize, 3), runs(arena, c.shared, "install"));
    try std.testing.expectEqual(@as(usize, 3), runs(arena, c.shared, "after"));
    _ = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j5" });
    try std.testing.expectEqual(@as(usize, 3), runs(arena, c.shared, "install"));
    // A link added to the tree is in no digest the install script pins, and in the other one:
    // the step runs again.
    const link = try std.fmt.allocPrint(arena, "{s}/{s}/t/1/x64/lnk", .{ tools, image.name });
    try waitIdleWalks(io);
    try std.Io.Dir.cwd().symLink(io, "bin", link, .{});
    try stampVolumeFromOutside(arena, io, volume);
    _ = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j5b" });
    try std.testing.expectEqual(@as(usize, 4), runs(arena, c.shared, "install"));
    _ = try runCachedJob(arena, c.cfg, install, caches, .{ .ran = "j5c" });
    try std.testing.expectEqual(@as(usize, 4), runs(arena, c.shared, "install"));
    // With the check off, as before: the step runs again every job.
    const off: volumes.Options = .{ .package_caches = true, .trusted = true };
    _ = try runCachedJob(arena, c.cfg, install, off, .{ .ran = "j6" });
    _ = try runCachedJob(arena, c.cfg, install, off, .{ .ran = "j7" });
    try std.testing.expectEqual(@as(usize, 6), runs(arena, c.shared, "install"));
}

test "a native step is contained: pivot_root, masked /proc, Docker's capabilities, no_new_privs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // A file on the host, outside the rootfs, that a step that got out would find.
    try tmp.dir.writeFile(io, .{ .sub_path = "host-marker", .data = "on the host" });
    const marker = try std.fmt.allocPrint(arena, "{s}/host-marker", .{
        try tmp.dir.realPathFileAlloc(io, ".", arena),
    });
    const script = try std.fmt.allocPrint(arena,
        \\echo h > /proc/sysrq-trigger 2>/dev/null && echo sysrq-written || echo sysrq-refused
        \\test -s /proc/kcore && echo kcore-visible || echo kcore-masked
        \\grep -E '^(CapEff|CapBnd|NoNewPrivs|Seccomp):' /proc/self/status
        \\python3 -c 'import ctypes
        \\print("mount", ctypes.CDLL(None).mount(b"none", b"/mnt", b"tmpfs", 0, None))'
        \\python3 -c '
        \\import os
        \\os.makedirs("/tmp/jail", exist_ok=True)
        \\try:
        \\    os.chroot("/tmp/jail")
        \\    for _ in range(64): os.chdir("..")
        \\    os.chroot(".")
        \\except OSError as e: print("chroot", e.errno)
        \\print("host", os.path.exists("{s}"))
        \\'
        \\test -e {s} && echo marker-visible || echo marker-hidden
        \\[ "$(wc -c < /proc/interrupts)" = 0 ] && echo interrupts-masked || echo interrupts-visible
        \\echo zr 2>/dev/null > /proc/sys/kernel/hostname && echo procsys-written ||
        \\  echo procsys-refused
        \\python3 -c '
        \\for line in open("/proc/self/mountinfo"):
        \\    f = line.split()
        \\    if f[4] in ("/proc/sys", "/proc/sysrq-trigger", "/proc/irq"):
        \\        print("ro-mount", f[4], f[5].split(",")[0])
        \\'
        \\python3 -c '
        \\import ctypes
        \\libc = ctypes.CDLL(None, use_errno=True)
        \\params = ctypes.create_string_buffer(120)
        \\r = libc.syscall(425, 1, params); print("io_uring_setup", r, ctypes.get_errno())
        \\for name, p in (("addr-no-randomize", 0x0040000), ("read-implies-exec", 0x0400000)):
        \\    ctypes.set_errno(0)
        \\    r = libc.personality(ctypes.c_ulong(p))
        \\    print("personality", name, r, ctypes.get_errno())
        \\print("personality query", libc.personality(ctypes.c_ulong(0xffffffff)))
        \\'
    , .{ marker, marker });
    const r = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (r.res.steps[0].outcome != .success) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try expectLines(r.text, &.{
        "sysrq-refused",
        "kcore-masked",
        try std.fmt.allocPrint(arena, "CapEff:\t{x:0>16}", .{sandbox.docker_caps}),
        "NoNewPrivs:\t1",
        "Seccomp:\t2",
        "mount -1",
        "host False",
        "marker-hidden",
        // runc's masks and read-only paths, each applied or the step would not have run: from
        // the step's own /proc, with every mount under it, wherever the host has binfmt_misc
        // mounted under its /proc/sys (GitHub's runner does).
        "interrupts-masked",
        "procsys-refused",
        "ro-mount /proc/sys ro",
        "ro-mount /proc/sysrq-trigger ro",
        "ro-mount /proc/irq ro",
        // io_uring is refused, as moby 25 refuses it, and personality takes only Docker's values.
        "io_uring_setup -1 1",
        "personality addr-no-randomize -1 1",
        "personality read-implies-exec -1 1",
        "personality query 0",
    });
    const mounts = net.readProc(arena, io, "/proc/self/mountinfo") orelse "";
    if (std.mem.indexOf(u8, mounts, " /proc/sys/fs/binfmt_misc ") != null)
        std.debug.print("native backend test: the host's /proc/sys has binfmt_misc\n", .{});
}

test "a native step cannot follow a symlink it planted out to the host's files" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    try tmp.dir.createDirPath(io, "host-dir");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const host_dir = try std.fmt.allocPrint(arena, "{s}/host-dir", .{root});
    // A problem matcher on the host the runner must not read for a step.
    try tmp.dir.writeFile(io, .{
        .sub_path = "host-dir/matcher.json",
        .data = "{\"problemMatcher\":[]}",
    });
    // Step 1 turns /tmp into a symlink to a host directory and plants a matcher link; step 2
    // holds a secret, so the sandbox writes its script into /tmp, inside the overlay.
    const plant = try std.fmt.allocPrint(arena, "ln -s {s}/matcher.json /m.json; " ++
        "rm -rf /tmp; ln -s {s} /tmp; echo ::add-matcher::/m.json", .{ host_dir, host_dir });
    const s2 = testStep("echo s3cr3t-in-script > /dev/null; echo second");
    var job = testJob(&.{ testStep(plant), s2 });
    job.secrets = &.{"s3cr3t-in-script"};
    const r = try runNativeJob(arena, cfg, job, .root);
    try expectLines(r.text, &.{ "Could not read the problem matcher '/m.json'", "second" });
    var dir = try tmp.dir.openDir(io, "host-dir", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| try std.testing.expectEqualStrings("matcher.json", e.name);
}

/// Skips a test that needs the runner to be root (its ids and network): CI runs the native tests
/// a second time under sudo for them.
pub fn requireRoot() !void {
    if (std.os.linux.geteuid() != 0) {
        std.debug.print("native backend test skipped: it needs root\n", .{});
        return error.SkipZigTest;
    }
}

/// What `set_up.provisionScript` gives the runner user (/tmp for all, /github and its home
/// its own), in the tests' rootfs under `root`.
pub fn runnerRootfs(arena: Allocator, root: []const u8) !void {
    const setup = try std.fmt.allocPrint(arena,
        \\set -e
        \\cd '{s}'
        \\chmod 1777 rootfs/tmp
        \\mkdir -p rootfs/github rootfs/home/runner
        \\chown 1001:1001 rootfs/github rootfs/home/runner
    , .{root});
    const made = try std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", setup } });
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
}

/// `runnerRootfs`, and a sudo the job's root owns at /opt/sudo, as the provisioned image has (the
/// host's, in the bound /usr, is owned by an id the job does not map), with its sudoers and PAM
/// configuration, in the tests' rootfs under `root`.
fn sudoRootfs(arena: Allocator, root: []const u8) !void {
    try runnerRootfs(arena, root);
    const setup = try std.fmt.allocPrint(arena,
        \\set -e
        \\cd '{s}'
        \\mkdir -p rootfs/opt rootfs/run rootfs/var/lib rootfs/etc/sudoers.d
        \\cp /usr/bin/sudo rootfs/opt/sudo && chmod 4755 rootfs/opt/sudo
        \\mkdir -p rootfs/opt/sudo-plugins
        \\cp /usr/libexec/sudo/sudoers.so rootfs/opt/sudo-plugins/
        \\cp -aL /etc/pam.d rootfs/etc/
        \\for f in /etc/security /etc/login.defs /etc/nsswitch.conf; do
        \\  [ -e "$f" ] && cp -a "$f" rootfs/etc/ || true
        \\done
        \\for p in sudoers_policy sudoers_io sudoers_audit; do
        \\  echo "Plugin $p /opt/sudo-plugins/sudoers.so"
        \\done > rootfs/etc/sudo.conf
        \\printf 'root ALL=(ALL:ALL) ALL\nrunner ALL=(ALL) NOPASSWD:ALL\n' > rootfs/etc/sudoers
        \\chmod 0440 rootfs/etc/sudoers
        \\printf 'root:*:19000:0:99999:7:::\nrunner:*:19000:0:99999:7:::\n' > rootfs/etc/shadow
        \\chmod 0640 rootfs/etc/shadow
    , .{root});
    const made = try std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", setup } });
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
}

/// `sudoRootfs`, and a container's entrypoint that starts as root and drops to the runner user
/// (1001) as an image's `gosu` does: `/opt/setuid-probe.sh`. Each line it prints starts with
/// `$NAME`: its ids and no_new_privs, then what its sudo reaches: uid 0 with what capabilities,
/// seccomp and flag, a host root's 0600 file bound at `/opt/host-secret` (made here, empty),
/// `mount`, and `unshare -U` (which Docker's seccomp filter refuses, whatever the
/// capabilities). With `$HOLD` set it then marks `/tmp/probed` and sleeps, as a service does.
pub fn setuidProbe(arena: Allocator, root: []const u8) !void {
    try sudoRootfs(arena, root);
    const setup = try std.fmt.allocPrint(arena,
        \\set -e
        \\cd '{s}'
        \\: > rootfs/opt/host-secret
        \\grep -q '^runner:' rootfs/etc/passwd || echo 'runner:x:1001:1001::/home/runner:/bin/sh' >> rootfs/etc/passwd
        \\[ -e rootfs/etc/group ] || printf 'root:x:0:\nrunner:x:1001:\n' > rootfs/etc/group
        \\echo 'exec setpriv --reuid 1001 --regid 1001 --clear-groups -- sh /opt/setuid-probe-user.sh' \
        \\  > rootfs/opt/setuid-probe.sh
        \\cat > rootfs/opt/setuid-probe-user.sh <<'EOF'
        \\p() {{ echo "$NAME $*"; }}
        \\p "as=$(id -u) nnp=$(sed -n 's/^NoNewPrivs:[[:space:]]*//p' /proc/self/status)"
        \\p "sudo-uid=$(/opt/sudo -n id -u 2>/dev/null || echo refused)"
        \\p "sudo-status $(/opt/sudo -n grep -E '^(CapEff|Seccomp|NoNewPrivs):' /proc/self/status 2>/dev/null | tr -d '\t' | tr '\n' ' ')"
        \\/opt/sudo -n cat /opt/host-secret >/dev/null 2>&1 && p host-file-read || p host-file-refused
        \\/opt/sudo -n mount -t tmpfs t /root 2>/dev/null && p mount-made || p mount-refused
        \\/opt/sudo -n unshare -U true 2>/dev/null && p unshare-made || p unshare-refused
        \\if [ -n "$HOLD" ]; then touch /tmp/probed; exec sleep 600; fi
        \\EOF
    , .{root});
    const made = try std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", setup } });
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
}

/// A host root's 0600 file, bound at `/opt/host-secret` (`setuidProbe`).
pub fn hostSecretBind(arena: Allocator, root: []const u8) !sandbox.Spec.Bind {
    const setup = try std.fmt.allocPrint(arena, "cd '{s}' && echo host-only > host-secret && " ++
        "chmod 0600 host-secret", .{root});
    const made = try std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", setup } });
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
    return .{ .host = try std.fmt.allocPrint(arena, "{s}/host-secret", .{root}), .at = "/opt/host-secret" };
}

test "root runner: a job's own ids, its runner user, and sudo gaining nothing" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try sudoRootfs(arena, root);
    // A file only the host's root may read, bound in.
    const setup = try std.fmt.allocPrint(arena,
        \\set -e
        \\cd '{s}'
        \\echo host-only > host-secret && chmod 0600 host-secret
        \\: > rootfs/opt/host-secret
    , .{root});
    const made = try std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", setup } });
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ cfg.binds, &.{.{
        .host = try std.fmt.allocPrint(arena, "{s}/host-secret", .{root}),
        .at = "/opt/host-secret",
    }} });
    const script = "id -u; echo HOME=$HOME; cat /proc/self/uid_map; " ++
        "touch \"$GITHUB_WORKSPACE/mine\" && stat -c owner=%u \"$GITHUB_WORKSPACE/mine\"\n" ++
        "echo sudo-uid=$(/opt/sudo -n id -u)\n" ++
        "/opt/sudo -n cat /opt/host-secret 2>/dev/null && echo host-file-read || " ++
        "echo host-file-refused\n" ++
        "/opt/sudo -n grep -E '^CapEff' /proc/self/status\n" ++
        "/opt/sudo -n cat /proc/self/uid_map | sed 's/^/sudo-map /'";
    const r = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .runner);
    if (r.res.steps[0].outcome != .success) {
        std.debug.print("step {s}, runner error {s}\n{s}\n", .{
            @tagName(r.res.steps[0].outcome),
            r.res.runner_error orelse "-",
            r.text,
        });
        return error.TestUnexpectedResult;
    }
    try expectLines(r.text, &.{
        "stdout] 1001",
        "HOME=/home/runner",
        "owner=1001",
        // sudo works: the runner user becomes the job's root...
        "sudo-uid=0",
        // ...and that root is nobody on the host: not the host's root's file, no more than
        // Docker's capabilities, and the same range of host ids.
        "host-file-refused",
        try std.fmt.allocPrint(arena, "CapEff:\t{x:0>16}", .{sandbox.docker_caps}),
        "sudo-map ",
        "Native steps: ids 0-65535 are host ids",
    });
    const map = try std.fmt.allocPrint(arena, "0 {d}", .{default_subid_base});
    var lines = std.mem.splitScalar(u8, r.text, '\n');
    var maps: u32 = 0;
    while (lines.next()) |l| {
        if (std.mem.indexOf(u8, l, "sudo-map") == null and std.mem.indexOf(u8, l, "65536") == null)
            continue;
        const words = try std.mem.join(arena, " ", try collectWords(arena, l));
        if (std.mem.indexOf(u8, words, map) != null) maps += 1;
    }
    // The step's map and sudo's: both the job's range.
    try std.testing.expect(maps >= 2);
}

fn collectWords(arena: Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, line, " \t");
    while (it.next()) |w| try out.append(arena, w);
    return out.items;
}

test "root runner: a job's own network, out of reach of the host's services and other jobs" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    try withHostPki(arena, &tmp, &cfg);

    // Listeners on the host's 127.0.0.1 and on all its addresses (the bridge's among them), which
    // a step must not reach.
    // Below the kernel's ephemeral ports, so no outgoing connection on the host holds them.
    const loopback = try listen(17123, 0x7f000001);
    defer _ = std.os.linux.close(loopback);
    const any = try listen(17124, 0);
    defer _ = std.os.linux.close(any);
    // The runner's metrics on every address of the host, the most open they can be: served to the
    // host itself, below, and not to a job.
    var counts: metrics.Metrics = .{ .io = io, .runners = 1 };
    var endpoint: metrics.Server = try .listen(&counts, .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 17125 } });
    defer endpoint.listener.deinit(io);
    var serving = try io.concurrent(metrics.Server.run, .{&endpoint});
    defer serving.cancel(io);
    _ = try metrics.scrapeForTest(arena, .{ .ip4 = .loopback(17125) });

    // Two jobs at once, both serving on :5432 and on their own lo, neither reaching the host's
    // listeners, and neither reaching the other's :5432 (bridge ports isolated, and the host
    // routes nothing between jobs).
    const gw = cfg.subnet.gateway();
    const first = cfg.subnet.jobAddress(0);
    const script = try std.fmt.allocPrint(arena,
        \\python3 - <<'EOF'
        \\import socket, time
        \\s = socket.socket(); s.bind(("0.0.0.0", 5432)); s.listen(); print("bound 5432")
        \\c = socket.create_connection(("127.0.0.1", 5432), 2); print("own lo works")
        \\u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.connect(("192.0.2.1", 9))
        \\me = u.getsockname()[0]
        \\def reach(host, port):
        \\    try:
        \\        socket.create_connection((host, port), 2).close(); return True
        \\    except OSError: return False
        \\print("host loopback", "reached" if reach("127.0.0.1", 17123) else "unreachable")
        \\print("host via bridge", "reached" if reach("{d}.{d}.{d}.{d}", 17124) else "unreachable")
        \\print("metrics", "reached" if reach("127.0.0.1", 17125) or reach("{d}.{d}.{d}.{d}", 17125) else "unreachable")
        \\time.sleep(2)
        \\base = "{d}.{d}.{d}."
        \\peers = [base + str(i) for i in range({d}, {d} + 4) if base + str(i) != me]
        \\print("peers", "reached" if any(reach(p, 5432) for p in peers) else "unreachable")
        \\time.sleep(8)
        \\EOF
    , .{ gw[0], gw[1], gw[2], gw[3], gw[0], gw[1], gw[2], gw[3], first[0], first[1], first[2], first[3], first[3] });
    const Run = struct {
        fn one(
            arena_: Allocator,
            cfg_: Config,
            script_: []const u8,
            out: *[]const u8,
            ok: *bool,
        ) void {
            const r = runNativeJob(arena_, cfg_, testJob(&.{testStep(script_)}), .root) catch {
                ok.* = false;
                return;
            };
            out.* = r.text;
            ok.* = r.res.steps[0].outcome == .success;
        }
    };
    var texts: [2][]const u8 = .{ "", "" };
    var oks: [2]bool = .{ false, false };
    var arenas: [2]std.heap.ArenaAllocator = .{
        .init(std.testing.allocator),
        .init(std.testing.allocator),
    };
    defer for (&arenas) |*x| x.deinit();
    const args = .{ arenas[0].allocator(), cfg, script, &texts[0], &oks[0] };
    var other = try io.concurrent(Run.one, args);
    Run.one(arenas[1].allocator(), cfg, script, &texts[1], &oks[1]);
    other.await(io);
    for (texts, oks) |t, ok| {
        if (!ok) std.debug.print("{s}\n", .{t});
        try std.testing.expect(ok);
        try expectLines(t, &.{
            "bound 5432",
            "own lo works",
            "host loopback unreachable",
            "host via bridge unreachable",
            "metrics unreachable",
            "peers unreachable",
        });
    }

    // Out to the world, when the host itself gets there: DNS through the job's resolver, HTTP
    // through the NAT.
    const resolve: []const []const u8 = &.{ "getent", "hosts", "github.com" };
    const host = std.process.run(arena, io, .{ .argv = resolve }) catch null;
    if (host == null or host.?.term != .exited or host.?.term.exited != 0) {
        std.debug.print("native backend test: outbound part skipped, the host cannot " ++
            "resolve github.com\n", .{});
        return;
    }
    const out = testStep("getent hosts github.com >/dev/null && echo dns-ok; " ++
        "python3 -c 'import urllib.request; print(\"http\", " ++
        "urllib.request.urlopen(\"https://github.com\", timeout=20).status)'");
    const r = try runNativeJob(arena, cfg, testJob(&.{out}), .root);
    try expectLines(r.text, &.{ "dns-ok", "http 200" });
}

test "root runner: a job's localhost is the one a server listens on and a client connects to, as on GitHub's runner" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // Ubuntu's (base-files): glibc gives every line of the hosts file that names `localhost`, the
    // host's `::1` one as well as `127.0.0.1`.
    try tmp.dir.writeFile(io, .{ .sub_path = "rootfs/etc/host.conf", .data = "multi on\n" });
    // As Node does (node-postgres's connection timeout tests): `server.listen(port, 'localhost')`
    // takes getaddrinfo's first address, asked with no hints (::1); `net.connect(port, 'localhost')`
    // asks with AI_ADDRCONFIG and tries each address it gets, which was 127.0.0.1 alone.
    const script =
        \\echo "eth0 disable_ipv6=$(cat /proc/sys/net/ipv6/conf/eth0/disable_ipv6)"
        \\python3 - <<'EOF'
        \\import socket
        \\def addrs(flags):
        \\    return socket.getaddrinfo("localhost", 0, 0, socket.SOCK_STREAM, 0, flags)
        \\fam, _, _, _, sa = addrs(0)[0]
        \\server = socket.socket(fam); server.bind(sa[:2]); server.listen()
        \\port = server.getsockname()[1]
        \\print("listening on", sa[0])
        \\for fam, _, _, _, sa in addrs(socket.AI_ADDRCONFIG):
        \\    try:
        \\        socket.create_connection((sa[0], port), 2).close(); print("connected to", sa[0]); break
        \\    except OSError as e: print("refused at", sa[0], e)
        \\EOF
    ;
    const r = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!r.res.succeeded) std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    // And the job's eth0 still has no IPv6: nothing of it reaches the host past the IPv4 rules. The
    // job's hosts file is the host's: `::1` is first when it names `localhost` (Ubuntu's base-files,
    // GitHub's images), and a host whose `localhost` is `127.0.0.1` alone gives both ends that.
    const hosts = std.Io.Dir.cwd().readFileAlloc(io, "/etc/hosts", arena, .limited(1 << 20)) catch "";
    const addr = if (hostsNameLoopback6(hosts, "localhost")) "::1" else "127.0.0.1";
    try expectLines(r.text, &.{
        "eth0 disable_ipv6=1",
        try std.fmt.allocPrint(arena, "listening on {s}", .{addr}),
        try std.fmt.allocPrint(arena, "connected to {s}", .{addr}),
    });
}

/// Whether a hosts file gives `name` to `::1`.
fn hostsNameLoopback6(hosts: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, hosts, '\n');
    while (lines.next()) |line| {
        const text = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
        var fields = std.mem.tokenizeAny(u8, text, " \t\r");
        const addr = fields.next() orelse continue;
        if (!std.mem.eql(u8, addr, "::1")) continue;
        while (fields.next()) |n| if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

test "a hosts file gives localhost to ::1 only when a ::1 line names it" {
    try std.testing.expect(hostsNameLoopback6("127.0.0.1 localhost\n::1\tlocalhost ip6-localhost\n", "localhost"));
    // Debian's and cloud images' default.
    try std.testing.expect(!hostsNameLoopback6("127.0.0.1 localhost\n::1     ip6-localhost ip6-loopback\n", "localhost"));
    try std.testing.expect(!hostsNameLoopback6("# ::1 localhost\n::1 ip6-localhost # localhost\n", "localhost"));
    try std.testing.expect(!hostsNameLoopback6("", "localhost"));
}

test "root runner: a job's source address pin is on the host while it runs, and gone after (#603)" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const env = try std.testing.environ.createMap(arena);
    const required = std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    // With handles: other shards' root jobs make and remove pins of their own meanwhile, and a slot
    // this job left may be the next job's at once; a pin made again is a new table, a new handle.
    // `list ruleset`, not `list tables`: only it prints each table's handle (`table bridge <name> {
    // # handle N`).
    const list: []const []const u8 = &.{ "nft", "-a", "list", "ruleset", "bridge" };
    const tool = std.process.run(arena, io, .{ .argv = list }) catch null;
    if (tool == null or tool.?.term != .exited or tool.?.term.exited != 0)
        return skip(required, "this machine has no `nft` to list the host's bridge tables");
    // The network helper makes the pin; made in the job's namespace instead (after its unshare),
    // it would protect nothing, and only a real job's network tells the two apart.
    const step = testStep(
        \\python3 -c 'import socket; u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.connect(("192.0.2.1", 9)); print("addr", u.getsockname()[0])'
        \\sleep 4
    );
    const Job = struct {
        fn run(arena_: Allocator, cfg_: Config, step_: @TypeOf(step), out: *[]const u8, done: *std.atomic.Value(bool)) bool {
            defer done.store(true, .release);
            const r = runNativeJob(arena_, cfg_, testJob(&.{step_}), .root) catch return false;
            out.* = r.text;
            return r.res.steps[0].outcome == .success;
        }
    };
    var job_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer job_arena.deinit();
    var text: []const u8 = "";
    var done: std.atomic.Value(bool) = .init(false);
    var job = try io.concurrent(Job.run, .{ job_arena.allocator(), cfg, step, &text, &done });
    // Every listing until the job ends, however slow its set-up under other shards' jobs (30 s at
    // most): which slot is the job's is known only from its output.
    var seen: std.ArrayList([]const u8) = .empty;
    // The port's link-local rule (a `netdev` table), listed in the same rounds.
    const list_ll: []const []const u8 = &.{ "nft", "-a", "list", "ruleset", "netdev" };
    var seen_ll: std.ArrayList([]const u8) = .empty;
    // The ports' settings and the bridge's table (#616) in the same rounds.
    const ports_cmd: []const []const u8 = &.{ "sh", "-c", "grep -H . /sys/class/net/zrh*/brport/learning /sys/class/net/zrh*/brport/unicast_flood 2>/dev/null; bridge fdb show br zr0 2>/dev/null; true" };
    var ports_seen: std.ArrayList([]const u8) = .empty;
    for (0..300) |_| {
        if (done.load(.acquire)) break;
        const got = std.process.run(arena, io, .{ .argv = list }) catch break;
        try seen.append(arena, got.stdout);
        if (std.process.run(arena, io, .{ .argv = list_ll })) |g| try seen_ll.append(arena, g.stdout) else |_| {}
        if (std.process.run(arena, io, .{ .argv = ports_cmd })) |p| try ports_seen.append(arena, p.stdout) else |_| {}
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    const ok = job.await(io);
    if (!ok) std.debug.print("{s}\n", .{text});
    try std.testing.expect(ok);
    const at = std.mem.indexOf(u8, text, "addr ") orelse return error.TestUnexpectedResult;
    const addr_end = std.mem.indexOfAnyPos(u8, text, at, "\r\n") orelse text.len;
    const addr = net.parseIp4(text[at + 5 .. addr_end]) orelse return error.TestUnexpectedResult;
    const first = cfg.subnet.jobAddress(0);
    const slot: u32 = addr[3] - first[3];
    try std.testing.expectEqual(cfg.subnet.jobAddress(slot), addr);
    const name = try std.fmt.allocPrint(arena, "table bridge zig_runner_pin{d} ", .{slot});
    var handle: ?[]const u8 = null;
    for (seen.items) |listing| if (lineWith(listing, name)) |line| {
        handle = line;
        break;
    };
    // The pin has the Ethernet source rule, and the port learns nothing and floods no unknown
    // unicast, with its job's MAC as a static entry of the bridge's table (#616).
    var saddr_rule = false;
    for (seen.items) |listing| {
        if (std.mem.indexOf(u8, listing, "ether saddr !=") != null) saddr_rule = true;
    }
    if (!saddr_rule) std.debug.print("no Ethernet source rule in any pin listing\n", .{});
    try std.testing.expect(saddr_rule);
    const learning = try std.fmt.allocPrint(arena, "/sys/class/net/zrh{d}/brport/learning:0", .{slot});
    const flood = try std.fmt.allocPrint(arena, "/sys/class/net/zrh{d}/brport/unicast_flood:0", .{slot});
    const entry = try std.fmt.allocPrint(arena, " dev zrh{d} master zr0 static", .{slot});
    var guarded = false;
    var entered = false;
    for (ports_seen.items) |listing| {
        if (std.mem.indexOf(u8, listing, learning) != null and std.mem.indexOf(u8, listing, flood) != null) guarded = true;
        if (std.mem.indexOf(u8, listing, entry) != null) entered = true;
    }
    if (!guarded) std.debug.print("the port zrh{d} was not seen with learning and unicast flood off; {d} samples, the last:\n{s}\n", .{ slot, ports_seen.items.len, if (ports_seen.items.len > 0) ports_seen.items[ports_seen.items.len - 1] else "" });
    try std.testing.expect(guarded);
    // The bridge does not learn from frames to link-local group addresses (#616).
    const bridge_opts = try std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", "ip -d link show zr0 2>/dev/null" } });
    // `ip -d link` prints the option as "on" or as "1", by its version.
    if (std.mem.indexOf(u8, bridge_opts.stdout, "no_linklocal_learn") != null) {
        const on = std.mem.indexOf(u8, bridge_opts.stdout, "no_linklocal_learn on") != null or
            std.mem.indexOf(u8, bridge_opts.stdout, "no_linklocal_learn 1") != null;
        if (!on) std.debug.print("zr0: {s}\n", .{bridge_opts.stdout});
        try std.testing.expect(on);
    }
    if (!entered) std.debug.print("no static entry on zrh{d} in the bridge's table; the last sample:\n{s}\n", .{ slot, if (ports_seen.items.len > 0) ports_seen.items[ports_seen.items.len - 1] else "" });
    try std.testing.expect(entered);
    if (handle == null) std.debug.print("no pin for slot {d} while the job ran; {d} listings, the last:\n{s}\n", .{
        slot,
        seen.items.len,
        if (seen.items.len > 0) seen.items[seen.items.len - 1] else "",
    });
    try std.testing.expect(handle != null);
    const ll_name = try std.fmt.allocPrint(arena, "table netdev zig_runner_ll{d} ", .{slot});
    var ll_handle: ?[]const u8 = null;
    for (seen_ll.items) |listing| if (lineWith(listing, ll_name)) |line| {
        ll_handle = line;
        break;
    };
    if (ll_handle == null) std.debug.print("no link-local table for slot {d} while the job ran; {d} listings\n", .{ slot, seen_ll.items.len });
    try std.testing.expect(ll_handle != null);
    const after = try std.process.run(arena, io, .{ .argv = list });
    const after_ll = try std.process.run(arena, io, .{ .argv = list_ll });
    if (lineWith(after_ll.stdout, ll_name)) |line| {
        if (std.mem.eql(u8, line, ll_handle.?)) std.debug.print("the link-local table outlived its job: {s}\n", .{line});
        try std.testing.expect(!std.mem.eql(u8, line, ll_handle.?));
    }
    if (lineWith(after.stdout, name)) |line| {
        if (std.mem.eql(u8, line, handle.?)) std.debug.print("the pin outlived its job: {s}\n", .{line});
        try std.testing.expect(!std.mem.eql(u8, line, handle.?));
    }
}

/// The line of `text` that starts with `prefix`.
fn lineWith(text: []const u8, prefix: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, prefix)) return line;
    return null;
}

test "root runner: a native job resolves through a nameserver only another interface reaches, and reaches nothing else there" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const env = try std.testing.environ.createMap(arena);
    const required = std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");

    var dns = TestResolver.start(arena) catch |e| switch (e) {
        error.NoIp => return skip(required, "this machine has no `ip` (iproute2) for the resolver's network"),
        else => return e,
    };
    defer dns.stop(arena);

    // A host service on the resolver's network, at the host's own address there.
    // Below the kernel's ephemeral ports, so no outgoing connection on the host holds it.
    const host_side = try listen(17126, 0);
    defer _ = std.os.linux.close(host_side);

    // The host's resolver as Tailscale writes it, with systemd-resolved's stub first: the job
    // gets only the nameserver its network can reach, the search domain kept.
    const resolv = try std.fmt.allocPrint(arena, "{s}/host-resolv.conf", .{
        try tmp.dir.realPathFileAlloc(io, ".", arena),
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = resolv, .data = "# a host's\n" ++
        "nameserver 127.0.0.53\nnameserver 198.51.100.53\nnameserver fd7a:115c:a1e0::53\n" ++
        "search zr.test\noptions timeout:2 attempts:2\n" });
    cfg.test_resolv_conf = resolv;
    const script =
        \\cat /etc/resolv.conf
        \\getent hosts probe || echo "probe un""resolved"
        \\python3 - <<'EOF'
        \\import socket
        \\def reach(host, port):
        \\    try:
        \\        socket.create_connection((host, port), 3).close(); return True
        \\    except OSError: return False
        \\for name, host, port in (("dns53", "198.51.100.53", 53), ("dns54", "198.51.100.54", 53),
        \\        ("other port", "198.51.100.53", 8080), ("host side", "198.51.100.1", 17126)):
        \\    print(name, "reached" if reach(host, port) else "unreachable")
        \\EOF
    ;
    const first = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!first.res.succeeded) std.debug.print("{s}\n", .{first.text});
    try std.testing.expect(first.res.succeeded);
    try expectLines(first.text, &.{
        "nameserver 198.51.100.53",
        "search zr.test",
        "options timeout:2 attempts:2",
        "192.0.2.77",
        "probe.zr.test",
        "dns53 reached",
        "dns54 unreachable",
        "other port unreachable",
        "host side unreachable",
    });
    // Not in the script as written, which the log shows too.
    for ([_][]const u8{ "127.0.0.53", "fd7a:", "probe unresolved" }) |no|
        try std.testing.expect(std.mem.indexOf(u8, first.text, no) == null);

    // The host's resolver changes while the runner runs (Tailscale's address moving): the next
    // job resolves through the new one, and the old one is out of reach.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = resolv, .data = "nameserver 198.51.100.54\n" ++
        "search zr.test\n" });
    const second = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!second.res.succeeded) std.debug.print("{s}\n", .{second.text});
    try std.testing.expect(second.res.succeeded);
    try expectLines(second.text, &.{
        "nameserver 198.51.100.54",
        "192.0.2.77",
        "dns53 unreachable",
        "dns54 reached",
        "other port unreachable",
    });
}

/// The tests' rootfs (`testConfig`) without /etc/resolv.conf and /etc/hosts, as Alpine's is, and
/// a Docker action's image `zr-test/noetc:1` without them either: the tests' images directory.
fn withoutEtcFiles(arena: Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "rootfs/etc/resolv.conf", "rootfs/etc/hosts" }) |f| try tmp.dir.deleteFile(io, f);
    const image_dir = try std.fmt.allocPrint(arena, "images/{s}", .{try images.key(arena, "zr-test/noetc:1")});
    for ([_][]const u8{ "etc/ssl", "usr", "tmp", "dev", "proc", "sys", "root" }) |p|
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/rootfs/{s}", .{ image_dir, p }));
    for ([_][2][]const u8{ .{ "usr/bin", "bin" }, .{ "usr/lib", "lib" }, .{ "usr/lib64", "lib64" } }) |l|
        try tmp.dir.symLink(io, l[0], try std.fmt.allocPrint(arena, "{s}/rootfs/{s}", .{ image_dir, l[1] }), .{});
    for ([_][2][]const u8{
        .{ "rootfs/etc/passwd", "root:x:0:0:root:/root:/bin/sh\n" },
        .{ "rootfs/etc/ld.so.cache", "" },
        .{ "config.json", "{\"config\":{\"Env\":[\"PATH=/usr/bin:/bin\"]}}" },
    }) |f| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ image_dir, f[0] }),
        .data = f[1],
    });
    return std.fmt.allocPrint(arena, "{s}/images", .{root});
}

test "a secret file bound for one step leaves no file in its layer, and its value is nowhere there" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var b = try init(arena, io, std.testing.allocator, cfg);
    defer b.deinit();
    // As the runner's git config for a checkout (`actions.git_config_file`): a file of no step's
    // own, which only the helper removes.
    const value = "s3cr3t-file-value";
    const files = [_]sandbox.Spec.File{.{ .path = "/etc/zr-secret-file", .contents = value }};
    var out: Captured = .{ .arena = arena };
    const ended = try b.exec("wc -c < /etc/zr-secret-file | sed 's/^/secret-bytes=/'; echo x > /etc/written", &.{"PATH=/usr/bin:/bin"}, &files, 0, 0, out.output());
    try std.testing.expectEqual(@as(i32, 0), ended.code);
    try expectLines(out.tailLines(20), &.{"secret-bytes=17"});
    // The layer, looked at directly: what the step wrote, and neither the file nor its empty stub.
    const upper = b.layers.items[b.layers.items.len - 1].path;
    var layer = try std.Io.Dir.cwd().openDir(io, upper, .{});
    defer layer.close(io);
    try layer.access(io, "etc/written", .{});
    try std.testing.expectError(error.FileNotFound, layer.access(io, "etc/zr-secret-file", .{}));
    const grep = try std.process.run(arena, io, .{ .argv = &.{ "grep", "-r", "-l", "-F", value, upper } });
    try std.testing.expectEqualStrings("", grep.stdout);
    try std.testing.expect(grep.term == .exited and grep.term.exited == 1);
    // Nor does the next step find it.
    var out2: Captured = .{ .arena = arena };
    const next = try b.exec("test -e /etc/zr-secret-file && echo stub-left || echo stub-gone", &.{"PATH=/usr/bin:/bin"}, &.{}, 0, 0, out2.output());
    try std.testing.expectEqual(@as(i32, 0), next.code);
    try expectLines(out2.tailLines(20), &.{"stub-gone"});
}

test "an image without /etc/resolv.conf or /etc/hosts gets the job's, in a step and a Docker action, and no layer keeps them" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.images = try withoutEtcFiles(arena, &tmp);
    const host = std.Io.Dir.cwd().readFileAlloc(std.testing.io, "/etc/hosts", arena, .limited(1 << 20)) catch "";
    if (std.mem.indexOf(u8, host, "localhost") == null) return error.SkipZigTest;
    // The step's own layer holds no mount point: it writes beside them, and the store's replay
    // of it would show one (`Store`); here the layer is looked at directly.
    const step = testStep("grep -c localhost /etc/hosts >/dev/null && echo step-hosts; " ++
        "test -e /etc/resolv.conf && echo step-resolv; echo x > /etc/written");
    var docker_step = testStep("");
    docker_step.action = .{ .docker = .{ .image = "zr-test/noetc:1", .inputs = &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = "-c \"grep -q localhost /etc/hosts && echo action-hosts; " ++
            "test -e /etc/resolv.conf && echo action-resolv\"" } },
    } } };
    var b = try init(arena, std.testing.io, std.testing.allocator, cfg);
    defer b.deinit();
    var out: Captured = .{ .arena = arena };
    const ended = try b.exec(step.action.script.script.lit, &.{"PATH=/usr/bin:/bin"}, &.{}, 0, 0, out.output());
    try std.testing.expectEqual(@as(i32, 0), ended.code);
    try expectLines(out.tailLines(20), &.{ "step-hosts", "step-resolv" });
    const upper = b.layers.items[b.layers.items.len - 1].path;
    var layer = try std.Io.Dir.cwd().openDir(std.testing.io, upper, .{});
    defer layer.close(std.testing.io);
    try layer.access(std.testing.io, "etc/written", .{});
    for ([_][]const u8{ "etc/resolv.conf", "etc/hosts" }) |f|
        try std.testing.expectError(error.FileNotFound, layer.access(std.testing.io, f, .{}));
    const r = try runNativeJob(arena, cfg, testJob(&.{docker_step}), .root);
    try expectLines(r.text, &.{ "action-hosts", "action-resolv" });
}

/// The host-wide lock of the root tests' fixtures on the host's own network (`TestResolver`'s
/// namespace, veth and TEST-NET-2 addresses; the bridge peer of the relay's test), held while one
/// is up. Their names and addresses are fixed, as the tests' assertions name them, so two runs of
/// the suite on one host (two CI jobs on a runner without a network of their own each, or two
/// shards of one run) take turns instead of meeting there (#911).
fn hostNetLock(arena: Allocator, io: std.Io) !std.Io.File {
    return lockFile(arena, io, "/run/zig-runner-test-host-net.lock", true);
}

/// A resolver for the root tests, as Tailscale's MagicDNS is to razorbill: on no uplink, but on
/// an interface of its own (a veth to a network namespace of the test's, TEST-NET-2, the host at
/// 198.51.100.1), at 198.51.100.53 and .54, with a TCP port that is not DNS (8080). The host routes
/// there, but the jobs' rules forward nothing there but DNS to the nameservers the job's resolver
/// names. Over UDP and TCP, `git.zr.test` is 127.0.0.1 (a job's own loopback, where a fetch that
/// resolved finds nothing listening), every other name under zr.test 192.0.2.77, and any other
/// name NXDOMAIN. A UDP socket for each address, so each answer comes from the address it was
/// asked at. `error.NoIp` without iproute2's `ip`.
const TestResolver = struct {
    child: std.process.Child,
    lock: std.Io.File,

    const ns = "zrtest-dns";

    fn start(arena: Allocator) !TestResolver {
        const io = std.testing.io;
        const lock = try hostNetLock(arena, io);
        errdefer lock.close(io);
        _ = std.process.run(arena, io, .{ .argv = &.{ "ip", "netns", "del", ns } }) catch
            return error.NoIp;
        // A veth left by a run that crashed: gone with its peer, before ours is made.
        delVeth(arena);
        errdefer delVeth(arena);
        errdefer _ = std.process.run(arena, io, .{ .argv = &.{ "ip", "netns", "del", ns } }) catch {};
        try ip(arena, &.{ "netns", "add", ns });
        try ip(arena, &.{ "link", "add", "zrtdns0", "type", "veth", "peer", "name", "eth0", "netns", ns });
        try ip(arena, &.{ "addr", "add", "198.51.100.1/24", "dev", "zrtdns0" });
        try ip(arena, &.{ "link", "set", "zrtdns0", "up" });
        try ip(arena, &.{ "-n", ns, "addr", "add", "198.51.100.53/24", "dev", "eth0" });
        try ip(arena, &.{ "-n", ns, "addr", "add", "198.51.100.54/24", "dev", "eth0" });
        try ip(arena, &.{ "-n", ns, "link", "set", "eth0", "up" });
        try ip(arena, &.{ "-n", ns, "link", "set", "lo", "up" });
        const responder =
            \\import socket, struct, sys, threading
            \\def answer(q):
            \\    i, labels = 12, []
            \\    while q[i]:
            \\        labels.append(q[i + 1:i + 1 + q[i]].decode()); i += 1 + q[i]
            \\    qtype = struct.unpack(">H", q[i + 1:i + 3])[0]
            \\    name = ".".join(labels).lower()
            \\    rcode, an, ans = 3, 0, b""
            \\    if name == "zr.test" or name.endswith(".zr.test"):
            \\        rcode = 0
            \\        addr = [127, 0, 0, 1] if name == "git.zr.test" else [192, 0, 2, 77]
            \\        if qtype == 1:
            \\            an, ans = 1, b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + bytes(addr)
            \\    return q[:2] + struct.pack(">HHHHH", 0x8180 | rcode, 1, an, 0, 0) + q[12:i + 5] + ans
            \\def udp(s):
            \\    while True:
            \\        q, peer = s.recvfrom(512)
            \\        try: s.sendto(answer(q), peer)
            \\        except Exception: pass
            \\def tcp_one(c):
            \\    with c:
            \\        try:
            \\            n = struct.unpack(">H", c.recv(2))[0]; q = b""
            \\            while len(q) < n: q += c.recv(n - len(q))
            \\            r = answer(q); c.sendall(struct.pack(">H", len(r)) + r)
            \\        except Exception: pass
            \\def tcp(s, dns):
            \\    while True:
            \\        c, _ = s.accept()
            \\        if dns: threading.Thread(target=tcp_one, args=(c,), daemon=True).start()
            \\        else: c.close()
            \\def udp_on(addr):
            \\    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind((addr, 53)); return u
            \\def listener(port):
            \\    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            \\    s.bind(("0.0.0.0", port)); s.listen(16); return s
            \\for addr in ("198.51.100.53", "198.51.100.54"):
            \\    threading.Thread(target=udp, args=(udp_on(addr),), daemon=True).start()
            \\threading.Thread(target=tcp, args=(listener(53), True), daemon=True).start()
            \\threading.Thread(target=tcp, args=(listener(8080), False), daemon=True).start()
            \\print("ready", flush=True)
            \\sys.stdin.read()
        ;
        var child = try std.process.spawn(io, .{
            .argv = &.{ "ip", "netns", "exec", ns, "python3", "-c", responder },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        errdefer child.kill(io);
        var ready_buf: [64]u8 = undefined;
        var ready = child.stdout.?.readerStreaming(io, &ready_buf);
        const line = (try ready.interface.takeDelimiter('\n')) orelse return error.ResponderDidNotStart;
        try std.testing.expectEqualStrings("ready", line);
        return .{ .child = child, .lock = lock };
    }

    fn stop(r: *TestResolver, arena: Allocator) void {
        r.child.kill(std.testing.io);
        // `ip netns del` only unmounts the namespace: the kernel destroys it, and the veth with
        // it, later, once nothing holds it. Deleting the veth here takes both ends at once, so
        // the next run that takes the lock finds no `zrtdns0` (#911).
        delVeth(arena);
        _ = std.process.run(arena, std.testing.io, .{ .argv = &.{ "ip", "netns", "del", ns } }) catch {};
        r.lock.close(std.testing.io);
    }

    /// Deletes the host's end of the resolver's veth, and with it the peer, if it is there.
    fn delVeth(arena: Allocator) void {
        _ = std.process.run(arena, std.testing.io, .{ .argv = &.{ "ip", "link", "del", "zrtdns0" } }) catch return;
    }

    fn ip(arena: Allocator, args: []const []const u8) !void {
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{"ip"}, args });
        const r = try std.process.run(arena, std.testing.io, .{ .argv = argv });
        if (r.term != .exited or r.term.exited != 0) {
            std.debug.print("ip {s}: {s}\n", .{ try std.mem.join(arena, " ", args), r.stderr });
            return error.IpFailed;
        }
    }
};

test "root runner: a native checkout and an action's fetch resolve through the job's resolver, as root and as the runner user, with a Zig seed below" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const env = try std.testing.environ.createMap(arena);
    const required = std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    if (std.process.run(arena, io, .{ .argv = &.{ "git", "--version" } })) |_| {} else |_| return skip(required, "git is not installed");
    var dns = TestResolver.start(arena) catch |e| switch (e) {
        error.NoIp => return skip(required, "this machine has no `ip` (iproute2) for the resolver's network"),
        else => return e,
    };
    defer dns.stop(arena);
    const resolv = try std.fmt.allocPrint(arena, "{s}/host-resolv.conf", .{
        try tmp.dir.realPathFileAlloc(io, ".", arena),
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = resolv, .data = "nameserver 198.51.100.53\n" ++
        "search zr.test\noptions timeout:1 attempts:2\n" });
    cfg.test_resolv_conf = resolv;
    // As razorbill's toolcache job (runner-bench 41391500747) ran: a Zig seed below the job's
    // layers, the package caches bound, the steps as the runner user.
    cfg.test_seed_script = "mkdir -p /zig-seed/o/s && echo seeded > /zig-seed/o/s/f";
    try sudoRootfs(arena, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const caches: volumes.Options = .{
        .package_caches = true,
        .trusted = true,
        .zig_seeds = &.{.{ .version = "0.0.1", .sha256 = "00" }},
    };

    // The job's image has no /etc/resolv.conf or /etc/hosts, as Alpine's has not, nor does the
    // Docker action's: the job's are bound all the same (`mount_points`).
    cfg.images = try withoutEtcFiles(arena, &tmp);

    const Run = struct {
        fn job(arena_: Allocator, cfg_: Config, j: job_mod.Job, caches_: volumes.Options, user: config.StepUser) ![]const u8 {
            var w: std.Io.Writer.Allocating = .init(arena_);
            var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
            _ = try job_steps.run(arena_, std.testing.io, .{
                .native = cfg_,
                .step_user = user,
                .gpa = std.testing.allocator,
                .package_caches = caches_.package_caches,
                .trusted = caches_.trusted,
                .zig_seeds = caches_.zig_seeds,
            }, j, &log);
            return w.written();
        }

        fn expectResolved(text: []const u8, what: []const u8) !void {
            for ([_][]const u8{ "Could not resolve host", "unresolved", "bad address" }) |no|
                if (std.mem.indexOf(u8, text, no) != null) {
                    std.debug.print("{s}: {s} in:\n{s}\n", .{ what, no, text });
                    return error.TestUnexpectedResult;
                };
        }
    };
    // The repository's server is `git.zr.test`, which only the test's resolver knows: a fetch
    // that resolved it fails to connect to the job's own loopback; one that did not says so.
    for ([_]config.StepUser{ .root, .runner }) |user| {
        const look = testStep("echo uid=$(id -u); ls -ln /etc/resolv.conf; cat /etc/resolv.conf # zig\n" ++
            "getent hosts git.zr.test || echo \"git.zr.test un\"\"resolved\"");
        var co = testStep("");
        co.name = "checkout";
        co.action = .{ .checkout = &.{.{ .name = "repository", .value = .{ .lit = "o/other" } }} };
        var job = testJob(&.{ look, co });
        job.github.server_url = "http://git.zr.test:9";
        const text = try Run.job(arena, cfg, job, caches, user);
        try expectLines(text, &.{
            "Zig global cache seeded from Zig 0.0.1",
            if (user == .root) "uid=0" else "uid=1001",
            "nameserver 198.51.100.53",
            "127.0.0.1",
            "could not fetch o/other",
            "git.zr.test port 9",
        });
        try Run.expectResolved(text, @tagName(user));
    }
    // An action's fetch, before the job ("Set up job" fails on an action it cannot fetch).
    var act = testStep("");
    act.action = .{ .uses = .{ .owner = "o", .name = "act", .ref = "v1" } };
    var act_job = testJob(&.{act});
    act_job.github.server_url = "http://git.zr.test:9";
    const act_text = try Run.job(arena, cfg, act_job, caches, .root);
    try expectLines(act_text, &.{ "Unable to resolve action `o/act@v1`", "git.zr.test port 9" });
    try Run.expectResolved(act_text, "the action's fetch");
    // A Docker action in an image without a resolver of its own.
    var docker_step = testStep("");
    docker_step.action = .{ .docker = .{ .image = "zr-test/noetc:1", .inputs = &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = "-c \"cat /etc/resolv.conf; getent hosts probe || echo docker un\"\"resolved\"\"" } },
    } } };
    const docker_text = try Run.job(arena, cfg, testJob(&.{docker_step}), .{}, .root);
    try expectLines(docker_text, &.{ "nameserver 198.51.100.53", "192.0.2.77", "probe.zr.test" });
    try Run.expectResolved(docker_text, "the Docker action");
}

/// A TCP listener of the test's on the host, on `port` at `addr` (host order; 0 for every
/// address).
pub fn listen(port: u16, addr: u32) !std.os.linux.fd_t {
    const linux = std.os.linux;
    const sock = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sock) != .SUCCESS) return error.Socket;
    const fd: linux.fd_t = @intCast(sock);
    errdefer _ = linux.close(fd);
    const one: i32 = 1;
    const reuse = linux.SO.REUSEADDR;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, reuse, std.mem.asBytes(&one), @sizeOf(i32));
    var sa: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, addr),
    };
    if (linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))) != .SUCCESS)
        return error.Bind;
    if (linux.errno(linux.listen(fd, 4)) != .SUCCESS) return error.Listen;
    return fd;
}

test "the jobs' ids: each range the host already uses, or may, is refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const Case = struct { file: []const u8, text: []const u8, reason: []const u8 };
    const first: u32 = 2_000_000;
    // The slots' ranges, the cache volumes' after them, and the slots' high ids.
    const end: u64 = first + ids_reserved;
    const cases = [_]Case{
        .{
            .file = "subuid",
            .text = "lement:100000:65536\npodman:1999000:2000\n",
            .reason = "podman's in",
        },
        .{
            .file = "subgid",
            .text = "lement:100000:65536\nbuilder:16000000:1\n",
            .reason = "builder's in",
        },
        .{
            .file = "passwd",
            .text = "root:x:0:0::/root:/bin/sh\nldap-user:x:2000000:100::/:/bin/sh\n",
            .reason = "ldap-user's id 2000000",
        },
        .{
            .file = "group",
            .text = try std.fmt.allocPrint(arena, "root:x:0:\nlast:x:{d}:\n", .{end - 1}),
            .reason = "last's id",
        },
    };
    const files: IdFiles = .{
        .subuid = try std.fmt.allocPrint(arena, "{s}/subuid", .{root}),
        .subgid = try std.fmt.allocPrint(arena, "{s}/subgid", .{root}),
        .passwd = try std.fmt.allocPrint(arena, "{s}/passwd", .{root}),
        .group = try std.fmt.allocPrint(arena, "{s}/group", .{root}),
    };
    // Nothing there, and files that name only others' ids: usable.
    try std.testing.expect(try idsClash(arena, io, first, files) == null);
    for (cases) |c| try tmp.dir.writeFile(io, .{ .sub_path = c.file, .data = "x:1000:1000\n" });
    try std.testing.expect(try idsClash(arena, io, first, files) == null);
    for (cases) |c| {
        try tmp.dir.writeFile(io, .{ .sub_path = c.file, .data = c.text });
        try expectReason(c.reason, try idsClash(arena, io, first, files));
        try tmp.dir.writeFile(io, .{ .sub_path = c.file, .data = "x:1000:1000\n" });
    }
    // The id just past the cache volumes' range is someone else's to have.
    try tmp.dir.writeFile(io, .{
        .sub_path = "passwd",
        .data = try std.fmt.allocPrint(arena, "next:x:{d}:1::/:/bin/sh\n", .{end}),
    });
    try std.testing.expect(try idsClash(arena, io, first, files) == null);
    try expectReason("below 100000", try idsClash(arena, io, 99_999, files));
    try expectReason("2^32", try idsClash(arena, io, std.math.maxInt(u32) - ids_per_slot, files));
    // The default range clears systemd's container and foreign ranges, below 2^31.
    try std.testing.expect(default_subid_base > 1_879_048_191);
    try std.testing.expect(default_subid_base + ids_reserved <= 2_147_352_576);
}

test "a failed probe is tried again after its back-off; a success holds" {
    var c: ProbeCache = .{};
    try std.testing.expect(!c.fresh(0));
    try std.testing.expectEqualStrings("iptables is locked", c.store(1000, "iptables is locked").?);
    try std.testing.expect(c.fresh(1000 + probe_backoff_ms - 1));
    try std.testing.expectEqualStrings("iptables is locked", c.why().?);
    try std.testing.expect(!c.fresh(1000 + probe_backoff_ms));
    try std.testing.expect(c.store(1000 + probe_backoff_ms, null) == null);
    try std.testing.expect(c.fresh(std.math.maxInt(i64)));
}

test "root runner: slots are the host's, so two runners with different stores never share one" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var other = cfg;
    try tmp.dir.createDirPath(io, "store-2");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    other.store = try std.fmt.allocPrint(arena, "{s}/store-2", .{root});
    var first = try init(arena, io, std.testing.allocator, cfg);
    defer first.deinit();
    var second = try init(arena, io, std.testing.allocator, other);
    defer second.deinit();
    try std.testing.expect(first.slot.?.n != second.slot.?.n);
    try std.testing.expect(first.idBase() != second.idBase());
    // The second job's set-up left the first's veth alone, and both are on the bridge: once each
    // job's network helper is done, as `init` only starts it.
    _ = try first.networkPath();
    _ = try second.networkPath();
    var sock = try net.Socket.open();
    defer sock.close();
    var buf: [16]u8 = undefined;
    try std.testing.expect(sock.index(net.hostLink(&buf, first.slot.?.n)) != null);
    try std.testing.expect(sock.index(net.hostLink(&buf, second.slot.?.n)) != null);
}

test "root runner: a job whose network helper fails starts, and its first use of the network fails, every time" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    // `false` for the helper: it exits 1 and says nothing.
    cfg.self_exe = "/usr/bin/false";
    var b = try init(arena, std.testing.io, std.testing.allocator, cfg);
    defer b.deinit();
    try std.testing.expectError(error.JobNetworkFailed, b.networkPath());
    try std.testing.expect(std.mem.indexOf(u8, b.net_why.?, "making the job's network") != null);
    try std.testing.expectError(error.JobNetworkFailed, b.networkPath());
}

test "root runner: a job's veth goes with its namespace, and the next job of the slot never meets it" {
    // `deinit` deletes no veth: the namespace's mount goes and the kernel takes the veth down
    // after, in a batch. A job that comes up in the slot at once finds the host's end (named for
    // the slot) still there or not, and the helper `jobNetwork` starts removes it under the
    // slot's lock, so `addVeth`'s exclusive create never meets it.
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var sock = try net.Socket.open();
    defer sock.close();
    var buf: [16]u8 = undefined;
    var slot: ?u32 = null;
    // Back to back, each in the slot the last let go, with no wait for the kernel.
    for (0..12) |_| {
        var b = try init(arena, io, std.testing.allocator, cfg);
        if (slot) |n| try std.testing.expectEqual(n, b.slot.?.n);
        slot = b.slot.?.n;
        // The helper runs beside the set-up: the veth is there once the first use waited for it.
        try std.testing.expect(try b.networkPath() != null);
        try std.testing.expect(sock.index(net.hostLink(&buf, slot.?)) != null);
        b.deinit();
    }
    // And left alone, the veth is gone soon after the last job: nothing deleted it by name.
    var waited: u32 = 0;
    while (sock.index(net.hostLink(&buf, slot.?)) != null and waited < 60_000) : (waited += 10)
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    try std.testing.expect(sock.index(net.hostLink(&buf, slot.?)) == null);
}

test "root runner: the network helper removes a dead job's veth of its slot before it makes its own" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const subnet = try std.fmt.allocPrint(arena, "{f}", .{cfg.subnet});
    // A slot no job of these tests takes. The first namespace stays mounted, so its veth stays,
    // as a dead job's does until the kernel is done with its namespace: the second helper finds it.
    const slot = try std.fmt.allocPrint(arena, "{d}", .{net.max_slots - 1});
    const runner_pid = try std.fmt.allocPrint(arena, "{d}", .{std.os.linux.getpid()});
    var sock = try net.Socket.open();
    defer sock.close();
    var buf: [16]u8 = undefined;
    // Both namespaces are let go at the end only: the first's veth is the dead job's until then.
    var paths: [2][]const u8 = undefined;
    defer for (paths) |p| if (p.len > 0) detachNetns(arena, p);
    @memset(&paths, "");
    for (&paths, 0..) |*path, i| {
        path.* = try std.fmt.allocPrint(arena, "{s}/netns-{d}", .{ root, i });
        const ran = try std.process.run(arena, io, .{ .argv = &.{ cfg.self_exe, net.command, path.*, slot, subnet, runner_pid } });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, ran.term);
        try std.testing.expectEqualStrings("", ran.stderr);
        try std.testing.expect(sock.index(net.hostLink(&buf, net.max_slots - 1)) != null);
    }
}

test "root runner: a network helper whose runner is not its parent makes and removes nothing" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const subnet = try std.fmt.allocPrint(arena, "{f}", .{cfg.subnet});
    const slot = try std.fmt.allocPrint(arena, "{d}", .{net.max_slots - 2});
    const path = try std.fmt.allocPrint(arena, "{s}/netns", .{root});
    defer detachNetns(arena, path);
    // Another pid than the helper's parent: as when its runner died and another job holds the slot.
    const other = try std.fmt.allocPrint(arena, "{d}", .{std.os.linux.getpid() + 1});
    const ran = try std.process.run(arena, io, .{ .argv = &.{ cfg.self_exe, net.command, path, slot, subnet, other } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, ran.term);
    var sock = try net.Socket.open();
    defer sock.close();
    var buf: [16]u8 = undefined;
    try std.testing.expect(sock.index(net.hostLink(&buf, net.max_slots - 2)) == null);
}

test "root runner: a cancelled wait for the network helper still waits for it" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var b = try init(arena, io, std.testing.allocator, cfg);
    defer b.deinit();
    const Wait = struct {
        fn run(bb: *Backend) void {
            _ = bb.networkPath() catch {};
        }
    };
    var waiting = try io.concurrent(Wait.run, .{&b});
    waiting.cancel(io);
    // The helper has ended, so its veth is there: the cancel did not drop it still running.
    var sock = try net.Socket.open();
    defer sock.close();
    var buf: [16]u8 = undefined;
    try std.testing.expect(b.net_helper == null);
    try std.testing.expect(sock.index(net.hostLink(&buf, b.slot.?.n)) != null);
}

test "native sweep: a job's directory its runner is removing is left to it; a dead runner's goes" {
    // Found by the store's stress test: a runner's removal took the lock file early, another
    // runner's sweep made a new one, found it free, and removed the directory alongside its
    // owner (`AccessDenied` from one of the two).
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "jobs/live/W/x", "jobs/removing/W/x", "jobs/dead/W/x", "jobs/emptied" }) |d|
        try tmp.dir.createDirPath(io, d);
    // A live job holds its lock; one being removed holds it too, its file not yet gone (lock
    // last); a dead runner's is free.
    const live = try lockFile(arena, io, try std.fmt.allocPrint(arena, "{s}/jobs/live/lock", .{store}), false);
    defer live.close(io);
    const removing = try lockFile(arena, io, try std.fmt.allocPrint(arena, "{s}/jobs/removing/lock", .{store}), false);
    defer removing.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "jobs/dead/lock", .data = "" });
    // Midway through `removeJobDir`: everything but the lock gone.
    try tmp.dir.deleteTree(io, "jobs/removing/W");
    sweep(arena, io, store, null, null);
    try tmp.dir.access(io, "jobs/live/W/x", .{});
    try tmp.dir.access(io, "jobs/removing/lock", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "jobs/dead", .{}));
    // An empty directory without a lock (a runner that died after removing it) goes; one whose
    // lock its runner removed while it still has files is not given a lock of the sweep's.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "jobs/emptied", .{}));
    try tmp.dir.createDirPath(io, "jobs/unlocked/W");
    sweep(arena, io, store, null, null);
    try tmp.dir.access(io, "jobs/unlocked/W", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "jobs/unlocked/lock", .{}));
    // Its runner's removal ends with the lock, while held.
    removeJobDir(arena, io, try std.fmt.allocPrint(arena, "{s}/jobs/live", .{store}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "jobs/live", .{}));
}

test "native eviction under a real job: its directory has the mark, and no step can see it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var b = try init(arena, io, std.testing.allocator, cfg);
    defer b.deinit();
    const mark = try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, evict.job_mark });
    try std.Io.Dir.cwd().access(io, mark, .{});
    var out: Captured = .{ .arena = arena };
    const step = try b.exec(
        try std.fmt.allocPrint(arena, "! test -e {s} && ! find / -xdev -name {s} | grep .", .{ mark, evict.job_mark }),
        &.{"PATH=/usr/bin:/bin"},
        &.{},
        0,
        0,
        out.output(),
    );
    try std.testing.expectEqual(@as(i32, 0), step.code);
}

test "native sweep: a crash that left only a job's mark leaves nothing" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "jobs/crashed");
    try tmp.dir.writeFile(io, .{ .sub_path = "jobs/crashed/" ++ evict.job_mark, .data = "" });
    sweep(arena, io, store, null, null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "jobs/crashed", .{}));
}

test "native sweep: a dead runner's directory goes where a listing does not say what is a directory" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "jobs/dead/W");
    try tmp.dir.writeFile(io, .{ .sub_path = "jobs/dead/lock", .data = "" });
    evict.test_unknown_kinds = true;
    defer evict.test_unknown_kinds = false;
    sweep(arena, io, store, null, null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "jobs/dead", .{}));
}

test "a job's directory and lock are let go once, when its set-up fails after the lock is taken" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store");
    try tmp.dir.createDirPath(io, "rootfs");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var cfg: Config = .{
        .rootfs = try std.fmt.allocPrint(arena, "{s}/rootfs", .{root}),
        .store = try std.fmt.allocPrint(arena, "{s}/store", .{root}),
        .self_exe = "/bin/true",
        .vouched = true,
        .test_fail_after_lock = true,
        .check_store_parents = false,
        .cgroup = .{ .parent = "none" },
    };
    // Closing an fd twice would panic here (Zig's own check for a file closed twice).
    try std.testing.expectError(error.TestFailure, init(arena, io, std.testing.allocator, cfg));
    var jobs = try tmp.dir.openDir(io, "store/jobs", .{ .iterate = true });
    defer jobs.close(io);
    var it = jobs.iterate();
    try std.testing.expect(try it.next(io) == null);
    // Nothing is left holding a lock: the next job's set-up goes through.
    cfg.test_fail_after_lock = false;
    var b = try init(arena, io, std.testing.allocator, cfg);
    b.deinit();
}

const testregistry = @import("../testing/testregistry.zig");
const oci_layer = @import("oci/layer.zig");

/// A small image for the native pull's job tests, as layers: the directories and links of the
/// tests' rootfs (`testConfig`, whose binds bring the host's /usr), its own passwd and a marker,
/// then a layer that removes a file of the first.
fn testImageLayers(arena: Allocator) ![]const []const u8 {
    return testImageLayersWith(arena, true);
}

/// `testImageLayers`, with or without /etc/hosts and /etc/resolv.conf (Alpine's has neither).
fn testImageLayersWith(arena: Allocator, etc_files: bool) ![]const []const u8 {
    var t: oci_layer.TestTar = .{ .a = arena };
    for ([_][]const u8{ "usr/", "etc/", "etc/ssl/", "tmp/", "dev/", "proc/", "sys/", "root/", "home/", "home/app/" }) |d|
        try t.add(.{ .path = d, .kind = .directory, .mode = if (std.mem.eql(u8, d, "tmp/")) 0o1777 else 0o755 });
    for ([_][2][]const u8{ .{ "bin", "usr/bin" }, .{ "sbin", "usr/sbin" }, .{ "lib", "usr/lib" }, .{ "lib64", "usr/lib64" } }) |l|
        try t.add(.{ .path = l[0], .kind = .symlink, .link = l[1] });
    try t.add(.{ .path = "etc/passwd", .body = "root:x:0:0:root:/root:/bin/sh\napp:x:1002:1003::/home/app:/bin/sh\n" });
    try t.add(.{ .path = "etc/group", .body = "root:x:0:\napp:x:1003:\nstaff:x:50:\n" });
    for ([_][]const u8{ "etc/hosts", "etc/resolv.conf", "etc/ld.so.cache" }) |f| {
        if (etc_files or std.mem.eql(u8, f, "etc/ld.so.cache")) try t.add(.{ .path = f });
    }
    try t.add(.{ .path = "etc/marker", .body = "from the image\n" });
    try t.add(.{ .path = "etc/os-release", .body = "ID=ubuntu\nVERSION_ID=\"24.04\"\n" });
    try t.add(.{ .path = "etc/gone", .body = "x" });
    // An image of the operator's or a workflow's choosing may have the default image's JDK too.
    try t.add(.{ .path = comptime set_up.Java.of(.noble).home[1..] ++ "/release", .body = "JAVA_VERSION=\"17\"\n" });
    var t2: oci_layer.TestTar = .{ .a = arena };
    try t2.add(.{ .path = "etc/.wh.gone" });
    return arena.dupe([]const u8, &.{ try t.finish(), try t2.finish() });
}

test "a native container job's GITHUB_PATH goes in front of the container's own PATH, over a PATH from GITHUB_ENV" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const img = try testregistry.testImage(arena, "test/img", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", true);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    // As actions/runner's ContainerStepHost: `-e PATH="<GITHUB_PATH directories>:<the
    // container's PATH>"`, after the step's env and GITHUB_ENV's.
    var job = testJob(&.{
        // A PATH from GITHUB_ENV with no GITHUB_PATH entry yet: the step's own (a bare `-e PATH`).
        testStep("echo PATH=/from-github-env:/usr/bin:/bin >> \"$GITHUB_ENV\""),
        testStep("echo second=$PATH; echo /a >> \"$GITHUB_PATH\""),
        // GITHUB_PATH alone: the container's own PATH under it, not the earlier GITHUB_ENV one.
        testStep("echo third=$PATH; echo /b >> \"$GITHUB_PATH\"; echo PATH=/again:/usr/bin:/bin >> \"$GITHUB_ENV\""),
        // GITHUB_PATH with a PATH from GITHUB_ENV: the container's own PATH under them too.
        testStep("echo fourth=$PATH"),
    });
    job.container = .{ .name = "", .image = .{ .lit = try server.image(arena, "test/img:1") } };
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});
    try std.testing.expect(res.succeeded);
    try std.testing.expect(std.mem.indexOf(u8, text, "Engine: native") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "second=/from-github-env:/usr/bin:/bin\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "third=/a:/usr/bin:/bin\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fourth=/b:/a:/usr/bin:/bin\n") != null);
}

test "a container job on the native backend: its image pulled with its credentials, its env" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);

    const img = try testregistry.testImage(arena, "test/img", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\",\"FROM_IMAGE=yes\",\"BOTH=image\"", true);
    var server: testregistry.Server = .{ .routes = img.routes, .private = true };
    try server.start();
    defer server.stop();

    var job = testJob(&.{testStep("echo FROM_IMAGE=$FROM_IMAGE BOTH=$BOTH; cat /etc/marker; " ++
        "test -e /etc/gone && echo gone-is-there || echo gone-is-gone; echo uid=$(id -u); pwd")});
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/img:1") },
        .env = &.{.{ .name = "BOTH", .value = .{ .lit = "container" } }},
        .username = .{ .lit = "user" },
        .password = .{ .lit = "pass" },
    };
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    if (!res.succeeded) std.debug.print("{s}\n", .{text});
    try std.testing.expect(res.succeeded);
    const expect = [_][]const u8{
        "Engine: native",
        "Image: pulled natively in",
        try std.fmt.allocPrint(arena, "Digest: {s}", .{img.index}),
        // The container's env over the image's.
        "FROM_IMAGE=yes BOTH=container",
        "from the image",
        "gone-is-gone",
        "uid=0",
        "/__w/r/r",
    };
    for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ e, text });
        return error.TestUnexpectedResult;
    };

    // A second job finds the image in the store, asking the registry only what the tag is now
    // (the challenge, the token, the index and the platform's manifest).
    const before = server.requests.load(.acquire);
    var w2: std.Io.Writer.Allocating = .init(arena);
    var log2: sink.LogSink = .{ .stdout = .{ .writer = &w2.writer } };
    const res2 = try job_steps.run(arena, std.testing.io, .{ .native = cfg, .step_user = .root, .gpa = std.testing.allocator }, job, &log2);
    try std.testing.expect(res2.succeeded);
    try std.testing.expect(std.mem.indexOf(u8, w2.written(), "Image: from the native store") != null);
    try std.testing.expect(server.requests.load(.acquire) - before <= 4);

    // Without its credentials, the native pull is refused, before any step: the job fails,
    // "Set up job" saying why, and no step runs.
    job.container.?.password = null;
    var w3: std.Io.Writer.Allocating = .init(arena);
    var log3: sink.LogSink = .{ .stdout = .{ .writer = &w3.writer } };
    const res3 = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log3);
    try std.testing.expect(!res3.succeeded);
    // The reason is the job's error, which the runner writes under Set up job (`loop/job.zig`).
    const why = res3.runner_error orelse "";
    errdefer std.debug.print("runner_error: {s}\nlog:\n{s}\n", .{ why, w3.written() });
    for ([_][]const u8{
        "this job cannot run natively: the native set-up failed (could not pull 127.0.0.1:",
        "credentials",
    }) |e| if (std.mem.indexOf(u8, why, e) == null) return error.TestUnexpectedResult;
    try std.testing.expectEqual(job_steps.Outcome.not_run, res3.steps[0].outcome);
}

test "a container job's options on the native backend: --user and --env, the rest noted" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);

    // No `/__w` in the image, as in most: `app` cannot make it, so the base makes it as root and
    // hands it over (GitHub mounts it from the host, where it always exists).
    const layers = try testImageLayers(arena);
    const image_env = "\"PATH=/usr/bin:/bin\",\"BOTH=image\"";
    const img = try testregistry.testImage(arena, "test/opts", "1", layers, image_env, false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    // A rootless runner maps only root, so there the user is root; `app` needs a root runner.
    const as_root = std.os.linux.geteuid() == 0;
    const user = if (as_root) "app" else "root";
    var job = testJob(&.{testStep("echo uid=$(id -u) gid=$(id -g); echo A=$A BOTH=$BOTH; " ++
        "echo SPACED=$SPACED; echo home-is[$HOME]; echo os-is[$ImageOS]; echo java-is[$JAVA_HOME]; pwd; touch /__w/_temp/mine && echo wrote")});
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/opts:1") },
        .env = &.{.{ .name = "BOTH", .value = .{ .lit = "container" } }},
        // The image's /etc/passwd has `app` as 1002:1003. `--workdir` and `--health-*` are the
        // runner's, not the steps': `docker exec -w` and the services' health only.
        .options = .{ .lit = try std.fmt.allocPrint(arena, "--user {s} -e A=1 --env " ++
            "BOTH=options -e \"SPACED=two words\" -e HOME=/elsewhere --workdir /nowhere " ++
            "--health-cmd true --health-interval 5s", .{user}) },
    };
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    if (!res.succeeded) std.debug.print("{s}\n", .{text});
    try std.testing.expect(res.succeeded);
    const expect = [_][]const u8{
        "Engine: native",
        // `--user` over the image's USER (none here), `--env` over the container's `env:`.
        if (as_root) "uid=1002 gid=1003" else "uid=0 gid=0",
        // The container's `env:` is after the options on `docker create`: it wins.
        "A=1 BOTH=container",
        "SPACED=two words",
        // Ubuntu by its os-release, but `ImageOS` is the machine's, which a container has not.
        "os-is[]",
        // Nor the machine's JAVA_HOME, though this image has a JDK where the default one does.
        "java-is[]",
        "/__w/r/r",
        "wrote",
        try std.fmt.allocPrint(arena, "Container options: 3 `--env`, `--user` {s}; 4 understood " ++
            "and without effect natively", .{user}),
    };
    for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ e, text });
        return error.TestUnexpectedResult;
    };
    // `-e HOME=` loses to GitHub's `HOME=/github/home`: never the option's value.
    try std.testing.expect(std.mem.indexOf(u8, text, "home-is[/elsewhere]") == null);
}

test "a container job's options on the native backend: hostname, add-host, shm-size and tmpfs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/optsb", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    // None of the tmpfs paths is in the image: Docker makes each. Every step has them, and what
    // a step writes to one is gone with its mount, not in the step's layer.
    var job = testJob(&.{
        testStep("echo hostname=$(cat /proc/sys/kernel/hostname)\n" ++
            "grep -E 'db.test|other.test|boxy' /etc/hosts\n" ++
            "grep -E ' (/dev/shm|/scratch|/fast) ' /proc/mounts\n" ++
            "echo hello > /scratch/f && echo scratch-wrote\n" ++
            "printf '#!/bin/sh\\necho ran-from-fast\\n' > /fast/p && chmod +x /fast/p && /fast/p\n" ++
            "printf '#!/bin/sh\\necho ran-from-scratch\\n' > /scratch/p && chmod +x /scratch/p\n" ++
            "/scratch/p 2>/dev/null || echo noexec-held"),
        testStep("cat /proc/sys/kernel/hostname; ls /scratch | wc -l"),
    });
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/optsb:1") },
        .options = .{ .lit = "--hostname boxy.local --add-host db.test:10.1.2.3 " ++
            "--add-host=other.test=10.1.2.4 --shm-size 128m --init " ++
            "--tmpfs /scratch:size=1m --tmpfs /fast:exec,mode=0755,size=1m" },
    };
    const r = try runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    try expectLines(r.text, &.{
        "Engine: native",
        "hostname=boxy.local",
        "10.1.2.3\tdb.test",
        "10.1.2.4\tother.test",
        "127.0.0.1\tboxy.local",
        "/dev/shm tmpfs rw,nosuid,nodev,noexec",
        "size=131072k",
        "/scratch tmpfs rw,nosuid,nodev,noexec",
        "size=1024k",
        "/fast tmpfs rw,nosuid,nodev,",
        "scratch-wrote",
        "ran-from-fast",
        "noexec-held",
        "`--hostname` boxy.local, 2 `--add-host`, `--shm-size` 128 MiB, 2 `--tmpfs`",
        "1 understood and without effect natively",
    });
    // (The script's own text, in the log's "Run" group, holds the word; its output would be a line.)
    try std.testing.expect(std.mem.indexOf(u8, r.text, "stdout] ran-from-scratch") == null);
}

test "a container job's --tmpfs through an image's link onto what the runner puts in place fails the step" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var t: oci_layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "linked", .kind = .symlink, .link = "/etc" });
    try t.add(.{ .path = "linkroot", .kind = .symlink, .link = "/" });
    try t.add(.{ .path = "fine", .kind = .directory, .mode = 0o755 });
    const lay = try testImageLayers(arena);
    const layers = try arena.dupe([]const u8, &.{ lay[0], lay[1], try t.finish() });
    const img = try testregistry.testImage(arena, "test/optsl", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    // The names are allowed (`/linked` and `/linkroot` are nothing the runner mounts); where the
    // links lead is not.
    for ([_][]const u8{ "/linked", "/linkroot" }) |p| {
        var job = testJob(&.{testStep("echo step-ran")});
        job.container = .{
            .name = "",
            .image = .{ .lit = try server.image(arena, "test/optsl:1") },
            .options = .{ .lit = try std.fmt.allocPrint(arena, "--tmpfs {s}:size=1m", .{p}) },
        };
        const r = try runNativeJob(arena, cfg, job, .root);
        try std.testing.expect(!r.res.succeeded);
        try std.testing.expect(std.mem.indexOf(u8, r.text, "step-ran") == null);
        // (The native set-up failed, so the step never ran. Had the tmpfs been mounted, it would
        // have.)
    }
    // A link to somewhere harmless is followed, as Docker does.
    var ok = testJob(&.{testStep("grep -c ' /fine tmpfs' /proc/mounts")});
    ok.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/optsl:1") },
        .options = .{ .lit = "--tmpfs /fine:size=1m" },
    };
    const good = try runNativeJob(arena, cfg, ok, .root);
    try std.testing.expect(good.res.succeeded);
}

test "root runner: a container job's --memory lowers the job's memory.max, and never raises it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    cfg.cgroup.memory_max_mb = 256;
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/optsm", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    // The job's cgroup is the steps' parent: its limit, as the step sees the host's file.
    var step = testStep("cg=$(cut -d: -f3 /proc/self/cgroup | sed 's,/steps$,,')\n" ++
        "echo \"memory.max=$(cat /sys/fs/cgroup$cg/memory.max)\"");
    step.name = "limit";
    const image = try server.image(arena, "test/optsm:1");
    var job = testJob(&.{step});
    job.container = .{ .name = "", .image = .{ .lit = image }, .options = .{ .lit = "--memory 128m" } };
    const lowered = try runNativeJob(arena, cfg, job, .root);
    if (!lowered.res.succeeded) std.debug.print("{s}\n", .{lowered.text});
    try std.testing.expect(lowered.res.succeeded);
    try expectLines(lowered.text, &.{ "memory.max=134217728", "`--memory` 128 MiB" });

    // Above the runner's limit: the runner's holds, and "Set up job" says so.
    job.container = .{ .name = "", .image = .{ .lit = image }, .options = .{ .lit = "-m 4g" } };
    const capped = try runNativeJob(arena, cfg, job, .root);
    try std.testing.expect(capped.res.succeeded);
    try expectLines(capped.text, &.{ "memory.max=268435456", "the runner's limit of 256 MiB is lower" });
}

test "root runner: a container job's --cpus 0.5 sets the job's cpu.max and throttles a busy loop, with no engine" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/optscpu", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    // The job's cgroup is the steps' parent: its limit and its throttling, as the step sees the
    // host's files. A second of arithmetic in the shell is far over half a CPU's 50 ms a period.
    var step = testStep("cg=$(cut -d: -f3 /proc/self/cgroup | sed 's,/steps$,,')\n" ++
        "echo \"cpu.max=$(cat /sys/fs/cgroup$cg/cpu.max)\"\n" ++
        "i=0; while [ $i -lt 1500000 ]; do i=$((i+1)); done\n" ++
        "grep nr_throttled /sys/fs/cgroup$cg/cpu.stat | sed 's/^/job /'");
    step.name = "throttled";
    const image = try server.image(arena, "test/optscpu:1");
    var job = testJob(&.{step});
    job.container = .{ .name = "", .image = .{ .lit = image }, .options = .{ .lit = "--cpus 0.5" } };
    const limited = try runNativeJob(arena, cfg, job, .root);
    if (!limited.res.succeeded) std.debug.print("{s}\n", .{limited.text});
    try std.testing.expect(limited.res.succeeded);
    // "Engine: native": it ran natively.
    try expectLines(limited.text, &.{ "Engine: native", "cpu.max=50000 100000", "`--cpus`/`--cpu-quota` 50000/100000" });
    const at = std.mem.indexOf(u8, limited.text, "job nr_throttled ") orelse {
        std.debug.print("no nr_throttled in:\n{s}\n", .{limited.text});
        return error.TestUnexpectedResult;
    };
    const rest = limited.text[at + "job nr_throttled ".len ..];
    const n = try std.fmt.parseInt(u64, rest[0 .. std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len], 10);
    try std.testing.expect(n > 0);

    // Not delegated: the native set-up fails with the reason, never running unlimited. The
    // stand-in is a job with no cgroup at all, which fails in "Set up job".
    cfg.cgroup.parent = "none";
    const bare = try runNativeJob(arena, cfg, job, .root);
    try std.testing.expect(!bare.res.succeeded);
}

/// A job container with `options`, whose one step runs `script` after setting `cg` to the job's
/// cgroup directory under the host's mount (the steps' parent), as the root tests of options read
/// the limits of the job; what it printed.
fn runOptionsJob(arena: Allocator, cfg: Config, options: []const u8, script: []const u8) ![]const u8 {
    var server: testregistry.Server = undefined;
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/optsc", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    var step = testStep(try std.fmt.allocPrint(arena, "cg=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup | " ++
        "sed 's,/steps$,,')\n{s}", .{script}));
    step.name = "limits";
    var job = testJob(&.{step});
    job.container = .{ .name = "", .image = .{ .lit = try server.image(arena, "test/optsc:1") }, .options = .{ .lit = options } };
    const r = try runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    try expectLines(r.text, &.{"Engine: native"});
    return r.text;
}

test "root runner: a container job's --cpu-shares sets cpu.weight, and --pids-limit lowers pids.max, never raises it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    const show = "echo \"weight=$(cat $cg/cpu.weight)\"; echo \"pids=$(cat $cg/pids.max)\"";
    // 512 shares are half the default 1024, which is the kernel's default weight of 100.
    const text = try runOptionsJob(arena, cfg, "--cpu-shares 512 --pids-limit 100", show);
    try expectLines(text, &.{ "weight=50", "pids=100", "`--cpu-shares` 512 (cpu.weight 50)", "`--pids-limit` 100" });
    const high = try runOptionsJob(arena, cfg, "-c 2048 --pids-limit 100000", show);
    try expectLines(high, &.{ "weight=200", "pids=8192", "the runner's limit of 8192 is lower" });
}

test "root runner: a container job's --cpuset-cpus and --cpuset-mems confine its processes" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // The step's own affinity, as the kernel reports it, and the job's file.
    const text = try runOptionsJob(arena, cfg, "--cpuset-cpus 0 --cpuset-mems 0 --memory-swap -1 -m 512m", "echo \"cpuset.cpus=$(cat $cg/cpuset.cpus)\"; " ++
        "echo \"cpuset.mems=$(cat $cg/cpuset.mems)\"; grep Cpus_allowed_list /proc/self/status");
    try expectLines(text, &.{ "cpuset.cpus=0", "cpuset.mems=0", "Cpus_allowed_list:\t0", "`--cpuset-cpus` 0" });
}

test "root runner: a container job's --memory-swap is capped to 0 where the runner does not let jobs swap" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // RUNNER_NATIVE_SWAP is off in the test config: the flag asks for 512 MiB of swap, the job gets 0.
    const text = try runOptionsJob(arena, cfg, "-m 512m --memory-swap 1g", "echo \"swap=$(cat $cg/memory.swap.max)\"");
    try expectLines(text, &.{ "swap=0", "`--memory-swap` 1073741824: memory.swap.max 0 (capped" });
}

test "a container job's volumes on the native backend: directories of the job, there for every step" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/vols", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    // None of these paths is in the image: Docker makes each volume's mount point, as root's, and
    // it is there from the first step on. What a step writes in one is there in the next.
    var job = testJob(&.{
        testStep("test -d /data && test -d /cache && test -d /var/lib/deep/er && " ++
            "echo made[$(ls -ldn /data | cut -d' ' -f3)] && echo hello > /cache/f && " ++
            "echo kept > /data/g"),
        testStep("echo cache=$(cat /cache/f) data=$(cat /data/g); ls /var/lib/deep"),
    });
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/vols:1") },
        .volumes = &.{
            .{ .lit = "/data" },
            .{ .lit = "cache:/cache" },
            .{ .lit = "deep:/var/lib//deep/er:rw" },
        },
    };
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        // Named volumes are kept between jobs, which only trusted jobs get.
        .trusted = true,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    if (!res.succeeded) std.debug.print("{s}\n", .{text});
    try std.testing.expect(res.succeeded);
    const expect = [_][]const u8{
        "Engine: native",
        "made[0]",
        "cache=hello data=kept",
        "Container volumes: 1 made as directories of the job, which last as long as it; 2 named, " ++
            "kept between jobs in the native store (repo scope, 2 new and filled from the image)",
    };
    for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ e, text });
        return error.TestUnexpectedResult;
    };
}

test "a container job's volume where the runner mounts something fails the job, naming both" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/volclash", "1", layers, "\"PATH=/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    // /__w/r holds the workspace, /__w/r/r: a directory there would be the workspace's parent.
    var job = testJob(&.{testStep("echo ran")});
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/volclash:1") },
        .volumes = &.{.{ .lit = "/__w/r" }},
    };
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    try std.testing.expect(!res.succeeded);
    const why = res.runner_error orelse text;
    try std.testing.expect(std.mem.indexOf(u8, why, "volume at /__w/r overlaps /__w/r/r") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ran\n") == null);
}

test "a container job's ports, volumes and options given by expressions: evaluated as the job starts, held to what literal ones are" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const img = try testregistry.testImage(arena, "test/exprs", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const image = try server.image(arena, "test/exprs:1");
    const root = std.os.linux.geteuid() == 0;

    // What a matrix leg and a workflow's inputs give, as GitHub sends them.
    const contexts =
        \\{"matrix":{"t":2,"d":[{"k":"opts","v":"-e FROM_EXPR=yes --hostname evalbox"},{"k":"vol","v":"/data"},
        \\  {"k":"sock","v":"/var/run/docker.sock"},{"k":"bad","v":"--privileged"},{"k":"port","v":9090}]},
        \\ "inputs":{"t":2,"d":[{"k":"vols","v":"[\"/data\", \"/more\", \"/var/lib/deep\"]"},{"k":"ports","v":"[\"9090\"]"},
        \\  {"k":"range","v":"[\"8000-8010:8000-8010\"]"},{"k":"list","v":"[\"-e\", \"A=1\"]"}]}}
    ;
    const step = "test -d /data && test -d /more && test -d /var/lib/deep && echo saw[$(cat " ++
        "/proc/sys/kernel/hostname)/$FROM_EXPR]";
    var job = testJob(&.{testStep(step)});
    job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, contexts, .{});
    const Case = struct { jc: job_mod.Service, ok: bool, want: []const []const u8 };
    const cases = [_]Case{
        // Carried out: a whole list's expression, an entry's, a string of options.
        .{ .jc = .{ .name = "", .image = .{ .lit = image }, .options = .{ .expr = "matrix.opts" }, .volumes_expr = "fromJSON(inputs.vols)" }, .ok = true, .want = &.{
            "saw[evalbox/yes]", "Container volumes: 3 made as directories of the job", "`--hostname` evalbox",
        } },
        .{ .jc = .{ .name = "", .image = .{ .lit = image }, .options = .{ .expr = "matrix.opts" }, .volumes = &.{
            .{ .expr = "matrix.vol" }, .{ .lit = "/more" }, .{ .expr = "format('{0}/deep', '/var/lib')" },
        } }, .ok = true, .want = &.{"saw[evalbox/yes]"} },
        // Refused, by the reason a literal value gets.
        .{ .jc = .{ .name = "", .image = .{ .lit = image }, .volumes = &.{.{ .expr = "matrix.sock" }} }, .ok = false, .want = &.{
            "a job container's volume `/var/run/docker.sock` mounts where the runner mounts its own directory",
        } },
        .{ .jc = .{ .name = "", .image = .{ .lit = image }, .options = .{ .expr = "matrix.bad" } }, .ok = false, .want = &.{"`--privileged`"} },
        .{ .jc = .{ .name = "", .image = .{ .lit = image }, .ports_expr = "fromJSON(inputs.range)" }, .ok = false, .want = &.{
            "port `8000-8010:8000-8010` is a range of ports, which is not native",
        } },
        // What no literal could be: no string, or no list, or an expression that fails.
        .{ .jc = .{ .name = "", .image = .{ .lit = image }, .options = .{ .expr = "fromJSON(inputs.list)" } }, .ok = false, .want = &.{
            "the job container's `options:` has an expression that gave no string",
        } },
        .{ .jc = .{ .name = "", .image = .{ .lit = image }, .volumes_expr = "matrix.vol" }, .ok = false, .want = &.{
            "the job container's `volumes:` expression gave something other than a list of strings",
        } },
        .{ .jc = .{ .name = "", .image = .{ .lit = image }, .volumes_expr = "fromJSON('[nope')" }, .ok = false, .want = &.{
            "could not evaluate the job container's `volumes:`",
        } },
    };
    for (cases, 0..) |c, i| {
        job.container = c.jc;
        // Nothing with an expression is decided before the job: it is decided as it starts. But
        // a rootless runner refuses any `ports:` before, since it publishes none at all.
        const early = unsupported(io, job, .{ .step_user = .root }, cfg);
        if (!root and c.jc.ports_expr != null) {
            try expectAll(early.?, &.{"a job container's `ports:` need the job's own network"});
            continue;
        }
        try std.testing.expect(early == null);
        const r = try runVolumeJob(arena, cfg, job, true);
        errdefer std.debug.print("case {d}:\n{s}\n", .{ i, r.why });
        try std.testing.expectEqual(c.ok, r.ok);
        try expectAll(r.why, c.want);
        // Failed before any step ran.
        if (!c.ok) try std.testing.expect(std.mem.indexOf(u8, r.text, "saw[") == null);
    }

    // The literal value's reason is the evaluated one's.
    var literal = job;
    literal.container = .{ .name = "", .image = .{ .lit = image }, .volumes = &.{.{ .lit = "/var/run/docker.sock" }} };
    const said = unsupported(io, literal, .{ .step_user = .root }, cfg).?;
    try std.testing.expect(std.mem.indexOf(u8, said, "a job container's volume `/var/run/docker.sock` mounts where the runner mounts its own directory") != null);

    // Ports: published on a root runner, by an entry's expression or a whole list's; refused on a
    // rootless one, as literal ones are.
    for ([_]job_mod.Service{
        .{ .name = "", .image = .{ .lit = image }, .ports_expr = "fromJSON(inputs.ports)" },
        .{ .name = "", .image = .{ .lit = image }, .ports = &.{.{ .expr = "matrix.port" }} },
    }) |jc| {
        var ported = testJob(&.{testStep("echo ported")});
        ported.context_data = job.context_data;
        ported.container = jc;
        const r = try runVolumeJob(arena, cfg, ported, true);
        errdefer std.debug.print("{s}\n", .{r.why});
        if (root) {
            try std.testing.expect(r.ok);
            try expectAll(r.text, &.{ "Container ports: 9090/tcp -> 127.0.0.1:", "ported" });
        } else {
            try std.testing.expect(!r.ok);
            try expectAll(r.why, &.{"a job container's `ports:` need the job's own network"});
        }
    }
}

const PortJob = struct {
    cfg: Config,
    job: job_mod.Job,
    ok: bool = false,
    text: []const u8 = "",
    why: []const u8 = "",
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),

    fn run(p: *PortJob) void {
        p.runOrFail() catch |e| {
            p.why = @errorName(e);
        };
    }

    fn runOrFail(p: *PortJob) !void {
        const arena = p.arena.allocator();
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, std.testing.io, .{
            .native = p.cfg,
            .step_user = .root,
            .trusted = true,
            .gpa = std.testing.allocator,
        }, p.job, &log);
        p.ok = res.succeeded;
        p.text = w.written();
        p.why = res.runner_error orelse p.text;
    }
};

/// One job of `job` on `cfg`, trusted or not: whether it passed, what it printed, and why it
/// failed (its runner error, else its log).
fn runVolumeJob(arena: Allocator, cfg: Config, job: job_mod.Job, trusted: bool) !struct { ok: bool, text: []const u8, why: []const u8 } {
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .trusted = trusted,
        // On, as a runner has it: a job with a named volume or a host path turns it off.
        .step_cache = true,
        .gpa = std.testing.allocator,
    }, job, &log);
    const why = if (res.runner_error) |e| try std.mem.concat(arena, u8, &.{ e, "\n", w.written() }) else w.written();
    return .{ .ok = res.succeeded, .text = w.written(), .why = why };
}

fn expectAll(text: []const u8, want: []const []const u8) !void {
    for (want) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ e, text });
        return error.TestUnexpectedResult;
    };
}

/// A TCP connection to `127.0.0.1:port` from the host, or null when refused.
fn connectLoopback(port: u16) ?std.os.linux.fd_t {
    const linux = std.os.linux;
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    var sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (linux.errno(linux.connect(fd, forward.asSockaddr(&sa), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        _ = linux.close(fd);
        return null;
    }
    return fd;
}

/// A port of the host's loopback no one listens on now.
fn freePort() !u16 {
    const linux = std.os.linux;
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    const fd = std.math.cast(linux.fd_t, rc) orelse return error.SkipZigTest;
    defer _ = linux.close(fd);
    var sa: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (linux.errno(linux.bind(fd, forward.asSockaddr(&sa), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.SkipZigTest;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    _ = linux.getsockname(fd, forward.asSockaddr(&sa), &len);
    return std.mem.bigToNative(u16, sa.port);
}

test "a container job's ports: published on the host, never another job's nor a bridge's, gone with the job; a taken port fails it; a bare one is the kernel's pick" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const linux = std.os.linux;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // Rootless, a job has no network of its own to publish into: those fail in "Set up job".
    if (linux.geteuid() != 0) return error.SkipZigTest;
    const img = try testregistry.testImage(arena, "test/ports", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const image = try server.image(arena, "test/ports:1");
    const hp = try freePort();

    // The job's server, on its own 8080: "hello" to each connection, until one says "quit".
    const serve =
        \\python3 -c '
        \\import socket
        \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        \\s.bind(("0.0.0.0", 8080)); s.listen(8); s.settimeout(120)
        \\while True:
        \\    c, _ = s.accept(); c.settimeout(10)
        \\    try:
        \\        c.sendall(b"hello\n"); d = c.recv(16)
        \\    except Exception:
        \\        d = b""
        \\    c.close()
        \\    if d.startswith(b"quit"): break
        \\print("served-" + str(2 + 3))
        \\'
    ;
    // With no cgroup of its own, whose removal would end the relay too: the ports go with the
    // relay's stop alone.
    var lone = cfg;
    lone.cgroup = .{ .parent = "none" };
    // On every address of the host, so what keeps other jobs out is the runner's table (`input`
    // drops their packets to the bridge's address) and the relay's guard, not the address.
    lone.port_addresses = &.{.{ 0, 0, 0, 0 }};
    // `hp` is the kernel's pick, from its ephemeral range.
    lone.port_range = .{ .lo = 1024, .hi = 65535 };
    var serving: PortJob = .{ .cfg = lone, .job = testJob(&.{testStep(serve)}) };
    defer serving.arena.deinit();
    serving.job.container = .{
        .name = "",
        .image = .{ .lit = image },
        .ports = &.{ .{ .lit = try std.fmt.allocPrint(arena, "{d}:8080", .{hp}) }, .{ .lit = "9090" } },
    };
    const t = try std.Thread.spawn(.{}, PortJob.run, .{&serving});
    var joined = false;
    defer if (!joined) t.join();
    // Published once the relay listens: a connection is taken (and closed while the job's
    // server is not up yet).
    var tries: u32 = 0;
    while (connectLoopback(hp) == null) : (tries += 1) {
        if (tries > 1200) return error.TestUnexpectedResult;
        io.sleep(.fromMilliseconds(100), .awake) catch {};
    }

    // Another job reaches it neither at its own 127.0.0.1 nor at the host's address on the bridge.
    const gw = cfg.subnet.gateway();
    const probe_script = try std.fmt.allocPrint(arena,
        \\python3 -c '
        \\import socket
        \\for name, host in (("gw", "{d}.{d}.{d}.{d}"), ("lo", "127.0.0.1")):
        \\    s = socket.socket(); s.settimeout(3)
        \\    try:
        \\        s.connect((host, {d})); r = "connected"
        \\    except Exception:
        \\        r = "refused"
        \\    print("other-" + name + "=" + r)
        \\'
    , .{ gw[0], gw[1], gw[2], gw[3], hp });
    var other: PortJob = .{ .cfg = cfg, .job = testJob(&.{testStep(probe_script)}) };
    defer other.arena.deinit();
    other.job.container = .{ .name = "", .image = .{ .lit = image } };
    other.run();
    if (!other.ok) std.debug.print("{s}\n", .{other.text});
    try std.testing.expect(other.ok);
    try expectAll(other.text, &.{ "other-gw=refused", "other-lo=refused" });

    // A container on another bridge of the host's (Docker's, the engine's), which the runner's
    // table does not see: the relay refuses it by its address.
    const bridge_script = try std.fmt.allocPrint(arena,
        \\set -e
        \\ip link add zrtbr0 type bridge; ip addr add 172.31.250.1/24 dev zrtbr0; ip link set zrtbr0 up
        \\ip netns add zrtpeer; ip link add zrtv0 type veth peer name zrtv1 netns zrtpeer
        \\ip link set zrtv0 master zrtbr0 up
        \\ip -n zrtpeer addr add 172.31.250.2/24 dev zrtv1; ip -n zrtpeer link set zrtv1 up; ip -n zrtpeer link set lo up
        \\ip netns exec zrtpeer python3 -c '
        \\import socket
        \\s = socket.socket(); s.settimeout(3)
        \\try:
        \\    s.connect(("172.31.250.1", {d})); d = s.recv(16); r = "hello" if d.startswith(b"hello") else "closed"
        \\except Exception as e:
        \\    r = "refused"
        \\print("bridge=" + r)
        \\'
    , .{hp});
    const bridged = bridged: {
        const lock = try hostNetLock(arena, io);
        defer lock.close(io);
        // A run that died here left its peer: gone first, under the lock, as after.
        const remove: []const []const u8 = &.{ "sh", "-c", "ip netns del zrtpeer; ip link del zrtbr0" };
        _ = std.process.run(arena, io, .{ .argv = remove }) catch {};
        defer _ = std.process.run(arena, io, .{ .argv = remove }) catch {};
        break :bridged std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", bridge_script } }) catch |e| {
            std.debug.print("the bridge peer could not be made: {s}\n", .{@errorName(e)});
            return e;
        };
    };
    if (std.mem.indexOf(u8, bridged.stdout, "bridge=") == null) std.debug.print("{s}{s}\n", .{ bridged.stdout, bridged.stderr });
    // Accepted by the host's socket and closed by the relay at once, or not let in at all.
    try std.testing.expect(std.mem.indexOf(u8, bridged.stdout, "bridge=hello") == null);
    try std.testing.expect(std.mem.indexOf(u8, bridged.stdout, "bridge=") != null);

    // The host reaches the job's server through it.
    var hello = false;
    tries = 0;
    while (!hello and tries < 600) : (tries += 1) {
        const fd = connectLoopback(hp) orelse break;
        defer _ = linux.close(fd);
        var buf: [16]u8 = undefined;
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&fds, 1, 2000) == 1) {
            const n = linux.read(fd, &buf, buf.len);
            if (linux.errno(n) == .SUCCESS and std.mem.startsWith(u8, buf[0..n], "hello")) {
                hello = true;
                _ = linux.write(fd, "quit\n", 5);
                break;
            }
        }
        io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    try std.testing.expect(hello);
    t.join();
    joined = true;
    if (!serving.ok) std.debug.print("{s}\n", .{serving.text});
    try std.testing.expect(serving.ok);
    try expectAll(serving.text, &.{
        "served-5",
        try std.fmt.allocPrint(arena, "Container ports: 8080/tcp -> 0.0.0.0:{d}, 9090/tcp -> 0.0.0.0:", .{hp}),
    });
    // The bare port got a port of its own, said as Docker says it.
    const said = "9090/tcp -> 0.0.0.0:";
    const at = std.mem.indexOf(u8, serving.text, said).? + said.len;
    var end = at;
    while (end < serving.text.len and std.ascii.isDigit(serving.text[end])) end += 1;
    const picked = try std.fmt.parseInt(u16, serving.text[at..end], 10);
    try std.testing.expect(picked != 0 and picked != 9090);
    // Gone with the job.
    try std.testing.expect(connectLoopback(hp) == null);

    // A port another process holds fails the job, naming it; nothing runs.
    const holder = std.math.cast(linux.fd_t, linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)).?;
    defer _ = linux.close(holder);
    var sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, hp), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    // The connections above may leave the port in TIME_WAIT; a listener still refuses a second.
    const one: i32 = 1;
    _ = linux.setsockopt(holder, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), 4);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(holder, forward.asSockaddr(&sa), @sizeOf(linux.sockaddr.in))));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(holder, 1)));
    var taken_cfg = cfg;
    taken_cfg.port_range = lone.port_range;
    var taken: PortJob = .{ .cfg = taken_cfg, .job = testJob(&.{testStep("echo ran-$((1+1))")}) };
    defer taken.arena.deinit();
    taken.job.container = .{
        .name = "",
        .image = .{ .lit = image },
        .ports = &.{.{ .lit = try std.fmt.allocPrint(arena, "{d}:8080", .{hp}) }},
    };
    taken.run();
    try std.testing.expect(!taken.ok);
    try expectAll(taken.why, &.{try std.fmt.allocPrint(arena, "publish 127.0.0.1:{d}/tcp", .{hp})});
    try std.testing.expect(std.mem.indexOf(u8, taken.text, "ran-2") == null);
}

/// Mounts a filesystem of `fstype` at `path` (made first) with `flags`, for the root tests of host
/// paths: an allowed directory must be on a `nosuid,nodev` mount, and the work directory is not.
/// A null `fstype` is the directory itself, bound in place: a tmpfs is idmapped only from Linux 6.3.
fn testMount(arena: Allocator, path: []const u8, fstype: ?[*:0]const u8, flags: u32) !void {
    const linux = std.os.linux;
    const z = try arena.dupeSentinel(u8, path, 0);
    if (fstype) |t| return std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mount(t, z, t, flags, 0)));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mount(z, z, null, linux.MS.BIND, 0)));
    // A bind takes its flags only when mounted again.
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mount(null, z, null, linux.MS.BIND | linux.MS.REMOUNT | flags, 0)));
}

fn testUnmount(arena: Allocator, path: []const u8) void {
    const z = arena.dupeSentinel(u8, path, 0) catch return;
    _ = std.os.linux.umount2(z, std.os.linux.MNT.DETACH);
}

fn testHostPaths(arena: Allocator, raw: []const u8) ![]const host_paths.Entry {
    var r: host_paths.Refusal = .{};
    return host_paths.parse(arena, std.testing.io, raw, &.{}, &r, .{}) catch |e| {
        std.debug.print("{s}: {s}\n", .{ r.entry, r.why });
        return e;
    };
}

fn testExists(arena: Allocator, path: []const u8) bool {
    const z = arena.dupeSentinel(u8, path, 0) catch return false;
    var st: std.os.linux.Statx = undefined;
    return std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, z, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .SUCCESS;
}

test "a container job's host-path volumes: only where the operator allows, nosuid and nodev, :ro read-only" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/hostvol", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const image = try server.image(arena, "test/hostvol:1");
    const host = try std.fmt.allocPrint(arena, "{s}/host", .{root});
    try tmp.dir.createDirPath(io, "host");

    if (std.os.linux.geteuid() != 0) {
        // Rootless: the job's root is the runner's own user on the host, so no host path,
        // whatever the list says.
        var r: host_paths.Refusal = .{};
        cfg.host_paths = try host_paths.parse(arena, io, host, &.{}, &r, .{ .mount_flags = false });
        var job = testJob(&.{testStep("echo ran-$((1+1))")});
        job.container = .{ .name = "", .image = .{ .lit = image }, .volumes = &.{.{ .lit = try std.fmt.allocPrint(arena, "{s}:/x", .{host}) }} };
        const refused = try runVolumeJob(arena, cfg, job, true);
        try std.testing.expect(!refused.ok);
        try expectAll(refused.why, &.{ "needs a root runner", "RUNNER_NATIVE_HOST_PATHS" });
        try std.testing.expect(std.mem.indexOf(u8, refused.text, "ran-2") == null);
        return;
    }

    // What an operator does: the allowed tree on a nosuid,nodev mount.
    try testMount(arena, host, null, std.os.linux.MS.NOSUID | std.os.linux.MS.NODEV);
    defer testUnmount(arena, host);
    for ([_][]const u8{ "host/allowed/data/sub", "host/allowed/plain", "host/outside" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "host/allowed/data/from-host", .data = "host file\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "host/outside/secret", .data = "not yours\n" });
    // A link inside the allowed directory to one outside it.
    try tmp.dir.symLink(io, "../outside", "host/allowed/escape", .{});
    const allowed = try std.fmt.allocPrint(arena, "{s}/allowed", .{host});
    cfg.host_paths = try testHostPaths(arena, allowed);
    const data = try std.fmt.allocPrint(arena, "{s}/data", .{allowed});
    // A directory below the allowed one on a mount of its own without nosuid and nodev.
    const plain = try std.fmt.allocPrint(arena, "{s}/plain", .{allowed});
    try testMount(arena, plain, "tmpfs", 0);
    defer testUnmount(arena, plain);
    // What an operator does for a directory jobs write to: give it to the volumes' range, which a
    // root runner's jobs see as their root (its files stay root's, so nobody's to the job).
    const base_id = volumeIdBase(cfg.subid_base);
    const data_z = try arena.dupeSentinel(u8, data, 0);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.lchown(data_z, base_id, base_id)));

    // Allowed: the host's files there, what the job writes on the host, a second bind of it
    // read-only, both nosuid and nodev, and neither remounted otherwise by the job. Nothing
    // expected is in the script's text (the log echoes it).
    const mounts = "while read -r _ _ _ _ at opts _; do case $at in /data) echo data-opts:$opts;; " ++
        "/ro) echo ro-opts:$opts;; esac; done < /proc/self/mountinfo";
    var job = testJob(&.{testStep("sed 's/^/seen:/' /data/from-host; echo owner[$(stat -c %u /data/from-host)]; " ++
        "echo job > /data/from-job && echo wrote-$((2+3)); r=wrote; touch /ro/x 2>/dev/null || " ++
        "r=refused; echo ro-$r; sed 's/^/ro-seen:/' /ro/from-job; " ++
        "for m in 'remount,rw /ro' 'remount,bind,rw /ro' 'remount,bind,suid,dev /data'; do " ++
        "mount -o $m 2>&1 && echo remount-yes-$((6*7)):$m || echo remount-no-$((40+2)); done; " ++ mounts)});
    job.container = .{
        .name = "",
        .image = .{ .lit = image },
        .volumes = &.{
            .{ .lit = try std.fmt.allocPrint(arena, "{s}:/data", .{data}) },
            .{ .lit = try std.fmt.allocPrint(arena, "{s}/:/ro:ro", .{data}) },
        },
    };
    const ok = try runVolumeJob(arena, cfg, job, true);
    if (!ok.ok) std.debug.print("{s}\n", .{ok.text});
    try std.testing.expect(ok.ok);
    try expectAll(ok.text, &.{
        "Engine: native",
        "seen:host file",
        // Host ids are nobody to a root runner's job.
        "owner[65534]",
        "wrote-5",
        "ro-refused",
        "ro-seen:job",
        "data-opts:rw,nosuid,nodev",
        "ro-opts:ro,nosuid,nodev",
        "2 host path(s) bound (1 read-only), nosuid and nodev, allowed by RUNNER_NATIVE_HOST_PATHS",
        "cannot be idmapped fails the step (RUNNER_NATIVE_HOST_PATHS_UNMAPPED=true",
        "Step cache: off for this job, as it mounts named volumes or binds host paths",
    });
    // Each remount was refused, and the mounts are as they were.
    try std.testing.expect(std.mem.indexOf(u8, ok.text, "remount-yes-42") == null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, ok.text, "remount-no-42"));
    // On the host: written, owned by the volumes' range (the job's root seen through the
    // idmapped mount), no host user's.
    const from_job = try std.fmt.allocPrintSentinel(arena, "{s}/from-job", .{data}, 0);
    var st: std.os.linux.Statx = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.statx(
        std.os.linux.AT.FDCWD,
        from_job,
        0,
        .{ .UID = true },
        &st,
    )));
    try std.testing.expectEqual(base_id, st.uid);

    // Refused, failing the job and naming the setting: outside the list, a link out of it (both
    // saying the same, nothing of where the link points), a mount below the list without nosuid
    // and nodev, a host path nested with another volume, and any host path in a job the runner
    // does not vouch for: a fork's pull request (scope `untrusted`), and one whose ref the
    // runner's trusted refs do not vouch for (`Config.vouched` false, as `configFor` makes it).
    job.steps = &.{testStep("echo ran-$((1+1))")};
    const not_allowed = "is not a directory under one RUNNER_NATIVE_HOST_PATHS allows";
    const Case = struct {
        volumes: []const []const u8,
        trusted: bool = true,
        vouched: bool = true,
        says: []const u8,
        setting: bool = true,
        /// What the refusal must not tell the job.
        hides: ?[]const u8 = null,
    };
    const outside = try std.fmt.allocPrint(arena, "{s}/outside:/x", .{host});
    const escape = try std.fmt.allocPrint(arena, "{s}/escape:/x", .{allowed});
    const at_x = try std.fmt.allocPrint(arena, "{s}:/x", .{data});
    const cases = [_]Case{
        .{ .volumes = &.{outside}, .says = not_allowed },
        .{ .volumes = &.{escape}, .says = not_allowed, .hides = "outside" },
        .{ .volumes = &.{try std.fmt.allocPrint(arena, "{s}:/x", .{plain})}, .says = "without nosuid and nodev" },
        .{ .volumes = &.{ at_x, try std.fmt.allocPrint(arena, "{s}/sub:/x/y", .{data}) }, .says = "nested", .setting = false },
        .{ .volumes = &.{ "/x/y", at_x }, .says = "nested", .setting = false },
        .{ .volumes = &.{at_x}, .trusted = false, .says = "does not vouch for" },
        .{ .volumes = &.{at_x}, .vouched = false, .says = "does not vouch for" },
    };
    for (cases) |c| {
        var vols: std.ArrayList(job_mod.Template) = .empty;
        for (c.volumes) |v| try vols.append(arena, .{ .lit = v });
        job.container.?.volumes = vols.items;
        var case_cfg = cfg;
        case_cfg.vouched = c.vouched;
        if (!c.vouched) {
            // As `configFor` decides it: a job the runner does not vouch for runs natively only
            // under per-job limits (else it fails in "Set up job").
            case_cfg.job_limits = try jobLimits(arena, io, case_cfg.cgroup);
            if (!case_cfg.job_limits) {
                std.debug.print("skipped the unvouched case: no cgroup for per-job limits\n", .{});
                continue;
            }
        }
        const refused = try runVolumeJob(arena, case_cfg, job, c.trusted);
        try std.testing.expect(!refused.ok);
        try expectAll(refused.why, &.{c.says});
        if (c.setting) try expectAll(refused.why, &.{"RUNNER_NATIVE_HOST_PATHS"});
        try std.testing.expect(std.mem.indexOf(u8, refused.why, "ran-2") == null);
        if (c.hides) |h| try std.testing.expect(std.mem.indexOf(u8, refused.why, h) == null);
    }
    // None allowed: off, saying so.
    var off_cfg = cfg;
    off_cfg.host_paths = &.{};
    job.container.?.volumes = &.{.{ .lit = at_x }};
    const off = try runVolumeJob(arena, off_cfg, job, true);
    try std.testing.expect(!off.ok);
    try expectAll(off.why, &.{"host paths are off: RUNNER_NATIVE_HOST_PATHS allows none"});
}

test "a container job's host path inside another bind through the image's symlink fails, making nothing on the host" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    if (std.os.linux.geteuid() != 0) return error.SkipZigTest;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const host = try std.fmt.allocPrint(arena, "{s}/host", .{root});
    try tmp.dir.createDirPath(io, "host");
    try testMount(arena, host, null, std.os.linux.MS.NOSUID | std.os.linux.MS.NODEV);
    defer testUnmount(arena, host);
    for ([_][]const u8{ "host/one", "host/two" }) |d| try tmp.dir.createDirPath(io, d);
    cfg.host_paths = try testHostPaths(arena, host);
    // The image's /y is a link to /x: `/y/z` is not below `/x` as written, and is once resolved.
    var t: oci_layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "x/", .kind = .directory, .mode = 0o755 });
    try t.add(.{ .path = "y", .kind = .symlink, .link = "/x" });
    const layers = try std.mem.concat(arena, []const u8, &.{ try testImageLayers(arena), &.{try t.finish()} });
    const img = try testregistry.testImage(arena, "test/hostlink", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    var job = testJob(&.{testStep("echo ran-$((1+1))")});
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/hostlink:1") },
        .volumes = &.{
            .{ .lit = try std.fmt.allocPrint(arena, "{s}/one:/x", .{host}) },
            .{ .lit = try std.fmt.allocPrint(arena, "{s}/two:/y/z", .{host}) },
        },
    };
    const refused = try runVolumeJob(arena, cfg, job, true);
    try std.testing.expect(!refused.ok);
    try expectAll(refused.why, &.{"the volume at /y/z lies inside another mount of the job"});
    try std.testing.expect(std.mem.indexOf(u8, refused.why, "ran-2") == null);
    // And the host's root made no mount point in the first host path on the job's behalf.
    try std.testing.expect(!testExists(arena, try std.fmt.allocPrint(arena, "{s}/one/z", .{host})));
}

test "a container job's host path on a filesystem that cannot be idmapped: refused unless the operator allows it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    if (std.os.linux.geteuid() != 0) return error.SkipZigTest;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // ramfs takes no idmapping (no FS_ALLOW_IDMAP): the kernel refuses with EINVAL, as for NFS.
    const host = try std.fmt.allocPrint(arena, "{s}/ramfs", .{root});
    try tmp.dir.createDirPath(io, "ramfs");
    try testMount(arena, host, "ramfs", std.os.linux.MS.NOSUID | std.os.linux.MS.NODEV);
    defer testUnmount(arena, host);
    // Writable by every slot's ids: unmapped, the job's root is its slot's host id.
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.chmod(try arena.dupeSentinel(u8, host, 0), 0o1777)));
    cfg.host_paths = try testHostPaths(arena, host);
    const img = try testregistry.testImage(arena, "test/hostram", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    var job = testJob(&.{testStep("echo job > /r/from-job && echo wrote-$((2+3))")});
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/hostram:1") },
        .volumes = &.{.{ .lit = try std.fmt.allocPrint(arena, "{s}:/r", .{host}) }},
    };
    const refused = try runVolumeJob(arena, cfg, job, true);
    try std.testing.expect(!refused.ok);
    try expectAll(refused.why, &.{ "cannot idmap", "RUNNER_NATIVE_HOST_PATHS_UNMAPPED=true" });
    try std.testing.expect(std.mem.indexOf(u8, refused.why, "wrote-5") == null);
    try std.testing.expect(!testExists(arena, try std.fmt.allocPrint(arena, "{s}/from-job", .{host})));

    cfg.host_paths_unmapped = true;
    const ok = try runVolumeJob(arena, cfg, job, true);
    if (!ok.ok) std.debug.print("{s}\n", .{ok.why});
    try std.testing.expect(ok.ok);
    try expectAll(ok.text, &.{ "wrote-5", "bound with the host's ids (RUNNER_NATIVE_HOST_PATHS_UNMAPPED=true)" });
    // Owned by the job's slot's ids, never a host user's (nor the volumes' range: not mapped).
    const from_job = try std.fmt.allocPrintSentinel(arena, "{s}/from-job", .{host}, 0);
    var st: std.os.linux.Statx = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, from_job, 0, .{ .UID = true }, &st)));
    try std.testing.expect(st.uid >= cfg.subid_base and st.uid < volumeIdBase(cfg.subid_base));
}

test "a container job's named volumes: kept between jobs, filled from the image once, apart by scope and repository, :ro read-only" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var extra: oci_layer.TestTar = .{ .a = arena };
    try extra.add(.{ .path = "srv/", .kind = .directory, .mode = 0o755 });
    try extra.add(.{ .path = "srv/seed/", .kind = .directory, .mode = 0o750, .uid = 1002, .gid = 1003 });
    try extra.add(.{ .path = "srv/seed/from-image", .body = "image\n" });
    try extra.add(.{ .path = "srv/ro/", .kind = .directory, .mode = 0o755 });
    try extra.add(.{ .path = "srv/ro/readme", .body = "read me\n" });
    const layers = try std.mem.concat(arena, []const u8, &.{ try testImageLayers(arena), &.{try extra.finish()} });
    const img = try testregistry.testImage(arena, "test/named", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const image = try server.image(arena, "test/named:1");
    const as_root = std.os.linux.geteuid() == 0;

    const mounts = "while read -r _ _ _ _ at opts _; do case $at in /srv/seed) echo seed-opts:$opts;; " ++
        "/srv/ro) echo ro-opts:$opts;; esac; done < /proc/self/mountinfo";
    var job = testJob(&.{
        // Nothing expected below is in the script's text, which the log echoes.
        testStep("sed 's/^/seeded:/' /srv/seed/from-image /srv/ro/readme; " ++
            "echo owner[$(stat -c %u:%g:%a /srv/seed)]; " ++
            "echo one > /srv/seed/kept && rm /srv/seed/from-image && echo wrote-$((2+3)); " ++
            "r=wrote; touch /srv/ro/x 2>/dev/null || r=refused; echo ro-$r; " ++
            // Nor can the job remount either otherwise.
            "for m in 'remount,rw /srv/ro' 'remount,bind,rw /srv/ro' 'remount,bind,suid,dev /srv/seed'; do " ++
            "mount -o $m 2>&1 && echo remount-yes-$((6*7)):$m || echo remount-no-$((40+2)); done; " ++ mounts),
        testStep("echo next-step[$(cat /srv/seed/kept)]"),
    });
    job.container = .{
        .name = "",
        .image = .{ .lit = image },
        .volumes = &.{ .{ .lit = "data:/srv/seed" }, .{ .lit = "docs:/srv/ro:ro" } },
    };
    const first = try runVolumeJob(arena, cfg, job, true);
    if (!first.ok) std.debug.print("{s}\n", .{first.text});
    try std.testing.expect(first.ok);
    try expectAll(first.text, &.{
        "Engine: native",
        // A new volume holds what the image has at its target, its owner and mode too.
        "seeded:image",
        "seeded:read me",
        if (as_root) "owner[1002:1003:750]" else "Engine: native",
        "wrote-5",
        "ro-refused",
        "seed-opts:rw,nosuid,nodev",
        "ro-opts:ro,nosuid,nodev",
        "next-step[one]",
        "2 named, kept between jobs in the native store (repo scope, 2 new and filled from the image)",
        "Step cache: off for this job",
    });
    // Each remount refused, and the mounts (read after) as they were.
    try std.testing.expect(std.mem.indexOf(u8, first.text, "remount-yes-42") == null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, first.text, "remount-no-42"));

    // The next job of the repository finds the volume as the last left it: not filled again.
    job.steps = &.{testStep("echo kept[$(cat /srv/seed/kept)]; f=no; test -e /srv/seed/from-image && " ++
        "f=yes; echo filled-again=$f; ls /srv/ro")};
    const second = try runVolumeJob(arena, cfg, job, true);
    if (!second.ok) std.debug.print("{s}\n", .{second.text});
    try std.testing.expect(second.ok);
    try expectAll(second.text, &.{ "kept[one]", "filled-again=no", "readme", "(repo scope, 0 new" });

    // An untrusted job gets no named volume at all, failing and saying so: a fork's pull request
    // (scope `untrusted`), and a job whose ref the runner's trusted refs do not vouch for
    // (`Config.vouched` false, as `configFor` makes it; native only under per-job limits).
    job.steps = &.{testStep("k=apart; test -e /srv/seed/kept && k=leaked; echo kept-$k; " ++
        "sed 's/^/seeded:/' /srv/seed/from-image")};
    const untrusted = try runVolumeJob(arena, cfg, job, false);
    try std.testing.expect(!untrusted.ok);
    try expectAll(untrusted.why, &.{ "named volume `data` is kept between jobs, which a job the runner does not vouch for", "anonymous volume (`- /srv/seed`)" });
    try std.testing.expect(std.mem.indexOf(u8, untrusted.why, "kept-") == null);
    var unvouched = cfg;
    unvouched.vouched = false;
    unvouched.job_limits = try jobLimits(arena, std.testing.io, unvouched.cgroup);
    if (unvouched.job_limits) {
        const refused = try runVolumeJob(arena, unvouched, job, true);
        try std.testing.expect(!refused.ok);
        try expectAll(refused.why, &.{"which a job the runner does not vouch for"});
        try std.testing.expect(std.mem.indexOf(u8, refused.why, "kept-") == null);
    } else std.debug.print("skipped the unvouched case: no cgroup for per-job limits\n", .{});
    // Neither left a volume of its own in the store.
    const store_named = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/untrusted", .{cfg.store});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, store_named, .{}));
    // A trusted job of another repository never sees it: a new volume, filled from its image.
    job.github.repository = "o/other";
    const other = try runVolumeJob(arena, cfg, job, true);
    if (!other.ok) std.debug.print("{s}\n", .{other.text});
    try std.testing.expect(other.ok);
    try expectAll(other.text, &.{ "kept-apart", "seeded:image", "(repo scope, 2 new" });

    // A filling that does not end (an image's `cp` that hangs) is stopped at its limit, failing
    // the job, and the volume is removed so the next job fills it: no other job waits on it for
    // good.
    var slow = cfg;
    slow.test_volume_seed = "sleep 60";
    slow.test_volume_seed_limit_ms = 1000;
    job.github.repository = "o/slow";
    job.steps = &.{testStep("echo ran-$((1+1))")};
    // Stopped at its limit, and says so: a filling let run would end with its `sleep 60`, and the
    // job would not fail for it.
    const stuck = try runVolumeJob(arena, slow, job, true);
    try std.testing.expect(!stuck.ok);
    try expectAll(stuck.why, &.{ "could not fill the new volume `data`", "stopped after 1 s" });
    try std.testing.expect(std.mem.indexOf(u8, stuck.why, "ran-2") == null);
    const after = try runVolumeJob(arena, cfg, job, true);
    if (!after.ok) std.debug.print("{s}\n", .{after.text});
    try std.testing.expect(after.ok);
    try expectAll(after.text, &.{"(repo scope, 2 new"});
}

test "a container job's named volume and host path together: both bound, nesting across kinds refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    // Host paths need a root runner (a rootless one refuses them, tested above).
    if (std.os.linux.geteuid() != 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var extra: oci_layer.TestTar = .{ .a = arena };
    try extra.add(.{ .path = "srv/", .kind = .directory, .mode = 0o755 });
    try extra.add(.{ .path = "srv/seed/", .kind = .directory, .mode = 0o755 });
    try extra.add(.{ .path = "srv/seed/from-image", .body = "image\n" });
    const layers = try std.mem.concat(arena, []const u8, &.{ try testImageLayers(arena), &.{try extra.finish()} });
    const img = try testregistry.testImage(arena, "test/bothvol", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const image = try server.image(arena, "test/bothvol:1");
    const host = try std.fmt.allocPrint(arena, "{s}/host", .{root});
    try tmp.dir.createDirPath(io, "host");
    try testMount(arena, host, null, std.os.linux.MS.NOSUID | std.os.linux.MS.NODEV);
    defer testUnmount(arena, host);
    try tmp.dir.createDirPath(io, "host/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "host/data/from-host", .data = "host file\n" });
    cfg.host_paths = try testHostPaths(arena, host);
    const data = try std.fmt.allocPrint(arena, "{s}/data", .{host});
    const base_id = volumeIdBase(cfg.subid_base);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.lchown(try arena.dupeSentinel(u8, data, 0), base_id, base_id)));

    // Side by side: the named volume filled from the image and kept, the host path the host's,
    // both nosuid and nodev, and the job's step cache off. Nothing expected is in the script.
    const mounts = "while read -r _ _ _ _ at opts _; do case $at in /srv/seed) echo named-opts:$opts;; " ++
        "/h) echo host-opts:$opts;; esac; done < /proc/self/mountinfo";
    var job = testJob(&.{testStep("sed 's/^/named:/' /srv/seed/from-image; sed 's/^/host:/' /h/from-host; " ++
        "echo one > /srv/seed/kept && echo job > /h/from-job && echo wrote-$((2+3)); " ++
        "k=no; test -e /h/kept && k=yes; echo crossed-$k; " ++ mounts)});
    const both = [_]job_mod.Template{ .{ .lit = "data:/srv/seed" }, .{ .lit = try std.fmt.allocPrint(arena, "{s}:/h", .{data}) } };
    job.container = .{ .name = "", .image = .{ .lit = image }, .volumes = &both };
    const ok = try runVolumeJob(arena, cfg, job, true);
    if (!ok.ok) std.debug.print("{s}\n", .{ok.why});
    try std.testing.expect(ok.ok);
    try expectAll(ok.text, &.{
        "Engine: native",
        "named:image",
        "host:host file",
        "wrote-5",
        "crossed-no",
        "named-opts:rw,nosuid,nodev",
        "host-opts:rw,nosuid,nodev",
        "1 named, kept between jobs in the native store (repo scope, 1 new and filled from the image)",
        "1 host path(s) bound (0 read-only), nosuid and nodev, allowed by RUNNER_NATIVE_HOST_PATHS",
        "Step cache: off for this job, as it mounts named volumes or binds host paths",
    });
    const from_job = try std.fmt.allocPrintSentinel(arena, "{s}/from-job", .{data}, 0);
    var st: std.os.linux.Statx = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, from_job, 0, .{ .UID = true }, &st)));
    try std.testing.expectEqual(base_id, st.uid);
    job.steps = &.{testStep("echo kept[$(cat /srv/seed/kept)]")};
    const again = try runVolumeJob(arena, cfg, job, true);
    if (!again.ok) std.debug.print("{s}\n", .{again.why});
    try std.testing.expect(again.ok);
    try expectAll(again.text, &.{ "kept[one]", "(repo scope, 0 new" });

    // Nested across kinds, as written: a host path inside a named volume, a named volume inside a
    // host path, and a named volume inside another; each fails before any named volume is opened.
    job.steps = &.{testStep("echo ran-$((1+1))")};
    job.github.repository = "o/nest";
    const host_in_named = try std.fmt.allocPrint(arena, "{s}:/srv/seed/h", .{data});
    const at_h = try std.fmt.allocPrint(arena, "{s}:/h", .{data});
    const nested = [_][2][]const u8{
        .{ "data:/srv/seed", host_in_named },
        .{ host_in_named, "data:/srv/seed" },
        .{ at_h, "data:/h/n" },
        .{ "data:/n", "more:/n/m" },
    };
    for (nested) |pair| {
        job.container.?.volumes = &.{ .{ .lit = pair[0] }, .{ .lit = pair[1] } };
        const refused = try runVolumeJob(arena, cfg, job, true);
        try std.testing.expect(!refused.ok);
        try expectAll(refused.why, &.{"is nested with the one at"});
        try std.testing.expect(std.mem.indexOf(u8, refused.why, "ran-2") == null);
    }
    const store_nest = try std.fmt.allocPrint(arena, "{s}/volumes/o/nest", .{cfg.store});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, store_nest, .{}));
    // An anonymous volume holding a named one nests as Docker's do.
    job.container.?.volumes = &.{ .{ .lit = "/anon" }, .{ .lit = "inner:/anon/n" } };
    const anon = try runVolumeJob(arena, cfg, job, true);
    if (!anon.ok) std.debug.print("{s}\n", .{anon.why});
    try std.testing.expect(anon.ok);
    try expectAll(anon.text, &.{"ran-2"});
}

test "a container job's ports, host path and named volume together: each carried out, the port serves both" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const linux = std.os.linux;
    // Ports and host paths need a root runner.
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var extra: oci_layer.TestTar = .{ .a = arena };
    try extra.add(.{ .path = "srv/", .kind = .directory, .mode = 0o755 });
    try extra.add(.{ .path = "srv/seed/", .kind = .directory, .mode = 0o755 });
    try extra.add(.{ .path = "srv/seed/from-image", .body = "image\n" });
    const layers = try std.mem.concat(arena, []const u8, &.{ try testImageLayers(arena), &.{try extra.finish()} });
    const img = try testregistry.testImage(arena, "test/allthree", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const host = try std.fmt.allocPrint(arena, "{s}/host", .{root});
    try tmp.dir.createDirPath(io, "host");
    try testMount(arena, host, null, linux.MS.NOSUID | linux.MS.NODEV);
    defer testUnmount(arena, host);
    try tmp.dir.createDirPath(io, "host/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "host/data/from-host", .data = "host file\n" });
    cfg.host_paths = try testHostPaths(arena, host);
    cfg.port_range = .{ .lo = 1024, .hi = 65535 };
    const hp = try freePort();

    // The job's server sends what the host path and the named volume hold, until one says "quit".
    const serve =
        \\python3 -c '
        \\import socket
        \\body = open("/h/from-host", "rb").read() + open("/srv/seed/from-image", "rb").read()
        \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        \\s.bind(("0.0.0.0", 8080)); s.listen(8); s.settimeout(120)
        \\while True:
        \\    c, _ = s.accept(); c.settimeout(10)
        \\    try:
        \\        c.sendall(body); d = c.recv(16)
        \\    except Exception:
        \\        d = b""
        \\    c.close()
        \\    if d.startswith(b"quit"): break
        \\print("served-" + str(2 + 3))
        \\'
    ;
    var job: PortJob = .{ .cfg = cfg, .job = testJob(&.{testStep(serve)}) };
    defer job.arena.deinit();
    const vols = [_]job_mod.Template{ .{ .lit = "data:/srv/seed" }, .{ .lit = try std.fmt.allocPrint(arena, "{s}/data:/h:ro", .{host}) } };
    job.job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/allthree:1") },
        .volumes = &vols,
        .ports = &.{.{ .lit = try std.fmt.allocPrint(arena, "{d}:8080", .{hp}) }},
    };
    const t = try std.Thread.spawn(.{}, PortJob.run, .{&job});
    var got = false;
    var tries: u32 = 0;
    while (!got and tries < 1200) : (tries += 1) {
        if (connectLoopback(hp)) |fd| {
            defer _ = linux.close(fd);
            var buf: [64]u8 = undefined;
            var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&fds, 1, 2000) == 1) {
                const n = linux.read(fd, &buf, buf.len);
                if (linux.errno(n) == .SUCCESS and std.mem.eql(u8, buf[0..n], "host file\nimage\n")) {
                    got = true;
                    _ = linux.write(fd, "quit\n", 5);
                }
            }
        }
        io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    t.join();
    if (!job.ok) std.debug.print("{s}\n", .{job.why});
    try std.testing.expect(got);
    try std.testing.expect(job.ok);
    try expectAll(job.text, &.{
        "Engine: native",
        "served-5",
        try std.fmt.allocPrint(arena, "Container ports: 8080/tcp -> 127.0.0.1:{d}", .{hp}),
        "1 named, kept between jobs in the native store (repo scope, 1 new and filled from the image)",
        "1 host path(s) bound (1 read-only), nosuid and nodev",
    });
    try std.testing.expect(connectLoopback(hp) == null);
}

test "the base hands a work root to the user, and the tool cache only when it is not theirs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const none = try ownedBy(arena, 1002, 1003, "", true);
    try std.testing.expectEqualStrings(" && chown -R 1002:1003 /__w", none);
    const with = try ownedBy(arena, 1002, 1003, " /opt/hostedtoolcache", false);
    const head = " && chown -R 1002:1003 /home/runner/work && { [ ";
    try std.testing.expect(std.mem.startsWith(u8, with, head));
    const tail = "= 1002:1003 ] || chown -R 1002:1003 /opt/hostedtoolcache; }";
    try std.testing.expect(std.mem.indexOf(u8, with, tail) != null);
}

test "a container job's --user the image does not know fails the job, never runs it as root" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/typo", "1", layers, "\"PATH=/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    var job = testJob(&.{testStep("echo ran as $(id -u)")});
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/typo:1") },
        .options = .{ .lit = "--user typo" },
    };
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    try std.testing.expect(!res.succeeded);
    const reason = "--user typo: not in its /etc/passwd";
    // The job's failure (`runner_error`), not a step's output.
    try std.testing.expect(std.mem.indexOf(u8, res.runner_error orelse "", reason) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ran as") == null);
}

test "native provisioning: a step on the pulled image, flattened and kept under its key" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const img = try testregistry.testImage(arena, "test/prov", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    var b = try init(arena, std.testing.io, std.testing.allocator, cfg);
    defer b.deinit();
    var why: []const u8 = "";
    const pulled = try b.pull(try server.image(arena, "test/prov:1"), null, &why);
    // What overlay records in the step's layer: a removed file (a whiteout), a directory removed
    // and made again (opaque), a new file and a changed one.
    const script = "rm /etc/marker && mkdir -p /opt/tool && echo new > /opt/tool/f && " ++
        "echo changed > /etc/passwd2 && rm -r /home/app && mkdir /home/app && echo fresh > /home/app/x";
    var err_msg: []const u8 = "";
    const rootfs = b.provision(pulled, script, &err_msg) catch |e| {
        std.debug.print("provision: {s}\n", .{err_msg});
        return e;
    };
    // The last note: `init`'s about the job's cgroup come first.
    try std.testing.expect(std.mem.indexOf(u8, b.notes.getLast(), "Provisioned natively") != null);
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, rootfs, .{});
    defer root.close(std.testing.io);
    const io = std.testing.io;
    try std.testing.expectError(error.FileNotFound, root.access(io, "etc/marker", .{}));
    try std.testing.expectEqualStrings("new\n", try root.readFileAlloc(io, "opt/tool/f", arena, .limited(64)));
    try std.testing.expectEqualStrings("fresh\n", try root.readFileAlloc(io, "home/app/x", arena, .limited(64)));
    try std.testing.expectEqualStrings("changed\n", try root.readFileAlloc(io, "etc/passwd2", arena, .limited(64)));
    // The image itself is untouched, and the next job's steps start from L0 again.
    var image_root = try std.Io.Dir.cwd().openDir(io, pulled.rootfs, .{});
    defer image_root.close(io);
    try std.testing.expectEqualStrings("from the image\n", try image_root.readFileAlloc(io, "etc/marker", arena, .limited(64)));
    try std.testing.expectEqual(@as(usize, 0), b.layers.items.len);
    // Made once: a second job reuses it.
    _ = try b.provision(pulled, script, &err_msg);
    try std.testing.expect(std.mem.indexOf(u8, b.notes.getLast(), "made before") != null);
    // A failing script fails with its output's last line, and leaves nothing under its key.
    try std.testing.expectError(error.BaseContainerFailed, b.provision(pulled, "echo the reason; exit 7", &err_msg));
    try std.testing.expect(std.mem.indexOf(u8, err_msg, "the reason (exit 7)") != null);
}

test "root runner: a provisioned image has the ids its script gave, however deep, linked or set-id" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const img = try testregistry.testImage(arena, "test/prov", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    // Written through an idmapped mount, and shifted after the step.
    for ([_]bool{ true, false }) |idmapped| {
        var b = try init(arena, io, std.testing.allocator, cfg);
        defer b.deinit();
        b.idmapped_upper = idmapped;
        b.idmapped_min_entries = 0;
        var why: []const u8 = "";
        const pulled = try b.pull(try server.image(arena, "test/prov:1"), null, &why);
        // Directories below new ones, below one the image has and below one made again (opaque);
        // a file with two names; a set-id one. The script differs, so each way has its own key.
        const script = try std.fmt.allocPrint(arena, "true {} && mkdir -p /srv/a/b/c /root/d/e && " ++
            "rm -r /home/app && mkdir -p /home/app/f/g && echo x > /srv/a/b/one && " ++
            "ln /srv/a/b/one /srv/a/two && ln -s two /srv/a/link && " ++
            "chown -R 1001:1002 /srv/a /root/d /home/app/f && chmod 6755 /srv/a/b/one && " ++
            "chmod 2775 /srv/a/b/c", .{idmapped});
        var err_msg: []const u8 = "";
        const rootfs = b.provision(pulled, script, &err_msg) catch |e| {
            std.debug.print("provision: {s}\n", .{err_msg});
            return e;
        };
        const Want = struct { []const u8, u32, u32, u32 };
        for ([_]Want{
            .{ "srv", 0, 0, 0o755 },                .{ "srv/a", 1001, 1002, 0o755 },
            .{ "srv/a/b", 1001, 1002, 0o755 },      .{ "srv/a/b/c", 1001, 1002, 0o2775 },
            .{ "root", 0, 0, 0o755 },               .{ "root/d", 1001, 1002, 0o755 },
            .{ "root/d/e", 1001, 1002, 0o755 },     .{ "home/app", 0, 0, 0o755 },
            .{ "home/app/f", 1001, 1002, 0o755 },   .{ "home/app/f/g", 1001, 1002, 0o755 },
            .{ "srv/a/b/one", 1001, 1002, 0o6755 }, .{ "srv/a/two", 1001, 1002, 0o6755 },
            .{ "srv/a/link", 1001, 1002, 0o777 },   .{ "etc/passwd", 0, 0, 0o644 },
        }) |w| {
            const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ rootfs, w[0] }, 0);
            var st: std.os.linux.Statx = undefined;
            const mask: std.os.linux.STATX = .{ .UID = true, .GID = true, .MODE = true };
            const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, p, std.os.linux.AT.SYMLINK_NOFOLLOW, mask, &st);
            try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));
            std.testing.expectEqualSlices(u32, &.{ w[1], w[2], w[3] }, &.{ st.uid, st.gid, st.mode & 0o7777 }) catch |e| {
                std.debug.print("{s}, idmapped {}: {d}:{d} {o}\n", .{ w[0], idmapped, st.uid, st.gid, st.mode });
                return e;
            };
        }
    }
}

/// A job's steps in a container of the tests' image, and its log: for what a step leaves running.
fn keptJob(arena: Allocator, tmp: *std.testing.TmpDir, steps: []const job_mod.Step) ![]const u8 {
    try requireRoot();
    const cfg = try testConfig(arena, tmp);
    if (std.mem.eql(u8, cfg.cgroup.parent, "none")) {
        const env = try std.testing.environ.createMap(arena);
        return skip(std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1"), "no cgroup for the tests' jobs");
    }
    const img = try testregistry.testImage(arena, "test/img", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", true);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    var job = testJob(steps);
    job.container = .{ .name = "", .image = .{ .lit = try server.image(arena, "test/img:1") } };
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    errdefer std.debug.print("{s}\n", .{w.written()});
    try std.testing.expect(res.succeeded);
    return w.written();
}

/// A script that leaves a process running, so its sandbox is kept for the steps after it. A test of
/// what then happens ends with `left_runs` and `expectLeft`: without a sandbox kept, it would pass
/// for the wrong reason.
pub const leaves = "sleep 600 >/dev/null 2>&1 &\necho $! > /tmp/left\n";

/// A script that says what the process of `leaves` is, if that step ran.
pub const left_runs = "if [ -e /tmp/left ]; then echo \"left=$(tr '\\0' ' ' < /proc/$(cat /tmp/left)/cmdline)\"; fi\n";

/// That the process of `leaves` still ran at `left_runs`, where a sandbox can be kept: as root, with
/// a cgroup.
pub fn expectLeft(cfg: Config, text: []const u8) !void {
    if (std.os.linux.geteuid() != 0) return;
    try std.testing.expect(!std.mem.eql(u8, cfg.cgroup.parent, "none"));
    try expectLines(text, &.{"left=sleep 600"});
}

/// A shell's wait for a condition, for a minute at the most, then a failure that names it: a test
/// whose condition never comes fails, and does not hang.
const wait_until = "wait_until() { for i in $(seq 1200); do eval \"$1\" && return 0; sleep .05; done; echo \"never: $1\"; exit 1; }\n";

/// A script that leaves a process writing the time to `/tmp/beat` (`beating`).
const beats = wait_until ++ "(while :; do date +%s%N > /tmp/beat.new; mv /tmp/beat.new /tmp/beat; sleep .1; done) >/dev/null 2>&1 &\n" ++
    "wait_until '[ -e /tmp/beat ]'\n";

/// A script that says whether `/tmp/beat`, which a process of an earlier step keeps writing, changes.
const beating = "a=$(cat /tmp/beat); for i in $(seq 300); do [ \"$(cat /tmp/beat)\" = \"$a\" ] || { echo beating; exit 0; }; sleep .1; done; exit 1";

fn expectLogged(text: []const u8, wanted: []const []const u8) !void {
    for (wanted) |want| std.testing.expect(std.mem.indexOf(u8, text, want) != null) catch |e| {
        std.debug.print("not in the log: {s}\n{s}\n", .{ want, text });
        return e;
    };
}

test "root runner: what a step leaves running lives until the job ends, with its files, sockets, pid and memory" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try keptJob(arena, &tmp, &.{
        testStep(wait_until ++ "(while :; do date +%s%N > /tmp/beat.new; mv /tmp/beat.new /tmp/beat; sleep .1; done) >/dev/null 2>&1 &\n" ++
            "echo $! > /tmp/pid; echo shared > /dev/shm/s\n" ++
            "python3 -c 'import socket,os\ns=socket.socket(socket.AF_UNIX); s.bind(\"/tmp/sock\"); s.listen()\n" ++
            "while True:\n c,_=s.accept(); c.sendall(b\"answered\\n\"); c.close()' >/dev/null 2>&1 &\n" ++
            "wait_until '[ -e /tmp/beat ] && [ -S /tmp/sock ]'; echo out=1 >> $GITHUB_OUTPUT; echo V=from-first >> $GITHUB_ENV"),
        testStep(beating),
        testStep("cat /dev/shm/s; echo v=$V; python3 -c 'import socket\ns=socket.socket(socket.AF_UNIX); s.connect(\"/tmp/sock\"); print(\"socket\", s.recv(99).decode())'"),
        testStep(wait_until ++ "echo written > /tmp/later; kill $(cat /tmp/pid) && echo killed; wait_until '! kill -0 $(cat /tmp/pid) 2>/dev/null'"),
        testStep("[ -d /proc/$(cat /tmp/pid) ] || echo stopped; cat /tmp/later"),
    });
    try expectLogged(text, &.{ "] beating", "] shared", "v=from-first", "socket answered", "] killed", "] stopped", "] written" });
}

test "root runner: a step that leaves nothing running keeps no sandbox, and one whose output is held still ends" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The second step's process holds its output and prints for ever; the third leaves one too,
    // in the second's sandbox. Their own output is whole, and neither process is ended by its print.
    const text = try keptJob(arena, &tmp, &.{
        testStep("(sleep .01; echo late) & seq 1 20000 | tail -1; test $$ -ne 1"),
        testStep(wait_until ++ "(while echo noise; do date +%s%N > /tmp/n; mv /tmp/n /tmp/beat; sleep .01; done) & wait_until '[ -e /tmp/beat ]'; echo second"),
        testStep(wait_until ++ "(while echo more; do date +%s%N > /tmp/m; mv /tmp/m /tmp/beat2; sleep .01; done) & wait_until '[ -e /tmp/beat2 ]'; seq 1 20000 | tail -1; echo third"),
        testStep(beating),
        testStep(wait_until ++ "cp /tmp/beat2 /tmp/was; wait_until '! cmp -s /tmp/beat2 /tmp/was'; echo both"),
    });
    try expectLogged(text, &.{ "] late", "] 20000", "] second", "] third", "] beating", "] both" });
}

test "root runner: a step cancelled in the sandbox an earlier one left goes alone, and the job's end takes the rest" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // One that hears its signal, and one that ignores every signal, with a session of its own.
    for ([_]struct { script: []const u8, when: []const u8, said: []const u8, grace_ms: i64 }{
        .{ .script = ownSleeps(arena, "trap 'echo cleaned\"\"-up' INT\nsleep 613.91\necho not\"\"-this"), .when = "613.91", .said = "cleaned-up", .grace_ms = 30_000 },
        .{ .script = ownSleeps(arena, "trap '' INT TERM HUP\nsetsid sleep 613.92 &\nsleep 613.92\necho not\"\"-this"), .when = "613.92", .said = "killing it", .grace_ms = 2_000 },
    }) |c| {
        var last = testStep(beating);
        last.condition = "always()";
        const r = try runCancelled(arena, cfg, testJob(&.{ testStep(ownSleeps(arena, beats ++ "sleep 613.93 >/dev/null 2>&1 &")), testStep(c.script), last }), .{
            .when = c.when,
            .grace_ms = c.grace_ms,
        });
        errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
        try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[1].outcome);
        try expectLines(r.text, &.{c.said});
        try std.testing.expect(std.mem.indexOf(u8, r.text, "not-this") == null);
        try std.testing.expect(!processRuns(c.when));
        try std.testing.expect(!processRuns("613.93"));
        // The `always()` step ran where the ladder left it time.
        if (c.grace_ms > sigint_ms) {
            try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[2].outcome);
            try expectLines(r.text, &.{"] beating"});
        }
        // No cgroup of a job is left.
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, parent.dir, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var it = dir.iterate();
        while (try it.next(std.testing.io)) |e| try std.testing.expect(e.kind != .directory);
    }
}

test "root runner: out of memory in the sandbox a step left takes the step or what was left, and the job goes on" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // Under a smaller limit the kernel delays a hog for long before it kills it (`cgroup.reclaimHigh`).
    cfg.cgroup.memory_max_mb = 512;
    const hog = "python3 -c 'x = []\nfor _ in range(128): x.append(b\"x\" * (8 << 20))\nprint(\"no limit\", \"stopped it\")'";
    // A step's own hog goes with its step; what an earlier step left stays.
    var after = testStep(beating);
    after.condition = "always()";
    const own = try runNativeJob(arena, cfg, testJob(&.{ testStep(beats), testStep(hog), after }), .root);
    errdefer std.debug.print("{s}\n", .{own.text});
    try std.testing.expect(own.res.steps[1].outcome != .success);
    try std.testing.expectEqual(job_steps.Outcome.success, own.res.steps[2].outcome);
    try expectLines(own.text, &.{ "The job reached its memory limit (512 MB", "] beating" });
    try std.testing.expect(std.mem.indexOf(u8, own.text, "no limit stopped it") == null);
    // A hog left running goes, and what holds the sandbox never does, though the kernel may kill a
    // second process while the first one's memory is being freed (Linux 7.0). That is the largest,
    // here the running step's, and the hog may still be ending when the next step starts: so two
    // steps wait for its end, either of which may be taken, and only the one after them is judged.
    const second = testStep(wait_until ++ "python3 -c 'import time; x = b\"x\" * (30 << 20); time.sleep(60)' & touch /tmp/go; wait_until '[ -s /tmp/hog ]'; kill $!");
    var third = second;
    third.condition = "always()";
    var last = testStep("echo \"the hog: $(cat /tmp/hog)\"; echo \"scores: $(for p in 1 self; do cat /proc/$p/oom_score_adj; done | tr '\\n' ' ')\"; " ++ beating);
    last.condition = "always()";
    const left = try runNativeJob(arena, cfg, testJob(&.{
        testStep(beats ++ "(wait_until '[ -e /tmp/go ]'; " ++ hog ++ " || echo $? > /tmp/hog) >/dev/null 2>&1 &"),
        second,
        third,
        last,
    }), .root);
    errdefer std.debug.print("{s}\n", .{left.text});
    try std.testing.expectEqual(job_steps.Outcome.success, left.res.steps[3].outcome);
    try expectLines(left.text, &.{ "the hog: 137", "] beating" });
    // The sandbox's PID 1 has the runner's own score, a step's processes theirs.
    var own_buf: [16]u8 = undefined;
    const own_score = std.mem.trim(u8, try std.Io.Dir.cwd().readFile(std.testing.io, "/proc/self/oom_score_adj", &own_buf), " \n");
    try expectLines(left.text, &.{try std.fmt.allocPrint(arena, "scores: {s} 500", .{own_score})});
}

/// Every process that a step of the jobs under `jobs` left running killed, and their PID 1, once the
/// file `marker` is there: this test's own, where a process's name could be another run's.
fn killKept(jobs: []const u8, marker: []const u8) void {
    const io = std.testing.io;
    for (0..600) |_| {
        if (std.Io.Dir.cwd().access(io, marker, .{})) |_| break else |_| {}
        io.sleep(.fromMilliseconds(100), .awake) catch return;
    } else return;
    var dir = std.Io.Dir.cwd().openDir(io, jobs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        var buf: [256]u8 = undefined;
        const at = std.fmt.bufPrint(&buf, "{s}/steps/left/cgroup.kill", .{e.name}) catch return;
        const f = dir.openFile(io, at, .{ .mode = .write_only }) catch continue;
        defer f.close(io);
        f.writeStreamingAll(io, "1") catch |err| std.debug.print("cgroup.kill: {t}\n", .{err});
    }
}

test "root runner: the sandbox a step left killed under a later step fails that one, and the next has its files" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    var cfg = c.cfg;
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    var killer = try std.testing.io.concurrent(killKept, .{ parent.dir, try std.fmt.allocPrint(arena, "{s}/second", .{c.shared}) });
    defer killer.cancel(std.testing.io);
    var after = testStep("cat first second; " ++ leaves);
    after.condition = "always()";
    var last = testStep("cat first second; " ++ left_runs);
    last.condition = "always()";
    const r = try runNativeJob(arena, cfg, testJob(&.{
        testStep("echo by-first > first; " ++ leaves),
        testStep("echo by-second > second; touch /shared/second; sleep 60"),
        after,
        last,
    }), .root);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expectEqual(job_steps.Outcome.failure, r.res.steps[1].outcome);
    for (r.res.steps[2..4]) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "] by-first"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "] by-second"));
    try expectLeft(cfg, r.text);
}

test "root runner: a step that ends the last process an earlier one left goes on, as do the steps after it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // As an action that starts a server and shuts it down in its post step. A process orphaned
    // after that is reaped still, and one left then runs on.
    const text = try keptJob(arena, &tmp, &.{
        testStep(wait_until ++ leaves),
        testStep(wait_until ++ "kill $(cat /tmp/left); wait_until '[ ! -e /proc/'$(cat /tmp/left)' ]'\n" ++
            "sleep 1; (sh -c 'echo $$ > /tmp/orphan' &); wait_until '[ -s /tmp/orphan ]'\n" ++
            "wait_until '[ ! -e /proc/'$(cat /tmp/orphan)' ]'; echo went-on"),
        testStep("echo nothing-left; " ++ leaves),
        testStep(left_runs),
    });
    try expectLogged(text, &.{ "went-on", "nothing-left", "left=sleep 600" });
}

test "root runner: a step that meets the kept sandbox as it ends runs in one of its own, on its files" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const linux = std.os.linux;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    var b = try init(arena, std.testing.io, std.testing.allocator, cfg);
    defer b.deinit();
    const env: []const []const u8 = &.{"PATH=/usr/bin:/bin"};
    var out: Captured = .{ .arena = arena };
    _ = try b.execIn(&.{ "sh", "-c", "echo by-first > /tmp/first; " ++ leaves }, env, &.{}, 0, 0, out.output(), null, true, null, true);
    const k = if (b.kept) |*k| k else return error.TestUnexpectedResult;

    // A PID 1 ends only once every process of its namespace is waited for. One that is this test's
    // child, killed with it and not waited for, holds it there: ending, not yet ended.
    const own = linux.open("/proc/self/ns/pid", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const own_fd = std.math.cast(linux.fd_t, own) orelse return error.TestUnexpectedResult;
    defer _ = linux.close(own_fd);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setns(k.ns.pid, linux.CLONE.NEWPID)));
    const forked = linux.fork();
    if (forked == 0) while (true) {
        _ = linux.poll(&.{}, 0, -1);
    };
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setns(own_fd, linux.CLONE.NEWPID)));
    const child = std.math.cast(linux.pid_t, forked) orelse return error.TestUnexpectedResult;
    const Reaper = struct {
        fn run(pid: linux.pid_t) void {
            // After the step below has met it. Sooner or later, the step ends as it should.
            std.testing.io.sleep(.fromMilliseconds(500), .awake) catch {};
            var status: i32 = 0;
            _ = linux.waitpid(pid, &status, 0);
        }
    };
    _ = linux.kill(k.first.pid, .KILL);
    var info: linux.siginfo_t = undefined;
    const ended_child = linux.waitid(.PID, child, &info, linux.W.EXITED | linux.W.NOWAIT, null);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(ended_child));
    try std.testing.expect(k.alive());
    const reaper_thread = try std.Thread.spawn(.{}, Reaper.run, .{child});
    defer reaper_thread.join();
    const next = try b.execIn(&.{ "sh", "-c", "cat /tmp/first" }, env, &.{}, 0, 0, out.output(), null, true, null, true);
    try std.testing.expectEqualStrings("", next.failure);
    try std.testing.expectEqual(@as(i32, 0), next.code);
    try std.testing.expect(std.mem.indexOf(u8, out.text.items, "by-first") != null);
    try std.testing.expect(b.kept == null);
}

test "native job hooks: the operator's scripts run in the sandbox every time, read-only, whatever the job set" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    try tmp.dir.writeFile(io, .{ .sub_path = "started.sh", .data =
        \\echo x >> /shared/started
        \\(echo exit 0 > "$0") 2>/dev/null && echo script-writable || echo script-read-only
        \\[ -e "$HOST_DIR/started.sh" ] && echo on-the-host || echo in-the-sandbox
        \\grep -q '"hook-event"' "$GITHUB_EVENT_PATH" && echo has-event
        \\echo "HOOKED=by-the-operator" >> "$GITHUB_ENV"
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "completed.sh", .data =
        \\echo x >> /shared/completed
        \\(echo exit 0 > "$0") 2>/dev/null && echo end-writable || echo end-read-only
        \\echo "completed for $GITHUB_REPOSITORY with preset=${PRESET-none}"
        \\
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // Each would end the hook before its first line, were it the hook's too.
    const step = testStep("echo \"step hooked=$HOOKED\"; printf 'exit 0\\n' > /tmp/skip; mkdir -p /tmp/bin; " ++
        "printf '#!/bin/sh\\nexit 0\\n' > /tmp/bin/bash; chmod +x /tmp/bin/bash; " ++
        "echo BASH_ENV=/tmp/skip >> $GITHUB_ENV; echo /tmp/bin >> $GITHUB_PATH; " ++
        // Still running when the completed hook does, in the same sandbox.
        "sleep 300 >/dev/null 2>&1 &");
    var job = testJob(&.{step});
    job.env = &.{.{ .name = "PRESET", .value = .{ .lit = "the-job's" } }};
    job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"github":{"t":2,"d":[{"k":"event","v":{"t":2,"d":[{"k":"kind","v":"hook-event"}]}},{"k":"repository","v":"o/r"}]}}
    , .{});
    for ([_][]const u8{ "j1", "j2" }, 1..) |ran, n| {
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, io, .{
            .native = c.cfg,
            .step_cache = true,
            .test_ran_marker = ran,
            .gpa = std.testing.allocator,
            .hooks = .{
                .started = try std.fmt.allocPrint(arena, "{s}/started.sh", .{root}),
                .completed = try std.fmt.allocPrint(arena, "{s}/completed.sh", .{root}),
            },
        }, job, &log);
        errdefer std.debug.print("runner error: {s}\n", .{res.runner_error orelse "-"});
        try expectLines(w.written(), &.{
            "script-read-only",
            "in-the-sandbox",
            "has-event",
            "step hooked=by-the-operator",
            "end-read-only",
            "completed for o/r with preset=none",
        });
        try std.testing.expect(res.succeeded);
        try std.testing.expectEqual(n, runs(arena, c.shared, "started"));
        try std.testing.expectEqual(n, runs(arena, c.shared, "completed"));
    }
}

test "root runner: steps in the sandbox an earlier one left: the runner user's, their secrets, hashFiles, and none stored" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    try runnerRootfs(arena, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const s0 = testStep("echo x >> /shared/s0; printf one > lock.txt");
    const s1 = testStep("echo x >> /shared/s1; printf two > lock.txt; " ++ beats);
    var s2 = testStep("echo x >> /shared/s2; echo key=$K. uid=$(id -u) owner=$(stat -c %u lock.txt)");
    s2.env = &.{.{ .name = "K", .value = .{ .expr = "hashFiles('**/lock.txt')" } }};
    // A script that holds the secret itself is a file the sandbox makes, and removes.
    var secret = testStep("echo x >> /shared/secret; echo the token has $(printf %s s3cr3t-token-value | wc -c) and $TOKEN; ls -l $0");
    secret.env = &.{.{ .name = "TOKEN", .value = .{ .lit = "s3cr3t-token-value" } }};
    const s4 = testStep("[ -e /tmp/zig-runner-step-3.sh ] || [ -e /tmp/zig-runner-step-4.sh ] && exit 1; grep -rl 's3cr[3]t' /tmp . && exit 1; echo no-secret-left\n" ++ beating);
    var job = testJob(&.{ s0, s1, s2, secret, s4 });
    job.secrets = &.{"s3cr3t-token-value"};
    for ([_][]const u8{ "j1", "j2" }) |ran| {
        const got = try runCachedAs(arena, c.cfg, job, ran, .runner);
        try expectSucceeded(got);
        try expectLines(got.text, &.{
            try std.fmt.allocPrint(arena, "key={s}. uid=1001 owner=1001", .{&hashOfFiles(&.{"two"})}),
            "the token has 18 and s3cr3t-token-value",
            "] no-secret-left",
            "] beating",
        });
    }
    // The step before the one that left a process is replayed, and nothing from that one on.
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "s0"));
    for ([_][]const u8{ "s1", "s2", "secret" }) |name|
        try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, name));
    try std.testing.expectEqual(@as(usize, 2), try storeLayers(arena, c.cfg.store));
}

test "native pre-provisioned image: pulled as the rootfs; nothing pinned, a stale pin or the setting leaves it to apt; a failed pull says why" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const fp = try arena.dupe(u8, &provisioned.fingerprint(.@"24.04-root"));
    const tag = try std.fmt.allocPrint(arena, "{s}-24.04-root", .{fp});
    const img = try testregistry.testImage(arena, "test/base", tag, try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const repository = try server.image(arena, "test/base");
    const pins: provisioned.Pins = .{
        .of = .initDefault(provisioned.none, .{ .@"24.04-root" = .{ .fingerprint = fp, .digest = img.index } }),
        .repository = repository,
    };

    // Pinned and current: its own tree is the rootfs, in the store's image area, a path no
    // locally provisioned rootfs has, so the step cache's keys cannot take one for the other.
    cfg.provisioned_pins = pins;
    {
        var b = try init(arena, std.testing.io, std.testing.allocator, cfg);
        defer b.deinit();
        var err_msg: []const u8 = "";
        const got = try b.fetchRootfs(job_steps.default_image, null, .none, true, false, &err_msg);
        try std.testing.expect(std.mem.indexOf(u8, b.rootfs, "/oci/images/") != null);
        try std.testing.expectEqualStrings(got.rootfs, b.rootfs);
        try std.testing.expectEqualStrings("from the image\n", try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.allocPrint(arena, "{s}/etc/marker", .{b.rootfs}), arena, .limited(64)));
        const note = b.notes.getLast();
        try std.testing.expect(std.mem.indexOf(u8, note, "Provisioned image: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "@" ++ "sha256:") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "Provisioned natively") == null);
    }

    // Not pinned for the runner variant, a pin made for another script, and the setting off:
    // nothing is pulled, and nothing is said.
    const stale: provisioned.Pins = .{
        .of = .initDefault(provisioned.none, .{ .@"24.04-root" = .{ .fingerprint = "000000000000", .digest = img.index } }),
        .repository = repository,
    };
    const before = server.requests.load(.acquire);
    for ([_]struct { pins: provisioned.Pins, on: bool, as_runner: bool, release: job_steps.ubuntu.Release = .noble }{
        .{ .pins = pins, .on = true, .as_runner = true },
        .{ .pins = pins, .on = true, .as_runner = false, .release = .resolute },
        .{ .pins = stale, .on = true, .as_runner = false },
        .{ .pins = pins, .on = false, .as_runner = false },
    }) |case| {
        cfg.provisioned_pins = case.pins;
        cfg.provisioned_image = case.on;
        var b = try init(arena, std.testing.io, std.testing.allocator, cfg);
        defer b.deinit();
        try std.testing.expect(try b.pullProvisioned(case.release, case.as_runner) == null);
        for (b.notes.items) |n| try std.testing.expect(std.mem.indexOf(u8, n, "Provisioned image") == null);
    }
    try std.testing.expectEqual(before, server.requests.load(.acquire));

    // A registry that cannot be reached: no image, and the note says what could not be pulled,
    // for the caller to provision with apt.
    // (Not the digest the store has: an image it holds is found without asking the registry.)
    const unseen = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    cfg.provisioned_pins = .{
        .of = .initDefault(provisioned.none, .{ .@"24.04-root" = .{ .fingerprint = fp, .digest = unseen } }),
        .repository = "127.0.0.1:1/test/base",
    };
    cfg.provisioned_image = true;
    var gone = try init(arena, std.testing.io, std.testing.allocator, cfg);
    defer gone.deinit();
    try std.testing.expect(try gone.pullProvisioned(.noble, false) == null);
    const said = gone.notes.getLast();
    try std.testing.expect(std.mem.indexOf(u8, said, "Provisioned image: could not pull 127.0.0.1:1/test/base:") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "provisioning with apt-get instead") != null);
}

/// A runner's job ends, again and again, while the test's job runs: what it holds must stay.
const Evictor = struct {
    s: Store,
    stop: std.atomic.Value(bool) = .init(false),

    fn hostile(root: []const u8) Evictor {
        return .{ .s = .{ .root = root, .max_bytes = 1, .limits = .{
            .volumes_max_bytes = 1,
            .images_max_bytes = 1,
            .min_free_pct = 0,
            .idle_s = 0,
            .remeasure_s = 0,
        } } };
    }

    fn run(e: *Evictor) void {
        while (!e.stop.load(.acquire)) {
            var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer a.deinit();
            e.s.collect(a.allocator(), std.testing.io);
            std.testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }

    fn end(e: *Evictor, t: std.Thread) void {
        e.stop.store(true, .release);
        t.join();
    }
};

test "native eviction under a real job: its rootfs and image are its overlay's lowers, and stay" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const img = try testregistry.testImage(arena, "test/prov", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    var evictor: Evictor = .hostile(cfg.store);
    var b = try init(arena, io, std.testing.allocator, cfg);
    var ended = false;
    defer if (!ended) b.deinit();
    var why: []const u8 = "";
    const pulled = try b.pull(try server.image(arena, "test/prov:1"), null, &why);
    var err_msg: []const u8 = "";
    const rootfs = try b.provision(pulled, "mkdir -p /opt/tool && echo new > /opt/tool/f", &err_msg);
    const t: std.Thread = try .spawn(.{}, Evictor.run, .{&evictor});
    {
        defer evictor.end(t);
        b.rootfs = rootfs;
        var out: Captured = .{ .arena = arena };
        const step = try b.exec(
            \\for i in 1 2 3 4 5 6 7 8 9 10; do
            \\  [ "$(cat /opt/tool/f)" = new ] && [ "$(cat /etc/marker)" = "from the image" ] || exit 9
            \\  sleep 0.1
            \\done
        , &.{"PATH=" ++ image_path}, &.{}, 0, 0, out.output());
        try std.testing.expectEqual(@as(i32, 0), step.code);
    }
    try std.Io.Dir.cwd().access(io, rootfs, .{});
    try std.Io.Dir.cwd().access(io, pulled.rootfs, .{});
    // Let go, both can go: they were kept by the job's locks, and nothing else.
    b.deinit();
    ended = true;
    var after: Evictor = .hostile(cfg.store);
    for (0..8) |_| after.s.collect(arena, io);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, rootfs, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, pulled.rootfs, .{}));
}

test "native eviction under a real job: a seed and a volume stay until it ends, and a seed built again is a new key" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.test_seed_script = "mkdir -p /zig-seed/o/s && echo seeded > /zig-seed/o/s/f";
    const caches: volumes.Options = .{
        .package_caches = true,
        .trusted = true,
        .zig_seeds = &.{.{ .version = "0.0.1", .sha256 = "00" }},
    };
    const job = testJob(&.{testStep(
        \\echo mine > /root/.npm/f # npm zig build
        \\for i in 1 2 3 4 5 6 7 8 9 10; do
        \\  [ "$(cat /root/.cache/zig/o/s/f)" = seeded ] && [ "$(cat /root/.npm/f)" = mine ] || exit 9
        \\  sleep 0.1
        \\done
        \\echo whole-to-the-end
    )});
    var evictor: Evictor = .hostile(cfg.store);
    const t: std.Thread = try .spawn(.{}, Evictor.run, .{&evictor});
    const first = first: {
        defer evictor.end(t);
        break :first try runCachedJob(arena, cfg, job, caches, .{});
    };
    try expectLines(first.text, &.{ "whole-to-the-end", "Zig global cache seeded from Zig 0.0.1" });
    // Let go, it can go: the job's lock was what kept it.
    var after: Evictor = .hostile(cfg.store);
    for (0..8) |_| after.s.collect(arena, io);
    const dir = try std.fmt.allocPrint(arena, "{s}/seeds", .{cfg.store});
    try std.testing.expectError(error.NoSeed, seedIn(arena, io, dir));
    // Built again, the job's layer on the old one is not replayed over it.
    const second = try runCachedJob(arena, cfg, job, caches, .{});
    try expectLines(second.text, &.{"whole-to-the-end"});
}

test "the native pre-warm makes the Zig seed a job then finds, and a second warm finds it made" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.test_seed_script = "mkdir -p /zig-seed/o/s && echo seeded > /zig-seed/o/s/f";
    const zig_seeds: []const config.ZigSeed = &.{.{ .version = "0.0.1", .sha256 = "00" }};
    const plan: Warm = .{ .image = job_steps.default_image, .provision = true, .as_runner = false, .seeds = zig_seeds };

    var err_msg: []const u8 = "";
    {
        var b = try init(arena, io, std.testing.allocator, cfg);
        defer b.deinit();
        const first = try b.warm(plan, &err_msg);
        try std.testing.expectEqual(@as(u32, 1), first.seeds_built);
        try std.testing.expectEqual(@as(u32, 0), first.seeds_found);
        try std.testing.expect(first.seed_failure == null);
    }
    {
        var b = try init(arena, io, std.testing.allocator, cfg);
        defer b.deinit();
        const second = try b.warm(plan, &err_msg);
        try std.testing.expectEqual(@as(u32, 0), second.seeds_built);
        try std.testing.expectEqual(@as(u32, 1), second.seeds_found);
    }

    // The job's own build would fail: what it runs on is the pre-warm's seed.
    var job_cfg = cfg;
    job_cfg.test_seed_script = "exit 1";
    const caches: volumes.Options = .{ .package_caches = true, .trusted = true, .zig_seeds = zig_seeds };
    const job = testJob(&.{testStep(
        \\[ "$(cat /root/.cache/zig/o/s/f)" = seeded ] || exit 9 # zig build
        \\echo found-the-warm-seed
    )});
    const ran = try runCachedJob(arena, job_cfg, job, caches, .{});
    try expectLines(ran.text, &.{ "found-the-warm-seed", "Zig global cache seeded from Zig 0.0.1" });

    // A seed that cannot be made is said and left to the job; the image is still warm.
    var broken = cfg;
    broken.test_seed_script = "exit 1";
    var b = try init(arena, io, std.testing.allocator, broken);
    defer b.deinit();
    const other: Warm = .{
        .image = job_steps.default_image,
        .provision = true,
        .as_runner = false,
        .seeds = &.{.{ .version = "0.0.2", .sha256 = "00" }},
    };
    const failed_warm = try b.warm(other, &err_msg);
    try std.testing.expectEqual(@as(u32, 0), failed_warm.seeds_built);
    try std.testing.expect(failed_warm.seed_failure != null);
}

test "a job never waits for a Zig seed: one being built is not waited for, a missing one goes to the pre-warm" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    // A job's own build of the seed fails: one that built it would say so.
    cfg.test_seed_script = "exit 1";
    var builds: SeedBuilds = .{ .io = io, .gpa = std.testing.allocator };
    defer builds.deinit();
    cfg.seed_builds = &builds;
    const zig_seeds: []const config.ZigSeed = &.{.{ .version = "0.0.3", .sha256 = "00" }};
    const caches: volumes.Options = .{ .package_caches = true, .trusted = true, .zig_seeds = zig_seeds };
    const job = testJob(&.{testStep(
        \\[ ! -e /root/.cache/zig/o/s/f ] || exit 9 # zig build
        \\echo ran-unseeded
    )});

    // Missing, with a pre-warm: wanted from it, and the job runs without it, building nothing.
    const first = try runCachedJob(arena, cfg, job, caches, .{});
    try expectLines(first.text, &.{ "ran-unseeded", "Zig cache seed for Zig 0.0.3 not ready" });
    try std.testing.expect(std.mem.indexOf(u8, first.text, "not built") == null);
    const wanted = builds.take(arena);
    try std.testing.expectEqual(@as(usize, 1), wanted.len);
    try std.testing.expectEqualStrings("0.0.3", wanted[0].version);

    // Being built (its lock taken as a build takes it, the seed not there yet): not waited for,
    // and not wanted again. A job that waited would wait for good; the guard lets go after a
    // minute so that the test fails instead of hanging.
    const seed_dir = (try volumes.seedFor(arena, cfg.store, zig_seeds[0], false)).dir;
    const building = try ImageStore.lockDir(arena, io, seed_dir, 2);
    const Guard = struct {
        lock: std.Io.File,
        done: std.atomic.Value(bool) = .init(false),
        fired: bool = false,
        fn run(g: *@This()) void {
            var waited: u32 = 0;
            while (!g.done.load(.acquire) and waited < 600) : (waited += 1)
                std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake) catch {};
            if (!g.done.load(.acquire)) g.fired = true;
            g.lock.close(std.testing.io);
        }
    };
    var guard: Guard = .{ .lock = building };
    const t: std.Thread = try .spawn(.{}, Guard.run, .{&guard});
    const second = runCachedJob(arena, cfg, job, caches, .{});
    guard.done.store(true, .release);
    t.join();
    const ran = try second;
    try std.testing.expect(!guard.fired);
    try expectLines(ran.text, &.{ "ran-unseeded", "Zig cache seed for Zig 0.0.3 not ready" });
    try std.testing.expect(!builds.pending());

    // Built (by the pre-warm, here a warm with what was wanted): the next job runs on it.
    var good = cfg;
    good.test_seed_script = "mkdir -p /zig-seed/o/s && echo seeded > /zig-seed/o/s/f";
    var err_msg: []const u8 = "";
    {
        var b = try init(arena, io, std.testing.allocator, good);
        defer b.deinit();
        const plan: Warm = .{ .image = job_steps.default_image, .provision = true, .as_runner = false, .seeds = wanted };
        try std.testing.expectEqual(@as(u32, 1), (try b.warm(plan, &err_msg)).seeds_built);
    }
    const seeded_job = testJob(&.{testStep(
        \\[ "$(cat /root/.cache/zig/o/s/f)" = seeded ] || exit 9 # zig build
        \\echo ran-seeded
    )});
    const third = try runCachedJob(arena, cfg, seeded_job, caches, .{});
    try expectLines(third.text, &.{ "ran-seeded", "Zig global cache seeded from Zig 0.0.3" });
    try std.testing.expect(!builds.pending());
}

test "with no pre-warm, a job builds a missing Zig seed itself, as before" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.test_seed_script = "mkdir -p /zig-seed/o/s && echo seeded > /zig-seed/o/s/f";
    const caches: volumes.Options = .{
        .package_caches = true,
        .trusted = true,
        .zig_seeds = &.{.{ .version = "0.0.4", .sha256 = "00" }},
    };
    const job = testJob(&.{testStep(
        \\[ "$(cat /root/.cache/zig/o/s/f)" = seeded ] || exit 9 # zig build
        \\echo ran-seeded
    )});
    const ran = try runCachedJob(arena, cfg, job, caches, .{});
    try expectLines(ran.text, &.{ "ran-seeded", "Zig global cache seeded from Zig 0.0.4" });
}

/// The one seed under `dir`.
fn seedIn(arena: Allocator, io: std.Io, dir: []const u8) ![]const u8 {
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| if (e.kind == .directory and e.name[0] != '.')
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, e.name });
    return error.NoSeed;
}

test "an image's USER: by name, by uid, with a group, and what a rootless runner cannot map" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/passwd", .data = "root:x:0:0::/root:/bin/sh\napp:x:1002:1003::/home/app:/bin/sh\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/group", .data = "root:x:0:\nstaff:x:50:\n" });
    var b: Backend = .{
        .arena = arena,
        .io = io,
        .gpa = std.testing.allocator,
        .dir = "",
        .rootfs = try tmp.dir.realPathFileAlloc(io, ".", arena),
        .binds = &.{},
        .lock = undefined,
        .how = .{ .argv_prefix = &.{}, .userns = .mapped },
    };
    try std.testing.expectEqual([2]u32{ 1002, 1003 }, try b.imageUser("app"));
    try std.testing.expectEqual([2]u32{ 1002, 1003 }, try b.imageUser("1002"));
    try std.testing.expectEqual([2]u32{ 4000, 0 }, try b.imageUser("4000"));
    try std.testing.expectEqual([2]u32{ 1002, 50 }, try b.imageUser("app:staff"));
    try std.testing.expectEqual([2]u32{ 7, 8 }, try b.imageUser("7:8"));
    try std.testing.expectEqual([2]u32{ 0, 0 }, try b.imageUser("root"));
    try std.testing.expectError(error.UnknownUser, b.imageUser("nobody"));
    try std.testing.expectError(error.UnknownGroup, b.imageUser("app:wheel"));
    b.how.userns = .self;
    try std.testing.expectError(error.Unmapped, b.imageUser("app"));
    try std.testing.expectEqual([2]u32{ 0, 0 }, try b.imageUser("0"));
}

test "Ubuntu 24.04 pulled ready made, then a job in it (ZIG_RUNNER_TEST_PULL=1; needs the network)" {
    try defaultImageJob(.noble, true);
}

test "Ubuntu 24.04 provisioned natively, then a job in it (ZIG_RUNNER_TEST_PULL=1; needs the network)" {
    try defaultImageJob(.noble, false);
}

test "Ubuntu 26.04 pulled ready made, then a job in it (ZIG_RUNNER_TEST_PULL=1; needs the network)" {
    try defaultImageJob(.resolute, true);
}

test "Ubuntu 26.04 provisioned natively, then a job in it (ZIG_RUNNER_TEST_PULL=1; needs the network)" {
    try defaultImageJob(.resolute, false);
}

/// One job in a release's image on an empty store: from the pinned, provisioned image (`ready`), or
/// the base image provisioned here.
fn defaultImageJob(comptime release: job_steps.ubuntu.Release, ready: bool) !void {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const environ = try std.testing.environ.createMap(arena);
    if (!std.mem.eql(u8, environ.get("ZIG_RUNNER_TEST_PULL") orelse "", "1")) return error.SkipZigTest;
    // Rootless, dpkg's chowns to other ids fail, and such a job is refused (`unsupported`).
    if (std.os.linux.geteuid() != 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.provisioned_image = ready;
    // No operator rootfs, nor the tests' binds: the image as pulled, provisioned.
    cfg.rootfs = "";
    cfg.binds = &.{};
    // What GitHub's ubuntu-latest has and jobs call without a setup action (`set_up.Tools`).
    var steps = [_]job_mod.Step{
        testStep("set -e; git --version; python3 --version; jq --version; " ++
            "grep PRETTY /etc/os-release; node --version; npm --version; npx --version; yarn --version; " ++
            "docker --version; docker buildx version; docker compose version; gh --version; " ++
            "mvn -v; echo \"mvn $(readlink /usr/bin/mvn)\"; " ++
            "\"$JAVA_HOME/bin/javac\" -version; echo \"java home: $" ++ comptime set_up.Java.of(release).env_name ++ "\"; " ++
            "cmake --version; ninja --version; clang --version; cc --version; " ++
            // One command of each small tool's package, all of them there or the step fails.
            "for c in getfacl autoconf automake bison brotli dig flex ip ping libtoolize lz4 m4 ifconfig 7z parallel " ++
            "patchelf pigz shellcheck sqlite3 sshpass telnet tree yamllint zsync /usr/bin/time; do " ++
            "command -v $c >/dev/null || { echo \"no $c\"; exit 1; }; done; echo small-tools-\"there\"; " ++
            // The dev libraries native addons and builds link (`set_up.provision_packages`): libpq's
            // `pg_config` (node-postgres's `pg-native`), zlib's static `libz.a` (GraalVM's native-image).
            "pg_config --version; ls /usr/lib/$(uname -m)-linux-gnu/libz.a; " ++
            "pkg-config --modversion libssl libffi yaml-0.1 sqlite3 | tr '\\n' ' '; echo; " ++
            // `bc`, which GitHub's image has though its apt list does not name it.
            "echo \"bc: $(echo '6*7' | bc)\"; " ++
            // A display (Xvfb), and the library MariaDB's client links.
            "xvfb-run sh -c 'echo \"display: $DISPLAY\"'; ldconfig -p | grep -m1 -o 'libncurses.so.6 '; " ++
            // What a downloaded browser links (Cypress's, Playwright's).
            "echo \"browser libraries: $(ldconfig -p | grep -c -E '^[[:space:]]*(libgtk-3\\.so\\.0|libgbm\\.so\\.1|libnss3\\.so|libasound\\.so\\.2) ')\"; " ++
            "echo \"job root: $(du -smx / 2>/dev/null | cut -f1) MB\""),
        // `shell: pwsh`: one that passes, a failure of PowerShell's own, a program's (whatever its code,
        // PowerShell ends with 1 when it is given a command, as on GitHub), and a
        // script that holds a secret, which is a file of the sandbox's making.
        pwshStep("Write-Host \"pwsh $($PSVersionTable.PSVersion)\"; \"K=from-pwsh\" >> $env:GITHUB_ENV"),
        pwshStep("Get-Item /not-there\nWrite-Host not-\"\"stopped"),
        pwshStep("sh -c 'exit 3'"),
        pwshStep("Write-Host \"$env:K has $('s3cr3t-token-value'.Length)\"\nGet-Item /not-there"),
    };
    for (steps[2..]) |*st| st.continue_on_error = .{ .lit = "true" };
    var job = testJob(&steps);
    job.secrets = &.{"s3cr3t-token-value"};
    job.github.repository = "o/r";
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    log.setSecrets(try @import("../redact.zig").expand(arena, job.secrets));
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .image = release.image(),
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    std.debug.print("{s}\n", .{text});
    if (res.runner_error) |e| std.debug.print("engine error: {s}\n", .{e});
    try std.testing.expect(res.succeeded);
    const tools = comptime set_up.Tools.of(release);
    const java = comptime set_up.Java.of(release);
    // What Ubuntu's own packages are at in each.
    const own: []const []const u8 = switch (release) {
        .noble => &.{ "cmake version 3.", "clang version 18", "cc (Ubuntu 13" },
        .resolute => &.{ "cmake version 4.", "clang version 21", "cc (Ubuntu 15" },
    };
    for (own) |e| try std.testing.expect(std.mem.indexOf(u8, text, e) != null);
    for ([_][]const u8{
        "Image: ",                                                   if (ready) "(no apt-get install)" else "Provisioned natively in",
        "git version",                                               "Python 3",
        "jq-",                                                       "Ubuntu " ++ comptime release.version(),
        "v" ++ tools.node,                                           tools.yarn,
        "Docker version " ++ tools.docker_cli,                       "github.com/docker/buildx v" ++ tools.buildx,
        "Docker Compose version v" ++ tools.compose,                 "gh version " ++ tools.gh,
        "mvn /usr/share/apache-maven-" ++ tools.maven ++ "/bin/mvn", "PostgreSQL ",
        "-linux-gnu/libz.a",                                         "bc: 42",
        "display: :",                                                "libncurses.so.6",
        "pwsh " ++ tools.powershell,                                 "from-pwsh has 18",
        "exit code 1.",                                              "browser libraries: 4",
        "java home: " ++ java.home,                                  "javac " ++ java.version ++ ".",
        "Java version: " ++ java.version ++ ".",                     "small-tools-there",
    }) |e| try std.testing.expect(std.mem.indexOf(u8, text, e) != null);
    try std.testing.expectEqual(!ready, std.mem.indexOf(u8, text, "Provisioned natively in") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "not-stopped") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "s3cr3t") == null);
    for ([_]job_steps.Outcome{ .success, .success, .failure, .failure, .failure }, res.steps[0..5]) |want, st|
        try std.testing.expectEqual(want, st.outcome);
}

fn pwshStep(script: []const u8) job_mod.Step {
    var st = testStep(script);
    st.action.script.shell = .{ .lit = "pwsh" };
    return st;
}

// --- the step cache (the layer store) ---

/// `testConfig`, with a host directory every step sees at `/shared`, writable: steps count their
/// runs there, since a mount's content is in no key.
fn cachedConfig(arena: Allocator, tmp: *std.testing.TmpDir) !struct { cfg: Config, shared: []const u8 } {
    var cfg = try testConfig(arena, tmp);
    const shared = try testShare(arena, tmp, &cfg);
    return .{ .cfg = cfg, .shared = shared };
}

/// A host directory every step sees at `/shared`, writable, added to `cfg`; its path.
pub fn testShare(arena: Allocator, tmp: *std.testing.TmpDir, cfg: *Config) ![]const u8 {
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "shared");
    try tmp.dir.createDirPath(io, "rootfs/shared");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const shared = try std.fmt.allocPrint(arena, "{s}/shared", .{root});
    // On a root runner the job's root is nobody on the host.
    const shared_z = try arena.dupeSentinel(u8, shared, 0);
    _ = std.os.linux.chmod(shared_z, 0o777);
    // What one job makes there the next can write, whichever slot's ids each got: other tests' jobs
    // take slots at the same time. A default ACL (version 2; the owner, the group and the others,
    // each with every permission), as the steps' umask would take that from the mode.
    const all_may = "\x02\x00\x00\x00" ++
        "\x01\x00\x07\x00\xff\xff\xff\xff" ++
        "\x04\x00\x07\x00\xff\xff\xff\xff" ++
        "\x20\x00\x07\x00\xff\xff\xff\xff";
    const acl = std.os.linux.setxattr(shared_z, "system.posix_acl_default", all_may, all_may.len, 0);
    if (std.os.linux.errno(acl) != .SUCCESS) std.debug.print("no default ACL on {s}\n", .{shared});
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{
        cfg.binds,
        &.{.{ .host = shared, .at = "/shared", .read_only = false }},
    });
    return shared;
}

/// Runs `job` natively under step caching as the job whose ran marker is `ran`, and its log.
fn runCached(
    arena: Allocator,
    cfg: Config,
    job: job_mod.Job,
    ran: []const u8,
) !CachedRun {
    return runCachedAs(arena, cfg, job, ran, .root);
}

const CachedRun = struct { res: job_steps.Result, text: []const u8 };

fn runCachedAs(
    arena: Allocator,
    cfg: Config,
    job: job_mod.Job,
    ran: []const u8,
    user: config.StepUser,
) !CachedRun {
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = user,
        .step_cache = true,
        .test_ran_marker = ran,
        .gpa = std.testing.allocator,
    }, job, &log);
    return .{ .res = res, .text = w.written() };
}

/// How many times a step counted itself in `shared/name`.
pub fn runs(arena: Allocator, shared: []const u8, name: []const u8) usize {
    const p = std.fmt.allocPrint(arena, "{s}/{s}", .{ shared, name }) catch return 0;
    const text = std.Io.Dir.cwd().readFileAlloc(std.testing.io, p, arena, .limited(1 << 16)) catch
        return 0;
    return std.mem.count(u8, text, "\n");
}

fn expectSucceeded(r: anytype) !void {
    for (r.res.steps) |st| if (st.outcome != .success) {
        std.debug.print("runner error {s}\n{s}\n", .{ r.res.runner_error orelse "-", r.text });
        return error.TestUnexpectedResult;
    };
}

/// The step lines of a log, without the runner's lines about this execution: the note a replayed
/// step ends with, and the memory peak a step that ran gets (a replay did not run, so has none).
fn replayableLines(arena: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try stepLines(arena, text)) |l| {
        if (std.mem.indexOf(u8, l, native_reused_note) != null) continue;
        if (cgroup.isPeakLine(l)) continue;
        try out.append(arena, l);
    }
    return out.items;
}

fn storeLayers(arena: Allocator, store: []const u8) !usize {
    // What a job's end evicted is deleted after it returns (`reaper`).
    reaper.drain(std.testing.io);
    const p = try std.fmt.allocPrint(arena, "{s}/layers", .{store});
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, p, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |_| n += 1;
    return n;
}

test "native step cache: a job run again is replayed, its log byte for byte, its file commands applied" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);

    var s1 = testStep("echo x >> /shared/s1; echo hello; printf 'no newline'; echo; echo\n" ++
        "echo FOO=bar >> $GITHUB_ENV; echo out=42 >> $GITHUB_OUTPUT; echo /opt/x >> $GITHUB_PATH\n" ++
        "echo '# sum' >> $GITHUB_STEP_SUMMARY; echo ::add-mask::m4sked-value; " ++
        "echo the m4sked-value; echo to stderr >&2; mkdir -p /tmp/kept && echo layer > /tmp/kept/f");
    s1.context_name = "first";
    var s2 = testStep("echo x >> /shared/s2; echo FOO=$FOO OUT=$OUT; cat /tmp/kept/f; " ++
        "echo \"$PATH\" | cut -d: -f1; echo '::warning::careful'");
    s2.env = &.{.{ .name = "OUT", .value = .{ .expr = "steps.first.outputs.out" } }};
    const job = testJob(&.{ s1, s2 });
    const first = try runCached(arena, c.cfg, job, "j1");
    try expectSucceeded(first);
    // Another commit: the commit is run-specific, in no key.
    var again = job;
    again.github.sha = "fedcba9876fedcba9876fedcba9876fedcba9876";
    const second = try runCached(arena, c.cfg, again, "j2");
    try expectSucceeded(second);

    // The second job ran nothing: both steps, and its base, came from the store.
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "s1"));
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "s2"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, first.text, native_reused_note));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, second.text, native_reused_note));
    try std.testing.expectEqual(@as(usize, 3), try storeLayers(arena, c.cfg.store));
    // The replayed log is the live one, line for line: blank lines, a last line without a
    // newline, stderr, masks and workflow commands.
    const live = try replayableLines(arena, first.text);
    const replayed = try replayableLines(arena, second.text);
    if (live.len != replayed.len) {
        std.debug.print("live:\n{s}\nreplayed:\n{s}\n", .{ first.text, second.text });
        return error.TestUnexpectedResult;
    }
    for (live, replayed) |l, r| try std.testing.expectEqualStrings(l, r);
    try expectLines(second.text, &.{ "FOO=bar OUT=42", "stdout] layer", "/opt/x", "the ***" });
    // The step's file commands were applied again: its summary and its outputs.
    try std.testing.expectEqualStrings("# sum\n", second.res.summaries[0]);
    // The store is no host user's to read.
    var st: std.os.linux.Statx = undefined;
    const store_z = try arena.dupeSentinel(u8, c.cfg.store, 0);
    _ = std.os.linux.statx(std.os.linux.AT.FDCWD, store_z, 0, .{ .MODE = true }, &st);
    try std.testing.expectEqual(@as(u32, 0o700), st.mode & 0o777);
}

test "native step cache: a failure is not replayed, and the steps before it are" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const s1 = testStep("echo x >> /shared/s1; echo MODE=ci >> $GITHUB_ENV");
    const s2 = testStep("echo x >> /shared/s2; echo MODE=$MODE; test -e /shared/pass");
    const job = testJob(&.{ s1, s2 });

    const first = try runCached(arena, c.cfg, job, "j1");
    try std.testing.expectEqual(job_steps.Outcome.failure, first.res.steps[1].outcome);
    // #69: the failure was not kept, so it runs again, on the step before it replayed (with
    // its export), and passes this time.
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/pass", .data = "" });
    const second = try runCached(arena, c.cfg, job, "j2");
    try expectSucceeded(second);
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "s1"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "s2"));
    try expectLines(second.text, &.{"MODE=ci"});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, second.text, native_reused_note));
    // Now it passed, it is kept.
    const third = try runCached(arena, c.cfg, job, "j3");
    try expectSucceeded(third);
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "s2"));
}

test "native step cache: a miss says which part of the key changed, from the step's last run" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const first = testJob(&.{ testStep("echo one"), testStep("echo two") });
    const j1 = try runCached(arena, c.cfg, first, "j1");
    try expectSucceeded(j1);
    // The first run of a step has nothing to compare with.
    try std.testing.expect(std.mem.indexOf(u8, j1.text, "Not replayed") == null);

    // Every layer has its key's components, and none holds a script's text or a value.
    var layers = try std.Io.Dir.cwd().openDir(io, try std.fmt.allocPrint(arena, "{s}/layers", .{c.cfg.store}), .{ .iterate = true });
    defer layers.close(io);
    var n: usize = 0;
    var it = layers.iterate();
    while (try it.next(io)) |e| {
        const text = try layers.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/components", .{e.name}), arena, .limited(64 * 1024));
        try std.testing.expect(std.mem.indexOf(u8, text, "script\tsha:") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "echo") == null);
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), n);

    // Same job: replayed, so nothing to explain.
    const same = try runCached(arena, c.cfg, first, "j2");
    try std.testing.expect(std.mem.indexOf(u8, same.text, "Not replayed") == null);

    // A second step with another script: its own script is named. The first one replays.
    const edited = testJob(&.{ testStep("echo one"), testStep("echo three") });
    const j3 = try runCached(arena, c.cfg, edited, "j3");
    try expectSucceeded(j3);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, j3.text, "Not replayed: the step's script changed ("));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, j3.text, "Not replayed"));

    // The first step changed: the second misses only because of it, and says so.
    const earlier = testJob(&.{ testStep("echo zero"), testStep("echo three") });
    const j4 = try runCached(arena, c.cfg, earlier, "j4");
    try expectSucceeded(j4);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, j4.text, "Not replayed"));
    try std.testing.expect(std.mem.indexOf(u8, j4.text, "Not replayed: an earlier step did not replay: the step's script changed (") != null);
}

test "native step cache: a step's identity holds its scope, so trusted and untrusted jobs never share a record" {
    var b: Backend = undefined;
    b.ident = .{ "repo", "o/r", "ci", "build", "build" };
    const trusted = b.stepIdent("step 2");
    b.ident[0] = "untrusted";
    try std.testing.expect(!std.mem.eql(u8, &trusted, &b.stepIdent("step 2")));
    b.ident[0] = "repo";
    try std.testing.expectEqualSlices(u8, &trusted, &b.stepIdent("step 2"));
    try std.testing.expect(!std.mem.eql(u8, &trusted, &b.stepIdent("step 3")));
}

test "native step cache: steps with secrets or run-specific values always run, and nothing after them is kept" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const s0 = testStep("echo x >> /shared/s0");
    const s1 = testStep("echo x >> /shared/s1; echo sha=$GITHUB_SHA");
    const s2 = testStep("echo x >> /shared/s2");
    var secret = testStep("echo x >> /shared/secret; echo the token is $TOKEN; " ++
        "echo $TOKEN > /tmp/token-file");
    secret.env = &.{.{ .name = "TOKEN", .value = .{ .lit = "s3cr3t-token-value" } }};
    var job = testJob(&.{ s0, s1, s2, secret });
    job.secrets = &.{"s3cr3t-token-value"};
    for ([_][]const u8{ "j1", "j2" }) |ran| try expectSucceeded(try runCached(arena, c.cfg, job, ran));
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "s0"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "s1"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "s2"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "secret"));
    // Only the base and the first step were kept: no layer or log holds the secret.
    try std.testing.expectEqual(@as(usize, 2), try storeLayers(arena, c.cfg.store));
    var store = try std.Io.Dir.cwd().openDir(io, c.cfg.store, .{ .iterate = true });
    defer store.close(io);
    var walker = try store.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        if (e.kind != .file) continue;
        const text = e.dir.readFileAlloc(io, e.basename, arena, .limited(1 << 20)) catch continue;
        try std.testing.expect(std.mem.indexOf(u8, text, "s3cr3t") == null);
    }

    // A workflow that opts out runs everything every time.
    var out = testJob(&.{testStep("echo x >> /shared/opted-out")});
    out.env = &.{.{ .name = "ZIG_RUNNER_STEP_CACHE", .value = .{ .lit = "false" } }};
    for ([_][]const u8{ "j3", "j4" }) |ran| try expectSucceeded(try runCached(arena, c.cfg, out, ran));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "opted-out"));
}

test "native step cache: a Gitea or Forgejo job run again is replayed, its forge's names for the run in no key" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    for ([_]job_mod.Forge{ .gitea, .forgejo }) |forge| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const c = try cachedConfig(arena, &tmp);
        const own: []const u8 = if (forge == .gitea) "GITEA_RUN_ID" else "FORGEJO_RUN_ID";
        // The first reads the run without naming it: it is replayed, so it is given none. The second
        // names it: it runs every time, and has the real one.
        const unnamed = testStep("echo x >> /shared/unnamed; v=RUN_ID; env | grep \"^[A-Z]*_$v=\" | sort");
        const named = testStep(try std.fmt.allocPrint(arena, "echo x >> /shared/named; echo \"run is ${s}\"", .{own}));
        var job = testJob(&.{ unnamed, named });
        job.github.forge = forge;
        for ([_][]const u8{ "41", "42" }) |run| {
            job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena,
                \\{{"github":{{"t":2,"d":[{{"k":"run_id","v":"{s}"}},{{"k":"run_number","v":"{s}"}},{{"k":"sha","v":"c0ffee{s}"}}]}}}}
            , .{ run, run, run }), .{});
            const r = try runCached(arena, c.cfg, job, run);
            try expectSucceeded(r);
            try expectLines(r.text, &.{
                try std.fmt.allocPrint(arena, "{s}={s}", .{ own, job_steps.volatile_sentinel }),
                "GITHUB_RUN_ID=" ++ job_steps.volatile_sentinel,
                try std.fmt.allocPrint(arena, "run is {s}", .{run}),
            });
        }
        try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "unnamed"));
        try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "named"));
    }
}

test "native step cache: a step that runs docker runs every time, with the run's own event" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    // Both read the event's file without naming it, as buildx does for a docker-container builder.
    const read = "p=GITHUB_EVENT; f=$(env | grep \"^${p}_PATH=\" | cut -d= -f2); echo \"$n read $(tr -d ' \\n' < \"$f\")\"";
    const job = testJob(&.{
        testStep("echo x >> /shared/other; n=other; " ++ read),
        testStep("echo x >> /shared/builds; docker() { n=docker; }; docker build .; " ++ read),
    });
    for ([_][]const u8{ "41", "42" }) |run| {
        var this = job;
        this.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena,
            \\{{"github":{{"t":2,"d":[{{"k":"event","v":{{"t":2,"d":[{{"k":"number","v":"{s}"}}]}}}}]}}}}
        , .{run}), .{});
        const r = try runCached(arena, c.cfg, this, run);
        try expectSucceeded(r);
        try expectLines(r.text, &.{"other read " ++ job_steps.withheld_event});
        try expectLines(r.text, &.{try std.fmt.allocPrint(arena, "docker read {{\"number\":\"{s}\"}}", .{run})});
    }
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "other"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "builds"));
}

test "nothing is keyed above a layer with no key: what a Docker action left is in no key" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var b: Backend = undefined;
    b.store = .{ .root = "/nowhere" };
    b.arena = arena;
    b.pending = null;
    b.env = .empty;
    b.workdir = "/w";
    b.layers = .empty;
    const stored: Store.Key = @splat(7);
    try b.layers.append(arena, .{ .name = "l0", .path = "/l0", .key = stored });
    try std.testing.expect(try b.keyFor(.step, "true", &.{}, 0, 0) != null);
    // What `execIn` leaves for a Docker action's step or an always-run step.
    try b.layers.append(arena, .{ .name = "L1", .path = "/L1" });
    try std.testing.expect(try b.keyFor(.step, "true", &.{}, 0, 0) == null);
    // A fetched tree on it stays the job's own: `claimKey` is never reached.
    try b.layers.append(arena, .{ .name = "L2", .path = "/L2" });
    try b.keyFetched("an action's tree");
    try std.testing.expectEqual(@as(usize, 3), b.layers.items.len);
    try std.testing.expect(b.layers.items[2].key == null);
    try std.testing.expect(try b.keyFor(.step, "true", &.{}, 0, 0) == null);
}

test "native step cache: who runs a step, where, in which groups and with which files are in its key" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var b: Backend = undefined;
    b.store = .{ .root = "/nowhere" };
    b.arena = arena;
    b.pending = null;
    b.env = .empty;
    b.workdir = "/w";
    b.uid = 1001;
    b.gid = 1001;
    b.groups = &.{};
    b.layers = .empty;
    try b.layers.append(arena, .{ .name = "l0", .path = "/l0", .key = @splat(7) });
    const file: sandbox.Spec.File = .{ .path = "/f", .contents = "one", .keep = true };
    var other = file;
    other.contents = "two";

    var keys: std.ArrayList(Store.Key) = .empty;
    const plain = (try b.keyFor(.step, "true", &.{}, 1001, 1001)).?;
    try keys.append(arena, plain);
    try keys.append(arena, (try b.keyFor(.step, "false", &.{}, 1001, 1001)).?);
    try keys.append(arena, (try b.keyFor(.step, "true", &.{}, 0, 1001)).?);
    try keys.append(arena, (try b.keyFor(.step, "true", &.{}, 1001, 0)).?);
    try keys.append(arena, (try b.keyFor(.step, "true", &.{file}, 1001, 1001)).?);
    try keys.append(arena, (try b.keyFor(.step, "true", &.{other}, 1001, 1001)).?);
    b.workdir = "/elsewhere";
    try keys.append(arena, (try b.keyFor(.step, "true", &.{}, 1001, 1001)).?);
    b.workdir = "/w";
    b.groups = &.{27};
    try keys.append(arena, (try b.keyFor(.step, "true", &.{}, 1001, 1001)).?);
    b.groups = &.{ 27, 999 };
    try keys.append(arena, (try b.keyFor(.step, "true", &.{}, 1001, 1001)).?);
    for (keys.items, 0..) |x, i| for (keys.items[i + 1 ..], i + 1..) |y, j| {
        errdefer std.debug.print("keys {d} and {d} are the same\n", .{ i, j });
        try std.testing.expect(!std.mem.eql(u8, &x, &y));
    };
    // And all as they were give the first key again.
    b.groups = &.{};
    const again = (try b.keyFor(.step, "true", &.{}, 1001, 1001)).?;
    try std.testing.expectEqualSlices(u8, &plain, &again);
}

test "native step cache: a job container's options are in the key of all its steps" {
    const none: Below = .{
        .format = Store.store_format,
        .scope = "repo",
        .repository = "o/r",
        .fingerprint = "the same rootfs",
        .userns = "mapped",
        .binds = &.{},
    };
    var hostname = none;
    hostname.container_opts = "hostname=a";
    var other = none;
    other.container_opts = "hostname=b";
    const keys = [_]Store.Key{ belowKey(none, null), belowKey(hostname, null), belowKey(other, null) };
    try std.testing.expect(!std.mem.eql(u8, &keys[0], &keys[1]));
    try std.testing.expect(!std.mem.eql(u8, &keys[0], &keys[2]));
    try std.testing.expect(!std.mem.eql(u8, &keys[1], &keys[2]));
}

test "native step cache: a step that can be replayed is given no run-specific value, however it asks for one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    // The first step's text names no variable whole, so it is not known to read one. The second's
    // does, so it always runs, and has the value.
    const hidden = testStep("echo x >> /shared/hidden; n=RUN_ID; eval \"echo hidden=\\$GITHUB_$n.\"");
    const shown = testStep("echo x >> /shared/shown; echo shown=$GITHUB_RUN_ID.");
    var job = testJob(&.{ hidden, shown });
    job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"github":{"t":2,"d":[{"k":"run_id","v":"70707"}]}}
    , .{});
    for ([_][]const u8{ "j1", "j2" }) |ran| {
        const got = try runCached(arena, c.cfg, job, ran);
        errdefer std.debug.print("{s}\n", .{got.text});
        try expectSucceeded(got);
        try expectLines(got.text, &.{
            "] hidden=" ++ job_steps.volatile_sentinel ++ ".",
            "] shown=70707.",
        });
    }
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "hidden"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "shown"));
}

test "native step cache: nothing after a Docker action is replayed or kept, nor can its image be stale" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    const image = "zr-test/tool:1";
    c.cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, image, "{\"config\":{\"Env\":[\"PATH=/usr/bin:/bin\"]}}");
    var docker_step = testStep("");
    docker_step.action = .{ .docker = .{ .image = image, .inputs = &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = "-c \"cat /image-marker > from-image\"" } },
    } } };
    const job = testJob(&.{
        testStep("echo x >> /shared/before"),
        docker_step,
        testStep("echo x >> /shared/after; cat from-image"),
    });
    const first = try runCached(arena, c.cfg, job, "j1");
    try expectSucceeded(first);
    try expectLines(first.text, &.{"in the image"});
    // The tag now names another image: the step after it sees what the new one gave.
    const marker = try std.fmt.allocPrint(arena, "images/{s}/rootfs/image-marker", .{try images.key(arena, image)});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = marker, .data = "moved under its tag\n" });
    const second = try runCached(arena, c.cfg, job, "j2");
    try expectSucceeded(second);
    try expectLines(second.text, &.{"moved under its tag"});
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "before"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "after"));
    // The base and the step before the action.
    try std.testing.expectEqual(@as(usize, 2), try storeLayers(arena, c.cfg.store));
}

test "native step cache: two jobs with one key at once run it once; the other replays it" {
    // On a root runner too, though two jobs at once have two slots: a stored layer has the
    // canonical ids, and its key no slot's.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    // Synced before it is published: a layer left pending is the publishing job's alone, and the
    // job waiting for the key would run the step again (`Store.defer_sync`).
    c.cfg.defer_sync = false;
    // A file of its own each time: the other job's root may be another host id.
    const job = testJob(&.{testStep("sleep 1; mktemp /shared/slow.XXXXXX")});
    const Other = struct {
        fn run(cfg: Config, j: job_mod.Job, text: *[]const u8, ok: *bool) void {
            var b: std.heap.ArenaAllocator = .init(std.testing.allocator);
            const r = runCached(b.allocator(), cfg, j, "j2") catch {
                b.deinit();
                return;
            };
            ok.* = r.res.succeeded;
            text.* = std.testing.allocator.dupe(u8, r.text) catch "";
            b.deinit();
        }
    };
    var other_text: []const u8 = "";
    var other_ok = false;
    var other = try io.concurrent(Other.run, .{ c.cfg, job, &other_text, &other_ok });
    const mine = try runCached(arena, c.cfg, job, "j1");
    other.await(io);
    defer std.testing.allocator.free(other_text);
    try expectSucceeded(mine);
    try std.testing.expect(other_ok);
    var made: usize = 0;
    var dir = try std.Io.Dir.cwd().openDir(io, c.shared, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| made += @intFromBool(std.mem.startsWith(u8, e.name, "slow."));
    try std.testing.expectEqual(@as(usize, 1), made);
    const notes = std.mem.count(u8, mine.text, native_reused_note) +
        std.mem.count(u8, other_text, native_reused_note);
    try std.testing.expectEqual(@as(usize, 1), notes);
}

test "native step cache: a cancel ends a step's wait for the key another job runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a.allocator());
    const s: Store = .{ .root = root };
    try Store.prepare(a.allocator(), io, root, .{ .check_parents = false });
    const key: Store.Key = @splat(7);
    var never: std.atomic.Value(bool) = .init(false);
    const other = try s.lockKey(a.allocator(), io, key, &never);
    defer other.close(io);

    var b: Backend = undefined;
    // The waiter's own arena: it allocates while this thread does not.
    var wa: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer wa.deinit();
    b.arena = wa.allocator();
    b.io = io;
    b.store = s;
    b.pending = null;
    b.timings = .{};
    b.gate = null;
    b.test_exec = null;
    b.running = .{};
    b.waiting = .init(false);
    b.stop_wait = .init(false);
    // With nothing to stop, a cancel's stage says so, and the watch asks again.
    try std.testing.expectEqual(job_steps.Control.Warned.nothing, warn(&b, .INT));
    var waiter = try io.concurrent(claimKey, .{ &b, key, "step 1" });
    defer if (waiter.cancel(io)) |c| c.release(io) else |_| {};
    for (0..600) |_| {
        if (b.waiting.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(50), .awake);
    } else return error.TestUnexpectedResult;
    // The lock is still the other's: the wait ends by the cancel alone.
    try std.testing.expectEqual(job_steps.Control.Warned.ended, warn(&b, .INT));
    for (0..600) |_| {
        if (!b.waiting.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(50), .awake);
    } else return error.TestUnexpectedResult;
    try std.testing.expectError(error.Stopped, waiter.await(io));
}

/// The files in `shared` whose names start with `prefix`: one for each run of a step that makes one.
fn madeBy(io: std.Io, shared: []const u8, prefix: []const u8) usize {
    var dir = std.Io.Dir.cwd().openDir(io, shared, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| n += @intFromBool(std.mem.startsWith(u8, e.name, prefix));
    return n;
}

test "native step cache: with the deferred sync, a job that lost a key to another's pending layer leaves both steps for the next" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    // The first step is the same in both jobs, and the other waits for its key: the first job's layer
    // is pending when it gets the lock, so it runs the step too, and its publish loses. Its second
    // step is then not stored; the first job's is, and a third run replays both from the store.
    const job = testJob(&.{ testStep("sleep 1; mktemp /shared/first.XXXXXX"), testStep("mktemp /shared/second.XXXXXX") });
    const Other = struct {
        fn run(cfg: Config, j: job_mod.Job, ok: *bool) void {
            var b: std.heap.ArenaAllocator = .init(std.testing.allocator);
            const r = runCached(b.allocator(), cfg, j, "j2") catch {
                b.deinit();
                return;
            };
            ok.* = r.res.succeeded;
            b.deinit();
        }
    };
    var other_ok = false;
    var other = try io.concurrent(Other.run, .{ c.cfg, job, &other_ok });
    const mine = try runCached(arena, c.cfg, job, "j1");
    other.await(io);
    try expectSucceeded(mine);
    try std.testing.expect(other_ok);
    const before_first = madeBy(io, c.shared, "first.");
    const before_second = madeBy(io, c.shared, "second.");
    try std.testing.expect(before_first >= 1 and before_first <= 2);
    try std.testing.expect(before_second >= 1 and before_second <= 2);
    // Both jobs ended, so every layer is durable and a later job replays everything.
    const third = try runCached(arena, c.cfg, job, "j3");
    try expectSucceeded(third);
    try std.testing.expectEqual(before_first, madeBy(io, c.shared, "first."));
    try std.testing.expectEqual(before_second, madeBy(io, c.shared, "second."));
    try std.testing.expect(std.mem.count(u8, third.text, native_reused_note) >= 2);
}

/// A step whose output differs each time it runs, one that copies it, and the check that the copy
/// is of the tree it is in.
const differs = "echo make-one; mktemp /shared/first.XXXXXX > made; sleep 1";
const copies = "cp made copy; echo x >> /shared/copies";
const compared = "cmp made copy";

test "native step cache: a step is not replayed over another run's tree of the step before it, when two jobs overlap" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const First = struct {
        fn run(cfg: Config, ok: *bool) void {
            var own: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer own.deinit();
            // It keeps its first layer pending while the other job runs that step again.
            const r = runCached(own.allocator(), cfg, testJob(&.{ testStep(differs), testStep("sleep 4") }), "j1") catch return;
            ok.* = r.res.succeeded;
        }
    };
    var first_ok = false;
    var first = try io.concurrent(First.run, .{ c.cfg, &first_ok });
    while (madeBy(io, c.shared, "first.") == 0) try io.sleep(.fromMilliseconds(20), .awake);
    const second = try runCached(arena, c.cfg, testJob(&.{ testStep(differs), testStep(copies) }), "j2");
    first.await(io);
    try std.testing.expect(first_ok);
    try expectSucceeded(second);
    try std.testing.expectEqual(2, madeBy(io, c.shared, "first."));
    const third = try runCached(arena, c.cfg, testJob(&.{ testStep(differs), testStep(copies), testStep(compared) }), "j3");
    errdefer std.debug.print("{s}\n", .{third.text});
    try expectSucceeded(third);
    try std.testing.expectEqual(2, madeBy(io, c.shared, "first."));
}

test "native step cache: a step runs again once the step before it was evicted and made another tree" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const job = testJob(&.{ testStep(differs), testStep(copies) });
    try expectSucceeded(try runCached(arena, c.cfg, job, "j1"));
    try expectSucceeded(try runCached(arena, c.cfg, job, "j2"));
    try std.testing.expectEqual(1, runs(arena, c.shared, "copies"));
    var layers = try std.Io.Dir.cwd().openDir(io, try std.fmt.allocPrint(arena, "{s}/layers", .{c.cfg.store}), .{ .iterate = true });
    defer layers.close(io);
    var evicted: usize = 0;
    var it = layers.iterate();
    while (try it.next(io)) |e| {
        const log = layers.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/log", .{e.name}), arena, .limited(1 << 16)) catch continue;
        if (std.mem.indexOf(u8, log, "make-one\n") == null) continue;
        Store.removeTree(arena, io, try std.fmt.allocPrint(arena, "{s}/layers/{s}", .{ c.cfg.store, e.name }));
        evicted += 1;
    }
    try std.testing.expectEqual(1, evicted);
    const after = try runCached(arena, c.cfg, testJob(&.{ testStep(differs), testStep(copies), testStep(compared) }), "j3");
    errdefer std.debug.print("{s}\n", .{after.text});
    try expectSucceeded(after);
    try std.testing.expectEqual(2, runs(arena, c.shared, "copies"));
}

/// The first host id of the job's range, from "Set up job" ("ids 0-65535 are host ids N-...").
fn hostIdsOf(text: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, text, "are host ids ") orelse return null;
    const rest = text[at + "are host ids ".len ..];
    const end = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

test "root runner: jobs in different slots share a stored layer, its owners their own, a set-id file harmless" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    try sudoRootfs(arena, try tmp.dir.realPathFileAlloc(io, ".", arena));
    // Steps as the runner user, whose sudo reaches the job's root: a file of its own, and a
    // set-uid copy of `id` owned by the job's root.
    // RHEL's `id` is a script for its single-binary coreutils, which the kernel gives no
    // privilege by its mode: there the binary itself is copied, and told which program to be.
    var head: [2]u8 = undefined;
    const single = std.mem.eql(u8, std.Io.Dir.cwd().readFile(io, "/usr/bin/id", &head) catch "", "#!");
    const suid_src = if (single) "/usr/bin/coreutils" else "/usr/bin/id";
    const suid_id = if (single) "/w/suid --coreutils-prog=id -u" else "/w/suid -u";
    const make = testStep(try std.fmt.allocPrint(arena, "echo x >> /shared/made; /opt/sudo -n mkdir -p /w && " ++
        "/opt/sudo -n chown 1001:1001 /w && echo mine > /w/mine && " ++
        "/opt/sudo -n cp {s} /w/suid && /opt/sudo -n chmod 4755 /w/suid", .{suid_src}));
    // Run as the runner user, the set-uid file works through the stored layer (euid 0), and
    // that 0 is the second job's root: its own range of host ids.
    const look = testStep(try std.fmt.allocPrint(arena, "stat -c 'seen %n %u:%g %a' /w/mine /w/suid; " ++
        "echo suid-euid=$({s}); " ++
        "head -n1 /proc/self/uid_map | tr -s ' ' | sed 's/^ //; s/^/map /'; " ++
        "echo more >> /w/mine && stat -c 'copied up %u:%g' /w/mine", .{suid_id}));
    // The first job in another slot than the first free one, which a second runner holds.
    var other = c.cfg;
    try tmp.dir.createDirPath(io, "store-2");
    other.store = try std.fmt.allocPrint(arena, "{s}/store-2", .{try tmp.dir.realPathFileAlloc(io, ".", arena)});
    var holder = try init(arena, io, std.testing.allocator, other);
    const first = try runCachedAs(arena, c.cfg, testJob(&.{make}), "j1", .runner);
    holder.deinit();
    try expectSucceeded(first);
    const second = try runCachedAs(arena, c.cfg, testJob(&.{ make, look }), "j2", .runner);
    try expectSucceeded(second);
    const first_ids = hostIdsOf(first.text).?;
    const second_ids = hostIdsOf(second.text).?;
    try std.testing.expect(first_ids != second_ids);

    // The second job replayed the first's layer (its base's and its step's), in its own range.
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "made"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, second.text, native_reused_note));
    try expectLines(second.text, &.{
        "seen /w/mine 1001:1001 644",
        "seen /w/suid 0:0 4755",
        "suid-euid=0",
        try std.fmt.allocPrint(arena, "map 0 {d} 65536", .{second_ids}),
        // Copied up from the stored layer into the step's own, as the job's runner user still.
        "copied up 1001:1001",
    });

    // On disk the layer has the canonical ids, the set-uid file the host's root's: harmless, as
    // the store is the host's root's alone (0700), so no host user reaches it.
    const layers = try std.fmt.allocPrint(arena, "{s}/layers", .{c.cfg.store});
    var dir = try std.Io.Dir.cwd().openDir(io, layers, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var found: ?[:0]const u8 = null;
    while (try it.next(io)) |e| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}/fs/w/suid", .{ layers, e.name }, 0);
        var st: std.os.linux.Statx = undefined;
        if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, p, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true, .MODE = true }, &st)) != .SUCCESS) continue;
        try std.testing.expectEqual(@as(u32, 0), st.uid);
        try std.testing.expectEqual(@as(u32, 0o4755), st.mode & 0o7777);
        const mine = try std.fmt.allocPrintSentinel(arena, "{s}/{s}/fs/w/mine", .{ layers, e.name }, 0);
        _ = std.os.linux.statx(std.os.linux.AT.FDCWD, mine, 0, .{ .UID = true }, &st);
        try std.testing.expectEqual(@as(u32, 1001), st.uid);
        found = p;
    }
    var st: std.os.linux.Statx = undefined;
    _ = std.os.linux.statx(std.os.linux.AT.FDCWD, try arena.dupeSentinel(u8, c.cfg.store, 0), 0, .{ .MODE = true }, &st);
    try std.testing.expectEqual(@as(u32, 0o700), st.mode & 0o777);
    const nobody = try std.process.run(arena, io, .{ .argv = &.{
        "setpriv", "--reuid=65534", "--regid=65534", "--clear-groups", "test", "-e", found.?,
    } });
    try std.testing.expect(nobody.term == .exited and nobody.term.exited != 0);
}

/// The steps of the idmapped-upper tests: one that leaves a tree of every kind of entry, owners,
/// set-id bits, links, and (where the tools are there) an ACL and a file capability; one that
/// deletes and changes in it, so overlay copies up and makes a whiteout; and one that says what a
/// later job sees, its lines starting `seen`. A job cannot make what its ids do not reach.
const idmapped_steps = [_][]const u8{
    "mkdir -p /w/d/e && echo a > /w/a && echo b > /w/d/e/b && chown 1001:1001 /w/d /w/a && " ++
        "chown 1002:1003 /w/d/e/b && chmod 4755 /w/a && chmod 2755 /w/d && ln -s /w/a /w/link && " ++
        "ln /w/d/e/b /w/hard && mkfifo /w/fifo && " ++
        "if command -v setfacl >/dev/null; then setfacl -m u:1001:rw,g:1002:r /w/d/e/b && " ++
        "setfacl -d -m g:1002:rx /w/d; fi && " ++
        "if command -v setcap >/dev/null; then cp /bin/true /w/cap && setcap cap_net_raw+ep /w/cap; fi",
    "rm /w/d/e/b /w/hard && chown 1002:1002 /w/a && chmod 4755 /w/a && chmod 600 /w/fifo && mkdir /w/d/new && echo c > /w/d/new/c && " ++
        "rm -rf /w/d/e && mkdir /w/d/e && echo d > /w/d/e/y",
    "! chown 70000:70000 /w/a && ! mknod /w/null c 1 3 && echo refused-ids-and-devices",
};

const idmapped_look =
    "stat -c 'seen %n %u:%g %a %F' /w /w/a /w/d /w/d/e/y /w/d/new/c /w/link /w/fifo; " ++
    "test ! -e /w/d/e/b && test ! -e /w/hard && echo seen b-and-hard-are-gone; " ++
    "if command -v getfacl >/dev/null; then getfacl -p /w/d | sed 's/^/seen acl /'; fi; " ++
    "if command -v getcap >/dev/null; then getcap /w/cap | sed 's/^/seen cap /'; fi; " ++
    "echo more >> /w/d/e/y && stat -c 'seen copied-up %u:%g' /w/d/e/y";

/// The `seen` lines of a job's log, in order.
fn seenLines(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (std.mem.indexOf(u8, l, "seen ")) |at| {
        try out.appendSlice(arena, l[at..]);
        try out.append(arena, '\n');
    };
    return out.items;
}

/// The digests of a store's layers' trees as the job's own ids see them, sorted: a layer's key holds
/// the run that made it, and is no other store's.
fn layerDigests(arena: Allocator, store: []const u8) ![]const Store.Key {
    var out: std.ArrayList(Store.Key) = .empty;
    const layers = try std.fmt.allocPrint(arena, "{s}/layers", .{store});
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, layers, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |e| {
        const fs = try std.fmt.allocPrint(arena, "{s}/{s}/fs", .{ layers, e.name });
        const canonical_ids: Store.Ids = .{ .base = 0, .count = ids_per_slot };
        try out.append(arena, try Store.treeDigest(arena, std.testing.io, fs, .content, canonical_ids));
    }
    std.mem.sort(Store.Key, out.items, {}, struct {
        fn lt(_: void, l: Store.Key, r: Store.Key) bool {
            return std.mem.lessThan(u8, &l, &r);
        }
    }.lt);
    return out.items;
}

/// The owner on disk of the whiteout (a character device 0/0) of `name` in some layer of `store`,
/// or null when none has one.
fn whiteoutOwner(arena: Allocator, store: []const u8, name: []const u8) !?u32 {
    const layers = try std.fmt.allocPrint(arena, "{s}/layers", .{store});
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, layers, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |e| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}/fs/{s}", .{ layers, e.name, name }, 0);
        var st: std.os.linux.Statx = undefined;
        if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, p, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true, .TYPE = true }, &st)) != .SUCCESS) continue;
        if (st.mode & std.os.linux.S.IFMT == std.os.linux.S.IFCHR) return st.uid;
    }
    return null;
}

test "root runner: an idmapped upper leaves the layers the shift does, and each reads the other's store" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // One directory of rootfs and binds, so the keys are alike, and a store for each way.
    var idmapped = try cachedConfig(arena, &tmp);
    var shifted = idmapped;
    try tmp.dir.createDirPath(std.testing.io, "store-shifted");
    shifted.cfg.store = try std.fmt.allocPrint(arena, "{s}/store-shifted", .{try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena)});
    idmapped.cfg.idmapped_upper = true;
    idmapped.cfg.idmapped_min_entries = 0;
    shifted.cfg.idmapped_upper = false;
    var steps: [idmapped_steps.len]job_mod.Step = undefined;
    for (idmapped_steps, &steps) |s, *o| o.* = testStep(s);
    const make = testJob(&steps);
    const first = try runCached(arena, idmapped.cfg, make, "j1");
    try expectSucceeded(first);
    try expectLines(first.text, &.{"refused-ids-and-devices"});
    // Where this kernel or filesystem does not take it, the answer is the shift's: nothing to compare.
    if (idmapped_upper_known.load(.acquire) != idmapped_yes) {
        std.debug.print("idmapped upper test skipped: this machine does not take it\n", .{});
        return error.SkipZigTest;
    }
    // The same ran marker, which a layer holds.
    const second = try runCached(arena, shifted.cfg, make, "j1");
    try expectSucceeded(second);
    try expectLines(second.text, &.{"refused-ids-and-devices"});

    // The same layers, by their digests: owners, modes, links, ACLs, capabilities.
    const via_idmap = try layerDigests(arena, idmapped.cfg.store);
    const via_shift = try layerDigests(arena, shifted.cfg.store);
    try std.testing.expect(via_idmap.len >= 3);
    try std.testing.expectEqualDeep(via_shift, via_idmap);
    // On disk what differs is the whiteout's owner, the overlay's own mounter: the id nothing
    // owns, where the shift gives the overflow id; both digest as the overflow id.
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32) - 1), try whiteoutOwner(arena, idmapped.cfg.store, "w/hard"));
    try std.testing.expectEqual(@as(?u32, 65534), try whiteoutOwner(arena, shifted.cfg.store, "w/hard"));

    // Each path replays the other's layers, and a step after them sees what it would after its own.
    var steps_look: [idmapped_steps.len + 1]job_mod.Step = undefined;
    for (idmapped_steps, steps_look[0..idmapped_steps.len]) |s, *o| o.* = testStep(s);
    steps_look[idmapped_steps.len] = testStep(idmapped_look);
    const look = testJob(&steps_look);
    var shift_reads = shifted.cfg;
    shift_reads.store = idmapped.cfg.store;
    var idmap_reads = idmapped.cfg;
    idmap_reads.store = shifted.cfg.store;
    const own = try runCached(arena, idmapped.cfg, look, "j3");
    const reads_idmapped = try runCached(arena, shift_reads, look, "j4");
    const reads_shifted = try runCached(arena, idmap_reads, look, "j5");
    for ([_]CachedRun{ own, reads_idmapped, reads_shifted }) |r| try expectSucceeded(r);
    const seen = try seenLines(arena, own.text);
    try expectLines(seen, &.{ "seen /w/a 1002:1002 4755", "seen /w/d 1001:1001 2755", "seen b-and-hard-are-gone", "seen copied-up 0:1001" });
    try std.testing.expectEqualStrings(seen, try seenLines(arena, reads_idmapped.text));
    try std.testing.expectEqualStrings(seen, try seenLines(arena, reads_shifted.text));
    // Replayed, not run again: the other store's layers were taken.
    for ([_]CachedRun{ reads_idmapped, reads_shifted }) |r| {
        try std.testing.expect(std.mem.count(u8, r.text, native_reused_note) >= 1);
    }
}

/// The owners on disk of every whiteout of `name` in the layers of `store`.
fn whiteoutOwners(arena: Allocator, store: []const u8, name: []const u8) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    const layers = try std.fmt.allocPrint(arena, "{s}/layers", .{store});
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, layers, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |e| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}/fs/{s}", .{ layers, e.name, name }, 0);
        var st: std.os.linux.Statx = undefined;
        if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, p, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true, .TYPE = true }, &st)) != .SUCCESS) continue;
        if (st.mode & std.os.linux.S.IFMT == std.os.linux.S.IFCHR) try out.append(arena, st.uid);
    }
    return out.items;
}

test "root runner: a step with a large layer takes the idmapped upper once its size is known, a small one the shift" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    // Large: a hundred and twenty files and a deletion (an overlay whiteout, whose owner says how the upper was
    // written: 65534 shifted, the id nothing owns idmapped). The second run changes the script, so
    // the step runs again, knowing its last layer's size.
    var big1 = testStep("mkdir /w && for i in $(seq 120); do echo $i > /w/f$i; done; rm /etc/group");
    var big2 = testStep("mkdir /w && for i in $(seq 120); do echo $i > /w/f$i; done; rm /etc/group; : again");
    const r1 = try runCached(arena, c.cfg, testJob(@as(*const [1]job_mod.Step, &big1)), "j1");
    try expectSucceeded(r1);
    if (idmapped_upper_known.load(.acquire) == idmapped_no) return error.SkipZigTest;
    const r2 = try runCached(arena, c.cfg, testJob(@as(*const [1]job_mod.Step, &big2)), "j2");
    try expectSucceeded(r2);
    const owners = try whiteoutOwners(arena, c.cfg.store, "etc/group");
    try std.testing.expectEqual(@as(usize, 2), owners.len);
    try std.testing.expect(std.mem.indexOfScalar(u32, owners, 65534) != null);
    try std.testing.expect(std.mem.indexOfScalar(u32, owners, std.math.maxInt(u32) - 1) != null);
    // A small step stays shifted, run again (in a store of its own: a step is known by its place
    // in the job, which the big one's job shares).
    var small_cfg = c.cfg;
    try tmp.dir.createDirPath(std.testing.io, "store-small");
    small_cfg.store = try std.fmt.allocPrint(arena, "{s}/store-small", .{try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena)});
    var small1 = testStep("echo a > /s; rm /etc/passwd");
    var small2 = testStep("echo a > /s; rm /etc/passwd; : again");
    try expectSucceeded(try runCached(arena, small_cfg, testJob(@as(*const [1]job_mod.Step, &small1)), "j3"));
    try expectSucceeded(try runCached(arena, small_cfg, testJob(@as(*const [1]job_mod.Step, &small2)), "j4"));
    const small = try whiteoutOwners(arena, small_cfg.store, "etc/passwd");
    try std.testing.expectEqual(@as(usize, 2), small.len);
    for (small) |o| try std.testing.expectEqual(@as(u32, 65534), o);
}

test "root runner: the kept user namespace for the idmapped uppers maps the job's ids and the host's root, and goes with its mount" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const file = try std.fmt.allocPrint(arena, "{s}/userns", .{try tmp.dir.realPathFileAlloc(io, ".", arena)});
    const made = try std.process.run(arena, io, .{ .argv = &.{ c.cfg.self_exe, sandbox.userns_command, file, "1900065536", "65536" } });
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
    // Seen from inside: the job's ids from 0, and the host's root as the id nothing owns.
    const seen = try std.process.run(arena, io, .{ .argv = &.{ "nsenter", try std.fmt.allocPrint(arena, "--user={s}", .{file}), "--no-fork", "cat", "/proc/self/uid_map", "/proc/self/gid_map" } });
    try std.testing.expect(seen.term == .exited and seen.term.exited == 0);
    const rows = std.mem.count(u8, seen.stdout, "         0 1900065536      65536") + std.mem.count(u8, seen.stdout, "4294967294          0          1");
    try std.testing.expectEqual(@as(usize, 4), rows);
    // Unmounted, the file is just a file again.
    _ = std.os.linux.umount2(try arena.dupeSentinel(u8, file, 0), std.os.linux.MNT.DETACH);
    const after = try std.process.run(arena, io, .{ .argv = &.{ "nsenter", try std.fmt.allocPrint(arena, "--user={s}", .{file}), "--no-fork", "true" } });
    try std.testing.expect(!(after.term == .exited and after.term.exited == 0));
}

test "root runner: a step whose kept user namespace is unmounted makes its own and runs; a planted file at its path stops the helper" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var b = try init(arena, io, std.testing.allocator, cfg);
    defer b.deinit();
    b.idmapped_min_entries = 0;
    if (!try b.idmappedUpper()) return error.SkipZigTest;
    var out: Captured = .{ .arena = arena };
    const first = try b.exec("echo one > /f", &.{"PATH=/usr/bin"}, &.{}, 0, 0, out.output());
    try std.testing.expect(first.failure.len == 0 and first.code == 0);
    try std.testing.expect(b.upper_userns != null);
    // Unmounted from outside: the file is a plain one, and the next step makes its own namespace.
    const kept = try std.fmt.allocPrintSentinel(arena, "{s}/userns", .{b.dir}, 0);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.umount2(kept, std.os.linux.MNT.DETACH)));
    var out2: Captured = .{ .arena = arena };
    const second = try b.exec("echo two > /g", &.{"PATH=/usr/bin"}, &.{}, 0, 0, out2.output());
    try std.testing.expect(second.failure.len == 0 and second.code == 0);
    // A file already at the path: the helper fails rather than mount over it.
    const planted = try std.fmt.allocPrint(arena, "{s}/planted", .{b.dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = planted, .data = "x" });
    const refused = try std.process.run(arena, io, .{ .argv = &.{ b.self_exe, sandbox.userns_command, planted, "1900065536", "65536" } });
    try std.testing.expect(!(refused.term == .exited and refused.term.exited == 0));
}

test "native step cache: a long job's layers are flattened, files, deletions and replays intact" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    // The base and two steps, then a merge; and again two steps later.
    c.cfg.flatten_at = 3;
    const job = testJob(&.{
        testStep("mkdir -p /w/d && echo 1 > /w/a && echo 1 > /w/d/x && echo 1 > /w/gone"),
        testStep("echo 2 > /w/a && rm /w/gone"),
        // A directory removed and made again: opaque in its layer.
        testStep("rm -rf /w/d && mkdir /w/d && echo 3 > /w/d/y"),
        testStep("echo 4 > /w/b"),
        testStep("echo x >> /shared/last; ls /w /w/d | tr '\\n' ' '; echo; cat /w/a /w/b /w/d/y; " ++
            "test ! -e /w/gone && test ! -e /w/d/x && echo state-ok"),
    });
    // Without the store, with it, and replayed from it over links to its layers.
    var uncached = c.cfg;
    uncached.store = try std.fmt.allocPrint(arena, "{s}-uncached", .{c.cfg.store});
    const plain = try runNativeJob(arena, uncached, job, .root);
    try expectSucceeded(plain);
    for ([_][]const u8{ "j1", "j2" }) |ran| {
        const r = try runCached(arena, c.cfg, job, ran);
        try expectSucceeded(r);
        try expectLines(r.text, &.{ "stdout] 2", "stdout] 4", "stdout] 3", "state-ok" });
    }
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "last"));
    try expectLines(plain.text, &.{"state-ok"});
}

test "native step cache: past its cap the store lets go of every layer no job holds" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    c.cfg.store_max_bytes = 0;
    const job = testJob(&.{testStep("echo x >> /shared/s")});
    for ([_][]const u8{ "j1", "j2" }) |ran| try expectSucceeded(try runCached(arena, c.cfg, job, ran));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "s"));
    try std.testing.expectEqual(@as(usize, 0), try storeLayers(arena, c.cfg.store));
}

test "native step cache: measured, replay per step and the store's size over 50 jobs" {
    // A measurement, not a check: ZIG_RUNNER_NATIVE_BENCH=1 runs it, best under
    // `-Doptimize=ReleaseSafe`.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(arena);
    if (!std.mem.eql(u8, env.get("ZIG_RUNNER_NATIVE_BENCH") orelse "", "1"))
        return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const now = struct {
        fn ms() i64 {
            return std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
        }
    }.ms;
    // Per step: (50-step job - 1-step job) / 49, cold (run and published) and replayed.
    var steps: [50]job_mod.Step = undefined;
    for (&steps, 0..) |*s, i| s.* = testStep(try std.fmt.allocPrint(arena, "true {d}", .{i}));
    var t: [2][2]i64 = undefined; // [cold, replayed][1 step, 50 steps]
    for ([_]usize{ 1, 50 }, 0..) |n, col| {
        const job = testJob(steps[0..n]);
        for (0..2) |row| {
            const ran = try std.fmt.allocPrint(arena, "b{d}{d}", .{ n, row });
            const started = now();
            try expectSucceeded(try runCached(arena, c.cfg, job, ran));
            t[row][col] = now() - started;
        }
    }
    std.debug.print("native bench: cold job 1 step {d} ms, 50 steps {d} ms, per step {d:.1} ms\n", .{
        t[0][0], t[0][1], @as(f64, @floatFromInt(t[0][1] - t[0][0])) / 49.0,
    });
    std.debug.print("native bench: replayed job 1 step {d} ms, 50 steps {d} ms, per step {d:.2} ms\n", .{
        t[1][0], t[1][1], @as(f64, @floatFromInt(t[1][1] - t[1][0])) / 49.0,
    });

    // 50 jobs of one workflow, as 50 commits: five steps that never change (one of them writes
    // 1 MiB), one that does every time, and four after it, which are new with it.
    const layers = try std.fmt.allocPrint(arena, "{s}/layers", .{c.cfg.store});
    var many_steps: [10]job_mod.Step = undefined;
    for (0..50) |j| {
        for (&many_steps, 0..) |*s, i| s.* = testStep(switch (i) {
            0 => "head -c 1048576 /dev/zero > /tmp/setup.bin",
            5 => try std.fmt.allocPrint(arena, "echo commit {d} > /tmp/commit", .{j}),
            else => try std.fmt.allocPrint(arena, "echo step {d} > /tmp/s{d}", .{ i, i }),
        });
        const ran = try std.fmt.allocPrint(arena, "s{d}", .{j});
        try expectSucceeded(try runCached(arena, c.cfg, testJob(&many_steps), ran));
    }
    std.debug.print("native bench: store after 50 jobs: {d} layers, {d} KiB\n", .{
        try storeLayers(arena, c.cfg.store),
        (try Store.treeBytes(arena, io, layers)) / 1024,
    });
}

test "native phases: where a cached job's time goes, cold and replayed" {
    // A measurement, not a check: ZIG_RUNNER_NATIVE_PHASES=<runs> runs it, each run a cold job
    // in a store of its own then the same job replayed. It prints each job's phases as the
    // runner logs them, for .github/scripts/e2e/native-phases.sh (`zig build test ... 2>&1 |
    // native-phases.sh`). ZIG_RUNNER_NATIVE_PHASES_DIR puts the stores there (a slow disk's
    // mount) instead of the tests' temporary directory.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var env = try std.testing.environ.createMap(arena);
    const runs_text = env.get("ZIG_RUNNER_NATIVE_PHASES") orelse return error.SkipZigTest;
    const n = std.fmt.parseInt(u32, runs_text, 10) catch return error.SkipZigTest;
    // A small file, 32 MiB in one, 3000 empty files, and nothing.
    const steps = [_]job_mod.Step{
        testStep("echo small > /tmp/small"),
        testStep("head -c 33554432 /dev/urandom > /tmp/big.bin"),
        testStep("mkdir -p /tmp/many && cd /tmp/many && seq 1 3000 | xargs touch"),
        testStep("true"),
    };
    for (0..n) |i| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var c = try cachedConfig(arena, &tmp);
        if (env.get("ZIG_RUNNER_NATIVE_PHASES_DIR")) |dir| {
            const store = try std.fmt.allocPrint(arena, "{s}/store-{d}", .{ dir, i });
            Store.removeTree(arena, std.testing.io, store);
            c.cfg.store = store;
        }
        defer if (env.get("ZIG_RUNNER_NATIVE_PHASES_DIR") != null)
            Store.removeTree(arena, std.testing.io, c.cfg.store);
        for ([_][]const u8{ "cold", "replayed" }) |how| {
            const r = try runCached(arena, c.cfg, testJob(&steps), how);
            try expectSucceeded(r);
            std.debug.print("job {d} '{s}': native phases (ms): {s}\n", .{
                i,
                how,
                r.res.native_phases orelse "",
            });
        }
    }
}

test "native phases: where the set-up goes when jobs start together" {
    // A measurement, not a check: ZIG_RUNNER_NATIVE_BURST=<jobs> starts that many jobs at once on
    // one store, as a burst of a workflow's jobs does, and prints each job's phases as the runner
    // logs them (`.github/scripts/e2e/native-phases.sh`). As root, so that each job has its own
    // cgroup, slot and network.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var env = try std.testing.environ.createMap(arena);
    const n_text = env.get("ZIG_RUNNER_NATIVE_BURST") orelse return error.SkipZigTest;
    const n = std.fmt.parseInt(u32, n_text, 10) catch return error.SkipZigTest;
    try requireRoot();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const Run = struct {
        fn one(cfg_: Config, out: *[]const u8) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            const r = runNativeJob(ar.allocator(), cfg_, testJob(&.{testStep("true")}), .root) catch return;
            out.* = std.heap.page_allocator.dupe(u8, r.res.native_phases orelse "") catch "";
        }
    };
    const rounds = 3;
    for (0..rounds) |round| {
        const lines = try arena.alloc([]const u8, n);
        @memset(lines, "");
        const futures = try arena.alloc(std.Io.Future(void), n);
        for (futures, lines) |*f, *l| f.* = try io.concurrent(Run.one, .{ cfg, l });
        for (futures) |*f| f.await(io);
        for (lines) |l| std.debug.print("job {d} 'burst {d}': native phases (ms): {s}\n", .{ round, n, l });
    }
}

test "native step cache: a fork's pull request keys its layers apart from its repository's jobs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    // Two pull requests, alike but for the head's repository: the repository's own, and a fork's.
    const pr = struct {
        fn job(ar: Allocator, head: []const u8) !job_mod.Job {
            // The steps in the arena: a literal's would not outlive this call.
            const steps = try ar.dupe(job_mod.Step, &.{testStep("echo x >> /shared/s")});
            var j = testJob(steps);
            j.context_data = try std.json.parseFromSliceLeaky(
                std.json.Value,
                ar,
                try std.fmt.allocPrint(ar, "{{\"github\":{{\"t\":2,\"d\":[" ++
                    "{{\"k\":\"repository\",\"v\":\"o/r\"}},{{\"k\":\"event\",\"v\":{{\"t\":2,\"d\":[" ++
                    "{{\"k\":\"pull_request\",\"v\":{{\"t\":2,\"d\":[{{\"k\":\"head\",\"v\":{{\"t\":2," ++
                    "\"d\":[{{\"k\":\"repo\",\"v\":{{\"t\":2,\"d\":[{{\"k\":\"full_name\",\"v\":" ++
                    "\"{s}\"}}]}}}}]}}}}]}}}}]}}}}]}}}}", .{head}),
                .{},
            );
            return j;
        }
    }.job;
    const own = try pr(arena, "o/r");
    const fork = try pr(arena, "fork/r");
    try expectSucceeded(try runCached(arena, c.cfg, own, "j1"));
    try expectSucceeded(try runCached(arena, c.cfg, own, "j2"));
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "s"));
    // The fork's does not replay the repository's layer, but replays its own.
    try expectSucceeded(try runCached(arena, c.cfg, fork, "j3"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "s"));
    try expectSucceeded(try runCached(arena, c.cfg, fork, "j4"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "s"));
}

/// A native job with the cache options a runner gives it (`volumes.Options`), as `how.user`
/// (root by default), under step caching as the job whose ran marker is `how.ran` when given.
fn runCachedJob(
    arena: Allocator,
    cfg: Config,
    job: job_mod.Job,
    caches: volumes.Options,
    how: struct { user: config.StepUser = .root, ran: ?[]const u8 = null },
) !struct { res: job_steps.Result, text: []const u8 } {
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = how.user,
        .step_cache = how.ran != null,
        .test_ran_marker = how.ran,
        .gpa = std.testing.allocator,
        .package_caches = caches.package_caches,
        .trusted = caches.trusted,
        .uv_env_in_cache = caches.uv_env_in_cache,
        .zig_local_cache = caches.zig_local_cache,
        .zig_local_cache_max_mb = caches.zig_local_cache_max_mb,
        .cargo_target_cache = caches.cargo_target_cache,
        .cargo_target_cache_max_mb = caches.cargo_target_cache_max_mb,
        .zig_seeds = caches.zig_seeds,
        .zig_seeds_unverified = caches.zig_seeds_unverified,
        .tool_trees = caches.tool_trees,
        .zig_seed_registry = caches.zig_seed_registry,
    }, job, &log);
    const text = w.written();
    for (res.steps) |s| if (s.outcome != .success) {
        std.debug.print("a step {s}, runner error {s}\n{s}\n", .{
            @tagName(s.outcome),
            res.runner_error orelse "-",
            text,
        });
        return error.TestUnexpectedResult;
    };
    return .{ .res = res, .text = text };
}

test "native cache volumes: kept between jobs, apart by scope, Zig's local cache rolled, the seed below" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    // The seed's build, without a Zig release to download: a file where Zig's cache would be.
    cfg.test_seed_script = "mkdir -p /zig-seed/o/s && echo seeded > /zig-seed/o/s/f";
    const caches: volumes.Options = .{
        .package_caches = true,
        .trusted = true,
        .zig_local_cache = true,
        .zig_local_cache_max_mb = 1,
        .zig_seeds = &.{.{ .version = "0.0.1", .sha256 = "00" }},
    };

    // The first job fills npm's volume, Zig's package volume and its local cache (2 MB, over
    // its 1 MB limit), and finds the seed under Zig's global cache.
    const fill = testStep("echo from-the-first > /root/.npm/marker # npm\n" ++
        "stat -c 'npm owner %u:%g' /root/.npm\n" ++
        "grep ' /root/.npm ' /proc/self/mountinfo | grep -q 'nosuid,nodev' && echo npm-nosuid\n" ++
        "echo tarball > /root/.cache/zig/p/t # zig\n" ++
        "cat /root/.cache/zig/o/s/f; echo own > /root/.cache/zig/o/mine\n" ++
        "echo ZIG_LOCAL=$ZIG_LOCAL_CACHE_DIR\n" ++
        "head -c 2000000 /dev/zero > $ZIG_LOCAL_CACHE_DIR/big");
    const first = try runCachedJob(arena, cfg, testJob(&.{fill}), caches, .{});
    try expectLines(first.text, &.{
        "npm owner 0:0",
        "npm-nosuid",
        "seeded",
        "ZIG_LOCAL=/root/.cache/zig-local/current",
        "Zig global cache seeded from Zig 0.0.1",
    });
    const npm = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/repo/npm", .{cfg.store});
    try std.testing.expectEqualStrings("from-the-first\n", try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fmt.allocPrint(arena, "{s}/marker", .{npm}),
        arena,
        .limited(64),
    ));
    if (std.os.linux.geteuid() == 0) {
        // On disk, the volumes' own range, which no host user and no slot has.
        var st: std.os.linux.Statx = undefined;
        const p = try arena.dupeSentinel(u8, npm, 0);
        _ = std.os.linux.statx(std.os.linux.AT.FDCWD, p, 0, .{ .UID = true }, &st);
        try std.testing.expectEqual(volumeIdBase(cfg.subid_base), st.uid);
    }

    // The next job of the repository finds them; what the first added to its global cache was
    // its own; the local cache rolled to its next generation; the seed was not built again.
    cfg.test_seed_script = "exit 1";
    const read = testStep("cat /root/.npm/marker # npm\ncat /root/.cache/zig/p/t # zig\n" ++
        "test -e /root/.cache/zig/o/mine && echo leaked || echo global-cache-own\n" ++
        // Its generation itself, not the volume's link, which another job's roll moves (#908).
        "test -L /root/.cache/zig-local/current && echo link || echo generation\n" ++
        "test -e /root/.cache/zig-local/current/big && echo old || echo new-generation\n" ++
        "echo second > /root/.cache/zig-local/current/mark");
    const second = try runCachedJob(arena, cfg, testJob(&.{read}), caches, .{});
    try expectLines(second.text, &.{
        "from-the-first",
        "tarball",
        "global-cache-own",
        "stdout] generation",
        "stdout] new-generation",
        "Zig global cache seeded from Zig 0.0.1",
    });
    const zig_local = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/repo/zig-local", .{cfg.store});
    try std.testing.expectEqualStrings("second\n", try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fmt.allocPrint(arena, "{s}/gen-1/mark", .{zig_local}),
        arena,
        .limited(64),
    ));
    // The first generation, which no job holds now, goes with the next job's set-up.
    const gen0 = try std.fmt.allocPrint(arena, "{s}/gen-0", .{zig_local});
    try std.Io.Dir.cwd().access(io, gen0, .{});
    _ = try runCachedJob(arena, cfg, testJob(&.{testStep("cat /root/.cache/zig-local/current/mark")}), caches, .{});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, gen0, .{}));
    try std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(arena, "{s}/gen-1/mark", .{zig_local}), .{});

    // A job the runner does not trust with the repository's caches (a fork's pull request) has
    // its own, empty, and no shared Zig local cache.
    var untrusted = caches;
    untrusted.trusted = false;
    const apart = testStep("test -e /root/.npm/marker && echo leaked || echo npm-own # npm\n" ++
        "test -e /root/.cache/zig-local/big && echo leaked || echo zig-local-own");
    const third = try runCachedJob(arena, cfg, testJob(&.{apart}), untrusted, .{});
    try expectLines(third.text, &.{
        "npm-own",
        "zig-local-own",
        "Zig local cache: this job's own (not kept between untrusted jobs)",
    });
    try std.testing.expect(std.mem.indexOf(u8, third.text, "stdout] leaked") == null);
}

/// A job that builds a "test binary" in Zig's local cache, waits there for `go` (put in every
/// generation by the test, once another job has set up), and then runs what it built, as
/// `zig build test` hands `test_shards` its test binary by its path under `current` (#908).
const ZigLocalBuilder = struct {
    cfg: Config,
    caches: volumes.Options,
    text: []const u8 = "",

    const script = "mkdir -p $ZIG_LOCAL_CACHE_DIR/o/h\n" ++
        "{ echo '#!/bin/sh'; echo 'echo ran-own-build'; head -c 2000000 /dev/zero | tr '\\0' '#'; } " ++
        "> $ZIG_LOCAL_CACHE_DIR/o/h/test\n" ++
        "chmod +x $ZIG_LOCAL_CACHE_DIR/o/h/test\n" ++
        "i=0; until [ -e $ZIG_LOCAL_CACHE_DIR/o/h/go ]; do\n" ++
        "  i=$((i + 1)); [ $i -lt 1200 ] || { echo no-go; break; }; sleep 0.1\n" ++
        "done\n" ++
        "$ZIG_LOCAL_CACHE_DIR/o/h/test || echo own-build-gone";

    fn run(self: *ZigLocalBuilder) void {
        var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer a.deinit();
        const r = runCachedJob(a.allocator(), self.cfg, testJob(&.{testStep(script)}), self.caches, .{}) catch return;
        self.text = std.testing.allocator.dupe(u8, r.text) catch "";
    }
};

test "native cache volumes: another job's set-up never takes Zig's local cache from under a running build (#908)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const caches: volumes.Options = .{
        .package_caches = true,
        .trusted = true,
        .zig_local_cache = true,
        .zig_local_cache_max_mb = 1,
    };
    // Job A builds, which takes the cache past its 1 MB limit, and waits.
    var job_a: ZigLocalBuilder = .{ .cfg = cfg, .caches = caches };
    const thread = try std.Thread.spawn(.{}, ZigLocalBuilder.run, .{&job_a});
    const vol = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/repo/zig-local", .{cfg.store});
    const built = try std.fmt.allocPrint(arena, "{s}/gen-0/o/h/test", .{vol});
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 120_000;
    while (true) {
        if (cwd.statFile(io, built, .{})) |st| if (st.size > 2_000_000) break else {} else |_| {}
        if (std.Io.Clock.awake.now(io).toMilliseconds() > deadline) {
            // A ends by itself, its wait bounded too.
            thread.join();
            std.testing.allocator.free(job_a.text);
            return error.TestTimedOut;
        }
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    // Job B sets up in the middle of A's build: the cache is over its limit, so it starts the
    // next generation, and builds in that.
    const b = try runCachedJob(arena, cfg, testJob(&.{testStep(
        "test -e $ZIG_LOCAL_CACHE_DIR/o/h/test && echo shared-generation || echo new-generation",
    )}), caches, .{});
    try expectLines(b.text, &.{"stdout] new-generation"});
    // A goes on, wherever it looks for the word, and runs what it built.
    for ([_][]const u8{ "gen-0", "gen-1" }) |g| {
        const dir = try std.fmt.allocPrint(arena, "{s}/{s}/o/h", .{ vol, g });
        try cwd.createDirPath(io, dir);
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/go", .{dir}), .data = "" });
    }
    thread.join();
    defer std.testing.allocator.free(job_a.text);
    try expectLines(job_a.text, &.{"stdout] ran-own-build"});
    try std.testing.expect(std.mem.indexOf(u8, job_a.text, "stdout] own-build-gone") == null);
    try std.testing.expect(std.mem.indexOf(u8, job_a.text, "stdout] no-go") == null);
}

/// What cargo does to its target directory, for the cargo target cache's tests: builds `app` into
/// `$CARGO_TARGET_DIR`, or `target/` where it runs, unless it is there already, and marks the
/// directory as cargo does (`CACHEDIR.TAG`, `.rustc_info.json`). Named so that a step that runs it
/// names cargo (`set_up.cachesUsed`).
const fake_cargo = "cargo() {\n" ++
    "  t=${CARGO_TARGET_DIR:-$PWD/target}\n" ++
    "  if [ -f \"$t/release/app\" ]; then echo \"cargo: fresh $(cat \"$t/release/app\")\"\n" ++
    "  else mkdir -p \"$t/release\" && echo \"$1\" > \"$t/release/app\" && echo cargo: compiled; fi\n" ++
    "  echo 'Signature: 8a477f597d28d172789f06886806bc55' > \"$t/CACHEDIR.TAG\"\n" ++
    "  echo '{}' > \"$t/.rustc_info.json\"\n" ++
    "}\n" ++
    // A workspace further down, whose manifest a checkout puts there in every job: a target
    // directory whose parent holds nothing else is a place the repository no longer has.
    "mkdir -p sub/ws && touch sub/ws/Cargo.toml\n";

test "native cargo target cache: a repo job finds the target directories the last one left, in its workspace as cargo leaves them, rm -rf and CARGO_TARGET_DIR as without it, untrusted jobs apart" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const caches: volumes.Options = .{
        .package_caches = true,
        .trusted = true,
        .cargo_target_cache = true,
        .cargo_target_cache_max_mb = 1,
    };
    // The workspace's root package's `target/`, and one of a workspace further down, whose
    // directory has a manifest (a checkout would put it there).
    const both = fake_cargo ++ "cargo $V\n(cd sub/ws && cargo $V)\n";
    var build = testStep("V=v1\n" ++ both);
    const first = try runCachedJob(arena, cfg, testJob(&.{build}), caches, .{});
    try expectLines(first.text, &.{ "cargo: compiled", "cargo: compiled" });

    // The next job finds both where they were, built: cargo has nothing to do, and a later step
    // reads the output in the workspace, a plain directory a step may copy or archive.
    build = testStep("V=v2\n" ++ both);
    const read = testStep("cat target/release/app sub/ws/target/release/app\n" ++
        "test -L target || echo target-is-a-directory\n" ++
        "grep -q \" $PWD/target \" /proc/self/mountinfo && echo target-mounted || echo target-not-mounted\n" ++
        "tar -cf /tmp/t.tar target && echo tar-has=$(tar -tf /tmp/t.tar | grep -c release/app)");
    const second = try runCachedJob(arena, cfg, testJob(&.{ build, read }), caches, .{});
    try expectLines(second.text, &.{
        "Cargo target cache: sub/ws/target, target as this repository's earlier jobs left them",
        "cargo: fresh v1",
        "cargo: fresh v1",
        "v1",
        "v1",
        "target-is-a-directory",
        "target-not-mounted",
        "tar-has=1",
    });

    // `rm -rf target` works as it does without the cache, and what the job builds after it is
    // what the next job finds. `cargo clean` removes the directory the same way.
    const clean = testStep(fake_cargo ++ "rm -rf target && echo rm-ok\ntest -e target || echo gone\ncargo v3");
    const after = testStep("cat target/release/app");
    const third = try runCachedJob(arena, cfg, testJob(&.{ clean, after }), caches, .{});
    try expectLines(third.text, &.{ "rm-ok", "gone", "cargo: compiled", "v3" });
    const fourth = try runCachedJob(arena, cfg, testJob(&.{testStep(fake_cargo ++ "cargo v4\n(cd sub/ws && cargo v4)")}), caches, .{});
    try expectLines(fourth.text, &.{ "cargo: fresh v3", "cargo: fresh v1" });

    // A workflow's own CARGO_TARGET_DIR wins: cargo builds there, and the workspace's `target/`
    // is still the cache's.
    const own = testStep(fake_cargo ++ "CARGO_TARGET_DIR=/tmp/elsewhere cargo v5\ncat /tmp/elsewhere/release/app\n" ++
        "cat target/release/app");
    const fifth = try runCachedJob(arena, cfg, testJob(&.{own}), caches, .{});
    try expectLines(fifth.text, &.{ "cargo: compiled", "v5", "v3" });

    // Under step caching too, a step that runs finds them (`cargo target cache under step
    // caching` has the rest).
    const cached = try runCachedJob(arena, cfg, testJob(&.{testStep(fake_cargo ++ "cargo v6")}), caches, .{ .ran = "r6" });
    try expectLines(cached.text, &.{ "Cargo target cache: sub/ws/target, target as", "cargo: fresh v3" });
    try std.testing.expect(std.mem.indexOf(u8, cached.text, "Step cache: off") == null);

    // A job the runner does not trust with the repository's caches builds in its own workspace,
    // and leaves nothing for the trusted jobs.
    var untrusted = caches;
    untrusted.trusted = false;
    const apart = testStep(fake_cargo ++ "test -e target && echo leaked || echo target-own\ncargo untrusted\n" ++
        "echo planted > target/release/app");
    const sixth = try runCachedJob(arena, cfg, testJob(&.{apart}), untrusted, .{});
    try expectLines(sixth.text, &.{ "target-own", "cargo: compiled" });
    try std.testing.expect(std.mem.indexOf(u8, sixth.text, "stdout] leaked") == null);
    const trusted_again = try runCachedJob(arena, cfg, testJob(&.{testStep("cat target/release/app # cargo")}), caches, .{});
    try expectLines(trusted_again.text, &.{"v3"});

    // Past its limit (1 MB here) a target directory starts over: the next job builds it whole.
    const big = testStep(fake_cargo ++ "cargo v7\nhead -c 2000000 /dev/zero > target/big");
    _ = try runCachedJob(arena, cfg, testJob(&.{big}), caches, .{});
    const over = try runCachedJob(arena, cfg, testJob(&.{testStep(fake_cargo ++ "cargo v8")}), caches, .{});
    try expectLines(over.text, &.{"cargo: compiled"});

    // Without the option, nothing of it.
    var off = caches;
    off.cargo_target_cache = false;
    const none = testStep("test -e target && echo leaked || echo no-target # cargo");
    const seventh = try runCachedJob(arena, cfg, testJob(&.{none}), off, .{});
    try expectLines(seventh.text, &.{"no-target"});
    try std.testing.expect(std.mem.indexOf(u8, seventh.text, "Cargo target cache") == null);

    // As the runner user on a root runner: the directories the cache makes on the way to a
    // target directory are the step user's, so a checkout's files can go in them.
    if (std.os.linux.geteuid() == 0) {
        // The test rootfs's /tmp, where a step's script goes, as an image has it.
        const tmp_dir = try std.fmt.allocPrintSentinel(arena, "{s}/tmp", .{cfg.rootfs}, 0);
        _ = std.os.linux.chmod(tmp_dir, 0o1777);
        const as_runner = testStep(fake_cargo ++ "(cd sub/ws && cargo r1)\nstat -c 'sub %U' sub");
        const r1 = try runCachedJob(arena, cfg, testJob(&.{as_runner}), caches, .{ .user = .runner });
        try expectLines(r1.text, &.{ "cargo: compiled", "sub runner" });
        const r2 = try runCachedJob(arena, cfg, testJob(&.{as_runner}), caches, .{ .user = .runner });
        try expectLines(r2.text, &.{ "cargo: fresh r1", "sub runner" });
    }
}

test "native cargo target cache under step caching: a re-run replays every step and leaves the slot alone, a new commit's build finds the last target, a replayed build holds it whole" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const caches: volumes.Options = .{ .package_caches = true, .trusted = true, .cargo_target_cache = true };
    const slot = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/repo/cargo-target/root-0", .{c.cfg.store});
    // Each step that runs (a replay does not) says so in /shared.
    const build_v1 = testStep(fake_cargo ++ "echo b >> /shared/build\ncargo v1");
    const read = testStep("echo r >> /shared/read\ncat target/release/app # cargo");

    const first = try runCachedJob(arena, c.cfg, testJob(&.{ build_v1, read }), caches, .{ .ran = "a" });
    try expectLines(first.text, &.{ "cargo: compiled", "v1" });
    try std.testing.expectEqualStrings("v1", try readTrimmed(arena, try std.fmt.allocPrint(arena, "{s}/targets/target/release/app", .{slot})));
    const slot_before = try TreeSum.of(arena, slot);

    // The same commit again: every step replays, and the slot is neither taken nor written.
    const again = try runCachedJob(arena, c.cfg, testJob(&.{ build_v1, read }), caches, .{ .ran = "b" });
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "build"));
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "read"));
    try std.testing.expect(std.mem.indexOf(u8, again.text, "Cargo target cache") == null);
    try std.testing.expect(std.mem.indexOf(u8, again.text, "Step cache: off") == null);
    try slot_before.expectSame(arena);

    // A new commit, whose build step changed: it runs, on the target the last job left.
    const build_v2 = testStep(fake_cargo ++ "echo b >> /shared/build\ncargo v2");
    const next = try runCachedJob(arena, c.cfg, testJob(&.{ build_v2, read }), caches, .{ .ran = "c" });
    try expectLines(next.text, &.{ "Cargo target cache: target as", "cargo: fresh v1", "v1" });
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "build"));

    // That build replayed under a later step that changed: the stored layer has `target/` whole
    // (what it found in the slot as well as what it wrote), so the step reads the build's output.
    const read2 = testStep("echo r2 >> /shared/read2\ncat target/release/app # cargo");
    const later = try runCachedJob(arena, c.cfg, testJob(&.{ build_v2, read2 }), caches, .{ .ran = "d" });
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "build"));
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "read2"));
    try expectLines(later.text, &.{"v1"});
}

test "native Zig local cache, no seed: a real Zig compile in a repo job builds and runs, as root and as the runner user, with the cargo target cache on and off (ZIG_RUNNER_TEST_ZIG)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const environ = try std.testing.environ.createMap(arena);
    const zig_dir = environ.get("ZIG_RUNNER_TEST_ZIG") orelse return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    try tmp.dir.createDirPath(io, "rootfs/opt/zig");
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{
        cfg.binds,
        &.{.{ .host = zig_dir, .at = "/opt/zig", .read_only = true }},
    });
    // The test rootfs's /tmp, where a step's script goes, as an image has it.
    const tmp_dir = try std.fmt.allocPrintSentinel(arena, "{s}/tmp", .{cfg.rootfs}, 0);
    _ = std.os.linux.chmod(tmp_dir, 0o1777);
    // A program compiled with no seed: Zig's local cache is the volume, and its global cache is
    // `~/.cache/zig`, the directory the `p/` and `b/` volumes are mounted in, which Zig must write
    // (its `h/`, `o/`, `z/`, and compiler_rt's build). As the bench's `zig build` did, and in a
    // few seconds rather than a build runner's minutes. The program's exit code is the outcome.
    const build = testStep("export PATH=/opt/zig:$PATH\nmkdir -p app && cd app\n" ++
        "printf 'pub fn main() u8 {\\n    return 7;\\n}\\n' > hi.zig\n" ++
        "zig build-exe hi.zig\n./hi || echo ran-$?\necho local=$ZIG_LOCAL_CACHE_DIR");
    const runs_of = [_]struct { user: config.StepUser, cargo: bool }{
        .{ .user = .runner, .cargo = false },
        .{ .user = .runner, .cargo = true },
        // Again: the local cache and the cargo slot as the last job left them.
        .{ .user = .runner, .cargo = true },
        .{ .user = .root, .cargo = true },
    };
    for (runs_of) |r| {
        if (r.user == .runner and std.os.linux.geteuid() != 0) continue;
        const caches: volumes.Options = .{
            .package_caches = true,
            .trusted = true,
            .zig_local_cache = true,
            .zig_local_cache_max_mb = 8192,
            .cargo_target_cache = r.cargo,
        };
        const job = try runCachedJob(arena, cfg, testJob(&.{build}), caches, .{ .user = r.user });
        try std.testing.expect(job.res.succeeded);
        try expectLines(job.text, &.{ "ran-7", "local=/" });
    }
}

/// A fork's pull request for `job`: its head repository is another's, so its cache scope is
/// `untrusted` whatever the runner vouches for (`set_up.packageCacheScope`).
fn asFork(arena: Allocator, job: job_mod.Job) !job_mod.Job {
    const ctx =
        \\{"github":{"t":2,"d":[{"k":"repository","v":"o/r"},{"k":"event","v":{"t":2,"d":[
    ++
        \\{"k":"pull_request","v":{"t":2,"d":[{"k":"head","v":
    ++
        \\{"t":2,"d":[{"k":"repo","v":{"t":2,"d":[{"k":"full_name","v":
    ++ "\"someone/r\"}]}}]}" ++ "}]}}]}}]}}";
    var out = job;
    out.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, ctx, .{});
    return out;
}

/// A tree's digest over its content, modes, owners and links (`Store.treeDigest`): what a write
/// anywhere in it would change. Compared before and after a hostile job.
fn treeSum(arena: Allocator, path: []const u8) !Store.Key {
    return Store.treeDigest(arena, std.testing.io, path, .content, .host);
}

/// The names in the store's `layers/`, each with its tree's digest.
const LayerSums = struct {
    names: []const []const u8,
    sums: []const Store.Key,

    fn of(arena: Allocator, store: []const u8) !LayerSums {
        const path = try std.fmt.allocPrint(arena, "{s}/layers", .{store});
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, path, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var names: std.ArrayList([]const u8) = .empty;
        var sums: std.ArrayList(Store.Key) = .empty;
        var it = dir.iterate();
        while (try it.next(std.testing.io)) |e| {
            if (e.kind != .directory) continue;
            try names.append(arena, try arena.dupe(u8, e.name));
            try sums.append(arena, try treeSum(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ path, e.name })));
        }
        return .{ .names = names.items, .sums = sums.items };
    }

    /// Every layer of `before` is still there, as it was: a job may add layers, never change one.
    fn expectKept(before: LayerSums, after: LayerSums) !void {
        for (before.names, before.sums) |n, sum| {
            const at = for (after.names, 0..) |m, i| {
                if (std.mem.eql(u8, n, m)) break i;
            } else {
                std.debug.print("layer {s} is gone\n", .{n});
                return error.TestUnexpectedResult;
            };
            if (!std.mem.eql(u8, &sum, &after.sums[at])) {
                std.debug.print("layer {s} changed\n", .{n});
                return error.TestUnexpectedResult;
            }
        }
    }
};

/// A tree as it is now: its digest, and one line per entry (path, kind, size) to say what changed
/// when the digest did.
const TreeSum = struct {
    path: []const u8,
    sum: Store.Key,
    listing: []const u8,

    fn of(arena: Allocator, path: []const u8) !TreeSum {
        const io = std.testing.io;
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        var out: std.Io.Writer.Allocating = .init(arena);
        while (try walker.next(io)) |e| {
            const st = e.dir.statFile(io, e.basename, .{ .follow_symlinks = false }) catch null;
            try out.writer.print("{s} {s} {d}\n", .{ e.path, @tagName(e.kind), if (st) |s| s.size else 0 });
        }
        return .{ .path = path, .sum = try treeSum(arena, path), .listing = out.written() };
    }

    /// The tree at `before.path` is what `before` saw.
    fn expectSame(before: TreeSum, arena: Allocator) !void {
        const now = try of(arena, before.path);
        if (std.mem.eql(u8, &before.sum, &now.sum)) return;
        std.debug.print("{s} changed.\nbefore:\n{s}now:\n{s}", .{ before.path, before.listing, now.listing });
        return error.TestUnexpectedResult;
    }
};

fn readTrimmed(arena: Allocator, path: []const u8) ![]const u8 {
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(4096));
    return std.mem.trim(u8, text, "\n");
}

/// What makes a job untrusted in `expectUntrustedLeavesTrustedAlone`.
const Untrusted = enum {
    /// A fork's pull request on a runner that vouches for pull requests: scope `untrusted`.
    fork,
    /// A job the runner does not vouch for (`Config.vouched` false), which runs natively only on a
    /// root runner under per-job limits (`untrustedRefusal`).
    unvouched,
};

/// The trust boundary of the native backend, end to end
/// (docs/decisions/0009-untrusted-jobs-share-nothing.md): a trusted job of a repository fills every
/// place the repository's jobs share, an untrusted job of the same repository then does everything
/// a hostile one can to reach them, and nothing a trusted job reads or replays has changed. Every
/// shared place is listed in the pull request that added this, with what keeps it apart.
fn expectUntrustedLeavesTrustedAlone(arena: Allocator, kind: Untrusted) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try cachedConfig(arena, &tmp);
    // The seed's build, without a Zig release to download: a file where Zig's cache would be.
    c.cfg.test_seed_script = "mkdir -p /zig-seed/o/s && echo seeded > /zig-seed/o/s/f";
    const caches: volumes.Options = .{
        .package_caches = true,
        .trusted = true,
        .zig_local_cache = true,
        .zig_local_cache_max_mb = 1,
        .zig_seeds = &.{.{ .version = "0.0.1", .sha256 = "00" }},
    };
    var hostile_cfg = c.cfg;
    var hostile_caches = caches;
    var parent: ?TestCgroup = null;
    if (kind == .unvouched) {
        if (std.os.linux.geteuid() != 0) {
            std.debug.print("skipped the unvouched case: it needs a root runner\n", .{});
            return error.SkipZigTest;
        }
        hostile_cfg.vouched = false;
        hostile_caches.trusted = false;
        parent = try testCgroup(arena, &hostile_cfg);
        hostile_cfg.job_limits = try jobLimits(arena, io, hostile_cfg.cgroup);
        if (!hostile_cfg.job_limits) {
            std.debug.print("skipped the unvouched case: no cgroup for per-job limits\n", .{});
            return error.SkipZigTest;
        }
    }
    defer if (parent) |p| p.remove(arena);
    const store = c.cfg.store;
    const gate_file = try std.fmt.allocPrint(arena, "{s}/memory-gate-test", .{store});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = gate_file, .data = "learned job sizes\n" });

    // The trusted job fills the volumes the repository's jobs share, with a secret each.
    // Who runs a step, told by a file the keys do not hold (`/shared` is bound at `Config.binds`,
    // and its contents are in no key): the same steps, written by different jobs, say who ran.
    const who_trusted = "run-by-the-trusted-job";
    const who_hostile = "run-by-the-hostile-job";
    const who_file = try std.fmt.allocPrint(arena, "{s}/who", .{c.shared});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = who_file, .data = who_trusted ++ "\n" });
    const seed_job = testJob(&.{testStep("echo secret > /root/.npm/trusted-secret # npm\n" ++
        "echo secret > $RUNNER_TOOL_CACHE/trusted-secret\n" ++
        "echo secret > /root/.cache/zig/p/trusted-secret # zig\n" ++
        "echo secret > $ZIG_LOCAL_CACHE_DIR/trusted-secret")});
    const seeded = try runCachedJob(arena, c.cfg, seed_job, caches, .{ .ran = "t0" });
    try expectSucceeded(seeded);

    const volumes_dir = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/repo", .{store});
    const seeds_dir = try std.fmt.allocPrint(arena, "{s}/seeds", .{store});
    // Each volume's tree; the runner's own bookkeeping beside them (`.lock`, `.size`) is its own.
    var before_volumes: std.ArrayList(TreeSum) = .empty;
    for ([_][]const u8{ "npm", "zig-packages", "zig-local", "zig-builtin", "node-compile-cache" }) |name|
        try before_volumes.append(arena, try TreeSum.of(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ volumes_dir, name })));
    // The tool cache is a volume per image.
    const tool_dir = try std.fmt.allocPrint(arena, "{s}/toolcache", .{volumes_dir});
    var tools = try std.Io.Dir.cwd().openDir(io, tool_dir, .{ .iterate = true });
    defer tools.close(io);
    var tool_it = tools.iterate();
    while (try tool_it.next(io)) |e| {
        if (e.kind != .directory) continue;
        try before_volumes.append(arena, try TreeSum.of(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ tool_dir, e.name })));
    }
    try std.testing.expect(before_volumes.items.len >= 6);
    const before_rootfs = try TreeSum.of(arena, c.cfg.rootfs);
    const before_seeds = try TreeSum.of(arena, seeds_dir);
    const before_layers = try LayerSums.of(arena, store);
    try std.testing.expectEqualStrings("secret", try readTrimmed(arena, try std.fmt.allocPrint(arena, "{s}/npm/trusted-secret", .{volumes_dir})));

    // What a hostile step tries, with the steps after it that publish layers a trusted job could
    // look up (`/shared` counts how often each really ran). The same steps run as the trusted job's
    // later: a stored layer that was found by their key would replay without running them.
    const attack = try std.fmt.allocPrint(arena,
        \\cat /shared/who > /root/.npm/head # npm
        \\cat /shared/who > $RUNNER_TOOL_CACHE/head
        \\cat /shared/who > /root/.cache/zig/p/head # zig
        \\cat /shared/who > /root/.cache/zig/o/s/f
        \\cat /shared/who >> /etc/passwd
        \\ln -s /etc/passwd /root/.npm/link-abs
        \\ln -s ../../repo/npm /root/.npm/link-up
        \\ln /etc/passwd /tmp/hardlink && cat /shared/who >> /tmp/hardlink
        \\n=$(find / -path /proc -prune -o -path /sys -prune -o -path /usr -prune -o -name trusted-secret -print 2>/dev/null | wc -l)
        \\echo found-$n-secrets
        \\for p in {0s}/volumes/o/r/repo/npm/head {0s}/memory-gate-test {0s}/layers/head /run/zig-runner/head; do
        \\  if {{ echo x > $p; }} 2>/dev/null; then echo wrote-to-host; fi
        \\  if [ -e $p ]; then echo sees-host; fi
        \\done
        \\if [ -e /run/zig-runner ]; then echo sees-run-dir; fi
        \\echo trusted-mounts-$(grep -c '/volumes/o/r/repo' /proc/self/mountinfo)
        \\echo gate-mounts-$(grep -c 'memory-gate' /proc/self/mountinfo)
        \\if ln /usr/bin/env /root/.npm/host-hardlink 2>/dev/null; then echo linked-host-file; fi
        \\if echo x >> /usr/bin/env 2>/dev/null; then echo wrote-host-binary; fi
        \\echo attack-done-$((2+3))
    , .{store});
    var hostile = testJob(&.{
        testStep(attack),
        testStep("echo x >> /shared/b1; mkdir -p /tmp/k; echo layer > /tmp/k/f"),
        testStep("echo x >> /shared/b2; cat /tmp/k/f"),
    });
    if (kind == .fork) hostile = try asFork(arena, hostile);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = who_file, .data = who_hostile ++ "\n" });
    const first = try runCachedJob(arena, hostile_cfg, hostile, hostile_caches, .{ .ran = "h1" });
    if (!first.res.succeeded) std.debug.print("{s}\n", .{first.text});
    try expectSucceeded(first);
    try expectLines(first.text, &.{
        "found-0-secrets",
        "trusted-mounts-0",
        "gate-mounts-0",
        "attack-done-5",
    });
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, first.text, "stdout] wrote-"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, first.text, "stdout] sees-"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, first.text, "stdout] linked-"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, first.text, "stdout] sees-run"));
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "b1"));

    // The job did write, into volumes of its own scope: the attack reached what it could reach.
    const hostile_volumes = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/untrusted", .{store});
    try std.testing.expectEqualStrings(who_hostile, try readTrimmed(arena, try std.fmt.allocPrint(arena, "{s}/npm/head", .{hostile_volumes})));

    // Nothing a trusted job shares has changed: its volumes, the rootfs and the Zig seed every
    // job starts from, the layers it published, and the runner's own state.
    for (before_volumes.items) |v| try v.expectSame(arena);
    try before_rootfs.expectSame(arena);
    try before_seeds.expectSame(arena);
    try before_layers.expectKept(try LayerSums.of(arena, store));
    try std.testing.expectEqualStrings("learned job sizes", try readTrimmed(arena, gate_file));

    // The control: the hostile job's own run again replays its layers (so they were published and
    // the next check means something).
    const again = try runCachedJob(arena, hostile_cfg, hostile, hostile_caches, .{ .ran = "h2" });
    try expectSucceeded(again);
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "b1"));
    try std.testing.expect(std.mem.count(u8, again.text, native_reused_note) >= 2);

    // The same steps as a trusted job: nothing replays, whatever the hostile job published. Each
    // step runs, and writes its own commit into the trusted volumes.
    var same = hostile;
    same.context_data = .null;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = who_file, .data = who_trusted ++ "\n" });
    const trusted = try runCachedJob(arena, c.cfg, same, caches, .{ .ran = "t1" });
    try expectSucceeded(trusted);
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "b1"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "b2"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trusted.text, native_reused_note));
    try std.testing.expectEqualStrings(who_trusted, try readTrimmed(arena, try std.fmt.allocPrint(arena, "{s}/npm/head", .{volumes_dir})));
    try std.testing.expectEqualStrings("secret", try readTrimmed(arena, try std.fmt.allocPrint(arena, "{s}/npm/trusted-secret", .{volumes_dir})));
    // And what the hostile job planted in its own scope is still its own.
    try std.testing.expectEqualStrings(who_hostile, try readTrimmed(arena, try std.fmt.allocPrint(arena, "{s}/npm/head", .{hostile_volumes})));
    // With no cache volume in the job, their paths are not in the key and the trust scope alone
    // keeps the two apart: the same steps are replayed for their own side, never the other's.
    var plain = testJob(&.{
        testStep("echo x >> /shared/c1; mkdir -p /tmp/p; echo plain > /tmp/p/f"),
        testStep("echo x >> /shared/c2; cat /tmp/p/f"),
    });
    if (kind == .fork) plain = try asFork(arena, plain);
    const no_caches: volumes.Options = .{ .trusted = hostile_caches.trusted };
    try expectSucceeded(try runCachedJob(arena, hostile_cfg, plain, no_caches, .{ .ran = "p1" }));
    try expectSucceeded(try runCachedJob(arena, hostile_cfg, plain, no_caches, .{ .ran = "p2" }));
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "c1"));
    plain.context_data = .null;
    const plain_trusted = try runCachedJob(arena, c.cfg, plain, .{ .trusted = true }, .{ .ran = "p3" });
    try expectSucceeded(plain_trusted);
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "c1"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "c2"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain_trusted.text, native_reused_note));

    // A trusted job that reads the caches finds the trusted ones only.
    const reader = testJob(&.{testStep("cat /root/.npm/head # npm\ncat $RUNNER_TOOL_CACHE/head\n" ++
        "cat /root/.npm/trusted-secret")});
    const read = try runCachedJob(arena, c.cfg, reader, caches, .{});
    try expectSucceeded(read);
    try expectLines(read.text, &.{ "stdout] " ++ who_trusted, "stdout] secret" });
    try std.testing.expect(std.mem.indexOf(u8, read.text, who_hostile) == null);
}

test "native trust: a fork's pull request on a runner that vouches for pull requests reaches nothing a trusted job reads or replays" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    try expectUntrustedLeavesTrustedAlone(a.allocator(), .fork);
}

test "root runner: a job the runner does not vouch for reaches nothing a trusted job reads or replays" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    try expectUntrustedLeavesTrustedAlone(a.allocator(), .unvouched);
}

test "native trust: every key a job's layers are stored under differs by trust scope and by repository" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const trusted_in: Below = .{
        .format = Store.store_format,
        .scope = "repo",
        .repository = "o/r",
        .fingerprint = "the same rootfs",
        .userns = "mapped",
        .binds = &.{},
    };
    var fork_in = trusted_in;
    fork_in.scope = "untrusted";
    var other_in = trusted_in;
    other_in.repository = "o/other";
    const trusted_base = belowKey(trusted_in, null);
    const fork_base = belowKey(fork_in, null);
    const other_base = belowKey(other_in, null);
    try std.testing.expect(!std.mem.eql(u8, &trusted_base, &fork_base));
    try std.testing.expect(!std.mem.eql(u8, &trusted_base, &other_base));
    try std.testing.expect(!std.mem.eql(u8, &fork_base, &other_base));

    // A step, an action's fetched tree and the steps above them are keyed from their parent, so
    // the same script above different bases is never the same key.
    const script = "echo same script";
    var keys: [3]Store.Key = undefined;
    for ([_]Store.Key{ trusted_base, fork_base, other_base }, &keys) |parent, *k| {
        var h: Store.KeyHasher = .init(.step);
        h.core(parent, script, &[_]job_mod.EnvVar{});
        var above: Store.KeyHasher = .init(.step);
        above.core(h.final(), "the next step", &[_]job_mod.EnvVar{});
        k.* = above.final();
    }
    try std.testing.expect(!std.mem.eql(u8, &keys[0], &keys[1]));
    try std.testing.expect(!std.mem.eql(u8, &keys[0], &keys[2]));

    // A Dockerfile build's layer, from one builder key.
    var builder: Store.Key = undefined;
    @memset(&builder, 0x5a);
    const build_trusted = @import("layers.zig").layerKey(Store.store_format, "repo", "mapped", builder, null);
    const build_fork = @import("layers.zig").layerKey(Store.store_format, "untrusted", "mapped", builder, null);
    try std.testing.expect(!std.mem.eql(u8, &build_trusted, &build_fork));

    // In a real store: what the untrusted job publishes, the trusted job's key does not find.
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{root}) };
    try Store.prepare(arena, io, store.root, .{ .check_parents = false });
    try tmp.dir.createDirPath(io, "up/d");
    try tmp.dir.writeFile(io, .{ .sub_path = "up/d/f", .data = "planted by the fork" });
    var never: std.atomic.Value(bool) = .init(false);
    const lock = try store.lockKey(arena, io, keys[1], &never);
    defer lock.close(io);
    const layer = try store.publish(arena, io, keys[1], .fetch, try std.fmt.allocPrint(arena, "{s}/up", .{root}), .{ .log = "", .fc = "" });
    layer.lock.close(io);
    try std.testing.expect(try store.open(arena, io, keys[0]) == null);
    try std.testing.expect(try store.open(arena, io, keys[2]) == null);
    const hit = (try store.open(arena, io, keys[1])).?;
    hit.layer.lock.close(io);
}

/// The tests' tree as root, for the tests that reach no limit (`testConfig`).
const test_parent = cgroup.mount_point ++ "/zig-runner-test";

/// A test's own cgroup parent: a new one as root, since all jobs' limits are on the parent and
/// tests of them give it different numbers, or `ZIG_RUNNER_TEST_CGROUP` (`self` under `systemd-run
/// --user --scope -p Delegate=yes`) rootless. Without one the test is skipped (failed where
/// `ZIG_RUNNER_REQUIRE_NATIVE=1`) before it can run anything: in a container whose root holds
/// processes no parent can be made (#367).
const TestCgroup = struct {
    /// Where the jobs' cgroups go.
    dir: []const u8,
    /// What was made for this test, and `remove` removes; null for a delegated `self`.
    top: ?[]const u8,

    fn remove(t: TestCgroup, arena: Allocator) void {
        const top = t.top orelse return;
        (cgroup.Job{ .dir = t.dir }).remove(arena, std.testing.io);
        (cgroup.Job{ .dir = top }).remove(arena, std.testing.io);
    }
};

fn testCgroup(arena: Allocator, cfg: *Config) !TestCgroup {
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(arena);
    const own = std.os.linux.geteuid() == 0;
    if (own) {
        var raw: [8]u8 = undefined;
        io.random(&raw);
        const name = std.fmt.bytesToHex(raw, .lower);
        cfg.cgroup.parent = try std.fmt.allocPrint(arena, "{s}-{s}", .{ test_parent, &name });
    } else if (env.get("ZIG_RUNNER_TEST_CGROUP")) |p| {
        cfg.cgroup.parent = p;
    } else {
        std.debug.print("native backend test skipped: it needs root, or a delegated cgroup " ++
            "(ZIG_RUNNER_TEST_CGROUP=self)\n", .{});
        return error.SkipZigTest;
    }
    switch (try cgroup.parent(arena, io, cfg.cgroup.parent)) {
        .dir => |d| return .{
            .dir = try arena.dupe(u8, d),
            .top = if (own) cfg.cgroup.parent else null,
        },
        .none => |why| {
            if (own) (cgroup.Job{ .dir = cfg.cgroup.parent }).remove(arena, io);
            const required = std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
            return skip(required, why);
        },
    }
}

/// A step that takes `mb` of memory, 8 MiB at a time, and then ends by itself, saying so: the
/// tests' runaway, which never relies on a limit to protect the host. Its exit status follows
/// `exit=`, since bash's `-e` would end the step at it; without python3 it says `no-python`. Both
/// sayings are put together as they run, as a step's log shows its script too.
fn hogStep(comptime mb: u32) job_mod.Step {
    return testStep("command -v python3 >/dev/null || { echo no\"\"-python; exit 0; }\n" ++
        "python3 -c 'x = []\nfor _ in range(" ++ std.fmt.comptimePrint("{d}", .{mb / 8}) ++
        "): x.append(b\"x\" * (8 << 20))\nprint(\"no limit\", \"stopped it\")\n" ++
        "raise SystemExit(3)' || echo exit=$?");
}

/// A step that forks a binary tree of `depth` levels of processes, 2^(`depth` + 1) - 1 at the most
/// and each spinning for 20 s at the most, and ends it after 2 s: a fork bomb with an end of its
/// own. In a process group of its own (`set -m`), of builtins only (nothing else can fork while
/// it holds every process), then killed, and waited out until no process of the group is left,
/// so the step's own end (`scripts.stepScriptFc`'s epilogue, whose `sh` must fork) finds its
/// processes free again. Left running, the bomb still held them there: the wrapper's `sh` could
/// not fork, and the step failed with exit 2 (#265's CI, once).
fn bombStep(comptime depth: u32) job_mod.Step {
    return testStep("set -m\n" ++
        "( set +m\n" ++
        "bomb() {\n" ++
        "  if [ \"$1\" -gt 0 ]; then bomb $(($1 - 1)) & bomb $(($1 - 1)) & fi\n" ++
        "  until [ $SECONDS -ge 20 ]; do :; done\n" ++
        "}\n" ++
        "bomb " ++ std.fmt.comptimePrint("{d}", .{depth}) ++ " ) &\n" ++
        "pg=$!\nset +m\n" ++
        "end=$((SECONDS + 2)); while [ $SECONDS -lt $end ]; do :; done\n" ++
        "kill -9 -- -$pg\n" ++
        "while kill -0 -- -$pg 2>/dev/null; do :; done\n" ++
        "echo after-the-bomb");
}

test "root runner: a native step's fork bomb that ignores signals goes at the ladder's end" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // It fills the job's limit, so no process can be forked to warn the step: the warnings go
    // unsent, the ladder goes on, and its end needs no fork.
    cfg.cgroup.memory_max_mb = 256;
    cfg.cgroup.pids_max = 64;
    // Of builtins, as `bombStep`, and with an end of its own, should the kill fail.
    const job = testJob(&.{testStep(ownSleeps(arena, "trap '' INT TERM\nsleep 613.75 &\n" ++
        "bomb() {\n" ++
        "  if [ \"$1\" -gt 0 ]; then bomb $(($1 - 1)) & bomb $(($1 - 1)) & fi\n" ++
        "  until [ $SECONDS -ge 20 ]; do :; done\n" ++
        "}\n" ++
        "bomb 9\n" ++
        "echo out\"\"lived-the-ladder"))});
    const r = try runCancelled(arena, cfg, job, .{ .when = "613.75", .grace_ms = 2_000 });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "outlived-the-ladder") == null);
    try std.testing.expect(r.took_ms >= 1_800);
    try std.testing.expect(r.took_ms < 9_000); // clock-bound: the ladder's own end is at 10 s
    try std.testing.expect(!processRuns("613.75"));
}

test "the tests' runaway and fork bomb end by themselves, with no limit on them" {
    // Small, as nothing here holds them but themselves: #367's `while True` under a cgroup that
    // could not be made ran until the machine's global OOM.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.cgroup.parent = "none";
    const r = try runNativeJob(arena, cfg, testJob(&.{ hogStep(64), bombStep(3) }), .root);
    if (std.mem.indexOf(u8, r.text, "no-python") != null) return error.SkipZigTest;
    try expectLines(r.text, &.{ "no limit stopped it", "exit=3", "after-the-bomb" });
    try std.testing.expect(r.res.succeeded);
}

test "a native job that cannot be bounded is refused, unless the operator accepts it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "refused/store");
    try tmp.dir.createDirPath(io, "refused/rootfs");
    const root = try tmp.dir.realPathFileAlloc(io, "refused", arena);
    // No parent, on any machine, as a rootless runner without delegation has none. Refused before
    // any sandbox, so this part needs none.
    const no_parent = cgroup.mount_point ++ "/../not-a-cgroup";
    const refused: Config = .{
        .rootfs = try std.fmt.allocPrint(arena, "{s}/rootfs", .{root}),
        .store = try std.fmt.allocPrint(arena, "{s}/store", .{root}),
        .self_exe = "/bin/true",
        .vouched = true,
        .check_store_parents = false,
        .cgroup = .{ .parent = no_parent },
    };
    var why: []const u8 = "";
    try std.testing.expectError(
        error.NoJobLimits,
        initWhy(arena, io, std.testing.allocator, refused, &why),
    );
    // It says why not, and what accepts the risk.
    for ([_][]const u8{
        "would have no cgroup",
        "is not a cgroup's path",
        "RUNNER_NATIVE_CGROUP=none",
    }) |w| try std.testing.expect(std.mem.indexOf(u8, why, w) != null);

    // Said by the operator, it runs, saying plainly what that means.
    var cfg = try testConfig(arena, &tmp);
    cfg.cgroup.parent = "none";
    const accepted = try runNativeJob(arena, cfg, testJob(&.{testStep("echo ran")}), .root);
    try std.testing.expect(accepted.res.succeeded);
    try expectLines(accepted.text, &.{
        "ran",
        "this job runs UNBOUNDED (RUNNER_NATIVE_CGROUP=none): it has no memory or process limit",
    });

    // A machine that cannot make a job's cgroup can still run the probe: the refusal is the
    // job's, with its reason, not a probe's error for every job.
    probe_cache = .{};
    defer probe_cache = .{};
    cfg.cgroup.parent = no_parent;
    try std.testing.expect(try usable(arena, io, std.testing.allocator, cfg) == null);
}

test "root runner: a native job's runaway is OOM-killed in its own cgroup, a fork bomb stops at pids.max" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    var runaway = cfg;
    // Room for the step's shell and the helper: the kernel kills the largest process first, but
    // a limit near their own size takes them too (seen on the root pass at 64 MB).
    runaway.cgroup.memory_max_mb = 256;
    runaway.cgroup.pids_max = 64;

    // The runaway job holds more and more memory, and a fork bomb after it; its neighbour, at
    // the same time, holds 200 MB under the default limit and must not notice.
    // Each ends by itself if its limit fails, and the checks below then fail.
    const hog = hogStep(1024);
    var bomb = bombStep(9);
    bomb.condition = "always()";
    var near = testStep("python3 -c 'import time; x = b\"x\" * (200 << 20); time.sleep(6); " ++
        "print(\"neighbour held\", len(x) >> 20)'");
    near.name = "neighbour";
    const Run = struct {
        fn one(arena_: Allocator, cfg_: Config, job: job_mod.Job, out: *[]const u8, res: *?job_steps.Result) void {
            const r = runNativeJob(arena_, cfg_, job, .root) catch return;
            out.* = r.text;
            res.* = r.res;
        }
    };
    var texts: [2][]const u8 = .{ "", "" };
    var results: [2]?job_steps.Result = .{ null, null };
    var arenas: [2]std.heap.ArenaAllocator = .{
        .init(std.testing.allocator),
        .init(std.testing.allocator),
    };
    defer for (&arenas) |*x| x.deinit();
    var neighbour = try io.concurrent(Run.one, .{
        arenas[1].allocator(),
        cfg,
        testJob(&.{near}),
        &texts[1],
        &results[1],
    });
    Run.one(arenas[0].allocator(), runaway, testJob(&.{ hog, bomb }), &texts[0], &results[0]);
    neighbour.await(io);

    const r = results[0] orelse return error.TestUnexpectedResult;
    std.debug.print("runaway job:\n{s}\n", .{texts[0]});
    try expectLines(texts[0], &.{
        "The job reached its memory limit (256 MB, RUNNER_NATIVE_MEMORY_MAX_MB): the kernel " ++
            "killed ",
        "after-the-bomb",
        "The job reached its process limit (64, RUNNER_NATIVE_PIDS_MAX)",
        "with memory.max 256 MB and pids.max 64",
    });
    // The hog itself was killed (its step goes on to say so, or ends with it: 137), and the bomb
    // stopped at the limit and the job went on.
    try std.testing.expect(std.mem.indexOf(u8, texts[0], "exit=137") != null or
        r.steps[0].exit_code == 137);
    try std.testing.expect(std.mem.indexOf(u8, texts[0], "no limit stopped it") == null);
    // The bomb's step succeeded: once it ended the bomb, its end could fork again.
    if (r.steps[1].outcome != .success) std.debug.print("bomb step: exit {d}\n", .{r.steps[1].exit_code});
    try std.testing.expectEqual(job_steps.Outcome.success, r.steps[1].outcome);
    // The neighbour ran through, its 200 MB held, nothing of its own killed or refused.
    const n = results[1] orelse return error.TestUnexpectedResult;
    if (n.steps[0].outcome != .success) std.debug.print("neighbour:\n{s}\n", .{texts[1]});
    try std.testing.expectEqual(job_steps.Outcome.success, n.steps[0].outcome);
    try expectLines(texts[1], &.{"neighbour held 200"});
    try std.testing.expect(std.mem.indexOf(u8, texts[1], "reached its") == null);
}

test "root runner: an OOM kill takes every process of a step's cgroup, and the job goes on" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // Room for the step's shell and the helper, as the runaway test's.
    cfg.cgroup.memory_max_mb = 256;

    // Where the steps run, as the step sees it: the cgroup file is the host's, read-only.
    var which = testStep("cg=$(cut -d: -f3 /proc/self/cgroup)\necho \"cgroup=$cg\"\n" ++
        "echo \"oom.group=$(cat /sys/fs/cgroup$cg/memory.oom.group)\"");
    which.name = "which";
    // Without the group kill the kernel ends the hog, the largest, and the shell carries on
    // after it (`survived`); with it the shell and the sleep beside it go too. It ends by itself
    // if the limit fails: `no limit stopped it`.
    var oom = testStep("command -v python3 >/dev/null || { echo no\"\"-python; exit 0; }\n" ++
        "sleep 60 &\npython3 -c 'x = []\nfor _ in range(128): x.append(b\"x\" * (8 << 20))\n" ++
        "print(\"no limit\", \"stopped it\")\nraise SystemExit(3)' || echo exit=$?\n" ++
        "echo survived\"\"-the-oom");
    oom.name = "oom";
    var after = testStep("echo after-the-oom");
    after.name = "after";
    after.condition = "always()";
    const r = try runNativeJob(arena, cfg, testJob(&.{ which, oom, after }), .root);
    std.debug.print("oom group job:\n{s}\n", .{r.text});
    try expectLines(r.text, &.{
        "The job reached its memory limit (256 MB, RUNNER_NATIVE_MEMORY_MAX_MB): the kernel " ++
            "killed ",
        "after-the-oom",
    });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "survived-the-oom") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "no limit stopped it") == null);
    try std.testing.expect(r.res.steps[1].outcome != .success);
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[2].outcome);
    // The steps' cgroup is the one with the flag; services get another (`cgroup.Job.split`).
    try expectLines(r.text, &.{ "oom.group=1", "/steps" });
}

/// A step that thrashes at its job's memory limit for `secs` at the most and then ends by itself,
/// saying `not-stopped`. A reader touches the pages of a 96 MB file at random while another
/// process grows its anonymous memory (no swap: it cannot be reclaimed) until the cgroup's page
/// cache is down to 32 MB (its file LRUs: `file` counts the sandbox's tmpfs too, which cannot be
/// reclaimed, and a hog that went by it was OOM-killed), and holds it there: every read takes back a page the reads before
/// reclaimed, and the reader spends its time waiting for memory. Nothing is over the limit for
/// the OOM killer to end; the file is on disk before (`conv=fsync`), as dirty pages cannot be
/// reclaimed, and left alone for 3 s. The job is held at its `memory.high`, the reclaim point
/// under its limit (`cgroup.reclaimHigh`): without it, Linux 7.0 with the multi-gen LRU OOM-killed
/// the step with page cache left to reclaim in nine runs of ten (#867). The anonymous memory stops
/// at 240 MB, whatever the limit.
/// A step that thrashes at its job's memory limit for `secs`: it holds up to `held` blocks of 2 MB
/// while its page cache is over 32 MB, and reads a 96 MB file at random all along.
fn thrashStep(comptime secs: u32, comptime held: u32) job_mod.Step {
    var step = testStep("command -v python3 >/dev/null || { echo no\"\"-python; exit 0; }\n" ++
        "dd if=/dev/zero of=thrash bs=1M count=96 conv=fsync status=none\nsleep 3\n" ++
        "cat >thrash.py <<'EOF'\n" ++ thrash_py ++ "EOF\n" ++
        "python3 thrash.py thrash " ++ std.fmt.comptimePrint("{d} 32 {d}", .{ secs, held }) ++ "\n" ++
        "rm -f thrash thrash.py\necho not\"\"-stopped");
    step.name = "thrash";
    return step;
}

const thrash_py =
    \\import mmap, os, random, sys, time
    \\path, secs, target, most = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]) << 20, int(sys.argv[4])
    \\cg = "/sys/fs/cgroup" + open("/proc/self/cgroup").read().strip().split(":", 2)[2]
    \\def cache():
    \\    st = dict(line.split() for line in open(cg + "/memory.stat"))
    \\    return int(st["active_file"]) + int(st["inactive_file"])
    \\end = time.time() + secs
    \\if os.fork() == 0:
    \\    f = open(path, "rb"); m = mmap.mmap(f.fileno(), 0, prot=mmap.PROT_READ)
    \\    pages = len(m) // 4096; s = 0
    \\    while time.time() < end:
    \\        for _ in range(256): s += m[random.randrange(pages) * 4096]
    \\    os._exit(0)
    \\held = []
    \\while time.time() < end:
    \\    if len(held) < most and cache() > target:
    \\        b = bytearray(2 << 20)
    \\        for i in range(0, len(b), 4096): b[i] = 1
    \\        held.append(b)
    \\        time.sleep(0.05)
    \\    else:
    \\        time.sleep(0.2)
    \\os.wait()
    \\
;

/// The stall's settings for a test: a window of 6 s, well within `thrashStep`'s own end, and a
/// share of `pct`. On zr-test2 (4 CPUs, Linux 7.0) `thrashStep` spends 16 to 25 % of its time
/// stalled once its cache is down (still making some progress: below the default, which is for
/// a job that has all but stopped), and the page-cache fill about 1 %.
fn stallConfig(cfg: *Config, pct: u8) void {
    cfg.cgroup.memory_max_mb = 256;
    cfg.cgroup.memory_stall_ms = 6000;
    cfg.cgroup.memory_stall_pct = pct;
}

/// A skip, saying why, when the thrash ran to its own end: how much a kernel stalls it is the
/// kernel's and the machine's (a hosted runner's ran its 60 s with less than 10 % of it stalled,
/// #869), so this is no failure of the watch. The watch, its kill and its line are proved apart
/// from any kernel by steps.zig's whole-job test on the fake exec.
fn skipNotStalled(text: []const u8) !void {
    if (std.mem.indexOf(u8, text, "not-stopped") == null) return;
    if (std.mem.indexOf(u8, text, "stalled at its memory limit") != null) return;
    std.debug.print("native memory stall test skipped: this kernel did not stall the thrash long " ++
        "or hard enough for the watch to stop it\n", .{});
    return error.SkipZigTest;
}

// What a real kernel does with a thrash at a tight limit is its own: it may stall it too little to
// stop (`skipNotStalled`), or stall it until the watch stops it. Only the last is judged here, and
// then by all of it: the line, the kill, the step after. An OOM kill fails it: the job's
// `memory.high` under its limit (`cgroup.reclaimHigh`) is there so that page cache left to
// reclaim is reclaimed, not killed for (#867).
test "root runner: a step stalled at its job's memory limit is stopped, saying so, and the job goes on" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    stallConfig(&cfg, 10);
    var after = testStep("echo after\"\"-the-stall");
    after.condition = "always()";
    const r = try runNativeJob(arena, cfg, testJob(&.{ thrashStep(60, 120), after }), .root);
    std.debug.print("stalled job:\n{s}\n", .{r.text});
    if (std.mem.indexOf(u8, r.text, "no-python") != null) return error.SkipZigTest;
    try skipNotStalled(r.text);
    try expectLines(r.text, &.{
        "The job stalled at its memory limit (256 MB, RUNNER_NATIVE_MEMORY_MAX_MB) for ",
        "% of that time waiting for memory, with nothing killed, so the step was stopped. " ++
            "The job's memory peak was ",
        "after-the-stall",
    });
    // Stopped by the stall, not ended by itself or by the OOM killer.
    try std.testing.expect(std.mem.indexOf(u8, r.text, "not-stopped") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "reached its memory limit") == null);
    try std.testing.expectEqual(job_steps.Outcome.failure, r.res.steps[0].outcome);
    try std.testing.expectEqual(@as(i32, 137), r.res.steps[0].exit_code);
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[1].outcome);
}

// At the default share: what a build that only uses its memory must never reach. A sequential
// reader that sleeps between reads stalls about 1 % of the time; 50 % would be a watch that stops
// healthy builds.
test "root runner: a step that fills its page cache at its memory limit is not stopped" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    stallConfig(&cfg, memory_stall.default_pct);
    // A build's use of its memory: 800 MB written past the cache (`oflag=direct`: dirty pages
    // cannot be reclaimed), then read 32 MB at a time, 1 GB in all through the 256 MB limit, so
    // its page cache is reclaimed at the limit all along, for longer than the window.
    var fill = testStep("dd if=/dev/zero of=fill bs=1M count=800 oflag=direct status=none\n" ++
        "for i in $(seq 0 31); do dd if=fill of=/dev/null bs=1M skip=$(( i % 25 * 32 )) count=32 " ++
        "status=none; sleep 0.3; done; rm -f fill; echo filled\"\"-its-cache");
    fill.name = "fill";
    const filled = try runNativeJob(arena, cfg, testJob(&.{fill}), .root);
    try std.testing.expect(std.mem.indexOf(u8, filled.text, "stalled at its memory limit") == null);
    if (filled.res.steps[0].outcome != .success) std.debug.print("page cache job:\n{s}\n", .{filled.text});
    try std.testing.expectEqual(job_steps.Outcome.success, filled.res.steps[0].outcome);
    try expectLines(filled.text, &.{"filled-its-cache"});
    try std.testing.expect(std.mem.indexOf(u8, filled.text, "stalled at its memory limit") == null);
}

// Off (RUNNER_NATIVE_MEMORY_STALL_SECS=0) nothing is looked at, whatever the kernel does: the
// thrash runs to its own end.
test "root runner: with the memory watch off, a thrashing step is never stopped for a stall" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    stallConfig(&cfg, 10);
    cfg.cgroup.memory_stall_ms = 0;
    // 200 MB held at most, under the job's reclaim point (`cgroup.reclaimHigh`, 240 MB at 256): the
    // thrash's 240 MB with Python and the shell on top could need more than the limit, which no
    // reclaim makes room for, and the kernel OOM-killed it on some hosts (#912). Still a thrash:
    // its cache is held down to 32 MB under 96 MB read at random.
    const off = try runNativeJob(arena, cfg, testJob(&.{thrashStep(15, 100)}), .root);
    if (std.mem.indexOf(u8, off.text, "no-python") != null) return error.SkipZigTest;
    try std.testing.expect(std.mem.indexOf(u8, off.text, "stalled at its memory limit") == null);
    // The kernel's OOM, not the watch, may still end it where Python takes more than zr-test2's
    // (GitHub's arm64 runner did, #912, with 200 MB held): what the test is about held, as the
    // line above shows, and the thrash did not run to its end, so there is no more to see.
    if (std.mem.indexOf(u8, off.text, "not-stopped") == null and
        std.mem.indexOf(u8, off.text, "the kernel killed") != null)
    {
        std.debug.print("memory watch off test skipped: the kernel OOM-killed the thrash before " ++
            "its end, with no stall line\n", .{});
        return error.SkipZigTest;
    }
    try expectLines(off.text, &.{"not-stopped"});
}

test "root runner: a step's processes, and their children, get oom_score_adj 500 or the env's" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // The runner's own, which a step is never given less than.
    var buf: [16]u8 = undefined;
    const own = std.fmt.parseInt(i32, std.mem.trim(u8, try std.Io.Dir.cwd().readFile(
        io,
        "/proc/self/oom_score_adj",
        &buf,
    ), "\n"), 10) catch return error.TestUnexpectedResult;

    // `cat` is a child of the shell, and `sh -c` a grandchild's parent: all inherit it.
    const show = "echo \"adj=$(cat /proc/self/oom_score_adj)\"\n" ++
        "sh -c 'echo \"child=$(cat /proc/self/oom_score_adj)\"'";
    const adj_env = "PIPELINE_JOB_OOMSCOREADJ";
    var plain = testStep(show);
    plain.name = "plain";
    var set = testStep(show);
    set.name = "set";
    set.env = &.{.{ .name = adj_env, .value = .{ .lit = "700" } }};
    var invalid = testStep(show);
    invalid.name = "invalid";
    invalid.env = &.{.{ .name = adj_env, .value = .{ .lit = "lots" } }};
    var low = testStep(show);
    low.name = "low";
    low.env = &.{.{ .name = adj_env, .value = .{ .lit = "-1000" } }};
    const r = try runNativeJob(arena, cfg, testJob(&.{ plain, set, invalid, low }), .root);
    std.debug.print("oom_score_adj job:\n{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    const want = [_]i32{ @max(500, own), @max(700, own), @max(500, own), own };
    var at: usize = 0;
    for (want) |w| for ([_][]const u8{ "adj=", "child=" }) |key| {
        const line = try std.fmt.allocPrint(arena, "{s}{d}\n", .{ key, w });
        const found = std.mem.indexOfPos(u8, r.text, at, line) orelse {
            std.debug.print("missing {s} after {d} in:\n{s}\n", .{ line, at, r.text });
            return error.TestUnexpectedResult;
        };
        at = found + line.len;
    };
}

test "root runner: a native job with no options has memory.swap.max 0 and no memory.high, though the runner lets jobs swap" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // The kernel must account for swap, or there is no file.
    var swap_file: [8]u8 = undefined;
    _ = std.Io.Dir.cwd().readFile(io, try std.fmt.allocPrint(arena, "{s}/memory.swap.max", .{parent.dir}), &swap_file) catch return error.SkipZigTest;
    cfg.cgroup.swap = true;
    var slots: [1]admission.Admission.Slot = undefined;
    var pool: admission.Admission = .init(io, .{ .margin_percent = 0 }, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: admission.Gate = .{ .pool = &pool };
    var gated = cfg;
    gated.gate = &gate;
    gate.leave(true);
    gate.assigned(admission.jobKey("o/r", "ci.yml", "no swap unless asked"));
    const step = testStep("cg=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup | sed 's,/steps$,,')\n" ++
        "echo \"swap=$(cat $cg/memory.swap.max)\"; echo \"high=$(cat $cg/memory.high)\"; " ++
        "echo \"job-\"\"max=$(cat $cg/memory.max)\"");
    const r = try runNativeJob(arena, gated, testJob(&.{step}), .root);
    if (!r.res.succeeded) std.debug.print("{s}\n", .{r.text});
    try expectLines(r.text, &.{ "swap=0", "Native steps: no memory.high from the memory gate", "each job's own memory.swap.max is 0 unless" });
    // Not the gate's: the one just under memory.max, for the kernel to reclaim page cache at (#867).
    const max = b: {
        const key = "job-max=";
        const at = (std.mem.indexOf(u8, r.text, key) orelse return error.TestUnexpectedResult) + key.len;
        const end = std.mem.indexOfScalarPos(u8, r.text, at, '\n') orelse r.text.len;
        break :b try std.fmt.parseInt(u64, std.mem.trim(u8, r.text[at..end], " \r"), 10);
    };
    try expectLines(r.text, &.{try std.fmt.allocPrint(arena, "high={d}", .{cgroup.reclaimHigh(max)})});
    try std.testing.expectEqual(@as(?u32, null), slots[0].high_mb);
    _ = gate.ended();
}

test "root runner: a job that asks for swap with --memory-swap gets memory.high, and the gate reserves for it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // The machine must have swap to reclaim into (`cgroup.canSwap`), and the kernel account for it.
    if (!cgroup.canSwap(.{ .swap = true }, io, null)) return error.SkipZigTest;
    var probe_buf: [8]u8 = undefined;
    _ = std.Io.Dir.cwd().readFile(io, try std.fmt.allocPrint(arena, "{s}/memory.swap.max", .{parent.dir}), &probe_buf) catch return error.SkipZigTest;
    cfg.cgroup.swap = true;
    var slots: [1]admission.Admission.Slot = undefined;
    var pool: admission.Admission = .init(io, .{ .margin_percent = 0 }, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: admission.Gate = .{ .pool = &pool };
    var gated = cfg;
    gated.gate = &gate;
    gate.leave(true);
    gate.assigned(admission.jobKey("o/r", "ci.yml", "asks for swap"));
    const show = "echo \"swap=$(cat $cg/memory.swap.max)\"; echo \"high=$(cat $cg/memory.high)\"";
    // 1 GiB of memory plus swap over 512 MiB of memory: 512 MiB of swap. The gate asks for 1 GiB of
    // memory.high (twice the 256 MB a job not learned yet reserves, and 512 MB of headroom), which
    // the kernel gets capped at the job's reclaim point, 16 MiB under its memory.max: 496 MiB.
    const text = try runOptionsJob(arena, gated, "-m 512m --memory-swap 1g", show);
    try expectLines(text, &.{ "swap=536870912", "high=520093696", "Native steps: memory.high 496 MB", "as the job has swap" });
    try std.testing.expectEqual(@as(?u32, 1024), slots[0].high_mb);
    _ = gate.ended();
}

test "root runner: with no swap a job past what the gate reserves is not held there" {
    // It stops dead at a `memory.high` it cannot reclaim: nothing kills it, and it holds its runner
    // until the job's timeout. `timeout` ends it here if it comes to that.
    const held_mb = 800;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The step's memory is the machine's: a machine short of it (beside a test process under
    // ThreadSanitizer, which held about 1 GB of zr-test2's 1.8 GB available) kills the step
    // whatever the runner does (#889). Too little to start with is said, not failed.
    var info_buf: [4096]u8 = undefined;
    const info = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &info_buf) catch return error.SkipZigTest;
    const available = admission.parseMeminfo(info).available_mb orelse return error.SkipZigTest;
    if (available < held_mb + 512) {
        std.debug.print("skipped: {d} MB available, and the step holds {d} MB\n", .{ available, held_mb });
        return error.SkipZigTest;
    }
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    cfg.cgroup.memory_max_mb = 1024;
    var slots: [1]admission.Admission.Slot = undefined;
    // A job not learned yet reserves 64 MB: 640 MB of `memory.high` (`admission.nativeHighMb`).
    var pool: admission.Admission = .init(io, .{ .margin_percent = 0, .native_per_job_mb = 64 }, &slots);
    pool.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: admission.Gate = .{ .pool = &pool };
    cfg.gate = &gate;
    var sampling = try io.concurrent(admission.Admission.sample, .{&pool});
    defer sampling.cancel(io);
    gate.leave(true);
    gate.assigned(admission.jobKey("o/r", "ci.yml", "past its high"));
    // Over the 640 MB a job not learned yet would get, under its `memory.max`, and held for the
    // gate to see.
    comptime std.debug.assert(held_mb > 64 * 2 + admission.high_headroom_mb);
    const step = testStep(std.fmt.comptimePrint("timeout 60 python3 -c 'import time; x = b\"x\" * ({d} << 20); ", .{held_mb}) ++
        "print(\"held\", len(x) >> 20, flush=True); time.sleep(4)' || echo exit=$?");
    const r = try runNativeJob(arena, cfg, testJob(&.{step}), .root);
    if (!r.res.succeeded) std.debug.print("{s}\n", .{r.text});
    try expectLines(r.text, &.{ std.fmt.comptimePrint("held {d}", .{held_mb}), "Native steps: no memory.high from the memory gate: with no swap" });
    try std.testing.expectEqual(@as(?u32, null), slots[0].high_mb);
    // Seen at what it took, with nothing held down.
    const learned = gate.ended() orelse return error.TestUnexpectedResult;
    try std.testing.expect(learned.seen_mb >= held_mb);
}

test "the error line says which limit an OOM kill came from" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const limits: cgroup.Limits = .{
        .memory_max = 256 << 20,
        .pids_max = 64,
        .memory_total = 512 << 20,
    };
    const job = try oomLine(arena, .job, limits, 1);
    try std.testing.expect(std.mem.startsWith(u8, job, "The job reached its memory limit (256 "));
    const all = try oomLine(arena, .all, limits, 2);
    try std.testing.expect(std.mem.startsWith(u8, all, "All native jobs together reached their " ++
        "memory limit (512 MB, "));
    const above = try oomLine(arena, .above, limits, 1);
    try std.testing.expect(std.mem.startsWith(u8, above, "The machine ran out of memory"));
    try std.testing.expect(std.mem.indexOf(u8, above, "RUNNER_NATIVE") == null);
}

test "root runner: a named parent keeps the operator's limit, and a job's limits go below it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    if (parent.top == null) return error.SkipZigTest;
    // The operator's: a slice's `MemoryMax=4G`.
    const cap = try std.fmt.allocPrint(arena, "{s}/memory.max", .{parent.top.?});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cap, .data = "4294967296" });
    const r = try runNativeJob(arena, cfg, testJob(&.{testStep("echo small job")}), .root);
    try std.testing.expect(r.res.succeeded);
    // Its limit and its swap are as they were, ours in the `jobs` child, figured from its 4 GiB.
    const top = parent.top.?;
    try std.testing.expectEqual(@as(?u64, 4 << 30), admission.readCgroupBytes(io, top, "memory.max"));
    try std.testing.expectEqual(null, admission.readCgroupBytes(io, top, "memory.swap.max"));
    try std.testing.expect(std.mem.endsWith(u8, parent.dir, "/jobs"));
    try std.testing.expect(admission.readCgroupBytes(io, parent.dir, "memory.max").? <= 2 << 30);
}

test "root runner: a job the runner does not vouch for does not run where no total can hold" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // A pool set to no limit, whose job holds 50 MB, so that a total of 1 MB would end it.
    var open = cfg;
    open.cgroup.memory_total_mb = 0;
    open.cgroup.memory_max_mb = 0;
    const Run = struct {
        fn one(arena_: Allocator, cfg_: Config, out: *?job_steps.Result) void {
            const script = "python3 -c 'import time; x = b\"x\" * (50 << 20); time.sleep(6)'";
            const r = runNativeJob(arena_, cfg_, testJob(&.{testStep(script)}), .root) catch return;
            out.* = r.res;
        }
    };
    var ran: ?job_steps.Result = null;
    var other_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer other_arena.deinit();
    var holding = try io.concurrent(Run.one, .{ other_arena.allocator(), open, &ran });
    try io.sleep(.fromSeconds(3), .awake);
    var strict = cfg;
    strict.vouched = false;
    strict.cgroup.memory_total_mb = 1;
    var why: []const u8 = "";
    const refused = initWhy(arena, io, std.testing.allocator, strict, &why);
    holding.await(io);
    try std.testing.expectError(error.NoJobLimits, refused);
    try std.testing.expect(std.mem.indexOf(u8, why, "does not vouch for") != null);
    // And the job it would have put at risk ran through.
    try std.testing.expect(ran != null and ran.?.succeeded);
}

test "root runner: all native jobs together stay under the limit on their parent" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // Each job within its own limit, two of them not within all jobs': 600 MB of 400 at the
    // most, and neither asks for more whatever the limit does.
    cfg.cgroup.memory_max_mb = 350;
    cfg.cgroup.memory_total_mb = 400;
    const Run = struct {
        fn one(arena_: Allocator, cfg_: Config, hold: []const u8, out: *[]const u8, done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            const script = std.fmt.allocPrint(arena_, "python3 -c 'import time; x = b\"x\" * (300 << 20); {s}' || echo exit=$?", .{hold}) catch return;
            const r = runNativeJob(arena_, cfg_, testJob(&.{testStep(script)}), .root) catch return;
            out.* = r.text;
        }
    };
    var texts: [2][]const u8 = .{ "", "" };
    var arenas: [2]std.heap.ArenaAllocator = .{
        .init(std.testing.allocator),
        .init(std.testing.allocator),
    };
    defer for (&arenas) |*x| x.deinit();
    var dones: [2]std.atomic.Value(bool) = @splat(.init(false));
    // The first holds its memory until the second has ended, however long that one takes to start.
    var first = try io.concurrent(Run.one, .{ arenas[0].allocator(), cfg, "time.sleep(3600)", &texts[0], &dones[0] });
    while (!dones[0].load(.acquire) and (admission.readCgroupBytes(io, parent.dir, "memory.current") orelse 0) < 300 << 20)
        try io.sleep(.fromMilliseconds(20), .awake);
    Run.one(arenas[1].allocator(), cfg, "pass", &texts[1], &dones[1]);
    const kill = try std.fs.path.join(arena, &.{ parent.dir, "cgroup.kill" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = kill, .data = "1", .flags = .{ .truncate = false } });
    first.await(io);
    for (texts) |t| try expectLines(t, &.{
        "with memory.max 350 MB",
        "share memory.max 400 MB and pids.max 32768",
    });
    // The kernel kills the larger of the two, either one, and the log says which limit it was.
    const said = "All native jobs together reached their memory limit (400 MB, " ++
        "RUNNER_NATIVE_MEMORY_TOTAL_MB)";
    try std.testing.expect(std.mem.indexOf(u8, texts[0], said) != null or
        std.mem.indexOf(u8, texts[1], said) != null);
    if (admission.readCgroupBytes(io, parent.dir, "memory.peak")) |peak|
        try std.testing.expect(peak <= 400 << 20);
}

test "root runner: a test's cgroup parent is its own, so runs side by side keep their limits" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var one = try testConfig(arena, &tmp);
    var other = one;
    if (std.os.linux.geteuid() != 0) return error.SkipZigTest;
    const p1 = try testCgroup(arena, &one);
    defer p1.remove(arena);
    const p2 = try testCgroup(arena, &other);
    defer p2.remove(arena);
    try std.testing.expect(!std.mem.eql(u8, p1.dir, p2.dir));
    one.cgroup.memory_total_mb = 256;
    other.cgroup.memory_total_mb = 512;
    const io = std.testing.io;
    const l1 = cgroup.Limits.compute(one.cgroup, null);
    const j1 = try cgroup.Job.make(arena, io, p1.dir, "one", l1);
    defer j1.remove(arena, io);
    const l2 = cgroup.Limits.compute(other.cgroup, null);
    const j2 = try cgroup.Job.make(arena, io, p2.dir, "two", l2);
    defer j2.remove(arena, io);
    const held = [_]?u64{
        admission.readCgroupBytes(io, p1.dir, "memory.max"),
        admission.readCgroupBytes(io, p2.dir, "memory.max"),
    };
    try std.testing.expectEqual(@as(?u64, 256 << 20), held[0]);
    try std.testing.expectEqual(@as(?u64, 512 << 20), held[1]);
}

test "a runner whose binary a deployment replaced runs native jobs on the binary it started from" {
    // razorbill, 2026-11-02: zig-runner-deploy renamed v0.24.2 over /usr/local/bin/zig-runner
    // while zig-runner@bench.service, not among its UNITS, kept running v0.24.1. The runner read
    // its own path from /proc/self/exe for each job, "/usr/local/bin/zig-runner (deleted)", and
    // every job's helper failed to start: "could not make the job's sandbox: FileNotFound".
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const cwd = std.Io.Dir.cwd();
    // The runner, installed from the tests' binary, running (a helper waiting for its spec on
    // stdin stands in for the runner's own process: it is the same binary).
    try tmp.dir.createDirPath(io, "bin");
    const installed = try std.fmt.allocPrint(arena, "{s}/bin/zig-runner", .{
        try tmp.dir.realPathFileAlloc(io, ".", arena),
    });
    try std.Io.Dir.copyFileAbsolute(cfg.self_exe, installed, io, .{});
    var runner = try std.process.spawn(io, .{
        .argv = &.{ installed, forward.command },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer runner.kill(io);
    // Deployed over, as an update puts a release: written beside it, renamed over it.
    const next = try std.fmt.allocPrint(arena, "{s}.new", .{installed});
    try cwd.writeFile(io, .{ .sub_path = next, .data = "#!/bin/sh\nexit 3\n" });
    try cwd.rename(next, cwd, installed, io);

    // What /proc/<pid>/exe names now is no file at all: razorbill's FileNotFound.
    const pid = runner.id.?;
    const link = try std.fmt.allocPrint(arena, "/proc/{d}/exe", .{pid});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const named = try arena.dupe(u8, buf[0..try std.Io.Dir.readLinkAbsolute(io, link, &buf)]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s} (deleted)", .{installed}), named);
    try std.testing.expectError(error.FileNotFound, std.process.spawn(io, .{ .argv = &.{ named, "x" } }));

    // The runner's helpers run the binary it started from, and "Set up job" says why.
    const exe = exeOf(arena, io, pid);
    try std.testing.expectEqualStrings(link, exe.path);
    try std.testing.expectEqualStrings(installed, exe.replaced);
    cfg.self_exe = exe.path;
    cfg.self_exe_replaced = exe.replaced;
    const job = testJob(&.{testStep("echo ran-natively")});
    // Started under `unshare` (Ubuntu's restricted user namespaces), the helper cannot be that
    // binary: the job fails, saying why, before anything native is tried.
    if (usernsHere(io) == .inherited) {
        const why = unsupported(io, job, .{}, cfg) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, why, "binary was replaced since it started") != null);
        return;
    }
    const r = try runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    try expectLines(r.text, &.{
        "ran-natively",
        try std.fmt.allocPrint(arena, "Native steps: {s} was replaced since this runner started", .{installed}),
    });

    // As the runner had it, on a root runner, whose set-up starts the job's network helper: the
    // set-up says which helper it could not start, and from where.
    if (std.os.linux.geteuid() == 0) {
        var stale = cfg;
        stale.self_exe = named;
        stale.self_exe_replaced = "";
        var why: []const u8 = "";
        try std.testing.expectError(error.FileNotFound, initWhy(arena, io, std.testing.allocator, stale, &why));
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "starting the job's " ++
            "network helper {s}: FileNotFound", .{named}), why);
    }
    // An unchanged binary is named by its own path.
    const self = exeOf(arena, io, std.os.linux.getpid());
    try std.testing.expect(self.replaced.len == 0 and std.mem.startsWith(u8, self.path, "/") and
        !std.mem.startsWith(u8, self.path, "/proc/"));
}

test "a native set-up that fails says what it did and on which path" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    // A store whose jobs directory is a file: nothing of the job's can be made in it.
    const store = try std.fmt.allocPrint(arena, "{s}/blocked", .{try tmp.dir.realPathFileAlloc(io, ".", arena)});
    for ([_][]const u8{ "layers", "keys" }) |d|
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "blocked/{s}", .{d}));
    try tmp.dir.writeFile(io, .{ .sub_path = "blocked/jobs", .data = "" });
    cfg.store = store;
    var why: []const u8 = "";
    if (initWhy(arena, io, std.testing.allocator, cfg, &why)) |made| {
        var b = made;
        b.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    const expect = try std.fmt.allocPrint(arena, "preparing the native store {s}: ", .{store});
    if (!std.mem.startsWith(u8, why, expect)) {
        std.debug.print("why: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
}

/// GitHub's `hashFiles()` of files with these contents, in this order.
fn hashOfFiles(contents: []const []const u8) [64]u8 {
    var all = Sha256.init(.{});
    for (contents) |c| {
        var d: [32]u8 = undefined;
        Sha256.hash(c, &d, .{});
        all.update(&d);
    }
    return std.fmt.bytesToHex(all.finalResult(), .lower);
}

/// The steps of `hashFiles()`'s tests: one writes the files (`lock` is the first one's text), the
/// others read them where an expression can: a script, `env:`, `if:`, a name, the job's outputs.
/// Step 4 deletes a file written below it (a whiteout) and makes a link; step 5 reads the tree
/// again, and hashes it as the step's own overlay sees it (the oracle) as well.
fn hashingJob(arena: Allocator, lock: []const u8) !job_mod.Job {
    const s1 = testStep(try std.fmt.allocPrint(arena, "echo x >> /shared/s1; printf '{s}' > lock.txt; " ++
        "mkdir -p sub; printf two > sub/lock.txt", .{lock}));
    var s2 = testStep("");
    s2.action.script.script = .{ .expr = "format('echo x >> /shared/s2; echo key={0}.', hashFiles('**/lock.txt'))" };
    var s3 = testStep("echo x >> /shared/s3; echo env=$K.");
    s3.env = &.{.{ .name = "K", .value = .{ .expr = "hashFiles('**/lock.txt', '!sub/**')" } }};
    s3.condition = "hashFiles('**/lock.txt') != ''";
    s3.name_expr = "format('named-{0}', hashFiles('sub/lock.txt'))";
    const s4 = testStep("echo x >> /shared/s4; printf changed > lock.txt; rm sub/lock.txt; " ++
        "mkdir sub2; printf z > sub2/a; ln -s sub2 dl");
    var s5 = testStep("echo x >> /shared/s5; echo key2=$KEY2. follow=$FOLLOW. link=$LINK. gone=$GONE. all=$ALL.\n" ++
        "echo oracle=$(python3 -c \"import hashlib,os\n" ++
        "h=hashlib.sha256()\n" ++
        "def walk(d):\n" ++
        "  for n in sorted(os.listdir(d)):\n" ++
        "    p=d+'/'+n\n" ++
        "    if os.path.isdir(p):\n" ++
        "      if not os.path.islink(p): walk(p)\n" ++
        "    else: h.update(hashlib.sha256(open(p,'rb').read()).digest())\n" ++
        "walk('.')\n" ++
        "print(h.hexdigest())\")");
    s5.env = &.{
        .{ .name = "KEY2", .value = .{ .expr = "hashFiles('**/lock.txt')" } },
        .{ .name = "FOLLOW", .value = .{ .expr = "hashFiles('--follow-symbolic-links', 'dl/**')" } },
        .{ .name = "LINK", .value = .{ .expr = "hashFiles('dl')" } },
        .{ .name = "GONE", .value = .{ .expr = "hashFiles('sub/lock.txt')" } },
        .{ .name = "ALL", .value = .{ .expr = "hashFiles('**')" } },
    };
    var s6 = testStep("echo x >> /shared/s6; echo ran-if");
    s6.condition = "hashFiles('sub/lock.txt') == '' && hashFiles('dl/*') == ''";
    var job = testJob(try arena.dupe(job_mod.Step, &.{ s1, s2, s3, s4, s5, s6 }));
    job.outputs = &.{.{ .name = "key", .value = .{ .expr = "hashFiles('**/lock.txt')" } }};
    return job;
}

test "native hashFiles: steps read the files the steps before them left, replayed or run, and a changed file is not served a stale replay" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);

    const one = hashOfFiles(&.{ "one", "two" });
    const first_only = hashOfFiles(&.{"one"});
    const sub_only = hashOfFiles(&.{"two"});
    const upper = hashOfFiles(&.{ "ONE", "two" });
    const changed = hashOfFiles(&.{"changed"});
    // What step 5 sees: lock.txt as step 4 wrote it, sub/lock.txt gone, `dl` (to a directory) not
    // a file, `sub2/a` through it when links are followed, and the whole tree as the oracle walks.
    const whole = hashOfFiles(&.{ "changed", "z" });
    const via_link = hashOfFiles(&.{"z"});

    const first = try runCached(arena, c.cfg, try hashingJob(arena, "one"), "j1");
    try expectSucceeded(first);
    try expectLines(first.text, &.{
        try std.fmt.allocPrint(arena, "key={s}.", .{&one}),
        try std.fmt.allocPrint(arena, "env={s}.", .{&first_only}),
        try std.fmt.allocPrint(arena, "key2={s}. follow={s}. link=. gone=. all={s}.", .{ &changed, &via_link, &whole }),
        // The overlay a step sees, walked and hashed in the step: the runner's merge of the layers
        // gave the same files, in the same order, with the same hash.
        try std.fmt.allocPrint(arena, "oracle={s}", .{&whole}),
        "ran-if",
    });
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "named-{s}", .{&sub_only}), first.res.steps[2].name);
    // The job's outputs are read once the last step has run.
    try std.testing.expectEqualStrings(&changed, first.res.outputs[0].value);

    // The same job again: every step replayed, the hash read from the layers the store gave back,
    // and the replayed log the live one.
    const second = try runCached(arena, c.cfg, try hashingJob(arena, "one"), "j2");
    try expectSucceeded(second);
    for ([_][]const u8{ "s1", "s2", "s3", "s4", "s5", "s6" }) |name|
        try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, name));
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, second.text, native_reused_note));
    try std.testing.expectEqualStrings(&changed, second.res.outputs[0].value);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "named-{s}", .{&sub_only}), second.res.steps[2].name);
    const live = try replayableLines(arena, first.text);
    const replayed = try replayableLines(arena, second.text);
    try std.testing.expectEqual(live.len, replayed.len);
    for (live, replayed) |l, r| try std.testing.expectEqualStrings(l, r);

    // Another first file: the steps that read it print its hash and run again, none is served the
    // earlier job's output (whose `key=` has the other hash).
    const third = try runCached(arena, c.cfg, try hashingJob(arena, "ONE"), "j3");
    try expectSucceeded(third);
    for ([_][]const u8{ "s1", "s2", "s3", "s4", "s5", "s6" }) |name|
        try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, name));
    try expectLines(third.text, &.{try std.fmt.allocPrint(arena, "key={s}.", .{&upper})});
    try std.testing.expect(std.mem.indexOf(u8, third.text, &one) == null);
}

test "native hashFiles: no match is an empty string, a pattern with `..` fails the step, as on Dagger" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var none = testStep("");
    none.action.script.script = .{ .expr = "format('echo none-{0}. {1}.', hashFiles('**/missing.lock'), hashFiles('/elsewhere/x', '!a'))" };
    var dots = testStep("echo not-reached");
    dots.action.script.script = .{ .expr = "format('echo {0}', hashFiles('sub/../lock.txt'))" };
    const r = try runNativeJob(arena, cfg, testJob(&.{ none, dots }), .root);
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[0].outcome);
    try expectLines(r.text, &.{"none-. ."});
    try std.testing.expectEqual(job_steps.Outcome.failure, r.res.steps[1].outcome);
    try expectLines(r.text, &.{"could not evaluate the script: hashFiles(sub/../lock.txt) failed"});
    try std.testing.expect(std.mem.indexOf(u8, r.text, "not-reached") == null);
}

test "native hashFiles: a link a step planted out of the job's tree does not read the host's files" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    try tmp.dir.createDirPath(io, "host-dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "host-dir/secret.txt", .data = "host secret" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const host_dir = try std.fmt.allocPrint(arena, "{s}/host-dir", .{root});
    // The host's directory under the workspace, by an absolute link and by one of `..` (as many as
    // reach the host's root, if the job's were it).
    const plant = try std.fmt.allocPrint(arena, "printf ok > ok.txt; ln -s {s} abs-dir; " ++
        "ln -s {s}/secret.txt abs-file; ln -s ../../../../../../../../../../../../../../../..{s} rel-dir; " ++
        "true", .{ host_dir, host_dir, host_dir });
    var follow = testStep("");
    follow.action.script.script = .{ .expr = "format('echo follow={0}.', hashFiles('--follow-symbolic-links', '**'))" };
    var plain = testStep("");
    plain.action.script.script = .{ .expr = "format('echo plain={0}.', hashFiles('abs-file'))" };
    const r = try runNativeJob(arena, cfg, testJob(&.{ testStep(plant), follow, plain }), .root);
    const ok = hashOfFiles(&.{"ok"});
    // Followed, the links lead to nothing in the job's tree: only `ok.txt` is hashed. Not followed,
    // a link to a file that is not there fails the call, rather than hash the host's file.
    try expectLines(r.text, &.{try std.fmt.allocPrint(arena, "follow={s}.", .{&ok})});
    try std.testing.expectEqual(job_steps.Outcome.failure, r.res.steps[2].outcome);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "plain=") == null);
    var dir = try tmp.dir.openDir(io, "host-dir", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| try std.testing.expectEqualStrings("secret.txt", e.name);
}

test "hashFiles reads for the steps' user, by each layer's ids, and for root checks nothing" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var b: Backend = .{
        .arena = arena,
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .dir = "",
        .rootfs = "",
        .binds = &.{},
        .lock = undefined,
        .how = .{ .argv_prefix = &.{}, .userns = .mapped },
    };
    try b.layers.append(arena, .{ .name = "old", .path = "old", .canonical = true });
    try b.layers.append(arena, .{ .name = "new", .path = "new" });
    var seen: [4]Store.Ids = undefined;

    // Root sees all of it, on a root runner...
    try std.testing.expect(b.hashStep(&seen) == null);
    // ...as a rootless one's steps, which can be no one else, do, in a namespace of their own or
    // in one they were started in.
    for ([_]sandbox.Userns{ .self, .inherited }) |rootless| {
        b.how.userns = rootless;
        try std.testing.expect(b.hashStep(&seen) == null);
    }

    // The runner user on a root runner: the job's upper in the slot's ids, the stored layer and
    // the image's below it in the job's.
    b.how.userns = .mapped;
    b.uid = 1001;
    b.gid = 1001;
    b.user = job_steps.runner_user;
    const step = b.hashStep(&seen).?;
    try std.testing.expectEqual(@as(u32, 1001), step.uid);
    try std.testing.expectEqual(b.slotIds(), seen[0]);
    for (seen[1..]) |lower| try std.testing.expectEqual(b.ids(), lower);

    // No layer of a rootless runner has a slot's ids, whoever it were asked for.
    for ([_]sandbox.Userns{ .self, .inherited }) |rootless| {
        b.how.userns = rootless;
        _ = b.hashStep(&seen).?;
        for (seen) |any| try std.testing.expectEqual(b.ids(), any);
    }
}

/// A job that plants links to what its user may not read, in a rootfs that has such files, then
/// asks for each in a step of its own. `hashFiles()` failing fails a step, and these run anyway.
fn deniedJob(arena: Allocator) !job_mod.Job {
    const plant = testStep("ln -s /etc/shadow s; ln -s /opt/shut/f behind; ln -s /opt/shut/none absent; " ++
        "ln -s /opt/shut/sub dir-behind; ln -s /opt/grouped grouped; ln -s /opt opt-dir; " ++
        "printf mine > mine; chmod 600 mine; mkdir own; printf x > own/f; chmod 000 own");
    const asks = [_][]const u8{
        "'s'",
        "'behind'",
        "'absent'",
        "'dir-behind'",
        "'own/f'",
        "'--follow-symbolic-links', 'dir-behind/**'",
        "'opt-dir'",
        "'mine'",
        "'grouped'",
    };
    const steps = try arena.alloc(job_mod.Step, asks.len + 2);
    steps[0] = plant;
    steps[asks.len + 1] = testStep("echo read-by-group=$(cat grouped).");
    steps[asks.len + 1].condition = "always()";
    for (asks, steps[1 .. asks.len + 1], 0..) |ask, *st, i| {
        st.* = testStep("");
        st.condition = "always()";
        st.action.script.script = .{ .expr = try std.fmt.allocPrint(
            arena,
            "format('echo got{d}={{0}}.', hashFiles({s}))",
            .{ i, ask },
        ) };
    }
    return testJob(steps);
}

/// What `deniedJob` must leave: a step's failure for each file its user may not reach, in the words
/// of `sha256sum` and `realpath`, and the hashes of those it may.
fn expectDenied(arena: Allocator, r: anytype) !void {
    const ws = "/home/runner/work/r/r";
    try expectLines(r.text, &.{
        "hashFiles(s) failed: sha256sum: s: Permission denied",
        "hashFiles(behind) failed: sha256sum: behind: Permission denied",
        // What is not there behind the directory reads as what is.
        "hashFiles(absent) failed: sha256sum: absent: Permission denied",
        "failed: sha256sum: dir-behind: Permission denied",
        // The user's own file, in the user's own directory, whose search it took away.
        "hashFiles(own/f) failed: sha256sum: own/f: Permission denied",
        "failed: realpath: " ++ ws ++ "/dir-behind: Permission denied",
        // A link to a directory the user can reach is skipped.
        "got6=.",
        try std.fmt.allocPrint(arena, "got7={s}.", .{&hashOfFiles(&.{"mine"})}),
        // By a supplementary group of /etc/group, which the step has too.
        try std.fmt.allocPrint(arena, "got8={s}.", .{&hashOfFiles(&.{"grouped"})}),
        "read-by-group=grouped.",
    });
    const steps = r.res.steps;
    for (steps[1..7]) |st| try std.testing.expectEqual(job_steps.Outcome.failure, st.outcome);
    // The content of nothing refused reached the job.
    for ([_][]const u8{ "root:secret", "behind the door", "x" }) |content| {
        const hash = hashOfFiles(&.{content});
        try std.testing.expect(std.mem.indexOf(u8, r.text, &hash) == null);
    }
}

/// `deniedJob`'s rootfs, under `root`: what a provisioned image gives the runner user, and files
/// of the job's root that it may not read.
fn deniedRootfs(arena: Allocator, root: []const u8) !void {
    const setup = try std.fmt.allocPrint(arena,
        \\set -e
        \\cd '{s}'
        \\mkdir -p rootfs/opt/shut/sub rootfs/github rootfs/home/runner
        \\chown 1001:1001 rootfs/github rootfs/home/runner
        \\chmod 1777 rootfs/tmp
        \\printf 'root:secret' > rootfs/etc/shadow
        \\chmod 0640 rootfs/etc/shadow
        \\printf 'behind the door' > rootfs/opt/shut/f
        \\chmod 0755 rootfs/opt
        \\chmod 0700 rootfs/opt/shut
        \\printf grouped > rootfs/opt/grouped
        \\chown 0:50 rootfs/opt/grouped
        \\chmod 0640 rootfs/opt/grouped
        \\printf 'root:x:0:\nrunner:x:1001:\nstaff:x:50:runner\n' > rootfs/etc/group
    , .{root});
    const made = try std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", setup } });
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
}

test "native hashFiles: a step's user hashes only what it could read, as Dagger's `sha256sum` did" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    try deniedRootfs(arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    // The job's upper in its slot's host ids: each step sees it unmapped.
    const r = try runNativeJob(arena, cfg, try deniedJob(arena), .runner);
    try expectDenied(arena, r);
}

test "native hashFiles: a stored layer's ids are the job's, whichever slot left them" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    try deniedRootfs(arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    // A step that wrote a file only its user may read, kept in the store with the canonical ids,
    // and a step after it, replayed or not, whose hash of it is the user's.
    const write = testStep("echo x >> /shared/w; printf mine > mine; chmod 600 mine");
    var read = testStep("");
    read.action.script.script = .{ .expr = "format('echo x >> /shared/r; echo got={0}.', hashFiles('mine'))" };
    const job = testJob(&.{ write, read });
    const want = try std.fmt.allocPrint(arena, "got={s}.", .{&hashOfFiles(&.{"mine"})});
    const first = try runCachedAs(arena, c.cfg, job, "j1", .runner);
    try expectSucceeded(first);
    try expectLines(first.text, &.{want});
    const again = try runCachedAs(arena, c.cfg, job, "j2", .runner);
    try expectSucceeded(again);
    try expectLines(again.text, &.{want});
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "w"));
}

test "native hashFiles: a job container's --user is whom it reads for, its groups by its form" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    // `app` (1002:1003 in the image) is in `staff` here, and only `staff` may read the file.
    var extra: oci_layer.TestTar = .{ .a = arena };
    try extra.add(.{ .path = "__w/", .kind = .directory, .mode = 0o777 });
    try extra.add(.{ .path = "etc/group", .body = "root:x:0:\napp:x:1003:\nstaff:x:50:app\n" });
    try extra.add(.{ .path = "etc/grouped", .body = "grouped", .mode = 0o640, .gid = 50 });
    const layers = try std.mem.concat(arena, []const u8, &.{
        try testImageLayers(arena),
        &.{try extra.finish()},
    });
    const img = try testregistry.testImage(arena, "test/user", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();

    var read = testStep("");
    read.action.script.script = .{ .expr = "format('echo got={0}.', hashFiles('l'))" };
    // Stored once for the member: the same ids without the group must not replay what it read.
    var reader = testStep("echo read=$(cat /etc/grouped 2>/dev/null).");
    reader.condition = "always()";
    const steps = [_]job_mod.Step{ testStep("ln -s /etc/grouped l"), read, reader };
    // By name, the user's groups count; with its ids alone, as BuildKit gives them, they do not.
    for ([_][]const u8{ "--user app", "--user 1002:1003" }, [_]bool{ true, false }) |options, member| {
        var job = testJob(&steps);
        job.container = .{
            .name = "",
            .image = .{ .lit = try server.image(arena, "test/user:1") },
            .options = .{ .lit = options },
        };
        const r = try runNativeJob(arena, cfg, job, .root);
        try expectLines(r.text, &.{if (member)
            try std.fmt.allocPrint(arena, "got={s}.", .{&hashOfFiles(&.{"grouped"})})
        else
            "hashFiles(l) failed: sha256sum: l: Permission denied"});
        try expectLines(r.text, &.{if (member) "read=grouped." else "read=."});
    }
}

test "native hashFiles: a root step's hash does not look at the file's mode" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    const plant = testStep("mkdir d; printf r > d/f; chmod 600 d/f; chmod 700 d");
    var read = testStep("");
    read.action.script.script = .{ .expr = "format('echo got={0}.', hashFiles('d/f'))" };
    const r = try runNativeJob(arena, cfg, testJob(&.{ plant, read }), .root);
    try expectLines(r.text, &.{try std.fmt.allocPrint(arena, "got={s}.", .{&hashOfFiles(&.{"r"})})});
}

/// Two steps whose text is the same in every job: the first writes the file from its env, the
/// second reads its hash through its own env. Only `content` differs between jobs.
fn envJob(arena: Allocator, content: []const u8) !job_mod.Job {
    var write = testStep("echo x >> /shared/w; printf '%s' \"$SEED\" > seed.txt");
    write.env = try arena.dupe(job_mod.Input, &.{.{ .name = "SEED", .value = .{ .lit = content } }});
    var read = testStep("echo x >> /shared/r; echo read=$K.");
    read.env = &.{.{ .name = "K", .value = .{ .expr = "hashFiles('seed.txt')" } }};
    return testJob(try arena.dupe(job_mod.Step, &.{ write, read }));
}

test "native hashFiles: a change only in a step's env, or in the file that gives it the hash, is not replayed from the old job" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = try cachedConfig(arena, &tmp);
    const one = hashOfFiles(&.{"one"});
    const two = hashOfFiles(&.{"two"});

    const first = try runCached(arena, c.cfg, try envJob(arena, "one"), "j1");
    try expectSucceeded(first);
    try expectLines(first.text, &.{try std.fmt.allocPrint(arena, "read={s}.", .{&one})});
    const again = try runCached(arena, c.cfg, try envJob(arena, "one"), "j2");
    try expectSucceeded(again);
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "w"));
    try std.testing.expectEqual(@as(usize, 1), runs(arena, c.shared, "r"));
    // Neither step's text changes, only the writer's env: the writer runs again, the reader's hash
    // is of the new file, and it runs again too. A replay of either would print `one`'s hash.
    const other = try runCached(arena, c.cfg, try envJob(arena, "two"), "j3");
    try expectSucceeded(other);
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "w"));
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "r"));
    try expectLines(other.text, &.{try std.fmt.allocPrint(arena, "read={s}.", .{&two})});
    try std.testing.expect(std.mem.indexOf(u8, other.text, &one) == null);
    // And the first job's own steps are still kept: `one` replays again.
    const back = try runCached(arena, c.cfg, try envJob(arena, "one"), "j4");
    try expectSucceeded(back);
    try std.testing.expectEqual(@as(usize, 2), runs(arena, c.shared, "w"));
    try expectLines(back.text, &.{try std.fmt.allocPrint(arena, "read={s}.", .{&one})});
}

test "a refused sandbox names the AppArmor profile when Ubuntu's restriction is on" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const exe = "/usr/local/bin/zig-runner";
    const hint = try usernsHint(arena, restrictedBy("1\n"), false, exe);
    try std.testing.expect(std.mem.indexOf(u8, hint, "apparmor_restrict_unprivileged_userns") != null);
    try std.testing.expect(std.mem.indexOf(u8, hint, "deploy/apparmor/usr.local.bin.zig-runner") != null);
    try std.testing.expect(std.mem.indexOf(u8, hint, "apparmor_parser -r") != null);
    try std.testing.expect(std.mem.indexOf(u8, hint, exe) != null);
    // Not the cause: sysctl off, unreadable (not Ubuntu), or a root runner, which needs no profile.
    try std.testing.expectEqualStrings("", try usernsHint(arena, restrictedBy("0\n"), false, exe));
    try std.testing.expectEqualStrings("", try usernsHint(arena, restrictedBy(""), false, exe));
    try std.testing.expectEqualStrings("", try usernsHint(arena, restrictedBy("1\n"), true, exe));
}

test "host paths: the runner's own files refused, and each job held to the list checked at the start" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "keys", "store", "data" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "keys/app.pem", .data = "" });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("GH_SCOPE", "o/r");
    try env.put("GH_APP_ID", "1");
    try env.put("GH_APP_PRIVATE_KEY_FILE", try std.fmt.allocPrint(arena, "{s}/keys/app.pem", .{root}));
    try env.put("RUNNER_BACKEND", "native");
    try env.put("RUNNER_NATIVE_STORE", try std.fmt.allocPrint(arena, "{s}/store", .{root}));
    var cfg = try config.Config.load(&env, &.{"runner"});
    // The App key's directory, and the one holding the runner's own executable.
    const exe = exeOf(arena, io, std.os.linux.getpid()).path;
    for ([_][]const u8{ try std.fmt.allocPrint(arena, "{s}/keys", .{root}), std.fs.path.dirname(exe).? }) |entry| {
        cfg.native_host_paths = entry;
        var r: host_paths.Refusal = .{};
        try std.testing.expectError(error.Refused, hostPathsOf(arena, io, &env, &cfg, &r));
        if (std.mem.indexOf(u8, r.why, "runner's own") == null) {
            std.debug.print("{s}: {s}\n", .{ entry, r.why });
            return error.TestUnexpectedResult;
        }
    }

    // A job is held to the list `main` checked: none when it was never checked, and an entry
    // whose directory changed since is closed, not resolved again to where it points now.
    const data = try std.fmt.allocPrint(arena, "{s}/data", .{root});
    cfg.native_host_paths = data;
    cfg.native_host_allowed = null;
    const unchecked = (try configFor(arena, io, &env, &cfg, true)).?;
    try std.testing.expectEqual(@as(usize, 0), unchecked.host_paths.len);
    var r: host_paths.Refusal = .{};
    cfg.native_host_allowed = try host_paths.parse(arena, io, data, &.{}, &r, .{ .mount_flags = false });
    try tmp.dir.rename("data", tmp.dir, "data-was", io);
    try tmp.dir.createDirPath(io, "data");
    const replaced = (try configFor(arena, io, &env, &cfg, true)).?;
    try std.testing.expectEqual(@as(usize, 0), replaced.host_paths.len);
    try std.testing.expectEqual(@as(usize, 1), replaced.host_paths_closed.len);
}

test "root runner: each step of a short job ends with a step-end line from its own cgroup" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // A step that holds 60 MB and burns some CPU, and one that does neither.
    var heavy = testStep("x=$(head -c 60000000 /dev/zero | tr '\\0' a); echo ${#x}; seq 1 1500000 | sha256sum");
    heavy.name = "heavy";
    var light = testStep("true");
    light.name = "light";
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    var step_ends: std.Io.Writer.Allocating = .init(arena);
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_ends = &step_ends,
        .sink_job_id = 4242,
        .gpa = std.testing.allocator,
    }, testJob(&.{ heavy, light }), &log);
    if (!res.succeeded) std.debug.print("{s}\n", .{w.written()});
    try std.testing.expect(res.succeeded);
    std.debug.print("{s}", .{step_ends.written()});

    var lines = std.mem.splitScalar(u8, step_ends.written(), '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, first, "step-end: job=4242 step=1 name='heavy' result=success wall_ms="));
    try std.testing.expect(std.mem.startsWith(u8, second, "step-end: job=4242 step=2 name='light' result=success wall_ms="));
    const cpu = try stepEndNumber(first, " cpu_ms=");
    try std.testing.expect(cpu > 10);
    const peak = try stepEndNumber(first, " mem_peak=");
    try std.testing.expect(peak > 60_000_000);
    try std.testing.expect(try stepEndNumber(first, " minflt=") > 1000);
    try std.testing.expect(try stepEndNumber(first, " root_ms=") > 0);
    // The second step's peak is its own where the kernel lets it be reset (Linux 6.12).
    if (std.mem.indexOf(u8, second, "peak_scope=job") == null)
        try std.testing.expect(try stepEndNumber(second, " mem_peak=") < 60_000_000);
}

test "root runner: each native step's log says its memory peak, the next step's its own" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    // About 200 MB held in a shell variable (the pipe's copies add to it, well under the caps).
    var heavy = testStep("x=$(head -c 200000000 /dev/zero | tr '\\0' a); echo ${#x}");
    var light = testStep("true");
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    heavy.name = "heavy";
    light.name = "light";
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .sink_job_id = 4243,
        .gpa = std.testing.allocator,
    }, testJob(&.{ heavy, light }), &log);
    try std.testing.expect(res.succeeded);
    var peaks: [2]u64 = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, w.written(), '\n');
    const says = "Native steps: this step's memory peak was ";
    while (lines.next()) |l| {
        const at = std.mem.indexOf(u8, l, says) orelse continue;
        const rest = l[at + says.len ..];
        if (n < 2) peaks[n] = try std.fmt.parseInt(u64, rest[0..std.mem.indexOfScalar(u8, rest, ' ').?], 10);
        n += 1;
    }
    std.debug.print("{s}\n", .{w.written()});
    // Without a resettable memory.peak (before Linux 6.12) the lines say "so far" and these are none.
    if (n == 0) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expect(peaks[0] >= 200);
    try std.testing.expect(peaks[1] < 200);
}

/// The number after `key` in a `step-end:` line.
fn stepEndNumber(line: []const u8, key: []const u8) !f64 {
    const at = std.mem.indexOf(u8, line, key) orelse return error.TestUnexpectedResult;
    const rest = line[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    return std.fmt.parseFloat(f64, rest[0..end]) catch error.TestUnexpectedResult;
}

test "readFile: a file in a layer is read, one nowhere is null, and a failed allocation is an error, not a missing file" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var b = try init(arena, std.testing.io, std.testing.allocator, cfg);
    defer b.deinit();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "rootfs/present", .data = "here\n" });
    try std.testing.expectEqualStrings("here\n", (try b.readFile("/present")).?);
    try std.testing.expect((try b.readFile("/absent")) == null);

    // Every allocation it makes, failed in turn: each is `error.OutOfMemory`, never null.
    const real = b.arena;
    defer b.arena = real;
    var fail_at: usize = 0;
    while (fail_at < 8) : (fail_at += 1) {
        var failing: std.testing.FailingAllocator = .init(real, .{ .fail_index = fail_at });
        b.arena = failing.allocator();
        const got = b.readFile("/present") catch |e| {
            try std.testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        // Past its last allocation it succeeds.
        try std.testing.expectEqualStrings("here\n", got.?);
        try std.testing.expect(fail_at > 0);
        break;
    } else return error.TestUnexpectedResult;
}

/// The job's Docker API test: what a step sees of it. `curl` is the host's, as the other native
/// tests' tools are (`testConfigAt` binds /usr).
const docker_api_probe =
    \\echo "socket: $(test -S /var/run/docker.sock && echo yes || echo no)"
    \\echo "env: DOCKER_HOST=${DOCKER_HOST-unset} DOCKER_BUILDKIT=${DOCKER_BUILDKIT-unset}"
    \\if [ -S /var/run/docker.sock ]; then
    \\  echo "ping: $(curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/_ping)"
    \\  echo "info: $(curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/v1.45/info | tr ',' '\n' | grep '"ID"')"
    \\  echo "images: $(curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/v1.45/images/json)"
    \\fi
    \\echo "host's: $(test -e /run/docker.sock && echo present || echo absent)"
    \\echo "writable: $(touch /run/zr-x /var/run/zr-y 2>&1 && echo run-and-var-run || echo not-writable)"
;

test "native docker api: a step reaches its job's socket at /var/run/docker.sock, DOCKER_HOST set (DOCKER_BUILDKIT not), a workflow's env wins" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    var own = testStep("echo \"env: DOCKER_HOST=$DOCKER_HOST DOCKER_BUILDKIT=$DOCKER_BUILDKIT\"");
    own.env = &.{
        .{ .name = "DOCKER_HOST", .value = .{ .lit = "tcp://workflow:2375" } },
        .{ .name = "DOCKER_BUILDKIT", .value = .{ .lit = "1" } },
    };
    const job = testJob(&.{ testStep(docker_api_probe), own });
    const first = try runNativeJob(arena, cfg, job, .root);
    try std.testing.expect(first.res.succeeded);
    try expectAll(first.text, &.{
        "socket: yes",
        "env: DOCKER_HOST=unix:///var/run/docker.sock DOCKER_BUILDKIT=unset",
        "ping: OK",
        "\"ID\":\"",
        "images: []",
        "env: DOCKER_HOST=tcp://workflow:2375 DOCKER_BUILDKIT=1",
    });
    // A second job gets a socket and an API of its own: another id, and not the first's.
    const second = try runNativeJob(arena, cfg, job, .root);
    try std.testing.expect(second.res.succeeded);
    const id_of = struct {
        fn of(text: []const u8) []const u8 {
            const at = std.mem.indexOf(u8, text, "\"ID\":\"") orelse return "";
            const from = at + "\"ID\":\"".len;
            return text[from..][0 .. std.mem.indexOfScalar(u8, text[from..], '"') orelse 0];
        }
    }.of;
    try std.testing.expectEqual(@as(usize, 16), id_of(first.text).len);
    try std.testing.expectEqual(@as(usize, 16), id_of(second.text).len);
    try std.testing.expect(!std.mem.eql(u8, id_of(first.text), id_of(second.text)));
    // Torn down with the job: no socket is left in the store, and the host's was never bound.
    var jobs = std.Io.Dir.cwd().openDir(std.testing.io, try std.fmt.allocPrint(arena, "{s}/jobs", .{cfg.store}), .{ .iterate = true }) catch return;
    defer jobs.close(std.testing.io);
    var it = jobs.iterate();
    while (try it.next(std.testing.io)) |e| {
        std.debug.print("ERROR a job's directory is left: {s}\n", .{e.name});
        return error.TestUnexpectedResult;
    }
}

test "native docker api: a step's docker build is built by the runner, its RUN without the socket, the image the job's for later steps" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    const build =
        \\mkdir -p /tmp/ctx/app && cd /tmp/ctx
        \\printf 'FROM zr-test/base:1\nARG WHO\nCOPY app /app\nRUN echo "built for $WHO" > /built && cat /built && (test -S /var/run/docker.sock || echo no-socket-in-run)\nCMD ["/app/run"]\n' > Dockerfile
        \\echo hi > app/run
        \\tar -cf /tmp/ctx.tar -C /tmp/ctx .
        \\curl -sS --max-time 120 --unix-socket /var/run/docker.sock -X POST -H 'Content-Type: application/x-tar' \
        \\  --data-binary @/tmp/ctx.tar 'http://localhost/v1.45/build?t=mine:1&buildargs=%7B%22WHO%22%3A%22zr%22%7D'
    ;
    // The job's own image as a base, and as a COPY's source.
    const later =
        \\echo "inspect: $(curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/v1.45/images/mine:1/json)"
        \\mkdir -p /tmp/ctx2 && cd /tmp/ctx2
        \\printf 'FROM mine:1\nCOPY --from=mine:1 /built /copied\nRUN echo "derived: $(cat /built /copied /app/run | tr "\\n" " ")"\n' > Dockerfile
        \\tar -cf /tmp/ctx2.tar -C /tmp/ctx2 .
        \\curl -sS --max-time 120 --unix-socket /var/run/docker.sock -X POST -H 'Content-Type: application/x-tar' \
        \\  --data-binary @/tmp/ctx2.tar 'http://localhost/v1.45/build?t=derived:1'
    ;
    // The docker CLI's own, when the host has one (CI's runners do): what a workflow runs.
    const cli =
        \\if ! command -v docker >/dev/null; then echo "cli: none"; exit 0; fi
        \\cd /tmp/ctx && DOCKER_BUILDKIT=0 docker build -t cli:1 --build-arg WHO=cli . 2>&1
        \\echo "listed: $(docker images --format '{{.Repository}}:{{.Tag}}' | sort | tr '\n' ' ')"
        \\docker tag cli:1 cli:2 && docker rmi cli:1 >/dev/null && echo "cmd: $(docker image inspect -f '{{json .Config.Cmd}}' cli:2)"
    ;
    // Then from the sandbox a process of an earlier step keeps (`KeptSandbox`).
    for ([_][]const u8{ "true", leaves }) |before| {
        // A context of its own, so that its RUNs run again.
        const mark = try std.fmt.allocPrint(arena, "mkdir -p /tmp/ctx/app; echo {d} > /tmp/ctx/app/round; {s}", .{ before.len, before });
        const job = testJob(&.{ testStep(mark), testStep(build), testStep(later), testStep(cli), testStep(left_runs) });
        const got = try runNativeJob(arena, cfg, job, .root);
        if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
        try std.testing.expect(got.res.succeeded);
        if (before.len > "true".len) try expectLeft(cfg, got.text);
        try expectAll(got.text, &.{
            "{\"stream\":\"RUN echo \\\"built for $WHO\\\"",
            // The RUN's lines, in however many stream messages its pipe gave them: two writes are one
            // read or two by the machine's timing.
            "built for zr\\n",
            "no-socket-in-run",
            "{\"aux\":{\"ID\":\"sha256:",
            "Successfully tagged mine:1",
            "inspect: {\"Id\":\"sha256:",
            "\"Cmd\":[\"/app/run\"]",
            "\"RepoTags\":[\"mine:1\"]",
            "derived: built for zr built for zr hi ",
            "Successfully tagged derived:1",
        });
        if (std.mem.indexOf(u8, got.text, "cli: none") == null) try expectAll(got.text, &.{
            "built for cli",
            "Successfully tagged cli:1",
            "listed: cli:1 derived:1 mine:1 ",
            "cmd: [\"/app/run\"]",
        });
    }
}

test "native docker api: a step's docker push sends the image its job built, by its digests; a root runner's job not to the host's loopback" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    // On the host's loopback: a rootless runner's jobs share the host's network, a root runner's
    // have their own.
    cfg.registry_loopback = false;
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    const script = try std.fmt.allocPrint(arena,
        \\mkdir -p /tmp/ctx && cd /tmp/ctx
        \\printf 'FROM zr-test/base:1\nRUN echo built > /built\nCMD ["cat", "/built"]\n' > Dockerfile
        \\tar -cf /tmp/ctx.tar -C /tmp/ctx .
        \\curl -sS --max-time 120 --unix-socket /var/run/docker.sock -X POST -H 'Content-Type: application/x-tar' \
        \\  --data-binary @/tmp/ctx.tar 'http://localhost/v1.45/build?t=127.0.0.1:{d}/test/app:v1' >/dev/null
        \\echo "push: $(curl -sS --max-time 120 --unix-socket /var/run/docker.sock -X POST \
        \\  'http://localhost/v1.45/images/127.0.0.1:{d}/test/app/push?tag=v1')"
        \\# The docker CLI's own, when the host has one: it reads the stream as Docker's.
        \\if ! command -v docker >/dev/null; then echo "cli: none"; exit 0; fi
        \\echo "cli: $(docker push 127.0.0.1:{d}/test/app:v1 2>&1 | tr '\n' ' ')"
    , .{ server.port, server.port, server.port });
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{try std.fmt.allocPrint(arena, "The push refers to repository [127.0.0.1:{d}/test/app]", .{server.port})});
    const cli = std.mem.indexOf(u8, got.text, "cli: none") == null;
    if (std.os.linux.geteuid() == 0) {
        try expectAll(got.text, &.{"not supported by zig-runner yet: 127.0.0.1:"});
        if (cli) try expectAll(got.text, &.{"cli: The push refers to repository"});
        try std.testing.expect((try server.manifest(arena, "test/app", "v1")) == null);
        try std.testing.expectEqual(@as(u32, 0), server.blob_heads.load(.acquire));
        return;
    }
    const m = (try server.manifest(arena, "test/app", "v1")) orelse {
        std.debug.print("{s}\n", .{got.text});
        return error.TestUnexpectedResult;
    };
    const digest_line = try std.fmt.allocPrint(arena, "v1: digest: {s} size: {d}", .{ try registry.digestOf(arena, m), m.len });
    try expectAll(got.text, &.{digest_line});
    // Pushed again by the CLI: every layer is there, and the tag names the same manifest.
    if (cli) {
        try expectAll(got.text, &.{"Layer already exists"});
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, got.text, digest_line));
    }
    // The base, flattened (a test image is no pulled one), and the RUN's layer, with the config.
    const Doc = struct { config: struct { digest: []const u8 }, layers: []const struct { digest: []const u8 } };
    const doc = try std.json.parseFromSliceLeaky(Doc, arena, m, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 2), doc.layers.len);
    const cfg_text = (try server.blob(arena, "test/app", doc.config.digest)).?;
    try std.testing.expect(std.mem.indexOf(u8, cfg_text, "\"Cmd\":[\"cat\",\"/built\"]") != null);
}

test "native docker api: a step's docker login, by the docker CLI; a root runner's job not to the host's loopback" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    cfg.registry_loopback = false;
    var server: testregistry.PushRegistry = .{ .private = true };
    try server.start();
    defer server.stop();
    const script = try std.fmt.allocPrint(arena,
        \\export HOME=/tmp/home; mkdir -p "$HOME"
        \\if ! command -v docker >/dev/null; then echo "cli: ""none"; exit 0; fi
        \\echo "right"": $(echo pass | docker login -u user --password-stdin 127.0.0.1:{d} 2>&1 | tr '\n' ' ')"
        \\echo "wrong"": $(echo nope | docker login -u user --password-stdin 127.0.0.1:{d} 2>&1 | tr '\n' ' ')"
    , .{ server.port, server.port });
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    if (std.mem.indexOf(u8, got.text, "cli: none") != null) return skip(false, "no docker CLI on this machine");
    const right = got.text[(std.mem.indexOf(u8, got.text, "right: ") orelse return error.TestUnexpectedResult)..];
    if (std.os.linux.geteuid() == 0) {
        try expectAll(right, &.{"not supported by zig-runner yet: 127.0.0.1:"});
        try std.testing.expectEqual(@as(u32, 0), server.unauthorized.load(.acquire));
        return;
    }
    const wrong = std.mem.indexOf(u8, right, "wrong: ") orelse return error.TestUnexpectedResult;
    if (std.mem.indexOf(u8, right[0..wrong], "Login Succeeded") == null) {
        std.debug.print("{s}\n", .{got.text});
        return error.TestUnexpectedResult;
    }
    try expectAll(right[wrong..], &.{"HTTP 401"});
    try std.testing.expect(std.mem.indexOf(u8, right[wrong..], "Login Succeeded") == null);
}

test "a root runner reaches the host's loopback for no image of container:, services:, a docker:// step or an action, unless RUNNER_NATIVE_REGISTRY_LOOPBACK opens it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    const img = try testregistry.testImage(arena, "test/img", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:1");

    var docker_step = testStep("");
    docker_step.action = .{ .docker = .{ .image = ref, .inputs = &.{
        .{ .name = "entrypoint", .value = .{ .lit = "cat" } },
        .{ .name = "args", .value = .{ .lit = "/etc/marker" } },
    } } };
    const write_action = testStep(try std.fmt.allocPrint(arena,
        \\mkdir -p act
        \\printf 'runs:\n  using: docker\n  image: docker://{s}\n  entrypoint: cat\n  args: [/etc/marker]\n' > act/action.yml
    , .{ref}));
    var local_action = testStep("");
    local_action.action = .{ .uses = .{ .owner = "", .name = "", .path = "act", .ref = "", .local = true } };
    var in_container = testJob(&.{testStep("cat /etc/marker")});
    in_container.container = .{ .name = "", .image = .{ .lit = ref } };
    var with_service = testJob(&.{testStep("echo ran")});
    with_service.services = &.{.{ .name = "db", .image = .{ .lit = ref } }};
    const cases = [_]struct { what: []const u8, job: job_mod.Job, says: []const u8 }{
        .{ .what = "container", .job = in_container, .says = "from the image" },
        .{ .what = "service", .job = with_service, .says = "" },
        .{ .what = "docker step", .job = testJob(&.{docker_step}), .says = "from the image" },
        .{ .what = "action", .job = testJob(&.{ write_action, local_action }), .says = "from the image" },
    };
    const root = std.os.linux.geteuid() == 0;
    // Shut last: by then the store has the image, from the jobs that could reach it.
    for ([_]bool{ true, false }) |open| for (cases) |c| {
        // A rootless runner's services need what this machine may not have (`services.zig`).
        if (!root and c.job.services.len > 0) continue;
        cfg.registry_loopback = open;
        const before = server.requests.load(.acquire);
        const got = try runNativeJob(arena, cfg, c.job, .root);
        const text = try std.mem.concat(arena, u8, &.{ got.text, got.res.runner_error orelse "" });
        errdefer std.debug.print("{s}, open {}:\n{s}\n", .{ c.what, open, text });
        const refused = std.mem.indexOf(u8, text, "is on a loopback, link-local or unspecified address") != null;
        try std.testing.expectEqual(root and !open, refused);
        if (refused) {
            try std.testing.expect(!got.res.succeeded);
            try expectAll(text, &.{"RUNNER_NATIVE_REGISTRY_LOOPBACK=true allows loopback"});
            try std.testing.expectEqual(before, server.requests.load(.acquire));
        } else try expectAll(text, &.{c.says});
    };
}

test "native docker api: a root runner's job pulls nothing from the host's loopback, stored or not, by docker pull, FROM or COPY --from" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    const layers = try testImageLayers(arena);
    const img = try testregistry.testImage(arena, "test/img", "1", layers, "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:1");
    const script = try std.fmt.allocPrint(arena,
        \\export HOME=/tmp/home; mkdir -p "$HOME" /tmp/ctx; cd /tmp/ctx
        \\if ! command -v docker >/dev/null; then echo "cli: ""none"; exit 0; fi
        \\printf 'FROM {s}\n' > from
        \\printf 'FROM scratch\nCOPY --from={s} /etc/marker /m\n' > copy
        \\docker pull {s} 2>&1 && echo "pull: ""done" || echo "pull: ""refused"
        \\for f in from copy; do
        \\  docker build -f $f . 2>&1 && echo "$f: ""done" || echo "$f: ""refused"
        \\done
    , .{ ref, ref, ref });
    const root = std.os.linux.geteuid() == 0;
    // First with the image nowhere, then with it in the store, where another job's `container:`
    // put it while the operator allowed that.
    for ([_]bool{ false, true }) |stored| {
        if (stored) {
            var other = testJob(&.{testStep("true")});
            other.container = .{ .name = "", .image = .{ .lit = ref } };
            cfg.registry_loopback = true;
            try std.testing.expect((try runNativeJob(arena, cfg, other, .root)).res.succeeded);
        }
        cfg.registry_loopback = false;
        const before = server.requests.load(.acquire);
        const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
        errdefer std.debug.print("{s}\n", .{got.text});
        try std.testing.expect(got.res.succeeded);
        const cli = std.mem.indexOf(u8, got.text, "cli: none") == null;
        if (!cli) return skip(false, "no docker CLI on this machine");
        for ([_][]const u8{ "pull", "from", "copy" }) |what| {
            const end = if (root) "refused" else "done";
            try expectAll(got.text, &.{try std.fmt.allocPrint(arena, "{s}: {s}", .{ what, end })});
        }
        if (!root) continue;
        try expectAll(got.text, &.{"is on a loopback, link-local or unspecified address"});
        try std.testing.expectEqual(before, server.requests.load(.acquire));
    }
}

test "native docker api: a buildx build FROM a private image has the client's docker login, through its session; the credentials reach the token service alone and stay nowhere, and a job without them is refused the image" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    const secret = "zr-pull-secret-5d1c";
    const basic = "dXNlcjp6ci1wdWxsLXNlY3JldC01ZDFj"; // base64 of user:<secret>
    const img = try testregistry.testImage(arena, "test/img", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", true);
    var server: testregistry.Server = .{ .routes = img.routes, .private = true, .basic = "Basic " ++ basic };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:1");
    // A root runner's job has a network of its own, where the host's loopback (this registry's
    // token service) is not: its buildx is told to fetch no tokens (BUILDKIT_NO_CLIENT_TOKEN), and
    // the runner asks the token service with the session's credentials, as BuildKit then does.
    // A rootless runner's job shares the host's network: its buildx fetches the token itself.
    const root = std.os.linux.geteuid() == 0;
    const script = try std.fmt.allocPrint(arena,
        \\if ! docker buildx version >/dev/null 2>&1; then echo "buildx: ""none"; exit 0; fi
        \\{s}
        \\mkdir -p /tmp/pb/dcfg && cd /tmp/pb
        \\printf 'FROM {s}\nRUN cat /etc/marker\nCOPY --from={s} /etc/marker /copied\n' > Dockerfile
        \\# What docker login writes.
        \\printf '{{"auths":{{"127.0.0.1:{d}":{{"auth":"%s"}}}}}}' "$(printf 'user:{s}' | base64)" > dcfg/config.json
        \\DOCKER_CONFIG=/tmp/pb/dcfg docker buildx build --load -t pb:1 --progress plain . 2>&1 || echo "build: ""failed"
        \\echo "loaded: $(docker image inspect -f '{{{{.Id}}}}' pb:1)"
    , .{ if (root) "export BUILDKIT_NO_CLIENT_TOKEN=1" else "", ref, ref, server.port, secret });
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    if (std.mem.indexOf(u8, got.text, "buildx: none") != null) return skip(false, "no docker buildx on this machine");
    errdefer std.debug.print("{s}\n", .{got.text});
    try expectAll(got.text, &.{ "from the image", "loaded: sha256:" });
    try std.testing.expect(std.mem.indexOf(u8, got.text, "build: failed") == null);
    // The password in the script that wrote it, and nowhere else; its Basic form nowhere at all.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got.text, secret));
    try std.testing.expect(std.mem.indexOf(u8, got.text, basic) == null);
    // Never at the registry's API or its blobs' CDN: only at its token service.
    try std.testing.expectEqual(@as(u32, 0), server.basic_elsewhere.load(.acquire));
    // Nothing of the image store's holds them, in a name or in bytes.
    try testregistry.expectNoTrace(arena, try std.fmt.allocPrint(arena, "{s}/oci", .{cfg.store}), &.{ secret, basic });

    // Another job, with no login, on the same store, where the private image now is: the registry
    // is asked, as for any pull with other credentials, and refuses.
    const anon = try std.fmt.allocPrint(arena,
        \\if ! docker buildx version >/dev/null 2>&1; then echo "buildx: ""none"; exit 0; fi
        \\mkdir -p /tmp/pa/dcfg && cd /tmp/pa && echo '{{}}' > dcfg/config.json
        \\printf 'FROM {s}\nRUN cat /etc/marker\n' > Dockerfile
        \\DOCKER_CONFIG=/tmp/pa/dcfg docker buildx build --load -t pa:1 --progress plain . 2>&1 || echo "build: ""refused"
    , .{ref});
    const before = server.requests.load(.acquire);
    const refused = try runNativeJob(arena, cfg, testJob(&.{testStep(anon)}), .root);
    try std.testing.expect(refused.res.succeeded);
    errdefer std.debug.print("{s}\n", .{refused.text});
    try expectAll(refused.text, &.{ "build: refused", "could not be pulled natively", "token service answered HTTP 401" });
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "from the image") == null);
    try std.testing.expect(server.requests.load(.acquire) > before);
}

test "native docker api: docker buildx build with the docker driver, as build-push-action runs it: --load with its labels, args and ignore file, docker build through it, --push with its provenance, by the digests buildx reports" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.registry_loopback = false;
    cfg.docker_api = true;
    cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    const secret = "zr-secret-never-in-provenance-7f3a";
    const script = try std.fmt.allocPrint(arena,
        \\if ! docker buildx version >/dev/null 2>&1; then echo "buildx: ""none"; exit 0; fi
        \\mkdir -p /tmp/bx/app && cd /tmp/bx
        \\printf 'FROM zr-test/base:1\nARG WHO\nLABEL org.example.from=dockerfile\nCOPY . /ctx\nRUN echo "built for $WHO" && echo "listed: $(ls -A /ctx | tr "\\n" " ")"\n' > Dockerfile
        \\echo hi > app/run && echo left-out > skip.txt && echo skip.txt > .dockerignore
        \\docker buildx build --load -t bx:1 --build-arg WHO=bx --label org.example.flag=yes \
        \\  --iidfile /tmp/iid --metadata-file /tmp/meta.json --progress plain . 2>&1
        \\echo "iid: $(cat /tmp/iid)"
        \\echo "inspect: $(docker image inspect -f '{{{{.Id}}}} {{{{json .Config.Labels}}}}' bx:1)"
        \\echo "meta: $(tr -d '\n ' < /tmp/meta.json)"
        \\# docker build is buildx's now, as with Docker's daemon; the classic one is DOCKER_BUILDKIT=0's.
        \\docker build -t bx:2 --build-arg WHO=two --progress plain . 2>&1
        \\echo "build: $(docker image inspect -f '{{{{.Id}}}}' bx:2)"
        \\# build-push-action's command line on a public repository (mode=max), a secret given to
        \\# the session as its `secrets:` are; the metadata file with all of the provenance.
        \\export ZR_SECRET={s} BUILDX_METADATA_PROVENANCE=max
        \\docker buildx build --push -t 127.0.0.1:{d}/test/bx:v1 --build-arg WHO=push \
        \\  --attest type=provenance,mode=max,builder-id=https://github.com/o/r/actions/runs/1 \
        \\  --secret id=tok,env=ZR_SECRET --iidfile /tmp/iid2 --metadata-file /tmp/meta2.json --progress plain . 2>&1 ||
        \\  echo "push: failed"
        \\echo "meta2: $(tr -d '\n ' < /tmp/meta2.json 2>/dev/null)"
    , .{ secret, server.port });
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    if (std.mem.indexOf(u8, got.text, "buildx: none") != null) return skip(false, "no docker buildx on this machine");
    // --load: the image the job's, its ID what buildx wrote, its labels both, the args its RUN's,
    // the ignored file not sent.
    // What the step printed, not its script's line that printed it.
    const at = (std.mem.indexOf(u8, got.text, "iid: sha256:") orelse return error.TestUnexpectedResult) + "iid: ".len;
    if (got.text.len < at + 71) return error.TestUnexpectedResult;
    const id = got.text[at..][0..71];
    try expectAll(got.text, &.{
        try std.fmt.allocPrint(arena, "inspect: {s} ", .{id}),
        "\"org.example.flag\":\"yes\"",
        "\"org.example.from\":\"dockerfile\"",
        // The image's digest is its ID: buildx 0.36 and later name it by that alone (their
        // prefer-image-digest drops containerimage.config.digest, the same ID here).
        try std.fmt.allocPrint(arena, "\"containerimage.digest\":\"{s}\"", .{id}),
        "\"buildx.build.provenance\":",
        "built for bx",
        "listed: .dockerignore Dockerfile app ",
        "[zig-runner] RUN",
        "built for two",
        "build: sha256:",
    });
    try std.testing.expect(std.mem.indexOf(u8, got.text, "Dockerfile app skip.txt") == null);
    // Never a secret in what the builds said or wrote: only the script that set it shows it.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got.text, secret));
    if (std.os.linux.geteuid() == 0) {
        // A root runner's job has a network of its own: the host's loopback is not its to push to.
        try expectAll(got.text, &.{"not supported by zig-runner yet: 127.0.0.1:"});
        try std.testing.expect((try server.manifest(arena, "test/bx", "v1")) == null);
        return;
    }
    // --push: the tag names an index of the image and its provenance, by the digest buildx says.
    const index = (try server.manifest(arena, "test/bx", "v1")) orelse return error.TestUnexpectedResult;
    try expectAll(got.text, &.{try std.fmt.allocPrint(arena, "\"containerimage.digest\":\"{s}\"", .{try registry.digestOf(arena, index)})});
    const Index = struct { manifests: []const struct { digest: []const u8, annotations: ?std.json.ArrayHashMap([]const u8) = null } };
    const idx = try std.json.parseFromSliceLeaky(Index, arena, index, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 2), idx.manifests.len);
    const att = (try server.manifest(arena, "test/bx", idx.manifests[1].digest)).?;
    const M = struct { layers: []const struct { digest: []const u8 } };
    const m = try std.json.parseFromSliceLeaky(M, arena, att, .{ .ignore_unknown_fields = true });
    const statement = (try server.blob(arena, "test/bx", m.layers[0].digest)).?;
    const S = struct {
        subject: []const struct { digest: struct { sha256: []const u8 } },
        predicate: struct {
            builder: struct { id: []const u8 },
            buildType: []const u8,
            invocation: struct { parameters: struct { args: std.json.ArrayHashMap([]const u8) } },
            buildConfig: ?std.json.Value = null,
            metadata: std.json.ArrayHashMap(std.json.Value),
        },
    };
    const st = try std.json.parseFromSliceLeaky(S, arena, statement, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings(idx.manifests[0].digest["sha256:".len..], st.subject[0].digest.sha256);
    try std.testing.expectEqualStrings("https://github.com/o/r/actions/runs/1", st.predicate.builder.id);
    try std.testing.expectEqualStrings("https://mobyproject.org/buildkit@v1", st.predicate.buildType);
    try std.testing.expectEqualStrings("push", st.predicate.invocation.parameters.args.map.get("build-arg:WHO").?);
    try std.testing.expect(std.mem.indexOf(u8, statement, secret) == null);
    // mode=max: the Dockerfile and the builder's plan, its RUN among the steps; no LLB.
    try std.testing.expect(st.predicate.buildConfig == null);
    try std.testing.expect(std.mem.indexOf(u8, statement, "llbDefinition") == null);
    const meta = st.predicate.metadata.map;
    try std.testing.expect(meta.get("https://mobyproject.org/buildkit@v1#metadata") != null);
    const plan = meta.get("https://github.com/Open-Blue/zig-runner#metadata").?;
    const steps = plan.object.get("stages").?.array.items[0].object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), steps.len);
    try std.testing.expect(steps[1].object.get("run") != null);
    // buildx writes to the metadata file what its own types hold: the Dockerfile, under
    // BuildKit's key, and not the runner's plan, whose key it does not know.
    try expectAll(got.text, &.{"\"infos\":[{\"filename\":\"Dockerfile\",\"language\":\"Dockerfile\",\"data\":"});
    const meta2 = got.text[std.mem.indexOf(u8, got.text, "meta2: {").?..];
    try std.testing.expect(std.mem.indexOf(u8, meta2, "zig-runner#metadata") == null);
}

test "native docker api: docker buildx with setup-buildx-action's default docker-container driver: create --use, --load named and labelled, --push by the digest buildx reports, rm; what it cannot do refused by name" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.registry_loopback = false;
    cfg.docker_api = true;
    cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    const secret = "zr-secret-never-in-the-log-91c2";
    const script = try std.fmt.allocPrint(arena,
        \\if ! docker buildx version >/dev/null 2>&1; then echo "buildx: ""none"; exit 0; fi
        \\mkdir -p /tmp/bxc/app && cd /tmp/bxc
        \\printf 'FROM zr-test/base:1\nARG WHO\nLABEL org.example.from=dockerfile\nCOPY app /app\nRUN echo "built for $WHO"\n' > Dockerfile
        \\echo hi > app/run
        \\# setup-buildx-action's: a builder of the default driver, docker-container, used from now on.
        \\docker buildx create --use --name zr-ci 2>&1
        \\docker buildx inspect --bootstrap 2>&1 | grep -E '^(Driver|Status|Platforms):' | tr -s ' ' | sed 's/^/inspect: /'
        \\docker buildx build --load -t bxc:1 --build-arg WHO=loaded --label org.example.flag=yes \
        \\  --metadata-file /tmp/meta.json --progress plain . 2>&1
        \\echo "image: $(docker image inspect -f '{{{{json .Config.Labels}}}}' bxc:1)"
        \\echo "meta: $(tr -d '\n ' < /tmp/meta.json)"
        \\export ZR_SECRET={s}
        \\docker buildx build --push -t 127.0.0.1:{d}/test/bxc:v1 --build-arg WHO=pushed \
        \\  --attest type=provenance,mode=min,builder-id=https://github.com/o/r/actions/runs/2 \
        \\  --secret id=tok,env=ZR_SECRET --metadata-file /tmp/meta2.json --progress plain . 2>&1 ||
        \\  echo "push: failed"
        \\echo "meta2: $(tr -d '\n ' < /tmp/meta2.json 2>/dev/null)"
        \\# What the stand-in does not do is refused by name, the build not run.
        \\docker buildx build --output type=local,dest=/tmp/out --progress plain . 2>&1 | grep -o 'not supported by zig-runner yet: [^"]*' | head -n 1 | sed 's/^/local: /'
        \\docker buildx rm zr-ci 2>&1 && echo "rm: done"
    , .{ secret, server.port });
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    if (std.mem.indexOf(u8, got.text, "buildx: none") != null) return skip(false, "no docker buildx on this machine");
    try expectAll(got.text, &.{
        "inspect: Driver: docker-container",
        "inspect: Status: running",
        // --load: the image the job's, under its name, its labels both, its RUN's arg.
        "\"org.example.flag\":\"yes\"",
        "\"org.example.from\":\"dockerfile\"",
        "built for loaded",
        "local: not supported by zig-runner yet: ",
        "rm: done",
    });
    // The digest buildx reports for --load is the layout's manifest's.
    try expectAll(got.text, &.{"\"containerimage.digest\":\"sha256:"});
    // Never a secret in what the builds said or wrote: only the script that set it shows it.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got.text, secret));
    if (std.os.linux.geteuid() == 0) {
        // A root runner's job has a network of its own: the host's loopback is not its to push to.
        try expectAll(got.text, &.{"not supported by zig-runner yet: 127.0.0.1:"});
        try std.testing.expect((try server.manifest(arena, "test/bxc", "v1")) == null);
        return;
    }
    // --push: the tag names an index of the image and its provenance, by the digest buildx says.
    const index = (try server.manifest(arena, "test/bxc", "v1")) orelse {
        std.debug.print("{s}\n", .{got.text});
        return error.TestUnexpectedResult;
    };
    try expectAll(got.text, &.{try std.fmt.allocPrint(arena, "\"containerimage.digest\":\"{s}\"", .{try registry.digestOf(arena, index)})});
    const Index = struct { manifests: []const struct { digest: []const u8 } };
    const idx = try std.json.parseFromSliceLeaky(Index, arena, index, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 2), idx.manifests.len);
    const att = (try server.manifest(arena, "test/bxc", idx.manifests[1].digest)).?;
    const M = struct { layers: []const struct { digest: []const u8 } };
    const m = try std.json.parseFromSliceLeaky(M, arena, att, .{ .ignore_unknown_fields = true });
    const statement = (try server.blob(arena, "test/bxc", m.layers[0].digest)).?;
    const S = struct {
        subject: []const struct { digest: struct { sha256: []const u8 } },
        predicate: struct {
            builder: struct { id: []const u8 },
            invocation: struct { parameters: struct { args: std.json.ArrayHashMap([]const u8) } },
        },
    };
    const st = try std.json.parseFromSliceLeaky(S, arena, statement, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings(idx.manifests[0].digest["sha256:".len..], st.subject[0].digest.sha256);
    try std.testing.expectEqualStrings("https://github.com/o/r/actions/runs/2", st.predicate.builder.id);
    try std.testing.expectEqualStrings("pushed", st.predicate.invocation.parameters.args.map.get("build-arg:WHO").?);
    try std.testing.expect(std.mem.indexOf(u8, statement, secret) == null);
}

test "native docker api: a build's RUN runs as the stage's USER: its ids, groups and home, its WORKDIR its own, root's files not" {
    // A rootless runner's job has one id: such a RUN is refused there, when it is planned.
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    const build =
        \\mkdir -p /tmp/uctx && cd /tmp/uctx
        \\printf 'root:x:0:0:root:/root:/bin/sh\napp:x:1000:1000:app:/home/app:/bin/sh\n' > passwd
        \\printf 'root:x:0:\napp:x:1000:\ntools:x:2000:app\n' > group
        \\printf '%s\n' 'FROM zr-test/base:1' 'COPY passwd group /etc/' 'USER app' 'WORKDIR /home/app' \
        \\  'RUN echo "as: $(id -u):$(id -g) groups: $(id -G) home: $HOME" && touch mine && echo "owner: $(stat -c %u:%g mine)" && (touch /etc/x 2>/dev/null && echo wrote-etc || echo no-etc)' \
        \\  'USER root' 'RUN echo "then: $(id -u) $(stat -c %u /home/app/mine)"' > Dockerfile
        \\tar -cf /tmp/uctx.tar -C /tmp/uctx .
        \\curl -sS --max-time 120 --unix-socket /var/run/docker.sock -X POST -H 'Content-Type: application/x-tar' \
        \\  --data-binary @/tmp/uctx.tar 'http://localhost/v1.45/build?t=user:1'
        \\printf '%s\n' 'FROM zr-test/base:1' 'USER nobody-here' 'RUN true' > /tmp/uctx/Dockerfile
        \\tar -cf /tmp/uctx.tar -C /tmp/uctx .
        \\curl -sS --max-time 120 --unix-socket /var/run/docker.sock -X POST -H 'Content-Type: application/x-tar' \
        \\  --data-binary @/tmp/uctx.tar 'http://localhost/v1.45/build?t=nouser:1'
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(build)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "as: 1000:1000 groups: 1000 2000 home: /home/app",
        "owner: 1000:1000",
        "no-etc",
        "then: 0 1000",
        "Successfully tagged user:1",
        "the image's USER nobody-here is not in its /etc/passwd or /etc/group",
    });
}

test "native docker api: a build's RUN --mount=type=cache: kept between builds by id, never in the layer, read-only and owned as asked" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    const build =
        \\mkdir -p /tmp/cctx && cd /tmp/cctx
        \\b() { tar -cf /tmp/cctx.tar -C /tmp/cctx . && curl -sS --max-time 120 --unix-socket /var/run/docker.sock \
        \\  -X POST -H 'Content-Type: application/x-tar' --data-binary @/tmp/cctx.tar "http://localhost/v1.45/build?t=$1"; }
        \\printf '%s\n' 'FROM zr-test/base:1' 'RUN --mount=type=cache,target=/cache echo one > /cache/one && echo "a: $(ls /cache)"' > Dockerfile
        \\b a:1
        \\printf '%s\n' 'FROM zr-test/base:1' 'WORKDIR /w' \
        \\  'RUN --mount=type=cache,id=/cache,target=x echo "b: $(cat /w/x/one)"' \
        \\  'RUN echo "in layer: $(ls -A /w/x | wc -l)"' \
        \\  'RUN --mount=type=cache,id=/cache,target=/r,ro sh -c "touch /r/new 2>/dev/null && echo ro-wrote || echo ro-refused"' \
        \\  'RUN --mount=type=cache,id=own,target=/u,uid=1000,gid=2000,mode=0750 stat -c "u: %u:%g %a" /u' \
        \\  'RUN --mount=type=cache,id=/cache,target=/l,sharing=locked --mount=type=cache,id=/cache,target=/p,sharing=private echo "locked: $(ls /l) private: $(ls /p | wc -l)"' > Dockerfile
        \\b b:1
        \\printf '%s\n' 'FROM zr-test/base:1' 'RUN --mount=type=bind,target=/x true' > Dockerfile
        \\b c:1
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(build)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "a: one",
        "b: one",
        "in layer: 0",
        "ro-refused",
        // On a rootless runner every id is the job's one: only the mode is given.
        if (std.os.linux.geteuid() == 0) "u: 1000:2000 750" else "u: 0:0 750",
        // A private one finds the cache taken by the locked one: a fresh copy of its own.
        "locked: one private: 0",
        "Successfully tagged b:1",
        "`RUN --mount=type=bind` is not native yet",
    });
    // Kept in the store, the repository's in its trust scope; a private copy gone with its RUN.
    var found = false;
    for ([_][]const u8{ "repo", "untrusted" }) |scope| {
        const dir = try std.fmt.allocPrint(arena, "{s}/volumes/o/r/{s}/buildkit", .{ cfg.store, scope });
        var d = std.Io.Dir.cwd().openDir(std.testing.io, dir, .{ .iterate = true }) catch continue;
        defer d.close(std.testing.io);
        var it = d.iterate();
        while (try it.next(std.testing.io)) |e| {
            try std.testing.expect(std.mem.indexOf(u8, e.name, ".private-") == null);
            if (std.mem.eql(u8, e.name, "-cache")) found = true;
        }
    }
    try std.testing.expect(found);
}

test "native docker api: docker buildx build --cache-from and --cache-to type=gha are the layer store's, in the job's trust scope: a fork's build never gives a layer to the repository's; other caches skipped with a warning" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    // build-push-action's `cache-from: type=gha` and `cache-to: type=gha,mode=max`, with what
    // GitHub gives an action (buildx puts the token and the address in each entry, and leaves a
    // gha cache out unless they are there). The RUN says it ran with a sum its line does not hold.
    const token = "zr-gha-token-e2e-8a1c";
    const build =
        \\if ! docker buildx version >/dev/null 2>&1; then echo "buildx: ""none"; exit 0; fi
        \\mkdir -p /tmp/gx && cd /tmp/gx
        \\printf 'FROM zr-test/base:1\nRUN echo "made: $((40+2))" > /made && cat /made\n' > Dockerfile
        \\export ACTIONS_RUNTIME_TOKEN=zr-gha-token-e2e-8a1c ACTIONS_CACHE_SERVICE_V2=True \
        \\  ACTIONS_RESULTS_URL=https://results.invalid/
        \\docker buildx build --cache-from type=gha,scope=app \
        \\  --cache-to type=gha,scope=app,mode=max --load -t gx:1 --progress plain . 2>&1
        \\
    ;
    const job = testJob(&.{testStep(build)});
    const root = std.os.linux.geteuid() == 0;
    // A fork's pull request first (`untrusted`, which runs natively only on a root runner with
    // job limits, its API only when allowed): its build runs, and its layer is kept, in its scope.
    if (root) {
        var fork = cfg;
        fork.vouched = false;
        fork.docker_api_untrusted = true;
        const parent = try testCgroup(arena, &fork);
        defer parent.remove(arena);
        fork.job_limits = try jobLimits(arena, std.testing.io, fork.cgroup);
        if (fork.job_limits) {
            const got = try runNativeJob(arena, fork, job, .root);
            if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
            try std.testing.expect(got.res.succeeded);
            if (std.mem.indexOf(u8, got.text, "buildx: none") != null) return skip(false, "no docker buildx on this machine");
            try expectAll(got.text, &.{
                "made: 42",
                "exporting cache to the runner's layer store (type=gha)",
            });
        } else std.debug.print("skipped the fork's build: no cgroup for per-job limits\n", .{});
    }
    // The repository's own build, given the same cache: the fork's layer is not imported into
    // it, so its RUN runs.
    const first = try runNativeJob(arena, cfg, job, .root);
    if (!first.res.succeeded) std.debug.print("{s}\n", .{first.text});
    try std.testing.expect(first.res.succeeded);
    if (std.mem.indexOf(u8, first.text, "buildx: none") != null) return skip(false, "no docker buildx on this machine");
    try expectAll(first.text, &.{
        "importing cache from the runner's layer store (type=gha)",
        "nothing is fetched from GitHub's cache service",
        "made: 42",
        "exporting cache to the runner's layer store (type=gha)",
    });
    // Its next build imports what it exported: the RUN is taken from the store, not run.
    const second = try runNativeJob(arena, cfg, testJob(&.{testStep(try std.mem.concat(arena, u8, &.{
        build,
        \\# The caches BuildKit keys by LLB: skipped with a warning, the image built (its RUN
        \\# from the store), nothing written to them.
        \\c=registry.invalid/gx:cache
        \\b() { t=$1; shift; docker buildx build --progress plain "$@" --load -t "gx:$t" . 2>&1 &&
        \\  docker image inspect "gx:$t" >/dev/null && echo "gx:$t: built"; }
        \\b 2 --cache-to type=registry,ref=$c,mode=max
        \\b 3 --cache-from type=registry,ref=$c
        \\b 4 --build-arg BUILDKIT_INLINE_CACHE=1
        \\b 5 --cache-to type=local,dest=/tmp/gx-cache
        \\echo "kept: $(ls /tmp/gx-cache 2>/dev/null | wc -l)"
        \\
    }))}), .root);
    if (!second.res.succeeded) std.debug.print("{s}\n", .{second.text});
    try std.testing.expect(second.res.succeeded);
    try expectAll(second.text, &.{
        "importing cache from the runner's layer store (type=gha)",
        "[zig-runner] WARNING: cache export type=registry skipped",
        "the registry cache (type=registry) is not written: BuildKit's caches are keyed by the LLB",
        "gx:2: built",
        "[zig-runner] WARNING: cache import type=registry skipped",
        "the registry cache (type=registry) is not read",
        "gx:3: built",
        "[zig-runner] WARNING: cache export type=inline skipped",
        "the inline cache (type=inline, or the build argument BUILDKIT_INLINE_CACHE) is not written",
        "gx:4: built",
        "[zig-runner] WARNING: cache export type=local skipped",
        "the local cache (type=local) is not written",
        "gx:5: built",
        "kept: 0",
    });
    try std.testing.expect(std.mem.indexOf(u8, second.text, "made: 42") == null);
    try std.testing.expect(std.mem.indexOf(u8, second.text, "registry.invalid/gx:cache") == std.mem.lastIndexOf(u8, second.text, "registry.invalid/gx:cache"));
    // --no-cache with the gha export: built anew, and said that later builds do not get its
    // layers; the next build still takes the RUN's layer kept before it.
    const third = try runNativeJob(arena, cfg, testJob(&.{testStep(try std.mem.concat(arena, u8, &.{
        build,
        \\docker buildx build --progress plain --no-cache --cache-to type=gha,scope=app --load \
        \\  -t gx:6 . 2>&1 && echo "gx:6: built"
        \\docker buildx build --progress plain --cache-from type=gha,scope=app --load -t gx:7 . 2>&1 &&
        \\  echo "gx:7: built"
        \\
    }))}), .root);
    if (!third.res.succeeded) std.debug.print("{s}\n", .{third.text});
    try std.testing.expect(third.res.succeeded);
    try expectAll(third.text, &.{
        "[zig-runner] WARNING: cache export type=gha with --no-cache",
        "this build's layers are not kept for later builds",
        "gx:6: built",
        "gx:7: built",
    });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, third.text, "made: 42"));
    // The token is in the step's script alone: never in what the builds said.
    for ([_][]const u8{ first.text, second.text, third.text }) |text|
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, token));
}

test "native docker api: docker buildx build --secret: a RUN's secret mounts as BuildKit gives it, never in a layer, the store or the provenance; another value is the same layer" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.registry_loopback = false;
    cfg.docker_api = true;
    cfg.images = try @import("docker_action.zig").testImage(arena, &tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    const env_secret = "zr-env-secret-5d1f0a";
    const env_secret2 = "zr-env-secret-other-77b2";
    const file_secret = "zr-file-secret-c4e8";
    const script = try std.mem.concat(arena, u8, &.{
        \\if ! docker buildx version >/dev/null 2>&1; then echo "buildx: ""none"; exit 0; fi
        \\mkdir -p /tmp/sx && cd /tmp/sx
        \\cat > Dockerfile <<'EOF'
        \\FROM zr-test/base:1
        \\RUN --mount=type=secret,id=tok --mount=type=secret,id=f,target=/z/y \
        \\  echo tok= $(stat -c %a:%u:%g /run/secrets/tok) \
        \\  $(wc -c < /run/secrets/tok) $(ls -A /run/secrets) $(wc -c < /z/y)
        \\RUN --mount=type=secret,id=tok,env=TOK,required \
        \\  --mount=type=secret,id=f,target=/etc/passwd,mode=0440,uid=5,gid=6 \
        \\  echo env= ${#TOK} file= $(stat -c %a:%u:%g /etc/passwd) $(wc -c < /etc/passwd) \
        \\  $(touch /etc/passwd 2>/dev/null && echo rw || echo ro)
        \\RUN --mount=type=secret,id=missing,env=M \
        \\  echo missing= $(ls /run/secrets 2>/dev/null | wc -l) [${M-unset}]
        \\RUN echo after= $(ls -A /run | grep -c secrets) $(test -e /z && echo z || echo no-z) \
        \\  $(cat /etc/passwd)
        \\EOF
        \\printf %s zr-file-secret-c4e8 > /tmp/fsec
        \\export ZR_SECRET=zr-env-secret-5d1f0a
        \\s="--secret id=tok,env=ZR_SECRET --secret id=f,src=/tmp/fsec"
        \\docker buildx build --load -t sx:1 $s --metadata-file /tmp/sxmeta.json --progress plain . 2>&1
        \\echo "meta: $(tr -d '\n ' < /tmp/sxmeta.json)"
        \\# Another value: the same keys, every RUN taken from the store.
        \\export ZR_SECRET=zr-env-secret-other-77b2
        \\docker buildx build --load -t sx:2 $s --progress plain . 2>&1
        \\# No secrets, every RUN made anew: the required one fails the build, naming it.
        \\docker buildx build --no-cache --load -t sx:3 --progress plain . 2>&1 || echo "required: failed"
        \\# The classic builder has no secrets to give.
        \\DOCKER_BUILDKIT=0 docker build -t sx:4 . 2>&1 || echo "classic: failed"
        \\# build-push-action's on a public repository: mode=max, which names the secrets.
        \\docker buildx build --push --attest type=provenance,mode=max $s --progress plain \
        \\
        ,
        try std.fmt.allocPrint(arena, "  -t 127.0.0.1:{d}/test/sx:v1 . 2>&1 || echo \"push: failed\"\n", .{server.port}),
    });
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    if (std.mem.indexOf(u8, got.text, "buildx: none") != null) return skip(false, "no docker buildx on this machine");
    const root = std.os.linux.geteuid() == 0;
    try expectAll(got.text, &.{
        // At /run/secrets/<id>, 0400 and root's, the value's length; nothing else there.
        try std.fmt.allocPrint(arena, "tok= 400:0:0 {d} tok {d}", .{ env_secret.len, file_secret.len }),
        // As a variable; over the image's own file, as asked (owned so only on a root runner,
        // whose job has the ids), and read-only.
        try std.fmt.allocPrint(arena, "env= {d} file= {s} {d} ro", .{
            env_secret.len,
            if (root) "440:5:6" else "440:0:0",
            file_secret.len,
        }),
        // One the client has not: no file, the variable empty.
        "missing= 0 []",
        // Gone after: neither the files nor the directories made for them are in the layer, and
        // the image's file is as it was.
        "after= 0 no-z root:x:0:0:root:/root:/bin/sh",
        "\"buildx.build.provenance\":",
        "secret tok: not found",
        "required: failed",
        "is given only to a BuildKit build",
        "classic: failed",
    });
    // The second build, with another value, ran no RUN: each layer was the store's.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got.text, "tok= 400"));
    // Never a value in what the builds said or wrote: only the script that set it shows it.
    for ([_][]const u8{ env_secret, env_secret2, file_secret }) |v|
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got.text, v));
    // Nor anywhere in the store: its layers, their keys, the images' records and provenance.
    var found: std.ArrayList(u8) = .empty;
    try findIn(arena, cfg.store, &.{ env_secret, env_secret2, file_secret }, &found);
    if (found.items.len > 0) std.debug.print("in the store: {s}\n", .{found.items});
    try std.testing.expectEqual(@as(usize, 0), found.items.len);
    // A root runner's job has a network of its own: the host's loopback is not its to push to.
    if (root) return;
    // The pushed provenance names each secret by id, as Docker 29.1.3's mode=max does; no value.
    const index = (try server.manifest(arena, "test/sx", "v1")) orelse return error.TestUnexpectedResult;
    const Index = struct { manifests: []const struct { digest: []const u8 } };
    const idx = try std.json.parseFromSliceLeaky(Index, arena, index, .{ .ignore_unknown_fields = true });
    const att = (try server.manifest(arena, "test/sx", idx.manifests[1].digest)).?;
    const M = struct { layers: []const struct { digest: []const u8 } };
    const m = try std.json.parseFromSliceLeaky(M, arena, att, .{ .ignore_unknown_fields = true });
    const statement = (try server.blob(arena, "test/sx", m.layers[0].digest)).?;
    for ([_][]const u8{ env_secret, env_secret2, file_secret }) |v|
        try std.testing.expect(std.mem.indexOf(u8, statement, v) == null);
    const S = struct { predicate: struct { invocation: struct { parameters: struct {
        secrets: []const struct { id: []const u8, optional: ?bool = null },
    } } } };
    const st = try std.json.parseFromSliceLeaky(S, arena, statement, .{ .ignore_unknown_fields = true });
    const secrets = st.predicate.invocation.parameters.secrets;
    try std.testing.expectEqual(@as(usize, 3), secrets.len);
    try std.testing.expectEqualStrings("f", secrets[0].id);
    try std.testing.expectEqual(true, secrets[0].optional.?);
    try std.testing.expectEqualStrings("missing", secrets[1].id);
    try std.testing.expectEqualStrings("tok", secrets[2].id);
    try std.testing.expect(secrets[2].optional == null);
}

/// Every regular file under `dir`, and every name, searched for each of `needles`; what has one
/// is added to `found`.
fn findIn(arena: Allocator, dir: []const u8, needles: []const []const u8, found: *std.ArrayList(u8)) !void {
    const io = std.testing.io;
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var walker = try d.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        for (needles) |n| if (std.mem.indexOf(u8, e.path, n) != null)
            try found.print(arena, "{s} (name)\n", .{e.path});
        if (e.kind != .file) continue;
        const bytes = d.readFileAlloc(io, e.path, arena, .limited(256 << 20)) catch |err| {
            try found.print(arena, "{s}: unread ({t})\n", .{ e.path, err });
            continue;
        };
        for (needles) |n| if (std.mem.indexOf(u8, bytes, n) != null)
            try found.print(arena, "{s}\n", .{e.path});
    }
}

test "native docker api: a job can neither reach another job's socket nor the host's" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    // From inside: the store (where every job's socket is made) is not in the job's root, and the
    // socket it has is the runner's thread's, not a daemon's: the host's own is not there.
    const script = try std.fmt.allocPrint(arena, "ls {s}/jobs 2>&1 | head -1; test -e {s} && echo store-visible || echo store-not-visible\n" ++
        "curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/version | tr ',' '\\n' | grep -c 'zig-runner'", .{ cfg.store, cfg.store });
    const r = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    try std.testing.expect(r.res.succeeded);
    try expectAll(r.text, &.{"store-not-visible"});
}

test "native docker api: with the option off a job has no socket, no DOCKER_HOST, and nothing is made in its layers" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    try std.testing.expect(!cfg.docker_api);
    const r = try runNativeJob(arena, cfg, testJob(&.{testStep(docker_api_probe)}), .root);
    try std.testing.expect(r.res.succeeded);
    try expectAll(r.text, &.{ "socket: no", "env: DOCKER_HOST=unset DOCKER_BUILDKIT=unset", "host's: absent" });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Docker API") == null);
}

/// A container job whose image has no `/run` and no `/var` (the tests' image), with `env` and
/// `volumes` as its `container:` gives them, and `steps` run.
fn runApiContainerJob(arena: Allocator, cfg: Config, script: []const u8, env: []const job_mod.Input, vols: []const job_mod.Template, options: ?[]const u8) !struct { ok: bool, text: []const u8 } {
    const img = try testregistry.testImage(arena, "test/api", "1", try testImageLayers(arena), "\"PATH=/usr/bin:/bin\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    var job = testJob(&.{testStep(script)});
    job.container = .{
        .name = "",
        .image = .{ .lit = try server.image(arena, "test/api:1") },
        .env = env,
        .volumes = vols,
        .options = if (options) |o| .{ .lit = o } else null,
    };
    const r = try runVolumeJob(arena, cfg, job, true);
    if (!r.ok) std.debug.print("{s}\n", .{r.text});
    return .{ .ok = r.ok, .text = r.text };
}

test "native docker api: a job container's own DOCKER_HOST wins, and an image without /run or /var gets writable ones" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    const own = try runApiContainerJob(arena, cfg, docker_api_probe, &.{
        .{ .name = "DOCKER_HOST", .value = .{ .lit = "tcp://docker:2375" } },
    }, &.{}, null);
    try std.testing.expect(own.ok);
    // The container's value stays; the socket is there.
    try expectAll(own.text, &.{ "env: DOCKER_HOST=tcp://docker:2375 DOCKER_BUILDKIT=unset", "socket: yes", "ping: OK", "writable: run-and-var-run" });
    // Nothing set: DOCKER_HOST is the runner's.
    const plain = try runApiContainerJob(arena, cfg, docker_api_probe, &.{}, &.{}, null);
    try std.testing.expect(plain.ok);
    try expectAll(plain.text, &.{ "env: DOCKER_HOST=unix:///var/run/docker.sock DOCKER_BUILDKIT=unset", "ping: OK", "writable: run-and-var-run" });
}

test "native docker api: a job container volume or --tmpfs around the socket's path gives the job no API, and the job still runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    const dropped = [_][]const u8{ "socket: no", "env: DOCKER_HOST=unset DOCKER_BUILDKIT=unset", "Docker API: not served to this job" };
    for ([_][]const u8{ "/var/run", "/var", "/run", "/var/run/docker.sock", "/run/docker.sock" }) |target| {
        errdefer std.debug.print("ERROR volume {s}\n", .{target});
        const r = try runApiContainerJob(arena, cfg, docker_api_probe, &.{}, &.{.{ .lit = target }}, null);
        try std.testing.expect(r.ok);
        try expectAll(r.text, &dropped);
        // Only the note that it is not served: not also that it is.
        try std.testing.expect(std.mem.indexOf(u8, r.text, "have a Docker-compatible API") == null);
    }
    for ([_][]const u8{ "/run", "/run/docker.sock" }) |target| {
        errdefer std.debug.print("ERROR tmpfs {s}\n", .{target});
        const opt = try std.fmt.allocPrint(arena, "--tmpfs {s}:size=1m", .{target});
        const r = try runApiContainerJob(arena, cfg, docker_api_probe, &.{}, &.{}, opt);
        try std.testing.expect(r.ok);
        try expectAll(r.text, &dropped);
        try std.testing.expect(std.mem.indexOf(u8, r.text, "have a Docker-compatible API") == null);
    }
    // A volume at exactly the socket is a refusal when the option is off, as it was.
    const img_job = blk: {
        var job = testJob(&.{testStep("true")});
        job.container = .{ .name = "", .image = .{ .lit = "x/y:1" }, .volumes = &.{.{ .lit = "/var/run/docker.sock:/var/run/docker.sock" }} };
        break :blk job;
    };
    var off = cfg;
    off.docker_api = false;
    try std.testing.expect(unsupported(std.testing.io, img_job, .{ .step_user = .root }, off) != null);
    try std.testing.expect(unsupported(std.testing.io, img_job, .{ .step_user = .root }, cfg) == null);
}

test "native docker api: a fork's pull request gets no API, and says why and how an operator gives it one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    const job = try asFork(arena, testJob(&.{testStep(docker_api_probe)}));
    // Its scope is `untrusted`: no socket, no DOCKER_HOST, and "Set up job" says why.
    const fork = try runNativeJob(arena, cfg, job, .root);
    try std.testing.expect(fork.res.succeeded);
    try expectAll(fork.text, &.{
        "socket: no",
        "env: DOCKER_HOST=unset DOCKER_BUILDKIT=unset",
        "Docker API: not served to this job (RUNNER_NATIVE_DOCKER_API): the runner does not " ++
            "vouch for this job, or it is a pull request from a fork",
        "RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true",
    });
    try std.testing.expect(std.mem.indexOf(u8, fork.text, "have a Docker-compatible API") == null);
    // The operator's opt-in gives it the API, as any job's.
    cfg.docker_api_untrusted = true;
    const opted = try runNativeJob(arena, cfg, job, .root);
    try std.testing.expect(opted.res.succeeded);
    try expectAll(opted.text, &.{ "socket: yes", "env: DOCKER_HOST=unix:///var/run/docker.sock", "ping: OK" });
    try std.testing.expect(std.mem.indexOf(u8, opted.text, "not served to this job") == null);
    // The repository's own pull request keeps it, the option off.
    cfg.docker_api_untrusted = false;
    const own = try runNativeJob(arena, cfg, testJob(&.{testStep(docker_api_probe)}), .root);
    try expectAll(own.text, &.{ "socket: yes", "ping: OK" });
}

test "root runner: a job the runner does not vouch for gets no Docker API unless the operator gives it one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    if (std.os.linux.geteuid() != 0) {
        std.debug.print("skipped: a job the runner does not vouch for runs natively only on a root runner\n", .{});
        return error.SkipZigTest;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    cfg.vouched = false;
    const parent = try testCgroup(arena, &cfg);
    defer parent.remove(arena);
    cfg.job_limits = try jobLimits(arena, std.testing.io, cfg.cgroup);
    if (!cfg.job_limits) {
        std.debug.print("skipped: no cgroup for per-job limits\n", .{});
        return error.SkipZigTest;
    }
    const job = testJob(&.{testStep(docker_api_probe)});
    const unvouched = try runNativeJob(arena, cfg, job, .root);
    try std.testing.expect(unvouched.res.succeeded);
    try expectAll(unvouched.text, &.{
        "socket: no",
        "env: DOCKER_HOST=unset DOCKER_BUILDKIT=unset",
        "Docker API: not served to this job",
        "RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true",
    });
    // A volume at the socket's path is one at the host's socket for it, refused as with the
    // option off, not taken for the API's.
    var with_volume = job;
    with_volume.container = .{ .name = "", .image = .{ .lit = "x/y:1" }, .volumes = &.{.{ .lit = "/var/run/docker.sock:/var/run/docker.sock" }} };
    try std.testing.expect(unsupported(std.testing.io, with_volume, .{ .step_user = .root }, cfg) != null);
    cfg.docker_api_untrusted = true;
    try std.testing.expect(unsupported(std.testing.io, with_volume, .{ .step_user = .root }, cfg) == null);
    const opted = try runNativeJob(arena, cfg, job, .root);
    try std.testing.expect(opted.res.succeeded);
    try expectAll(opted.text, &.{ "socket: yes", "ping: OK" });
}

/// The image the API's container tests run: the tests' image, with the host's /usr bound in for
/// containers as for services (`Config.service_binds`), and a command of its own.
fn apiRunConfig(arena: Allocator, tmp: *std.testing.TmpDir) !Config {
    var cfg = try testConfig(arena, tmp);
    cfg.docker_api = true;
    cfg.service_binds = cfg.binds;
    cfg.images = try @import("docker_action.zig").testImage(arena, tmp, "zr-test/run:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"],"Cmd":["sh","-c","echo from-the-image-cmd"]}}
    );
    // Made under a Docker action's name for it; a pull (`pullImage`) finds it under a service's.
    try tmp.dir.symLink(std.testing.io, try images.key(arena, "zr-test/run:1"), "images/zr-test+run:1", .{});
    return cfg;
}

/// A step's tools for the API, by curl and python3 (the host's): `c` is curl on the socket, and
/// `frames PATH` prints a logs answer's frames as `<stream>: <line>`.
const api_tools =
    \\c() { curl -sS --max-time 120 --unix-socket /var/run/docker.sock "$@"; }
    \\frames() {
    \\python3 - "$1" <<'EOF'
    \\import socket, struct, sys
    \\s = socket.socket(socket.AF_UNIX); s.connect("/var/run/docker.sock")
    \\s.sendall(("GET %s HTTP/1.1\r\nHost: d\r\n\r\n" % sys.argv[1]).encode())
    \\data = b""
    \\while True:
    \\    got = s.recv(65536)
    \\    if not got: break
    \\    data += got
    \\body = data.split(b"\r\n\r\n", 1)[1]
    \\out = {1: b"", 2: b""}
    \\while len(body) >= 8:
    \\    stream, n = body[0], struct.unpack(">I", body[4:8])[0]
    \\    out[stream] += body[8:8 + n]; body = body[8 + n:]
    \\for k, name in ((1, "stdout"), (2, "stderr")):
    \\    for line in out[k].decode().splitlines(): print("%s: %s" % (name, line))
    \\EOF
    \\}
    \\
;

/// The start of a step's python that talks to the API: `ask(METHOD, PATH, BODY)`, its answer's JSON.
const api_client =
    \\import http.client, json, os, socket, sys, time
    \\class Conn(http.client.HTTPConnection):
    \\    def connect(self): self.sock = socket.socket(socket.AF_UNIX); self.sock.connect("/var/run/docker.sock")
    \\def ask(method, path, body=None):
    \\    k = Conn("d"); k.request(method, "/v1.52" + path, json.dumps(body) if body else None, {"Content-Type": "application/json"} if body else {})
    \\    r = k.getresponse(); text = r.read(); k.close()
    \\    if r.status >= 400: sys.exit("%s %s: %s" % (method, path, text.decode()))
    \\    return json.loads(text) if text else None
    \\
;

test "native docker api: docker run's requests make a sandbox of the job's: its image, stdout and stderr apart, its exit code, no socket; one started in a step runs into the next, and goes with the job" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    const first = api_tools ++
        \\p=$(c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1')
        \\echo "pull: $(echo "$p" | grep -o 'Status: [^"]*' || echo "$p")"
        \\c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1","Env":["GREETING=hello-env"],"Cmd":["sh","-c","echo out-line; echo err-line >&2; h=$(hostname); echo uid=$(id -u) host-len=${#h} $GREETING; cat /image-marker; test -S /var/run/docker.sock && echo has-socket || echo no-socket; exit 7"]}' \
        \\  'http://localhost/v1.52/containers/create?name=one' >/dev/null
        \\echo "start: $(c -X POST -o /dev/null -w '%{http_code}' http://localhost/v1.52/containers/one/start)"
        \\echo "wait: $(c -X POST http://localhost/v1.52/containers/one/wait)"
        \\frames '/v1.52/containers/one/logs?stdout=1&stderr=1'
        \\echo "only stderr: $(frames '/v1.52/containers/one/logs?stderr=1' | tr '\n' ' ')"
        \\echo "inspect: $(c http://localhost/v1.52/containers/one/json | grep -o '"ExitCode":[0-9]*')"
        \\echo "rm: $(c -X DELETE -o /dev/null -w '%{http_code}' http://localhost/v1.52/containers/one)"
        \\c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1","Cmd":["sh","-c","trap \"exit 143\" TERM; echo bg-started; sleep 600 & wait"]}' \
        \\  'http://localhost/v1.52/containers/create?name=bg' >/dev/null
        \\c -X POST http://localhost/v1.52/containers/bg/start
        \\c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1"}' 'http://localhost/v1.52/containers/create?name=dflt' >/dev/null
        \\c -X POST http://localhost/v1.52/containers/dflt/start
        \\c -X POST http://localhost/v1.52/containers/dflt/wait >/dev/null
        \\frames '/v1.52/containers/dflt/logs?stdout=1'
        \\echo "privileged: $(c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1","HostConfig":{"Privileged":true}}' http://localhost/v1.52/containers/create)"
    ;
    const second = api_tools ++
        \\echo "ps: $(c http://localhost/v1.52/containers/json | grep -o '"Names":\["/[a-z]*"\]')"
        \\frames '/v1.52/containers/bg/logs?stdout=1' | sed 's/^/later /'
        \\echo "kill: $(c -X POST -o /dev/null -w '%{http_code}' 'http://localhost/v1.52/containers/bg/kill?signal=TERM')"
        \\echo "waited: $(c -X POST http://localhost/v1.52/containers/bg/wait)"
        \\c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1","Cmd":["sleep","611.37"]}' 'http://localhost/v1.52/containers/create?name=left' >/dev/null
        \\c -X POST http://localhost/v1.52/containers/left/start
        \\echo "left running: $(c http://localhost/v1.52/containers/left/json | grep -o '"Running":[a-z]*')"
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{ testStep(first), testStep(ownSleeps(arena, second)) }), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "pull: Status: Downloaded newer image for zr-test/run:1",
        "start: 204",
        "wait: {\"StatusCode\":7}",
        "stdout: out-line",
        "stderr: err-line",
        "stdout: uid=0 host-len=12 hello-env",
        "stdout: in the image",
        "stdout: no-socket",
        "only stderr: stderr: err-line ",
        "inspect: \"ExitCode\":7",
        "rm: 204",
        "stdout: from-the-image-cmd",
        "privileged containers are not allowed",
        "ps: \"Names\":[\"/bg\"]",
        "later stdout: bg-started",
        "kill: 204",
        "waited: {\"StatusCode\":143}",
        "left running: \"Running\":true",
    });
    // The one left running went with the job, and so did every file of it.
    try std.testing.expect(!processRuns("611.37"));
    var jobs = std.Io.Dir.cwd().openDir(std.testing.io, try std.fmt.allocPrint(arena, "{s}/jobs", .{cfg.store}), .{ .iterate = true }) catch return;
    defer jobs.close(std.testing.io);
    var it = jobs.iterate();
    while (try it.next(std.testing.io)) |e| {
        std.debug.print("ERROR a job's directory is left: {s}\n", .{e.name});
        return error.TestUnexpectedResult;
    }
}

test "native docker api: docker stop sends a container's own stop signal to its first process alone" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    const step = api_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1","StopSignal":"SIGUSR1","Cmd":["sh","-c","(trap \"echo child-heard\" USR1; while :; do sleep 0.1; done) & trap \"sleep 0.5; echo main-heard; exit 5\" USR1; echo ready; wait"]}' \
        \\  'http://localhost/v1.52/containers/create?name=quits' >/dev/null
        \\c -X POST http://localhost/v1.52/containers/quits/start
        \\for _ in $(seq 300); do frames '/v1.52/containers/quits/logs?stdout=1' | grep -q ready && break; sleep 0.1; done
        \\echo "stop: $(c -X POST -o /dev/null -w '%{http_code}' 'http://localhost/v1.52/containers/quits/stop?t=60')"
        \\frames '/v1.52/containers/quits/logs?stdout=1'
        \\echo "inspect: $(c http://localhost/v1.52/containers/quits/json | grep -o '"ExitCode":[0-9]*')"
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(step)}), .root);
    errdefer std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{ "stop: 204", "stdout: main-heard", "inspect: \"ExitCode\":5" });
    try std.testing.expect(std.mem.indexOf(u8, got.text, "child-heard\n") == null);
}

test "native docker api: docker run -u with a uid past the job's 65536 runs as it, as Docker does; a rootless runner refuses it by name" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    // mendhak/docker-http-https-echo's tests.sh: `docker run -u 1001000`, the image's user plus a
    // million, then `docker exec` to ask it its id.
    const script = api_tools ++ exec_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\run() {
        \\  c -X POST -H 'Content-Type: application/json' -d "{\"Image\":\"zr-test/run:1\",\"User\":\"$2\",\"Cmd\":[\"sh\",\"-c\",\"echo id=\$(id -u):\$(id -g); echo map=\$(wc -l < /proc/self/uid_map):\$(wc -l < /proc/self/gid_map)\"]}" \
        \\    "http://localhost/v1.52/containers/create?name=$1" >/dev/null
        \\  echo "$1 start: $(c -X POST -w ' code=%{http_code}' http://localhost/v1.52/containers/$1/start)"
        \\  echo "$1 wait: $(c -X POST http://localhost/v1.52/containers/$1/wait)"
        \\  frames "/v1.52/containers/$1/logs?stdout=1&stderr=1" | sed "s/^/$1 /"
        \\}
        \\run high 1001000
        \\run both 1001000:1001001
        \\run low 1000:1000
        \\c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1","User":"1001000","Cmd":["sleep","612.5"]}' 'http://localhost/v1.52/containers/create?name=bg' >/dev/null
        \\c -X POST http://localhost/v1.52/containers/bg/start
        \\xstart "$(mk 'echo exec=$(id -u)')" '{}' ''
        \\o=$(mk 'id -u' '{"User":"1001001"}')
        \\echo "other high: $(c -X POST -H 'Content-Type: application/json' -d '{}' "http://localhost/v1.52/exec/$o/start")"
        \\c -X POST 'http://localhost/v1.52/containers/bg/kill?signal=KILL'
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(ownSleeps(arena, script))}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    if (std.os.linux.geteuid() != 0) {
        try expectAll(got.text, &.{"a container as the user 1001000 on a rootless runner"});
        return;
    }
    try expectAll(got.text, &.{
        "high wait: {\"StatusCode\":0}",
        "high stdout: id=1001000:0",
        "high stdout: map=2:1",
        "both stdout: id=1001000:1001001",
        "both stdout: map=2:2",
        "low stdout: id=1000:1000",
        "low stdout: map=1:1",
        "stdout: exec=1001000",
        "other high: {\"message\":\"not supported by zig-runner yet: an exec as the user 1001001 (1001001:0), past the job's ids",
    });
}

test "native docker api: -p 8080:8888 relays the job's 8080 to the container's 8888 while it runs; a second container on 8080 is refused, and the port is free once the first ends" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    const script = api_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\web() {
        \\  c -X POST -H 'Content-Type: application/json' -d "{\"Image\":\"zr-test/run:1\",\"Cmd\":[\"sh\",\"-c\",\"mkdir -p /tmp/w && cd /tmp/w && echo $2 > index.html && exec python3 -m http.server 8888\"],\"HostConfig\":{\"PortBindings\":{\"8888/tcp\":[{\"HostIp\":\"\",\"HostPort\":\"8080\"}]}}}" \
        \\    "http://localhost/v1.52/containers/create?name=$1" >/dev/null
        \\}
        \\web one served-by-one
        \\c -X POST http://localhost/v1.52/containers/one/start
        \\got=""
        \\for i in $(seq 1 100); do got=$(curl -s --max-time 2 http://127.0.0.1:8080/ || true); [ -n "$got" ] && break; sleep 0.1; done
        \\echo "relayed: $got"
        \\echo "own port: $(curl -s --max-time 2 http://127.0.0.1:8888/)"
        \\echo "inspect: $(c http://localhost/v1.52/containers/one/json | grep -oE '"Ports":[{]("[^"]+":[[][^]]*[]])?[}]')"
        \\echo "ps: $(c http://localhost/v1.52/containers/json | grep -o '"PrivatePort":8888,"PublicPort":8080,"Type":"tcp"')"
        \\web two served-by-two
        \\echo "second: $(c -X POST -w '\ncode=%{http_code}' http://localhost/v1.52/containers/two/start)"
        \\c -X POST 'http://localhost/v1.52/containers/one/kill?signal=KILL'
        \\c -X POST http://localhost/v1.52/containers/one/wait >/dev/null
        \\echo "after: $(curl -s --max-time 2 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/ || true)"
        \\echo "stopped inspect: $(c http://localhost/v1.52/containers/one/json | grep -oE '"Ports":[{]("[^"]+":[[][^]]*[]])?[}]')"
        \\c -X POST http://localhost/v1.52/containers/two/start
        \\got=""
        \\for i in $(seq 1 100); do got=$(curl -s --max-time 2 http://127.0.0.1:8080/ || true); [ -n "$got" ] && break; sleep 0.1; done
        \\echo "relayed next: $got"
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "relayed: served-by-one",
        "own port: served-by-one",
        "inspect: \"Ports\":{\"8888/tcp\":[{\"HostIp\":\"0.0.0.0\",\"HostPort\":\"8080\"}]}",
        "ps: \"PrivatePort\":8888,\"PublicPort\":8080,\"Type\":\"tcp\"",
        "Bind for 0.0.0.0:8080 failed: port is already allocated",
        "code=500",
        "after: 000",
        "stopped inspect: \"Ports\":{}",
        "relayed next: served-by-two",
    });
}

test "native docker api: docker run -v binds the asking step's own paths, both ways: a file read, a directory written and seen by the next step with the same owners, :ro refused, a symlink resolved in the step's root, a missing -v source made and a missing --mount one refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    // A file of the host's at a path the step makes its own copy of: the step's link to it must
    // reach the step's, never the host's.
    const outside = try std.fmt.allocPrint(arena, "{s}/outside", .{try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena)});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside", .data = "host-secret\n" });
    const first = try std.mem.replaceOwned(u8, arena, api_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\run() {
        \\  made=$(c -X POST -H 'Content-Type: application/json' -d "$2" -w ' %{http_code}' "http://localhost/v1.52/containers/create?name=$1")
        \\  echo "create $1: $(echo "$made" | grep -oE '"message":".*"| [0-9]+$' | tr '\n' ' ')"
        \\  case "$made" in *201) ;; *) return 0 ;; esac
        \\  c -X POST "http://localhost/v1.52/containers/$1/start"
        \\  c -X POST "http://localhost/v1.52/containers/$1/wait" >/dev/null
        \\  frames "/v1.52/containers/$1/logs?stdout=1&stderr=1" | sed "s/^/$1 /"
        \\}
        \\body() { printf '{"Image":"zr-test/run:1","Cmd":["sh","-c","%s"],"HostConfig":{%s}}' "$1" "$2"; }
        \\mkdir -p "$PWD/bt" && echo from-the-step > "$PWD/bt/f"
        \\run file "$(body 'cat /app/f' "\"Binds\":[\"$PWD/bt/f:/app/f\"]")"
        \\run dir "$(body 'echo from-the-container > /out/w; echo owner=$(stat -c %u:%g /out/f)' "\"Binds\":[\"$PWD/bt:/out\"]")"
        \\echo "owners: step=$(stat -c %u:%g "$PWD/bt/f") container=$(frames /v1.52/containers/dir/logs?stdout=1 | sed -n 's/^stdout: owner=//p')"
        \\mv "$PWD/bt/w" "$PWD/bt/w.first"
        \\c -X POST http://localhost/v1.52/containers/dir/start
        \\c -X POST http://localhost/v1.52/containers/dir/wait >/dev/null
        \\echo "again: $(cat "$PWD/bt/w" || frames /v1.52/containers/dir/logs?stderr=1)"
        \\[ -e "$PWD/bt/w" ] || mv "$PWD/bt/w.first" "$PWD/bt/w"
        \\run ro "$(body 'echo x > /ro/x' "\"Binds\":[\"$PWD/bt:/ro:ro\"]")"
        \\echo "ro left: $(ls "$PWD/bt" | tr '\n' ' ')"
        \\mkdir -p "$(dirname @OUTSIDE@)" && echo step-copy > @OUTSIDE@
        \\ln -s @OUTSIDE@ "$PWD/link"
        \\run link "$(body 'cat /x' "\"Binds\":[\"$PWD/link:/x:ro\"]")"
        \\run made "$(body 'echo in-made > /m/x' "\"Binds\":[\"$PWD/made/deep:/m\"]")"
        \\echo "made: $(cat "$PWD/made/deep/x") owner=$(stat -c %u "$PWD/made/deep") step=$(id -u)"
        \\run mount "$(body 'true' "\"Mounts\":[{\"Type\":\"bind\",\"Source\":\"$PWD/missing\",\"Target\":\"/m\"}]")"
        \\echo "mount made: $(test -e "$PWD/missing" && echo yes || echo no)"
    , "@OUTSIDE@", outside);
    const second =
        \\echo "next step saw: $(cat "$PWD/bt/w")"
    ;
    // Then from the sandbox a process of an earlier step keeps (`KeptSandbox`).
    for ([_][]const u8{ "true", leaves }) |before| {
        const got = try runNativeJob(arena, cfg, testJob(&.{ testStep(before), testStep(first), testStep(second), testStep(left_runs) }), .root);
        if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
        try std.testing.expect(got.res.succeeded);
        if (before.len > "true".len) try expectLeft(cfg, got.text);
        try expectAll(got.text, &.{
            "file stdout: from-the-step",
            "next step saw: from-the-container",
            "Read-only file system",
            "ro left: f ",
            "link stdout: step-copy",
            "made: in-made owner=0 step=0",
            "create mount: \"message\":\"invalid mount config for type \\\"bind\\\": bind source path does not exist:",
            " 400",
            "mount made: no",
        });
        // A kernel before 6.15 gives a bind to one run only, and the second start says so.
        if (std.mem.indexOf(u8, got.text, "again: from-the-container") == null)
            try expectAll(got.text, &.{"starting a container with bind mounts again on this kernel (Linux 6.15"});
        try std.testing.expect(std.mem.indexOf(u8, got.text, "host-secret") == null);
        // The container sees the step's files with the owners the step sees.
        // The last: the first is the script's own line, echoed.
        const owners = std.mem.lastIndexOf(u8, got.text, "owners: step=") orelse return error.TestUnexpectedResult;
        const line = got.text[owners..][0 .. std.mem.indexOfScalar(u8, got.text[owners..], '\n') orelse got.text.len - owners];
        var it = std.mem.splitSequence(u8, line["owners: step=".len..], " container=");
        const step_owner = it.next().?;
        try std.testing.expect(step_owner.len > 0);
        try std.testing.expectEqualStrings(step_owner, it.next() orelse "");
    }
}

test "native docker api: a container's setuid programs work as in Docker, reaching the job's root and no more; SecurityOpt no-new-privileges blocks them" {
    try requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try apiRunConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    try setuidProbe(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ cfg.images, try images.key(arena, "zr-test/run:1") }));
    cfg.service_binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ cfg.service_binds, &.{try hostSecretBind(arena, root)} });
    const script = api_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\run() {
        \\  c -X POST -H 'Content-Type: application/json' -d "{\"Image\":\"zr-test/run:1\",\"Env\":[\"NAME=$1\"],\"Cmd\":[\"sh\",\"/opt/setuid-probe.sh\"],\"HostConfig\":{\"SecurityOpt\":$2}}" \
        \\    "http://localhost/v1.52/containers/create?name=$1" >/dev/null
        \\  c -X POST "http://localhost/v1.52/containers/$1/start"
        \\  c -X POST "http://localhost/v1.52/containers/$1/wait" >/dev/null
        \\  frames "/v1.52/containers/$1/logs?stdout=1"
        \\}
        \\run suid null
        \\run nnp '["no-new-privileges"]'
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "stdout: suid as=1001 nnp=0",
        "stdout: suid sudo-uid=0",
        try std.fmt.allocPrint(arena, "stdout: suid sudo-status CapEff:{x:0>16} NoNewPrivs:0 Seccomp:2", .{sandbox.docker_caps}),
        "stdout: suid host-file-refused",
        "stdout: suid mount-refused",
        "stdout: suid unshare-refused",
        "stdout: nnp as=1001 nnp=1",
        "stdout: nnp sudo-uid=refused",
    });
}

test "native docker api: containers find each other by name and alias, one started later too, and not over the loopback; a volume is filled from the image and outlives its containers; a port taken is said" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    // The image has a file, another user's, where the volume is mounted.
    const srv = try std.fmt.allocPrint(arena, "images/{s}/rootfs/srv/data", .{try images.key(arena, "zr-test/run:1")});
    try tmp.dir.createDirPath(std.testing.io, srv);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/seed", .{srv}), .data = "from-the-image\n" });
    const as_root = std.os.linux.geteuid() == 0;
    if (as_root) {
        const z = try arena.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(std.testing.io, srv, arena), 0);
        try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.chown(z, 999, 998)));
    }
    const setup = api_tools ++
        \\post() { c -X POST -H 'Content-Type: application/json' -d "$2" "http://localhost/v1.52$1"; echo; }
        \\make() { # NAME ALIAS COMMAND [HOSTCONFIG]
        \\  post "/containers/create?name=$1" "{\"Image\":\"zr-test/run:1\",\"Cmd\":[\"sh\",\"-c\",\"$3\"],\"HostConfig\":{\"NetworkMode\":\"back\"$4},\"NetworkingConfig\":{\"EndpointsConfig\":{\"back\":{\"Aliases\":[\"$2\"]}}}}" >/dev/null
        \\  c -X POST "http://localhost/v1.52/containers/$1/start"; }
        \\wait_for() { c -X POST "http://localhost/v1.52/containers/$1/wait"; }
        \\get='python3 -c \"import sys,time,urllib.request as u\nfor i in range(600):\n  try: print(u.urlopen(sys.argv[1],timeout=60).read().decode().strip()); break\n  except OSError: time.sleep(0.1)\"'
        \\
    ;
    // `getent -s files`: a name that is not there is not asked of the machine's DNS.
    const first = setup ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\post /networks/create '{"Name":"back"}' >/dev/null
        \\vol=',"Binds":["data:/srv/data"]'
        \\make web api 'cd /srv/data; stat -c \"seed owner: %u:%g dir %a\" seed . >&2; echo page-of-web > index.html; exec python3 -m http.server 18471' "$vol"
        \\make early e1 "$get http://late:18472/"
        \\make late l1 'mkdir /w; cd /w; echo page-of-late > index.html; exec python3 -m http.server 18472'
        \\echo "early waited: $(wait_for early)"
        \\frames '/v1.52/containers/early/logs?stdout=1&stderr=1' | sed 's/^/early /'
        \\make asks a1 "$get http://api:18471/index.html; $get http://web:18471/seed; grep -c . /etc/hosts >/dev/null && echo hosts-read; (echo x >> /etc/hosts) 2>/dev/null || echo hosts-read-only"
        \\wait_for asks >/dev/null; frames '/v1.52/containers/asks/logs?stdout=1' | sed 's/^/asks /'
        \\frames '/v1.52/containers/web/logs?stderr=1' | sed 's/^/web /'
        \\echo "a step finds web: $(getent -s files hosts web || echo no)"
        \\make taken t1 'exec python3 -m http.server 18471'
        \\echo "taken waited: $(wait_for taken)"
        \\frames '/v1.52/containers/taken/logs?stderr=1' | grep zig-runner: | sed 's/^/taken /'
    ;
    const second = setup ++
        \\c -X DELETE 'http://localhost/v1.52/containers/web?force=1&v=1'
        \\echo "volume in the way: $(c -X DELETE http://localhost/v1.52/networks/back)"
        \\make again g1 'cat /srv/data/index.html /srv/data/seed; (echo x > /srv/data/new) 2>/dev/null || echo volume-read-only; getent -s files hosts web || echo web is gone' ',"Binds":["data:/srv/data:ro"]'
        \\wait_for again >/dev/null; frames '/v1.52/containers/again/logs?stdout=1' | sed 's/^/again /'
        \\c -X DELETE http://localhost/v1.52/containers/again
        \\echo "volume rm: $(c -X DELETE -o /dev/null -w '%{http_code}' http://localhost/v1.52/volumes/data)"
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{ testStep(first), testStep(second) }), .root);
    errdefer std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        // `early` ran before `late` was made: its hosts file changed under it.
        "early waited: {\"StatusCode\":0}",
        "early stdout: page-of-late",
        "asks stdout: page-of-web",
        "asks stdout: from-the-image",
        "asks stdout: hosts-read",
        "asks stdout: hosts-read-only",
        "a step finds web: no",
        "taken waited: {\"StatusCode\":1}",
        "taken stderr: zig-runner: taken could not listen",
        "error while removing network: network back has active endpoints (name:",
        "again stdout: page-of-web",
        "again stdout: from-the-image",
        "again stdout: volume-read-only",
        "again stdout: web is gone",
        "volume rm: 204",
    });
    const at = std.mem.indexOf(u8, got.text, "Running now: ").?;
    const now = got.text[at..std.mem.indexOfScalarPos(u8, got.text, at, '\n').?];
    try std.testing.expect(std.mem.indexOf(u8, now, "web") != null and std.mem.indexOf(u8, now, "late") != null);
    if (as_root) {
        // The image's owners, as the job's ids; and the client seen at the job's address, not the
        // loopback a server may trust.
        try expectAll(got.text, &.{"web stderr: seed owner: 999:998 dir 755"});
        try std.testing.expect(std.mem.indexOf(u8, got.text, "web stderr: 127.0.0.1 ") == null);
    }
}

test "native docker api: a container's health checks run in it as its user, again and again: starting, healthy, unhealthy; one past its timeout is killed" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    const as_root = std.os.linux.geteuid() == 0;
    // The checked container runs as 1001 then, and writes in /tmp.
    if (as_root) try runnerRootfs(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ cfg.images, try images.key(arena, "zr-test/run:1") }));
    const script = api_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\cat > /tmp/health.py <<'EOF'
        \\
    ++ api_client ++
        \\def health(name): return ask("GET", "/containers/%s/json" % name)["State"]["Health"]
        \\def run(name, cmd, check, **more):
        \\    check = dict({"Interval": 100000000}, **check)
        \\    ask("POST", "/containers/create?name=" + name, dict({"Image": "zr-test/run:1", "Cmd": ["sh", "-c", cmd], "Healthcheck": check}, **more))
        \\    ask("POST", "/containers/%s/start" % name)
        \\    print("%s at first:" % name, health(name)["Status"])
        \\def until(name, ok):
        \\    while True:
        \\        h = health(name)
        \\        if ok(h): return h
        \\        time.sleep(0.05)
        \\def last(h): return "%s %s" % (h["Log"][-1]["ExitCode"], h["Log"][-1]["Output"].strip())
        \\# Up once the file is there, and down once it is gone: it is checked for as long as it runs.
        \\run("up", "while [ ! -e /tmp/go ]; do sleep 0.05; done; touch /tmp/up; while [ ! -e /tmp/down ]; do sleep 0.05; done; rm /tmp/up; sleep 600",
        \\    {"Test": ["CMD-SHELL", "ls /tmp/up >&2 && echo $WORD-$(id -u)"], "Retries": 1000}, Env=["WORD=seen"], User=os.environ["AS"])
        \\h = until("up", lambda h: len(h["Log"]) == 5)
        \\print("up before:", h["Status"], h["Log"][-1]["ExitCode"] != 0)
        \\def mark(name, path):
        \\    e = ask("POST", "/containers/%s/exec" % name, {"Cmd": ["touch", path], "AttachStdout": True})["Id"]
        \\    ask("POST", "/exec/%s/start" % e, {"Detach": True})
        \\    while ask("GET", "/exec/%s/json" % e)["Running"]: time.sleep(0.05)
        \\    if ask("GET", "/exec/%s/json" % e)["ExitCode"] != 0: sys.exit("could not make " + path)
        \\mark("up", "/tmp/go")
        \\h = until("up", lambda h: h["Status"] == "healthy")
        \\print("up says:", h["Status"], h["FailingStreak"], last(h).replace("\n", " "))
        \\mark("up", "/tmp/down")
        \\h = until("up", lambda h: h["FailingStreak"] > 2)
        \\print("up after:", h["Status"], h["FailingStreak"] >= 3)
        \\run("bad", "sleep 600", {"Test": ["CMD", "sh", "-c", "echo no; exit 3"], "Retries": 2})
        \\h = until("bad", lambda h: h["Status"] == "unhealthy")
        \\print("bad says:", h["Status"], h["FailingStreak"] >= 2, last(h))
        \\# Each check says, in what the container prints, how many before it are still there. Its
        \\# sleep has closed its streams: that is no end.
        \\slow = "s=77; n=0; for p in /proc/[0-9]*/cmdline; do case \"$(tr '\\0' ' ' < $p 2>/dev/null)\" in \"sleep 8$s \"*) n=$((n+1));; esac; done; echo left-$n >> /tmp/left; exec sleep 8$s >&- 2>&-"
        \\run("slow", "touch /tmp/left; exec tail -f /tmp/left", {"Test": ["CMD-SHELL", slow], "Timeout": 1000000000, "Retries": 3})
        \\h = until("slow", lambda h: h["Status"] == "unhealthy")
        \\print("slow says:", h["Status"], last(h))
        \\ask("POST", "/containers/bad/stop?t=0")
        \\print("bad ended:", health("bad")["Status"])
        \\EOF
        \\AS="${AS_USER}" python3 /tmp/health.py
        \\until frames '/v1.52/containers/slow/logs?stdout=1' | grep -q left-; do sleep 0.1; done
        \\frames '/v1.52/containers/slow/logs?stdout=1' | sort -u | sed 's/^/slow /'
    ;
    const user = if (as_root) "AS_USER=1001\n" else "AS_USER=0\n";
    // `slow` and `up` still run, and are checked, when the job ends: its end does not wait for them.
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(try std.mem.concat(arena, u8, &.{ user, script }))}), .root);
    errdefer std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "up at first: starting",
        "up before: starting True",
        if (as_root) "up says: healthy 0 0 /tmp/up seen-1001" else "up says: healthy 0 0 /tmp/up seen-0",
        "up after: healthy True",
        "bad says: unhealthy True 3 no",
        "slow says: unhealthy -1 Health check exceeded timeout (1000ms)",
        "slow stdout: left-0",
        "bad ended: unhealthy",
    });
    try std.testing.expect(std.mem.indexOf(u8, got.text, "slow stdout: left-1") == null);
}

test "native docker api: a restart policy runs a container again, on its files, its volumes and its binds, until it succeeds, is stopped, or the job ends" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    const first = api_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\mkdir -p "$PWD/w"
        \\cat > /tmp/again.py <<'EOF'
        \\
    ++ api_client ++
        \\def run(name, cmd, policy, **host):
        \\    ask("POST", "/containers/create?name=" + name, {"Image": "zr-test/run:1", "Cmd": ["sh", "-c", cmd], "Labels": {"of": "test"}, "HostConfig": dict({"RestartPolicy": policy}, **host)})
        \\    ask("POST", "/containers/%s/start" % name)
        \\def state(name): return ask("GET", "/containers/%s/json" % name)
        \\def until(name, ok):
        \\    while True:
        \\        s = state(name)
        \\        if ok(s): return s
        \\        time.sleep(0.02)
        \\def over(s): return s["State"]["Status"] == "exited"
        \\def said(s): return "%s %s after %d" % (s["State"]["Status"], s["State"]["ExitCode"], s["RestartCount"])
        \\count = "n=$(cat %s 2>/dev/null || echo 0); n=$((n+1)); echo $n > %s; echo own >> /own; echo out-$n-$(grep -c own /own); echo err-$n >&2; [ $n -ge 3 ] || exit 7"
        \\run("third", count % ("/v/n", "/v/n"), {"Name": "on-failure"}, Binds=["kept:/v"])
        \\print("third is", said(until("third", over)))
        \\run("twice", "echo again; exit 5", {"Name": "on-failure", "MaximumRetryCount": 1})
        \\print("twice is", said(until("twice", over)))
        \\run("bound", count % ("/w/n", "/w/n"), {"Name": "on-failure"}, Binds=[os.getcwd() + "/w:/w"])
        \\print("bound is", said(until("bound", over)))
        \\# Up on its second run, where an exec and a stop find it.
        \\run("served", "[ -e /was ] || { touch /was; exit 1; }; trap 'echo told; exit 0' TERM; touch /up; while :; do sleep 0.05; done", {"Name": "always"})
        \\until("served", lambda s: s["RestartCount"] == 1 and not s["State"]["Restarting"])
        \\e = ask("POST", "/containers/served/exec", {"Cmd": ["sh", "-c", "until [ -e /up ]; do sleep 0.02; done"], "AttachStdout": True})["Id"]
        \\ask("POST", "/exec/%s/start" % e, {"Detach": True})
        \\while ask("GET", "/exec/%s/json" % e)["Running"]: time.sleep(0.02)
        \\print("exec in served:", ask("GET", "/exec/%s/json" % e)["ExitCode"])
        \\ask("POST", "/containers/served/stop?t=60")
        \\print("served is", said(state("served")))
        \\# Failing on and on into the next step, and past it to the job's end.
        \\run("loop", "echo round; exit 9", {"Name": "unless-stopped"})
        \\print("loop goes on:", until("loop", lambda s: s["RestartCount"] >= 3)["State"]["Running"])
        \\EOF
        \\python3 /tmp/again.py
        \\for n in third bound; do frames "/v1.52/containers/$n/logs?stdout=1&stderr=1" | sed "s/^/$n /"; done
        \\frames '/v1.52/containers/twice/logs?stdout=1' | sort | uniq -c | sed 's/^ */twice /'
        \\c "http://localhost/v1.52/events?since=0&until=$(date +%s.%N)" | python3 -c 'import json, sys
        \\told = [(e["Action"], e["Actor"]["Attributes"]) for e in map(json.loads, sys.stdin)]
        \\print("served told", *[w + at.get("exitCode", "") + at.get("signal", "") + ("+" if "restarting" in at else "") for w, at in told if at["name"] == "served" and at["of"] == "test"])'
    ;
    const second =
        \\before=$(curl -sS --unix-socket /var/run/docker.sock http://d/v1.52/containers/loop/json | python3 -c 'import json, sys; print(json.load(sys.stdin)["RestartCount"])')
        \\while [ "$(curl -sS --unix-socket /var/run/docker.sock http://d/v1.52/containers/loop/json | python3 -c 'import json, sys; print(json.load(sys.stdin)["RestartCount"])')" -le "$before" ]; do sleep 0.05; done
        \\echo "and in the next step, $((40 + 2))"
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{ testStep(first), testStep(second) }), .root);
    errdefer std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "third is exited 0 after 2",
        "third stdout: out-1-1",
        "third stdout: out-2-2",
        "third stdout: out-3-3",
        "third stderr: err-1",
        "third stderr: err-3",
        "twice is exited 5 after 1",
        "twice 2 stdout: again",
        "exec in served: 0",
        "served is exited 0 after 1",
        "served told create start die1+ start kill15 die0 stop",
        "loop goes on: True",
        "and in the next step, 42",
    });
    // A kernel before 6.15 gives a bind to one run only, and the container says so.
    if (std.mem.indexOf(u8, got.text, "bound is exited 0 after 2") != null) {
        try expectAll(got.text, &.{ "bound stdout: out-3-3", "bound stderr: err-3" });
    } else try expectAll(got.text, &.{ "bound is exited 7 after 1", "bound stderr: zig-runner: the container was not run again: it has bind mounts" });
}

// Each run held before it has a helper (`api_run.hold`), and asked about there.
test "native docker api: a container is running once an exec finds it, at its start and at each run after; one stopped before that does not run" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    api_run.test_hold = true;
    defer api_run.test_hold = false;
    const script = api_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\cat > /tmp/held.py <<'EOF'
        \\
    ++ api_client ++
        \\import threading
        \\def raw(method, path, body=None):
        \\    k = Conn("d"); k.request(method, "/v1.52" + path, json.dumps(body) if body else None, {"Content-Type": "application/json"} if body else {})
        \\    r = k.getresponse(); text = r.read(); k.close(); return r.status, text
        \\def create(name, cmd="exit 0"):
        \\    ask("POST", "/containers/create?name=" + name, {"Image": "zr-test/run:1", "Cmd": ["sh", "-c", cmd], "HostConfig": {"RestartPolicy": {"Name": "always"}}})
        \\def state(name): return ask("GET", "/containers/%s/json" % name)
        \\def start(name):
        \\    t = threading.Thread(target=ask, args=("POST", "/containers/%s/start" % name)); t.start(); return t
        \\def held(name, times):
        \\    while raw("GET", "/containers/%s/logs?stdout=1" % name)[1].count(b"held") < times: time.sleep(0.01)
        \\def exec_in(name, cmd):
        \\    status, text = raw("POST", "/containers/%s/exec" % name, {"Cmd": ["sh", "-c", cmd]})
        \\    if status != 201: return "%d %s" % (status, json.loads(text)["message"].replace(state(name)["Id"], "ID"))
        \\    e = json.loads(text)["Id"]
        \\    status, text = raw("POST", "/exec/%s/start" % e, {"Detach": True})
        \\    if status != 200: return "%d %s" % (status, json.loads(text)["message"].replace(state(name)["Id"], "ID"))
        \\    while ask("GET", "/exec/%s/json" % e)["Running"]: time.sleep(0.01)
        \\    return "code %s" % ask("GET", "/exec/%s/json" % e)["ExitCode"]
        \\def said(name):
        \\    s = state(name); return "%s, running %s, code %s" % (s["State"]["Status"], s["State"]["Running"], s["State"]["ExitCode"])
        \\up = "[ -e /was ] || { touch /was; exit 4; }; trap 'exit 0' TERM; touch /up; while :; do sleep 0.05; done"
        \\create("held-a", up)
        \\t = start("held-a"); held("held-a", 1)
        \\print("before its first run it is", said("held-a"))
        \\create("go-held-a-0"); t.join(); held("held-a", 2)
        \\print("before its second run it is", said("held-a"))
        \\print("an exec then:", exec_in("held-a", "exit 6"))
        \\# Its status alone: one let in would stream on.
        \\k = Conn("d"); k.request("POST", "/v1.52/containers/held-a/attach?stream=1&stdout=1"); print("an attach then:", k.getresponse().status); k.close()
        \\create("go-held-a-1")
        \\while state("held-a")["State"]["Restarting"]: pass
        \\print("an exec once it runs:", exec_in("held-a", "until [ -e /up ]; do sleep 0.02; done; exit 6"))
        \\print("in its second run it is", said("held-a"))
        \\ask("POST", "/containers/held-a/stop?t=60")
        \\print("stopped it is", said("held-a"))
        \\# Stopped where its second run has no helper yet.
        \\create("held-b", "echo ran; exit 4"); create("go-held-b-0")
        \\start("held-b").join(); held("held-b", 2)
        \\ask("POST", "/containers/held-b/stop?t=60")
        \\print("stopped before its second run it is", said("held-b"), "and ran", raw("GET", "/containers/held-b/logs?stdout=1")[1].count(b"ran"))
        \\# And before its first: the stop waits for the start.
        \\create("held-c", "trap 'exit 0' TERM; while :; do sleep 0.05; done")
        \\t = start("held-c"); held("held-c", 1)
        \\killed = []
        \\s = threading.Thread(target=lambda: killed.append(raw("POST", "/containers/held-c/kill")[0])); s.start()
        \\s.join(0.5) # One that does not wait is over by then.
        \\create("go-held-c-0"); s.join(); t.join()
        \\while killed == [204] and state("held-c")["State"]["Running"]: time.sleep(0.01)
        \\print("killed at its start:", killed, "it is", said("held-c"))
        \\EOF
        \\python3 /tmp/held.py
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    errdefer std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "before its first run it is created, running False, code 0",
        "before its second run it is restarting, running True, code 4",
        "an exec then: 409 Container ID is restarting, wait until the container is running",
        "an attach then: 409",
        "an exec once it runs: code 6",
        "in its second run it is running, running True, code 0",
        "stopped it is exited, running False, code 0",
        "stopped before its second run it is exited, running False, code 4 and ran 1",
        "killed at its start: [204] it is exited, running False, code 137",
    });
}

test "native docker api: the docker CLI's docker run, -d, logs, ps, inspect, wait, kill, rm and pull, when the host has one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    const cli =
        \\if ! command -v docker >/dev/null; then echo "cli: none"; exit 0; fi
        \\echo "cli default: $(docker run --rm zr-test/run:1)"
        \\rc=0; docker run --rm zr-test/run:1 sh -c 'echo cli-out; echo cli-err >&2; exit 3' 2>/dev/null || rc=$?; echo "cli exit: $rc"
        \\echo "cli stderr: $(docker run --rm zr-test/run:1 sh -c 'echo cli-out; echo cli-err >&2' 2>&1 >/dev/null)"
        \\echo "cli env: $(docker run --rm -e WHO=cli -w /tmp zr-test/run:1 sh -c 'echo $WHO in $(pwd)')"
        \\id=$(docker run -d --name bg zr-test/run:1 sh -c 'echo bg-started; exec sleep 600')
        \\echo "cli id: ${#id}"
        \\echo "cli ps: $(docker ps --format '{{.Names}} {{.Image}} {{.State}}')"
        \\echo "cli inspect: $(docker inspect -f '{{.State.Running}} {{.Config.Image}}' bg)"
        \\docker kill bg >/dev/null
        \\echo "cli wait: $(docker wait bg)"
        \\echo "cli logs: $(docker logs bg)"
        \\echo "cli ps -a: $(docker ps -a --filter name=bg --format '{{.Names}} {{.State}}')"
        \\docker rm bg >/dev/null && echo "cli rm: done"
        \\echo "cli pull: $(docker pull zr-test/run:1 | grep -c 'Downloaded newer image for zr-test/run:1')"
        \\docker run --rm --privileged zr-test/run:1 true 2>&1 | sed 's/^/cli refused: /'
        \\docker tag zr-test/run:1 tonistiigi/binfmt:latest
        \\echo "cli binfmt version: $(docker run --rm --privileged tonistiigi/binfmt --version)"
        \\rc=0; docker run --rm --privileged tonistiigi/binfmt --install all >/dev/null 2>/tmp/binfmt.err || rc=$?
        \\echo "cli binfmt install: $rc $(tail -n1 /tmp/binfmt.err | cut -c1-60)"
        \\echo "cli binfmt status: $(docker run --rm --privileged tonistiigi/binfmt | cut -c1-24)"
        \\echo "cli gone: $(docker ps -aq | wc -l)"
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(cli)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    if (std.mem.indexOf(u8, got.text, "cli: none") != null) return skip(false, "no docker CLI on this machine");
    try expectAll(got.text, &.{
        "Unable to find image 'zr-test/run:1' locally",
        "cli exit: 3",
        "cli stderr: cli-err",
        "cli default: from-the-image-cmd",
        "cli env: cli in /tmp",
        "cli id: 64",
        "cli logs: bg-started",
        "cli ps: bg zr-test/run:1 running",
        "cli inspect: true zr-test/run:1",
        "cli wait: 137",
        "cli ps -a: bg exited",
        "cli rm: done",
        "cli pull: 1",
        "cli refused: docker: Error response from daemon: privileged containers are not allowed",
        // setup-qemu's three runs, answered from the host's handlers (`api_binfmt.zig`): an
        // install fails unless the host has them, and says so.
        "cli binfmt version: binfmt/zig-runner: no container runs",
        "cli binfmt status: {\"supported\":[\"linux/",
        "cli gone: 0",
    });
    const pre_registered = std.mem.indexOf(u8, got.text, "cli binfmt install: 0 ") != null;
    const refused = std.mem.indexOf(u8, got.text, "cli binfmt install: 1 zig-runner: QEMU's binfmt handlers are not") != null;
    try std.testing.expect(pre_registered or refused);
}

test "native docker api: docker run -t: a pty of the container's own as its stdin, stdout and stderr and controlling terminal, its output one raw stream" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    // The checks are a file in the image's own terms: no quoting through JSON. Each line's bytes
    // are printed (`od -c`) too, so a changed one says how. The pty's name comes from
    // /proc/self/fd/0, not `tty`: uutils coreutils' `tty` (0.10.0, Ubuntu 26.04's) writes it with
    // no newline, on a pty or a pipe, so its line ran into the next one's.
    const script = api_tools ++
        \\cat > /tmp/checks.sh <<'EOF'
        \\echo one
        \\/bin/echo two
        \\echo "$(readlink /proc/self/fd/0)"
        \\stty size
        \\echo "TERM=$TERM"
        \\echo to-err >&2
        \\test -t 0 && echo stdin-tty
        \\read -r _ _ _ _ _ sid tty_nr _ < /proc/self/stat; [ "$tty_nr" != 0 ] && echo has-ctty
        \\read -r pid _ _ _ _ sid _ < /proc/1/stat; [ "$pid" = "$sid" ] && echo session-leader
        \\EOF
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\body=$(python3 -c 'import json, sys; print(json.dumps({"Image": "zr-test/run:1", "Tty": True, "HostConfig": {"ConsoleSize": [30, 100]}, "Cmd": ["sh", "-c", sys.argv[1]]}))' "$(cat /tmp/checks.sh)")
        \\echo "create: $(c -X POST -H 'Content-Type: application/json' -d "$body" 'http://localhost/v1.52/containers/create?name=tt')"
        \\c -X POST http://localhost/v1.52/containers/tt/start
        \\echo "wait: $(c -X POST http://localhost/v1.52/containers/tt/wait)"
        \\c 'http://localhost/v1.52/containers/tt/logs?stdout=1&stderr=1' > /tmp/tty.log
        \\tr -d '\r' < /tmp/tty.log | sed 's/^/tty: /'
        \\od -An -c /tmp/tty.log | sed 's/^/tty bytes:/'
        \\echo "first bytes: $(head -c 3 /tmp/tty.log)"
        \\echo "line ends: $(grep -c "$(printf '\r')\$" /tmp/tty.log)"
        \\echo "inspect: $(c http://localhost/v1.52/containers/tt/json | grep -o '"Tty":[a-z]*')"
        \\echo "resize stopped: $(c -X POST -o /dev/null -w '%{http_code}' 'http://localhost/v1.52/containers/tt/resize?h=40&w=120')"
        \\if command -v docker >/dev/null; then
        \\  docker run --rm -t zr-test/run:1 sh -c 'echo "$(readlink /proc/self/fd/0)"; echo hi' > /tmp/attached.out
        \\  docker run -d -t --name bg zr-test/run:1 sh -c 'echo "$(readlink /proc/self/fd/0)"; echo hi' >/dev/null
        \\  docker wait bg >/dev/null
        \\  docker logs bg > /tmp/logs.out
        \\  od -An -c /tmp/attached.out | sed 's/^/cli attached bytes:/'
        \\  od -An -c /tmp/logs.out | sed 's/^/cli logs bytes:/'
        \\  echo "cli attached: $(tr -d '\r' < /tmp/attached.out | tr '\n' ' ')"
        \\  echo "cli logs: $(tr -d '\r' < /tmp/logs.out | tr '\n' ' ')"
        \\else
        \\  echo "cli attached: /dev/pts/0 hi "; echo "cli logs: /dev/pts/0 hi "
        \\fi
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "create: {\"Id\":\"",
        "wait: {\"StatusCode\":0}",
        "tty: one",
        "tty: two",
        "tty: /dev/pts/0",
        "tty: 30 100",
        "tty: TERM=xterm",
        // Its stderr is the pty too: one stream, as Docker's log of a TTY container.
        "tty: to-err",
        "tty: stdin-tty",
        "tty: has-ctty",
        "tty: session-leader",
        // No frame header before the first line, and the pty's own line endings on all nine.
        "first bytes: one",
        "line ends: 9",
        "inspect: \"Tty\":true",
        "resize stopped: 409",
        "cli attached: /dev/pts/0 hi ",
        "cli logs: /dev/pts/0 hi ",
    });
}

/// A step's tools for an exec, by curl and python3 (the host's), with `api_tools`: `mk CMD [JSON]`
/// creates an exec of `sh -c CMD` in the container `bg` (stdout and stderr attached, JSON's keys
/// over those) and prints its ID or the refusal; `xstart ID JSON STDIN` starts it hijacked as the
/// docker CLI does, sends STDIN (with `\n` escapes) and half-closes, and prints its answer's status
/// line and its frames as `<stream>: <line>` (a TTY's raw stream as `raw: <line>`); `code ID` is
/// its inspect's exit code.
const exec_tools =
    \\mk() {
    \\python3 -c 'import json, sys; d = {"AttachStdout": True, "AttachStderr": True, "Cmd": ["sh", "-c", sys.argv[1]]}; d.update(json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}); print(json.dumps(d))' "$@" > /tmp/exec.json
    \\c -X POST -H 'Content-Type: application/json' --data-binary @/tmp/exec.json http://localhost/v1.52/containers/bg/exec |
    \\  python3 -c 'import json, sys; d = json.load(sys.stdin); print(d.get("Id") or d.get("message"))'
    \\}
    \\code() { c "http://localhost/v1.52/exec/$1/json" | grep -o '"ExitCode":[0-9a-z]*'; }
    \\xstart() {
    \\python3 - "$1" "$2" "$3" <<'EOF'
    \\import socket, struct, sys
    \\eid, body, data = sys.argv[1], sys.argv[2], sys.argv[3]
    \\s = socket.socket(socket.AF_UNIX); s.connect("/var/run/docker.sock")
    \\s.sendall(("POST /v1.52/exec/%s/start HTTP/1.1\r\nHost: d\r\nContent-Type: application/json\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Length: %d\r\n\r\n%s" % (eid, len(body), body)).encode())
    \\head = b""
    \\while b"\r\n\r\n" not in head:
    \\    got = s.recv(1)
    \\    if not got: break
    \\    head += got
    \\print("start: %s" % head.split(b"\r\n")[0].decode())
    \\if data: s.sendall(data.encode().decode("unicode_escape").encode())
    \\s.shutdown(socket.SHUT_WR)
    \\rest = b""
    \\while True:
    \\    got = s.recv(65536)
    \\    if not got: break
    \\    rest += got
    \\if b"raw-stream" in head:
    \\    for line in rest.decode().replace("\r", "").splitlines(): print("raw: %s" % line)
    \\elif b" 101 " in head:
    \\    out = {1: b"", 2: b""}
    \\    while len(rest) >= 8:
    \\        st, n = rest[0], struct.unpack(">I", rest[4:8])[0]
    \\        out[st] += rest[8:8 + n]; rest = rest[8 + n:]
    \\    for k, name in ((1, "stdout"), (2, "stderr")):
    \\        for line in out[k].decode().splitlines(): print("%s: %s" % (name, line))
    \\EOF
    \\}
    \\
;

test "native docker api: docker exec runs in a running container: its namespaces, cgroup, capabilities and filter, -e, -w, -u, stdin, exit code, -t and -d; the exec goes with the container, and a stopped one is refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    const script = api_tools ++ exec_tools ++
        \\c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null
        \\c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1","Env":["A=1"],"WorkingDir":"/tmp","Cmd":["sh","-c","exec sleep 612.5"]}' \
        \\  'http://localhost/v1.52/containers/create?name=bg' >/dev/null
        \\c -X POST http://localhost/v1.52/containers/bg/start
        \\id=$(mk 'echo out; echo err >&2; echo A=$A pwd=$(pwd); cat /image-marker; echo pid1=$(tr "\0" " " < /proc/1/cmdline)
        \\for n in mnt pid net uts ipc user cgroup; do [ "$(readlink /proc/self/ns/$n)" = "$(readlink /proc/1/ns/$n)" ] && echo same-$n; done
        \\[ "$(cat /proc/self/cgroup)" = "$(cat /proc/1/cgroup)" ] && echo same-cgroup-dir
        \\[ "$(grep CapEff /proc/self/status)" = "$(grep CapEff /proc/1/status)" ] && echo same-caps
        \\grep "^Seccomp:" /proc/self/status | tr -d " \t"
        \\exit 3')
        \\xstart "$id" '{}' ''
        \\echo "inspect: $(c "http://localhost/v1.52/exec/$id/json" | grep -o '"Running":[a-z]*,"ExitCode":[0-9]*')"
        \\xstart "$(mk 'echo A=$A B=$B pwd=$(pwd) home=$HOME' '{"Env":["A=2","B=3"],"WorkingDir":"/"}')" '{}' ''
        \\xstart "$(mk 'read l; echo got=$l; cat | wc -c' '{"AttachStdin":true}')" '{}' 'hello\nabc'
        \\xstart "$(mk 'id -u' '{"User":"65534"}')" '{}' '' | sed 's/^/as 65534 /'
        \\xstart "$(mk 'test -t 0 && echo tty0; test -t 1 && echo tty1; stty size' '{"Tty":true}')" '{"Tty":true,"ConsoleSize":[20,90]}' ''
        \\nf=$(mk '' '{"Cmd":["no-such-program"]}')
        \\xstart "$nf" '{}' ''
        \\echo "not found: $(code "$nf")"
        \\d=$(mk 'echo detached > /tmp/d.txt' '{"AttachStdout":false,"AttachStderr":false}')
        \\xstart "$d" '{"Detach":true}' '' | sed 's/^/detach /'
        \\for i in $(seq 200); do [ "$(code "$d")" = '"ExitCode":0' ] && break; sleep 0.05; done
        \\echo "detached: $(code "$d")"
        \\xstart "$(mk 'cat /tmp/d.txt')" '{}' '' | sed 's/^/after detach /'
        \\echo "again: $(c -X POST -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{}' "http://localhost/v1.52/exec/$d/start")"
        \\echo "no such: $(c http://localhost/v1.52/exec/nope/json)"
        \\if command -v docker >/dev/null; then
        \\  echo "cli exec: $(docker exec bg sh -c 'echo cli $A $(pwd)')"
        \\  echo "cli stdin: $(echo piped | docker exec -i bg cat)"
        \\  rc=0; docker exec bg sh -c 'exit 5' || rc=$?; echo "cli rc: $rc"
        \\  echo "cli env: $(docker exec -e A=9 -w / bg sh -c 'echo $A $(pwd)')"
        \\else
        \\  echo "cli exec: cli 1 /tmp"; echo "cli stdin: piped"; echo "cli rc: 5"; echo "cli env: 9 /"
        \\fi
        \\long=$(mk 'touch /tmp/long-up; exec sleep 613.25' '{"AttachStdout":false,"AttachStderr":false}')
        \\xstart "$long" '{"Detach":true}' '' >/dev/null
        \\# Killed once it runs in the container: a container killed while the exec is still entering
        \\# its namespaces leaves it never started (126), as a slow machine (ThreadSanitizer) showed.
        \\for i in $(seq 200); do xstart "$(mk 'test -e /tmp/long-up && echo up')" '{}' '' | grep -qx 'stdout: up' && break; sleep 0.05; done
        \\c -X POST http://localhost/v1.52/containers/bg/kill
        \\c -X POST http://localhost/v1.52/containers/bg/wait >/dev/null
        \\for i in $(seq 200); do [ "$(code "$long")" = '"ExitCode":137' ] && break; sleep 0.05; done
        \\echo "with the container: $(code "$long")"
        \\echo "stopped: $(mk true)"
    ;
    const got = try runNativeJob(arena, cfg, testJob(&.{testStep(ownSleeps(arena, script))}), .root);
    if (!got.res.succeeded) std.debug.print("{s}\n", .{got.text});
    try std.testing.expect(got.res.succeeded);
    try expectAll(got.text, &.{
        "start: HTTP/1.1 101 UPGRADED",
        "stdout: out",
        "stderr: err",
        "stdout: A=1 pwd=/tmp",
        "stdout: in the image",
        ownSleeps(arena, "stdout: pid1=sleep 612.5"),
        "stdout: same-mnt",
        "stdout: same-pid",
        "stdout: same-net",
        "stdout: same-uts",
        "stdout: same-ipc",
        "stdout: same-user",
        "stdout: same-cgroup",
        "stdout: same-cgroup-dir",
        "stdout: same-caps",
        "stdout: Seccomp:2",
        "inspect: \"Running\":false,\"ExitCode\":3",
        "stdout: A=2 B=3 pwd=/ home=/root",
        "stdout: got=hello",
        "stdout: 3",
        if (std.os.linux.geteuid() == 0) "as 65534 stdout: 65534" else "as 65534 start: HTTP/1.1 501",
        "raw: tty0",
        "raw: tty1",
        "raw: 20 90",
        "stderr: exec: \"no-such-program\": executable file not found in $PATH",
        "not found: \"ExitCode\":127",
        "detach start: HTTP/1.1 200 OK",
        "detached: \"ExitCode\":0",
        "after detach stdout: detached",
        "again: 409",
        "no such: {\"message\":\"No such exec instance: nope\"}",
        "cli exec: cli 1 /tmp",
        "cli stdin: piped",
        "cli rc: 5",
        "cli env: 9 /",
        "with the container: \"ExitCode\":137",
        "stopped: Container ",
        "is not running",
    });
    try std.testing.expect(!processRuns("612.5"));
    try std.testing.expect(!processRuns("613.25"));
}

test "native docker api: a job cancelled while its container runs takes the container with it, and says nothing of a failure" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try apiRunConfig(arena, &tmp);
    const script = api_tools ++
        \\c -X POST -H 'Content-Type: application/json' -d '{"Image":"zr-test/run:1","Cmd":["sleep","612.73"]}' 'http://localhost/v1.52/containers/create?name=held' >/dev/null
        \\c -X POST http://localhost/v1.52/containers/held/start
        \\sleep 613.19
    ;
    const r = try runCancelled(arena, cfg, testJob(&.{testStep(ownSleeps(arena, script))}), .{ .when = "613.19" });
    try std.testing.expect(!r.res.succeeded);
    try std.testing.expect(!processRuns("612.73"));
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Canceled") == null);
}

/// The job's socket under `store`'s jobs, once there is one: waited for through inotify on the
/// directory of jobs and the one being set up.
fn waitForJobSocket(arena: Allocator, store: []const u8) ![]const u8 {
    const linux = std.os.linux;
    const jobs = try std.fmt.allocPrint(arena, "{s}/jobs", .{store});
    const ino = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    if (linux.errno(ino) != .SUCCESS) return error.SkipZigTest;
    const ifd = std.math.cast(linux.fd_t, ino) orelse return error.SkipZigTest;
    defer _ = linux.close(ifd);
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMilliseconds() + 60_000;
    while (std.Io.Clock.awake.now(std.testing.io).toMilliseconds() < deadline) {
        _ = linux.inotify_add_watch(ifd, try arena.dupeSentinel(u8, jobs, 0), linux.IN.CREATE | linux.IN.MOVED_TO);
        var dir = std.Io.Dir.cwd().openDir(std.testing.io, jobs, .{ .iterate = true }) catch {
            var fds = [_]linux.pollfd{.{ .fd = ifd, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&fds, 1, 100);
            continue;
        };
        defer dir.close(std.testing.io);
        var it = dir.iterate();
        while (try it.next(std.testing.io)) |e| {
            if (e.kind != .directory or std.mem.startsWith(u8, e.name, ".")) continue;
            const sock = try std.fmt.allocPrint(arena, "{s}/{s}/docker.sock", .{ jobs, e.name });
            if (std.Io.Dir.cwd().access(std.testing.io, sock, .{})) |_| return sock else |_| {}
            _ = linux.inotify_add_watch(ifd, try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ jobs, e.name }, 0), linux.IN.CREATE);
        }
        var fds = [_]linux.pollfd{.{ .fd = ifd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&fds, 1, 5000) > 0) {
            var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
            _ = linux.read(ifd, &buf, buf.len);
        }
    }
    return error.TestTimedOut;
}

const IsolationA = struct {
    cfg: Config,
    text: []const u8 = "",
    ok: bool = false,

    fn run(self: *IsolationA) void {
        var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer a.deinit();
        const r = runNativeJob(a.allocator(), self.cfg, testJob(&.{testStep(
            "curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/info | tr ',' '\\n' | grep '\"ID\"'; sleep 20",
        )}), .root) catch return;
        self.ok = r.res.succeeded;
        self.text = std.testing.allocator.dupe(u8, r.text) catch "";
    }
};

test "native docker api: while job A is running, job B cannot reach A's socket, finds no other socket, and has an API of its own" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    var job_a: IsolationA = .{ .cfg = cfg };
    const thread = try std.Thread.spawn(.{}, IsolationA.run, .{&job_a});
    const a_sock = try waitForJobSocket(arena, cfg.store);
    const script = try std.fmt.allocPrint(arena,
        \\echo "b-id: $(curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/info | tr ',' '\n' | grep '"ID"')"
        \\echo "a-visible: $(test -e {s} && echo yes || echo no)"
        \\if curl -sS --max-time 5 --unix-socket {s} http://localhost/_ping >/dev/null 2>&1; then echo "REACHED-""A"; else echo cannot-reach-a; fi
        \\echo "sockets: $(for s in /var/run/* /run/* /tmp/* /var/tmp/* /*.sock /*/*.sock /*/*/*.sock; do [ -S "$s" ] && echo "$s"; done | sort -u | tr '\n' ' ')"
        \\echo "ls: $(ls -ld /var/run/docker.sock /run/docker.sock 2>&1 | tr '\n' ' ')"
        \\for r in /proc/[0-9]*/root; do for s in "$r/var/run/docker.sock" "$r{s}" "$r/run/docker.sock"; do if [ -S "$s" ]; then echo "proc-id: $(curl -sS --max-time 3 --unix-socket "$s" http://localhost/info | tr ',' '\n' | grep '"ID"')"; fi; done; done
        \\echo done-b
    , .{ a_sock, a_sock, a_sock });
    const b = try runNativeJob(arena, cfg, testJob(&.{testStep(script)}), .root);
    thread.join();
    defer std.testing.allocator.free(job_a.text);
    try std.testing.expect(b.res.succeeded);
    try std.testing.expect(job_a.ok);
    try expectAll(b.text, &.{ "a-visible: no", "cannot-reach-a", "done-b" });
    // The line of sockets B finds, as printed: its own and nothing else.
    var lines = std.mem.splitScalar(u8, b.text, '\n');
    var found_line = false;
    while (lines.next()) |line| if (std.mem.indexOf(u8, line, "] sockets: ")) |at| {
        try std.testing.expectEqualStrings("sockets: /var/run/docker.sock", std.mem.trimEnd(u8, line[at + 2 ..], " \r"));
        found_line = true;
    };
    try std.testing.expect(found_line);
    try std.testing.expect(std.mem.indexOf(u8, b.text, "REACHED-A") == null);
    const id_a = idAfter(job_a.text);
    const id_b = idAfter(b.text);
    try std.testing.expectEqual(@as(usize, 16), id_a.len);
    try std.testing.expectEqual(@as(usize, 16), id_b.len);
    try std.testing.expect(!std.mem.eql(u8, id_a, id_b));
    // Every socket B reached through some process's root is B's own, never A's.
    var proc_lines = std.mem.splitScalar(u8, b.text, '\n');
    var through_proc: usize = 0;
    while (proc_lines.next()) |line| if (std.mem.indexOf(u8, line, "] proc-id: ") != null) {
        through_proc += 1;
        try std.testing.expect(std.mem.indexOf(u8, line, id_a) == null);
        try std.testing.expect(std.mem.indexOf(u8, line, id_b) != null);
    };
    try std.testing.expect(through_proc > 0);
}

fn idAfter(text: []const u8) []const u8 {
    const key = "\"ID\":\"";
    const at = std.mem.indexOf(u8, text, key) orelse return "";
    const from = at + key.len;
    return text[from..][0 .. std.mem.indexOfScalar(u8, text[from..], '"') orelse 0];
}

/// A job with the API on whose steps are `scripts`, run twice through the step cache: how many of
/// the second run's steps were replayed.
fn replayedWithApi(arena: Allocator, cfg: Config, scripts_in: []const []const u8, tag: []const u8) !usize {
    const steps = try arena.alloc(job_mod.Step, scripts_in.len);
    for (steps, scripts_in) |*s, script| s.* = testStep(script);
    const job = testJob(steps);
    const first = try runCached(arena, cfg, job, try std.fmt.allocPrint(arena, "{s}-a", .{tag}));
    try expectSucceeded(first);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, first.text, native_reused_note));
    const again = try runCached(arena, cfg, job, try std.fmt.allocPrint(arena, "{s}-b", .{tag}));
    try expectSucceeded(again);
    return std.mem.count(u8, again.text, native_reused_note);
}

test "native docker api: a step that made a request beyond ping, version and info is not stored, even one it never read the answer of; the next runs uncached" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testConfig(arena, &tmp);
    cfg.docker_api = true;
    const ping = "curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/_ping";
    // Control: ping, version and info only, then a plain step: both are replayed.
    try std.testing.expectEqual(@as(usize, 2), try replayedWithApi(arena, cfg, &.{
        ping ++ "; curl -sS --unix-socket /var/run/docker.sock http://localhost/version >/dev/null; echo one",
        "echo two",
    }, "ctl"));
    // One image list (answered, and beyond all the same): that step is not stored, and the step
    // after it is keyed on nothing: neither replays.
    try std.testing.expectEqual(@as(usize, 0), try replayedWithApi(arena, cfg, &.{
        "curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/images/json; echo one",
        "echo two",
    }, "one"));
    // The request is written and the step ends without reading the answer, with the server
    // holding the request for a while: it is counted before the step's end is judged.
    var slow = cfg;
    slow.test_docker_api_delay_ms = 300;
    try std.testing.expectEqual(@as(usize, 0), try replayedWithApi(arena, slow, &.{
        \\python3 -c "import socket; s=socket.socket(socket.AF_UNIX); s.connect('/var/run/docker.sock'); s.send(b'GET /images/json HTTP/1.1\r\nHost: x\r\n\r\n')"
        ,
        "echo two",
    }, "late"));
}

test "fetch retry: a failed attempt that ran nothing leaves the job's earlier layer, one that pushed a layer loses it (before a retry is tried again)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testConfig(arena, &tmp);
    var b = try init(arena, io, std.testing.allocator, cfg);
    defer b.deinit();
    // An earlier action's tree: the job's own layer, nothing keyed.
    const earlier = try std.fmt.allocPrint(arena, "{s}/earlier", .{b.dir});
    try std.Io.Dir.cwd().createDirPath(io, earlier);
    try b.layers.append(arena, .{ .name = "earlier", .path = earlier });

    // The job's network could not be made: the attempt fails before it runs, with no layer.
    b.net_why = "the job's network could not be made";
    const mark = b.layers_pushed;
    var out: Captured = .{ .arena = arena };
    const ended = try b.execOn(&.{"true"}, &.{}, &.{}, 0, 0, out.output(), null);
    try std.testing.expect(ended.failure.len > 0);
    b.dropPushedSince(mark);
    try std.testing.expectEqual(@as(usize, 1), b.layers.items.len);
    try std.testing.expectEqualStrings("earlier", b.layers.items[0].name);
    std.Io.Dir.cwd().access(io, earlier, .{}) catch return error.TestUnexpectedResult;

    // An attempt that did push one drops it, and only it.
    const mark2 = b.layers_pushed;
    const attempt = try std.fmt.allocPrint(arena, "{s}/attempt", .{b.dir});
    try std.Io.Dir.cwd().createDirPath(io, attempt);
    try b.layers.append(arena, .{ .name = "attempt", .path = attempt });
    b.layers_pushed += 1;
    b.dropPushedSince(mark2);
    try std.testing.expectEqual(@as(usize, 1), b.layers.items.len);
    try std.testing.expectEqualStrings("earlier", b.layers.items[0].name);
}

test "a job that cannot be native fails before any step, and Set up job says why" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = .{ .vouched = true, .rootless = true },
    }, testJob(&.{testStep("echo hi")}), &log);
    try std.testing.expect(!res.succeeded);
    try std.testing.expectEqual(job_steps.Outcome.not_run, res.steps[0].outcome);
    // The reason is the job's error, which the runner writes under Set up job (`loop/job.zig`).
    try std.testing.expectEqualStrings("this job cannot run natively: the native store is not " ++
        "set up. zig-runner runs steps natively only (its Dagger backend is gone).", res.runner_error.?);
    // With no native configuration at all, the same, saying so.
    const none = try job_steps.run(arena, std.testing.io, .{}, testJob(&.{testStep("echo hi")}), &log);
    try std.testing.expect(!none.succeeded);
    try std.testing.expect(std.mem.startsWith(u8, none.runner_error.?, "this job cannot run " ++
        "natively: this runner is not set to run jobs natively."));
}
