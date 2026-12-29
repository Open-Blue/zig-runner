---
status: accepted
date: 2026-12-28
governs: [DockerApi, JobNetwork]
issues: [994]
---

# 41. A job's containers share one network, and Docker networks are only names

## Why

Compose makes a network for each project and expects containers to find each other by name. Docker
gives each container an address of its own on each network. A job here already has one network with
its own firewall rules, and most Compose files need only the names.

## Decision

`docker network create` makes a record: a name, labels, and who joined under which alias. Every
container runs in the job's one network. Names are lines in one hosts file that all the job's
containers share, so a running container finds one that starts later.

## What follows

- Containers on two Docker networks can reach each other. An option that asks for separation or an
  address (`--internal`, a subnet, a fixed IP, another driver) is refused by name.
- Two containers cannot listen on the same port, even on different networks. The second one's log
  ends with a line that says so.
- On a root runner a name leads to the job's address, not `127.0.0.1`. PostgreSQL trusts loopback
  without a password, so a loopback address would hide a wrong password.
- `services:` differ: each has a network namespace of its own. Doing that here too is still open.
