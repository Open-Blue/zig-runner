#!/usr/bin/env bash
# Fails for a `pub` in runner/src that no other file names (CONTRIBUTING.md, "Keeping it small").
#
#   needless-pub.sh          list them; exit 1 when there are any
set -euo pipefail
cd "$(dirname "$0")/../../.."

outside='main panic std_options std_options_debug_io std_options_debug_threaded_io format formatNumber jsonParse jsonParseFromValue jsonStringify'

# shellcheck disable=SC2016 # awk's $0, and the backticks are the message's
git ls-files -z -- '*.zig' ':!runner/vendor' | xargs -0 awk -v outside="$outside" '
	BEGIN { split(outside, o, " "); for (i in o) seen[o[i]] = "*" }
	/^[ \t]*\/\// { next }
	{
		line = $0
		if (FILENAME ~ /^runner\/src\// && match(line, /^[ \t]*pub ((inline|noinline|threadlocal|extern|export|"[a-z]+") )*(const|var|fn) [A-Za-z_][A-Za-z0-9_]*/)) {
			name = substr(line, RSTART, RLENGTH)
			sub(/.* /, "", name)
			at[++n] = FILENAME ":" FNR
			what[n] = name
		}
		gsub(/[^A-Za-z0-9_]+/, " ", line)
		k = split(line, w, " ")
		for (i = 1; i <= k; i++) {
			if (!(w[i] in seen)) seen[w[i]] = FILENAME
			else if (seen[w[i]] != FILENAME) seen[w[i]] = "*"
		}
	}
	END {
		for (i = 1; i <= n; i++) {
			if (seen[what[i]] == "*") continue
			split(at[i], p, ":")
			printf "::error file=%s,line=%s::`pub` on `%s`, which only this file names: make it private\n", p[1], p[2], what[i]
			bad++
		}
		printf "needless-pub: %d public declarations, %d that only their own file names\n", n, bad
		exit bad > 0
	}'
