#!/usr/bin/env bash
# The default image's pinned tools (runner/src/steps/set_up.zig, `Tools`) against the versions
# GitHub's own image lists: they are pinned to match it, and nothing else says when it moves on.
#
#   image-tools.sh    exits 1 when a tool differs, with a line for each
#
# A list that cannot be fetched, or no longer names a tool, fails too: it is never taken for a match.
set -euo pipefail
cd "$(dirname "$0")/../../.."
readmes=${IMAGE_TOOLS_URL:-https://raw.githubusercontent.com/actions/runner-images/main/images/ubuntu}

# pin RELEASE FIELD: the release's own pin, or the default of all of them.
pin() {
	awk -v release="$1" -v field="$2" '
		{ if (match($0, "^ *(\\." field "|" field ": \\[\\]const u8) = \"[^\"]*\"")) { split(substr($0, RSTART, RLENGTH), q, "\""); v = q[2] } else v = "" }
		v !~ /^[0-9]+([.][0-9]+)+$/ { v = "" } # a digest has the same field name
		/^ *\.[a-z]+ => \.\{/ { block = $1; sub(/^\./, "", block) }
		v != "" && $1 == field ":" && block == "" { value = v }
		v != "" && block == release { value = v }
		END { print value }
	' runner/src/steps/set_up.zig
}

differ=0
for release in noble:2404 resolute:2604; do
	name=${release%:*}
	list=$(curl -fsSL --retry 5 "$readmes/Ubuntu${release#*:}-Readme.md")
	echo "image-tools: $name, GitHub's image $(sed -n 's/^- Image Version: //p' <<<"$list")"
	for tool in "node:Node.js" "yarn:Yarn" "maven:Maven" "docker_cli:Docker Client" "buildx:Docker-Buildx" "compose:Docker Compose" "gh:GitHub CLI" "powershell:PowerShell"; do
		ours=$(pin "$name" "${tool%%:*}")
		theirs=$(awk -v t="- ${tool#*:} " 'index($0, t) == 1 { print substr($0, length(t) + 1); exit }' <<<"$list")
		if [[ -z $ours || -z $theirs || $ours != "$theirs" ]]; then
			echo "::error title=image tools::$name ${tool#*:}: ours ${ours:-not found}, GitHub's ${theirs:-not found}"
			differ=1
		else
			echo "  ${tool#*:} $ours"
		fi
	done
done
((differ == 0)) || echo "Bump them in runner/src/steps/set_up.zig, with their digests, and publish the image again (docs/native-backend.md)"
exit "$differ"
