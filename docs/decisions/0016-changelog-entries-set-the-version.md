---
status: accepted
date: 2026-12-06
issues: [5, 705]
---

# 16. Changelog entries decide the next version, not commit messages

## Why

People read release notes to decide whether to update. Commit messages are for whoever changes the
code, and say other things. Tools such as semantic-release and release-please take both the
version and the notes from commit messages, so we do not use them.

## Decision

A change that users can see adds a file under `.changes/unreleased/`, made by
[changie](https://changie.dev). Its kind sets the version: Fixed and Security a patch, Added and
Deprecated a minor, Changed and Removed a major. The largest wins. Branch prefixes, which once set
the version, now only sort branches.

## What follows

- File a change as Changed or Removed only when it breaks something a user relies on.
- An entry is at most 200 characters and names its area. CI refuses others.
- Each entry is a file of its own, so two pull requests never conflict in the changelog.
- Commit messages can say what a maintainer needs, in any form.
