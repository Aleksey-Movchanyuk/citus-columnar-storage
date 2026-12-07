#!/usr/bin/env bash
# Spins up the disposable Postgres + Citus container the other scripts in
# this folder run against.
#
# Image: citusdata/citus:14.2.0 = Citus 14.2.0 on PostgreSQL 18.4, the newest
# image on Docker Hub as of 2026-12-03. Citus 14.3.0 is released on GitHub,
# but no Docker image for it has been published yet. When one appears, change
# IMAGE below.
#
# NOTE: the "Observed results" in the other files' headers were measured on
# the previous image, citusdata/citus:12.1 (Citus 12.1 / PostgreSQL 16.6).
# Re-run the benchmarks on this image and update those headers, the charts
# (charts/generate_charts.R) and article.md together.
#
# Usage:
#   ./00_start_citus.sh              # unconstrained container
#   ./00_start_citus.sh --limited    # 1.5GB memory limit, used for the
#                                     # bloat/join benchmarks so the dataset
#                                     # doesn't just sit comfortably in cache
#                                     # the whole time.
#   ./00_start_citus.sh --limited 2g # same, custom size (the wide-table and
#                                     # concurrency benchmarks used 2g).
set -euo pipefail

IMAGE=citusdata/citus:14.2.0
NAME=citus_bench
MEM_FLAG=()
if [[ "${1:-}" == "--limited" ]]; then
  MEM_FLAG=(--memory="${2:-1.5g}")
fi

docker rm -f -v "$NAME" >/dev/null 2>&1 || true   # -v: also drop its anonymous data volume
# Port bound to localhost only: this is a throwaway local benchmark container
# with a throwaway password, it must not be reachable from the network.
docker run -d --name "$NAME" ${MEM_FLAG[@]+"${MEM_FLAG[@]}"} \
  -e POSTGRES_PASSWORD=citus -p 127.0.0.1:15432:5432 "$IMAGE" >/dev/null

# The image's entrypoint first starts a temporary server to run its init
# scripts (which create the citus extension), then restarts. pg_isready
# already succeeds against that temporary server, so wait for the init to
# finish instead, otherwise our commands race the restart.
until docker logs "$NAME" 2>&1 | grep -q "PostgreSQL init process complete"; do sleep 1; done
until docker exec "$NAME" pg_isready -U postgres >/dev/null 2>&1; do sleep 1; done

# Since Citus 13.2, CREATE EXTENSION citus no longer creates citus_columnar
# automatically (#8081), so columnar tables need it created explicitly.
docker exec "$NAME" psql -U postgres -v ON_ERROR_STOP=1 -c \
  "CREATE EXTENSION IF NOT EXISTS citus; CREATE EXTENSION IF NOT EXISTS citus_columnar;" >/dev/null

# Print the exact versions, so they can be quoted in the article.
docker exec "$NAME" psql -U postgres -Atc \
  "SELECT 'PostgreSQL ' || current_setting('server_version') || ', ' || citus_version();"
echo "Citus is up: docker exec -it $NAME psql -U postgres"
