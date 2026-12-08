#!/usr/bin/env bash
# Spins up a disposable 3-node Citus cluster for the sharding benchmark
# (10_distributed_wide.sql): one coordinator and two workers.
#
#   citus_coord  coordinator, holds no shards, 1GB memory,
#                reachable from the host on 127.0.0.1:15433 only
#   citus_w1     worker, 2GB memory, private network only
#   citus_w2     worker, 2GB memory, private network only
#
# Each worker gets the same 2GB as the single-node benchmark (09_*), so a
# sharded table has 2x the memory and all the CPU cores the shards can use.
# That is the point of scaling out, but keep it in mind when comparing.
#
# The nodes talk to each other over a private Docker network with trust
# auth, which is fine for a throwaway local benchmark and nothing else:
# only the coordinator port is published, and only on localhost.
set -euo pipefail

IMAGE=citusdata/citus:14.2.0
NET=citus_net
WORKER_MEM=${WORKER_MEM:-2g}

for c in citus_coord citus_w1 citus_w2; do docker rm -f -v "$c" >/dev/null 2>&1 || true; done
docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null

docker run -d --name citus_w1 --network "$NET" --memory="$WORKER_MEM" \
  -e POSTGRES_HOST_AUTH_METHOD=trust "$IMAGE" >/dev/null
docker run -d --name citus_w2 --network "$NET" --memory="$WORKER_MEM" \
  -e POSTGRES_HOST_AUTH_METHOD=trust "$IMAGE" >/dev/null
docker run -d --name citus_coord --network "$NET" --memory=1g \
  -e POSTGRES_HOST_AUTH_METHOD=trust -p 127.0.0.1:15433:5432 "$IMAGE" >/dev/null

for c in citus_coord citus_w1 citus_w2; do
  until docker logs "$c" 2>&1 | grep -q "PostgreSQL init process complete"; do sleep 1; done
  until docker exec "$c" pg_isready -U postgres >/dev/null 2>&1; do sleep 1; done
  docker exec "$c" psql -U postgres -v ON_ERROR_STOP=1 -c \
    "CREATE EXTENSION IF NOT EXISTS citus; CREATE EXTENSION IF NOT EXISTS citus_columnar;" >/dev/null
done

docker exec -i citus_coord psql -U postgres -v ON_ERROR_STOP=1 -q <<'SQL'
SELECT citus_set_coordinator_host('citus_coord', 5432);
SELECT citus_add_node('citus_w1', 5432);
SELECT citus_add_node('citus_w2', 5432);
SQL

docker exec citus_coord psql -U postgres -c \
  "SELECT nodename, nodeport, noderole, shouldhaveshards FROM pg_dist_node ORDER BY nodeid;"
docker exec citus_coord psql -U postgres -Atc \
  "SELECT 'PostgreSQL ' || current_setting('server_version') || ', ' || citus_version();"
echo "Cluster is up: docker exec -it citus_coord psql -U postgres"
