# Contributing

Thanks for helping. This page covers setting up, making a change, and how a change reaches a
release. The CI pipeline itself is in [docs/CI.md](docs/CI.md).

Everyone taking part follows the [code of conduct](CODE_OF_CONDUCT.md) (the Contributor Covenant
2.1). Report a conduct problem privately, as it says.

Report a vulnerability privately, as [docs/SECURITY.md](docs/SECURITY.md) says, not in an issue.
Report a bug in an issue (its form asks for these) with the runner's version, the forge, whether it
runs as root or rootless, what the job did, and the runner's log around it, with secrets removed.

## Set-up

You need:

- The project's Zig (`minimum_zig_version` in `runner/build.zig.zon`) first on `PATH`, or
  `ZIG=/path/to/zig`. `.github/scripts/install-zig.sh` installs it, checked, and prints where. The
  build fetches its own Rust toolchain ([docs/rust-net.md](docs/rust-net.md)).
- Docker, for the overlayfs test run (the pre-push hook's "tests on overlayfs").
- Optional, for the hooks when the matching files change: Go (actionlint and the Go tools), python3
  with venv (zizmor), and `spin` (the store's and the release pipeline's models).

Build and test:

```sh
cd runner
zig build test
```

`.github/scripts/zig-test.sh` runs the same tests the way CI does, by calling the compiler
directly. `ZIG_TEST_FILTER="native eviction"` runs a subset, and `ZIG_TEST_PART=K/N` one part of N.

`ZIG_TEST_TIMES=1` prints every test's wall time (longest first), each shard's busy time and the
tests' summed time before the totals line; `ZIG_TEST_SHARDS=4` sets the number of shards (CI's Pi
has 4 cores). Measure with both, and say the machine's load. Each run keeps its tests' times in
`runner/.zig-cache/test-times`, and the next starts the longest first; delete the file to measure a
run that starts without them, as on CI's hosted runners.

Exhaustive sweeps run sampled by default, so that a test run stays short: the allocation-failure
tests (`runner/src/testing/alloc_failures.zig`) fail the first and last allocations of a run and, of each
place that allocates (told by its call stack), its first visits, then every power of two, and its
last; the bit-flip fuzz tests flip every bit of a seed's header and end and every 7th between; the
two long eviction tests and the many-entries hashFiles test use smaller trees (the eviction ones with
a clock that stands still, so that a pass removes the same on every machine). `ZIG_TEST_FULL=1` runs
every allocation, every bit and the full-size trees: do it after changing code such a test covers
(`ZIG_TEST_FULL=1 zig build test`, or through `.github/scripts/zig-test.sh`). The nightly's "Tests,
every sweep in full" job (`.github/workflows/analysis.yml`) runs it, so what a pull request's
sampled run skips is checked in full that night. A new sweep of this
kind should take its samples from `alloc_failures.zig` (`full()`, `sampledIndex`) and say what it
skips. Waits on a deadline in a test (a pass of the eviction, a peer that never answers) are bounded
by what the code guarantees (a count of passes, a short deadline for the silent request and a long
one for the answered), never by a wall-clock allowance: a machine at load 30 runs those out.

Tests that need something extra skip without it and say why:

- **Native backend tests** need user namespaces. On Ubuntu 23.10 and later, AppArmor's
  `kernel.apparmor_restrict_unprivileged_userns=1` stops them, and they skip with `this machine
  cannot make a native step's sandbox (native step: open a user namespace map failed ...)`: 158 of
  them on Ubuntu 26.04. The README's AppArmor profile covers only `/usr/local/bin/zig-runner`, not
  the test binary, so lift the restriction for the run, as CI does, and set it back after:
  `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0`, then `=1`. A few more need a
  delegated cgroup: `ZIG_RUNNER_TEST_CGROUP=self systemd-run --user --scope -p Delegate=yes zig
  build test`. Ubuntu's user manager delegates only `cpu memory pids`, not `cpuset`, and there the
  `--cpuset-cpus` test fails instead of skipping. Some need root (`ZIG_TEST_NATIVE_AS_ROOT=1`); run
  those in a privileged container with a memory cap (`docker run --privileged --memory=6g
  --memory-swap=6g`), one at a time, as CI's "Root tests" jobs do, or on a machine you
  can lose, as `.github/scripts/fresh-install.sh` does, from `runner/`:

  ```sh
  ZIG_RUNNER_REQUIRE_NATIVE=1 ZIG_TEST_NATIVE_AS_ROOT=1 ZIG_TEST_PART=1/2 ../.github/scripts/zig-test.sh
  ZIG_RUNNER_REQUIRE_NATIVE=1 ZIG_TEST_NATIVE_AS_ROOT=1 ZIG_TEST_PART=2/2 ../.github/scripts/zig-test.sh
  ```

  The script runs the tests under `sudo` itself. On a 4-vCPU, 5.9 GB VM the two parts took 15
  minutes together ([docs/OPERATIONS.md](docs/OPERATIONS.md), "A fresh install").
- **Database tests** run when `PG*` or `ZIG_TEST_PG_URL` point at a Postgres.

## Git hooks

`.githooks` runs CI's pull-request checks before code leaves your machine. Turn them on once per
clone:

```sh
git config core.hooksPath .githooks
```

Until you do, `zig build` and `zig build test` print a one-line note saying so (silent in CI).

- **pre-commit** refuses a commit on `main`, checks that what is staged holds no secret (gitleaks,
  with CI's `.gitleaks.toml`; skipped with a note when gitleaks is not installed), and formats what
  is staged (`zig fmt`, `gofmt`, `shfmt`), staging the fix, and runs actionlint on staged workflows.
  A file with edits you have not staged keeps them as they were: only its staged content is
  formatted, and the hook says so. When Zig is staged it also runs the quick checks pre-push would
  fail on: the unsafe constructs ratchet (on the staged content) and ZLint (which reads the working
  tree); when the hooks are staged, that `lefthook.yml` is current. Each takes under a second.
- **pre-push** checks exactly the commits being pushed, in a temporary worktree. Always: the branch
  name's prefix, `zig fmt`, GitHub's expression cases, the build and tests, and the unsafe
  constructs ratchet. When runner code changed: the tests again on overlayfs (in Docker) and ZLint.
  When the matching files changed: actionlint, zizmor and the required check names;
  shellcheck and shfmt; hadolint; `gofmt` and `go vet`;
  SPIN (`spin.sh` runs as many configurations at once as the cores and memory it is given allow,
  cgroup limits included; `SPIN_JOBS=N` fixes the number). A small change takes under a minute; one
  of docs or comments alone skips the slow checks ([docs/CI.md](docs/CI.md), "Docs-only changes").

The checks are listed once, in [`.githooks/checks.sh`](.githooks/checks.sh): what each runs, when
it runs (the changed files it looks at), its tags, and what to do when it fails. Checks run at the
same time, except a group (the runner's build and tests, which share a cache) and the pre-commit's,
which run one after another. While they run you see each running check and its latest line; as one
ends, its name, and its output if it failed; then a summary with each check's time, why one was
skipped, and the fix for one that failed. A check's own output is hidden unless it fails.
`PRE_PUSH_VERBOSE=1 git push` shows every check's output.

The build caches outlive each push's worktree: Zig's local cache and zr-net's cargo target are kept
in `~/.cache/zig-runner-hooks` (`zig-local`, `cargo-target`), so a push compiles only what it changed.
Before, each push compiled the runner and its tests from nothing, twice (the build and tests, then
the overlayfs run). `ZIG_LOCAL_CACHE_DIR` and `CARGO_TARGET_DIR` move them. Nothing evicts them:
remove the directory when it grows too big.

**On another host.** `ZR_HOOKS_REMOTE=user@host git push` runs pre-push's checks there instead, over
ssh ([`.githooks/lib/remote.sh`](.githooks/lib/remote.sh)). Use it where this machine's own run is
slow or partial: the runner builds only for Linux, so a Mac skips its build and tests and leaves
them to CI. This machine's Zig need not be the project's then, since nothing is built here.

- **What travels:** each pushed commit, as a git bundle of what main does not hold, over ssh's stdin.
  The host keeps a clone (`ZR_HOOKS_REMOTE_DIR`, default `~/zig-runner-hooks`), fetches main from the
  project's own URL, and checks the commit out in a worktree of its own.
- **Whose checks:** the commit's own (its `.githooks`), as CI runs a pull request's. The push itself
  still goes from this machine, so the host needs no credentials of the project's.
- **What the host needs:** git, Zig, Rust, and Docker (the overlayfs run, and shellcheck's image).
  Go is needed for actionlint, the Go modules' gofmt and go vet, and lefthook (without Go,
  `bash-runner.sh` shows the same checks). zizmor needs python3 with venv. shfmt, hadolint and ZLint
  fetch their own pinned binaries. `gh` is optional: without it, the required check names are
  skipped, saying so. `ZR_HOOKS_REMOTE_PATH` puts directories first on the host's PATH
  (`:`-separated, `~` its home).
- **Sharing the host:** `ZR_HOOKS_REMOTE_LOCK=FILE` takes turns with the host's other heavy work, as
  a flock on FILE.
- **Reaching the host:** `ZR_HOOKS_REMOTE_SSH` is the ssh command, for a key or a jump host.

For example, a Linux box reached through a jump host, whose Zig, Rust and Go are in a tool cache:

```sh
export ZR_HOOKS_REMOTE=me@build-box
export ZR_HOOKS_REMOTE_SSH="ssh -i $HOME/.ssh/build-box -J jump-host"
export ZR_HOOKS_REMOTE_LOCK=/tmp/heavy.lock
export ZR_HOOKS_REMOTE_PATH="~/toolcache/zig/0.17.0/zig-x86_64-linux-0.17.0:~/toolcache/rust/1.99.1/x86_64/bin:~/toolcache/go/1.27.5/go/bin"
git push -u origin HEAD
```

A user outside the host's docker group can put a `docker` of its own first on that PATH, one that
runs `sudo -n docker "$@"`.

Two runners show this, both from `checks.sh`:

- **[lefthook](https://github.com/evilmartians/lefthook)**, when Go is installed: built once, pinned
  (v2.3.2), into `~/.cache/zig-runner-hooks`, with one patch of ours
  ([`.githooks/lib/lefthook-elapsed.patch`](.githooks/lib/lefthook-elapsed.patch)): its spinner
  shows how long each running check has taken, once it has taken 5 s. Bumping lefthook means
  checking that the patch still applies. Its config, [`.githooks/lefthook.yml`](.githooks/lefthook.yml),
  is written from `checks.sh` by `.githooks/lib/gen-lefthook.sh` (pre-push fails when it is stale).
  The hooks hand their checks to lefthook; don't `lefthook install`. A `lefthook-local.yml` at the
  repository's root (git ignores it) changes things for you alone, such as leaving the slow checks
  out:

  ```yaml
  pre-push-checks:
    exclude_tags: [slow]
  ```

- **plain bash**, without Go, or with `ZR_HOOKS=bash` (`ZR_HOOKS=lefthook` insists on the other).
  It shows the same, and reads `LEFTHOOK_EXCLUDE`, not `lefthook-local.yml`.

`LEFTHOOK_EXCLUDE=slow git push` leaves out the checks tagged `slow` with either runner (the tags:
`fast`, `slow`, `zig`, `shell`, `lint`, `workflows`, `go`, `models`). To run checks by hand on your
checkout, against what your branch changed since `main`:

```sh
.githooks/lib/run-checks.sh pre-push --tag fast   # or --job shfmt; ZR_HOOKS=bash for the other runner
.githooks/lib/check.sh pre-push shfmt             # one check, its output if it fails
```

To add a check, add a `check` line to `checks.sh` and run `.githooks/lib/gen-lefthook.sh`.

CI checks the same things whatever the hooks did. Don't push with `--no-verify`.

## Making a change

1. **Branch from `main`** with a prefix (`feature/`, `feat/`, `bugfix/`, `hotfix/`, `security/`,
   `ci/`, `release/`, `docs/`, `perf/` or `refactor/`); the pre-push hook refuses a
   branch without one. The prefix only sorts branches: the release's bump comes from the
   changelog entries (below).
2. **Add a changelog entry** with `changie new` (below), if the change is one users can see.
3. **Open a pull request.** A draft until it's ready. Its checks run on GitHub's hosted runners;
   once they pass, it joins the merge queue, which runs them again on top of `main`.
4. **After the merge,** `main`'s own CI runs on the project's runner (prod), which the hosted
   runners can't stand in for: arm64, 16 KiB pages and overlayfs. Check it is green.

A fix comes with a test that fails before it and passes after, and new functionality with tests of
what it does. A change users can see adds a changelog entry, a refactor that changes behavior
included; a change only to docs, tests or CI adds none, and its pull request says so.

### Keeping it small

Most of the code here is written quickly, and what is never removed is what makes a repository hard
to read. So:

- **Replacing means deleting.** A change that replaces something removes the old version in the same
  pull request, or names the release that will.
- **A new setting says why a good default is not enough**, in the pull request and where
  `deploy/runner.env.example` describes it: which users need different values, and why the runner
  cannot work it out for itself.
- **Experiments end.** Anything marked experimental names an open issue that says what decides
  whether it is kept or removed, and by which release. Today: the scale-set listener (#941) and the
  job-priority policy file (#983).
- **Private by default.** A declaration is `pub` when another file uses it, not before
  (`.github/scripts/needless-pub.sh`, in the pre-push hook and CI): ZLint finds a private one that
  nothing uses, and cannot tell for a public one.
- **A tool earns its place.** A script that answered one question once stays out of the repository;
  the answer goes in the docs or the pull request. One that is kept says who runs it: CI, a hook, or
  a person, by hand.

Each pull request's "Changes" job shows how many lines it adds and removes, separately for the
runner's code, tests, tooling and docs (`.github/scripts/growth.sh BASE` prints the same). It is for
information: nothing fails on it, since a limit would reward cramped code and missing tests.

## Versioning

Releases follow [semantic versioning](https://semver.org/) and are cut by hand ([docs/CI.md](docs/CI.md),
"Releasing"). The bump comes from the unreleased changelog entries' kinds, and the largest one wins
(`changie next auto` prints the next version):

| Kind | Bump |
| --- | --- |
| Fixed, Security | patch: `v1.2.3` → `v1.2.4` |
| Added, Deprecated | minor: `v1.2.3` → `v1.3.0` |
| Changed, Removed | major: `v1.2.3` → `v2.0.0` |

So file a change as Changed or Removed only when it breaks something a user relies on.

### Before a release

Run the end-to-end suite against a pool built from `main` (`.github/scripts/e2e.sh check <its
label>`, docs/CI.md, "End to end"): CI tests the runner on hosted runners, and a release is the
first time many machines run it.

Then look for what can go, in a pull request of its own before the release's:

- **What has each check found?** For each tool, nightly check and hook: has it found anything since
  it was added, and does something else cover it? One that has found nothing and is covered goes.
  Checks for failures that are rare but serious, such as the store's crash recovery, stay whatever
  they have found. Tests are never removed to lower the line count.
- **Scripts nothing runs.** Every script under `.github/scripts/` and `runner/tools/` is run by CI, a
  hook or another script, or says that it is run by hand and which page describes it. Remove the
  others.
- **Vendored code and dependencies.** Only what the runner uses, and one version of each.
- **Experiments whose release this is.** Keep or remove each one, as its issue says.

## Changelog

[docs/CHANGELOG.md](docs/CHANGELOG.md) is kept with [changie](https://changie.dev). Each change is a
file under `.changes/unreleased/`, made in the pull request that makes the change:

```sh
changie new --interactive=false --component "Jobs and steps" --kind Fixed \
  --body "What changed, for someone running the runner" --custom PR=123
```

Use the command rather than writing the YAML by hand, so the file names don't collide across pull
requests. The release batches the entries into the version's notes (`changie batch auto &&
changie merge`), which are also its GitHub release's notes.

Release notes are read by people deciding whether to update, so an entry is one or two plain
sentences, 200 characters at most (`changie new` refuses more): what works now, or what to do
differently. How the bug worked, what was measured and which tests cover it belong in the pull
request; how to use a setting belongs in its docs page.

`--component` is the area it is about, one of the list in `.changie.yaml`: the notes are grouped by
it. `PR` is the pull request's number, which becomes a link; leave it out while there is none.

The release then edits its `.changes/vX.Y.Z.md`, before `changie merge`:

- a sentence or two at the top saying what the release is for;
- "Before you upgrade", with everything that behaves differently or needs doing, if anything does;
- the pull request's link where an entry has none;
- one entry where several describe one change.

## Code style

[docs/STYLE.md](docs/STYLE.md): Zig's style guide for names, semantic compression for when to make
an abstraction, Locality of Behaviour for where code lives, and TigerStyle for the rest, in that
order when they disagree.

Two project rules:

- **Native ports, not dependencies.** GitHub runner features are reimplemented in Zig here. Node,
  .NET and other tools appear only as test oracles, which the `compare` workflow checks the Zig code
  against.
- **Fixes live in the runner.** Performance and portability come from the runner's own code, never
  from tuning the host it runs on.

## Review and merging

The project has one maintainer, and most of its changes are written by AI coding agents working
for them. Merging needs no human approval, and no second person reviews a change. What gates a
merge is:

- **The merge queue's required checks** ([docs/CI.md](docs/CI.md), "Required checks"), run again on
  top of `main`. The queue merges nothing that fails one.
- **A review by an agent that did not write the change**, reading the diff on its own. Its findings
  are fixed, or answered, before the change is queued.
- **The maintainer queueing it** (or turning on auto-merge).

Workflows from outside contributors' pull requests wait for the maintainer's approval before they
run.

`main` keeps a linear history: the merge queue rebases each pull request's commits onto `main`, and
the branch ruleset refuses merge commits. To bring a branch up to date, rebase it (`git rebase
origin/main`, then `git push --force-with-lease`); don't merge `main` into it. A pull request
stacked on another is rebased onto its base the same way (`git rebase --onto`).
