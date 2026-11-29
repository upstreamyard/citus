# syntax=docker/dockerfile:1.7
# Container image for Citus (https://github.com/citusdata/citus), distributed PostgreSQL.
# Maintained by upstreamyard. Builds the Citus source code, checked out into ./upstream at
# the release tag selected by CI, on top of the official PostgreSQL image (Debian trixie).

# CI passes the PostgreSQL major version and the base image pinned by digest.
ARG PG_MAJOR=18
ARG BASE_IMAGE=postgres:${PG_MAJOR}-trixie

# -----------------------------
# Build: Citus and TopN from source
# -----------------------------
FROM ${BASE_IMAGE} AS build

ARG PG_MAJOR
# TopN (AGPL-3.0), the second Citus extension the official Citus image ships.
# It is not in the PostgreSQL apt repository, so it is built from its release tag.
ARG TOPN_VERSION=2.7.1
ARG TOPN_SHA256=68b3badfa68419ae5329839b9bade31bb0dc77751bfdb9f06da1e2cc0860a17f

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        "postgresql-server-dev-${PG_MAJOR}" \
        libcurl4-openssl-dev \
        libicu-dev \
        libkrb5-dev \
        liblz4-dev \
        libssl-dev \
        libzstd-dev \
    && rm -rf /var/lib/apt/lists/*

COPY upstream/ /src/citus/
WORKDIR /src/citus
# Built with libcurl, Citus's default: --without-libcurl doesn't compile against
# PostgreSQL 18, whose pg_config.h defines HAVE_LIBCURL itself. Anonymous statistics
# collection stays off: it needs ENABLE_CITUS_STATISTICS_COLLECTION, which isn't set here.
# with_llvm=no: no JIT bitcode, so clang/LLVM aren't needed.
# A git checkout can make configure.ac look newer than configure; use the released script.
RUN touch configure \
    && ./configure --with-security-flags \
    && make -j"$(nproc)" with_llvm=no \
    && make install with_llvm=no DESTDIR=/out \
    && install -D -m 644 LICENSE /out/licenses/citus/LICENSE \
    && if [ -f NOTICE ]; then install -m 644 NOTICE /out/licenses/citus/NOTICE; fi

ADD --checksum=sha256:${TOPN_SHA256} \
    https://github.com/citusdata/postgresql-topn/archive/refs/tags/v${TOPN_VERSION}.tar.gz /src/topn.tar.gz
RUN mkdir /src/topn && tar -xzf /src/topn.tar.gz -C /src/topn --strip-components=1 \
    && make -C /src/topn with_llvm=no \
    && make -C /src/topn install with_llvm=no DESTDIR=/out \
    && install -D -m 644 /src/topn/LICENSE /out/licenses/topn/LICENSE

# -----------------------------
# Runtime
# -----------------------------
FROM ${BASE_IMAGE} AS final

ARG PG_MAJOR
ARG CITUS_VERSION=unknown

# tini as PID 1; hll, pgvector and pg_cron from the PostgreSQL apt repository the base
# image already uses. The postgres user moves from UID/GID 999 to 10001.
RUN apt-get update && apt-get install -y --no-install-recommends \
        tini \
        libcurl4t64 \
        "postgresql-${PG_MAJOR}-hll" \
        "postgresql-${PG_MAJOR}-pgvector" \
        "postgresql-${PG_MAJOR}-cron" \
    && rm -rf /var/lib/apt/lists/* \
    && groupmod -g 10001 postgres \
    && usermod -u 10001 -g 10001 postgres \
    && chown -R postgres:postgres /var/lib/postgresql /var/run/postgresql

COPY --from=build /out/ /

# Defaults for new data directories (postgresql.conf is seeded from this file only then):
# Citus must be the first library in shared_preload_libraries, and online shard moves
# (rebalancing, draining a node) use logical replication, which needs wal_level=logical.
RUN printf "shared_preload_libraries = 'citus'\nwal_level = logical\n" \
        >> "/usr/share/postgresql/${PG_MAJOR}/postgresql.conf.sample" \
    && mkdir -p /docker-entrypoint-initdb.d

COPY initdb/ /docker-entrypoint-initdb.d/
COPY citus-entrypoint.sh citus-register-node healthcheck /usr/local/bin/

LABEL org.opencontainers.image.title="citus" \
      org.opencontainers.image.description="Citus distributed PostgreSQL ${CITUS_VERSION} on PostgreSQL ${PG_MAJOR}: multi-arch, non-root, password auth between nodes, signed. Community image by upstreamyard, not an official Citus image." \
      org.opencontainers.image.version="${CITUS_VERSION}" \
      org.opencontainers.image.licenses="AGPL-3.0-only AND PostgreSQL" \
      org.opencontainers.image.vendor="upstreamyard" \
      org.opencontainers.image.url="https://github.com/upstreamyard/citus" \
      org.opencontainers.image.documentation="https://github.com/upstreamyard/citus#readme"

EXPOSE 5432

HEALTHCHECK --interval=10s --timeout=5s --start-period=60s --retries=3 CMD ["healthcheck"]

USER 10001:10001

# The PostgreSQL base image sets STOPSIGNAL SIGINT (fast shutdown); tini passes it on.
ENTRYPOINT ["/usr/bin/tini", "--", "citus-entrypoint.sh"]
CMD ["postgres"]
