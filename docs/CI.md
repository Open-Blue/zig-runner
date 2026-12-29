# CI pipeline

What each workflow checks, and how the workflows are hardened. For making a change, see
[CONTRIBUTING.md](../CONTRIBUTING.md).

## Where jobs run

Pushes to `main` run `test` on the project's own runner, prod (the repository variable `PROD_RUNNER`
holds its `runs-on` labels as JSON; unset, a hosted runner stands in), so every merge exercises the
runner itself. Prod is arm64 with 16 KiB pages and overlayfs, which hosted runners don't cover:
check `main`'s CI after a merge. There the tests compile on prod itself.

```sh
gh variable set PROD_RUNNER --body '["self-hosted","prod"]'
```

Pull requests from this repository's own branches, and the merge queue, run the jobs a native step
can run on the pre-prod pool, the project's own machines (`[self-hosted, pre-prod, x86_64]` and
`[self-hosted, pre-prod, arm64]`), once the repository variable `PREPROD_POOL` names the lane
(`x86_64`, `arm64`, or both). Unset, they run on GitHub's hosted runners, as before. A fork's pull
request always runs on GitHub's hosted `ubuntu-26.04` runners, which hold no secrets and are
trusted with nothing. [docs/OPERATIONS.md](OPERATIONS.md), "The pre-prod pool", has the machines,
their setup and why a fork's code never reaches them.

Each push to `main` also runs `qa` on the QA machines (`[self-hosted, qa, <arch>]`), once the
repository variable `QA_POOL` names the lane: the commit's own runner build and its verdict ("The
QA ring", below).

The nightly's four Fuzz jobs run on kingfisher (`[self-hosted, nightly, x86_64]`), once the
repository variable `NIGHTLY_POOL` names `x86_64` ([OPERATIONS.md](OPERATIONS.md), "The nightly's
fuzzing"). The rest of `analysis` stays on GitHub's runners: a native step cannot make the sandboxes
its tests need, and Stress loads the whole machine it is on.

| Job | Pool | Why |
| --- | --- | --- |
| Tests (x86_64), Tests (arm64) | yes | `zig build test` in a native step, as on prod; the native backend's own tests skip there (a step cannot make sandboxes), and run in Root tests and the cold lane. Tests (arm64) runs on 16 KiB pages there, as prod. |
| Release builds, Release builds (arm64), Binaries (check), Binaries (same as zig build) | yes | Zig cross-compiles, checksec and an artifact: nothing a native step lacks. |
| Changes (`test`, `e2e` and `release`) | yes | a git diff (`changes.sh`) that every other job waits for: on the pool it starts at once, where a hosted runner kept the whole run waiting for minutes. A fetch or diff that fails there runs everything, so the move can only cost time. |
| Database tests | yes | every test under ThreadSanitizer (the name is left from the Postgres mode it once tested, and the ruleset requires it). ThreadSanitizer needs the pool's hosts at `vm.mmap_rnd_bits=28` ([OPERATIONS.md](OPERATIONS.md), "The pre-prod pool"): with Ubuntu's 32 its runtime turns ASLR off with `personality`, which the step's seccomp filter refuses. |
| Tests (x86_64, cold) | no | the merge queue's second Tests (x86_64), on purpose cold and hosted: a build that works only with a warm cache, or only on the pool, fails here, and the rootless native tests, the overlayfs pass and the full-disk test run on every merge. |
| Tests (arm64, cold) | no | the same for Tests (arm64), on GitHub's arm64 runner: the rootless native tests, the image preflight and the 4 KiB page check, as before the pool. |
| Root tests (×8) | no | they make sandboxes (namespaces, mounts, nftables, cgroups) as root; a native step has Docker's seccomp and no host root. |
| End to end | no | it runs the runner as root with sudo and needs Docker (`docker export`) and the `e2e` environment's secret, which no pool job gets. |
| Live runner build | yes | Zig builds the runner the two Live jobs run, once for both, and passes it on as an artifact. |
| Live gitea, Live forgejo | no | the runner in a `docker run --privileged` container, which a job's Docker API refuses. |
| Workflows | no | light, and its tools (Go, Docker for some linters) are the hosted image's. |
| `release`'s Image | no | buildx with a BuildKit container and Trivy with the Docker socket (the Docker API's stage 5, BuildKit, is not done). |

CI may cache and parallelise for speed. The cost of a cold build is measured on the bench
([docs/BENCHMARKS.md](BENCHMARKS.md)), not kept in CI. See
[docs/OPERATIONS.md](OPERATIONS.md), "Environments", for the trust split.

## Required checks

The ruleset for `main` requires these, and each reports on every pull request and in the merge
queue: "Workflows", "Tests (x86_64)", "Tests (x86_64, cold)", "Tests (arm64)", "Tests (arm64, cold)", the four "Native tests as root (…)"
(gates over Root tests, below), "Database tests", "End to end", `release`'s "Binaries (check)", "Binaries
(same as zig build)", "Release builds", "Release builds (arm64)" and "Image", and `security`'s
"Secrets".

Every required check runs in the merge queue, in full but for a docs-only change (below), and no
pull request's run is reused. On a pull request the heavy hosted ones do not run (next section).

### Heavy jobs run in the merge queue

On the free plan GitHub's hosted runners are few, and a job on one waits for one to be free: in
one merge-queue run, 3 to 12 minutes and more, where the pool's jobs started within seconds. A pull
request and then the merge queue asked for every hosted job twice. So the jobs that need root on a
fresh machine, and so a hosted runner, run only in the merge queue, which checks each change on
top of `main` anyway:

- End to end and Live Gitea and Forgejo are skipped on a pull request by their `if:`, which a
  required check counts as passing.
- Root tests, the native backend's root-only tests in four parts per architecture, are skipped on a
  pull request too. No ruleset names them: the four required "Native tests as root (…)" are gates
  that wait for them (below).
- The cold lanes were already merge-queue only (below).

A failure these find is found in the queue, not on the pull request: the queue takes the pull
request out and builds the ones behind it without it. For a risky change, run them before queueing
it: the root parts as CONTRIBUTING.md says (on a machine you can lose, or in a privileged
container), `.github/scripts/e2e/forge-live.sh`, and `e2e.sh check` against a runner of runner-bench.


### Docs-only changes

A pull request or merge group whose every changed file is Markdown under `docs/`
(`docs/**/*.md`), a top-level `*.md` (README.md, CONTRIBUTING.md...) or under `.changes/` skips
the heavy jobs. The first job of `test`, `e2e` and `release`, **Changes**
(`.github/scripts/ci/changes.sh`), diffs the change against its base (a pull request's base, a merge
group's `base_sha`; a rename counts both paths) and says `code=false` for docs only. The heavy
jobs (Tests, Database tests, Release builds, End to end, Live Gitea and Forgejo, Binaries and
Image) are then skipped by their `if:`, which a required check counts as passing. Anything else is
code: another file, no file at all, a push to `main`, or a Changes job that failed, which leaves
the heavy jobs running, never skipped. `codeql` skips the same files with `paths-ignore`, as
none of its checks is required.

A file counts as docs too when only its comments changed. `comment-only.py` parses it on both sides
and compares: shell as `bash --pretty-print` prints it, YAML as a tree with each `run:` script
read as shell, Zig without its `//` lines. A change to any other file type, to a file's mode, or to
one it cannot parse is code. The linters run all the same, since some comments are meant for them.
`comment-only-test.py` has the cases. `git push` skips its slow checks by the same rule.

Root tests are a matrix, and a matrix job skipped as a whole reports one check under its unexpanded
name, so no required check names its parts. The four that the ruleset has, "Native tests as root
(…)", are jobs of their own (`native-root-gate-*`) that wait for the parts. Each is skipped, and takes
no runner, when every part passed or none had to run, and otherwise runs and fails. How many parts
there are is therefore `test.yml`'s to change, with no change to the ruleset.

What reads these files still runs: Workflows (changie's entries in `.changes/`, `zig fmt`) and `security`'s
Secrets (every file) are never skipped. A check that starts reading docs must run on a docs-only
change too: keep its job unconditional, or take its files out of the rule in `changes.sh`.

"Tests (x86_64, cold)" and "Tests (arm64, cold)" run only in the merge queue, and only while their
lane is on the pool (`PREPROD_POOL`); everywhere else they are skipped, which a required check counts as passing, so it
holds no pull request.

## Workflows

| Workflow | When | What |
| --- | --- | --- |
| `lint` | pull requests, merge queue, `main` | formatting, linters, pins and the repository's own rules |
| `test` | pull requests, merge queue, `main` | the tests, on both architectures, under ThreadSanitizer, and as root (merge queue) |
| `e2e` | merge queue; `main` keeps its cache | the built runner against GitHub, Gitea and Forgejo |
| `merge queue` | merge queue | cancels a group that can no longer merge |
| `release` | version tags; pull requests and the merge queue (build only) | binaries, image, provenance |
| `qa` | `main`, by hand on `main`; once `QA_POOL` is set | the commit's own release binaries on the QA machines, its tests there, and a verdict per commit (the QA ring) |
| `store model` | changes to the store or its models, weekly | the store's models, with SPIN |
| `provisioned image` | pull requests (build only), `main`, by hand | the default job image with the runner's packages installed, both architectures |
| `security` | pull requests, weekly | gitleaks, cargo-deny and dependency review |
| `codeql` | pull requests (not docs-only), `main`, weekly (not the merge queue) | CodeQL `security-extended` |
| `analysis` | nightly; pull requests once ready, lighter | fuzzing, Valgrind, ThreadSanitizer, stress, every test with its sweeps in full (nightly) |
| `compare` | weekly, by hand | the comparison tools against the implementations they follow; the oldest kernel, the image's tools, speed |
| `scorecard` | weekly | [OpenSSF Scorecard](https://scorecard.dev) |

Dependency updates come from Dependabot (`.github/dependabot.yml`), as in actions/runner: see
"Dependencies" below.

### The scripts

A workflow's steps are mostly one line: a script in `.github/scripts/`, which also runs on a
developer's machine.

| Folder | What is in it |
|---|---|
| `lint/` | Checks that read the repository and build nothing or little |
| `build/` | The runner, its network library, and the vendored C code |
| `test/` | The test suites, fuzzing, and what watches them |
| `e2e/` | The built runner against GitHub, Gitea and Forgejo |
| `compare/` | The runner's answers against another implementation's |
| `release/` | A release's binaries, images and verdict |
| `setup/` | Installs tools and prepares a machine |
| `ci/` | What runs for a change, and what happens when it fails |

`install-zig.sh` is also at the top: `Open-Blue/runner-bench`'s end-to-end workflow checks out this
repository and runs it there, for old versions as well as new ones.

### lint

- **Workflows**: actionlint and [zizmor](https://docs.zizmor.sh), shellcheck and shfmt, hadolint,
  the image and vendored-C pins, the required check names (`check-names.sh`), the unsafe constructs
  ratchet, and the changelog entries (`changie batch --dry-run`, each with a known area and at most 200 characters). Also, as steps:
  - **ZLint**: [ZLint](https://github.com/DonIsaac/zlint), pinned and checked against its
    release's checksum, with the rules that find bugs (`runner/zlint.json`; "ZLint's rules",
    below, says why the others are off), and its suppressed-errors rule against a baseline of `catch {}` sites
    that were read and meant. CodeQL and Semgrep read no Zig, so this is the runner's static
    analysis.
  - **Go tools**: `go vet`, staticcheck and the race detector over the comparison tools.

#### ZLint's rules

`runner/zlint.json` turns on the rules that find bugs. The others are off:

| Rule | Why it is off |
|---|---|
| `suppressed-errors` | runs by itself, against the baseline of sites that were read and meant |
| `duplicate-case` | v0.10.0 reports prongs with several ranges; the compiler refuses a real duplicate |
| `unsafe-undefined` | buffers here are declared `undefined` and filled before use; Valgrind catches a read before that |
| `no-print` | the tests and tools print on purpose |
| the rest | style, which `zig fmt` and [STYLE.md](STYLE.md) decide |

A finding is fixed, or kept with `// zlint-disable <rule> -- <why>` at the top of the file: v0.10.0 does not
apply `zlint-disable-next-line`.

### test

- **Tests (x86_64)** and **Tests (arm64)**: format, build and tests, natively on each architecture
  as on prod; on x86_64 also the tests on overlayfs, in Docker ("Test, on overlayfs"), and GitHub's
  own expression test cases. On hosted runners CI calls the compiler directly
  (`.github/scripts/test/zig-test.sh`) rather than `zig build`, which first spends about 100 s compiling
  Zig's build system. On the pre-prod pool and prod, `self-hosted-test.sh` runs `zig build test`
  instead, holding a floor of 900 passed tests. In the merge queue, with the x86_64 lane on the
  pool, **Tests (x86_64, cold)** runs the same steps on GitHub's runner (the same job's steps, by a
  YAML anchor); with the arm64 lane on it, **Tests (arm64, cold)** does the same for Tests (arm64).

  On a runner with no readable cgroup and no GNU time (the Pi's native steps), the `memory-peak:`
  line is sampled from `/proc` (`source=proc`: the largest sum of resident sets of the command and
  its descendants); the runner's own "this step's memory peak" line, from the cgroup, is the
  authority and is higher by the page cache. `proc` misses processes that double-fork away from the
  command and commands shorter than one 0.2 s sample (`unavailable`, as before); on TERM or INT the
  script stops the command and its sampler and removes its temp file.
- **Root tests**: the native backend's root-only tests, in four parts per architecture, on a machine each since they run one at a time,
  split by measured time: the tests of a second and more (`test_shards.zig`'s `heavy`, refreshed
  from the parts' `time:` lines) go longest first to the lighter part, the rest alternate. A test a
  minute or more off its time there (or missing from it), its time scaled by how the listed tests
  ran on that machine so a slower runner names none for being slower, is a warning on the part
  and in its summary, with the line to write (`ZIG_TEST_HEAVY_CHECK`); never a failure. In `test` the
  store stress test runs for 10 s, where analysis runs it for minutes.
- **Database tests**: every test under ThreadSanitizer but the single-threaded
  exhaustive ones, which the Tests jobs run (`test_shards.zig`).

The GitHub client's tests run over real connections to a local server
(`src/testing/github_testserver.zig`), so how it handles redirects and tokens is tested, not described.

### merge queue

**Queue fail-fast** runs in the merge queue only, on the pre-prod pool (not with the pool off), and
not a required check. It watches the merge group's commit (`queue-fail-fast.sh`), and at the
first required check, or part of Root tests, that fails it cancels every run of that commit still going. The queue does
not take an entry out at its first failure: the group holds the entries ahead of it, and GitHub
waits for those to decide which one broke it, while the failed group's other jobs held hosted
runners, a dozen of them, ahead of groups that could still merge. Cancelling is right either way:
if the entries ahead pass, this one is taken out; if one of them fails, this one is built again
without it, with new runs.

### End to end

"End to end" (`.github/scripts/e2e/e2e.sh`) runs the runner built from the change for real, in the
merge queue only ("Heavy jobs run in the merge queue"), on a hosted runner, with a provisioned
rootfs. It registers just-in-time runners on the private `Open-Blue/runner-bench` under a label
of the run's own,
dispatches that repository's `e2e.yml` and `e2e-cancel.yml`, and checks the jobs, steps and logs
through GitHub's API: a script installing into the tool cache, a service, a `docker://` step, a
JavaScript action, the file commands, a masked secret, a cancelled run, and a rerun replayed from
the step cache. The `analysis` run's "ThreadSanitizer, end to end" runs the same suite with a
runner built under ThreadSanitizer. Each run leaves its queue and run times in the `e2e-timings`
artifact.

The native rootfs comes from the Actions cache when it can. Built, it is `apt-get` from Ubuntu's
archive in a container, which has crawled at 20 MB a minute and run past the job's 240 s wait for it.
"End to end rootfs cache" runs on a push to main: it looks the key up (`e2e.sh rootfs-key`: a hash
of `steps.zig` and `steps/set_up.zig`, which hold the base image's digest and the provision script
with its packages, of `e2e.sh`'s `make_rootfs` and of `apt.sh`, with the architecture), and on a
miss builds the rootfs and saves it as a tar. Pull requests and the merge queue only restore it, as
every cache here, so only main's code writes what they read; `e2e.sh rootfs` also checks the
restored rootfs's recipe (the image, the architecture and the provision script's hash) against the
runner it built, and builds instead when they differ. The job's log says `rootfs cache: hit` or
`miss`, and `rootfs: from the cache` when it was used. A change to those files builds cold, under
the same 240 s wait, until it is on main.

Everything on runner-bench is done as the GitHub App `zig-runner-e2e`, whose key is the `e2e`
environment's secret. A pull request from a fork doesn't get it, so the job skips its steps and
still reports. Before a release, run the same suite by hand
against a pool from `main`: `.github/scripts/e2e/e2e.sh check <its label>`, with gh logged in.

### Live Gitea and Live Forgejo

"Live gitea" and "Live forgejo" (`.github/scripts/e2e/forge-live.sh`) run the Gitea and Forgejo support
against a real instance of each, on a hosted runner, with no secrets: a throwaway instance (a
container, published on the VM's own address, its default actions URL its own), the runner built from
the pull request ("Live runner build", once for both) in a privileged container with a memory limit, and
ten workflows (twelve on Forgejo 15 or later), in `forge-live-workflows.sh`, dispatched through the instance's API (one by a pull
request from a fork) and read back from its run list. They check `uses:` as Gitea's model reads it (a bare `owner/repo@ref`, `self:`, an
absolute URL, a directory of the repository, `$/path`), the variables the instance's own runner sets
(`docs/GITEA.md`), services (by name and on localhost, one started with the workflow's `cmd:`), an artifact
uploaded and downloaded through the instance, the checkout, outputs, masking and a failing step (that
run must end `failure`), and `actions/cache` (v4 and v3) against the runner's own cache service: a
save restored in a later run by its key and by a restore key's prefix, a miss, and a fork's pull
request that restores none of the repository's entries and whose own save a trusted run after it
does not restore. The runner runs three to a pool there, for a burst of three jobs, which a Forgejo
of 14 or later must hand over in one fetch (`taskCapacity`); on Forgejo 15 or later a job with
`enable-openid-connect: true` requests an OIDC id token, from a run step and from an action, and
the runner starts again behind a proxy (`forge-live-proxy.py`) that loses the first answer with a
task: the fetch after it, with the same request key, must be answered that task, and its run must
pass. The pinned Forgejo is 16.0.7; `ZR_FORGE_IMAGE` runs another. Not
required. Locally, `forge-live.sh --forge forgejo --setup-only` starts the
instance and makes the repositories, workflows and token without the runner (nothing privileged), and
removes them.

### Rings

A change reaches a release through four rings (#550), each with a verdict the next one needs:

| Ring | Where | Gate to the next |
| --- | --- | --- |
| 0, local | the pre-push hook (CONTRIBUTING.md, "Git hooks") | the push |
| 1, pull request | the pre-prod pool and GitHub's runners ("Where jobs run", above) | the required checks |
| 2, merge queue | the same, on top of `main`, with the heavy hosted jobs | the required checks |
| 3, QA | each commit of `main`'s own build on the QA machines ("The QA ring", below) | the QA verdict, which `release` asks for before it publishes a tag (the QA release gate, "Releasing") |

Rings 4 and 5 were dropped on 2026-12-06 (3851d4a7), with the deploy agent and the candidate
builds: release candidates on a canary pool, a staged rollout, and health checks with rollback
after a deploy. Releasing ("Releasing", below) and updating a machine
([docs/OPERATIONS.md](OPERATIONS.md), "Updating") are by hand.

### The QA ring

`qa` (`.github/workflows/qa.yml`, ring 3 of #550) runs on every push to `main`, beside `test`, on the
QA machines (`[self-hosted, qa, x86_64]` and `[self-hosted, qa, arm64]`), once the repository
variable `QA_POOL` names the lane (`x86_64`, `arm64`, or both). Unset, it runs nothing.
[docs/OPERATIONS.md](OPERATIONS.md), "The QA ring", has the machines and their setup; their runners
run only pushes to `main` and dispatches from it, so no pull request's code reaches them.

- **QA build**: the commit's release binaries, both targets, as `release` builds them
  (`build-binaries.sh`, version `qa-<the commit's first 12 hex digits>`), checked by `checksec.sh`.
  They are the run's artifact `qa-binaries-<sha>` (kept 14 days), with their `SHA256SUMS`.
- **QA (x86_64)** and **QA (arm64)**, one per lane: on a QA machine of that architecture, the
  build's binary for it, checked against `SHA256SUMS` and run (`--version` must name this commit),
  then the commit's tests through `zig build test` (`self-hosted-test.sh`) with the QA runner's
  trusted caches, and the test leftovers check.
- **QA verdict**: the commit's pass or fail (`.github/scripts/release/qa-verdict.sh decide`), also written
  as JSON to the artifact `qa-verdict-<sha>` and the run's summary. It passes when the build and
  every lane passed and the merge queue's "End to end" passed on this same commit. The queue
  fast-forwards `main` to the commit it tested, so every commit that reached `main` through it has
  one; that is where this commit's own runner served real jobs (a QA job cannot: a step cannot
  make sandboxes, so the binary runs there only as far as `--version`). A commit pushed past the
  queue fails here. When QA is off (no build), there is no verdict at all, not a passing one.

The commit's binary runs inside the jobs; the QA runner's own binary stays the release its operator
installed, so a bad commit cannot take the QA pool down with it. Running each commit's binary as
the QA runner itself would be a deploy channel, which went with rings 4 and 5 ("Rings", above).

`release` asks for a commit's verdict with `qa-verdict.sh query <sha> [lane...]` (`GH_TOKEN`
that reads Actions): it finds the commit's latest `qa` run from a push to (or dispatch on) `main`,
by workflow file, event and branch rather than by a check's name, which any workflow could reuse,
and exits 0 only when its "QA verdict" passed, and "QA (<lane>)" for each lane named:

```sh
.github/scripts/release/qa-verdict.sh query "$(git rev-parse origin/main)" x86_64 arm64
```

A run again (a re-run, or `gh workflow run qa.yml --ref main` for `main`'s head) replaces the
commit's verdict with its own. QA is not a required check: it runs after the merge, so it holds
no merge. A release does wait on it: `release` publishes a tag only from a commit QA passed
("Releasing", below).

### release

A version tag (`vX.Y.Z`) runs `release`: the binaries (compiled directly,
`.github/scripts/build/build-binaries.sh`), and the image from those same binaries after a
[Trivy](https://trivy.dev) scan, each with signed build provenance. On pull requests and in the
merge queue, `release` builds and scans the same and publishes nothing ("Binaries (check)",
"Binaries (same as zig build)", "Release builds", "Release builds (arm64)" and "Image").
"Binaries (check)" is the run's one build of each target, in ReleaseSafe as the release builds
them, checked for their hardening; the others take its binaries rather than building their own.
"Binaries (same as zig build)" checks that `zig build` makes its x86_64 binary byte for byte,
stripped after as the release's are (`split-debug.sh`); not the debug info, which holds the paths
it was built in, and which the binary does not name so that it is the same bytes from any checkout.
"Release builds" runs the x86_64 binary, and "Release builds (arm64)" the aarch64 one on arm64,
which would otherwise first run on razorbill, so code that doesn't compile for aarch64 or in
ReleaseSafe, or doesn't start there, fails here rather than after the tag. Run by hand with an existing tag, it rebuilds that
tag's image from its release's binaries, after approval in the `prod` environment.

### Releasing

Releases are cut by hand, as in actions/runner:

1. Look for what can go first (CONTRIBUTING.md, "Before a release"). Then, on a `release/vX.Y.Z`
   branch from `main`: `changie batch auto` (the version is the one `changie next auto` prints, from
   the kinds of the unreleased entries). Edit the batched `.changes/vX.Y.Z.md` into notes a reader
   can use (CONTRIBUTING.md, "Changelog"): it is what the GitHub release shows. Then `changie
   merge`, which also sets `.version` in `runner/build.zig.zon`. Open the pull request; it merges
   like any other. `.github/scripts/setup/install-changie.sh` fetches the pinned changie into
   `${RUNNER_TEMP:-/tmp}/changie-<version>`. `release/*` branches are ordinary pull request
   branches: the rules that protect `main` do not cover them.
2. Smoke-test `main` on a pool of your own (CONTRIBUTING.md, "Before a release"). With the QA ring
   on, the commit must have passed it: `release`'s first job, "QA passed", asks
   (`.github/scripts/release/qa-verdict.sh query <commit> <QA_POOL's lanes>`) and publishes nothing when
   the verdict failed or is missing. Check it before tagging; a failed one is run again with
   `gh workflow run qa.yml --ref main` on `main`'s head, or fixed and the next commit tagged.
   With `QA_POOL` unset the release goes ahead, with a warning that it was not checked.
3. Tag the merged commit and push the tag:
   `git tag -a vX.Y.Z -m vX.Y.Z <commit> && git push origin vX.Y.Z`. `release` does the rest. It
   publishes nothing unless the tagged commit is on `main` (so the merge queue tested it) and
   `build.zig.zon` says the tag's version. It does not wait for `main`'s own CI on that commit,
   which runs on prod: check it is green before tagging. Creating a `v*` tag is restricted (the
   "release tags" ruleset): repository admins bypass it, and push says so ("Bypassed rule
   violations"); nobody can move or delete one. An annotated tag needs a git identity, for its
   tagger.

A fix for a vulnerability reported privately is made in the advisory's temporary private fork, but
it is not merged from there: the advisory's "Merge pull request" is blocked by `main`'s rules (the
checks, linear history, the merge queue). It lands as an ordinary pull request, worded by what it
changes rather than how it is exploited, with a Security changelog entry that names the advisory.
After the release is tagged, set the advisory's patched version, close the private fork's pull
request (an advisory with one open cannot be published), publish it, and request its CVE.

Machines are updated by hand from the release ([docs/OPERATIONS.md](OPERATIONS.md), "Updating").

### Dependencies

Dependabot proposes updates to the actions the workflows use, the base images in
`runner/Dockerfile`, the network library's crates (`runner/rust/zr-net`), and the requirements of
the comparison oracles' Go modules (`runner/tools/*/go.mod`), weekly. The rest is updated by hand:
those modules' `go` line, which is the Go toolchain CI uses (`go-lint.sh` takes the highest), Zig,
the vendored C (`vendor-zstd.sh`, `vendor-zlib-ng.sh`), the tools CI installs by pinned checksum
(changie, checksec, gitleaks, hadolint, shfmt, ZLint, the Rust toolchain), zizmor's hashes, and the
image digests in `runner/src` (ubuntu, the JavaScript runtimes). Each has a check in CI that fails
until a changed pin and its checksum agree.

### security

Secrets is a required check; Dependency review is not.

- **Secrets** runs [gitleaks](https://github.com/gitleaks/gitleaks)
  (`.github/scripts/setup/install-gitleaks.sh`, pinned by version and checksum) over the pull request's
  own commits, again over the merge queue's, and weekly over `main`'s whole history, failing on
  any finding. The log names the
  rule, file, line and commit, never the value. A finding that isn't a secret (a test fixture, an
  example key, a hash) is allowed in `.gitleaks.toml`, as narrowly as it can be, with a comment
  saying why. `gitleaks:allow` comments in the code are ignored, so every exception is in that file.
- **Dependency review** runs
  [`actions/dependency-review-action`](https://github.com/actions/dependency-review-action) on the
  dependencies a pull request adds or changes. It fails on a known vulnerability of moderate
  severity or worse, or on a license outside the permissive ones an MIT project can take in (the
  list and its one exception are in `security.yml`). It reads GitHub's dependency graph, which sees
  the Go tools' modules under `runner/tools/` and the actions the workflows use. It doesn't see
  `runner/build.zig.zon` (it has no packages) but sees `runner/rust/zr-net/Cargo.lock`, which
  `cargo-deny` checks too (listed in [docs/THIRD_PARTY.md](THIRD_PARTY.md)), the images the Dockerfile, Compose
  file and scripts pin (Trivy scans the release's image), or the .NET reference program, which has
  no packages.

### codeql

[CodeQL](https://codeql.github.com) with its `security-extended` queries, over what it has a
language for: the workflows, the Go comparison tools under `runner/tools`, and the Python
generator, one job per language. It is a checked-in workflow rather than the repository's default
setup, which must stay off for its uploads to be accepted. Every run analyzes all three.

### analysis

Nightly, at full length, for the runner's own code. A pull request that changes the runner's code,
the workflow or its scripts runs it too, once marked ready (a draft gets none), in miniature: the
tests it adds or edits under Valgrind and in ThreadSanitizer, native
(`.github/scripts/ci/changed-tests.sh`), Fuzz at 50K runs a target, one Stress job of 5 rounds, Store
stress for 90 seconds a pass, Store crash, and ThreadSanitizer, end to end. None of these is a required check. What a pull request leaves to the night:
every test under Valgrind, every native test under ThreadSanitizer (`test`'s Database tests runs the
rest under it on every pull request), the full fuzz budgets, 100 stress rounds, ten-minute store stress passes,
and every test with its sweeps in full (`ZIG_TEST_FULL=1`).

A night with a job that did not pass opens the issue "The nightly analysis run does not pass", or
adds to it when it is open, and the next night that passes closes it
(`.github/scripts/ci/nightly-issue.sh`). A job cut off at its time limit counts as not passed.

- **Fuzz** runs each of `runner/src/testing/fuzz.zig`'s targets with Zig's coverage-guided fuzzer
  (`.github/scripts/test/zig-fuzz.sh`, LLVM-built, for a bounded number of runs): an image layer's tar,
  PAX and paths applied beside a directory it must not reach; image references, registry challenges
  and manifests; expressions, YAML, regular expressions, `hashFiles()` patterns, minisign
  signatures, workflow commands and problem matchers; and the runner's zstd decoder against std's,
  input for input. The targets run in four jobs ("Fuzz (images)", "Fuzz (workflow files)", "Fuzz
  (job output)" and "Fuzz (network and compression)"; `.github/scripts/test/fuzz-group.sh`), each of
  which compiles them once and runs its own three at a time (five on a machine with 16 processors or
  more), the longest first; a new target is a line in one of the lists in
  `analysis.yml`. Each target's corpus is kept in the Actions cache, with its group's. A crash,
  failed check, leak or hang fails the job, with an error naming the target and the input as an
  artifact, and the group's other targets still run. `zig build test`
  runs the same targets over their seed corpus every time. Locally: `zig build test -Dllvm --fuzz`,
  with `-Dfuzz-target=YAML` for one target.
- **Valgrind** runs every test under memcheck (`.github/scripts/test/zig-valgrind.sh`), for reads of
  memory never written and accesses outside an allocation, which Debug's safety checks miss.
  Known-benign reports are suppressed in `.github/valgrind.supp`, each with why. A run that stops
  making progress is stopped, naming the test it was in.
- **ThreadSanitizer, native** runs the native backend's tests under ThreadSanitizer on x86_64 and
  arm64, rootless and as root, with the runner binary they start for each step built with it too
  (`ZIG_TEST_SANITIZE_THREAD=1`). **ThreadSanitizer, end to end** runs the end-to-end suite on both
  backends with a runner built under it (`e2e.sh build BIN tsan`), failing on any report in the
  runner's log or the jobs'. TSan's runtime needs glibc's dynamic loader, so these builds are
  dynamically linked PIEs, not the release's static PIE, and the network library (`runner/rust/zr-net`)
  is built into them instrumented, by a pinned nightly Rust with `-Zsanitizer=thread -Zbuild-std`
  (`build-zr-net.sh ... tsan`; docs/rust-net.md, "ThreadSanitizer"). The Database tests job also
  runs the library's own tests under it (`cargo-test.sh tsan`). TSan does not intercept `mremap`,
  which Zig's page allocator grows large buffers with, and reported a race that was none;
  `runner/src/tsan_mremap.zig` is that interceptor, in these builds only, and
  `tsan-mremap-check.sh` checks before the tests that it is still needed and hides no real race.
- **Stress** runs the concurrency-sensitive tests (cancels, deadlines, the memory gate, the native
  store's locks, the broker's long-poll, log uploads;
  `.github/scripts/test/zig-race-tests.sh` names them) 100 times under stress-ng's CPU and memory load,
  and fails on the first round that fails, with its output as an artifact
  (`.github/scripts/test/zig-stress.sh`). It runs as four jobs of 25 rounds, "Stress (1/4)" to "(4/4)",
  and again on arm64, "Stress (arm64, 1/4)" to "(arm64, 4/4)": arm64's memory is weakly ordered,
  so a race x86_64 hides can show there. A pull request runs one x86_64 job of 5 rounds.
### compare

Weekly, the comparison tools (`.github/scripts/compare/`) check the expression evaluator, YAML
reader, `hashFiles()`, problem matcher regular expressions and RS256 signing (ring, through the
network library's C ABI; `rsa-diff.sh` builds the library) against the implementations they follow, on fresh random cases. One of them, `gitea-job-diff.sh`, has no
random cases: it compares the `job.Job` built from each Gitea and Forgejo task in a committed
corpus with what Gitea's own workflow model reads from the same task. Another,
`dockerfile-diff.sh`, builds the Dockerfiles of `runner/tools/dockerfile_oracle` with BuildKit and
with the runner's native builder (as root, in the job) and compares the filesystems (paths, modes,
owners, sizes, hashes, link targets) and the image configs; a fixture's `differences.txt` lists
what the native build does differently on purpose. It also lints the tools' own Go
(`.github/scripts/lint/go-lint.sh`: `go vet`, a pinned staticcheck, the race detector, and govulncheck
for information).

Three more checks run with them, for what no pull request shows:

- **Root tests on Linux 5.19** (`oldest-kernel.sh`): the oldest kernel the runner supports. Every
  other machine here has a newer one. The tests are compiled on the job's machine and run as root in
  a VM: Ubuntu 26.04, as the host, on the 5.19 kernel Ubuntu 22.04 had.
- **The default image's tools** (`image-tools.sh`): the versions pinned in
  `runner/src/steps/set_up.zig` against those GitHub's own image lists.
- **Speed** (`speed-compare.sh`): the same job on the last release and on `main`, in turns on one
  machine, with a real Gitea; the table is in the run's summary. By hand on a branch
  (`gh workflow run compare.yml --ref BRANCH`), the base is `main`, or `-f base=REF`.

A weekly run that does not pass opens an issue, and the next that passes closes it. For Speed that
is a job more than 20% slower, and by more than the times vary; by hand it never fails for the time.

### store model

`store model` checks the models of the native store's locking, deferred sync and eviction with
SPIN; each configuration must reach the states its `spin-states:` line says
([proofs/README.md](../proofs/README.md)). Each model's mutants must fail.

## Hardening

The workflows are written to be hard to turn against the repository.

- **Least privilege.** Each workflow grants nothing by default, and each job asks for only what it
  needs, with a comment saying why. Checkouts keep no credentials for later steps. Only the
  release's own jobs can publish: pull requests' and the merge queue's checks have read access
  alone ("Image" scans and builds; "Image (publish)", on a tag, pushes and attests).
- **Pinned inputs.** Actions are pinned by commit and images by digest, not by tag, which their
  owner can move. That covers BuildKit and its SBOM scanner, the JavaScript runtimes for actions (`oven/bun` and `node`,
  `runner/src/steps/js.zig`), and the job base images `ubuntu:24.04` and `ubuntu:26.04`
  (`runner/src/steps/ubuntu.zig`, checked by `.github/scripts/lint/ubuntu-pin.sh`). The packages provisioning installs come from the Ubuntu archive
  on the day they are installed, and the pre-warm logs their fingerprint. Where one is pinned
  (`runner/src/steps/provisioned_pin.zig`, checked by `.github/scripts/release/provisioned-pin.sh`), the
  runner pulls the default image already provisioned, built by `provisioned image` from the
  runner's own script, signed and by digest, instead of installing the packages from
  Ubuntu's mirrors on every new machine and empty store ([native-backend.md](native-backend.md),
  "The rootfs", has the times). A pull that fails provisions as before,
  and `RUNNER_PROVISIONED_IMAGE=false` never pulls it. zizmor is installed
  from PyPI by hash. GitHub's expression test cases are pinned by commit, the Rust crates by `Cargo.lock`'s checksums. Zig, changie,
  checksec, gitleaks and the Rust toolchain are checked against pinned checksums before they run;
  a new version fails until its checksums are updated ("Dependencies", above).
- **Verifiable releases.** Every binary and image has a signed provenance attestation saying which
  workflow built it from which commit. Check a binary built by `release.yml`
  from its tag on GitHub's own runners:

  ```sh
  gh attestation verify zig-runner-linux-x86_64 --repo Open-Blue/zig-runner \
    --signer-workflow Open-Blue/zig-runner/.github/workflows/release.yml \
    --source-ref refs/tags/<tag> --deny-self-hosted-runners
  ```

  Check the image the same way (`oci://ghcr.io/open-blue/zig-runner:<tag>`); an image rebuilt by
  hand was built from `main`, so its `--source-ref` is `refs/heads/main`. The release also carries
  its SBOM (`zig-runner.spdx.json`: the Rust crates of `Cargo.lock`, musl, libunwind and Zig's standard library, the only code compiled in
  besides the runner's own), attested too, and both attestations' bundles for checking offline
  (`--bundle zig-runner.provenance.intoto.jsonl`; `zig-runner.provenance.jsonl` up to v0.28.1), and
  each binary's debug info (`zig-runner-linux-<arch>.debug`, in `SHA256SUMS` and so attested): the
  binaries are stripped, and this resolves a leak report's or a panic's addresses
  ([OPERATIONS.md](OPERATIONS.md), "Reading a leak report"). A release is published only once all
  of it is attached.
- **Hardened binaries.** The runner runs as root on prod and parses what GitHub, registries and
  jobs send it, so its binaries are hard to exploit, and the release checks that they are before
  publishing them. Both are static position-independent executables (`runner/build.zig`'s `pie`,
  on by default, so `zig build`, the image and the release make the same binary), loaded at a
  random address. They have full RELRO, a non-executable stack, and no segment both writable and
  executable (W^X). PIE costs 0-3% on the hot paths ([docs/BENCHMARKS.md](BENCHMARKS.md),
  "Position-independent executable"). Intel CET is not available: Zig 0.17 has no
  `-fcf-protection` for Zig code. [checksec](https://github.com/slimm609/checksec) 3.2
  (`.github/scripts/release/checksec.sh`, pinned by version and checksum) fails the release, and on pull
  requests "Binaries (check)", on any binary without PIE, full RELRO, NX or W^X:

  ```sh
  .github/scripts/release/checksec.sh zig-runner-linux-x86_64 zig-runner-linux-aarch64
  ```

- **Scanned.** Trivy checks the Dockerfile and the image before a push, with its vulnerability
  database fetched once, with retries, from Google's mirror first; accepted findings are in
  `.trivyignore.yaml`, each with why. GitHub's push protection blocks pushes carrying credentials,
  and gitleaks and dependency review run as above.
- **Checked.** Every job has a time limit. The workflows, shell scripts, Dockerfile, Go tools and
  Python generators are linted (above), and the runner's Zig is fuzzed, run under Valgrind and
  ThreadSanitizer, and stressed. Vulnerabilities are reported privately
  ([docs/SECURITY.md](SECURITY.md)).
- **No pull request code with secrets.** No workflow runs on `pull_request_target`. The one
  secret a pull request's code is run with, the e2e App key (in the merge queue), is the `e2e`
  environment's, which forks do not get. Releases start from a tag the maintainer pushes.
