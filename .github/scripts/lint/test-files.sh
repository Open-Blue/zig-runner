#!/usr/bin/env bash
# Every `test` in runner/src is in the test binary. The fix is an import in main.zig's `comptime` block.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "${TEST_FILES_ROOT:-$here/../../../runner}"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
if [[ -n ${TEST_FILES_NAMES:-} ]]; then
	cp "$TEST_FILES_NAMES" "$scratch/names"
else
	# shellcheck source=.github/scripts/build/zig-modules.sh
	. "$here/../build/zig-modules.sh"
	git describe --tags --always --dirty --abbrev=8 >"$scratch/version"
	zig_modules "$scratch" "$scratch/version"
	zig test "${modules[@]}" --test-no-exec -femit-bin="$scratch/tests"
	zig build-exe ../.github/tools/test_shards.zig -femit-bin="$scratch/test_shards"
	"$scratch/test_shards" --names "$scratch/tests" >"$scratch/names"
fi

status=0
while IFS= read -r file; do
	want=$(grep -c -E '^[[:space:]]*test\b' "$file" || true)
	((want > 0)) || continue
	if [[ $file != src/main.zig ]] && ! grep -qF "    _ = @import(\"${file#src/}\");" src/main.zig; then
		echo "::error file=runner/$file::a run with a filter misses its tests: import it in the comptime block of runner/src/main.zig"
		status=1
	fi
	module=${file#src/}
	module=${module%.zig}
	module=${module//\//.}
	have=$(grep -c -- "^${module//./\\.}\\.test\\." "$scratch/names" || true)
	if ((have != want)); then
		echo "::error file=runner/$file::$want tests in the source, $have in the test binary: import it in the comptime block of runner/src/main.zig"
		status=1
	fi
done < <(find src -name '*.zig' -type f | sort)
while IFS= read -r file; do
	if ! grep -q '^    @import("only.zig").tests();$' "$file"; then
		echo "::error file=runner/$file::test support without \`comptime { @import(\"only.zig\").tests(); }\`: the runner's code could use it unnoticed"
		status=1
	fi
done < <(find src/testing -name '*.zig' -type f ! -name only.zig 2>/dev/null | sort)
if ((status == 0)); then
	echo "every test in runner/src is in the test binary ($(wc -l <"$scratch/names") tests)"
fi
exit "$status"
