# shellcheck shell=bash
# The runner's concurrency-sensitive tests, which the `analysis` workflow's Stress job runs again and
# again under load (zig-stress.sh): the ones whose outcome hangs on which thread gets there first or
# how long something took. Sourced from runner/, after zig-modules.sh.
#
# Each filter is a part of a test's name (Zig matches any one; a test's name is its file's module
# path and the test's string, `pg.test.a server that accepts and never answers ...`), so a new test
# named in the same terms is hunted too. One that no test's name contains any more fails the build
# (`require_tests`).
race_filters=(
	# Cancellation: a job's cancel and its grace, a stop, a cancel watch, a native step's processes.
	cancel
	# Deadlines and timeouts: a peer that accepts and never answers, or goes silent.
	deadline timeout 'never answer' silent 'stops answering'
	# The memory gate: admission, its reservations and the pre-warm through it.
	admission.test 'memory gate' 'the gate'
	# The native store and its locks; a job's directory and lock, volumes taken in turn.
	'native store' 'native volumes' 'directory and lock'
	# The database: pg's connect and statements, the log writer and its flusher, the state store.
	pg.test. pgsink.test. db.test.
	# The broker's long-poll, a job's cancel watch over it, the poll loop.
	broker.test. poll
	# Log uploads, each step's as it ends and the rest at the job's end.
	upload
	# A job's Docker API: its threads, its deadlines, its stop (`docker api:` tests).
	'docker api:'
)

# race_build SCRATCH [FLAG...]: compiles the runner (for the native backend's tests, which run steps
# through it: zig-test.sh) and only the tests race_filters names, each module with FLAG...; sets
# race_test to the test binary and exports ZIG_RUNNER_TEST_EXE, and ZIG_TEST_CANCEL_SWEEP=one: the
# cancel-point sweep (a `cancel` test) cancels at one phase picked each run, not at all of them,
# which under load takes most of a stress round's time limit. The memory gate's random jobs
# (`whatever jobs come`, the same ones every run) are fewer with it too: they took up to two thirds
# of a round.
race_build() {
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
