-- Run against: ./00_start_citus.sh --limited, after 03_versioned_distinct_on.sql
-- (reuses ver_row / ver_columnar)
--
-- Simulates one round of real-world amendment churn (every row gets
-- updated once) and reruns the same DISTINCT ON query, to see how much a
-- row table degrades from accumulated dead tuples, versus a columnar table
-- which cannot be updated at all.
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, citusdata/citus:14.2.0, 2026-12-03, 1.5GB container):
--   UPDATE of all 10M rows: 109.7s
--   ver_row size: 1189MB before -> 2378MB after (doubled from dead tuples)
--   same query: 15.7s baseline (mean of 2 runs in 03) -> 30.9s immediately
--     after the UPDATE (~2x), 12.7s on the next run (back to baseline;
--     autovacuum was running during the UPDATE). The table stays 2378MB.
--   ver_columnar: unaffected, stays at 230MB (can't be updated at all)
--   (previous run, Citus 12.1 / PG 16.6: 7.2-7.5s -> 42.6s -> 13.6s)

\timing on

UPDATE ver_row SET amount = amount + 0.01;

SELECT pg_size_pretty(pg_total_relation_size('ver_row')) AS size_after_bloat,
       pg_size_pretty(pg_total_relation_size('ver_columnar')) AS columnar_unaffected;

SELECT count(*) FROM (
  SELECT DISTINCT ON (movement_id) movement_id, status, amount
  FROM ver_row ORDER BY movement_id, version DESC
) x;
SELECT count(*) FROM (
  SELECT DISTINCT ON (movement_id) movement_id, status, amount
  FROM ver_row ORDER BY movement_id, version DESC
) x;
