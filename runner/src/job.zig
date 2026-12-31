//! Typed view of the job definition returned by `acquirejob` (SPEC §3, §6).
//!
//! Step inputs use the compact template-token encoding: `{"type":N, ...}` where 0 is a string
//! (`lit`), 1 a sequence (`seq`), 2 a mapping (`map` of `{Key,Value}`), 3 a basic expression
//! (`expr`), 5 a boolean (`bool`), 6 a number (`num`) and 7 null. Strings and booleans are
//! literals; a type 3 token is an expression (the server rewrites `echo ${{ github.sha }}` into
//! `format('echo {0}', github.sha)`), kept as a `Template` and evaluated when the step runs.
//! Anything else marks the step unsupported so it fails loudly instead of running wrong.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// A value that is either fixed or computed from an expression when the step runs.
pub const Template = union(enum) {
    lit: []const u8,
    expr: []const u8,
};

/// A named input or environment variable. The name is always literal.
pub const Input = struct { name: []const u8, value: Template };

/// A job's deployment environment (`actionsEnvironment`, actions/runner's
/// `ActionsEnvironmentReference`).
pub const Environment = struct {
    name: []const u8 = "",
    /// Null when the workflow gives no `url`.
    url: ?Template = null,
};

pub const Action = union(enum) {
    script: struct {
        script: Template,
        /// `bash`, `sh`, or null for the default.
        shell: ?Template,
        working_directory: ?Template,
    },
    /// `uses: actions/checkout`, replaced by a built-in checkout (git in the job's image). The raw
    /// inputs are validated and turned into a `Checkout` when the step runs (`checkoutFromInputs`).
    checkout: []const Input,
    /// `uses: owner/repo[/path]@ref` of any other action. The runner reads the action's
    /// `action.yml` when the step runs; `inputs` are the step's `with:` values.
    uses: Uses,
    /// `uses: docker://<image>`: runs the image as a Docker action. `args` and `entrypoint` among
    /// the inputs say how; all inputs also arrive as INPUT_<NAME>.
    docker: struct { image: []const u8, inputs: []const Input = &.{} },
    /// Why the step cannot run. The executor logs this and fails the step.
    unsupported: []const u8,
};

pub const Uses = struct {
    owner: []const u8,
    name: []const u8,
    /// Directory of the action inside its repository; "" for the root.
    path: []const u8 = "",
    ref: []const u8,
    inputs: []const Input = &.{},
    /// `uses: ./path`: an action in the workflow's own repository, read from the workspace; `path`
    /// is relative to it ("" for its root) and `owner`, `name` and `ref` are empty.
    local: bool = false,
    /// Which server `owner/name` is fetched from (Gitea's `uses:` forms, #520 G5). GitHub's
    /// message always has `.default`.
    source: Source = .default,
    /// The server's URL for `.url`: `https://host`, as written in `uses:`.
    url: []const u8 = "",

    /// Where `u` is fetched from for `job`.
    pub fn resolve(u: Uses, arena: Allocator, job: Job) Allocator.Error!Resolved {
        const instance = std.mem.trimEnd(u8, job.github.server_url, "/");
        const repository = try std.fmt.allocPrint(arena, "{s}/{s}", .{ u.owner, u.name });
        return switch (u.source) {
            .default => {
                const server = std.mem.trimEnd(u8, if (job.github.actions_url.len > 0)
                    job.github.actions_url
                else
                    job.github.server_url, "/");
                // GitHub's token reads only the job's own repository.
                return .{
                    .server = server,
                    .repository = repository,
                    .ref = u.ref,
                    .token = std.mem.eql(u8, server, instance) and
                        std.mem.eql(u8, repository, job.github.repository),
                };
            },
            .url => .{ .server = std.mem.trimEnd(u8, u.url, "/"), .repository = repository, .ref = u.ref, .token = false },
            .instance => .{ .server = instance, .repository = repository, .ref = u.ref, .token = true },
            .workflow_repo => .{ .server = instance, .repository = job.github.repository, .ref = job.github.sha, .token = true },
        };
    }
};

pub const Forge = enum { github, gitea, forgejo };

pub const Source = enum {
    /// `owner/repo@ref`: the instance's default actions URL, or the job's server on GitHub.
    default,
    /// `https://host/owner/repo@ref`.
    url,
    /// `self:owner/repo@ref`: the instance the job runs on.
    instance,
    /// `$/path`: the workflow's own repository at the job's commit, whose `owner`, `name` and
    /// `ref` the job knows, not the step.
    workflow_repo,
};

/// Where an action's repository is fetched from, and whether the job's token goes with the fetch.
pub const Resolved = struct {
    server: []const u8,
    /// `owner/name`.
    repository: []const u8,
    ref: []const u8,
    token: bool,

    /// Why this cannot be fetched, or null. The owner, the name and the ref go into a URL, a
    /// directory name in the job's image and git's command line, from a workflow anyone who can
    /// push may write: nothing that moves a path (`..`), starts an option (`-`) or is not what a
    /// git ref and a repository's names are made of is let through, whatever the source.
    pub fn problem(r: Resolved) ?[]const u8 {
        var parts = std.mem.splitScalar(u8, r.repository, '/');
        const owner = parts.next() orelse "";
        const name = parts.next() orelse "";
        if (parts.next() != null or !validName(owner) or !validName(name))
            return "the repository is not `owner/name` with letters, digits, `-`, `_` and `.`";
        return refProblem(r.ref);
    }
};

/// A repository's owner or name: what Gitea's `usesNameRegex` takes (`^[-.\w]*[-\w][-.\w]*$`), so
/// never empty, `.` or `..`.
pub fn validName(s: []const u8) bool {
    var real = false;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            real = true;
        } else if (c != '.') return false;
    }
    return real;
}

/// The authority of an absolute URL in `uses:`: a host name or IPv4 address and an optional port,
/// nothing else (no credentials, no `?`, `#`, `\\`, space, bracket or percent sign).
pub fn validHost(authority: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, authority, ':');
    const host = if (colon) |c| authority[0..c] else authority;
    if (host.len == 0 or host[0] == '.' or host[0] == '-') return false;
    for (host) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return false;
    if (colon) |c| {
        const port = authority[c + 1 ..];
        if (port.len == 0 or port.len > 5) return false;
        for (port) |d| if (!std.ascii.isDigit(d)) return false;
    }
    return true;
}

/// Why `ref` is not one a branch, a tag or a commit can be fetched by, or null: letters, digits and
/// `-_./+@`, no leading `-` (git would read an option), no `..`, no empty, `.` or `..` segment.
pub fn refProblem(ref: []const u8) ?[]const u8 {
    if (ref.len == 0) return "the ref is empty";
    if (ref[0] == '-') return "the ref starts with `-`";
    for (ref) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_./+@", c) != null))
            return "the ref has a character no git ref name needs";
    }
    var it = std.mem.splitScalar(u8, ref, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, ".."))
            return "the ref has an empty, `.` or `..` path segment";
    }
    if (std.mem.indexOf(u8, ref, "..") != null) return "the ref has `..`";
    return null;
}

/// Supported inputs of actions/checkout. Anything else makes the step unsupported.
pub const Checkout = struct {
    /// `owner/name`; null means the workflow's own repository.
    repository: ?[]const u8 = null,
    /// Branch, tag, `refs/...` or full sha; null means the commit that triggered the run.
    ref: ?[]const u8 = null,
    /// Relative directory inside the workspace; null means the workspace root.
    path: ?[]const u8 = null,
    /// Commits to fetch; 0 means full history. The real action's default is 1.
    fetch_depth: u32 = 1,
    /// `fetch-tags`: also fetch the repository's tags.
    fetch_tags: bool = false,
    /// `submodules`: false (actions/checkout's default) leaves each submodule's directory empty;
    /// `true` fetches the top-level ones (`submodules_recursive`, below, for nested ones too).
    submodules: bool = false,
    /// `submodules: recursive`: the native backend fetches nested submodules too, as GitHub's
    /// checkout does for `recursive` and not for `true`.
    submodules_recursive: bool = false,
    /// `sparse-checkout`: the patterns, one a line, each trimmed and blank lines dropped (as the
    /// action reads them, `core.getMultilineInput`). Empty checks out the whole tree.
    sparse: []const []const u8 = &.{},
    /// `sparse-checkout-cone-mode` (default true): the patterns are directories (`git
    /// sparse-checkout set --cone`); false makes them gitignore-style patterns (`--no-cone`).
    sparse_cone: bool = true,
};

pub const Step = struct {
    /// GitHub's step id (a GUID), used for log uploads.
    id: []const u8,
    /// The workflow's `id:` (or an internal `__run` name): the key in the `steps` context.
    context_name: []const u8 = "",
    /// Display name. GitHub's internal `__run` names are replaced by `Run <first script line>`.
    name: []const u8,
    /// Set when the workflow's `name:` contains an expression; it overrides `name` when evaluated.
    name_expr: ?[]const u8 = null,
    /// `success()` when the workflow sets no `if:`. An expression.
    condition: []const u8,
    continue_on_error: Template = .{ .lit = "false" },
    /// `timeout-minutes:`, null when the step sets none (GitHub's default is the job's limit, which
    /// GitHub enforces itself by cancelling the job).
    timeout_minutes: ?Template = null,
    env: []const Input = &.{},
    action: Action,
    /// What the step `uses:` as written (`actions/checkout@v4`, `docker://alpine`), for its log
    /// header; "" for `run:` steps.
    uses: []const u8 = "",
};

pub const Job = struct {
    plan_id: []const u8,
    job_id: []const u8,
    /// Job-scoped token required by `completejob` (the runner token is rejected).
    job_token: []const u8,
    /// GitHub's numeric job id (`contextData.job.check_run_id`), 0 when absent. Used as the DB key.
    check_run_id: u64,
    /// `runs-on`, where the platform says it with the job (GitHub does not).
    runs_on: ?[]const []const u8 = null,
    /// The job's name as shown on GitHub (`jobDisplayName`).
    display_name: []const u8 = "",
    /// `container:`: the image every step runs in, with its env and registry credentials (the
    /// message's `jobContainer`, in the same shape as a service; `name` is "job").
    container: ?Service = null,
    /// Set when `container:` could not be read.
    container_error: ?[]const u8 = null,
    /// `services:` (the message's `jobServiceContainers`), in the workflow's order.
    services: []const Service = &.{},
    /// Set when `services:` could not be read (one written as a single expression, say).
    services_error: ?[]const u8 = null,
    /// `system.github.token.permissions`: the GITHUB_TOKEN's permissions as JSON
    /// (`{"Contents":"read",...}`), shown in the "Set up job" log as GitHub's runner does.
    token_permissions: []const u8 = "",
    /// `system.runnerGroupName`.
    runner_group: []const u8 = "",
    /// The job's `outputs:` (the message's `jobOutputs`), evaluated after its steps and sent with
    /// completejob, so later jobs read them as `needs.<job>.outputs.<name>`.
    outputs: []const Input = &.{},
    /// `environment:` (the message's `actionsEnvironment`): its `url`, evaluated after the steps
    /// and sent with completejob, is the link GitHub shows on the deployment.
    environment: Environment = .{},
    /// Literal values that must never reach a log: the job token and every variable marked
    /// `isSecret`.
    secrets: []const []const u8,
    /// The `secrets` context: user secrets by name (they arrive as variables flagged `isSecret`),
    /// plus `GITHUB_TOKEN`. Values are credentials; never log them.
    secret_vars: []const EnvVar = &.{},
    /// The `github` context values the built-in checkout needs.
    github: Github = .{},
    /// Workflow- and job-level `env`, in order (later entries override earlier ones).
    env: []const Input = &.{},
    /// `defaults.run`, workflow- or job-level, unevaluated: what a `run:` step without its own
    /// `shell:` or `working-directory:` uses.
    defaults_run: RunDefaults = .{},
    /// Set when `defaults:` could not be read; "Set up job" fails with it, as an evaluation error
    /// fails it on GitHub.
    defaults_error: ?[]const u8 = null,
    /// The job's `contextData` (github, inputs, job, matrix, needs, strategy, vars) as parsed JSON.
    context_data: Value = .null,
    /// Base URL of the results service (`system.github.results_endpoint`), where logs are uploaded.
    results_endpoint: []const u8 = "",
    /// Service URLs JavaScript actions reach through the `ACTIONS_*` variables (cache, artifacts).
    runtime: Runtime = .{},
    steps: []const Step,

    /// What git over HTTPS to the job's server authenticates with: the job's `GITHUB_TOKEN`, else,
    /// on GitHub, its job token (one token). On Gitea and Forgejo the job token is the runtime
    /// token (`ACTIONS_RUNTIME_TOKEN`): git sends its token as HTTP Basic, which the instance does
    /// not take a runtime token in (it takes it as a Bearer, for its API and artifact services, as
    /// the task's actions user). The secret `GITHUB_TOKEN` is the task's token for the repository,
    /// and with none there is no token ("").
    pub fn gitToken(job: Job) []const u8 {
        for (job.secret_vars) |sv|
            if (std.mem.eql(u8, sv.name, "GITHUB_TOKEN") and sv.value.len > 0) return sv.value;
        // Not the runtime token of a Gitea or Forgejo task: git would be refused with it.
        return if (job.github.forge == .github) job.job_token else "";
    }

    /// Whether the job's token can change nothing: the server told its permissions, and each is
    /// `read` or `none`. Gitea and Forgejo tell none.
    pub fn tokenOnlyReads(job: Job, arena: Allocator) bool {
        if (job.token_permissions.len == 0) return false;
        const p = std.json.parseFromSliceLeaky(std.json.Value, arena, job.token_permissions, .{}) catch return false;
        if (p != .object or p.object.count() == 0) return false;
        for (p.object.values()) |v| {
            if (v != .string) return false;
            if (!std.mem.eql(u8, v.string, "read") and !std.mem.eql(u8, v.string, "none")) return false;
        }
        return true;
    }
};

/// `defaults.run`: its two settings, each a literal or an expression.
pub const RunDefaults = struct {
    shell: ?Template = null,
    working_directory: ?Template = null,
};

/// A `services:` entry: a container that runs next to the job's steps for the whole job.
pub const Service = struct {
    /// The key under `services:`: the name the steps reach it by, and `job.services.<name>`.
    name: []const u8,
    image: Template,
    env: []const Input = &.{},
    /// As written: `5432:5432`, `6379`, `127.0.0.1:8080:80`, `53/udp`.
    ports: []const Template = &.{},
    /// `ports:` given as one expression (`${{ fromJSON(inputs.ports) }}`), whose value is the
    /// list; `ports` is then empty. A job container's is evaluated when the job starts
    /// (`steps/set_up.zig`, `evaluateContainer`); a service's is refused by name.
    ports_expr: ?[]const u8 = null,
    /// Docker `create` options as one string (`--health-cmd ...`).
    options: ?Template = null,
    /// For a private registry.
    username: ?Template = null,
    password: ?Template = null,
    volumes: []const Template = &.{},
    /// `volumes:` given as one expression, as `ports_expr` is.
    volumes_expr: ?[]const u8 = null,
    /// Gitea's `cmd:`: the arguments the image's entrypoint is started with, in place of its
    /// default command (Docker's `create IMAGE [COMMAND]`). GitHub's message has none.
    cmd: []const Template = &.{},
};

/// From the `SystemVssConnection` endpoint's `data`, and the `actions_uses_cache_service_v2`
/// variable.
pub const Runtime = struct {
    pipelines_url: []const u8 = "",
    cache_url: []const u8 = "",
    results_url: []const u8 = "",
    id_token_url: []const u8 = "",
    /// What a step requests OIDC tokens with (ACTIONS_ID_TOKEN_REQUEST_TOKEN) when it is not the
    /// job token: Forgejo's `forgejo_actions_id_token_request_token`. Empty: the job token.
    id_token: []const u8 = "",
    /// The live log feed, a WebSocket (`wss://results-receiver.../_ws/ingest.sock`).
    feed_url: []const u8 = "",
    cache_v2: bool = false,
};

pub const Github = struct {
    repository: []const u8 = "",
    sha: []const u8 = "",
    ref: []const u8 = "",
    server_url: []const u8 = "https://github.com",
    /// Where an action named `owner/repo@ref` is fetched from, when that is not `server_url`
    /// (Gitea's `DEFAULT_ACTIONS_URL`, #520 G5).
    actions_url: []const u8 = "",
    /// Which software sent the job; what a Gitea or Forgejo job's git and variables are.
    forge: Forge = .github,
    /// For the `runs` and `jobs` rows.
    run_id: []const u8 = "",
    workflow: []const u8 = "",
    event_name: []const u8 = "",
    ref_name: []const u8 = "",
    /// The workflow file and the ref it was read from
    /// (`o/r/.github/workflows/ci.yml@refs/heads/main`).
    workflow_ref: []const u8 = "",
    /// The job's id in the workflow file (`github.job`).
    job: []const u8 = "",
};

pub const Error = error{ MalformedJob, OutOfMemory };

pub fn parse(arena: Allocator, json: []const u8) Error!Job {
    const root = std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedJob,
    };
    if (root != .object) return error.MalformedJob;

    const steps_v = root.object.get("steps") orelse return error.MalformedJob;
    if (steps_v != .array) return error.MalformedJob;
    const steps = try arena.alloc(Step, steps_v.array.items.len);
    for (steps_v.array.items, steps) |sv, *out| out.* = try parseStep(arena, sv);

    const services = try jobServices(arena, root);
    const container = try jobContainer(arena, root);
    const defaults = try jobDefaults(arena, root);

    return .{
        .plan_id = path(root, &.{ "plan", "planId" }) orelse return error.MalformedJob,
        .job_id = path(root, &.{"jobId"}) orelse return error.MalformedJob,
        .job_token = jobToken(root) orelse return error.MalformedJob,
        .check_run_id = checkRunId(root),
        .secrets = try collectSecrets(arena, root),
        .secret_vars = try collectSecretVars(arena, root),
        .results_endpoint = variable(root, "system.github.results_endpoint") orelse "",
        .runtime = runtime(root),
        .github = github: {
            var g = try githubContext(arena, root);
            // GitHub leaves `job` out of the github context. The job's key in the workflow is the
            // `system.github.job` variable (`jobName` is a matrix job's leg, such as "zig").
            if (g.job.len == 0) g.job = variable(
                root,
                "system.github.job",
            ) orelse path(root, &.{"jobName"}) orelse "";
            break :github g;
        },
        .env = try jobEnv(arena, root),
        .defaults_run = defaults.run,
        .defaults_error = defaults.err,
        .context_data = root.object.get("contextData") orelse .null,
        .display_name = path(root, &.{"jobDisplayName"}) orelse "",
        .container = container.container,
        .container_error = container.err,
        .services = services.services,
        .services_error = services.err,
        .token_permissions = variable(root, "system.github.token.permissions") orelse "",
        .outputs = try jobOutputs(arena, root),
        .environment = environment(root),
        .runner_group = variable(root, "system.runnerGroupName") orelse "",
        .steps = steps,
    };
}

const JobServices = struct { services: []const Service = &.{}, err: ?[]const u8 = null };

/// `jobServiceContainers`, or why it could not be read (the job still runs; the error is reported).
fn jobServices(arena: Allocator, root: Value) Allocator.Error!JobServices {
    const sc = root.object.get("jobServiceContainers") orelse return .{};
    if (sc == .null) return .{};
    const services = parseServices(arena, sc) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return .{
            .err = "services: could not be read (written as an expression, or in a form the " ++
                "runner does not know)",
        },
    };
    return .{ .services = services };
}

const JobContainer = struct { container: ?Service = null, err: ?[]const u8 = null };

/// `jobContainer`, or why it could not be read.
fn jobContainer(arena: Allocator, root: Value) Allocator.Error!JobContainer {
    const jc = root.object.get("jobContainer") orelse return .{};
    if (jc == .null) return .{};
    const container = parseService(arena, "job", jc) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return .{
            .err = "container: could not be read (written as an expression, or in a form the " ++
                "runner does not know)",
        },
    };
    return .{ .container = container };
}

const JobDefaults = struct { run: RunDefaults = .{}, err: ?[]const u8 = null };

/// `defaults`: a list of mapping tokens, the workflow's then the job's. As GitHub's runner reads
/// it, each `run` key (any case) replaces the whole of the one before, so a job's `defaults.run`
/// does not inherit the workflow's `working-directory` (actions/runner
/// src/Runner.Worker/JobExtension.cs 277-293).
fn jobDefaults(arena: Allocator, root: Value) Allocator.Error!JobDefaults {
    const unreadable: JobDefaults = .{
        .err = "defaults: could not be read (written as an expression, or in a form the " ++
            "runner does not know)",
    };
    const list = root.object.get("defaults") orelse return .{};
    if (list == .null) return .{};
    if (list != .array) return unreadable;
    var out: JobDefaults = .{};
    for (list.array.items) |token| {
        if (tokenType(token) != Token.mapping) return unreadable;
        const pairs = mappingPairs(token) catch return unreadable;
        for (pairs) |entry| {
            const pair = pairOf(entry) catch return unreadable;
            if (!std.ascii.eqlIgnoreCase(pair.key, "run")) continue;
            const settings = mappingInputs(arena, pair.value) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => return unreadable,
            };
            out.run = .{};
            for (settings) |in| {
                if (std.ascii.eqlIgnoreCase(in.name, "shell")) out.run.shell = in.value;
                if (std.ascii.eqlIgnoreCase(in.name, "working-directory"))
                    out.run.working_directory = in.value;
            }
        }
    }
    return out;
}

/// `actionsEnvironment`. The url is a template token, or a plain string as a literal token
/// without a position is written; anything else counts as no url.
fn environment(root: Value) Environment {
    const env = root.object.get("actionsEnvironment") orelse return .{};
    if (env != .object) return .{};
    const url = env.object.get("url") orelse .null;
    return .{
        .name = path(env, &.{"name"}) orelse "",
        .url = if (url == .string) .{ .lit = url.string } else tokenTemplate(url),
    };
}

/// `jobOutputs`; an unreadable mapping counts as none.
fn jobOutputs(arena: Allocator, root: Value) Allocator.Error![]const Input {
    const jo = root.object.get("jobOutputs") orelse return &.{};
    if (jo == .null) return &.{};
    return mappingInputs(arena, jo) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => &.{},
    };
}

fn parseStep(arena: Allocator, sv: Value) Error!Step {
    if (sv != .object) return error.MalformedJob;
    const o = sv.object;
    const id = path(sv, &.{"id"}) orelse return error.MalformedJob;
    const condition = path(sv, &.{"condition"}) orelse "success()";
    const env = try stepEnv(arena, o);
    const ref = if (env.unsupported) |why|
        StepReference{ .action = .{ .unsupported = why } }
    else
        try parseReference(arena, sv, o);
    const shown = stepDisplayName(o);
    return .{
        .id = id,
        .context_name = path(sv, &.{"contextName"}) orelse "",
        .name = try displayName(arena, shown.explicit orelse "", ref.script_text, ref.uses_label),
        .name_expr = shown.name_expr,
        .condition = condition,
        .continue_on_error = if (o.get("continueOnError")) |c| (tokenTemplate(c) orelse
            .{ .lit = "false" }) else .{ .lit = "false" },
        .timeout_minutes = if (o.get("timeoutInMinutes")) |t| try numberTemplate(
            arena,
            t,
        ) else null,
        .env = env.env,
        .action = ref.action,
        .uses = ref.uses_label,
    };
}

/// A step's `env:` as the job message carries it; `unsupported` says why when it is not a mapping
/// of names to strings or expressions, and the step then fails with that rather than running.
const StepEnv = struct {
    env: []const Input = &.{},
    unsupported: ?[]const u8 = null,
};

fn stepEnv(arena: Allocator, o: std.json.ObjectMap) Error!StepEnv {
    const envv = o.get("environment") orelse return .{};
    if (envv == .null) return .{};
    const env = mappingInputs(arena, envv) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return .{
            .unsupported = "env must be a mapping of names to strings or expressions",
        },
    };
    return .{ .env = env };
}

/// What a step's `reference` resolved to: the action, the literal script text when there is one
/// (for the default display name), and the `uses:` label GitHub shows.
const StepReference = struct {
    action: Action,
    script_text: []const u8 = "",
    uses_label: []const u8 = "",
};

/// By `reference.type`: `script` (a `run:` step), `repository` (a `uses:` action, local or on
/// GitHub, or the built-in checkout), `containerRegistry` (`uses: docker://`), or unsupported.
fn parseReference(arena: Allocator, sv: Value, o: std.json.ObjectMap) Error!StepReference {
    const reference_type = path(sv, &.{ "reference", "type" }) orelse "";
    if (std.mem.eql(u8, reference_type, "script")) {
        const action = try parseScript(arena, o.get("inputs"));
        const is_literal = action == .script and action.script.script == .lit;
        const text = if (is_literal) action.script.script.lit else "";
        return .{ .action = action, .script_text = text };
    }
    if (std.mem.eql(u8, reference_type, "repository"))
        return parseRepositoryReference(arena, sv, o);
    if (std.mem.eql(u8, reference_type, "containerRegistry"))
        return parseImageReference(arena, sv, o);
    const why = try std.fmt.allocPrint(
        arena,
        "unsupported step reference type '{s}' (supported: script, repository, containerRegistry)",
        .{reference_type},
    );
    return .{ .action = .{ .unsupported = why } };
}

/// A `uses:` action: labelled as GitHub names the step (the action's directory is part of it,
/// `owner/repo/dir@ref`), then a local action, the built-in checkout, or an action on GitHub.
fn parseRepositoryReference(
    arena: Allocator,
    sv: Value,
    o: std.json.ObjectMap,
) Error!StepReference {
    const uses_name = path(sv, &.{ "reference", "name" }) orelse "";
    const uses_ref = path(sv, &.{ "reference", "ref" }) orelse "";
    const uses_path = std.mem.trim(u8, path(sv, &.{ "reference", "path" }) orelse "", "/");
    var uses_label: []const u8 = if (uses_path.len > 0)
        try std.fmt.allocPrint(arena, "{s}/{s}@{s}", .{ uses_name, uses_path, uses_ref })
    else
        try std.fmt.allocPrint(arena, "{s}@{s}", .{ uses_name, uses_ref });
    const repo_type = path(sv, &.{ "reference", "repositoryType" }) orelse "GitHub";
    const action: Action = if (std.ascii.eqlIgnoreCase(repo_type, "self")) local: {
        const local = path(sv, &.{ "reference", "path" }) orelse uses_name;
        uses_label = local;
        break :local try parseLocalUses(arena, local, o.get("inputs"));
    } else if (std.ascii.eqlIgnoreCase(uses_name, "actions/checkout"))
        try parseCheckoutInputs(arena, o.get("inputs"))
    else
        try parseUses(arena, uses_name, path(sv, &.{ "reference", "path" }) orelse
            "", uses_ref, uses_label, o.get("inputs"));
    return .{ .action = action, .uses_label = uses_label };
}

/// `uses: docker://<image>`, with its inputs as the container's `with:`.
fn parseImageReference(arena: Allocator, sv: Value, o: std.json.ObjectMap) Error!StepReference {
    const raw = path(sv, &.{ "reference", "image" }) orelse "";
    const image = if (std.mem.startsWith(u8, raw, "docker://")) raw["docker://".len..] else raw;
    const uses_label = try std.fmt.allocPrint(arena, "docker://{s}", .{image});
    if (image.len == 0) {
        const none: Action = .{ .unsupported = "uses: docker:// names no image" };
        return .{ .action = none, .uses_label = uses_label };
    }
    const kv = try usesInputs(arena, o.get("inputs")) orelse {
        const why = try badUsesInputs(arena, uses_label);
        return .{ .action = .{ .unsupported = why }, .uses_label = uses_label };
    };
    return .{
        .action = .{ .docker = .{ .image = image, .inputs = kv } },
        .uses_label = uses_label,
    };
}

/// The step's name as the job message gives it: an expression to evaluate per run, or a literal
/// (`displayNameToken`, else `name`). The default from the script or `uses:` is the caller's.
const StepDisplayName = struct {
    name_expr: ?[]const u8 = null,
    explicit: ?[]const u8 = null,
};

fn stepDisplayName(o: std.json.ObjectMap) StepDisplayName {
    var out: StepDisplayName = .{};
    if (o.get("displayNameToken")) |t| if (tokenTemplate(t)) |tpl| switch (tpl) {
        .lit => |l| if (l.len > 0) {
            out.explicit = l;
        },
        .expr => |e| out.name_expr = e,
    };
    if (out.explicit == null) if (o.get("name")) |n| if (n == .string) {
        out.explicit = n.string;
    };
    return out;
}

fn parseScript(arena: Allocator, inputs: ?Value) Error!Action {
    const iv = inputs orelse return .{ .unsupported = "run step has no inputs" };
    const kv = mappingInputs(arena, iv) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return .{
            .unsupported = "run step inputs must be strings or expressions",
        },
    };
    var script: ?Template = null;
    var shell: ?Template = null;
    var wd: ?Template = null;
    for (kv) |e| {
        if (std.mem.eql(u8, e.name, "script")) script = e.value //
        else if (std.mem.eql(u8, e.name, "shell")) shell = e.value //
        else if (std.mem.eql(u8, e.name, "workingDirectory")) wd = e.value;
    }
    const s = script orelse return .{ .unsupported = "run step has no script" };
    // A literal shell is validated now; an expression is validated when the step runs.
    if (shell) |sh| if (sh == .lit and !validShell(sh.lit))
        return .{ .unsupported = try unsupportedShell(arena, sh.lit) };
    return .{ .script = .{ .script = s, .shell = shell, .working_directory = wd } };
}

fn parseUses(
    arena: Allocator,
    name: []const u8,
    ref_path: []const u8,
    ref: []const u8,
    label: []const u8,
    inputs: ?Value,
) Error!Action {
    // `name` is `owner/repo`, and may carry the action's directory too (`owner/repo/sub/dir`).
    var parts = std.mem.splitScalar(u8, name, '/');
    const owner = parts.next() orelse "";
    const repo = parts.next() orelse "";
    const rest = parts.rest();
    const dir = std.mem.trim(u8, if (ref_path.len > 0) ref_path else rest, "/");
    if (owner.len == 0 or repo.len == 0 or ref.len == 0 or std.mem.indexOf(u8, dir, "..") != null)
        return .{ .unsupported = try std.fmt.allocPrint(
            arena,
            "uses: {s} is not a valid action reference",
            .{label},
        ) };
    const kv = try usesInputs(arena, inputs) orelse
        return .{ .unsupported = try badUsesInputs(arena, label) };
    return .{ .uses = .{ .owner = owner, .name = repo, .path = dir, .ref = ref, .inputs = kv } };
}

/// A `uses:` step's `with:` inputs, none when it has none; null when they are not all strings or
/// expressions (`badUsesInputs` says so).
fn usesInputs(arena: Allocator, inputs: ?Value) Allocator.Error!?[]const Input {
    const iv = inputs orelse return &.{};
    if (iv == .null) return &.{};
    return mappingInputs(arena, iv) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => null,
    };
}

fn badUsesInputs(arena: Allocator, label: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "uses: {s}: inputs must be strings or expressions", .{label});
}

/// The directory of `uses: ./dir`, relative to the workspace ("" for its root); null when it would
/// leave the workspace.
pub fn localActionPath(local: []const u8) ?[]const u8 {
    var dir = std.mem.trim(u8, local, " ");
    while (std.mem.startsWith(u8, dir, "./")) dir = dir[2..];
    dir = std.mem.trim(u8, dir, "/");
    if (std.mem.eql(u8, dir, ".")) dir = "";
    var parts = std.mem.splitScalar(u8, dir, '/');
    while (parts.next()) |seg| if (std.mem.eql(u8, seg, "..")) return null;
    return dir;
}

fn parseLocalUses(arena: Allocator, local: []const u8, inputs: ?Value) Error!Action {
    const dir = localActionPath(local) orelse
        return .{ .unsupported = try std.fmt.allocPrint(
            arena,
            "uses: {s}: a local action must be inside the workspace",
            .{local},
        ) };
    const kv = try usesInputs(arena, inputs) orelse
        return .{ .unsupported = try badUsesInputs(arena, local) };
    return .{ .uses = .{
        .owner = "",
        .name = "",
        .path = dir,
        .ref = "",
        .inputs = kv,
        .local = true,
    } };
}

/// A `shell:` as GitHub's runner reads it: the program up to the first space, and the arguments
/// after it, which default to the program's own when there are none (`bash` is
/// `bash --noprofile --norc -e -o pipefail {0}`) (actions/runner
/// src/Runner.Worker/Handlers/ScriptHandlerHelpers.cs, `ParseShellOptionString` and
/// `GetScriptArgumentsFormat`; ScriptHandler.cs 221-239).
pub const Shell = struct {
    program: []const u8,
    args: []const u8,

    pub fn parse(sh: []const u8) Shell {
        const space = std.mem.indexOfScalar(u8, sh, ' ') orelse sh.len;
        const program = sh[0..space];
        const args = std.mem.trimStart(u8, sh[space..], " ");
        return .{ .program = program, .args = if (args.len > 0) args else defaultArgs(program) };
    }

    /// The arguments GitHub gives a program named alone; "" for one it has none for.
    fn defaultArgs(program: []const u8) []const u8 {
        const known = [_][2][]const u8{
            .{ "bash", "--noprofile --norc -e -o pipefail {0}" },
            .{ "sh", "-e {0}" },
            .{ "python", "{0}" },
            .{ "pwsh", "-command \". '{0}'\"" },
        };
        for (known) |k| if (std.ascii.eqlIgnoreCase(program, k[0])) return k[1];
        return "";
    }

    /// `args` as words, as .NET splits the one string GitHub's runner starts the program with:
    /// at spaces and tabs outside double quotes, which are dropped, `\"` being a quote itself.
    pub fn words(s: Shell, arena: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var word: std.ArrayList(u8) = .empty;
        var in_word = false;
        var quoted = false;
        var i: usize = 0;
        while (i < s.args.len) : (i += 1) {
            const c = s.args[i];
            if (!quoted and (c == ' ' or c == '\t')) {
                if (in_word) try out.append(arena, try word.toOwnedSlice(arena));
                in_word = false;
                continue;
            }
            in_word = true;
            if (c == '"') {
                quoted = !quoted;
            } else if (c == '\\' and i + 1 < s.args.len and s.args[i + 1] == '"') {
                i += 1;
                try word.append(arena, '"');
            } else try word.append(arena, c);
        }
        if (in_word) try out.append(arena, try word.toOwnedSlice(arena));
        return out.items;
    }
};

/// Any program whose arguments name the script file as `{0}` (`node {0}`, `bash -l {0}`,
/// `/bin/bash --login -eo pipefail {0}`), or `bash`, `sh`, `python` or `pwsh` alone, as GitHub
/// accepts them. Windows PowerShell and cmd are refused (`unsupportedShell`).
pub fn validShell(sh: []const u8) bool {
    const s = Shell.parse(sh);
    if (s.program.len == 0 or isWindowsShell(s.program)) return false;
    return std.mem.indexOf(u8, s.args, "{0}") != null;
}

fn isWindowsShell(program: []const u8) bool {
    const prog = std.fs.path.basenamePosix(program);
    for ([_][]const u8{ "powershell", "cmd" }) |w|
        if (std.ascii.eqlIgnoreCase(prog, w)) return true;
    return false;
}

/// Why a shell is refused, for the step's log. `powershell` (Windows PowerShell; `pwsh` is the one
/// for Linux) and cmd are Windows-only; anything else lacks `{0}`, as GitHub's runner says.
pub fn unsupportedShell(arena: Allocator, sh: []const u8) Allocator.Error![]const u8 {
    const prog = std.fs.path.basenamePosix(Shell.parse(sh).program);
    const why = if (std.ascii.eqlIgnoreCase(prog, "powershell"))
        "Windows PowerShell is Windows-only; use `shell: pwsh`"
    else if (std.ascii.eqlIgnoreCase(prog, "cmd"))
        "cmd is Windows-only; use `shell: bash`"
    else
        "a shell must be bash, sh, python or pwsh, or a command with {0} for the script file, " ++
            "such as `bash -l {0}` or `node {0}`";
    return std.fmt.allocPrint(arena, "unsupported shell '{s}': {s}", .{ sh, why });
}

fn parseCheckoutInputs(arena: Allocator, inputs: ?Value) Error!Action {
    const iv = inputs orelse return .{ .checkout = &.{} };
    if (iv == .null) return .{ .checkout = &.{} };
    const kv = mappingInputs(arena, iv) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return .{
            .unsupported = "actions/checkout inputs must be strings or expressions",
        },
    };
    return .{ .checkout = kv };
}

/// Inputs that change nothing we do (we never persist credentials or run the action's own git).
const ignored_checkout_inputs = [_][]const u8{
    "persist-credentials",
    "token",
    "clean",
    "show-progress",
    "set-safe-directory",
    "filter",
    "ssh-strict",
    "ssh-user",
};
/// Inputs that are only acceptable when they ask for the default (off) behaviour.
const off_only_checkout_inputs = [_][]const u8{
    "lfs",
    "ssh-key",
    "ssh-known-hosts",
    "github-server-url",
};

const CheckoutResult = union(enum) { ok: Checkout, unsupported: []const u8 };

/// The checkout inputs with an absolute `path` inside `workspace` made relative to it, as
/// actions/checkout resolves `path` against GITHUB_WORKSPACE and takes any path under it
/// (`input-helper.ts`): chi checks out to `${{ github.workspace }}/src/github.com/<repo>`. The
/// workspace itself is its root. Any other path is kept, for `checkoutFromInputs` to refuse.
pub fn workspaceRelative(arena: Allocator, kv: []const EnvVar, workspace: []const u8) Allocator.Error![]const EnvVar {
    const root = std.mem.trimEnd(u8, workspace, "/");
    if (root.len == 0) return kv;
    const out = try arena.dupe(EnvVar, kv);
    for (out) |*e| {
        if (!std.mem.eql(u8, e.name, "path")) continue;
        const pth = std.mem.trimEnd(u8, e.value, "/");
        if (!std.mem.startsWith(u8, pth, root)) continue;
        const rest = pth[root.len..];
        if (rest.len == 0) {
            e.value = "";
        } else if (rest[0] == '/') {
            e.value = std.mem.trimStart(u8, rest, "/");
        }
    }
    return out;
}

/// Validates checkout inputs after their expressions were evaluated.
pub fn checkoutFromInputs(arena: Allocator, kv: []const EnvVar) Allocator.Error!CheckoutResult {
    var co: Checkout = .{};
    for (kv) |e| {
        if (std.mem.eql(u8, e.name, "repository")) co.repository = nonEmpty(e.value) //
        else if (std.mem.eql(u8, e.name, "ref")) co.ref = nonEmpty(e.value) //
        else if (std.mem.eql(u8, e.name, "path")) {
            if (nonEmpty(e.value)) |pth| {
                if (std.fs.path.isAbsolute(pth) or std.mem.indexOf(u8, pth, "..") != null)
                    return .{ .unsupported = try std.fmt.allocPrint(
                        arena,
                        "actions/checkout path '{s}' must be relative and stay inside the " ++
                            "workspace",
                        .{pth},
                    ) };
                co.path = pth;
            }
        } else if (std.mem.eql(u8, e.name, "fetch-depth")) {
            co.fetch_depth = std.fmt.parseInt(u32, e.value, 10) catch
                return .{ .unsupported = try std.fmt.allocPrint(
                    arena,
                    "actions/checkout fetch-depth '{s}' is not a number",
                    .{e.value},
                ) };
        } else if (std.mem.eql(u8, e.name, "fetch-tags")) {
            co.fetch_tags = parseBool(e.value) orelse
                return .{ .unsupported = try std.fmt.allocPrint(
                    arena,
                    "actions/checkout fetch-tags '{s}' is not true or false",
                    .{e.value},
                ) };
        } else if (std.mem.eql(u8, e.name, "submodules")) {
            co.submodules_recursive = std.ascii.eqlIgnoreCase(e.value, "recursive");
            co.submodules = if (e.value.len == 0) false else if (co.submodules_recursive)
                true
            else
                parseBool(e.value) orelse
                    return .{ .unsupported = try std.fmt.allocPrint(
                        arena,
                        "actions/checkout submodules '{s}' is not true, false or recursive",
                        .{e.value},
                    ) };
        } else if (std.mem.eql(u8, e.name, "sparse-checkout")) {
            co.sparse = try sparsePatterns(arena, e.value);
        } else if (std.mem.eql(u8, e.name, "sparse-checkout-cone-mode")) {
            // Unset or empty is the action's default, true.
            co.sparse_cone = e.value.len == 0 or (parseBool(e.value) orelse
                return .{ .unsupported = try std.fmt.allocPrint(
                    arena,
                    "actions/checkout sparse-checkout-cone-mode '{s}' is not true or false",
                    .{e.value},
                ) });
        } else if (inList(&ignored_checkout_inputs, e.name)) {
            continue;
        } else if (inList(&off_only_checkout_inputs, e.name)) {
            if (e.value.len > 0 and !std.mem.eql(u8, e.value, "false") and !isDefaultServer(e))
                return .{ .unsupported = try std.fmt.allocPrint(
                    arena,
                    "actions/checkout input '{s}: {s}' is not supported yet",
                    .{ e.name, e.value },
                ) };
        } else {
            return .{ .unsupported = try std.fmt.allocPrint(
                arena,
                "unsupported actions/checkout input '{s}'",
                .{e.name},
            ) };
        }
    }
    return .{ .ok = co };
}

/// `sparse-checkout`'s patterns: a line each, trimmed, blank lines dropped.
fn sparsePatterns(arena: Allocator, value: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, value, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (line.len > 0) try out.append(arena, line);
    }
    return out.items;
}

fn isDefaultServer(e: EnvVar) bool {
    return std.mem.eql(
        u8,
        e.name,
        "github-server-url",
    ) and std.mem.eql(u8, std.mem.trimEnd(u8, e.value, "/"), "https://github.com");
}

/// A boolean input; "" is false, as an unset input is.
fn parseBool(s: []const u8) ?bool {
    if (s.len == 0 or std.ascii.eqlIgnoreCase(s, "false")) return false;
    if (std.ascii.eqlIgnoreCase(s, "true")) return true;
    return null;
}

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len == 0) null else s;
}

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

/// `contextData.github` is `{t, d:[{k, v}]}` with plain string values.
fn githubContext(arena: Allocator, root: Value) Allocator.Error!Github {
    var g: Github = .{};
    for (contextEntries(root, "github")) |e| {
        if (e != .object) continue;
        const k = e.object.get("k") orelse continue;
        const v = e.object.get("v") orelse continue;
        if (k != .string) continue;
        // run_id and friends may arrive as numbers.
        if (std.mem.eql(u8, k.string, "run_id")) {
            if (v == .string) {
                g.run_id = v.string;
            } else if (v == .integer) {
                g.run_id = try std.fmt.allocPrint(arena, "{d}", .{v.integer});
            }
            continue;
        }
        if (v != .string) continue;
        if (std.mem.eql(u8, k.string, "workflow")) g.workflow = v.string //
        else if (std.mem.eql(u8, k.string, "event_name")) g.event_name = v.string //
        else if (std.mem.eql(u8, k.string, "ref_name")) g.ref_name = v.string //
        else if (std.mem.eql(u8, k.string, "job")) g.job = v.string //
        else if (std.mem.eql(u8, k.string, "repository")) g.repository = v.string //
        else if (std.mem.eql(u8, k.string, "sha")) g.sha = v.string //
        else if (std.mem.eql(u8, k.string, "ref")) g.ref = v.string //
        else if (std.mem.eql(u8, k.string, "workflow_ref")) g.workflow_ref = v.string //
        else if (std.mem.eql(
            u8,
            k.string,
            "server_url",
        ) and v.string.len > 0) g.server_url = v.string;
    }
    return g;
}

/// A mapping token as inputs: keys must be literal; values are literals or expressions.
fn mappingInputs(arena: Allocator, v: Value) error{ OutOfMemory, Unsupported }![]const Input {
    var out: std.ArrayList(Input) = .empty;
    for (try mappingPairs(v)) |entry| {
        const pair = try pairOf(entry);
        const val = tokenTemplate(pair.value) orelse return error.Unsupported;
        try out.append(arena, .{ .name = pair.key, .value = val });
    }
    return out.items;
}

/// A mapping token's `{Key, Value}` entries (none when it has no `map`).
fn mappingPairs(v: Value) error{Unsupported}![]const Value {
    if (tokenType(v) != Token.mapping) return error.Unsupported;
    const map = v.object.get("map") orelse return &.{};
    if (map != .array) return error.Unsupported;
    return map.array.items;
}

/// One entry of `mappingPairs`; the key must be a literal.
fn pairOf(entry: Value) error{Unsupported}!struct { key: []const u8, value: Value } {
    if (entry != .object) return error.Unsupported;
    return .{
        .key = literal(entry.object.get("Key") orelse return error.Unsupported) orelse
            return error.Unsupported,
        .value = entry.object.get("Value") orelse return error.Unsupported,
    };
}

/// `jobServiceContainers`: a mapping of name to a mapping (`image`, `env`, `ports`, `options`,
/// `credentials`, `volumes`), or to just the image.
fn parseServices(arena: Allocator, v: Value) error{ OutOfMemory, Unsupported }![]const Service {
    var out: std.ArrayList(Service) = .empty;
    for (try mappingPairs(v)) |entry| {
        const pair = try pairOf(entry);
        try out.append(arena, try parseService(arena, pair.key, pair.value));
    }
    return out.items;
}

/// One service, or the job's container: a mapping, or just the image.
fn parseService(
    arena: Allocator,
    name: []const u8,
    body: Value,
) error{ OutOfMemory, Unsupported }!Service {
    if (tokenTemplate(body)) |image| return .{ .name = name, .image = image };
    var svc: Service = .{ .name = name, .image = .{ .lit = "" } };
    // Unlike the mapping of services, one service with no `map` is not an empty set of fields.
    if (tokenType(body) != Token.mapping or body.object.get("map") == null)
        return error.Unsupported;
    for (try mappingPairs(body)) |entry| {
        const field = try pairOf(entry);
        const key = field.key;
        const val = field.value;
        if (std.mem.eql(u8, key, "image")) {
            svc.image = tokenTemplate(val) orelse return error.Unsupported;
        } else if (std.mem.eql(u8, key, "env")) {
            svc.env = try mappingInputs(arena, val);
        } else if (std.mem.eql(u8, key, "ports")) {
            if (wholeExpression(val)) |e| svc.ports_expr = e else svc.ports = try sequenceTemplates(arena, val);
        } else if (std.mem.eql(u8, key, "volumes")) {
            if (wholeExpression(val)) |e| svc.volumes_expr = e else svc.volumes = try sequenceTemplates(arena, val);
        } else if (std.mem.eql(u8, key, "options")) {
            svc.options = tokenTemplate(val) orelse return error.Unsupported;
        } else if (std.mem.eql(u8, key, "credentials")) {
            for (try mappingInputs(arena, val)) |c| {
                if (std.mem.eql(u8, c.name, "username")) svc.username = c.value;
                if (std.mem.eql(u8, c.name, "password")) svc.password = c.value;
            }
        }
    }
    return svc;
}

/// A list given as one expression token (`ports: ${{ fromJSON(inputs.ports) }}`): the
/// expression, whose value is the list.
fn wholeExpression(v: Value) ?[]const u8 {
    const t = tokenTemplate(v) orelse return null;
    return switch (t) {
        .expr => |e| e,
        .lit => null,
    };
}

/// A sequence token of literals or expressions.
fn sequenceTemplates(
    arena: Allocator,
    v: Value,
) error{ OutOfMemory, Unsupported }![]const Template {
    if (tokenType(v) != Token.sequence) return error.Unsupported;
    var out: std.ArrayList(Template) = .empty;
    const seq = v.object.get("seq") orelse return out.items;
    if (seq != .array) return error.Unsupported;
    for (seq.array.items) |item| try out.append(arena, try numberTemplate(arena, item) orelse
        return error.Unsupported);
    return out.items;
}

/// Workflow- and job-level env: `environmentVariables` is a list of mapping tokens.
fn jobEnv(arena: Allocator, root: Value) Error![]const Input {
    var out: std.ArrayList(Input) = .empty;
    const ev = root.object.get("environmentVariables") orelse return out.items;
    if (ev != .array) return out.items;
    for (ev.array.items) |m| {
        const inputs = mappingInputs(arena, m) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => continue, // an unreadable env block is skipped, not fatal
        };
        try out.appendSlice(arena, inputs);
    }
    return out.items;
}

/// The template-token types, as the top of this file describes them.
const Token = struct {
    const string = 0;
    const sequence = 1;
    const mapping = 2;
    const expression = 3;
    const boolean = 5;
    const number = 6;
};

/// A token's `type`, string when it has none; -1 for what is not a token.
fn tokenType(v: Value) i64 {
    if (v != .object) return -1;
    const t = v.object.get("type") orelse return 0;
    return if (t == .integer) t.integer else -1;
}

/// String and boolean literals as text; null for expressions, containers and null.
fn literal(v: Value) ?[]const u8 {
    if (v != .object) return null;
    switch (tokenType(v)) {
        Token.string => {
            const l = v.object.get("lit") orelse return "";
            return if (l == .string) l.string else null;
        },
        Token.boolean => {
            const b = v.object.get("bool") orelse return null;
            return if (b == .bool) (if (b.bool) "true" else "false") else null;
        },
        else => return null,
    }
}

/// A literal or an expression token as a `Template`; null for containers and null.
fn tokenTemplate(v: Value) ?Template {
    if (literal(v)) |l| return .{ .lit = l };
    if (v == .object and tokenType(v) == Token.expression) {
        const e = v.object.get("expr") orelse return null;
        if (e == .string) return .{ .expr = e.string };
    }
    return null;
}

/// A number token (`{"type":6,"num":1}`, how GitHub sends `timeout-minutes: 1`) as text; other
/// tokens as `tokenTemplate` reads them.
fn numberTemplate(arena: Allocator, v: Value) Allocator.Error!?Template {
    if (v == .object and tokenType(v) == Token.number) {
        const n = v.object.get("num") orelse return null;
        return .{ .lit = switch (n) {
            .integer => |i| try std.fmt.allocPrint(arena, "{d}", .{i}),
            .float => |f| try std.fmt.allocPrint(arena, "{d}", .{f}),
            else => return null,
        } };
    }
    return tokenTemplate(v);
}

pub fn displayName(
    arena: Allocator,
    name: []const u8,
    script: []const u8,
    uses_label: []const u8,
) Allocator.Error![]const u8 {
    if (name.len > 0 and !std.mem.startsWith(u8, name, "__")) return name;
    if (uses_label.len > 0) return std.fmt.allocPrint(arena, "Run {s}", .{uses_label});
    if (script.len == 0) return "Run step";
    const first = std.mem.sliceTo(script, '\n');
    return std.fmt.allocPrint(arena, "Run {s}", .{first});
}

/// The string at `keys` under `v`; null when a key is missing or the last value is not a string.
pub fn path(v: Value, keys: []const []const u8) ?[]const u8 {
    var cur = v;
    for (keys) |k| {
        if (cur != .object) return null;
        cur = cur.object.get(k) orelse return null;
    }
    return if (cur == .string) cur.string else null;
}

fn variable(root: Value, name: []const u8) ?[]const u8 {
    const vars = root.object.get("variables") orelse return null;
    if (vars != .object) return null;
    const v = vars.object.get(name) orelse return null;
    return path(v, &.{"value"});
}

/// User secrets are delivered as variables flagged `isSecret`, named like the secret. GitHub's own
/// bookkeeping variables (`system.*`) are not part of the `secrets` context; `github_token` is
/// exposed as `GITHUB_TOKEN`.
fn collectSecretVars(arena: Allocator, root: Value) Allocator.Error![]const EnvVar {
    var out: std.ArrayList(EnvVar) = .empty;
    const vars = root.object.get("variables") orelse return out.items;
    if (vars != .object) return out.items;
    var it = vars.object.iterator();
    while (it.next()) |e| {
        const v = e.value_ptr.*;
        if (!isSecretVariable(v)) continue;
        const name = e.key_ptr.*;
        if (std.mem.startsWith(u8, name, "system.")) continue;
        const val = path(v, &.{"value"}) orelse continue;
        const env_name = if (std.mem.eql(u8, name, "github_token")) "GITHUB_TOKEN" else name;
        try out.append(arena, .{ .name = env_name, .value = val });
    }
    return out.items;
}

fn collectSecrets(arena: Allocator, root: Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (jobToken(root)) |t| try out.append(arena, t);
    const vars = root.object.get("variables") orelse return out.items;
    if (vars != .object) return out.items;
    var it = vars.object.iterator();
    while (it.next()) |e| {
        const v = e.value_ptr.*;
        if (!isSecretVariable(v)) continue;
        if (path(v, &.{"value"})) |val| if (val.len > 0) try out.append(arena, val);
    }
    return out.items;
}

/// Whether an entry of `variables` is flagged `isSecret`.
fn isSecretVariable(v: Value) bool {
    if (v != .object) return false;
    const secret = v.object.get("isSecret") orelse return false;
    return secret == .bool and secret.bool;
}

/// `contextData.job` is `{"t":N,"d":[{"k":"check_run_id","v":123},...]}`.
fn checkRunId(root: Value) u64 {
    for (contextEntries(root, "job")) |e| {
        if (e != .object) continue;
        const k = e.object.get("k") orelse continue;
        if (k != .string or !std.mem.eql(u8, k.string, "check_run_id")) continue;
        const v = e.object.get("v") orelse return 0;
        return if (v == .integer and v.integer > 0) @intCast(v.integer) else 0;
    }
    return 0;
}

/// The entries of a dictionary in `contextData` (`{"t":2,"d":[{"k":..,"v":..}]}`); none when the
/// context is absent or is not one.
fn contextEntries(root: Value, name: []const u8) []const Value {
    const cd = root.object.get("contextData") orelse return &.{};
    if (cd != .object) return &.{};
    const context = cd.object.get(name) orelse return &.{};
    if (context != .object) return &.{};
    const d = context.object.get("d") orelse return &.{};
    return if (d == .array) d.array.items else &.{};
}

fn runtime(root: Value) Runtime {
    var r: Runtime = .{};
    if (variable(root, "actions_uses_cache_service_v2")) |v|
        r.cache_v2 = std.ascii.eqlIgnoreCase(v, "true");
    for (endpoints(root)) |ep| {
        if (!std.mem.eql(u8, path(ep, &.{"name"}) orelse "", "SystemVssConnection")) continue;
        r.pipelines_url = path(
            ep,
            &.{ "data", "PipelinesServiceUrl" },
        ) orelse path(ep, &.{"url"}) orelse "";
        r.cache_url = path(ep, &.{ "data", "CacheServerUrl" }) orelse "";
        r.results_url = path(ep, &.{ "data", "ResultsServiceUrl" }) orelse "";
        r.id_token_url = path(ep, &.{ "data", "GenerateIdTokenUrl" }) orelse "";
        r.feed_url = path(ep, &.{ "data", "FeedStreamUrl" }) orelse "";
    }
    return r;
}

fn jobToken(root: Value) ?[]const u8 {
    for (endpoints(root)) |ep| {
        if (path(ep, &.{ "authorization", "parameters", "AccessToken" })) |t| return t;
    }
    return null;
}

/// `resources.endpoints`; none when absent.
fn endpoints(root: Value) []const Value {
    const res = root.object.get("resources") orelse return &.{};
    if (res != .object) return &.{};
    const eps = res.object.get("endpoints") orelse return &.{};
    return if (eps == .array) eps.array.items else &.{};
}

pub const fixture =
    \\{"plan":{"planId":"plan-1"},"jobId":"job-1","jobContainer":null,"jobOutputs":{"type":2,"map":[{"Key":{"type":0,"lit":"version"},"Value":{"type":3,"expr":"steps.v.outputs.version"}},{"Key":{"type":0,"lit":"literal"},"Value":{"type":0,"lit":"fixed"}}]},
    \\ "variables":{"system.github.token.permissions":{"value":"{\"Contents\":\"read\"}"},"system.runnerGroupName":{"value":"Default"},"github_token":{"value":"ghs_secret","isSecret":true},"TIGER_HOST":{"value":"db.example","isSecret":true},"system.github.token":{"value":"ghs_secret","isSecret":true},"plain":{"value":"x"},"system.github.results_endpoint":{"value":"https://results.test/"},"actions_uses_cache_service_v2":{"value":"True"}},
    \\ "contextData":{"job":{"t":2,"d":[{"k":"status","v":"success"},{"k":"check_run_id","v":777}]},"github":{"t":2,"d":[{"k":"repository","v":"o/r"},{"k":"sha","v":"0123456789012345678901234567890123456789"},{"k":"ref","v":"refs/heads/x"},{"k":"event_name","v":"push"}]}},
    \\ "resources":{"endpoints":[{"name":"SystemVssConnection","url":"https://pipelines.test/","authorization":{"parameters":{"AccessToken":"jobtok"},"scheme":"OAuth"},
    \\   "data":{"CacheServerUrl":"https://cache.test/","ResultsServiceUrl":"https://results.test/","PipelinesServiceUrl":"https://pipelines.test/x/","GenerateIdTokenUrl":"https://token.test/"}}]},
    \\ "steps":[
    \\  {"type":"action","reference":{"type":"script"},"id":"s1","contextName":"__run","name":"__run","condition":"success()","continueOnError":null,
    \\   "inputs":{"type":2,"map":[{"Key":{"type":0,"lit":"script"},"Value":{"type":0,"file":1,"line":7,"col":14,"lit":"echo hello && sleep 2 && echo done"}}]}},
    \\  {"type":"action","reference":{"type":"script"},"id":"s2","name":"__run_2","displayNameToken":{"type":0,"lit":"Build"},"condition":"always()","continueOnError":{"type":5,"bool":true},"timeoutInMinutes":{"type":6,"num":1},
    \\   "environment":{"type":2,"map":[{"Key":{"lit":"A"},"Value":{"lit":"1"}}]},
    \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"make"}},{"Key":{"lit":"shell"},"Value":{"lit":"bash"}},{"Key":{"lit":"workingDirectory"},"Value":{"lit":"sub"}}]}},
    \\  {"type":"action","reference":{"type":"repository","name":"actions/checkout","ref":"v4"},"id":"s3","name":"Checkout","condition":"success()",
    \\   "inputs":{"type":2,"map":[{"Key":{"lit":"ref"},"Value":{"lit":"main"}},{"Key":{"lit":"path"},"Value":{"lit":"sub/dir"}},{"Key":{"lit":"fetch-depth"},"Value":{"lit":"0"}},{"Key":{"lit":"persist-credentials"},"Value":{"lit":"false"}}]}},
    \\  {"type":"action","reference":{"type":"repository","name":"actions/checkout","ref":"v4"},"id":"s5","name":"__run_3","condition":"success()"},
    \\  {"type":"action","reference":{"type":"repository","name":"actions/cache","ref":"v4"},"id":"s6","name":"__run_4","condition":"success()"},
    \\  {"type":"action","reference":{"type":"repository","name":"actions/checkout","ref":"v4"},"id":"s7","name":"x","condition":"success()",
    \\   "inputs":{"type":2,"map":[{"Key":{"lit":"submodules"},"Value":{"lit":"recursive"}}]}},
    \\  {"type":"action","reference":{"type":"repository","name":"actions/checkout","ref":"v4"},"id":"s8","name":"y","condition":"success()",
    \\   "inputs":{"type":2,"map":[{"Key":{"lit":"path"},"Value":{"lit":"../escape"}}]}},
    \\  {"type":"action","reference":{"type":"script"},"id":"s4","name":"Expr","condition":"success()",
    \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"type":3,"expr":"github.sha"}}]}}
    \\ ]}
;

test "Job.gitToken: the job's GITHUB_TOKEN secret, else its job token" {
    var job = std.mem.zeroInit(Job, .{});
    job.job_token = "runtime";
    try std.testing.expectEqualStrings("runtime", job.gitToken());
    job.secret_vars = &.{ .{ .name = "OTHER", .value = "x" }, .{ .name = "GITHUB_TOKEN", .value = "task-token" } };
    try std.testing.expectEqualStrings("task-token", job.gitToken());
    job.secret_vars = &.{.{ .name = "GITHUB_TOKEN", .value = "" }};
    try std.testing.expectEqualStrings("runtime", job.gitToken());
    // Not on Gitea or Forgejo, where the job token is the runtime token and git refuses it.
    job.github.forge = .gitea;
    try std.testing.expectEqualStrings("", job.gitToken());
    job.secret_vars = &.{.{ .name = "GITHUB_TOKEN", .value = "task-token" }};
    try std.testing.expectEqualStrings("task-token", job.gitToken());
}

test "validHost: a name or address and a port, nothing that changes what the URL means" {
    for ([_][]const u8{ "git.example.com", "127.0.0.1:3300", "h-1.example.org:443", "localhost" }) |h|
        try std.testing.expect(validHost(h));
    for ([_][]const u8{ "", ":80", "h:", "h:80a", "h?x", "h#x", "h x", "h\\x", "[::1]:80", "h%41", "-h", ".h", "h:123456", "u@h" }) |h|
        try std.testing.expect(!validHost(h));
}

test "Resolved.problem: names and refs that move a path or start an option are refused" {
    const ok: Resolved = .{ .server = "s", .repository = "o/r", .ref = "v1.2", .token = false };
    try std.testing.expect(ok.problem() == null);
    for ([_][]const u8{ "main", "release/v1", "refs/pull/7/merge", "0123456789012345678901234567890123456789", "v1.0+b", "a@b" }) |ref| {
        var r = ok;
        r.ref = ref;
        try std.testing.expect(r.problem() == null);
    }
    for ([_][]const u8{ "", "..", "../..", "../../..", "a/../b", "-x", "--upload-pack=touch /x", "a b", "a;b", "a\nb", "/a", "a//b", "a/./b", "a..b", "x$(y)", "a:b" }) |ref| {
        var r = ok;
        r.ref = ref;
        try std.testing.expect(r.problem() != null);
    }
    for ([_][]const u8{ "o", "o/", "/r", "../r", "o/..", "./r", "o/r/x", "o/r r", "o/ r", ".." }) |repo| {
        var r = ok;
        r.repository = repo;
        try std.testing.expect(r.problem() != null);
    }
    var dotted = ok;
    dotted.repository = "owner/.repo-x.y";
    try std.testing.expect(dotted.problem() == null);
}

test "Uses.resolve: the default is the actions URL or the server, GitHub's token only for the job's repository" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var job: Job = undefined;
    job = std.mem.zeroInit(Job, .{});
    job.github = .{ .repository = "o/r", .sha = "abc", .server_url = "https://git.example.org/" };
    const own: Uses = .{ .owner = "o", .name = "r", .ref = "v1" };
    const other: Uses = .{ .owner = "actions", .name = "cache", .ref = "v4" };

    var r = try other.resolve(arena, job);
    try std.testing.expectEqualStrings("https://git.example.org", r.server);
    try std.testing.expectEqualStrings("actions/cache", r.repository);
    try std.testing.expect(!r.token);
    try std.testing.expect((try own.resolve(arena, job)).token);

    job.github.actions_url = "https://github.com/";
    r = try other.resolve(arena, job);
    try std.testing.expectEqualStrings("https://github.com", r.server);
    try std.testing.expect(!(try own.resolve(arena, job)).token);

    r = try (Uses{ .owner = "x", .name = "y", .ref = "m", .source = .instance }).resolve(arena, job);
    try std.testing.expectEqualStrings("https://git.example.org", r.server);
    try std.testing.expect(r.token);
    r = try (Uses{ .owner = "", .name = "", .ref = "", .path = "a", .source = .workflow_repo }).resolve(arena, job);
    try std.testing.expectEqualStrings("o/r", r.repository);
    try std.testing.expectEqualStrings("abc", r.ref);
    r = try (Uses{ .owner = "x", .name = "y", .ref = "m", .source = .url, .url = "https://h.example/" }).resolve(arena, job);
    try std.testing.expectEqualStrings("https://h.example", r.server);
    try std.testing.expect(!r.token);
}

test "parse job fixture" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const job = try parse(a.allocator(), fixture);
    try std.testing.expectEqualStrings("plan-1", job.plan_id);
    try std.testing.expectEqualStrings("jobtok", job.job_token);
    try std.testing.expectEqual(@as(u64, 777), job.check_run_id);
    try std.testing.expectEqualStrings("https://results.test/", job.results_endpoint);
    try std.testing.expectEqualStrings("https://pipelines.test/x/", job.runtime.pipelines_url);
    try std.testing.expectEqualStrings("https://cache.test/", job.runtime.cache_url);
    try std.testing.expectEqualStrings("https://results.test/", job.runtime.results_url);
    try std.testing.expectEqualStrings("https://token.test/", job.runtime.id_token_url);
    try std.testing.expect(job.runtime.cache_v2);
    try std.testing.expectEqualStrings("o/r", job.github.repository);
    try std.testing.expectEqualStrings("https://github.com", job.github.server_url);
    try std.testing.expectEqualStrings("jobtok", job.secrets[0]);
    // The secrets context: user secrets and GITHUB_TOKEN, without GitHub's system.* bookkeeping or plain variables.
    try std.testing.expectEqual(@as(usize, 2), job.secret_vars.len);
    var seen_host = false;
    var seen_token = false;
    for (job.secret_vars) |sv| {
        if (std.mem.eql(u8, sv.name, "TIGER_HOST")) seen_host = std.mem.eql(u8, sv.value, "db.example");
        if (std.mem.eql(u8, sv.name, "GITHUB_TOKEN")) seen_token = std.mem.eql(u8, sv.value, "ghs_secret");
    }
    try std.testing.expect(seen_host and seen_token);
    try std.testing.expect(job.container == null);
    try std.testing.expect(job.services.len == 0);
    try std.testing.expectEqualStrings("{\"Contents\":\"read\"}", job.token_permissions);
    try std.testing.expectEqualStrings("Default", job.runner_group);
    try std.testing.expectEqual(@as(usize, 2), job.outputs.len);
    try std.testing.expectEqualStrings("version", job.outputs[0].name);
    try std.testing.expectEqualStrings("steps.v.outputs.version", job.outputs[0].value.expr);
    try std.testing.expectEqualStrings("fixed", job.outputs[1].value.lit);
    try std.testing.expectEqualStrings("actions/checkout@v4", job.steps[2].uses);
    try std.testing.expectEqualStrings("", job.steps[0].uses);
    try std.testing.expectEqual(@as(usize, 8), job.steps.len);

    const s1 = job.steps[0];
    try std.testing.expectEqualStrings("Run echo hello && sleep 2 && echo done", s1.name);
    try std.testing.expectEqualStrings("echo hello && sleep 2 && echo done", s1.action.script.script.lit);
    try std.testing.expectEqualStrings("false", s1.continue_on_error.lit);
    try std.testing.expect(s1.timeout_minutes == null);

    const s2 = job.steps[1];
    try std.testing.expectEqualStrings("Build", s2.name);
    try std.testing.expectEqualStrings("always()", s2.condition);
    try std.testing.expectEqualStrings("true", s2.continue_on_error.lit);
    try std.testing.expectEqualStrings("1", s2.timeout_minutes.?.lit);
    try std.testing.expectEqualStrings("bash", s2.action.script.shell.?.lit);
    try std.testing.expectEqualStrings("sub", s2.action.script.working_directory.?.lit);
    try std.testing.expectEqualStrings("A", s2.env[0].name);
    try std.testing.expectEqualStrings("1", s2.env[0].value.lit);

    // checkout with inputs (validated once their expressions are evaluated)
    const co = (try checkoutFromInputs(a.allocator(), try litEnv(a.allocator(), job.steps[2].action.checkout))).ok;
    try std.testing.expectEqualStrings("main", co.ref.?);
    try std.testing.expectEqualStrings("sub/dir", co.path.?);
    try std.testing.expectEqual(@as(u32, 0), co.fetch_depth);
    try std.testing.expect(co.repository == null);
    // an expression in a run step is kept as a template
    try std.testing.expectEqualStrings("github.sha", job.steps[7].action.script.script.expr);
    // bare checkout: defaults and a "Run actions/checkout@v4" display name
    const bare = (try checkoutFromInputs(a.allocator(), try litEnv(a.allocator(), job.steps[3].action.checkout))).ok;
    try std.testing.expectEqual(@as(u32, 1), bare.fetch_depth);
    try std.testing.expectEqualStrings("Run actions/checkout@v4", job.steps[3].name);
    // other actions are read from their action.yml when they run; unsupported checkout inputs fail once evaluated
    const cache = job.steps[4].action.uses;
    try std.testing.expectEqualStrings("actions", cache.owner);
    try std.testing.expectEqualStrings("cache", cache.name);
    try std.testing.expectEqualStrings("v4", cache.ref);
    try std.testing.expectEqualStrings("", cache.path);
    // submodules: true and recursive fetch them; false and
    // the default leave their directories empty, as actions/checkout does
    try std.testing.expect((try checkoutFromInputs(a.allocator(), try litEnv(a.allocator(), job.steps[5].action.checkout))).ok.submodules);
    for ([_][]const u8{ "true", "recursive", "Recursive" }) |v| {
        try std.testing.expect((try checkoutFromInputs(a.allocator(), &.{.{ .name = "submodules", .value = v }})).ok.submodules);
    }
    for ([_][]const u8{ "false", "" }) |v| {
        try std.testing.expect(!(try checkoutFromInputs(a.allocator(), &.{.{ .name = "submodules", .value = v }})).ok.submodules);
    }
    // Only `recursive` asks for nested submodules (any case); `true` stops at the first level.
    for ([_]struct { []const u8, bool }{
        .{ "true", false },
        .{ "recursive", true },
        .{ "Recursive", true },
        .{ "false", false },
    }) |c| {
        const got = (try checkoutFromInputs(a.allocator(), &.{.{ .name = "submodules", .value = c[0] }})).ok;
        try std.testing.expectEqual(c[1], got.submodules_recursive);
    }
    const bad_sub = try checkoutFromInputs(a.allocator(), &.{.{ .name = "submodules", .value = "yes" }});
    try std.testing.expect(std.mem.indexOf(u8, bad_sub.unsupported, "not true, false or recursive") != null);
    try std.testing.expect((try checkoutFromInputs(a.allocator(), &.{.{ .name = "fetch-tags", .value = "true" }})).ok.fetch_tags);
    try std.testing.expect(!(try checkoutFromInputs(a.allocator(), &.{.{ .name = "fetch-tags", .value = "false" }})).ok.fetch_tags);
    try std.testing.expect((try checkoutFromInputs(a.allocator(), &.{.{ .name = "fetch-tags", .value = "maybe" }})) == .unsupported);
    const escape = try checkoutFromInputs(a.allocator(), try litEnv(a.allocator(), job.steps[6].action.checkout));
    try std.testing.expect(std.mem.indexOf(u8, escape.unsupported, "inside the workspace") != null);
}

test "a checkout path under the workspace, absolute as chi writes it, is taken relative to it; one outside is still refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const ws = "/home/runner/work/chi/chi";
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ ws ++ "/src/github.com/zradmin/chi", "src/github.com/zradmin/chi" },
        .{ ws ++ "/sub/", "sub" },
        .{ ws, null },
        .{ ws ++ "/", null },
        .{ "rel/dir", "rel/dir" },
    }) |c| {
        const kv = try workspaceRelative(ar, &.{.{ .name = "path", .value = c[0] }}, ws);
        const co = (try checkoutFromInputs(ar, kv)).ok;
        if (c[1]) |want| try std.testing.expectEqualStrings(want, co.path.?) else try std.testing.expect(co.path == null);
    }
    for ([_][]const u8{
        // What chi's path was with Gitea's empty workspace.
        "/src/github.com/zradmin/chi",
        // A sibling whose name starts like the workspace's, and a way out of it.
        ws ++ "-other/x",
        ws ++ "/../escape",
        "/home/runner/work/chi",
    }) |pth| {
        const kv = try workspaceRelative(ar, &.{.{ .name = "path", .value = pth }}, ws);
        const why = (try checkoutFromInputs(ar, kv)).unsupported;
        try std.testing.expect(std.mem.indexOf(u8, why, "inside the workspace") != null);
    }
}

test "sparse-checkout reads a pattern a line, trimmed, with blank lines dropped, in cone mode unless turned off" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    // A block scalar's lines, with the indentation, blank lines and CRLF a workflow may have.
    const co = (try checkoutFromInputs(ar, &.{.{ .name = "sparse-checkout", .value = "  src/app  \r\n\n   \n*.md\n" }})).ok;
    try std.testing.expectEqual(@as(usize, 2), co.sparse.len);
    try std.testing.expectEqualStrings("src/app", co.sparse[0]);
    try std.testing.expectEqualStrings("*.md", co.sparse[1]);
    try std.testing.expect(co.sparse_cone);
    // Unset, or only blank lines, is the whole tree.
    try std.testing.expectEqual(@as(usize, 0), (try checkoutFromInputs(ar, &.{})).ok.sparse.len);
    try std.testing.expectEqual(@as(usize, 0), (try checkoutFromInputs(ar, &.{.{ .name = "sparse-checkout", .value = " \n\n" }})).ok.sparse.len);
    for ([_]struct { []const u8, bool }{ .{ "true", true }, .{ "TRUE", true }, .{ "", true }, .{ "false", false }, .{ "False", false } }) |c| {
        const got = (try checkoutFromInputs(ar, &.{
            .{ .name = "sparse-checkout", .value = "docs" },
            .{ .name = "sparse-checkout-cone-mode", .value = c[0] },
        })).ok;
        try std.testing.expectEqual(c[1], got.sparse_cone);
        try std.testing.expectEqualStrings("docs", got.sparse[0]);
    }
    const bad = try checkoutFromInputs(ar, &.{.{ .name = "sparse-checkout-cone-mode", .value = "maybe" }});
    try std.testing.expect(std.mem.indexOf(u8, bad.unsupported, "sparse-checkout-cone-mode 'maybe' is not true or false") != null);
}

test "a sparse-checkout given by an expression is kept as one, to be read once it is evaluated" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const json =
        \\{"plan":{"planId":"p"},"jobId":"j","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
        \\ "steps":[{"type":"action","reference":{"type":"repository","name":"actions/checkout","ref":"v4"},"id":"s1","name":"co","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"sparse-checkout"},"Value":{"type":3,"expr":"inputs.dirs"}},{"Key":{"lit":"sparse-checkout-cone-mode"},"Value":{"type":3,"expr":"inputs.cone"}}]}}]}
    ;
    const job = try parse(a.allocator(), json);
    const inputs = job.steps[0].action.checkout;
    try std.testing.expectEqualStrings("inputs.dirs", inputs[0].value.expr);
    try std.testing.expectEqualStrings("inputs.cone", inputs[1].value.expr);
    // What it evaluates to is read as a literal would be (the run itself: `Backend.zig`'s sparse
    // checkout test, whose patterns come from `env`).
    const co = (try checkoutFromInputs(a.allocator(), &.{
        .{ .name = "sparse-checkout", .value = "a\nb" },
        .{ .name = "sparse-checkout-cone-mode", .value = "false" },
    })).ok;
    try std.testing.expectEqual(@as(usize, 2), co.sparse.len);
    try std.testing.expect(!co.sparse_cone);
}

fn litEnv(arena: Allocator, inputs: []const Input) ![]const EnvVar {
    const out = try arena.alloc(EnvVar, inputs.len);
    for (inputs, out) |in, *o| o.* = .{ .name = in.name, .value = in.value.lit };
    return out;
}

test "expressions are kept as templates: step name, env, inputs, condition, job env and contexts" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const json =
        \\{"plan":{"planId":"p"},"jobId":"j","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
        \\ "environmentVariables":[{"type":2,"map":[{"Key":{"lit":"W"},"Value":{"lit":"w"}}]},{"type":2,"map":[{"Key":{"lit":"J"},"Value":{"type":3,"expr":"format('{0}-job', github.ref_name)"}}]}],
        \\ "contextData":{"matrix":null,"github":{"t":2,"d":[{"k":"ref_name","v":"main"}]}},
        \\ "steps":[{"type":"action","reference":{"type":"script"},"id":"g","contextName":"first","name":"first",
        \\   "displayNameToken":{"type":3,"expr":"format('Build {0}', github.ref_name)"},
        \\   "condition":"success() && (github.ref == 'x')","continueOnError":{"type":3,"expr":"github.event_name == 'push'"},"timeoutInMinutes":{"type":3,"expr":"inputs.limit"},
        \\   "environment":{"type":2,"map":[{"Key":{"lit":"STEP_ENV"},"Value":{"type":3,"expr":"github.sha"}}]},
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"type":3,"expr":"format('echo {0}', github.sha)"}}]}}]}
    ;
    const job = try parse(a.allocator(), json);
    const s = job.steps[0];
    try std.testing.expectEqualStrings("first", s.context_name);
    try std.testing.expectEqualStrings("format('Build {0}', github.ref_name)", s.name_expr.?);
    try std.testing.expectEqualStrings("success() && (github.ref == 'x')", s.condition);
    try std.testing.expectEqualStrings("github.event_name == 'push'", s.continue_on_error.expr);
    try std.testing.expectEqualStrings("inputs.limit", s.timeout_minutes.?.expr);
    try std.testing.expectEqualStrings("github.sha", s.env[0].value.expr);
    try std.testing.expectEqualStrings("format('echo {0}', github.sha)", s.action.script.script.expr);
    try std.testing.expectEqual(@as(usize, 2), job.env.len);
    try std.testing.expectEqualStrings("w", job.env[0].value.lit);
    try std.testing.expectEqualStrings("format('{0}-job', github.ref_name)", job.env[1].value.expr);
    try std.testing.expect(job.context_data == .object);
}

test "services: arrive as jobServiceContainers" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    // As GitHub sent it (verified live; file/line/col fields trimmed).
    const json =
        \\{"plan":{"planId":"p"},"jobId":"j","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
        \\ "jobServiceContainers":{"type":2,"map":[
        \\  {"Key":{"type":0,"lit":"postgres"},"Value":{"type":2,"map":[
        \\    {"Key":{"type":0,"lit":"image"},"Value":{"type":0,"lit":"postgres:17"}},
        \\    {"Key":{"type":0,"lit":"env"},"Value":{"type":2,"map":[{"Key":{"type":0,"lit":"POSTGRES_PASSWORD"},"Value":{"type":3,"expr":"secrets.PG"}}]}},
        \\    {"Key":{"type":0,"lit":"ports"},"Value":{"type":1,"seq":[{"type":0,"lit":"5432:5432"}]}},
        \\    {"Key":{"type":0,"lit":"options"},"Value":{"type":0,"lit":"--health-cmd \"pg_isready\""}}]}},
        \\  {"Key":{"type":0,"lit":"redis"},"Value":{"type":0,"lit":"redis:7"}}]},
        \\ "steps":[]}
    ;
    const job = try parse(a.allocator(), json);
    try std.testing.expectEqual(@as(usize, 2), job.services.len);
    const pg = job.services[0];
    try std.testing.expectEqualStrings("postgres", pg.name);
    try std.testing.expectEqualStrings("postgres:17", pg.image.lit);
    try std.testing.expectEqualStrings("secrets.PG", pg.env[0].value.expr);
    try std.testing.expectEqualStrings("5432:5432", pg.ports[0].lit);
    try std.testing.expectEqualStrings("--health-cmd \"pg_isready\"", pg.options.?.lit);
    try std.testing.expectEqualStrings("redis:7", job.services[1].image.lit);
    try std.testing.expect(job.services_error == null);
    try std.testing.expect(job.container == null);
}

test "container: arrives as jobContainer, a mapping or just the image" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const head = "{\"plan\":{\"planId\":\"p\"},\"jobId\":\"j\",\"resources\":{\"endpoints\":[{\"authorization\":{\"parameters\":{\"AccessToken\":\"t\"}}}]},\"steps\":[],";
    const mapped = try parse(a.allocator(), head ++
        \\"jobContainer":{"type":2,"map":[{"Key":{"type":0,"lit":"image"},"Value":{"type":3,"expr":"matrix.image"}},
        \\ {"Key":{"type":0,"lit":"env"},"Value":{"type":2,"map":[{"Key":{"type":0,"lit":"NODE_ENV"},"Value":{"type":0,"lit":"test"}}]}}]}}
    );
    try std.testing.expectEqualStrings("matrix.image", mapped.container.?.image.expr);
    try std.testing.expectEqualStrings("NODE_ENV", mapped.container.?.env[0].name);
    const short = try parse(a.allocator(), head ++ "\"jobContainer\":{\"type\":0,\"lit\":\"node:22\"}}");
    try std.testing.expectEqualStrings("node:22", short.container.?.image.lit);
    try std.testing.expect(short.container_error == null);
}

test "container: ports and volumes given by one expression, or by one per entry" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const head = "{\"plan\":{\"planId\":\"p\"},\"jobId\":\"j\",\"resources\":{\"endpoints\":[{\"authorization\":{\"parameters\":{\"AccessToken\":\"t\"}}}]},\"steps\":[],";
    const whole = try parse(a.allocator(), head ++
        \\"jobContainer":{"type":2,"map":[{"Key":{"type":0,"lit":"image"},"Value":{"type":0,"lit":"node:22"}},
        \\ {"Key":{"type":0,"lit":"ports"},"Value":{"type":3,"expr":"fromJSON(inputs.ports)"}},
        \\ {"Key":{"type":0,"lit":"volumes"},"Value":{"type":3,"expr":"fromJSON(inputs.vols)"}},
        \\ {"Key":{"type":0,"lit":"options"},"Value":{"type":3,"expr":"matrix.opts"}}]}}
    );
    try std.testing.expect(whole.container_error == null);
    const jc = whole.container.?;
    try std.testing.expectEqualStrings("fromJSON(inputs.ports)", jc.ports_expr.?);
    try std.testing.expectEqualStrings("fromJSON(inputs.vols)", jc.volumes_expr.?);
    try std.testing.expectEqual(@as(usize, 0), jc.ports.len + jc.volumes.len);
    try std.testing.expectEqualStrings("matrix.opts", jc.options.?.expr);
    const each = try parse(a.allocator(), head ++
        \\"jobContainer":{"type":2,"map":[{"Key":{"type":0,"lit":"image"},"Value":{"type":0,"lit":"node:22"}},
        \\ {"Key":{"type":0,"lit":"volumes"},"Value":{"type":1,"seq":[{"type":0,"lit":"/data"},{"type":3,"expr":"matrix.vol"}]}}]}}
    );
    try std.testing.expect(each.container.?.volumes_expr == null);
    try std.testing.expectEqualStrings("matrix.vol", each.container.?.volumes[1].expr);
    // A list as one literal string is still not one GitHub sends.
    const text = try parse(a.allocator(), head ++
        \\"jobContainer":{"type":2,"map":[{"Key":{"type":0,"lit":"image"},"Value":{"type":0,"lit":"node:22"}},
        \\ {"Key":{"type":0,"lit":"ports"},"Value":{"type":0,"lit":"80"}}]}}
    );
    try std.testing.expect(text.container_error != null);
}

test "github.job comes from system.github.job when the context leaves it out" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const job = try parse(a.allocator(),
        \\{"plan":{"planId":"p"},"jobId":"j","jobName":"zig","jobDisplayName":"which-job (zig)","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
        \\ "variables":{"system.github.job":{"value":"which-job"}},
        \\ "contextData":{"github":{"t":2,"d":[{"k":"repository","v":"o/r"}]}},"steps":[]}
    );
    // As seen live for a matrix job: the key is the variable, not the leg in jobName.
    try std.testing.expectEqualStrings("which-job", job.github.job);
}

test "defaults: the last run mapping wins whole, keys in any case; an unreadable one is an error" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const head =
        \\{"plan":{"planId":"p"},"jobId":"j","steps":[],
        \\ "resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
    ;
    const job = try parse(a.allocator(), head ++
        \\ "defaults":[{"type":2,"map":[{"Key":{"lit":"run"},"Value":{"type":2,"map":[{"Key":{"lit":"working-directory"},"Value":{"lit":"wf"}}]}}]},
        \\  {"type":2,"map":[{"Key":{"lit":"Run"},"Value":{"type":2,"map":[{"Key":{"lit":"Shell"},"Value":{"type":3,"expr":"vars.SHELL"}}]}}]}]}
    );
    try std.testing.expectEqualStrings("vars.SHELL", job.defaults_run.shell.?.expr);
    try std.testing.expect(job.defaults_run.working_directory == null);
    try std.testing.expect(job.defaults_error == null);
    const none = try parse(a.allocator(), head ++ "\"defaults\":null}");
    try std.testing.expect(none.defaults_run.shell == null and none.defaults_error == null);
    const bad = try parse(a.allocator(), head ++
        \\ "defaults":[{"type":2,"map":[{"Key":{"lit":"run"},"Value":{"type":3,"expr":"fromJSON(vars.D)"}}]}]}
    );
    try std.testing.expect(bad.defaults_error != null);
}

test "malformed job" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectError(error.MalformedJob, parse(a.allocator(), "{}"));
    try std.testing.expectError(error.MalformedJob, parse(a.allocator(), "not json"));
}

test "unsupportedShell says why" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectEqualStrings("unsupported shell 'powershell': Windows PowerShell is Windows-only; use `shell: pwsh`", try unsupportedShell(a.allocator(), "powershell"));
    try std.testing.expect(std.mem.indexOf(u8, try unsupportedShell(a.allocator(), "powershell -command {0}"), "Windows-only") != null);
    try std.testing.expect(std.mem.indexOf(u8, try unsupportedShell(a.allocator(), "cmd"), "Windows-only") != null);
    // A program named without {0} is told what a shell must be.
    try std.testing.expect(std.mem.indexOf(u8, try unsupportedShell(a.allocator(), "fish"), "a command with {0}") != null);
}

test "validShell: bash, sh, python, pwsh, or any program given {0}, as on GitHub" {
    const ok = [_][]const u8{
        "bash",        "sh",        "python",      "BASH",        "/usr/bin/python3 {0}",
        "bash -l {0}", "sh -x {0}", "python {0}",  "python3 {0}", "perl  -w {0}",
        "node {0}",    "ruby {0}",  "/bin/sh {0}",
    } ++ .{ "/bin/bash --login -eo pipefail {0}", "pwsh", "pwsh -File {0}", "/usr/bin/pwsh -NoLogo -File {0}" };
    for (ok) |sh| try std.testing.expect(validShell(sh));
    // A program without {0} has no place for the script, which GitHub refuses too.
    const bad = [_][]const u8{
        "powershell", "cmd", "powershell -File {0}", "pwsh -NoLogo", "bash -l", "node", "fish", "", " {0}",
    };
    for (bad) |sh| try std.testing.expect(!validShell(sh));
}

test "Shell.parse splits at the first space and gives a lone program its default arguments" {
    const bash = Shell.parse("bash");
    try std.testing.expectEqualStrings("bash", bash.program);
    try std.testing.expectEqualStrings("--noprofile --norc -e -o pipefail {0}", bash.args);
    const node = Shell.parse("node  --no-warnings {0}");
    try std.testing.expectEqualStrings("node", node.program);
    try std.testing.expectEqualStrings("--no-warnings {0}", node.args);
    try std.testing.expectEqualStrings("", Shell.parse("ruby").args);
}

test "Shell.words splits at spaces outside double quotes, as .NET does" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const Case = struct { []const u8, []const []const u8 };
    for ([_]Case{
        .{ "bash", &.{ "--noprofile", "--norc", "-e", "-o", "pipefail", "{0}" } },
        .{ "pwsh", &.{ "-command", ". '{0}'" } },
        .{ "perl  -w\t{0} ", &.{ "-w", "{0}" } },
        .{ "bash -c \"echo \\\"hi\\\"; . {0}\"", &.{ "-c", "echo \"hi\"; . {0}" } },
        .{ "x \"\" a\\b {0}", &.{ "", "a\\b", "{0}" } },
    }) |c| {
        const got = try Shell.parse(c[0]).words(a.allocator());
        try std.testing.expectEqual(c[1].len, got.len);
        for (c[1], got) |want, word| try std.testing.expectEqualStrings(want, word);
    }
}

test "uses: references keep their directory and inputs; local actions; docker:// images" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const json =
        \\{"plan":{"planId":"p"},"jobId":"j","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
        \\ "steps":[
        \\  {"type":"action","reference":{"type":"repository","name":"github/codeql-action","ref":"v3","path":"init","repositoryType":"GitHub"},"id":"a","name":"__a","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"languages"},"Value":{"lit":"go"}},{"Key":{"lit":"token"},"Value":{"type":3,"expr":"github.token"}}]}},
        \\  {"type":"action","reference":{"type":"repository","name":"o/r/sub/dir","ref":"main","repositoryType":"GitHub"},"id":"b","name":"__b","condition":"success()"},
        \\  {"type":"action","reference":{"type":"repository","path":"./.github/actions/local","repositoryType":"self"},"id":"c","name":"__c","condition":"success()"},
        \\  {"type":"action","reference":{"type":"repository","name":"o/r","ref":"v1","repositoryType":"GitHub"},"id":"d","name":"__d","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"list"},"Value":{"type":1,"seq":[]}}]}},
        \\  {"type":"action","reference":{"type":"containerRegistry","image":"docker://alpine:3.22"},"id":"e","name":"__e","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"args"},"Value":{"lit":"-c 'echo hi'"}},{"Key":{"lit":"entrypoint"},"Value":{"lit":"sh"}}]}}
        \\ ]}
    ;
    const job = try parse(a.allocator(), json);
    const codeql = job.steps[0].action.uses;
    try std.testing.expectEqualStrings("github", codeql.owner);
    try std.testing.expectEqualStrings("codeql-action", codeql.name);
    try std.testing.expectEqualStrings("init", codeql.path);
    try std.testing.expectEqualStrings("go", codeql.inputs[0].value.lit);
    try std.testing.expectEqualStrings("github.token", codeql.inputs[1].value.expr);
    try std.testing.expectEqualStrings("Run github/codeql-action/init@v3", job.steps[0].name);
    try std.testing.expectEqualStrings("sub/dir", job.steps[1].action.uses.path);
    const local = job.steps[2].action.uses;
    try std.testing.expect(local.local);
    try std.testing.expectEqualStrings(".github/actions/local", local.path);
    try std.testing.expectEqualStrings("Run ./.github/actions/local", job.steps[2].name);
    try std.testing.expect(std.mem.indexOf(u8, job.steps[3].action.unsupported, "inputs must be strings or expressions") != null);
    const docker = job.steps[4].action.docker;
    try std.testing.expectEqualStrings("alpine:3.22", docker.image);
    try std.testing.expectEqualStrings("args", docker.inputs[0].name);
    try std.testing.expectEqualStrings("Run docker://alpine:3.22", job.steps[4].name);
}

test "a step reference of an unknown type says what is supported" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const job = try parse(a.allocator(),
        \\{"plan":{"planId":"p"},"jobId":"j","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
        \\ "steps":[{"type":"action","reference":{"type":"wasm"},"id":"a","name":"__a","condition":"success()"}]}
    );
    try std.testing.expectEqualStrings(
        "unsupported step reference type 'wasm' (supported: script, repository, containerRegistry)",
        job.steps[0].action.unsupported,
    );
}

test "actionsEnvironment: the name, and the url as a token or a plain string" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const head =
        \\{"plan":{"planId":"p"},"jobId":"j","steps":[],
        \\ "resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
    ;
    const expr_url = try parse(arena, head ++
        \\"actionsEnvironment":{"name":"preview","url":{"type":3,"expr":"steps.d.outputs.page"}}}
    );
    try std.testing.expectEqualStrings("preview", expr_url.environment.name);
    try std.testing.expectEqualStrings("steps.d.outputs.page", expr_url.environment.url.?.expr);
    const lit_url = try parse(arena, head ++
        \\"actionsEnvironment":{"name":"prod","url":"https://example.test"}}
    );
    try std.testing.expectEqualStrings("https://example.test", lit_url.environment.url.?.lit);
    const no_url = try parse(arena, head ++
        \\"actionsEnvironment":{"name":"prod"}}
    );
    try std.testing.expect(no_url.environment.url == null);
    const none = try parse(arena, head ++ "\"jobName\":\"x\"}");
    try std.testing.expect(none.environment.url == null and none.environment.name.len == 0);
}

test "allocation failures: the job message" {
    const af = @import("testing/alloc_failures.zig");
    const S = struct {
        fn run(a: Allocator, json: []const u8) !void {
            var arena: af.Scratch = .init(a);
            defer arena.deinit();
            const job = try parse(arena.allocator(), json);
            try std.testing.expectEqualStrings("jobtok", job.job_token);
        }
    };
    // A numeric run_id is formatted: out of memory there once left it empty.
    const run_id =
        \\{"plan":{"planId":"p"},"jobId":"j","steps":[],
        \\ "resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"jobtok"}}}]},
        \\ "contextData":{"github":{"t":2,"d":[{"k":"run_id","v":12345},{"k":"job","v":"build"}]}}}
    ;
    try af.checkOne(S.run, .{run_id});
    try af.checkOne(S.run, .{fixture});
}
