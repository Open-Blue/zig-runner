---
status: accepted
date: 2027-01-02
issues: [1083]
---

# 42. An image the runner made itself gets Ubuntu's updates

## Why

When the published default image cannot be pulled, or `RUNNER_PROVISIONED_IMAGE=false`, the runner
makes the image itself with `apt-get`. It kept the result until something evicted it. A machine that
ran for two months gave its jobs a two-month-old OpenSSL.

## Decision

Once a day, when no job runs, the pre-warm upgrades the image's packages. If that changed any, the
next job starts from the new image. A job waits for an update only when the image was not checked for
14 days, as on a machine that was switched off. If the update fails, the job runs on the image there
is, "Set up job" says so, and the next try is an hour later.

## What follows

- Steps are replayed only on the image they ran on, so a new image means they run again. When there
  was nothing to upgrade the image stays, and so do they.
- With `RUNNER_PREWARM=false` nothing looks each day, so a job does the update every 14 days.
- Only Ubuntu's packages are upgraded. Node, PowerShell, the Docker client and the other tools the
  runner downloads keep the versions its release pins.
- With the memory gate off the runner does not know when a job runs, so the daily update can run
  beside one.
- A package list that cannot be fetched fails the update, and the first installation too. By default
  `apt-get update` only warns, and the image would lack fixes without anyone knowing.
- The published image is not updated this way yet. It is as old as the runner's release.
