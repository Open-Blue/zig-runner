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
`{name}` is an image's name, which may hold `/`s, and `{id}` a container's ID or name (an exec's
ID, a network's ID or name, a volume's name), which does not.

| Method | Path | Serves | Stage |
|---|---|---|---|
| `GET`, `HEAD` | `/_ping` | every command, first | 1a |
| `GET` | `/version` | `docker version` | 1a |
| `GET` | `/info` | `docker info` | 1a |
| `POST` | `/build` | `docker build` (classic) | 1b |
| `GET` | `/images/json` | `docker images` | 1b |
| `POST` | `/images/create` | `docker pull`; buildx's pull of `moby/buildkit`, stood in for | 2, 5b |
| `POST` | `/images/load` | `docker load` of a build's own `--load` | 5b |
| `GET` | `/images/get` | `docker save` (`?names=`; grype's `docker:` source) | 3 |
| `GET` | `/images/{name}/json` | `docker image inspect`; `moby/buildkit`'s after its pull | 1b, 5b |
| `POST` | `/images/{name}/tag` | `docker tag` | 1b |
| `POST` | `/images/{name}/push` | `docker push` | 3 |
| `GET` | `/images/{name}/get` | `docker save` of one image | 3 |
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
| `POST` | `/containers/{id}/rename` | `docker rename`; `docker compose up` when a service changed | 4 |
| `GET` | `/events` | `docker events` of containers; an attached `docker compose up` | 4 |
| `POST` | `/grpc` | `docker buildx build` (BuildKit's API, upgraded to h2c) | 5 |
| `POST` | `/session` | the CLI's session for a build (upgraded to h2c) | 5 |
| `POST` | `/containers/{id}/exec` | `docker exec` in a container of the job's; buildx's two `buildctl` commands in its builder | 2, 5b |
| `PUT` | `/containers/{id}/archive` | buildx's copy of its builder's (empty) config | 5b |
| `POST` | `/exec/{id}/start` | the exec, run (a hijacked stream; `-d` answered at once) | 2, 5b |
| `GET` | `/exec/{id}/json` | its state and exit code | 2, 5b |
| `GET` | `/networks` | `docker network ls` | 4 |
| `POST` | `/networks/create` | `docker network create` | 4 |
| `GET` | `/networks/{id}` | `docker network inspect` | 4 |
| `POST` | `/networks/{id}/connect` | `docker network connect` | 4 |
| `POST` | `/networks/{id}/disconnect` | `docker network disconnect` | 4 |
| `DELETE` | `/networks/{id}` | `docker network rm` | 4 |
| `GET` | `/volumes` | `docker volume ls` | 4 |
| `POST` | `/volumes/create` | `docker volume create` | 4 |
| `GET` | `/volumes/{id}` | `docker volume inspect` | 4 |
| `DELETE` | `/volumes/{id}` | `docker volume rm`; `docker buildx rm`: its builder's state volume | 4, 5b |

The `docker-container` driver's builder shares the container entries with the job's own
containers: its GPU probe and its `buildx_buildkit_*` container answer as [stage 5b](#5b-the-docker-container-driver-stood-in-for)
says, any other container as stage 2 does: an exec of the builder's is its `buildctl`, any other
is `docker exec` in a container of the job's. A copy into anything but the
builder's is 501 naming it (`docker cp`). Anything else gets
HTTP 501 with `not supported by zig-runner yet: <METHOD> <path>`; `/build?version=2` gets a hint
that BuildKit's builds come through `/grpc`. Each stage below says what its endpoints do.

## The stages

Each stage names the Docker endpoints it adds, what serves them, and what it shows. For the stages
done, the endpoints are those of [What is served](#what-is-served).

### 1a. The skeleton (done)

`RUNNER_NATIVE_DOCKER_API=true` starts the server.

**What it does:**

- Each job gets a socket in its own directory, bound into every step at `/var/run/docker.sock`.
- `DOCKER_HOST` is set in each step (and `DOCKER_BUILDKIT=0`, until stage 5); a workflow's own
  `env:` wins.
- Anything not [served](#what-is-served) gets HTTP 501 with `not supported by zig-runner yet:
  <METHOD> <path>`.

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
- `docker images` takes the filters `reference` (`docker images NAME[:TAG]`, matched as Docker
  matches it: the tag, then its name alone, with `*` and `?` stopping at a `/`), `dangling` and
  `label`. With a `reference` filter an image is listed with only the tags that match. Another
  filter (`before`, `since`, `until`) is answered 501 by name, since a filter not applied would
  list the wrong images.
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
(docs/native-backend.md). Still refused: `RUN --mount` of a `bind`, `tmpfs` or `ssh`, and a cache
seeded `from=` a stage. A `secret` mount is served to buildx builds only (stage 5, "As built"): the
classic builder and a Docker action have no client to fetch one from, and refuse it by name.

### 2. `docker run` (done, partly)

**Endpoints:** those under `/containers/`, and `POST /images/create`, which is pull. Together they
serve `docker run` (attached or `-d`, `--rm`, `--name`, `-e`, `-w`, `-u`,
`--entrypoint`, `-h`, `-l`, `--shm-size`, `--stop-timeout`, `-p`, `-t`, `-v` and `--mount
type=bind`), `docker create` and `start`, `docker
logs` (`-f`, `--tail`), `docker wait`, `docker kill` (KILL, TERM, INT), `docker stop`, `docker ps`
(`-a`, `-q`, and filters by name, id, status and label), `docker inspect`, `docker rm` (`-f`),
`docker exec` (`-i`, `-t`, `-d`, `-e`, `-w`, `-u`) and `docker pull`.

**Served by:** the sandbox, the way `services.zig` runs a service (`api_run.zig`). Each container
gets:

- a long-running sandbox from its image's layers, on a thread of the runner's;
- a fresh overlay, kept until the container is removed, so a container started again finds what it
  left;
- the job's ids, capabilities and seccomp filter, and, as in Docker, no `no_new_privs` on a root
  runner: a setuid program in it (an init script's `sudo`) reaches the job's own root, nobody on
  the host, and no more than Docker's capabilities and the filter allow (docs/native-backend.md,
  "Services: setuid and no_new_privs"). `--security-opt no-new-privileges` (`SecurityOpt`) sets
  it;
- the job's network namespace, and the job's cgroup (with its services).

It has no Docker socket and none of the job's cache volumes: only the binds it asks for (below), and
volumes of its own ([stage 4](#4-compose-done-but-for-what-is-named-below)).
Whatever is still running when the job ends,
cancelled or not, is killed and waited for before the job's teardown goes on; its files go with the
job's directory.

Pulls go through `images.zig` and the registry client (`Backend.pullImage`), as a service's image
does, with the credentials of `docker login` (`X-Registry-Auth`). A pulled image joins the job's
images under its name (decision 4), as one layer, its filesystem; `docker run` of an image the job
does not have gets Docker's 404, and the CLI pulls it and tries again.

**How it is kept:** the containers are a per-job table (`docker_containers.zig`), gone with the job.
A container's output is a file in its directory, written as Docker's multiplexed stream: each piece
behind a header that says whether it is stdout or stderr, how long it is and when it came. Its stderr
reaches the runner through a FIFO the sandbox's helper opens for it, so the two stay apart, as
Docker keeps them. `logs` and `attach` read the file from where they start. `logs` serves
`--timestamps`, `--since`, `--tail` and `-f`, but not `--until`.
It is bounded (256 MiB a container): past that, output is dropped and the log says so once.

**A TTY (`docker run -t`):** the container's program gets a pty, as runc gives one:

- The pty comes from the container's own `/dev/pts` (a `devpts` of its own, `newinstance`).
- It is the program's stdin, stdout and stderr, and its controlling terminal, in a session of its
  own. `tty` prints `/dev/pts/0`.
- `TERM=xterm` is set unless the image or the request sets `TERM`.
- The window's size is the create's (`ConsoleSize`, which the CLI sends from a terminal).

PID 1 opens the pty inside the sandbox and hands its master to the sandbox's helper over a socket
(`SCM_RIGHTS`). A reader the helper forked before it made the container's PID namespace copies the
master into the helper's stdout. Being outside that namespace, the reader outlives the container's
processes and takes the last of their output.

Docker's log of a TTY container is one stream, and so is this one: all of it is stdout, and the
pty's own line endings (`\r\n`) are kept. `docker logs` and `attach` send it raw
(`application/vnd.docker.raw-stream`), with no frame headers, and `docker inspect` shows
`Config.Tty: true`.

A resize (`POST /containers/{id}/resize`) is answered 200 while the container runs, as Docker
answers it, and is not applied: the master is the helper's, out of the runner's reach, so a TTY
keeps its create's size. The CLI asks for a resize only when its own output is a terminal, which a
job's step never is. `-i` (stdin) is still not served.

**Bind mounts (`-v SRC:DST[:ro]`, `--mount type=bind,src=,dst=[,readonly]`):** a container gets
the step's own `SRC`, as the step that ran `docker run` sees it. Reads and writes go both ways: what
the container writes there the step sees, and so do the job's later steps. This is Docker's bind of
a host path, where the step is the host. `$PWD` is the step's workspace, so `docker run -v
$PWD:/src` works as it does on GitHub's hosted runners.

- **Who asked:** the API socket's peer (`SO_PEERCRED`), the step's `docker` CLI. The runner checks
  it is one of the job's processes before it uses it: its mount namespace is a sandbox's, it is in
  the job's cgroup, and its user namespace is the job's (on a root runner, one that maps the job's
  root at the slot's ids; on a rootless one, the job's own or one below it). Any other process is
  refused (403).
- **How the source is found:** a child of the runner's joins the step's user and mount namespaces
  (`setns`), becomes the step's root, and opens `SRC` from the step's root with `openat2`
  (`RESOLVE_IN_ROOT`, no magic links). A symlink resolves inside the step's root, never onto the
  runner's or the host's files. The open has the step's own permissions.
- **What is mounted:** a recursive, detached clone of the source's mount (`open_tree`, as Docker's
  `rbind`), set nosuid and nodev (and read-only for `:ro`, throughout, with `mount_setattr`). The
  container's sandbox moves it to `DST` (`move_mount`), found through no other mount of the
  container's, so an image's symlink cannot point the bind elsewhere. The mount point is made as
  the source's kind: a directory, or an empty file for a file.
- **Ids:** the container sees the same owners the step sees. Both are in the job's ids.
- **A missing source:** `-v` makes it, a directory and its parents, as the step's root, as Docker
  makes a missing host path. `--mount` refuses it (400 `bind source path does not exist`), as
  Docker does.
- **Each start:** a detached mount can be cloned only from the mount namespace it came from. So
  the runner holds the step's namespaces for as long as the container is there, and clones the
  mount again there for each start: `docker start` of a stopped container gets its binds again,
  even after the step that made it has ended. A kernel before Linux 6.15 cannot clone a detached
  mount, so there the first start uses the create's own mount, and a container with binds starts
  only once. Everything is closed when the container is removed, or at the job's end.
- **Refused:** propagation other than private (`shared`, `slave` and their `r` forms, 501),
  `--mount`'s `bind-nonrecursive` (501), a source in the step's `/proc` or `/sys` (400, checked by
  path and by the opened filesystem's type) or `/dev`, and a target inside `/proc`, `/sys` or
  `/dev`, at or above the files the sandbox puts in `/etc` (`hosts`, `resolv.conf`, `hostname`), or
  inside another bind's (501). Two binds at one target are Docker's `Duplicate mount point` (400).
  SELinux's `z` and `Z` are taken and do nothing, as on a Docker host without SELinux, with a
  warning in the create's `Warnings`.
- **The kernel:** `open_tree`, `move_mount` and `mount_setattr` need Linux 5.12. An older kernel
  gets a 501 that says so.

Named and anonymous volumes are [stage 4](#4-compose-done-but-for-what-is-named-below)'s;
`--volumes-from` and `--mount type=tmpfs` are still 501.

**`docker exec` (#946):** a process in the running container, as `runc exec` starts one. It is
`container_exec.zig`.

- **Where it runs:** in the container's user, mount, PID, UTS, IPC and network namespaces and its
  cgroup, at its PID 1's root. It has the container's capabilities, seccomp filter and
  no_new_privs, so it can do nothing the container's own processes cannot. It runs as the
  container's user or `-u`'s (looked up in the container's own `/etc/passwd` and `/etc/group`,
  its layer first), in its working directory or `-w`'s. Its environment is the container's with
  `-e`'s over it, and `HOME` from the user's entry when neither sets it.
- **How it gets there:** the runner finds the container's PID 1 through its sandbox's helper, by
  a pidfd held since the helper started, so a pid another process took later is never followed.
  It waits for PID 1 to run the container's program, at most 10 s: until then the container's
  namespaces are still being made, and `docker run -d` followed at once by `docker exec` does
  not join them half made. It opens PID 1's namespaces, and checks PID 1 and the helper are both
  still alive once it has, so what it opened is the container's. A helper of its own (`zig-runner
  native-exec`), started with those descriptors, joins the cgroup, then the namespaces in the
  order the container's helper made them: the job's, the container's user namespace, then the
  rest. It becomes that namespace's root, takes PID 1's root, and forks the exec into the
  container's PID namespace. The exec dies with the helper, and with the container: the end of
  its PID namespace kills it.
- **Its streams:** the start's connection is hijacked (`101 UPGRADED`), as the CLI asks. What the
  client sends is the exec's stdin with `-i` (`AttachStdin`), and the client's half-close ends
  it. Its stdout and stderr come back apart in Docker's frames. With `-t` the exec has a pty of
  the container's own `/dev/pts`, as a `-t` container has, at the start's `ConsoleSize`. Its
  output is then one raw stream. The stream ends when the exec's stdout and stderr have, or soon
  after its helper has ended. The exit code is in the exec's inspect before the stream ends, so
  the CLI's inspect right after finds it.
- **`-d`:** answered 200 at once, and the exec runs on with its stdio on `/dev/null`. Its inspect
  shows it running, then its code.
- **Refused:** an exec of a container that is not running (409, as Docker answers), `--privileged`
  (400, as a container's), a non-root `-u` on a rootless runner (501, as for a container), and any
  other option not at its zero value (501). A program that is not there exits 127, and one that
  cannot run exits 126, saying so on stderr as Docker's runtime does. A working directory that
  cannot be entered exits 126.
- **Not yet:** resizing an exec's pty (`POST /exec/{id}/resize`, 501). The CLI asks for it only
  from a terminal, and says so and goes on.

**Options:** each option of a create is carried out or refused by name, never ignored. An option at
its zero value (as the CLI sends every one it was not given) asks for nothing.

- Refused (400), as no step may have them: `--privileged`, `--network host`, `--pid`, `--ipc`,
  `--uts` or `--userns host`, `--cap-add`, `--cgroup-parent`, and any `--device` but `/dev/kvm`. Two privileged
  containers are stood in for instead, and run nothing: buildx's builder (5b) and setup-qemu's
  `tonistiigi/binfmt` ([QEMU's binfmt handlers](#qemus-binfmt-handlers)).
- `--device /dev/kvm` and `--gpus`: given where the operator allows them and the runner vouches for the
  job, else refused (400) ([Devices](native-backend.md#devices)).
- Not yet (501): `--volumes-from`, tmpfs mounts, one mount inside another, stdin
  (`-i`), `--network none` and `--network container:NAME`, a UDP or SCTP port under another number (`-p
  5353:53/udp`), `-p` on an address other than `0.0.0.0`, `::` or `127.0.0.1`, restart
  policies, resource limits per container, any `--security-opt` but `no-new-privileges`,
  and any option not named here.

**Not yet (501, each naming what is missing):** `attach` to a running container's stdin, `top`, `stats`, `cp`, `export`, `pause`, `rename`, `update`, `restart`;
`docker logs --timestamps`, `--since`, `--until`; a pull by digest; `docker kill -s` with a signal
other than KILL, TERM or INT.

**Differences from Docker, by design or for now:**

- `-u` (`User`): a container's user and group are the job's ids, 0 to 65535 in its user
  namespace, as an image expects. A uid or gid past them (`-u 1001000`, a test that the image runs
  as a user it never named) is mapped too, to one host id that is the job's slot's alone, so the
  container runs as it as it would on Docker, which has no user namespace and runs any uid. One
  such id per container: a `docker exec -u` of another id past 65535 is refused by name (501), as
  the namespace has no mapping to switch to. Files it makes in a bind mount are owned on the host
  by that slot's id, and show in the job's own view as `nobody`. On a rootless runner the jobs
  have one id, root's, and any other `-u` is refused by name (501), as before.
- `-p` publishes on the job's network, not the host's. A container has the job's network, so its
  port is reachable as itself already: `-p 8080:8080` and a bare `-p 8080` ask for nothing more.
  Under another number (`-p 8080:8888`), the job's `localhost:8080` (127.0.0.1 and `::1`) is
  relayed to the container's 8888 while it runs, by the relay a service's port has
  (`forward.zig`, as the job's `nobody` in the job's cgroup), and the relay goes when the
  container ends. A second container relaying the same port is refused at its start, as Docker's
  `port is already allocated`. `docker inspect` (`NetworkSettings.Ports`) and `docker ps` show the
  mapping while it runs.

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

**Done: `docker save`** (`docker_api.serveSave`, #954). `GET /images/get?names=…`, the Docker
client's `ImageSave` (`docker save`, and the `docker:` source of image scanners such as grype),
and `GET /images/{name}/get` answer the job's image as the tar Docker 25 and later write:

- **Its layout** is the push's (`push.Layout`): the same blobs, its layers gzip-compressed as the
  containerd store saves them, under `blobs/sha256/`, with `index.json` (each name in full,
  `docker.io/library/app:v1`) and `oci-layout`. Docker's `manifest.json` beside it lists the
  config and the layers by their paths, and `RepoTags` as Docker writes them (`app:v1`), so
  `docker load` and `tarball` readers (go-containerregistry's, which grype uses) both take it.
- **Its names:** a tag saves that tag; a repository without a tag saves every tag of it, as
  Docker does; an ID saves the image with no `RepoTags`. An image the job does not have is
  Docker's 404 `No such image`. Names of two different images are 501: one image a tar, for now.
- **Streamed:** the layers are made or taken in the store first (a layer pushed or saved before
  is not made again), then the tar goes out as it is read, one chunk at a time, so no image is
  held in memory.

`repositories`, the legacy file older `docker save`s wrote beside `manifest.json`, is not written:
nothing that reads `manifest.json` needs it.

### 4. Compose (done, but for what is named below)

**Endpoints:** those under `/networks` and `/volumes`, and the container options Compose sets.

**What it shows:** multi-container wiring: names, networks and start order.

What the real CLI sends was recorded first (Compose 5.8.1 against Docker 29.1.3, through a proxy).
`docker compose` is a client like any other: for each project it makes a network and its volumes,
then creates, starts and inspects containers, finding its own again by their labels.

#### As built

**A network is a name, not a wall** (`api_networks.zig`). A job has one network, and every container
of it is there. `docker network create` keeps a record: an ID, a name, labels, and which containers
joined with which aliases. `docker network inspect` says so (`Options`: `zig-runner`), and gives no
subnet, since there is none. What follows from it:

- **Containers of two networks reach each other.** An option that asks for a wall or an address is
  501 by name: `--internal`, a subnet or a fixed address, IPv6, a driver other than `bridge`, any
  `-o` option.
- **A port has one listener in the whole job.** Two postgres containers, each on 5432, are fine on
  Docker; here the second one's bind fails. When a container ends with an error and its output
  says an address was in use, its log gets a last line from the runner that says why and lists what
  else is running. Give one of them another port.
- **A container listening on 127.0.0.1 alone** is still reached by the job's steps and other
  containers on `localhost`, which on Docker it is not.
- Removing a network a running container is in is Docker's 403; a container whose network was
  removed while it was stopped does not start (404).

**Names** (`container_names.zig`). While it runs, a container's name, short ID, hostname and network
aliases (Compose's service names among them) resolve in every container of the job, whichever
networks they are in, and not in the job's steps, as on Docker. They are lines of one hosts file
bound at `/etc/hosts` in every container, changed in place, so a container already running finds one
started later. Service names of two containers (`--scale`, two projects with a `db` each) are one
line: every name leads to the same place.

On a root runner a name stands for the job's own address, not the loopback, so postgres asks another
container for its password as it does on Docker (its image trusts only 127.0.0.1). A rootless job has
no address of its own: there a name is 127.0.0.1, and such a server trusts its neighbours.

**Volumes** (`api_volumes.zig`). `-v name:/path`, `-v /path`, `--mount type=volume` and Compose's
`volumes:` are directories of the job's: they outlive their containers and go with the job. A new
one is filled from the image of the first container that mounts it, with the owners and modes the
image has there, unless `nocopy` is asked for. An anonymous one goes with `docker rm -v` and `--rm`.
A volume in use by any container, running or not, is not removed (409).

- The runner fills a volume only before any container has had it, since it writes as root on a root
  runner. So a volume first mounted where the image has nothing stays empty, where Docker would fill
  it from a later container's image.
- A path the image declares as a `VOLUME` is in the container's own layer, not in a volume.
- `Mountpoint` and a mount's `Source` are empty: the directory is no path of the job's.
- A driver other than `local`, and driver options, are 501.

**Health checks** (`api_health.zig`), from the create (`--health-cmd`, Compose's `healthcheck:`) over
the image's `HEALTHCHECK`, which a Dockerfile built in the job keeps too. Each check is an exec in the
container, as its own user, and the container's health is Docker's: `starting`, then `healthy` after
a check that passes or `unhealthy` after `retries` failures in a row, for as long as it runs.
`docker inspect` has the last five checks and what they wrote; `docker ps` shows and filters on it.
`docker compose up --wait` and `depends_on: condition: service_healthy` ask for no more than that.

- A container's checks start at least 100 ms apart, however short an interval is asked for.
- `localhost` in a container is 127.0.0.1 alone, whatever the host's own hosts file says, as Docker's
  containers have no `::1`: `wget http://localhost:8080/` finds a server that listens on IPv4 only.
- The shell form runs under `/bin/sh`: a Dockerfile's `SHELL` is not kept with its image.
- `services:` have a checker of their own (`health.zig`): it only has to say once that a service is
  ready.

**Restart policies** (`--restart`, Compose's `restart:`): `always`, `unless-stopped` (the same here, as
no daemon starts again under a job) and `on-failure[:N]`. A container whose process ended runs again on
its own files, volumes and binds, after Docker's pause: 100 ms, doubled each time up to a minute, and
100 ms again after a run of ten seconds. Until its next process is there it is `restarting`, and an exec
or an attach is refused (409), as in Docker: once it is `running`, an exec finds it.

- `docker stop`, `kill` and `rm -f` end it for good, in its pause too. So does the job's end: nothing
  runs again once the job's containers are being stopped.
- It keeps its name and its published ports while it is between runs.
- A container whose sandbox could not be made does not run again: it would fail the same way.
- Before Linux 6.15 a container with bind mounts runs once (see "Each start" in
  [stage 2](#2-docker-run-done-partly)): it keeps that run's exit code, and its log says why it was not run again.
- `docker logs -f` and `attach` end with each run, as Docker's do, and Compose follows the next.

**Events** (`api_events.zig`): `docker events` tells of containers alone: `create`, `start`, `die`, `kill`,
`stop`, `destroy`, `rename` and `health_status`. The last 256 are kept for `--since`. Docker also tells of
execs, attaches, images, networks and volumes: a filter for those is answered, with nothing.

**Limits**, per job: 64 networks, 256 volumes; per container: 32 networks, 64 aliases on each, 128
mounts.

#### Not served yet

`docker compose up` (attached, `-d`, `--wait`, `--abort-on-container-exit`), `ps`, `logs`, `exec`, `stop` and
`down` (`-v`) work for a file that asks for none of these; each is 501 by name:

- **A container's stdin**, which `docker compose run` always asks for, and `docker run -i`.
- **`docker restart`, `top` and `cp`.**
- **tmpfs mounts, `extra_hosts`, and a mount inside another** (`.:/app` with `/app/node_modules`).

### 5. BuildKit and buildx (done: buildx's `docker` driver, and `docker-container` as 5b)

**Endpoints:** `/session` and `/grpc`, which hijack the connection for HTTP/2 (h2c) and BuildKit's
gRPC APIs. `docker/build-push-action` always uses buildx, so this is the stage that serves the
most common real-world build.

#### What buildx sends (captured)

A real buildx (0.30.1, Ubuntu's `docker-buildx`) was run against Docker 29.1.3 through a proxy
that recorded every byte, then decoded (HTTP/1.1, HTTP/2 frames, HPACK, gRPC messages). The
default builder uses buildx's `docker` driver: it talks to the daemon's socket, nothing else.

`docker buildx version` sends nothing. `docker buildx inspect` (with or without `--bootstrap`) and
`docker buildx ls`, which `docker/setup-buildx-action` runs:

1. `HEAD /_ping`, `GET /version`.
2. `POST /grpc` with `Connection: Upgrade`, `Upgrade: h2c`, an empty body. The daemon answers
   `101 Switching Protocols` and its HTTP/2 SETTINGS; the client then sends HTTP/2's preface. The
   daemon is the gRPC **server** on this connection.
3. `moby.buildkit.v1.Control/ListWorkers` (the worker's id, labels, platforms, GC policy) and
   `Control/Info` (BuildKit's version).

`docker buildx build --load -t x --build-arg ... --label ... --iidfile f --metadata-file m .`:

1. `/_ping`, `/version`, `/info`, and `/grpc` (`ListWorkers`), as above.
2. `POST /session`, also upgraded to h2c, with `X-Docker-Expose-Session-Uuid` (the session's id),
   `X-Docker-Expose-Session-Sharedkey`, and one `X-Docker-Expose-Session-Grpc-Method` header for
   each method the client serves. Here the roles turn: the **client** is the gRPC server, and the
   daemon calls it. It serves `FileSync/DiffCopy` and `TarStream`, `Auth/Credentials`,
   `FetchToken`, `GetTokenAuthority`, `VerifyTokenAuthority`, `Secrets/GetSecret`,
   `SSH/CheckAgent` and `ForwardAgent`, and gRPC health.
3. On `/grpc`, a probe build: `Control/Status` and `Control/Solve` (a build id, the session,
   `Internal: true`, no frontend), then `LLBBridge/Ping` (the gateway's capabilities, sent with
   header `buildkit-controlapi-buildid`) and an empty `LLBBridge/Return`.
4. The build itself, on the same connection:
   - `Control/Status(ref)`: a server stream of `StatusResponse` (vertexes, their progress
     statuses, logs) until the build ends.
   - `Control/Solve`: the ref, the session, **no frontend** (`Frontend: ""`), the frontend
     attributes (`filename`, `build-arg:NAME`, `label:NAME`, `target`, `platform`,
     `image-resolve-mode`, `attest:provenance`, and buildx's git metadata `vcs:source`,
     `vcs:revision` and `vcs:localdir:<local>`), and the exporters: type `moby` with `name`
     (comma-separated tags) and, for `--push`, `push=true`. Its answer comes when the build and
     export end: `containerimage.digest`, `containerimage.descriptor` (base64 JSON) and
     `image.name`, from which buildx writes `--iidfile` and `--metadata-file`. A failure is a gRPC
     status 2 with the message, which buildx prints as `ERROR: failed to build: ...`.
   - `LLBBridge/Ping`, then `LLBBridge/Solve` with frontend **`dockerfile.v0`** and the same
     options: the gateway. buildx runs its build as a gateway client (`client.Build`), so the
     Dockerfile frontend is asked for by name and runs on the server. The answer is a result: a
     ref id, metadata (`containerimage.config`, `refs.platforms`), and the LLB definition the
     frontend made, which buildx only hands back.
   - `LLBBridge/Return` with that result. Then the server exports it and answers the `Solve`.
5. While the frontend runs, the daemon calls the client over `/session`:
   - `FileSync/DiffCopy` with headers `dir-name: dockerfile` and `followpaths: Dockerfile`, for
     the Dockerfile; then `dir-name: context` with `followpaths: .dockerignore`; then the context
     with `exclude-patterns` (the `.dockerignore`, applied by the client) and `followpaths` (what
     the Dockerfile's `COPY`s name). DiffCopy is fsutil's packet stream: the client sends a
     `STAT` per file and an empty one; the server sends `REQ` for the files it wants by index;
     the client sends each as `DATA` packets and an empty one; then `FIN` both ways.
   - `Auth` calls for a pull of the base image (the client's `docker login`), when the registry
     challenges the pull, and `Auth/Credentials` for a push. Captured against two local
     registries (registry:2 with htpasswd, and registry:2 with token auth and a token service of
     the capture's own that logs who asks it), Docker 29.1.3 (BuildKit v0.26.2), buildx 0.30.1
     and 0.39.1:
     - `Basic` (htpasswd): `Auth/Credentials` with the registry's host (`127.0.0.1:5060`); the
       answer is the user and the password, which BuildKit sends to the registry.
     - `Bearer` (a token service): `Auth/GetTokenAuthority` (the host and a 32-byte salt; the
       answer is a public key the client makes from the salt and a seed of its own), then
       `Auth/FetchToken` (client id `buildkit-client`, the host, the challenge's realm and
       service, the scope `repository:team/base:pull`). The **client** asks the token service,
       with its login (an OAuth2 password grant, then a GET with Basic where the POST is not
       served), and answers the token: the daemon never has the password.
     - The same with `BUILDKIT_NO_CLIENT_TOKEN=1` in the client's environment:
       `GetTokenAuthority` is answered `Unavailable` ("client side tokens disabled"), and
       BuildKit asks `Auth/Credentials` and the token service itself.
     - With no login: `Auth/Credentials` answers nothing, and the token is asked for
       anonymously.
     - BuildKit keeps a registry's token across sessions: a later build asks
       `Auth/VerifyTokenAuthority` (the client signs BuildKit's nonce with the key it gave), or
       `Credentials` to compare, before it uses a token an earlier session got.
6. A `RUN --mount=type=secret` (`docker buildx build --secret id=tok,env=VAR` or `src=file`,
   build-push-action's `secrets:`, `secret-files:` and `secret-envs:`): the Solve says nothing of
   secrets, and the Dockerfile frontend finds them in the Dockerfile. When a RUN that mounts one
   runs (not when it is taken from the cache), the daemon calls the session's
   `moby.buildkit.secrets.v1.Secrets/GetSecret` with the id alone (field 1, no annotations), once
   per mount; the client answers the value (field 1), or `NotFound` with no message for an id it
   was not given. buildx serves the method whether or not `--secret` was given.
7. `--cache-from` and `--cache-to` (build-push-action's `cache-from:` and `cache-to:`), captured
   from buildx 0.30.1 and 0.39.1 against Docker 29.1.3 (BuildKit v0.26.2) for `type=gha`,
   `registry`, `inline` (the build argument `BUILDKIT_INLINE_CACHE=1` adds it), `local` and `s3`:
   - The `Control/Solve` carries them in its field 8 (`CacheOptions`): `Exports` (4) and
     `Imports` (5), each a type and its attributes as a map; the probe's Solve has the field,
     empty. The imports come again as the frontend option `cache-imports`, a JSON list of
     `{"Type", "Attrs"}`, in the Solve's and the gateway's `LLBBridge/Solve` options; the
     gateway's own cache fields (4 and 12) are not used.
   - `type=gha`: buildx adds `token` (`ACTIONS_RUNTIME_TOKEN`), `url` (`ACTIONS_CACHE_URL`, else
     `ACTIONS_RESULTS_URL`) and, when `ACTIONS_CACHE_SERVICE_V2` is true, `url_v2`
     (`ACTIONS_RESULTS_URL`) to each entry, beside the user's (`scope`, `mode`, `ignore-error`).
     It sends a gha entry only when the server's LLB capabilities include `cache.gha` (and an s3
     one only with `cache.s3`), and only with a token and an address: otherwise it drops it,
     saying nothing. Docker's daemon has both capabilities (its BuildKit refuses s3, `unknown
     cache exporter: "s3"`).
   - `type=local`: buildx makes `dest` itself and, for an import, reads `src`'s `index.json` and
     sends its `digest` (a missing one is a warning of the client's, and no import).
   - A registry import of a ref that does not exist is BuildKit's vertex `importing cache manifest
     from <ref>` with `ERROR: failed to configure registry cache importer: <ref>: not found`, and the
     build goes on and succeeds: a cache that is not there is no error.
8. After the build, for `--metadata-file`'s provenance: `Control/ListenBuildHistory`, first with
   ref `buildx-test-history-api-feature` to learn whether the history API exists, then
   containerd's `Content/Info` and `Content/Read` for the provenance blob. Last,
   `opentelemetry.proto.collector.trace.v1.TraceService/Export`, buildx's own traces.

**The hypothesis holds, by another route.** No LLB is evaluated by the server, ever: buildx names
`dockerfile.v0` and never sends a definition of its own. The route is the gateway
(`LLBBridge/Solve` then `Return`) under a `Control/Solve` that carries the exporters, not a
`Control/Solve` with the frontend in it. So the runner can serve buildx with its own builder:

| RPC | The runner's answer |
|---|---|
| `Control/ListWorkers`, `Control/Info` | one worker, this machine's platform; a version string |
| `Control/Status` | the build's steps as vertexes, their output as logs, until it ends |
| `Control/Solve` | waits for its gateway's `Return`, then exports; answers the digest and name |
| `LLBBridge/Ping` | the capabilities buildx checks |
| `LLBBridge/Solve` (`dockerfile.v0`) | pulls the Dockerfile and context through the session's `DiffCopy`, builds with `dockerfile.zig`; answers a ref of its own, with the image config |
| `LLBBridge/Return` | the result to export |
| `Control/ListenBuildHistory` | the build's record (`EarlyExit` only): its image and its provenance blob |
| `Content/Info`, `Content/Read` | the provenance blob, for `--metadata-file`'s `buildx.build.provenance` |
| anything else (`TraceService/Export`, `Control/Prune`, ...) | `Unimplemented`, naming the method, at once |

On `/session` the runner is the HTTP/2 and gRPC **client**: `DiffCopy` for the Dockerfile and the
context, `Auth/Credentials` for a push's credentials, `Auth/Credentials`,
`GetTokenAuthority` and `FetchToken` for a pull's, and `Secrets/GetSecret` for a RUN's secret.

What Docker 29.1.3 (BuildKit v0.26.2) does with a secret, tried on its own: the file is at
`/run/secrets/<id>` (or `target=`, relative to the WORKDIR), mode 0400 and root's unless `mode`,
`uid`, `gid` say otherwise, read-only, nosuid, nodev and noexec whatever `rw` says; `env=VAR` gives
the value in a variable and, with no `target`, no file; an id the client has not is skipped (no
file, the variable set and empty) unless `required`, which fails the build with `secret <id>: not
found`; the directories made for the file, and the file itself, are gone from the layer after the
RUN, and a file the image has at the target is left as it was. A RUN given another value is
`CACHED`: the value is not in the cache key, which holds the mount's id and options. A cached RUN
asks for nothing, so a required secret missing then fails nothing. The pushed provenance lists the
build's secrets, by id, under `invocation.parameters.secrets` (`{"id": "tok"}`, or with
`"optional": true` when no RUN requires it) in `mode=max` and not in `mode=min`; never a value.

#### The `docker-container` driver

`docker/setup-buildx-action` creates a builder with the `docker-container` driver by default. The
capture of `docker buildx create --driver docker-container --bootstrap` and a build on it:

- a probe container (`Entrypoint: ["/bin/true"]`, `NetworkMode: none`, a GPU device request);
- `POST /images/create` of `moby/buildkit:buildx-stable-1`;
- `POST /containers/create?name=buildx_buildkit_<name>0`, **privileged**, with a named volume
  at `/var/lib/buildkit` and a restart policy;
- `PUT /containers/<name>/archive?path=/etc` (BuildKit's config), then `start`;
- `POST /containers/<name>/exec` of `buildctl debug workers` (readiness), then of
  `buildctl dial-stdio`, hijacked (`Upgrade: tcp`): the exec's stdin and stdout carry raw HTTP/2,
  the same Control and LLBBridge calls as above;
- the session goes inside gRPC, as `Control/Session`: HTTP/2 frames tunnelled in a bidirectional
  gRPC stream, not `/session`;
- `--load` asks for the `oci` exporter (on a Docker whose `/info` says it uses containerd's
  snapshotter) or the `docker` exporter (the same layout with Docker's `manifest.json`), whose tar
  BuildKit sends through the session (`FileSend/DiffCopy`, the exporter's response in the call's
  headers); buildx pipes it to `POST /images/load`. `--push` asks for the `image` exporter with
  `push=true`.
- `docker buildx rm`: `stop`, `DELETE /containers/<name>?force=1&v=1`, `DELETE /volumes/<name>_state`.

Stage 2 cannot run this, and should not: a privileged container, volumes, `exec`, and a real
`buildkitd`, which needs nested user namespaces or privileges a step never has. So the API stands
in for the builder instead (stage 5b, below).

#### As built

The code is `native/h2.zig` (HTTP/2 with HPACK, flow control and concurrent streams, server and
client; gRPC's framing and statuses), `native/protobuf.zig` (a hand-written wire-format reader and
writer: no generator, no `.proto` files), and `native/buildkit.zig` (the RPCs). `docker_api.zig`
answers `POST /grpc` and `POST /session` with `101 Switching Protocols` and hands the connection
to `buildkit.serveGrpc` or `buildkit.serveSession`. A request without `Upgrade: h2c` gets a 400; a
session without its uuid header gets a 400.

- **Sessions.** Each `/session` connection is registered under its uuid while it lasts. A
  `Control/Solve` names its session; the gateway waits for it (30 s at most), then calls it as a
  gRPC client.
- **The files.** `FileSync/DiffCopy` fetches the Dockerfile (and `<Dockerfile>.dockerignore`,
  else the context's `.dockerignore`), then the context, with the ignore patterns sent as
  `exclude-patterns` so the client never sends what is excluded. The context is written to a tar in
  the job's scratch directory and unpacked as the classic `/build`'s is, then built by
  `dockerfile.zig` through the same `Builder` as `POST /build`. Each `RUN` becomes a vertex in
  `Control/Status`, its output that vertex's logs.
- **The export.** The `moby` exporter's `name` (the tags, per job as always), `push=true`,
  `unpack` (`false`, which buildx 0.31 and later ask of a push, saves nothing here: the image is
  the job's either way) and `prefer-image-digest` (buildx's own, from 0.36 for this exporter: it
  then drops `containerimage.config.digest` from what it writes, and names the image by
  `containerimage.digest`, which is its ID here, or what a push sent), and `load` (Compose 2's, for
  every image it builds: it is loaded either way). A push goes through stage
  3's client with the session's `Auth/Credentials`. The answer has `containerimage.digest`,
  `containerimage.config.digest`, `image.name` and, for a push, `containerimage.descriptor`: what
  buildx writes to `--iidfile` and `--metadata-file`.
- **Provenance**, as BuildKit's `mode=min` makes it (buildx's default, `mode=min,inline-only=true`):
  an SLSA v0.2 predicate with the builder id, `buildType` `https://mobyproject.org/buildkit@v1`,
  the materials (each base image's `pkg:docker/...` purl and its digest), the invocation (the
  Dockerfile's name, the frontend, `build-arg:*`, `label:*`, `target`, the platform) and the
  build's id and times. On the docker-container driver, the builder's provenance environment
  (`/etc/buildkit/provenance.d/*.json`: buildx writes `github_actions_context.json` there in a
  GitHub Actions job, the event, actor, repository and run) is in `invocation.environment`
  beside the platform, as BuildKit adds it. buildx's git metadata (the `vcs:*` options: the
  remote, its credentials masked, the commit and each local's directory in the work tree) is in
  `metadata`'s `https://mobyproject.org/buildkit@v1#metadata` `vcs`, in either mode, as BuildKit
  writes it, and not among the args. Build args appear in it, as they do in Docker's; a secret's value never
  does (`mode=max` lists the secrets' ids, as Docker's does). A test compares it, field for
  field, with the real daemon's for the same build
  (`testdata/buildkit/provenance-docker-29.1.3.json`).
  - **`mode=max`**, which build-push-action asks for on a public repository. Docker 29.1.3's
    BuildKit (v0.26.2) adds to min's a `buildConfig` (the build's LLB: each op, its inputs, and a
    digest mapping) and, under `metadata`'s `https://mobyproject.org/buildkit@v1#metadata`, the
    Dockerfile (`source.infos`: its name, language and bytes, and the LLB that loaded it), the
    Dockerfile lines of each LLB step (`source.locations`) and the layers of each step's result
    (`layers`); the build history also gives the machine's load (`sysUsage`), which the pushed
    attestation does not have. Captured from a push to a local registry:
    `testdata/buildkit/provenance-max-docker-29.1.3.json`.
  - The runner writes what it did of that: min's fields, the Dockerfile under BuildKit's key
    (`source.infos`, the same name, language and bytes as BuildKit's), and the builder's plan under
    a key of its own, `https://github.com/Open-Blue/zig-runner#metadata`: each stage the image
    needs (its index, name and base: an image as the `FROM` named it, an earlier stage, or
    scratch) and each step that makes a layer: its line, its layer's key in the runner's store (a
    digest of the key before it, the instruction as evaluated, and what it reads: the files a
    `COPY` takes, the env a `RUN` sees), and what it does (a `RUN`'s argv, env, working directory,
    user and cache mounts; a `COPY`'s or `ADD`'s source, paths, destination, owner and mode; a
    `WORKDIR`'s directory).
  - **No `buildConfig`.** In SLSA v0.2 its form is the `buildType`'s, and BuildKit's is LLB. The
    runner never makes LLB, and an LLB of its own making would claim a build that did not happen,
    so the field is left out, as are `source.locations` and `layers`, whose keys name LLB steps,
    and the LLB in `source.infos`. Every one of these is optional (`omitempty`) in BuildKit's own
    types, so what is there under BuildKit's names means what it means in BuildKit's. Layer
    descriptors are not given in the runner's terms either: a layer has its registry digest only
    when it is pushed, after the predicate is made. `sysUsage` is not given.
  - **`buildType` stays `https://mobyproject.org/buildkit@v1`.** It names the interface the
    predicate describes, and the runner serves that interface: buildx asked BuildKit's gateway for
    the `dockerfile.v0` frontend with these arguments and locals, and that is what `invocation`
    records, as tools that read BuildKit's predicates (buildx's own among them) take it by that
    type. A type of the runner's own would leave those fields unread by them while saying nothing
    truer about them. What is different, the builder, is said by the runner's key being there and
    BuildKit's LLB not.
  - `metadata.completeness` is BuildKit's for max too: `parameters` and `environment` true (the
    invocation holds every frontend argument the build was given; the environment is the
    platform), `materials` false (the base images are there, the context's files are not, as in
    BuildKit's). `reproducible` is false.
  - buildx's `--metadata-file` with `BUILDX_METADATA_PROVENANCE=max` writes what its own types
    hold: the Dockerfile under BuildKit's key, not the runner's plan. The pushed attestation has
    all of it.
  - On a push, the tag names an OCI image index: the image's manifest and an attestation manifest
    (platform `unknown/unknown`, one in-toto statement layer, the annotations
    `vnd.docker.reference.digest` and `vnd.docker.reference.type: attestation-manifest`), as
    Docker pushes it. buildx reports the index's digest.
  - On `--load`, the job's image holds the predicate, and `ListenBuildHistory` and `Content/Read`
    serve it for `--metadata-file`. The image's ID is the runner's own, with the predicate in its
    hash: a containerd-store Docker reports its index's digest instead.
- **Private base images.** A `FROM` or `COPY --from` of an image in a registry that needs the
  client's `docker login` (`docker/login-action` before `docker/build-push-action`) is pulled with
  it, through the session (`buildkit.SessionAuth`):
  - Before it pulls from a registry, the runner asks `Auth/Credentials` for the registry's host,
    once a build. With none, the pull is anonymous, as it was before: a public image is pulled,
    cached and resolved as any other.
  - With some, a `Basic` challenge is answered with them, and a `Bearer` challenge as BuildKit
    answers it: `Auth/GetTokenAuthority`, then `Auth/FetchToken`, and the client fetches the
    token with its login; the runner sends the registry the token alone. A client that fetches
    no tokens (`BUILDKIT_NO_CLIENT_TOKEN`) gets BuildKit's answer then: the runner asks the token
    service with the credentials, as for `docker pull`. Where BuildKit differs: it asks only once
    challenged, and the runner asks `Credentials` first, because the image store records what a
    tag resolved to under the credentials that resolved it (an HMAC with the store's own secret,
    docs/native-backend.md, P3), and must know whose the pull is before it looks. BuildKit's
    keeping of tokens across sessions (`VerifyTokenAuthority`) is not done: each build asks.
  - The credentials and tokens go to the registry and its token service alone, as for a push
    (never through a redirect to a blob's CDN), are never logged, never written to the store, a
    key or the image, and are not in the provenance: its materials name the image and its digest.
  - **A private image in the store.** Its rootfs is kept by its manifest's digest, as any pulled
    image is, and shared by every pull that the registry lets have that manifest. What a tag or a
    digest resolved to is recorded under the credentials that resolved it: a job with the same
    login reuses it within `RUNNER_IMAGE_TAG_TTL`; a job with none, or another, asks the registry,
    and is refused if the registry refuses it. A digest is no key: a pinned reference is served
    from the store without the registry only to a pull with the same credentials, or to an
    anonymous one when an anonymous pull resolved it (a digest is no secret: a pushed image's
    provenance names its base's). This holds for `docker pull` with `X-Registry-Auth` and for a
    `container:`'s `credentials:` as well, which share the store's records. A build's layers on
    the image are keyed with the job's trust scope, as always.
  - Tried end to end on zr-test2 (Docker 29.1.3's CLI, buildx 0.30.1) against a registry with
    token auth served by the tests (`Backend.zig`), as a rootless runner (the client fetches
    the token) and as a root runner (whose job's network has not the host's loopback: there
    buildx is given `BUILDKIT_NO_CLIENT_TOKEN`, and the runner fetches the token).
- **Secrets** (`RUN --mount=type=secret`), as BuildKit's (above): `dockerfile.zig` reads the
  mount's options as BuildKit's frontend does and refuses, in its words, what it refuses
  (`sharing`, `from`, `size`, both `id` and `src`, neither an id nor a target). The RUN's key is
  its instruction as written, so it holds the id and the options and never the value: a build
  given another value takes the same layer from the store, as BuildKit's cache does. When the RUN
  runs, each secret is fetched through the session's `Secrets/GetSecret` (an id the client has
  not, `NotFound` or `Unimplemented`, is none), handed to the sandbox in the step's spec over its
  stdin, written to a tmpfs in the step's own mount namespace and bound read-only, nosuid, nodev
  and noexec at its target in the build's container; what was made for it (the file, the
  directories on the way) is removed when the RUN ends, so the layer has none of it, and a file
  the image has there is left as it was. Its variable goes in the RUN's env for that run only: not
  in the plan, its key or a provenance. The runner wipes each copy of a
  value it made once the RUN ends, and the spec once it is sent. A `required` one the client has
  not fails the build with BuildKit's message; on a root runner `uid` and `gid` are the job's ids,
  and on a rootless one (one id) only the mode is given, as with a cache mount. The provenance lists
  the ids in `mode=max`, as Docker's does. Secrets are not part of the classic `POST /build` nor a
  Docker action's build: a RUN that mounts one is refused there, naming it.
- **Build caches** (`--cache-from`, `--cache-to`; `buildkit.checkCache`). `type=gha`, which
  build-push-action's workflows use most, is carried out by the runner's layer store, not by
  GitHub's cache service:
  - The store already does what a gha cache is for: each step's layer is kept under its key (a
    digest of the step and all it reads), in the job's repository and trust scope, and every later
    build in that scope on the machine takes it from there. BuildKit needs the gha cache because
    its state is gone with a hosted runner's machine; the runner's is not.
  - So nothing is fetched or sent. The import is a vertex saying where the layers come from
    (`importing cache from the runner's layer store (type=gha)`), and the export one saying they
    are kept; every stage's layers are kept, whatever `mode` says (`min` or `max`; anything else is
    refused). `scope`, `url`, `url_v2`, `token`, `ghtoken`, `repository`, `version`, `timeout` and
    `ignore-error` (`true` or `false`) say where in GitHub's service the cache lives and how to
    reach it, and are not used; any other attribute is refused by name. The token is never logged
    and never kept, and `cache-imports` is not in the provenance, as in BuildKit's.
  - **Trust.** The store's rules are the runner's everywhere: a key holds the trust scope, so a
    fork's pull request (`untrusted`) never gives a layer to the repository's own builds, nor takes
    one from them, whatever cache either names. GitHub's service also keeps one branch's cache from
    another's; the store does not (it is keyed by content, and a branch's build cannot put a layer
    under a key it did not make by running the step), as for every native step's layers.
  - The cache is the machine's: a pool's other machines, or a hosted runner, do not see it.
  - `--no-cache` with a gha export builds, with a warning in its status instead of the export's
    vertex (`[zig-runner] WARNING: cache export type=gha with --no-cache`: "this build's layers
    are not kept for later builds"): a build without the cache keeps its layers under keys salted
    with its own, so later builds do not take them and go on using the layers kept before it.
    BuildKit's would refresh the cache; the store keeps a key's first layer, so it cannot. A
    scheduled `--no-cache` rebuild still builds everything anew; it just does not refresh what
    the next builds take. `--no-cache` with an import alone is a build without the cache, as
    BuildKit's.
  - Every other type (`registry`, `inline` and `BUILDKIT_INLINE_CACHE`, `local`, `s3`, `azblob`),
    either way, and the deprecated registry fields (the Solve's and the gateway's), are skipped:
    the build goes on without them, as BuildKit's goes on without a cache that is not there, and
    its status has a vertex for each, `[zig-runner] WARNING: cache import type=registry skipped`
    (or `export`), whose log says why: "the registry cache (type=registry) is not read:
    BuildKit's caches are keyed by the LLB the runner's builder never makes, so it can neither
    use one nor write one BuildKit could; its layer store is the build cache, which type=gha
    uses. The build goes on without it". Only the type is said, never an attribute (a ref, a
    path, a key). Their attributes are not checked: they are BuildKit's to read. A cache with no
    type, a `cache-imports` that is not BuildKit's JSON, and a field of `CacheOptions` not known
    here are still refused. The runner says it has `cache.gha` and `cache.s3`, so that buildx
    sends gha to be carried out and s3 to be skipped with a warning, rather than dropping them
    unseen.
  - Tried end to end on zr-test2 (buildx 0.30.1): as a root runner, a fork's build exports a gha
    cache, the repository's build with the same cache runs its RUN again, and the next one takes it
    from the store; builds naming registry (either way), inline and local caches are built, their
    RUN from the store, each with its warning, and nothing is written to the local cache's `dest`;
    a `--no-cache` build with a gha export runs its RUN and warns, and the next build takes the
    layer kept before it. A rootless runner (which runs no fork's job natively) the same, less the
    fork's build.
- **docker build** now runs buildx too: `DOCKER_BUILDKIT=0` is no longer set in a step.
  `DOCKER_BUILDKIT=0 docker build` still reaches the classic `POST /build`.

**Carried out or refused.** What the runner cannot honour fails the build with a gRPC error
naming it, at once, never silently does less. A build cache is the one exception, since a cache
only saves time: one the store does not serve is skipped with a warning in the build's status
(above, "Build caches"). Refused:

- provenance modes other than `min` and `max`, provenance versions other than v0.2, SBOMs and
  other attestations;
- a gha cache's attributes not listed above, a cache with no type, a `cache-imports` that is not
  BuildKit's JSON, and `--no-cache-filter`;
- `--pull`, a platform other than the machine's, several platforms, `--network` other than the
  default, `--add-host`, `--ulimit`, `--cgroup-parent`, `--shm-size`, named contexts
  (`--build-context`), and frontend options it does not know;
- exporters other than `moby`, `image` (with a push), `oci` and `docker` (`--output type=local`,
  `type=tar`, ...), more than one, and their options other than `name`, `push`, `unpack` and
  `prefer-image-digest`;
- an LLB definition sent by the client (`Control/Solve` with a definition, `docker buildx bake`
  with non-Dockerfile targets) and frontends other than `dockerfile.v0`;
- a RUN's `--mount` of type `ssh`, `bind` or `tmpfs` (the build fails naming it, as stage 1c's
  builder refuses it).

#### 5b. The `docker-container` driver, stood in for

The builder container is **recorded and never run**: its BuildKit is the runner's own, the same
server as the `docker` driver's. `native/api_buildx.zig` holds what is recorded and what is
checked; `docker_api.zig` serves it, through the entries of [What is served](#what-is-served):
`standIn` answers for the builder on the entries it shares with the job's own images and
containers.

| Request | The runner's answer |
|---|---|
| `POST /images/create` of `moby/buildkit` | a pull stream saying it is not pulled: nothing runs it |
| `GET /images/moby/buildkit:<tag>/json` after that pull | an image of no layers, labelled as the builder is, with an ID of its name's and no `Descriptor` (as Docker's classic store has none, so buildx 0.36 and later, which inspect it before they make the builder, verify nothing); before the pull, `404` |
| the GPU probe's create and start | `201`, then Docker's own `500 could not select device driver "" with capabilities: [[gpu]]`, as on a machine with no GPU |
| `POST /containers/create?name=buildx_buildkit_*` | `201`, recorded, if it is what buildx sends: image `moby/buildkit`, its own state volume at `/var/lib/buildkit`, a privileged bridge or host network, the restart policy, buildkitd flags that only allow entitlements or ask for debug; anything else (binds, devices, env, limits, other mounts or flags) `501` naming it |
| `PUT /containers/<builder>/archive?path=/etc` | `200` for a config that changes nothing about the build: directories, blank or comment-only files (as buildx copies with no config given), a `buildkitd.toml` with only `debug`, `trace`, `[log]`'s `format` and `level` and the default `provenanceEnvDir`, and `buildkit/provenance.d/*.json` (JSON objects, kept for the builder's provenance). Any other setting is `501` naming it and its file (`registry."docker.io".mirrors`, `worker.oci.max-parallelism`: `buildkitd-config`, `buildkitd-config-inline`), as is any other file |
| `start`, `stop`, `GET .../json`, `DELETE` | as Docker's, the inspect's state its own; a label (`org.zig-runner.stand-in`) says no container runs |
| `POST /containers/<builder>/exec`, `/exec/<id>/start`, `/exec/<id>/json` | `buildctl debug workers`: one worker, this machine's platform; `buildctl dial-stdio`: the hijacked connection served as `/grpc` is, its output in Docker's multiplexed frames; any other command `501` |
| `Control/Session` (inside dial-stdio) | the session's HTTP/2, carried in the call's `BytesMessage`s to the same session server `/session` has |
| the `oci` and `docker` exporters | the image kept in the job's index under no name, made an OCI layout by the blobs a push makes (`oci/push.zig`), and sent through the session; its manifest's digest is what buildx reports |
| `POST /images/load` | the tar's `index.json` read as it streams by: an image of this job's builds, by its manifest's digest, is named as the layout names it (`Loaded image: <name>`); any other tar is `501` |
| the `image` exporter with `push=true` | the push the `moby` exporter makes, with its provenance |
| `DELETE /volumes/buildx_buildkit_*_state` | `204` once its builder is gone, `409` while it is there |

- **One BuildKit for every builder.** Two builders are two records over the same server, which
  holds no state between builds: what a job builds is in the job's index, as always.
- **Provenance on `--load`.** buildx asks it `inline-only`: BuildKit leaves it out of a layout,
  and so does the runner. A layout export asking it otherwise is refused (set `provenance: false`,
  or push).
- **A refused build ends at once.** buildx runs a build's gateway beside its `Control/Solve`;
  when the Solve is refused, the gateway's waiting calls are answered `NotFound` at once.

**Not covered by 5b:** a builder's BuildKit config with settings beyond the log's, a custom BuildKit image or flags,
`docker ps` listing the builder (it is not a container of the job's), `docker buildx du` and
`prune`, `--output type=oci,dest=...` and `type=docker,dest=...` were not tried against real buildx
(they go the same way as `--load`, the tar written by the CLI), `docker load` of any tar but a
build's own, and the `image` exporter without a push (`--output type=image`). The pulled
`moby/buildkit` is no image of the job's: only its inspect answers, after the pull; `docker
images` does not list it and nothing runs it. The loaded image's ID is the runner's own; buildx
reports the layout's manifest digest. Tried against buildx 0.30.1 (Docker 29.1.3) and 0.39.1
(GitHub's hosted images of 2026-12).

**Not covered yet:** a build cache shared between machines: a gha cache in GitHub's service, or a
registry cache, would need a format of the runner's own (its keys, its layers as blobs), and an
import kept apart from the store's own layers (keyed with where it came from), so that a cache a
build names reaches only the builds that name it. `--ssh` mounts (`RUN --mount=type=ssh`), the secrets in buildx's
`--metadata-file` for a `mode=min` build (Docker's build history keeps them, so its metadata file
has them; the runner's history serves the image's own `mode=min` predicate, which has none, as the
pushed one has none), the history API without
`EarlyExit` (`docker buildx history`), and `followpaths` (the whole context, less what is
excluded, is sent). For private base images: a token kept across builds
(`VerifyTokenAuthority`; each build asks again), and the classic `/build`'s `X-Registry-Config`
(a `DOCKER_BUILDKIT=0` build pulls its bases anonymously).

**Served by:** the same builder, behind BuildKit's protocol. The head start is in git history:
`engine.zig`'s `h2` part (a server that answered the Dagger engine's health checks) and
`hpack.zig`, an HPACK decoder (RFC 7541) with a fuzz target and a differential test, removed in
#727's follow-up (last at 88024c6f). This stage restores them as a server of the runner's own and
adds what they lacked: flow control, concurrent streams, a client side for `/session`, and gRPC.
The network library (zr-net) is a client and speaks HTTP/1.1 only, so it is no help here.

**What it shows:** what BuildKit adds over the classic builder: sessions, in which the server
calls the client for files and credentials; a gateway, through which a frontend is named rather
than run by the client; and a build's progress as a stream of vertexes.

#### QEMU's binfmt handlers

`docker/setup-qemu-action` (v3) runs `docker run --rm --privileged tonistiigi/binfmt` three times:
`--version`, `--install <platforms>` (`all` by default), and with no arguments, whose JSON
(`{"supported":[...],"emulators":[...]}`) becomes its `platforms` output. The install registers
QEMU's user-mode emulators in the kernel's `binfmt_misc`, so that executing an arm64 binary on an
amd64 host runs it under `qemu-aarch64`.

**Why a job may not do this.** `binfmt_misc` is one table for the whole host (since Linux 6.7, per
user namespace that mounts its own; the runner's sandboxes mount none, so they use the host's). A
handler a job registers stays after the job, and every later job's (and the host's) foreign
binaries run through the interpreter it named, which that job chose: with the F flag, the very
file it supplied. That is one job planting code in every other job, whatever their trust scopes,
and in the host. Registering needs `CAP_SYS_ADMIN` in the initial user namespace too, which no
sandbox has.

**What the runner does.** The create of `tonistiigi/binfmt` with one of those three commands is
recorded as a container (its `Privileged` dropped, every other option checked as any container's
are) and, at its start, answered from the host's handlers, read and never written
(`native/api_binfmt.zig`, `/proc/sys/fs/binfmt_misc`), as the container's output and exit code:

| Command | Answer |
|---|---|
| `--version` | a line saying the runner answers, from the host's handlers; exit 0 |
| `--install all` | exit 0 when the host has at least one usable handler for a platform not the machine's own, each one listed, then the status; otherwise exit 1 |
| `--install arm64,riscv64,...` | exit 0 when each named one is usable (the machine's own platform needs none); otherwise exit 1, naming each missing one and why (not registered, disabled, or registered without the F flag) |
| no arguments | the status: this machine's platform and each usable handler's, as the image prints it |
| anything else (`--uninstall`, an entrypoint of its own) | `501`, naming it |

A usable handler is enabled and has the **F** (fix-binary) flag: the kernel opened its interpreter
when it was registered, so it runs in a job's sandbox, where the host's `/usr/bin/qemu-*` is not.
The failure's last line, which setup-qemu shows as the step's error, says how to register them.
The image is pulled as `docker run` would pull it, and nothing of it runs.

**Registering them on the host**, once, as root (they last until a reboot):

```
docker run --privileged --rm tonistiigi/binfmt --install all   # with Docker on the host
apt-get install qemu-user-binfmt    # or Ubuntu's package (qemu-user-static before 26.04), registered at boot
```

`cat /proc/sys/fs/binfmt_misc/qemu-aarch64` shows one, whose `flags:` must have F (a package's
handler without it is listed as such in the failure); `docker run
--privileged --rm tonistiigi/binfmt --uninstall 'qemu-*'` removes them. Every job of the host can
then run the emulated platforms' binaries: that is the operator's choice for the whole machine,
as it is on GitHub's hosted runners, where setup-qemu registers them in a VM of one job.

**Not served, and what it would take:**

- **Registering from a job**, even on a root runner for a job it vouches for (`trust.vouches`),
  with a pinned and checksummed `qemu-user-static` of the runner's own: the table stays global, so
  a vouched job's registration still reaches every untrusted job after it, and the runner would
  own host state that outlives jobs (when to remove it, two jobs asking at once). The operator's
  one-time registration gives the same result without a job changing the host.
- **A multi-platform build.** The handlers make setup-qemu pass, and a foreign binary run in a
  step works, but the native build does not use them: `buildctl debug workers` lists this
  machine's platform only, and a build for another (`platforms: linux/arm64`, `FROM
  --platform=linux/arm64`, `docker run --platform`) is refused by name. Serving it would need the
  image store to pull by platform, the build to run foreign stages' `RUN`s (the kernel would run
  them through the handlers: nothing in the sandbox changes), the platform's build arguments, and
  a manifest list for the result. The common case, setup-qemu then a build for the runner's own
  platform (the compatibility sweep's http-https-echo), works.

## Decisions carried from #448, updated for native-only

1. **The classic `/build` came first.** buildx got a clear 501 with a hint until stage 5; now
   `docker build` runs buildx, as with Docker's own daemon, and the classic builder is
   `DOCKER_BUILDKIT=0`'s.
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
- **Secrets.** Build arguments and registry credentials never reach a log. A build's secret
  (`RUN --mount=type=secret`) never reaches a log, a layer, the store's keys or a provenance: it
  lives in the runner's memory while its RUN runs and in a tmpfs of the RUN's own mount namespace.
  A layer a RUN made with a secret is shared as any layer is, in its trust scope, as BuildKit's
  cache shares it: what the RUN wrote with the secret's help is in it.

## Tests

- **Real CLI traffic, replayed.** Stage 1a's tests use requests shaped like the CLI's. Each stage
  adds a capture from a real `docker` of the endpoints it serves.
- **A real `docker` on a native job in CI**, including the overlayfs and arm64 jobs.
- **Negative tests:**
  - an endpoint not built yet answers within a second;
  - an RPC not served answers a gRPC `Unimplemented` naming it within a second;
  - buildx's `docker-container` builder asking for what the stand-in cannot be (a config with
    settings, binds, devices, other commands) is refused naming it;
  - a build argument never reaches the log;
  - an untrusted job never sees a trusted job's tag.
- **The Dockerfile oracle** (`runner/tools/dockerfile_oracle`), run through the API path as well as
  the action path.

## Open questions

- **Default on?** Should `RUNNER_NATIVE_DOCKER_API` become the default once build and run work,
  since GitHub's runners have Docker by default?
- **Shared images?** Should built images be shareable across jobs of the same trust scope (a
  `docker build` in one job, `docker run` in the next), as layers already are?
- **Networks.** Real separate networks for Compose, each container with an address of its own? The
  one network with names serves most files; two containers on one port, and tests that a network
  keeps something out, need more.
- **The order of stages 2 and 3.** For build-and-push pipelines, push matters more than run. Real
  workflows should decide.
