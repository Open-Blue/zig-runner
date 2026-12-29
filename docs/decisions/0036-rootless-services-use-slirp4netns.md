---
status: accepted
date: 2026-12-21
governs: [JobNetwork, Services]
issues: [353, 878]
---

# 36. A rootless runner gives a job its own network only for services, through slirp4netns

## Why

A rootless runner has one user id to give, and its steps share the host's network. A database image
needs more ids, to drop to its own user. On the host's network its port would be open to every
local user, and two jobs' databases would clash.

## Decision

A job with services gets a network of its own and the runner user's spare ids from `/etc/subuid`,
mapped by Ubuntu's `uidmap` tools. `slirp4netns` connects that network to the internet. We chose it
because Ubuntu packages it. `pasta` is faster, but Ubuntu 22.04 does not have it. A relay of our
own would be 700 to 1,000 lines to write and keep. A virtual interface made by a setuid helper
needs root to set up, and an operator who can do that can run the runner as root.

## What follows

- Steps still have one id, the runner's own user. The store could not read or remove layers with
  other owners.
- So a rootless runner refuses untrusted jobs, and a job container's published ports.
- A job without services needs none of this and still shares the host's network.
- No setting turns it on. If a tool is missing, a job with services fails and says what to install.
