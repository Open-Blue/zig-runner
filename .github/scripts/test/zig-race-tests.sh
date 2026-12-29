# shellcheck shell=bash
# The tests whose outcome depends on timing, which zig-stress.sh repeats. Each filter is part of a test's name.
race_filters=(
	cancel
	deadline timeout 'never answer' silent
	admission.test 'memory gate' 'the gate'
	'native store' 'native volumes' 'directory and lock'
	broker.test. poll
	upload
	'docker api:'
)

race_build() { # SCRATCH [FLAG...]: the runner, and the race tests as `race_test`
	local scratch=$1 f
	shift
	git describe --tags --always --dirty --abbrev=8 >"$scratch/version"
	zig_modules "$scratch" "$scratch/version" "$@"
	local filters=()
	for f in "${race_filters[@]}"; do filters+=(--test-filter "$f"); done
	# shellcheck disable=SC2154 # zig_modules sets it
	zig build-exe "${modules[@]}" --name runner -femit-bin="$scratch/runner"
	zig test "${modules[@]}" "${filters[@]}" --test-no-exec -femit-bin="$scratch/test"
	require_tests "$scratch" "$scratch/test" "${race_filters[@]}"
	export ZIG_RUNNER_TEST_EXE="$scratch/runner" ZIG_TEST_CANCEL_SWEEP=one
	# shellcheck disable=SC2034 # for the caller
	race_test=$scratch/test
}
