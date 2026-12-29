---
status: accepted
date: 2026-12-09
governs: [DockerApi]
issues: [448, 734, 756]
---

# 20. The runner answers the Docker API itself, one server per job

## Why

Many workflows call `docker build`, `docker run` or Compose, and the runner has no Docker daemon.
There were two cheaper ways to give a step one:

- **The host's Docker socket.** Whoever can use it is root on the host.
- **Rootless podman or buildah inside the step.** The step's sandbox would have to allow nested
  user namespaces and a looser system call filter, for every job that uses it.

## Decision

The runner serves the Docker API on a unix socket of the job's own. Each request becomes a call on
the parts that steps, services and Docker actions already use. A container the API starts is one
of the runner's sandboxes, with no more power than a step has.

The API is off by default, and a second setting is needed to give it to a fork's pull request.

## What follows

- `endpoints` in `docker_api.zig` is all that is served. Any other request gets HTTP 501.
- An option is carried out or refused by name, never ignored. A job that silently lost one would
  run differently from its workflow.
- Images, containers and names end with the job. Only layers outlive it, by trust scope.
- Logic belongs in the shared parts, not in `docker_api.zig`, so an action and a step build alike.
