# AGENTS.md

Instructions for AI agents and coding assistants working with this repository or deploying the Citus image it publishes.

## Image facts

| Key | Value |
|---|---|
| Image | `upstreamyard/citus` (Docker Hub), `ghcr.io/upstreamyard/citus` |
| Tags | `<citus>` (newest supported PostgreSQL), `<citus>-pg<major>`, `<citus>-pg<major>.<minor>`, `<citus minor>`, `<citus major>`, `latest`. E.g. `14.3.0`, `14.3-pg17`, `12-pg15`, `14.3.0-pg18.7` |
| Lines | Citus 14.3 on PostgreSQL 16/17/18, 13.5 on 16/17 (not 15: Citus issue #8976), 12.1 on 15/16 |
| Platforms | `linux/amd64`, `linux/arm64` |
| Port | `5432` |
| Probe | `exec: [healthcheck]` (`pg_isready` over TCP) for startup, readiness and liveness |
| Data | PostgreSQL 18: mount `/var/lib/postgresql`. PostgreSQL 15–17: mount `/var/lib/postgresql/data` |
| User | non-root, UID/GID `10001` (not 999 as in the official PostgreSQL and Citus images) |
| Entrypoint | `tini -- citus-entrypoint.sh`, then the PostgreSQL image's `docker-entrypoint.sh`; command `postgres` |
| Required | `POSTGRES_PASSWORD` (or `POSTGRES_PASSWORD_FILE`), identical on every node |
| Defaults for new data dirs | `shared_preload_libraries = 'citus'`, `wal_level = logical`; extension `citus` created in `POSTGRES_DB` |
| Extensions | citus, hll, topn, vector (pgvector), pg_cron (needs preloading) |
| Citus project | https://github.com/citusdata/citus (AGPL-3.0) |

## Deploying the image

Rules that avoid the common failures:

- **Same credentials everywhere:** `POSTGRES_USER`, `POSTGRES_PASSWORD` and `POSTGRES_DB` must be identical on the coordinator and all workers. Never use `POSTGRES_HOST_AUTH_METHOD=trust`; the container writes a password file so nodes log in to each other with scram-sha-256 over TLS.
- **Workers:** set `CITUS_COORDINATOR_HOST` to the coordinator's host name. The worker registers itself (`citus_add_node`) after start and on every restart. Don't set it on the coordinator.
- **Stable worker names:** the registered name is `CITUS_NODE_HOST`, default `hostname -f`. Use fixed `hostname:` entries in Compose and a StatefulSet with a headless Service in Kubernetes. Never `docker compose up --scale` workers: container IDs change on recreate.
- **Kubernetes:** set `enableServiceLinks: false` (a Service named `citus-coordinator` would set `CITUS_COORDINATOR_PORT=tcp://…`; the image ignores non-numeric values). Mount `emptyDir` at `/var/run/postgresql` and `/tmp` with `readOnlyRootFilesystem: true`. Use `fsGroup: 10001`.
- **Application roles:** Citus connects to other nodes as the querying role. Create roles on the coordinator, and give every node a password file for them via `CITUS_PGPASS_FILE` (lines `*:*:*:role:password`). Without it: `fe_sendauth: no password supplied`. `pg_dist_authinfo` is not propagated to workers.
- **Scaling out:** add a worker, then `SELECT citus_rebalance_start();` on the coordinator.
- **Scaling in:** `SELECT citus_drain_node(host, 5432); CALL citus_cleanup_orphaned_resources(); SELECT citus_remove_node(host, 5432);`, then stop the worker and delete its volume or PVC. Reusing an old worker volume breaks later shard moves.
- **Other settings:** pass `postgres -c name=value`; keep `citus` first in `shared_preload_libraries` (e.g. `citus,pg_cron`).
- **Data from other images** (official `citusdata/citus`): `chown -R 10001:10001` the volume, run `ALTER EXTENSION citus UPDATE;` on every node, and `ALTER SYSTEM SET wal_level = logical;` plus restart for online shard moves.
- **No per-node failover:** each node is a single PostgreSQL server. Don't describe this setup as highly available.
- **Pin the PostgreSQL major** in tags (`14.3-pg18`); a major upgrade needs `pg_upgrade`.

Ready-to-use manifests:

- Docker Compose: [`docker-compose.yml`](docker-compose.yml) (coordinator + two workers)
- Kubernetes: [`examples/kubernetes/citus.yaml`](examples/kubernetes/citus.yaml) (Services, coordinator and worker StatefulSets)

Verify a deployment on the coordinator:

```sql
SELECT * FROM citus_get_active_worker_nodes();
SELECT citus_version();
```

## Working on this repository

Layout:

- `Dockerfile`: builds Citus (checked out into `./upstream/`, git-ignored) and TopN on `postgres:<major>-trixie`
- `citus-entrypoint.sh`: password file, starts `citus-register-node` in the background (double fork, so tini reaps it)
- `citus-register-node`: worker self-registration
- `healthcheck`: probe script
- `initdb/`: SQL run when a data directory is created
- `scripts/smoke-test.sh`: cluster test run by CI before publishing
- `.github/workflows/build.yml`: resolves Citus lines × PostgreSQL majors (`CITUS_LINES`, `PG_MIN_MAJOR`, `EXCLUDE` for pairs that don't build), skips images already published on the current base digest, builds, smoke-tests, pushes, signs

Build and test locally:

```bash
git clone --depth 1 --branch v14.3.0 https://github.com/citusdata/citus.git upstream
docker build -t citus:dev --build-arg PG_MAJOR=18 --build-arg CITUS_VERSION=14.3.0 .
scripts/smoke-test.sh citus:dev
```

If Docker Hub rate-limits the base image, add `--build-arg BASE_IMAGE=public.ecr.aws/docker/library/postgres:18-trixie` (the same official image).

Rules:

- Never push to `main`. Create a branch and open a pull request into `main`.
- Do not modify the Citus source code. Fix packaging problems in the `Dockerfile` or scripts, and report Citus bugs at https://github.com/citusdata/citus/issues.
- Keep the image non-root with UID `10001`, and keep `HEALTHCHECK`, tini and the OCI labels.
- When Citus drops or adds a release line, update `CITUS_LINES` in the workflow and the tag tables in `README.md`, this file and `llms.txt`.
- The workflow must pass `actionlint` (`docker run --rm -v "$PWD":/repo -w /repo rhysd/actionlint:latest`).
- `README.md` is also the Docker Hub description, so keep it under 25,000 characters.
