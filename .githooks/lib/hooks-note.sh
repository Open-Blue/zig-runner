#!/usr/bin/env bash
# zig build's one-line note when this clone's git hooks are off (runner/build.zig, `hooksNote`):
# they run CI's pull-request checks before a push, and turning them on is a step of its own in
# every clone (CONTRIBUTING.md, "Git hooks"). Silent in CI, outside a git checkout, and when they
# are on; never fails the build.
[[ -z ${CI:-} ]] || exit 0
git rev-parse --git-dir >/dev/null 2>&1 || exit 0
case $(git config core.hooksPath 2>/dev/null || true) in
.githooks | .githooks/ | */.githooks | */.githooks/) exit 0 ;;
esac
printf '%s\n' "note: this clone's git hooks are off; \`git config core.hooksPath .githooks\` turns them on (CONTRIBUTING.md, \"Git hooks\")" >&2
exit 0
