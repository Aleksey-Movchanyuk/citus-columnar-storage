-- Run against: ./00_start_citus.sh (unconstrained)
--
-- 5 million rows, narrow schema, low-cardinality text columns. Covers:
--   - storage size (row vs columnar)
--   - a GROUP BY aggregate scan
--   - a point lookup by indexed id
--   - UPDATE / DELETE on a columnar table
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, citusdata/citus:14.2.0, 2026-12-03, Docker, 12 CPUs):
--   table_only: txn_row 326MB / txn_columnar 54MB (~6x)
--   total incl. index: txn_row 433MB / txn_columnar 161MB
--   aggregate: txn_row 752 / 696ms / txn_columnar 2092 / 2210ms
--     (columnar ~3x SLOWER on this narrow table; heap uses 2 parallel
--     workers, columnar scans are single-process)
--   point lookup: txn_row ~1.0ms / txn_columnar ~4.8ms
--   (previous run, Citus 12.1 / PG 16.6: aggregate 730-860ms / 2.3-2.5s,
--   point lookup 1-2ms / 8-10ms, same sizes)
--   UPDATE/DELETE on txn_columnar: ERROR, UPDATE and CTID scans not
--     supported for ColumnarScan

CREATE TABLE txn_row (
  id bigint,
  created_at timestamp,
  account_id int,
  amount numeric,
  currency text,
  status text
);

CREATE TABLE txn_columnar (LIKE txn_row) USING columnar;

INSERT INTO txn_row
SELECT
  g,
  timestamp '2025-01-01' + (random() * 300)::int * interval '1 day',
  (random()*100000)::int,
  (random()*5000)::numeric(10,2),
  (ARRAY['EUR','USD','GBP','PLN'])[1 + floor(random()*4)::int],
  (ARRAY['settled','pending','reversed'])[1 + floor(random()*3)::int]
FROM generate_series(1, 5000000) g;

INSERT INTO txn_columnar SELECT * FROM txn_row;

CREATE INDEX idx_txn_row_id ON txn_row(id);
CREATE INDEX idx_txn_columnar_id ON txn_columnar(id);

-- Storage comparison
SELECT 'txn_row' AS tbl,
       pg_size_pretty(pg_relation_size('txn_row')) AS table_only,
       pg_size_pretty(pg_relation_size('idx_txn_row_id')) AS index_only,
       pg_size_pretty(pg_total_relation_size('txn_row')) AS total
UNION ALL
SELECT 'txn_columnar',
       pg_size_pretty(pg_relation_size('txn_columnar')),
       pg_size_pretty(pg_relation_size('idx_txn_columnar_id')),
       pg_size_pretty(pg_total_relation_size('txn_columnar'));

-- Aggregate scan, run twice each to rule out a one-off
\timing on
SELECT currency, status, count(*), sum(amount) FROM txn_row GROUP BY currency, status;
SELECT currency, status, count(*), sum(amount) FROM txn_row GROUP BY currency, status;
SELECT currency, status, count(*), sum(amount) FROM txn_columnar GROUP BY currency, status;
SELECT currency, status, count(*), sum(amount) FROM txn_columnar GROUP BY currency, status;

-- Query plans, to see why
EXPLAIN (ANALYZE, BUFFERS, COSTS off)
SELECT currency, status, count(*), sum(amount) FROM txn_row GROUP BY currency, status;

EXPLAIN (ANALYZE, BUFFERS, COSTS off)
SELECT currency, status, count(*), sum(amount) FROM txn_columnar GROUP BY currency, status;

-- Point lookup by indexed id
SELECT * FROM txn_row WHERE id = 2500000;
SELECT * FROM txn_columnar WHERE id = 2500000;

EXPLAIN (ANALYZE, COSTS off)
SELECT * FROM txn_columnar WHERE id = 2500000;

-- UPDATE / DELETE: both fail outright on a columnar table
UPDATE txn_columnar SET status = 'settled' WHERE id = 1;
DELETE FROM txn_columnar WHERE id = 1;
