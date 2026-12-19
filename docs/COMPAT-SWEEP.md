# Compatibility sweep, 2026-12-19

Eleven open-source repositories' own CI workflows, unchanged, run on zig-runner to find what
does not work natively. `.github/scripts/compat-sweep.sh` starts a throwaway Gitea 28.3.0 in
Docker and the runner (root, native backend, `RUNNER_NATIVE_DOCKER_API=true`, labels
`ubuntu-latest,ubuntu-26.04,ubuntu-24.04,ubuntu-22.04`, 2 jobs at once) in a privileged container,
as `forge-live.sh` does. For each repository it pushes the default branch's full history and tags,
removes the workflows that were not chosen in one commit on top, and lets that push start the
run. The runner was built from main at 9ecfd399, and the sweep ran on zr-test2 (4 CPU, 6 GB).

## Results

Pass 1 ran everything with the defaults (runner container 4 GB, so each job got a 1.3 GB limit).
Pass 2 reran chi (pass 1 pushed an empty commit, which matched `paths-ignore`; the script now
pushes the real commit instead), anyhow (with `dtolnay/.github` mirrored into the instance),
whoami and zig-clap, with a 3.5 GB job limit. Pass 3 reran anyhow with `workflow_call` trusted,
and zig-clap with one job at a time.

| Repo | Commit | Workflow / jobs | Result | Cause class | Reason (key log line) |
|---|---|---|---|---|---|
| chalk/chalk | 96a79b9fd859 | main.yml: Node.js 22, 26 | 2/2 pass | | |
| pallets/itsdangerous | 672971d66a2e | tests.yaml: 3.10-3.13, PyPy | 5/5 pass | | |
| | | tests.yaml: typing | fail | zig-runner gap (default image) | no `node` on PATH, so pyright falls back to nodeenv, which fails: `nodeenv failed ... ValueError: invalid literal for int() with base 10: '0-alpha'` |
| | | tests.yaml: Windows, Mac | not run | needs macOS/Windows | |
| go-chi/chi | 7a71d40988a6 | ci.yml: test 1.25.x (ubuntu) | fail; 3 others cancelled by fail-fast | zig-runner gap (Gitea) | `GOPATH: ${{ github.workspace }}` is empty: `actions/checkout path '/src/github.com/zradmin/chi' must be relative and stay inside the workspace` |
| | | ci.yml: 4 windows-latest jobs | not run | needs Windows | |
| dtolnay/anyhow | d31ea48146d7 | ci.yml (pass 2): pre_ci | fail, so 7 jobs skipped | zig-runner gap (trust gate) | `This runner does not run jobs from 'workflow_call' events (RUNNER_TRUSTED_EVENTS: push,workflow_dispatch)` |
| | | ci.yml (pass 3): pre_ci, Rust nightly/beta/stable/1.88.0/1.68.0, Minimal versions, Clippy, Miri | 9/9 pass | | |
| | | ci.yml: Documentation, Outdated | fail | zig-runner gap (default image) | `gh attestation verify ...`: `gh: command not found` (from dtolnay/install) |
| | | ci.yml: Windows | not run | needs Windows | |
| google/gson | e44a74aa3147 | build.yml: JDK 11, JDK 17, Gson subset, GraalVM 21, Verify reproducible build | fail; 4 cancelled by fail-fast | zig-runner gap (default image) | `mvn: command not found` (setup-java and setup-graalvm passed) |
| brianc/node-postgres | 2a5850fb0db1 | ci.yml: lint | fail | zig-runner gap (default image) | `yarn: command not found` (after setup-node) |
| | | ci.yml: 11 Node x PostgreSQL jobs (`services:`) | skipped (`needs: lint`) | | the services path was not reached |
| rnubel/pgmgr | 0475d5c8e4a8 | ci.yml: lint | pass | | |
| | | ci.yml: test (10) (`container: golang:1.24-alpine` + postgres service) | fail; 4 cancelled | zig-runner gap (Gitea, `container:`) | the service started and was healthy, then the checkout failed: `could not download http://<instance>/api/v3/repos/zradmin/pgmgr/tarball/<sha>: HTTP 404` |
| traefik/whoami | 1ce75d01b697 | ci.yml: Main Process | fail | repo's own (toolchain drift) | golangci-lint v2.12.2 on Go `stable` (now 1.27): `panic: file requires newer Go version go1.27 (application built with go1.26)`. Fails the same way with 3.5 GB. `make image` (docker build) was never reached |
| mendhak/docker-http-https-echo | 184fd2ab87a9 | build.yml: build | fail | zig-runner gap (default image) | docker/setup-qemu-action: `Unable to locate executable file: docker`. The Docker API is served, but the image has no docker CLI. buildx and build-push-action were never reached |
| Hejsil/zig-clap | dd42665b9476 | main.yml: examples, lint | pass | | |
| | | main.yml: test x4 (2 jobs at once) | 1 fail, 3 cancelled, in both passes | zig-runner gap (shared tool cache) | `/opt/hostedtoolcache/zig/0.18.0-dev.1708/x64/zig: Text file busy` (exit 126) |
| | | main.yml: all 6, one job at a time (pass 3) | 6/6 pass | | |
| stefanprodan/podinfo | 8c1149619c18 | test.yml: test | fail | zig-runner gap (default image), then needs a GitHub token | fluxcd/flux-schema setup: `gh: command not found`. With gh present, `gh attestation verify` would still need a github.com token, which a Gitea job does not have |

Not run: the Windows and macOS jobs (itsdangerous 2, chi 4, anyhow 1), and other workflows
(release, CodeQL, publish, kind e2e).

## Ranked zig-runner gaps

1. **The default image lacks tools that the hosted ubuntu-latest image has** (6 of 11 repos,
   about 20 jobs failed or were skipped). These are `mvn` (gson), `yarn` (node-postgres), `node`
   (itsdangerous typing), the `docker` CLI (http-https-echo, and with it whoami's `make image`),
   and `gh` (podinfo, anyhow x2). The image is what `zig-runner --provision-script` installs:
   build-essential, python3, git, curl, jq, postgresql-client and the like. Most of these failures
   came after the `setup-*` actions had passed.
2. **Gitea sends `github.workspace` as `""`, and the runner keeps the empty value** (chi). In
   `steps/Evaluator.zig` the default is filled in only when the key is absent (`!hasKey`), and
   Gitea's task context has `"workspace": ""` (see `gitea/testdata/fetch-task.json`). Any
   `${{ github.workspace }}` in env or `with:` comes out empty.
3. **A reusable workflow's jobs come from Gitea as `workflow_call`, and the trust gate refuses
   them** (anyhow: one refused job skipped 7 more). The default `RUNNER_TRUSTED_EVENTS` should
   probably judge the caller's event. Trusting `workflow_call` made all 9 Linux jobs that
   needed no `gh` pass.
4. **Jobs running at the same time share the tool cache, so exec hits ETXTBSY** (zig-clap: it
   failed in both runs with 2 jobs at once, and passed 6/6 with one job). One job's setup-zig
   copies zig into `/opt/hostedtoolcache` while another job runs it. Related: those zig jobs spent
   about 100-130 s in the `caches` phase (`native phases ... caches=109686.5`).
5. **When the `container:` image has no git, the built-in checkout falls back to GitHub's
   `/api/v3/.../tarball` URL**, which is a 404 on Gitea (pgmgr). Gitea's archive endpoint is
   `/api/v1/repos/{o}/{r}/archive/{sha}.tar.gz`. The failed step's log also has no `##[error]` line.
6. **There is no Actions cache service on Gitea** (already documented in docs/GITEA.md). It warns in
   every repo that uses one (`getCacheEntry failed: Invalid URL`, `Cache action is only
   supported on GHES`), but it failed nothing. The runner now serves `actions/cache` for Gitea
   and Forgejo jobs itself (docs/GITEA.md, "Artifacts and the cache").

Gitea differences, not gaps: Gitea reads reusable workflows only from its own repositories (the
script mirrors `dtolnay/.github` in). Tag pushes start runs, which the trust gate refuses at once
and the script ignores. `GITHUB_TOKEN` is the instance's token, so a step that needs a github.com
token (`gh attestation verify`) cannot run here.

## Limits of the method

- Gitea only, not GitHub: Gitea-specific gaps (2, 3, 5) may not show on GitHub, and GitHub-only
  paths (the cache service, OIDC, github.com tokens) went untested.
- Fail-fast cancelled most matrices after their first failure, so one gap hides what comes after
  it. node-postgres's 11 `services:` jobs, whoami's docker build, and http-https-echo's
  buildx/build-push-action were never reached.
- One run per repository, on a shared 4 CPU / 6 GB VM with job limits of 1.3 GB (pass 1) and
  3.5 GB, far below a hosted runner's 16 GB. Flakes and memory effects were not separated by
  repeats, except for zig-clap.
- Each event commit is the upstream commit plus one commit that removes the other workflows. chi
  and zig-clap ran on the upstream commit itself (chi from pass 2 on).
