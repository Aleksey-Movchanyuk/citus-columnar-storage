#!/usr/bin/env bash
# Runs the wide-table benchmark on the VMs from 11_gcp_up.sh, from your laptop
# over IAP SSH:
#   1. single-node baseline on citus-w1 (09_wide_table.sql + 15 clients)
#   2. same data sharded over citus-w1 + citus-w2, coordinator on citus-coord
#      (10_distributed_wide.sql + 15 clients)
# Postgres runs in the citusdata/citus Docker image with default settings
# except jit (see JIT below), with no container memory limit.
#
# 10_distributed_wide.sql is run without its stripe_row_limit = 10000 line:
# that was an OOM workaround for 2GB laptop workers, and dropping it keeps the
# columnar layout identical to the single-node table (150,000-row stripes).
#
# Usage: PROJECT=<gcp-project-id> ./11_gcp_run.sh
#   SKIP_BASELINE=1  run only step 2;  NODES=baseline  run only step 1
# Logs: ../results/<date>_gcp-2-workers_.../
set -euo pipefail

PROJECT=${PROJECT:?set PROJECT to your GCP project id}
ZONE=${ZONE:-europe-west2-b}
IMAGE=citusdata/citus:14.2.0
CLIENTS=15
# JIT off by default: with JIT on, 1.6 of the 1.8 s single-node heap query
# was JIT compilation (the scan took 0.35 s), while the cheaper columnar plan
# never triggers JIT. That compares compilers, not storage. JIT=on to compare.
JIT=${JIT:-off}
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$HERE/../results/$(date +%F)_gcp-2-workers_jit-${JIT}_citus-14.2.0}
mkdir -p "$OUT"

on() {  # on <vm> <command>
  gcloud compute ssh "$1" --project "$PROJECT" --zone "$ZONE" \
    --tunnel-through-iap --quiet --command "$2"
}

start_pg() {  # fresh Postgres + Citus on <vm>
  # Container-Optimized OS drops inbound traffic except SSH in its own host
  # firewall; open 5432 for the private subnet only (GCP firewall does the same).
  on "$1" "sudo iptables -C INPUT -p tcp --dport 5432 -s 10.20.0.0/24 -j ACCEPT 2>/dev/null ||
      sudo iptables -A INPUT -p tcp --dport 5432 -s 10.20.0.0/24 -j ACCEPT
    sudo docker rm -f -v citus >/dev/null 2>&1 || true
    sudo docker run -d --name citus --network host --shm-size=2g \
      -e POSTGRES_HOST_AUTH_METHOD=trust $IMAGE >/dev/null
    until sudo docker logs citus 2>&1 | grep -q 'init process complete'; do sleep 2; done
    until sudo docker exec citus pg_isready -U postgres >/dev/null 2>&1; do sleep 1; done
    sudo docker exec citus psql -U postgres -v ON_ERROR_STOP=1 -c \
      'CREATE EXTENSION IF NOT EXISTS citus; CREATE EXTENSION IF NOT EXISTS citus_columnar;' >/dev/null
    sudo docker exec citus psql -U postgres -v ON_ERROR_STOP=1 -c \
      'ALTER SYSTEM SET jit = $JIT' -c 'SELECT pg_reload_conf()' >/dev/null"
}

psql_on() {  # psql_on <vm>  (SQL on stdin)
  gcloud compute ssh "$1" --project "$PROJECT" --zone "$ZONE" \
    --tunnel-through-iap --quiet \
    --command "sudo docker exec -i citus psql -U postgres -v ON_ERROR_STOP=1 -e"
}

concurrent() {  # concurrent <vm> <table>
  on "$1" "start=\$(date +%s.%N)
    for i in \$(seq 1 $CLIENTS); do
      sudo docker exec citus psql -U postgres -Atc \
        'SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM $2 GROUP BY col_281, col_282;' \
        > /tmp/c_\$i.out 2>&1 &
    done
    wait
    end=\$(date +%s.%N)
    ok=\$(grep -L -i error /tmp/c_*.out | wc -l)
    echo \"$2 / $CLIENTS clients: \$(awk \"BEGIN{printf \\\"%.2f\\\", \$end - \$start}\") s, \$ok of $CLIENTS succeeded\""
}

repeats() {  # repeats <vm> <table>...: 3x aggregate and 3x filter, psql timing
  local vm=$1; shift
  for t in "$@"; do
    on "$vm" "for r in 1 2 3; do
      sudo docker exec citus psql -U postgres -o /dev/null -c '\\timing on' \
        -c 'SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM $t GROUP BY col_281, col_282;' | grep Time | sed 's/^/$t aggregate: /'
      sudo docker exec citus psql -U postgres -o /dev/null -c '\\timing on' \
        -c 'SELECT id, col_001, col_002, col_003 FROM $t WHERE col_001 > 900;' | grep Time | sed 's/^/$t filter: /'
    done"
  done
}

VMS="citus-coord citus-w1 citus-w2"; [ "${NODES:-all}" = baseline ] && VMS=citus-w1
for vm in $VMS; do  # fresh VMs take a minute before IAP SSH works
  for try in $(seq 1 30); do on "$vm" true >/dev/null 2>&1 && break; sleep 10; done
done
for vm in $VMS; do
  on "$vm" "echo \$(hostname): \$(nproc) vCPU, \$(free -g | awk '/Mem/{print \$2}')GB RAM; df -h / /var | tail -n +2"
done | tee "$OUT/00_vms.log"

if [ -z "${SKIP_BASELINE:-}" ]; then
  echo "=== 1. single-node baseline on citus-w1 ==="
  start_pg citus-w1
  psql_on citus-w1 < "$HERE/09_wide_table.sql" 2>&1 | tee "$OUT/09_wide_table_single_node.log"
  { concurrent citus-w1 row_wide; concurrent citus-w1 columnar_wide; } | tee "$OUT/09_concurrent_single_node.log"
  # Plans, then every query 3 more times (the data stays cached in RAM).
  psql_on citus-w1 <<'SQL' 2>&1 | tee "$OUT/09_explain_single_node.log"
EXPLAIN (ANALYZE, BUFFERS) SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM row_wide GROUP BY col_281, col_282;
EXPLAIN (ANALYZE, BUFFERS) SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM columnar_wide GROUP BY col_281, col_282;
SQL
  repeats citus-w1 row_wide columnar_wide | tee "$OUT/09_repeats_single_node.log"
  { concurrent citus-w1 row_wide; concurrent citus-w1 columnar_wide; } | tee -a "$OUT/09_concurrent_single_node.log"
  on citus-w1 "sudo docker exec citus psql -U postgres -Atc 'SHOW jit;'" | tee -a "$OUT/09_explain_single_node.log"
fi
[ "${NODES:-all}" = baseline ] && { echo "Baseline done. Logs in $OUT."; exit 0; }

echo "=== 2. sharded: coordinator + 2 workers ==="
for vm in citus-w1 citus-w2 citus-coord; do start_pg "$vm"; done
psql_on citus-coord <<'SQL' 2>&1 | tee "$OUT/10_cluster.log"
SELECT citus_set_coordinator_host('citus-coord', 5432);
SELECT citus_add_node('citus-w1', 5432);
SELECT citus_add_node('citus-w2', 5432);
-- 15 clients x 16 shards per worker ran into the workers' max_connections
-- (100): "FATAL: sorry, too many clients already". Keep the coordinator's
-- pool to the workers below that.
ALTER SYSTEM SET citus.max_shared_pool_size = 80;
SELECT pg_reload_conf();
SELECT nodename, nodeport, noderole, shouldhaveshards FROM pg_dist_node ORDER BY nodeid;
SELECT 'PostgreSQL ' || current_setting('server_version') || ', ' || citus_version();
SQL
sed '/stripe_row_limit = 10000/d' "$HERE/10_distributed_wide.sql" \
  | psql_on citus-coord 2>&1 | tee "$OUT/10_distributed_wide.log"
repeats citus-coord row_wide_dist columnar_wide_dist | tee "$OUT/10_repeats_sharded.log"
{ for r in 1 2; do concurrent citus-coord row_wide_dist; concurrent citus-coord columnar_wide_dist; done; } \
  | tee "$OUT/10_concurrent_sharded.log"
on citus-coord "sudo docker exec citus psql -U postgres -At -c 'SHOW jit' -c 'SHOW citus.max_shared_pool_size'" | tee -a "$OUT/10_cluster.log"

echo "Done. Logs in $OUT. Delete the VMs with 11_gcp_down.sh."
