#!/usr/bin/env bash
# Whether jobs got slower: the same job on two builds of the runner, in turns.
#
#   speed-compare.sh BASE NEW [ROUNDS] [RUNS]    two runner binaries (e2e.sh build)
set -euo pipefail
usage="usage: speed-compare.sh BASE NEW [ROUNDS] [RUNS]"
declare -A bin=([base]=$(realpath "${1:?$usage}") [new]=$(realpath "${2:?$usage}"))
rounds=${3:-2}
runs=${4:-10}
out=${SPEED_OUT:-$(mktemp -d)}
here=$(cd "$(dirname "$0")" && pwd)

for ((round = 1; round <= rounds; round++)); do
	order=(base new)
	((round % 2)) || order=(new base)
	for build in "${order[@]}"; do
		"$here/../e2e/forge-live.sh" --forge gitea --bin "${bin[$build]}" --out "$out/$build-$round" --speed "$((runs + 1))" >&2
		grep -a "native phases (ms): " "$out/$build-$round/runner.log" | tail -n +2 | sed "s/^/$build /" >>"$out/phases"
	done
done

slower=0
table=$(
	python3 -I - "$out/phases" "${SPEED_LIMIT:-0}" <<'PY'
import re, statistics, sys

jobs = {"base": [], "new": []}
for line in open(sys.argv[1], errors="replace"):
    phases = {}
    for name, times in re.findall(r"(\w+)=([\d.,]+)", line.split("native phases (ms): ")[1]):
        phases[name] = sum(float(t) for t in times.split(",") if t)
    phases["all but the steps' commands"] = sum(
        v for k, v in phases.items() if k != "run" and not k.startswith(("sync_", "syncfs", "collect_"))
    )  # those are parts of `sync` and `collect`
    jobs[line.split()[0]].append(phases)


def quartiles(values):
    q = statistics.quantiles(values, n=4, method="inclusive")
    return q[1], q[2] - q[0]


print(f"### Time a job, {len(jobs['base'])} jobs on the base and {len(jobs['new'])} on the new build\n")
print("Medians in ms, with the interquartile range. A change smaller than the ranges is noise.\n")
print("| Phase | Base | New | Change |")
print("| --- | --- | --- | --- |")
names = sorted({n for js in jobs.values() for j in js for n in j}, key=lambda n: -max(j.get(n, 0) for j in jobs["new"]))
for n in names:
    (b, br), (w, wr) = (quartiles([j.get(n, 0) for j in jobs[k]]) for k in ("base", "new"))
    if max(b, w) < 1:
        continue
    clear = " **" if abs(w - b) > max(br, wr) else " "
    change = f"{w - b:+.1f} ms" + (f" ({(w / b - 1) * 100:+.0f}%)" if b else "")
    print(f"| {n} | {b:.1f} (±{br / 2:.1f}) | {w:.1f} (±{wr / 2:.1f}) |{clear}{change}{clear.strip()} |")
limit = float(sys.argv[2])
(b, br), (w, wr) = (quartiles([j["all but the steps' commands"] for j in jobs[k]]) for k in ("base", "new"))
if limit and w - b > max(br, wr) and w > b * (1 + limit / 100):
    print(f"\nSlower by more than {limit:g}%.")
    sys.exit(3)
PY
) || slower=$?
echo "$table"
[[ -z ${GITHUB_STEP_SUMMARY:-} ]] || echo "$table" >>"$GITHUB_STEP_SUMMARY"
exit "$slower"
