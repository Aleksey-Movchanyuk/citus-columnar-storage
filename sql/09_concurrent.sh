#!/usr/bin/env bash
# Run against: ./00_start_citus.sh --limited 2g, after 09_wide_table.sql
#
# Fires N concurrent psql clients at one of the two wide-table variants,
# all running the identical unfiltered aggregate query at once, and times
# how long all of them take to finish. Standing in for several independent
# consumers of a shared big flat table hitting it on the same schedule,
# with no way to predict which columns any of them will filter on.
#
# Usage: ./09_concurrent.sh <table> <n>
#   ./09_concurrent.sh row_wide 15
#   ./09_concurrent.sh columnar_wide 15
#
# Observed results, 15 clients: see the header of 09_wide_table.sql.
set -euo pipefail

TABLE=$1
N=$2
CONTAINER=${CONTAINER:-citus_bench}

echo "=== $N concurrent clients against $TABLE, unfiltered aggregation ==="
start=$(date +%s.%N)
for i in $(seq 1 "$N"); do
  docker exec "$CONTAINER" psql -U postgres -c \
    "SELECT cat_01, cat_02, count(*), avg(feature_001), avg(feature_002) FROM $TABLE GROUP BY cat_01, cat_02;" \
    > "/tmp/concurrent_${TABLE}_${i}.out" 2>&1 &
done
wait
end=$(date +%s.%N)
echo "$TABLE / $N clients total wall time: $(echo "$end - $start" | bc) seconds"
echo "Per-client output in /tmp/concurrent_${TABLE}_*.out"
