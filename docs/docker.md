# Docker in a job

For anyone whose workflow uses Docker. The runner has no Docker daemon. It answers the Docker API
itself, on a socket that only your job sees, and runs each container in its own sandbox.

## Turn it on

`services:`, `container:` and Docker actions always work. Docker commands in a step need a setting
from the person who runs the runner:

```sh
RUNNER_NATIVE_DOCKER_API=true
```

Pull requests from forks get no Docker API unless `RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true` is set
too. "Set up job" in the log says whether the job has the API and which commands it serves.

The default image has the `docker` command with Buildx and Compose. In a `container:` job, the image
must bring them. Images, containers, volumes and networks are the job's own, and end with it.

If you ask for something that is missing, the command fails and names it:
`not supported by zig-runner yet: ...`. Nothing is quietly left out, except the caches below.

## What works

| You use | Works | Does not work |
|---|---|---|
| `docker build`, `buildx build`, `docker/build-push-action` | Several stages, build arguments, `--secret`, `RUN --mount=type=cache`, `--load`, `--push`, provenance | [Other platforms](#other-platforms), `--pull`, `--ssh`, `--sbom`, `--build-context`, `--output type=local` or `tar`, `RUN --mount` of `bind`, `tmpfs` or `ssh` |
| `docker/setup-buildx-action` | Its default settings | A BuildKit config that changes the build, such as a registry mirror |
| `docker run`, `exec`, `logs`, `ps`, `stop`, `inspect` | `-d`, `-e`, `-t`, `-u`, `-v`, `-p`, `--network NAME`, `--restart`, `--stop-signal`, health checks | `run -i`, `--privileged`, `--cap-add`, `--network host` or `none`, `--memory`, `--cpus`, `--tmpfs`, `--add-host` |
| `docker compose` | `build`, `up` (also `-d`, `--wait`), `ps`, `logs`, `exec`, `stop`, `down` | `run`, `restart`, `cp`, and any option in the row above |
| `docker pull`, `push`, `tag`, `save`, `images` | By tag, with your login | A pull by digest, `docker load` of a saved image, `docker import` |
| `docker cp`, `top`, `stats`, `restart`, `pause` | | All of them |

The runner reads the Dockerfile itself. It runs a base image's `ONBUILD`
instructions. It refuses `ONBUILD` in the file itself, `COPY --parents`, `COPY --exclude`,
`ADD` of a git repository or of an xz or bzip2 archive, and heredoc scripts that start with `#!`. As in
Docker, `COPY --from` takes no variable: name a stage with `FROM` and copy from that.

## What is different

- **Logging in.** `docker login` and `docker/login-action` work. On a root runner they cannot reach a
  registry on the job's own `localhost`.
- **One network.** All containers of a job share one network. They find each other by name, but two
  of them cannot listen on the same port, even in two Compose networks.
- **Ports** are published to your job, not to the machine. `localhost:8080` in a step reaches
  `docker run -p 8080:80`.
- **Files.** `-v "$PWD:/src"` mounts the step's own files, both ways. One mount inside another, such
  as `/app` and `/app/node_modules`, is refused.
- **Build cache.** Layers stay on the machine between jobs. A `RUN` and what follows it are built
  again on a new day (UTC), so that packages it installs do not stay old. The cache is on disk, so `type=gha` works and sends nothing to
  GitHub. Other cache types are skipped with a warning.
- **Images on `localhost`.** The runner pulls and pushes them, not your job. A runner that runs as
  root refuses a registry on the machine's own `localhost` or on a link-local address, for every
  image a job names: `docker pull`, `docker push`, `FROM`, `COPY --from`, `container:`, `services:`
  and `docker://`. A registry that the job itself started cannot be reached this way either.
  If the machine has a registry that every job may use, its operator can set
  `RUNNER_NATIVE_REGISTRY_LOOPBACK=true`. A registry at the machine's network address needs no
  setting.
- **Damaged archives.** `ADD` of a gzip or zstd archive whose checksum is wrong fails the build.
  Docker unpacks it.
- **Rootless runners.** Containers run as root only, so `docker run -u` with another user is
  refused.
- **Replay.** A step that uses Docker always runs. It is never replayed from an earlier job.
- **Buildx inside a script file.** After `setup-buildx-action`, buildx reads the job's event file.
  The runner provides it when the step's own text says `docker`. If only a script that the step
  calls does, name `GITHUB_EVENT_PATH` in the step, for example in a comment.

## Other platforms

Builds and containers are for the machine's own platform. `platforms: linux/arm64` on an x86_64
machine is refused, so build each platform on a machine of its own.

`docker/setup-qemu-action` never changes the machine. It passes when the emulators are already
there. An operator registers them once, as root, and again after a restart:

```sh
docker run --privileged --rm tonistiigi/binfmt --install all
```

A machine without Docker can use Ubuntu's `qemu-user-binfmt` package (`qemu-user-static` before
26.04), which also registers them at every start. Every job on the machine can then run programs for
those platforms.

## `services:` and `container:`

Both take private images with `credentials:`. A service is reached by its name, or on `localhost` at
the ports it publishes.

- `options:` that the sandbox cannot honour, such as `--privileged`, `--cap-add` or `--network`,
  fail the job, and the log names them.
- A service takes no `--memory` or `--cpus`: services share the job's limits.
- A volume that is a path on the machine works only if the operator lists it in
  `RUNNER_NATIVE_HOST_PATHS`.
- Do not mount `/var/run/docker.sock`. The job has a socket of its own there, and a mount in its
  place takes the Docker API away from the job.
- `--device /dev/kvm` and `--gpus` work on a `container:` only where `RUNNER_NATIVE_DEVICES` allows.

The settings are explained in [runner.env.example](../deploy/runner.env.example). Why Docker works
this way is in the [decisions](README.md#decisions).
