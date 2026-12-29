---
status: accepted
date: 2026-12-20
governs: [Sandbox, Services, DockerApi]
issues: [262, 868]
---

# 34. A sandbox is held to Docker's default limits

## Why

Workflows are written for containers with Docker's defaults. The first system call filter was a
list of refused calls, and it let through calls that Docker refuses by not naming them. In the
other direction, services had `no_new_privs`, a flag that stops setuid programs such as `sudo`. An
image whose start-up script uses `sudo` ran on GitHub and failed here.

## Decision

A sandbox gets Docker's default capabilities and Docker's list of allowed system calls. On a root
runner, a service or a `docker run` container has no `no_new_privs` flag unless it asks for it.

We rejected three other answers for services: keep the flag, drop it only for trusted jobs, or have
the runner answer `sudo` itself. The flag guards only the step from an ordinary user to the
service's own root. That root is nobody on the host, and any step can already reach it with `sudo`.

## What follows

- Never add a capability or an allowed call for one workflow. A job that asks for more is refused.
- A step that starts as root keeps the flag. A step that runs as the runner user does not, so its
  `sudo` works. On a rootless runner everything has the flag.
