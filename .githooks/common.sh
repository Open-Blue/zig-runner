# shellcheck shell=bash
# What both hooks share. The hook that sources it sets `hook` to its own name first.
: "${hook:?set by the hook that sources this}"

fail() {
	printf '\033[31m%s:\033[0m %s\n' "$hook" "$*" >&2
	printf '(fix it and run git %s again: CI checks the same things)\n' "${hook#pre-}" >&2
	exit 1
}

say() { printf '\033[2m%s: %s\033[0m\n' "$hook" "$*" >&2; }

use_zig() { # the Zig that build.zig.zon names, first on PATH, from $ZIG or PATH
	local want have
	want=$(sed -n 's/^ *\.minimum_zig_version = "\(.*\)",$/\1/p' "$1/runner/build.zig.zon")
	if [[ -n ${ZIG:-} ]]; then PATH="$(dirname "$ZIG"):$PATH"; fi
	have=$(zig version 2>/dev/null || true)
	[[ $have == "$want" ]] ||
		fail "the project builds with Zig $want, and \`zig\` here is ${have:-missing}; put Zig $want first on PATH or set ZIG=/path/to/zig"
}
