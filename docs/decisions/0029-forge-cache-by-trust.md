---
status: accepted
date: 2026-12-19
governs: [Forgejo, CacheVolumes, TrustRules]
issues: [520, 842]
---

# 29. On Gitea and Forgejo, a fork's job cannot read the repository's `actions/cache` entries

## Why

Gitea and Forgejo have no cache service, so each of their own runners brings one. Without it
`actions/cache` only warned, and nothing was kept between runs. GitHub lets a fork's pull request
read the entries of its base branch. Our cache volumes were already kept apart by trust, so that
nothing a fork saves reaches the repository's own jobs.

## Decision

The runner serves the cache itself. Its entries are cache volumes, kept apart by repository and
trust. A job reads and writes only its own side.

## What follows

- A fork's pull request starts with an empty cache. This is stricter than GitHub on purpose.
- Entries stay on one machine, and go when the volumes' limit is reached (`native/evict.zig`).
- Only the older cache protocol is served. The toolkit uses no other away from github.com.
