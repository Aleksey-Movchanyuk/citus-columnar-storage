-- Run against: ./10_start_citus_cluster.sh (coordinator + 2 workers)
--
-- The same 300-column, 2M-row table as 09_wide_table.sql (id, created_at,
-- col_001..col_280 double precision, col_281..col_298 text), but sharded
-- with Citus across two worker nodes, in two variants:
--   row_wide_dist       distributed heap table
--   columnar_wide_dist  distributed columnar table (every shard is columnar)
-- Distribution column: id. Default 32 shards, 16 per worker.
--
-- Run from the coordinator. Compare with the single-node results in the
-- header of 09_wide_table.sql.
--
-- Observed results on separate servers (GCP, 2026-12-08, via 11_gcp_run.sh,
-- jit = off, citus.max_shared_pool_size = 80, without the stripe_row_limit line;
-- coordinator e2-standard-4, workers n2-standard-8 = 8 vCPU / 32GB each; the
-- single-node baseline ran on the same n2-standard-8 VM type; medians of 4 runs,
-- 2 for 15 clients; logs in results/2026-12-08_gcp-2-workers_jit-off_citus-14.2.0/):
--
--                               single node        sharded, 2 workers
--                               heap   columnar    heap    columnar
--   aggregate, 4 of 300 cols    1.21s  0.77s       0.55s   0.18s
--   4 cols + filter (~200k      0.98s  0.39s       0.52s   0.50s
--     rows sent to the client)
--   15 concurrent clients       14.1s  3.1s        8.1s    2.5s
--
--   Columnar scans have no parallel workers, so one server used 1 of its 8
--   cores; 32 shards let it use all 16 worker cores. Many rows returned: no
--   gain, every row goes through the coordinator. 15 clients x 16 shards per
--   worker hit the workers' max_connections (100) until max_shared_pool_size
--   was lowered to 80. With JIT on (the default), 1.6s of the 1.8s single-node
--   heap aggregate was JIT compilation; that run is kept in
--   results/2026-12-08_gcp-2-workers_jit-on_citus-14.2.0/.
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, 2026-12-08, all three
-- containers on ONE laptop: same 12 CPU cores, same SSD, Docker VM with 8GB;
-- raw logs in results/2026-12-08_sharded-2-workers_citus-14.2.0_pg-18.4/):
--   size: row_wide_dist 5219MB / columnar_wide_dist 4129MB, 16 shards per worker
--   load: 7m57s for both tables (single node: ~5 min)
--
--                               single node        sharded, 2 workers
--                               heap   columnar    heap    columnar
--   aggregate, 4 of 300 cols    7.34s  1.62s       10.47s  1.28s
--   4 cols + filter (~200k      6.41s  0.78s       14.17s  2.78s
--     rows sent to the client)
--   15 concurrent clients       39.8s  5.61s       48.0s   13.8s
--
--   On one machine sharding adds no hardware: the shards share the same
--   cores and disk. Only the CPU-bound columnar aggregate got faster (more
--   cores decompressing in parallel). Heap scans (I/O bound) and anything
--   returning many rows (extra worker -> coordinator hop) got slower.
--   Gains from scale-out need separate machines.
--
--   Two OOM kills on the first attempts (2GB workers, 16 shards each), both
--   fixed below: columnar.stripe_row_limit for the load, and ANALYZE one
--   shard per worker at a time. Logs: *_attempt1_oom.log, *_attempt2_*.log.

\timing on

SHOW citus.shard_count;

DO $$
DECLARE
  col_defs text := '';
  select_exprs text := '';
  i int;
BEGIN
  FOR i IN 1..280 LOOP
    col_defs := col_defs || format('col_%s double precision, ', lpad(i::text, 3, '0'));
    select_exprs := select_exprs || '(random()*1000)::double precision, ';
  END LOOP;
  FOR i IN 1..18 LOOP
    col_defs := col_defs || format('col_%s text, ', lpad((280 + i)::text, 3, '0'));
    select_exprs := select_exprs || E'(ARRAY[\'A\',\'B\',\'C\',\'D\',\'E\'])[1+floor(random()*5)::int], ';
  END LOOP;
  col_defs := left(col_defs, length(col_defs) - 2);
  select_exprs := left(select_exprs, length(select_exprs) - 2);

  EXECUTE format('CREATE TABLE row_wide_dist (id bigint, created_at timestamp, %s)', col_defs);
  EXECUTE format('CREATE TABLE columnar_wide_dist (id bigint, created_at timestamp, %s) USING columnar', col_defs);
END $$;

SELECT create_distributed_table('row_wide_dist', 'id');
SELECT create_distributed_table('columnar_wide_dist', 'id');

-- A columnar shard keeps incoming rows in memory until a full stripe
-- (default 150,000 rows) is collected or the transaction commits. With 16
-- shards per 2GB worker and the whole load in one transaction, that ran a
-- worker out of memory (OOM-killed) on the first attempt. A 10,000-row
-- stripe (one chunk group) makes every shard flush every 10,000 rows.
-- Compression is per 10,000-row chunk either way, so it is unaffected.
ALTER TABLE columnar_wide_dist SET (columnar.stripe_row_limit = 10000);

-- Same load pattern as 09: 30 days, 66,667 rows per day, in order.
DO $$
DECLARE
  select_exprs text := '';
  i int;
BEGIN
  FOR i IN 1..280 LOOP
    select_exprs := select_exprs || '(random()*1000)::double precision, ';
  END LOOP;
  FOR i IN 1..18 LOOP
    select_exprs := select_exprs || E'(ARRAY[\'A\',\'B\',\'C\',\'D\',\'E\'])[1+floor(random()*5)::int], ';
  END LOOP;
  select_exprs := left(select_exprs, length(select_exprs) - 2);

  FOR i IN 0..29 LOOP
    DECLARE
      d date := date '2024-06-01' + i;
      start_id bigint := i::bigint * 66667 + 1;
      end_id bigint := (i + 1)::bigint * 66667;
    BEGIN
      EXECUTE format(
        'INSERT INTO row_wide_dist SELECT g, %L::timestamp + (random() * interval ''1 day''), %s FROM generate_series(%L::bigint, %L::bigint) g',
        d, select_exprs, start_id, end_id);
      EXECUTE format(
        'INSERT INTO columnar_wide_dist SELECT g, %L::timestamp + (random() * interval ''1 day''), %s FROM generate_series(%L::bigint, %L::bigint) g',
        d, select_exprs, start_id, end_id);
    END;
  END LOOP;
END $$;

VACUUM ANALYZE row_wide_dist;
-- ANALYZE on all 16 columnar shards of a worker at once, each sampling all
-- 300 columns, OOM-killed a 2GB worker on the first try. One shard per worker
-- at a time is enough. (A columnar table needs no VACUUM: append-only.)
SET citus.max_adaptive_executor_pool_size = 1;
ANALYZE columnar_wide_dist;
RESET citus.max_adaptive_executor_pool_size;

-- Size across all shards, and how the shards are spread over the workers.
SELECT 'row_wide_dist' t, pg_size_pretty(citus_total_relation_size('row_wide_dist'))
UNION ALL
SELECT 'columnar_wide_dist', pg_size_pretty(citus_total_relation_size('columnar_wide_dist'));

SELECT table_name::text, nodename, count(*) AS shards, pg_size_pretty(sum(shard_size)) AS size
FROM citus_shards GROUP BY 1, 2 ORDER BY 1, 2;

-- Benchmark 1: unfiltered aggregate, touching 4 of 300 columns.
SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM row_wide_dist GROUP BY col_281, col_282;
SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM columnar_wide_dist GROUP BY col_281, col_282;

-- Benchmark 2: 4 columns + filter.
SELECT id, col_001, col_002, col_003 FROM row_wide_dist WHERE col_001 > 900;
SELECT id, col_001, col_002, col_003 FROM columnar_wide_dist WHERE col_001 > 900;

-- Plans (summary only: one task per shard).
EXPLAIN (ANALYZE, BUFFERS) SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM row_wide_dist GROUP BY col_281, col_282;
EXPLAIN (ANALYZE, BUFFERS) SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM columnar_wide_dist GROUP BY col_281, col_282;
