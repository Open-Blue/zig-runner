#!/usr/bin/env bash
# Lints the runner's Zig with ZLint (docs/CI.md, "ZLint's rules").
#
#   zlint.sh
#   zlint.sh suppressed-errors [--update]    `catch {}` and `catch unreachable` against the baseline
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

version=0.10.0
case $(uname -m) in
x86_64) sum=0b331646d5e40bec3cfcb0694c5da0b13b9de8b10af12937a777ab3144b70b65 asset=zlint-linux-x86_64 ;;
aarch64) sum=ec5e31eacc889540dbfa0a32f0e694199d06c16f640b832bf2a3bd8ecc07c3e3 asset=zlint-linux-aarch64 ;;
*)
	echo "no ZLint $version checksum for $(uname -m)" >&2
	exit 1
	;;
esac

dir="${RUNNER_TOOL_CACHE:-${RUNNER_TEMP:-/tmp}}/zlint/$version"
bin="$dir/$asset"
verified() { echo "$sum  $bin" | sha256sum --check --quiet --status; }
if ! verified &>/dev/null; then
	mkdir -p "$dir"
	curl -fsSL -o "$bin.part" "https://github.com/DonIsaac/zlint/releases/download/v$version/$asset"
	mv "$bin.part" "$bin"
	if ! verified; then
		echo "ZLint $version ($asset) does not match its pinned checksum" >&2
		rm -f "$bin"
		exit 1
	fi
fi
chmod +x "$bin"

lint=(src tools build.zig)

suppressed_errors() {
	local update=$1 baseline=../.github/scripts/lint/zlint-suppressed.baseline scratch status=0
	scratch=$(mktemp -d)
	# shellcheck disable=SC2064 # the path is known now
	trap "rm -rf '$scratch'" EXIT
	jq '.rules |= (map_values("off") + {"suppressed-errors": "error"})' zlint.json >"$scratch/config.json"
	"$bin" --config "$scratch/config.json" --format json --no-summary "${lint[@]}" >"$scratch/found.json" || status=$?
	if ((status > 1)) || jq -e 'select(.code != "suppressed-errors")' "$scratch/found.json" >/dev/null; then
		jq -r 'select(.code != "suppressed-errors") | "\(.source_name):\(.labels[0].start.line): \(.code): \(.message)"' \
			"$scratch/found.json" >&2 || true
		echo "ZLint did not run cleanly (exit $status): see above" >&2
		exit 1
	fi
	jq -r 'select(.code == "suppressed-errors") | [.source_name, .labels[0].start.line, .labels[0].start.column] | @tsv' \
		"$scratch/found.json" |
		while IFS=$'\t' read -r file line column; do
			text=$(sed -n "${line}p" "$file" | tr -s ' \t' ' ' | sed 's/^ //; s/ $//')
			printf '%s\t%s\t%s\t%s\t%s\n' "$file" "$line" "$column" \
				"$(printf '%s' "$text" | sha256sum | cut -c1-16)" "$text"
		done | sort -t$'\t' -k1,1 -k2,2n >"$scratch/found.tsv"
	local found
	found=$(wc -l <"$scratch/found.tsv")

	if [[ $update == --update ]]; then
		{
			echo "# ZLint's suppressed-errors sites, each read and meant: file, fingerprint, the line."
			echo "# Written by \`.github/scripts/lint/zlint.sh suppressed-errors --update\`."
			cut -f1,4,5 "$scratch/found.tsv" | LC_ALL=C sort
		} >"$baseline"
		echo "zlint-suppressed.baseline: $found sites"
		return
	fi

	awk -F'\t' -v gone="$scratch/gone.tsv" '
		NR == FNR { if ($0 !~ /^#/ && NF) { kept[$1 FS $2]++; texts[$1 FS $2] = $3 }; next }
		{ key = $1 FS $4; if (kept[key] > 0) kept[key]--; else print }
		END { for (key in kept) for (i = 0; i < kept[key]; i++) print key FS texts[key] >gone }
	' "$baseline" "$scratch/found.tsv" >"$scratch/new.tsv"

	if [[ -s $scratch/gone.tsv ]]; then
		echo "In the baseline but not found (fixed, or the line edited; --update drops them):"
		while IFS=$'\t' read -r file _ text; do
			echo "  runner/$file: $text"
		done <"$scratch/gone.tsv"
	fi
	if [[ ! -s $scratch/new.tsv ]]; then
		echo "suppressed-errors: $found sites, all in the baseline"
		return
	fi
	echo "suppressed-errors: not in the baseline (fix each, or --update and say why it is meant):" >&2
	local line column fingerprint same
	while IFS=$'\t' read -r file line column fingerprint text; do
		same=$(awk -F'\t' -v f="$file" -v p="$fingerprint" '$1 == f && $4 == p' "$scratch/found.tsv" | wc -l)
		echo "  runner/$file:$line:$column: $text" >&2
		if ((same > 1)); then
			echo "    (or another of the $same lines with this text in the file)" >&2
		fi
		if [[ -n ${GITHUB_ACTIONS:-} ]]; then
			echo "::error file=runner/$file,line=$line,col=$column,title=ZLint suppressed-errors::${text//%/%25}"
		fi
	done <"$scratch/new.tsv"
	exit 1
}

case ${1:-} in
"")
	format=default
	[[ -n ${GITHUB_ACTIONS:-} ]] && format=github
	"$bin" --deny-warnings --format "$format" "${lint[@]}"
	;;
suppressed-errors) suppressed_errors "${2:-}" ;;
*)
	echo "usage: zlint.sh [suppressed-errors [--update]]" >&2
	exit 2
	;;
esac
