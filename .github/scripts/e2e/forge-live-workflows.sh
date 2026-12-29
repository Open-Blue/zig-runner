# The repositories' files for forge-live.sh: sourced, it defines `act_action` (a composite action
# that says who ran it, in an output) and `workflow NAME URL PORT PREFIX` (the workflow's text).

act_action='name: hello
inputs:
  who:
    default: nobody
outputs:
  ran:
    value: ${{ steps.say.outputs.ran }}
runs:
  using: composite
  steps:
    - id: say
      shell: bash
      run: |
        echo "hello from ${{ inputs.who }}"
        echo "ran=${{ inputs.who }}" >> "$GITHUB_OUTPUT"
        if [ -n "${FORGEJO_ACTIONS:-}" ]; then
          test -n "$GITHUB_ACTION_PATH"
          test "${FORGEJO_ACTION_PATH?}" = "$GITHUB_ACTION_PATH"
          test "${FORGEJO_ACTION_REPOSITORY?}" = "$GITHUB_ACTION_REPOSITORY"
          test "${FORGEJO_ACTION_REF?}" = "$GITHUB_ACTION_REF"
          test "${FORGEJO_ACTION?}" = "$GITHUB_ACTION"
        fi
'

workflow() { # name url port prefix
	local name=$1 url=$2 port=$3 prefix=$4
	case $name in
	actions)
		cat <<'EOF'
name: actions
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - id: a1
        uses: self:zradmin/act@v1
        with: {who: self}
      - id: a2
        uses: self:zradmin/act/sub@v1
        with: {who: selfsub}
      - id: a3
        uses: zradmin/act@v1
        with: {who: default}
      - id: a4
        uses: @URL@/zradmin/act@v1
        with: {who: url}
      - id: a5
        uses: $/.gitea/actions/mine
        with: {who: repo}
      - run: |
          test "${{ steps.a1.outputs.ran }}" = self
          test "${{ steps.a2.outputs.ran }}" = selfsub
          test "${{ steps.a3.outputs.ran }}" = default
          test "${{ steps.a4.outputs.ran }}" = url
          test "${{ steps.a5.outputs.ran }}" = repo
EOF
		;;
	env)
		cat <<'EOF'
name: env
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - run: |
          set -eu
          flag=@PREFIX@_ACTIONS
          test "${!flag}" = true
          version=@PREFIX@_ACTIONS_RUNNER_VERSION
          test -n "${!version}"
          test "$GITHUB_SERVER_URL" = "@URL@"
          test "$GITHUB_REPOSITORY" = zradmin/main
          test -z "${GITHUB_TOKEN:-}${FORGEJO_TOKEN:-}${GITEA_TOKEN:-}"
          if [ "@PREFIX@" = FORGEJO ]; then
            test "$FORGEJO_SHA" = "$GITHUB_SHA"
            test "$FORGEJO_REPOSITORY" = "$GITHUB_REPOSITORY"
            test "$FORGEJO_SERVER_URL" = "$GITHUB_SERVER_URL"
            test "$FORGEJO_ACTION" = "$GITHUB_ACTION"
            test "${FORGEJO_ACTION_REPOSITORY?}" = "$GITHUB_ACTION_REPOSITORY"
          else
            test -n "$GITEA_RUN_ID"
            test "$GITEA_RUN_ID" = "$GITHUB_RUN_ID"
          fi
          test "${{ github.server_url }}" = "@URL@"
          # Both runners' act sets these two: a file that exists, and set with no value.
          test "$RUNNER_PERFLOG" = /dev/null
          test "${RUNNER_TRACKING_ID-unset}" = ""
          # No OIDC without enable-openid-connect: neither variable (forgejo-runner sets both empty).
          test -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"
EOF
		;;
	# The second run is told it is one (`again`), and compares what its first step wrote, which names
	# nothing of the run, with what the first run's did.
	replay)
		cat <<'EOF'
name: replay
on:
  workflow_dispatch:
    inputs:
      again: {type: string, default: "no"}
jobs:
  j:
    runs-on: live
    steps:
      - run: date +%s%N > stamp
      - uses: https://github.com/actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: earlier, key: replay-none, restore-keys: replay-}
      - run: |
          echo "again: ${{ inputs.again }}; stamp $(cat stamp), earlier $(cat earlier || true)"
          test "${{ inputs.again }}" = no || cmp stamp earlier
          cp stamp earlier
      - uses: https://github.com/actions/cache/save@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: earlier, key: "replay-${{ github.run_id }}"}
EOF
		;;
	# The speed comparison's job (speed-compare.sh): short steps, so that its time is the runner's own.
	# Every run's steps differ by `n`, so that none is replayed from the step cache.
	speed)
		cat <<'EOF'
name: speed
on:
  workflow_dispatch:
    inputs:
      n: {type: string, required: true}
jobs:
  j:
    runs-on: live
    steps:
      - uses: https://github.com/actions/checkout@v4
      - run: echo "${{ inputs.n }}" > n
      - run: mkdir files && for i in $(seq 3000); do echo "${{ inputs.n }} $i" > files/$i; done
      - run: test "$(cat files/* | wc -l)" = 3000 && echo "${{ inputs.n }}"
      - run: rm -r files && echo "${{ inputs.n }}"
      - run: seq 2000 | sed "s/^/${{ inputs.n }} /"
EOF
		;;
	# A burst: three jobs at once, which a pool of three takes in one fetch from a Forgejo that
	# has `taskCapacity` (14 and later); forge-live.sh looks for that fetch in the runner's log.
	burst)
		cat <<'EOF'
name: burst
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    strategy:
      matrix:
        n: [1, 2, 3]
    steps:
      - run: echo "job ${{ matrix.n }} of the burst"
EOF
		;;
	# The job pick's check (Forgejo 15 and later; forge-live.sh puts this one only there): one job,
	# looked at through the API and taken by its handle.
	pick)
		cat <<'EOF'
name: pick
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - run: echo "a task taken by its handle"
EOF
		;;
	# The lost-answer check (Forgejo 15 and later; forge-live.sh puts this one only there): one
	# job, whose first answer the proxy loses.
	lost)
		cat <<'EOF'
name: lost
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - run: echo "a task whose first answer was lost"
EOF
		;;
	# OIDC id tokens (Forgejo 15 and later; forge-live.sh puts this one only there): a run step
	# requests one with curl, and an action with @actions/core's getIDToken.
	oidc)
		cat <<'EOF'
name: oidc
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    enable-openid-connect: true
    steps:
      - run: |
          set -eu
          test -n "$ACTIONS_ID_TOKEN_REQUEST_TOKEN"
          case $ACTIONS_ID_TOKEN_REQUEST_URL in
          "$GITHUB_SERVER_URL"/*) ;;
          *) echo "the request URL is not the instance's: $ACTIONS_ID_TOKEN_REQUEST_URL" && exit 1 ;;
          esac
          body=$(curl -fsS -H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=zr-live")
          payload=$(printf '%s' "$body" | sed -n 's/.*"value":"[^".]*\.\([^".]*\)\..*/\1/p' | tr '_-' '/+')
          while [ $((${#payload} % 4)) -ne 0 ]; do payload="$payload="; done
          claims=$(printf '%s' "$payload" | base64 -d)
          echo "id token claims: $claims"
          case $claims in *zr-live*) ;; *) echo "no audience zr-live" && exit 1 ;; esac
          case $claims in *'"repository":"zradmin/main"'*) ;; *) echo "not this repository's" && exit 1 ;; esac
      - uses: https://github.com/actions/github-script@ed597411d8f924073f98dfc5c65a23a2325f34cd
        with:
          script: |
            const jwt = await core.getIDToken('zr-live-action')
            const claims = JSON.parse(Buffer.from(jwt.split('.')[1], 'base64url').toString())
            core.info(`aud ${claims.aud}, repository ${claims.repository}`)
            if (!String(claims.aud).includes('zr-live-action') || claims.repository !== 'zradmin/main') core.setFailed('wrong claims')
EOF
		;;
	services)
		cat <<'EOF'
name: services
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    services:
      cache:
        image: redis:8-alpine@sha256:5af80107c1eeecb484a2269b80a26d12bfa6521787da4663bd9f19f60a163483
        ports: ["6379:6379"]
        options: --health-cmd "redis-cli ping" --health-interval 2s --health-retries 15
      other:
        image: redis:8-alpine@sha256:5af80107c1eeecb484a2269b80a26d12bfa6521787da4663bd9f19f60a163483
        cmd: ["redis-server", "--port", "6380"]
        ports: ["6380:6380"]
    steps:
      - run: |
          set -eu
          ping() {
            exec 3<>"/dev/tcp/$1/$2"
            printf 'PING\r\n' >&3
            read -r line <&3
            exec 3>&-
            echo "$1:$2 answers $line"
            case $line in +PONG*) ;; *) return 1 ;; esac
          }
          ping cache 6379
          ping localhost 6379
          ping other 6380
          ping localhost 6380
EOF
		;;
	artifacts)
		cat <<'EOF'
name: artifacts
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - run: echo hello-artifact > out.txt
      - uses: https://code.forgejo.org/forgejo/upload-artifact@16871d9e8cfcf27ff31822cac382bbb5450f1e1e
        with: {name: probe, path: out.txt}
      - run: rm out.txt
      - uses: https://code.forgejo.org/forgejo/download-artifact@d8d0a99033603453ad2255e58720b460a0555e1e
        with: {name: probe, path: dl}
      - run: test "$(cat dl/out.txt)" = hello-artifact
      # (Pinned by commit: v4 of each, as the first run fetched them; they run beside the runtime token.)
EOF
		;;
	# actions/cache against the runner's cache service (gitea/cache.zig), v4.3.0 and v3.4.3 by
	# commit: cache-save keeps entries, cache-restore (a later run) restores them by key and by a
	# restore key's prefix and misses an absent key; cache-pr, a fork's pull request, neither reads
	# them nor writes what cache-check, a trusted run after it, restores.
	cache-save)
		cat <<'EOF'
name: cache-save
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - uses: https://github.com/actions/cache@2f8e54208210a422b2efd51efaa6bd6d7ca8920f
        with: {path: c3, key: live-v3-1}
      - run: mkdir -p c c3 && echo saved-by-main > c/v.txt && echo v3 > c3/v.txt
      - uses: https://github.com/actions/cache/save@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-key-1}
EOF
		;;
	cache-restore)
		cat <<'EOF'
name: cache-restore
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - id: exact
        uses: https://github.com/actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-key-1}
      - run: test "${{ steps.exact.outputs.cache-hit }}" = true && test "$(cat c/v.txt)" = saved-by-main && rm -rf c
      - id: miss
        uses: https://github.com/actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-absent}
      - run: test "${{ steps.miss.outputs.cache-hit }}" != true && test ! -e c
      - id: prefix
        uses: https://github.com/actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-other, restore-keys: live-key-}
      - run: |
          test "${{ steps.prefix.outputs.cache-matched-key }}" = live-key-1
          test "${{ steps.prefix.outputs.cache-hit }}" != true
          test "$(cat c/v.txt)" = saved-by-main
      - id: v3
        uses: https://github.com/actions/cache@2f8e54208210a422b2efd51efaa6bd6d7ca8920f
        with: {path: c3, key: live-v3-1}
      - run: test "${{ steps.v3.outputs.cache-hit }}" = true && test "$(cat c3/v.txt)" = v3
EOF
		;;
	cache-pr)
		cat <<'EOF'
name: cache-pr
on: pull_request
jobs:
  j:
    runs-on: live
    steps:
      - id: base
        uses: https://github.com/actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-key-1, restore-keys: live-}
      - run: test "${{ steps.base.outputs.cache-hit }}" != true && test ! -e c
      - run: mkdir -p c && echo poison > c/v.txt
      - uses: https://github.com/actions/cache/save@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-fork-1}
      - run: rm -rf c
      - id: own
        uses: https://github.com/actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-fork-1}
      - run: test "${{ steps.own.outputs.cache-hit }}" = true && test "$(cat c/v.txt)" = poison
EOF
		;;
	cache-check)
		cat <<'EOF'
name: cache-check
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - id: fork
        uses: https://github.com/actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-fork-1, restore-keys: live-fork-}
      - run: test "${{ steps.fork.outputs.cache-hit }}" != true && test ! -e c
      - id: own
        uses: https://github.com/actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830
        with: {path: c, key: live-key-1}
      - run: test "$(cat c/v.txt)" = saved-by-main
EOF
		;;
	features)
		cat <<'EOF'
name: features
on: workflow_dispatch
jobs:
  j:
    runs-on: live
    steps:
      - uses: actions/checkout@v4
      - id: out
        run: |
          test -f README.md
          echo "x=1" >> "$GITHUB_OUTPUT"
          echo "::add-mask::sekrit"
          echo "sekrit is masked"
      - run: test "${{ steps.out.outputs.x }}" = 1
      - name: this one fails on purpose
        run: exit 3
EOF
		;;
	esac | sed "s|@URL@|$url|g; s|@PREFIX@|$prefix|g"
}
