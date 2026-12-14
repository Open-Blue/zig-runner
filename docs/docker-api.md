# A Docker API without a daemon

This note sets out how zig-runner gives a job's steps Docker (`docker build`, `docker run`,
`docker push`, `docker compose`) with no Docker daemon and no engine. The runner itself answers the
Docker API, and each request becomes something the native backend already does. It is the plan for
issue #448 now that the runner is native-only (#727). It also explains how each part of Docker
works, as the code that does it is built.

## Why

GitHub's hosted Ubuntu runners come with Docker, and many workflows assume it:

- images built and pushed with `docker build`, `docker push` or `docker/build-push-action`;
- tools run with `docker run`;
- integration tests started with `docker compose up`;
- databases started from test code by Testcontainers.

A runner that cannot do these loses those workflows. The project's rule since #448 is that
containerized, image-based work must never be lost. Docker itself is optional, as long as the same
effect is had natively.

There are three ways to give a step Docker. Two of them work against the native design:

| Option | What it costs |
|---|---|
| The host's Docker socket | Whoever can use it is root on the host, and it brings back the daemon the native backend removed. |
| Rootless podman or buildah inside the step | The sandbox would have to allow nested user namespaces and loosen its seccomp filter, for every job that uses it. |
| **A Docker API the runner serves per job** | Large: a slice of the Docker API, built in stages. But no daemon, no host socket, and every container stays one of the runner's own sandboxes. |

The third is the plan. Its cost is paid in stages, and each stage is useful on its own.

## The shape: a translation layer

The Docker CLI speaks HTTP over a unix socket. The runner listens on that socket for one job and
turns each request into a call on the same parts the rest of the native backend uses:

```mermaid
flowchart LR
    CLI["docker CLI<br/>in a step"] -->|"HTTP on<br/>/var/run/docker.sock"| API["docker_api.zig<br/>(per job)"]
    API --> B["builder<br/>dockerfile.zig"]
    API --> I["images<br/>images.zig, oci/"]
    API --> S["sandbox<br/>sandbox.zig"]
    API --> N["network, volumes<br/>net.zig, volumes.zig"]
```

`docker_api.zig` should stay thin: parse the request, check it, call one of those parts, and write
Docker's answer. The logic lives in the parts, which `docker://` steps, Docker actions, `services:`
and container jobs already use. This keeps three things true:

- **One engine.** A `docker build` in a step and a Docker action build through the same code, and
  share the same layers in the store.
- **Extensible.** Another front end (a different API, a CLI, a test harness) can call the same parts.
- **Readable.** Each part can be read and taught on its own: the builder shows how a Dockerfile
  becomes layers, the sandbox what a container is, the registry client how images move.

## What is served

The endpoints the runner answers today, in the order a request is matched against them. This is
`endpoints` in `runner/src/native/docker_api.zig`, the one table the router serves from and the
"Set up job" note lists; a test fails if the router serves anything else. Other documents link
here rather than repeat it. An optional `/v1.NN` prefix (1.24 to 1.52) comes before each path;
`{name}` is an image's name, which may hold `/`s, and `{id}` a container's ID or name.

| Method | Path | Serves | Stage |
|---|---|---|---|
| `GET`, `HEAD` | `/_ping` | every command, first | 1a |
| `GET` | `/version` | `docker version` | 1a |
| `GET` | `/info` | `docker info` | 1a |
| `POST` | `/build` | `docker build` (classic) | 1b |
| `GET` | `/images/json` | `docker images` | 1b |
| `POST` | `/images/create` | `docker pull` | 2 |
| `GET` | `/images/{name}/json` | `docker image inspect` | 1b |
| `POST` | `/images/{name}/tag` | `docker tag` | 1b |
| `POST` | `/images/{name}/push` | `docker push` | 3 |
| `DELETE` | `/images/{name}` | `docker rmi` | 1b |
| `GET` | `/containers/json` | `docker ps` | 2 |
| `POST` | `/containers/create` | `docker run`, `docker create` | 2 |
| `POST` | `/containers/{id}/start` | `docker start` | 2 |
| `POST` | `/containers/{id}/attach` | `docker run`'s output (a hijacked stream) | 2 |
| `POST` | `/containers/{id}/wait` | `docker wait` | 2 |
| `POST` | `/containers/{id}/kill` | `docker kill` | 2 |
| `POST` | `/containers/{id}/stop` | `docker stop` | 2 |
| `GET` | `/containers/{id}/logs` | `docker logs` | 2 |
| `GET` | `/containers/{id}/json` | `docker inspect` | 2 |
| `DELETE` | `/containers/{id}` | `docker rm` | 2 |

Anything else gets HTTP 501 with `not supported by zig-runner yet: <METHOD> <path>`; BuildKit's
`/grpc` and `/session`, `/build?version=2` and buildx's lookup of its builder's container get a
hint to use the classic builder instead. Each stage below says what its endpoints do.

## The stages

Each stage names the Docker endpoints it adds, what serves them, and what it shows. For the stages
done, the endpoints are those of [What is served](#what-is-served).

### 1a. The skeleton (done)

`RUNNER_NATIVE_DOCKER_API=true` starts the server.

**What it does:**

- Each job gets a socket in its own directory, bound into every step at `/var/run/docker.sock`.
- `DOCKER_HOST` and `DOCKER_BUILDKIT=0` are set in each step; a workflow's own `env:` wins.
- Anything not [served](#what-is-served) gets HTTP 501, BuildKit's endpoints with a hint.

**The server never hangs on a client:**

- It caps connections.
- It puts a deadline on every wait.
- It drops request bodies it does not use.
- It throttles a client that floods it.

**What it shows:** how the CLI finds a server and negotiates an API version.

### 1b. `docker build` (done, #734)

**Endpoints:** `POST /build` (a tar context, with `t=`, `buildargs`, `target` and `dockerfile`), and
the job's images: `docker images`, `image inspect`, `tag` and `rmi`.

**Served by:** the native Dockerfile builder, `docker_action.buildImage` over `dockerfile.plan` and
`dockerfile.build`. It runs in the job's cgroup, and its layers go in the shared store, keyed with
the trust scope.

**How images are named and listed:**

- Tags are a per-job index, removed with the job. No tag is shared across jobs or trust scopes.
- The image ID is a hash of the image config and the final step key, not Docker's value. Real OCI
  digests come with push (stage 3).

**What it shows:** a Dockerfile becomes a chain of keyed steps, and a rebuild with the same inputs
is a lookup, not a build. The keys are described in docs/native-backend.md, P8.

### 1c. The builder gaps real Dockerfiles hit (done, #736)

Each is a change under the builder:

- `RUN` as a non-root `USER`;
- `RUN --mount=type=cache`;
- `ADD` of an archive.

`dockerfile.zig` refused each of these, with the reason, until #736. The same fixes widen the Docker
actions native can run. A cache mount is a cache volume of the repository in its trust scope
(docs/native-backend.md). Still refused: `RUN --mount` of a `bind`, `tmpfs`, `secret` or `ssh`, and
a cache seeded `from=` a stage.

### 2. `docker run` (done, partly)

**Endpoints:** those under `/containers/`, and `POST /images/create`, which is pull. Together they
serve `docker run` (attached or `-d`, `--rm`, `--name`, `-e`, `-w`, `-u`,
`--entrypoint`, `-h`, `-l`, `--shm-size`, `--stop-timeout`), `docker create` and `start`, `docker
logs` (`-f`, `--tail`), `docker wait`, `docker kill` (KILL, TERM, INT), `docker stop`, `docker ps`
(`-a`, `-q`, and filters by name, id, status and label), `docker inspect`, `docker rm` (`-f`) and
`docker pull`.

**Served by:** the sandbox, the way `services.zig` runs a service (`api_run.zig`). Each container
gets:

- a long-running sandbox from its image's layers, on a thread of the runner's;
- a fresh overlay, kept until the container is removed, so a container started again finds what it
  left;
- the job's ids, capabilities and seccomp filter;
- the job's network namespace, and the job's cgroup (with its services).

It has no Docker socket and none of the job's volumes. Whatever is still running when the job ends,
cancelled or not, is killed and waited for before the job's teardown goes on; its files go with the
job's directory.

Pulls go through `images.zig` and the registry client (`Backend.pullImage`), as a service's image
does, with the credentials of `docker login` (`X-Registry-Auth`). A pulled image joins the job's
images under its name (decision 4), as one layer, its filesystem; `docker run` of an image the job
does not have gets Docker's 404, and the CLI pulls it and tries again.

**How it is kept:** the containers are a per-job table (`docker_containers.zig`), gone with the job.
A container's output is a file in its directory, written as Docker's multiplexed stream: each piece
behind an 8-byte header that says whether it is stdout or stderr and how long it is. Its stderr
reaches the runner through a FIFO the sandbox's helper opens for it, so the two stay apart, as
Docker keeps them. `logs` and `attach` read the file from where they start; the file is the stream.
It is bounded (256 MiB a container): past that, output is dropped and the log says so once.

**Options:** each option of a create is carried out or refused by name, never ignored. An option at
its zero value (as the CLI sends every one it was not given) asks for nothing.

- Refused (400), as no step may have them: `--privileged`, `--network host`, `--pid`, `--ipc`,
  `--uts` or `--userns host`, `--device`, `--cap-add`, `--cgroup-parent`.
- Not yet (501): bind mounts and volumes (`-v`, `--mount`, `--volumes-from`), a TTY (`-t`), stdin
  (`-i`), other networks and their aliases, `-p` under another port than the container's own (a
  container has the job's network, where its port is already reachable as itself), restart
  policies, resource limits per container, `--security-opt`, health checks, and any option not
  named here.

**Not yet (501, each naming what is missing):** `docker exec`, `attach` to a running container's
stdin, `top`, `stats`, `cp`, `export`, `pause`, `rename`, `update`, `restart`, a TTY's resize;
`docker logs --timestamps`, `--since`, `--until`; a pull by digest; `docker kill -s` with a signal
other than KILL, TERM or INT.

**Differences from Docker, by design or for now:**

- TERM and INT reach every process of the container, as a step's stop does (`sandbox.Running.warn`),
  not only its PID 1. As in Docker, a PID 1 without a handler for TERM is not ended by it (a PID
  namespace's first process ignores what it does not handle): `docker stop` then kills it after its
  timeout.
- A start waits for any build of the job's API to finish: starts, pulls and builds use the job's
  runner state one at a time (`api_build.Builds`).
- A rootless runner's containers run as root only (its jobs have one id), and share the host's
  network, as its steps do.

**What it shows:** a container is namespaces, an overlay and a cgroup, nothing more. Attach and
logs show how Docker multiplexes stdout and stderr on one stream.

### 3. `docker push` (done)

**Endpoint:** `POST /images/{name}/push?tag=`, with `X-Registry-Auth`.

**Served by:** `oci/push.zig`, which makes an image the job holds into blobs and a manifest, and the
push half of `oci/registry.zig`, which speaks the distribution protocol both ways now.

**Done: the push client** (`push.push`, `registry.Client.pushImage`). It is given the image's
layers (`docker_images.Image.lowers`) and config, the target `registry/repository:tag`, the
credentials from `X-Registry-Auth` (`registry.parseRegistryAuth`), and the base image's reference
when known. Then:

- **Layers.** Each layer directory becomes an OCI layer: a tar in byte order of names, overlay's
  whiteouts as `.wh.` files and its opaque directories as `.wh..wh..opq`, owners as the image sees
  them, file capabilities kept. Layers are **gzip-compressed**, the one compression every registry
  and client takes.
- **Digests, once.** The tar is hashed as it is compressed (the diff id) and the gzip stream as it
  is written (the blob's digest), in one pass, into a blob of the store. The two digests are kept
  beside the layer (`oci-blob`), so the next push of that layer, by any job, sends the same blob
  without making it again.
- **The base image** goes as the blobs it was pulled as: the pull now keeps each image's manifest
  (`manifest.json`). A base whose blobs are gone from the store, and cannot be mounted, and are not
  at the registry already, goes as its flattened rootfs: one layer.
- **The protocol.** A `HEAD` per blob, and a blob the registry has is skipped. One with the base's
  repository on the same registry is mounted (`POST ?mount=&from=`); a registry that will not mount
  answers with an upload session, which takes it. Any other blob goes up in an upload session: one
  `PUT ?digest=` (the default), or `PATCH`es of a set size and an empty `PUT`. Then the config,
  then the manifest `PUT` under the tag. Its digest is the manifest's bytes' own.
- **Auth.** The pull's challenge flow, with the scope `repository:<name>:pull,push`, and `pull` on
  the repository a mount comes from. An identity token goes to the token realm by OAuth2's refresh
  grant, never to the registry. A registry token (`registrytoken`) is the bearer token itself,
  sent to the registry where it asks for one, and the token service is not asked. Credentials go
  to the registry and its token service alone, and never into a log, a message or the progress.
- **Errors.** A registry's refusal is reported with the code and message of its error format
  (`DENIED: requested access to the resource is denied`). A cancel is returned as the cancel, with
  nothing said of a failure.

**Done: the endpoint** (`docker_api.servePush`, `api_run.Runs.push`). `docker push
<name>:<tag>` finds the tag in the job's index, decodes `X-Registry-Auth`
(`registry.parseRegistryAuth`), and has the runner call `push.push` with the image's layers and
config, the runner's ids (`Backend.ids`) and the base's reference: a build records its `FROM`
(`docker_images.Image.base`), and a pulled image its own name. Without a tag (`docker push
--all-tags`) it pushes every tag of the repository, one after another, and stops at the first
that fails. The answer is Docker's stream, which the CLI shows as it does a daemon's:

- `The push refers to repository [<registry>/<repository>]`;
- for each layer, `Preparing`, then `Layer already exists`, `Mounted from <repository>`, or
  `Pushing` (with `progressDetail`'s bytes) and `Pushed`, under its short digest. The config is
  sent too but not shown, as Docker does not show it;
- for each tag, `<tag>: digest: <digest> size: <size>` and an `aux` with `Tag`, `Digest` and
  `Size`, or an `errorDetail` with the registry's words (`DENIED: ...`).

The push runs while the step that asked does, through the builds' gate, so the job's locks on
the image's layers are held throughout; it does not wait for builds and starts, since it only
reads published layers.

**Refused, before anything is sent:**

- an image the job does not have, by that tag or any (404, Docker's `An image does not exist
  locally with the tag: <name>`);
- an `X-Registry-Auth` that is not base64 of Docker's JSON (400, which never echoes it);
- a tag in the name and another in the query, or a digest (400);
- a `platform` other than this machine's linux, or one with fields not known here (501).

**Trust.** The push is made from the runner's network. A rootless runner's jobs share it. A root
runner's jobs have their own, where `localhost` is the job's (a registry in its `services:`) and
link-local is closed to them, so a push from such a job is never to a loopback, link-local or
unspecified address, whatever name or redirect leads there (`registry.Client.deny`). It says so,
as `not supported by zig-runner yet`. A private address the job may not reach is not refused yet;
neither is it for a pull.

**Still to do:**

- Upload layers in parallel, as Docker does up to five; a push sends one blob at a time.
- Stop a push when its client goes, or when its step ends: until then the step's end waits for
  it, as it does for a pull, bounded by each request's own deadline.
- A registry on the job's own `localhost` (a `services:` registry) from a root runner, which
  needs the push made from the job's network.
- Refuse the private ranges a root runner's job may not reach (`net.lan_blocked`, less
  `RUNNER_NATIVE_EGRESS_ALLOW`), for pushes and pulls both.

**What it shows:** the OCI distribution protocol in both directions, and why a layer's digest, not
its name, is what moves.

### 4. Compose

**Endpoints:** `/networks` (create, connect, inspect, remove), `/volumes` (create, inspect, remove),
and the container options compose sets: labels, aliases, health checks, depends-on waits.

**Served by:**

- `volumes.zig`, for volumes;
- `net.zig`, for networks;
- the name resolution `services:` already gives a job (`Backend.serviceHosts`).

A job has one network today. Compose's networks start as aliases on it, and separate networks are a
later choice.

**What it shows:** multi-container wiring: names, networks and start order.

### 5. BuildKit and buildx

**Endpoints:** `/session` and `/grpc`, which hijack the connection for HTTP/2 and BuildKit's gRPC
control API. `docker/build-push-action` always uses buildx, so this is the stage that serves the
most common real-world build.

**Served by:** the same builder, behind BuildKit's protocol. There is a head start in git history.
The Dagger engine is built on BuildKit, and the runner answered that engine's session the way
buildx's would need answering: an HTTP/1.1 upgrade, then gRPC over HTTP/2. That code lives in
`engine.zig` (its `h2` part) and `hpack.zig`, an HPACK decoder (RFC 7541) with a fuzz target and a
differential test against a reference implementation. Both go with the Dagger code (#727's
follow-up), so this stage starts by restoring them as a server of the runner's own. The network
library (zr-net) is a client and speaks HTTP/1.1 only, so it is no help here.

**What it shows:** what BuildKit adds over the classic builder: sessions, a build graph, and
content streamed on demand.

## Decisions carried from #448, updated for native-only

1. **The classic `/build` comes first.** buildx gets a clear 501 with a hint until stage 5.
2. **No fallback.** Before #727, a job whose steps needed more Docker than native had went to
   Dagger. There is no Dagger now. With the API off, a step's `docker` fails as it would on a
   machine with no daemon. With it on, an endpoint not built yet answers 501, naming what is
   missing. The job log should make that plain.
3. **The image ID is the runner's own.** A push gives the image its real OCI digests (stage 3).
4. **Tags are per job.** Nothing is shared across jobs or trust scopes; layers are, keyed with the
   trust scope, as the store already does.
5. **Rootless runners** use the same design, tested once.
6. **The `docker` CLI is the workflow's to bring** (an image that has it, or a setup action). The
   runner serves only the API.

## Trust

Every endpoint that builds or starts a container gives a step more reach. The rules:

- **Opt-in per pool.** `RUNNER_NATIVE_DOCKER_API` stays off by default.
- **Per job.** Each job's socket is in its own directory, reachable only from its own steps, and
  removed with the job.
- **No new privilege.** A container the API starts is a sandbox like any step's, with the same ids,
  capabilities, seccomp filter, cgroup limits and network rules. The API never hands a step
  anything a step could not already have.
- **Untrusted jobs.** A job whose cache scope is `untrusted` (one the runner does not vouch for,
  or a fork's pull request) gets no API unless the operator sets
  `RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true`; "Set up job" says which (`Backend.base`). One switch
  for every stage: whether a stage should go to such jobs by default, once its reach is known, is
  still open.
- **Secrets.** Build arguments and registry credentials never reach a log.

## Tests

- **Real CLI traffic, replayed.** Stage 1a's tests use requests shaped like the CLI's. Each stage
  adds a capture from a real `docker` of the endpoints it serves.
- **A real `docker` on a native job in CI**, including the overlayfs and arm64 jobs.
- **Negative tests:**
  - an endpoint not built yet answers within a second;
  - BuildKit gets its hint;
  - a build argument never reaches the log;
  - an untrusted job never sees a trusted job's tag.
- **The Dockerfile oracle** (`runner/tools/dockerfile_oracle`), run through the API path as well as
  the action path.

## Open questions

- **Default on?** Should `RUNNER_NATIVE_DOCKER_API` become the default once build and run work,
  since GitHub's runners have Docker by default?
- **Shared images?** Should built images be shareable across jobs of the same trust scope (a
  `docker build` in one job, `docker run` in the next), as layers already are?
- **Networks.** One network per job with aliases, or real separate networks for compose?
- **The order of stages 2 and 3.** For build-and-push pipelines, push matters more than run. Real
  workflows should decide.
