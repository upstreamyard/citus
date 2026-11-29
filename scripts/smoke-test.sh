#!/usr/bin/env bash
# Smoke test for an upstreamyard Citus image, run by CI before anything is published.
#   scripts/smoke-test.sh <image>
# Starts a coordinator and two self-registering workers with password auth only, then
# checks distributed and reference tables, queries from a worker, the bundled
# extensions, TLS between nodes, a second role via CITUS_PGPASS_FILE, an online
# rebalance onto a third worker under writes, and a clean shutdown.
set -Eeuo pipefail

image=${1:?usage: smoke-test.sh <image>}
net=citus-smoke-$$
password='p@ss:w\ord'   # ':' and '\' must be escaped in the password file
work=$(mktemp -d)

cleanup() {
	docker rm -f -v coordinator worker-1 worker-2 worker-3 >/dev/null 2>&1 || true
	docker network rm "$net" >/dev/null 2>&1 || true
	rm -rf "$work"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; for c in coordinator worker-1 worker-2 worker-3; do echo "--- $c" >&2; docker logs "$c" 2>&1 | tail -20 >&2 || true; done; exit 1; }
ok() { echo "ok: $*"; }
sql() { docker exec -i coordinator psql -X -U postgres -At -v ON_ERROR_STOP=1 "$@"; }

printf '*:*:*:app:app-pw\n' > "$work/pgpass"
chmod 644 "$work/pgpass"

docker network create "$net" >/dev/null
start_node() {
	local name=$1; shift
	docker run -d --name "$name" --hostname "$name" --network "$net" \
		-e POSTGRES_PASSWORD="$password" \
		-e CITUS_PGPASS_FILE=/run/secrets/pgpass -v "$work/pgpass:/run/secrets/pgpass:ro" \
		"$@" "$image" >/dev/null
}
wait_healthy() {
	for _ in $(seq 1 60); do
		[ "$(docker inspect -f '{{.State.Health.Status}}' "$1")" = healthy ] && return 0
		sleep 2
	done
	fail "$1 not healthy"
}
wait_nodes() {
	for _ in $(seq 1 60); do
		[ "$(sql -c "SELECT count(*) FROM pg_dist_node WHERE groupid > 0" 2>/dev/null)" = "$1" ] && return 0
		sleep 2
	done
	fail "expected $1 registered workers, got: $(sql -c 'SELECT nodename FROM pg_dist_node' 2>&1)"
}

start_node coordinator
start_node worker-1 -e CITUS_COORDINATOR_HOST=coordinator
start_node worker-2 -e CITUS_COORDINATOR_HOST=coordinator
for c in coordinator worker-1 worker-2; do wait_healthy "$c"; done
ok "three nodes healthy"
wait_nodes 2
ok "workers registered themselves: $(sql -c "SELECT string_agg(nodename, ',' ORDER BY nodename) FROM pg_dist_node")"

[ "$(docker exec coordinator id -u)" = 10001 ] || fail "not running as UID 10001"
[ "$(sql -c 'SHOW citus.enable_statistics_collection')" = off ] || fail "statistics collection is on"
[ "$(sql -c 'SHOW wal_level')" = logical ] || fail "wal_level is not logical"
ok "UID 10001, statistics collection off, wal_level logical, $(sql -c 'SELECT citus_version()' | cut -d' ' -f1-2)"

sql >/dev/null <<'SQL'
CREATE TABLE events (tenant_id int, id bigserial, payload jsonb, PRIMARY KEY (tenant_id, id));
SELECT create_distributed_table('events', 'tenant_id');
CREATE TABLE plans (id int PRIMARY KEY, name text);
SELECT create_reference_table('plans');
INSERT INTO plans VALUES (1, 'free'), (2, 'pro');
INSERT INTO events (tenant_id, payload) SELECT i % 50, jsonb_build_object('n', i) FROM generate_series(1, 10000) i;
CREATE EXTENSION hll;
CREATE EXTENSION topn;
CREATE EXTENSION vector;
CREATE ROLE app LOGIN PASSWORD 'app-pw';
GRANT SELECT, INSERT ON events, plans TO app;
GRANT USAGE ON SEQUENCE events_id_seq TO app;
SQL
[ "$(sql -c 'SELECT count(*) FROM events')" = 10000 ] || fail "row count on coordinator"
[ "$(sql -c "SELECT count(DISTINCT nodename) FROM citus_shards WHERE table_name = 'events'::regclass")" = 2 ] \
	|| fail "shards not spread over both workers"
ok "distributed table on both workers, reference table"

[ "$(docker exec worker-1 psql -X -U postgres -At -c 'SELECT count(*) FROM events JOIN plans ON plans.id = 1')" = 10000 ] \
	|| fail "query from worker-1"
[ "$(docker exec worker-2 psql -X -U postgres -At -c "SELECT count(*) FROM pg_extension WHERE extname IN ('hll','topn','vector')")" = 3 ] \
	|| fail "extensions not propagated to worker-2"
ok "query from a worker, hll/topn/vector propagated"

ssl=$(docker exec worker-1 psql -X -U postgres -At -c \
	"SELECT bool_and(s.ssl) FROM pg_stat_ssl s JOIN pg_stat_activity a USING (pid) WHERE a.client_addr IS NOT NULL")
[ "$ssl" = t ] || fail "connections between nodes not encrypted ($ssl)"
ok "TLS between nodes"

for c in coordinator worker-1; do
	[ "$(docker exec -e PGPASSWORD=app-pw "$c" psql -X -h 127.0.0.1 -U app -d postgres -At \
		-c "INSERT INTO events (tenant_id) VALUES (7)" -c 'SELECT count(*) > 0 FROM events')" = $'INSERT 0 1\nt' ] \
		|| fail "role app via $c"
done
ok "second role via CITUS_PGPASS_FILE, from coordinator and worker"

start_node worker-3 -e CITUS_COORDINATOR_HOST=coordinator
wait_healthy worker-3
wait_nodes 3
docker exec -e PGPASSWORD=app-pw coordinator bash -c \
	'for i in $(seq 1 200); do psql -X -h 127.0.0.1 -U app -d postgres -Atqc "INSERT INTO events (tenant_id) VALUES ($((i % 50)))" || exit 1; done' &
writer=$!
# Citus refuses shard moves that leave less than 10% of the disk free and retries
# forever. Test hosts with fuller disks than that would hang, so the check is off here.
sql -c 'ALTER SYSTEM SET citus.desired_percent_disk_available_after_move = 0' -c 'SELECT pg_reload_conf()' >/dev/null
timeout 300 docker exec coordinator psql -X -U postgres -At -v ON_ERROR_STOP=1 \
	-c 'SELECT citus_rebalance_start()' -c 'SELECT citus_rebalance_wait()' >/dev/null 2>&1 \
	|| fail "rebalance failed or took longer than 300 s: $(sql -c 'SELECT details FROM citus_rebalance_status()' 2>&1)"
wait "$writer" || fail "writes failed during rebalance"
[ "$(sql -c "SELECT count(DISTINCT nodename) FROM citus_shards WHERE table_name = 'events'::regclass")" = 3 ] \
	|| fail "rebalance did not move shards to worker-3"
[ "$(sql -c 'SELECT count(*) FROM events')" = 10202 ] || fail "row count after rebalance: $(sql -c 'SELECT count(*) FROM events')"
ok "online rebalance onto worker-3, 200 concurrent inserts, no rows lost"

docker restart worker-1 >/dev/null
wait_healthy worker-1
[ "$(sql -c "SELECT count(*) FROM pg_dist_node WHERE nodename = 'worker-1'")" = 1 ] || fail "worker-1 registered twice"
ok "restart keeps the node registration"

start=$(date +%s)
docker stop coordinator >/dev/null
code=$(docker inspect -f '{{.State.ExitCode}}' coordinator)
[ "$code" = 0 ] || fail "coordinator exit code $code on stop"
[ $(( $(date +%s) - start )) -lt 10 ] || fail "stop took longer than 10 s"
ok "clean shutdown (exit 0, $(( $(date +%s) - start )) s)"

echo "All smoke tests passed for $image"
