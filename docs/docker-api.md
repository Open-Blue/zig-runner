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

## The stages

Each stage names the Docker endpoints it adds, what serves them, and what it shows.

### 1a. The skeleton (done)

`RUNNER_NATIVE_DOCKER_API=true` starts the server.

**Endpoints:** `/_ping`, `/version`, `/info`.

**What it does:**

- Each job gets a socket in its own directory, bound into every step at `/var/run/docker.sock`.
- `DOCKER_HOST` and `DOCKER_BUILDKIT=0` are set in each step; a workflow's own `env:` wins.
- Anything else gets HTTP 501 with `not supported by zig-runner yet: <METHOD> <path>`.
- BuildKit's `/grpc` and `/session` get a hint to use the classic builder instead.

**The server never hangs on a client:**

- It caps connections.
- It puts a deadline on every wait.
- It drops request bodies it does not use.
- It throttles a client that floods it.

**What it shows:** how the CLI finds a server and negotiates an API version.

### 1b. `docker build` (done, #734)

**Endpoints:**

- `POST /build`: a tar context, with `t=`, `buildargs`, `labels`, `target` and `dockerfile`;
- `GET /images/{name}/json`;
- `POST /images/{name}/tag`;
- `DELETE /images/{name}`.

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

### 2. `docker run`

**Endpoints:**

- `POST /containers/create`, `/containers/{id}/start`, `/containers/{id}/wait`,
  `/containers/{id}/kill`;
- `POST /containers/{id}/attach`, a hijacked stream;
- `GET /containers/{id}/logs`, `/containers/{id}/json`, `/containers/json`;
- `DELETE /containers/{id}`;
- `POST /images/create`, which is pull.

**Served by:** the sandbox, the way `services.zig` runs a service. Each container gets:

- a long-running sandbox from its image's filesystem;
- a fresh overlay;
- the job's ids, capabilities and seccomp filter;
- the job's network namespace and cgroup.

Pulls go through `images.zig`, with the registry client and its tag cache.

**What it shows:** a container is namespaces, an overlay and a cgroup, nothing more. Attach and
logs show how Docker multiplexes stdout and stderr on one stream.

### 3. `docker push`

**Endpoint:** `POST /images/{name}/push`, with `X-Registry-Auth`.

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
  grant, never to the registry. Credentials go to the token service alone, and never into a log, a
  message or the progress.
- **Errors.** A registry's refusal is reported with the code and message of its error format
  (`DENIED: requested access to the resource is denied`). A cancel is returned as the cancel, with
  nothing said of a failure.

**Still to do: the endpoint.** `POST /images/{name}/push` in `docker_api.zig`: find the image in
the job's index, decode `X-Registry-Auth`, call `push.push`, and stream Docker's JSON progress
(`registry.Progress`: `Preparing`, `Layer already exists`, `Mounted from`, `Pushing`, `Pushed`,
then the digest line).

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
- **Untrusted jobs.** Whether jobs the runner does not vouch for get the API is decided per stage,
  as that stage's reach is known. Build (1b) is the first candidate.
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
