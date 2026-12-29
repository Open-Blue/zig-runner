---
status: accepted
date: 2026-12-25
governs: [Services, JobNetwork]
issues: [901]
---

# 37. Each service has its own network, joined to the job's

## Why

Services first shared the job's network. That was simple, and `localhost` just worked. But a
service then saw a step's connection come from its own loopback address. Postgres trusts that
address, so a step got in with no password. The same workflow is asked for one on GitHub.

## Decision

Each service has its own network namespace, linked to the job's by a pair of virtual interfaces. A
step reaches a service by name, or on `localhost` at a published port through a small relay. Either
way the service sees the job's address.

## What follows

- A port that a service opens but does not publish is reached by its name only, as on GitHub.
- Two services can listen on the same port.
- The job's network forwards what services send, so its firewall rules must cover forwarded traffic
  as well as the job's own.
- A service's health check runs inside the service, where the loopback address is its own.
