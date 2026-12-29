# shellcheck shell=bash
# shellcheck disable=SC2016 # the commands run later, in check.sh, which expands them
# The hooks' checks, in one place: what each runs, when, and what to do when it fails. Both runners
# read this list: lefthook, through .githooks/lefthook.yml (written from it by
# lib/gen-lefthook.sh), and the plain bash runner (lib/bash-runner.sh), which needs nothing but
# bash. Either runs a check the same way, through lib/check.sh. CONTRIBUTING.md, "Git hooks".
#
#   check HOOK NAME key=value...
#     run=CMD     the check, from the root of the tree being checked (`cd runner && ...` for the
#                 runner's): its output is shown only if it fails
#     hint=TEXT   what to do when it fails, shown with the failure
#     tags=a,b    for picking checks out: fast, slow, zig, shell, lint, workflows, go, models. The
#                 slow ones are skipped when only docs or comments changed (changes.sh), the
#                 linux ones on any other system: CI runs them
#     when=REGEX  runs only when a changed file (one per line in $ZR_CHANGED) matches; else skipped
#     group=NAME  checks of one group run one after another, in the order listed (a later one
#                 needs an earlier one's tree, or both are too heavy at once); groups and the
#                 other checks run at the same time
#     show=REGEX  the output lines it matches are shown when the check passes (the tests' count,
#                 the files a formatter changed)
#
# A check's command finds the changed files in $ZR_CHANGED, a file with one path per line: the
# commits being pushed (pre-push), or what is staged (pre-commit).
#
# A hook whose checks must not run at the same time says so: `hook_piped HOOK`.

# The runner's code, and the scripts its tests run by.
runner_code='^runner/|^\.github/scripts/(test/zig-test\.sh|build/zig-modules\.sh|lint/zlint)'
shell_code='\.sh$|^\.githooks/'

# ── pre-push: what CI's pull-request checks would say, on exactly the commits being pushed ──

check pre-push "zig fmt" tags=fast,zig \
	run='cd runner && zig fmt --check build.zig build.zig.zon src tools' \
	hint='run zig fmt on the files above (the pre-commit formats what is staged)'

# The runner's checks that build share runner/.zig-cache, and tmp-leaks.sh empties its tmp/, where
# a build in progress keeps its files: one at a time, in group zig.
check pre-push "build and tests" tags=slow,zig,linux group=zig show='^[0-9]+ passed;' \
	run='cd runner && ../.github/scripts/test/zig-test.sh' \
	hint='the build or the tests failed (runner/: ../.github/scripts/test/zig-test.sh)'

check pre-push "files the tests left" tags=slow,zig,linux group=zig \
	run='cd runner && ../.github/scripts/test/tmp-leaks.sh' \
	hint='the tests left files under runner/.zig-cache/tmp (above; removed)'

check pre-push "every test file is compiled" tags=slow,zig,linux group=zig \
	run='cd runner && ../.github/scripts/lint/test-files.sh' \
	hint="a file's tests are not in the test binary: ../.github/scripts/lint/test-files.sh shows which"

check pre-push "GitHub's expression cases" tags=slow,zig group=zig \
	run='cd runner && ../.github/scripts/test/expr-conformance.sh' \
	hint='../.github/scripts/test/expr-conformance.sh --report shows what changed'

check pre-push "the tests on overlayfs, in Docker" tags=slow,zig,linux group=zig when="$runner_code" show='^[0-9]+ passed;' \
	run='command -v docker >/dev/null && docker info >/dev/null 2>&1 || {
	echo "the runner'"'"'s code changed, and its tests on overlayfs need Docker running (CI'"'"'s \"Test, on overlayfs\")"
	exit 1
}
cd runner && ZIG_TEST_IN_CONTAINER=1 ZIG_TEST_MIN_PASSED=500 ../.github/scripts/test/zig-test.sh && ../.github/scripts/test/tmp-leaks.sh' \
	hint='the tests failed on overlayfs (runner/: ZIG_TEST_IN_CONTAINER=1 ../.github/scripts/test/zig-test.sh)'

check pre-push "ZLint, and its suppressed errors" tags=lint,zig,linux group=zig when="$runner_code" \
	run='cd runner && ../.github/scripts/lint/zlint.sh && ../.github/scripts/lint/zlint.sh suppressed-errors' \
	hint='a new catch {} or catch unreachable, or another finding: ../.github/scripts/lint/zlint.sh shows it'

check pre-push "unsafe constructs ratchet" tags=fast,zig \
	run='.github/scripts/lint/unsafe-ratchet.sh' \
	hint='more unsafe casts than the baseline: .github/scripts/lint/unsafe-ratchet.sh shows which'

check pre-push "private by default" tags=fast,zig \
	run='.github/scripts/lint/needless-pub.sh' \
	hint='a pub declaration only its own file names: make it private (.github/scripts/lint/needless-pub.sh lists them)'

check pre-push "one log format" tags=fast,zig \
	run='.github/scripts/lint/log-format.sh' \
	hint='a warning or error through std.log directly: use logfmt.warn(kind, ...) (.github/scripts/lint/log-format.sh shows where)'

check pre-push "short time limits in tests" tags=fast,zig \
	run='.github/scripts/lint/test-clocks.sh' \
	hint='a test that fails when something takes a few seconds: give it 30 s (.github/scripts/lint/test-clocks.sh shows which)'

# Every push: a moved runner file is what leaves a workflow's path behind.
check pre-push "the workflows' paths" tags=fast,workflows \
	run='.github/scripts/lint/workflow-paths.sh' \
	hint='a workflow lists a path that no file has, and so never runs for it (.github/scripts/lint/workflow-paths.sh)'

check pre-push "no comment lines in YAML" tags=fast,lint when='\.ya?ml$' \
	run='.github/scripts/lint/yaml-comments.py' \
	hint='.github/scripts/lint/yaml-comments.py --fix removes them (a comment after a value may stay)'

check pre-push "shellcheck" tags=fast,shell,lint when="$shell_code" \
	run='.github/scripts/lint/shellcheck.sh' \
	hint='.github/scripts/lint/shellcheck.sh shows the findings'

check pre-push "shfmt" tags=fast,shell,lint when="$shell_code" \
	run='.github/scripts/lint/shfmt.sh' \
	hint='.github/scripts/lint/shfmt.sh -w formats them (the pre-commit formats what is staged)'

check pre-push "hadolint" tags=lint,linux when='(^|/)Dockerfile' \
	run='.github/scripts/lint/hadolint.sh' \
	hint='.github/scripts/lint/hadolint.sh shows the findings'

check pre-push "actionlint" tags=lint,workflows when='^\.github/workflows/' \
	run='.github/scripts/lint/actionlint.sh' \
	hint="actionlint found problems in the workflows (CI's \"Workflows\" job)"

check pre-push "zizmor" tags=lint,workflows when='^\.github/workflows/' \
	run='command -v python3 >/dev/null || { echo "zizmor needs python3 with venv (.github/scripts/lint/zizmor.sh)"; exit 1; }
.github/scripts/lint/zizmor.sh .github/workflows' \
	hint='zizmor found problems in the workflows'

check pre-push "the required check names" tags=workflows when='^\.github/workflows/' \
	run='.github/scripts/lint/check-names.sh' \
	hint='a check a ruleset requires is not a job that runs on pull requests (.github/scripts/lint/check-names.sh)'

check pre-push "gofmt and go vet" tags=go,lint when='^runner/tools/' \
	run='for mod in $(grep -o "^runner/tools/[^/]*/" "$ZR_CHANGED" | sort -u); do
	[ -f "$mod/go.mod" ] || continue
	bad=$(cd "$mod" && gofmt -l .); [ -z "$bad" ] || { echo "gofmt: $mod: $bad"; exit 1; }
	(cd "$mod" && go vet ./...) || exit 1
done' \
	hint='gofmt -w, or what go vet says, in the module above'

check pre-push "SPIN, the store's models" tags=slow,models \
	when='^proofs/spin/|^\.github/workflows/store-model\.yml$|^\.github/scripts/test/spin[a-z-]*\.sh$' \
	show='^not run: ' \
	run='command -v spin >/dev/null || { echo "not run: SPIN 6.5.2 is not installed; CI checks the models (store-model.yml)"; exit 0; }
SPIN_DIR="${SPIN_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/zig-runner-spin}" .github/scripts/test/spin.sh' \
	hint='SPIN found an error: .github/scripts/test/spin.sh shows it'

check pre-push "the hooks' lefthook.yml" tags=fast,shell when='^\.githooks/' \
	run='.githooks/lib/gen-lefthook.sh --check' \
	hint='.githooks/lefthook.yml is not what checks.sh says: .githooks/lib/gen-lefthook.sh writes it'

# ── pre-commit: what is staged, formatted (and staged again), its workflows linted, and the quick checks ──
# One at a time: the formatters stage what they fix, and git's index takes one writer.
hook_piped pre-commit

check pre-commit "zig fmt (formats)" tags=fast,zig when='\.(zig|zon)$' \
	show='^formatted ' \
	run='.githooks/lib/fix-staged.sh zig' \
	hint='zig fmt could not parse the file above'

check pre-commit "gofmt (formats)" tags=fast,go when='\.go$' \
	show='^formatted ' \
	run='.githooks/lib/fix-staged.sh go' \
	hint='gofmt could not parse the file above'

check pre-commit "shfmt (formats)" tags=fast,shell when="$shell_code" \
	show='^formatted ' \
	run='.githooks/lib/fix-staged.sh sh' \
	hint='shfmt could not parse the script above'

# Quick checks that pre-push also runs, here too so a commit does not wait for the push to fail:
# each well under a second.
check pre-commit "unsafe constructs ratchet" tags=fast,zig when='^runner/src/.*\.zig$|^\.github/scripts/lint/unsafe-ratchet\.' \
	run='.github/scripts/lint/unsafe-ratchet.sh --staged' \
	hint='more unsafe casts than the baseline in what is staged: .github/scripts/lint/unsafe-ratchet.sh --staged shows which'

check pre-commit "ZLint" tags=lint,zig,linux when='^runner/.*\.zig$|^runner/zlint\.json$|^\.github/scripts/lint/zlint' \
	run='cd runner && ../.github/scripts/lint/zlint.sh && ../.github/scripts/lint/zlint.sh suppressed-errors' \
	hint='a new catch {} or catch unreachable, or another finding: ../.github/scripts/lint/zlint.sh shows it (it reads the working tree)'

check pre-commit "the hooks' lefthook.yml" tags=fast,shell when='^\.githooks/' \
	run='.githooks/lib/gen-lefthook.sh --check' \
	hint='.githooks/lefthook.yml is not what checks.sh says: .githooks/lib/gen-lefthook.sh writes it'

check pre-commit "actionlint" tags=lint,workflows when='^\.github/workflows/.*\.yml$' \
	run='grep -E "^\.github/workflows/.*\.yml$" "$ZR_CHANGED" | xargs .github/scripts/lint/actionlint.sh' \
	hint="actionlint found problems (CI's \"Workflows\" job runs it)"
