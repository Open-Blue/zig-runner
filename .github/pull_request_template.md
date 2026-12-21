<!-- CONTRIBUTING.md, "Making a change". A vulnerability fix goes through docs/SECURITY.md first. -->

## What changed, and why

<!-- What it does now that it did not before, and the issue it closes ("Closes #N"). -->

## Changelog

<!-- The changie entry (`.changes/unreleased/...yaml`, made with `changie new`), or why there is none (docs only, CI only, tests only). -->

## Tests

<!-- The tests that fail before this change and pass after, and what you ran: `zig build test`, the native tests as root, ThreadSanitizer, `e2e.sh`... Say where (machine, architecture, root or rootless). -->

## After the merge

- [ ] I will check that `main`'s own CI, which runs on prod (arm64, 16 KiB pages, overlayfs), is green for this commit.
