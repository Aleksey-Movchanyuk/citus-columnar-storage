# Citus columnar storage: heap vs columnar in Postgres

Benchmarks comparing Postgres heap tables with the [Citus](https://github.com/citusdata/citus) columnar table access method (`USING columnar`), on the same server.

Every number comes from a real run against a disposable Citus container. Nothing here is an estimate or a vendor claim. This repo has everything needed to reproduce the results.

## What's here

- `sql/`: every benchmark as a standalone, runnable `.sql` file, plus two `.sh` files. Each file's header says what it tests and the numbers it produced.
- `charts/generate_charts.R`: the ggplot2 script that draws the data charts from the numbers recorded in `sql/`. Diagrams `00`, `01`, `08`, `16` and `17` are Excalidraw scenes, kept as `.excalidraw` files next to their PNGs.
- `charts/out/`: the rendered charts.
- `results/`: raw logs from the latest run.

## Reproducing the benchmarks

Everything runs in Docker. You don't need a local Postgres or Citus install.

```bash
cd sql
./00_start_citus.sh               # unconstrained container
# or
./00_start_citus.sh --limited     # 1.5GB memory limit
./00_start_citus.sh --limited 2g  # 2GB, used for the wide-table + concurrency benchmark

docker exec -i citus_bench psql -U postgres -f - < 01_narrow_table.sql
```

The container uses a throwaway password and is bound to `127.0.0.1` only.

Run the files in numeric order within a session. `04` builds on tables created by `03`, and `09_concurrent.sh` runs after `09_wide_table.sql`. Each file's header says what it depends on.

```bash
# the wide-table benchmark
./00_start_citus.sh --limited 2g
docker exec -i citus_bench psql -U postgres -f - < 09_wide_table.sql
./09_concurrent.sh row_wide 15
./09_concurrent.sh columnar_wide 15
```

## Reproducing the charts

```bash
cd charts
docker run --rm -v "$(pwd)":/work -w /work rocker/tidyverse:4.4 Rscript generate_charts.R
```

The data in `generate_charts.R` is copied from the results in the `sql/` file headers. If you rerun the benchmarks on different hardware and get different numbers, update both.

## Results

Run: Citus 14.2.0 on PostgreSQL 18.4 (`citusdata/citus:14.2.0`). Raw logs are in `results/`: the wide-table benchmark is from 2026-12-07 (`results/2026-12-07_col-rename_citus-14.2.0_pg-18.4/`), everything else from 2026-12-03.

- **Wide table (300 columns, 2M rows):** columnar wins.
  - Unfiltered aggregate: 1.62s for columnar vs 7.34s for heap.
  - Query reading only a few columns: 0.78s vs 6.41s.
  - The reason is column pruning (`Columnar Projected Columns` in `EXPLAIN`), not compression.
- **Compression depends on the data shape:**
  - about 6x on a narrow, low-cardinality table;
  - about 1.26x on the 300-column table;
  - 5.2x on a versioned table.
- **Narrow 6-column table:** columnar was about 3x slower than heap for an aggregate (2.1s vs 0.7s). There's little to skip, and heap uses parallel workers while columnar can't.
- **15 concurrent clients:** heap took 39.8s and columnar 5.61s. All clients finished.
- **`UPDATE` and `DELETE`** fail on a columnar table (`UPDATE and CTID scans not supported for ColumnarScan`).
- **One full-table `UPDATE` on a 10M-row heap table:**
  - the table doubled in size (1,189 MB to 2,378 MB);
  - the next query took twice as long (30.9s vs 15.7s);
  - the run after that was back to normal.
- **250 partitions with no matching filter:** about 2.5x slower than one table on a cached scan (552ms vs 218ms). First runs are distorted by hint-bit writes after the bulk load.
- **Cast join key (`07_cast_join_key.sql`):** the effect did not reproduce. See that file's header.

Note: the raw logs in `results/` also contain a 30-day range-partitioned heap variant (`row_wide_partitioned`), which was later dropped from the comparison.
