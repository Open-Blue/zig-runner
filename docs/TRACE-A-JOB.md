# Trace a job

This page follows one small job through the runner, from GitHub's job message arriving to the
runner telling GitHub the job is done. At each stage it names the function that does the work,
what that function reads and produces, what lands on disk, and what you see in the job's log.
Then it runs the same job again, to show what the step cache replays, and cancels it halfway, to
show how a cancel moves through the same code.

[RUNNER-LOGIC.md](RUNNER-LOGIC.md) is the map: every part of the runner, section by section. This
page is one path across that map, so it links there rather than repeating it. Read the two side
by side, with the code open: paths are under `runner/src/` unless they say otherwise, and line
numbers drift, so search for the function names.

The trace assumes the usual set-up: GitHub (not Gitea), a root runner, the native backend's
default store (`/var/lib/zig-runner/native`), the step cache on, and no `container:` or
`services:`. Where Gitea, a rootless runner or a container job differs, the text says where to
look.

## The workflow

```yaml
on: push
jobs:
  build:
    runs-on: [self-hosted]
    steps:
      - uses: actions/checkout@v4                                  # step 1
      - id: ver                                                    # step 2
        run: echo "version=$(cat VERSION)" >> "$GITHUB_OUTPUT"
      - run: echo "Building ${{ steps.ver.outputs.version }}"      # step 3
      - if: always()                                               # step 4
        run: echo "finished as ${{ job.status }}"
```

Four steps, chosen because each exercises a different part of the runner:

1. The checkout is built in: the runner fetches the repository itself, and the fetched tree is a
   cached layer of its own.
2. A `run:` step that writes a file command. Its output reaches the next step through
   `Exec.collect`, both when it runs and when it is replayed.
3. A step that reads that output. The value is interpolated into the script, so it ends up in
   the step's cache key.
4. An `if: always()` step. It is the step that keeps running when the job is cancelled.

## The whole path

```mermaid
sequenceDiagram
    autonumber
    participant GH as GitHub
    participant L as loop/job.zig
    participant S as steps.zig
    participant B as native/Backend.zig
    participant SB as sandbox (native-step)
    GH->>L: RunnerJobRequest (broker long-poll)
    L->>GH: acquirejob
    GH-->>L: job definition, job token
    L->>S: execute, then steps.run
    S->>B: Backend.initWhy, Backend.base
    loop each step
        S->>B: Exec.execScript, then Backend.execScript
        B->>B: keyFor, claimKey (hit: replay)
        B->>SB: runIn, then sandbox.run (miss)
        SB-->>B: lines, exit code, all_n file
        B-->>S: Exec.collect: outputs, env, path
    end
    S-->>L: Result (teardown still to run)
    L->>GH: logs, then completejob
    L->>B: Teardown.run (Backend.deinit)
```

## 1. The job arrives

A runner slot spends most of its life in `loop.zig` `listen`, long-polling GitHub's broker
([RUNNER-LOGIC.md, section 3](RUNNER-LOGIC.md#3-the-pool-and-each-runners-loop)). When a
`RunnerJobRequest` arrives, `listen` hands its body to `loop/job.zig` `handleJob`
([section 4](RUNNER-LOGIC.md#4-handling-one-job)).

`handleJob` does this, in order:

| Function | Reads | Produces |
| --- | --- | --- |
| `runservice.parseJobRequest` | the broker message | the run service URL and job id |
| `acquire` | the runner's OAuth token | the job definition, via `acquirejob` |
| `job_mod.parse` (`job.zig`) | the definition's JSON | a `Job`: steps, secrets, contexts, token |
| `Admitted.begin` | its name and trust | the memory gate's key, the job's priority |
| `Renewer`, `CancelWatch`, `StopDeadline` | | three background tasks (`io.concurrent`) |
| `openSpool`, `Live.init`, `upload.StepLogs.init` | | the log pipeline |
| `awaitRoom` | the memory gate | waits until the machine has room for this job |

The definition holds the job's secrets. It is parsed and never printed. Before any line is
logged, `collect.setSecrets` gives the log sink every secret in every form it can take in output
(`redact.expand`), so masking happens in the sink and covers every line that leaves the runner.

The three background tasks matter later:

- `Renewer` keeps the hold on the job (`renewjob` every 60 s).
- `CancelWatch` long-polls the broker for a `JobCancellation` (section 11 below).
- `StopDeadline` cancels the job if the runner is told to stop and the job overruns its grace.

**On disk:** the job's log spool, `zig-runner-job-<check_run_id>.log`, mode 0600, in the
runner's own spool directory (`SpoolDir`). It is deleted when the job ends.

**What you see:** the job shows as in progress. The runner's own console says
`job acquired: 4 steps repo=o/r event=push ref=refs/heads/main sha=…`.

## 2. Can this runner run it?

`runJobSteps` asks two questions before anything is set up.

`unrunnable` asks whether the runner will run the job at all. `trust.refusal` checks the job's
event, ref and workflow ref against `RUNNER_TRUSTED_REFS` and `RUNNER_TRUSTED_EVENTS`
([section 8](RUNNER-LOGIC.md#8-trust)). A refused job fails in "Set up job" with the reason
(`failedInSetUp`), and the memory gate learns nothing from it.

`execute` then builds the native backend's configuration (`Backend.configFor`, which records
whether the runner vouches for the job) and calls `steps.zig` `run`. `run` asks whether the
native backend can run the job:

- `Backend.unsupported` checks the job itself: an untrusted job on a machine without per-job
  limits, `services:` on a rootless runner, a container option native does not carry out.
- `docker_action.unsupported` pulls each `docker://` step's image, so a missing image fails now,
  not halfway through.
- `Backend.usable` probes the machine once per process.

Any reason fails the job in "Set up job" through `failNotNative`, with the reason in a sentence:
"this job cannot run natively: ...". Our job has none, so `run` calls `runNative`.

## 3. The job's sandbox

`runNative` creates the job's `Backend` with `Backend.initWhy`, then calls `runSteps`, which
calls `runStepsPaused`, the backbone of the job
([section 9](RUNNER-LOGIC.md#9-running-a-jobs-steps)).

### The job directory

`Backend.initWhy` secures the store (`Store.secure`), sweeps job directories that dead runners
left (`sweep`), and makes the job's own directory. It makes the directory under a temporary name,
locks it, and only then renames it into place, so the sweep of another runner never removes a job
that is still starting:

```
/var/lib/zig-runner/native/
  jobs/<16 hex digits>/        one per running job, removed by removeJobDir at teardown
    lock                       held for the job's life
    W/  M/                     overlayfs workdir and merged mount point for each exec
    S/                         the secrets directory (sandbox.secrets_dir)
    P/                         mount points the sandbox binds over (Backend.mount_points)
    L<n>/                      the upper layer each exec writes
    l<n>                       a link to <store>/layers/<key>/fs, a stored layer it uses
    docker.sock                only with RUNNER_NATIVE_DOCKER_API=true
  layers/<key>/                the shared layer store (P2): fs, log, fc, meta, lock, digest,
                               components
  keys/<key>.lock              one exec per key at a time, across jobs
  steps/<id>                   the last key of each step, for "Not replayed" lines
```

On a root runner `initWhy` also starts the job's network (`jobNetwork`: a slot, nftables rules,
the `native-net` helper) and makes its cgroup (`jobCgroup`). A rootless runner shares the host's
network ([section 13, Root or rootless](RUNNER-LOGIC.md#root-or-rootless)).

### The base

Back in `runStepsPaused`:

1. `Evaluator.init` builds the expression state the job carries from step to step: the job's
   env, each step's outputs and outcome, and whether the job has failed or been cancelled. Then
   the step cache is decided: on, unless the job has services or sets
   `ZIG_RUNNER_STEP_CACHE: false`.
2. `basePlan` (`steps/set_up.zig`) decides the image, provisioning, Zig seeds and cache volumes.
3. `Backend.base` makes the layer every step starts from:
   - `readContainerOptions`, a no-op without `container:`.
   - `prepareRootfs`, which pulls the image through `oci/` if the store does not have it, and
     provisions the default image.
   - `setUpCaches`, `containerVolumes` and `baseEnv`, which set up the cache volumes and the
     environment every step gets.
   - `native/actions.zig` `preload`, which fetches every remote `uses:` action. Our job has
     none: `actions/checkout` is the built-in checkout, not a fetched action.
   - One script that makes the workspace (`/home/runner/work/<repo>/<repo>`) and `RUNNER_TEMP`.
     It is keyed with `keyFor(.base, ...)`. A base has no parent layer, so in place of a parent
     the key holds `below`: the store's format, the trust scope, the repository, the rootfs's
     fingerprint, the user namespace mode, the binds, the seeds and the container options.
4. `execFor` builds the `Exec`, the per-job state that every step's exec goes through.
5. A `Watch` task starts. It checks every 200 ms for a step past its timeout or a cancel.

**What you see:** nothing yet. "Set up job" is written next.

## 4. Set up job

`steps/set_up.zig` `setUpJob` writes log step 0. `Exec.logSetUp` writes the lines GitHub's runner
writes ("Current runner version", "Runner name", the image group, the token's permissions), with
two lines of the runner's own: `Engine: native (namespaces, overlayfs and pivot_root in the
runner)`, and the job's ids from `Backend.idsNote`. `setUpJob` then evaluates `defaults.run` and
resolves each remote action. One it cannot resolve fails "Set up job", and no step runs.

## 5. Step 1: the checkout

Every step goes through `runStep` ([section 10](RUNNER-LOGIC.md#10-running-one-step)):

1. The step's `env:` is rendered (`Evaluator.renderEnv`). An error here fails the step whatever
   its condition says, as GitHub's runner does.
2. `stepCondition` evaluates `if:`. With no `if:`, the condition is `success()`.
3. `continue-on-error` and `timeout-minutes` are read, and `survivesCancel` decides now whether
   the step would keep running if the job were cancelled while it runs.
4. The step is run by kind.

For the checkout, `prepareCheckout` logs the inputs the way actions/checkout logs them
(`logCheckoutHeader`), then calls `Backend.fetchCheckout`. The fetch is git in the job's image,
with the job's token in git's environment, never on a command line. On a `push` the checkout
wants `github.sha` (`checkout.describe`). A commit is the same tree every time, so the fetch is
keyed on its script: the URL, the commit and any `sparse-checkout` patterns and mode, never the
token. If the store has that key, the
stored tree is linked in and nothing is fetched. A branch or tag name moves, so a fetch by name
always runs.

Then `runResolvedStep` starts the step's watch (`Watch.begin`) and calls `Exec.execScript`. On
this backend that is `Backend.execScript`, the same path every step takes, described with step 2.
The checkout's script only prints the checkout's log (`checkout.log`), sets up its refs
(`checkout.refCommands`) and prints the commit. Last, `appendCheckoutPost` queues a post step, as
actions/checkout has one.

**What you see:** `##[group]Run actions/checkout@v4` with the inputs, the fetch's folds, and the
commit.

## 6. Step 2: a `run:` step that writes an output

`prepareScript` renders the script (no expressions here) and settles the shell: none is given,
so the step's script will use `bash` if the image has it, else `sh`. Then it logs the header
(`logRunHeader`: `##[group]Run echo "version=...`, the script, the shell line, `##[endgroup]`).

`Backend.execScript` is where the step meets the store. It loops once, or twice when a stored
record turns out to be unusable:

1. **`Exec.resolveRunStep`** decides whether the step may be cached at all. With the step cache
   on, a step always runs if it uses secrets, can request OIDC tokens, runs `docker`, or names a run-specific
   value such as `GITHUB_SHA` (`readsRunSpecific`). The reason is written into the script as a
   `: 'zig-runner runs this step every time: ...'` line, with the run's nonce, so its key is
   never the same twice. Our step is cacheable. It never mentions a run-specific name, so it is
   given placeholder values for them instead (`withhold_volatile`, unless
   `RUNNER_ENFORCE_VOLATILE=false`). That way a replay can never carry an earlier run's values.
2. **`scripts.stepScriptFc`** builds the one shell script the sandbox runs. It sends stderr to
   stdout (`exec 2>&1`, so a replay has the lines in the order they were written) and echoes a
   begin marker carrying `$ZIG_RUNNER_MARK`. It creates `/github/file_commands/output_2` and its
   siblings, writes the step's script to a file and runs it in the shell, and echoes an end
   marker. Last, it concatenates the file commands into one file, `all_2`, each part prefixed
   with its length, then the job's `ZIG_RUNNER_RAN` marker.
3. **`keyFor(.step, script, ...)`** hashes, in P8's format, the parent layer's key (step 1's),
   the script, the stable environment in order (volatile names and the runner's markers left
   out), the uid, gid and working directory. The same parts are kept as text components for
   `key_diff.zig`.
4. **`claimKey`** takes the key's lock (`Store.lockKey`, so two jobs never run one key at once)
   and looks in the store (`Store.open`). This first time it misses. If the step ran before with
   another key, `explainMiss` says why in the step's log: `Not replayed: the script changed
   (...)`.
5. **`exec`, `runIn`, then `sandbox.run`.** `runIn` makes a new upper, `L<n>`, in the job
   directory and lists the lowers: the job's layers newest first, then the seeds, then the
   rootfs. `sandbox.run` starts the runner's own binary as `zig-runner native-step`. The spec
   arrives as one JSON line on stdin, and stdin stays open as a lifeline: if it closes, the step
   is killed. The helper joins the job's `steps` cgroup, enters the user namespace and the job's
   network namespace, mounts the overlay, pivots into it, drops capabilities, installs the
   seccomp filter and runs `sh -c <script>`
   ([section 13, The sandbox](RUNNER-LOGIC.md#the-sandbox)).
6. **The output streams.** Each line goes through `JobLog.stepOutput`, which carries out
   workflow commands (`commands.parseWorkflow`) and then logs the line through the redacting
   sink ([section 11](RUNNER-LOGIC.md#11-logs-workflow-commands-and-masking)). The same lines are
   kept as the step's record, for the store.
7. **`Exec.collect`** reads `all_2` from the step's upper (`sandbox.readIn`) and applies the file
   commands. `GITHUB_OUTPUT` is parsed by `commands.parseKeyValues` into the step's outputs:
   `version=1.4.0`, say. `GITHUB_ENV` and `GITHUB_PATH` changes wait in the evaluator until the
   next exec (`Backend.applyPendingEnv`). A file that is not whole fails the step.
8. **`publishTop`.** The step exited 0, its log is under the store's limit, and it made no Docker
   API request, so its layer is published. On a root runner `canonicalize` maps its ids back to
   0 to 65535, so any slot can use the layer. `Store.publish` stages the layer as
   `layers/.tmp-<key>-<n>` and moves it into place with one `renameat2(RENAME_NOREPLACE)`. The
   record (log and `all_2`) is stored beside it. The job's `L<n>` is replaced by a link, `l<n>`,
   to `layers/<key>/fs`.

`recordOutcome` then marks the step a success and calls `Evaluator.record`, which puts the outcome
and outputs into the `steps` context: `steps.ver.outputs.version` is `1.4.0` from here on.

**On disk:** a new `layers/<key>/` and an updated `steps/<id>`. The layer is renamed in at once
but made durable later (the store's deferred sync): the job's next publish syncs it, and the last
layer of the job is synced at teardown, after the result is reported.

**What you see:** the run header and nothing else: the script printed nothing.

## 7. Step 3: using the output

`prepareScript` renders `echo "Building ${{ steps.ver.outputs.version }}"` through
`Evaluator.render`, and the script the sandbox gets is `echo "Building 1.4.0"`. That rendered
text is what `keyFor` hashes, so the output's value is part of step 3's key. If `VERSION`
changes, step 2's key does not change (its script is the same), but step 2's layer does, and
so does the value step 3 sees. Step 3 is keyed on step 2's layer too, so it would miss twice
over. A step's key holds everything that reaches it, without the runner tracking which values
went where.

**What you see:** `Building 1.4.0`.

## 8. Step 4: `if: always()`

`stepCondition` evaluates `always()` (`expr.zig` `statusFunction`): true. `survivesCancel`
evaluates the same condition with the job taken as cancelled: still true, so the watch will let
this step run through a cancel until the cancel's hard deadline. The script is rendered with
`job.status` (`jobStatus` in `steps/Evaluator.zig`), which is `success` here, so the script
the sandbox gets is `echo "finished as success"`.

**What you see:** `finished as success`.

## 9. Finishing

`finishJob` runs after the last step:

- `Exec.runPosts` runs the post steps, last first. The checkout's post is a log step of its own
  that says `Post job cleanup.` and runs nothing.
- `stopServices`, a no-op here.
- `finish` builds the `Result`. The job fails if a step failed without `continue-on-error`, and
  is cancelled if the evaluator saw a cancel.
- `jobOutputs` and `environmentUrl`. A job output that holds a secret is dropped.

`runNative` hands the result back with its teardown not yet run (`Options.defer_teardown`), so
GitHub hears the result before the runner spends time cleaning up. In `handleJob`:

1. `Registering.start` registers the next runner for this slot in the background.
2. `logCompleteJob` writes "Complete job".
3. `reportCache` counts the replayed steps for the runner's console:
   `job <id>: 0 of 4 steps replayed from the cache`.
4. `upload.logs` uploads the job's and steps' logs while `Live.finish` sends the final step list
   to GitHub's live view.
5. `completeJobWithRetry` reports the conclusion (`jobConclusion`), outputs and step results.
6. `Teardown.run` calls `Backend.deinit`, which stops the job's processes, removes its cgroup and
   network, deletes `jobs/<id>/` (`removeJobDir`), makes the last layer durable
   (`Store.settleEnd`), and hands store upkeep to the collector thread (`collector.submit`).
7. `sayStepEnds` prints one `step-end:` line per step (`steps/step_end.zig`), then the
   `native phases (ms)` line and the `job-end:` line.

**What you see:** the job succeeds. Each step's log is on GitHub, uploaded as the step ended.

## 10. Run it again: what the cache replays

Click "Re-run jobs" (the same commit), and every key comes out the same:

| Step | What its key holds | Second run |
| --- | --- | --- |
| base | `below` and the workspace script | hit: linked, nothing runs |
| checkout fetch | the URL and the commit | hit: the tree is linked, nothing is fetched |
| 1 checkout | the base and fetch layers, the log script | hit |
| 2 `ver` | step 1's layer, the script, the stable env | hit |
| 3 | step 2's layer, `echo "Building 1.4.0"` | hit |
| 4 | step 3's layer, `echo "finished as success"` | hit |

On a hit, `claimKey` links `layers/<key>/fs` into the job as the next lower, and
`Backend.execScript` turns the stored record into an answer (`recordAnswer`) and calls
`Exec.collect` on it, the same function a step that ran goes through. The record's `ZIG_RUNNER_RAN`
marker is an earlier job's, so `collect` knows the step did not run here and replays the
recorded lines through `JobLog.replayNotLive` and `stepOutput`. Workflow commands in the output
(an `::add-mask::`, a `::group::`) take effect again. The stored `all_2` gives step 2 the same
outputs, so step 3's script renders the same, and so on down the job. That is why the log of a
replayed step is the same as the log of the run that recorded it: both come out of the same
function, fed the same bytes.

At the end of the steps, `noteReusedSteps` appends one line to each replayed step:
`Reused from the native step store: this step's inputs were unchanged since an earlier run, so the
output above was recorded then.` The runner's console says
`job <id>: 4 of 4 steps replayed from the cache`. The memory gate does not learn this job's size
from a replayed run (`Gate.replayed`).

Push a new commit instead and the checkout fetch's key changes. Steps 1 to 4 then each have a new
parent layer and run again. Each says why in its log; for steps 2 to 4:
`Not replayed: an earlier step in this job was not replayed, so the layer under this one is new`.

What never replays: a step that failed, a step that uses secrets or OIDC, a step whose log
exceeded the store's limit, a step that used the job's Docker API beyond `/_ping`, `/version` and
`/info`, and every step after one that was not stored, since its parent has no key. The price of
these rules is cached steps lost, never a wrong replay. The rules are in
[native-backend.md, P2](native-backend.md#p2-the-layer-store-cache-replay-and-gc).

## 11. Cancel in the middle of step 3

Suppose step 3 were `sleep 600 && echo "Building ..."` and you press "Cancel workflow" while it
sleeps.

```mermaid
sequenceDiagram
    autonumber
    participant GH as GitHub
    participant CW as CancelWatch
    participant C as Cancel
    participant W as Watch
    participant B as Backend
    participant S as runStep
    GH->>CW: JobCancellation (timeout: grace)
    CW->>C: request(now + cancelLimitMs(grace))
    W->>C: next tick sees requested
    W->>B: warn(SIGINT), then SIGTERM, then abort (kill)
    B-->>S: sandbox ended, killed
    S->>S: stepInterrupted: The operation was canceled.
    S->>S: step 4: always() holds, runs
    S->>S: finishJob: posts, cancelled
    S-->>GH: completejob: canceled
```

1. **`CancelWatch.run`** has been long-polling the broker the whole time. It reads the
   `JobCancellation` and its `timeout`, and calls `Cancel.request` with a hard deadline of
   `cancelLimitMs(grace)`: GitHub's grace or 60 s, whichever is more, less 15 s for the report.
   The console says `job <id>: cancelled by GitHub; stopping the running step (N s for what still
   runs)`. Every source of a cancel goes through the same `Cancel`: GitHub's, a `renewjob` 404,
   the runner stopping (`StopDeadline`), and on Gitea the instance or the job's timeout
   ([section 12](RUNNER-LOGIC.md#12-cancellation)). A later cancel can only bring the deadline
   forward.
2. **`Watch.check`**, at its next 200 ms tick, sees the cancel. Step 3 does not survive a cancel
   (its condition is the default `success()`), so the watch starts GitHub's ladder: `Backend.warn`
   sends SIGINT, SIGTERM follows 7.5 s later, and `Backend.abort` kills the step 2.5 s after
   that, each only if the step is still running. The ladder is squeezed to fit before the hard
   deadline. The step's log says `The job was cancelled: stopping the step with SIGINT, then
   SIGTERM in 7500 ms and SIGKILL in 10000 ms.`
3. **The sandbox ends, killed.** In `Backend.execScript`, `b.exec` returns with `ended.killed`.
   The step's secrets' files are removed, the remaining output is flushed, and the function
   returns `error.RunnerFailed` with "the step was stopped". Nothing is published, and step 3's
   upper stays in the job as an unkeyed layer.
4. **`runResolvedStep`** sees that the watch interrupted the step (`Watch.end` returns
   `.cancelled`) and calls `stepInterrupted` instead of failing the step. The log gets
   `##[error]The operation was canceled.`, the step's outcome is `cancelled`, and the evaluator
   is marked cancelled.
5. **Step 4** still runs. `runStep` sees the cancel, `stepCondition` finds that `always()` holds,
   and `survivesCancel` was true, so the watch leaves it alone until the hard deadline comes
   close. Its script renders `job.status` as `cancelled`. Its parent layer, step 3's, has no key,
   so `keyFor` returns null: step 4 runs uncached and is not stored.
6. **`finishJob`** runs the posts (their condition is `always()`), and sets `result.cancelled`.
   `jobConclusion` maps that to `canceled`, and `completejob` reports it.

A cancel is never reported as a failure. The steps after the cancel are skipped or cancelled,
the job is cancelled, and no runner error is written. In tests, `JobLog.noCancelSaid` panics if
the word `Canceled` reaches a job's log line or error. A cancel that lands before the steps
start, during `Backend.initWhy` or `Backend.base`, ends the job the same way
(`stoppedSetUp`, `stoppedBeforeSteps`).

On a rerun after the cancel, the base, the checkout and step 2 replay. Step 3 was never stored,
so it runs, and everything after it runs too.

## Where to go from here

- [RUNNER-LOGIC.md](RUNNER-LOGIC.md): the rest of the map, including the parts this job did not
  touch (admission, Gitea, services, Docker actions).
- [native-backend.md](native-backend.md): why the native backend is built the way it is, phase by
  phase, including the key format (P8) and how to read a miss.
- [EXTENDING.md](EXTENDING.md): worked examples of adding to the runner.
