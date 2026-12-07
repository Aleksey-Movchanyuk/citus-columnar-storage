-- Run against: ./00_start_citus.sh --limited 2g
--
-- The article's central benchmark: a genuinely wide "big flat table", the
-- shape that shows up in One Big Table (OBT) analytics modeling and ML
-- training tables. 300 columns (280 continuous double-precision features,
-- 20 low-cardinality categoricals), 2 million rows, loaded in chronological
-- day order across 30 days, in two storage configs: heap and columnar.
-- (An earlier version also had a 30-day range-partitioned heap variant,
-- row_wide_partitioned; it was dropped from the article on 2026-12-07.
-- That version is in archive/09_wide_table_with_partitioned.sql.)
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, citusdata/citus:14.2.0, 2026-12-03, Docker, 2GB container):
--   size: row_wide 5210MB / columnar_wide 4126MB
--     (~1.26x compression -- modest, because 280 of 300 columns are
--     high-entropy continuous features with no repeats to dictionary-encode)
--   load (all three tables at the time): ~11 minutes
--
--   unfiltered aggregate, GROUP BY 2 categoricals, touching 4 of 300 cols:
--     row_wide:              6.81s
--     columnar_wide:         1.28s
--   EXPLAIN (ANALYZE, BUFFERS): row_wide shared hit=392 read=666294;
--     columnar_wide "Columnar Projected Columns: feature_001, feature_002,
--     cat_01, cat_02", shared hit=7065 read=2, 1.19s
--
--   narrow SELECT (4 of 300 cols, id + 3 features) + filter on a feature column
--   (psql timing, includes returning ~200k rows to the client):
--     SELECT id, feature_001, feature_002, feature_003
--     FROM ... WHERE feature_001 > 900;
--     row_wide:               7.76s
--     columnar_wide:          0.84s (EXPLAIN ANALYZE without output: 0.34s)
--
--   15 concurrent clients, same unfiltered aggregate (see 09_concurrent.sh):
--     row_wide:              46.3s, all 15 succeeded, peak memory ~1.0GiB
--     columnar_wide:          3.96s, all 15 succeeded, peak memory ~1.3GiB
--
--   These numbers come from the 2026-12-03 run, which still loaded the
--   partitioned variant into the same container; the heap and columnar
--   queries themselves are unchanged.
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
    col_defs := col_defs || format('feature_%s double precision, ', lpad(i::text, 3, '0'));
    select_exprs := select_exprs || '(random()*1000)::double precision, ';
  END LOOP;
  FOR i IN 1..18 LOOP
    col_defs := col_defs || format('cat_%s text, ', lpad(i::text, 2, '0'));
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
SELECT cat_01, cat_02, count(*), avg(feature_001), avg(feature_002) FROM row_wide GROUP BY cat_01, cat_02;
SELECT cat_01, cat_02, count(*), avg(feature_001), avg(feature_002) FROM columnar_wide GROUP BY cat_01, cat_02;

-- Benchmark 2: narrow SELECT (4 of 300 columns, id + 3 features) + filter on a feature column.
SELECT id, feature_001, feature_002, feature_003 FROM row_wide WHERE feature_001 > 900;
SELECT id, feature_001, feature_002, feature_003 FROM columnar_wide WHERE feature_001 > 900;

-- To see the EXPLAIN plans behind these numbers (Columnar Projected
-- Columns, Columnar Chunk Group Filters), prefix either
-- benchmark's queries with EXPLAIN (ANALYZE, BUFFERS).
