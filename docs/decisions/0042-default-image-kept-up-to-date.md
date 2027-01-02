---
status: accepted
date: 2027-01-02
issues: [1083, 1086]
---

# 42. The runner keeps the default image's packages up to date

## Why

The default image is pinned in the release, so its packages were as old as the release. Where it
cannot be pulled, or with `RUNNER_PROVISIONED_IMAGE=false`, the runner makes it with `apt-get` and
kept that until something evicted it. Either way, a runner that nobody updated for two months gave
its jobs a two-month-old OpenSSL.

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
- Two machines may have different versions of a package, until both have looked that day.
- Looking costs about 35 MB of package lists a day for each Ubuntu version the pool offers.
- `RUNNER_PROVISIONED_IMAGE=pinned` keeps the published image as it is. The runner warns at its start.

## What else was tried

A workflow that publishes an updated image every day, which runners take if its signature is good
(#1085). The runner keeps no layers, so each update downloaded the whole image, about 650 MB, for 3 MB
of packages. It also needed the workflow, a signature check and Sigstore's keys in the runner.
