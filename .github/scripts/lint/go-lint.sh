#!/usr/bin/env bash
# Lints the comparison tools' Go.
#
#   go-lint.sh          go vet, staticcheck and the race detector
#   go-lint.sh vuln     known vulnerabilities (weekly)
set -euo pipefail
cd "$(dirname "$0")/../../../runner/tools"

staticcheck=honnef.co/go/tools/cmd/staticcheck@v0.8.2
govulncheck=golang.org/x/vuln/cmd/govulncheck@v1.10.0

mode=${1:-lint}
case $mode in
lint) tool=$staticcheck ;;
vuln) tool=$govulncheck ;;
*)
	echo "usage: go-lint.sh [vuln]" >&2
	exit 2
	;;
esac

mapfile -t modules < <(git ls-files -- '*/go.mod' | xargs -n1 dirname)
((${#modules[@]} > 0)) || {
	echo "no Go modules under runner/tools" >&2
	exit 1
}
toolchain=$(for m in "${modules[@]}"; do sed -n 's/^go \([0-9.]*\)$/\1/p' "$m/go.mod"; done | sort -V | tail -n1)
export GOTOOLCHAIN=go$toolchain

bin=$(mktemp -d)
trap 'rm -rf "$bin"' EXIT
GOBIN=$bin go install "$tool"
go version

status=0
for m in "${modules[@]}"; do
	echo "== $m"
	case $mode in
	lint)
		(cd "$m" && go vet ./...) || status=1
		(cd "$m" && "$bin/staticcheck" ./...) || status=1
		(cd "$m" && go test -race ./... && go build -race -o "$bin/race-${m##*/}" .) || status=1
		;;
	vuln) (cd "$m" && "$bin/govulncheck" ./...) || status=1 ;;
	esac
done
if [[ $mode == lint && -x $bin/race-rsadiff ]]; then
	echo "== rsadiff, raced"
	"$bin/race-rsadiff" -out "$bin/rsa.jsonl" -n 100 || status=1
fi
((status == 0)) && echo "go-lint $mode: ${#modules[@]} modules, no findings"
exit "$status"
