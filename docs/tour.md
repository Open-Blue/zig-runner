# A tour: one job, from the queue to the green tick

You know GitHub Actions from the outside: you push, and a tick appears. This page shows what
happens in between, one stop at a time, and names the file to open at each. You need no Zig.

The words in bold at first use are explained in [the docs' index](README.md).

## Reading Zig, in five lines

- `try f()` calls `f`, and if it fails, passes the error up.
- `defer` runs a line when the function ends, however it ends.
- `?T` is a value that may be missing; `if (x) |v|` uses it when it is there.
- A file named with a capital, like `Backend.zig`, is a type. The functions in it are its methods.
- Tests sit at the bottom of the file they test. They are often the best examples of its use.

Files are long. Search for the function names below rather than reading from the top.

## The workflow

```yaml
on: push
jobs:
  build:
    runs-on: [self-hosted]
    steps:
      - uses: actions/checkout@v4
      - id: ver
        run: echo "version=$(cat VERSION)" >> "$GITHUB_OUTPUT"
      - run: echo "Building ${{ steps.ver.outputs.version }}"
```

```mermaid
flowchart LR
    GH["GitHub"] -->|"job"| Loop["loop.zig<br/>waits"]
    Loop --> Job["loop/job.zig<br/>one job"]
    Job --> Steps["steps.zig<br/>each step"]
    Steps --> Native["native/<br/>sandbox, layers"]
    Steps -->|"log"| Sink["sink.zig<br/>masks secrets"]
    Sink --> GH
    Job -->|"result"| GH
```

## 1. Waiting for a job

Open [loop.zig](../runner/src/loop.zig) and find `cycle`, then `listen`.

One process holds a **pool** of runners. Each registers with GitHub for a single job, then asks
"anything for me?" in a request that GitHub holds open until there is. This is called long polling.
The runner always calls GitHub, never the other way round, so the machine needs no open port.

A runner asks only while the machine has memory for one more job.
[admission.zig](../runner/src/admission.zig) decides that.

## 2. Taking it

Open [loop/job.zig](../runner/src/loop/job.zig) and find `handleJob`. It reads like a summary of
this page.

It claims the job and gets its definition: the steps, the secrets, and a token that works only for
this job. [job.zig](../runner/src/job.zig) turns that into a `Job`. Two small tasks then run beside
the job: `Renewer` tells GitHub that the runner is still alive, and `CancelWatch` listens for
someone pressing "Cancel workflow".

## 3. Should it run here?

Find `unrunnable` in the same file. [trust.zig](../runner/src/trust.zig) compares the job's branch
and event with what the operator allows. In [steps.zig](../runner/src/steps.zig), `run` then asks
whether the machine can do everything the job wants.

A "no" fails the job in "Set up job", with the reason in its log. The runner never drops an option
it cannot carry out: a job that ran a little differently from its workflow would be harder to
understand than one that failed.

## 4. Somewhere to run

Open [native/Backend.zig](../runner/src/native/Backend.zig) and find `base`.

It gets the **image**, the files the job starts from: a Linux system with the usual tools. It then
adds the workspace directory. No container engine is involved. The runner downloads and unpacks
images itself, in [native/oci/](../runner/src/native/oci).

## 5. The first step: checkout

Back in `steps.zig`, find `runStep`. Every step passes through it. It works out the step's `env:`,
then its `if:`, and then runs the step by kind: a script, a checkout, or an action.

`actions/checkout` is built in: `prepareCheckout` fetches the commit with git and leaves the files
as a **layer**. A layer is just the files that one step added or changed. The job's filesystem is
the image with the layers so far stacked on top.

## 6. The second step: a script and its output

Three things happen here, in three files.

**The script is wrapped.** `stepScriptFc` in
[steps/scripts.zig](../runner/src/steps/scripts.zig) puts a few lines around yours. They create the
file behind `$GITHUB_OUTPUT` and collect it afterwards.

**It runs in a sandbox.** Open [native/sandbox.zig](../runner/src/native/sandbox.zig) and find
`runStep`, then `stepInit`. The runner starts a second copy of itself, which asks the Linux kernel
for a private view of the machine: its own processes, its own mounts, few privileges. Then it starts
your script. This is what a container is, without the engine around it.

**The output is read.** `collect` in [steps/Exec.zig](../runner/src/steps/Exec.zig) reads the
collected file and finds `version=1.4.0`. From now on, `steps.ver.outputs.version` has a value.

## 7. The third step: an expression

`${{ steps.ver.outputs.version }}` is an **expression**. [expr.zig](../runner/src/expr.zig) works it
out before the script starts, so the shell only ever sees `echo "Building 1.4.0"`.

## 8. The log on the way out

Each line a step prints goes through `stepOutput` in
[steps/JobLog.zig](../runner/src/steps/JobLog.zig), which acts on lines such as `::error::`. It then
goes to [sink.zig](../runner/src/sink.zig), which replaces every secret with `***`. All of a job's
lines pass that one place, so no step can skip it. [live.zig](../runner/src/live.zig) sends them to
the page you are watching.

## 9. The green tick

`finishJob` in `steps.zig` runs what is left to do after the steps, and decides whether the job
passed. Back in `handleJob`, the runner uploads the logs and calls `completeJobWithRetry`. That call
is the green tick.

Only then does it clean up, so you don't wait for it. The runner's next registration began as soon
as the steps ended, so it is soon back at stop 1.

## Run it again: the cache

Press "Re-run jobs" and the same steps finish almost at once. Find `keyFor` and `claimKey` in
`Backend.zig`.

Each step has a key: a hash of the layer below it, its script and its environment. If the store has
a layer under that key, nothing runs. The runner takes the stored layer and log instead, which is
called a **replay**. A new commit changes the checkout's layer, and so the key of every step after
it.

A script's key also holds the workflow run and the day. A script can ask the network, and an audit
or an install from last week must not answer for today. So steps replay when you press "Re-run
jobs" on the same day (UTC), and a new run always runs them.

Some steps never replay: one that failed, one that uses a secret, or one that reads something
different in every run, such as `GITHUB_RUN_ID`. Nor does any step after one of those, except after
a JavaScript action such as `actions/setup-go` that left the same files as last time and could
change nothing else ([decision 8](decisions/0008-step-key-is-its-inputs.md)).

When in doubt the runner runs the step. The cost of that mistake is time. The cost of the other
would be a wrong result.
[native/Store.zig](../runner/src/native/Store.zig) keeps the layers.

## Where to go next

- [The docs' index](README.md): every part of the runner, its files, and the decisions behind it.
- [CONTRIBUTING.md](../CONTRIBUTING.md): build it, run the tests, and a place to start for the usual
  kinds of change.
