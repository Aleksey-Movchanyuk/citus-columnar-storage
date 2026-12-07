-- Run against: ./00_start_citus.sh --limited
--
-- A clean, minimal reproduction of a real planner pitfall: a join key
-- wrapped in a type cast (common when two columns drift to mismatched
-- types, e.g. numeric vs bigint, and a BI tool auto-generates a CAST to
-- make the join work) loses access to column statistics, so the planner's
-- row estimate goes wrong, and the query gets measurably slower.
--
-- This is a modest, honest demonstration, not a reproduction of an extreme
-- real-world case. A production incident with several such wrapped
-- conditions, or with stale table-level statistics compounding on top, can
-- be wrong by orders of magnitude, not just by half.
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, citusdata/citus:14.2.0, 2026-12-03, 1.5GB container):
--   wrapped join key, CAST(TRUNC(f.ref_key) AS BIGINT) = l.id: 1.50s
--   matching native types on both sides (f.ref_key_bigint = l.id): 2.30s
--   NOT REPRODUCED: both plans estimate rows=833333 on the Parallel Hash
--   Join. That figure is the per-process estimate of a 2-worker parallel
--   plan (2M rows / 2.4), not a misestimate caused by the cast, and the
--   native-type join was slower here, not faster. The earlier reading
--   ("estimated 833,333, true 2,000,000") misread the per-worker number.
--   Not used in the article.
--   (previous run, Citus 12.1 / PG 16.6: wrapped ~1.17s / native ~0.80s)

CREATE TABLE fact_side (
  id bigint,
  ref_key numeric,  -- stored as numeric, like a field that drifted type over time
  amount numeric
);
INSERT INTO fact_side
SELECT g, (g % 2000000)::numeric, (random()*1000)::numeric(10,2)
FROM generate_series(1, 2000000) g;

CREATE TABLE lookup_side (
  id bigint PRIMARY KEY,
  label text
);
INSERT INTO lookup_side
SELECT g, 'rule_' || g
FROM generate_series(1, 2000000) g;

ANALYZE fact_side;
ANALYZE lookup_side;

-- Wrapped join key: the planner's estimate
EXPLAIN
SELECT count(*), sum(f.amount)
FROM fact_side f JOIN lookup_side l ON CAST(TRUNC(f.ref_key) AS BIGINT) = l.id;

-- Add a properly-typed column and compare
ALTER TABLE fact_side ADD COLUMN ref_key_bigint bigint;
UPDATE fact_side SET ref_key_bigint = ref_key::bigint;
ANALYZE fact_side;

EXPLAIN
SELECT count(*), sum(f.amount)
FROM fact_side f JOIN lookup_side l ON f.ref_key_bigint = l.id;

\timing on

SELECT count(*), sum(f.amount)
FROM fact_side f JOIN lookup_side l ON CAST(TRUNC(f.ref_key) AS BIGINT) = l.id;

SELECT count(*), sum(f.amount)
FROM fact_side f JOIN lookup_side l ON f.ref_key_bigint = l.id;
