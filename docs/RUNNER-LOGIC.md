# How zig-runner works

A map of the runner's logic, from the process starting to one step running in a sandbox. Every
diagram reads left to right. Where a flow is too long for one row it continues in a second diagram,
and the last box of the first says where.

Paths are under `runner/src/` unless they say otherwise. Line numbers drift; the function names
are what to search for.

Two companions: [TRACE-A-JOB.md](TRACE-A-JOB.md) follows one job across this map, from its message
arriving to its completion, including a rerun from the cache and a cancel; and
[EXTENDING.md](EXTENDING.md) shows how to add to the runner at its seams.

## Contents

1. [The big picture](#1-the-big-picture)
2. [Starting the process](#2-starting-the-process)
3. [The pool and each runner's loop](#3-the-pool-and-each-runners-loop)
4. [Handling one job](#4-handling-one-job)
5. [Admission: the memory gate and priority](#5-admission-the-memory-gate-and-priority)
6. [Talking to GitHub](#6-talking-to-github)
7. [Talking to Gitea and Forgejo](#7-talking-to-gitea-and-forgejo)
8. [Trust](#8-trust)
9. [Running a job's steps](#9-running-a-jobs-steps)
10. [Running one step](#10-running-one-step)
11. [Logs, workflow commands and masking](#11-logs-workflow-commands-and-masking)
12. [Cancellation](#12-cancellation)
13. [The native backend](#13-the-native-backend)
14. [The network library](#14-the-network-library)
15. [Where things live](#15-where-things-live)

## 1. The big picture

One process runs many runners. Each runner slot registers with the forge, waits for a job, runs it,
reports it, and starts again. Every step runs natively: the runner makes each step's sandbox
itself, with no container engine. A job the native backend cannot run fails in "Set up job", saying
why.

```mermaid
flowchart LR
    subgraph Forge["The forge"]
        GH["GitHub<br/>API, broker,<br/>run service,<br/>results, feed"]
        GT["Gitea or<br/>Forgejo"]
    end
    subgraph Proc["zig-runner process"]
        Slot["N runner slots<br/>each registers,<br/>waits, runs,<br/>reports"]
        Gate["admission gate<br/>memory, priority"] -.->|"may hold"| Slot
        Slot --> Exec["job executor<br/>steps.zig"]
    end
    Native["native backend<br/>namespaces,<br/>overlayfs, cgroups,<br/>layer store"]
    GH <-->|"jobs, logs, results"| Slot
    GT <-->|"tasks, logs, state"| Slot
    Exec --> Native
```

## 2. Starting the process

`main.zig` `main`. Helper subcommands and print-and-exit flags come first. Then the configuration
is loaded, from the environment first and then from flags, which win.

```mermaid
flowchart LR
    Start(["zig-runner"]) --> Sub{"helper<br/>subcommand?"}
    Sub -->|"native-step, forward,<br/>net up, userns, nft,<br/>key-diff"| Helper["run it and exit<br/>sandbox.main, net.upMain, ..."]
    Sub -->|"--version,<br/>--provision-script"| Print["print and exit"]
    Sub -->|"scale"| Scale["scale.main<br/>the scaler,<br/>section 3"]
    Sub -->|"no"| Load["Config.load<br/>env, then flags"]
    Load -->|"invalid"| Exit1(["exit 1 config"])
    Load -->|"valid"| Cont(["checks and mode,<br/>below"])
```

```mermaid
flowchart LR
    Pre["checks<br/>native host paths,<br/>secrets, reserved ports"] --> Sink["log sink<br/>console, or Postgres<br/>on GitHub"]
    Sink --> Mode{"mode"}
    Mode -->|"--db-check"| DbCheck["dbCheck"]
    Mode -->|"--exec-job"| ExecJob["execJobFile<br/>run a saved job offline"]
    Mode -->|"--dry-run"| Dry["dryRun"]
    Mode -->|"live"| Next(["continues below"])
```

```mermaid
flowchart LR
    Live(["live"]) --> App{"GitHub App?"}
    App -->|"yes"| Mint["startApp<br/>first installation token,<br/>retry 1 to 16 s"]
    App -->|"no, GH_TOKEN"| Plat
    Mint --> Plat{"platform"}
    Plat -->|"gitea, forgejo"| Gitea(["giteaMain<br/>section 7"])
    Plat -->|"github"| GH(["GitHub start,<br/>below"])
```

```mermaid
flowchart LR
    Refuse["refuseUnusableNative<br/>probe the native backend:<br/>Backend.reprobe x5"] -->|"native unusable"| Exit4(["exit 4 native"])
    Refuse --> Prep["resolveZigSeeds,<br/>settleRegistrations,<br/>stop signals,<br/>StaleSweep"]
    Prep --> Pool["runPool<br/>loop.pool"]
    Pool --> Drain["drain collector"]
    Drain --> Exit(["exit with the worst<br/>code of any slot"])
```

A machine that cannot run native steps would fail every job, so it is found before registering, not
per job; systemd and Compose restart on exit 4, and the runner probes again.

`settleRegistrations` follows a renamed repository and finds stale runners from earlier runs, which
`StaleSweep` removes later. Gitea's pool ends the same way, through `loop.poolWith`.

Exit codes (`loop.Exit`): 0 done, 1 config, 2 github, 3 db, 4 native, 5 internal, 6 idle. Exit 5
is a runner stopped by an error of its own (`runner_stopped`), which systemd restarts. A job's
error never stops the runner: a step's fails the step (`steps.runnerFailed`), any other fails the
job (`loop/job.zig` `runnerFailedJob`). A first SIGTERM or SIGINT asks every loop to stop
(`loop.stopRequested`). A second one exits with 130. Exit 6 is the idle exit (`RUNNER_IDLE_EXIT`,
below): the pool had no job for the set time and stopped as on a SIGTERM, and a systemd drop-in
powers the machine off after it (deploy/zig-runner-idle-poweroff.conf). A signal during the idle
stop makes it exit 0, so a `systemctl stop` or a deploy's restart never powers the machine off.

## 3. The pool and each runner's loop

`loop.zig` `poolWith` sets up what the slots share, then runs one concurrent task per runner.
Everything is one process; slots are `std.Io` tasks, not processes.

```mermaid
flowchart LR
    P(["poolWith<br/>log trust mode"]) --> Adm{"admission on?"}
    Adm -->|"yes"| Build["build Admission<br/>N+1 slots, one for<br/>pre-warm; restore<br/>learned sizes"]
    Build --> Sample["sampleAndReport<br/>tick every 1 s,<br/>health line"]
    Adm -->|"no"| Warm
    Sample --> Warm["Warmer<br/>pre-warm the<br/>native store"]
    Warm --> Slots(["one Slot.main<br/>per runner,<br/>each runs serve"])
```

With `RUNNER_IDLE_EXIT` set, the pool also runs `watchIdle`, which looks every second whether the
pool has gone that long without a job (`loop/idle.zig`, `Idle.due`). Each job goes through
`Idle.begin` before it is taken and `Idle.end` after it, under one lock with the decision, so a
running job holds the exit off and a job's end restarts the count. Once the pool has decided,
`Idle.begin` says no: a GitHub job request that comes then is not acquired, and GitHub hands it to
another runner, as it does one that comes as systemd stops the runner. The decision sets
`loop.idle_stop`, which `stopRequested` reads with the signals, so every slot stops as on a SIGTERM:
a waiting runner ends its poll, session and registration. `poolWith` then answers `idle`.

```mermaid
flowchart LR
    W(["watchIdle<br/>every 1 s"]) --> D{"Idle.due<br/>no job running,<br/>none for the limit?"}
    D -->|"no"| W
    D -->|"yes"| S["idle_stop:<br/>stopRequested<br/>is true"]
    S --> Slots["slots stop:<br/>sessions and<br/>registrations removed"]
    Slots --> E(["exit 6 idle,<br/>or 0 if a signal<br/>came too"])
```

In a Gitea pool a fetch may bring a task the instance then counts as the runner's, so each fetch
goes through `Idle.begin` too, and one that brought nothing gives it back (`Idle.cancel`) without
resetting the count: the pool never decides while a fetch is in flight, and no fetch goes out
after.

`zig-runner scale` (`scale.zig`) is the other half, for the machine the runners' machines live
on: every 30 s it lists the repository's queued and in-progress workflow runs and their queued
jobs (2 calls, and one a run), and for a job whose labels include all of a rule's, runs the rule's
start command, never twice at once, not again within its cooldown after it worked, and backing off
after it failed (docs/OPERATIONS.md, "Machines that run only when there is work").

`serve` is the loop of one slot. Each pass is a *cycle*: one registration and at most one job.

```mermaid
flowchart LR
    Top(["serve"]) --> Check{"gate open?"}
    Check -->|"held"| Admit["admit<br/>wait for room,<br/>recheck 5 s"]
    Admit -->|"stop"| Done(["done"])
    Admit --> Check
    Check -->|"open"| Cycle["cycle<br/>register,<br/>listen, job"]
    Cycle --> R{"result"}
    R -->|"job: reset failures;<br/>held"| Top
    R -->|"stopped"| Done
    R -->|"failed, retry"| Back["back off<br/>5 s doubling<br/>to 300 s"] --> Top
    R -->|"failed, fatal"| Fail(["exit with<br/>its code"])
```

On GitHub a cycle registers a just-in-time runner, opens a broker session and long-polls it. When
the job arrives it is handed to `handleJob`. The cycle's `defer` deletes the session and the
registration, in the background.

```mermaid
flowchart LR
    C(["cycle"]) --> Reg{"registration<br/>made early?"}
    Reg -->|"yes"| Take["take it"]
    Reg -->|"no"| Gen["jitconfig<br/>.generate"]
    Gen -->|"rate limit spent:<br/>wait for its reset"| Gen
    Gen -->|"401, 403,<br/>404, 422"| Fatal(["failed, fatal"])
    Gen --> Creds
    Take --> Creds["parse .runner and<br/>.credentials"]
    Creds --> Sess(["mintToken, POST<br/>broker session,<br/>then listen"])
```

```mermaid
flowchart LR
    L(["listen"]) --> Q{"stop, or<br/>gate closed?"}
    Q -->|"stop"| Stopped(["stopped"])
    Q -->|"gate closed"| Held(["held"])
    Q -->|"neither"| Poll["refresh token<br/>past 10 min;<br/>long-poll, 90 s"]
    Poll -->|"nothing yet"| L
    Poll -->|"error"| Failed(["failed, retry"])
    Poll -->|"a job, idle stop<br/>decided"| Stopped
    Poll -->|"a job"| Handle(["Idle.begin;<br/>reserve memory;<br/>handleJob"])
```

A held cycle deletes its registration, so GitHub gives the job to another runner. "Nothing yet"
covers a timeout, a 202, and any message that isn't a `RunnerJobRequest`.

## 4. Handling one job

`loop/job.zig` `handleJob`. Gitea's `gitea/run.zig` reuses the same parts: `Admitted`,
`awaitRoom`, `unrunnable`, `execute` and `reportCache`.

```mermaid
flowchart LR
    H(["handleJob"]) --> Acq["parseJobRequest,<br/>acquirejob with<br/>retry, job.parse"]
    Acq --> Begin["Admitted.begin<br/>gate key, name,<br/>priority"]
    Begin --> BG["background tasks<br/>Renewer, CancelWatch,<br/>StopDeadline"]
    BG --> Logs["log pipeline<br/>redacting sink, spool,<br/>Live feed, StepLogs"]
    Logs --> Next(["wait for room<br/>and run, below"])
```

```mermaid
flowchart LR
    Room{"native<br/>gate?"} -->|"yes"| Await["awaitRoom<br/>Gate.start: started,<br/>wait or forced"]
    Room -->|"no"| Rep
    Await --> Rep["startReporter<br/>Postgres, if any"]
    Rep --> U{"unrunnable?<br/>trust refused or<br/>unsupported"}
    U -->|"yes"| SetUpFail(["fail in Set up job;<br/>gate learns nothing"])
    U -->|"no"| Run(["Backend.configFor,<br/>then job_steps.run<br/>section 9"])
```

```mermaid
flowchart LR
    Next["start the next<br/>Registering; log<br/>Complete job;<br/>finishReporter"] --> Keys["reportCache<br/>how many steps<br/>were replayed"]
    Keys --> Up["upload logs and<br/>summaries, alongside<br/>Live.finish"]
    Up --> Comp["completejob<br/>retry 2, 5, 10 s,<br/>then once without<br/>annotations"]
    Comp --> Tear["stop Renewer,<br/>native teardown,<br/>job-end line"]
    Tear --> EC(["endCycle: delete<br/>session and<br/>registration"])
```

## 5. Admission: the memory gate and priority

`admission.zig`, `priority.zig`. A runner asks for a job only while the machine has room for one.
The gate is checked before registering and before every poll.

```mermaid
flowchart LR
    subgraph Signals["What the gate reads"]
        Mem["MemAvailable<br/>minus reservations,<br/>floor 1536 MB"]
        PSI["PSI memory<br/>some avg10, max 10%"]
        Swap["swap growth<br/>max 64 MB/min"]
    end
    subgraph Reserved["What is reserved"]
        Polling["each polling runner:<br/>the unknown-job size"]
        Ramp["each job started<br/>in the last 120 s:<br/>its estimate"]
        Grow["of the jobs' shared total:<br/>each older job's learned size<br/>less its use, until its peak"]
        Head["the head of the<br/>waiting line"]
        Peers["other pools<br/>on the machine"]
    end
    Signals --> Decide{"decide"}
    Reserved --> Decide
    Decide -->|"room"| Open["open: register, poll"]
    Decide -->|"no room"| Held["held"]
    Held -->|"nothing running"| Forced["forced open"]
    Held -->|"resume needs<br/>256 MB more"| Decide
```

The gate learns each job's size from its own runs, keyed by the job and its trust, so an untrusted
job cannot teach a trusted job's size.

```mermaid
flowchart LR
    Leave["Gate.leave true<br/>job taken"] --> Assigned["Gate.assigned<br/>estimate from Learned"]
    Assigned --> Tick["Admission.tick, 1 s<br/>sample peaks:<br/>the job's cgroup"]
    Tick --> Ended["Gate.ended<br/>peak minus base"]
    Ended --> Skip{"replayed, refused,<br/>or OOM killed?"}
    Skip -->|"replayed or refused"| NoLearn["not learned"]
    Skip -->|"OOM"| Raise["raise the estimate"]
    Skip -->|"normal"| Learn["store in Learned,<br/>persist to disk"]
    Learn -.->|"next run of this job"| Assigned
    Raise -.-> Assigned
```

Priority (#549) decides who goes first when native jobs wait for room. Levels also set the
native cgroup's CPU and IO weights.

```mermaid
flowchart LR
    Job(["a waiting job"]) --> Policy{"policy file<br/>rule matches?"}
    Policy -->|"yes"| Lvl["its level"]
    Policy -->|"no"| Env{"env<br/>ZIG_RUNNER_PRIORITY?"}
    Env -->|"yes"| Cap["capped at env_max,<br/>or at default if<br/>not vouched for"]
    Env -->|"no"| Def["default, 4"]
    Cap --> Lvl
    Def --> Lvl
```

```mermaid
flowchart LR
    Lvl(["its level"]) --> Age["aging: +1 level<br/>per 60 s waiting"]
    Age --> Line["line order:<br/>rank, then arrival"]
    Line --> Freeze{"freeze on and<br/>PSI high?"}
    Freeze -->|"yes"| Pause["pause lower native<br/>jobs, at most 90 s;<br/>step timeouts extend"]
```

Freezing is off unless the policy turns it on (`freeze`). When it is on, `Admission.govern` runs
on every tick and makes at most one change a second. Pausing a job freezes its steps' cgroup
(`setFrozen`). The job keeps its memory and its place, but uses no CPU and takes no more memory.

```mermaid
flowchart LR
    T(["each tick,<br/>freeze on"]) --> Fix["retry failed thaws;<br/>thaw a paused job<br/>holding a lock<br/>others wait for"]
    Fix --> Exp{"a pause at<br/>90 s?"}
    Exp -->|"yes"| R1(["resume it; not<br/>paused again<br/>for 90 s"])
    Exp -->|"no"| Calm{"PSI under 10%,<br/>or nothing above<br/>it left?"}
    Calm -->|"yes"| R2(["resume the<br/>highest paused"])
    Calm -->|"no"| Pause(["pause rule,<br/>below"])
```

```mermaid
flowchart LR
    P{"PSI at 20%<br/>or more?"} -->|"no"| None(["nothing"])
    P -->|"yes"| Pick["pick the lowest<br/>level below the top;<br/>of equals, the largest"]
    Pick --> Lock{"holds a lock<br/>others wait for?"}
    Lock -->|"yes"| Later(["not now; try<br/>again later"])
    Lock -->|"no"| Frz(["freeze its<br/>steps' cgroup"])
```

Equal levels never pause each other, and the highest running job is never paused, so one job
always runs. A frozen job is thawed before it is signalled: the native backend's `abort` and
`warn` call `Gate.thaw` (a cancel, a timeout, a shutdown), which also marks the job as ending, so
`govern` never freezes it again. Time spent paused moves the step's timeout back (`Gate.pausedMs`).

Every second `sampleAndReport` ticks the gate. While jobs run or wait it writes a `health:` line:
memory, swap, PSI, reservations, and each job's size. When idle it writes only a `health: proc`
line, every 15 minutes.

## 6. Talking to GitHub

Credentials have three layers:

- `GH_TOKEN` or a GitHub App installation token manages registrations.
- An OAuth token, minted per registration, is used with the broker and the run service.
- The job's own token is used for anything about the job.

### Registering and waiting

```mermaid
sequenceDiagram
    autonumber
    participant R as runner
    participant API as api.github.com
    participant OA as OAuth
    participant BR as broker
    opt GitHub App
        R->>API: POST installation access_tokens
        API-->>R: ghs_ token, cached, renewed 5 min early
    end
    R->>API: POST generate-jitconfig
    API-->>R: runner id, encoded JIT config
    R->>OA: client_credentials, signed JWT
    OA-->>R: access token, re-minted every 10 min
    R->>BR: POST session
    BR-->>R: sessionId
    loop until a job, a stop, or a held gate
        R->>BR: GET message, status Online
        BR-->>R: 202, or RunnerJobRequest
    end
```

### Running the job

```mermaid
sequenceDiagram
    autonumber
    participant R as runner
    participant RS as run service
    participant RES as results
    participant BLOB as blob store
    participant WS as log feed
    R->>RS: POST acquirejob
    RS-->>R: job definition, job token
    par every 60 s
        R->>RS: POST renewjob
    and every 500 ms
        R->>RES: WorkflowStepsUpdate
        R->>WS: live log lines
    and as each step ends
        R->>RES: GetStepLogsSignedBlobURL
        R->>BLOB: PUT step log
        R->>RES: CreateStepLogsMetadata
    end
```

A `CancelWatch` long-polls the broker with status `Busy` for the whole job, waiting for a
`JobCancellation` (section 12).

### Finishing

```mermaid
sequenceDiagram
    autonumber
    participant R as runner
    participant RES as results
    participant BLOB as blob store
    participant RS as run service
    participant BR as broker
    participant API as api.github.com
    R->>RES: signed URLs for the job log, summaries
    R->>BLOB: PUT
    R->>RES: metadata
    R->>RS: POST completejob: conclusion, outputs, step results
    R->>BR: DELETE session
    R->>API: DELETE runner registration
```

Retries are per call, and honour `Retry-After` and `X-RateLimit-Reset` up to 60 s:

- **acquirejob**: 0.5 to 8 s.
- **completejob**: 2, 5 and 10 s, then once more without annotations.
- **uploads**: 1 to 8 s within 30 s. They never block completion.
- **a failed cycle**: backs off from 5 to 300 s.

A request that may have been sent with no answer back is re-sent once only if it is safe to repeat
(`broker.Resend`).

The runner parses `should_acknowledge` from the job message, but never calls
`runservice.acknowledge`: the function exists and has no caller.

## 7. Talking to Gitea and Forgejo

`gitea/`. Calls are Connect-JSON RPCs to `/api/actions/runner.v1.RunnerService/<Method>`. Unlike
GitHub there is one lasting registration and no session, OAuth, acquire, renew or results service.
`UpdateTask` acts as heartbeat, cancel channel and completion.

```mermaid
flowchart LR
    Start(["giteaMain"]) --> State{"saved state<br/>for this URL?"}
    State -->|"yes"| Declare["Declare<br/>version, labels"]
    Declare -->|"unauthenticated"| Register
    State -->|"no"| Register["Register with the<br/>registration token, or<br/>itself with an access token;<br/>save state, 0600"]
    Declare --> Slots(["N poller slots,<br/>one registration"])
    Register --> Slots
```

```mermaid
flowchart LR
    Slot(["each slot"]) --> Gate{"gate open?"}
    Gate -->|"no"| Wait["admit"] --> Gate
    Gate -->|"yes"| Fetch["FetchTask<br/>tasksVersion"]
    Fetch -->|"no task"| Pace["back off<br/>2 s to 60 s, jitter"] --> Gate
    Fetch -->|"task"| Convert(["convert and run, below"])
```

```mermaid
flowchart LR
    T(["task"]) --> Conv["fromWire, fromTask<br/>one job's YAML,<br/>expressions rewritten,<br/>job token"]
    Conv -->|"unreadable"| FailT(["report a<br/>failed task"])
    Conv --> Run["same executor as<br/>GitHub; native opens<br/>nftables holes to<br/>the instance"]
    Run --> Pump["Reporter.pump, 1 s<br/>UpdateLog rows,<br/>UpdateTask state"]
    Pump --> Fin["Reporter.finish<br/>last UpdateLog, summary<br/>on Forgejo, final<br/>UpdateTask"]
```

The runner enforces `timeout-minutes` itself on Gitea (`run.JobTimeout`). A result in an
`UpdateTask` answer that the runner did not send is the instance cancelling the job.

## 8. Trust

`trust.zig` `verdict`. Unset trusted refs trust nothing. The trust decision flows into five places.

```mermaid
flowchart LR
    Refs{"refs<br/>set?"} -->|"yes"| Ev{"event<br/>listed?"}
    Ev -->|"yes"| Ref{"github.ref<br/>listed?"}
    Ref -->|"yes"| Next(["workflow check,<br/>below"])
    Refs -->|"no"| No(["refused,<br/>reason named"])
    Ev -->|"no"| No
    Ref -->|"no"| No
```

```mermaid
flowchart LR
    WF{"workflow_ref's<br/>ref listed?"} -->|"yes"| V{"neither list<br/>a bare *?"}
    WF -->|"no"| No(["refused,<br/>reason named"])
    V -->|"yes"| Vouched(["trusted and<br/>vouched for"])
    V -->|"no"| Trusted(["trusted, not<br/>vouched for"])
```

```mermaid
flowchart LR
    V(["vouched for?"]) --> Backend["native config:<br/>unvouched runs natively<br/>only with job limits"]
    V --> Cache["cache scope:<br/>repo, or untrusted<br/>for others and fork PRs"]
    V --> GateKey["gate key:<br/>sizes learned apart"]
    V --> Prio["priority env cap"]
    V --> Api["Docker API:<br/>none for the untrusted<br/>scope, unless opted in"]
```

A refused job fails in "Set up job" with the reason in its log.

## 9. Running a job's steps

`steps.zig` `run`. Whether the native backend can run the job is decided once, before any step:
`Backend.unsupported` checks the job, and `docker_action.unsupported` pulls its `docker://` steps'
images. A fetched Docker action's Dockerfile is judged when the base fetches the job's actions
(`native/actions.zig`).

```mermaid
flowchart LR
    Run(["run"]) --> Can{"native can<br/>run this job?<br/>Backend.unsupported,<br/>docker_action.unsupported"}
    Can -->|"no"| F(["failNotNative<br/>fails in Set up job:<br/>this job cannot run<br/>natively: why"])
    Can -->|"yes"| RN(["runNative<br/>Backend.init,<br/>runSteps"])
```

`runStepsPaused` is the job's backbone.

```mermaid
flowchart LR
    Ev["Evaluator.init<br/>step cache on unless<br/>services or opted out"] --> Plan["basePlan<br/>image, provisioning,<br/>Zig seed, cache volumes<br/>and their scope"]
    Plan --> Base["base container<br/>Backend.base"]
    Base --> X["execFor<br/>builds the Exec;<br/>Watch starts"]
    X --> Phases(["phases, below"])
```

```mermaid
flowchart LR
    SU["Set up job<br/>log the set-up,<br/>defaults.run, fetch<br/>every action"] -->|"an action<br/>unresolved"| F(["Set up fails;<br/>no step runs"])
    SU --> C{"container or<br/>services?"}
    C -->|"yes"| Init["Initialize containers<br/>pull, start services,<br/>bind them to the job"]
    Init -->|"fails"| F2(["no step runs;<br/>job failed"])
    Init --> Pre
    C -->|"no"| Pre["pre steps<br/>node pre, docker<br/>pre-entrypoint,<br/>composite pres"]
    Pre --> Main(["main steps<br/>runStep each,<br/>section 10"])
```

```mermaid
flowchart LR
    Posts["post steps<br/>in reverse order,<br/>each its own log step"] --> Stop["Stop containers<br/>print service logs"]
    Stop --> Fin["finish<br/>failed if a step failed<br/>without continue-on-error;<br/>a failed post fails it;<br/>a cancel cancels it"]
    Fin --> Out["job outputs<br/>secret-bearing ones<br/>dropped; environment url"]
    Out --> Res(["Result to<br/>handleJob"])
```

Log step 0 is "Set up job" and steps 1 to n are the job's own. Pre, post, "Initialize containers"
and "Stop containers" are extra log steps numbered after them, as are the operator's job hooks when
they are set (`steps/hooks.zig`): "Set up runner" comes before "Initialize containers", and "Complete
runner" after "Stop containers", also when the job ended early. A started hook that fails fails the
job, and the containers are not started (docs/OPERATIONS.md, "Job hooks").

## 10. Running one step

`steps.zig` `runStep`.

```mermaid
flowchart LR
    S(["runStep"]) --> Env["render the step env<br/>cancel requested?<br/>mark it"]
    Env -->|"error"| Fail(["failed, continue-<br/>on-error ignored"])
    Env --> Cond{"if: holds?<br/>default success,<br/>false once failed<br/>or cancelled"}
    Cond -->|"no"| Skip(["skipped"])
    Cond -->|"yes"| Opts["continue-on-error,<br/>timeout-minutes,<br/>survives a cancel?"]
    Opts --> Kind(["run by kind, below"])
```

```mermaid
flowchart LR
    K{"step kind"} -->|"run:"| Script["prepareScript<br/>shell, workdir;<br/>execScript"]
    K -->|"actions/checkout"| Co["built-in checkout<br/>fetch the repo;<br/>no-op post queued"]
    K -->|"docker://"| Img["runImageStep"]
    K -->|"uses: action"| Load["loadFor<br/>remote: fetch tree and<br/>action.yml; local: from<br/>the workspace"]
    Load --> In["resolveInputs<br/>with:, else defaults"]
    In --> U{"runs.using"}
    U -->|"node"| JS["runJs<br/>Bun, or Node when<br/>Bun refuses; queue post"]
    U -->|"docker"| Dk["runDocker<br/>pull or build image;<br/>queue post-entrypoint"]
    U -->|"composite"| Cp["runCompositeStep<br/>each nested step,<br/>depth at most 9"]
```

```mermaid
flowchart LR
    I{"watch.end:<br/>interrupted?"} -->|"timeout"| TO["timed out after<br/>N minutes:<br/>a failure"]
    I -->|"cancel"| CA(["The operation<br/>was canceled"])
    I -->|"the runner failed"| EF(["job ends now:<br/>the sandbox or an<br/>image failed"])
    I -->|"no"| Rec["recordOutcome<br/>success or failure"]
    TO --> Rec
    Rec --> JF{"failed, no<br/>continue-on-<br/>error?"}
    JF -->|"yes"| Mark(["job_failed;<br/>step-end line"])
    JF -->|"no"| Line(["step-end line"])
```

"The runner failed" is `error.RunnerFailed`: the sandbox
could not start, or an image could not be had. The step and the job fail with why.

The `Evaluator` carries what one step leaves for the next: `GITHUB_ENV` and `GITHUB_PATH` changes,
which apply from the next exec, each step's outputs and outcome, and whether the job has failed or
been cancelled.

## 11. Logs, workflow commands and masking

Every step runs one generated shell script (`scripts.stepScriptFc`): markers, file commands and
the shell are the script's, so the sandbox only has to run it and return its lines, exit code and
combined file-command file.

```mermaid
flowchart LR
    Scr["stepScriptFc<br/>exec 2>&1, a begin<br/>marker, the script in<br/>its shell, file commands<br/>combined into all_n"] --> BE["the sandbox<br/>runs it"]
    BE --> Attr["JobLog<br/>lines to steps<br/>by marker"]
    Attr --> Cmd["stepOutput<br/>workflow commands,<br/>matchers"]
    Cmd --> Sink["sink redacts every<br/>line: console,<br/>Postgres, Live, logs"]
```

```mermaid
flowchart LR
    L(["a line"]) --> P{"workflow<br/>command?"}
    P -->|"add-mask"| M["every form of the<br/>value joins the<br/>redact set"]
    P -->|"group, endgroup"| G["fold the log"]
    P -->|"error, warning,<br/>notice"| A["annotation"]
    P -->|"add-matcher,<br/>remove-matcher"| PM["problem matchers"]
    P -->|"stop-commands"| SC["ignore commands<br/>until the token"]
    P -->|"set-output,<br/>save-state"| Leg["legacy outputs, state"]
    P -->|"set-env, add-path"| Un["only with<br/>ACTIONS_ALLOW_<br/>UNSECURE_COMMANDS"]
    P -->|"no"| Mt["problem matchers,<br/>then the log"]
```

After each exec, `Exec.collect` reads the combined file-command file. A file that is broken or not
whole fails the step.

```mermaid
flowchart LR
    C(["Exec.collect"]) --> Rp{"served from<br/>cache?"}
    Rp -->|"yes"| Replay["replay the recorded<br/>output into the log"]
    Rp -->|"no"| FC
    Replay --> FC["file commands"]
    FC --> O["GITHUB_OUTPUT<br/>step outputs"]
    FC --> E["GITHUB_ENV<br/>blocked names refused"]
    FC --> Pa["GITHUB_PATH"]
    FC --> Su["GITHUB_STEP_SUMMARY<br/>size-limited"]
    FC --> St["GITHUB_STATE<br/>for the post"]
```

Masking happens in the sink, so every line is redacted on its way out. What leaves the runner
outside the log is checked too: step names, job outputs and the environment URL.

## 12. Cancellation

Every source of a cancel goes through one `Cancel` object. It holds a hard deadline; the earliest
deadline wins, and a later request can only bring it forward.

```mermaid
flowchart LR
    GH["GitHub JobCancellation<br/>deadline: max of grace<br/>and 60 s, minus 15 s"] --> C
    Lost["renewjob 404<br/>job lost"] --> C
    Sig["SIGTERM, then<br/>stop_grace_secs:<br/>60 s more"] --> C
    Gt["Gitea: a result the<br/>runner did not send,<br/>or its own timeout"] --> C
    C{{"Cancel<br/>requested, hard<br/>deadline, reason"}} --> Wt(["Watch, below"])
```

```mermaid
flowchart LR
    W["Watch<br/>every 200 ms"] --> Sv{"step survives<br/>a cancel? if:<br/>always or cancelled"}
    Sv -->|"yes"| Keep["keeps running<br/>until the hard<br/>deadline"]
    Sv -->|"no"| Lad["SIGINT, SIGTERM<br/>7.5 s later, kill<br/>2.5 s after; squeezed<br/>to fit the deadline"]
    Lad --> After(["later plain steps<br/>skip; job canceled"])
```

A step's own `timeout-minutes` stops it through the same ladder. Time a step spent paused by the
priority freeze is added to its timeout.

## 13. The native backend

`native/`. The runner runs steps itself: overlayfs over stored layers, Linux namespaces, cgroup v2
and seccomp, with no runc or containerd. See also [native-backend.md](native-backend.md).

### Setting up a job

```mermaid
flowchart LR
    I["Backend.init<br/>secure the store,<br/>sweep dead jobs,<br/>lock jobs/id"] --> R{"root?"}
    R -->|"yes"| Net["job network<br/>slot lock, nftables,<br/>native-net helper"]
    R -->|"no"| Cg
    Net --> Cg["job cgroup;<br/>Docker API if on"]
    Cg --> B["Backend.base<br/>image, cache volumes,<br/>base env, actions"]
    B --> Key(["base layer,<br/>keyed and published"])
```

### One step

```mermaid
flowchart LR
    E["execScript<br/>env, mounts,<br/>the shared script"] --> K["keyFor<br/>parent key, script,<br/>stable env, user,<br/>workdir, files"]
    K -->|"no key: always-run<br/>or a secret file"| Run
    K --> Cl["claimKey<br/>lock the key,<br/>Store.open"]
    Cl -->|"hit"| Hit(["link the stored layer;<br/>replay its log and<br/>file commands"])
    Cl -->|"miss"| Run["run in a sandbox"]
    Run --> Pub(["publish the layer"])
```

A key chains every layer under it, down to `belowKey`: the store format, trust scope,
repository, rootfs, user namespace mode, binds, seeds and container options. When a step misses,
`key_diff` explains which part changed ("Not replayed: ...").

### The sandbox

`sandbox.run` starts the runner's own binary as `zig-runner native-step`. Its spec arrives as one
JSON line on stdin, which stays open as a lifeline: when it closes, the step is killed.

```mermaid
flowchart LR
    Sp["sandbox.run<br/>spec on stdin"] --> Cg["join the job's<br/>steps cgroup"]
    Cg --> Us{"root?"}
    Us -->|"yes"| Map["slot's 65536 ids,<br/>idmapped lowers,<br/>job netns"]
    Us -->|"no"| Own["own user namespace,<br/>one id"]
    Map --> Ov["overlayfs<br/>new upper over job<br/>layers, seeds, rootfs"]
    Own --> Ov
    Ov --> Next(["into the step,<br/>below"])
```

```mermaid
flowchart LR
    Un["unshare mount, pid,<br/>uts, ipc; secrets<br/>tmpfs"] --> Init["stepInit<br/>/dev, /proc, read-only<br/>/sys, masked paths,<br/>pivot_root"]
    Init --> Hard["drop capabilities,<br/>seccomp allow list,<br/>setuid, no_new_privs"]
    Hard --> Exe["execve the script"]
    Exe --> Sup(["supervised:<br/>signals relayed,<br/>exit code back"])
```

### Publishing a layer

```mermaid
flowchart LR
    Ok{"exit 0, keyed,<br/>small log, no Docker<br/>API use?"} -->|"no"| Priv(["kept for this<br/>job only"])
    Ok -->|"yes"| Can["canonicalize<br/>ids back to 0-65535"]
    Can --> Stg["stage<br/>layers/.tmp-key"]
    Stg --> Sy["sync: fsync, syncfs,<br/>or deferred to<br/>the job's end"]
    Sy --> Mv["renameat2<br/>NOREPLACE into<br/>layers/key"]
    Mv --> Idx(["key_diff index"])
```

The store's locking, deferred sync and eviction are modelled in SPIN under `proofs/spin/`.

### Pulling an image

```mermaid
flowchart LR
    Ref["parseRef"] --> Known{"digest<br/>known?"}
    Known -->|"yes"| Use(["use it,<br/>no network"])
    Known -->|"no"| Tag{"tag cached<br/>within 300 s?"}
    Tag -->|"yes"| Use
    Tag -->|"no"| Man["manifest<br/>401 challenge, then<br/>Bearer or Basic"]
    Man --> Plat["pick linux/amd64<br/>or arm64"]
    Plat --> Unp(["unpack, below"])
```

```mermaid
flowchart LR
    Bl["blobs in parallel<br/>digest and size<br/>checked"] --> Ap["layer.apply<br/>gzip or zstd, tar;<br/>no escapes, whiteouts"]
    Ap --> Root["rootfs and<br/>config.json"]
    Root --> Prov{"default image?"}
    Prov -->|"yes"| Pv(["provision: a keyed<br/>step, or pull the<br/>prebuilt image"])
    Prov -->|"no"| Done(["ready"])
```

If the registry is down when a tag is due a check, the cached image is reused for up to a day. A tag
that moved is never stood in for.

### Keeping the store in bounds

```mermaid
flowchart LR
    Rep["after the job is<br/>reported: collector"] --> Clean["Store.collect<br/>drop dead, staged<br/>and broken entries"]
    Clean --> LRU["layers past 10 GB<br/>least recently used:<br/>rename .dead, delete<br/>off the job path"]
    LRU --> Ev["evict.run<br/>volumes past 16 GB,<br/>images and seeds<br/>past 8 GB"]
    Ev --> Fl(["under 10% disk free:<br/>layers, blobs, then<br/>anything idle an hour"])
```

### The job's network

Root runners only. A rootless runner shares the host's network.

```mermaid
flowchart LR
    Job["job netns<br/>10.211.0.0/16"] --> Br["bridge zr0<br/>ports isolated,<br/>IP and MAC pinned"]
    Br --> Fw{"nftables<br/>forward"}
    Fw -->|"internet"| Up(["uplink,<br/>masqueraded"])
    Fw -->|"DNS"| Ns(["the job's nameservers,<br/>any interface"])
    Fw -->|"Gitea or Forgejo<br/>instance"| In(["allowed"])
    Fw -->|"private, CGNAT,<br/>link-local, Azure<br/>wire server"| Dr(["dropped unless<br/>EGRESS_ALLOW"])
```

The host itself answers the job only for replies, DNS and the instance's port. Ports a job
publishes go through a relay helper (`forward.zig`, `publish.zig`), bound to 127.0.0.1 by default,
not DNAT.

### Services, Docker actions and the Docker API

```mermaid
flowchart LR
    Svc["services<br/>long-lived sandboxes<br/>in the job's netns"] --> Hc["health.supervise<br/>health command, or<br/>a port probe"]
    DA["Docker actions"] --> Pb{"image or<br/>Dockerfile?"}
    Pb -->|"image"| Pull["pull"]
    Pb -->|"Dockerfile"| Bld["dockerfile.build<br/>each instruction<br/>keyed and stored"]
    Api["Docker API<br/>a socket per job"] --> Ans["docker_api.endpoints<br/>(docker-api.md,<br/>What is served);<br/>BuildKit over h2c;<br/>the rest 501"]
    Ans -->|"POST /build"| AB["api_build.Builds<br/>one build at a time,<br/>stopped with its step"]
    AB --> Bld
    Ans -->|"create, start"| AR["api_run.Runs<br/>a sandbox per container,<br/>killed with the job"]
```

What the API answers is listed once, in [docker-api.md, "What is served"](docker-api.md#what-is-served).
A container the API starts (`docker run`, `docker create` and `start`) is a sandbox like a
service's: a fresh overlay on its image's layers, the job's ids, capabilities and seccomp filter,
the job's network namespace, its processes in the job's cgroup. It has no Docker socket and none of
the job's volumes. It runs on a thread of the runner's until it ends, past the step that started it
(`docker run -d`), and the job's end kills whatever is still running, waits for it, and only then
takes the job's cgroup and directory (`docker_containers.Table.stopAll`, first in the teardown). Its
stdout and stderr are kept apart (stderr through a FIFO the sandbox's helper opens) in a log in
Docker's multiplexed format, which `docker logs` and `docker run`'s attach read back. Its options
are each carried out or refused by name (`docker_containers.parseCreate`): privileged, the host's
network, devices and added capabilities are never given; bind mounts, volumes, a TTY, stdin and
other networks are answered 501 until a later stage.

A Dockerfile build reads its context and `COPY` sources through `layer_view`, which merges the
layers read-only, the way overlay does, without mounting them: a rootless runner can't mount, and
reading a few files is cheaper than a mount. A Docker action's build context is opened this way
(`docker_action.openContext`), and `dockerfile.zig` digests what it reads into each instruction's
key. Symlinks in a layer resolve inside the view, never on the host.

### Root or rootless

```mermaid
flowchart LR
    U{"euid 0?"} -->|"yes"| M["mapped<br/>id range per slot,<br/>own netns, cgroups"]
    U -->|"no"| A{"AppArmor restricts<br/>user namespaces?"}
    A -->|"yes"| Inh["inherited<br/>launched under<br/>unshare --user"]
    A -->|"no"| Self["self<br/>the helper makes<br/>its own"]
    Inh --> RL(["rootless: no services,<br/>ports, untrusted jobs<br/>or provisioning;<br/>such a job fails in<br/>Set up job"])
    Self --> RL
```

## 14. The network library

All production HTTP, WebSocket and Postgres TLS goes through `zr-net`, a Rust crate (`runner/rust/
zr-net`: hyper, rustls, tokio-tungstenite) behind a C ABI. See [rust-net.md](rust-net.md).

```mermaid
flowchart LR
    Callers["callers<br/>broker.request, auth,<br/>jitconfig, results,<br/>registry, oci pulls"] --> NC["net_client.zig<br/>fetch, open,<br/>Stream, Ws"]
    NC --> FFI["C ABI<br/>zr_net_call_start, ..."]
    FFI --> Rust["zr-net<br/>hyper, rustls, tokio;<br/>pool, redirects,<br/>proxies, keepalive"]
    Rust -.->|"socketpair fd<br/>readable"| NC
    NC --> Log(["one request: line<br/>timings, rate limits"])
```

Postgres TLS is the exception: `tls_stream.zig` drives a sans-IO rustls handle, and Zig keeps the
socket.

## 15. Where things live

| Area | Files |
| --- | --- |
| Start-up, flags, configuration | `main.zig`, `config.zig` |
| Pool, slots, cycles | `loop.zig` |
| One job: acquire, renew, cancel, report | `loop/job.zig`, `loop/exchange.zig`, `loop/upload.zig`, `live.zig` |
| Memory gate, priority, health line | `admission.zig`, `priority.zig`, `proc_stats.zig` |
| Metrics for Prometheus | `metrics.zig` |
| Trust | `trust.zig` |
| GitHub protocol | `github/` (`jitconfig`, `app`, `auth`, `broker`, `runservice`, `results`, `feed`, `ratelimit`) |
| Gitea and Forgejo | `gitea/` (`client`, `poller`, `task`, `job`, `run`, `report`, `reach`) |
| Job and step execution | `steps.zig`, `steps/` (`set_up`, `Evaluator`, `Exec`, `scripts`, `actions`, `js`, `docker`, `checkout`, `services`) |
| Expressions, contexts | `expr.zig`, `context.zig` |
| Logs, commands, masking | `steps/JobLog.zig`, `commands.zig`, `matcher.zig`, `redact.zig`, `sink.zig`, `pgsink.zig` |
| Native: job and step | `native/Backend.zig`, `native/sandbox.zig`, `native/seccomp.zig`, `native/cgroup.zig` |
| Native: store and eviction | `native/Store.zig`, `native/evict.zig`, `native/reaper.zig`, `native/collector.zig`, `native/volumes.zig` |
| Native: images | `native/oci/`, `native/images.zig`, `native/dockerfile.zig`, `native/docker_action.zig` |
| Native: network | `native/net.zig`, `native/nft.zig`, `native/forward.zig`, `native/publish.zig`, `native/dns_probe.zig` |
| Native: services, Docker API | `native/services.zig`, `native/health.zig`, `native/docker_api.zig`, `native/api_build.zig`, `native/docker_images.zig`, `native/docker_containers.zig`, `native/api_run.zig`, `native/buildkit.zig`, `native/h2.zig`, `native/protobuf.zig` |
| Network library | `net_client.zig`, `zr_net.zig`, `tls_stream.zig`, `runner/rust/zr-net` |
