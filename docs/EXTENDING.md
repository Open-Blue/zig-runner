# Extending zig-runner

How to add to the runner at the four places it was built to grow. Each guide covers how the code
around the seam works, the files to change, the tests to add and where, and a worked example you
can follow. The examples are features the runner does not have yet, so each could be your first
pull request.

1. [A Docker API endpoint](#1-a-docker-api-endpoint)
2. [A `container:` or service option](#2-a-container-or-service-option)
3. [A Dockerfile instruction or flag](#3-a-dockerfile-instruction-or-flag)
4. [A workflow command or an expression function](#4-a-workflow-command-or-an-expression-function)

Read [RUNNER-LOGIC.md](RUNNER-LOGIC.md) first for the map, and
[TRACE-A-JOB.md](TRACE-A-JOB.md) to see one job go through the code. Paths are under
`runner/src/` unless they say otherwise. [CONTRIBUTING.md](../CONTRIBUTING.md) covers set-up,
hooks and branches; [STYLE.md](STYLE.md) covers how the code is written.

## The rules every change follows

These come from bugs the runner has had. Hooks and CI check some of them and review checks the
rest; either way it is cheaper to know them before you start.

- **Refuse, never ignore.** When a job asks for something the runner does not do, the job fails
  in "Set up job" and the reason names what it asked for. A job that silently lost an option
  would run differently from its workflow, and nobody would know why. Docker API requests the
  runner does not serve get a 501 that names them.
- **A cancel is never a failure.** `error.Canceled` (the task's cancel) is passed on, never
  caught and turned into an error message. GitHub's cancel ends the job cancelled. Nothing you
  write may log "Canceled" as an error or warning, report it to GitHub or Gitea as a failure, or
  count it as a failed write. In tests, `JobLog.noCancelSaid` panics on a log line that does. If
  your code waits on something, make sure a cancel ends the wait. If it adds a phase to a native
  job (`native/phases.zig`), the cancel-point sweep in `native/Backend.zig` fails until the phase
  is swept or listed.
- **The step cache never replays wrongly.** Anything that changes what a step sees must either
  be part of the step's key or keep the step from being stored. When unsure, keep it out of the
  store: the price is a cache miss, never a wrong result
  ([native-backend.md, P2](native-backend.md#p2-the-layer-store-cache-replay-and-gc)).
- **No clock-bound tests.** A wait in a test is bounded by what the code guarantees (a count of
  passes, a deadline the code sets), never by a wall-clock allowance, which a machine at load 30
  runs out. See CONTRIBUTING.md, "Set-up".
- **Assert only your own bugs.** Releases keep assertions on, and a failed one takes down every
  job in the process. Input from a workflow, a registry, a client or the network is validated
  and returned as an error (STYLE.md, "Assertions").
- **ZLint, and its suppressed-errors baseline.** The pre-push hook runs ZLint
  (`.github/scripts/lint/zlint.sh`, rules in `runner/zlint.json`) and then checks every `catch {}` and
  `catch unreachable` against `.github/scripts/lint/zlint-suppressed.baseline`. A new one fails. Fix
  it, or, if it is meant (best-effort cleanup, say), add it with
  `.github/scripts/lint/zlint.sh suppressed-errors --update` and say why in the pull request. A
  `catch {}` that swallows `error.Canceled` is the bug this check was made for.
- **The unsafe-constructs ratchet** (`.github/scripts/lint/unsafe-ratchet.sh`) runs on every push.
  Read its output if it fails.
- **A changelog entry.** Every pull request adds one, made with changie so the file names don't
  collide:

  ```sh
  changie new --interactive=false --component "Jobs and steps" --kind Added \
    --body "What changed, for someone running the runner"
  ```

  It lands in `.changes/unreleased/`. A new feature is `Added`. CONTRIBUTING.md, "Versioning",
  says which kind bumps what.
- **The docs move with the code.** Each guide below lists the documents that describe what the
  runner supports. A new feature is not finished until they say so.

To run a subset of the tests while you work, `ZIG_TEST_FILTER="docker api"
.github/scripts/test/zig-test.sh` runs the tests whose names contain the filter, the way CI runs them.
Native tests need user namespaces, and some need root (`ZIG_TEST_NATIVE_AS_ROOT=1`, in a
privileged container, as CONTRIBUTING.md says).

## 1. A Docker API endpoint

With `RUNNER_NATIVE_DOCKER_API=true`, each job gets a socket at `/var/run/docker.sock`, and the
runner answers the Docker CLI on it (`native/docker_api.zig`). Which endpoints come next, and in
what order, is planned in [docker-api.md](docker-api.md). Read its "Trust" section before you
add an endpoint that builds or starts anything.

### How a request is served

`Backend.startDockerApi` starts one `docker_api.Server` per job, with the job's id, its scratch
directory and a `Builder` for `POST /build` (`api_build.Builds`). Each connection is a thread:

```mermaid
flowchart LR
    A["acceptLoop<br/>at most 8<br/>connections"] --> C["connection,<br/>serve"]
    C --> H["read the head<br/>deadlines,<br/>parseHead"]
    H -->|"malformed"| E4(["400, closed"])
    H --> T{"admit<br/>token bucket"}
    T -->|"over budget"| E9(["429 once,<br/>closed"])
    T --> R["route<br/>version prefix<br/>stripped"]
    R --> Ans(["reply"])
    R -->|"POST /build"| SB(["serveBuild<br/>streams progress"])
```

`route` takes the method and target and returns an `Answer` (status, body, content type). What it
serves is one table, `endpoints`: each entry a method, a path with at most one parameter (`{name}`,
an image's name, `/`s and all, or `{id}`, a container's, one segment), a `Route`, and the docker
commands it serves. It works through a fixed order:

1. Strip and check an optional `/v1.NN` prefix (`versionPrefix`). A version outside 1.24 to 1.52
   gets Docker's own 400 wording.
2. `match` finds the first entry of `endpoints` with the request's method and path, and a `switch`
   on its `Route` answers it. `/_ping`, `/version` and `/info` are the only answers with
   `plain = true`. `POST /build` returns `.build`, and `serve` hands the connection to
   `serveBuild`, which reads the body and streams Docker's JSON progress; attach, wait, logs,
   create and pull return a `handoff` the same way. BuildKit's `POST /grpc` and `POST /session`
   return a handoff too, and `serveUpgrade` answers `101 Switching Protocols` and hands the
   connection to `buildkit.serveGrpc` or `buildkit.serveSession` (HTTP/2 and gRPC). An RPC
   `buildkit.dispatch` does not know gets gRPC `Unimplemented`, naming it. `POST /build?version=2`
   gets a 501 with `buildkit_hint`. Before the `switch`, `standIn` answers for buildx's
   `docker-container` builder on the entries it shares with the job's own images and containers
   (its `moby/buildkit` pull and that image's inspect, its GPU probe, its `buildx_buildkit_*`
   container); an action of the builder's it does not serve is a 501 with
   `builder_container_hint`.
3. Everything else: `501 {"message":"not supported by zig-runner yet: <METHOD> <path>"}`. The
   method and path pass through `cleanText` first, so a client cannot put arbitrary bytes into
   the JSON or the log. `serve` counts the answer as `Stats.unsupported`.

### What an endpoint must respect

- **The step cache.** Any answer without `plain = true` counts as `Stats.beyond`, and a step that
  made such a request is not stored (`Backend.execScript` compares `apiBeyond` before and after
  the exec). Your endpoint gets this for free. Set `plain` only on an answer that is the same for
  every step of every job.
- **No new privilege.** The API never hands a step anything a step could not already have. A
  container it starts must be a sandbox like a step's, through `sandbox.zig`; an image it pulls
  must go through `images.zig` and `oci/`. Keep `docker_api.zig` thin: parse, check, call one of
  the parts the rest of the native backend uses, write Docker's answer.
- **Per job, never shared.** What a job makes through the API (tags, images) lives in its own
  `docker_images.Index` and goes with the job. Layers are shared through the store, keyed with
  the trust scope, as every layer is.
- **Trust.** The API is opt-in per pool (`RUNNER_NATIVE_DOCKER_API`), and a job whose cache scope
  is `untrusted` (one the runner does not vouch for, or a fork's pull request) gets it only with
  `RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true` (`Backend.base`, `untrusted_api_why`). A stage that
  adds reach should say in its pull request whether that switch is still enough.
- **Threads.** A request runs on a connection thread. The `Backend` belongs to the job thread. A
  build may use it only while the job thread waits on the step's sandbox, which
  `api_build.Builds` brackets with `open` and `close`. A new endpoint that needs the `Backend`
  follows the same pattern; read the top of `api_build.zig` first.
- **Bounded.** Every read has a deadline and every index has a cap (`Limits`,
  `docker_images.max_images`). A client that floods the server costs the runner little.
- **Secrets.** Build arguments and registry credentials never reach a log or an error message.

### Worked example: `docker history`

`docker history <image>` sends `GET /images/{name}/history`. No entry of `endpoints` matches it,
so today it gets the 501. To serve it:

1. Add `.image_history` to `Route`, and an entry to `endpoints`:
   `.{ .method = "GET", .path = "/images/{name}/history", .route = .image_history, .serves =
   "docker history" }`. The compiler then asks for its case in `route`'s `switch`: look the image
   up with `s.images.inspect` as `.image_inspect` does, and map its errors with `imageFailure`, so
   an unknown name is Docker's 404 `No such image: <name>`.
2. Next to `imageInspectJson`, write `imageHistoryJson`: one entry per layer in
   `img.lowers`, newest first, in the shape the CLI reads (Docker's API reference lists `Id`,
   `Created`, `CreatedBy`, `Tags`, `Size` and `Comment`). Record a real CLI's traffic (below)
   rather than trusting memory for the exact fields. The runner does not record what made each
   layer, so say less rather than invent: leave `CreatedBy` empty.
3. Add its row to [docker-api.md, "What is served"](docker-api.md#what-is-served), the one
   document that lists the endpoints (the others link to it). The "Set up job" note
   (`Backend.startDockerApi`) lists the table's `serves` by itself (`served_commands`).

### Tests

At the bottom of `native/docker_api.zig`:

- **A request shaped like the CLI's.** `Fixture.start(test_cfg)` starts a server on a temporary
  socket. `call`, `get`, `ask` and `expectMessage` send raw HTTP and read the answer. Follow
  "docker api: image inspect, tag, list and rmi over the job's images", which builds an index
  with `testImage`. Test the 404, a version prefix (`/v1.41/images/x/history`), and that the
  request counts as beyond (as "every image request is beyond ping, version and info" does).
- **A real CLI's traffic, replayed.** `captures` embeds request and response pairs from
  `native/testdata/docker_api/` (`NN-name.req`, `NN-name.resp`), recorded from docker CLI 29.9.3,
  with the session in `cli-transcript.txt`. To record a new one, run the test "docker api: serve
  for a real CLI" with `ZIG_TEST_DOCKER_API_SERVE=<socket>`, point a real `docker` at it
  (`DOCKER_HOST=unix://<socket>`) through a proxy that writes down both directions, and add the
  files to `captures`. (Which proxy recorded the existing ones is not in the repository.) The
  replay compares the answers by shape (`sameShape`), so a machine's own values do not break it.
- **The 501 test.** "docker api: every other endpoint is 501 naming the method and the path"
  lists endpoints that must stay 501. If you serve one of them, move it out of that test. "docker
  api: the router serves exactly the endpoints of its table" sends a request of every entry and
  fails if one is answered as not served, or is shadowed by an earlier entry.
- **A step that uses it**, in `native/Backend.zig` (the tests named `native docker api: ...`,
  which need user namespaces), when the endpoint touches the job: what the step sees, and that
  the step is not stored.

## 2. A `container:` or service option

A job's `container:` comes with `options:`, the flags GitHub's runner passes to `docker create`.
A native job carries out, or knowingly accepts, only some of them. The table is in
[native-backend.md, "Job container options"](native-backend.md#job-container-options).

### Where an option goes

An option passes through three places, each run at a different time:

1. **Parsed** by `native/container_options.zig` `parse`, into an `Options` struct. A flag that
   takes a value is listed in `valued` (long and short forms; `flagOf` reads `--x v`, `--x=v`,
   `-xv`, `-x=v`). A flag not listed, a stray word, an empty value, or a value Docker would
   refuse is refused through `refuse`, which writes the reason into `why`.
2. **Decided before the job**, by `Backend.unsupported`, which calls
   `container_options.unsupportedWith`. That function parses the options in a fixed 8 KiB scratch
   buffer, and any refusal fails the job in "Set up job" (`failNotNative`): "this job cannot run
   natively: the job container's option `--x` ...". An `options:` (or `ports:`, `volumes:`)
   given by an expression cannot be decided this early: `steps/set_up.zig` `evaluateContainer`
   evaluates it as the job starts and asks `Backend.containerUnsupported` again of the literal
   container it gave, failing the job in "Set up job" with the same reason.
3. **Applied** while the job's base is made: `Backend.base` calls `readContainerOptions`, which
   parses again and carries each option out. `--env` and `--user` reach the base's environment
   and user (`baseEnv`, `prepareRootfs`). Cgroup limits go through `limitMemory`, `limitCpu`,
   `limitPids` and `limitSwap`. What the sandbox must do goes through `setUpSandboxOptions` into
   `sandbox.Spec.container_opts` (`hostname`, `shm_size`, `tmpfs`), and the step's helper
   applies it in `sandbox.zig`: `runStep` sets the hostname and mounts the tmpfs, `stepInit`
   sizes `/dev/shm`. A last note in "Set up job" lists what was applied.

The step cache: `setUpSandboxOptions` also builds `opts_key`, a text of every option that changes
what a step sees. It becomes `Below.container_opts`, part of the digest under every base
(`belowKey`). A job without such options hashes an empty string, which is left out, so existing
keys stay the same. An option that changes a step's environment, filesystem or limits that a
step can observe belongs in `opts_key`.

**Services use the same parser.** A service's `options:` are read by `parseFor` with
`.{ .service = name }`, which carries out what a service's own sandbox can do and refuses what
would be the job's (`--add-host`, the resource limits in `job_limits`). `health.healthFor` reads
the `--health-*` flags; `native/services.zig` `startOne` applies the rest to the service's
`sandbox.Spec`. To carry out a new flag for a service, decide it in `parseIn` for both subjects,
and apply it in `startOne`. Literal options are checked in "Set up job"
(`serviceUnsupported`); ones with an expression in `steps/services.zig` `serviceSpec`.

### How a refusal is worded

`refuse` writes ``option `<flag as written>` <reason>``, and `parseFor` puts whose it is in front:
``the job container's option ...``, or ``the service `<name>`'s option ...``. The reason is short,
says why in Docker's terms (what Docker accepts, or what the sandbox will not grant), and needs
no knowledge of the runner. For example: "is below the 6 MiB Docker takes", or "copies a variable
from the runner's environment". The same sentence comes out when the job is decided and when it
is set up. Where the value refers to the host (host paths), every refusal is the same sentence,
so a job learns nothing about the host from which one it got.

### Worked example: `--ulimit nofile=<soft>[:<hard>]`

A test suite that opens many files asks for `--ulimit nofile=65536:65536`. Today `--ulimit` falls
under "everything else" and the job fails. To carry it out for `nofile` only:

1. **Parse.** Add `.{ .long = "--ulimit" }` to `valued`. Add `ulimits: []const Ulimit` to
   `Options`, read `name=soft[:hard]` in `parseIn`, and refuse every name but `nofile` ("is not
   carried out natively: only `nofile` is"), a soft limit above the hard one, and a name given
   twice. The step's helper drops its capabilities, so it cannot raise a hard limit above its
   own: refuse a hard limit above the runner's (`getrlimit(.NOFILE)` when the job is set up),
   and say so.
2. **Carry.** In `setUpSandboxOptions`, copy the limits into a new field of
   `sandbox.Spec.ContainerOpts` and add them to `opts_key` (`ulimit nofile 65536 65536;`), so a
   step that ran under one limit is never replayed for a job that asks for another.
3. **Apply.** In `sandbox.zig` `stepInit`, next to `restoreStackLimit()` just before the
   `execve`, call `setrlimit(.NOFILE, ...)`. Check the result with `check`, as the lines around
   it do, so a limit that could not be set ends the step with why.
4. **Say so** in the "Container options:" note at the end of `readContainerOptions`.
5. **Services, separately.** Do not change `ignoredOptions` in the same pull request unless the
   service path applies the limit too.

Tests:

- At the bottom of `container_options.zig`: parsing forms, and each refusal through
  `expectRefused` (which checks that the reason names the flag).
- At the bottom of `native/Backend.zig`, through `runOptionsJob`: a job with the option whose
  step prints `ulimit -n`, and a second run with another limit, whose step runs again instead of
  replaying the first. These need user namespaces.
- `testing/key_vectors.zig` and `native/testdata/step_keys.tsv` hold the key format. They should
  not change: an empty `opts_key` keys as before. If they fail, you changed the format, not just
  added an input.

Docs: the options table in [native-backend.md](native-backend.md#job-container-options), and the
module comment at the top of `container_options.zig`, which lists what is honoured.

## 3. A Dockerfile instruction or flag

`native/dockerfile.zig` builds Dockerfiles for Docker actions and for `docker build` through the
job's API ([native-backend.md, P7](native-backend.md#p7-docker-actions)). Its module comment
lists what it supports and refuses.

### How a Dockerfile becomes layers

```mermaid
flowchart LR
    P["parse<br/>lines to<br/>Instructions"] -->|"unknown"| R1(["refused:<br/>not native<br/>yet"])
    P --> PL["plan, planTarget<br/>Planner.run:<br/>config, key,<br/>op per instruction"]
    PL -->|"p.refuse"| R2(["refused,<br/>with its line"])
    PL --> B["build<br/>each op from<br/>the store, or made"]
    B --> L(["layers, keyed<br/>and published"])
```

- **`parse`** reads the text as Docker's parser does and maps the instruction word through
  `kindOf`. A word it does not know is refused with its line. `EXPOSE`, `VOLUME`, `STOPSIGNAL`
  and `MAINTAINER` map to `.ignored`: accepted, recorded nowhere.
- **`plan`** (`Planner.run`, the `switch (x.kind)` per instruction) evaluates substitutions and
  updates the stage's config. It produces three things per instruction:
  - `evaluated`: the instruction as evaluated;
  - `reads`: a digest of what it reads (the build arguments a `RUN` sees, the content of a
    `COPY`'s sources from `contextDigest`);
  - `op`: what `build` must do, if anything (`mkdir`, `run`, `copy`).

  The key is `stepKey(parent, kind, evaluated, reads)`, chained from the base image's
  `fromKey`. An instruction that only changes the config gets a key and no layer, so the next
  `RUN` is keyed on it. Refusals go through `p.refuse` or `p.refuseFmt` with the line.
- **`build`** takes each op's layer from the store by key or makes it: `COPY` and `ADD` by the
  runner, `RUN` in the sandbox (`Backend.execBuild`).

Where a refusal is seen: a remote Docker action's Dockerfile is planned without its context
when the action is fetched, before any step (`native/actions.zig` `judge`, then
`docker_action.buildReason` and `planText`), so a refused one fails the job in "Set up job" with
"this job cannot run natively: ... Dockerfile cannot be built natively: line N: ...". A local
action is judged by its own step. A `docker build` through the API gets the refusal as the
build's error message.

### Worked example: `COPY --exclude`

`COPY --exclude=*.md . /src` is refused today: `Planner.copy` reads the flags before the sources,
and any flag it does not know ends in `` `--exclude=...` is not native yet ``. To support it:

1. **Plan.** In `Planner.copy`, read `--exclude=<pattern>` (it may be given more than once) and
   put the patterns in the `Copy` op. Add them to `evaluated`, so two `COPY`s that differ only
   in what they exclude get different keys.
2. **Key what is read.** The excluded files must not be in `reads`. `contextDigest` walks the
   sources; give it the patterns and skip what they match, or a change to an excluded file
   would miss the cache for nothing. `.dockerignore` already filters a context through
   `Ignore` and `globMatch`, so reuse them rather than writing another matcher.
3. **Build.** `Copier.run` copies a `Copy` op's sources, expanding each pattern with `expand`.
   Skip the excluded paths there, the same way.
4. **Refusals that stay.** Check how BuildKit treats a pattern with `..`, and refuse what you
   cannot match exactly. Remove `--exclude` from the "What it refuses" list in the module
   comment.

Tests, at the bottom of `dockerfile.zig`:

- "plan: COPY's forms: pattern, heredoc, URL, --link, flags before JSON": the flag parsed, and
  the key changing with the patterns.
- "plan: what a Dockerfile does not do natively is refused, with the line's reason": its table
  of refused Dockerfiles has `COPY --parents` but no `--exclude` case today. Keep a refused
  form of `--exclude` there, if you leave one refused.
- "build: a context's .dockerignore leaves files out of COPY, patterns, and the key" is the model
  for a build test: the excluded file absent from the layer, and a change to it leaving the key
  unchanged.

**The oracle.** `runner/tools/dockerfile_oracle/` holds fixtures that BuildKit and the native
builder both build. `.github/scripts/compare/dockerfile-diff.sh` compares the filesystems (paths, modes,
owners, sizes, hashes, link targets) and the image configs, weekly in `compare.yml`, through the
test in `testing/dockerfile_oracle.zig`. Add `runner/tools/dockerfile_oracle/copy-exclude/ctx/`
with a `Dockerfile` and its context. A base image must be pinned by digest in
`runner/tools/dockerfile_oracle/bases.txt`. If the native build differs on purpose, list each
difference in the fixture's `differences.txt` (`<path or config field>\t<why>`), as
`copy-forms/differences.txt` does. An unlisted difference fails, and so does a listed one that
no longer happens. Run it locally with `dockerfile-diff.sh copy-exclude` (it needs Docker, Python
3 and sudo). Whether BuildKit needs a `# syntax=` line for `--exclude` depends on its Dockerfile
frontend version: check before you write the fixture.

Docs: the module comment of `dockerfile.zig`, the "Supported" and "Not" lists in
[native-backend.md, P7](native-backend.md#p7-docker-actions), and the "Still refused" list under
stage 1c in [docker-api.md](docker-api.md).

## 4. A workflow command or an expression function

Both seams are small and clean: a table, a parse, and one dispatch. Most of the work is matching
GitHub exactly, which the runner treats as a requirement: a workflow that behaves differently
here than on GitHub is a bug.

### Workflow commands

A line such as `::add-mask::value` in a step's output is a workflow command
([RUNNER-LOGIC.md, section 11](RUNNER-LOGIC.md#11-logs-workflow-commands-and-masking)):

- `commands.zig` `registered` lists the commands GitHub's runner registers
  (`_registeredCommands` in its `ActionCommandManager.cs`). A line naming any other is plain
  output.
- `parseWorkflow` splits a line in either syntax (`::name k=v::data`, or the legacy
  `##[name k=v;k2=v2]data`), and `command` turns the parts into a `Workflow` union value.
- `steps/JobLog.zig` `stepOutput` carries it out, in a `switch` on the `Workflow` value. The
  switch is exhaustive, so a new union field does not compile until it is handled there. The
  `echoed` switch above it decides whether `::echo::on` shows the command's own line.

To add one, list it in `registered`, add a field to `Workflow`, build it in `command`, and handle
it in `stepOutput`. Three things to keep in mind:

- **Replay runs it again.** A replayed step's recorded output goes through `stepOutput` too
  (`JobLog.replay`), so a command takes effect again on every replay. Its effect must depend on
  the line alone, not on anything else at the time it runs.
- **What it keeps must outlive the line.** The line lives in scratch memory. What a command
  keeps (an output, a mask, a token) is copied into the job's arena, as `keepVarIn` and
  `addMask` do.
- **GitHub's list is complete today.** Every command GitHub registers is handled. A command
  GitHub does not have is a divergence from GitHub; propose it in an issue first.

Tests: "workflow commands" and its neighbours at the bottom of `commands.zig` for parsing, and
the tests at the bottom of `steps/JobLog.zig` for what a command does to the log. `fuzz.zig`
already feeds arbitrary lines to `parseWorkflow`. A test that needs a whole job runs it on the
native backend's fake: `runFaked` in `testing/steps.zig`, with a `FakeExec` that prints the
command's line.

**File commands are not this seam.** `GITHUB_OUTPUT`, `GITHUB_ENV` and their siblings are files,
read after the step by `Exec.collect`. Their list, `fc_kinds` in `steps/scripts.zig`, is written
into every step's script, and the script is part of every step's key. Adding a kind gives every
step of every job a new key, and the first run after it replays nothing. The comment on
`scripts.stepScript` says so.

### Expression functions

`expr.zig` evaluates `${{ }}` expressions:

- `functions` lists each function with its minimum and maximum number of arguments. The parser
  refuses an unknown function, or a wrong number of arguments, when it parses the expression, as
  GitHub does. That means `false && nope()` is an error too.
- `callFunction` dispatches by name, compared without case. `case` and `format` evaluate their
  arguments as they need them; every other function gets its arguments evaluated first.
- The status functions (`success`, `always`, `cancelled`, `failure`) are answered by
  `statusFunction` from the scope's `job_failed` and `cancelled`. Their names are written out
  again in `nodeHasStatus`, which `hasStatusFunction` uses to decide whether a condition needs
  the implicit `success() &&`. A new status function must be added to all three places.

`git show 31e7824e` is a model: the commit that added `case()`. It touched the `functions`
table, `callFunction`, a `callCase` helper next to the others, the tests, and the conformance
list.

The step cache needs nothing from you. An expression in a script is rendered before the script
is keyed, so its value is in the key. An expression in `if:` decides whether the step runs at
all. A function that reads the job's files, as `hashFiles` does, gets them through a hook on
the scope (`Scope.hash_files`), which `Exec.hashFiles` serves from the job's layers without
mounting them. A function that cannot work where it is called fails and says why: `hashFiles`
with no hook on the scope fails with "hashFiles() is not supported here".

Tests and oracles:

- "functions" and its neighbours at the bottom of `expr.zig`.
- **GitHub's own cases.** `.github/scripts/test/expr-conformance.sh` runs GitHub's expression test
  cases (`actions/languageservices`) through `runner/tools/exprcorpus.zig`, and checks the
  failures against `runner/tools/exprcorpus-failing.txt`, the cases the runner does not pass yet.
  A function that makes more cases pass removes them from the list: `expr-conformance.sh
  --update` rewrites it, and `--report` shows each disagreement. The pre-push hook and CI run it.
- **A second evaluator.** `.github/scripts/compare/expr-diff.sh` (`runner/tools/exprdiff`) generates
  random expressions and compares the runner's answers with Gitea's evaluator, in `compare.yml`.
  Gitea's evaluator is not GitHub's, so a disagreement says only that one of the two is wrong.
- `fuzz.zig` evaluates arbitrary expressions; a new function is covered by it as it is.

On Gitea and Forgejo the instance sends the workflow's YAML as written, and the runner rewrites
each text with expressions into one `format()` expression, as GitHub does before it sends a job
(`gitea/job.zig`). A new function goes through that path unchanged, but test a step that uses it
on both front ends before you document it as working on both.
