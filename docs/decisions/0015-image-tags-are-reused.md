---
status: accepted
date: 2026-11-20
governs: [Images]
issues: [551]
---

# 15. An image tag is looked up at most every five minutes

## Why

A tag such as `node:22` can move, so `docker pull` asks the registry every time. The runner did
too, for every job. Docker Hub then refused us after about 148 pulls, and jobs failed though the
store already held the image.

## Decision

What a tag points at is reused for `RUNNER_IMAGE_TAG_TTL` (five minutes). After that the runner
asks with a `HEAD` request, which Docker Hub does not count as a pull. If the registry cannot
answer, the last known image runs, for up to `RUNNER_IMAGE_TAG_MAX_STALE` (a day), and the log says
so.

## What follows

- A job can run an image up to five minutes old. A workflow that must not should pin the image by
  digest, or the operator can set the time to 0.
- "Not found" and "not allowed" are answers, not outages. They always fail the job.
- When the tag has moved and the new image cannot be fetched, the job fails.
- A record belongs to the login that made it. A job without that login never gets a private image
  from the store.
