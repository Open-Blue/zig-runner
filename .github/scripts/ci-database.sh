#!/usr/bin/env bash
# The tests' database: TimescaleDB, as deployments use, pinned by digest. It also does TLS with
# client certificates for pg.zig's TLS tests (pg-tls-fixture.sh: a private CA, users `pgecdsa` and
# `pgrsa` that only their certificates let in); plain connections as `postgres` work as before, and
# the files' directory reaches the tests as ZIG_TEST_PG_TLS_DIR (through GITHUB_ENV).
#
# Two ways to have it:
#
# - `start` and `wait` run it with Docker (analysis.yml's Stress): started in the background at the
#   job's start and waited for only once the tests are compiled (zig-test.sh, ZIG_TEST_WAIT_FOR_DB=1),
#   so pulling and starting it (about 25 s) overlaps the compile. Reachable on 127.0.0.1 only, with
#   the job's PGPORT, PGPASSWORD and PGDATABASE.
# - `tls` sets up TLS in a database that is already running as the job's service container (ci.yml's
#   Database tests, which run on the pre-prod pool, where a step has no Docker and a service takes
#   no files from the job: docs/native-backend.md, P6). Over SQL, as the superuser (PGUSER): the
#   server's files and init.sh are copied into the container and init.sh run there with
#   `COPY ... TO PROGRAM`, then the configuration reloaded. Then checked: TLS on, and `pgecdsa`
#   let in by its certificate. Needs psql and openssl in the job (the default job image's
#   postgresql-client; GitHub's image has both), and bash, base64 and tar in the database's image.
#
#   ci-database.sh start   pull and start it, in the background
#   ci-database.sh wait    wait until it accepts connections over TCP (up to 3 minutes)
#   ci-database.sh tls     turn TLS on in the running database at PGHOST:PGPORT
set -euo pipefail

name=zig-runner-ci-db
# The same image as ci.yml's Database tests service: change both together.
image=timescale/timescaledb:latest-pg17@sha256:b56a3f51991df1f79d0c1a0841cad5c5fa8058fdd6a3ee6886394a6d4c174538
log=${RUNNER_TEMP:-/tmp}/$name.log

case ${1:-} in
start)
	: "${PGPORT:?}" "${PGPASSWORD:?}" "${PGDATABASE:?}"
	tls=${RUNNER_TEMP:-/tmp}/pg-tls
	"$(dirname "$0")/pg-tls-fixture.sh" "$tls"
	echo "ZIG_TEST_PG_TLS_DIR=$tls" >>"${GITHUB_ENV:-/dev/null}"
	nohup docker run -d --name "$name" -p "127.0.0.1:$PGPORT:5432" \
		-e POSTGRES_PASSWORD="$PGPASSWORD" -e POSTGRES_DB="$PGDATABASE" \
		-v "$tls:/pg-tls:ro" -v "$tls/init.sh:/docker-entrypoint-initdb.d/zz-tls.sh:ro" "$image" >"$log" 2>&1 &
	echo "starting $image in the background"
	;;
wait)
	# Over TCP from inside the container: during its first start the image runs a temporary server
	# for its init scripts that listens on the socket only, and is not yet the database.
	for _ in $(seq 180); do
		if docker exec "$name" pg_isready -q -h 127.0.0.1 -U postgres 2>/dev/null; then exit 0; fi
		sleep 1
	done
	echo "the database did not come up within 3 minutes" >&2
	cat "$log" >&2 || true
	docker logs "$name" >&2 || true
	exit 1
	;;
tls)
	: "${PGHOST:?}" "${PGPORT:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${PGDATABASE:?}"
	# The service is healthy before the first step; this is for a database started some other way.
	for _ in $(seq 60); do
		if pg_isready -q; then break; fi
		sleep 1
	done
	tls=${RUNNER_TEMP:-/tmp}/pg-tls
	"$(dirname "$0")/pg-tls-fixture.sh" "$tls"
	# Only what the server needs: the clients' keys stay in the job.
	payload=$(tar -C "$tls" -czf - ca.pem server.pem server-key.pem init.sh | base64 -w0)
	datadir=$(psql -XAtqc 'SHOW data_directory')
	# In the container, as the server's own user: a directory of its own under /tmp, unpacked from
	# the base64 text COPY writes to the program's stdin, then init.sh with what the image's entrypoint
	# would have given it. A failure is the server's error here; the program's output is in the
	# service's log ("Stop containers").
	dir=/tmp/zig-runner-pg-tls
	unpack="rm -rf $dir && mkdir -p $dir && base64 -d | tar -xzf - -C $dir"
	init="PGDATA='$datadir' POSTGRES_DB='$PGDATABASE' PG_TLS_SRC=$dir bash $dir/init.sh"
	psql -X -q -v ON_ERROR_STOP=1 -v payload="$payload" -v unpack="$unpack" -v init="$init" <<'SQL'
COPY (SELECT :'payload') TO PROGRAM :'unpack';
COPY (SELECT 1) TO PROGRAM :'init';
SELECT pg_reload_conf() AS reloaded \gset
SQL
	# The reload is the postmaster's, after the call returns: a new connection sees it shortly.
	for _ in $(seq 50); do
		if [[ $(psql -XAtqd "sslmode=require" -c 'SHOW ssl' 2>/dev/null) == on ]]; then break; fi
		sleep 0.2
	done
	[[ $(psql -XAtqd "sslmode=require" -c 'SHOW ssl') == on ]] || {
		echo "ci-database.sh: the database's TLS is not on after the reload" >&2
		exit 1
	}
	# libpq takes a client key only when no one else may read it; the fixture's are 0644.
	key=$(mktemp)
	trap 'rm -f "$key"' EXIT
	install -m 600 "$tls/client-ecdsa-key.pem" "$key"
	who=$(psql -XAtq -c 'SELECT current_user' -d "user=pgecdsa sslmode=verify-full sslrootcert=$tls/ca.pem sslcert=$tls/client-ecdsa.pem sslkey=$key")
	[[ $who == pgecdsa ]] || {
		echo "ci-database.sh: pgecdsa's certificate did not let it in (got '$who')" >&2
		exit 1
	}
	echo "ZIG_TEST_PG_TLS_DIR=$tls" >>"${GITHUB_ENV:-/dev/null}"
	echo "the database at $PGHOST:$PGPORT requires TLS and client certificates for pgecdsa and pgrsa; its files are in $tls"
	;;
*)
	echo "usage: ci-database.sh start|wait|tls" >&2
	exit 2
	;;
esac
