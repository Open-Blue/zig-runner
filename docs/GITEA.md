# Gitea and Forgejo (#520)

zig-runner can serve a Gitea or Forgejo instance instead of GitHub: the same runner, its native
backend, its step cache and its trust rules, for the tasks an instance hands out. This page
is how to set it up and what a job from an instance sees. Linux only, as everywhere else.

Tested live against Gitea 28.3 and Forgejo 16.0 (register, fetch, run, report, cancel), and the
weekly oracle run compares 79 real tasks from both with what Gitea's own workflow model reads
([CI.md](CI.md)).

## Install

Build or download the runner as the [README](../README.md#quick-start) says. It needs no Docker
and no GitHub credentials; the instance's runner token is
the only secret. In `/etc/zig-runner.env` (or the unit's environment):

```sh
RUNNER_PLATFORM=gitea                      # or forgejo
RUNNER_GITEA_URL=https://git.example.com   # the instance's address: http(s)://host[:port], no path
RUNNER_GITEA_REGISTRATION_TOKEN=...        # only until the runner is registered
RUNNER_LABELS=self-hosted,linux,zig        # what workflows name in runs-on
RUNNER_TRUSTED_REFS=refs/heads/main        # see Trust, below
```

Then run `zig-runner` (or the systemd unit in `deploy/`). `GH_TOKEN` and `GH_APP_*` are not used.

## Registration

Get a registration token from the instance: Site administration, Actions, Runners (every
repository), or the same page of an organization, a user or one repository. The runner registers
once, with `RUNNER_GITEA_REGISTRATION_TOKEN`, and keeps the credentials the instance gives it in
`gitea-runner-<RUNNER_NAME_PREFIX>.json` in `RUNNER_STATE_DIR` (`/var/lib/zig-runner` for root, else
the user's state directory), readable by its user alone. After that the token is not needed and can
be removed from the environment. Starting again declares the labels again, so a changed
`RUNNER_LABELS` takes effect on restart. A runner the instance has forgotten stops with the
instance's reason; delete the state file to register a new one. A state file left from another
instance is not used.

### Registering with an access token

With `RUNNER_GITEA_API_TOKEN` and `RUNNER_GITEA_SCOPE` in place of a registration token, a runner with
no saved registration registers itself at its first start (#952), so a new machine needs no visit
to the instance's website:

```sh
RUNNER_GITEA_API_TOKEN=...          # an access token of an owner or admin of the scope
RUNNER_GITEA_SCOPE=repo:acme/app    # or org:<name>, user, admin
```

On Forgejo it creates the runner outright (`POST /api/v1/<scope>/actions/runners`, seen on 16.0). On
Gitea, and on a Forgejo without that call, it makes a registration token and registers with it. The
access token needs the write scope that matches (below) and nothing more. It can manage every
runner of its scope, so take it out of the environment once the runner has registered: the runner
keeps only its own credentials, and does not need it to start again. Left there, a runner the
instance has forgotten registers again at its next start. A `RUNNER_GITEA_REGISTRATION_TOKEN`, when
set, is used instead.

### Making a registration token

`zig-runner token` makes one from the command line, so a new machine needs no visit to the
instance's website (#949). It reads the settings as the runner does, from the environment or
`--env-file`, and uses `RUNNER_GITEA_API_TOKEN`: an access token of an owner or admin of the scope,
which the runner itself sends only to register (above). The token needs the write scope that matches:
`write:repository` for a repository, `write:organization` for an organization, `write:user` for a
user, `write:admin` for the instance.

```sh
# Printed alone on stdout:
sudo zig-runner token --env-file=/etc/zig-runner.env --scope=org:acme
# Or set as RUNNER_GITEA_REGISTRATION_TOKEN in the env file, and not printed:
sudo zig-runner token --env-file=/etc/zig-runner.env --scope=org:acme --write=/etc/zig-runner.env
```

`--scope` is `repo:<owner>/<name>`, `org:<name>`, `user` (the token's own user) or `admin` (the
whole instance). When it is not given, it is `RUNNER_GITEA_SCOPE`'s, or else
`RUNNER_FORGEJO_JOB_PICK`'s.
`--write` changes only that setting's lines, or adds one, and writes the file anew with mode 0600
through a file beside it, renamed over it.

What each forge answers to `/api/v1/<scope>/actions/runners/registration-token`:

| | Makes it on | The other method | Each time |
|---|---|---|---|
| Gitea 28 | `POST` | `GET` is 404 (the path is read as a runner's id) | the same token, until it is reset |
| Forgejo 16 | `GET` | `POST` is 405 | a new token; the ones before still register |

The command asks each forge its own way first and the other way after a 404 or 405, for a version
that moved. Forgejo 16 marks the `GET` deprecated in favour of `POST /api/v1/<scope>/actions/runners`
(`{"name": ...}`), which registers a runner outright and answers its `uuid` and `token`, the
credentials the runner otherwise gets from its own registration. A runner that registers itself uses
it; the command makes a registration token, which works for any runner.

The same by hand, with the instance's own CLI on its host (no access token needed) or with `curl`:

```sh
gitea actions generate-runner-token --scope acme                  # Gitea, as the git user
forgejo forgejo-cli actions generate-runner-token --scope acme    # Forgejo
curl -fsS -X POST -H "Authorization: token $TOKEN" https://git.example.com/api/v1/orgs/acme/actions/runners/registration-token   # Gitea
curl -fsS -H "Authorization: token $TOKEN" https://git.example.com/api/v1/orgs/acme/actions/runners/registration-token           # Forgejo
```

`RUNNER_COUNT` runners share the one registration (act_runner's and forgejo-runner's `capacity`),
each running one task at a time. They take turns to ask: one fetch at a time for the pool, as
forgejo-runner does. A fetch from Forgejo (14 and later) asks for a task for each runner that is
free and past the memory gate (`taskCapacity`), and the tasks beyond the first go to the other
runners waiting, so a burst of jobs starts in one round trip; Gitea answers one task a fetch.
Each fetch from Forgejo carries a request key, as forgejo-runner's does (the
`x-runner-request-key` header). When a fetch gets no answer (a cut connection, a timeout, a refusal)
the next fetch sends the same key, and Forgejo (15 and later) answers it the tasks it had assigned
to the lost one, instead of leaving them assigned to a runner that never saw them until its
zombie-task timeout ends them. Once an answer arrives, the next fetch has a new key. A fresh
start has a new key too. Gitea is sent no key.
`RUNNER_GITEA_FETCH_INTERVAL` and `RUNNER_GITEA_FETCH_INTERVAL_MAX` set how often the pool asks
while there is nothing (2 s, growing to 60 s). The runner stops cleanly on SIGTERM and cancels a job the instance
cancels (the job's `timeout-minutes` too).

### Choosing jobs by memory (Forgejo, #231)

A fetch is handed whatever job the instance picks, so the memory gate can only hold a job the
runner already has. With `RUNNER_FORGEJO_JOB_PICK` (Forgejo 15 and later) a runner looks at the
jobs waiting first, and takes the one it has room for by its handle (`FetchSingleTask`), as
GitHub's scale-set listener does (docs/OPERATIONS.md, "Choosing jobs on Forgejo"):

- The look is Forgejo's API: `GET /api/v1/<scope>/actions/runners/jobs?labels=<RUNNER_LABELS>`,
  where the scope is `repo:<owner>/<name>`, `org:<name>`, `user` or `admin`; then, once each, the
  job's repository (`/repositories/{id}`) and run (`/repos/{owner}/{name}/actions/runs/{id}`), for
  the workflow file and whether it is a fork's pull request.
- The jobs are offered to the gate oldest first, each with what jobs of its name took before. The
  first that fits is taken; one that does not stays waiting on the instance, said once. A lighter
  job may go ahead of it, until it has waited `RUNNER_PRIORITY_AGE_SECS` (60 s): from then the jobs
  behind it must leave it room. With nothing running a job is taken even if it doesn't fit.
- A job another runner took between the look and the take is let go, and the next look finds
  another. A look that fails (a refused token, an older Forgejo) is said once, and the runner
  fetches as without the setting; an instance with no `FetchSingleTask` turns it off for good.
- It needs its own token, `RUNNER_FORGEJO_PEEK_TOKEN`, of a user who owns the scope (the
  repository's owner or an admin of it, an owner of the organization, a site admin for `admin`),
  with `read:repository`, and `read:organization`, `read:user` or `read:admin` for `org:`, `user`
  or `admin`. The runner's own token is not one the API takes. The workflow's directory is not in the run's API
  answer, so jobs are known by `.forgejo/workflows`, `.gitea/workflows` or `.github/workflows`,
  whichever jobs of the name were learned under. A job not from a fork reserves what a trusted job
  of its name took; the trust gate decides at the job's start, as always.

Gitea is refused the setting (its API has no `FetchSingleTask`), as is a scope that isn't one of
the four or a missing token.

#### Several machines picking from one instance

Machines that each pick from the same instance take jobs as idle threads steal work, with no
dispatcher: the take by handle is a claim in Forgejo's database, so of two machines reaching for
one job one gets it and the other looks again. `RUNNER_CLUSTER_PEERS` tells each machine about
the others, so they reach for one job less often and a job tends to go where its caches are warm:

- `RUNNER_CLUSTER_PEERS=kingfisher:12000,cowbird:6000,razorbill` names every machine, the same
  list on each, with the most memory one job could have there (MB: its memory less
  `RUNNER_MIN_MEM_AVAILABLE_MB`; no size for any job). `RUNNER_CLUSTER_NAME` is this machine's
  name in it (`RUNNER_NAME_PREFIX` when not set). It needs `RUNNER_FORGEJO_JOB_PICK`.
- Each machine offers the jobs to the gate in its own order, by a hash of the job and its name, so
  two machines with room usually take different jobs. A job that has waited
  `RUNNER_PRIORITY_AGE_SECS` comes first everywhere, oldest first.
- A job none of whose name has run on this machine (the gate has learned nothing of it) is left
  `RUNNER_CLUSTER_COLD_DELAY` seconds (10; at most `RUNNER_PRIORITY_AGE_SECS`; 0 for none) for a
  machine where it has run, whose step cache, volumes and layers are likely warm. The delay is
  counted from when this machine first saw the job waiting, and is a cost when no warm machine is
  awake.
- Of the machines big enough for a job held past `RUNNER_PRIORITY_AGE_SECS`, one keeps room for it
  (the same hash, worked out alike on each), and the others go on taking lighter jobs. If that one
  is asleep or gone, every machine keeps room from twice the age.
- With no job waiting, a machine looks again after a short wait (the poll's, with jitter) rather
  than fetching: a fetch takes whatever the instance gives it, so a job made between the look and
  the fetch would pass by the order, the delay and the room kept. A new job may start up to that
  wait later than it would without `RUNNER_CLUSTER_PEERS`.
- The log's `picked job` line says `warm=1` or `warm=0` and how long the job had been seen
  waiting (`seen_ms`), and `was taken by another runner before this one` counts the races.

A job's steps reach the instance, if it is on the host's loopback, LAN or tailnet, through an
address the runner opens for them (`gitea/reach.zig`), so `github.server_url` works from a step.

## Labels

`RUNNER_LABELS` is a comma-separated list; the instance matches a job's `runs-on` against it, and
sends the runner only jobs whose labels it all has. Write plain names (`self-hosted,linux,zig`,
`ubuntu-latest`). A label with a scheme, as act_runner's `ubuntu-latest:docker://node:20`, is passed
to the instance as written, and the runner does not read the part after the name: a job runs on the runner's
backend (the native rootfs, or `container:` when the workflow names one). Name a label for what a
job needs (`zig`, `arm64`), and keep `prod`-style labels for runners with trust rules.

A job without `container:` runs on the Ubuntu its `runs-on` names: `ubuntu-latest` and
`ubuntu-26.04` are 26.04, `ubuntu-24.04` and any other label 24.04
([OPERATIONS.md](OPERATIONS.md#which-ubuntu-a-job-runs-on)).

## Trust

A workflow can be changed by a pull request, so the trust rules of
[OPERATIONS.md](OPERATIONS.md#environments) apply to instance jobs as to GitHub's:
`RUNNER_TRUSTED_REFS` and `RUNNER_TRUSTED_EVENTS` (default `push,workflow_dispatch`) say which jobs
run, and an untrusted job fails before a step runs, with the reason in its log. The instance does
not send GitHub's `workflow_ref`, so the runner builds it from the ref the run is for, which is the
ref the instance read the workflow at. Unset `RUNNER_TRUSTED_REFS` trusts nothing. A runner of a
public repository should trust only `refs/heads/main` and its tags: `pull_request` runs are then
refused, and nothing a fork sends reaches the runner's caches or secrets.

**Reusable workflows.** The instance sends a reusable workflow's jobs (`jobs.<id>.uses:`) with
`github.event_name` rewritten to `workflow_call`, whatever started the run. From Gitea 28
(go-gitea/gitea#39452) it also sends the event it replaced, as
`gitea_workflow_call.original_event_name`, and the runner judges the job by that event, with the
run's ref and its workflow ref as for any job: a push to `main` that calls a reusable workflow
runs its jobs, and a pull request (a fork's included) that calls one is still a `pull_request`,
refused unless pull requests are trusted (and `RUNNER_REFUSE_FORKS` reads its head from the event as
for any pull request). The step's `github.event_name` and `GITHUB_EVENT_NAME` are still the
instance's `workflow_call`; only the trust decision reads the caller's event.

An older instance does not say which event started the caller, and the runner refuses such a job
with a message that says so. Upgrading the instance fixes it. Adding `workflow_call` to
`RUNNER_TRUSTED_EVENTS` also runs them, but then every reusable workflow's jobs run on the trusted
refs whatever event started them: with `RUNNER_TRUSTED_REFS` only `refs/heads/main` and tags, a
pull request's (on `refs/pull/N/merge`) is still refused by its ref; with pull request refs trusted,
a fork's pull request that calls a reusable workflow would run here. Do that only where pull
requests may run anyway.

## Where actions come from

A step's `uses:` is read as Gitea's workflow model reads it (`model.ParseActionUses`):

| `uses:` | fetched from |
|---|---|
| `owner/repo[/path]@ref` | the instance's default actions URL, which the task carries as `gitea_default_actions_url` (`https://github.com` on a default Gitea, `https://data.forgejo.org` on Forgejo; the instance's own address when it is configured `self`) |
| `self:owner/repo[/path]@ref` | the instance the job runs on, with the task's `GITHUB_TOKEN` secret (what the instance sends as the task's token; the `gitea_runtime_token` is for its artifact and cache services, and git refuses it) |
| `https://host/owner/repo[/path]@ref` | that host, anonymously; the instance's own address is the instance |
| `$/path` | the workflow's own repository at the job's commit (no `@ref`, no `..`), with the same token |
| `./path` | the workspace, as on GitHub |

`actions/checkout` in a `container:` job whose image has no git downloads the instance's archive of
the job's commit (`GET /api/v1/repos/{owner}/{repo}/archive/{sha}.tar.gz`, the same on Gitea and
Forgejo) with the task's token as `Bearer`, and extracts it with the image's `tar`
([native-backend.md](native-backend.md), "Images with no git"). A download that fails fails the
step with a `##[error]` line that names the URL and the HTTP status, never the token.

`ssh://` and credentials in the URL (`https://token@host/...`) are refused, with the reason in the step's log. A composite action's own
`uses: owner/repo@ref` steps come from the default actions URL too. `actions/checkout@v4` stays the built-in checkout; `self:actions/checkout` is the instance's action of that name.
GitHub jobs are not changed by any of this.

## Environment variables

Every step of a job gets GitHub's variables from the task's `github` context (`GITHUB_REPOSITORY`,
`GITHUB_SHA`, `GITHUB_SERVER_URL` and the rest of `Evaluator.defaultEnv`), `CI`, `GITHUB_ACTIONS`
and `RUNNER_*`, as a GitHub job does. What the two instances' own runners add, and what this runner
does, taken from `gitea/act_runner` (`internal/app/run/runner.go`, `gitea/act` `run_context.go`)
and `forgejo/runner` (`internal/app/run/runner.go`, `act/runner/run_context.go`):

| Variable | act_runner (Gitea) | forgejo-runner | zig-runner |
|---|---|---|---|
| `GITHUB_*` from the context, `CI`, `GITHUB_ACTIONS` | yes | yes | yes |
| `GITHUB_SERVER_URL` | the instance, no trailing slash | the same | the same: the task's `server_url` is trimmed, `github.server_url` too |
| `GITHUB_API_URL` | instance + `/api/v1` | the same | the task's `api_url` (the same value) |
| `GITHUB_GRAPHQL_URL` | empty | not set | empty |
| `GITEA_ACTIONS` | `true` | not set | `true` on Gitea |
| `GITEA_ACTIONS_RUNNER_VERSION` | the runner's version | not set | this runner's version, on Gitea |
| `GITEA_RUN_ID` | the context's `run_id` | not set | the same, on Gitea |
| `GITEA_ACTIONS_CAPABILITIES` | the `Declare` header, when there is one | not set | not set |
| `FORGEJO_ACTIONS` | not set | `true` | `true` on Forgejo |
| `FORGEJO_ACTIONS_RUNNER_VERSION` | not set | the runner's version | this runner's version, on Forgejo |
| `FORGEJO_<X>` for `<X>` in `WORKFLOW RUN_ATTEMPT RUN_ID RUN_NUMBER ACTOR REPOSITORY EVENT_NAME EVENT_PATH WORKSPACE SHA REF REF_NAME REF_TYPE JOB REPOSITORY_OWNER RETENTION_DAYS BASE_REF HEAD_REF SERVER_URL API_URL WORKFLOW_REF` | not set | the same value as `GITHUB_<X>` | the same, on Forgejo |
| `FORGEJO_ACTION`, `_ACTION_PATH`, `_ACTION_REPOSITORY`, `_ACTION_REF` | not set | twins of `GITHUB_ACTION*` | the same, on Forgejo, wherever the `GITHUB_` one is set (`run:` steps, action steps, Docker actions) |
| `GITHUB_TOKEN`, `FORGEJO_TOKEN` in the environment | not set | both, the job's token | not set: a step gets the token only where the workflow passes `${{ secrets.GITHUB_TOKEN }}`, as on GitHub (a difference on purpose for `GITHUB_TOKEN` itself: it is not in an action's environment. An action step does get `ACTIONS_RUNTIME_TOKEN`, in the next row, as act_runner gives it, and on Gitea that token also authenticates API requests while the task runs; see "Artifacts and the cache") |
| `ACTIONS_RUNTIME_URL`, `ACTIONS_RUNTIME_TOKEN`, `ACTIONS_RESULTS_URL` | the instance's artifact service, the task's runtime token | the same | set for the steps that run an action (not for `run:` steps, as on GitHub): `ACTIONS_RUNTIME_URL` is the instance's `/api/actions_pipeline/`, `ACTIONS_RESULTS_URL` the instance, `ACTIONS_RUNTIME_TOKEN` the task's runtime token, which the log masks |
| `ACTIONS_CACHE_URL`, `ACTIONS_CACHE_MODE` | the runner's cache proxy | the same | `ACTIONS_CACHE_URL` is the runner's own cache service, for the steps that run an action; `ACTIONS_CACHE_MODE` is not set (see "Artifacts and the cache") |
| `ACTIONS_ID_TOKEN_REQUEST_URL`, `_TOKEN` | from the task's context, when it has them | from `forgejo_actions_id_token_request_*`, empty without them | the same, on every step, when the task has them (Forgejo 15 and later, for a job with `enable-openid-connect: true`, never a fork's pull request); not set without them. The token is masked; the URL moves with the instance's address when that is the host's loopback (see "Reaching the instance from a job") |
| `ImageOS` | set by act | set by act | what the job's image is, as GitHub writes it: `ubuntu24` or `ubuntu26` in the default images, not set in an image that is not Ubuntu nor, as on GitHub, in a `container:` job. `runs-on: ubuntu-22.04` does not make it 22: such a job gets 24.04 ("Labels") |
| `JAVA_HOME`, `JAVA_HOME_17_X64` | the job image's own | the job image's own | the default image's JDK, as on GitHub; not set in an image without it nor in a `container:` job |
| `ACT`, `ACT_SKIP_CHECKOUT`, `JOB_CONTAINER_NAME` | set by act | set by act | not set: they name the runner's implementation |
| `RUNNER_PERFLOG`, `RUNNER_TRACKING_ID` | `/dev/null` and empty, unless the runner's own environment sets them (`gitea/act`'s `withGithubEnv`) | the same | `/dev/null` and empty (set, with no value), on Gitea and Forgejo |

The runner's own variables (`RUNNER_OS`, `RUNNER_ARCH`, `RUNNER_TEMP`, `RUNNER_TOOL_CACHE`, `RUNNER_NAME`...)
are GitHub's, set the same on every platform. The first rows are tested over a Gitea-style and a
Forgejo-style job (`Evaluator.zig`, "a Gitea or Forgejo job's steps see what act_runner and
forgejo-runner set besides GitHub's"), the `FORGEJO_ACTION*` twins in `steps/scripts.zig`, and the
trailing slash in `gitea/job.zig`. The live jobs ([CI.md](CI.md)) check them on a real Forgejo, in a
composite action's step.

### The workspace and other empty context keys

The instance sends the `github` context's runner-side keys empty: `"workspace": ""`, and
`event_path` the same. The runner takes an empty value as a missing one and fills it as for a
GitHub job (`steps.lacksValue`): `github.workspace` is the job's workspace
(`/home/runner/work/<repo>/<repo>`, `/__w/<repo>/<repo>` in a `container:` job), `github.event_path`
is `GITHUB_EVENT_PATH`, and an empty `github.job` or `github.token` is the job's key and its
`GITHUB_TOKEN`. A workflow that builds paths from it (chi's `GOPATH: ${{ github.workspace }}` and
its checkout `path: ${{ env.GOPATH }}/src/github.com/${{ github.repository }}`) gets absolute
paths inside the workspace, which the built-in checkout takes as actions/checkout does; a `path:`
outside the workspace is still refused. The `runner` context and the `RUNNER_*` variables are the
runner's own, never the instance's.

## Services

A job's `services:` run as they do for a GitHub job (the runner runs them in sandboxes of their
own, reachable from the steps by name and on `localhost` at the published ports, with
`options: --health-cmd ...` health checks, and stopped with the job). The workflow is read as
Gitea's model reads it: a service is an image, or a mapping with `image`, `env`, `ports`,
`volumes`, `options` and `credentials`, and Gitea's own `cmd`.

- `cmd: [a, b]` starts the image's entrypoint with these arguments in place of the image's default
  command (Docker's `create IMAGE COMMAND`). Each element may be an expression.
- `volumes` and `options` are carried out or refused, as for a GitHub job
  ([native-backend.md](native-backend.md), "P6: services").
- A `container:` job with `services:` is the same job as on GitHub.

Tested end to end on the native backend (`native/services.zig`, "native services from a Gitea
task"): a task's YAML goes through `gitea/job.zig`, the services start from a fixture image with the
task's own `cmd`, the step reaches one by name and by `localhost:<published port>`, and it is gone
with the job. Services from real postgres and redis images run in the existing
`ZIG_RUNNER_SERVICE_IMAGES` test.

## Reaching the instance from a job

A job's network reaches the instance's address and port, and nothing else of the host's
(`native/nft.zig`). That holds for an instance on the host's loopback (the runner forwards it, so the
job's `github.server_url` works), on another machine, on the host's own address when it listens
there, and for an instance in a Docker container with a published port (`-p HOST_ADDRESS:3000:3000`),
dialled at the host's address. Docker's NAT rewrites that destination to the container before a
packet reaches the job's rule, and the rule matches what the job dialled (`ct original`, #602 and
#603), so the published port works; the live jobs ([CI.md](CI.md)) run the instance that way. An
instance on the loopback also cannot hand a job URLs made from its `ROOT_URL` (artifact uploads, for
one): the job's `127.0.0.1` is its own. Give `ROOT_URL` the address the host has on its network.

The variables that differ from run to run (`GITHUB_SHA`, `GITHUB_RUN_ID`...) are kept out of the step
cache's keys, under the forge's names for them too (`GITEA_RUN_ID`, `FORGEJO_SHA`...). A step whose
script names one runs every time and has its value; any other finds `zig-runner-withheld` in it, since
it may be replayed in a later run.

## Artifacts and the cache

**Artifacts** go through the instance, as with its own runner: an action that uploads or downloads one
talks to the instance's artifact service with `ACTIONS_RESULTS_URL` and `ACTIONS_RUNTIME_TOKEN`
(artifacts v4, a Twirp service) or `ACTIONS_RUNTIME_URL` (v3, the pipelines API), which every
action step gets. The runner serves nothing of its own. The instance's addresses are the ones the job
reaches it by (the runner makes a loopback or LAN instance reachable from the job's network;
`gitea/reach.zig`), and the runtime token is masked in the log.

**What the runtime token can do.** Every step that runs an action (`uses:`, not `run:`) gets
`ACTIONS_RUNTIME_TOKEN`, as act_runner and forgejo-runner give it (act_runner `internal/app/run/runner.go`
lines 528-538, v6.0.1 at commit `ff4f626`; forgejo-runner `internal/app/run/runner.go` lines 306-310, commit `dcd6b48`),
so a third-party action has it, and it is not limited to the artifact service:

- **Gitea** (go-gitea/gitea `main`, commit `47f6278`, 2026-11-20; latest release v28.4.0): the
  `gitea_runtime_token` is a JWT made by `CreateAuthorizationToken` (`services/actions/auth.go`
  lines 43-61, scope `Actions.Results:<run>:<job>`), and `services/auth/oauth2.go` `userFromToken`
  (lines 110-118) accepts it as a bearer token for the API: it decodes it with `TokenToTaskID`, and
  while the task's status is running (`CheckTaskIsRunning`, line 61) the request is made by Gitea's
  actions user for that task (`NewActionsUserWithTaskID`). That user is the one the job's own
  `GITHUB_TOKEN` is, so the token reaches what that task's token reaches in the API, not only the artifact services. It is valid
  for one hour plus the instance's endless-task timeout (`auth.go` line 66: `ExpiresAt` is
  `1h + setting.Actions.EndlessTaskTimeout`) and stops working when the task ends. It is a Bearer
  token: sent as HTTP Basic, which is how git sends its token, the instance does not take it, which is why git
  uses the `GITHUB_TOKEN` secret and not this token.
- **Forgejo** (`forgejo/forgejo` branch `forgejo`, commit `1a13355`, release v17.0.2): the same in
  effect, with differences. The runtime token is a JWT of 24 hours (`services/actions/auth.go`
  line 85), and a separate method, `ActionRuntimeToken` (`services/auth/method/action_runtime_token.go`
  lines 22-39), accepts it, from the form or an Authorization Bearer, while the task is running, as the actions user
  of that task; it is on the API's auth group (`routers/api/shared/middleware.go` line 57) and the
  web and git groups (`routers/web/web.go` lines 129 and 184). Neither takes it as HTTP Basic, so git still uses the `GITHUB_TOKEN` secret.
  Forgejo's task context carries the token under two keys, `gitea_runtime_token` (marked "Can be
  removed after Forgejo 19") and `forgejo_runtime_token`, set one after the other in
  `services/actions/task.go` lines 195-196.

zig-runner keeps act_runner's behaviour: the action steps get the token. Where that matters, run only
actions you trust on the instance. On Gitea one that you do not trust holds, while the job runs, what the
job's own token can do through the API. (`GITHUB_TOKEN` itself is not put in an action's environment;
an action that needs it gets it as the workflow passes it, `${{ secrets.GITHUB_TOKEN }}`.)

zig-runner reads `forgejo_runtime_token` first, then `gitea_runtime_token`, so it keeps working when
Forgejo drops the second. If the instance sends neither (an older Gitea), the runtime token is the job's token,
as act_runner does it: the `GITEA_TOKEN` secret (or `FORGEJO_TOKEN`), else `GITHUB_TOKEN`, else the
context's `token`. The task's log says which key or secret it used ("the runtime token is ..."), never the value, which is masked
all the same.

GitHub's own `actions/upload-artifact@v4` and `download-artifact@v4` refuse to run when
`GITHUB_SERVER_URL` is not github.com ("not currently supported on GHES"), on Gitea and Forgejo as on
any server that is not GitHub's. Use `forgejo/upload-artifact@v4` and `forgejo/download-artifact@v4`
(`uses: https://code.forgejo.org/forgejo/upload-artifact@v4`, which Gitea's service takes too) or
`actions/upload-artifact@v3` where the instance still serves v3. The live jobs
([CI.md](CI.md)) upload and download one with the first, on a real Gitea and a real Forgejo.

**`actions/cache` is served by the runner** (`runner/src/gitea/cache.zig`), as act_runner and
forgejo-runner each serve it: the instance has no cache service of its own. A native job that has a
runtime token gets `ACTIONS_CACHE_URL`, the runner's cache server: on a root runner it listens on the
bridge's address (`RUNNER_NATIVE_SUBNET`'s gateway), at a port the kernel picks when the first job
needs it, and the jobs' firewall rules open that port and nothing else of the host's; rootless, on the
loopback. It speaks the cache API `@actions/cache` calls v1 (`_apis/artifactcache/`), which is the only
one the toolkit uses off github.com: its `isGhes()` is true for any other `GITHUB_SERVER_URL`, and
then it never picks Twirp's v2. So actions/cache@v4 and @v3, their `restore` and `save` actions, and
the setup-* actions' built-in caching all save and restore across runs. The live jobs check it with
v4.3.0 and v3.4.3 ([CI.md](CI.md)).

- **Who may use it.** A job is known by its `ACTIONS_RUNTIME_TOKEN` (the token the toolkit sends),
  from when the task starts to when it ends; any other request is refused. An archive is downloaded
  from a ticket the lookup made, good while the job runs, since the toolkit sends no token there.
- **Scopes.** Entries are kept per repository and per trust scope, as the cache volumes are
  ([OPERATIONS.md](OPERATIONS.md#cache-volumes-and-trust)): a job the runner vouches for whose code
  is the repository's own is in the `repo` scope; a fork's pull request, or any job of a runner that
  vouches for none, is `untrusted`. A job reads and writes its own scope only, so nothing a fork
  saves is ever restored by the repository's own jobs, and a fork restores nothing they saved (on
  GitHub a fork's pull request may read its base branch's entries; here it may not).
- **Branches.** Within a scope an entry belongs to the ref that saved it (`github.ref`). A restore
  looks in the job's ref, then the pull request's base branch, then the default branch, as GitHub
  does: in each, the key exactly, then each key in order as a prefix, the newest entry first. An
  entry is written once; a second save of the same key and version on its ref is refused ("another
  job may be creating this cache"), as GitHub refuses it.
- **Storage and eviction.** Entries are cache volumes in the native store
  (`volumes/<owner>/<repository>/<scope>/actions-cache/<entry>`), evicted with the others, least
  recently used first (a restore counts as a use), past `RUNNER_NATIVE_VOLUMES_MAX_MB` or under the
  disk's floor. One entry may be at most 10 GB, as on GitHub, or the volumes' cap when that is less.
  Entries outlive the runner's restarts; the address changes with them (the port is new), which only
  means that a step whose environment names it misses the step cache once.

## github.com's API

A job's token is the instance's: `${{ secrets.GITHUB_TOKEN }}` and `${{ github.token }}` are what
the instance sends with the task, and github.com refuses them. A step that sends that token to
api.github.com fails with `HTTP 401: Bad credentials`, whatever the runner. The common cases:

- `gh attestation verify` of a tool the workflow downloads from a github.com release. The
  compatibility sweep's anyhow (`Documentation`, `Outdated`) and podinfo (`test`, the Flux Schema
  CLI step) fail this way ([COMPAT-SWEEP.md](COMPAT-SWEEP.md)).
- `gh release download`, `gh api` and actions that read github.com's API with `github.token` (a
  setup action's version lookup, for example), when they are given the job's token.

This is a difference of the instance, not of zig-runner, and no runner setting changes it.

- **On GitHub's side,** make a fine-grained token with "Public repositories (read-only)" access
  and no permissions. Public data needs nothing more, and `gh attestation verify` reads public
  attestations.
- **On the instance,** keep that token as a repository or organisation secret, for example
  `GH_COM_TOKEN`.
- **In the workflow,** pass that secret to the steps that call github.com, in place of the job's
  token:

```yaml
- run: gh attestation verify "$file" --owner fluxcd
  env:
    GH_TOKEN: ${{ secrets.GH_COM_TOKEN }}
```

A step that only downloads a release over HTTPS (`curl -L https://github.com/...`) needs no token,
and is subject to github.com's limit for anonymous requests.
