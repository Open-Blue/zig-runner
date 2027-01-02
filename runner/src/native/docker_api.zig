//! A Docker-compatible API for one native job (issue #448): a unix socket in the job's directory,
//! bound into every step at `/var/run/docker.sock`, and a thread of the runner that answers on it.
//!
//! What it answers is `endpoints`, the one table of them: the router serves a request only through
//! the entry it matches, and the "Set up job" note is made from it:
//!
//! - `/_ping`, `/version` and `/info`, so that a step's `docker` CLI finds a server;
//! - `docker build` with the classic builder (`Config.builder`, through `serveBuild`), and the
//!   job's own images (`docker_images.zig`);
//! - `docker run` and the job's own containers (`docker_containers.zig`), each a sandbox of the
//!   job's started by `Config.runner` (`api_run.zig`), whose create checks every option
//!   (`parseCreate`: carried out or refused by name, never ignored), and whose attach, wait and
//!   logs take over the connection (`serveAttach`, `serveWait`, `serveLogs`);
//! - `docker push` (`oci/push.zig`, through `Runner.pushFn` and `servePush`);
//! - networks and volumes (`api_networks.zig`, `api_volumes.zig`);
//! - BuildKit's API (`buildkit.zig`), for `docker buildx build` and docker/build-push-action with
//!   the `docker` driver: `/grpc` and `/session`, each upgraded to h2c (BuildKit's Control and
//!   gateway; the CLI's session, its files and credentials);
//! - the builder of buildx's `docker-container` driver, stood in for (`api_buildx.zig`), so that
//!   docker/setup-buildx-action's default builder works with no container run: the entries it
//!   shares with the job's own images and containers answer for its pull of moby/buildkit, its GPU
//!   probe and its `buildx_buildkit_*` container first (`standIn`), and its execs and state volume
//!   have entries of their own, as has `docker load` of what its `--load` sends (`serveLoad`: an
//!   image of this job's builds, named).
//!
//! Everything else is 501 `{"message":"not supported by zig-runner yet: <METHOD> <path>"}`;
//! `/build?version=2` gets the hint of what is served instead.
//!
//! An optional `/v1.NN` prefix is stripped (1.24 to 1.52 are served; others get Docker's own 400).
//!
//! The server never hangs and never trusts the client: a connection is one thread (at most
//! `Limits.max_connections` at a time, the next is told 503), every wait is a `poll` with a
//! deadline (a request's head must arrive within `header_ms` of its first byte, a kept connection
//! may idle `idle_ms`, a write may take `write_ms`, except a stream's, which waits for its reader:
//! `sendStream`), a request head is at most `header_bytes`, a malformed one gets 400 and a closed
//! connection, and the body of a request is never held: it is read and dropped (up to
//! `drain_bytes` or `drain_ms`) after the answer, which closes the connection. `stop` wakes every
//! thread through one eventfd and joins them all.
//!
//! The socket is made `0666`: a step's user is another one of the host's (a user namespace's), and
//! what protects it is that only the job's own steps have it in their root, and the job's
//! directory (`Store.secure`) is not the host's to walk.

const std = @import("std");
const logfmt = @import("../logfmt.zig");
const json_text = @import("../json_text.zig");
const builtin = @import("builtin");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;
const docker_images = @import("docker_images.zig");
const dockerfile_mod = @import("dockerfile.zig");
const docker_containers = @import("docker_containers.zig");
const timefmt = @import("../timefmt.zig");
const oci_layer = @import("oci/layer.zig");
const registry = @import("oci/registry.zig");
const buildkit = @import("buildkit.zig");
const api_buildx = @import("api_buildx.zig");
const api_binfmt = @import("api_binfmt.zig");
const api_networks = @import("api_networks.zig");
const api_volumes = @import("api_volumes.zig");
const api_health = @import("api_health.zig");
const api_events = @import("api_events.zig");
const stepbind = @import("stepbind.zig");
const container_exec = @import("container_exec.zig");
const devices = @import("devices.zig");
const oci_push = @import("oci/push.zig");
const h2 = @import("../h2.zig");
const Sha256 = @import("../sha256.zig").Sha256;

/// The newest API version served, answered as `API-Version`.
pub const api_version = "1.52";
/// The oldest one a request's `/vX.Y` prefix may name, as Docker 29's daemon accepts.
const min_api_version = "1.24";
const newest_minor = 52;
const oldest_minor = 24;

/// Where the socket is bound inside every step.
pub const socket_at = "/var/run/docker.sock";
/// What the job's steps get in their environment (a workflow's own `env:` wins).
pub const env_host = "unix://" ++ socket_at;

const buildkit_hint = "not supported by zig-runner yet: BuildKit's builds as POST /build?version=2; " ++
    "docker buildx build (and docker build, which runs it) is served through /grpc and /session";
/// What a `docker-container` driver's builder container is told of a request not stood in for.
const builder_container_hint = "buildx's builder container (its docker-container driver, " ++
    "moby/buildkit), which zig-runner stands in for: its BuildKit is the runner's own";
const build_stage_1b = "not supported by zig-runner yet (stage 1b)";

pub const Limits = struct {
    /// The most bytes of a request's line and headers.
    header_bytes: usize = 16 * 1024,
    /// The longest target (path and query) of a request line.
    target_bytes: usize = 4096,
    /// From a request's first byte to the end of its head.
    header_ms: u32 = 10_000,
    /// A connection kept open between requests.
    idle_ms: u32 = 15_000,
    /// One write of an answer, every wait in it together. Not of a stream (`sendStream`).
    write_ms: u32 = 10_000,
    /// What of a request's body is read and dropped after the answer, and how long that may take.
    drain_bytes: usize = 8 * 1024 * 1024,
    drain_ms: u32 = 2_000,
    /// Requests answered on one connection.
    max_requests: u32 = 1000,
    /// A `docker run` holds three at once (its attach, its wait, and its other requests), and a
    /// `docker logs -f` one for as long as it follows.
    max_connections: usize = 32,
    /// Requests a second the job's API answers, and how many it takes in a burst: a request that
    /// finds none left is 429. The server's work is the runner's, outside the job's CPU limit.
    rate_per_s: u32 = 100,
    burst: u32 = 200,
    /// What a request over the budget waits before it is answered 429 and the connection closed.
    deny_delay_ms: u32 = 100,
    /// How long `settle` waits for the connections to take in what they were sent.
    settle_ms: u32 = 2000,
    /// A build's context: the most bytes its body and its unpacked files may be, the most entries,
    /// and the longest its body may go without a byte.
    context_bytes: u64 = 2 << 30,
    context_entries: u64 = 500_000,
    body_idle_ms: u32 = 30_000,
};

/// A build's arguments, as `POST /build` gives them.
pub const BuildRequest = struct {
    /// The context, unpacked: a directory of the runner's, removed after the build.
    context: []const u8,
    /// The Dockerfile's path in the context.
    dockerfile: []const u8,
    /// `--build-arg`s with a value (one the CLI found unset is left out, as Docker leaves it).
    args: []const Arg,
    /// `--target`: the stage the image is; "" for the last.
    target: []const u8,
    /// `--no-cache`: every step made anew.
    no_cache: bool,
    /// `--label`s, over the Dockerfile's.
    labels: []const Arg = &.{},
    /// The Dockerfile, when it came apart from the context (a BuildKit session's); `dockerfile` is
    /// then only its name, and the context came without what its ignore files leave out.
    dockerfile_text: ?[]const u8 = null,
    /// Set to what the builder planned, in the request's allocator, when the build gets as far
    /// as a plan: for a provenance's `mode=max` (`buildkit.zig`). Null for none wanted.
    plan: ?*[]const BuildStage = null,
    /// The client's registry credentials for the images the build pulls (a BuildKit session's
    /// `Auth`); null, and they are pulled anonymously. Never logged, and never in a key, an image
    /// or its provenance.
    auth: ?*registry.CredentialSource = null,
    /// Where its RUNs' secrets come from (`RUN --mount=type=secret`): a BuildKit session's
    /// client (`buildkit.zig`). Null for the classic `POST /build`, which has none to give.
    secrets: ?*dockerfile_mod.Secrets = null,
    /// Set to the secrets its RUNs mount, by id, in the request's allocator, when the build gets
    /// as far as a plan: what a provenance lists of them (`dockerfile.secretsOf`). Null for none
    /// wanted.
    secret_uses: ?*[]const dockerfile_mod.SecretUse = null,

    pub const Arg = struct { name: []const u8, value: []const u8 };
};

/// A stage of a build the image needs, as the native builder planned it (`dockerfile.Plan`): what
/// it starts from and its steps that make a layer. The runner's own terms: no BuildKit LLB.
pub const BuildStage = struct {
    /// Its place among the Dockerfile's stages, from 0, and its name after `AS` ("" for none).
    index: usize,
    name: []const u8,
    base: Base,
    steps: []const BuildStep,

    pub const Base = union(enum) {
        /// An image, by the reference the `FROM` gave (its digest is in the materials).
        image: []const u8,
        /// An earlier stage's result, by its index.
        stage: u32,
        scratch,
    };
};

/// A step that makes a layer: a `RUN`, a `COPY` or `ADD`, or a `WORKDIR`'s directory. A step that
/// only changes the config (`ENV`, `LABEL`, `CMD`, ...) has no layer and is not one.
pub const BuildStep = struct {
    /// Its line in the Dockerfile.
    line: u32,
    /// The key its layer is stored under (`dockerfile.stepKey`): a digest of the key before it,
    /// the instruction as evaluated and what it reads (the files a `COPY` takes, the env a `RUN`
    /// sees). The same key is the same layer.
    key: []const u8,
    op: Op,

    pub const Op = union(enum) {
        run: struct {
            args: []const []const u8,
            /// `NAME=value`: the image's env, then the build arguments in effect.
            env: []const []const u8,
            workdir: []const u8,
            user: []const u8,
            /// Where `--mount=type=cache` caches were bound: never part of the layer.
            cache_targets: []const []const u8,
        },
        copy: struct {
            from: From,
            sources: []const Source,
            dest: []const u8,
            chown: []const u8,
            chmod: ?u32,
            /// An `ADD` that unpacks a tar.
            unpack: bool,
        },
        workdir: struct { path: []const u8, user: []const u8 },
    };

    /// Where a `COPY` takes its files from: the context, an earlier stage by its index, or an
    /// image (`COPY --from=<image>`, which is among the materials).
    pub const From = union(enum) { context, stage: u32, image };

    pub const Source = union(enum) {
        path: []const u8,
        /// A heredoc's file, by its name.
        heredoc: []const u8,
        url: []const u8,
    };
};

/// Where a build says how it goes: each text is one of Docker's `{"stream": ...}` messages (the
/// native builder's are each RUN it runs, `RUN <script>`, and its output; a layer taken from the
/// store says nothing), shown by the CLI as it comes.
pub const Progress = struct {
    ptr: *anyopaque,
    sayFn: *const fn (ptr: *anyopaque, text: []const u8) void,

    pub fn say(p: Progress, text: []const u8) void {
        p.sayFn(p.ptr, text);
    }
};

pub const Built = union(enum) {
    image: docker_images.Image,
    /// Why not, shown to the CLI as the build's error.
    failed: []const u8,
};

/// What builds an image for `POST /build`, on the connection's thread: `Backend`'s, over the
/// native builder (`docker_action.zig`); a fake in the tests.
pub const Builder = struct {
    ptr: *anyopaque,
    buildFn: *const fn (ptr: *anyopaque, a: Allocator, req: BuildRequest, progress: Progress) anyerror!Built,
    /// Set when the job waits for what runs to return: its progress waits for no reader then.
    stopping: ?*const std.atomic.Value(bool) = null,
};

/// Registry credentials from `X-Registry-Auth` (`docker login`'s, for a pull).
pub const Auth = struct { username: []const u8, password: []const u8 };

/// What `POST /images/{name}/push` hands the runner (`Runner.pushFn`): one tag of the job's.
pub const PushRequest = struct {
    /// The image, which the index keeps for as long as the job (`docker_images.Index`).
    image: *const docker_images.Image,
    /// Where it goes: `registry/repository:tag`, as `docker_images.normalize` writes it.
    target: []const u8,
    /// From `X-Registry-Auth` (`registry.parseRegistryAuth`); null for an anonymous push. Never
    /// logged, and never in a message.
    creds: ?registry.Credentials,
    /// Told of each blob, and said to the client as Docker's push progress.
    progress: registry.Progress,
};

/// What `POST /auth` hands the runner (`Runner.loginFn`). Its credentials are never logged, and
/// never in a message.
pub const LoginRequest = struct { server: registry.Ref, creds: registry.Credentials };

/// Each but `ok` says why, for the client.
pub const Login = union(enum) { ok, refused: []const u8, unsupported: []const u8, failed: []const u8 };

pub const Pushed = union(enum) {
    pushed: registry.Pushed,
    /// Why not, shown to the CLI as the push's error.
    failed: []const u8,
};

/// What BuildKit's `oci` and `docker` exporters hand the runner (`Runner.layoutFn`): the image
/// the build made, as the tar `docker buildx build --load` hands `docker load`.
pub const LayoutRequest = struct {
    image: *const docker_images.Image,
    /// Its names, `registry/repository:tag`, said in the layout.
    names: []const []const u8,
    /// Docker's `manifest.json` too (the `docker` exporter's).
    docker: bool,
};

pub const Laid = union(enum) {
    /// Its blobs held in the image store until its `deinit`.
    laid: oci_push.Layout,
    failed: []const u8,
};

/// What starts the job's containers, pulls their images and pushes the job's images
/// (`POST /containers/{id}/start`, `POST /images/create`, `POST /images/{name}/push`), on the
/// connection's thread: `Backend`'s, over the job's sandboxes and the image store
/// (`api_run.zig`); a fake in the tests.
pub const Runner = struct {
    ptr: *anyopaque,
    /// As the `Builder`'s.
    stopping: ?*const std.atomic.Value(bool) = null,
    /// The image `ref` fetched (its progress said on `progress`): the image to index as the
    /// job's, or why not.
    pullFn: *const fn (ptr: *anyopaque, a: Allocator, ref: []const u8, auth: ?Auth, progress: Progress) anyerror!Built,
    /// Starts `c`, whose start `table.beginStart` let go ahead. Null once it runs: the runner then
    /// has called `table.started` with its `Control`, writes its output (`table.output`) and calls
    /// `table.finish` when it ends. Otherwise why it could not start, and the caller says so.
    startFn: *const fn (ptr: *anyopaque, a: Allocator, table: *docker_containers.Table, c: *docker_containers.Container) anyerror!?[]const u8,
    /// Pushes `req.image` to `req.target` (`oci/push.zig`): its manifest's digest and size, or why
    /// not. A cancel is returned as the error it is.
    pushFn: *const fn (ptr: *anyopaque, a: Allocator, req: PushRequest) anyerror!Pushed,
    /// Whether the registry takes the credentials (`docker login`).
    loginFn: *const fn (ptr: *anyopaque, a: Allocator, req: LoginRequest) anyerror!Login,
    /// `req.image` as an OCI image layout (`oci/push.zig`), or why not.
    layoutFn: *const fn (ptr: *anyopaque, a: Allocator, req: LayoutRequest) anyerror!Laid,
    /// A bind mount's source as `caller` of the job sees it (the API socket's peer, the step
    /// that asked): a detached mount for the container (`stepbind.clone`), the caller's to close,
    /// or Docker's refusal. Null: bind mounts are 501.
    bindFn: ?*const fn (ptr: *anyopaque, a: Allocator, caller: stepbind.Caller, bind: docker_containers.Bind) anyerror!stepbind.Clone = null,
};

pub const Config = struct {
    /// The job's id (its directory's name), `ID` in `/info` and what tells two jobs' APIs apart.
    job: []const u8,
    /// The job's own hostname (`--hostname`), `Name` in `/info`; "" for a neutral one.
    hostname: []const u8 = "",
    /// The runner's version, as `--version` prints it.
    version: []const u8,
    limits: Limits = .{},
    /// Where a build's context is received and unpacked: the job's directory.
    scratch: []const u8 = "",
    /// The kernel's binfmt handlers, read (never written) to answer setup-qemu's
    /// `tonistiigi/binfmt` (`api_binfmt.zig`); a directory of fakes in the tests.
    binfmt_dir: []const u8 = api_binfmt.host_dir,
    /// What builds `POST /build`'s images; null, and a build is 501.
    builder: ?Builder = null,
    /// What starts the containers, pulls images and pushes them; null, and a start, a pull or a
    /// push is 501.
    runner: ?Runner = null,
    /// Tests only: how long a request waits before it is routed and counted, so that a test can
    /// end a step with its request still unread (`settle`).
    test_route_delay_ms: u32 = 0,
};

/// What a job did with its API, said once when the job ends (`Server.stop`).
pub const Stats = struct {
    connections: u32 = 0,
    requests: u32 = 0,
    /// Answered 501: the endpoint is not there yet.
    unsupported: u32 = 0,
    /// Answered 4xx: malformed, too large, too slow, a version out of range.
    refused: u32 = 0,
    /// The ones of those that were a timeout.
    timeouts: u32 = 0,
    /// Turned away for want of a free connection.
    busy: u32 = 0,
    /// Answered 429: over the job's request budget.
    limited: u32 = 0,
    /// `POST /build`s handed to the builder, and the ones that made an image.
    builds: u32 = 0,
    built: u32 = 0,
    /// Containers created, images pulled, and tags pushed (each tag of a `--all-tags` push).
    containers: u32 = 0,
    pulls: u32 = 0,
    pushes: u32 = 0,
    /// Requests other than `/_ping`, `/version` and `/info`, whatever their answer: what they did
    /// or saw is the job's API's state (its images), in no step's key, so the step cache must not
    /// replay a step that made one.
    beyond: u32 = 0,
};

pub const Server = struct {
    gpa: Allocator,
    io: std.Io,
    cfg: Config,
    /// The job's images: its tags, and what each image is.
    images: docker_images.Index,
    /// The job's containers.
    containers: docker_containers.Table,
    /// BuildKit's sessions, builds and provenance.
    buildkit: buildkit.Hub = .{},
    /// buildx's docker-container builders, stood in for.
    builders: api_buildx.Stand = .{},
    /// The execs of the job's own containers (`docker exec`).
    execs: JobExecs = .{},
    /// The host's devices the job's containers may ask for (`Backend.takeDevices`, before any step
    /// has the socket).
    devices: devices.Allowed = .{},
    path: []const u8,
    listen_fd: linux.fd_t,
    /// Readable for good once `stop` is called.
    wake_fd: linux.fd_t,
    thread: std.Thread = undefined,
    slots: []Slot,
    /// `/version` and `/info`, made once at the start: a client asking again costs a copy.
    version_body: []const u8,
    info_body: []const u8,
    /// Readable for good while `settle` waits: a connection with nothing more to read says so.
    settle_fd: linux.fd_t,
    settle_epoch: std.atomic.Value(u32) = .init(0),
    /// The request budget: milli-tokens in the high half, the `nowMs` of the last refill below.
    bucket: std.atomic.Value(u64),
    counters: struct {
        connections: std.atomic.Value(u32) = .init(0),
        requests: std.atomic.Value(u32) = .init(0),
        unsupported: std.atomic.Value(u32) = .init(0),
        refused: std.atomic.Value(u32) = .init(0),
        timeouts: std.atomic.Value(u32) = .init(0),
        busy: std.atomic.Value(u32) = .init(0),
        limited: std.atomic.Value(u32) = .init(0),
        beyond: std.atomic.Value(u32) = .init(0),
        builds: std.atomic.Value(u32) = .init(0),
        built: std.atomic.Value(u32) = .init(0),
        pulls: std.atomic.Value(u32) = .init(0),
        pushes: std.atomic.Value(u32) = .init(0),
    } = .{},

    const Slot = struct {
        thread: ?std.Thread = null,
        done: std.atomic.Value(bool) = .init(false),
        /// A connection is being served in it, and which one (a slot is reused).
        live: std.atomic.Value(bool) = .init(false),
        generation: std.atomic.Value(u32) = .init(0),
        /// The `settle` this connection last answered.
        ack: std.atomic.Value(u32) = .init(0),
        server: *Server = undefined,
        fd: linux.fd_t = -1,
    };

    /// Listens on a socket made at `path` (made `0666`) and answers on a thread of its own. The
    /// socket's file is removed by `stop`.
    pub fn start(gpa: Allocator, io: std.Io, path: []const u8, cfg: Config) !*Server {
        const lfd = try listenAt(path);
        errdefer {
            _ = linux.close(lfd);
            unlinkPath(path);
        }
        const wfd = try fdOf(linux.eventfd(0, linux.EFD.CLOEXEC));
        errdefer _ = linux.close(wfd);
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        const slots = try gpa.alloc(Slot, cfg.limits.max_connections);
        errdefer gpa.free(slots);
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        var own_cfg = cfg;
        own_cfg.job = try gpa.dupe(u8, cfg.job);
        errdefer gpa.free(own_cfg.job);
        own_cfg.version = try gpa.dupe(u8, cfg.version);
        errdefer gpa.free(own_cfg.version);
        own_cfg.hostname = try gpa.dupe(u8, cfg.hostname);
        errdefer gpa.free(own_cfg.hostname);
        own_cfg.scratch = try gpa.dupe(u8, cfg.scratch);
        errdefer gpa.free(own_cfg.scratch);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const version_body = try gpa.dupe(u8, try versionJson(arena.allocator(), own_cfg));
        errdefer gpa.free(version_body);
        const info_body = try gpa.dupe(u8, try infoJson(arena.allocator(), own_cfg));
        errdefer gpa.free(info_body);
        const sfd = try fdOf(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
        errdefer _ = linux.close(sfd);
        for (slots) |*sl| sl.* = .{};
        s.* = .{
            .gpa = gpa,
            .io = io,
            .cfg = own_cfg,
            .images = .init(gpa, io),
            .containers = .init(gpa, io, own_cfg.scratch),
            .path = owned,
            .listen_fd = lfd,
            .wake_fd = wfd,
            .slots = slots,
            .settle_fd = sfd,
            .version_body = version_body,
            .info_body = info_body,
            .bucket = .init(@as(u64, cfg.limits.burst) * 1000 << 32 | (nowMs() & 0xffff_ffff)),
        };
        s.containers.networks.default_created_ms = wallMs();
        s.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, acceptLoop, .{s});
        return s;
    }

    /// Wakes and joins every thread, removes the socket and frees the server. What the job did.
    pub fn stop(s: *Server) Stats {
        const one: u64 = 1;
        _ = linux.write(s.wake_fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
        s.thread.join();
        // Every connection is gone: no request holds a container. Each still running is killed and
        // waited for, before the job's teardown takes its cgroup and directory.
        s.containers.stopAll();
        const st = s.stats();
        _ = linux.close(s.listen_fd);
        _ = linux.close(s.wake_fd);
        _ = linux.close(s.settle_fd);
        unlinkPath(s.path);
        const gpa = s.gpa;
        gpa.free(s.path);
        gpa.free(s.cfg.job);
        gpa.free(s.cfg.version);
        gpa.free(s.cfg.hostname);
        gpa.free(s.cfg.scratch);
        gpa.free(s.version_body);
        gpa.free(s.info_body);
        gpa.free(s.slots);
        s.containers.deinit();
        s.images.deinit();
        s.buildkit.deinit(gpa);
        s.builders.deinit(gpa);
        s.execs.deinit(gpa);
        gpa.destroy(s);
        return st;
    }

    pub fn stats(s: *Server) Stats {
        const c = &s.counters;
        return .{
            .connections = c.connections.load(.acquire),
            .requests = c.requests.load(.acquire),
            .unsupported = c.unsupported.load(.acquire),
            .refused = c.refused.load(.acquire),
            .timeouts = c.timeouts.load(.acquire),
            .busy = c.busy.load(.acquire),
            .limited = c.limited.load(.acquire),
            .beyond = c.beyond.load(.acquire),
            .builds = c.builds.load(.acquire),
            .built = c.built.load(.acquire),
            .containers = s.containers.counts().created,
            .pulls = c.pulls.load(.acquire),
            .pushes = c.pushes.load(.acquire),
        };
    }

    /// Takes one request from the budget: null when there was one, else the milliseconds until
    /// there is.
    fn admit(s: *Server) ?u32 {
        return takeToken(&s.bucket, s.cfg.limits, realClock);
    }

    /// Returns once every connection has taken in what its client had sent before this call (a
    /// step's processes are gone when the runner asks), so that what the step asked of the API is
    /// counted (`Stats.beyond`) before anything reads the count. Each connection is asked, at its
    /// next wait for a request, whether it has more to read: one that does reads it first. At most
    /// `settle_ms`.
    pub fn settle(s: *Server) void {
        const deadline = nowMs() + s.cfg.limits.settle_ms;
        // A connection still in the listen queue is taken first.
        while (nowMs() < deadline) {
            var queue = [_]linux.pollfd{.{ .fd = s.listen_fd, .events = linux.POLL.IN, .revents = 0 }};
            var wake = [_]linux.pollfd{.{ .fd = s.wake_fd, .events = linux.POLL.IN, .revents = 0 }};
            const queued = linux.poll(&queue, 1, 0) > 0 and queue[0].revents & linux.POLL.IN != 0;
            if (!queued) break;
            if (linux.poll(&wake, 1, 1) > 0 and wake[0].revents != 0) return;
        }
        // And the one just taken is given a slot.
        _ = waitStop(s, 2);
        var live: [32]struct { slot: *Slot, generation: u32 } = undefined;
        var n: usize = 0;
        for (s.slots) |*sl| {
            if (n == live.len) break;
            if (sl.live.load(.acquire)) {
                live[n] = .{ .slot = sl, .generation = sl.generation.load(.acquire) };
                n += 1;
            }
        }
        if (n == 0) return;
        const epoch = s.settle_epoch.fetchAdd(1, .acq_rel) +% 1;
        const one: u64 = 1;
        _ = linux.write(s.settle_fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
        while (nowMs() < deadline) {
            var all = true;
            for (live[0..n]) |l| {
                const gone = !l.slot.live.load(.acquire) or l.slot.generation.load(.acquire) != l.generation;
                if (!gone and l.slot.ack.load(.acquire) != epoch) all = false;
            }
            if (all) break;
            var wake = [_]linux.pollfd{.{ .fd = s.wake_fd, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&wake, 1, 1) > 0 and wake[0].revents != 0) break;
        }
        var drained: u64 = 0;
        _ = linux.read(s.settle_fd, std.mem.asBytes(&drained).ptr, @sizeOf(u64));
    }

    pub fn bump(s: *Server, comptime field: []const u8) void {
        _ = @field(s.counters, field).fetchAdd(1, .acq_rel);
    }

    fn acceptLoop(s: *Server) void {
        defer for (s.slots) |*sl| if (sl.thread) |t| {
            t.join();
            sl.thread = null;
        };
        while (true) {
            var fds = [_]linux.pollfd{
                .{ .fd = s.listen_fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = s.wake_fd, .events = linux.POLL.IN, .revents = 0 },
            };
            const rc = linux.poll(&fds, fds.len, -1);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return,
            }
            if (fds[1].revents != 0) return;
            if (fds[0].revents & linux.POLL.IN == 0) {
                if (fds[0].revents != 0) return;
                continue;
            }
            // A refusal (a connection that went, no descriptors left) is tried again when the next
            // one arrives.
            const fd = fdOf(linux.accept4(s.listen_fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK)) catch {
                // Out of descriptors or memory: the connection stays queued and the poll above
                // would return at once, so wait a moment (or for the stop) instead of spinning.
                var wake = [_]linux.pollfd{.{ .fd = s.wake_fd, .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&wake, 1, accept_backoff_ms) > 0 and wake[0].revents != 0) return;
                continue;
            };
            s.bump("connections");
            const slot = s.freeSlot() orelse {
                s.bump("busy");
                s.bump("refused");
                // One short write into a fresh socket's buffer: it cannot block.
                if (sendAll(s, fd, busy_answer, 100)) {} else |_| {} // the peer going is no matter
                _ = linux.close(fd);
                // A connect-and-close loop gets no more than this many a second of the runner's
                // time: the wait is the cost of being refused.
                if (!waitStop(s, busy_delay_ms)) return;
                continue;
            };
            // Field by field: `settle` reads the atomic ones from another thread.
            slot.server = s;
            slot.fd = fd;
            slot.done.store(false, .release);
            slot.ack.store(0, .release);
            slot.generation.store(slot.generation.load(.monotonic) +% 1, .release);
            slot.live.store(true, .release);
            slot.thread = std.Thread.spawn(.{ .stack_size = connection_stack }, connection, .{slot}) catch {
                // No thread will clear it: a `settle` would wait for a connection that is not.
                slot.live.store(false, .release);
                _ = linux.close(fd);
                continue;
            };
        }
    }

    /// A slot with no thread, after the finished ones were joined.
    fn freeSlot(s: *Server) ?*Slot {
        var free: ?*Slot = null;
        for (s.slots) |*sl| {
            if (sl.thread) |t| if (sl.done.load(.acquire)) {
                t.join();
                sl.thread = null;
            };
            if (sl.thread == null and free == null) free = sl;
        }
        if (free) |f| f.done.store(false, .release);
        return free;
    }
};

/// A connection's thread's stack: a build runs the native builder on it (`serveBuild`), which
/// unpacks a tar and plans and runs a Dockerfile, as the job's own thread does. Address space,
/// not memory: only what a connection touches is ever made.
const connection_stack = 16 << 20;

const accept_backoff_ms = 100;
const busy_delay_ms = 10;

const Clock = *const fn () u32;

fn realClock() u32 {
    return @truncate(nowMs());
}

/// Takes a token from `bucket` (milli-tokens above, the clock's last refill below): null when it
/// did, else the milliseconds until one is due. The clock is read in every round of the loop, so a
/// thread that lost the race does not refill from a reading older than the bucket's; a reading
/// behind the bucket's own refills nothing and moves nothing back.
fn takeToken(bucket: *std.atomic.Value(u64), lim: Limits, clock: Clock) ?u32 {
    var old = bucket.load(.acquire);
    while (true) {
        const now = clock();
        const tokens: u64 = old >> 32;
        const last: u32 = @truncate(old);
        const since = now -% last;
        const behind = since > (1 << 31);
        const refill: u64 = if (behind) 0 else @as(u64, since) * lim.rate_per_s;
        const have = @min(@as(u64, lim.burst) * 1000, tokens + refill);
        if (have < 1000) {
            const rate = @max(lim.rate_per_s, 1);
            return std.math.lossyCast(u32, @max(1, (1000 - have + rate - 1) / rate));
        }
        const next = (have - 1000) << 32 | (if (behind) last else now);
        old = bucket.cmpxchgWeak(old, next, .acq_rel, .acquire) orelse return null;
    }
}

const limited_body = "{\"message\":\"too many requests to this job's Docker API: slow down\"}\n";
/// A 429, ready to send: no request is parsed or answered at this cost.
const limited_answer = std.fmt.comptimePrint(
    "HTTP/1.1 429 Too Many Requests\r\nApi-Version: " ++ api_version ++ "\r\nContent-Type: application/json\r\n" ++
        "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
    .{ limited_body.len, limited_body },
);

const busy_answer = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\n" ++
    "Content-Length: 46\r\nConnection: close\r\n\r\n" ++
    "{\"message\":\"too many connections to the API\"}\n";

// --- the socket ---

/// What a client is told of a build or pull that returned `e`. A cancel is the job's, which this
/// connection's thread has no caller to return to: the step that asked is being canceled with
/// it, so the client is told the job is ending, not that its request failed.
fn failedBy(a: Allocator, what: []const u8, e: anyerror) Allocator.Error![]const u8 {
    if (e == error.Canceled) return "this job is ending";
    return std.fmt.allocPrint(a, "{s} failed: {t}", .{ what, e });
}

/// The descriptor a syscall returned, or its failure.
fn fdOf(rc: usize) error{Syscall}!linux.fd_t {
    if (linux.errno(rc) != .SUCCESS) return error.Syscall;
    return std.math.cast(linux.fd_t, rc) orelse error.Syscall;
}

/// A socket address as `bind` takes it (`sockaddr`) and as it is made (`sockaddr.un`).
const Addr = extern union { base: linux.sockaddr, un: linux.sockaddr.un };

/// A listening unix socket at `path`, `0666`. A path past `sun_path` is bound through the
/// directory's descriptor (`/proc/self/fd/N/name`).
fn listenAt(path: []const u8) !linux.fd_t {
    const fd = try fdOf(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0));
    errdefer _ = linux.close(fd);
    var guard: DirFd = .{};
    defer guard.close();
    const addr = try unixAddr(path, &guard);
    const as_base: Addr = .{ .un = addr };
    switch (linux.errno(linux.bind(fd, &as_base.base, @sizeOf(linux.sockaddr.un)))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        else => return error.Bind,
    }
    errdefer unlinkPath(path);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = zpath(&buf, "{s}", .{path}) catch return error.NameTooLong;
    if (linux.errno(linux.chmod(z, 0o666)) != .SUCCESS) return error.Chmod;
    if (linux.errno(linux.listen(fd, 16)) != .SUCCESS) return error.Listen;
    return fd;
}

/// An O_PATH descriptor of a socket's directory, held while a long path is used through it.
const DirFd = struct {
    fd: linux.fd_t = -1,

    fn close(g: *DirFd) void {
        if (g.fd >= 0) _ = linux.close(g.fd);
        g.fd = -1;
    }
};

fn unixAddr(path: []const u8, guard: *DirFd) !linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len < addr.path.len) {
        @memcpy(addr.path[0..path.len], path);
        return addr;
    }
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.NameTooLong;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = zpath(&dir_buf, "{s}", .{if (slash == 0) "/" else path[0..slash]}) catch
        return error.NameTooLong;
    // The directory's own failure, not NameTooLong: a job's log names it (startDockerApi's note).
    const rc = linux.open(dir, .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT, .NOTDIR => return error.FileNotFound,
        .ACCES => return error.AccessDenied,
        .NAMETOOLONG => return error.NameTooLong,
        else => return error.Syscall,
    }
    guard.fd = try fdOf(rc);
    const via = std.fmt.bufPrint(&addr.path, "/proc/self/fd/{d}/{s}", .{ guard.fd, path[slash + 1 ..] }) catch
        return error.NameTooLong;
    addr.path[via.len] = 0;
    return addr;
}

/// `text` in `buf`, null-terminated.
fn zpath(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    const s = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn unlinkPath(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = zpath(&buf, "{s}", .{path}) catch return;
    _ = linux.unlink(z);
}

/// A connection to the socket at `path`, blocking: for the runner's tests, and a client's probe.
pub fn connect(path: []const u8) !linux.fd_t {
    const fd = try fdOf(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    errdefer _ = linux.close(fd);
    var guard: DirFd = .{};
    defer guard.close();
    // No directory means no server there, as it does for a short path (connect's ENOENT).
    const addr = unixAddr(path, &guard) catch |e| return if (e == error.FileNotFound) error.Connect else e;
    if (linux.errno(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.Connect;
    return fd;
}

fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return std.math.lossyCast(u64, ts.sec) * 1000 + std.math.lossyCast(u64, ts.nsec) / 1_000_000;
}

const Wait = enum { ready, timeout, stopped, gone };

/// Waits `ms` or until the stop: false when it was the stop.
fn waitStop(s: *const Server, ms: u32) bool {
    var wake = [_]linux.pollfd{.{ .fd = s.wake_fd, .events = linux.POLL.IN, .revents = 0 }};
    return !(linux.poll(&wake, 1, std.math.lossyCast(i32, ms)) > 0 and wake[0].revents != 0);
}

/// `waitFor` the connection to be readable, which also answers a `settle` once the connection has
/// nothing to read: a poll that finds data takes it first.
fn waitHead(s: *const Server, slot: *Server.Slot, deadline: u64) Wait {
    const fd = slot.fd;
    // Set once a `settle` in progress has been answered: its eventfd stays readable until it ends,
    // so it is left out of the next poll, which then does not wait long.
    var answered = false;
    while (true) {
        const now = nowMs();
        if (now >= deadline) return .timeout;
        var fds = [_]linux.pollfd{
            .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = s.wake_fd, .events = linux.POLL.IN, .revents = 0 },
            // Always in the poll otherwise: an idle connection hears of a settle at once.
            .{ .fd = if (answered) -1 else s.settle_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        const left = std.math.lossyCast(i32, deadline - now);
        const rc = linux.poll(&fds, fds.len, if (answered) @min(left, 2) else left);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return .gone,
        }
        if (fds[1].revents != 0) return .stopped;
        if (fds[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0) return .ready;
        answered = false;
        if (fds[2].revents != 0) {
            const epoch = s.settle_epoch.load(.acquire);
            if (slot.ack.load(.acquire) != epoch) slot.ack.store(epoch, .release) else answered = true;
        }
    }
}

/// Waits for `fd` to be readable (or writable) until `deadline` (milliseconds of `nowMs`), or for
/// the server's stop.
fn waitFor(s: *const Server, fd: linux.fd_t, events: i16, deadline: u64) Wait {
    while (true) {
        const now = nowMs();
        if (now >= deadline) return .timeout;
        var fds = [_]linux.pollfd{
            .{ .fd = fd, .events = events, .revents = 0 },
            .{ .fd = s.wake_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        const left = std.math.lossyCast(i32, deadline - now);
        const rc = linux.poll(&fds, fds.len, left);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return .gone,
        }
        if (fds[1].revents != 0) return .stopped;
        if (fds[0].revents & (events | linux.POLL.HUP | linux.POLL.ERR) != 0) return .ready;
    }
}

/// All of `bytes`, however long the client takes to read, as Docker's daemon waits: `docker logs`
/// into a pager stops reading for as long as its user does. Ended by the client going or the
/// server's stop.
fn sendStream(s: *Server, fd: linux.fd_t, bytes: []const u8) error{Gone}!void {
    sendBefore(s, fd, bytes, std.math.maxInt(u64), null) catch return error.Gone;
}

/// All of `bytes`, in `write_ms`.
fn sendAll(s: *Server, fd: linux.fd_t, bytes: []const u8, write_ms: u32) error{ Timeout, Gone }!void {
    return sendBefore(s, fd, bytes, nowMs() + write_ms, null);
}

const stopping_look_ms = 100;

/// All of `bytes` by `deadline`; once `stopping` is set, only what the client takes at once.
fn sendBefore(
    s: *Server,
    fd: linux.fd_t,
    bytes: []const u8,
    deadline: u64,
    stopping: ?*const std.atomic.Value(bool),
) error{ Timeout, Gone }!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.sendto(fd, bytes[off..].ptr, bytes.len - off, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => off += rc,
            .INTR => {},
            .AGAIN => {
                if (stopping) |x| if (x.load(.acquire)) return error.Gone;
                const until = if (stopping != null) @min(deadline, nowMs() + stopping_look_ms) else deadline;
                switch (waitFor(s, fd, linux.POLL.OUT, until)) {
                    .ready => {},
                    .timeout => if (until == deadline) return error.Timeout,
                    .stopped, .gone => return error.Gone,
                }
            },
            else => return error.Gone,
        }
    }
}

// --- one connection ---

fn connection(slot: *Server.Slot) void {
    const s = slot.server;
    defer {
        _ = linux.close(slot.fd);
        slot.live.store(false, .release);
        slot.done.store(true, .release);
    }
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    serve(s, slot, &arena);
}

fn serve(s: *Server, slot: *Server.Slot, arena: *std.heap.ArenaAllocator) void {
    const fd = slot.fd;
    const lim = s.cfg.limits;
    const head_buf = s.gpa.alloc(u8, lim.header_bytes) catch return;
    defer s.gpa.free(head_buf);
    var have: usize = 0;
    var served: u32 = 0;
    while (served < lim.max_requests) {
        _ = arena.reset(.retain_capacity);
        // The head: to its blank line, in `header_ms` from its first byte (`idle_ms` for that).
        var deadline = nowMs() + lim.idle_ms;
        var started = have > 0;
        if (started) deadline = nowMs() + lim.header_ms;
        const end = while (true) {
            if (std.mem.indexOf(u8, head_buf[0..have], "\r\n\r\n")) |i| break i + 4;
            if (have == head_buf.len) {
                s.bump("refused");
                _ = reply(s, fd, arena.allocator(), 431, error_json(arena.allocator(), "request header too large"), false, false);
                return;
            }
            switch (waitHead(s, slot, deadline)) {
                .ready => {},
                .timeout => {
                    if (started) {
                        s.bump("timeouts");
                        s.bump("refused");
                        _ = reply(s, fd, arena.allocator(), 408, error_json(arena.allocator(), "request timeout"), false, false);
                    }
                    return;
                },
                .stopped, .gone => return,
            }
            const rc = linux.recvfrom(fd, head_buf[have..].ptr, head_buf.len - have, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return,
            }
            if (rc == 0) return;
            have += rc;
            if (!started) {
                started = true;
                deadline = nowMs() + lim.header_ms;
            }
        };
        const a = arena.allocator();
        const req = parseHead(head_buf[0..end], lim) catch |e| {
            s.bump("refused");
            _ = s.counters.requests.fetchAdd(1, .acq_rel);
            const status: u16 = if (e == error.TargetTooLong) 414 else 400;
            _ = reply(s, fd, a, status, error_json(a, switch (e) {
                error.TargetTooLong => "request target too long",
                else => "malformed HTTP request",
            }), false, false);
            return;
        };
        s.bump("requests");
        served += 1;
        const has_body = req.chunked or (req.content_length orelse 0) > 0;
        if (s.admit() != null) {
            // Over the budget: the client waits, is told once, and is let go. Nothing is parsed
            // further or allocated, so a flood costs the runner little and a thread's time is the
            // flooder's to wait.
            s.bump("limited");
            s.bump("refused");
            s.bump("beyond");
            _ = waitStop(s, lim.deny_delay_ms);
            if (sendAll(s, fd, limited_answer, lim.write_ms)) {} else |_| {}
            return;
        }
        if (s.cfg.test_route_delay_ms > 0) _ = waitStop(s, s.cfg.test_route_delay_ms);
        const answer = route(a, s, req.method, req.target) catch Answer.oom;
        if (!answer.plain) s.bump("beyond");
        // A build reads its body and answers as it goes, then closes the connection.
        if (answer.build) |query| return serveBuild(s, fd, a, req, query, head_buf[end..have]);
        // So do a create, a pull, and the streams of a container.
        if (answer.handoff) |h| return serveHandoff(s, fd, a, req, h, head_buf[end..have]);
        switch (answer.status) {
            501 => s.bump("unsupported"),
            // What the client got wrong; an image that is not there (404) or in use (409) is an
            // answer like any other.
            400...403, 405...408, 410...428, 430...499 => s.bump("refused"),
            else => {},
        }
        // A request with a body is answered and the connection closed: the body is not kept.
        const keep = req.keep_alive and !has_body and served < lim.max_requests;
        if (!reply(s, fd, a, answer.status, answer, req.head_only, keep)) return;
        if (!keep) {
            if (has_body) drain(s, fd, lim);
            return;
        }
        // What came after the head (a pipelined request) stays for the next round.
        std.mem.copyForwards(u8, head_buf[0 .. have - end], head_buf[end..have]);
        have -= end;
    }
}

/// Reads and drops what the client is still sending, so that closing does not reset the
/// connection with our answer unread (the CLI sends a build's context while reading the answer).
fn drain(s: *Server, fd: linux.fd_t, lim: Limits) void {
    _ = linux.shutdown(fd, linux.SHUT.WR);
    const deadline = nowMs() + lim.drain_ms;
    var left = lim.drain_bytes;
    var junk: [4096]u8 = undefined;
    while (left > 0) {
        if (waitFor(s, fd, linux.POLL.IN, deadline) != .ready) return;
        const rc = linux.recvfrom(fd, &junk, junk.len, linux.MSG.DONTWAIT, null, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR, .AGAIN => continue,
            else => return,
        }
        if (rc == 0) return;
        left -|= rc;
    }
}

// --- requests ---

const Request = struct {
    method: []const u8,
    target: []const u8,
    content_length: ?u64 = null,
    chunked: bool = false,
    keep_alive: bool = true,
    head_only: bool = false,
    /// `Upgrade: tcp`, as `docker run`'s attach asks to hijack the connection.
    upgrade: bool = false,
    /// `X-Registry-Auth`, as it came (base64 of JSON); "" for none.
    registry_auth: []const u8 = "",
    /// The whole head, for what is read of it elsewhere (a BuildKit session's headers).
    head: []const u8 = "",
};

const ParseError = error{ Malformed, TargetTooLong };

/// The request line and headers of `head` (to and with its blank line). The slices are in `head`.
fn parseHead(head: []const u8, lim: Limits) ParseError!Request {
    var lines = std.mem.splitSequence(u8, head[0 .. head.len - 4], "\r\n");
    const line = lines.next().?;
    var parts = std.mem.splitScalar(u8, line, ' ');
    const method = parts.next().?;
    const target = parts.next() orelse return error.Malformed;
    const version = parts.next() orelse return error.Malformed;
    if (parts.next() != null) return error.Malformed;
    if (method.len == 0 or method.len > 16) return error.Malformed;
    for (method) |ch| if (!std.ascii.isUpper(ch)) return error.Malformed;
    if (target.len == 0 or target[0] != '/') return error.Malformed;
    if (target.len > lim.target_bytes) return error.TargetTooLong;
    for (target) |ch| if (ch <= ' ' or ch == 127) return error.Malformed;
    const http11 = std.mem.eql(u8, version, "HTTP/1.1");
    if (!http11 and !std.mem.eql(u8, version, "HTTP/1.0")) return error.Malformed;
    var req: Request = .{
        .head = head,
        .method = method,
        .target = target,
        .keep_alive = http11,
        .head_only = std.mem.eql(u8, method, "HEAD"),
    };
    var host = false;
    while (lines.next()) |h| {
        // No folded lines, no bare line feeds or control characters: a smuggler's tools.
        for (h) |ch| if ((ch < ' ' and ch != '\t') or ch == 127) return error.Malformed;
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse return error.Malformed;
        const name = h[0..colon];
        if (name.len == 0) return error.Malformed;
        for (name) |ch| if (!isTokenChar(ch)) return error.Malformed;
        const value = std.mem.trim(u8, h[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const n = std.fmt.parseInt(u64, value, 10) catch return error.Malformed;
            if (req.content_length) |old| if (old != n) return error.Malformed;
            req.content_length = n;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (!std.ascii.eqlIgnoreCase(value, "chunked")) return error.Malformed;
            req.chunked = true;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (std.ascii.findIgnoreCase(value, "close") != null) req.keep_alive = false;
            if (!http11 and std.ascii.findIgnoreCase(value, "keep-alive") != null) req.keep_alive = true;
        } else if (std.ascii.eqlIgnoreCase(name, "host")) {
            host = true;
        } else if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
            req.upgrade = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-registry-auth")) {
            req.registry_auth = value;
        }
    }
    if (req.chunked and req.content_length != null) return error.Malformed;
    // Docker's client sends one; HTTP/1.1 requires it.
    if (http11 and !host) return error.Malformed;
    return req;
}

fn isTokenChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", ch) != null;
}

// --- answers ---

const Answer = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8 = "application/json",
    /// `/_ping`, `/version` or `/info`: what the server is, the same for every step. Any other
    /// request is `Stats.beyond`.
    plain: bool = false,
    /// A build for `serveBuild`, with its query: the answer is not this one but the build's.
    build: ?[]const u8 = null,
    /// A request answered by a handler of its own, which reads its body or streams its answer,
    /// then closes the connection (`serveHandoff`).
    handoff: ?Handoff = null,
    const oom: Answer = .{ .status = 500, .body = "{\"message\":\"out of memory\"}\n" };
};

const Handoff = struct {
    kind: enum { create, pull, push, login, save, wait, attach, logs, events, grpc, session, exec_create, job_exec_create, exec_start, archive, load, network_create, network_connect, network_disconnect, volume_create },
    /// The container's name or ID, or the image's name for a push, as the path gave it.
    target: []const u8 = "",
    query: []const u8,
};

fn error_json(a: Allocator, message: []const u8) Answer {
    return .{ .status = 0, .body = jsonMessage(a, message) catch "{\"message\":\"error\"}\n" };
}

/// `{"message":<message>}` and a newline, as Docker's daemon writes its errors.
fn jsonMessage(a: Allocator, message: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("{\"message\":");
    try json_text.write(&out.writer, message);
    try out.writer.writeAll("}\n");
    return out.written();
}

fn failure(a: Allocator, status: u16, message: []const u8) !Answer {
    return .{ .status = status, .body = try jsonMessage(a, message) };
}

fn reasonOf(status: u16) []const u8 {
    return switch (status) {
        101 => "UPGRADED",
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        403 => "Forbidden",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        409 => "Conflict",
        413 => "Payload Too Large",
        408 => "Request Timeout",
        414 => "URI Too Long",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        429 => "Too Many Requests",
        503 => "Service Unavailable",
        else => "Error",
    };
}

/// The prefix `/vMAJOR.MINOR` of `path`, if it has one: its version, and the path after it.
const Versioned = struct { major: u32, minor: u32, rest: []const u8 };

const Prefix = union(enum) { none, malformed, ok: Versioned };

/// A number as Docker's clients write one: one to three digits, no sign, no leading zero.
fn canonical(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 3) return null;
    if (text.len > 1 and text[0] == '0') return null;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, text, 10) catch null;
}

/// `/v` and a digit start a version; a segment that starts one and is not `N.N` canonically (`/v1.+40`,
/// `/v01.052`, `/v1.99999`) is `.malformed`, any other path has none.
fn versionPrefix(path: []const u8) Prefix {
    if (path.len < 3 or path[0] != '/' or path[1] != 'v' or !std.ascii.isDigit(path[2])) return .none;
    const end = std.mem.indexOfScalarPos(u8, path, 1, '/') orelse path.len;
    const ver = path[2..end];
    const dot = std.mem.indexOfScalar(u8, ver, '.') orelse return .none;
    const major = canonical(ver[0..dot]) orelse return .malformed;
    const minor = canonical(ver[dot + 1 ..]) orelse return .malformed;
    return .{ .ok = .{ .major = major, .minor = minor, .rest = path[end..] } };
}

/// `text` as UTF-8 for a JSON string: a byte that is not part of a valid sequence becomes U+FFFD,
/// and what is past `max` bytes is cut at a character boundary.
fn cleanText(a: Allocator, text: []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const valid = n > 0 and i + n <= text.len and std.unicode.utf8ValidateSlice(text[i .. i + n]);
        const piece: []const u8 = if (valid) text[i .. i + n] else "\u{FFFD}";
        if (out.items.len + piece.len > max) break;
        try out.appendSlice(a, piece);
        i += if (valid) n else 1;
    }
    return out.items;
}

/// What `method target` is answered, for the server's config. A status of 0 in an `Answer` the
/// caller makes itself (`error_json`) stands for the one it gives.
fn route(a: Allocator, s: *Server, method: []const u8, target: []const u8) !Answer {
    const q = std.mem.indexOfScalar(u8, target, '?');
    var path = target[0 .. q orelse target.len];
    const query = if (q) |i| target[i + 1 ..] else "";
    switch (versionPrefix(path)) {
        .none => {},
        .malformed => return failure(a, 400, "invalid API version prefix: a version is /v1.NN, with no sign or leading zero"),
        .ok => |v| {
            if (v.major != 1 or v.minor > newest_minor) return failure(a, 400, try std.fmt.allocPrint(
                a,
                "client version {d}.{d} is too new. Maximum supported API version is " ++ api_version,
                .{ v.major, v.minor },
            ));
            if (v.minor < oldest_minor) return failure(a, 400, try std.fmt.allocPrint(
                a,
                "client version {d}.{d} is too old. Minimum supported API version is " ++
                    min_api_version ++ ", please upgrade your client to a newer version",
                .{ v.major, v.minor },
            ));
            path = if (v.rest.len == 0) "/" else v.rest;
        },
    }
    const m = match(method, path) orelse return failure(a, 501, try std.fmt.allocPrint(
        a,
        "not supported by zig-runner yet: {s} {s}",
        .{ try cleanText(a, method, 16), try cleanText(a, path, 200) },
    ));
    const name = m.param;
    // buildx's docker-container builder (moby/buildkit, `buildx_buildkit_<name>`): stood in for.
    if (try standIn(a, s, m.endpoint.route, method, path, name, query)) |answer| return answer;
    return switch (m.endpoint.route) {
        .ping => .{ .status = 200, .body = "OK", .content_type = "text/plain; charset=utf-8", .plain = true },
        .version => .{ .status = 200, .body = s.version_body, .plain = true },
        .info => .{ .status = 200, .body = s.info_body, .plain = true },
        .build => {
            var params = std.mem.splitScalar(u8, query, '&');
            while (params.next()) |p| if (std.mem.eql(u8, p, "version=2"))
                return failure(a, 501, buildkit_hint);
            if (s.cfg.builder == null) return failure(a, 501, build_stage_1b);
            return .{ .status = 200, .body = "", .build = query };
        },
        .images => {
            const filters = switch (try imageFilters(a, (try queryParam(a, query, "filters")) orelse "")) {
                .ok => |f| f,
                .refused => |why| return failure(a, if (std.mem.startsWith(u8, why, "not supported")) 501 else 400, why),
            };
            return .{ .status = 200, .body = try imageListJson(a, try filterImages(a, filters, try s.images.list(a))) };
        },
        .pull => .{ .status = 200, .body = "", .handoff = .{ .kind = .pull, .query = query } },
        .image_load => .{ .status = 200, .body = "", .handoff = .{ .kind = .load, .query = query } },
        .image_inspect => {
            const named = s.images.inspect(a, name) catch |e| return try imageFailure(a, e, name);
            return .{ .status = 200, .body = try imageInspectJson(a, named) };
        },
        .image_tag => {
            const repo = (try queryParam(a, query, "repo")) orelse "";
            const tag = (try queryParam(a, query, "tag")) orelse "";
            s.images.tag(name, repo, tag) catch |e| return try imageFailure(a, e, name);
            return .{ .status = 201, .body = "", .content_type = "text/plain; charset=utf-8" };
        },
        .image_push => .{ .status = 200, .body = "", .handoff = .{ .kind = .push, .target = name, .query = query } },
        .login => .{ .status = 200, .body = "", .handoff = .{ .kind = .login, .query = query } },
        .image_save => .{ .status = 200, .body = "", .handoff = .{ .kind = .save, .target = name, .query = query } },
        .image_remove => {
            const force = if (try queryParam(a, query, "force")) |f| isTrue(f) else false;
            const removed = s.images.remove(a, name, force) catch |e| return try imageFailure(a, e, name);
            return .{ .status = 200, .body = try removedJson(a, removed) };
        },
        .containers => try listContainers(a, s, query),
        .container_create => .{ .status = 200, .body = "", .handoff = .{ .kind = .create, .query = query } },
        .container_start => try startContainer(a, s, name),
        .container_attach => .{ .status = 200, .body = "", .handoff = .{ .kind = .attach, .target = name, .query = query } },
        .container_wait => .{ .status = 200, .body = "", .handoff = .{ .kind = .wait, .target = name, .query = query } },
        .container_kill => try killContainer(a, s, name, query),
        .container_resize => try resizeContainer(a, s, name, query),
        .container_stop => try stopContainer(a, s, name, query),
        .container_logs => .{ .status = 200, .body = "", .handoff = .{ .kind = .logs, .target = name, .query = query } },
        .container_inspect => try inspectContainer(a, s, name),
        .container_remove => try removeContainer(a, s, name, query),
        .container_rename => try renameContainer(a, s, name, query),
        .events => .{ .status = 200, .body = "", .handoff = .{ .kind = .events, .query = query } },
        .grpc => .{ .status = 200, .body = "", .handoff = .{ .kind = .grpc, .query = query } },
        .session => .{ .status = 200, .body = "", .handoff = .{ .kind = .session, .query = query } },
        // buildx's builder's are its own (`standIn`); any other is the job's container's.
        .container_exec => .{ .status = 200, .body = "", .handoff = .{ .kind = .job_exec_create, .target = name, .query = query } },
        // Only buildx's builder is copied to (`standIn`); a job's own container is not, yet.
        .container_archive => try failure(a, 501, "not supported by zig-runner yet: docker cp into a container of the job's"),
        .exec_start => .{ .status = 200, .body = "", .handoff = .{ .kind = .exec_start, .target = name, .query = query } },
        .exec_inspect => try inspectExec(a, s, name),
        .networks => try listNetworks(a, s, query),
        .network_create => .{ .status = 200, .body = "", .handoff = .{ .kind = .network_create, .query = query } },
        .network_inspect => try inspectNetwork(a, s, name),
        .network_connect => .{ .status = 200, .body = "", .handoff = .{ .kind = .network_connect, .target = name, .query = query } },
        .network_disconnect => .{ .status = 200, .body = "", .handoff = .{ .kind = .network_disconnect, .target = name, .query = query } },
        .network_remove => try removeNetwork(a, s, name),
        .volumes => try listVolumes(a, s, query),
        .volume_create => .{ .status = 200, .body = "", .handoff = .{ .kind = .volume_create, .query = query } },
        .volume_inspect => if (try s.containers.volumeView(a, name)) |v|
            .{ .status = 200, .body = try jsonLine(a, try volumeJson(a, v)) }
        else
            try noSuchVolume(a, name),
        .volume_remove => try removeVolume(a, s, name, query),
    };
}

/// Every endpoint the API serves, in the order a request is matched against them: `route`
/// answers a request only through the entry it matches, and anything that matches none is 501.
/// The "Set up job" note lists their `serves` (`served_commands`).
pub const endpoints = [_]Endpoint{
    .{ .method = "GET", .path = "/_ping", .route = .ping, .serves = "" },
    .{ .method = "HEAD", .path = "/_ping", .route = .ping, .serves = "" },
    .{ .method = "GET", .path = "/version", .route = .version, .serves = "docker version" },
    .{ .method = "GET", .path = "/info", .route = .info, .serves = "docker info" },
    .{ .method = "POST", .path = "/auth", .route = .login, .serves = "docker login" },
    .{ .method = "POST", .path = "/build", .route = .build, .serves = "docker build" },
    .{ .method = "GET", .path = "/images/json", .route = .images, .serves = "docker images" },
    .{ .method = "POST", .path = "/images/create", .route = .pull, .serves = "docker pull" },
    .{ .method = "POST", .path = "/images/load", .route = .image_load, .serves = "docker load" },
    .{ .method = "GET", .path = "/images/get", .route = .image_save, .serves = "docker save" },
    .{ .method = "GET", .path = "/images/{name}/json", .route = .image_inspect, .serves = "docker image inspect" },
    .{ .method = "GET", .path = "/images/{name}/get", .route = .image_save, .serves = "" },
    .{ .method = "POST", .path = "/images/{name}/tag", .route = .image_tag, .serves = "docker tag" },
    .{ .method = "POST", .path = "/images/{name}/push", .route = .image_push, .serves = "docker push" },
    .{ .method = "DELETE", .path = "/images/{name}", .route = .image_remove, .serves = "docker rmi" },
    .{ .method = "GET", .path = "/containers/json", .route = .containers, .serves = "docker ps" },
    .{ .method = "POST", .path = "/containers/create", .route = .container_create, .serves = "docker run, docker create" },
    .{ .method = "POST", .path = "/containers/{id}/start", .route = .container_start, .serves = "docker start" },
    .{ .method = "POST", .path = "/containers/{id}/attach", .route = .container_attach, .serves = "docker run" },
    .{ .method = "POST", .path = "/containers/{id}/wait", .route = .container_wait, .serves = "docker wait" },
    .{ .method = "POST", .path = "/containers/{id}/kill", .route = .container_kill, .serves = "docker kill" },
    .{ .method = "POST", .path = "/containers/{id}/resize", .route = .container_resize, .serves = "docker run -t" },
    .{ .method = "POST", .path = "/containers/{id}/stop", .route = .container_stop, .serves = "docker stop" },
    .{ .method = "GET", .path = "/containers/{id}/logs", .route = .container_logs, .serves = "docker logs" },
    .{ .method = "GET", .path = "/containers/{id}/json", .route = .container_inspect, .serves = "docker inspect" },
    .{ .method = "DELETE", .path = "/containers/{id}", .route = .container_remove, .serves = "docker rm" },
    .{ .method = "POST", .path = "/containers/{id}/rename", .route = .container_rename, .serves = "docker rename" },
    .{ .method = "GET", .path = "/events", .route = .events, .serves = "docker events" },
    // BuildKit's API, each an upgrade to h2c.
    .{ .method = "POST", .path = "/grpc", .route = .grpc, .serves = "docker buildx build" },
    .{ .method = "POST", .path = "/session", .route = .session, .serves = "" },
    // buildx's docker-container builder, stood in for: its execs and its state volume.
    .{ .method = "POST", .path = "/containers/{id}/exec", .route = .container_exec, .serves = "docker exec, docker buildx create" },
    .{ .method = "PUT", .path = "/containers/{id}/archive", .route = .container_archive, .serves = "" },
    .{ .method = "POST", .path = "/exec/{id}/start", .route = .exec_start, .serves = "" },
    .{ .method = "GET", .path = "/exec/{id}/json", .route = .exec_inspect, .serves = "" },
    // Networks and volumes, a buildx builder's state volume among them.
    .{ .method = "GET", .path = "/networks", .route = .networks, .serves = "docker network" },
    .{ .method = "POST", .path = "/networks/create", .route = .network_create, .serves = "" },
    .{ .method = "GET", .path = "/networks/{id}", .route = .network_inspect, .serves = "" },
    .{ .method = "POST", .path = "/networks/{id}/connect", .route = .network_connect, .serves = "" },
    .{ .method = "POST", .path = "/networks/{id}/disconnect", .route = .network_disconnect, .serves = "" },
    .{ .method = "DELETE", .path = "/networks/{id}", .route = .network_remove, .serves = "" },
    .{ .method = "GET", .path = "/volumes", .route = .volumes, .serves = "docker volume" },
    .{ .method = "POST", .path = "/volumes/create", .route = .volume_create, .serves = "" },
    .{ .method = "GET", .path = "/volumes/{id}", .route = .volume_inspect, .serves = "" },
    .{ .method = "DELETE", .path = "/volumes/{id}", .route = .volume_remove, .serves = "docker buildx rm" },
};

/// One endpoint of `endpoints`.
const Endpoint = struct {
    method: []const u8,
    /// The path after the version prefix. At most one parameter: `{name}`, an image's name, which
    /// may hold `/`s (`localhost:5000/app:v1`), or `{id}`, a container's ID or name (or an exec's
    /// ID, or a volume's name), which does not. Either is at least one byte.
    path: []const u8,
    route: Route,
    /// The docker commands it serves, `, `-separated, for the "Set up job" note; "" for none of
    /// its own (`/_ping`, which every command sends).
    serves: []const u8,

    /// What `path` has for the parameter (`""` when the endpoint has none), or null when it is not
    /// this endpoint's path.
    fn param(e: *const Endpoint, path: []const u8) ?[]const u8 {
        const open = std.mem.indexOfScalar(u8, e.path, '{') orelse
            return if (std.mem.eql(u8, path, e.path)) "" else null;
        const close = std.mem.indexOfScalarPos(u8, e.path, open, '}').?;
        const prefix = e.path[0..open];
        const suffix = e.path[close + 1 ..];
        if (path.len < prefix.len + 1 + suffix.len) return null;
        if (!std.mem.startsWith(u8, path, prefix) or !std.mem.endsWith(u8, path, suffix)) return null;
        const value = path[prefix.len .. path.len - suffix.len];
        if (std.mem.eql(u8, e.path[open..close], "{id") and std.mem.indexOfScalar(u8, value, '/') != null)
            return null;
        return value;
    }
};

/// What `route` does with a request, one per kind of answer: each is in `endpoints`.
pub const Route = enum {
    ping,
    version,
    info,
    login,
    build,
    images,
    pull,
    image_load,
    image_inspect,
    image_tag,
    image_push,
    image_save,
    image_remove,
    containers,
    container_create,
    container_start,
    container_attach,
    container_wait,
    container_kill,
    container_resize,
    container_stop,
    container_logs,
    container_inspect,
    container_remove,
    container_rename,
    events,
    grpc,
    session,
    container_exec,
    container_archive,
    exec_start,
    exec_inspect,
    networks,
    network_create,
    network_inspect,
    network_connect,
    network_disconnect,
    network_remove,
    volumes,
    volume_create,
    volume_inspect,
    volume_remove,
};

comptime {
    // Each route served by an entry, and each entry's path a parameter the router reads.
    @setEvalBranchQuota(20_000);
    for (std.enums.values(Route)) |r| {
        for (endpoints) |e| {
            if (e.route == r) break;
        } else @compileError("docker api: no endpoint for the route " ++ @tagName(r));
    }
    for (endpoints) |e| {
        const open = std.mem.indexOfScalar(u8, e.path, '{') orelse continue;
        const close = std.mem.indexOfScalar(u8, e.path, '}') orelse
            @compileError("docker api: an unclosed parameter in " ++ e.path);
        const kind = e.path[open..close];
        if (!std.mem.eql(u8, kind, "{name") and !std.mem.eql(u8, kind, "{id"))
            @compileError("docker api: a parameter other than {name} or {id} in " ++ e.path);
        if (std.mem.indexOfScalar(u8, e.path[close..], '{') != null)
            @compileError("docker api: more than one parameter in " ++ e.path);
    }
}

const Match = struct { endpoint: *const Endpoint, param: []const u8 };

/// The first of `endpoints` that `method path` is, and its parameter.
fn match(method: []const u8, path: []const u8) ?Match {
    for (&endpoints) |*e| {
        if (!std.mem.eql(u8, e.method, method)) continue;
        if (e.param(path)) |value| return .{ .endpoint = e, .param = value };
    }
    return null;
}

/// The docker commands `endpoints` serve, each once, in the table's order, `, `-separated: what
/// the "Set up job" note says the API answers.
pub const served_commands = blk: {
    @setEvalBranchQuota(100_000);
    var out: []const u8 = "";
    for (endpoints) |e| {
        var it = std.mem.splitSequence(u8, e.serves, ", ");
        while (it.next()) |cmd| {
            if (cmd.len == 0) continue;
            var seen = false;
            var have = std.mem.splitSequence(u8, out, ", ");
            while (have.next()) |h| seen = seen or std.mem.eql(u8, h, cmd);
            if (!seen) out = if (out.len == 0) cmd else out ++ ", " ++ cmd;
        }
    }
    break :blk out;
};

// --- builds ---

/// `POST /build`: its query checked, its body (the context, a tar, plain or compressed)
/// received into a file and unpacked into a directory of the job's, then built by
/// `Config.builder`. The answer is Docker's: `200` at once once the context is in, then a chunked
/// stream of JSON messages (`{"stream": ...}` as the build goes, `{"aux":{"ID": ...}}` and
/// `Successfully built/tagged` at the end, or `{"error": ...}`), and the connection closed.
fn serveBuild(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, query: []const u8, prefix: []const u8) void {
    const has_body = req.chunked or (req.content_length orelse 0) > 0;
    const answered = buildOf(s, fd, a, req, query, prefix) catch |e| switch (e) {
        error.OutOfMemory => Answer.oom,
        else => error_json(a, "the build failed to start"),
    };
    if (answered) |answer| {
        // Refused before or while its body came: answered, and what is left of the body dropped.
        // Counted as `serve` counts any other answer: an option not served is `unsupported`.
        switch (answer.status) {
            501 => s.bump("unsupported"),
            400...499 => s.bump("refused"),
            else => {},
        }
        if (reply(s, fd, a, 400, answer, false, false) and has_body) drain(s, fd, s.cfg.limits);
    }
}

/// What `serveBuild` answers instead of the build, or null once the build was answered.
fn buildOf(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, query: []const u8, prefix: []const u8) !?Answer {
    const lim = s.cfg.limits;
    var params = try buildParams(a, query);
    switch (params) {
        .refused => |why| return try failure(a, why.status, why.message),
        .ok => {},
    }
    const p = &params.ok;
    if (s.cfg.scratch.len == 0) return try failure(a, 500, "this job has no directory for a build's context");
    const n = s.counters.builds.fetchAdd(1, .acq_rel) + 1;
    const tar_path = try std.fmt.allocPrint(a, "{s}/build-{d}.tar", .{ s.cfg.scratch, n });
    const dir_path = try std.fmt.allocPrint(a, "{s}/build-{d}", .{ s.cfg.scratch, n });
    const cwd = std.Io.Dir.cwd();
    defer removeScratch(s.io, tar_path, dir_path);
    // The body, whole, before anything is answered: the CLI sends it all first.
    {
        const file = try cwd.createFile(s.io, tar_path, .{ .exclusive = true });
        defer file.close(s.io);
        var wbuf: [64 * 1024]u8 = undefined;
        var w = file.writer(s.io, &wbuf);
        var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = lim.body_idle_ms };
        src.start(prefix);
        receiveBody(&src, req, &w.interface, lim.context_bytes) catch |e| return switch (e) {
            error.TooLarge => try failure(a, 413, try std.fmt.allocPrint(a, "the build context " ++
                "is over this job's limit of {d} MiB", .{lim.context_bytes >> 20})),
            error.Timeout => blk: {
                s.bump("timeouts");
                break :blk try failure(a, 408, "the build context stopped arriving");
            },
            error.Malformed => try failure(a, 400, "malformed chunked body"),
            error.WriteFailed => try failure(a, 500, "the build context could not be written"),
            error.Gone => null,
        };
        w.interface.flush() catch return try failure(a, 500, "the build context could not be written");
    }
    if (unpackContext(s, a, tar_path, dir_path)) |why| return try failure(a, 400, why);
    var stream: BuildStream = .{ .s = s, .fd = fd, .stopping = s.cfg.builder.?.stopping };
    defer stream.deinit();
    if (!stream.begin()) return null;
    // From here the answer is the stream: whatever fails is said in it, never a second answer.
    streamBuild(s, a, &stream, p, dir_path) catch |e|
        stream.fail(if (e == error.OutOfMemory) "the runner ran out of memory for this build" else @errorName(e));
    return stream.end();
}

/// The build run, and its image recorded and tagged, said on the stream `begin` started.
fn streamBuild(s: *Server, a: Allocator, stream: *BuildStream, p: anytype, dir_path: []const u8) !void {
    const builder = s.cfg.builder.?;
    const built = builder.buildFn(builder.ptr, a, .{
        .context = dir_path,
        .dockerfile = p.dockerfile,
        .args = p.args,
        .target = p.target,
        .no_cache = p.no_cache,
        .labels = p.labels,
    }, stream.progress()) catch |e| Built{ .failed = try failedBy(a, "the build", e) };
    switch (built) {
        .failed => |why| stream.fail(why),
        .image => |img| {
            if (s.images.put(img, null)) |_| {} else |e| {
                stream.fail(if (e == error.Full) "this job's images are at their limit: remove some first" else @errorName(e));
                return;
            }
            stream.send(.{ .aux = .{ .ID = img.id } });
            stream.say(try std.fmt.allocPrint(a, "Successfully built {s}\n", .{docker_images.short(img.id)}));
            for (p.tags) |t| {
                _ = s.images.put(img, t) catch |e| {
                    stream.fail(try std.fmt.allocPrint(a, "tagging {s}: {t}", .{ t, e }));
                    return;
                };
                stream.say(try std.fmt.allocPrint(a, "Successfully tagged {s}\n", .{t}));
            }
            _ = s.counters.built.fetchAdd(1, .acq_rel);
        },
    }
}

const BuildParams = union(enum) {
    ok: struct {
        tags: []const []const u8,
        dockerfile: []const u8,
        args: []const BuildRequest.Arg,
        target: []const u8,
        no_cache: bool,
        labels: []const BuildRequest.Arg,
    },
    refused: struct { status: u16, message: []const u8 },
};

/// The build's query, as the docker CLI sends it (`docker build -t a -t b --build-arg K=V
/// --target t -f path --no-cache`). What would change the image and is not served yet is refused
/// by name rather than ignored; what only tunes Docker's own daemon (`rm`, `forcerm`, `pull`,
/// `memory`, `cachefrom`, ...) is accepted and has nothing to do here.
fn buildParams(a: Allocator, query: []const u8) !BuildParams {
    var tags: std.ArrayList([]const u8) = .empty;
    var args: std.ArrayList(BuildRequest.Arg) = .empty;
    var labels: std.ArrayList(BuildRequest.Arg) = .empty;
    var dockerfile: []const u8 = "Dockerfile";
    var target: []const u8 = "";
    var no_cache = false;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, raw, '=') orelse raw.len;
        const key = raw[0..eq];
        const value = try percentDecode(a, if (eq < raw.len) raw[eq + 1 ..] else "");
        if (std.mem.eql(u8, key, "t")) {
            var buf: [400]u8 = undefined;
            const name = docker_images.normalize(&buf, value) catch
                return .{ .refused = .{ .status = 400, .message = try std.fmt.allocPrint(a, "invalid reference format: {s}", .{try cleanText(a, value, 300)}) } };
            try tags.append(a, try a.dupe(u8, name));
        } else if (std.mem.eql(u8, key, "dockerfile")) {
            if (value.len > 0) dockerfile = value;
        } else if (std.mem.eql(u8, key, "target")) {
            target = value;
        } else if (std.mem.eql(u8, key, "nocache")) {
            no_cache = isTrue(value);
        } else if (std.mem.eql(u8, key, "buildargs")) {
            if (value.len == 0) continue;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, value, .{}) catch
                return .{ .refused = .{ .status = 400, .message = "buildargs is not a JSON object" } };
            if (parsed != .object) return .{ .refused = .{ .status = 400, .message = "buildargs is not a JSON object" } };
            var e = parsed.object.iterator();
            while (e.next()) |kv| switch (kv.value_ptr.*) {
                .string => |v| try args.append(a, .{ .name = kv.key_ptr.*, .value = v }),
                .null => {},
                else => return .{ .refused = .{ .status = 400, .message = "a build argument's value is not a string" } },
            };
        } else if (std.mem.eql(u8, key, "labels")) {
            if (value.len == 0) continue;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, value, .{}) catch
                return .{ .refused = .{ .status = 400, .message = "labels is not a JSON object" } };
            if (parsed != .object) return .{ .refused = .{ .status = 400, .message = "labels is not a JSON object" } };
            var e = parsed.object.iterator();
            while (e.next()) |kv| switch (kv.value_ptr.*) {
                .string => |v| try labels.append(a, .{ .name = kv.key_ptr.*, .value = v }),
                else => return .{ .refused = .{ .status = 400, .message = "a label's value is not a string" } },
            };
        } else if (std.mem.eql(u8, key, "outputs") or
            std.mem.eql(u8, key, "squash") or std.mem.eql(u8, key, "extrahosts") or std.mem.eql(u8, key, "isolation"))
        {
            if (value.len == 0 or std.mem.eql(u8, value, "{}") or std.mem.eql(u8, value, "[]") or
                std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "default")) continue;
            return .{ .refused = .{ .status = 501, .message = try std.fmt.allocPrint(a, "not supported by zig-runner yet: docker build's {s}", .{key}) } };
        } else if (std.mem.eql(u8, key, "remote")) {
            if (value.len > 0) return .{ .refused = .{ .status = 501, .message = "not supported by zig-runner yet: a build context that is a URL" } };
        } else if (std.mem.eql(u8, key, "platform")) {
            if (value.len == 0) continue;
            const want = "linux/" ++ comptime archName();
            if (!std.mem.eql(u8, value, want) and !std.mem.eql(u8, value, "linux"))
                return .{ .refused = .{ .status = 501, .message = try std.fmt.allocPrint(a, "not supported by zig-runner yet: building for {s} on {s}", .{ try cleanText(a, value, 64), want }) } };
        } else if (std.mem.eql(u8, key, "networkmode")) {
            if (value.len > 0 and !std.mem.eql(u8, value, "default") and !std.mem.eql(u8, value, "bridge"))
                return .{ .refused = .{ .status = 501, .message = try std.fmt.allocPrint(a, "not supported by zig-runner yet: a build's --network {s}", .{try cleanText(a, value, 64)}) } };
        }
    }
    // A `..` component, not `..` in a name (`Dockerfile..ci`), climbs out.
    var parts = std.mem.tokenizeScalar(u8, dockerfile, '/');
    const climbs = while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) break true;
    } else false;
    if (climbs or std.fs.path.isAbsolutePosix(dockerfile))
        return .{ .refused = .{ .status = 400, .message = "the Dockerfile must be a path inside the build context" } };
    return .{ .ok = .{ .tags = tags.items, .dockerfile = dockerfile, .args = args.items, .target = target, .no_cache = no_cache, .labels = labels.items } };
}

/// A request's body as it arrives: what came with the head first, then the socket, every wait
/// at most `idle_ms`.
const BodySource = struct {
    s: *Server,
    fd: linux.fd_t,
    idle_ms: u32,
    buf: [64 * 1024]u8 = undefined,
    head: usize = 0,
    tail: usize = 0,

    const Error = error{ Timeout, Gone };

    fn start(b: *BodySource, prefix: []const u8) void {
        @memcpy(b.buf[0..prefix.len], prefix);
        b.tail = prefix.len;
    }

    /// At least one byte buffered.
    fn fill(b: *BodySource) Error!void {
        if (b.head < b.tail) return;
        b.head = 0;
        b.tail = 0;
        const deadline = nowMs() + b.idle_ms;
        while (true) {
            switch (waitFor(b.s, b.fd, linux.POLL.IN, deadline)) {
                .ready => {},
                .timeout => return error.Timeout,
                .stopped, .gone => return error.Gone,
            }
            const rc = linux.recvfrom(b.fd, &b.buf, b.buf.len, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return error.Gone,
            }
            if (rc == 0) return error.Gone;
            b.tail = rc;
            return;
        }
    }

    fn byte(b: *BodySource) Error!u8 {
        try b.fill();
        b.head += 1;
        return b.buf[b.head - 1];
    }

    /// Up to `max` bytes, at least one.
    fn some(b: *BodySource, max: u64) Error![]const u8 {
        try b.fill();
        const n: usize = @intCast(@min(max, b.tail - b.head));
        b.head += n;
        return b.buf[b.head - n .. b.head];
    }
};

const BodyError = BodySource.Error || error{ TooLarge, Malformed, WriteFailed };

/// The body of `req` (by its length, or chunked) written to `out`: at most `max` bytes.
fn receiveBody(src: *BodySource, req: Request, out: *std.Io.Writer, max: u64) BodyError!void {
    if (!req.chunked) {
        var left = req.content_length orelse 0;
        if (left > max) return error.TooLarge;
        while (left > 0) {
            const got = try src.some(left);
            try out.writeAll(got);
            left -= got.len;
        }
        return;
    }
    var total: u64 = 0;
    while (true) {
        // `<hex size>[;extension]\r\n`
        var size: u64 = 0;
        var digits: usize = 0;
        var in_ext = false;
        while (true) {
            const c = try src.byte();
            if (c == '\r') {
                if (try src.byte() != '\n') return error.Malformed;
                break;
            }
            if (in_ext) continue;
            if (c == ';') {
                in_ext = true;
                continue;
            }
            const v = std.fmt.charToDigit(c, 16) catch return error.Malformed;
            digits += 1;
            if (digits > 15) return error.Malformed;
            size = size * 16 + v;
        }
        if (digits == 0) return error.Malformed;
        if (size == 0) break;
        total += size;
        if (total > max) return error.TooLarge;
        var left = size;
        while (left > 0) {
            const got = try src.some(left);
            try out.writeAll(got);
            left -= got.len;
        }
        if (try src.byte() != '\r' or try src.byte() != '\n') return error.Malformed;
    }
    // Trailers, if any, to the blank line.
    var line_len: usize = 0;
    var lines: usize = 0;
    while (true) {
        const c = try src.byte();
        if (c == '\n') {
            if (line_len == 0) return;
            line_len = 0;
            lines += 1;
            if (lines > 64) return error.Malformed;
        } else if (c != '\r') {
            line_len += 1;
            if (line_len > 8192) return error.Malformed;
        }
    }
}

/// The context's tar (plain, gzip or zstd) unpacked into `dir`, as an image layer is: nothing in
/// it can name a place outside `dir` (`oci/layer.zig`). Null, or why it could not be.
pub fn unpackContext(s: *Server, a: Allocator, tar_path: []const u8, dir: []const u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(s.io, dir) catch return "the build context's directory could not be made";
    const dz = a.dupeSentinel(u8, dir, 0) catch return "out of memory";
    const rc = linux.open(dz, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return "the build context's directory could not be opened";
    const root: linux.fd_t = @intCast(rc);
    defer _ = linux.close(root);
    const file = cwd.openFile(s.io, tar_path, .{}) catch return "the build context could not be read";
    defer file.close(s.io);
    var buf: [64 * 1024]u8 = undefined;
    var fr = file.reader(s.io, &buf);
    var totals: oci_layer.Totals = .{};
    const lim = s.cfg.limits;
    oci_layer.apply(s.gpa, s.io, root, &fr.interface, "", .{
        .owners = false,
        .max_bytes = lim.context_bytes,
        .max_entries = lim.context_entries,
        .pipeline = false,
        // A context is files: one named `.wh.x` is one, not an image layer's whiteout.
        .whiteouts = false,
    }, &totals) catch |e| return std.fmt.allocPrint(a, "the build context is not a tar " ++
        "this runner unpacks: {s}", .{oci_layer.describe(e)}) catch "out of memory";
    return null;
}

/// The build's answer: a chunked stream of Docker's JSON messages, one chunk each. A client
/// gone mid-build ends nothing: the build goes on, and what it says goes nowhere.
const BuildStream = struct {
    s: *Server,
    fd: linux.fd_t,
    /// The `Builder`'s or the `Runner`'s.
    stopping: ?*const std.atomic.Value(bool),
    ok: bool = true,
    arena: ?std.heap.ArenaAllocator = null,

    fn deinit(st: *BuildStream) void {
        if (st.arena) |*ar| ar.deinit();
    }

    fn begin(st: *BuildStream) bool {
        st.arena = .init(st.s.gpa);
        st.raw("HTTP/1.1 200 OK\r\nApi-Version: " ++ api_version ++ "\r\nBuilder-Version: 2\r\n" ++
            "Docker-Experimental: false\r\nOstype: linux\r\nServer: zig-runner (linux)\r\n" ++
            "Content-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n");
        return st.ok;
    }

    fn raw(st: *BuildStream, bytes: []const u8) void {
        if (!st.ok) return;
        sendBefore(st.s, st.fd, bytes, std.math.maxInt(u64), st.stopping) catch {
            st.ok = false;
        };
    }

    /// One message, as one chunk.
    fn send(st: *BuildStream, value: anytype) void {
        if (!st.ok) return;
        const ar = &st.arena.?;
        defer _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        const line = jsonLine(a, value) catch return;
        const chunk = std.fmt.allocPrint(a, "{x}\r\n{s}\r\n", .{ line.len, line }) catch return;
        st.raw(chunk);
    }

    fn say(st: *BuildStream, text: []const u8) void {
        st.send(.{ .stream = text });
    }

    fn fail(st: *BuildStream, why: []const u8) void {
        st.send(.{ .errorDetail = .{ .message = why }, .@"error" = why });
    }

    fn end(st: *BuildStream) ?Answer {
        st.raw("0\r\n\r\n");
        return null;
    }

    fn progress(st: *BuildStream) Progress {
        return .{ .ptr = st, .sayFn = sayOpaque };
    }

    fn sayOpaque(ptr: *anyopaque, text: []const u8) void {
        const st: *BuildStream = @ptrCast(@alignCast(ptr));
        st.say(text);
    }
};

// --- images ---

/// Docker's answer to what the index refused.
fn imageFailure(a: Allocator, e: docker_images.Error, name: []const u8) !Answer {
    const shown = try cleanText(a, name, 300);
    return switch (e) {
        error.NoSuchImage => failure(a, 404, try std.fmt.allocPrint(a, "No such image: {s}", .{shown})),
        error.InvalidReference => failure(a, 400, try std.fmt.allocPrint(a, "invalid reference format: {s}", .{shown})),
        error.Ambiguous => failure(a, 400, try std.fmt.allocPrint(a, "the ID prefix {s} names more than one image", .{shown})),
        error.Conflict => failure(a, 409, try std.fmt.allocPrint(a, "conflict: unable to delete {s} " ++
            "(must be forced) - image is referenced in multiple repositories", .{docker_images.short(shown)})),
        error.Full => failure(a, 500, std.fmt.comptimePrint("this job's images are at their limit " ++
            "({d} images, {d} tags): remove some first", .{ docker_images.max_images, docker_images.max_tags })),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The value of `name` in a query (`a=1&b=x%2Fy`), decoded; null when it is not there.
fn queryParam(a: Allocator, query: []const u8, name: []const u8) !?[]const u8 {
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |p| {
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse p.len;
        if (!std.mem.eql(u8, p[0..eq], name)) continue;
        return try percentDecode(a, if (eq < p.len) p[eq + 1 ..] else "");
    }
    return null;
}

/// A query value as a form encodes it: `%XX` a byte, `+` a space. A `%` with no two hex digits
/// after it stays as it is.
fn percentDecode(a: Allocator, text: []const u8) ![]const u8 {
    const out = try a.alloc(u8, text.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (text[i] == '%' and i + 2 < text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16)) |byte| {
                out[n] = byte;
                i += 3;
                continue;
            } else |_| {}
        }
        out[n] = if (text[i] == '+') ' ' else text[i];
        i += 1;
    }
    return out[0..n];
}

/// Docker's booleans in a query: `1`, `true`, `True`, ... (Go's `strconv.ParseBool`).
fn isTrue(v: []const u8) bool {
    for ([_][]const u8{ "1", "t", "T", "true", "TRUE", "True" }) |t| if (std.mem.eql(u8, v, t)) return true;
    return false;
}

/// A build's context and its tar, gone with the build; one that cannot be removed is said, as it
/// stays in the job's directory until the job's end.
pub fn removeScratch(io: std.Io, tar_path: []const u8, dir_path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(io, tar_path) catch |e| if (e != error.FileNotFound)
        logfmt.warn("docker_api_build_context_left", "path={f} err={t}", .{ logfmt.q(tar_path), e });
    cwd.deleteTree(io, dir_path) catch |e|
        logfmt.warn("docker_api_build_context_left", "path={f} err={t}", .{ logfmt.q(dir_path), e });
}

/// A layer as `docker image inspect` lists it: never its place on the host, but a digest of it
/// (a stored layer's path names its key; every one ends in `fs`).
fn layerId(a: Allocator, lower: []const u8) ![]const u8 {
    var sum: [32]u8 = undefined;
    Sha256.hash(lower, &sum, .{});
    return std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)});
}

/// An empty list as Docker's `null`, as its JSON has it for an image's unset `Cmd`/`Entrypoint`.
fn orNull(items: []const []const u8) ?[]const []const u8 {
    return if (items.len == 0) null else items;
}

const Empty = struct {};

/// A set as Go writes one, an object of empty objects; `null` for an empty one.
fn setJson(a: Allocator, items: []const []const u8) !?std.json.ArrayHashMap(Empty) {
    if (items.len == 0) return null;
    var out: std.json.ArrayHashMap(Empty) = .{};
    for (items) |i| try out.map.put(a, i, .{});
    return out;
}

/// What `docker image inspect` prints of one image.
fn imageInspectJson(a: Allocator, n: docker_images.Named) ![]const u8 {
    const img = n.image;
    const layer_ids = try a.alloc([]const u8, img.lowers.len);
    for (img.lowers, layer_ids) |l, *id| id.* = try layerId(a, l);
    return jsonLine(a, .{
        .Id = img.id,
        .RepoTags = n.tags,
        .RepoDigests = &[_][]const u8{},
        .Parent = "",
        .Comment = "",
        .Created = try timefmt.isoTime(a, img.created_ms),
        .Config = .{
            .User = img.config.user,
            .Env = img.config.env,
            .Cmd = orNull(img.config.cmd),
            .Entrypoint = orNull(img.config.entrypoint),
            .WorkingDir = img.config.workdir,
            .Labels = try labelMap(a, img.config.labels),
            .Healthcheck = img.config.healthcheck,
            .ExposedPorts = try setJson(a, img.config.declared.exposed),
            .Volumes = try setJson(a, img.config.declared.volumes),
            .StopSignal = img.config.declared.stop_signal,
            .OnBuild = orNull(img.config.declared.on_build),
        },
        .Architecture = archName(),
        .Os = "linux",
        .Size = @as(u64, 0),
        .RootFS = .{ .Type = "layers", .Layers = layer_ids },
        .Metadata = .{ .LastTagTime = "0001-01-01T00:00:00Z" },
    });
}

/// What `docker images` lists.
fn imageListJson(a: Allocator, all: []const docker_images.Named) ![]const u8 {
    const Summary = struct {
        Id: []const u8,
        ParentId: []const u8 = "",
        RepoTags: []const []const u8,
        RepoDigests: []const []const u8 = &.{},
        Created: i64,
        Size: u64 = 0,
        SharedSize: i64 = -1,
        Labels: std.json.ArrayHashMap([]const u8),
        Containers: i64 = -1,
    };
    const out = try a.alloc(Summary, all.len);
    for (all, out) |n, *o| o.* = .{
        .Id = n.image.id,
        .RepoTags = n.tags,
        .Created = @divFloor(n.image.created_ms, 1000),
        .Labels = try labelMap(a, n.image.config.labels),
    };
    return jsonLine(a, out);
}

/// What `docker rmi` prints: each tag untagged, then the image if it went.
fn removedJson(a: Allocator, r: docker_images.Removed) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginArray();
    for (r.untagged) |t| try js.write(.{ .Untagged = t });
    if (r.deleted) |d| try js.write(.{ .Deleted = d });
    try js.endArray();
    try out.writer.writeByte('\n');
    return out.written();
}

// --- containers ---

/// The wall clock, in milliseconds since the epoch: when a container was made, started, ended.
fn wallMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn wallNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn noSuchContainer(a: Allocator, name: []const u8) !Answer {
    return failure(a, 404, try std.fmt.allocPrint(a, "No such container: {s}", .{try cleanText(a, name, 200)}));
}

const empty_answer: Answer = .{ .status = 204, .body = "", .content_type = "text/plain; charset=utf-8" };
const not_modified: Answer = .{ .status = 304, .body = "", .content_type = "text/plain; charset=utf-8" };

/// `POST /containers/{id}/start`: the runner starts its sandbox. One running already is 304, as
/// Docker answers; one that has ended starts again, on the files it left.
fn startContainer(a: Allocator, s: *Server, name: []const u8) !Answer {
    const t = &s.containers;
    const c = t.find(name) catch return noSuchContainer(a, name);
    defer t.release(c);
    if (c.config.binfmt) |command| return startBinfmt(a, s, c, command);
    const runner = s.cfg.runner orelse return failure(a, 501, "not supported by zig-runner yet: " ++
        "starting a container (this job's API has no runner)");
    t.beginStart(c) catch |e| return switch (e) {
        error.Running => not_modified,
        error.AlreadyStarting => failure(a, 409, "the container is already starting"),
        error.NoSuchNetwork => networkGone(a, t, c),
        else => noSuchContainer(a, name),
    };
    const why = runner.startFn(runner.ptr, a, t, c) catch |e| (if (e == error.OutOfMemory)
        "the runner ran out of memory to start it"
    else
        try failedBy(a, "the container's start", e));
    if (why) |w| {
        t.started(c, null, w, wallMs());
        return failure(a, if (std.mem.startsWith(u8, w, "not supported by zig-runner yet")) 501 else 500, w);
    }
    return empty_answer;
}

/// A container whose network was removed since: Docker's words.
fn networkGone(a: Allocator, t: *docker_containers.Table, c: *const docker_containers.Container) !Answer {
    return failure(a, 404, try std.fmt.allocPrint(a, "failed to set up container networking: network {s} not found", .{
        (try t.missingNetwork(a, c)) orelse "of the container",
    }));
}

/// A start of setup-qemu's `tonistiigi/binfmt` (`api_binfmt.zig`): no sandbox, its answer read
/// from the host's handlers, written as its output, and its run ended with its code at once.
fn startBinfmt(a: Allocator, s: *Server, c: *docker_containers.Container, command: api_binfmt.Command) !Answer {
    const t = &s.containers;
    t.beginStart(c) catch |e| return switch (e) {
        error.Running => not_modified,
        error.AlreadyStarting => failure(a, 409, "the container is already starting"),
        error.NoSuchNetwork => networkGone(a, t, c),
        else => noSuchContainer(a, &c.id),
    };
    const said = api_binfmt.answer(a, s.cfg.binfmt_dir, command) catch |e| {
        t.started(c, null, "the runner ran out of memory to answer it", wallMs());
        return e;
    };
    t.started(c, nothing_to_signal, null, wallMs());
    t.output(c, .stdout, said.stdout);
    t.output(c, .stderr, said.stderr);
    t.finish(c, said.code, "", wallMs());
    t.runEnded();
    return empty_answer;
}

/// The control of a container that ran nothing: there is nothing to signal.
const nothing_to_signal: docker_containers.Control = .{ .ptr = &no_process, .signalFn = signalNothing };
var no_process: u8 = 0;

fn signalNothing(ptr: *anyopaque, sig: linux.SIG) bool {
    _ = ptr;
    _ = sig;
    return false;
}

/// A signal as `docker kill -s` names it: `KILL`, `SIGKILL` or `9`, and so on. Only the ones a
/// sandbox can deliver (`sandbox.Running`): KILL ends it, TERM and INT warn it.
fn signalOf(text: []const u8) ?linux.SIG {
    const bare = if (std.ascii.startsWithIgnoreCase(text, "SIG")) text[3..] else text;
    if (bare.len == 0 or std.ascii.eqlIgnoreCase(bare, "KILL") or std.mem.eql(u8, bare, "9")) return .KILL;
    if (std.ascii.eqlIgnoreCase(bare, "TERM") or std.mem.eql(u8, bare, "15")) return .TERM;
    if (std.ascii.eqlIgnoreCase(bare, "INT") or std.mem.eql(u8, bare, "2")) return .INT;
    return null;
}

/// `POST /containers/{id}/kill`.
fn killContainer(a: Allocator, s: *Server, name: []const u8, query: []const u8) !Answer {
    const t = &s.containers;
    const c = t.find(name) catch return noSuchContainer(a, name);
    defer t.release(c);
    const text = (try queryParam(a, query, "signal")) orelse "";
    const sig = signalOf(text) orelse return failure(a, 501, try std.fmt.allocPrint(a, "not supported by " ++
        "zig-runner yet: the signal {s} (docker kill -s); KILL, TERM and INT are", .{try cleanText(a, text, 32)}));
    _ = t.signal(c, sig, null) catch return failure(a, 409, try std.fmt.allocPrint(a, "Cannot kill container: {s}: " ++
        "container {s} is not running", .{ try cleanText(a, name, 200), &c.id }));
    return empty_answer;
}

/// An exec or an attach of a container in the pause before its next run, in Docker's words.
fn isRestarting(a: Allocator, id: []const u8) !Answer {
    return failure(a, 409, try std.fmt.allocPrint(a, "Container {s} is restarting, wait until the container is running", .{id}));
}

/// `POST /containers/{id}/resize?h=&w=`: a TTY's new size, as the CLI sends it for `docker run
/// -t` from a terminal. Answered, and not applied: the pty's master is the sandbox helper's
/// (`sandbox.copyPty`), out of the runner's reach, so a TTY container keeps the size its create
/// asked for (`ConsoleSize`). A job's step has no terminal, so its CLI does not ask.
fn resizeContainer(a: Allocator, s: *Server, name: []const u8, query: []const u8) !Answer {
    const t = &s.containers;
    const c = t.find(name) catch return noSuchContainer(a, name);
    defer t.release(c);
    for ([_][]const u8{ "h", "w" }) |key| {
        const text = (try queryParam(a, query, key)) orelse "";
        if (text.len > 0) _ = std.fmt.parseInt(u16, text, 10) catch
            return failure(a, 400, try std.fmt.allocPrint(a, "the size {s} is not a number of {s}", .{ try cleanText(a, text, 32), if (key[0] == 'h') "rows" else "columns" }));
    }
    if (!t.isRunning(c)) return failure(a, 409, try std.fmt.allocPrint(a, "Container {s} is not running", .{&c.id}));
    // Docker's is 200, with nothing in it.
    return .{ .status = 200, .body = "", .content_type = "text/plain; charset=utf-8" };
}

/// `POST /containers/{id}/stop?t=N`: its stop signal, then KILL after `t` seconds (the container's
/// `--stop-timeout`, or Docker's 10) if it has not ended; returns once it has.
fn stopContainer(a: Allocator, s: *Server, name: []const u8, query: []const u8) !Answer {
    const t = &s.containers;
    const c = t.find(name) catch return noSuchContainer(a, name);
    defer t.release(c);
    // As Docker's: a signal that cannot be read, which an image can have, is SIGTERM.
    var sig = docker_containers.stopSignal(c.config.stop_signal) orelse .TERM;
    if (try queryParam(a, query, "signal")) |text| if (text.len > 0) {
        sig = docker_containers.stopSignal(text) orelse
            return failure(a, 400, try std.fmt.allocPrint(a, "invalid signal: {s}", .{try cleanText(a, text, 32)}));
    };
    if (!t.isRunning(c)) return not_modified;
    var secs: i64 = if (c.config.stop_timeout) |st| st else 10;
    if (try queryParam(a, query, "t")) |text| if (text.len > 0) {
        secs = std.fmt.parseInt(i64, text, 10) catch return failure(a, 400, "the stop timeout t is not a number of seconds");
    };
    const w = try t.watch();
    defer t.unwatch(w);
    // This start's end is waited for: another client may start it again at once.
    const start = t.signal(c, if (secs == 0) .KILL else sig, null) catch return empty_answer;
    defer t.stopped(c);
    // -1 waits for as long as it takes, as Docker's does.
    const deadline: ?u64 = if (secs < 0) null else nowMs() +| @abs(secs) *| 1000;
    var killed = secs == 0;
    while (t.startRuns(c, start)) {
        const left: i32 = if (killed or deadline == null) -1 else std.math.lossyCast(i32, deadline.? -| nowMs());
        if (!killed and left == 0) {
            // Not running any more is what the wait is for: the loop sees it.
            _ = t.signal(c, .KILL, start) catch |err| switch (err) {
                error.NotRunning => {},
            };
            killed = true;
            continue;
        }
        if (!docker_containers.waitEvent(w, s.wake_fd, left)) return failure(a, 500, "this job's Docker API is stopping");
    }
    return empty_answer;
}

/// `DELETE /containers/{id}`: `force` kills a running one first; `v` removes its anonymous volumes
/// with it.
fn removeContainer(a: Allocator, s: *Server, name: []const u8, query: []const u8) !Answer {
    const t = &s.containers;
    const c = t.find(name) catch return noSuchContainer(a, name);
    defer t.release(c);
    if (try queryParam(a, query, "link")) |l| if (isTrue(l))
        return failure(a, 501, "not supported by zig-runner yet: removing a link (docker rm --link)");
    const force = if (try queryParam(a, query, "force")) |f| isTrue(f) else false;
    const volumes = if (try queryParam(a, query, "v")) |v| isTrue(v) else false;
    t.remove(c, force, volumes, s.wake_fd) catch |e| return switch (e) {
        error.Running => failure(a, 409, try std.fmt.allocPrint(a, "cannot remove container \"/{s}\": " ++
            "container is running: stop the container before removing or force remove", .{try t.nameOf(a, c)})),
        error.Restarting => failure(a, 409, try std.fmt.allocPrint(a, "cannot remove container \"/{s}\": " ++
            "container is restarting: stop the container before removing or force remove", .{try t.nameOf(a, c)})),
        error.NoSuchContainer => noSuchContainer(a, name),
        error.Stopped => failure(a, 500, "this job's Docker API is stopping"),
        else => failure(a, 500, try std.fmt.allocPrint(a, "removing the container: {t}", .{e})),
    };
    return empty_answer;
}

/// `POST /containers/{id}/rename?name=`, which `docker compose up` ends with when it replaced a
/// container whose service changed.
fn renameContainer(a: Allocator, s: *Server, name: []const u8, query: []const u8) !Answer {
    const t = &s.containers;
    const c = t.find(name) catch return noSuchContainer(a, name);
    defer t.release(c);
    const new = (try queryParam(a, query, "name")) orelse "";
    if (new.len == 0) return failure(a, 400, "Neither old nor new names may be empty");
    t.rename(c, new) catch |e| return switch (e) {
        error.NoSuchContainer => noSuchContainer(a, name),
        error.SameName => failure(a, 400, "Renaming a container with the same name as its current name"),
        error.InvalidName => invalidName(a, new),
        error.NameInUse => nameInUse(a, t, new),
        error.OutOfMemory => error.OutOfMemory,
    };
    return empty_answer;
}

fn invalidName(a: Allocator, name: []const u8) !Answer {
    return failure(a, 400, try std.fmt.allocPrint(a, "Invalid container name ({s}), only " ++
        "[a-zA-Z0-9][a-zA-Z0-9_.-] are allowed", .{try cleanText(a, name, 300)}));
}

/// Another container has `name`: Docker's words.
fn nameInUse(a: Allocator, t: *docker_containers.Table, name: []const u8) !Answer {
    const other = t.find(name) catch return failure(a, 409, "the container name is already in use");
    defer t.release(other);
    return failure(a, 409, try std.fmt.allocPrint(a, "Conflict. The container name \"/{s}\" is already " ++
        "in use by container \"{s}\". You have to remove (or rename) that container to be able to reuse " ++
        "that name.", .{ try t.nameOf(a, other), &other.id }));
}

/// `GET /events?since=&until=&filters=`: the job's containers' events as Docker's lines of JSON,
/// those kept since the moment asked for and then what comes, until `until` or the client goes.
fn serveEvents(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff) void {
    const asked = switch (eventsAsked(a, h.query) catch return finishWith(s, fd, a, req, Answer.oom, false)) {
        .ok => |x| x,
        .refused => |answer| return finishWith(s, fd, a, req, answer, false),
    };
    const t = &s.containers;
    const w = t.watch() catch return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 500, "no eventfd for the events")), false);
    defer t.unwatch(w);
    // Only a client that names a moment is told of what was before it asked.
    var seen: u64 = if (asked.since == null and asked.until == null) t.lastEvent() else 0;
    if (!sendHead(s, fd, a, 200, "application/jsonl", "Transfer-Encoding: chunked\r\nConnection: close\r\n")) return;
    while (true) {
        const now = wallNs();
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const got = t.eventsAfter(arena.allocator(), seen) catch return;
        for (got) |e| {
            seen = e.seq;
            if (asked.since) |from| if (e.ns < from) continue;
            if (asked.until) |to| if (e.ns > to) continue;
            if (!asked.filters.has(e)) continue;
            var out: std.Io.Writer.Allocating = .init(arena.allocator());
            e.write(arena.allocator(), &out.writer) catch return;
            sendChunk(s, fd, arena.allocator(), out.written()) catch return;
        }
        var ms: i32 = -1;
        if (asked.until) |to| {
            if (now > to) {
                // The end of the answer: a client that has gone misses nothing.
                sendStream(s, fd, "0\r\n\r\n") catch return;
                return;
            }
            ms = std.math.lossyCast(i32, @divFloor(to - now, std.time.ns_per_ms) + 1);
        }
        if (!waitChangeFor(s, w, fd, ms)) return;
    }
}

const EventsAsked = struct { filters: api_events.Filters, since: ?i128, until: ?i128 };

fn eventsAsked(a: Allocator, query: []const u8) !union(enum) { ok: EventsAsked, refused: Answer } {
    const values = switch (try listFilters(a, query, "/events", api_events.Filters.keys)) {
        .ok => |v| v,
        .refused => |answer| return .{ .refused = answer },
    };
    var out: EventsAsked = .{ .filters = .{}, .since = null, .until = null };
    inline for (api_events.Filters.keys, 0..) |key, i| @field(out.filters, key) = values[i];
    inline for (.{ "since", "until" }) |key| {
        const text = (try queryParam(a, query, key)) orelse "";
        if (text.len > 0) @field(out, key) = api_events.momentOf(text) orelse
            return .{ .refused = try failure(a, 400, try notAMoment(a, key, text)) };
    }
    return .{ .ok = out };
}

fn notAMoment(a: Allocator, key: []const u8, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s} is not a time in seconds since the epoch: {s}", .{ key, try cleanText(a, text, 64) });
}

fn sendChunk(s: *Server, fd: linux.fd_t, a: Allocator, bytes: []const u8) !void {
    try sendStream(s, fd, try std.fmt.allocPrint(a, "{x}\r\n{s}\r\n", .{ bytes.len, bytes }));
}

/// Docker's state words and times, as `docker inspect` gives them.
fn stateJson(a: Allocator, snap: docker_containers.Snapshot) !struct {
    Status: []const u8,
    Running: bool,
    Paused: bool = false,
    Restarting: bool = false,
    OOMKilled: bool = false,
    Dead: bool = false,
    Pid: i64 = 0,
    ExitCode: i32,
    Error: []const u8,
    StartedAt: []const u8,
    FinishedAt: []const u8,
    /// Null for a container with no health check, which is how Compose tells.
    Health: ?HealthJson,
} {
    return .{
        .Status = snap.word(),
        .Running = snap.state == .running,
        .Restarting = snap.restarting,
        // Of its last run only once that is over, as Docker has it.
        .ExitCode = if (snap.state == .running and !snap.restarting) 0 else snap.exit_code,
        .Error = snap.failure,
        .StartedAt = try timeOrZero(a, snap.started_ms),
        .FinishedAt = try timeOrZero(a, snap.finished_ms),
        .Health = if (snap.health) |h| try healthJson(a, h) else null,
    };
}

const HealthJson = struct {
    Status: api_health.Status,
    FailingStreak: u32,
    Log: []const struct { Start: []const u8, End: []const u8, ExitCode: i32, Output: []const u8 },
};

fn healthJson(a: Allocator, h: api_health.Health) !HealthJson {
    const log = try a.alloc(std.meta.Child(@FieldType(HealthJson, "Log")), h.logged);
    for (h.log[0..h.logged], log) |r, *o| o.* = .{
        .Start = try timefmt.isoTime(a, r.start_ms),
        .End = try timefmt.isoTime(a, r.end_ms),
        .ExitCode = r.code,
        .Output = r.output,
    };
    return .{ .Status = h.status, .FailingStreak = h.streak, .Log = log };
}

fn timeOrZero(a: Allocator, ms: i64) ![]const u8 {
    return if (ms > 0) timefmt.isoTime(a, ms) else "0001-01-01T00:00:00Z";
}

fn labelMap(a: Allocator, labels: []const docker_containers.Label) !std.json.ArrayHashMap([]const u8) {
    var m: std.json.ArrayHashMap([]const u8) = .{};
    for (labels) |l| try m.map.put(a, l.name, l.value);
    return m;
}

/// One of `docker ps`'s `Ports`.
const PsPort = struct { IP: []const u8 = "0.0.0.0", PrivatePort: u16, PublicPort: u16, Type: []const u8 };

fn psPorts(a: Allocator, ports: []const docker_containers.Port) ![]const PsPort {
    const out = try a.alloc(PsPort, ports.len);
    for (ports, out) |p, *o| o.* = .{ .PrivatePort = p.container, .PublicPort = p.host, .Type = @tagName(p.proto) };
    return out;
}

/// `-p`'s bindings by the container's port (`8888/tcp`), as inspect's `HostConfig.PortBindings`
/// (`ip` "", as given) and `NetworkSettings.Ports` (`0.0.0.0`) show them.
fn portMap(a: Allocator, ports: []const docker_containers.Port, ip: []const u8) !std.json.ArrayHashMap([]const PortBinding) {
    var m: std.json.ArrayHashMap([]const PortBinding) = .{};
    for (ports) |p| {
        const key = try std.fmt.allocPrint(a, "{d}/{t}", .{ p.container, p.proto });
        const one = try a.alloc(PortBinding, 1);
        one[0] = .{ .HostIp = ip, .HostPort = try std.fmt.allocPrint(a, "{d}", .{p.host}) };
        const got = try m.map.getOrPut(a, key);
        got.value_ptr.* = if (got.found_existing) try std.mem.concat(a, PortBinding, &.{ got.value_ptr.*, one }) else one;
    }
    return m;
}

const PortBinding = struct { HostIp: []const u8, HostPort: []const u8 };

/// `GET /containers/{id}/json`: what `docker inspect` prints.
fn inspectContainer(a: Allocator, s: *Server, name: []const u8) !Answer {
    const t = &s.containers;
    const c = t.find(name) catch return noSuchContainer(a, name);
    defer t.release(c);
    const snap = try t.snapshot(a, c);
    const cfg = c.config;
    // As Docker's: the ports are published while it runs.
    const published = try portMap(a, if (snap.state == .running) cfg.ports else &.{}, "0.0.0.0");
    return .{ .status = 200, .body = try jsonLine(a, .{
        .Id = &c.id,
        .Created = try timefmt.isoTime(a, c.created_ms),
        .Path = if (cfg.argv.len > 0) cfg.argv[0] else "",
        .Args = if (cfg.argv.len > 1) cfg.argv[1..] else &[_][]const u8{},
        .State = try stateJson(a, snap),
        .Image = cfg.image_id,
        .ResolvConfPath = "",
        .HostnamePath = "",
        .HostsPath = "",
        .LogPath = "",
        .Name = try std.fmt.allocPrint(a, "/{s}", .{snap.name}),
        .RestartCount = snap.restarts,
        .Driver = "overlay2",
        .Platform = "linux",
        .MountLabel = "",
        .ProcessLabel = "",
        .AppArmorProfile = "",
        .ExecIDs = null,
        .HostConfig = .{
            .NetworkMode = cfg.network_mode,
            .AutoRemove = cfg.auto_remove,
            .RestartPolicy = .{ .Name = @tagName(cfg.restart.kind), .MaximumRetryCount = cfg.restart.max },
            .LogConfig = .{ .Type = "json-file", .Config = empty_object },
            .Privileged = false,
            .ShmSize = cfg.shm_size,
            .PortBindings = try portMap(a, cfg.ports, ""),
        },
        .GraphDriver = .{ .Name = "overlay2", .Data = null },
        .Mounts = try mountsJson(a, cfg),
        .Config = .{
            .Hostname = cfg.hostname,
            .Domainname = "",
            .User = cfg.user,
            .AttachStdin = false,
            .AttachStdout = true,
            .AttachStderr = true,
            .Tty = cfg.tty,
            .OpenStdin = false,
            .StdinOnce = false,
            .Env = cfg.env,
            .Cmd = orNull(cfg.cmd),
            .Image = cfg.image,
            .Volumes = null,
            .WorkingDir = cfg.workdir,
            .Entrypoint = orNull(cfg.entrypoint),
            .OnBuild = null,
            .Labels = try labelMap(a, cfg.labels),
            .StopTimeout = cfg.stop_timeout,
            .StopSignal = cfg.stop_signal,
            .Healthcheck = cfg.health,
        },
        .NetworkSettings = .{ .Bridge = "", .SandboxID = "", .Ports = published, .Networks = try endpointsJson(a, snap), .IPAddress = "" },
    }) };
}

/// `docker ps`'s Status: `Created`, `Up 3 seconds (healthy)`, `Exited (0) 2 minutes ago`.
fn statusText(a: Allocator, snap: docker_containers.Snapshot, now_ms: i64) ![]const u8 {
    return switch (snap.state) {
        .created => "Created",
        .running => if (snap.restarting) std.fmt.allocPrint(a, "Restarting ({d}) {s} ago", .{
            snap.exit_code, try humanDuration(a, now_ms - snap.finished_ms),
        }) else std.fmt.allocPrint(a, "Up {s}{s}", .{
            try humanDuration(a, now_ms - snap.started_ms),
            if (snap.health) |h| switch (h.status) {
                .starting => " (health: starting)",
                .healthy => " (healthy)",
                .unhealthy => " (unhealthy)",
            } else "",
        }),
        .exited => std.fmt.allocPrint(a, "Exited ({d}) {s} ago", .{ snap.exit_code, try humanDuration(a, now_ms - snap.finished_ms) }),
    };
}

/// A duration as Docker's `units.HumanDuration` words it.
fn humanDuration(a: Allocator, ms: i64) ![]const u8 {
    const secs = @divTrunc(@max(ms, 0), 1000);
    if (secs < 1) return "Less than a second";
    if (secs == 1) return "1 second";
    if (secs < 60) return std.fmt.allocPrint(a, "{d} seconds", .{secs});
    const mins = @divTrunc(secs, 60);
    if (mins == 1) return "About a minute";
    if (mins < 60) return std.fmt.allocPrint(a, "{d} minutes", .{mins});
    const hours = @divTrunc(mins, 60);
    if (hours == 1) return "About an hour";
    if (hours < 48) return std.fmt.allocPrint(a, "{d} hours", .{hours});
    return std.fmt.allocPrint(a, "{d} days", .{@divTrunc(hours, 24)});
}

/// `docker ps` filters this stage applies: `name` (a part of the name; `^` and `$` anchor it),
/// `id` (a prefix), `status`, `health` and `label` (`key` or `key=value`). Another is refused by name: a
/// filter not applied would list the wrong containers.
const PsFilters = struct {
    name: []const []const u8 = &.{},
    id: []const []const u8 = &.{},
    status: []const []const u8 = &.{},
    health: []const []const u8 = &.{},
    label: []const []const u8 = &.{},
};

fn psFilters(a: Allocator, text: []const u8) !union(enum) { ok: PsFilters, refused: []const u8 } {
    var f: PsFilters = .{};
    if (text.len == 0) return .{ .ok = f };
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return .{ .refused = "the filters are not JSON" };
    if (v != .object) return .{ .refused = "the filters are not a JSON object" };
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const values = (try filterValues(a, kv.value_ptr.*)) orelse return .{ .refused = "a filter's values are not a list" };
        const key = kv.key_ptr.*;
        if (std.mem.eql(u8, key, "name")) f.name = values //
        else if (std.mem.eql(u8, key, "id")) f.id = values //
        else if (std.mem.eql(u8, key, "status")) f.status = values //
        else if (std.mem.eql(u8, key, "health")) f.health = values //
        else if (std.mem.eql(u8, key, "label")) f.label = values //
        else return .{ .refused = try std.fmt.allocPrint(a, "not supported by zig-runner yet: GET /containers/json " ++
            "with the filter {s}", .{try cleanText(a, key, 64)}) };
    }
    return .{ .ok = f };
}

fn psMatches(f: PsFilters, snap: docker_containers.Snapshot) bool {
    const c = snap.c;
    if (f.name.len > 0) {
        const hit = for (f.name) |want| {
            if (nameMatches(snap.name, want)) break true;
        } else false;
        if (!hit) return false;
    }
    if (f.id.len > 0) {
        const hit = for (f.id) |want| {
            if (std.mem.startsWith(u8, &c.id, want)) break true;
        } else false;
        if (!hit) return false;
    }
    if (f.status.len > 0) {
        const hit = for (f.status) |want| {
            if (std.mem.eql(u8, want, snap.word())) break true;
        } else false;
        if (!hit) return false;
    }
    if (f.health.len > 0) {
        const have = if (snap.health) |h| @tagName(h.status) else "none";
        const hit = for (f.health) |want| {
            if (std.mem.eql(u8, want, have)) break true;
        } else false;
        if (!hit) return false;
    }
    return labelsMatch(f.label, c.config.labels);
}

/// Whether `labels` has every `label` filter: `key`, or `key=value`.
fn labelsMatch(wants: []const []const u8, labels: []const docker_containers.Label) bool {
    for (wants) |want| {
        const eq = std.mem.indexOfScalar(u8, want, '=');
        const key = want[0 .. eq orelse want.len];
        const hit = for (labels) |l| {
            if (!std.mem.eql(u8, l.name, key)) continue;
            if (eq) |i| {
                if (std.mem.eql(u8, l.value, want[i + 1 ..])) break true;
            } else break true;
        } else false;
        if (!hit) return false;
    }
    return true;
}

/// `docker images` filters this stage applies: `reference` (what `docker images NAME[:TAG]`
/// sends), `dangling` and `label`. Another is refused by name: a filter not applied would list
/// the wrong images.
const ImageFilters = struct {
    reference: []const []const u8 = &.{},
    dangling: ?bool = null,
    label: []const []const u8 = &.{},
};

fn imageFilters(a: Allocator, text: []const u8) !union(enum) { ok: ImageFilters, refused: []const u8 } {
    var f: ImageFilters = .{};
    if (text.len == 0) return .{ .ok = f };
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return .{ .refused = "the filters are not JSON" };
    if (v != .object) return .{ .refused = "the filters are not a JSON object" };
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const values = (try filterValues(a, kv.value_ptr.*)) orelse return .{ .refused = "a filter's values are not a list" };
        const key = kv.key_ptr.*;
        if (std.mem.eql(u8, key, "reference")) f.reference = values //
        else if (std.mem.eql(u8, key, "label")) f.label = values //
        else if (std.mem.eql(u8, key, "dangling")) {
            for (values) |d| {
                const yes = if (std.mem.eql(u8, d, "true") or std.mem.eql(u8, d, "1")) true //
                    else if (std.mem.eql(u8, d, "false") or std.mem.eql(u8, d, "0")) false //
                    else return .{ .refused = try std.fmt.allocPrint(a, "Invalid filter 'dangling={s}'", .{try cleanText(a, d, 64)}) };
                // Docker refuses both at once.
                if (f.dangling) |had| if (had != yes) return .{ .refused = "Invalid filter 'dangling': both true and false" };
                f.dangling = yes;
            }
        } else return .{ .refused = try std.fmt.allocPrint(a, "not supported by zig-runner yet: GET /images/json " ++
            "with the filter {s}", .{try cleanText(a, key, 64)}) };
    }
    return .{ .ok = f };
}

/// A filter's values: a list of them, or (older clients) an object of value -> true; null for
/// anything else.
fn filterValues(a: Allocator, v: std.json.Value) !?[]const []const u8 {
    var values: std.ArrayList([]const u8) = .empty;
    switch (v) {
        .array => |arr| for (arr.items) |item| if (item == .string) try values.append(a, item.string),
        .object => |obj| {
            var vi = obj.iterator();
            while (vi.next()) |e| try values.append(a, e.key_ptr.*);
        },
        else => return null,
    }
    return values.items;
}

/// The images `f` keeps, as Docker's list does: with a `reference` filter, an image is listed
/// with only its tags that match, and not at all with none.
fn filterImages(a: Allocator, f: ImageFilters, all: []const docker_images.Named) ![]const docker_images.Named {
    var out: std.ArrayList(docker_images.Named) = .empty;
    for (all) |n| {
        if (f.dangling) |d| if ((n.tags.len == 0) != d) continue;
        if (!labelsMatch(f.label, n.image.config.labels)) continue;
        var tags = n.tags;
        if (f.reference.len > 0) {
            var kept: std.ArrayList([]const u8) = .empty;
            for (n.tags) |t| for (f.reference) |p| if (referenceMatches(p, t)) {
                try kept.append(a, t);
                break;
            };
            if (kept.items.len == 0) continue;
            tags = kept.items;
        }
        try out.append(a, .{ .image = n.image, .tags = tags });
    }
    return out.items;
}

/// Docker's `reference.FamiliarMatch`: `pattern` against a tag in its short form (`name:tag`),
/// then against its name alone, so `app` and `app:*` both match `app:latest`.
fn referenceMatches(pattern: []const u8, tag: []const u8) bool {
    if (pathMatch(pattern, tag)) return true;
    const colon = std.mem.lastIndexOfScalar(u8, tag, ':') orelse return false;
    if (std.mem.lastIndexOfScalar(u8, tag, '/')) |slash| if (slash > colon) return false;
    return pathMatch(pattern, tag[0..colon]);
}

/// Go's `path.Match`: as `dockerfile.globMatch` for each `/`-separated part, since `*` and `?`
/// never match a `/`.
fn pathMatch(pattern: []const u8, text: []const u8) bool {
    var ps = std.mem.splitScalar(u8, pattern, '/');
    var ts = std.mem.splitScalar(u8, text, '/');
    while (true) {
        const p = ps.next();
        const t = ts.next();
        if (p == null or t == null) return p == null and t == null;
        if (!dockerfile_mod.globMatch(p.?, t.?)) return false;
    }
}

/// Docker matches `name` filters as a regular expression on `/name`; the part of one a script
/// uses is a substring, anchored by `^` and `$`.
fn nameMatches(name: []const u8, want: []const u8) bool {
    var w = want;
    const start = w.len > 0 and w[0] == '^';
    if (start) w = w[1..];
    const end = w.len > 0 and w[w.len - 1] == '$';
    if (end) w = w[0 .. w.len - 1];
    if (start and w.len > 0 and w[0] == '/') w = w[1..];
    if (start and end) return std.mem.eql(u8, name, w);
    if (start) return std.mem.startsWith(u8, name, w);
    if (end) return std.mem.endsWith(u8, name, w);
    return std.mem.indexOf(u8, name, if (w.len > 0 and w[0] == '/') w[1..] else w) != null;
}

/// `GET /containers/json`: what `docker ps` lists.
fn listContainers(a: Allocator, s: *Server, query: []const u8) !Answer {
    const filters = switch (try psFilters(a, (try queryParam(a, query, "filters")) orelse "")) {
        .ok => |f| f,
        .refused => |why| return failure(a, if (std.mem.startsWith(u8, why, "not supported")) 501 else 400, why),
    };
    var limit: usize = 0;
    if (try queryParam(a, query, "limit")) |l| if (l.len > 0) {
        const n = std.fmt.parseInt(i64, l, 10) catch return failure(a, 400, "the limit is not a number");
        if (n > 0) limit = std.math.cast(usize, n) orelse std.math.maxInt(usize);
    };
    const all = limit > 0 or filters.status.len > 0 or (if (try queryParam(a, query, "all")) |v| isTrue(v) else false);
    const t = &s.containers;
    const snaps = try t.snapshots(a, all);
    defer t.releaseAll(snaps);
    const now = wallMs();
    const Summary = struct {
        Id: []const u8,
        Names: []const []const u8,
        Image: []const u8,
        ImageID: []const u8,
        Command: []const u8,
        Created: i64,
        Ports: []const PsPort = &.{},
        Labels: std.json.ArrayHashMap([]const u8),
        State: []const u8,
        Status: []const u8,
        HostConfig: struct { NetworkMode: []const u8 },
        NetworkSettings: struct { Networks: std.json.ArrayHashMap(EndpointJson) },
        Mounts: []const MountJson,
    };
    var out: std.ArrayList(Summary) = .empty;
    for (snaps) |snap| {
        if (!psMatches(filters, snap)) continue;
        if (limit > 0 and out.items.len >= limit) break;
        const c = snap.c;
        const names = try a.alloc([]const u8, 1);
        names[0] = try std.fmt.allocPrint(a, "/{s}", .{snap.name});
        try out.append(a, .{
            .Id = try a.dupe(u8, &c.id),
            .Names = names,
            .Image = c.config.image,
            .ImageID = c.config.image_id,
            .Command = try std.mem.join(a, " ", c.config.argv),
            .Created = @divFloor(c.created_ms, 1000),
            .Labels = try labelMap(a, c.config.labels),
            .Ports = if (snap.state == .running) try psPorts(a, c.config.ports) else &.{},
            .State = snap.word(),
            .Status = try statusText(a, snap, now),
            .HostConfig = .{ .NetworkMode = c.config.network_mode },
            .NetworkSettings = .{ .Networks = try endpointsJson(a, snap) },
            .Mounts = try mountsJson(a, c.config),
        });
    }
    return .{ .status = 200, .body = try jsonLine(a, out.items) };
}

/// A request answered by a handler of its own (`Handoff`); the connection closes after it.
fn serveHandoff(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff, prefix: []const u8) void {
    switch (h.kind) {
        .create => serveCreate(s, fd, a, req, h.query, prefix),
        .pull => servePull(s, fd, a, req, h.query),
        .push => servePush(s, fd, a, req, h),
        .login => serveLogin(s, fd, a, req, prefix),
        .save => serveSave(s, fd, a, req, h),
        .wait => serveWait(s, fd, a, req, h),
        .attach => serveAttach(s, fd, a, req, h),
        .logs => serveLogs(s, fd, a, req, h),
        .events => serveEvents(s, fd, a, req, h),
        .grpc, .session => serveUpgrade(s, fd, a, req, h, prefix),
        .exec_create => serveExecCreate(s, fd, a, req, h, prefix),
        .job_exec_create => serveJobExecCreate(s, fd, a, req, h, prefix),
        .exec_start => serveExecStart(s, fd, a, req, h, prefix),
        .archive => serveArchive(s, fd, a, req, h, prefix),
        .load => serveLoad(s, fd, a, req, prefix),
        .network_create, .network_connect, .network_disconnect, .volume_create => serveRecord(s, fd, a, req, h, prefix),
    }
}

// --- networks and volumes (`api_networks.zig`, `api_volumes.zig`) ---

/// A create of a network or a volume, or a container's connect or disconnect: its small body read
/// whole, then carried out.
fn serveRecord(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff, prefix: []const u8) void {
    var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = s.cfg.limits.body_idle_ms };
    src.start(prefix);
    const max: u64 = if (h.kind == .volume_create) api_volumes.max_body else api_networks.max_body;
    const got = smallBody(s, fd, a, req, &src, max) catch return finishWith(s, fd, a, req, Answer.oom, false);
    const body = switch (got) {
        .answer => |x| return if (x.status != 0) finishWith(s, fd, a, req, x, false),
        .body => |b| b,
    };
    finishWith(s, fd, a, req, answerOrOom(a, switch (h.kind) {
        .network_create => createNetwork(a, s, body),
        .volume_create => createVolume(a, s, body),
        else => changeNetwork(a, s, h.target, body, h.kind == .network_connect),
    }), true);
}

fn createNetwork(a: Allocator, s: *Server, body: []const u8) !Answer {
    const req = switch (try api_networks.parseCreate(a, body)) {
        .ok => |r| r,
        .refused => |r| return failure(a, r.status, r.message),
    };
    const id = s.containers.createNetwork(req, wallMs()) catch |e| return switch (e) {
        error.NameInUse => failure(a, 409, try std.fmt.allocPrint(a, "network with name {s} already exists", .{req.name})),
        error.Full => failure(a, 500, std.fmt.comptimePrint("this job has {d} networks, its most: remove some first " ++
            "(docker network rm)", .{api_networks.max_networks})),
        error.OutOfMemory => error.OutOfMemory,
    };
    return .{ .status = 201, .body = try jsonLine(a, .{ .Id = &id, .Warning = "" }) };
}

fn noSuchNetwork(a: Allocator, name: []const u8) !Answer {
    return failure(a, 404, try std.fmt.allocPrint(a, "network {s} not found", .{try cleanText(a, name, 200)}));
}

/// `docker network connect` and `disconnect`: the container's names there come or go at once, in
/// every container that runs.
fn changeNetwork(a: Allocator, s: *Server, name: []const u8, body: []const u8, connect_it: bool) !Answer {
    const req = switch (try api_networks.parseChange(a, name, body)) {
        .ok => |r| r,
        .refused => |r| return failure(a, r.status, r.message),
    };
    const t = &s.containers;
    const c = t.find(req.container) catch return noSuchContainer(a, req.container);
    defer t.release(c);
    const done = if (connect_it) t.connect(c, name, req.aliases) else t.disconnect(c, name);
    done catch |e| return switch (e) {
        error.NoSuchNetwork => noSuchNetwork(a, name),
        error.NoSuchContainer => noSuchContainer(a, req.container),
        error.AliasOnDefault => failure(a, 400, api_networks.alias_on_default),
        error.AlreadyConnected => failure(a, 403, try std.fmt.allocPrint(a, "endpoint with name {s} already exists in network {s}", .{ try s.containers.nameOf(a, c), try cleanText(a, name, 200) })),
        error.NotConnected => failure(a, 403, try std.fmt.allocPrint(a, "container {s} is not connected to network {s}", .{ &c.id, try cleanText(a, name, 200) })),
        error.OutOfMemory => error.OutOfMemory,
    };
    // Docker's is 200, with nothing in it.
    return .{ .status = 200, .body = "", .content_type = "text/plain; charset=utf-8" };
}

/// A network as inspect and the list show it: a bridge, as asked for, that says what it is
/// (`Options`) and gives no addresses, since it has none of its own.
fn networkJson(a: Allocator, v: docker_containers.Table.NetworkView, with_members: bool) !NetworkJson {
    var containers: std.json.ArrayHashMap(NetworkMember) = .{};
    if (with_members) for (v.members) |m| try containers.map.put(a, try a.dupe(u8, &m.container), .{ .Name = m.name, .EndpointID = try a.dupe(u8, &m.endpoint) });
    var options: std.json.ArrayHashMap([]const u8) = .{};
    try options.map.put(a, api_networks.what_label, api_networks.what_it_is);
    return .{
        .Name = v.name,
        .Id = try a.dupe(u8, &v.id),
        .Created = try timeOrZero(a, v.created_ms),
        .Attachable = v.attachable,
        .Containers = containers,
        .Options = options,
        .Labels = try labelMap(a, v.labels),
    };
}

const NetworkMember = struct {
    Name: []const u8,
    EndpointID: []const u8,
    MacAddress: []const u8 = "",
    IPv4Address: []const u8 = "",
    IPv6Address: []const u8 = "",
};

const NetworkJson = struct {
    Name: []const u8,
    Id: []const u8,
    Created: []const u8,
    Scope: []const u8 = "local",
    Driver: []const u8 = "bridge",
    EnableIPv4: bool = true,
    EnableIPv6: bool = false,
    IPAM: struct { Driver: []const u8 = "default", Options: ?u8 = null, Config: []const struct {} = &.{} } = .{},
    Internal: bool = false,
    Attachable: bool,
    Ingress: bool = false,
    ConfigFrom: struct { Network: []const u8 = "" } = .{},
    ConfigOnly: bool = false,
    Containers: std.json.ArrayHashMap(NetworkMember),
    Options: std.json.ArrayHashMap([]const u8),
    Labels: std.json.ArrayHashMap([]const u8),
};

fn inspectNetwork(a: Allocator, s: *Server, name: []const u8) !Answer {
    const v = (try s.containers.networkView(a, name)) orelse return noSuchNetwork(a, name);
    return .{ .status = 200, .body = try jsonLine(a, try networkJson(a, v, true)) };
}

/// `docker network ls`, with the filters `name` (a part of it), `id` (its start), `label`,
/// `driver`, `scope` and `type`; another is refused by name, as `docker ps`'s are.
fn listNetworks(a: Allocator, s: *Server, query: []const u8) !Answer {
    const keys = [_][]const u8{ "name", "id", "label", "driver", "scope", "type" };
    const f = switch (try listFilters(a, query, "/networks", &keys)) {
        .ok => |f| f,
        .refused => |answer| return answer,
    };
    var out: std.ArrayList(NetworkJson) = .empty;
    for (try s.containers.networkViews(a)) |v| {
        const kind: []const u8 = if (std.mem.eql(u8, v.name, api_networks.default_name)) "builtin" else "custom";
        if (!anyOf(f[0], v.name, nameMatches) or !anyOf(f[1], &v.id, startsWith) or !labelsMatch(f[2], v.labels) or
            !anyOf(f[3], "bridge", equal) or !anyOf(f[4], "local", equal) or !anyOf(f[5], kind, equal)) continue;
        try out.append(a, try networkJson(a, v, false));
    }
    return .{ .status = 200, .body = try jsonLine(a, out.items) };
}

/// The values of each of `keys` in a list's `filters`; the answer that refuses any other key.
fn listFilters(a: Allocator, query: []const u8, comptime path: []const u8, comptime keys: []const []const u8) !union(enum) {
    ok: [keys.len][]const []const u8,
    refused: Answer,
} {
    var f: [keys.len][]const []const u8 = @splat(&.{});
    const text = (try queryParam(a, query, "filters")) orelse "";
    if (text.len == 0) return .{ .ok = f };
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return .{ .refused = try failure(a, 400, "the filters are not JSON") };
    if (v != .object) return .{ .refused = try failure(a, 400, "the filters are not a JSON object") };
    var it = v.object.iterator();
    next: while (it.next()) |kv| {
        const values = (try filterValues(a, kv.value_ptr.*)) orelse return .{ .refused = try failure(a, 400, "a filter's values are not a list") };
        inline for (keys, 0..) |key, i| if (std.mem.eql(u8, kv.key_ptr.*, key)) {
            f[i] = values;
            continue :next;
        };
        return .{ .refused = try failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: GET " ++ path ++
            " with the filter {s}", .{try cleanText(a, kv.key_ptr.*, 64)})) };
    }
    return .{ .ok = f };
}

/// Whether `text` is one of what a filter asks for (`wants`; none asks for nothing).
fn anyOf(wants: []const []const u8, text: []const u8, comptime matches: fn ([]const u8, []const u8) bool) bool {
    if (wants.len == 0) return true;
    return for (wants) |w| {
        if (matches(text, w)) break true;
    } else false;
}

fn startsWith(text: []const u8, want: []const u8) bool {
    return std.mem.startsWith(u8, text, want);
}

fn equal(text: []const u8, want: []const u8) bool {
    return std.mem.eql(u8, text, want);
}

fn removeNetwork(a: Allocator, s: *Server, name: []const u8) !Answer {
    return switch (try s.containers.removeNetwork(a, name)) {
        .removed => empty_answer,
        .none => noSuchNetwork(a, name),
        .default => failure(a, 403, api_networks.default_name ++ " is a pre-defined network and cannot be removed"),
        .active => |v| failure(a, 403, try std.fmt.allocPrint(a, "error while removing network: network {s} has active " ++
            "endpoints (name:\"{s}\" id:\"{s}\")", .{ v.name, v.members[0].name, v.members[0].endpoint[0..12] })),
    };
}

/// A volume as inspect and the list show it. `Mountpoint` is empty: its directory is no path of
/// the job's, and a step that would read one there is not told of one.
fn volumeJson(a: Allocator, v: docker_containers.Table.VolumeView) !VolumeJson {
    return .{ .CreatedAt = try timeOrZero(a, v.created_ms), .Labels = try labelMap(a, v.labels), .Name = v.name };
}

const VolumeJson = struct {
    CreatedAt: []const u8,
    Driver: []const u8 = "local",
    Labels: std.json.ArrayHashMap([]const u8),
    Mountpoint: []const u8 = "",
    Name: []const u8,
    Options: ?u8 = null,
    Scope: []const u8 = "local",
    Status: struct { @"zig-runner": []const u8 = api_volumes.what_it_is } = .{},
};

fn listVolumes(a: Allocator, s: *Server, query: []const u8) !Answer {
    const keys = [_][]const u8{ "name", "label", "driver" };
    const f = switch (try listFilters(a, query, "/volumes", &keys)) {
        .ok => |f| f,
        .refused => |answer| return answer,
    };
    var out: std.ArrayList(VolumeJson) = .empty;
    for (try s.containers.volumeViews(a)) |v| {
        if (!anyOf(f[0], v.name, nameMatches) or !labelsMatch(f[1], v.labels) or !anyOf(f[2], "local", equal)) continue;
        try out.append(a, try volumeJson(a, v));
    }
    return .{ .status = 200, .body = try jsonLine(a, .{ .Volumes = out.items, .Warnings = null }) };
}

const volumes_full = std.fmt.comptimePrint("this job has {d} volumes, its most: remove some first (docker volume rm)", .{api_volumes.max_volumes});

fn createVolume(a: Allocator, s: *Server, body: []const u8) !Answer {
    const req = switch (try api_volumes.parseCreate(a, body)) {
        .ok => |r| r,
        .refused => |r| return failure(a, r.status, r.message),
    };
    const made = s.containers.newId();
    const v = s.containers.createVolume(a, if (req.name.len > 0) req.name else &made, req.labels, wallMs()) catch |e| return switch (e) {
        error.VolumesFull => failure(a, 500, volumes_full),
        error.OutOfMemory => error.OutOfMemory,
    };
    return .{ .status = 201, .body = try jsonLine(a, try volumeJson(a, v)) };
}

fn noSuchVolume(a: Allocator, name: []const u8) !Answer {
    return failure(a, 404, try std.fmt.allocPrint(a, "get {s}: no such volume", .{try cleanText(a, name, 200)}));
}

/// `docker volume rm`: a buildx builder's state volume (`docker buildx rm`), or one of the job's.
/// `force` is for one that is not there; one in use stays, as Docker's does.
fn removeVolume(a: Allocator, s: *Server, name: []const u8, query: []const u8) !Answer {
    if (std.mem.startsWith(u8, name, api_buildx.prefix)) {
        const st = &s.builders;
        st.lock(s.io);
        defer st.unlock(s.io);
        switch (st.removeVolume(name)) {
            .removed => return empty_answer,
            .in_use => return failure(a, 409, try std.fmt.allocPrint(a, "remove {s}: volume is in use", .{try cleanText(a, name, 200)})),
            .none => {},
        }
    }
    const force = if (try queryParam(a, query, "force")) |f| isTrue(f) else false;
    return switch (s.containers.removeVolume(name)) {
        .removed => empty_answer,
        .none => if (force) empty_answer else noSuchVolume(a, name),
        .in_use => |id| failure(a, 409, try std.fmt.allocPrint(a, "remove {s}: volume is in use - [{s}]", .{ name, &id })),
    };
}

/// One of a container's mounts, as `docker inspect` and `docker ps` have it. A volume's `Source`
/// is empty, as its `Mountpoint` is.
const MountJson = struct {
    Type: []const u8,
    Name: ?[]const u8 = null,
    Source: []const u8,
    Destination: []const u8,
    Driver: ?[]const u8 = null,
    Mode: []const u8,
    RW: bool,
    Propagation: []const u8,
};

fn mountsJson(a: Allocator, cfg: docker_containers.Config) ![]const MountJson {
    var out: std.ArrayList(MountJson) = .empty;
    for (cfg.binds) |b| try out.append(a, .{
        .Type = "bind",
        .Source = b.src,
        .Destination = b.dst,
        .Mode = if (b.read_only) "ro" else "",
        .RW = !b.read_only,
        .Propagation = "rprivate",
    });
    for (cfg.volumes) |v| try out.append(a, .{
        .Type = "volume",
        .Name = v.volume,
        .Source = "",
        .Destination = v.dst,
        .Driver = "local",
        .Mode = if (v.read_only) "ro" else "",
        .RW = !v.read_only,
        .Propagation = "",
    });
    return out.items;
}

/// A container's networks by name, as inspect and `docker ps` have them: which each is, and what
/// the container is called there. No address: it is the job's own.
const EndpointJson = struct {
    IPAMConfig: ?u8 = null,
    Links: ?u8 = null,
    Aliases: ?[]const []const u8,
    DriverOpts: ?u8 = null,
    GwPriority: u32 = 0,
    NetworkID: []const u8,
    EndpointID: []const u8,
    Gateway: []const u8 = "",
    IPAddress: []const u8 = "",
    MacAddress: []const u8 = "",
    IPPrefixLen: u32 = 0,
    IPv6Gateway: []const u8 = "",
    GlobalIPv6Address: []const u8 = "",
    GlobalIPv6PrefixLen: u32 = 0,
    DNSNames: ?[]const []const u8,
};

fn endpointsJson(a: Allocator, snap: docker_containers.Snapshot) !std.json.ArrayHashMap(EndpointJson) {
    var m: std.json.ArrayHashMap(EndpointJson) = .{};
    const c = snap.c;
    for (snap.endpoints) |*e| try m.map.put(a, e.name, .{
        .Aliases = orNull(e.aliases),
        .NetworkID = &e.network,
        .EndpointID = if (snap.state == .running) &e.id else "",
        .DNSNames = if (std.mem.eql(u8, e.name, api_networks.default_name)) null else try std.mem.concat(a, []const u8, &.{ &.{snap.name}, e.aliases, &.{c.id[0..12]} }),
    });
    return m;
}

// --- buildx's docker-container builder, stood in for (`api_buildx.zig`) ---

/// What buildx's docker-container builder gets of an entry the job's own images and containers
/// have too: its pull of moby/buildkit (answered, nothing pulled, the pull remembered) and that
/// image's inspect after it, its GPU probe (whose start is Docker's "no GPU"), and its
/// `buildx_buildkit_*` container (inspect, start, stop, removal, its execs and its config's copy).
/// Null for a request that is not the builder's.
fn standIn(a: Allocator, s: *Server, r: Route, method: []const u8, path: []const u8, name: []const u8, query: []const u8) !?Answer {
    const st = &s.builders;
    switch (r) {
        .pull => {
            const from = (try queryParam(a, query, "fromImage")) orelse return null;
            const tag = (try queryParam(a, query, "tag")) orelse "";
            const sep: []const u8 = if (tag.len == 0) "" else if (std.mem.startsWith(u8, tag, "sha256:")) "@" else ":";
            const ref = try std.mem.concat(a, u8, &.{ from, sep, tag });
            var buf: [400]u8 = undefined;
            const key = api_buildx.pullKey(&buf, ref) orelse return null;
            st.lock(s.io);
            st.pull(key);
            st.unlock(s.io);
            return .{ .status = 200, .body = try std.mem.concat(a, u8, &.{
                try jsonLine(a, .{ .status = "Pulling from moby/buildkit", .id = if (tag.len > 0) tag else "latest" }),
                try jsonLine(a, .{ .status = "Not pulled: zig-runner stands in for moby/buildkit, buildx's builder, and runs none" }),
            }) };
        },
        // Its inspect after that pull: buildx 0.36 and later read it before they make the builder.
        // (`GET /images/json`, the list, is an entry of its own, matched first.)
        .image_inspect => {
            var buf: [400]u8 = undefined;
            const key = api_buildx.pullKey(&buf, name) orelse return null;
            st.lock(s.io);
            const pulled = st.pulled(key);
            st.unlock(s.io);
            if (!pulled) return null;
            return .{ .status = 200, .body = try standInImageJson(a, key) };
        },
        .container_start, .container_attach, .container_wait, .container_kill, .container_stop, .container_logs, .container_inspect, .container_remove, .container_exec, .container_archive => {},
        else => return null,
    }
    st.lock(s.io);
    if (st.probe(name, false)) {
        // buildx's GPU probe: its start says what Docker says on a machine with no GPUs, and it
        // is gone (AutoRemove).
        _ = st.probe(name, true);
        st.unlock(s.io);
        if (r == .container_start) return try failure(a, 500, api_buildx.no_gpu);
        if (r == .container_remove) return empty_answer;
        return try noSuchContainer(a, name);
    }
    const found = st.find(name);
    st.unlock(s.io);
    if (found == null and !std.mem.startsWith(u8, std.mem.trimStart(u8, name, "/"), api_buildx.prefix)) return null;
    if (found == null) return try noSuchContainer(a, name);
    return switch (r) {
        .container_inspect => try inspectBuilder(a, s, name),
        .container_start => try runBuilder(a, s, name, true),
        .container_stop => try runBuilder(a, s, name, false),
        .container_remove => try removeBuilder(a, s, name, query),
        .container_exec => .{ .status = 200, .body = "", .handoff = .{ .kind = .exec_create, .target = name, .query = query } },
        .container_archive => .{ .status = 200, .body = "", .handoff = .{ .kind = .archive, .target = name, .query = query } },
        else => try failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: {s} {s} of " ++ builder_container_hint, .{
            try cleanText(a, method, 16), try cleanText(a, path, 200),
        })),
    };
}

/// What `docker image inspect` shows of `moby/buildkit` once this job pulled it (`key`, as
/// `api_buildx.pullKey` makes it): an image of no layers, labelled as the builder's inspect is,
/// with an ID of its name's (no image was fetched to have one of its own). It has no `Descriptor`,
/// as no image of Docker's classic store has: buildx verifies the builder's image by that
/// descriptor only on the containerd store, and nothing of BuildKit's runs here to verify.
fn standInImageJson(a: Allocator, key: []const u8) ![]const u8 {
    var sum: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(try std.mem.concat(a, u8, &.{ "zig-runner stands in for ", key }), &sum, .{});
    var labels: std.json.ArrayHashMap([]const u8) = .{};
    try labels.map.put(a, api_buildx.stand_in_label, api_buildx.stand_in_text);
    const digest = std.mem.indexOfScalar(u8, key, '@') != null;
    return jsonLine(a, .{
        .Id = try std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)}),
        .RepoTags = if (digest) &[_][]const u8{} else &[_][]const u8{key},
        .RepoDigests = if (digest) &[_][]const u8{key} else &[_][]const u8{},
        .Parent = "",
        .Comment = "",
        .Created = "0001-01-01T00:00:00Z",
        .Config = .{ .Labels = labels },
        .Architecture = archName(),
        .Os = "linux",
        .Size = @as(u64, 0),
        .RootFS = .{ .Type = "layers", .Layers = &[_][]const u8{} },
        .Metadata = .{ .LastTagTime = "0001-01-01T00:00:00Z" },
    });
}

/// `GET /containers/{builder}/json`: what `docker inspect` of the builder's container shows, with
/// a label that says no container runs.
fn inspectBuilder(a: Allocator, s: *Server, name: []const u8) !Answer {
    const st = &s.builders;
    st.lock(s.io);
    const b = (st.find(name) orelse {
        st.unlock(s.io);
        return noSuchContainer(a, name);
    }).*;
    st.unlock(s.io);
    var labels: std.json.ArrayHashMap([]const u8) = .{};
    try labels.map.put(a, api_buildx.stand_in_label, api_buildx.stand_in_text);
    const Mount = struct {
        Type: []const u8 = "volume",
        Name: []const u8,
        Source: []const u8 = "",
        Destination: []const u8 = "/var/lib/buildkit",
        Driver: []const u8 = "local",
        Mode: []const u8 = "z",
        RW: bool = true,
        Propagation: []const u8 = "",
    };
    const mounts: []const Mount = if (b.volume().len > 0) &.{.{ .Name = b.volume() }} else &.{};
    return .{ .status = 200, .body = try jsonLine(a, .{
        .Id = &b.id,
        .Created = try timefmt.isoTime(a, b.created_ms),
        .Path = "buildkitd",
        .Args = &[_][]const u8{},
        .State = .{
            .Status = if (b.running) "running" else if (b.started_ms > 0) "exited" else "created",
            .Running = b.running,
            .Paused = false,
            .Restarting = false,
            .OOMKilled = false,
            .Dead = false,
            .Pid = @as(u32, 0),
            .ExitCode = @as(u32, 0),
            .Error = "",
            .StartedAt = try timeOrZero(a, b.started_ms),
            .FinishedAt = try timeOrZero(a, b.finished_ms),
        },
        .Image = "",
        .Name = try std.fmt.allocPrint(a, "/{s}", .{b.name()}),
        .RestartCount = @as(u32, 0),
        .Driver = "overlay2",
        .Platform = "linux",
        .HostConfig = .{
            .NetworkMode = if (b.network().len > 0) b.network() else "bridge",
            .Privileged = true,
            .RestartPolicy = .{ .Name = "unless-stopped", .MaximumRetryCount = @as(u32, 0) },
        },
        .Mounts = mounts,
        .Config = .{
            .Hostname = b.id[0..12],
            .Image = b.image(),
            .Env = &[_][]const u8{},
            .Cmd = &[_][]const u8{},
            .Labels = labels,
        },
        .NetworkSettings = .{ .Networks = empty_object },
    }) };
}

/// `POST /containers/{builder}/start` and `/stop`: the builder's state, as buildx reads it.
fn runBuilder(a: Allocator, s: *Server, name: []const u8, run: bool) !Answer {
    const st = &s.builders;
    st.lock(s.io);
    defer st.unlock(s.io);
    const b = st.find(name) orelse return noSuchContainer(a, name);
    if (b.running == run) return not_modified;
    b.running = run;
    if (run) b.started_ms = wallMs() else b.finished_ms = wallMs();
    return empty_answer;
}

/// `DELETE /containers/{builder}`: `force` (as `docker buildx rm` asks) removes a running one.
fn removeBuilder(a: Allocator, s: *Server, name: []const u8, query: []const u8) !Answer {
    const force = if (try queryParam(a, query, "force")) |f| isTrue(f) else false;
    const st = &s.builders;
    st.lock(s.io);
    defer st.unlock(s.io);
    const b = st.find(name) orelse return noSuchContainer(a, name);
    if (b.running and !force) return failure(a, 409, try std.fmt.allocPrint(a, "cannot remove container \"/{s}\": " ++
        "container is running: stop the container before removing or force remove", .{b.name()}));
    st.remove(s.gpa, b);
    return empty_answer;
}

/// The most of an exec's config or a builder's config archive read.
const max_builder_body = 1 << 20;

/// A request's body, read whole into memory (at most `max`), or the answer that refuses it.
fn smallBody(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, src: *BodySource, max: u64) !union(enum) { body: []const u8, answer: Answer } {
    var body: std.Io.Writer.Allocating = .init(a);
    receiveBody(src, req, &body.writer, max) catch |e| return .{ .answer = switch (e) {
        error.TooLarge => try failure(a, 413, "the request's body is too large"),
        error.Timeout => blk: {
            s.bump("timeouts");
            break :blk try failure(a, 408, "the request's body stopped arriving");
        },
        error.Malformed => try failure(a, 400, "malformed chunked body"),
        error.WriteFailed => Answer.oom,
        error.Gone => .{ .status = 0, .body = "" },
    } };
    _ = fd;
    return .{ .body = body.written() };
}

/// `POST /containers/{builder}/exec`: buildx's `buildctl debug workers` or `buildctl dial-stdio`,
/// recorded to be started (`serveExecStart`); any other command is refused.
fn serveExecCreate(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff, prefix: []const u8) void {
    var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = s.cfg.limits.body_idle_ms };
    src.start(prefix);
    const got = smallBody(s, fd, a, req, &src, max_builder_body) catch return finishWith(s, fd, a, req, Answer.oom, false);
    const body = switch (got) {
        .answer => |x| return if (x.status != 0) finishWith(s, fd, a, req, x, false),
        .body => |b| b,
    };
    finishWith(s, fd, a, req, answerOrOom(a, execCreate(a, s, h.target, body)), true);
}

fn execCreate(a: Allocator, s: *Server, name: []const u8, body: []const u8) !Answer {
    const command = switch (try api_buildx.commandOf(body, a)) {
        .ok => |c| c,
        .refused => |why| return failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: {s}", .{why})),
    };
    const st = &s.builders;
    st.lock(s.io);
    defer st.unlock(s.io);
    const b = st.find(name) orelse return noSuchContainer(a, name);
    if (!b.running) return failure(a, 409, try std.fmt.allocPrint(a, "container {s} is not running", .{&b.id}));
    const id = s.containers.newId();
    st.addExec(.{ .id = id, .builder = b.id, .command = command }) catch
        return failure(a, 500, "the builder has as many execs under way as it may");
    return .{ .status = 201, .body = try jsonLine(a, .{ .Id = &id }) };
}

/// `GET /exec/{id}/json`: whether it runs, and its exit code once it has ended.
fn inspectExec(a: Allocator, s: *Server, id: []const u8) !Answer {
    const st = &s.builders;
    st.lock(s.io);
    const e = (st.findExec(id) orelse {
        st.unlock(s.io);
        return inspectJobExec(a, s, id);
    }).*;
    st.unlock(s.io);
    const args: []const []const u8 = switch (e.command) {
        .workers => &.{ "debug", "workers" },
        .dial_stdio => &.{"dial-stdio"},
    };
    return .{ .status = 200, .body = try jsonLine(a, .{
        .ID = &e.id,
        .Running = e.state == .running,
        .ExitCode = if (e.state == .done) @as(?i32, e.exit_code) else null,
        .ProcessConfig = .{ .tty = false, .entrypoint = "buildctl", .arguments = args, .privileged = false },
        .OpenStdin = true,
        .OpenStderr = true,
        .OpenStdout = true,
        .CanRemove = false,
        .ContainerID = &e.builder,
        .DetachKeys = "",
        .Pid = @as(u32, 0),
    }) };
}

/// `POST /exec/{id}/start`, hijacked as `docker exec` hijacks it (`101 UPGRADED`): `buildctl debug
/// workers` prints the runner's worker and ends; `buildctl dial-stdio` is BuildKit's API, the
/// client's bytes raw on the connection and the runner's in Docker's stdout frames, until the
/// client goes. The exec is done, exit code 0, before its stream ends, for the inspect buildx
/// makes then.
fn serveExecStart(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff, prefix: []const u8) void {
    var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = s.cfg.limits.body_idle_ms };
    src.start(prefix);
    const got = smallBody(s, fd, a, req, &src, max_builder_body) catch return finishWith(s, fd, a, req, Answer.oom, false);
    const body = switch (got) {
        .answer => |x| return if (x.status != 0) finishWith(s, fd, a, req, x, false),
        .body => |b| b,
    };
    var detach = false;
    var size: ?[2]u16 = null;
    if (body.len > 0) {
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch
            return finishWith(s, fd, a, req, failure(a, 400, "the exec's start is not JSON") catch Answer.oom, true);
        if (v == .object) {
            if (v.object.get("Detach")) |d| detach = d == .bool and d.bool;
            if (v.object.get("ConsoleSize")) |c| if (c == .array and c.array.items.len == 2) {
                const rows = c.array.items[0];
                const cols = c.array.items[1];
                if (rows == .integer and cols == .integer) if (std.math.cast(u16, rows.integer)) |r| if (std.math.cast(u16, cols.integer)) |w| {
                    if (r > 0 and w > 0) size = .{ r, w };
                };
            };
        }
    }
    const st = &s.builders;
    st.lock(s.io);
    const e = st.findExec(h.target) orelse {
        st.unlock(s.io);
        return serveJobExecStart(s, fd, a, req, h, &src, detach, size);
    };
    if (detach) {
        st.unlock(s.io);
        return finishWith(s, fd, a, req, failure(a, 501, "not supported by zig-runner yet: a detached exec in " ++
            builder_container_hint) catch Answer.oom, true);
    }
    if (e.state != .created) {
        st.unlock(s.io);
        return finishWith(s, fd, a, req, failure(a, 409, "Error: Exec command is already running") catch Answer.oom, true);
    }
    e.state = .running;
    const command = e.command;
    const id = e.id;
    // Its builder's provenance environment, for the builds of its stream (`readConfig`).
    const env: []const u8 = if (command == .dial_stdio) if (st.find(&e.builder)) |b|
        a.dupe(u8, b.provenance_env) catch {
            st.unlock(s.io);
            return finishWith(s, fd, a, req, Answer.oom, true);
        }
    else
        "" else "";
    st.unlock(s.io);
    defer {
        st.lock(s.io);
        if (st.findExec(&id)) |x| {
            x.state = .done;
            x.exit_code = 0;
        }
        st.unlock(s.io);
    }
    const ok = if (req.upgrade)
        sendHead(s, fd, a, 101, "application/vnd.docker.multiplexed-stream", "Connection: Upgrade\r\nUpgrade: tcp\r\n")
    else
        sendHead(s, fd, a, 200, "application/vnd.docker.multiplexed-stream", "Connection: close\r\n");
    if (!ok) return;
    switch (command) {
        .workers => {
            const text = api_buildx.workersText(a, archName()) catch return;
            var head: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0 };
            std.mem.writeInt(u32, head[4..8], std.math.cast(u32, text.len) orelse return, .big);
            // Done before the client sees the end of its output, and inspects it.
            st.lock(s.io);
            if (st.findExec(&id)) |x| x.state = .done;
            st.unlock(s.io);
            sendStream(s, fd, &head) catch return;
            sendStream(s, fd, text) catch return;
        },
        .dial_stdio => buildkit.serveExecStream(s, fd, src.buf[src.head..src.tail], env),
    }
}

// --- the execs of the job's own containers (`docker exec`, `container_exec.zig`) ---

/// What each `docker exec` of the job's containers was asked, and how it runs or ended, for its
/// start and its inspect. At most `max`: past that, the oldest that has ended makes room.
const JobExecs = struct {
    mu: std.Io.Mutex = .init,
    list: std.ArrayList(*JobExec) = .empty,

    const max = 256;

    fn deinit(x: *JobExecs, gpa: Allocator) void {
        for (x.list.items) |e| e.free(gpa);
        x.list.deinit(gpa);
    }

    fn lock(x: *JobExecs, io: std.Io) void {
        x.mu.lockUncancelable(io);
    }

    fn unlock(x: *JobExecs, io: std.Io) void {
        x.mu.unlock(io);
    }

    /// Under the lock.
    fn find(x: *JobExecs, id: []const u8) ?*JobExec {
        for (x.list.items) |e| if (std.mem.eql(u8, &e.id, id)) return e;
        return null;
    }

    /// Under the lock. `error.Full` when every one is still to run or running.
    fn add(x: *JobExecs, gpa: Allocator, e: *JobExec) !void {
        if (x.list.items.len >= max) {
            const i = for (x.list.items, 0..) |o, k| {
                if (o.state == .done) break k;
            } else return error.Full;
            x.list.orderedRemove(i).free(gpa);
        }
        try x.list.append(gpa, e);
    }

    /// The exec has ended with `code`. Under no lock.
    fn finish(x: *JobExecs, io: std.Io, id: []const u8, code: i32) void {
        x.lock(io);
        defer x.unlock(io);
        const e = x.find(id) orelse return;
        e.state = .done;
        e.exit_code = code;
    }
};

const JobExec = struct {
    arena: std.heap.ArenaAllocator,
    id: [64]u8,
    container: [64]u8,
    req: container_exec.Request,
    state: enum { created, running, done } = .created,
    exit_code: i32 = 0,
    pid: linux.pid_t = 0,

    fn free(e: *JobExec, gpa: Allocator) void {
        e.arena.deinit();
        gpa.destroy(e);
    }
};

/// What an exec's start that did not run it leaves for its inspect: Docker's code for an exec that
/// could not be started.
const exec_not_started = 126;

/// `POST /containers/{id}/exec` of a job's own container: its config checked (`parseExec`) and
/// kept, to be started (`serveJobExecStart`).
fn serveJobExecCreate(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff, prefix: []const u8) void {
    var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = s.cfg.limits.body_idle_ms };
    src.start(prefix);
    const got = smallBody(s, fd, a, req, &src, max_builder_body) catch return finishWith(s, fd, a, req, Answer.oom, false);
    const body = switch (got) {
        .answer => |x| return if (x.status != 0) finishWith(s, fd, a, req, x, false),
        .body => |b| b,
    };
    finishWith(s, fd, a, req, answerOrOom(a, jobExecCreate(a, s, h.target, body)), true);
}

fn jobExecCreate(a: Allocator, s: *Server, name: []const u8, body: []const u8) !Answer {
    const t = &s.containers;
    const c = t.find(name) catch return noSuchContainer(a, name);
    defer t.release(c);
    const parsed = switch (try docker_containers.parseExec(a, body)) {
        .ok => |r| r,
        .refused => |r| return failure(a, r.status, r.message),
    };
    if (!t.isRunning(c)) return failure(a, 409, try std.fmt.allocPrint(a, "Container {s} is not running", .{&c.id}));
    if ((try t.snapshot(a, c)).restarting) return isRestarting(a, &c.id);
    if (s.cfg.runner == null) return failure(a, 501, "not supported by zig-runner yet: docker exec (this job's API has no runner)");
    const e = try s.gpa.create(JobExec);
    e.* = .{ .arena = .init(s.gpa), .id = t.newId(), .container = c.id, .req = undefined };
    var kept = false;
    defer if (!kept) e.free(s.gpa);
    e.req = try copyExecRequest(e.arena.allocator(), parsed);
    const x = &s.execs;
    x.lock(s.io);
    defer x.unlock(s.io);
    x.add(s.gpa, e) catch |err| return if (err == error.Full)
        failure(a, 500, "this job's containers have as many execs under way as they may")
    else
        err;
    kept = true;
    return .{ .status = 201, .body = try jsonLine(a, .{ .Id = &e.id }) };
}

fn copyExecRequest(a: Allocator, r: container_exec.Request) !container_exec.Request {
    var out = r;
    const argv = try a.alloc([]const u8, r.argv.len);
    for (r.argv, argv) |v, *o| o.* = try a.dupe(u8, v);
    out.argv = argv;
    const env = try a.alloc([]const u8, r.env.len);
    for (r.env, env) |v, *o| o.* = try a.dupe(u8, v);
    out.env = env;
    out.user = try a.dupe(u8, r.user);
    out.workdir = try a.dupe(u8, r.workdir);
    return out;
}

/// `GET /exec/{id}/json` of a job container's exec.
fn inspectJobExec(a: Allocator, s: *Server, id: []const u8) !Answer {
    const x = &s.execs;
    x.lock(s.io);
    const found = x.find(id);
    const e: JobExec = if (found) |f| f.* else {
        x.unlock(s.io);
        return failure(a, 404, try std.fmt.allocPrint(a, "No such exec instance: {s}", .{try cleanText(a, id, 200)}));
    };
    const r = copyExecRequest(a, e.req) catch |err| {
        x.unlock(s.io);
        return err;
    };
    x.unlock(s.io);
    return .{ .status = 200, .body = try jsonLine(a, .{
        .ID = &e.id,
        .Running = e.state == .running,
        .ExitCode = if (e.state == .done) @as(?i32, e.exit_code) else null,
        .ProcessConfig = .{
            .tty = r.tty,
            .entrypoint = r.argv[0],
            .arguments = r.argv[1..],
            .privileged = false,
            .user = r.user,
        },
        .OpenStdin = r.stdin,
        .OpenStderr = r.stderr,
        .OpenStdout = r.stdout,
        .CanRemove = false,
        .ContainerID = &e.container,
        .DetachKeys = "",
        .Pid = e.pid,
    }) };
}

/// `POST /exec/{id}/start` of a job container's exec: its helper started in the container
/// (`container_exec.start`), and the connection hijacked as `docker exec` hijacks it (`101
/// UPGRADED`): the client's bytes to the exec's stdin, and its stdout and stderr to the client, in
/// Docker's frames (a TTY's one raw stream), until it ends. Its code is kept before the stream
/// ends, for the inspect the client makes then. Detached (`docker exec -d`), the answer is at once
/// and the exec runs on, its output to nothing.
fn serveJobExecStart(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff, src: *BodySource, detach: bool, size: ?[2]u16) void {
    const x = &s.execs;
    x.lock(s.io);
    const e = x.find(h.target) orelse {
        x.unlock(s.io);
        return finishWith(s, fd, a, req, failure(a, 404, std.fmt.allocPrint(a, "No such exec instance: {s}", .{cleanText(a, h.target, 200) catch ""}) catch "No such exec instance") catch Answer.oom, true);
    };
    if (e.state != .created) {
        const ran = e.state == .done;
        x.unlock(s.io);
        return finishWith(s, fd, a, req, failure(a, 409, if (ran) "Error: Exec command has already run" else "Error: Exec command is already running") catch Answer.oom, true);
    }
    e.state = .running;
    const id = e.id;
    const cid = e.container;
    var r = copyExecRequest(a, e.req) catch {
        e.state = .created;
        x.unlock(s.io);
        return finishWith(s, fd, a, req, Answer.oom, true);
    };
    x.unlock(s.io);
    if (size) |sz| {
        r.rows = sz[0];
        r.cols = sz[1];
    }
    if (detach) {
        r.stdin = false;
        r.stdout = false;
        r.stderr = false;
    }
    const started = startJobExec(a, s, &cid, r) catch |err| container_exec.Started{ .refused = .{
        .status = 500,
        .message = if (err == error.OutOfMemory) "the runner ran out of memory to start the exec" else failedBy(a, "the exec's start", err) catch "the exec could not start",
    } };
    var child = switch (started) {
        .refused => |why| {
            x.finish(s.io, &id, exec_not_started);
            return finishWith(s, fd, a, req, failure(a, why.status, why.message) catch Answer.oom, true);
        },
        .child => |c| c,
    };
    {
        x.lock(s.io);
        defer x.unlock(s.io);
        if (x.find(&id)) |found| found.pid = child.id orelse 0;
    }
    if (detach) {
        finishWith(s, fd, a, req, .{ .status = 200, .body = "", .content_type = "text/plain; charset=utf-8" }, true);
        _ = linux.shutdown(fd, linux.SHUT.RDWR);
    } else {
        const ok = if (req.upgrade)
            sendHead(s, fd, a, 101, streamType(r.tty), "Connection: Upgrade\r\nUpgrade: tcp\r\n")
        else
            sendHead(s, fd, a, 200, streamType(r.tty), "Connection: close\r\n");
        if (!ok) _ = linux.shutdown(fd, linux.SHUT.RDWR);
    }
    const code = relayExec(s, fd, &child, if (detach) null else src.buf[src.head..src.tail], r.tty);
    x.finish(s.io, &id, code);
}

/// The container's run's part of an exec (`Table.execTarget`), then its helper.
fn startJobExec(a: Allocator, s: *Server, cid: []const u8, r: container_exec.Request) !container_exec.Started {
    const t = &s.containers;
    const c = t.find(cid) catch return .{ .refused = .{ .status = 404, .message = try std.fmt.allocPrint(a, "No such container: {s}", .{cid}) } };
    const target = t.execTarget(a, c) catch |err| {
        t.release(c);
        return switch (err) {
            error.NotRunning, error.NoSuchContainer => .{ .refused = .{ .status = 409, .message = try std.fmt.allocPrint(a, "Container {s} is not running", .{cid}) } },
            error.Restarting => .{ .refused = .{ .status = 409, .message = try std.fmt.allocPrint(a, "Container {s} is restarting, wait until the container is running", .{cid}) } },
            else => err,
        };
    };
    t.release(c);
    const got = target orelse return .{ .refused = .{ .status = 501, .message = "not supported by zig-runner yet: " ++
        "docker exec (this job's runner starts no exec)" } };
    return container_exec.start(a, s.io, got, r);
}

/// The exec's streams, both ways, until its stdout and stderr have ended or its helper has (what
/// is left in them then is taken); its helper waited for, and its code. `initial` is what the
/// client sent after the start's request, its stdin's first bytes; null for a detached exec, whose
/// client is gone. On the server's stop the exec is killed.
fn relayExec(s: *Server, fd: linux.fd_t, child: *std.process.Child, initial: ?[]const u8, tty: bool) i32 {
    var stdin_fd: linux.fd_t = if (child.stdin) |f| f.handle else -1;
    var out_fd: linux.fd_t = child.stdout.?.handle;
    var err_fd: linux.fd_t = child.stderr.?.handle;
    for ([_]linux.fd_t{ stdin_fd, out_fd, err_fd }) |f| if (f >= 0) container_exec.setNonblocking(f);
    const pid_rc = linux.pidfd_open(child.id.?, 0);
    const pidfd: linux.fd_t = if (linux.errno(pid_rc) == .SUCCESS) std.math.cast(linux.fd_t, pid_rc) orelse -1 else -1;
    defer if (pidfd >= 0) {
        _ = linux.close(pidfd);
    };
    var client_out = initial != null;
    var client_in = client_out and stdin_fd >= 0;
    var inbuf: [64 * 1024]u8 = undefined;
    var pending: []const u8 = &.{};
    if (initial) |bytes| if (stdin_fd >= 0 and bytes.len > 0) {
        const n = @min(bytes.len, inbuf.len);
        @memcpy(inbuf[0..n], bytes[0..n]);
        pending = inbuf[0..n];
    };
    var killed = false;
    var buf: [32 * 1024]u8 = undefined;
    const closeStdin = struct {
        fn f(child_: *std.process.Child, sfd: *linux.fd_t, io: std.Io) void {
            if (sfd.* < 0) return;
            if (child_.stdin) |file| file.close(io);
            child_.stdin = null;
            sfd.* = -1;
        }
    }.f;
    while (out_fd >= 0 or err_fd >= 0) {
        if (!client_in and pending.len == 0) closeStdin(child, &stdin_fd, s.io);
        var fds = [_]linux.pollfd{
            .{ .fd = if (client_in and pending.len == 0) fd else -1, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (pending.len > 0) stdin_fd else -1, .events = linux.POLL.OUT, .revents = 0 },
            .{ .fd = out_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = err_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (killed) -1 else s.wake_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
        };
        const rc = linux.poll(&fds, fds.len, -1);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => break,
        }
        if (fds[4].revents != 0) {
            // The job's API is stopping: the exec goes with it, as with its container.
            if (child.id) |pid| _ = linux.kill(pid, .KILL);
            killed = true;
            client_out = false;
            client_in = false;
        }
        if (fds[0].revents != 0) {
            const n = linux.recvfrom(fd, &inbuf, inbuf.len, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(n)) {
                .SUCCESS => if (n == 0) {
                    // The client's half-close: the exec's stdin ends.
                    client_in = false;
                } else {
                    pending = inbuf[0..n];
                },
                .INTR, .AGAIN => {},
                else => {
                    client_in = false;
                    client_out = false;
                },
            }
        }
        if (fds[1].revents != 0) {
            const n = linux.write(stdin_fd, pending.ptr, pending.len);
            switch (linux.errno(n)) {
                .SUCCESS => pending = pending[n..],
                .INTR, .AGAIN => {},
                // The exec does not read it any more.
                else => {
                    pending = &.{};
                    client_in = false;
                },
            }
        }
        inline for (.{ .{ 2, 1 }, .{ 3, 2 } }) |pair| {
            if (fds[pair[0]].revents != 0) {
                const which = if (pair[1] == 1) &out_fd else &err_fd;
                _ = relayRead(s, fd, which, &buf, @as(u8, if (tty) 0 else pair[1]), &client_out);
            }
        }
        if (fds[5].revents != 0) {
            // The helper has ended: what its exec (or what that left running) wrote by now is
            // taken, and nothing waits for more.
            for ([_]*linux.fd_t{ &out_fd, &err_fd }, [_]u8{ 1, 2 }) |which, stream| {
                while (which.* >= 0) if (!relayRead(s, fd, which, &buf, if (tty) 0 else stream, &client_out)) break;
            }
            break;
        }
    }
    closeStdin(child, &stdin_fd, s.io);
    const term = child.wait(s.io) catch return exec_not_started;
    return switch (term) {
        .exited => |c| c,
        .signal => |sig| 128 + std.math.lossyCast(i32, @backingInt(sig)),
        else => 128,
    };
}

/// One read of an exec's stream, sent on as one frame of `stream` (0: raw, a TTY's): false when
/// nothing more is there now. At its end `which` becomes -1.
fn relayRead(s: *Server, fd: linux.fd_t, which: *linux.fd_t, buf: []u8, stream: u8, client_out: *bool) bool {
    const n = linux.read(which.*, buf.ptr, buf.len);
    switch (linux.errno(n)) {
        .SUCCESS => {},
        .INTR => return true,
        .AGAIN => return false,
        // Its end: it is read no more (`child.wait` closes it).
        else => {
            which.* = -1;
            return false;
        },
    }
    if (n == 0) {
        which.* = -1;
        return false;
    }
    if (!client_out.*) return true;
    if (stream != 0) {
        var head: [8]u8 = .{ stream, 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u32, head[4..8], std.math.lossyCast(u32, n), .big);
        sendStream(s, fd, &head) catch {
            client_out.* = false;
            return true;
        };
    }
    sendStream(s, fd, buf[0..n]) catch {
        client_out.* = false;
    };
    return true;
}

/// `PUT /containers/{builder}/archive?path=/etc`: buildx's copy of the builder's BuildKit config,
/// taken when it sets nothing the build would do otherwise, its provenance environment kept for
/// the builder's builds (`api_buildx.readConfig`).
fn serveArchive(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff, prefix: []const u8) void {
    const at = (queryParam(a, h.query, "path") catch null) orelse "";
    if (!std.mem.eql(u8, at, "/etc") and !std.mem.eql(u8, at, "/etc/"))
        return finishWith(s, fd, a, req, failure(a, 501, std.fmt.allocPrint(a, "not supported by zig-runner yet: " ++
            "copying files to {s} in " ++ builder_container_hint, .{cleanText(a, at, 200) catch ""}) catch "not supported") catch Answer.oom, false);
    var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = s.cfg.limits.body_idle_ms };
    src.start(prefix);
    const got = smallBody(s, fd, a, req, &src, max_builder_body) catch return finishWith(s, fd, a, req, Answer.oom, false);
    const body = switch (got) {
        .answer => |x| return if (x.status != 0) finishWith(s, fd, a, req, x, false),
        .body => |b| b,
    };
    finishWith(s, fd, a, req, answerOrOom(a, archiveTo(a, s, h.target, body)), true);
}

/// `POST /images/load`: `docker load`, as `docker buildx build --load` on the docker-container
/// driver sends it: the tar BuildKit's `oci` or `docker` exporter made of a build of this job's
/// (`buildkit.exportLayout`). Its `index.json` is read as the tar streams by; each image it lists
/// is one of this job's builds by its manifest's digest, and is named as the layout names it.
/// Its blobs are passed over: the image is in the job's index already. A tar of any other
/// image is refused: the job's images are its builds and its pulls.
fn serveLoad(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, prefix: []const u8) void {
    var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = s.cfg.limits.body_idle_ms };
    src.start(prefix);
    var buf: [64 * 1024]u8 = undefined;
    var scan: api_buildx.TarScan = .init(a, &buf);
    const got: BodyError!void = if (receiveBody(&src, req, &scan.interface, s.cfg.limits.context_bytes)) |_|
        scan.interface.flush()
    else |e|
        e;
    got catch |e| return finishWith(s, fd, a, req, switch (e) {
        error.TooLarge => failure(a, 413, "the image's tar is over this job's limit") catch Answer.oom,
        error.Timeout => blk: {
            s.bump("timeouts");
            break :blk failure(a, 408, "the request's body stopped arriving") catch Answer.oom;
        },
        error.Malformed => failure(a, 400, "malformed chunked body") catch Answer.oom,
        error.WriteFailed => if (scan.bad) |why| failure(a, 400, why) catch Answer.oom else Answer.oom,
        error.Gone => return,
    }, false);
    finishWith(s, fd, a, req, answerOrOom(a, loadOf(s, a, &scan)), true);
}

fn loadOf(s: *Server, a: Allocator, scan: *const api_buildx.TarScan) !Answer {
    if (scan.bad) |why| return failure(a, 400, why);
    const not_built = "not supported by zig-runner yet: docker load of an image this job's buildx did not build " ++
        "(only --load on the docker-container driver loads, its build's own image)";
    if (scan.index.items.len == 0) return failure(a, 501, not_built);
    const named = (try api_buildx.indexImages(a, scan.index.items)) orelse return failure(a, 400, "the tar's index.json is not an OCI index");
    if (named.len == 0) return failure(a, 400, "the tar's index.json lists no image");
    var out: std.ArrayList(u8) = .empty;
    for (named) |n| {
        const id = id: {
            const st = &s.builders;
            st.lock(s.io);
            defer st.unlock(s.io);
            break :id try st.exportedImage(a, n.digest);
        } orelse return failure(a, 501, not_built);
        if (n.name.len == 0) {
            try out.appendSlice(a, try jsonLine(a, .{ .stream = try std.fmt.allocPrint(a, "Loaded image ID: {s}\n", .{id}) }));
            continue;
        }
        var nb: [400]u8 = undefined;
        const short = docker_images.normalize(&nb, n.name) catch return failure(a, 400, "invalid reference format");
        s.images.tag(id, short, "") catch |e| return imageFailure(a, e, short);
        try out.appendSlice(a, try jsonLine(a, .{ .stream = try std.fmt.allocPrint(a, "Loaded image: {s}\n", .{short}) }));
    }
    return .{ .status = 200, .body = out.items };
}

fn archiveTo(a: Allocator, s: *Server, name: []const u8, tar: []const u8) !Answer {
    const config = try api_buildx.readConfig(a, tar);
    if (config.refused) |why|
        return failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: {s}", .{why}));
    {
        const st = &s.builders;
        st.lock(s.io);
        defer st.unlock(s.io);
        const b = st.find(name) orelse return noSuchContainer(a, name);
        try b.setProvenanceEnv(s.gpa, config.provenance_env);
    }
    return .{ .status = 200, .body = "", .content_type = "text/plain; charset=utf-8" };
}

/// `/grpc` and `/session`: the connection upgraded to h2c (`101`), then BuildKit's
/// (`buildkit.zig`) until the client goes or the job ends.
fn serveUpgrade(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff, prefix: []const u8) void {
    if (!req.upgrade) return finishWith(s, fd, a, req, failure(a, 400, "BuildKit's endpoints are an upgrade " ++
        "to h2c (Connection: Upgrade, Upgrade: h2c)") catch Answer.oom, false);
    const head = if (h.kind == .session) buildkit.sessionHead(a, req.head) catch return else buildkit.SessionHead{};
    if (h.kind == .session and head.uuid.len == 0)
        return finishWith(s, fd, a, req, failure(a, 400, "a session needs its X-Docker-Expose-Session-Uuid") catch Answer.oom, false);
    sendAll(s, fd, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n", s.cfg.limits.write_ms) catch return;
    switch (h.kind) {
        .grpc => buildkit.serveGrpc(s, fd, prefix),
        else => buildkit.serveSession(s, fd, head, prefix),
    }
}

/// `answer`, counted as `serve` counts one, and the connection let go (what is left of a body
/// dropped).
fn finishWith(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, answer: Answer, body_read: bool) void {
    switch (answer.status) {
        501 => s.bump("unsupported"),
        400...403, 405...408, 410...428, 430...499 => s.bump("refused"),
        else => {},
    }
    const has_body = !body_read and (req.chunked or (req.content_length orelse 0) > 0);
    if (reply(s, fd, a, 400, answer, false, false) and has_body) drain(s, fd, s.cfg.limits);
}

fn answerOrOom(a: Allocator, r: anyerror!Answer) Answer {
    return r catch |e| if (e == error.OutOfMemory) Answer.oom else (failure(a, 500, @errorName(e)) catch Answer.oom);
}

/// `POST /containers/create`: its body (the container's JSON) read whole, checked, its image found
/// among the job's, and the container made. 404 `No such image` sends the CLI to pull it first.
fn serveCreate(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, query: []const u8, prefix: []const u8) void {
    var body: std.Io.Writer.Allocating = .init(a);
    var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = s.cfg.limits.body_idle_ms };
    src.start(prefix);
    receiveBody(&src, req, &body.writer, docker_containers.max_create_bytes) catch |e| {
        const answer: Answer = switch (e) {
            error.TooLarge => failure(a, 413, "the container's config is too large") catch Answer.oom,
            error.Timeout => blk: {
                s.bump("timeouts");
                break :blk failure(a, 408, "the container's config stopped arriving") catch Answer.oom;
            },
            error.Malformed => failure(a, 400, "malformed chunked body") catch Answer.oom,
            error.WriteFailed => Answer.oom,
            error.Gone => return,
        };
        return finishWith(s, fd, a, req, answer, false);
    };
    finishWith(s, fd, a, req, answerOrOom(a, createContainer(a, s, query, body.written(), fd)), true);
}

/// `fd` is the API's connection, whose peer a bind mount's source is seen by.
fn createContainer(a: Allocator, s: *Server, query: []const u8, body: []const u8, fd: linux.fd_t) !Answer {
    // buildx's builder and its GPU probe: recorded, never run.
    const asked = if (try queryParam(a, query, "name")) |n| (if (n.len > 0) n else null) else null;
    switch (try api_buildx.classify(a, asked, body)) {
        .other => {},
        .probe => {
            const id = s.containers.newId();
            s.builders.lock(s.io);
            defer s.builders.unlock(s.io);
            s.builders.addProbe(id) catch return failure(a, 500, "this job has as many GPU probes as it may");
            return .{ .status = 201, .body = try jsonLine(a, .{ .Id = &id, .Warnings = &[_][]const u8{} }) };
        },
        .builder => |spec| {
            const id = s.containers.newId();
            s.builders.lock(s.io);
            defer s.builders.unlock(s.io);
            _ = s.builders.add(id, spec, wallMs()) catch |e| return switch (e) {
                error.NameInUse => failure(a, 409, try std.fmt.allocPrint(a, "Conflict. The container name \"/{s}\" " ++
                    "is already in use. You have to remove (or rename) that container to be able to reuse that name.", .{spec.name})),
                error.Full => failure(a, 500, "this job has as many builders as it may: remove some first (docker buildx rm)"),
            };
            return .{ .status = 201, .body = try jsonLine(a, .{ .Id = &id, .Warnings = &[_][]const u8{} }) };
        },
        .refused => |why| return failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: {s}", .{why})),
    }
    // setup-qemu's tonistiigi/binfmt: answered from the host's handlers at its start, and its
    // other options checked as any container's are.
    const binfmt: ?api_binfmt.Command, const checked = switch (try api_binfmt.classify(a, body)) {
        .other => .{ null, body },
        .binfmt => |b| .{ b.command, b.body },
        .refused => |why| return failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: {s}", .{why})),
    };
    const req = switch (try docker_containers.parseCreate(a, checked)) {
        .ok => |r| r,
        .refused => |why| return failure(a, why.status, why.message),
    };
    if (req.devices.any()) {
        if (devices.whyNot("the container's", req.devices, s.devices, true)) |why| return failure(a, 400, why);
        var why: []const u8 = "";
        if (try devices.give(a, s.devices, req.devices, &why) == null)
            return failure(a, 400, try std.fmt.allocPrint(a, "the container's `--gpus` asks for {s}", .{why}));
    }
    if (try queryParam(a, query, "platform")) |p| if (!platformOk(p))
        return failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: a container for {s} on linux/{s}", .{ try cleanText(a, p, 64), archName() }));
    const name = if (try queryParam(a, query, "name")) |n| (if (n.len > 0) n else null) else null;
    if (s.cfg.scratch.len == 0) return failure(a, 500, "this job has no directory for its containers");
    const named = s.images.inspect(a, req.image) catch |e| {
        if (e == error.NoSuchImage) {
            var buf: [400]u8 = undefined;
            const shown = docker_images.normalize(&buf, req.image) catch req.image;
            return failure(a, 404, try std.fmt.allocPrint(a, "No such image: {s}", .{try cleanText(a, shown, 300)}));
        }
        return imageFailure(a, e, req.image);
    };
    const t = &s.containers;
    const id = t.newId();
    var cfg = try docker_containers.configFor(a, req, named.image, id[0..12]);
    cfg.binfmt = binfmt;
    if (binfmt != null and cfg.restart.kind != .no)
        return failure(a, 501, "not supported by zig-runner yet: a restart policy for " ++ "tonistiigi/binfmt, which is answered and not run");
    // The binds' sources, from the step that asked: closed here unless the container takes them.
    var trees: std.ArrayList(stepbind.Tree) = .empty;
    defer for (trees.items) |tree| tree.close();
    if (req.binds.len > 0) {
        const runner = s.cfg.runner orelse return failure(a, 501, "not supported by zig-runner yet: bind mounts " ++
            "where the job's containers are not run");
        const bind = runner.bindFn orelse return failure(a, 501, "not supported by zig-runner yet: bind mounts " ++
            "where the job's containers are not run");
        const caller = stepbind.Caller.of(fd) orelse return failure(a, 500, "the bind mount's asker is not known: the API's peer has no process");
        defer caller.close();
        for (req.binds) |b| switch (try bind(runner.ptr, a, caller, b)) {
            .tree => |tree| {
                errdefer tree.close();
                try trees.append(a, tree);
            },
            .refused => |why| return failure(a, why.status, why.message),
        };
        cfg.trees = trees.items;
    }
    const c = t.create(cfg, name, id, wallMs()) catch |e| return switch (e) {
        error.NameInUse => nameInUse(a, t, name.?),
        error.InvalidName => invalidName(a, name.?),
        error.Full => failure(a, 500, std.fmt.comptimePrint("this job has {d} containers, its most: remove some " ++
            "first", .{docker_containers.max_containers})),
        // Not Docker's 404: to the CLI a create's 404 is a missing image, which it goes and pulls.
        error.NoSuchNetwork => failure(a, 400, try std.fmt.allocPrint(a, "network {s} not found", .{
            for (req.joins) |j| {
                if ((try t.networkView(a, j.network)) == null) break try cleanText(a, j.network, 200);
            } else "of the container",
        })),
        // Two names of one network.
        error.AlreadyConnected => failure(a, 400, "the container is in one network twice"),
        error.VolumesFull => failure(a, 500, volumes_full),
        error.OutOfMemory => error.OutOfMemory,
        else => failure(a, 500, try std.fmt.allocPrint(a, "the container could not be made: {t}", .{e})),
    };
    // The container's now: closed when it goes (`Table.free`).
    trees.clearRetainingCapacity();
    t.release(c);
    return .{ .status = 201, .body = try jsonLine(a, .{ .Id = &id, .Warnings = req.warnings }) };
}

fn platformOk(p: []const u8) bool {
    if (p.len == 0 or std.mem.eql(u8, p, "linux")) return true;
    var buf: [32]u8 = undefined;
    const want = std.fmt.bufPrint(&buf, "linux/{s}", .{archName()}) catch return false;
    return std.mem.eql(u8, p, want);
}

/// The head of a streamed answer, written at once: the client knows the request is in hand
/// before it has anything else (`docker run` waits for its wait's and its attach's heads before it
/// starts the container).
fn sendHead(s: *Server, fd: linux.fd_t, a: Allocator, status: u16, content_type: []const u8, extra: []const u8) bool {
    const head = std.fmt.allocPrint(a, "HTTP/1.1 {d} {s}\r\nApi-Version: " ++ api_version ++ "\r\n" ++
        "Docker-Experimental: false\r\nOstype: linux\r\nServer: zig-runner (linux)\r\nContent-Type: {s}\r\n{s}\r\n", .{
        status, reasonOf(status), content_type, extra,
    }) catch return false;
    sendAll(s, fd, head, s.cfg.limits.write_ms) catch return false;
    return true;
}

/// Waits for a change of any container (`w`), the server's stop, or the client to go. False for
/// the last two: the answer ends there.
fn waitChange(s: *Server, w: linux.fd_t, fd: linux.fd_t) bool {
    return waitChangeFor(s, w, fd, -1);
}

/// `waitChange`, at most `ms` (-1 for no limit): true too when that has passed.
fn waitChangeFor(s: *Server, w: linux.fd_t, fd: linux.fd_t, ms: i32) bool {
    while (true) {
        var fds = [_]linux.pollfd{
            .{ .fd = w, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = s.wake_fd, .events = linux.POLL.IN, .revents = 0 },
            // Nothing asked of the client: its hang-up and errors are always told.
            .{ .fd = fd, .events = 0, .revents = 0 },
        };
        const rc = linux.poll(&fds, fds.len, ms);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        if (fds[1].revents != 0 or fds[2].revents != 0) return false;
        var drained: u64 = 0;
        _ = linux.read(w, std.mem.asBytes(&drained).ptr, @sizeOf(u64));
        return true;
    }
}

/// `POST /containers/{id}/wait?condition=`: the head at once, then `{"StatusCode": N}` once the
/// condition holds: `not-running` (the default), `next-exit` (the next end from now), `removed`.
fn serveWait(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff) void {
    const t = &s.containers;
    const c = t.find(h.target) catch return finishWith(s, fd, a, req, answerOrOom(a, noSuchContainer(a, h.target)), false);
    defer t.release(c);
    const cond = (queryParam(a, h.query, "condition") catch null) orelse "";
    const Cond = enum { not_running, next_exit, removed };
    const want: Cond = if (cond.len == 0 or std.mem.eql(u8, cond, "not-running")) .not_running else if (std.mem.eql(u8, cond, "next-exit"))
        .next_exit
    else if (std.mem.eql(u8, cond, "removed")) .removed else return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 400, "invalid condition: a wait's condition is not-running, next-exit or removed")), false);
    const w = t.watch() catch return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 500, "no eventfd for the wait")), false);
    defer t.unwatch(w);
    const exits0 = t.logState(c).exits;
    if (!sendHead(s, fd, a, 200, "application/json", "Transfer-Encoding: chunked\r\nConnection: close\r\n")) return;
    while (true) {
        const st = t.logState(c);
        const done = switch (want) {
            // One that runs again has ended too, as Docker tells it.
            .not_running => !st.live or st.exits > exits0,
            .next_exit => st.exits > exits0,
            .removed => st.removed,
        };
        if (done) break;
        if (!waitChange(s, w, fd)) return;
    }
    const snap = t.snapshot(a, c) catch return;
    const body = (if (snap.failure.len > 0)
        jsonLine(a, .{ .StatusCode = snap.exit_code, .Error = .{ .Message = snap.failure } })
    else
        jsonLine(a, .{ .StatusCode = snap.exit_code })) catch return;
    const chunk = std.fmt.allocPrint(a, "{x}\r\n{s}\r\n0\r\n\r\n", .{ body.len, body }) catch return;
    // The status is the last the client is sent: one that has gone has nothing more to miss.
    sendAll(s, fd, chunk, s.cfg.limits.write_ms) catch return;
}

/// How a stream of a container's output goes on once it has sent what there is.
const Follow = enum {
    /// It ends: `docker logs`.
    no,
    /// Until the container has ended, or at once when it is not running: `docker logs -f`. One
    /// that runs again has ended too: Compose follows each of its runs in turn.
    while_live,
    /// Until the container has ended after this began, or is removed: an attach, which may come
    /// before the start (`docker run` attaches first).
    next_exit,
};

const StreamOpts = struct {
    from: u64,
    stdout: bool,
    stderr: bool,
    follow: Follow,
    exits0: u32,
    /// `--timestamps`: each line begins with when it came.
    timestamps: bool = false,
    /// `--since`: only what came from this moment on, in nanoseconds since the epoch.
    since: ?i128 = null,
    /// `--tail N`: only the last N lines of what there is when it begins.
    tail: ?u64 = null,
    /// A TTY container's (`docker run -t`): its output as it is, with no frame headers, as
    /// Docker sends a TTY's one stream.
    raw: bool = false,

    fn wants(o: StreamOpts, f: LogFrame) bool {
        if (o.since) |from| if (@as(i128, f.ms) * std.time.ns_per_ms < from) return false;
        return if (f.stream == 1) o.stdout else o.stderr;
    }
};

/// A frame of a container's log: its head, and where in the log its bytes are.
const LogFrame = struct { stream: u8, ms: i64, body: u64, end: u64 };

/// The frame of `c`'s log at `pos`, below `size`; null when it cannot be read.
fn headAt(c: *const docker_containers.Container, pos: u64, size: u64) ?LogFrame {
    var buf: [docker_containers.frame_head]u8 = undefined;
    if (docker_containers.readLog(c, &buf, pos, size).len < buf.len) return null;
    const head = docker_containers.frameHead(&buf);
    if (head.stream != 1 and head.stream != 2) return null;
    return .{ .stream = head.stream, .ms = head.ms, .body = pos + buf.len, .end = pos + buf.len + head.len };
}

/// The head of Docker's frame of `len` bytes.
fn streamHead(stream: u8, len: u64) [8]u8 {
    var head: [8]u8 = .{ stream, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u32, head[4..8], std.math.lossyCast(u32, len), .big);
    return head;
}

/// `bytes` of `f`'s with the frame's time before each line that begins in them, a frame a line.
fn sendStamped(s: *Server, fd: linux.fd_t, raw: bool, f: LogFrame, bytes: []const u8, mid_line: *bool) !void {
    var stamp_buf: [40]u8 = undefined;
    const stamp = timefmt.isoTime7Buf(&stamp_buf, f.ms);
    var rest = bytes;
    while (rest.len > 0) {
        const line = rest[0 .. (std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len - 1) + 1];
        rest = rest[line.len..];
        const at: []const u8 = if (mid_line.*) "" else stamp;
        const space: []const u8 = if (mid_line.*) "" else " ";
        if (!raw) try sendStream(s, fd, &streamHead(f.stream, at.len + space.len + line.len));
        for ([_][]const u8{ at, space, line }) |part| if (part.len > 0) try sendStream(s, fd, part);
        mid_line.* = line[line.len - 1] != '\n';
    }
}

/// A container's output from `opts.from`, frame by frame as its log has it, the streams not asked
/// for left out; then, as `opts.follow` says, what comes. Returns when it is done, the client has
/// gone, or the server stops.
fn streamFrames(s: *Server, fd: linux.fd_t, c: *docker_containers.Container, opts: StreamOpts) void {
    const t = &s.containers;
    const w: ?linux.fd_t = if (opts.follow == .no) null else (t.watch() catch return);
    defer if (w) |x| t.unwatch(x);
    var pos = opts.from;
    var skip: u64 = 0;
    if (opts.tail) |n| {
        const lines = countLines(c, opts, t.logState(c).size);
        skip = lines -| n;
    }
    var buf: [64 * 1024]u8 = undefined;
    // Whether stdout's and stderr's last byte sent was no line's end.
    var mid_line: [2]bool = .{ false, false };
    while (true) {
        const st = t.logState(c);
        while (pos < st.size) {
            const head = headAt(c, pos, st.size) orelse return;
            const body_end = head.end;
            pos = body_end;
            if (!opts.wants(head)) continue;
            var from = head.body;
            // `--tail`: the lines before the last N are skipped, a frame cut where they end.
            while (skip > 0 and from < body_end) {
                const got = docker_containers.readLog(c, &buf, from, body_end);
                if (got.len == 0) return;
                var i: usize = 0;
                while (i < got.len and skip > 0) : (i += 1) {
                    if (got[i] == '\n') skip -= 1;
                }
                from += i;
            }
            if (from >= body_end) continue;
            if (!opts.raw and !opts.timestamps) sendStream(s, fd, &streamHead(head.stream, body_end - from)) catch return;
            while (from < body_end) {
                const got = docker_containers.readLog(c, &buf, from, body_end);
                if (got.len == 0) return;
                if (opts.timestamps) {
                    sendStamped(s, fd, opts.raw, head, got, &mid_line[head.stream - 1]) catch return;
                } else sendStream(s, fd, got) catch return;
                from += got.len;
            }
        }
        const done = switch (opts.follow) {
            .no => true,
            // Everything it wrote is in the log before its state changes (`Table.finish`).
            .while_live => !st.live or st.exits > opts.exits0,
            .next_exit => st.exits > opts.exits0 or (!st.live and st.removed),
        };
        if (done) return;
        if (!waitChange(s, w.?, fd)) return;
    }
}

/// The lines of the streams `opts` asks for in the first `size` bytes of the log, from
/// `opts.from`.
fn countLines(c: *docker_containers.Container, opts: StreamOpts, size: u64) u64 {
    var buf: [64 * 1024]u8 = undefined;
    var pos = opts.from;
    var lines: u64 = 0;
    while (pos < size) {
        const head = headAt(c, pos, size) orelse break;
        var at = head.body;
        const end = head.end;
        pos = end;
        if (!opts.wants(head)) continue;
        while (at < end) {
            const got = docker_containers.readLog(c, &buf, at, end);
            if (got.len == 0) return lines;
            lines += std.mem.count(u8, got, "\n");
            at += got.len;
        }
    }
    return lines;
}

/// The query's `name` as Docker's boolean, `default` when it is not there.
fn flag(a: Allocator, query: []const u8, name: []const u8, default: bool) bool {
    const v = (queryParam(a, query, name) catch return default) orelse return default;
    return isTrue(v);
}

/// `POST /containers/{id}/attach`: the connection hijacked (`101 UPGRADED`), then the container's
/// output as Docker's multiplexed stream (8-byte frames, stdout 1 and stderr 2; a TTY container's
/// as it is, one stream) from now on (all of it with `logs=1`) to its end. The CLI's `docker run`
/// attaches before it starts the container.
fn serveAttach(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff) void {
    const t = &s.containers;
    const c = t.find(h.target) catch return finishWith(s, fd, a, req, answerOrOom(a, noSuchContainer(a, h.target)), false);
    defer t.release(c);
    const logs = flag(a, h.query, "logs", false);
    const stream = flag(a, h.query, "stream", false);
    const snap = t.snapshot(a, c) catch return finishWith(s, fd, a, req, Answer.oom, false);
    if (snap.state == .exited and stream and !logs)
        return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 409, "You cannot attach to a stopped container, start it first")), false);
    if (snap.restarting) return finishWith(s, fd, a, req, answerOrOom(a, isRestarting(a, &c.id)), false);
    const st = t.logState(c);
    const tty = c.config.tty;
    const ok = if (req.upgrade)
        sendHead(s, fd, a, 101, streamType(tty), "Connection: Upgrade\r\nUpgrade: tcp\r\n")
    else
        sendHead(s, fd, a, 200, "application/vnd.docker.raw-stream", "Connection: close\r\n");
    if (!ok) return;
    streamFrames(s, fd, c, .{
        .raw = tty,
        .from = if (logs) 0 else st.size,
        .stdout = flag(a, h.query, "stdout", false),
        .stderr = flag(a, h.query, "stderr", false),
        .follow = if (stream) .next_exit else .no,
        .exits0 = st.exits,
    });
}

/// The media type of a container's output: a TTY's one stream as it is, else Docker's frames.
fn streamType(tty: bool) []const u8 {
    return if (tty) "application/vnd.docker.raw-stream" else "application/vnd.docker.multiplexed-stream";
}

/// `GET /containers/{id}/logs`: the container's output as Docker's multiplexed stream (a TTY
/// container's as it is, one stream), the
/// streams asked for, `--tail N` lines, and with `-f` what comes until it ends.
fn serveLogs(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff) void {
    const t = &s.containers;
    const c = t.find(h.target) catch return finishWith(s, fd, a, req, answerOrOom(a, noSuchContainer(a, h.target)), false);
    defer t.release(c);
    const out = flag(a, h.query, "stdout", false);
    const err = flag(a, h.query, "stderr", false);
    if (!out and !err)
        return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 400, "Bad parameters: you must choose at least one stream")), false);
    if (flag(a, h.query, "details", false))
        return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 501, "not supported by zig-runner yet: docker logs --details")), false);
    const until = (queryParam(a, h.query, "until") catch null) orelse "";
    if (until.len > 0 and !std.mem.eql(u8, until, "0"))
        return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 501, "not supported by zig-runner yet: docker logs --until")), false);
    const since_text = (queryParam(a, h.query, "since") catch null) orelse "";
    const since: ?i128 = if (since_text.len == 0) null else api_events.momentOf(since_text) orelse
        return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 400, notAMoment(a, "since", since_text) catch "since is no time")), false);
    var tail: ?u64 = null;
    const tail_text = (queryParam(a, h.query, "tail") catch null) orelse "";
    if (tail_text.len > 0 and !std.mem.eql(u8, tail_text, "all")) {
        const n = std.fmt.parseInt(i64, tail_text, 10) catch
            return finishWith(s, fd, a, req, answerOrOom(a, failure(a, 400, "the tail is not a number of lines or all")), false);
        if (n >= 0) tail = std.math.cast(usize, n) orelse std.math.maxInt(usize);
    }
    const tty = c.config.tty;
    if (!sendHead(s, fd, a, 200, streamType(tty), "Connection: close\r\n")) return;
    streamFrames(s, fd, c, .{
        .raw = tty,
        .from = 0,
        .stdout = out,
        .stderr = err,
        .follow = if (flag(a, h.query, "follow", false)) .while_live else .no,
        .exits0 = t.logState(c).exits,
        .timestamps = flag(a, h.query, "timestamps", false),
        .since = since,
        .tail = tail,
    });
}

/// `POST /images/create?fromImage=&tag=`: `docker pull`, by the runner (`Runner.pullFn`), the
/// image then the job's under its name. The answer is Docker's stream of JSON messages.
fn servePull(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, query: []const u8) void {
    const answer = pullOf(s, fd, a, req, query) catch |e| answerOrOom(a, e);
    if (answer) |x| finishWith(s, fd, a, req, x, false);
}

/// What `servePull` answers instead of the pull's stream, or null once the stream was the answer.
fn pullOf(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, query: []const u8) !?Answer {
    const runner = s.cfg.runner orelse return try failure(a, 501, "not supported by zig-runner yet: docker pull " ++
        "(this job's API has no runner)");
    if (try queryParam(a, query, "fromSrc")) |src| if (src.len > 0)
        return try failure(a, 501, "not supported by zig-runner yet: importing an image (docker import)");
    const from = (try queryParam(a, query, "fromImage")) orelse "";
    const tag = (try queryParam(a, query, "tag")) orelse "";
    if (from.len == 0) return try failure(a, 400, "a pull names no image (fromImage)");
    if (std.mem.indexOfScalar(u8, from, '@') != null or std.mem.indexOfScalar(u8, tag, ':') != null)
        return try failure(a, 501, "not supported by zig-runner yet: pulling an image by its digest; the job's " ++
            "images are named by tag, with no digests");
    if (try queryParam(a, query, "platform")) |p| if (!platformOk(p))
        return try failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: pulling for {s} on linux/{s}", .{ try cleanText(a, p, 64), archName() }));
    const last = if (std.mem.lastIndexOfScalar(u8, from, '/')) |i| i + 1 else 0;
    const has_tag = std.mem.indexOfScalarPos(u8, from, last, ':') != null;
    const ref = if (tag.len > 0 and !has_tag) try std.fmt.allocPrint(a, "{s}:{s}", .{ from, tag }) else from;
    var buf: [400]u8 = undefined;
    const name = try a.dupe(u8, docker_images.normalize(&buf, ref) catch
        return try failure(a, 400, try std.fmt.allocPrint(a, "invalid reference format: {s}", .{try cleanText(a, ref, 300)})));
    _ = s.counters.pulls.fetchAdd(1, .acq_rel);
    var stream: BuildStream = .{ .s = s, .fd = fd, .stopping = runner.stopping };
    defer stream.deinit();
    if (!stream.begin()) return null;
    const colon = std.mem.lastIndexOfScalar(u8, name, ':').?;
    stream.send(.{ .status = try std.fmt.allocPrint(a, "Pulling from {s}", .{name[0..colon]}), .id = name[colon + 1 ..] });
    const built = runner.pullFn(runner.ptr, a, name, authOf(a, req.registry_auth), stream.progress()) catch |e|
        Built{ .failed = try failedBy(a, "the pull", e) };
    switch (built) {
        .failed => |why| stream.fail(why),
        .image => |img| {
            if (s.images.put(img, name)) |_| {
                stream.send(.{ .status = try std.fmt.allocPrint(a, "Status: Downloaded newer image for {s}", .{name}) });
            } else |e| stream.fail(if (e == error.Full) "this job's images are at their limit: remove some first" else @errorName(e));
        },
    }
    return stream.end();
}

/// `X-Registry-Auth`: base64 (URL-safe, padded or not) of `{"username","password"}`, or of an
/// `auth` that is base64 of `user:password`. Null when there is none or it cannot be read.
fn authOf(a: Allocator, header: []const u8) ?Auth {
    if (header.len == 0) return null;
    const json = decodeBase64(a, header) orelse return null;
    const Fields = struct { username: []const u8 = "", password: []const u8 = "", auth: []const u8 = "" };
    const f = std.json.parseFromSliceLeaky(Fields, a, json, .{ .ignore_unknown_fields = true }) catch return null;
    if (f.username.len > 0) return .{ .username = f.username, .password = f.password };
    if (f.auth.len == 0) return null;
    const pair = decodeBase64(a, f.auth) orelse return null;
    const colon = std.mem.indexOfScalar(u8, pair, ':') orelse return null;
    return .{ .username = pair[0..colon], .password = pair[colon + 1 ..] };
}

fn decodeBase64(a: Allocator, text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "=");
    // Either alphabet: the CLI writes the URL-safe one.
    const std_text = a.dupe(u8, trimmed) catch return null;
    for (std_text) |*ch| switch (ch.*) {
        '-' => ch.* = '+',
        '_' => ch.* = '/',
        else => {},
    };
    const dec = std.base64.standard_no_pad.Decoder;
    const n = dec.calcSizeForSlice(std_text) catch return null;
    const out = a.alloc(u8, n) catch return null;
    dec.decode(out, std_text) catch return null;
    return out;
}

// --- push ---

/// `POST /images/{name}/push?tag=`: `docker push`, by the runner (`Runner.pushFn`, over
/// `oci/push.zig`), of the job's image `name:tag`, or of every tag of `name` when there is no tag
/// (`docker push --all-tags`). The answer is Docker's stream of JSON messages: `The push refers to
/// repository [...]`, then each blob's `Preparing`, `Layer already exists`, `Mounted from <repo>`,
/// `Pushing` (with its `progressDetail`) and `Pushed`, and for each tag
/// `<tag>: digest: <digest> size: <size>` with an `aux` saying the same, or an `errorDetail`.
fn servePush(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff) void {
    const answer = pushOf(s, fd, a, req, h) catch |e| answerOrOom(a, e);
    if (answer) |x| finishWith(s, fd, a, req, x, false);
}

/// What `servePush` answers instead of the push's stream, or null once the stream was the answer.
fn pushOf(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff) !?Answer {
    const runner = s.cfg.runner orelse return try failure(a, 501, "not supported by zig-runner " ++
        "yet: docker push (this job's API has no runner)");
    if (try queryParam(a, h.query, "platform")) |p| if (!pushPlatformOk(a, p))
        return try failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: " ++
            "pushing for the platform {s}; this job's images are linux/{s}", .{
            try cleanText(a, p, 128), archName(),
        }));
    // Never echoed: what is wrong with it is said, never what it holds.
    const creds = registry.parseRegistryAuth(a, req.registry_auth) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.BadRegistryAuth => return try failure(a, 400, "the X-Registry-Auth header is not " ++
            "base64 of Docker's JSON credentials (docker login's)"),
    };
    const tag = (try queryParam(a, h.query, "tag")) orelse "";
    const asked = if (tag.len == 0) h.target else try std.fmt.allocPrint(a, "{s}:{s}", .{
        h.target, tag,
    });
    const shown = try cleanText(a, asked, 300);
    const invalid = try std.fmt.allocPrint(a, "invalid reference format: {s}", .{shown});
    // A tag in the name and another in the query is no reference; a digest names no image here.
    const tag_twice = tag.len > 0 and docker_images.hasTag(h.target);
    const digest = std.mem.indexOfScalar(u8, asked, '@') != null;
    if (tag_twice or digest) return try failure(a, 400, invalid);
    var buf: [400]u8 = undefined;
    const normal = docker_images.normalize(&buf, asked) catch return try failure(a, 400, invalid);
    const one = try a.dupe(u8, normal);
    // Without a tag, `--all-tags`: every tag of the repository.
    const tags: []const docker_images.Index.Tagged = if (!docker_images.hasTag(asked))
        s.images.inRepository(a, asked) catch |e| return try imageFailure(a, e, shown)
    else if (s.images.inspect(a, one)) |named|
        try a.dupe(docker_images.Index.Tagged, &.{.{ .name = one, .image = named.image }})
    else |e| switch (e) {
        error.NoSuchImage => &.{},
        else => return try imageFailure(a, e, shown),
    };
    // Docker's words, which the CLI shows as they are.
    if (tags.len == 0) return try failure(a, 404, try std.fmt.allocPrint(a, "An image does not " ++
        "exist locally with the tag: {s}", .{one[0..std.mem.lastIndexOfScalar(u8, one, ':').?]}));
    const ref = registry.parseRef(a, tags[0].name) catch return try failure(a, 400, invalid);

    var stream: BuildStream = .{ .s = s, .fd = fd, .stopping = runner.stopping };
    defer stream.deinit();
    if (!stream.begin()) return null;
    stream.send(.{ .status = try std.fmt.allocPrint(a, "The push refers to repository [{s}/{s}]", .{
        ref.registry, ref.repository,
    }) });
    var said: PushSaid = .{ .stream = &stream };
    for (tags) |t| {
        _ = s.counters.pushes.fetchAdd(1, .acq_rel);
        const pushed = runner.pushFn(runner.ptr, a, .{
            .image = t.image,
            .target = t.name,
            .creds = creds,
            .progress = said.progress(),
        }) catch |e| Pushed{ .failed = try failedBy(a, "the push", e) };
        switch (pushed) {
            .failed => |why| {
                stream.fail(why);
                break;
            },
            .pushed => |p| {
                const name = t.name[std.mem.lastIndexOfScalar(u8, t.name, ':').? + 1 ..];
                stream.send(.{ .status = try std.fmt.allocPrint(a, "{s}: digest: {s} size: {d}", .{
                    name, p.digest, p.size,
                }) });
                stream.send(.{
                    .progressDetail = empty_object,
                    .aux = .{ .Tag = name, .Digest = p.digest, .Size = p.size },
                });
            },
        }
    }
    return stream.end();
}

/// `POST /auth`: `docker login`, which asks whether the registry takes the credentials and then
/// keeps them itself, in the job's own files.
fn serveLogin(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, prefix: []const u8) void {
    var src: BodySource = .{ .s = s, .fd = fd, .idle_ms = s.cfg.limits.body_idle_ms };
    src.start(prefix);
    const got = smallBody(s, fd, a, req, &src, 64 << 10) catch return finishWith(s, fd, a, req, Answer.oom, false);
    const body = switch (got) {
        .answer => |x| return if (x.status != 0) finishWith(s, fd, a, req, x, false),
        .body => |b| b,
    };
    finishWith(s, fd, a, req, answerOrOom(a, loginOf(s, a, body)), true);
}

fn loginOf(s: *Server, a: Allocator, body: []const u8) !Answer {
    const runner = s.cfg.runner orelse return failure(a, 501, "not supported by zig-runner " ++
        "yet: docker login (this job's API has no runner)");
    const To = struct { serveraddress: []const u8 = "" };
    const malformed = "the login is not Docker's JSON credentials";
    const to = std.json.parseFromSliceLeaky(To, a, body, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) e else failure(a, 400, malformed);
    const given = registry.parseAuthConfig(a, body) catch |e| return switch (e) {
        error.OutOfMemory => e,
        error.BadRegistryAuth => failure(a, 400, malformed),
    };
    const creds = given orelse return failure(a, 400, "the login has no user name or password");
    const server = registry.parseServer(to.serveraddress) catch
        return failure(a, 400, try std.fmt.allocPrint(a, "not a registry: {s}", .{try cleanText(a, to.serveraddress, 200)}));
    const done = runner.loginFn(runner.ptr, a, .{ .server = server, .creds = creds }) catch |e|
        Login{ .failed = try failedBy(a, "the login", e) };
    return switch (done) {
        .ok => .{ .status = 200, .body = try jsonLine(a, .{ .Status = "Login Succeeded", .IdentityToken = "" }) },
        .refused => |why| failure(a, 401, why),
        .unsupported => |why| failure(a, 501, why),
        .failed => |why| failure(a, 500, why),
    };
}

// --- save ---

/// `GET /images/get?names=` (the Docker client's `ImageSave`: `docker save`, grype's `docker:`
/// source) and `GET /images/{name}/get`: the job's image as the tar Docker 25 and later write, an
/// OCI image layout (`blobs/sha256/*`, `index.json`, `oci-layout`) with Docker's `manifest.json`
/// (`oci/push.zig`'s `Layout`, the blobs a push sends: its layers gzip-compressed, as the
/// containerd store saves them). Each name is a tag, a repository (every tag of it, as Docker
/// saves them) or an ID. The tar streams from the image store as it is read, a chunk at a time;
/// only the job's own images are saved, others are Docker's `No such image`.
fn serveSave(s: *Server, fd: linux.fd_t, a: Allocator, req: Request, h: Handoff) void {
    const answer = saveOf(s, fd, a, h) catch |e| answerOrOom(a, e);
    if (answer) |x| finishWith(s, fd, a, req, x, false);
}

/// What `serveSave` answers instead of the tar, or null once the tar was the answer.
fn saveOf(s: *Server, fd: linux.fd_t, a: Allocator, h: Handoff) !?Answer {
    const runner = s.cfg.runner orelse return try failure(a, 501, "not supported by zig-runner " ++
        "yet: docker save (this job's API has no runner)");
    if (try queryParam(a, h.query, "platform")) |p| if (!pushPlatformOk(a, p))
        return try failure(a, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: " ++
            "saving for the platform {s}; this job's images are linux/{s}", .{
            try cleanText(a, p, 128), archName(),
        }));
    var asked: std.ArrayList([]const u8) = .empty;
    if (h.target.len > 0) try asked.append(a, h.target);
    var params = std.mem.splitScalar(u8, h.query, '&');
    while (params.next()) |p| {
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        if (std.mem.eql(u8, p[0..eq], "names")) try asked.append(a, try percentDecode(a, p[eq + 1 ..]));
    }
    if (asked.items.len == 0) return try failure(a, 400, "docker save names no image");

    var img: ?*const docker_images.Image = null;
    var tags: std.ArrayList([]const u8) = .empty;
    for (asked.items) |name| {
        // A repository without a tag: every tag of it. Else a tag, or an ID (no name saved).
        const in_repo: []const docker_images.Index.Tagged = if (!docker_images.hasTag(name) and
            std.mem.indexOfScalar(u8, name, '@') == null)
            s.images.inRepository(a, name) catch &.{}
        else
            &.{};
        var these: std.ArrayList(docker_images.Index.Tagged) = .empty;
        try these.appendSlice(a, in_repo);
        if (these.items.len == 0) {
            const named = s.images.inspect(a, name) catch |e| return try imageFailure(a, e, name);
            var buf: [400]u8 = undefined;
            const as_tag: ?[]const u8 = docker_images.normalize(&buf, name) catch null;
            const tagged = if (as_tag) |t| for (named.tags) |have| {
                if (std.mem.eql(u8, have, t)) break true;
            } else false else false;
            try these.append(a, .{ .name = if (tagged) try a.dupe(u8, as_tag.?) else "", .image = named.image });
        }
        for (these.items) |t| {
            if (img) |have| if (have != t.image) return try failure(a, 501, "not supported by zig-runner " ++
                "yet: docker save of more than one image in one tar (save each on its own)");
            img = t.image;
            if (t.name.len == 0) continue;
            for (tags.items) |have| {
                if (std.mem.eql(u8, have, t.name)) break;
            } else try tags.append(a, t.name);
        }
    }
    // The index names them in full (`docker.io/library/app:v1`), as Docker's containerd store does.
    var full: std.ArrayList([]const u8) = .empty;
    for (tags.items) |t| {
        const ref = registry.parseRef(a, t) catch return try failure(a, 400, try std.fmt.allocPrint(a, "invalid reference format: {s}", .{try cleanText(a, t, 300)}));
        try full.append(a, try std.fmt.allocPrint(a, "{s}/{s}:{s}", .{ ref.registry, ref.repository, ref.tag }));
    }
    const laid = runner.layoutFn(runner.ptr, a, .{ .image = img.?, .names = full.items, .docker = true }) catch |e|
        return try failure(a, 500, try failedBy(a, "the image's tar", e));
    var l = switch (laid) {
        .failed => |why| return try failure(a, 500, why),
        .laid => |l| l,
    };
    defer l.deinit();
    l.docker_manifest = try oci_push.dockerManifest(a, l.blobs[0 .. l.blobs.len - 2], l.config, tags.items);

    if (!sendHead(s, fd, a, 200, "application/x-tar", "Transfer-Encoding: chunked\r\nConnection: close\r\n")) return null;
    var buf: [64 * 1024]u8 = undefined;
    var out: ChunkedOut = .init(s, fd, &buf);
    // A tar cut short is all a client can be told: no last chunk, so it is no tar.
    l.write(&out.interface) catch return null;
    out.interface.flush() catch return null;
    sendStream(s, fd, "0\r\n\r\n") catch return null;
    return null;
}

/// A chunked answer's body as a writer: each buffer's worth one chunk.
const ChunkedOut = struct {
    s: *Server,
    fd: linux.fd_t,
    interface: std.Io.Writer,

    fn init(s: *Server, fd: linux.fd_t, buffer: []u8) ChunkedOut {
        return .{ .s = s, .fd = fd, .interface = .{ .buffer = buffer, .vtable = &.{ .drain = drainOut } } };
    }

    fn chunk(c: *ChunkedOut, bytes: []const u8) std.Io.Writer.Error!void {
        // An empty chunk is the body's end: never one before it.
        if (bytes.len == 0) return;
        var head: [20]u8 = undefined;
        const h = std.fmt.bufPrint(&head, "{x}\r\n", .{bytes.len}) catch return error.WriteFailed;
        sendStream(c.s, c.fd, h) catch return error.WriteFailed;
        sendStream(c.s, c.fd, bytes) catch return error.WriteFailed;
        sendStream(c.s, c.fd, "\r\n") catch return error.WriteFailed;
    }

    fn drainOut(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const c: *ChunkedOut = @fieldParentPtr("interface", w);
        try c.chunk(w.buffered());
        w.end = 0;
        const last = data[data.len - 1];
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try c.chunk(d);
            n += d.len;
        }
        for (0..splat) |_| try c.chunk(last);
        return n + last.len * splat;
    }
};

/// A push's `platform` (API 1.46: JSON of an OCI platform), which may only name what the job's
/// images are: this machine's linux. A field not known here (a variant, an OS version) is not one
/// to ignore, so it is refused.
fn pushPlatformOk(a: Allocator, text: []const u8) bool {
    if (text.len == 0 or std.mem.eql(u8, text, "{}")) return true;
    const P = struct { os: []const u8 = "", architecture: []const u8 = "" };
    const p = std.json.parseFromSliceLeaky(P, a, text, .{}) catch return false;
    return (p.os.len == 0 or std.mem.eql(u8, p.os, "linux")) and
        (p.architecture.len == 0 or std.mem.eql(u8, p.architecture, archName()));
}

/// A push's blobs, as Docker says them: one message each time one moves on, under its short
/// digest (`registry.Progress`).
const PushSaid = struct {
    stream: *BuildStream,

    fn progress(p: *PushSaid) registry.Progress {
        return .{ .ptr = p, .eventFn = event };
    }

    fn event(ptr: *anyopaque, e: registry.Progress.Event) void {
        const p: *PushSaid = @ptrCast(@alignCast(ptr));
        const st = p.stream;
        var buf: [320]u8 = undefined;
        const status = switch (e.what) {
            .preparing => "Preparing",
            .exists => "Layer already exists",
            .mounted => std.fmt.bufPrint(&buf, "Mounted from {s}", .{e.from}) catch
                "Mounted from another repository",
            .pushing => return st.send(.{
                .status = "Pushing",
                .progressDetail = .{ .current = e.bytes, .total = e.total },
                .id = e.digest,
            }),
            .pushed => "Pushed",
        };
        st.send(.{ .status = status, .progressDetail = empty_object, .id = e.digest });
    }
};

/// `value` as JSON and a newline, as Docker's daemon writes its answers.
fn jsonLine(a: Allocator, value: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(value, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

/// `{}` where a struct's field must be an object and an empty tuple would be `[]`.
const empty_object = struct {}{};

fn archName() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        else => @tagName(builtin.cpu.arch),
    };
}

fn kernelOf() struct { release: [64:0]u8, host: [64:0]u8 } {
    var u: linux.utsname = undefined;
    if (linux.errno(linux.uname(&u)) != .SUCCESS) return .{ .release = @splat(0), .host = @splat(0) };
    return .{ .release = u.release, .host = u.nodename };
}

fn cstr(buf: *const [64:0]u8) []const u8 {
    return std.mem.sliceTo(buf, 0);
}

fn versionJson(a: Allocator, cfg: Config) ![]const u8 {
    const k = kernelOf();
    const kernel = cstr(&k.release);
    const version = std.mem.trimStart(u8, cfg.version, "v");
    const details = .{
        .ApiVersion = api_version,
        .Arch = archName(),
        .BuildTime = "",
        .Experimental = "false",
        .GitCommit = "",
        .GoVersion = "",
        .KernelVersion = kernel,
        .MinAPIVersion = min_api_version,
        .Os = "linux",
    };
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(.{
        .Platform = .{ .Name = "zig-runner" },
        .Components = .{.{ .Name = "Engine", .Version = version, .Details = details }},
        .Version = version,
        .ApiVersion = api_version,
        .MinAPIVersion = min_api_version,
        .GitCommit = "",
        .GoVersion = "",
        .Os = "linux",
        .Arch = archName(),
        .KernelVersion = kernel,
        .BuildTime = "",
    }, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

fn infoJson(a: Allocator, cfg: Config) ![]const u8 {
    const k = kernelOf();
    var si: linux.Sysinfo = undefined;
    const mem: u64 = if (linux.errno(linux.sysinfo(&si)) == .SUCCESS) @as(u64, si.totalram) * si.mem_unit else 0;
    const cpus: usize = std.Thread.getCpuCount() catch 1;
    const version = std.mem.trimStart(u8, cfg.version, "v");
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const secs: std.time.epoch.EpochSeconds = .{ .secs = std.math.lossyCast(u64, ts.sec) };
    const day = secs.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const clock = secs.getDaySeconds();
    const now_text = try std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        day.year,                month.month.numeric(),      month.day_index + 1,
        clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
    });
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(.{
        .ID = cfg.job,
        .Containers = 0,
        .ContainersRunning = 0,
        .ContainersPaused = 0,
        .ContainersStopped = 0,
        .Images = 0,
        .Driver = "overlay2",
        .DriverStatus = [_][2][]const u8{},
        .Plugins = .{
            .Volume = [_][]const u8{"local"},
            .Network = [_][]const u8{"bridge"},
            .Authorization = null,
            .Log = [_][]const u8{"local"},
        },
        .MemoryLimit = true,
        .SwapLimit = false,
        .CpuCfsPeriod = true,
        .CpuCfsQuota = true,
        .CPUShares = true,
        .CPUSet = true,
        .PidsLimit = true,
        .IPv4Forwarding = true,
        .Debug = false,
        .NFd = 0,
        .OomKillDisable = true,
        .NGoroutines = 0,
        .SystemTime = now_text,
        .LoggingDriver = "local",
        .CgroupDriver = "cgroupfs",
        .CgroupVersion = "2",
        .NEventsListener = 0,
        .KernelVersion = cstr(&k.release),
        .OperatingSystem = "zig-runner",
        .OSVersion = "",
        .OSType = "linux",
        .Architecture = if (builtin.cpu.arch == .x86_64) "x86_64" else if (builtin.cpu.arch == .aarch64) "aarch64" else archName(),
        .IndexServerAddress = "https://index.docker.io/v1/",
        .RegistryConfig = .{
            .InsecureRegistryCIDRs = [_][]const u8{"127.0.0.0/8"},
            .IndexConfigs = empty_object,
            .Mirrors = null,
        },
        .NCPU = cpus,
        .MemTotal = mem,
        .GenericResources = null,
        .DockerRootDir = "/var/lib/docker",
        .HttpProxy = "",
        .HttpsProxy = "",
        .NoProxy = "",
        .Name = if (cfg.hostname.len > 0) cfg.hostname else "zig-runner",
        .Labels = [_][]const u8{},
        .ExperimentalBuild = false,
        .ServerVersion = version,
        .Runtimes = .{ .@"io.containerd.runc.v2" = .{ .path = "runc" }, .runc = .{ .path = "runc" } },
        .DefaultRuntime = "runc",
        .Swarm = .{
            .NodeID = "",
            .NodeAddr = "",
            .LocalNodeState = "inactive",
            .ControlAvailable = false,
            .Error = "",
            .RemoteManagers = null,
        },
        .LiveRestoreEnabled = false,
        .Isolation = "",
        .InitBinary = "docker-init",
        .SecurityOptions = [_][]const u8{ "name=seccomp,profile=builtin", "name=cgroupns" },
        .Warnings = [_][]const u8{
            "zig-runner serves a Docker-compatible API for this job: docker build, images, pull and run are served; what is not yet is answered 501, naming it",
        },
    }, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

/// Writes `answer` (a status of 0 for an `error_json`, the one it was made for: 400). Returns
/// false when the connection is gone.
fn reply(s: *Server, fd: linux.fd_t, a: Allocator, status: u16, answer: Answer, head_only: bool, keep: bool) bool {
    const code = if (answer.status == 0) status else answer.status;
    var out: std.Io.Writer.Allocating = .init(a);
    out.writer.print(
        "HTTP/1.1 {d} {s}\r\nApi-Version: " ++ api_version ++ "\r\nBuilder-Version: 2\r\n" ++
            "Docker-Experimental: false\r\nOstype: linux\r\nServer: zig-runner (linux)\r\n" ++
            "Content-Type: {s}\r\nContent-Length: {d}\r\nConnection: {s}\r\n\r\n",
        .{
            code,
            reasonOf(code),
            answer.content_type,
            answer.body.len,
            if (keep) "keep-alive" else "close",
        },
    ) catch return false;
    if (!head_only) out.writer.writeAll(answer.body) catch return false;
    sendAll(s, fd, out.written(), s.cfg.limits.write_ms) catch |e| {
        if (e == error.Timeout) s.bump("timeouts");
        return false;
    };
    return true;
}

// --- tests ---

const testing = std.testing;

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        @setEvalBranchQuota(200_000);
        var o: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(o[i * s.len ..][0..s.len], s);
        break :blk o;
    };
    return &out;
}

const test_cfg: Config = .{ .job = "0123456789abcdef", .version = "v9.9.9-test" };

/// A server on a socket in a fresh temporary directory.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,
    server: *Server,

    fn start(cfg: Config) !Fixture {
        var f: Fixture = .{ .tmp = std.testing.tmpDir(.{}), .path = "", .server = undefined };
        errdefer f.tmp.cleanup();
        const dir = try f.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(dir);
        f.path = try std.fmt.allocPrint(testing.allocator, "{s}/docker.sock", .{dir});
        errdefer testing.allocator.free(f.path);
        f.server = try Server.start(testing.allocator, testing.io, f.path, cfg);
        return f;
    }

    fn finish(f: *Fixture) Stats {
        const st = f.server.stop();
        testing.allocator.free(f.path);
        f.tmp.cleanup();
        return st;
    }
};

/// Sends `request` and reads until the server closes or `ms` pass with nothing more.
/// Returns what came, and whether the server closed the connection.
const Heard = struct { text: []u8, closed: bool };

/// How long a test waits for an answer that must come: far past any a busy machine needs, so that
/// only a hang meets it.
const answer_ms = 30_000;

/// A limit no test waits for. A test of one limit sets the others to it: what then ends within
/// `answer_ms` was ended by the limit the test is about, however slow the machine.
const never_ms = 120_000;

fn ask(path: []const u8, request: []const u8, ms: u32) !Heard {
    const fd = try connect(path);
    defer _ = linux.close(fd);
    return askOn(fd, request, ms);
}

fn askOn(fd: linux.fd_t, request: []const u8, ms: u32) !Heard {
    if (request.len > 0) _ = linux.sendto(fd, request.ptr, request.len, linux.MSG.NOSIGNAL, null, 0);
    var got: std.ArrayList(u8) = .empty;
    errdefer got.deinit(testing.allocator);
    var closed = false;
    const end = nowMs() + ms;
    while (nowMs() < end) {
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const left = std.math.lossyCast(i32, end - nowMs());
        if (linux.poll(&fds, 1, left) == 0) break;
        var buf: [8192]u8 = undefined;
        const rc = linux.read(fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) {
            closed = true;
            break;
        }
        try got.appendSlice(testing.allocator, buf[0..rc]);
        // An answer with its whole body is enough when the server keeps the connection.
        if (completeAnswer(got.items) and std.mem.indexOf(u8, got.items, "Connection: close") == null) break;
    }
    return .{ .text = try got.toOwnedSlice(testing.allocator), .closed = closed };
}

fn completeAnswer(text: []const u8) bool {
    const head_end = std.mem.indexOf(u8, text, "\r\n\r\n") orelse return false;
    const key = "Content-Length: ";
    const at = std.mem.indexOf(u8, text[0..head_end], key) orelse return false;
    const stop = std.mem.indexOfScalarPos(u8, text, at, '\r') orelse return false;
    const n = std.fmt.parseInt(usize, text[at + key.len .. stop], 10) catch return false;
    if (std.mem.startsWith(u8, text, "HEAD")) return true;
    return text.len == head_end + 4 + n;
}

fn bodyOf(text: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, text, "\r\n\r\n") orelse return "";
    return text[i + 4 ..];
}

fn statusOf(text: []const u8) u16 {
    if (text.len < 12) return 0;
    return std.fmt.parseInt(u16, text[9..12], 10) catch 0;
}

fn get(path: []const u8, target: []const u8) ![]u8 {
    const req = try std.fmt.allocPrint(testing.allocator, "GET {s} HTTP/1.1\r\nHost: docker\r\n\r\n", .{target});
    defer testing.allocator.free(req);
    const r = try ask(path, req, answer_ms);
    return r.text;
}

fn expectContains(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("ERROR: {s} is not in:\n{s}\n", .{ needle, hay });
        return error.TestExpectedContains;
    }
}

test "docker api: /_ping answers OK with Docker's headers, with and without a version prefix" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    for ([_][]const u8{ "/_ping", "/v1.24/_ping", "/v1.41/_ping", "/v1.52/_ping" }) |target| {
        const text = try get(f.path, target);
        defer testing.allocator.free(text);
        try testing.expectEqual(@as(u16, 200), statusOf(text));
        try testing.expectEqualStrings("OK", bodyOf(text));
        try expectContains(text, "Api-Version: 1.52\r\n");
        try expectContains(text, "Builder-Version: 2\r\n");
        try expectContains(text, "Ostype: linux\r\n");
        try expectContains(text, "Content-Length: 2\r\n");
    }
}

test "docker api: HEAD /_ping has the headers and no body" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const r = try ask(f.path, "HEAD /_ping HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n\r\n", answer_ms);
    defer testing.allocator.free(r.text);
    try testing.expectEqual(@as(u16, 200), statusOf(r.text));
    try expectContains(r.text, "Content-Length: 2\r\n");
    try testing.expectEqualStrings("", bodyOf(r.text));
}

test "docker api: /version and /info are the JSON the docker CLI reads" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const v = try get(f.path, "/v1.45/version");
    defer testing.allocator.free(v);
    try testing.expectEqual(@as(u16, 200), statusOf(v));
    try expectContains(v, "Content-Type: application/json\r\n");
    var pv = try std.json.parseFromSlice(std.json.Value, testing.allocator, bodyOf(v), .{});
    defer pv.deinit();
    const vo = pv.value.object;
    try testing.expectEqualStrings("zig-runner", vo.get("Platform").?.object.get("Name").?.string);
    try testing.expectEqualStrings("9.9.9-test", vo.get("Version").?.string);
    try testing.expectEqualStrings("1.52", vo.get("ApiVersion").?.string);
    try testing.expectEqualStrings("1.24", vo.get("MinAPIVersion").?.string);
    try testing.expectEqualStrings("linux", vo.get("Os").?.string);
    try testing.expect(vo.get("Arch").?.string.len > 0);
    const comp = vo.get("Components").?.array.items[0].object;
    try testing.expectEqualStrings("Engine", comp.get("Name").?.string);
    try testing.expectEqualStrings("1.52", comp.get("Details").?.object.get("ApiVersion").?.string);

    const i = try get(f.path, "/info");
    defer testing.allocator.free(i);
    try testing.expectEqual(@as(u16, 200), statusOf(i));
    var pi = try std.json.parseFromSlice(std.json.Value, testing.allocator, bodyOf(i), .{});
    defer pi.deinit();
    const io = pi.value.object;
    try testing.expectEqualStrings("0123456789abcdef", io.get("ID").?.string);
    try testing.expectEqualStrings("linux", io.get("OSType").?.string);
    try testing.expectEqualStrings("9.9.9-test", io.get("ServerVersion").?.string);
    try testing.expectEqualStrings("zig-runner", io.get("OperatingSystem").?.string);
    try testing.expect(io.get("NCPU").?.integer >= 1);
    try testing.expect(io.get("MemTotal").?.integer > 0);
    try testing.expect(io.get("Plugins").?.object.get("Volume") != null);
    try testing.expect(io.get("Swarm").?.object.get("LocalNodeState") != null);
    for ([_][]const u8{ "Driver", "DockerRootDir", "Name", "Architecture", "KernelVersion", "Runtimes", "DefaultRuntime" }) |k|
        try testing.expect(io.get(k) != null);
}

fn expectMessage(f: *Fixture, method: []const u8, target: []const u8, status: u16, message: []const u8) !void {
    const req = try std.fmt.allocPrint(testing.allocator, "{s} {s} HTTP/1.1\r\nHost: docker\r\n\r\n", .{ method, target });
    defer testing.allocator.free(req);
    const r = try ask(f.path, req, answer_ms);
    defer testing.allocator.free(r.text);
    try testing.expectEqual(status, statusOf(r.text));
    var p = try std.json.parseFromSlice(std.json.Value, testing.allocator, bodyOf(r.text), .{});
    defer p.deinit();
    try testing.expectEqualStrings(message, p.value.object.get("message").?.string);
}

test "docker api: every other endpoint is 501 naming the method and the path" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const prefix = "not supported by zig-runner yet: ";
    try expectMessage(&f, "POST", "/networks/prune", 501, prefix ++ "POST /networks/prune");
    try expectMessage(&f, "GET", "/v1.43/containers/x/top", 501, prefix ++ "GET /containers/x/top");
    // A copy is buildx's builder's alone: any other is refused by name. An exec is a running
    // container's of the job's (`docker exec`); none is named x.
    try expectMessage(&f, "POST", "/v1.43/containers/x/exec", 404, "No such container: x");
    try expectMessage(&f, "PUT", "/containers/x/archive?path=%2F", 501, prefix ++ "docker cp into a container of the job's");
    try expectMessage(&f, "DELETE", "/volumes/data", 404, "get data: no such volume");
    try expectMessage(&f, "POST", "/volumes/prune", 501, prefix ++ "POST /volumes/prune");
    try expectMessage(&f, "GET", "/v1.52/images/alpine/history", 501, prefix ++ "GET /images/alpine/history");
    try expectMessage(&f, "POST", "/_ping", 501, prefix ++ "POST /_ping");
    try expectMessage(&f, "GET", "/", 501, prefix ++ "GET /");
    try expectMessage(&f, "GET", "/v1.30", 501, prefix ++ "GET /");
    // A path with quotes and slashes stays valid JSON.
    try expectMessage(&f, "GET", "/a\"b\\c", 501, prefix ++ "GET /a\"b\\c");
}

test "docker api: the router serves exactly the endpoints of its table" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (&endpoints) |*e| {
        // A path of the entry's, its parameter filled in (an image's name with a `/` in it).
        const open = std.mem.indexOfScalar(u8, e.path, '{');
        const path = if (open) |o| try std.mem.concat(a, u8, &.{
            e.path[0..o],
            if (std.mem.startsWith(u8, e.path[o..], "{name}")) "localhost:5000/app:v1" else "abc",
            e.path[std.mem.indexOfScalar(u8, e.path, '}').? + 1 ..],
        }) else e.path;
        // No earlier entry takes its requests.
        const m = match(e.method, path) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(e, m.endpoint);
        // Served: whatever the answer (a 404 for an image or a container the job does not have),
        // never the 501 of what is not served, with and without a version prefix.
        const generic = try std.fmt.allocPrint(a, "not supported by zig-runner yet: {s} {s}", .{ e.method, path });
        for ([_][]const u8{ "", "/v1.52" }) |prefix| {
            const ends = if (e.route == .events) "?until=1" else ""; // without, the stream stays open
            const r = try call(f.path, a, e.method, try std.mem.concat(a, u8, &.{ prefix, path, ends }));
            try testing.expect(r.status != 0);
            if (!r.closed) std.debug.print("{s} {s}{s} never ended its answer\n", .{ e.method, prefix, path });
            try testing.expect(r.closed);
            if (std.mem.indexOf(u8, r.body, generic) != null) {
                std.debug.print("{s} {s}{s} is in the table but answered as not served\n", .{ e.method, prefix, path });
                return error.TestUnexpectedResult;
            }
        }
        // The same path under a method no entry has (PUT has one, buildx's config copy) is not
        // served.
        const r = try call(f.path, a, "PATCH", path);
        try testing.expectEqual(501, r.status);
        try expectContains(r.body, try std.fmt.allocPrint(a, "not supported by zig-runner yet: PATCH {s}", .{path}));
    }
    // A container's parameter is one segment; an image's is at least one byte.
    try testing.expectEqual(null, match("GET", "/containers/a/b/json"));
    try testing.expectEqual(null, match("GET", "/images//json"));
    // The note's list has each docker command once.
    try testing.expectEqual(1, std.mem.count(u8, served_commands, "docker run,"));
}

/// `method target` with no body, on a connection of its own: the status, the body, and whether the
/// server ended it.
fn call(path: []const u8, a: Allocator, method: []const u8, target: []const u8) !struct { status: u16, body: []const u8, closed: bool } {
    const req = try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{ method, target });
    const heard = try ask(path, req, answer_ms);
    defer testing.allocator.free(heard.text);
    return .{ .status = statusOf(heard.text), .body = try a.dupe(u8, bodyOf(heard.text)), .closed = heard.closed };
}

fn testImage(comptime digit: u8) docker_images.Image {
    return .{
        .id = "sha256:" ++ @as([64]u8, @splat(digit)),
        .created_ms = 1_765_000_000_123,
        .config = .{
            .cmd = &.{ "sh", "-c", "echo hi" },
            .env = &.{"PATH=/usr/bin:/bin"},
            .workdir = "/app",
            .labels = &.{
                .{ .name = "org.opencontainers.image.title", .value = "app" },
                .{ .name = "maintainer", .value = "me" },
            },
        },
        .lowers = &.{ "/var/lib/zig-runner/native/layers/k1", "/var/lib/zig-runner/native/layers/k2" },
    };
}

test "docker api: image inspect, tag, list and rmi over the job's images" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var r = try call(f.path, a, "GET", "/v1.52/images/app/json");
    try testing.expectEqual(404, r.status);
    try expectContains(r.body, "No such image: app");
    r = try call(f.path, a, "GET", "/images/json");
    try testing.expectEqualStrings("[]\n", r.body);

    _ = try f.server.images.put(testImage('a'), "app");
    r = try call(f.path, a, "GET", "/v1.52/images/app:latest/json");
    try testing.expectEqual(200, r.status);
    const got = try std.json.parseFromSliceLeaky(std.json.Value, a, r.body, .{});
    try testing.expectEqualStrings("sha256:" ++ repeat("a", 64), got.object.get("Id").?.string);
    try testing.expectEqualStrings("app:latest", got.object.get("RepoTags").?.array.items[0].string);
    try testing.expectEqualStrings("2025-12-06T05:46:40.123Z", got.object.get("Created").?.string);
    const config = got.object.get("Config").?.object;
    try testing.expectEqualStrings("/app", config.get("WorkingDir").?.string);
    try testing.expectEqual(.null, std.meta.activeTag(config.get("Entrypoint").?));
    try testing.expectEqualStrings("echo hi", config.get("Cmd").?.array.items[2].string);
    // The image's LABELs, as an object.
    const labels = config.get("Labels").?.object;
    try testing.expectEqual(2, labels.count());
    try testing.expectEqualStrings("app", labels.get("org.opencontainers.image.title").?.string);
    try testing.expectEqualStrings("me", labels.get("maintainer").?.string);
    // Layers by their store keys' digests: no host path reaches the job.
    const layers_ = got.object.get("RootFS").?.object.get("Layers").?.array.items;
    try testing.expectEqual(2, layers_.len);
    try testing.expect(std.mem.indexOf(u8, r.body, "/var/lib") == null);

    // `docker tag app localhost:5000/app:v1`, as the CLI encodes it.
    r = try call(f.path, a, "POST", "/v1.52/images/app/tag?repo=localhost%3A5000%2Fapp&tag=v1");
    try testing.expectEqual(201, r.status);
    r = try call(f.path, a, "POST", "/images/nothing/tag?repo=x");
    try testing.expectEqual(404, r.status);
    r = try call(f.path, a, "POST", "/images/app/tag?repo=Upper");
    try testing.expectEqual(400, r.status);
    try expectContains(r.body, "invalid reference format");
    r = try call(f.path, a, "GET", "/images/json?manifests=1");
    try expectContains(r.body, "\"RepoTags\":[\"app:latest\",\"localhost:5000/app:v1\"]");
    try expectContains(r.body, "\"Labels\":{\"org.opencontainers.image.title\":\"app\",\"maintainer\":\"me\"}");
    // `docker images app`: only the image's tags that match are listed.
    r = try call(f.path, a, "GET", "/images/json?filters=%7B%22reference%22%3A%7B%22app%22%3Atrue%7D%7D");
    try testing.expectEqual(200, r.status);
    try expectContains(r.body, "\"RepoTags\":[\"app:latest\"]");
    // `docker images 'localhost:5000/*'`, as a list (older clients).
    r = try call(f.path, a, "GET", "/images/json?filters=%7B%22reference%22%3A%5B%22localhost%3A5000%2F%2A%22%5D%7D");
    try expectContains(r.body, "\"RepoTags\":[\"localhost:5000/app:v1\"]");
    r = try call(f.path, a, "GET", "/images/json?filters=%7B%22reference%22%3A%7B%22app%3Anope%22%3Atrue%7D%7D");
    try testing.expectEqualStrings("[]\n", r.body);
    r = try call(f.path, a, "GET", "/images/json?filters=%7B%22dangling%22%3A%7B%22true%22%3Atrue%7D%7D");
    try testing.expectEqualStrings("[]\n", r.body);
    r = try call(f.path, a, "GET", "/images/json?filters=%7B%22label%22%3A%7B%22maintainer%3Dme%22%3Atrue%7D%7D");
    try expectContains(r.body, "\"RepoTags\":[\"app:latest\",\"localhost:5000/app:v1\"]");
    r = try call(f.path, a, "GET", "/images/json?filters=%7B%22label%22%3A%7B%22maintainer%3Dyou%22%3Atrue%7D%7D");
    try testing.expectEqualStrings("[]\n", r.body);
    r = try call(f.path, a, "GET", "/images/json?filters=%7B%22dangling%22%3A%7B%22maybe%22%3Atrue%7D%7D");
    try testing.expectEqual(400, r.status);
    r = try call(f.path, a, "GET", "/images/json?filters=%7B%22before%22%3A%7B%22app%22%3Atrue%7D%7D");
    try testing.expectEqual(501, r.status);
    try expectContains(r.body, "with the filter before");

    r = try call(f.path, a, "DELETE", "/v1.52/images/aaaa");
    try testing.expectEqual(409, r.status);
    try expectContains(r.body, "unable to delete aaaa (must be forced)");
    r = try call(f.path, a, "DELETE", "/images/app");
    try testing.expectEqualStrings("[{\"Untagged\":\"app:latest\"}]\n", r.body);
    r = try call(f.path, a, "DELETE", "/images/localhost:5000/app:v1?force=1");
    try testing.expectEqualStrings("[{\"Untagged\":\"localhost:5000/app:v1\"},{\"Deleted\":\"sha256:" ++ repeat("a", 64) ++ "\"}]\n", r.body);
    r = try call(f.path, a, "GET", "/images/json");
    try testing.expectEqualStrings("[]\n", r.body);
}

test "docker api: every image request is beyond ping, version and info, a 404 too, and is no client error" {
    var f = try Fixture.start(test_cfg);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try call(f.path, arena.allocator(), "GET", "/images/none/json");
    _ = try call(f.path, arena.allocator(), "GET", "/images/json");
    _ = try call(f.path, arena.allocator(), "GET", "/version");
    const st = f.finish();
    try testing.expectEqual(Stats{ .connections = 3, .requests = 3, .beyond = 2 }, st);
}

test "docker api: query values are decoded as a form encodes them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("localhost:5000/a b", (try queryParam(a, "x=1&repo=localhost%3A5000%2Fa+b", "repo")).?);
    try testing.expectEqualStrings("%zz%4", (try queryParam(a, "repo=%zz%4", "repo")).?);
    try testing.expectEqualStrings("", (try queryParam(a, "repo", "repo")).?);
    try testing.expectEqual(null, try queryParam(a, "repository=x", "repo"));
}

/// What `FakeBuilder` builds: static, as a real builder's ID outlives its call.
const fake_id = "sha256:" ++ repeat("7", 64);

/// A builder that builds nothing: it says what it was asked, and what the context held.
const FakeBuilder = struct {
    arena: std.heap.ArenaAllocator,
    calls: u32 = 0,
    dockerfile: []const u8 = "",
    dockerfile_text: []const u8 = "",
    script: []const u8 = "",
    args: []const BuildRequest.Arg = &.{},
    target: []const u8 = "",
    no_cache: bool = false,
    labels: []const BuildRequest.Arg = &.{},

    fn init() FakeBuilder {
        return .{ .arena = .init(testing.allocator) };
    }

    fn deinit(fb: *FakeBuilder) void {
        fb.arena.deinit();
    }

    fn builder(fb: *FakeBuilder) Builder {
        return .{ .ptr = fb, .buildFn = build };
    }

    fn build(ptr: *anyopaque, _: Allocator, req: BuildRequest, progress: Progress) anyerror!Built {
        const fb: *FakeBuilder = @ptrCast(@alignCast(ptr));
        const a = fb.arena.allocator();
        fb.calls += 1;
        fb.dockerfile = try a.dupe(u8, req.dockerfile);
        fb.target = try a.dupe(u8, req.target);
        fb.no_cache = req.no_cache;
        const args = try a.alloc(BuildRequest.Arg, req.args.len);
        for (req.args, args) |x, *y| y.* = .{ .name = try a.dupe(u8, x.name), .value = try a.dupe(u8, x.value) };
        fb.args = args;
        const labels = try a.alloc(BuildRequest.Arg, req.labels.len);
        for (req.labels, labels) |x, *y| y.* = .{ .name = try a.dupe(u8, x.name), .value = try a.dupe(u8, x.value) };
        fb.labels = labels;
        const ctx = try std.Io.Dir.cwd().openDir(testing.io, req.context, .{});
        defer ctx.close(testing.io);
        fb.dockerfile_text = try ctx.readFileAlloc(testing.io, req.dockerfile, a, .limited(4096));
        fb.script = ctx.readFileAlloc(testing.io, "app/run.sh", a, .limited(4096)) catch "";
        progress.say("Step 1/2 : FROM scratch\n");
        if (std.mem.indexOf(u8, fb.dockerfile_text, "FAIL") != null)
            return .{ .failed = "the RUN on line 2 exited with 1: boom" };
        progress.say("Step 2/2 : COPY app /app\n");
        return .{ .image = .{
            .id = fake_id,
            .created_ms = 1_765_000_000_000,
            .config = .{ .cmd = &.{"/app/run.sh"} },
            .lowers = &.{"/store/k"},
        } };
    }
};

/// A server with `fb` as its builder, its scratch directory the fixture's.
fn startBuilding(fb: *FakeBuilder, limits: Limits) !Fixture {
    var cfg = test_cfg;
    cfg.builder = fb.builder();
    cfg.limits = limits;
    var f: Fixture = .{ .tmp = std.testing.tmpDir(.{}), .path = "", .server = undefined };
    errdefer f.tmp.cleanup();
    const dir = try f.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    cfg.scratch = dir;
    f.path = try std.fmt.allocPrint(testing.allocator, "{s}/docker.sock", .{dir});
    errdefer testing.allocator.free(f.path);
    f.server = try Server.start(testing.allocator, testing.io, f.path, cfg);
    return f;
}

/// A build context: a Dockerfile and `app/run.sh`, then `app/.wh.run.sh`, which as an image
/// layer's whiteout would remove `run.sh`, and in a context is a file of its own.
fn contextTar(a: Allocator, dockerfile: []const u8) ![]const u8 {
    var t: oci_layer.TestTar = .{ .a = a };
    try t.add(.{ .path = "Dockerfile", .body = dockerfile });
    try t.add(.{ .path = "app/", .kind = .directory, .mode = 0o755 });
    try t.add(.{ .path = "app/run.sh", .body = "#!/bin/sh\necho hi\n", .mode = 0o755 });
    try t.add(.{ .path = "app/.wh.run.sh", .body = "a file\n" });
    return t.finish();
}

/// `body` as a chunked request's: in pieces of `piece` bytes.
fn chunked(a: Allocator, body: []const u8, piece: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) : (i += piece) {
        const part = body[i..@min(body.len, i + piece)];
        try out.print(a, "{x};ext=1\r\n{s}\r\n", .{ part.len, part });
    }
    try out.appendSlice(a, "0\r\nX-Trailer: y\r\n\r\n");
    return out.items;
}

/// A chunked answer's body, whole.
fn dechunk(a: Allocator, body: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = body;
    while (std.mem.indexOf(u8, rest, "\r\n")) |eol| {
        const n = try std.fmt.parseInt(usize, rest[0..eol], 16);
        if (n == 0) break;
        try out.appendSlice(a, rest[eol + 2 ..][0..n]);
        rest = rest[eol + 2 + n + 2 ..];
    }
    return out.items;
}

/// `POST target` with `body` (chunked unless `length`): the status and the answer's body.
fn postBuild(path: []const u8, a: Allocator, target: []const u8, body: []const u8, length: bool) !struct { status: u16, body: []const u8 } {
    const req = if (length)
        try std.fmt.allocPrint(a, "POST {s} HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-tar\r\nContent-Length: {d}\r\n\r\n{s}", .{ target, body.len, body })
    else
        try std.fmt.allocPrint(a, "POST {s} HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-tar\r\nTransfer-Encoding: chunked\r\n\r\n{s}", .{ target, try chunked(a, body, 700) });
    const heard = try ask(path, req, answer_ms);
    defer testing.allocator.free(heard.text);
    const raw = bodyOf(heard.text);
    const chunked_answer = std.ascii.findIgnoreCase(heard.text[0 .. heard.text.len - raw.len], "transfer-encoding: chunked") != null;
    return .{ .status = statusOf(heard.text), .body = if (chunked_answer) try dechunk(a, raw) else try a.dupe(u8, raw) };
}

test "docker api: docker build -t: the context unpacked, the builder's progress streamed, the image tagged" {
    var fb: FakeBuilder = .init();
    defer fb.deinit();
    var f = try startBuilding(&fb, .{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tar = try contextTar(a, "FROM scratch\nCOPY app /app\n");
    const r = try postBuild(f.path, a, "/v1.52/build?t=app&t=localhost%3A5000%2Fapp%3Av1&dockerfile=Dockerfile" ++
        "&buildargs=%7B%22V%22%3A%221%22%2C%22UNSET%22%3Anull%7D&target=final&nocache=1&rm=1&labels=%7B%22org.x%22%3A%22y%22%7D&version=1", tar, false);
    try testing.expectEqual(200, r.status);
    for ([_][]const u8{
        "{\"stream\":\"Step 1/2 : FROM scratch\\n\"}\n",
        "{\"stream\":\"Step 2/2 : COPY app /app\\n\"}\n",
        "{\"aux\":{\"ID\":\"sha256:" ++ repeat("7", 64) ++ "\"}}\n",
        "{\"stream\":\"Successfully built 777777777777\\n\"}\n",
        "{\"stream\":\"Successfully tagged app:latest\\n\"}\n",
        "{\"stream\":\"Successfully tagged localhost:5000/app:v1\\n\"}\n",
    }) |want| try expectContains(r.body, want);
    const got = try call(f.path, a, "GET", "/images/localhost:5000/app:v1/json");
    try testing.expectEqual(200, got.status);
    try expectContains(got.body, "\"RepoTags\":[\"app:latest\",\"localhost:5000/app:v1\"]");
    // Stopped, but its directory kept until it is looked at below.
    const st = f.server.stop();
    defer f.tmp.cleanup();
    defer testing.allocator.free(f.path);
    try testing.expectEqual(1, st.builds);
    try testing.expectEqual(1, st.built);
    try testing.expectEqual(1, fb.calls);
    try testing.expectEqualStrings("FROM scratch\nCOPY app /app\n", fb.dockerfile_text);
    try testing.expectEqualStrings("#!/bin/sh\necho hi\n", fb.script);
    try testing.expectEqual(1, fb.args.len);
    try testing.expectEqualStrings("V", fb.args[0].name);
    try testing.expectEqualStrings("1", fb.args[0].value);
    try testing.expectEqual(1, fb.labels.len);
    try testing.expectEqualStrings("org.x", fb.labels[0].name);
    try testing.expectEqualStrings("y", fb.labels[0].value);
    try testing.expectEqualStrings("final", fb.target);
    try testing.expect(fb.no_cache);
    // The context and its tar are gone with the build.
    var dir = try f.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| try testing.expect(!std.mem.startsWith(u8, e.name, "build-"));
}

test "docker api: a build's context by Content-Length, a Dockerfile elsewhere, a failure as Docker's error message" {
    var fb: FakeBuilder = .init();
    defer fb.deinit();
    var f = try startBuilding(&fb, .{});
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: oci_layer.TestTar = .{ .a = a };
    try t.add(.{ .path = "ci/build.Dockerfile", .body = "FROM scratch\nRUN FAIL\n" });
    const r = try postBuild(f.path, a, "/build?t=app&dockerfile=ci%2Fbuild.Dockerfile", try t.finish(), true);
    try testing.expectEqual(200, r.status);
    try expectContains(r.body, "{\"errorDetail\":{\"message\":\"the RUN on line 2 exited with 1: boom\"},\"error\":\"the RUN on line 2 exited with 1: boom\"}\n");
    try testing.expect(std.mem.indexOf(u8, r.body, "Successfully") == null);
    try testing.expectEqualStrings("ci/build.Dockerfile", fb.dockerfile);
    try testing.expectEqual(404, (try call(f.path, a, "GET", "/images/app/json")).status);
}

test "docker api: a real docker CLI's `docker build .`, replayed, is built" {
    var fb: FakeBuilder = .init();
    defer fb.deinit();
    var f = try startBuilding(&fb, .{});
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const heard = try ask(f.path, captures[2].request, answer_ms);
    defer testing.allocator.free(heard.text);
    // The ping's answer, then the build's.
    const second = std.mem.indexOfPos(u8, heard.text, 1, "HTTP/1.1 ") orelse return error.TestUnexpectedResult;
    const build = heard.text[second..];
    try testing.expectEqual(200, statusOf(build));
    try expectContains(try dechunk(a, bodyOf(build)), "Successfully built 777777777777");
    try testing.expectEqualStrings("FROM alpine:3.22\nRUN echo hello\n", fb.dockerfile_text);
}

test "docker api: a build refused before it starts: bad tags, options not served, a context too big, stalled or escaping" {
    var fb: FakeBuilder = .init();
    defer fb.deinit();
    var f = try startBuilding(&fb, .{ .context_bytes = 16384, .body_idle_ms = 200 });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tar = try contextTar(a, "FROM scratch\n");
    const cases = [_]struct { target: []const u8, status: u16, message: []const u8 }{
        .{ .target = "/build?t=App", .status = 400, .message = "invalid reference format: App" },
        .{ .target = "/build?labels=%5B%22a%22%5D", .status = 400, .message = "labels is not a JSON object" },
        .{ .target = "/build?labels=%7B%22a%22%3A1%7D", .status = 400, .message = "a label's value is not a string" },
        .{ .target = "/build?remote=https%3A%2F%2Fexample.com%2Fr.git", .status = 501, .message = "not supported by zig-runner yet: a build context that is a URL" },
        .{ .target = "/build?platform=linux%2Fs390x", .status = 501, .message = "not supported by zig-runner yet: building for linux/s390x on linux/" ++ comptime archName() },
        .{ .target = "/build?dockerfile=..%2FDockerfile", .status = 400, .message = "the Dockerfile must be a path inside the build context" },
        .{ .target = "/build?buildargs=%5B1%5D", .status = 400, .message = "buildargs is not a JSON object" },
    };
    for (cases) |c| {
        errdefer std.debug.print("case {s}\n", .{c.target});
        const r = try postBuild(f.path, a, c.target, tar, false);
        try testing.expectEqual(c.status, r.status);
        try expectContains(r.body, c.message);
    }
    // Over the limit, by its declared length and as it arrives.
    const big = try a.alloc(u8, 32768);
    @memset(big, 0);
    var r = try postBuild(f.path, a, "/build", big, true);
    try testing.expectEqual(413, r.status);
    r = try postBuild(f.path, a, "/build", big, false);
    try testing.expectEqual(413, r.status);
    // A path out of the context.
    var t: oci_layer.TestTar = .{ .a = a };
    try t.add(.{ .path = "../escape", .body = "x" });
    r = try postBuild(f.path, a, "/build", try t.finish(), true);
    try testing.expectEqual(400, r.status);
    try expectContains(r.body, "PathEscapesRootfs");
    var t2: oci_layer.TestTar = .{ .a = a };
    const long = try oci_layer.TestTar.paxRecord(a, "path", oci_layer.repeat('n', 5000));
    try t2.add(.{ .path = "x", .pax = long });
    r = try postBuild(f.path, a, "/build", try t2.finish(), true);
    try expectContains(r.body, "this runner unpacks: a path over 4095 bytes");
    // A body that stops coming.
    const stalled = try ask(f.path, "POST /build HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\nabc", answer_ms);
    defer testing.allocator.free(stalled.text);
    try testing.expectEqual(408, statusOf(stalled.text));
    // A chunk size that is no number.
    const bad = try ask(f.path, "POST /build HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", answer_ms);
    defer testing.allocator.free(bad.text);
    try testing.expectEqual(400, statusOf(bad.text));
    const st = f.finish();
    try testing.expectEqual(0, fb.calls);
    try testing.expectEqual(0, st.built);
    // The options not served are counted as such, not as the client's errors.
    try testing.expectEqual(2, st.unsupported);
    // `..` in a name is no `..` component.
    try testing.expect(try buildParams(a, "dockerfile=ci%2FDockerfile..prod") == .ok);
    try testing.expect(try buildParams(a, "dockerfile=ci%2F..%2F..%2FDockerfile") == .refused);
}

test "docker api: BuildKit's endpoints want an upgrade, a builder not made is no such container, the classic /build says stage 1b" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    try expectMessage(&f, "POST", "/grpc", 400, "BuildKit's endpoints are an upgrade to h2c (Connection: Upgrade, Upgrade: h2c)");
    try expectMessage(&f, "POST", "/v1.47/session", 400, "BuildKit's endpoints are an upgrade to h2c (Connection: Upgrade, Upgrade: h2c)");
    try expectMessage(&f, "POST", "/build?version=2&t=x", 501, buildkit_hint);
    try expectMessage(&f, "GET", "/v1.52/containers/buildx_buildkit_default/json", 404, "No such container: buildx_buildkit_default");
    try expectMessage(&f, "GET", "/v1.52/exec/0123/json", 404, "No such exec instance: 0123");
    try expectMessage(&f, "DELETE", "/v1.52/volumes/buildx_buildkit_x0_state", 404, "get buildx_buildkit_x0_state: no such volume");
    try expectMessage(&f, "POST", "/v1.41/build?t=x&dockerfile=Dockerfile", 501, build_stage_1b);
    try expectMessage(&f, "POST", "/build", 501, build_stage_1b);
}

/// `method target` with a JSON (or any) `body`, on a connection of its own.
fn send(path: []const u8, a: Allocator, method: []const u8, target: []const u8, body: []const u8) !struct { status: u16, body: []const u8 } {
    const req = try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n" ++
        "Content-Length: {d}\r\n\r\n{s}", .{ method, target, body.len, body });
    const r = try ask(path, req, answer_ms);
    defer testing.allocator.free(r.text);
    return .{ .status = statusOf(r.text), .body = try a.dupe(u8, bodyOf(r.text)) };
}

/// `POST /exec/{id}/start`, hijacked as the docker CLI starts an exec: the connection, its answer's
/// head read byte by byte (what follows is the exec's stream).
fn startExec(path: []const u8, a: Allocator, id: []const u8) !struct { fd: linux.fd_t, head: []const u8 } {
    const fd = try connect(path);
    errdefer _ = linux.close(fd);
    const body = "{\"Detach\":false,\"Tty\":false}\n";
    const req = try std.fmt.allocPrint(a, "POST /v1.51/exec/{s}/start HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\n" ++
        "Upgrade: tcp\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ id, body.len, body });
    _ = linux.sendto(fd, req.ptr, req.len, linux.MSG.NOSIGNAL, null, 0);
    var head: std.ArrayList(u8) = .empty;
    while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) {
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&fds, 1, 10_000) == 0) return error.TestTimedOut;
        var b: [1]u8 = undefined;
        const rc = linux.read(fd, &b, 1);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return error.TestUnexpectedResult;
        try head.append(a, b[0]);
    }
    return .{ .fd = fd, .head = head.items };
}

/// buildx's side of `buildctl dial-stdio`: an HTTP/2 client whose bytes go raw on the exec's
/// connection, and whose server's come in Docker's frames, taken apart by a thread into a socket
/// the client reads.
const DialClient = struct {
    fd: linux.fd_t,
    pair: [2]linux.fd_t = undefined,
    raw: h2.Fd = undefined,
    end: h2.Fd = undefined,
    conn: h2.Conn = undefined,
    threads: [2]std.Thread = undefined,
    stderr: std.atomic.Value(u32) = .init(0),

    fn start(dc: *DialClient) !void {
        var pair: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS) return error.TestUnexpectedResult;
        dc.pair = pair;
        dc.raw = .{ .fd = dc.fd };
        dc.end = .{ .fd = dc.pair[0] };
        dc.conn = .init(testing.allocator, testing.io, .client, dc.raw.sink());
        dc.conn.limits.wait_ms = 5000;
        // A failure partway ends what was started: no thread outlives the test's `dc`.
        var demuxer: ?std.Thread = null;
        errdefer {
            _ = linux.shutdown(dc.fd, linux.SHUT.RDWR);
            if (demuxer) |t| t.join();
            dc.conn.deinit();
            _ = linux.close(dc.pair[0]);
            _ = linux.close(dc.pair[1]);
        }
        try dc.conn.start();
        dc.threads[0] = try std.Thread.spawn(.{}, demuxInto, .{dc});
        demuxer = dc.threads[0];
        dc.threads[1] = try std.Thread.spawn(.{}, h2.Conn.run, .{ &dc.conn, &dc.end, @as([]const u8, "") });
    }

    fn demuxInto(dc: *DialClient) void {
        defer _ = linux.shutdown(dc.pair[1], linux.SHUT.WR);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        while (true) {
            var chunk: [16384]u8 = undefined;
            const rc = linux.read(dc.fd, &chunk, chunk.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) return;
            buf.appendSlice(testing.allocator, chunk[0..rc]) catch return;
            while (buf.items.len >= 8) {
                const n = std.mem.readInt(u32, buf.items[4..8], .big);
                if (buf.items.len < 8 + n) break;
                if (buf.items[0] == 1) {
                    _ = linux.sendto(dc.pair[1], buf.items[8..].ptr, n, linux.MSG.NOSIGNAL, null, 0);
                } else _ = dc.stderr.fetchAdd(1, .acq_rel);
                buf.replaceRangeAssumeCapacity(0, 8 + n, &.{});
            }
        }
    }

    fn stop(dc: *DialClient) void {
        _ = linux.shutdown(dc.fd, linux.SHUT.RDWR);
        dc.threads[0].join();
        dc.threads[1].join();
        dc.conn.waitUnused();
        dc.conn.deinit();
        _ = linux.close(dc.pair[0]);
        _ = linux.close(dc.pair[1]);
        _ = linux.close(dc.fd);
    }
};

/// An exec's state as `GET /exec/{id}/json` says it.
fn execState(path: []const u8, a: Allocator, id: []const u8) !struct { running: bool, exit_code: ?i64 } {
    const got = try call(path, a, "GET", try std.fmt.allocPrint(a, "/v1.51/exec/{s}/json", .{id}));
    try testing.expectEqual(@as(u16, 200), got.status);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, got.body, .{});
    const code = v.object.get("ExitCode").?;
    return .{ .running = v.object.get("Running").?.bool, .exit_code = if (code == .integer) code.integer else null };
}

test "docker api: buildx's docker-container builder, as buildx 0.30 made it: probe, pull, create, config, start, workers, dial-stdio's BuildKit, stop, rm, its volume" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = "/v1.51/containers/buildx_buildkit_zrcap0";
    // `docker buildx create --bootstrap`, in the captured order.
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", b ++ "/json")).status);
    const image = "/v1.51/images/moby/buildkit:buildx-stable-1/json";
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", image)).status);
    const pulled = try call(f.path, a, "POST", "/v1.51/images/create?fromImage=docker.io%2Fmoby%2Fbuildkit&tag=buildx-stable-1");
    try testing.expectEqual(@as(u16, 200), pulled.status);
    try expectContains(pulled.body, "Not pulled: zig-runner stands in for moby/buildkit");
    // buildx 0.36 and later inspect the image after its pull, as Docker has it then: by the name
    // it pulled, in Docker Hub's long form too, and with no descriptor, which would have buildx
    // verify the image (the containerd store's). Another tag was not pulled.
    for ([_][]const u8{ image, "/v1.51/images/docker.io/moby/buildkit:buildx-stable-1/json" }) |path| {
        const got = try call(f.path, a, "GET", path);
        try testing.expectEqual(@as(u16, 200), got.status);
        const iv = try std.json.parseFromSliceLeaky(std.json.Value, a, got.body, .{});
        try testing.expectEqualStrings("moby/buildkit:buildx-stable-1", iv.object.get("RepoTags").?.array.items[0].string);
        try testing.expect(std.mem.startsWith(u8, iv.object.get("Id").?.string, "sha256:"));
        try testing.expect(iv.object.get("Descriptor") == null);
        try testing.expectEqualStrings(api_buildx.stand_in_text, iv.object.get("Config").?.object.get("Labels").?.object.get(api_buildx.stand_in_label).?.string);
    }
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", "/v1.51/images/moby/buildkit:latest/json")).status);
    // The list is the index's, as before: its `json` is no image's name.
    try testing.expectEqual(@as(u16, 200), (try call(f.path, a, "GET", "/v1.51/images/json")).status);
    // The GPU probe: made, and its start is Docker's answer on a machine with none.
    const probe = try createWith(f.path, a, "", api_buildx.captured_probe);
    try testing.expectEqual(@as(u16, 201), probe.status);
    const probed = try call(f.path, a, "POST", try std.fmt.allocPrint(a, "/v1.51/containers/{s}/start", .{try idOf(a, probe.body)}));
    try testing.expectEqual(@as(u16, 500), probed.status);
    try expectContains(probed.body, "could not select device driver");
    const made = try createWith(f.path, a, "?name=buildx_buildkit_zrcap0", api_buildx.captured_builder);
    try testing.expectEqual(@as(u16, 201), made.status);
    const id = try idOf(a, made.body);
    try testing.expectEqual(@as(u16, 409), (try createWith(f.path, a, "?name=buildx_buildkit_zrcap0", api_buildx.captured_builder)).status);
    // Its config: buildx's empty archive taken, one with settings refused naming the setting.
    const empty: [1024]u8 = @splat(0);
    try testing.expectEqual(@as(u16, 200), (try send(f.path, a, "PUT", b ++ "/archive?noOverwriteDirNonDir=true&path=%2Fetc", &empty)).status);
    const mirrors = "[registry.\"docker.io\"]\nmirrors = [\"mirror.gcr.io\"]\n";
    var toml: [2048]u8 = @splat(0);
    @memcpy(toml[0..23], "buildkit/buildkitd.toml");
    _ = try std.fmt.bufPrint(toml[124..135], "{o:0>11}", .{mirrors.len});
    toml[156] = '0';
    @memcpy(toml[512..][0..mirrors.len], mirrors);
    const config = try send(f.path, a, "PUT", b ++ "/archive?path=%2Fetc", &toml);
    try testing.expectEqual(@as(u16, 501), config.status);
    try expectContains(config.body, "the BuildKit config setting registry.\\\"docker.io\\\".mirrors");
    try expectContains(config.body, "/etc/buildkit/buildkitd.toml");
    // setup-buildx-action's in a GitHub Actions job: the provenance environment, kept for its builds.
    const gha = "{\"github_repository\":\"o/r\"}";
    var prov: [2048]u8 = @splat(0);
    const prov_name = "buildkit/provenance.d/github_actions_context.json";
    @memcpy(prov[0..prov_name.len], prov_name);
    _ = try std.fmt.bufPrint(prov[124..135], "{o:0>11}", .{gha.len});
    prov[156] = '0';
    @memcpy(prov[512..][0..gha.len], gha);
    try testing.expectEqual(@as(u16, 200), (try send(f.path, a, "PUT", b ++ "/archive?path=%2Fetc", &prov)).status);
    {
        const st = &f.server.builders;
        st.lock(testing.io);
        defer st.unlock(testing.io);
        try testing.expectEqualStrings(gha, st.find("buildx_buildkit_zrcap0").?.provenance_env);
    }
    // Not running: no exec yet.
    const workers_cmd = "{\"AttachStdin\":true,\"AttachStderr\":true,\"AttachStdout\":true,\"Cmd\":[\"buildctl\",\"debug\",\"workers\"],\"Detach\":false}";
    try testing.expectEqual(@as(u16, 409), (try send(f.path, a, "POST", b ++ "/exec", workers_cmd)).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", b ++ "/start")).status);
    try testing.expectEqual(@as(u16, 304), (try call(f.path, a, "POST", b ++ "/start")).status);
    const inspected = try call(f.path, a, "GET", try std.fmt.allocPrint(a, "/v1.51/containers/{s}/json", .{id[0..12]}));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, inspected.body, .{});
    try testing.expect(v.object.get("State").?.object.get("Running").?.bool);
    try testing.expectEqualStrings("moby/buildkit:buildx-stable-1", v.object.get("Config").?.object.get("Image").?.string);
    try testing.expectEqualStrings(api_buildx.stand_in_text, v.object.get("Config").?.object.get("Labels").?.object.get(api_buildx.stand_in_label).?.string);
    try testing.expectEqualStrings("buildx_buildkit_zrcap0_state", v.object.get("Mounts").?.array.items[0].object.get("Name").?.string);
    // Readiness: the workers listed, the exec done with 0 by the end of its output.
    const w = try send(f.path, a, "POST", b ++ "/exec", workers_cmd);
    try testing.expectEqual(@as(u16, 201), w.status);
    const wid = try idOf(a, w.body);
    try testing.expectEqual(@as(?i64, null), (try execState(f.path, a, wid)).exit_code);
    const ws = try startExec(f.path, a, wid);
    defer _ = linux.close(ws.fd);
    try expectContains(ws.head, "HTTP/1.1 101 UPGRADED");
    try expectContains(ws.head, "application/vnd.docker.multiplexed-stream");
    const listed = try demux(a, try readUntil(a, ws.fd, "\x00never"));
    try expectContains(listed, "1:ID");
    try expectContains(listed, "zig-runner");
    const done = try execState(f.path, a, wid);
    try testing.expect(!done.running);
    try testing.expectEqual(@as(?i64, 0), done.exit_code);
    // Started once only.
    const again = try startExec(f.path, a, wid);
    defer _ = linux.close(again.fd);
    try expectContains(again.head, "HTTP/1.1 409");
    // Anything else run in it is refused, naming it.
    const other = try send(f.path, a, "POST", b ++ "/exec", "{\"Cmd\":[\"cat\",\"/etc/passwd\"]}");
    try testing.expectEqual(@as(u16, 501), other.status);
    try expectContains(other.body, "running cat /etc/passwd in buildx's builder container");
    // dial-stdio: BuildKit's API on the exec's stream, as on /grpc.
    const d = try send(f.path, a, "POST", b ++ "/exec", "{\"AttachStdin\":true,\"AttachStdout\":true,\"AttachStderr\":true,\"Cmd\":[\"buildctl\",\"dial-stdio\"]}");
    try testing.expectEqual(@as(u16, 201), d.status);
    const did = try idOf(a, d.body);
    const ds = try startExec(f.path, a, did);
    try expectContains(ds.head, "HTTP/1.1 101 UPGRADED");
    var dc: DialClient = .{ .fd = ds.fd };
    try dc.start();
    var stopped = false;
    defer if (!stopped) dc.stop();
    {
        const st = try h2.call(&dc.conn, "/moby.buildkit.v1.Control/ListWorkers", &.{});
        defer st.release();
        try h2.writeMessage(st, "", true);
        var msgs: std.ArrayList([]const u8) = .empty;
        while (try h2.readMessage(st, a, h2.max_message)) |m| try msgs.append(a, m);
        try testing.expectEqual(@as(usize, 1), msgs.items.len);
        try expectContains(msgs.items[0], "zig-runner");
        try testing.expectEqual(h2.Status.ok, (try h2.ended(st, a)).status);
    }
    try testing.expect((try execState(f.path, a, did)).running);
    dc.stop();
    stopped = true;
    try testing.expectEqual(@as(u32, 0), dc.stderr.load(.acquire));
    // `docker buildx rm`: stop, remove, then its volume, which is in use until then.
    const vol = "/v1.51/volumes/buildx_buildkit_zrcap0_state";
    try testing.expectEqual(@as(u16, 409), (try call(f.path, a, "DELETE", vol)).status);
    try testing.expectEqual(@as(u16, 501), (try call(f.path, a, "POST", b ++ "/kill")).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", b ++ "/stop")).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "DELETE", b ++ "?force=1&v=1")).status);
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", b ++ "/json")).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "DELETE", vol)).status);
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "DELETE", vol)).status);
    // Any other moby/buildkit container, and a builder that would run otherwise, are refused.
    const lone = try createWith(f.path, a, "", "{\"Image\":\"moby/buildkit:latest\"}");
    try testing.expectEqual(@as(u16, 501), lone.status);
    try expectContains(lone.body, "other than buildx's builder");
    const flagged = try createWith(f.path, a, "?name=buildx_buildkit_x0", "{\"Image\":\"moby/buildkit:latest\",\"Cmd\":[\"--oci-worker=false\"]}");
    try testing.expectEqual(@as(u16, 501), flagged.status);
    try expectContains(flagged.body, "buildkitd flag --oci-worker=false");
}

test "docker api: a version out of 1.24 to 1.52 is Docker's 400" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    try expectMessage(&f, "GET", "/v1.53/_ping", 400, "client version 1.53 is too new. Maximum supported API version is 1.52");
    try expectMessage(&f, "GET", "/v1.23/_ping", 400, "client version 1.23 is too old. Minimum supported API version is 1.24, please upgrade your client to a newer version");
    try expectMessage(&f, "GET", "/v2.0/_ping", 400, "client version 2.0 is too new. Maximum supported API version is 1.52");
    // Not a version prefix: just an unknown path.
    try expectMessage(&f, "GET", "/vault/x", 501, "not supported by zig-runner yet: GET /vault/x");
}

test "docker api: requests are kept alive and pipelined requests are all answered" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const fd = try connect(f.path);
    defer _ = linux.close(fd);
    const one = try askOn(fd, "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", answer_ms);
    defer testing.allocator.free(one.text);
    try testing.expectEqual(@as(u16, 200), statusOf(one.text));
    try testing.expect(!one.closed);
    try expectContains(one.text, "Connection: keep-alive");
    const both = "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\nGET /nope HTTP/1.1\r\nHost: d\r\n\r\n";
    // The two answers may come in one read or in two: until both are in, or `answer_ms`.
    var heard: std.ArrayList(u8) = .empty;
    defer heard.deinit(testing.allocator);
    const until = nowMs() + answer_ms;
    var first_round = true;
    while (std.mem.count(u8, heard.items, "HTTP/1.1 ") < 2 and nowMs() < until) {
        const part = try askOn(fd, if (first_round) both else "", 100);
        defer testing.allocator.free(part.text);
        first_round = false;
        try heard.appendSlice(testing.allocator, part.text);
    }
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, heard.items, "HTTP/1.1 "));
    try expectContains(heard.items, "GET /nope");
    const st = f.server.stats();
    try testing.expectEqual(@as(u32, 3), st.requests);
    try testing.expectEqual(@as(u32, 1), st.unsupported);
    try testing.expectEqual(@as(u32, 1), st.connections);
}

test "docker api: Connection: close and HTTP/1.0 close after the answer" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const a = try ask(f.path, "GET /_ping HTTP/1.1\r\nHost: d\r\nConnection: close\r\n\r\n", answer_ms);
    defer testing.allocator.free(a.text);
    try testing.expectEqual(@as(u16, 200), statusOf(a.text));
    try expectContains(a.text, "Connection: close");
    const b = try ask(f.path, "GET /_ping HTTP/1.0\r\n\r\n", answer_ms);
    defer testing.allocator.free(b.text);
    try testing.expectEqual(@as(u16, 200), statusOf(b.text));
    try expectContains(b.text, "Connection: close");
}

test "docker api: malformed requests are 400 and closed, never a crash" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const bad = [_][]const u8{
        "this is not http\r\n\r\n",
        "GET\r\n\r\n",
        "GET /_ping\r\n\r\n",
        "GET /_ping HTTP/1.1 extra\r\nHost: d\r\n\r\n",
        "get /_ping HTTP/1.1\r\nHost: d\r\n\r\n",
        "GET _ping HTTP/1.1\r\nHost: d\r\n\r\n",
        "GET /_ping HTTP/2.0\r\nHost: d\r\n\r\n",
        "GET /_ping HTTP/1.1\r\n\r\n",
        "GET /_ping HTTP/1.1\r\nHost: d\r\nno colon here\r\n\r\n",
        "GET /_ping HTTP/1.1\r\nHost: d\r\n folded: x\r\n\r\n",
        "GET /_ping HTTP/1.1\r\nHost: d\r\nBad Name: x\r\n\r\n",
        "GET /_ping HTTP/1.1\r\nHost: d\r\nX: a\x00b\r\n\r\n",
        "POST /build HTTP/1.1\r\nHost: d\r\nContent-Length: abc\r\n\r\n",
        "POST /build HTTP/1.1\r\nHost: d\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n",
        "POST /build HTTP/1.1\r\nHost: d\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
        "POST /build HTTP/1.1\r\nHost: d\r\nTransfer-Encoding: gzip\r\n\r\n",
        "GET /_ping HTTP/1.1\nHost: d\n\n\r\n\r\n",
    };
    for (bad) |req| {
        const r = try ask(f.path, req, answer_ms);
        defer testing.allocator.free(r.text);
        errdefer std.debug.print("ERROR request {any}\n", .{req});
        try testing.expectEqual(@as(u16, 400), statusOf(r.text));
        try expectContains(bodyOf(r.text), "malformed HTTP request");
        try testing.expect(r.closed or std.mem.indexOf(u8, r.text, "Connection: close") != null);
    }
    // Binary noise, and a connection that sends nothing and goes: the server is still there.
    const noise = try ask(f.path, "\xff\xfe\x00\x01\r\n\r\n", answer_ms);
    defer testing.allocator.free(noise.text);
    try testing.expectEqual(@as(u16, 400), statusOf(noise.text));
    const fd = try connect(f.path);
    _ = linux.close(fd);
    const ok = try get(f.path, "/_ping");
    defer testing.allocator.free(ok);
    try testing.expectEqual(@as(u16, 200), statusOf(ok));
}

test "docker api: an oversized head is 431 and an oversized target 414" {
    var cfg = test_cfg;
    cfg.limits.header_bytes = 1024;
    cfg.limits.target_bytes = 100;
    var f = try Fixture.start(cfg);
    defer _ = f.finish();
    const big = try std.fmt.allocPrint(testing.allocator, "GET /_ping HTTP/1.1\r\nHost: d\r\nX-Fill: {s}\r\n\r\n", .{repeat("a", 2000)});
    defer testing.allocator.free(big);
    const a = try ask(f.path, big, answer_ms);
    defer testing.allocator.free(a.text);
    try testing.expectEqual(@as(u16, 431), statusOf(a.text));
    // No end to the head at all: the same, without waiting for one.
    const endless = try ask(f.path, "GET /_ping HTTP/1.1\r\n" ++ comptime repeat("X: b\r\n", 400), answer_ms);
    defer testing.allocator.free(endless.text);
    try testing.expectEqual(@as(u16, 431), statusOf(endless.text));
    const long = try std.fmt.allocPrint(testing.allocator, "GET /{s} HTTP/1.1\r\nHost: d\r\n\r\n", .{repeat("p", 200)});
    defer testing.allocator.free(long);
    const b = try ask(f.path, long, answer_ms);
    defer testing.allocator.free(b.text);
    try testing.expectEqual(@as(u16, 414), statusOf(b.text));
}

test "docker api: a head that stalls is 408 and a silent connection is closed, within the limits" {
    {
        var cfg = test_cfg;
        cfg.limits.header_ms = 200;
        cfg.limits.idle_ms = never_ms;
        var f = try Fixture.start(cfg);
        defer _ = f.finish();
        const slow = try ask(f.path, "GET /_ping HTTP/1.1\r\nHost: d\r\n", answer_ms);
        defer testing.allocator.free(slow.text);
        try testing.expectEqual(@as(u16, 408), statusOf(slow.text));
        try testing.expect(slow.closed);
        try testing.expectEqual(@as(u32, 1), f.server.stats().timeouts);
    }
    var cfg = test_cfg;
    cfg.limits.header_ms = never_ms;
    cfg.limits.idle_ms = 300;
    var f = try Fixture.start(cfg);
    defer _ = f.finish();
    const idle = try ask(f.path, "", answer_ms);
    defer testing.allocator.free(idle.text);
    try testing.expect(idle.closed);
    try testing.expectEqualStrings("", idle.text);
    // A kept connection that goes quiet after an answer is closed too.
    const fd = try connect(f.path);
    defer _ = linux.close(fd);
    const one = try askOn(fd, "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", answer_ms);
    defer testing.allocator.free(one.text);
    try testing.expectEqual(@as(u16, 200), statusOf(one.text));
    const after = try askOn(fd, "", answer_ms);
    defer testing.allocator.free(after.text);
    try testing.expect(after.closed);
}

test "docker api: a request with a body is answered at once, then its body is dropped and the connection closed" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const fd = try connect(f.path);
    defer _ = linux.close(fd);
    const head = "POST /v1.41/build?t=x HTTP/1.1\r\nHost: d\r\nContent-Length: 1000000\r\n\r\n";
    _ = linux.sendto(fd, head.ptr, head.len, linux.MSG.NOSIGNAL, null, 0);
    // The answer comes before the body is sent.
    var got = try askOn(fd, "", answer_ms);
    try testing.expectEqual(@as(u16, 501), statusOf(got.text));
    try expectContains(got.text, build_stage_1b);
    try expectContains(got.text, "Connection: close");
    testing.allocator.free(got.text);
    // And the client may still send all of it: it is read, not reset.
    const chunk = repeat("x", 65536);
    var sent: usize = 0;
    while (sent < 1_000_000) {
        const n = @min(chunk.len, 1_000_000 - sent);
        const rc = linux.sendto(fd, chunk.ptr, n, linux.MSG.NOSIGNAL, null, 0);
        if (linux.errno(rc) != .SUCCESS) break;
        sent += rc;
    }
    try testing.expectEqual(@as(usize, 1_000_000), sent);
    got = try askOn(fd, "", answer_ms);
    defer testing.allocator.free(got.text);
    try testing.expect(got.closed);
}

test "docker api: a client whose body never ends is let go after the drain limit" {
    var cfg = test_cfg;
    cfg.limits.drain_bytes = 100_000;
    cfg.limits.drain_ms = 300;
    cfg.limits.idle_ms = never_ms;
    cfg.limits.body_idle_ms = never_ms;
    var f = try Fixture.start(cfg);
    defer _ = f.finish();
    const fd = try connect(f.path);
    defer _ = linux.close(fd);
    const head = "POST /networks/prune HTTP/1.1\r\nHost: d\r\nTransfer-Encoding: chunked\r\n\r\n";
    const r = try askOn(fd, head, answer_ms);
    defer testing.allocator.free(r.text);
    try testing.expectEqual(@as(u16, 501), statusOf(r.text));
    // The server's end of writing comes with its answer; a hang-up only once it has closed, which
    // is after the drain. The body never ends, and no other limit is short.
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = 0, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), linux.poll(&fds, 1, answer_ms));
    try testing.expect(fds[0].revents & linux.POLL.HUP != 0);
}

test "docker api: with every connection busy the next is 503, and stop does not wait for them" {
    var cfg = test_cfg;
    cfg.limits.max_connections = 2;
    cfg.limits.idle_ms = never_ms;
    var f = try Fixture.start(cfg);
    const a = try connect(f.path);
    defer _ = linux.close(a);
    const b = try connect(f.path);
    defer _ = linux.close(b);
    // Each holds a connection open and silent (the idle limit is `never_ms`).
    const one = try askOn(a, "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", answer_ms);
    testing.allocator.free(one.text);
    const two = try askOn(b, "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", answer_ms);
    testing.allocator.free(two.text);
    const third = try ask(f.path, "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", answer_ms);
    defer testing.allocator.free(third.text);
    try testing.expectEqual(@as(u16, 503), statusOf(third.text));
    const kept_path = try testing.allocator.dupe(u8, f.path);
    defer testing.allocator.free(kept_path);
    const t0 = nowMs();
    const st = f.finish();
    try testing.expect(nowMs() - t0 < answer_ms);
    try testing.expectEqual(@as(u32, 1), st.busy);
    try testing.expectEqual(@as(u32, 3), st.connections);
    // The socket's file is gone with the server.
    try testing.expectError(error.Connect, connect(kept_path));
}

test "docker api: a socket path past sun_path is bound through its directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var dir: std.ArrayList(u8) = .empty;
    defer dir.deinit(testing.allocator);
    try dir.appendSlice(testing.allocator, root);
    while (dir.items.len < 130) {
        try dir.appendSlice(testing.allocator, "/long-directory-name");
        try tmp.dir.createDirPath(testing.io, dir.items[root.len + 1 ..]);
    }
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/docker.sock", .{dir.items});
    defer testing.allocator.free(path);
    const server = try Server.start(testing.allocator, testing.io, path, test_cfg);
    defer _ = server.stop();
    const text = try get(path, "/_ping");
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(u16, 200), statusOf(text));
    const st = try tmp.dir.statFile(testing.io, path[root.len + 1 ..], .{});
    try testing.expect(st.kind == .unix_domain_socket);
}

test "docker api: a long socket path whose directory is gone: no server, and the bind names the directory" {
    // Past sun_path the address goes through the directory, so a missing directory used to read as
    // NameTooLong, and the busy-connections test failed wherever its temp path ran past 107 bytes.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var dir: std.ArrayList(u8) = .empty;
    defer dir.deinit(testing.allocator);
    try dir.appendSlice(testing.allocator, root);
    while (dir.items.len < 130) try dir.appendSlice(testing.allocator, "/long-directory-name");
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/docker.sock", .{dir.items});
    defer testing.allocator.free(path);
    try testing.expectError(error.Connect, connect(path));
    try testing.expectError(error.FileNotFound, Server.start(testing.allocator, testing.io, path, test_cfg));
}

test "docker api: the socket is 0666 and a second server on the same path is refused" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = try zpath(&buf, "{s}", .{f.path});
    var stx: linux.Statx = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .MODE = true }, &stx)));
    try testing.expectEqual(@as(u16, 0o666), stx.mode & 0o7777);
    try testing.expectError(error.AddressInUse, Server.start(testing.allocator, testing.io, f.path, test_cfg));
}

test "docker api: the log line's counts" {
    var f = try Fixture.start(test_cfg);
    const a = try get(f.path, "/_ping");
    testing.allocator.free(a);
    const b = try get(f.path, "/plugins");
    testing.allocator.free(b);
    const c = try ask(f.path, "junk\r\n\r\n", answer_ms);
    testing.allocator.free(c.text);
    const st = f.finish();
    try testing.expectEqual(Stats{ .connections = 3, .requests = 3, .unsupported = 1, .refused = 1, .beyond = 1 }, st);
}

// For recording a real `docker` CLI's traffic (`testdata/docker_api/`): with
// `ZIG_TEST_DOCKER_API_SERVE=<socket path>` the server runs there until `<socket path>.stop` is
// made (`touch`), and a CLI with `DOCKER_HOST=unix://<path>` talks to it. Skipped otherwise.
test "docker api: serve for a real CLI (ZIG_TEST_DOCKER_API_SERVE=<socket>, ends when <socket>.stop exists)" {
    var env = try std.testing.environ.createMap(testing.allocator);
    defer env.deinit();
    const path = env.get("ZIG_TEST_DOCKER_API_SERVE") orelse return error.SkipZigTest;
    const server = try Server.start(testing.allocator, testing.io, path, .{ .job = "0123456789abcdef", .version = "v0.0.0-recorded" });
    defer _ = server.stop();
    const stop = try std.fmt.allocPrint(testing.allocator, "{s}.stop", .{path});
    defer testing.allocator.free(stop);
    const dir = std.fs.path.dirname(path) orelse ".";
    const ino = try fdOf(linux.inotify_init1(linux.IN.CLOEXEC));
    defer _ = linux.close(ino);
    var dir_z: [std.fs.max_path_bytes]u8 = undefined;
    const dz = try zpath(&dir_z, "{s}", .{dir});
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.inotify_add_watch(ino, dz, linux.IN.CREATE | linux.IN.MOVED_TO)));
    var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        std.Io.Dir.cwd().access(testing.io, stop, .{}) catch {
            const rc = linux.read(ino, &buf, buf.len);
            if (linux.errno(rc) == .INTR) continue;
            continue;
        };
        break;
    }
}

// --- a real docker CLI's traffic, recorded (testdata/docker_api/, cli-transcript.txt) ---

const Capture = struct { name: []const u8, request: []const u8, response: []const u8 };

/// What the docker CLI 29.9.3 sent the server of this stage, and what it answered, as a proxy
/// between the two wrote it down (`docker version`, `docker info`, `docker build .` of the legacy
/// builder with and without `-t`, `--build-arg` and `--target`, a BuildKit build's `/grpc` and its
/// builder's inspect, `docker ps`, `docker images`).
const captures = [_]Capture{
    .{ .name = "version", .request = @embedFile("testdata/docker_api/01-version.req"), .response = @embedFile("testdata/docker_api/01-version.resp") },
    .{ .name = "info", .request = @embedFile("testdata/docker_api/02-info.req"), .response = @embedFile("testdata/docker_api/02-info.resp") },
    .{ .name = "build", .request = @embedFile("testdata/docker_api/03-build.req"), .response = @embedFile("testdata/docker_api/03-build.resp") },
    .{ .name = "build with args", .request = @embedFile("testdata/docker_api/04-build-args.req"), .response = @embedFile("testdata/docker_api/04-build-args.resp") },
    .{ .name = "grpc", .request = @embedFile("testdata/docker_api/05-grpc.req"), .response = @embedFile("testdata/docker_api/05-grpc.resp") },
    .{ .name = "buildx builder", .request = @embedFile("testdata/docker_api/06-buildx-builder.req"), .response = @embedFile("testdata/docker_api/06-buildx-builder.resp") },
    .{ .name = "ps", .request = @embedFile("testdata/docker_api/07-ps.req"), .response = @embedFile("testdata/docker_api/07-ps.resp") },
    .{ .name = "images", .request = @embedFile("testdata/docker_api/08-images.req"), .response = @embedFile("testdata/docker_api/08-images.resp") },
};

/// The methods of the requests in `stream`, up to the first one that has a body.
fn methodsOf(a: Allocator, stream: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var rest = stream;
    while (std.mem.indexOf(u8, rest, "\r\n\r\n")) |end| {
        const head = rest[0..end];
        try out.append(a, head[0 .. std.mem.indexOfScalar(u8, head, ' ') orelse head.len]);
        if (std.ascii.findIgnoreCase(head, "transfer-encoding:") != null or
            std.ascii.findIgnoreCase(head, "content-length: ") != null and
                std.ascii.findIgnoreCase(head, "content-length: 0") == null) break;
        rest = rest[end + 4 ..];
    }
    return out.items;
}

const Response = struct { head: []const u8, body: []const u8 };

/// The responses in `stream`, `methods` being the requests' (a HEAD's has no body). A last one cut
/// short is left out.
fn responsesOf(a: Allocator, stream: []const u8, methods: []const []const u8) ![]const Response {
    var out: std.ArrayList(Response) = .empty;
    var rest = stream;
    for (methods) |m| {
        const end = std.mem.indexOf(u8, rest, "\r\n\r\n") orelse break;
        const head = rest[0..end];
        var n: usize = 0;
        if (std.ascii.findIgnoreCase(head, "content-length: ")) |i| {
            const from = i + "content-length: ".len;
            const to = std.mem.indexOfScalarPos(u8, head, from, '\r') orelse head.len;
            n = try std.fmt.parseInt(usize, head[from..to], 10);
        }
        if (std.mem.eql(u8, m, "HEAD")) n = 0;
        if (rest.len < end + 4 + n) break;
        try out.append(a, .{ .head = head, .body = rest[end + 4 ..][0..n] });
        rest = rest[end + 4 + n ..];
    }
    return out.items;
}

/// The lines of `head` but the ones that name this machine or this body's length, sorted.
fn stableHead(a: Allocator, head: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |l| {
        if (std.ascii.startsWithIgnoreCase(l, "server:") or std.ascii.startsWithIgnoreCase(l, "content-length:")) continue;
        try out.append(a, l);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return out.items;
}

/// Whether `got` is what `want` is, as JSON: the same keys and kinds of value all the way down,
/// what a machine's values differ in left alone (a `message` must be the same text).
fn sameShape(want: std.json.Value, got: std.json.Value, key: []const u8) bool {
    if (std.meta.activeTag(want) != std.meta.activeTag(got)) return false;
    switch (want) {
        .object => |wo| {
            if (wo.count() != got.object.count()) return false;
            var it = wo.iterator();
            while (it.next()) |e| {
                const g = got.object.get(e.key_ptr.*) orelse return false;
                if (!sameShape(e.value_ptr.*, g, e.key_ptr.*)) return false;
            }
            return true;
        },
        .array => |wa| {
            if (wa.items.len == 0 or got.array.items.len == 0) return wa.items.len == got.array.items.len;
            return sameShape(wa.items[0], got.array.items[0], key);
        },
        .string => |s| return !std.mem.eql(u8, key, "message") or std.mem.eql(u8, s, got.string),
        .bool => |b| return b == got.bool,
        else => return true,
    }
}

test "docker api: a real docker CLI's traffic, replayed, is answered as it was (version, info, build, BuildKit, ps, images)" {
    var f = try Fixture.start(.{ .job = "0123456789abcdef", .version = "v0.0.0-recorded" });
    defer _ = f.finish();
    for (captures) |c| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        errdefer std.debug.print("ERROR capture {s}\n", .{c.name});
        const methods = try methodsOf(a, c.request);
        const want = try responsesOf(a, c.response, methods);
        try testing.expectEqual(methods.len, want.len);
        // Everything the CLI sent, at once, as the CLI sent it; then what comes back.
        const fd = try connect(f.path);
        defer _ = linux.close(fd);
        var got_bytes: std.ArrayList(u8) = .empty;
        var sent = false;
        const end = nowMs() + answer_ms;
        var got: []const Response = &.{};
        while (nowMs() < end and got.len < want.len) {
            const heard = try askOn(fd, if (sent) "" else c.request, 100);
            defer testing.allocator.free(heard.text);
            sent = true;
            try got_bytes.appendSlice(a, heard.text);
            got = try responsesOf(a, got_bytes.items, methods);
            if (heard.closed) break;
        }
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| {
            try testing.expectEqualDeep(try stableHead(a, w.head), try stableHead(a, g.head));
            if (std.mem.indexOf(u8, w.head, "application/json") != null) {
                const pw = try std.json.parseFromSliceLeaky(std.json.Value, a, w.body, .{});
                const pg = try std.json.parseFromSliceLeaky(std.json.Value, a, g.body, .{});
                try testing.expect(sameShape(pw, pg, ""));
            } else try testing.expectEqualStrings(w.body, g.body);
        }
    }
}

test "docker api: a path of bytes that are not UTF-8 or too long still makes a JSON message" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const bad = try get(f.path, "/\xff\xfe");
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(u16, 501), statusOf(bad));
    var p = try std.json.parseFromSlice(std.json.Value, testing.allocator, bodyOf(bad), .{});
    defer p.deinit();
    try testing.expectEqualStrings("not supported by zig-runner yet: GET /\u{FFFD}\u{FFFD}", p.value.object.get("message").?.string);
    // 300 bytes of a three-byte character: cut between characters, not inside one.
    const long = try get(f.path, "/" ++ comptime repeat("\xe2\x82\xac", 100));
    defer testing.allocator.free(long);
    var q = try std.json.parseFromSlice(std.json.Value, testing.allocator, bodyOf(long), .{});
    defer q.deinit();
    const msg = q.value.object.get("message").?.string;
    try testing.expect(std.unicode.utf8ValidateSlice(msg));
    try testing.expect(std.mem.indexOf(u8, msg, "\u{FFFD}") == null);
    try testing.expect(msg.len <= "not supported by zig-runner yet: GET ".len + 200);
}

test "docker api: only canonical version prefixes are accepted" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const prefix_error = "invalid API version prefix: a version is /v1.NN, with no sign or leading zero";
    for ([_][]const u8{ "/v1.+40/_ping", "/v1.-40/_ping", "/v01.52/_ping", "/v1.052/_ping", "/v1.99999/_ping", "/v1234.1/_ping", "/v1./_ping", "/v1.4x/_ping" }) |target| {
        errdefer std.debug.print("ERROR target {s}\n", .{target});
        try expectMessage(&f, "GET", target, 400, prefix_error);
    }
    const ok = try get(f.path, "/v1.40/_ping");
    defer testing.allocator.free(ok);
    try testing.expectEqual(@as(u16, 200), statusOf(ok));
}

test "docker api: the Server header names no version, /info's Name is the job's hostname or a neutral one" {
    var cfg = test_cfg;
    cfg.hostname = "ci-box";
    var f = try Fixture.start(cfg);
    const ping = try get(f.path, "/_ping");
    defer testing.allocator.free(ping);
    try expectContains(ping, "Server: zig-runner (linux)\r\n");
    try testing.expect(std.mem.indexOf(u8, ping, "9.9.9") == null);
    const info = try get(f.path, "/info");
    defer testing.allocator.free(info);
    try expectContains(info, "\"Name\":\"ci-box\"");
    _ = f.finish();
    var g = try Fixture.start(test_cfg);
    defer _ = g.finish();
    const info2 = try get(g.path, "/info");
    defer testing.allocator.free(info2);
    try expectContains(info2, "\"Name\":\"zig-runner\"");
}

var test_now: u32 = 0;
fn testClock() u32 {
    return test_now;
}

test "docker api: the budget refills with the clock, and a stale reading refills and moves nothing" {
    const lim: Limits = .{ .rate_per_s = 20, .burst = 5 };
    test_now = 1_000;
    var bucket: std.atomic.Value(u64) = .init(@as(u64, lim.burst) * 1000 << 32 | test_now);
    // The burst, then none: the wait is the time to the next token (50 ms at 20 a second).
    for (0..5) |_| try testing.expectEqual(@as(?u32, null), takeToken(&bucket, lim, testClock));
    try testing.expectEqual(@as(?u32, 50), takeToken(&bucket, lim, testClock));
    test_now += 25;
    try testing.expectEqual(@as(?u32, 25), takeToken(&bucket, lim, testClock));
    test_now += 25;
    try testing.expectEqual(@as(?u32, null), takeToken(&bucket, lim, testClock));
    try testing.expectEqual(@as(?u32, 50), takeToken(&bucket, lim, testClock));
    // A long quiet refills to the burst and no further.
    test_now += 60_000;
    for (0..5) |_| try testing.expectEqual(@as(?u32, null), takeToken(&bucket, lim, testClock));
    try testing.expect(takeToken(&bucket, lim, testClock) != null);
    // A reading older than the bucket's last refill (a thread that read the clock, lost a race and
    // retried): not the 2^32 milliseconds that `now -% last` would make it, and `last` stays.
    const before = bucket.load(.acquire);
    test_now -= 40;
    try testing.expect(takeToken(&bucket, lim, testClock) != null);
    try testing.expectEqual(before, bucket.load(.acquire));
    test_now += 40 + 50;
    try testing.expectEqual(@as(?u32, null), takeToken(&bucket, lim, testClock));
    // The clock wrapping round is no jump back either.
    test_now = 5;
    bucket.store(@as(u64, 2) * 1000 << 32 | 0xffff_fff0, .release);
    try testing.expectEqual(@as(?u32, null), takeToken(&bucket, lim, testClock));
    try testing.expectEqual(@as(?u32, null), takeToken(&bucket, lim, testClock));
}

var racing_calls: u32 = 0;
/// A clock that reads late the first time: the thread that took the reading was passed by another.
fn racingClock() u32 {
    racing_calls += 1;
    return if (racing_calls == 1) 100 else 900;
}

test "docker api: a retry reads the clock again, so a stale first reading refills nothing" {
    const lim: Limits = .{ .rate_per_s = 1000, .burst = 3 };
    // Another thread refilled at 500 and took a token: 1.5 tokens left.
    var bucket: std.atomic.Value(u64) = .init(@as(u64, 1500) << 32 | 500);
    racing_calls = 0;
    // 100 is behind 500: nothing to refill from, 1.5 tokens, so one is taken at once; the next
    // reading (900) is the one that counts for what follows.
    try testing.expectEqual(@as(?u32, null), takeToken(&bucket, lim, racingClock));
    try testing.expectEqual(@as(u64, 500), bucket.load(.acquire) >> 32);
    try testing.expectEqual(@as(u32, 500), @as(u32, @truncate(bucket.load(.acquire))));
}

test "docker api: over its budget a job's API is told 429 once, after a wait, and let go; the rest is counted" {
    var cfg = test_cfg;
    cfg.limits.rate_per_s = 1;
    cfg.limits.burst = 5;
    cfg.limits.deny_delay_ms = 50;
    var f = try Fixture.start(cfg);
    const fd = try connect(f.path);
    defer _ = linux.close(fd);
    const batch = comptime repeat("GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", 12);
    var heard: std.ArrayList(u8) = .empty;
    defer heard.deinit(testing.allocator);
    const until = nowMs() + answer_ms;
    var first = true;
    var closed = false;
    while (!closed and nowMs() < until) {
        const part = try askOn(fd, if (first) batch else "", 100);
        defer testing.allocator.free(part.text);
        first = false;
        closed = part.closed;
        try heard.appendSlice(testing.allocator, part.text);
    }
    // Five answered at the rate of the burst, the sixth refused and the connection closed: the
    // other six were never read.
    try testing.expect(closed);
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, heard.items, "HTTP/1.1 200 "));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, heard.items, "HTTP/1.1 429 "));
    try expectContains(heard.items, "too many requests to this job's Docker API");
    const st = f.finish();
    try testing.expectEqual(@as(u32, 1), st.limited);
    try testing.expect(st.beyond >= 1);
}

test "docker api: settle waits for what a client sent before it went to be counted" {
    var cfg = test_cfg;
    cfg.test_route_delay_ms = 300;
    cfg.limits.settle_ms = never_ms;
    cfg.limits.idle_ms = never_ms;
    var f = try Fixture.start(cfg);
    defer _ = f.finish();
    {
        // A request written and the client gone without reading the answer, as a step ends.
        const fd = try connect(f.path);
        const req = "GET /images/json HTTP/1.1\r\nHost: d\r\n\r\n";
        _ = linux.sendto(fd, req.ptr, req.len, linux.MSG.NOSIGNAL, null, 0);
        _ = linux.close(fd);
    }
    f.server.settle();
    // The request was routed and counted by the time it returned, though it was held 300 ms.
    try testing.expectEqual(@as(u32, 1), f.server.stats().beyond);
    // With nothing sent, nothing to wait for, and an idle kept connection answers at once.
    const keep = try connect(f.path);
    defer _ = linux.close(keep);
    const one = try askOn(keep, "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", answer_ms);
    testing.allocator.free(one.text);
    const t1 = nowMs();
    f.server.settle();
    try testing.expect(nowMs() - t1 < answer_ms);
    try testing.expectEqual(@as(u32, 1), f.server.stats().beyond);
}

test "docker api: an oversized head is counted as refused, a stalled one as a timeout and refused" {
    var cfg = test_cfg;
    cfg.limits.header_bytes = 256;
    cfg.limits.header_ms = 150;
    var f = try Fixture.start(cfg);
    const big = try ask(f.path, "GET /_ping HTTP/1.1\r\nX: " ++ comptime repeat("a", 400) ++ "\r\n\r\n", answer_ms);
    testing.allocator.free(big.text);
    const slow = try ask(f.path, "GET /_ping HTTP/1.1\r\n", answer_ms);
    testing.allocator.free(slow.text);
    const st = f.finish();
    try testing.expectEqual(@as(u32, 2), st.refused);
    try testing.expectEqual(@as(u32, 1), st.timeouts);
}

test "docker api: /version and /info are made once" {
    var f = try Fixture.start(test_cfg);
    defer _ = f.finish();
    const a = try get(f.path, "/info");
    defer testing.allocator.free(a);
    const b = try get(f.path, "/info");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings(bodyOf(a), bodyOf(b));
}

var hook_bucket: *std.atomic.Value(u64) = undefined;
var hook_calls: u32 = 0;
/// A clock that, on its first reading, is also another thread: it refills the bucket and takes a
/// token between the loop's load and its swap, so that the swap fails and the loop goes round again.
fn interferingClock() u32 {
    hook_calls += 1;
    if (hook_calls == 1) {
        hook_bucket.store(@as(u64, 1000) << 32 | 900, .release);
        return 150;
    }
    return 950;
}

test "docker api: a compare-and-swap that loses goes round again with a new reading and the new bucket" {
    const lim: Limits = .{ .rate_per_s = 10, .burst = 5 };
    var bucket: std.atomic.Value(u64) = .init(@as(u64, 3000) << 32 | 100);
    hook_bucket = &bucket;
    hook_calls = 0;
    try testing.expectEqual(@as(?u32, null), takeToken(&bucket, lim, interferingClock));
    try testing.expectEqual(@as(u32, 2), hook_calls);
    // 1000 left by the other thread at 900, 50 ms to 950 at 10 a second: 500 more, one taken.
    try testing.expectEqual(@as(u64, 500), bucket.load(.acquire) >> 32);
    try testing.expectEqual(@as(u32, 950), @as(u32, @truncate(bucket.load(.acquire))));
}

test "docker api: settle returns at once for an idle connection opened before the first settle, and for one that answered one" {
    var cfg = test_cfg;
    cfg.limits.settle_ms = never_ms;
    cfg.limits.idle_ms = never_ms;
    var f = try Fixture.start(cfg);
    defer _ = f.finish();
    const idle = try connect(f.path);
    defer _ = linux.close(idle);
    const one = try askOn(idle, "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", answer_ms);
    testing.allocator.free(one.text);
    // A connection that has not said a word, too.
    const silent = try connect(f.path);
    defer _ = linux.close(silent);
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        errdefer std.debug.print("ERROR settle round {d}\n", .{round});
        const t0 = nowMs();
        f.server.settle();
        try testing.expect(nowMs() - t0 < answer_ms);
    }
    // Still served after them.
    const again = try askOn(idle, "GET /_ping HTTP/1.1\r\nHost: d\r\n\r\n", answer_ms);
    defer testing.allocator.free(again.text);
    try testing.expectEqual(@as(u16, 200), statusOf(again.text));
}

// --- containers, with a fake runner ---

/// A runner whose containers are threads of the test's: a container's command says what it does.
/// `echo WORDS` writes them; `both` writes `out` on stdout and `err` on stderr; `exit N` ends
/// with N; `sleep` waits to be signalled, and says which signal it got; `lines N` writes lines
/// 1 to N. A command starting `fail` does not start.
const FakeRunner = struct {
    pulls: std.atomic.Value(u32) = .init(0),
    /// What it was asked to push, `<target> <image ID's short form> <base> <user>` a line.
    pushed: std.ArrayList(u8) = .empty,
    /// `pushed` is written on the server's connection thread and read on the test's: the answer
    /// coming back over the socket orders them, but only this lock says so to ThreadSanitizer.
    pushed_mu: std.Io.Mutex = .init,
    /// An image store of the test's: its pushes are then the real one (`oci/push.zig`), the test's
    /// own user the image's root, as on a rootless runner (`Backend.ids`).
    store: []const u8 = "",

    /// What it was asked to push so far, read under the lock its push writes under.
    fn pushedSoFar(fr: *FakeRunner) []const u8 {
        fr.pushed_mu.lockUncancelable(testing.io);
        defer fr.pushed_mu.unlock(testing.io);
        return fr.pushed.items;
    }

    fn clearPushed(fr: *FakeRunner) void {
        fr.pushed_mu.lockUncancelable(testing.io);
        defer fr.pushed_mu.unlock(testing.io);
        fr.pushed.clearRetainingCapacity();
    }

    fn runner(fr: *FakeRunner) Runner {
        return .{ .ptr = fr, .pullFn = pull, .startFn = start, .pushFn = push, .loginFn = login, .layoutFn = layout };
    }

    fn login(_: *anyopaque, a: Allocator, req: LoginRequest) anyerror!Login {
        var c: registry.Client = .{ .arena = a, .io = testing.io, .ref = req.server, .creds = req.creds };
        c.login() catch |e| return if (e == error.Unauthorized) .{ .refused = c.why } else .{ .failed = @errorName(e) };
        return .ok;
    }

    /// The image's layout: with a `store`, the real one; else of blobs made up in memory.
    fn layout(ptr: *anyopaque, a: Allocator, req: LayoutRequest) anyerror!Laid {
        const fr: *FakeRunner = @ptrCast(@alignCast(ptr));
        if (fr.store.len > 0) {
            var why: []const u8 = "";
            return .{ .laid = oci_push.layout(a, testing.allocator, testing.io, .{ .root = fr.store }, .{
                .lowers = req.image.lowers,
                .config = req.image.config,
                .created_ms = req.image.created_ms,
            }, .{ .names = req.names, .ids = .{ .base = linux.getuid(), .count = 1 }, .docker = req.docker }, &why) catch |e|
                return .{ .failed = if (why.len > 0) why else @errorName(e) } };
        }
        return .{ .laid = try fakeLayout(a, req) };
    }

    /// Says each kind of progress once, as `push.push` would, and fails a target in `denied/`
    /// with a registry's words; with a `store`, the real push.
    fn push(ptr: *anyopaque, a: Allocator, req: PushRequest) anyerror!Pushed {
        const fr: *FakeRunner = @ptrCast(@alignCast(ptr));
        if (fr.store.len > 0) {
            var why: []const u8 = "";
            const pushed = oci_push.push(a, testing.allocator, testing.io, .{ .root = fr.store }, .{
                .lowers = req.image.lowers,
                .config = req.image.config,
                .created_ms = req.image.created_ms,
            }, .{
                .target = req.target,
                .creds = req.creds,
                .ids = .{ .base = linux.getuid(), .count = 1 },
                .progress = req.progress,
            }, &why) catch |e| return .{ .failed = if (why.len > 0) why else @errorName(e) };
            return .{ .pushed = pushed };
        }
        {
            fr.pushed_mu.lockUncancelable(testing.io);
            defer fr.pushed_mu.unlock(testing.io);
            try fr.pushed.print(testing.allocator, "{s} {s} {s} {s}\n", .{
                req.target,
                docker_images.short(req.image.id),
                req.image.base,
                if (req.creds) |cr| cr.username else "nobody",
            });
        }
        if (std.mem.indexOf(u8, req.target, "denied/") != null)
            return .{ .failed = "registry.test/denied/app:v1: HTTP 403 DENIED: requested access to the resource is denied" };
        const p = req.progress;
        p.eventFn(p.ptr, .{ .digest = "aaaaaaaaaaaa", .what = .preparing });
        p.eventFn(p.ptr, .{ .digest = "aaaaaaaaaaaa", .what = .exists });
        p.eventFn(p.ptr, .{ .digest = "bbbbbbbbbbbb", .what = .preparing });
        p.eventFn(p.ptr, .{ .digest = "bbbbbbbbbbbb", .what = .mounted, .from = "library/alpine" });
        p.eventFn(p.ptr, .{ .digest = "cccccccccccc", .what = .preparing });
        p.eventFn(p.ptr, .{ .digest = "cccccccccccc", .what = .pushing, .total = 10 });
        p.eventFn(p.ptr, .{ .digest = "cccccccccccc", .what = .pushing, .bytes = 10, .total = 10 });
        p.eventFn(p.ptr, .{ .digest = "cccccccccccc", .what = .pushed, .bytes = 10, .total = 10 });
        return .{ .pushed = .{ .digest = try std.fmt.allocPrint(a, "sha256:{s}", .{&@as([64]u8, @splat('d'))}), .size = 528 } };
    }

    fn pull(ptr: *anyopaque, a: Allocator, ref: []const u8, auth: ?Auth, progress: Progress) anyerror!Built {
        const fr: *FakeRunner = @ptrCast(@alignCast(ptr));
        _ = fr.pulls.fetchAdd(1, .acq_rel);
        if (std.mem.startsWith(u8, ref, "missing/")) return .{ .failed = "manifest unknown" };
        progress.say(try std.fmt.allocPrint(a, "fetched {s} as {s}\n", .{ ref, if (auth) |au| au.username else "nobody" }));
        var img = testImage('5');
        img.config.cmd = &.{ "echo", "from-image" };
        return .{ .image = img };
    }

    fn start(ptr: *anyopaque, a: Allocator, table: *docker_containers.Table, c: *docker_containers.Container) anyerror!?[]const u8 {
        _ = ptr;
        _ = a;
        if (c.config.argv.len > 0 and std.mem.startsWith(u8, c.config.argv[0], "fail")) return "the fake cannot start it";
        const run = try testing.allocator.create(FakeRun);
        const efd = linux.eventfd(0, linux.EFD.CLOEXEC);
        run.* = .{ .table = table, .c = c, .efd = try fdOf(efd) };
        table.started(c, .{ .ptr = run, .signalFn = FakeRun.signal }, null, wallMs());
        const th = try std.Thread.spawn(.{}, FakeRun.main, .{run});
        th.detach();
        return null;
    }
};

const FakeRun = struct {
    table: *docker_containers.Table,
    c: *docker_containers.Container,
    efd: linux.fd_t,

    fn signal(ptr: *anyopaque, sig: linux.SIG) bool {
        const r: *FakeRun = @ptrCast(@alignCast(ptr));
        const v: u64 = @backingInt(sig);
        _ = linux.write(r.efd, std.mem.asBytes(&v).ptr, @sizeOf(u64));
        return true;
    }

    fn main(r: *FakeRun) void {
        const table = r.table;
        const code = while (true) {
            const code = r.once();
            const ms = table.again(r.c, code, wallMs()) orelse break code;
            if (!table.pause(r.c, ms)) break code;
            if (!table.resumed(r.c, .{ .ptr = r, .signalFn = signal }, wallMs())) break code;
        };
        // Its control is dropped by the finish: only then is what it signals gone. The run is
        // counted until `runEnded`, its last call, so the test's end waits for this cleanup.
        table.finish(r.c, code, "", wallMs());
        _ = linux.close(r.efd);
        testing.allocator.destroy(r);
        table.runEnded();
    }

    fn once(r: *FakeRun) i32 {
        const argv = r.c.config.argv;
        var code: i32 = 0;
        var buf: [256]u8 = undefined;
        const cmd = if (argv.len > 0) argv[0] else "";
        if (std.mem.eql(u8, cmd, "echo")) {
            for (argv[1..], 0..) |w, i| {
                if (i > 0) r.table.output(r.c, .stdout, " ");
                r.table.output(r.c, .stdout, w);
            }
            r.table.output(r.c, .stdout, "\n");
        } else if (std.mem.eql(u8, cmd, "both")) {
            r.table.output(r.c, .stdout, "out\n");
            r.table.output(r.c, .stderr, "err\n");
        } else if (std.mem.eql(u8, cmd, "exit")) {
            code = std.fmt.parseInt(i32, argv[1], 10) catch 1;
        } else if (std.mem.eql(u8, cmd, "lines")) {
            const n = std.fmt.parseInt(u32, argv[1], 10) catch 0;
            for (1..n + 1) |i| r.table.output(r.c, .stdout, std.fmt.bufPrint(&buf, "{d}\n", .{i}) catch "");
        } else if (std.mem.eql(u8, cmd, "sleep")) {
            r.table.output(r.c, .stdout, "sleeping\n");
            var v: u64 = 0;
            _ = linux.read(r.efd, std.mem.asBytes(&v).ptr, @sizeOf(u64));
            r.table.output(r.c, .stdout, std.fmt.bufPrint(&buf, "got signal {d}\n", .{v}) catch "");
            code = 128 + @as(i32, @intCast(v));
        }
        return code;
    }
};

/// A server with a fake runner, a job directory for its containers, and the test images `x:1`
/// (whose command is `sh -c 'echo hi'`) and `sleeper:1`.
fn startRunning(fr: *FakeRunner) !Fixture {
    return startRunningWith(fr, test_cfg.limits);
}

fn startRunningWith(fr: *FakeRunner, limits: Limits) !Fixture {
    var cfg = test_cfg;
    cfg.limits = limits;
    cfg.runner = fr.runner();
    var f: Fixture = .{ .tmp = std.testing.tmpDir(.{}), .path = "", .server = undefined };
    errdefer f.tmp.cleanup();
    const dir = try f.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    cfg.scratch = dir;
    f.path = try std.fmt.allocPrint(testing.allocator, "{s}/docker.sock", .{dir});
    errdefer testing.allocator.free(f.path);
    f.server = try Server.start(testing.allocator, testing.io, f.path, cfg);
    _ = try f.server.images.put(testImage('1'), "x:1");
    var sleeper = testImage('2');
    sleeper.config.cmd = &.{"sleep"};
    _ = try f.server.images.put(sleeper, "sleeper:1");
    return f;
}

/// `POST /containers/create` with `body`: the status and the answer's body.
fn createWith(path: []const u8, a: Allocator, query: []const u8, body: []const u8) !struct { status: u16, body: []const u8 } {
    const req = try std.fmt.allocPrint(a, "POST /v1.52/containers/create{s} HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n" ++
        "Content-Length: {d}\r\n\r\n{s}", .{ query, body.len, body });
    const r = try ask(path, req, answer_ms);
    defer testing.allocator.free(r.text);
    return .{ .status = statusOf(r.text), .body = try a.dupe(u8, bodyOf(r.text)) };
}

/// The new container's ID, from a create's answer.
fn idOf(a: Allocator, body: []const u8) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    return v.object.get("Id").?.string;
}

/// Reads `fd` until what came has `needle` in it, or the server closes. What came.
fn readUntil(a: Allocator, fd: linux.fd_t, needle: []const u8) ![]const u8 {
    var got: std.ArrayList(u8) = .empty;
    while (std.mem.indexOf(u8, got.items, needle) == null) {
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        // A bound only for a broken server: every wait here is for an answer that is due.
        if (linux.poll(&fds, 1, 10_000) == 0) return error.TestTimedOut;
        var buf: [8192]u8 = undefined;
        const rc = linux.read(fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        try got.appendSlice(a, buf[0..rc]);
    }
    return got.items;
}

/// Docker's multiplexed frames in `bytes`, as `<stream>:<text>` lines joined.
fn demux(a: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = bytes;
    while (rest.len >= 8) {
        const n = std.mem.readInt(u32, rest[4..8], .big);
        if (rest.len < 8 + n) return error.TestUnexpectedResult;
        try out.print(a, "{d}:{s}", .{ rest[0], rest[8..][0..n] });
        rest = rest[8 + n ..];
    }
    if (rest.len != 0) return error.TestUnexpectedResult;
    return out.items;
}

/// A client that reads nothing for longer than an answer's write may take, then all there is.
fn readLate(a: Allocator, fd: linux.fd_t) ![]const u8 {
    try testing.io.sleep(.fromMilliseconds(5 * short_write_ms), .awake);
    return readUntil(a, fd, "never sent");
}

const short_write_ms = 100;
const short_writes: Limits = short: {
    var l = test_cfg.limits;
    l.write_ms = short_write_ms;
    break :short l;
};
/// More than a socket holds unread, each line in a write of its own.
const many_lines = 4_000;

fn textOf(a: Allocator, frames: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = frames;
    while (rest.len > 0) {
        if (rest.len < 8) return error.TestUnexpectedResult;
        const n = std.mem.readInt(u32, rest[4..8], .big);
        if (rest.len < 8 + n) return error.TestUnexpectedResult;
        try out.appendSlice(a, rest[8..][0..n]);
        rest = rest[8 + n ..];
    }
    return out.items;
}

test "docker api: a client slow to read gets a container's logs whole" {
    var fr: FakeRunner = .{};
    var f = try startRunningWith(&fr, short_writes);
    errdefer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const made = try createWith(f.path, a, "?name=many", std.fmt.comptimePrint("{{\"Image\":\"x:1\",\"Cmd\":[\"lines\",\"{d}\"]}}", .{many_lines}));
    try testing.expectEqual(201, made.status);
    try testing.expectEqual(204, (try call(f.path, a, "POST", "/containers/many/start")).status);
    const waited = try ask(f.path, "POST /containers/many/wait HTTP/1.1\r\nHost: x\r\n\r\n", 60_000);
    testing.allocator.free(waited.text);
    for ([_][]const u8{ "", "&timestamps=1" }) |more| {
        const fd = try connect(f.path);
        defer _ = linux.close(fd);
        const req = try std.fmt.allocPrint(a, "GET /containers/many/logs?stdout=1{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{more});
        _ = linux.sendto(fd, req.ptr, req.len, linux.MSG.NOSIGNAL, null, 0);
        const text = try textOf(a, bodyOf(try readLate(a, fd)));
        try testing.expectEqual(many_lines, std.mem.count(u8, text, "\n"));
    }
    _ = f.finish();
}

test "docker api: a client slow to read gets an exec's output whole, and then its code" {
    var fr: FakeRunner = .{};
    var f = try startRunningWith(&fr, short_writes);
    errdefer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pair: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[0]);
    var exec: SlowExec = .{ .s = f.server, .fd = pair[1] };
    const th = try std.Thread.spawn(.{}, SlowExec.run, .{&exec});
    const frames = readLate(a, pair[0]);
    th.join();
    try testing.expectEqual(3, exec.code);
    try testing.expectEqual(1_000_000, (try textOf(a, try frames)).len);
    _ = f.finish();
}

const SlowExec = struct {
    s: *Server,
    fd: linux.fd_t,
    script: []const u8 = "head -c 1000000 /dev/zero; exit 3",
    code: i32 = -1,

    fn run(e: *SlowExec) void {
        defer _ = linux.close(e.fd);
        var child = std.process.spawn(testing.io, .{
            .argv = &.{ "/bin/sh", "-c", e.script },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch return;
        e.code = relayExec(e.s, e.fd, &child, "", false);
    }
};

test "docker api: a stream nobody reads ends when its client goes, and when the server stops" {
    var fr: FakeRunner = .{};
    var f = try startRunningWith(&fr, short_writes);
    var finished = false;
    errdefer if (!finished) {
        _ = f.finish();
    };
    var pairs: [2][2]i32 = undefined;
    var execs: [2]SlowExec = undefined;
    var threads: [2]std.Thread = undefined;
    for (&pairs, &execs, &threads) |*pair, *e, *th| {
        try testing.expectEqual(.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, pair)));
        e.* = .{ .s = f.server, .fd = pair[1] };
        th.* = try std.Thread.spawn(.{}, SlowExec.run, .{e});
    }
    try testing.io.sleep(.fromMilliseconds(5 * short_write_ms), .awake);
    // Its client gone, the exec runs on to its end.
    _ = linux.close(pairs[0][0]);
    threads[0].join();
    try testing.expectEqual(3, execs[0].code);
    const v: u64 = 1;
    _ = linux.write(f.server.wake_fd, std.mem.asBytes(&v).ptr, @sizeOf(u64));
    threads[1].join();
    _ = linux.close(pairs[1][0]);
    finished = true;
    _ = f.finish();
}

test "docker api: a build whose client reads nothing returns when the step that let it in ends" {
    const Backend = @import("Backend.zig");
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    errdefer _ = f.finish();
    var pair: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer for (pair) |fd| {
        _ = linux.close(fd);
    };
    var backend: Backend = undefined;
    var gate: @import("api_build.zig").Builds = .{ .io = testing.io };
    gate.open(&backend);
    var build: struct {
        gate: *@import("api_build.zig").Builds,
        st: BuildStream,

        fn run(b: *@This()) void {
            defer b.gate.leave();
            if (b.st.begin()) b.st.say(&@as([1_000_000]u8, @splat('x')));
        }
    } = .{ .gate = &gate, .st = .{ .s = f.server, .fd = pair[1], .stopping = gate.builder().stopping } };
    defer build.st.deinit();
    try testing.expect(gate.enter() != null);
    const th = try std.Thread.spawn(.{}, @TypeOf(build).run, .{&build});
    try testing.io.sleep(.fromMilliseconds(5 * short_write_ms), .awake);
    try testing.expect(build.st.ok);
    gate.close();
    th.join();
    try testing.expect(!build.st.ok);
    _ = f.finish();
}

test "docker api: docker run as the CLI makes it: create, attach, wait, start; the output in Docker's frames, the exit code" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    errdefer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const made = try createWith(f.path, a, "?name=web", "{\"Image\":\"x:1\",\"Cmd\":[\"both\"],\"AttachStdout\":true,\"AttachStderr\":true,\"HostConfig\":{\"AutoRemove\":false}}");
    try testing.expectEqual(@as(u16, 201), made.status);
    const id = try idOf(a, made.body);
    try testing.expectEqual(@as(usize, 64), id.len);
    // Attached and waited for before the start, each answered at once with its head.
    const att = try connect(f.path);
    defer _ = linux.close(att);
    const att_req = try std.fmt.allocPrint(a, "POST /v1.52/containers/{s}/attach?stderr=1&stdout=1&stream=1 HTTP/1.1\r\n" ++
        "Host: x\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n", .{id});
    _ = linux.sendto(att, att_req.ptr, att_req.len, linux.MSG.NOSIGNAL, null, 0);
    const att_head = try readUntil(a, att, "\r\n\r\n");
    try expectContains(att_head, "HTTP/1.1 101 UPGRADED");
    try expectContains(att_head, "application/vnd.docker.multiplexed-stream");
    const wt = try connect(f.path);
    defer _ = linux.close(wt);
    const wt_req = try std.fmt.allocPrint(a, "POST /v1.52/containers/web/wait?condition=next-exit HTTP/1.1\r\nHost: x\r\n\r\n", .{});
    _ = linux.sendto(wt, wt_req.ptr, wt_req.len, linux.MSG.NOSIGNAL, null, 0);
    const wt_head = try readUntil(a, wt, "\r\n\r\n");
    try expectContains(wt_head, "HTTP/1.1 200 OK");
    const started = try call(f.path, a, "POST", try std.fmt.allocPrint(a, "/v1.52/containers/{s}/start", .{id[0..12]}));
    try testing.expectEqual(@as(u16, 204), started.status);
    // The output, stdout and stderr apart, then the end of the stream.
    const streamed = try readUntil(a, att, "\x00never");
    try testing.expectEqualStrings("1:out\n2:err\n", try demux(a, streamed));
    const waited = try readUntil(a, wt, "0\r\n\r\n");
    try expectContains(waited, "{\"StatusCode\":0}");
    // Started again: 304 while it runs is Docker's, and an exited one runs again.
    const again = try call(f.path, a, "POST", "/containers/web/start");
    try testing.expectEqual(@as(u16, 204), again.status);
    const logs = try ask(f.path, "GET /v1.52/containers/web/logs?stdout=1&stderr=1 HTTP/1.1\r\nHost: x\r\n\r\n", answer_ms);
    defer testing.allocator.free(logs.text);
    try expectContains(logs.text, "application/vnd.docker.multiplexed-stream");
    const st = f.finish();
    try testing.expectEqual(@as(u32, 1), st.containers);
}

test "docker api: setup-qemu's privileged tonistiigi/binfmt runs nothing: its install and status are the host's handlers, as a container's output and exit code" {
    var fr: FakeRunner = .{};
    var handlers = std.testing.tmpDir(.{});
    defer handlers.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try startRunning(&fr);
    errdefer _ = f.finish();
    f.server.cfg.binfmt_dir = try handlers.dir.realPathFileAlloc(testing.io, ".", a);
    _ = try f.server.images.put(testImage('3'), "tonistiigi/binfmt:latest");
    const create = "{{\"Image\":\"docker.io/tonistiigi/binfmt:latest\",\"Cmd\":[{s}],\"AttachStdout\":true," ++
        "\"AttachStderr\":true,\"HostConfig\":{{\"Privileged\":true,\"AutoRemove\":false}}}}";
    // `docker run`, without the attach: start, then wait, then the logs.
    const Ran = struct { code: []const u8, out: []const u8 };
    const run = struct {
        fn run(path: []const u8, al: Allocator, cmd: []const u8) !Ran {
            const made = try createWith(path, al, "", try std.fmt.allocPrint(al, create, .{cmd}));
            try testing.expectEqual(@as(u16, 201), made.status);
            const id = try idOf(al, made.body);
            const started = try call(path, al, "POST", try std.fmt.allocPrint(al, "/v1.52/containers/{s}/start", .{id}));
            try testing.expectEqual(@as(u16, 204), started.status);
            const waited = try call(path, al, "POST", try std.fmt.allocPrint(al, "/v1.52/containers/{s}/wait", .{id}));
            const logs = try ask(path, try std.fmt.allocPrint(al, "GET /v1.52/containers/{s}/logs?stdout=1&stderr=1 HTTP/1.1\r\nHost: x\r\n\r\n", .{id}), answer_ms);
            defer testing.allocator.free(logs.text);
            return .{ .code = waited.body, .out = try al.dupe(u8, logs.text) };
        }
    }.run;
    // No handler on the host: the install fails, its last line saying how to register them.
    const bare = try run(f.path, a, "\"--install\",\"all\"");
    try expectContains(bare.code, "\"StatusCode\":1");
    try expectContains(bare.out, "a job does not register them (docker run --privileged)");
    const foreign = if (builtin.cpu.arch == .x86_64) "qemu-aarch64" else "qemu-x86_64";
    try handlers.dir.writeFile(testing.io, .{ .sub_path = foreign, .data = "enabled\ninterpreter /usr/bin/q\nflags: F\n" });
    const ok = try run(f.path, a, "\"--install\",\"all\"");
    try expectContains(ok.code, "\"StatusCode\":0");
    try expectContains(ok.out, "already registered on this host (" ++ foreign);
    const status = try run(f.path, a, "");
    try expectContains(status.out, "\"emulators\":[\"" ++ foreign ++ "\"]");
    // A job changes no handler, and Privileged is still refused for any other image.
    const uninstall = try createWith(f.path, a, "", try std.fmt.allocPrint(a, create, .{"\"--uninstall\",\"qemu-*\""}));
    try testing.expectEqual(@as(u16, 501), uninstall.status);
    const priv = try createWith(f.path, a, "", "{\"Image\":\"x:1\",\"HostConfig\":{\"Privileged\":true}}");
    try testing.expectEqual(@as(u16, 400), priv.status);
    _ = f.finish();
}

test "docker api: an image not among the job's is 404 No such image, docker pull makes it the job's, then the create is served" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try createWith(f.path, a, "", "{\"Image\":\"docker.io/library/alpine\"}");
    try testing.expectEqual(@as(u16, 404), missing.status);
    try expectContains(missing.body, "No such image: alpine:latest");
    // `docker login`'s credentials reach the runner; the CLI's base64 is URL-safe. Encoded here,
    // not written out: an encoded login in the source is what a secret scan flags.
    const auth = comptime encoded: {
        const login = "{\"username\":\"me\",\"password\":\"secret\"}";
        const enc = std.base64.url_safe_no_pad.Encoder;
        var buf: [enc.calcSize(login.len)]u8 = undefined;
        _ = enc.encode(&buf, login);
        const out = buf;
        break :encoded &out;
    };
    const pulled = try ask(f.path, "POST /v1.52/images/create?fromImage=docker.io%2Flibrary%2Falpine&tag=latest HTTP/1.1\r\n" ++
        "Host: x\r\nX-Registry-Auth: " ++ auth ++ "\r\n\r\n", 3000);
    defer testing.allocator.free(pulled.text);
    try expectContains(pulled.text, "Pulling from alpine");
    try expectContains(pulled.text, "fetched alpine:latest as me");
    try expectContains(pulled.text, "Status: Downloaded newer image for alpine:latest");
    const made = try createWith(f.path, a, "", "{\"Image\":\"alpine\"}");
    try testing.expectEqual(@as(u16, 201), made.status);
    const inspect = try call(f.path, a, "GET", try std.fmt.allocPrint(a, "/containers/{s}/json", .{try idOf(a, made.body)}));
    try expectContains(inspect.body, "\"Cmd\":[\"echo\",\"from-image\"]");
    try expectContains(inspect.body, "\"Status\":\"created\"");
    // A pull that fails says so in the stream, as Docker's error message; by digest is not yet.
    const bad = try ask(f.path, "POST /images/create?fromImage=missing%2Fimage&tag=1 HTTP/1.1\r\nHost: x\r\n\r\n", answer_ms);
    defer testing.allocator.free(bad.text);
    try expectContains(bad.text, "\"error\":\"manifest unknown\"");
    const digest = try call(f.path, a, "POST", "/images/create?fromImage=alpine&tag=sha256%3Aabc");
    try testing.expectEqual(@as(u16, 501), digest.status);
}

test "docker api: logs with --tail and -f, ps with filters, kill and stop, rm and --rm, names in use" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    errdefer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Lines, waited for to end, then read back whole and by their tail.
    const lines = try createWith(f.path, a, "?name=lines", "{\"Image\":\"x:1\",\"Cmd\":[\"lines\",\"5\"],\"Labels\":{\"team\":\"ci\"}}");
    try testing.expectEqual(@as(u16, 201), lines.status);
    const wt = try connect(f.path);
    defer _ = linux.close(wt);
    const wreq = "POST /containers/lines/wait?condition=next-exit HTTP/1.1\r\nHost: x\r\n\r\n";
    _ = linux.sendto(wt, wreq.ptr, wreq.len, linux.MSG.NOSIGNAL, null, 0);
    _ = try readUntil(a, wt, "\r\n\r\n");
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/lines/start")).status);
    _ = try readUntil(a, wt, "0\r\n\r\n");
    const all = try call(f.path, a, "GET", "/containers/lines/logs?stdout=1");
    try testing.expectEqualStrings("1:1\n1:2\n1:3\n1:4\n1:5\n", try demux(a, all.body));
    const tail = try call(f.path, a, "GET", "/containers/lines/logs?stdout=1&stderr=1&tail=2");
    try testing.expectEqualStrings("1:4\n1:5\n", try demux(a, tail.body));
    const no_stream = try call(f.path, a, "GET", "/containers/lines/logs");
    try testing.expectEqual(@as(u16, 400), no_stream.status);
    const stamps = try call(f.path, a, "GET", "/containers/lines/logs?stdout=1&timestamps=1&tail=2");
    const stamped = try demux(a, stamps.body);
    // `1:<time> 4`, a frame a line.
    var stamped_lines = std.mem.tokenizeScalar(u8, stamped, '\n');
    for ([_][]const u8{ "Z 4", "Z 5" }) |end| {
        const line = stamped_lines.next() orelse "none";
        errdefer std.debug.print("ERROR line {s}\n", .{line});
        try testing.expect(std.mem.startsWith(u8, line, "1:20") and std.mem.endsWith(u8, line, end));
    }
    try testing.expectEqual(@as(?[]const u8, null), stamped_lines.next());
    // A sleeper, detached, killed with TERM: its log followed to its end.
    const sl = try createWith(f.path, a, "?name=sl", "{\"Image\":\"sleeper:1\"}");
    try testing.expectEqual(@as(u16, 201), sl.status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/sl/start")).status);
    try testing.expectEqual(@as(u16, 304), (try call(f.path, a, "POST", "/containers/sl/start")).status);
    const ps = try call(f.path, a, "GET", "/containers/json");
    try expectContains(ps.body, "\"Names\":[\"/sl\"]");
    try testing.expect(std.mem.indexOf(u8, ps.body, "/lines") == null);
    const psa = try call(f.path, a, "GET", "/containers/json?all=1&filters=%7B%22label%22%3A%5B%22team%3Dci%22%5D%7D");
    try expectContains(psa.body, "\"Names\":[\"/lines\"]");
    try expectContains(psa.body, "\"Status\":\"Exited (0) ");
    try testing.expect(std.mem.indexOf(u8, psa.body, "/sl\"") == null);
    const exited = try call(f.path, a, "GET", "/containers/json?filters=%7B%22status%22%3A%5B%22exited%22%5D%2C%22name%22%3A%5B%22%5Elin%22%5D%7D");
    try expectContains(exited.body, "/lines");
    const unknown = try call(f.path, a, "GET", "/containers/json?filters=%7B%22ancestor%22%3A%5B%22x%22%5D%7D");
    try testing.expectEqual(@as(u16, 501), unknown.status);
    const follow = try connect(f.path);
    defer _ = linux.close(follow);
    const freq = "GET /containers/sl/logs?stdout=1&follow=1 HTTP/1.1\r\nHost: x\r\n\r\n";
    _ = linux.sendto(follow, freq.ptr, freq.len, linux.MSG.NOSIGNAL, null, 0);
    _ = try readUntil(a, follow, "sleeping\n");
    try testing.expectEqual(@as(u16, 501), (try call(f.path, a, "POST", "/containers/sl/kill?signal=HUP")).status);
    const running_rm = try call(f.path, a, "DELETE", "/containers/sl");
    try testing.expectEqual(@as(u16, 409), running_rm.status);
    try expectContains(running_rm.body, "container is running");
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/sl/kill?signal=SIGTERM")).status);
    const followed = try readUntil(a, follow, "\x00never");
    try expectContains(followed, "got signal 15\n");
    const gone = try call(f.path, a, "GET", "/containers/sl/json");
    try expectContains(gone.body, "\"ExitCode\":143");
    try testing.expectEqual(@as(u16, 409), (try call(f.path, a, "POST", "/containers/sl/kill")).status);
    // stop: TERM, waited for; a name in use is Docker's conflict; rm -f of a running one.
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/sl/start")).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/sl/stop?t=30")).status);
    try testing.expectEqual(@as(u16, 304), (try call(f.path, a, "POST", "/containers/sl/stop")).status);
    const dup = try createWith(f.path, a, "?name=sl", "{\"Image\":\"sleeper:1\"}");
    try testing.expectEqual(@as(u16, 409), dup.status);
    try expectContains(dup.body, "Conflict. The container name \\\"/sl\\\" is already in use by container");
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/sl/start")).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "DELETE", "/containers/sl?force=1")).status);
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", "/containers/sl/json")).status);
    // --rm: gone once it has ended, which a wait for `removed` tells.
    const rm = try createWith(f.path, a, "", "{\"Image\":\"x:1\",\"Cmd\":[\"exit\",\"3\"],\"HostConfig\":{\"AutoRemove\":true}}");
    const rm_id = try idOf(a, rm.body);
    const rw = try connect(f.path);
    defer _ = linux.close(rw);
    const rwreq = try std.fmt.allocPrint(a, "POST /containers/{s}/wait?condition=removed HTTP/1.1\r\nHost: x\r\n\r\n", .{rm_id});
    _ = linux.sendto(rw, rwreq.ptr, rwreq.len, linux.MSG.NOSIGNAL, null, 0);
    _ = try readUntil(a, rw, "\r\n\r\n");
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", try std.fmt.allocPrint(a, "/containers/{s}/start", .{rm_id}))).status);
    try expectContains(try readUntil(a, rw, "0\r\n\r\n"), "{\"StatusCode\":3}");
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", try std.fmt.allocPrint(a, "/containers/{s}/json", .{rm_id}))).status);
    // One that does not start says why; the job's end stops the one left running.
    const bad = try createWith(f.path, a, "", "{\"Image\":\"x:1\",\"Cmd\":[\"fail\"]}");
    const bad_start = try call(f.path, a, "POST", try std.fmt.allocPrint(a, "/containers/{s}/start", .{try idOf(a, bad.body)}));
    try testing.expectEqual(@as(u16, 500), bad_start.status);
    try expectContains(bad_start.body, "the fake cannot start it");
    const left = try createWith(f.path, a, "?name=left", "{\"Image\":\"sleeper:1\"}");
    try testing.expectEqual(@as(u16, 201), left.status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/left/start")).status);
    _ = f.finish();
}

test "docker api: stop sends the image's STOPSIGNAL, the create's over it, and the request's over both" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    errdefer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var img = testImage('8');
    img.config.cmd = &.{"sleep"};
    img.config.declared = .{ .exposed = &.{"80/tcp"}, .volumes = &.{"/data"}, .stop_signal = "SIGQUIT", .on_build = &.{"RUN x"} };
    _ = try f.server.images.put(img, "nginx:1");
    const shown = (try call(f.path, a, "GET", "/images/nginx:1/json")).body;
    try expectContains(shown,
        \\"ExposedPorts":{"80/tcp":{}},"Volumes":{"/data":{}},"StopSignal":"SIGQUIT","OnBuild":["RUN x"]
    );
    for ([_][4][]const u8{
        .{ "image", "", "", "got signal 3\n" },
        .{ "create", ",\"StopSignal\":\"SIGUSR1\"", "", "got signal 10\n" },
        .{ "request", ",\"StopSignal\":\"SIGUSR1\"", "?signal=INT", "got signal 2\n" },
    }) |t| {
        const body = try std.fmt.allocPrint(a, "{{\"Image\":\"nginx:1\"{s}}}", .{t[1]});
        try testing.expectEqual(@as(u16, 201), (try createWith(f.path, a, try std.fmt.allocPrint(a, "?name={s}", .{t[0]}), body)).status);
        const at = try std.fmt.allocPrint(a, "/containers/{s}", .{t[0]});
        try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", try std.fmt.allocPrint(a, "{s}/start", .{at}))).status);
        try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", try std.fmt.allocPrint(a, "{s}/stop{s}", .{ at, t[2] }))).status);
        const logs = try call(f.path, a, "GET", try std.fmt.allocPrint(a, "{s}/logs?stdout=1", .{at}));
        try expectContains(try demux(a, logs.body), t[3]);
    }
    try expectAnswer(try createWith(f.path, a, "", "{\"Image\":\"nginx:1\",\"StopSignal\":\"BOGUS\"}"), 400, "invalid signal: BOGUS");
    _ = f.finish();
}

test "docker api: a number at either end of its range is taken as one, and the API still answers" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    errdefer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const most = "9223372036854775807";
    const least = "-9223372036854775808";
    const made = try createWith(f.path, a, "?name=sl", "{\"Image\":\"sleeper:1\",\"StopTimeout\":" ++ most ++
        ",\"Healthcheck\":{\"Test\":[\"NONE\"],\"Interval\":" ++ most ++ ",\"StartPeriod\":" ++ most ++ ",\"Retries\":" ++ most ++ "}}");
    try testing.expectEqual(@as(u16, 201), made.status);
    for ([_][]const u8{ "?t=" ++ most, "?t=" ++ least, "?t=9223372036854776", "" }) |t| {
        try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/sl/start")).status);
        const stopped = try call(f.path, a, "POST", try std.fmt.allocPrint(a, "/containers/sl/stop{s}", .{t}));
        try testing.expectEqual(@as(u16, 204), stopped.status);
    }
    for ([_][]const u8{ most, least }) |n| for ([_][]const u8{
        "/containers/json?limit=",
        "/containers/sl/logs?stdout=1&tail=",
        "/containers/sl/logs?stdout=1&since=",
        "/events?until=1&since=",
    }) |path| {
        const got = try call(f.path, a, "GET", try std.fmt.allocPrint(a, "{s}{s}", .{ path, n }));
        try testing.expectEqual(@as(u16, 200), got.status);
    };
    try testing.expectEqual(@as(u16, 200), (try call(f.path, a, "GET", "/events?until=" ++ least)).status);
    _ = f.finish();
}

test "docker api: a container option not served is refused by name before anything is made" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const priv = try createWith(f.path, a, "", "{\"Image\":\"x:1\",\"HostConfig\":{\"Privileged\":true}}");
    try testing.expectEqual(@as(u16, 400), priv.status);
    try expectContains(priv.body, "privileged containers are not allowed");
    const bind = try createWith(f.path, a, "", "{\"Image\":\"x:1\",\"HostConfig\":{\"Binds\":[\"/:/host\"]}}");
    try testing.expectEqual(@as(u16, 501), bind.status);
    const bad_name = try createWith(f.path, a, "?name=-x", "{\"Image\":\"x:1\"}");
    try testing.expectEqual(@as(u16, 400), bad_name.status);
    try expectContains(bad_name.body, "Invalid container name (-x)");
    const ps = try call(f.path, a, "GET", "/containers/json?all=1");
    try testing.expectEqualStrings("[]\n", ps.body);
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "POST", "/containers/nope/start")).status);
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", "/containers/nope/logs?stdout=1")).status);
}

/// `POST target` with the JSON `body`, on a connection of its own.
fn postJson(path: []const u8, a: Allocator, target: []const u8, body: []const u8) !struct { status: u16, body: []const u8 } {
    const req = try std.fmt.allocPrint(a, "POST {s} HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n" ++
        "Content-Length: {d}\r\n\r\n{s}", .{ target, body.len, body });
    const r = try ask(path, req, answer_ms);
    defer testing.allocator.free(r.text);
    return .{ .status = statusOf(r.text), .body = try a.dupe(u8, bodyOf(r.text)) };
}

fn expectAnswer(got: anytype, status: u16, says: []const u8) !void {
    errdefer std.debug.print("ERROR answered {d}: {s}\n", .{ got.status, got.body });
    try testing.expectEqual(status, got.status);
    try expectContains(got.body, says);
}

/// `GET target`, read as JSON.
fn getJson(path: []const u8, a: Allocator, target: []const u8) !std.json.Value {
    const got = try call(path, a, "GET", target);
    try testing.expectEqual(@as(u16, 200), got.status);
    return std.json.parseFromSliceLeaky(std.json.Value, a, got.body, .{});
}

/// What is at `keys` in `v`, an object in an object.
fn fieldAt(v: std.json.Value, keys: []const []const u8) std.json.Value {
    var here = v;
    for (keys) |k| here = if (here == .object) here.object.get(k) orelse .null else .null;
    return here;
}

/// Compose 5.8.1's create of a service's container, less its fields at their zeros.
const compose_db =
    \\{"Image":"sleeper:1","Labels":{"com.docker.compose.project":"app","com.docker.compose.service":"db"},"HostConfig":{"Binds":["app_dbdata:/var/lib/data:rw"],"NetworkMode":"app_back","RestartPolicy":{"Name":"","MaximumRetryCount":0},"ExtraHosts":[]},"NetworkingConfig":{"EndpointsConfig":{"app_back":{"IPAMConfig":null,"Links":null,"Aliases":["app-db-1","db","database"],"DriverOpts":null,"GwPriority":0,"NetworkID":"","DNSNames":null}}}}
;

/// `docker compose up`'s own question, whole.
const compose_events = "/events?filters=%7B%22label%22%3A%7B%22com.docker.compose.oneoff%3DFalse%22%3Atrue%2C" ++
    "%22com.docker.compose.project%3Dapp%22%3Atrue%7D%2C%22type%22%3A%7B%22container%22%3Atrue%7D%7D";

/// Now, as a client names a moment.
fn momentNow(a: Allocator) ![]const u8 {
    const ns = wallNs();
    return std.fmt.allocPrint(a, "{d}.{d:0>9}", .{ @divFloor(ns, std.time.ns_per_s), std.math.lossyCast(u32, @mod(ns, std.time.ns_per_s)) });
}

/// Each of the answer's events: its action, name, exit code and whether it runs again.
fn eventWords(a: Allocator, body: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, body, '\n');
    while (it.next()) |line| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        const attrs = fieldAt(v, &.{ "Actor", "Attributes" }).object;
        try out.print(a, "{s} {s}", .{ fieldAt(v, &.{"Action"}).string, attrs.get("name").?.string });
        for ([_][]const u8{ "exitCode", "restarting", "signal", "oldName" }) |k| if (attrs.get(k)) |x| try out.print(a, " {s}={s}", .{ k, x.string });
        try out.append(a, '\n');
    }
    return out.items;
}

/// A container that another client starts again as soon as its first signal ended it. Called under
/// the table's lock, so nothing sees it between the two.
const Restarted = struct {
    var c: *docker_containers.Container = undefined;
    var killed = false;

    fn signal(_: *anyopaque, sig: linux.SIG) bool {
        if (sig == .KILL) {
            killed = true;
            c.state = .exited;
        } else c.start += 1;
        return true;
    }
};

test "docker api: a stop ends with the run it stopped, and does not kill the one started after it" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const made = try createWith(f.path, a, "?name=web", "{\"Image\":\"x:1\"}");
    try testing.expectEqual(@as(u16, 201), made.status);
    const t = &f.server.containers;
    const c = try t.find("web");
    defer t.release(c);
    Restarted.c = c;
    try t.beginStart(c);
    t.started(c, .{ .ptr = &no_process, .signalFn = Restarted.signal }, null, wallMs());
    const answer = call(f.path, a, "POST", "/containers/web/stop?t=1");
    t.finish(c, 0, "", wallMs());
    t.runEnded();
    try testing.expectEqual(@as(u16, 204), (try answer).status);
    try testing.expect(!Restarted.killed);
}

test "docker api: a container that runs again: its state, its events, its logs since its last end, and each way to stop it" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const labels = "\"Labels\":{\"com.docker.compose.project\":\"app\",\"com.docker.compose.oneoff\":\"False\"}";
    const live = try connect(f.path);
    defer _ = linux.close(live);
    const asks = "GET /v1.52" ++ compose_events ++ " HTTP/1.1\r\nHost: d\r\n\r\n";
    _ = linux.sendto(live, asks, asks.len, linux.MSG.NOSIGNAL, null, 0);
    _ = try readUntil(a, live, "\r\n\r\n");

    // It fails three times, and is over.
    try testing.expectEqual(@as(u16, 201), (try createWith(f.path, a, "?name=bad", "{\"Image\":\"x:1\",\"Cmd\":[\"exit\",\"4\"]," ++
        labels ++ ",\"HostConfig\":{\"RestartPolicy\":{\"Name\":\"on-failure\",\"MaximumRetryCount\":2}}}")).status);
    const made = try momentNow(a);
    // One of another project is not told of.
    try testing.expectEqual(@as(u16, 201), (try createWith(f.path, a, "?name=other", "{\"Image\":\"x:1\"}")).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/bad/start")).status);
    const said = try readUntil(a, live, "\"exitCode\":\"4\"}},\"scope\"");
    try expectContains(said, "\"Action\":\"start\"");
    const t = &f.server.containers;
    const bad = try t.find("bad");
    defer t.release(bad);
    const w = try t.watch();
    defer t.unwatch(w);
    while (t.isRunning(bad)) _ = docker_containers.waitEvent(w, -1, -1);
    const v = try getJson(f.path, a, "/containers/bad/json");
    try testing.expectEqual(@as(i64, 2), fieldAt(v, &.{"RestartCount"}).integer);
    try testing.expectEqualStrings("exited", fieldAt(v, &.{ "State", "Status" }).string);
    try testing.expectEqualStrings("on-failure", fieldAt(v, &.{ "HostConfig", "RestartPolicy", "Name" }).string);
    try testing.expectEqual(@as(i64, 2), fieldAt(v, &.{ "HostConfig", "RestartPolicy", "MaximumRetryCount" }).integer);
    // What was told since the epoch began, to now.
    const all = try call(f.path, a, "GET", try std.fmt.allocPrint(a, compose_events ++ "&since=0&until={s}", .{try momentNow(a)}));
    try testing.expectEqual(@as(u16, 200), all.status);
    try testing.expectEqualStrings(
        \\create bad
        \\start bad
        \\die bad exitCode=4 restarting=true
        \\start bad
        \\die bad exitCode=4 restarting=true
        \\start bad
        \\die bad exitCode=4
        \\
    , try eventWords(a, try dechunk(a, all.body)));
    // To a moment that has passed: what was before it, and the answer's end at once.
    const then = try call(f.path, a, "GET", try std.fmt.allocPrint(a, compose_events ++ "&since=0&until={s}", .{made}));
    try testing.expectEqualStrings("create bad\n", try eventWords(a, try dechunk(a, then.body)));
    try testing.expect(std.mem.endsWith(u8, then.body, "\r\n0\r\n\r\n"));

    // One in its pause, for as long as this test likes: a run of the test's own.
    try testing.expectEqual(@as(u16, 201), (try createWith(f.path, a, "?name=again", "{\"Image\":\"x:1\"," ++ labels ++
        ",\"HostConfig\":{\"RestartPolicy\":{\"Name\":\"always\"}}}")).status);
    const c = try t.find("again");
    defer t.release(c);
    try t.beginStart(c);
    // Ended however this test ends, or the job's end would wait for it.
    var running = true;
    defer if (running) {
        t.finish(c, 0, "", wallMs());
        t.runEnded();
    };
    t.started(c, nothing_to_signal, null, wallMs());
    t.output(c, .stdout, "first\n");
    try testing.expect(t.again(c, 4, wallMs()) != null);
    const r = try getJson(f.path, a, "/containers/again/json");
    try testing.expectEqualStrings("restarting", fieldAt(r, &.{ "State", "Status" }).string);
    try testing.expect(fieldAt(r, &.{ "State", "Running" }).bool and fieldAt(r, &.{ "State", "Restarting" }).bool);
    try testing.expectEqual(@as(i64, 4), fieldAt(r, &.{ "State", "ExitCode" }).integer);
    const ps = try getJson(f.path, a, "/containers/json?filters=%7B%22status%22%3A%5B%22restarting%22%5D%7D");
    try testing.expectEqual(@as(usize, 1), ps.array.items.len);
    try testing.expectEqualStrings("restarting", fieldAt(ps.array.items[0], &.{"State"}).string);
    try testing.expect(std.mem.startsWith(u8, fieldAt(ps.array.items[0], &.{"Status"}).string, "Restarting (4) "));
    try testing.expectEqual(@as(u16, 304), (try call(f.path, a, "POST", "/containers/again/start")).status);
    try expectAnswer(try call(f.path, a, "DELETE", "/containers/again"), 409, "container is restarting: stop the container before removing or force remove");
    try expectAnswer(try postJson(f.path, a, "/containers/again/exec", "{\"Cmd\":[\"true\"]}"), 409, "is restarting, wait until the container is running");
    try expectAnswer(try call(f.path, a, "POST", "/containers/again/attach?stream=1&stdout=1"), 409, "is restarting, wait until the container is running");
    // Its next run's output alone, as Compose asks for it: since the end of its last.
    const finished = fieldAt(r, &.{ "State", "FinishedAt" }).string;
    try testing.expect(t.resumed(c, nothing_to_signal, wallMs()));
    t.output(c, .stdout, "second\n");
    // Up again, it has no exit code of its own yet.
    const again = try getJson(f.path, a, "/containers/again/json");
    try testing.expectEqualStrings("running", fieldAt(again, &.{ "State", "Status" }).string);
    try testing.expectEqual(@as(i64, 0), fieldAt(again, &.{ "State", "ExitCode" }).integer);
    var stamp: [40]u8 = undefined;
    const ended_ms = (try t.snapshot(a, c)).finished_ms;
    try testing.expectEqualStrings(finished, try timefmt.isoTime(a, ended_ms));
    const since = try std.fmt.bufPrint(&stamp, "{d}.{d:0>3}", .{ @divFloor(ended_ms, 1000), std.math.lossyCast(u32, @mod(ended_ms, 1000)) });
    const logs = try call(f.path, a, "GET", try std.fmt.allocPrint(a, "/containers/again/logs?stdout=1&stderr=1&since={s}", .{since}));
    try testing.expectEqualStrings("1:second\n", try demux(a, logs.body));
    try expectAnswer(try call(f.path, a, "GET", "/containers/again/logs?stdout=1&since=yesterday"), 400, "since is not a time in seconds since the epoch: yesterday");
    // Stopped in its pause: over as soon as its run hears of it, however long the pause.
    try testing.expect(t.again(c, 5, wallMs()) != null);
    const pausing = try std.Thread.spawn(.{}, pauseLong, .{ t, c });
    running = false;
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/again/stop")).status);
    pausing.join();
    const over = try getJson(f.path, a, "/containers/again/json");
    try testing.expectEqualStrings("exited", fieldAt(over, &.{ "State", "Status" }).string);
    try testing.expectEqual(@as(i64, 5), fieldAt(over, &.{ "State", "ExitCode" }).integer);
    // Killed for good by a forced remove, and by the job's end: this one runs again until then.
    for ([_][]const u8{ "loop1", "loop2" }) |name| {
        try testing.expectEqual(@as(u16, 201), (try createWith(f.path, a, try std.fmt.allocPrint(a, "?name={s}", .{name}), "{\"Image\":\"x:1\",\"Cmd\":[\"echo\",\"x\"]," ++
            "\"HostConfig\":{\"RestartPolicy\":{\"Name\":\"unless-stopped\"}}}")).status);
        try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", try std.fmt.allocPrint(a, "/containers/{s}/start", .{name}))).status);
        // Its wait is over at each end of it.
        try testing.expectEqualStrings("{\"StatusCode\":0}\n", try dechunk(a, (try call(f.path, a, "POST", try std.fmt.allocPrint(a, "/containers/{s}/wait", .{name}))).body));
    }
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "DELETE", "/containers/loop1?force=1")).status);
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", "/containers/loop1/json")).status);
}

fn pauseLong(t: *docker_containers.Table, c: *docker_containers.Container) void {
    testing.expect(!t.pause(c, std.math.maxInt(u32))) catch @panic("the pause ended without a stop");
    t.finish(c, 0, "", wallMs());
    t.runEnded();
}

test "docker api: docker rename: the container by its new name, everywhere, its old one free again, and Docker's refusals" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "?name=app-db-1", "?name=0123_app-db-1", "?name=third" }) |q|
        try testing.expectEqual(@as(u16, 201), (try createWith(f.path, a, q, "{\"Image\":\"sleeper:1\"}")).status);
    // What `up` does with a container it replaces.
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/0123_app-db-1/start")).status);
    try expectAnswer(try call(f.path, a, "POST", "/containers/0123_app-db-1/rename?name=app-db-1"), 409, "The container name \\\"/app-db-1\\\" is already in use by container");
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "DELETE", "/containers/app-db-1?force=1")).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/0123_app-db-1/rename?name=app-db-1")).status);
    const v = try getJson(f.path, a, "/containers/app-db-1/json");
    try testing.expectEqualStrings("/app-db-1", fieldAt(v, &.{"Name"}).string);
    try testing.expect(fieldAt(v, &.{ "State", "Running" }).bool);
    const ps = try getJson(f.path, a, "/containers/json?filters=%7B%22name%22%3A%5B%22app-db-1%22%5D%7D");
    try testing.expectEqual(@as(usize, 1), ps.array.items.len);
    try testing.expectEqualStrings("/app-db-1", fieldAt(ps.array.items[0], &.{"Names"}).array.items[0].string);
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "GET", "/containers/0123_app-db-1/json")).status);
    try expectAnswer(try call(f.path, a, "POST", "/containers/none/rename?name=x1"), 404, "No such container: none");
    try expectAnswer(try call(f.path, a, "POST", "/containers/third/rename?name="), 400, "Neither old nor new names may be empty");
    try expectAnswer(try call(f.path, a, "POST", "/containers/third/rename"), 400, "Neither old nor new names may be empty");
    try expectAnswer(try call(f.path, a, "POST", "/containers/third/rename?name=third"), 400, "Renaming a container with the same name");
    try expectAnswer(try call(f.path, a, "POST", "/containers/third/rename?name=-x"), 400, "Invalid container name (-x)");
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/app-db-1/stop?t=0")).status);
    const told = try call(f.path, a, "GET", "/events?since=0&until=1&filters=%7B%22event%22%3A%5B%22rename%22%5D%7D");
    try testing.expectEqualStrings("", try dechunk(a, told.body));
    const now = try std.fmt.allocPrint(a, "/events?since=0&until={s}&filters=%7B%22container%22%3A%5B%22app-db-1%22%5D%7D", .{try momentNow(a)});
    // Of the first and the second, each while it had the name.
    try testing.expectEqualStrings(
        \\create app-db-1
        \\destroy app-db-1
        \\rename app-db-1 oldName=/0123_app-db-1
        \\kill app-db-1 signal=9
        \\die app-db-1 exitCode=137
        \\stop app-db-1
        \\
    , try eventWords(a, try dechunk(a, (try call(f.path, a, "GET", now)).body)));
    try expectAnswer(try call(f.path, a, "GET", "/events?filters=%7B%22plugin%22%3A%5B%22x%22%5D%7D"), 501, "GET /events with the filter plugin");
    try expectAnswer(try call(f.path, a, "GET", "/events?until=soon"), 400, "until is not a time in seconds since the epoch: soon");
}

test "docker api: a container's health check: the image's or the create's, shown by inspect and ps while checks come in, and unhealthy once it has ended" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    errdefer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = f.path;
    var img = testImage('7');
    img.config.cmd = &.{"sleep"};
    img.config.healthcheck = .{ .test_cmd = &.{ "CMD-SHELL", "ready" }, .retries = 1 };
    _ = try f.server.images.put(img, "checked:1");
    const inspected = try call(p, a, "GET", "/images/checked:1/json");
    try testing.expect(std.mem.indexOf(u8, inspected.body, "\"Healthcheck\":{\"Test\":[\"CMD-SHELL\",\"ready\"],\"Retries\":1}") != null);

    const State = struct {
        fn of(path: []const u8, al: Allocator, name: []const u8) !std.json.ObjectMap {
            const r = try call(path, al, "GET", try std.fmt.allocPrint(al, "/containers/{s}/json", .{name}));
            try testing.expectEqual(@as(u16, 200), r.status);
            return (try std.json.parseFromSliceLeaky(std.json.Value, al, r.body, .{})).object;
        }
        fn health(path: []const u8, al: Allocator, name: []const u8) !std.json.Value {
            return (try of(path, al, name)).get("State").?.object.get("Health").?;
        }
        /// The names `docker ps -a` lists with the filter `health=want`.
        fn listed(path: []const u8, al: Allocator, want: []const u8) !usize {
            const r = try call(path, al, "GET", try std.fmt.allocPrint(al, "/containers/json?all=1&filters=%7B%22health%22:%5B%22{s}%22%5D%7D", .{want}));
            return (try std.json.parseFromSliceLeaky(std.json.Value, al, r.body, .{})).array.items.len;
        }
    };
    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=own", "{\"Image\":\"checked:1\",\"Healthcheck\":{\"Interval\":2000000000}}")).status);
    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=off", "{\"Image\":\"checked:1\",\"Healthcheck\":{\"Test\":[\"NONE\"]}}")).status);
    // Compose takes a null for a container with no health check.
    try testing.expect(try State.health(p, a, "off") == .null);
    const check = (try State.of(p, a, "own")).get("Config").?.object.get("Healthcheck").?.object;
    try testing.expectEqualStrings("ready", check.get("Test").?.array.items[1].string);
    try testing.expectEqual(@as(i64, 2_000_000_000), check.get("Interval").?.integer);
    for ([_][]const u8{ "own", "off" }) |name|
        try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", try std.fmt.allocPrint(a, "/containers/{s}/start", .{name}))).status);
    try testing.expectEqualStrings("starting", (try State.health(p, a, "own")).object.get("Status").?.string);
    try testing.expectEqual(@as(usize, 1), try State.listed(p, a, "starting"));
    try testing.expectEqual(@as(usize, 1), try State.listed(p, a, "none"));

    const t = &f.server.containers;
    // Let go of before the server, which owns it, is finished.
    const c = try t.find("own");
    var held = true;
    errdefer if (held) t.release(c);
    try testing.expectEqual(@as(?u64, 2000), t.healthWait(c, 0));
    t.checked(c, .{ .start_ms = 1000, .end_ms = 2000, .code = 0, .output = "fine\n" }, 0);
    const ps = try call(p, a, "GET", "/containers/json");
    try testing.expect(std.mem.indexOf(u8, ps.body, "(healthy)") != null);
    try testing.expectEqual(@as(usize, 1), try State.listed(p, a, "healthy"));
    t.checked(c, .{ .start_ms = 3000, .end_ms = 4000, .code = 7, .output = "lost" }, 0);
    const now = (try State.health(p, a, "own")).object;
    // One failure is enough for the image's one retry.
    try testing.expectEqualStrings("unhealthy", now.get("Status").?.string);
    try testing.expectEqual(@as(i64, 1), now.get("FailingStreak").?.integer);
    const log = now.get("Log").?.array.items;
    try testing.expectEqual(@as(usize, 2), log.len);
    try testing.expectEqualStrings("fine\n", log[0].object.get("Output").?.string);
    try testing.expectEqualStrings("1970-01-01T00:00:03.000Z", log[1].object.get("Start").?.string);
    try testing.expectEqual(@as(i64, 7), log[1].object.get("ExitCode").?.integer);

    // Healthy when it is killed, and Docker's word for it after; starting when it is started again.
    t.checked(c, .{ .start_ms = 5000, .end_ms = 5000, .code = 0, .output = "" }, 0);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/own/stop?t=0")).status);
    try testing.expectEqualStrings("unhealthy", (try State.health(p, a, "own")).object.get("Status").?.string);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/own/start")).status);
    try testing.expectEqualStrings("starting", (try State.health(p, a, "own")).object.get("Status").?.string);
    // Told once for each change.
    const told = try call(p, a, "GET", try std.fmt.allocPrint(a, "/events?since=0&until={s}&filters=%7B%22event%22%3A%5B%22health_status%22%5D%7D", .{try momentNow(a)}));
    var changes: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, try dechunk(a, told.body), '\n');
    while (lines.next()) |line|
        try changes.print(a, "{s}\n", .{fieldAt(try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}), &.{"Action"}).string});
    try testing.expectEqualStrings("health_status: healthy\nhealth_status: unhealthy\nhealth_status: healthy\n", changes.items);
    t.release(c);
    held = false;
    _ = f.finish();
}

test "docker api: a Compose project's network and volume: made, joined by its containers, shown by inspect and ps, held while they are used, then gone" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = f.path;
    try expectAnswer(try call(p, a, "GET", "/v1.52/networks/app_back"), 404, "network app_back not found");
    try expectAnswer(try call(p, a, "GET", "/v1.52/volumes/app_dbdata"), 404, "get app_dbdata: no such volume");
    // A container in a network that is not there is not made, nor is its volume; and not Docker's
    // 404, which sends the CLI to pull its image.
    try expectAnswer(try createWith(p, a, "?name=app-db-1", compose_db), 400, "network app_back not found");
    try expectAnswer(try call(p, a, "GET", "/volumes/app_dbdata"), 404, "no such volume");

    const vol = "{\"Labels\":{\"com.docker.compose.project\":\"app\"},\"Name\":\"app_dbdata\"}";
    try expectAnswer(try postJson(p, a, "/v1.52/volumes/create", vol), 201, "\"Name\":\"app_dbdata\"");
    // Again is the one there is, as Docker's.
    try expectAnswer(try postJson(p, a, "/v1.52/volumes/create", vol), 201, "\"Name\":\"app_dbdata\"");
    const net = "{\"Name\":\"app_back\",\"Labels\":{\"com.docker.compose.project\":\"app\"}}";
    const made = try postJson(p, a, "/v1.52/networks/create", net);
    try testing.expectEqual(@as(u16, 201), made.status);
    const net_id = try idOf(a, made.body);
    try expectAnswer(try postJson(p, a, "/v1.52/networks/create", net), 409, "network with name app_back already exists");
    // Compose finds both by its project's label, and `docker network ls` has the default one too.
    const by_label = "?filters=%7B%22label%22%3A%7B%22com.docker.compose.project%3Dapp%22%3Atrue%7D%7D";
    const nets = try getJson(p, a, "/networks" ++ by_label);
    try testing.expectEqual(@as(usize, 1), nets.array.items.len);
    try testing.expectEqualStrings(net_id, fieldAt(nets.array.items[0], &.{"Id"}).string);
    try testing.expectEqual(@as(usize, 2), (try getJson(p, a, "/networks")).array.items.len);
    try testing.expectEqual(@as(usize, 1), fieldAt(try getJson(p, a, "/volumes" ++ by_label), &.{"Volumes"}).array.items.len);
    try testing.expectEqual(@as(usize, 0), fieldAt(try getJson(p, a, "/volumes?filters=%7B%22name%22%3A%5B%22nope%22%5D%7D"), &.{"Volumes"}).array.items.len);
    try expectAnswer(try call(p, a, "GET", "/networks?filters=%7B%22dangling%22%3A%5B%22true%22%5D%7D"), 501, "with the filter dangling");

    const c = try createWith(p, a, "?name=app-db-1", compose_db);
    try testing.expectEqual(@as(u16, 201), c.status);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/app-db-1/start")).status);
    // What Compose reads to tell that a container is as its file says: the network's ID, the
    // volume's name and where it is.
    const got = try getJson(p, a, "/v1.52/containers/app-db-1/json");
    const ps = (try getJson(p, a, "/v1.52/containers/json")).array.items[0];
    for ([_]std.json.Value{ got, ps }) |v| {
        const end = fieldAt(v, &.{ "NetworkSettings", "Networks", "app_back" });
        try testing.expectEqualStrings(net_id, fieldAt(end, &.{"NetworkID"}).string);
        try testing.expectEqualStrings("database", fieldAt(end, &.{"Aliases"}).array.items[2].string);
        try testing.expectEqualStrings("app_back", fieldAt(v, &.{ "HostConfig", "NetworkMode" }).string);
        const m = fieldAt(v, &.{"Mounts"}).array.items[0];
        try testing.expectEqualStrings("volume", fieldAt(m, &.{"Type"}).string);
        try testing.expectEqualStrings("app_dbdata", fieldAt(m, &.{"Name"}).string);
        try testing.expectEqualStrings("/var/lib/data", fieldAt(m, &.{"Destination"}).string);
    }
    // The network says who is in it, and what it is.
    const inspected = try getJson(p, a, "/networks/app_back");
    try testing.expectEqualStrings("app-db-1", fieldAt(inspected, &.{ "Containers", try idOf(a, c.body), "Name" }).string);
    try expectContains(fieldAt(inspected, &.{ "Options", "zig-runner" }).string, "the job's one network");
    // Lists the CLI decodes as lists: a string there ends every `docker network ls`.
    try testing.expectEqual(@as(usize, 0), fieldAt(inspected, &.{ "IPAM", "Config" }).array.items.len);

    // Held: the network by a container that is up, the volume by any.
    try expectAnswer(try call(p, a, "DELETE", "/networks/app_back"), 403, "network app_back has active endpoints (name:\\\"app-db-1\\\"");
    try expectAnswer(try call(p, a, "DELETE", "/volumes/app_dbdata?force=1"), 409, "volume is in use");
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/app-db-1/kill")).status);
    _ = try call(p, a, "POST", "/containers/app-db-1/wait");
    try expectAnswer(try call(p, a, "DELETE", "/volumes/app_dbdata"), 409, "volume is in use");
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", try std.fmt.allocPrint(a, "/networks/{s}", .{net_id}))).status);
    try expectAnswer(try call(p, a, "POST", "/containers/app-db-1/start"), 404, "network app_back not found");
    // `down -v` removes its containers with their anonymous volumes; a named one stays for its own.
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", "/containers/app-db-1?force=1&v=1")).status);
    try testing.expectEqual(@as(u16, 200), (try call(p, a, "GET", "/volumes/app_dbdata")).status);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", "/volumes/app_dbdata?force=1")).status);
    try testing.expectEqual(@as(u16, 404), (try call(p, a, "DELETE", "/volumes/app_dbdata")).status);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", "/volumes/app_dbdata?force=1")).status);
    try expectAnswer(try call(p, a, "DELETE", "/networks/bridge"), 403, "pre-defined network");
}

test "docker api: a container's names resolve in every container while it runs, and as its networks change" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = f.path;
    // As the first start on a real runner makes it.
    const path = try f.server.containers.hostsFile(a, "127.0.0.1 localhost\n", "10.0.0.7");
    const Hosts = struct {
        path: []const u8,
        fn has(h: @This(), al: Allocator, name: []const u8) !bool {
            const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, h.path, al, .limited(1 << 20));
            const line = try std.fmt.allocPrint(al, "\n10.0.0.7\t{s}\n", .{name});
            return std.mem.indexOf(u8, text, line) != null;
        }
    };
    const hosts: Hosts = .{ .path = path };
    _ = try postJson(p, a, "/networks/create", "{\"Name\":\"app_back\"}");
    _ = try postJson(p, a, "/networks/create", "{\"Name\":\"front\"}");
    const c = try createWith(p, a, "?name=app-db-1", compose_db);
    try testing.expectEqual(@as(u16, 201), c.status);
    try testing.expect(!try hosts.has(a, "db"));
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/app-db-1/start")).status);
    const names = [_][]const u8{ "app-db-1", (try idOf(a, c.body))[0..12], "db", "database" };
    for (names) |n| try testing.expect(try hosts.has(a, n));
    // A name more, and gone again; the default network gives no aliases.
    try testing.expectEqual(@as(u16, 200), (try postJson(p, a, "/networks/front/connect", "{\"Container\":\"app-db-1\",\"EndpointConfig\":{\"Aliases\":[\"pg\"]}}")).status);
    try testing.expect(try hosts.has(a, "pg"));
    try expectAnswer(try postJson(p, a, "/networks/front/connect", "{\"Container\":\"app-db-1\"}"), 403, "already exists in network front");
    try expectAnswer(try postJson(p, a, "/networks/bridge/connect", "{\"Container\":\"app-db-1\",\"EndpointConfig\":{\"Aliases\":[\"x\"]}}"), 400, "user-defined networks");
    try testing.expectEqual(@as(u16, 200), (try postJson(p, a, "/networks/front/disconnect", "{\"Container\":\"app-db-1\",\"Force\":false}")).status);
    try testing.expect(!try hosts.has(a, "pg"));
    try testing.expect(try hosts.has(a, "db"));
    try expectAnswer(try postJson(p, a, "/networks/front/disconnect", "{\"Container\":\"app-db-1\"}"), 403, "is not connected to network front");
    try expectAnswer(try postJson(p, a, "/networks/nope/connect", "{\"Container\":\"app-db-1\"}"), 404, "network nope not found");
    try expectAnswer(try postJson(p, a, "/networks/front/connect", "{\"Container\":\"nope\"}"), 404, "No such container: nope");
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/app-db-1/kill")).status);
    _ = try call(p, a, "POST", "/containers/app-db-1/wait");
    for (names) |n| try testing.expect(!try hosts.has(a, n));
}

test "docker api: an anonymous volume goes with docker rm -v and --rm, and stays without, or while another container has it" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = f.path;
    const anonymous = "{\"Image\":\"x:1\",\"Cmd\":[\"echo\",\"hi\"],\"Volumes\":{\"/data\":{}}}";
    const Count = struct {
        fn volumes(path: []const u8, al: Allocator) !usize {
            return fieldAt(try getJson(path, al, "/volumes"), &.{"Volumes"}).array.items.len;
        }
    };
    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=one", anonymous)).status);
    const m = fieldAt(try getJson(p, a, "/containers/one/json"), &.{"Mounts"}).array.items[0];
    const name = fieldAt(m, &.{"Name"}).string;
    try testing.expectEqual(@as(usize, 64), name.len);
    // Taken by its name, as Compose's recreate hands one on.
    const other = try std.fmt.allocPrint(a, "{{\"Image\":\"x:1\",\"HostConfig\":{{\"Mounts\":[{{\"Type\":\"volume\",\"Source\":\"{s}\",\"Target\":\"/data\"}}]}}}}", .{name});
    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=two", other)).status);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", "/containers/one?v=1")).status);
    try testing.expectEqual(@as(usize, 1), try Count.volumes(p, a));
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", "/containers/two?v=1")).status);
    try testing.expectEqual(@as(usize, 1), try Count.volumes(p, a));
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", try std.fmt.allocPrint(a, "/volumes/{s}", .{name}))).status);

    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=three", anonymous)).status);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", "/containers/three")).status);
    try testing.expectEqual(@as(usize, 1), try Count.volumes(p, a));
    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=four", anonymous)).status);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "DELETE", "/containers/four?v=1")).status);
    try testing.expectEqual(@as(usize, 1), try Count.volumes(p, a));
    // `docker run --rm`: gone by the time its client is told that the container is.
    const rm = "{\"Image\":\"sleeper:1\",\"Volumes\":{\"/data\":{}},\"HostConfig\":{\"AutoRemove\":true}}";
    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=five", rm)).status);
    try testing.expectEqual(@as(usize, 2), try Count.volumes(p, a));
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/five/start")).status);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/five/stop?t=0")).status);
    _ = try call(p, a, "POST", "/containers/five/wait?condition=removed");
    try testing.expectEqual(@as(usize, 1), try Count.volumes(p, a));
}

test "docker api: a container that ends because its port was taken is told of the job's one network, and by whom it may be; one that ends otherwise is not" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = f.path;
    const t = &f.server.containers;
    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=app-db-1", "{\"Image\":\"sleeper:1\"}")).status);
    try testing.expectEqual(@as(u16, 204), (try call(p, a, "POST", "/containers/app-db-1/start")).status);
    try testing.expectEqual(@as(u16, 201), (try createWith(p, a, "?name=other-db-1", "{\"Image\":\"x:1\"}")).status);
    const c = try t.find("other-db-1");
    defer t.release(c);
    t.output(c, .stderr, "FATAL: could not create any TCP/IP sockets\n");
    try testing.expectEqual(null, try t.portNote(a, c));
    t.output(c, .stderr, "LOG: could not bind IPv4 address \"0.0.0.0\": Address in use\n");
    const note = (try t.portNote(a, c)).?;
    try expectContains(note, "other-db-1 could not listen");
    try expectContains(note, "share one network");
    try expectContains(note, "Running now: app-db-1\n");
}

// --- push ---

const testregistry = @import("../testing/testregistry.zig");

/// A layout of blobs made up from the image's ID: a layer, and a config naming it.
pub fn fakeLayout(a: Allocator, req: LayoutRequest) !oci_push.Layout {
    const layer_bytes = try std.fmt.allocPrint(a, "a layer of {s}", .{req.image.id});
    const config_bytes = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{req.image.id});
    var l = try oci_push.layoutOf(a, &.{.{
        .digest = try registry.digestOf(a, layer_bytes),
        .size = layer_bytes.len,
        .media_type = registry.oci_layer_gzip,
        .bytes = layer_bytes,
    }}, .{
        .digest = try registry.digestOf(a, config_bytes),
        .size = config_bytes.len,
        .media_type = registry.oci_config,
        .bytes = config_bytes,
    }, .{ .architecture = "amd64" }, req.names, req.image.created_ms, req.docker);
    l.io = testing.io;
    return l;
}

/// `X-Registry-Auth` for `login` (Docker's JSON), as the CLI writes it: URL-safe base64. Encoded
/// at run time: an encoded login in the source is what a secret scan flags.
fn registryAuth(a: Allocator, login: []const u8) ![]const u8 {
    const enc = std.base64.url_safe.Encoder;
    const out = try a.alloc(u8, enc.calcSize(login.len));
    return enc.encode(out, login);
}

/// `POST target`, with `X-Registry-Auth: auth` unless it is "", on a connection of its own, read to
/// its end: the status, and the body (a stream's messages, dechunked).
fn postPush(path: []const u8, a: Allocator, target: []const u8, auth: []const u8) !struct { status: u16, body: []const u8 } {
    const fd = try connect(path);
    defer _ = linux.close(fd);
    const req = try std.fmt.allocPrint(a, "POST {s} HTTP/1.1\r\nHost: x\r\n{s}{s}{s}\r\n", .{
        target,
        if (auth.len > 0) "X-Registry-Auth: " else "",
        auth,
        if (auth.len > 0) "\r\n" else "",
    });
    _ = linux.sendto(fd, req.ptr, req.len, linux.MSG.NOSIGNAL, null, 0);
    // A stream ends with its last chunk; any other answer closes the connection.
    const text = try readUntil(a, fd, "\r\n0\r\n\r\n");
    const head_end = std.mem.indexOf(u8, text, "\r\n\r\n") orelse return error.TestUnexpectedResult;
    const streamed = std.mem.indexOf(u8, text[0..head_end], "Transfer-Encoding: chunked") != null;
    return .{ .status = statusOf(text), .body = if (streamed) try dechunk(a, bodyOf(text)) else bodyOf(text) };
}

test "docker api: docker push: each blob's progress as Docker says it, the digest line and its aux; every tag of a repository; a refusal ends it" {
    var fr: FakeRunner = .{};
    defer fr.pushed.deinit(testing.allocator);
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var based = testImage('6');
    based.base = "alpine:3.22";
    _ = try f.server.images.put(based, "registry.test/team/app:v1");

    const auth = try registryAuth(a, "{\"username\":\"me\",\"password\":\"secret\"}");
    const one = try postPush(f.path, a, "/v1.52/images/registry.test/team/app/push?tag=v1", auth);
    try testing.expectEqual(@as(u16, 200), one.status);
    const d = "sha256:" ++ repeat("d", 64);
    try testing.expectEqualStrings("{\"status\":\"The push refers to repository [registry.test/team/app]\"}\n" ++
        "{\"status\":\"Preparing\",\"progressDetail\":{},\"id\":\"aaaaaaaaaaaa\"}\n" ++
        "{\"status\":\"Layer already exists\",\"progressDetail\":{},\"id\":\"aaaaaaaaaaaa\"}\n" ++
        "{\"status\":\"Preparing\",\"progressDetail\":{},\"id\":\"bbbbbbbbbbbb\"}\n" ++
        "{\"status\":\"Mounted from library/alpine\",\"progressDetail\":{},\"id\":\"bbbbbbbbbbbb\"}\n" ++
        "{\"status\":\"Preparing\",\"progressDetail\":{},\"id\":\"cccccccccccc\"}\n" ++
        "{\"status\":\"Pushing\",\"progressDetail\":{\"current\":0,\"total\":10},\"id\":\"cccccccccccc\"}\n" ++
        "{\"status\":\"Pushing\",\"progressDetail\":{\"current\":10,\"total\":10},\"id\":\"cccccccccccc\"}\n" ++
        "{\"status\":\"Pushed\",\"progressDetail\":{},\"id\":\"cccccccccccc\"}\n" ++
        "{\"status\":\"v1: digest: " ++ d ++ " size: 528\"}\n" ++
        "{\"progressDetail\":{},\"aux\":{\"Tag\":\"v1\",\"Digest\":\"" ++ d ++ "\",\"Size\":528}}\n", one.body);
    // The runner had the image, where its base came from and the credentials; the client's answer
    // has nothing of them.
    try testing.expectEqualStrings("registry.test/team/app:v1 666666666666 alpine:3.22 me\n", fr.pushedSoFar());
    try testing.expect(std.mem.indexOf(u8, one.body, "secret") == null);

    // With no tag, every tag of the repository, each with its digest line.
    _ = try f.server.images.put(testImage('7'), "registry.test/team/app:v2");
    _ = try f.server.images.put(testImage('7'), "registry.test/team/other:v2");
    fr.clearPushed();
    const all = try postPush(f.path, a, "/images/registry.test/team/app/push", "");
    try testing.expectEqual(@as(u16, 200), all.status);
    try expectContains(all.body, "{\"status\":\"v1: digest: ");
    try expectContains(all.body, "{\"status\":\"v2: digest: ");
    try expectContains(all.body, "\"aux\":{\"Tag\":\"v2\",");
    try testing.expectEqualStrings("registry.test/team/app:v1 666666666666 alpine:3.22 nobody\n" ++
        "registry.test/team/app:v2 777777777777  nobody\n", fr.pushedSoFar());

    // A refusal is Docker's error message in the stream, and the tags after it are not tried.
    _ = try f.server.images.put(testImage('8'), "registry.test/denied/app:v1");
    _ = try f.server.images.put(testImage('8'), "registry.test/denied/app:v2");
    fr.clearPushed();
    const denied = try postPush(f.path, a, "/images/registry.test/denied/app/push", "");
    try testing.expectEqual(@as(u16, 200), denied.status);
    const why = "registry.test/denied/app:v1: HTTP 403 DENIED: requested access to the resource is denied";
    try expectContains(denied.body, "{\"errorDetail\":{\"message\":\"" ++ why ++ "\"},\"error\":\"" ++ why ++ "\"}\n");
    try testing.expect(std.mem.indexOf(u8, denied.body, "digest:") == null);
    try testing.expectEqualStrings("registry.test/denied/app:v1 888888888888  nobody\n", fr.pushedSoFar());
    // Each tag handed to the runner is counted, and so is each request beyond ping.
    const st = f.server.stats();
    try testing.expectEqual(@as(u32, 4), st.pushes);
    try testing.expectEqual(@as(u32, 3), st.beyond);
}

test "docker api: a push refused before it starts: an image the job lacks, unreadable credentials, two tags, a digest, another platform, no runner" {
    var fr: FakeRunner = .{};
    defer fr.pushed.deinit(testing.allocator);
    var f = try startRunning(&fr);
    defer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Docker's words for an image the job does not have, by one tag or all of them.
    for ([_][]const u8{ "/v1.52/images/nope/push?tag=v1", "/images/nope/push", "/images/x/push?tag=2" }) |target| {
        const missing = try postPush(f.path, a, target, "");
        try testing.expectEqual(@as(u16, 404), missing.status);
        try expectContains(missing.body, "An image does not exist locally with the tag: ");
    }
    // Credentials that cannot be read are said to be so, and are not echoed.
    const bad_auth = try postPush(f.path, a, "/images/x/push?tag=1", "not-base64!");
    try testing.expectEqual(@as(u16, 400), bad_auth.status);
    try expectContains(bad_auth.body, "the X-Registry-Auth header is not base64");
    try testing.expect(std.mem.indexOf(u8, bad_auth.body, "not-base64!") == null);
    // A tag in the name and in the query, or a digest, names no image to push.
    const twice = try postPush(f.path, a, "/images/x:1/push?tag=1", "");
    try testing.expectEqual(@as(u16, 400), twice.status);
    try expectContains(twice.body, "invalid reference format: x:1:1");
    const digest = try postPush(f.path, a, "/images/x@sha256:" ++ repeat("0", 64) ++ "/push", "");
    try testing.expectEqual(@as(u16, 400), digest.status);
    // Another platform, or one with a field not known here, is refused; this machine's is pushed.
    const other = "%7B%22os%22%3A%22linux%22%2C%22architecture%22%3A%22s390x%22%7D";
    const variant = "%7B%22os%22%3A%22linux%22%2C%22variant%22%3A%22v7%22%7D";
    for ([_][]const u8{ other, variant }) |p| {
        const refused = try postPush(f.path, a, try std.fmt.allocPrint(a, "/images/x/push?tag=1&platform={s}", .{p}), "");
        try testing.expectEqual(@as(u16, 501), refused.status);
        try expectContains(refused.body, "not supported by zig-runner yet: pushing for the platform {");
    }
    try testing.expectEqualStrings("", fr.pushedSoFar());
    const own = try std.fmt.allocPrint(a, "/images/x/push?tag=1&platform=%7B%22os%22%3A%22linux%22%2C" ++
        "%22architecture%22%3A%22{s}%22%7D", .{archName()});
    const pushed = try postPush(f.path, a, own, "");
    try testing.expectEqual(@as(u16, 200), pushed.status);
    try expectContains(pushed.body, "{\"status\":\"1: digest: ");
    try testing.expectEqualStrings("x:1 111111111111  nobody\n", fr.pushedSoFar());

    // An API with no runner pushes nothing, and says so.
    var bare = try Fixture.start(test_cfg);
    defer _ = bare.finish();
    _ = try bare.server.images.put(testImage('1'), "x:1");
    const no_runner = try postPush(bare.path, a, "/images/x/push?tag=1", "");
    try testing.expectEqual(@as(u16, 501), no_runner.status);
    try expectContains(no_runner.body, "not supported by zig-runner yet: docker push");
}

test "docker api: docker push of a built image to a registry: its real digests, its blobs sent once, the credentials to the registry alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var server: testregistry.PushRegistry = .{ .private = true };
    try server.start();
    defer server.stop();
    var fr: FakeRunner = .{ .store = try std.fmt.allocPrint(a, "{s}/store", .{root}) };
    var cfg = test_cfg;
    cfg.runner = fr.runner();
    var f = try Fixture.start(cfg);
    defer _ = f.finish();

    // A built image as the layer store keeps one: `<dir>/fs` a layer, top first, its base's last.
    try tmp.dir.createDirPath(io, "base/fs/etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "base/fs/etc/os-release", .data = "ID=test\n" });
    try tmp.dir.createDirPath(io, "l1/fs/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "l1/fs/app/main", .data = "built\n" });
    const tag = try server.image(a, "test/app:v1");
    _ = try f.server.images.put(.{
        .id = "sha256:" ++ repeat("9", 64),
        .created_ms = 1_700_000_000_000,
        .config = .{ .cmd = &.{"/app/main"} },
        .lowers = &.{ try std.fmt.allocPrint(a, "{s}/l1/fs", .{root}), try std.fmt.allocPrint(a, "{s}/base/fs", .{root}) },
    }, tag);
    const target = try std.fmt.allocPrint(a, "/v1.52/images/127.0.0.1:{d}/test/app/push?tag=v1", .{server.port});

    // Credentials the registry's token service refuses: its words in the stream, never theirs.
    const wrong = try postPush(f.path, a, target, try registryAuth(a, "{\"username\":\"user\",\"password\":\"wrong-one\"}"));
    try testing.expectEqual(@as(u16, 200), wrong.status);
    try expectContains(wrong.body, "\"errorDetail\":{\"message\":\"");
    try expectContains(wrong.body, "token service answered HTTP 401");
    try testing.expect(std.mem.indexOf(u8, wrong.body, "wrong-one") == null);
    try testing.expect((try server.manifest(a, "test/app", "v1")) == null);

    const ok = try postPush(f.path, a, target, try registryAuth(a, "{\"username\":\"user\",\"password\":\"pass\"}"));
    try testing.expectEqual(@as(u16, 200), ok.status);
    // The digest said is the manifest's the registry has: what the tag names now.
    const m = (try server.manifest(a, "test/app", "v1")) orelse {
        std.debug.print("push:\n{s}\n", .{ok.body});
        return error.TestUnexpectedResult;
    };
    const digest = try registry.digestOf(a, m);
    try expectContains(ok.body, try std.fmt.allocPrint(a, "The push refers to repository [127.0.0.1:{d}/test/app]", .{server.port}));
    try expectContains(ok.body, try std.fmt.allocPrint(a, "{{\"status\":\"v1: digest: {s} size: {d}\"}}\n", .{ digest, m.len }));
    try expectContains(ok.body, try std.fmt.allocPrint(a, "\"aux\":{{\"Tag\":\"v1\",\"Digest\":\"{s}\",\"Size\":{d}}}", .{ digest, m.len }));
    // Each of the two layers prepared and pushed; the config is no layer to the client.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, ok.body, "{\"status\":\"Pushed\""));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, ok.body, "{\"status\":\"Preparing\""));
    try testing.expect(std.mem.indexOf(u8, ok.body, "pass") == null);

    // Again: every blob is at the registry, so none is sent, and the tag names the same manifest.
    const sessions = server.sessions.load(.acquire);
    const again = try postPush(f.path, a, target, try registryAuth(a, "{\"username\":\"user\",\"password\":\"pass\"}"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, again.body, "{\"status\":\"Layer already exists\""));
    try expectContains(again.body, try std.fmt.allocPrint(a, "v1: digest: {s} size: {d}", .{ digest, m.len }));
    try testing.expectEqual(sessions, server.sessions.load(.acquire));
}

test "docker api: docker login: the registry is asked, for no repository; a wrong password is its refusal, and is never repeated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server: testregistry.PushRegistry = .{ .private = true };
    try server.start();
    defer server.stop();
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    defer _ = f.finish();

    const Case = struct { password: []const u8, address: []const u8, status: u16, says: []const u8 };
    const here = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{server.port});
    for ([_]Case{
        .{ .password = "pass", .address = here, .status = 200, .says = "{\"Status\":\"Login Succeeded\",\"IdentityToken\":\"\"}" },
        .{ .password = "wrong-one", .address = here, .status = 401, .says = "token service answered HTTP 401" },
        .{ .password = "wrong-one", .address = "a b", .status = 400, .says = "not a registry: a b" },
    }) |c| {
        const body = try std.fmt.allocPrint(a, "{{\"username\":\"user\",\"password\":\"{s}\",\"serveraddress\":\"{s}\"}}", .{ c.password, c.address });
        const got = try postAuth(f.path, a, body);
        errdefer std.debug.print("{s} as {s}:\n{s}\n", .{ c.address, c.password, got });
        try testing.expectEqual(c.status, statusOf(got));
        try expectContains(bodyOf(got), c.says);
        try testing.expect(std.mem.indexOf(u8, got, "wrong-one") == null);
    }
    try testing.expect(std.mem.indexOf(u8, (try server.seen(a))[0], "scope=") == null);

    for ([_][]const u8{ "{\"serveraddress\":\"ghcr.io\"}", "not JSON" }) |body|
        try testing.expectEqual(@as(u16, 400), statusOf(try postAuth(f.path, a, body)));
}

fn postAuth(path: []const u8, a: Allocator, body: []const u8) ![]const u8 {
    const fd = try connect(path);
    defer _ = linux.close(fd);
    const req = try std.fmt.allocPrint(a, "POST /v1.52/auth HTTP/1.1\r\nHost: x\r\nConnection: close\r\n" ++
        "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    _ = linux.sendto(fd, req.ptr, req.len, linux.MSG.NOSIGNAL, null, 0);
    return readUntil(a, fd, "}\n");
}

test "docker api: docker save of a built image: Docker's archive, each blob what its name says, the config's diff ids its layers'; another's image refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fr: FakeRunner = .{ .store = try std.fmt.allocPrint(a, "{s}/store", .{root}) };
    var cfg = test_cfg;
    cfg.runner = fr.runner();
    var f = try Fixture.start(cfg);
    defer _ = f.finish();

    try tmp.dir.createDirPath(io, "base/fs/etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "base/fs/etc/os-release", .data = "ID=test\n" });
    try tmp.dir.createDirPath(io, "l1/fs/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "l1/fs/app/main", .data = "built\n" });
    _ = try f.server.images.put(.{
        .id = "sha256:" ++ repeat("9", 64),
        .created_ms = 1_700_000_000_000,
        .config = .{ .cmd = &.{"/app/main"} },
        .lowers = &.{ try std.fmt.allocPrint(a, "{s}/l1/fs", .{root}), try std.fmt.allocPrint(a, "{s}/base/fs", .{root}) },
    }, "mendhak/http-https-echo:testing");

    // As the Docker client asks (`docker save`, grype's `docker:` source), and by its path.
    for ([_][]const u8{
        "/v1.52/images/get?names=mendhak%2Fhttp-https-echo%3Atesting",
        "/v1.52/images/mendhak/http-https-echo:testing/get",
    }) |target| {
        const req = try std.fmt.allocPrint(a, "GET {s} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{target});
        const heard = try ask(f.path, req, answer_ms);
        defer testing.allocator.free(heard.text);
        try testing.expectEqual(@as(u16, 200), statusOf(heard.text));
        const head = heard.text[0 .. heard.text.len - bodyOf(heard.text).len];
        try testing.expect(std.ascii.findIgnoreCase(head, "content-type: application/x-tar") != null);
        const tar = try dechunk(a, bodyOf(heard.text));

        var files: std.StringHashMapUnmanaged([]const u8) = .empty;
        var in: std.Io.Reader = .fixed(tar);
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        var it: std.tar.Iterator = .init(&in, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
        while (try it.next()) |e| {
            if (e.kind != .file) continue;
            const n = try a.dupe(u8, e.name);
            var body: std.Io.Writer.Allocating = .init(a);
            try it.streamRemaining(e, &body.writer);
            try files.put(a, n, body.written());
            if (std.mem.cutPrefix(u8, n, "blobs/sha256/")) |hex|
                try testing.expectEqualStrings(try std.fmt.allocPrint(a, "sha256:{s}", .{hex}), try registry.digestOf(a, body.written()));
        }
        // Docker's manifest.json: the name as Docker writes it, the config and the layers in the tar.
        const Docker = []const struct { Config: []const u8, RepoTags: []const []const u8, Layers: []const []const u8 };
        const docker = try std.json.parseFromSliceLeaky(Docker, a, files.get("manifest.json") orelse return error.NoManifest, .{});
        try testing.expectEqual(@as(usize, 1), docker.len);
        try testing.expectEqual(@as(usize, 1), docker[0].RepoTags.len);
        try testing.expectEqualStrings("mendhak/http-https-echo:testing", docker[0].RepoTags[0]);
        try testing.expectEqual(@as(usize, 2), docker[0].Layers.len);
        const ImageConfig = struct { rootfs: struct { diff_ids: []const []const u8 } };
        const config = try std.json.parseFromSliceLeaky(ImageConfig, a, files.get(docker[0].Config) orelse return error.NoConfig, .{ .ignore_unknown_fields = true });
        // Each layer, uncompressed, is the diff id the config lists for it.
        for (docker[0].Layers, config.rootfs.diff_ids) |path, diff_id| {
            var lin: std.Io.Reader = .fixed(files.get(path) orelse return error.NoLayer);
            const window = try a.alloc(u8, std.compress.flate.max_window_len);
            var d: std.compress.flate.Decompress = .init(&lin, .gzip, window);
            var plain: std.Io.Writer.Allocating = .init(a);
            _ = try d.reader.streamRemaining(&plain.writer);
            try testing.expectEqualStrings(diff_id, try registry.digestOf(a, plain.written()));
        }
        try testing.expect(files.get("index.json") != null);
        try testing.expect(files.get("oci-layout") != null);
    }

    // An image this job does not have: Docker's 404, and no tar.
    const none = try call(f.path, a, "GET", "/v1.52/images/get?names=alpine%3A3");
    try testing.expectEqual(@as(u16, 404), none.status);
    try expectContains(none.body, "No such image: alpine:3");
    const none2 = try call(f.path, a, "GET", "/images/alpine:3/get");
    try testing.expectEqual(@as(u16, 404), none2.status);
    // No name at all.
    try testing.expectEqual(@as(u16, 400), (try call(f.path, a, "GET", "/images/get")).status);
}

test "docker api: a reference filter matches as Docker's FamiliarMatch: the tag, then its name, with * stopping at a /" {
    try testing.expect(referenceMatches("app", "app:latest"));
    try testing.expect(referenceMatches("app:latest", "app:latest"));
    try testing.expect(referenceMatches("app:*", "app:v1"));
    try testing.expect(referenceMatches("mendhak/http-https-echo:testing", "mendhak/http-https-echo:testing"));
    try testing.expect(referenceMatches("mendhak/*", "mendhak/http-https-echo:testing"));
    try testing.expect(referenceMatches("localhost:5000/app", "localhost:5000/app:v1"));
    try testing.expect(referenceMatches("ap?", "app:latest"));
    try testing.expect(referenceMatches("[a-c]pp", "app:latest"));
    try testing.expect(!referenceMatches("*", "mendhak/http-https-echo:testing"));
    try testing.expect(!referenceMatches("app", "localhost:5000/app:v1"));
    try testing.expect(!referenceMatches("app:v2", "app:v1"));
    try testing.expect(!referenceMatches("ap", "app:latest"));
    try testing.expect(!referenceMatches("app", "apps:latest"));
}

test "docker api: docker run -t: logs and attach give a TTY container's output as it is, inspect says Tty, a resize is answered while it runs" {
    var fr: FakeRunner = .{};
    var f = try startRunning(&fr);
    errdefer _ = f.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const made = try createWith(f.path, a, "?name=tty", "{\"Image\":\"x:1\",\"Cmd\":[\"both\"],\"Tty\":true,\"AttachStdout\":true," ++
        "\"AttachStderr\":true,\"HostConfig\":{\"AutoRemove\":false,\"ConsoleSize\":[24,80]}}");
    try testing.expectEqual(@as(u16, 201), made.status);
    const att = try connect(f.path);
    defer _ = linux.close(att);
    const att_req = "POST /v1.52/containers/tty/attach?stderr=1&stdout=1&stream=1 HTTP/1.1\r\n" ++
        "Host: x\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n";
    _ = linux.sendto(att, att_req.ptr, att_req.len, linux.MSG.NOSIGNAL, null, 0);
    const att_head = try readUntil(a, att, "\r\n\r\n");
    try expectContains(att_head, "HTTP/1.1 101 UPGRADED");
    try expectContains(att_head, "application/vnd.docker.raw-stream");
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/tty/start")).status);
    // No frame headers: the bytes as the pty gave them.
    try testing.expectEqualStrings("out\nerr\n", try readUntil(a, att, "\x00never"));
    const logs = try call(f.path, a, "GET", "/containers/tty/logs?stdout=1&stderr=1");
    try testing.expectEqualStrings("out\nerr\n", logs.body);
    const tail = try call(f.path, a, "GET", "/containers/tty/logs?stdout=1&stderr=1&tail=1");
    try testing.expectEqualStrings("err\n", tail.body);
    const raw = try ask(f.path, "GET /containers/tty/logs?stdout=1 HTTP/1.1\r\nHost: x\r\n\r\n", answer_ms);
    defer testing.allocator.free(raw.text);
    try expectContains(raw.text, "application/vnd.docker.raw-stream");
    try expectContains((try call(f.path, a, "GET", "/containers/tty/json")).body, "\"Tty\":true");
    // A resize: not running is Docker's 409, a size not a number 400; while it runs, answered.
    try testing.expectEqual(@as(u16, 409), (try call(f.path, a, "POST", "/containers/tty/resize?h=40&w=120")).status);
    try testing.expectEqual(@as(u16, 404), (try call(f.path, a, "POST", "/containers/nothing/resize?h=40&w=120")).status);
    const sl = try createWith(f.path, a, "?name=sl", "{\"Image\":\"sleeper:1\",\"Tty\":true}");
    try testing.expectEqual(@as(u16, 201), sl.status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/sl/start")).status);
    try testing.expectEqual(@as(u16, 400), (try call(f.path, a, "POST", "/containers/sl/resize?h=tall&w=120")).status);
    try testing.expectEqual(@as(u16, 200), (try call(f.path, a, "POST", "/v1.52/containers/sl/resize?h=40&w=120")).status);
    try testing.expectEqual(@as(u16, 204), (try call(f.path, a, "POST", "/containers/sl/kill?signal=KILL")).status);
    // A container without -t keeps Docker's frames.
    const plain = try createWith(f.path, a, "?name=plain", "{\"Image\":\"x:1\",\"Cmd\":[\"both\"]}");
    try testing.expectEqual(@as(u16, 201), plain.status);
    try expectContains((try call(f.path, a, "GET", "/containers/plain/json")).body, "\"Tty\":false");
    _ = f.finish();
}
