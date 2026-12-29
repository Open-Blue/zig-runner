---
status: accepted
date: 2026-10-19
issues: [7]
---

# 1. CI runs nothing it has not pinned to exact bytes

## Why

The workflows build what runs as root on people's machines. A version tag can be moved by whoever
owns it, so a tool or action named by tag can change without a commit here.

## Decision

Actions are pinned by commit, images by digest, Rust crates by `Cargo.lock`, and downloaded tools
(Zig, Rust, changie, gitleaks, ZLint and others) by a checksum in the script that installs them. We
rejected tags and "latest": they are easier to keep up to date, but nothing shows when they change.

## What follows

- A new version fails until its checksum is updated in the same change. Dependabot proposes
  actions, images, crates and Go modules. Zig, the vendored C and the installed tools are updated
  by hand.
- A new tool comes with a script that checks it before running it, as `install-zig.sh` does.
- Packages from Ubuntu's archive are the exception: most come as they are on the day.
