# Security policy

## Reporting a vulnerability

Please report it privately, through GitHub's
[private vulnerability reporting](https://github.com/Open-Blue/zig-runner/security/advisories/new)
("Report a vulnerability" on the Security tab), not in a public issue. Say what is affected, how
to reproduce it, and what an attacker gains. The maintainer reads every report and gives it a
first response within 14 days. A fix is best-effort: it is released when it is ready, and the
advisory published with it.

## What is in scope

The runner runs other people's workflows, so these matter most:

- **Trust enforcement** (`runner/src/trust.zig`): a job from an untrusted ref or event that runs
  on a runner configured to refuse it (docs/OPERATIONS.md, "Environments").
- **Secrets**: a secret, token or credential that reaches a log, an annotation, the database or a
  step that should not see it (`runner/src/redact.zig`, `runner/src/sink.zig`).
- **Escaping a job**: a step that reaches the runner's own process, its credentials, the host, or
  another job.
- **Crashing or exhausting the runner** from a workflow, an action or a step's output (a panic, a
  stack overflow, unbounded memory): one job taking down every job on the machine.
- **The release path**: the workflows, and the release artifacts and their provenance.

## Supported versions

The latest release. Older ones get no fixes. A machine is updated by hand, to a release it checks
first ([docs/OPERATIONS.md](OPERATIONS.md), "Updating").
