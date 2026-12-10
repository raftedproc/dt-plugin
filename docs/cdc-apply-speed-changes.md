# CDC replica speed-up: what the branch `cdc-apply-speed` changes

The CDC replica is a MariaDB server with the DuckDB engine that copies a MariaDB source through its binlog. This branch makes it apply changes faster, removes long pauses and stops memory growth. Table contents and durability are unchanged: after a crash each batch is still applied exactly once.

This page is a short overview for people. Details are in the commit messages, the code and the tests (`mysql-test/duckdb/cdc_staged_apply_integration.py`).

## Result

Historical AWS measurements recorded for the speed-up commits, with sysbench (8 tables of 10M rows). Most numbers are single runs, not fresh validation of every subsequent source/API/package change. The separate local full-OLTP measurement below has a different workload and scale.

Terms used on this page:

- **Spool**: the replica's local, fsynced copy of the binlog events it received. The applier reads from it.
- **Batch**: a group of source transactions read from the spool together (`duckdb_cdc_batch_bytes`, `duckdb_cdc_batch_timeout_ms`). A **flush** is the one DuckDB transaction that writes one or more batches into the tables together with the **position** (the source binlog position applied so far, one row per stream).
- **Applier**: the CDC apply loop that takes batches in source order and commits each flush (with the pipeline on, the commit runs on its own connection while the next batch is staged). It is the only writer of the replicated tables.
- **Stored backlog, drain**: changes received into the spool while applying is held (`duckdb_cdc_apply_hold`), then released; the time to apply them all gives the drain rate. **Paced replay**: a stored backlog released at a fixed rate with `duckdb_cdc_reader_max_tps`.
- **Data age**: how far the replica trails the source, in whole seconds: the age of the oldest change received but not applied yet, from its binlog timestamp (status `Duckdb_cdc_apply_lag_seconds`).
- **Native path, BINLOG path**: on the native path the plugin decodes row events itself; on the BINLOG path it hands them to the server as Base64 `BINLOG` statements, as the upstream plugin did.
- **Compaction**: a copy of one table without its deleted rows, swapped in for the table. **Online compaction** makes the copy in a background thread, so the applier stops only for the swap.
- **Stream name**: `duckdb_cdc_stream`, the name under which the replica stores its position for one source.
- **4-row-change mix**: sysbench `oltp_read_write` with selects off: per transaction one index update, one non-index update, one delete and one insert.

Measured on AWS in us-east-1 with the 4-row-change mix on 8 tables of 10M rows. Source m7i.8xlarge (m7i.24xlarge, 96 vCPU, for the highest rates), replica r7a.2xlarge (8 cores, 64 GiB) on gp3 with 16000 IOPS and 1000 MB/s; the slow-disk numbers use m7g.2xlarge machines on gp3 with 3000 IOPS and 125 MB/s. The source ran with `sync_binlog=0` and `innodb_flush_log_at_trx_commit=2`; replica durability was not weakened. Most numbers are single runs.

"Before" is the upstream package plugin (built from upstream commit `683be04`, before the engine and CDC plugin were split) with its documented settings (batch 4 MiB, batch timeout 100 ms, spool group 4 MiB, spool 1 GiB, DuckDB checkpoint threshold 256 MiB) or tuned (32 MiB batch and spool group, 8 GiB spool, 2 GiB threshold).

| | before (upstream plugin) | after (this branch) |
|---|---|---|
| Live load the replica keeps up with | ~5.6k tx/s with documented settings, ~10k tuned | ~80k tx/s, the most the 96 vCPU source could deliver (applied 79.7k while the source delivered 80.1k, no queries, 150 s) |
| Data age under live load | grows without bound above those rates | mean 0.4-1.3 s, max 2-4 s; up to 25 s max when 4 query streams saturate an 8 vCPU replica |
| Memory | grows ~6-8 KB per transaction until the server is killed | no leak; DuckDB's block cache grows up to `duckdb_memory_limit`, plus the rows of the flush in progress (see Known limits) |
| Apply capacity on a stored backlog (8-core replica, fast disk) | ~6.1k tx/s with documented settings, ~10.6k tuned | ~120k tx/s (3M-transaction backlog, fresh tables, no queries); ~52-63k in paced replay on tables full of deleted rows |

In the earlier AWS runs the source could not hold more than ~41k tx/s live; the larger-source runs below reached higher rates. These are observations for those workloads and hardware, not universal current capacity limits.

On the slow disk (125 MB/s) a compaction by plain copy and swap (item 6) stops the applier for 15-30 s per 10M-row table. Online compaction (item 8) cuts the longest pause to ~3 s; one 15 s pause was seen in the first 24 online compactions and none in the 97 after them (see Known limits).

The bottlenecks in these runs were the source (~80k tx/s of the 4-row-change mix on 96 vCPU, ~130k of single-update transactions), and on the replica the applier's single ordered flush, slowed by deleted rows still stored in the tables.

### Reading tx/s numbers

A transaction is not a fixed amount of work. A tx/s rate depends on how many rows each transaction changes and on the source machine, so rates from different workloads can't be compared. Only writes reach the replica: a sysbench `oltp_read_write` transaction with selects on has ~18 statements but only 4 row changes in the binlog.

| Workload | Machine | Rate |
|---|---|---|
| 1 UPDATE per transaction | 96 vCPU source | ~130k tx/s, source limit |
| 4-row-change mix (selects off) | same 96 vCPU source | ~80k tx/s, source limit |
| `oltp_read_write` with selects on (the DBTrail mix) | same 96 vCPU source | ~34k tx/s, source limit |
| UPDATE of 10 rows per transaction | 96 vCPU source, 16 vCPU replica, 4 query streams | ~29k tx/s = ~290k row changes/s, the replica fell behind |
| `oltp_read_write` with selects on | 8 vCPU arm source, 3000 IOPS disk | ~1.6k tx/s, source limit |

In the live runs with 1 to 4 row changes per transaction the source was the limit and the replica applied everything. To see the replica's own speed, let a backlog build up and time how fast it drains:
- 8 vCPU arm replica (m7g.2xlarge): ~38-39k tx/s of `oltp_read_write` with selects on. This is a lower bound, since applying waited on the binlog download.
- 8 vCPU x86 replica (r7a.2xlarge), apply held until the backlog was downloaded: ~370k single-update tx/s with 4 query streams running (~544k without queries), and ~108k tx/s of the 4-row-change mix with 4 query streams running (~430k row changes/s).

For the replica, row changes per second is the better measure.

### The DBTrail HTAP benchmark, repeated on the same hardware

The public [DBTrail benchmark](https://github.com/dbtrail/dbtrail/blob/main/docs/benchmarks/htap-mariadb-proxysql.md#5-the-duckdb-engine-replica) puts a DuckDB replica behind ProxySQL 3.1.12: the application writes to the source, three reporting queries (R1, R2, R3) go to the replica. Its replica is MariaDB 11.4 with the DuckDB engine fed by ordinary MariaDB replication, not by a CDC plugin, and it applied only 29-30 tx/s while the reports ran. We repeated it with this branch on the same machines: source and replica m7g.2xlarge (8 vCPU arm), client m7g.xlarge, gp3 3000 IOPS / 125 MB/s, MariaDB 13.2.1 on both, sysbench `oltp_read_write` with selects on, 8 tables of 10M rows, 16 threads, ProxySQL 3.1.12. Each row is one run of 300 s unless stated.

| Setup | Writes, tx/s | App p95 | Replica applied, tx/s | Replica data age, mean / max | Reports R1 / R2 / R3, mean |
|---|---|---|---|---|---|
| Reports on the source InnoDB, no replica (the problem the replica solves) | 398 | 21.3 s | - | - | 147 s / 194 s / did not finish |
| Article: reports on its DuckDB replica (MariaDB 11.4, ordinary replication) | 400 | 12.5 ms | 29-30 | grows without bound | 0.2 / 0.1 / 0.3 s |
| This branch: reports on the replica | 401 | 8.3 ms | 401 | 0.4 / 2 s | 0.1 / 0.1 / 0.3 s |
| This branch: no rate limit, 64 threads, reports on the replica, 1 hour | 1,590 (source CPU 85 %, its limit) | 98 ms (64 threads on a saturated source, not the replica) | 1,590 | 0.4 / 2 s | 0.1 / 0.03 / 0.3 s, 17,343 runs each, 0 errors |

The first row does not use the DuckDB plugin at all. It is slower than the article's same row (p95 16.8 s, reports 72 / 79 / 148 s); the source here runs MariaDB 13.2.1, the article's 10.11. The replica's memory grew from 3.8 to 10.2 GB over the hour: `duckdb_memory()` shows it is DuckDB's cache of table blocks, capped by `duckdb_memory_limit` (16 GiB on this replica).

CH-benCHmark on the same machines (go-tpc, 100 warehouses; TPC-C on the source, the 22 analytical queries sent by ProxySQL to the replica; 300 s, one run each):

| Setup | tpmC | Replica applied, tx/s | Data age, mean / max | Replica CPU | Analytical queries |
|---|---|---|---|---|---|
| 16 TPC-C threads, 2 query streams on the replica | 45,671 | ~1,100 | n/a | ~70 % | all 22 ran; Q15 and Q18 failed, most took 0.1-2 s |
| 16 TPC-C threads, 2 query streams on the source, no replica | 31,704 | - | - | - | only Q1-Q3 finished, 2-5 min each |
| 64 TPC-C threads, 4 query streams on the replica | 57,198 | ~1,700 | 4.9 / 25 s (4 query streams saturate the 8 vCPU replica; caught up 13 s after the load) | ~85 % | all 22 ran; Q2, Q10, Q18, Q21 failed |
| 64 TPC-C threads, no queries | 61,111 | ~2,000 | 0.8 / 3 s | ~16 % | - |

With 4 query streams the 8 vCPU replica is CPU-bound: queries and applying share the cores and data age rises to seconds, then catches up when the queries stop. The CH-benCHmark Q15 runs `CREATE OR REPLACE VIEW`; when it ran on the source, the replica stopped (see Known limits).

On a 96 vCPU source (m7i.24xlarge) and a 16 vCPU replica (r7a.4xlarge) the same `oltp_read_write` with selects on reached ~34k tx/s at the source's limit; the replica applied all of it with and without the reports (data age 1.0-1.3 s mean).

After all runs the tables on the source and the replica had equal sha256 checksums (8 sysbench tables, 12 CH-benCHmark tables).

## What changed, by effect on speed

The order is approximate: some gains were measured live, others on a stored backlog, on different builds, mostly in single runs.

1. **Parallel staging and pipeline.** One thread did everything in sequence and was 91-94 % busy while the machine was mostly idle. Now several connections prepare parts of a batch at once, each into stage tables (in-memory DuckDB tables that hold a batch's rows until the flush) (`duckdb_cdc_inject_workers`). One transaction then writes them in order together with the position, so a batch is still applied whole. The next batch is prepared while the previous one commits (`duckdb_cdc_apply_pipeline`). Drain of a 3M-transaction backlog, one run per setting, on this branch before native decode and accumulate: 24.7k tx/s with one staging thread, 51.8-52.9k with 4 workers, 56.5k with 8 (that backlog was lighter than the others on this page, so only the ratio counts).

2. **`-O2` build.** Without an explicit build type the package compiled the plugin at `-O0`, while the bundled DuckDB was optimised. Live at 14k tx/s offered for 185 s, one run per build: the `-O2` build applied 14,065 tx/s with data age 3 s, the `-O0` build 10,781 tx/s with data age 36 s and falling behind (+30 % applied). The largest live gain.

3. **Native decode.** Row events went through the server as Base64 BINLOG statements, which cost about half of the applier's CPU. The plugin now decodes them straight into DuckDB data (`duckdb_cdc_native_decode`). Drain, two runs each: 45,662 against 37,879 tx/s (+20 %), and 95 against 144 µs of CPU per transaction (a third less). Tables with column types it does not know go through the BINLOG path, and so does any binlog row statement that also touches such a table (one statement can change several tables); the other tables of the batch stay native, so results are the same.

4. **Accumulate.** When the applier is free it commits every batch prepared meanwhile in one transaction (`duckdb_cdc_apply_accumulate`). Fewer commits, larger writes. Drain, means of two runs: 57,592 against 49,934 tx/s for fixed 32 MiB batches (+15 %). With native decode also on, the same comparison gave 105,112 against 47,418 tx/s (x2.2); that run was on a different build state, so it is not simply the two gains multiplied.

5. **Checkpoints no longer stop the applier.** DuckDB writes its log into the database file inside a commit, and nothing is applied until it ends. Live, one run each: pauses of 10.6 s at 8.4k tx/s and 16.8 s at 12k tx/s, and up to 47 s at 16k tx/s with a 2 GiB checkpoint threshold. Now a background thread starts the checkpoint when the log reaches a size (`duckdb_cdc_checkpoint_wal_bytes`). That thread keeps a small write transaction of its own open meanwhile, which makes DuckDB run a concurrent checkpoint that does not block the applier.

6. **Compaction of deleted rows.** Each update is a delete plus an insert, and deleted rows stay in the table. The concurrent checkpoint never removes them, and the flush's DELETE scans them too, so the flush gets slower and the file grows (in a live run without compaction the time per batch rose from 268 to 455 ms, +70 %). From time to time one table is copied without deleted rows and swapped in, in one transaction between batches (`duckdb_cdc_vacuum_swap`, `_every`). Each swap stops the applier: 3-17 s per 10M-row table on the fast disk, 15-30 s on the slow one (item 8 removes most of that). Use it whenever the background checkpoint is on: without it a long run gets slower and the file grows.

7. **Small fixes.** Faster spool reads (drain of a 3M-transaction backlog, means of 3 runs: 39,378 to 40,903 tx/s, +3.9 %); an update that keeps its key stages one row less; the per-connection temporary table of staged rows is created in one statement.

8. **Online compaction** (`duckdb_cdc_vacuum_online`, off by default). On a slow disk, copying a 10M-row table stopped the applier for 15-30 s. Now a separate thread copies the table from a fixed snapshot, then the applier replays only the keys changed meanwhile and swaps. The swap itself took 0.14 s. In a drain with one compaction on the slow disk (two runs per method) the longest pause was ~3 s instead of ~31 s, and the drain was 4-7 % slower than with the plain copy and swap. If the table definition changes, the table is truncated or the row counts differ, the attempt is dropped and retried later. The copy is committed one row group at a time; otherwise DuckDB could write the whole table into its log at once and stall for seconds.

9. **FSST compression can be turned off** (`duckdb_disabled_compression_methods`). Checkpoints spent ~75 % of their CPU in FSST, ~10 s per checkpoint. With it off a checkpoint burst is ~4 s of CPU, at the price of more bytes written.

10. **Faster CRC32 and Base64.** At `-O0` they took 25 % and 13 % of the applier's CPU (perf, 25 s at 10k tx/s live). With `-O2` no visible live gain, kept as cheap.

11. **Checkpoint timer** (`duckdb_cdc_checkpoint_max_interval_ms`, off by default). With N ms set, the background thread also starts a checkpoint when N ms have passed since the last one and the DuckDB log is not empty. Commits that bypass the log (large batches) can keep the log small for a long time, so checkpoints and compactions become rare and the file grows. Measured on AWS (source m7i.24xlarge, 96 vCPU; replica r7a.4xlarge, 16 vCPU) with 30,000 tx/s of 10-row updates offered and 4 query streams, 1200 s per run, one run per setting and two without the timer:

    | timer | applied tx/s | file after the run | compactions |
    |---|---|---|---|
    | off | 28.9k | 74-78 GB | 5-7 |
    | 15 s | 26.7k | 59 GB | 15 |
    | 5 s | 26.4k | 40 GB | 24 |

    The file stays smaller, but apply speed drops ~8 %. The first 5 minutes are equal; the loss builds up in the later minutes, as the extra compactions add up. The cost is the compactions, not the checkpoints (1.2-2.7 s each, in the background). Compaction follows the checkpoint count: without online compaction every `duckdb_cdc_vacuum_every`-th background checkpoint is a compaction; with online compaction a copy starts after `duckdb_cdc_vacuum_every` background checkpoints since the last compaction ended. So more checkpoints mean more compactions, and each one pauses the applier. Leave it off unless file size matters more than that; if it does, try 15 s or longer first, and only together with `duckdb_cdc_vacuum_swap` and `duckdb_cdc_vacuum_every`.

### Stability and tools (no speed effect)

12. **Memory leak fixed.** The applier runs its statements through a local server connection, and that path parses into a memory pool that is never freed. Memory grew until the server was killed. The pool is now freed after each statement. The fix touches server internals, so the plugin refuses to load on another server version or build flavour.

13. **A long query on the replica no longer blocks checkpoints.** The stream position was saved with UPDATE. In DuckDB an UPDATE keeps a lock while any older snapshot is open, so with one long reader every checkpoint failed and the log grew to gigabytes. The position is now saved as DELETE plus INSERT, which needs no such lock. The small position table collects one deleted row per commit, so it is compacted from time to time. The table the checkpointer needs is created at start-up, because creating it under an open reader blocked checkpoints the same way.

14. **Tools.** `duckdb_cdc_apply_hold` receives without applying, to time a stored backlog. `duckdb_cdc_reader_max_tps` releases a backlog at a fixed rate (paced replay). Status counters for the flush phase and for compaction.

## Local full-OLTP observation, 2026-12-06

A separate isolated run on MariaDB 13.2.2 / Intel i7-13700H used a real mydumper/myloader snapshot of 8 × 100,000 rows, then standard `oltp_read_write` with SELECTs, 32 clients, 20 s warm-up and 120 s measurement. Requested input was 4000 TPS; achieved sysbench throughput was **3825.45 TPS**, not a validated sustained 4000-TPS result. This is not directly comparable to the historical AWS/backlog numbers above.

With explicit user approval the source used `sync_binlog=0`, `innodb_flush_log_at_trx_commit=1` and 2 GiB redo. Source-only controls with `sync_binlog=1` also fell behind; enlarging redo alone did not resolve that limitation. Do not treat the relaxed source binlog durability as the same configuration or as power-loss validation.

At the achieved load, 1200 control transactions had source-confirmation-to-replica-observation latency p50 **483 ms**, p95 **711 ms**, p99 **789 ms**, max **1332 ms**. Confirmation was completion of autocommit INSERT plus a CLI marker SELECT, not an internal COMMIT timestamp; observation polled every 20 ms. Source-call-to-observation p99 was **802 ms**. The integer-second plugin age metric was often UNKNOWN and was not used for these percentiles.

Drain wait after fixing P1 was **0.305 s**. Full ordered hashes of eight workload tables plus the probe table matched, as did the durable checkpoint. One background checkpoint completed without error; table compaction did not run in this short window. There were 9282 handled source retry errors 1020 in the measured window, with explicit ROLLBACK. A DuckDB shutdown warning, `Internal memory accounting error of -12115888 bytes`, remains undiagnosed; the servers exited 0. Results: `/tmp/cdc-plugin-x2b1ev0j/analysis.json` and `performance-summary.json`, status `source_limited_data_verified`.

This used a retained temporary runner, not a change to `cdc_benchmark.py` or its 2000-TPS safety cap. Source and target shared a host; this is neither an 80M-row gate nor proof of maximum replica throughput.

## Spool, decode and merge changes, measured locally

A later round of work changed the spool, the event decoder and the merge:

- The applier no longer re-reads the pending batch on every wake-up; it asks the spool's in-memory index how many bytes are pending.
- The spool writes a group with one write and reads a range with one read, and its mutex is no longer held across fsync and file reads. CRC32 uses zlib for inputs of 256 bytes or more.
- Event decoding caches the format event and avoids per-event copies, and the next batch is decoded while the workers inject the current one.
- A table the native decoder cannot read sends only its own statements through BINLOG, not the whole batch.
- The native path no longer writes stage tables. Decoded rows stay in memory per table and worker; the merge picks the last row of every key in C++, deletes the old rows through one keys table per target, and appends the winners with DuckDB's public `Appender`. Text key columns with a collation are compared by their bytes. Rows from the BINLOG path still use stage tables.

Local drain numbers (200k-260k tx/s) are on 8 x 200,000-row tables on a desktop and are not comparable to the AWS numbers above.

Setup of the local measurements:

- AMD Ryzen 7 5800X3D desktop, 8 cores and 16 threads, 62 GB, ext4 on LVM (fsync is real). Other work shared the machine, so differences under about 10 % are noise.
- MariaDB 13.2.1 for source and target, DuckDB v2.0.1 unpatched, sysbench 1.0.20, RelWithDebInfo builds.
- Source: 8 GB buffer pool, `innodb_flush_log_at_trx_commit=0`, `sync_binlog=0`, ROW binlog with FULL images, TLS to the reader. Target: the recommended settings below with `duckdb_max_threads=0`.
- Drain: a stored backlog of 1.11M transactions (the 4-row-change mix, 32 threads for 60 s) applied onto fresh tables of 8 x 200,000 rows. DECIMAL fixture: the same with a `DECIMAL(10,2)` column on one table (1.21M transactions). Insert fixture: `oltp_insert` (3.91M transactions). Live: 15,000 tx/s for 60 s to a replica that has caught up.
- Every build was run in interleaved order, 4 to 5 runs each, medians. Target table hashes equalled the source after every drain run.

The first six rows and the "All of the above" row come from one session, each build on top of the previous one. The BINLOG-fallback and in-memory rows come from a second session with their own fixtures and baselines, so their numbers don't continue that chain.

| Change | Drain or live result |
|---|---|
| No re-read of the pending batch | live CPU per transaction 80.7 to 61.8 µs (-23 %); drain unchanged |
| zlib CRC32 | checksum 2.15 to 5.14 GB/s in the microbenchmark; no effect on drain or live |
| One write and one read per spool range | drain +11 % (131,917 to 146,155 tx/s) |
| Spool mutex out of fsync and reads | drain 146,155 to 151,350 tx/s, inside the noise; no effect on live |
| Decoding without per-event copies | drain +8 % (151,350 to 163,150 tx/s) |
| Decode the next batch while the workers inject | drain +39 % (163,150 to 226,160 tx/s); live unchanged |
| BINLOG fallback per table | DECIMAL fixture 94,652 to 211,705 tx/s, CPU 53.2 to 22.4 µs per transaction; no change when every table is native |
| Winners picked in memory | 4-row-change mix 227,110 to 257,482 tx/s, CPU 17.5 to 7.0 µs; insert-only 454,082 to 606,355 tx/s, CPU 6.1 to 3.0 µs |
| All of the above | drain 128,607 to 234,699 tx/s, CPU 22.6 to 7.6 µs; live CPU 80.7 to 28.9 µs, data age p50 1 s |

Other local checks:

- Memory of in-memory rows (`memory` scenario in `mysql-test/duckdb/cdc_staged_apply_integration.py`: 20 tables of 500 rows, `duckdb_cdc_accumulate_bytes` 64 KiB, three rounds): peak RSS 217-219 MB, no growth between rounds.
- Unit targets, the integration scripts and fifteen staged-apply scenarios under AddressSanitizer and UndefinedBehaviorSanitizer pass.

## Recommended settings

```
duckdb_cdc_inject_workers = 4
duckdb_cdc_apply_pipeline = ON
duckdb_cdc_apply_accumulate = ON
duckdb_cdc_native_decode = ON
duckdb_cdc_checkpoint_wal_bytes = 268435456      # 256 MiB
duckdb_cdc_checkpoint_max_interval_ms = 0        # off; see item 11
duckdb_checkpoint_threshold = 17179869184        # 16 GiB, so DuckDB does not checkpoint inside a commit
duckdb_cdc_vacuum_swap = ON
duckdb_cdc_vacuum_every = 4
duckdb_cdc_vacuum_min_dead_percent = 10          # default
duckdb_cdc_vacuum_max_table_rows = 20000000      # default
duckdb_cdc_vacuum_online = ON                    # slow disk: longest pause ~3 s instead of 15-30 s; compared only there
duckdb_cdc_vacuum_copy_rows_per_sec = 0          # default, no limit
duckdb_cdc_batch_bytes = 33554432                # 32 MiB
duckdb_cdc_batch_timeout_ms = 200
duckdb_disabled_compression_methods = dict_fsst,fsst
```

This is a database-mode tuning profile, not the plugin defaults or an initial-load profile. Set exactly one of `duckdb_cdc_database` and `duckdb_cdc_include_tables`. The active combination of `include_tables` with background checkpoint + `vacuum_swap`/`vacuum_every` is rejected; do not copy this profile unchanged into a filtered stream. Online compaction requires database mode, background checkpoints, swap/every settings, and staged apply (`inject_workers > 1` or pipeline); otherwise it falls back to copy-and-swap.

The background checkpoint should only be used together with compaction: without it a long run gets slower and the file grows. The source must send ROW events with `binlog_row_image=FULL`. `apply_hold` is a backlog measurement control, not a safe bootstrap barrier: use the [manual](cdc-mydumper-snapshot.md) or [helper](cdc-sysbench-bootstrap.md) workflow with CDC OFF throughout initial loading.

`duckdb_max_threads`: default 0 uses the available hardware threads. A colleague reported replication falling from about 100k to 50k tx/s under overload and limited DuckDB to 7 threads. Recorded backlog drains did not reproduce this: settings 0, 15, 14, 12 and 8 on 16 logical CPUs, and 0, 8, 7, 6 and 4 with the target pinned to 8 logical CPUs, had no clear difference within noise (medians 228k to 258k tx/s, 6.6 to 7.4 CPU microseconds per transaction). See [experiment 11](cdc-speed-plan.md#experiment-11-duckdb-thread-limit).

A separate recorded local experiment ran a 10 million row aggregation next to live replication at 15,000 tx/s. At all hardware threads minus one and minus two, query time was 1.02 to 1.06 times the all-threads baseline; replication age p50 stayed at 1 s, p99 was 3 to 7 s on a shared machine whose load average reached 22. Analytics-only runs with half the threads cost 7 %, and a quarter cost about 1.9 times. These are the results recorded in [Threads and analytics](cdc-speed-plan.md#threads-and-analytics-local-relative-numbers), not a new measurement made while reconciling this document.

The earlier busy-process control was different from the analytical-query experiment: with live replication at 15,000 tx/s and eight busy processes on the eight logical CPUs assigned to the target, recorded age stayed at 1 s and CPU per transaction at about 28 to 30 microseconds, as without the busy processes.

Neither local experiment reproduced the colleague's 100k-to-50k saturation case. The separate AWS measurements below show a benefit from limiting threads for their workload, but do not establish a universal reservation rule. Leaving one or two hardware threads free where other work shares the machine remains a precaution, not a validated capacity guarantee. Express the setting as a number of threads, not a percentage of cores.

New variables on this branch, with their defaults:

| Variable | Default | What it does |
|---|---|---|
| `duckdb_cdc_inject_workers` | 1 | connections that stage a batch in parallel (1 disables) |
| `duckdb_cdc_apply_pipeline` | OFF | stage the next batch while the previous one commits |
| `duckdb_cdc_apply_accumulate` | OFF | commit every batch staged so far in one transaction |
| `duckdb_cdc_accumulate_bytes` | 512 MiB | staged statement bytes at which staging waits for the running flush |
| `duckdb_cdc_native_decode` | OFF | decode row events in the plugin instead of BINLOG statements |
| `duckdb_cdc_checkpoint_wal_bytes` | 0 | log size at which the background checkpoint runs; 0 leaves checkpoints to DuckDB |
| `duckdb_cdc_checkpoint_max_interval_ms` | 0 | also checkpoint after this many ms if the log is not empty; 0 is off |
| `duckdb_cdc_vacuum_swap` | OFF | compact by copying one table and swapping it in |
| `duckdb_cdc_vacuum_every` | 0 | compaction cadence in background checkpoints; 0 never, 1 counts as 2 |
| `duckdb_cdc_vacuum_min_dead_percent` | 10 | compact only a table whose deleted rows are at least this share; highest share first |
| `duckdb_cdc_vacuum_max_table_rows` | 20000000 | never compact a larger table (0 no limit); also skipped while free disk is under twice its size |
| `duckdb_cdc_vacuum_online` | OFF | copy the table in a background thread, swap between batches |
| `duckdb_cdc_vacuum_copy_rows_per_sec` | 0 | rate limit of the online copy; 0 no limit |
| `duckdb_cdc_apply_hold` | OFF | receive into the spool without applying |
| `duckdb_cdc_reader_max_tps` | 0 | release at most this many source transactions per second; 0 no limit |
| `duckdb_disabled_compression_methods` | empty | DuckDB compression methods to disable for new row groups |

In separate AWS measurements on the 8-core replica next to 4 aggregation streams, a backlog drained in 41 s instead of 56 s (27 % less time) with `duckdb_max_threads=4` instead of 0, and live at 80k tx/s of the 4-row-change mix 2 to 4 threads applied 73-77k tx/s against 59-64k with 0. These workload-specific observations do not change the default-0 hardware-thread semantics or the local results above.

## Where the time goes

The replica's flush is one DuckDB transaction for one or more batches: a DELETE of the old rows of every changed key, an insert of the new rows, and the position write. How DuckDB 2.0.1 runs it:

- **Commit.** The commit holds the database's log lock to the end, so one writing transaction commits at a time per database file. Appended rows are copied from the transaction's private storage into the table, unless the transaction appended whole row groups and deleted none of its own new rows (then the row groups are moved and only block pointers are logged). There is no group commit.
- **Deletes in the log.** A delete writes one log record per touched 2,048-row vector, each with its own serializer and checksum, so scattered deletes in a large table cost thousands of small records per commit.
- **The DELETE.** With no index, the DELETE scans the key column of the whole table, deleted rows included. A vector's delete state is a constant, a bitmask or an array of 2,048 ids; a new delete in a masked vector expands it to the array.
- **Checkpoints.** While a checkpoint writes a table it holds that table's lock, so a DELETE or commit-time append on it waits (removed on DuckDB `main` by PR #25988). Deleted rows are removed only by a full checkpoint with no older snapshot and no open writing transaction, which the checkpoint thread's own open transaction prevents by design; hence the compaction. An in-place UPDATE holds the database-wide checkpoint lock while an older snapshot needs it, which is why the position is never updated in place.

## Known limits

- Rows of the native path are held in memory until their flush ends, outside DuckDB's memory limit and not counted by `duckdb_cdc_accumulate_bytes`, which counts statement bytes. The memory grows with the number of tables touched: every table, worker and batch starts a buffer of 128 rows that doubles up to 2,048 rows, about 8 KB for a sysbench row at first. A flush that touches many small tables, or many batches accumulated into one flush, can therefore use far more memory than the size of its binlog suggests. Before this change the rows were in DuckDB tables that could spill to disk.
- With `duckdb_cdc_apply_hold` on, a batch that was already handed to the workers stays staged and uncommitted until the hold ends; before, its commit had been started. It is replayed from the spool if the server stops.
- `duckdb_cdc_native_fallbacks` now counts batches in which at least one statement went through BINLOG, not only batches that went wholly through BINLOG.
- With a case- or accent-insensitive collation on a key column (for example `utf8mb4_spanish_ci`, which DuckDB maps to `NOCASE.NOACCENT`) two keys that MariaDB keeps apart can be equal for DuckDB. The in-memory merge compares text keys by bytes: it keeps both rows and changes only the row that was changed on the source. The BINLOG path, and the path taken when a table has both native and BINLOG rows in one flush, compare with the DuckDB collation and keep only the last of such rows.
- When source and target differ in table-name case (`lower_case_table_names`), the native plan does not match and the table goes through BINLOG. Not tested with two such servers.
- One 15 s apply pause was seen in the first 24 online compactions on the slow disk and not in the 97 after them. The row group commits remove the one mechanism that was found for such pauses; whether that was the cause is not proven.
- With a reader holding an old snapshot, the first compaction swap still makes later checkpoints fail until the reader ends. No data is lost; the DuckDB log grows meanwhile.
- Online compaction was compared with the older copy-and-swap only on the slow disk, on an earlier version. With the in-memory merge it was checked on a 5M-row table, twice under churn (data equal to the source, no leftover copy), not on 10M rows or more under a live sysbench load.
- Live rates above ~80k tx/s of the 4-row-change mix (~130k single-update tx/s) could not be tested: the source could not deliver them.
- The spool, decode and merge changes were measured one by one only on the local desktop. The zlib CRC32 and the spool mutex change showed no effect there.
- Not measured: a compaction cadence that does not depend on the checkpoint count.
- DDL that is not about tables (for example `CREATE VIEW`) on a replicated database stops the replica with `unsupported CDC DDL`, and there is no setting to skip it. Recovery is a new snapshot with a new stream name and an empty spool. Run such DDL on the source with `SET sql_log_bin=0`, or keep views in a database that is not replicated.

## Things not to break

- The flush of all batches and the position write are one DuckDB transaction.
- The position is never written with UPDATE.
- A spool record is visible to the applier only after it is durable.
- Engine and CDC plugin check each other's API version and refuse a mismatch; build them together. Current ABI/tag is 9 (`duckdb_plugin_api.h`), including the checkpoint timer integration, despite the legacy `*_v1` struct names.
- Test hooks (`DUCKDB_CDC_TEST_HOOKS`) are off in product builds.
- No compactions back to back: ordinary checkpoints must run between them.

## How to measure

`mysql-test/duckdb/speed-bench/drain.py` runs a source and a target server on this machine (`/usr/sbin/mariadbd`, sysbench, and the TLS files of the MariaDB test package are needed) and must run as root. The `new` variant uses `build/ha_duckdb.so` and `build-cdc/duckdb_cdc.so`; any other variant is given as `name|engine.so|cdc.so`, built from its own commit. Results are written as JSON under `--root`.

Prepare the standard fixture (8 tables of 200,000 rows, 60 s of backlog from 32 threads):

```
sudo python3 mysql-test/duckdb/speed-bench/drain.py prepare --root /data/perf --tables 8 --rows 200000 --backlog-seconds 60 --load-threads 32
```

Add `--decimal-table` for the DECIMAL fixture or `--workload insert` for the insert fixture, each with its own `--root`; pass the same `--workload` to `drain`.

Drain the backlog, 5 interleaved runs per variant; table hashes are compared with the source after every run:

```
sudo python3 mysql-test/duckdb/speed-bench/drain.py drain --root /data/perf --runs 5 --variants 'base|/path/to/base/ha_duckdb.so|/path/to/base/duckdb_cdc.so,new'
```

Live load of 15,000 tx/s for 60 s to a replica that has applied the backlog:

```
sudo python3 mysql-test/duckdb/speed-bench/drain.py live --root /data/perf --rows 200000 --rate 15000 --seconds 60 --runs 3 --variants 'base|/path/to/base/ha_duckdb.so|/path/to/base/duckdb_cdc.so,new'
```

`drain.py threads --threads-list 0,15,14 --load --rows 200000 --rate 15000` times an aggregation over a 10M-row table at each `duckdb_max_threads` value, next to live replication with `--load`.

The spool and event code has a microbenchmark that needs no server:

```
S=$PWD/cdc; g++ -O2 -std=c++17 -msse4.2 -I$S mysql-test/duckdb/speed-bench/front.cc $S/spool.cc $S/events.cc $S/table_filter.cc -lz -o front
mkdir -p /tmp/opencode/bench/front
./front 300000
```

It prints microseconds per transaction for `AppendBatch`, `ReadAfter` and `DecodeEffects`, and checksum speeds. It writes its spool under a fixed `/tmp` path that must exist (see the source); the `mkdir` above creates it.

Rejected ideas, with their measurements, are in `docs/cdc-ideas-not-adopted.md`.
