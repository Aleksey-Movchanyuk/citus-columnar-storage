-- Run against: ./00_start_citus.sh --limited
--
-- Isolates the cost of over-partitioning from storage format entirely:
-- both tables here are plain row storage. 5 million rows, once as a single
-- table and once split across 250 date-range partitions (roughly the same
-- rows-per-partition ratio as a real 86M-row table split across 4,326
-- partitions), queried with no WHERE clause so partition pruning can't
-- help either way.
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, citusdata/citus:14.2.0, 2026-12-03, 1.5GB container):
--   single_table: 211MB
--   partitioned_table (250 parts): 219MB combined
--   unfiltered count/sum: single_table 3666ms first / 218ms warm
--                         partitioned_table 1681ms first / 552ms warm
--   Warm: partitions ~2.5x slower. The "first" runs aren't a fair cold
--   comparison: the first scan after a bulk load also sets hint bits on
--   every page, and single_table was scanned first. Use the warm numbers.
--   (previous run, Citus 12.1 / PG 16.6: 364 / 130ms vs 2288 / 235ms)

CREATE TABLE single_table (
  id bigint,
  ruleid int,
  tariffplanid int
);
INSERT INTO single_table
SELECT g, (random()*1000)::int, (random()*50)::int
FROM generate_series(1, 5000000) g;

CREATE TABLE partitioned_table (
  id bigint,
  ruleid int,
  tariffplanid int
) PARTITION BY RANGE (id);

DO $$
DECLARE
  i int;
  lo bigint;
  hi bigint;
BEGIN
  FOR i IN 0..249 LOOP
    lo := i * 20000 + 1;
    hi := (i + 1) * 20000 + 1;
    EXECUTE format(
      'CREATE TABLE partitioned_table_p%s PARTITION OF partitioned_table FOR VALUES FROM (%s) TO (%s);',
      i, lo, hi
    );
  END LOOP;
END $$;

INSERT INTO partitioned_table
SELECT g, (random()*1000)::int, (random()*50)::int
FROM generate_series(1, 5000000) g;

SELECT 'single_table' t, pg_size_pretty(pg_total_relation_size('single_table'))
UNION ALL
SELECT 'partitioned_table (250 parts)',
       (SELECT pg_size_pretty(sum(pg_total_relation_size(inhrelid)))
        FROM pg_inherits WHERE inhparent = 'partitioned_table'::regclass);

\timing on

-- Run each twice: first is cold, second is warm (cached)
SELECT count(*), sum(ruleid) FROM single_table;
SELECT count(*), sum(ruleid) FROM single_table;
SELECT count(*), sum(ruleid) FROM partitioned_table;
SELECT count(*), sum(ruleid) FROM partitioned_table;
