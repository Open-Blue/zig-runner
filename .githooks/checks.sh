# shellcheck shell=bash
# shellcheck disable=SC2016 # the commands run later, in check.sh, which expands them

runner_code='^runner/|^\.github/tools/|^\.github/scripts/(test/zig-test\.sh|build/zig-modules\.sh|lint/zlint)'
shell_code='\.sh$|^\.githooks/'

check pre-push "zig fmt" tags=fast,zig \
	run='cd runner && zig fmt --check build.zig build.zig.zon src ../.github/tools' \
	hint='run zig fmt on the files above (the pre-commit formats what is staged)'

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

check pre-push "the tests on overlayfs, in Docker" tags=slow,zig,linux group=zig needs=docker when="$runner_code" show='^[0-9]+ passed;' \
	run='cd runner && ZIG_TEST_IN_CONTAINER=1 ZIG_TEST_MIN_PASSED=1550 ../.github/scripts/test/zig-test.sh && ../.github/scripts/test/tmp-leaks.sh' \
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

check pre-push "files, not strings" tags=fast,zig \
	run='.github/scripts/lint/inline-files.sh' \
	hint='a file written as a string outside tests: move it to runner/src/embedded and use @embedFile (.github/scripts/lint/inline-files.sh shows where)'

check pre-push "one log format" tags=fast,zig \
	run='.github/scripts/lint/log-format.sh' \
	hint='a warning or error through std.log directly: use logfmt.warn(kind, ...) (.github/scripts/lint/log-format.sh shows where)'

check pre-push "short time limits in tests" tags=fast,zig \
	run='.github/scripts/lint/test-clocks.sh' \
	hint='a test that fails when something takes a few seconds: give it 30 s (.github/scripts/lint/test-clocks.sh shows which)'

check pre-push "the workflows' paths" tags=fast,workflows \
	run='.github/scripts/lint/workflow-paths.sh' \
	hint='a workflow lists a path that no file has, and so never runs for it (.github/scripts/lint/workflow-paths.sh)'

check pre-push "comments on a line of their own" tags=fast,lint when="\.ya?ml$|$shell_code" \
	run='.github/scripts/lint/comment-lines.py' \
	hint='.github/scripts/lint/comment-lines.py --fix removes them (a comment after a value may stay)'

check pre-push "shellcheck" tags=fast,shell,lint needs=docker when="$shell_code" \
	run='.github/scripts/lint/shellcheck.sh' \
	hint='.github/scripts/lint/shellcheck.sh shows the findings'

check pre-push "shfmt" tags=fast,shell,lint when="$shell_code" \
	run='.github/scripts/lint/shfmt.sh' \
	hint='.github/scripts/lint/shfmt.sh -w formats them (the pre-commit formats what is staged)'

check pre-push "hadolint" tags=lint,linux needs=docker when='(^|/)Dockerfile' \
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

check pre-push "gofmt and go vet" tags=go,lint when='^\.github/tools/' \
	run='for mod in $(grep -o "^\.github/tools/[^/]*/" "$ZR_CHANGED" | sort -u); do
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

check pre-commit "unsafe constructs ratchet" tags=fast,zig when='^runner/src/.*\.zig$|^\.github/scripts/lint/unsafe-ratchet\.' \
	run='.github/scripts/lint/unsafe-ratchet.sh --staged' \
	hint='more unsafe casts than the baseline in what is staged: .github/scripts/lint/unsafe-ratchet.sh --staged shows which'

check pre-commit "ZLint" tags=lint,zig,linux when='^(runner|\.github/tools)/.*\.zig$|^runner/zlint\.json$|^\.github/scripts/lint/zlint' \
	run='cd runner && ../.github/scripts/lint/zlint.sh && ../.github/scripts/lint/zlint.sh suppressed-errors' \
	hint='a new catch {} or catch unreachable, or another finding: ../.github/scripts/lint/zlint.sh shows it (it reads the working tree)'

check pre-commit "the hooks' lefthook.yml" tags=fast,shell when='^\.githooks/' \
	run='.githooks/lib/gen-lefthook.sh --check' \
	hint='.githooks/lefthook.yml is not what checks.sh says: .githooks/lib/gen-lefthook.sh writes it'

check pre-commit "actionlint" tags=lint,workflows when='^\.github/workflows/.*\.yml$' \
	run='grep -E "^\.github/workflows/.*\.yml$" "$ZR_CHANGED" | xargs .github/scripts/lint/actionlint.sh' \
	hint="actionlint found problems (CI's \"Workflows\" job runs it)"
