-- 11_heap_and_columnar_together.sql
--
-- The examples from article.md's "Can you use row and columnar tables on the same Postgres server?" section.
-- Shows heap and columnar tables in the same database: a join across them,
-- converting a table both ways, and one partitioned table with heap
-- partitions for recent data and columnar partitions for old data.
--
-- Run against the same container as the other files:
--   ./00_start_citus.sh
--   docker exec -i citus_bench psql -U postgres -f - < 11_heap_and_columnar_together.sql
--
-- Observed results (Citus 14.2.0 / PostgreSQL 18.4, citusdata/citus:14.2.0, 2026-12-03, unconstrained):
--   every statement behaved as expected:
--   - join of sales_archive (columnar, 1M rows) and event_types (heap):
--       login 333333 / logout 333333 / purchase 333334, avg_amount 49.95,
--       0.58s
--   - UPDATE on event_types (heap): UPDATE 1
--   - UPDATE on sales_archive (columnar): ERROR, UPDATE and CTID scans not
--       supported for ColumnarScan
--   - alter_table_set_access_method to columnar and back: OK
--   - UPDATE events ... WHERE ts >= '2026-12-01': ran without error (0 rows
--       matched id = 90, because id 90 lands in October)
--   - alter_old_partitions_set_access_method: converted events_2026_11;
--       events_2026_10/11 columnar (280kB / 264kB), events_2026_12 heap (5720kB)
--   Re-run 2026-12-03 with the additions below (log:
--   results/2026-12-03_citus-14.2.0_pg-18.4/11_heap_and_columnar_together_rerun.log):
--   - ALTER TABLE sales_archive SET ACCESS METHOD heap / columnar: OK
--       (1.9s / 3.8s for 1M rows)
--   - UPDATE events ... WHERE id = 90 (no ts filter): ERROR, UPDATE and
--       CTID scans not supported for ColumnarScan (as expected)
--   - combined relname / amname / size query: same values as above

\set ON_ERROR_STOP off
\timing on

DROP TABLE IF EXISTS events, events_2026_10, events_2026_11, events_2026_12,
                     event_types, sales_archive CASCADE;

-- 1. A small, frequently updated lookup table stays a normal (heap) table.
CREATE TABLE event_types (
    type_id   int PRIMARY KEY,
    type_name text NOT NULL
);
INSERT INTO event_types VALUES (1, 'login'), (2, 'purchase'), (3, 'logout');

-- 2. A big append-only history table goes columnar.
CREATE TABLE sales_archive (
    id        bigint,
    ts        timestamptz,
    type_id   int,
    amount    numeric(12,2),
    note      text
) USING columnar;

INSERT INTO sales_archive
SELECT g, now() - (g % 365) * interval '1 day', 1 + g % 3,
       (g % 1000) / 10.0, 'synthetic row ' || g
FROM generate_series(1, 1000000) g;

-- Check which access method each table uses.
SELECT c.relname, am.amname
FROM pg_class c JOIN pg_am am ON am.oid = c.relam
WHERE c.relname IN ('event_types', 'sales_archive');

-- 3. Join heap and columnar in one ordinary query.
SELECT t.type_name, count(*), round(avg(s.amount), 2) AS avg_amount
FROM sales_archive s
JOIN event_types t USING (type_id)
GROUP BY t.type_name
ORDER BY t.type_name;

-- 4. UPDATE works on the heap table, fails on the columnar one.
UPDATE event_types SET type_name = 'sign-in' WHERE type_id = 1;
UPDATE sales_archive SET amount = 0 WHERE id = 1;  -- expected ERROR

-- 5. Convert a table between row and columnar storage.
SELECT alter_table_set_access_method('event_types', 'columnar');
SELECT alter_table_set_access_method('event_types', 'heap');

-- 5b. The same with plain PostgreSQL syntax (what the article shows; works
--     with only citus_columnar installed).
ALTER TABLE sales_archive SET ACCESS METHOD heap;
SELECT amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam WHERE relname = 'sales_archive';
ALTER TABLE sales_archive SET ACCESS METHOD columnar;
SELECT amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam WHERE relname = 'sales_archive';

-- 6. One partitioned table, mixed storage: hot month heap, old months columnar.
CREATE TABLE events (
    id      bigint,
    ts      timestamptz NOT NULL,
    payload text
) PARTITION BY RANGE (ts);

CREATE TABLE events_2026_10 PARTITION OF events
    FOR VALUES FROM ('2026-10-01') TO ('2026-11-01') USING columnar;
CREATE TABLE events_2026_11 PARTITION OF events
    FOR VALUES FROM ('2026-11-01') TO ('2026-12-01');               -- heap for now
CREATE TABLE events_2026_12 PARTITION OF events
    FOR VALUES FROM ('2026-12-01') TO ('2027-01-01');               -- heap

INSERT INTO events
SELECT g, timestamptz '2026-10-01' + (g % 90) * interval '1 day', 'event ' || g
FROM generate_series(1, 300000) g;

-- Updating the current month works because only heap partitions are touched.
UPDATE events SET payload = 'fixed' WHERE ts >= '2026-12-01' AND id = 90;

-- Once November is closed, move it (and anything older) to columnar in one call.
CALL alter_old_partitions_set_access_method('events', '2026-12-01', 'columnar');

SELECT c.relname, am.amname
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
JOIN pg_am am ON am.oid = c.relam
WHERE i.inhparent = 'events'::regclass
ORDER BY c.relname;

-- Without a ts filter the UPDATE can't rule out columnar partitions: expected ERROR.
UPDATE events SET payload = 'fixed' WHERE id = 90;

-- Combined view used in the article.
SELECT c.relname, am.amname, pg_size_pretty(pg_total_relation_size(c.oid)) AS size
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
JOIN pg_am am ON am.oid = c.relam
WHERE i.inhparent = 'events'::regclass
ORDER BY c.relname;

-- Size before/after is a useful number for the article.
SELECT relname, pg_size_pretty(pg_total_relation_size(oid))
FROM pg_class WHERE relname LIKE 'events_2026_%' ORDER BY relname;
