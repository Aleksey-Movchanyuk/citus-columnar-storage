# Citus columnar storage: heap vs columnar in Postgres

Benchmarks comparing Postgres heap tables with the [Citus](https://github.com/citusdata/citus) columnar table access method (`USING columnar`), on one server and sharded with Citus over two servers.

Every number comes from a real run against a disposable Citus container. Nothing here is an estimate or a vendor claim. This repo has everything needed to reproduce the results.

## What's here

- `sql/`: every benchmark as a standalone, runnable `.sql` file, plus two `.sh` files. Each file's header says what it tests and the numbers it produced.
- `charts/generate_charts.R`: the ggplot2 script that draws the data charts from the numbers recorded in `sql/`. Diagrams `00`, `01`, `08`, `16`, `17` and `19` are Excalidraw scenes, kept as `.excalidraw` files next to their PNGs.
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

## Reproducing the sharding benchmark on GCP

`11_gcp_up.sh` creates a throwaway environment in your GCP project:
- three VMs: a coordinator (e2-standard-4) and two workers (n2-standard-8);
- each VM has no public IP and no service account;
- its own VPC, with Postgres reachable only inside the subnet and SSH only through IAP;
- Cloud NAT, so the VMs can pull the image.

`11_gcp_run.sh` runs the single-node baseline and then the sharded benchmark from your laptop, with `jit = off`. `11_gcp_down.sh` deletes everything. It costs a few dollars and takes about an hour.

```bash
cd sql
PROJECT=<your-gcp-project> ./11_gcp_up.sh
PROJECT=<your-gcp-project> ./11_gcp_run.sh
PROJECT=<your-gcp-project> ./11_gcp_down.sh
```

To try the sharded tables locally, `10_start_citus_cluster.sh` starts a coordinator and two workers in Docker. On one machine, though, the shards share the same cores and disk, so don't expect a speed-up. The results are in `results/2026-12-08_sharded-2-workers_*`.

## Reproducing the charts

```bash
cd charts
docker run --rm -v "$(pwd)":/work -w /work rocker/tidyverse:4.4 Rscript generate_charts.R
```

The data in `generate_charts.R` is copied from the results in the `sql/` file headers. If you rerun the benchmarks on different hardware and get different numbers, update both.

## Results

Run: Citus 14.2.0 on PostgreSQL 18.4 (`citusdata/citus:14.2.0`). Raw logs are in `results/`:
- wide table and sharding: GCP, 2026-12-08, `jit = off`, `results/2026-12-08_gcp-2-workers_jit-off_citus-14.2.0/`;
- the same wide table in a 2 GB laptop container: `results/2026-12-07_col-rename_citus-14.2.0_pg-18.4/`;
- everything else: 2026-12-03.

- **Wide table (300 columns, 2M rows), one GCP server (8 vCPU, 32 GB, the table fits in RAM):** columnar wins.
  - Unfiltered aggregate: 0.77s for columnar vs 1.21s for heap.
  - Query reading 4 columns with a filter: 0.39s vs 0.98s.
  - In a 2 GB container, where the table doesn't fit in memory, the gap was wider: 1.62s vs 7.34s, and 0.78s vs 6.41s.
  - The reason is column pruning (`Columnar Projected Columns` in `EXPLAIN`), not compression.
- **Sharded with Citus (coordinator + 2 workers, 32 shards):**

  | query | heap, 1 server | columnar, 1 server | heap, sharded | columnar, sharded |
  |---|---|---|---|---|
  | aggregate, 4 of 300 columns | 1.21s | 0.77s | 0.55s | 0.18s |
  | 15 concurrent clients | 14.1s | 3.1s | 8.1s | 2.5s |
  | filter, ~200k rows returned | 0.98s | 0.39s | 0.52s | 0.50s |

  - Columnar scans run on one core; with 32 shards they run on all of them.
  - Queries that return many rows don't benefit, because every row passes through the coordinator.
- **JIT:** with JIT on (the default), 1.6s of the 1.8s heap aggregate was JIT compilation, while the columnar plan never triggers JIT. The JIT-on run is kept in `results/2026-12-08_gcp-2-workers_jit-on_citus-14.2.0/`.
- **Compression depends on the data shape:**
  - about 6x on a narrow, low-cardinality table;
  - about 1.26x on the 300-column table;
  - 5.2x on a versioned table.
- **Narrow 6-column table:** columnar was about 3x slower than heap for an aggregate (2.1s vs 0.7s). There's little to skip, and heap uses parallel workers while columnar can't.
- **15 concurrent clients, one server:** heap took 14.1s and columnar 3.1s (39.8s vs 5.61s in the 2 GB container). All clients finished.
- **`UPDATE` and `DELETE`** fail on a columnar table (`UPDATE and CTID scans not supported for ColumnarScan`).
- **One full-table `UPDATE` on a 10M-row heap table:**
  - the table doubled in size (1,189 MB to 2,378 MB);
  - the next query took twice as long (30.9s vs 15.7s);
  - the run after that was back to normal.
- **250 partitions with no matching filter:** about 2.5x slower than one table on a cached scan (552ms vs 218ms). First runs are distorted by hint-bit writes after the bulk load.
- **Cast join key (`07_cast_join_key.sql`):** the effect did not reproduce. See that file's header.

Note: the raw logs in `results/` also contain a 30-day range-partitioned heap variant (`row_wide_partitioned`), which was later dropped from the comparison.
