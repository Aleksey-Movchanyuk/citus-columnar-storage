-- Run against: ./00_start_citus.sh --limited 2g
--
-- The article's central benchmark: a genuinely wide "big flat table", the
-- shape that shows up in One Big Table (OBT) analytics modeling and ML
-- training tables. 300 columns (id, created_at, col_001..col_280 continuous
-- double precision, col_281..col_298 low-cardinality text), 2 million rows, loaded in chronological
-- day order across 30 days, in two storage configs: heap and columnar.
-- (An earlier version also had a 30-day range-partitioned heap variant,
-- row_wide_partitioned; it was dropped from the article on 2026-12-07.
-- That version is in archive/09_wide_table_with_partitioned.sql.)
--
-- The article uses the GCP run of this script (n2-standard-8, 32GB RAM, the
-- table fits in memory, jit = off): heap / columnar aggregate 1.21 / 0.77s,
-- filter 0.98 / 0.39s, 15 clients 14.1 / 3.1s. See 11_gcp_run.sh and the
-- header of 10_distributed_wide.sql.
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, citusdata/citus:14.2.0, 2026-12-07, Docker, 2GB container,
-- this exact script; raw logs in results/2026-12-07_col-rename_citus-14.2.0_pg-18.4/):
--   size: row_wide 5210MB / columnar_wide 4126MB
--     (~1.26x compression -- modest, because 280 of 300 columns are
--     high-entropy continuous values with no repeats to dictionary-encode)
--   load (both tables): ~5 minutes
--
--   unfiltered aggregate, GROUP BY 2 text columns, touching 4 of 300 cols:
--     row_wide:              7.34s
--     columnar_wide:         1.62s
--   EXPLAIN (ANALYZE, BUFFERS): row_wide shared hit=392 read=666294, 6.95s;
--     columnar_wide "Columnar Projected Columns: col_001, col_002,
--     col_281, col_282", shared hit=7072 read=2, 1.98s
--
--   narrow SELECT (4 of 300 cols, id + 3 numeric) + filter on col_001
--   (psql timing, includes returning ~200k rows to the client):
--     SELECT id, col_001, col_002, col_003
--     FROM ... WHERE col_001 > 900;
--     row_wide:               6.41s
--     columnar_wide:          0.78s (EXPLAIN ANALYZE without output: 0.54s)
--
--   15 concurrent clients, same unfiltered aggregate (see 09_concurrent.sh):
--     row_wide:              39.8s, all 15 succeeded
--     columnar_wide:          5.61s, all 15 succeeded
--
--   (run 2026-12-03, old column names feature_NNN / cat_NN, partitioned
--   variant also loaded: aggregate 6.81 / 1.28s, narrow select 7.76 / 0.84s,
--   15 clients 46.3 / 3.96s)
--   (previous run, Citus 12.1 / PG 16.6, heap / columnar: aggregate
--   6.2 / 1.84s, narrow select 9.81 / 0.60s, 15 clients 36.9 / 3.9s)
-- Build the 300-column definition once, as plain text, and reuse it for all
-- both table variants rather than hand-writing the same 300 columns twice
-- times over.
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

  EXECUTE format('CREATE TABLE row_wide (id bigint, created_at timestamp, %s)', col_defs);
  EXECUTE format('CREATE TABLE columnar_wide (id bigint, created_at timestamp, %s) USING columnar', col_defs);

  -- Load both in chronological day order, 66,667 rows/day, matching
  -- how a real feature table actually accumulates (not shuffled randomly
  -- across days, which would be an unrealistically pessimal case for
  -- columnar's chunk-group pruning -- see 08_partitioning.sql's sibling
  -- discussion in the article for why insertion order matters).
  FOR i IN 0..29 LOOP
    DECLARE
      d date := date '2024-06-01' + i;
      start_id bigint := i::bigint * 66667 + 1;
      end_id bigint := (i + 1)::bigint * 66667;
    BEGIN
      EXECUTE format(
        'INSERT INTO row_wide SELECT g, %L::timestamp + (random() * interval ''1 day''), %s FROM generate_series(%L::bigint, %L::bigint) g',
        d, select_exprs, start_id, end_id
      );
      EXECUTE format(
        'INSERT INTO columnar_wide SELECT g, %L::timestamp + (random() * interval ''1 day''), %s FROM generate_series(%L::bigint, %L::bigint) g',
        d, select_exprs, start_id, end_id
      );
    END;
  END LOOP;
END $$;

VACUUM ANALYZE row_wide;
VACUUM ANALYZE columnar_wide;

SELECT 'row_wide' t, pg_size_pretty(pg_total_relation_size('row_wide'))
UNION ALL
SELECT 'columnar_wide', pg_size_pretty(pg_total_relation_size('columnar_wide'));

-- Benchmark 1: unfiltered aggregate, touching 4 of 300 columns.
\timing on
SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM row_wide GROUP BY col_281, col_282;
SELECT col_281, col_282, count(*), avg(col_001), avg(col_002) FROM columnar_wide GROUP BY col_281, col_282;

-- Benchmark 2: narrow SELECT (4 of 300 columns, id + 3 features) + filter on a feature column.
SELECT id, col_001, col_002, col_003 FROM row_wide WHERE col_001 > 900;
SELECT id, col_001, col_002, col_003 FROM columnar_wide WHERE col_001 > 900;

-- To see the EXPLAIN plans behind these numbers (Columnar Projected
-- Columns, Columnar Chunk Group Filters), prefix either
-- benchmark's queries with EXPLAIN (ANALYZE, BUFFERS).
