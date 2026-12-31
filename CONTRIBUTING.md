# Contributing

Thanks for helping. This page takes you from a clone to a merged change. To learn how the runner
works first, read [docs/tour.md](docs/tour.md), which follows one job through the code.

Everyone taking part follows the [code of conduct](CODE_OF_CONDUCT.md). Report a vulnerability
privately, as [docs/SECURITY.md](docs/SECURITY.md) says, never in an issue.

## Set up

The runner builds and runs on Linux. On a Mac you can edit and commit, and leave the tests to CI or
[to another host](#run-the-checks-on-another-host). You need:

- **Zig**, `minimum_zig_version` in `runner/build.zig.zon` or a later patch release of it, first on
  `PATH`. CI uses exactly the minimum.
  `.github/scripts/setup/install-zig.sh` downloads and checks it, and prints where it is.
- **Docker**, for the tests on overlayfs and some linters.
- **Go** and **python3** with venv, only when you change workflows or the tools written in them.

The build fetches its own Rust. Then:

```sh
git config core.hooksPath .githooks   # once per clone: see "Git hooks"
cd runner
zig build test
```

## Run the tests

`.github/scripts/test/zig-test.sh` runs the same tests faster, because it skips compiling Zig's
build system. The settings you will use:

| Command, from the repository's root | What it does |
|---|---|
| `ZIG_TEST_FILTER="native eviction" .github/scripts/test/zig-test.sh` | Only the tests whose names contain that |
| `ZIG_TEST_TIMES=1 .github/scripts/test/zig-test.sh` | Prints how long each test took |
| `ZIG_TEST_FULL=1 .github/scripts/test/zig-test.sh` | Every case of the tests that otherwise try a sample |
| `ZIG_TEST_SANITIZE_THREAD=1 .github/scripts/test/zig-test.sh` | Under ThreadSanitizer, which reports data races |
| `ZIG_TEST_IN_CONTAINER=1 .github/scripts/test/zig-test.sh` | In a Docker container, so on overlayfs |

A test that needs something your machine lacks is skipped and says why.

**Tests that make sandboxes** need user namespaces. Ubuntu 23.10 and later restrict them, so lift
that while you test, and put it back after:

```sh
sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0   # then =1
```

**Tests that need root** change the machine's network and mounts. Run them only on a machine you
can lose. CI runs them for you in the merge queue:

```sh
ZIG_RUNNER_REQUIRE_NATIVE=1 ZIG_TEST_NATIVE_AS_ROOT=1 .github/scripts/test/zig-test.sh
```

Two rules for a new test. It fails before your change and passes after it. And it never fails
because the machine is busy: give a wait 30 seconds or more, or count passes instead of time.

## Git hooks

The hooks run CI's checks before code leaves your machine. **pre-commit** takes seconds: it looks
for secrets, formats what you staged and lints it. **pre-push** checks exactly the commits you push,
in a separate worktree: the branch's name, the build, the tests, and the linters for the files you
changed. It skips the slow checks when only docs or comments changed.

The checks run on your machine. Some run in a container: if Docker is not running, the push stops
before the first check and lists them.

[.githooks/checks.sh](.githooks/checks.sh) lists every check, when it runs, and what to do when it
fails. To run some by hand:

```sh
.githooks/lib/run-checks.sh pre-push --tag fast   # every quick one
.githooks/lib/check.sh pre-push shfmt             # one, by name
```

`LEFTHOOK_EXCLUDE=slow git push` leaves the slow checks to CI. Don't use `--no-verify`, which
leaves out all of them. After adding a check to `checks.sh`, run `.githooks/lib/gen-lefthook.sh`.

### Run the checks on another host

`ZR_HOOKS_REMOTE=user@host git push` runs pre-push's checks on a Linux machine over ssh, and pushes
from yours. The host needs git, Zig and Docker, and no access to the project. Set it for one push at a
time: exported, it sends every push's checks there. Optional settings:

| Variable | What it sets |
|---|---|
| `ZR_HOOKS_REMOTE_SSH` | The ssh command, if not `ssh` |
| `ZR_HOOKS_REMOTE_DIR` | The host's copy of the project, if not `zig-runner-hooks` |
| `ZR_HOOKS_REMOTE_LOCK` | A lock file shared with the host's other heavy work |
| `ZR_HOOKS_REMOTE_PATH` | Directories to put first on the host's `PATH` |

## Make a change

1. **Branch from `main`**, with one of these prefixes: `feature/`, `feat/`, `bugfix/`, `hotfix/`,
   `security/`, `ci/`, `release/`, `docs/`, `perf/`, `refactor/`. The prefix only sorts branches.
2. **Read the decisions behind the part you change**, if there are any. [The docs'
   page](docs/README.md) lists them by part.
3. **Add a changelog entry** if a user can see the change (below).
4. **Open a pull request**, as a draft until it is ready. To bring it up to date, rebase it. `main`
   takes no merge commits.

An agent or a person who did not write the change reviews it. For an agent, that is a new one, with
[.claude/agents/reviewer.md](.claude/agents/reviewer.md) as its instructions. The maintainer then
puts the change in the merge queue. No approval is required, but nothing merges with a failed check. For a pull request
from a fork, the maintainer first allows its workflows to run. After the merge, check that `main`'s
own CI is green: its tests run as a job of this runner, which a pull request's may not.

### Changelog

```sh
changie new --interactive=false --component "Jobs and steps" --kind Fixed \
  --body "What changed, for someone running the runner" --custom PR=123
```

The areas for `--component` are in [.changie.yaml](.changie.yaml). Write one or two plain sentences,
200 characters at most: what works now, or what to do differently. A change only to docs, tests or
CI needs no entry.

Releases follow [semantic versioning](https://semver.org/). The kinds of the unreleased entries set
the next version, and the largest wins:

| Kind | Next version |
|---|---|
| Fixed, Security | patch, `v1.2.3` to `v1.2.4` |
| Added, Deprecated | minor, `v1.2.3` to `v1.3.0` |
| Changed, Removed | major, `v1.2.3` to `v2.0.0`: only for what breaks something a user relies on |

### Keep it small

- **Replacing means deleting.** Remove the old version in the same pull request, or name the release
  that will.
- **A new setting needs a reason** why a good default is not enough. Describe it in
  `deploy/runner.env.example`.
- **An experiment names an open issue** that says what decides whether it stays.
- **A declaration is `pub`** only when another file uses it.
- **A script stays** only if CI, a hook or a named person runs it.

## Code style

`zig fmt` formats the code. Beyond that:

- **Names** follow Zig's own style guide: functions `camelCase`, types `TitleCase`, the rest
  `snake_case`. Use GitHub's word where it has one. Avoid names that say nothing, such as `utils`.
- **Extract code when it repeats**, not when it is long. A function whose steps happen once stays
  whole.
- **Keep things where they are read.** Prefer a few deep files. Tests go at the bottom of the file
  they test, and test support in `runner/src/testing/`.
- **Assert only what would be a bug in this code.** A failed assertion stops every job of the
  process. Check what comes from a workflow, a registry or the network, and return an error.
- **Comments say why**, not what. Name other code in backticks, and update what cites it when you
  rename it.
- **Lines are at most 100 columns.** `zig fmt` does not wrap them for you.
- **Moving code** is a pull request of its own, with no change in behaviour.

Three rules come from bugs the runner has had:

- **Refuse, never ignore.** If a job asks for something the runner cannot do, fail in "Set up job"
  and name it.
- **A cancel is not a failure.** Pass `error.Canceled` on. Never catch it, log it as an error, or
  report it as a failed job.
- **The step cache never replays wrongly.** What changes a step's result is part of its key, or the
  step is not stored.

## Where to start

Each of these has a table or a `switch` to add to, and tests to copy at the bottom of the file. If
the docs list what the runner supports there, update them too.

**An endpoint of the Docker API.** Add an entry to `endpoints` and `Route` in
[native/docker_api.zig](runner/src/native/docker_api.zig). The compiler then asks for its case in
`route`. An endpoint must never give a step something it could not already do. Test it with a
request shaped like the real `docker` command's. `GET /images/{name}/history` is not served yet.

**An option of `container:` or a service.** `parseIn` in
[native/container_options.zig](runner/src/native/container_options.zig) reads it or refuses it.
`readContainerOptions` in `native/Backend.zig` applies it to a job's container, and `startOne` in
`native/services.zig` to a service. If a step can see the difference, add the option to `opts_key`
in `setUpSandboxOptions`, which makes it part of the step's key. `--ulimit` is refused today.

**A Dockerfile instruction or flag.** In
[native/dockerfile.zig](runner/src/native/dockerfile.zig), `parse` reads the file, `plan` works out
each instruction and its key, and `build` makes the layers. What a flag changes belongs in the key.
Add a Dockerfile to `.github/tools/dockerfile_oracle/`, which
`.github/scripts/compare/dockerfile-diff.sh` builds with BuildKit too and compares. `COPY --exclude`
is refused today.

**An expression function.** Add it to `functions` and `callFunction` in
[expr.zig](runner/src/expr.zig). It must answer as GitHub does, errors included.
`.github/scripts/test/expr-conformance.sh` runs GitHub's own test cases. When more of them pass, run
it with `--update`. `git show 31e7824e`, which added `case()`, is a model.

## Decision records

A decision record says why we chose one way over another, for whoever is about to change it. Add one
when your change makes a choice that binds later changes and that the code does not explain. How
something works is not a decision.

1. Copy a file in [docs/decisions/](docs/decisions/) to the next free number, as
   `NNNN-short-name.md`. Its heading starts with the same number.
2. Write three short sections: Why, Decision, What follows. Name what you rejected.
3. Add it to the tables in [docs/README.md](docs/README.md): the decisions, and the parts it binds.
4. To replace an older record, list its file name without `.md` in `replaces`, and set its status to
   `replaced`.

## How CI is organised

A step in a workflow is mostly one script in `.github/scripts/`, so you can run it yourself.

| Workflow | When | What it checks |
|---|---|---|
| `lint` | pull requests, queue, `main` | Formatting, linters, the changelog |
| `test` | pull requests, queue | The tests on x86_64 and arm64, and under ThreadSanitizer; as root in the queue, and on pull requests that change `runner/src/native/` |
| `e2e` | queue | The built runner against GitHub, Gitea and Forgejo |
| `release` | pull requests, queue, tags | The binaries and the image; a tag publishes them |
| `security`, `codeql` | pull requests, weekly | Secrets, dependencies and known mistakes |
| `store model` | changes to the layer store, weekly | The store's locking, with SPIN |
| `analysis` | nightly; shorter and without stress on pull requests that change the code | Fuzzing, Valgrind, races, stress |
| `compare` | weekly | Our answers against other implementations' |

The slowest jobs run only in the merge queue, so a green pull request can still fail there. A change
to docs or comments alone skips the heavy jobs.

### When a check fails

1. Open the job. The failing step's name leads you to its script in the workflow file.
2. Run that script on your machine. Most say what to do.
3. If your change is not the cause, look for an open issue, then run the job again. Don't raise a
   limit or skip a test to get past it.

| Check | Usual fix |
|---|---|
| Format check | `zig fmt build.zig build.zig.zon src ../.github/tools`, in `runner/` |
| ZLint (suppressed-errors) | Handle the error. If ignoring it is right, run `.github/scripts/lint/zlint.sh suppressed-errors --update` and say why in the pull request |
| Files, not strings | A script, unit, config or help text of five lines or more goes in `runner/src/embedded/`, read with `@embedFile`. Tests may keep theirs |
| Unsafe constructs ratchet | Avoid the new cast, or run `.github/scripts/lint/unsafe-ratchet.sh --update` and say why |
| "N tests passed, fewer than expected" | Find the tests that are gone or now skip. If that is meant, lower `ZIG_TEST_MIN_PASSED` where the message's job sets it, and say why |
| Workflow paths | A file that a workflow, a hook or [another repository](.github/outside-paths) uses has moved. Correct the path, or leave a forwarder |
| Secrets | If it is a real secret, revoke it first. If not, allow it in `.gitleaks.toml`, saying why |

## Release

For the maintainer. Look first for what can go: experiments that are over, scripts nothing runs.

1. On a `release/vX.Y.Z` branch, run `changie batch auto`. Edit `.changes/vX.Y.Z.md` into notes a
   reader can use, with a "Before you upgrade" part if anything needs doing. Run `changie merge`,
   which also sets the version in `runner/build.zig.zon`.
2. On the same branch, give jobs an image with today's security updates:
   `.github/scripts/release/provisioned-pin.sh refresh`, commit and push, then
   `gh workflow run provisioned-image.yml --ref release/vX.Y.Z`. When that run is done, run
   `.github/scripts/release/provisioned-pin.sh update` and commit. Merge it as any pull request.
3. Try `main` on a pool of your own: `.github/scripts/e2e/e2e.sh check LABEL`.
4. Check that `main`'s own CI is green, then tag the merged commit:
   `git tag -a vX.Y.Z -m vX.Y.Z COMMIT && git push origin vX.Y.Z`. `release.yml` does the rest.
5. When the release is out, run `.github/scripts/release/compose-pin.sh --update` and merge the result:
   it puts the new image in `deploy/compose.yaml`. The nightly run fails until then.
