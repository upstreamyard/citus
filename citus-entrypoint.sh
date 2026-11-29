#!/usr/bin/env bash
# upstreamyard Citus image: runs before the PostgreSQL image's docker-entrypoint.sh.
#  1. Writes a password file so Citus can log in to the other nodes with the
#     POSTGRES_USER password (scram-sha-256) instead of needing "trust" auth.
#  2. With CITUS_COORDINATOR_HOST set, starts citus-register-node in the background,
#     which adds this node to the coordinator as a worker once PostgreSQL is up.
set -Eeuo pipefail

log() { echo "citus-entrypoint: $*" >&2; }

# Only for the server; other commands (psql, bash, ...) run unchanged.
if [ "${1:-}" != "postgres" ]; then
	exec docker-entrypoint.sh "$@"
fi

# Same _FILE convention as the PostgreSQL image.
if [ -n "${POSTGRES_PASSWORD_FILE:-}" ] && [ -z "${POSTGRES_PASSWORD:-}" ]; then
	POSTGRES_PASSWORD="$(< "$POSTGRES_PASSWORD_FILE")"
fi

pgpass_escape() { local s=${1//\\/\\\\}; printf '%s' "${s//:/\\:}"; }

if [ -z "${PGPASSFILE:-}" ]; then
	export PGPASSFILE=/var/run/postgresql/.pgpass
	(
		umask 077
		: > "$PGPASSFILE"
		if [ -n "${POSTGRES_PASSWORD:-}" ]; then
			printf '*:*:*:%s:%s\n' "$(pgpass_escape "${POSTGRES_USER:-postgres}")" \
				"$(pgpass_escape "$POSTGRES_PASSWORD")" >> "$PGPASSFILE"
		fi
		# Extra lines for other roles that run distributed queries (hostname:port:database:username:password).
		if [ -n "${CITUS_PGPASS_FILE:-}" ]; then
			cat "$CITUS_PGPASS_FILE" >> "$PGPASSFILE"
			echo >> "$PGPASSFILE"
		fi
	)
fi

if [ -n "${CITUS_COORDINATOR_HOST:-}" ]; then
	# Double fork: the registration process is re-parented to tini (PID 1), never to
	# the postmaster, which docker-entrypoint.sh becomes via exec.
	( citus-register-node & )
	log "will register this node with coordinator ${CITUS_COORDINATOR_HOST} once PostgreSQL is up"
fi

exec docker-entrypoint.sh "$@"
