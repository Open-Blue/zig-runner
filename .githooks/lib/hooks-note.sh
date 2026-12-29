#!/usr/bin/env bash
# zig build's one-line note when this clone's git hooks are off.
[[ -z ${CI:-} ]] || exit 0
git rev-parse --git-dir >/dev/null 2>&1 || exit 0
case $(git config core.hooksPath 2>/dev/null || true) in
.githooks | .githooks/ | */.githooks | */.githooks/) exit 0 ;;
esac
printf '%s\n' "note: this clone's git hooks are off; \`git config core.hooksPath .githooks\` turns them on (CONTRIBUTING.md, \"Git hooks\")" >&2
exit 0
