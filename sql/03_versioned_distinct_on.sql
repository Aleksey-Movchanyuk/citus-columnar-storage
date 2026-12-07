-- Run against: ./00_start_citus.sh --limited
--
-- 10 million rows, 2 million distinct keys x 5 versions each. Tests the
-- "latest version per key" pattern (DISTINCT ON ordered by version desc),
-- which is closer to what a real amendment-heavy ledger recompute actually
-- does than a plain GROUP BY.
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, citusdata/citus:14.2.0, 2026-12-03, 1.5GB container):
--   size: ver_row 1189MB / ver_columnar 230MB (~5.2x)
--   DISTINCT ON latest-version-per-key: ver_row 14.9s / 16.5s (mean 15.7s),
--     ver_columnar 13.2s / 10.4s (mean 11.8s) -- columnar ~25% faster,
--     nowhere near an order of magnitude
--   (previous run, Citus 12.1 / PG 16.6: ver_row ~7.2-7.5s /
--   ver_columnar ~6.3-6.6s; everything ~2x slower this time on the same
--   host, so compare within a run, not across runs)

CREATE TABLE ver_row (
  movement_id bigint,
  version int,
  status text,
  amount numeric,
  note text
);
CREATE TABLE ver_columnar (LIKE ver_row) USING columnar;

INSERT INTO ver_row
SELECT
  (g % 2000000) + 1,
  (g / 2000000) + 1,
  (ARRAY['settled','pending','reversed'])[1+floor(random()*3)::int],
  (random()*5000)::numeric(10,2),
  md5(random()::text)
FROM generate_series(0, 9999999) g;

INSERT INTO ver_columnar SELECT * FROM ver_row;
CREATE INDEX idx_ver_row ON ver_row(movement_id, version);

SELECT 'ver_row' t, pg_size_pretty(pg_total_relation_size('ver_row'))
UNION ALL SELECT 'ver_columnar', pg_size_pretty(pg_total_relation_size('ver_columnar'));

\timing on
SELECT count(*) FROM (
  SELECT DISTINCT ON (movement_id) movement_id, status, amount
  FROM ver_row ORDER BY movement_id, version DESC
) x;
SELECT count(*) FROM (
  SELECT DISTINCT ON (movement_id) movement_id, status, amount
  FROM ver_row ORDER BY movement_id, version DESC
) x;
SELECT count(*) FROM (
  SELECT DISTINCT ON (movement_id) movement_id, status, amount
  FROM ver_columnar ORDER BY movement_id, version DESC
) x;
SELECT count(*) FROM (
  SELECT DISTINCT ON (movement_id) movement_id, status, amount
  FROM ver_columnar ORDER BY movement_id, version DESC
) x;
