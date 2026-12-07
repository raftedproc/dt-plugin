# CDC replica speed-up: what the branch `cdc-apply-speed` changes

The CDC replica is a MariaDB server with the DuckDB engine that copies a MariaDB source through its binlog. This branch makes it apply changes faster, removes long pauses and stops memory growth. Table contents and durability are unchanged: after a crash each batch is still applied exactly once.

This page is a short overview for people. Details are in the commit messages, the code and the tests (`mysql-test/duckdb/cdc_staged_apply_integration.py`).

## Result

Historical AWS measurements recorded for the speed-up commits, with sysbench (8 tables of 10M rows). Most numbers are single runs, not fresh validation of every subsequent source/API/package change. The separate local full-OLTP measurement below has a different workload and scale.

| | before (upstream plugin) | after (this branch) |
|---|---|---|
| Live load the replica keeps up with | ~5.6k tx/s with documented settings, ~10k tuned | ~40k tx/s, the most the source could deliver (applied 38.8k while the source delivered 39.9k) |
| Data age under live load | grows without bound above those rates | a few seconds |
| Memory | grows ~6-8 KB per transaction until the server is killed | flat |
| Apply capacity on a stored backlog (8-core replica, fast disk) | ~6k-10.6k tx/s | ~120k tx/s on fresh tables; ~52-63k when releasing an old backlog at a fixed rate |
| Longest apply pause on a slow disk (125 MB/s) | ~30 s per table compaction | ~3 s with online compaction (one comparison) |

In those AWS runs, the source could not hold more than ~41k tx/s live. On the replica the single ordered flush was slowed by deleted rows still stored in the tables. These are observations for that workload and hardware, not universal current capacity limits.

## What changed, by effect on speed

The order is approximate: some gains were measured live, others on a stored backlog, on different builds, mostly in single runs.

1. **Parallel staging and pipeline.** One thread did everything in sequence and was 91-94 % busy while the machine was mostly idle. Now several connections prepare parts of a batch at once (`duckdb_cdc_inject_workers`). One transaction then writes them in order together with the position, so a batch is still applied whole. The next batch is prepared while the previous one commits (`duckdb_cdc_apply_pipeline`). On a stored backlog: ~25k to ~52-57k tx/s.

2. **`-O2` build.** Without an explicit build type the package compiled the plugin at `-O0`, while the bundled DuckDB was optimised. With `-O2` the replica kept up with 14k tx/s (data age 3 s) where the `-O0` build fell behind (age 36 s). The largest live gain (+30 % applied at 14k).

3. **Native decode.** Row events went through the server as Base64 BINLOG statements, which cost about half of the applier's CPU. The plugin now decodes them straight into DuckDB data (`duckdb_cdc_native_decode`): +20 % on a backlog, a third less CPU per transaction. Tables with column types it does not know, and the statements that share a row statement with them, go through the old path; the other tables of the batch stay native, so results are the same.

4. **Accumulate.** When the writer is free it commits every batch prepared meanwhile in one transaction (`duckdb_cdc_apply_accumulate`). Fewer commits, larger writes: +15 % on a backlog. Together with native decode ×2.2; the two effects were not separated.

5. **Checkpoints no longer stop the applier.** DuckDB writes its log into the database file inside a commit, and nothing is applied until it ends: 10-17 s pauses, up to 47 s. Now a background thread starts the checkpoint when the log reaches a size (`duckdb_cdc_checkpoint_wal_bytes`). A helper transaction stays open during it, which makes DuckDB run a concurrent checkpoint that does not block the applier.

6. **Compaction of deleted rows.** Each update is a delete plus an insert, and deleted rows stay in the table. The concurrent checkpoint never removes them, and the flush's DELETE scans them too, so the flush gets slower and the file grows (per-batch time +70 % in 30 min). From time to time one table is copied without deleted rows and swapped in, in one transaction between batches (`duckdb_cdc_vacuum_swap`, `_every`). It costs a pause of a few seconds per table. Use it whenever the background checkpoint is on.

7. **Small fixes.** Faster spool reads (+3.9 % on a backlog); an update that keeps its key stages one row less; the delta table is created in one statement.

8. **Online compaction** (`duckdb_cdc_vacuum_online`, off by default). On a slow disk, copying a 10M-row table stopped the applier for 15-30 s. Now a separate thread copies the table from a fixed snapshot, then the applier replays only the keys changed meanwhile and swaps. The swap stops it for under a second; the longest pause seen was ~3 s. If the table changes shape, is truncated or the row counts differ, the attempt is dropped and retried later. The copy is committed one row group at a time; otherwise DuckDB could write the whole table into its log at once and stall for seconds. On a backlog it is ~6 % slower than the plain copy and swap.

9. **FSST compression can be turned off** (`duckdb_disabled_compression_methods`). Checkpoints spent most of their CPU in FSST. Small measured effect.

10. **Faster CRC32 and Base64.** They took 25 % and 13 % of the applier CPU at `-O0`. With `-O2` no visible live gain, kept as cheap.

### Stability and tools (no speed effect)

11. **Memory leak fixed.** The applier runs its statements through a local server connection, and that path parses into a memory pool that is never freed. Memory grew until the server was killed. The pool is now freed after each statement. The fix touches server internals, so the plugin refuses to load on another server version or build flavour.

12. **A long query on the replica no longer blocks checkpoints.** The stream position was saved with UPDATE. In DuckDB an UPDATE keeps a lock while any older snapshot is open, so with one long reader every checkpoint failed and the log grew to gigabytes. The position is now saved as DELETE plus INSERT, which needs no such lock. The small position table collects one deleted row per commit, so it is compacted from time to time. The table the checkpointer needs is created at start-up, because creating it under an open reader blocked checkpoints the same way.

13. **Tools.** `duckdb_cdc_apply_hold` receives without applying, to time a stored backlog. `duckdb_cdc_reader_max_tps` releases a backlog at a fixed rate. Status counters for the flush phase and for compaction.

## Local full-OLTP observation, 2026-12-06

A separate isolated run on MariaDB 13.2.2 / Intel i7-13700H used a real mydumper/myloader snapshot of 8 × 100,000 rows, then standard `oltp_read_write` with SELECTs, 32 clients, 20 s warm-up and 120 s measurement. Requested input was 4000 TPS; achieved sysbench throughput was **3825.45 TPS**, not a validated sustained 4000-TPS result. This is not directly comparable to the historical AWS/backlog numbers above.

With explicit user approval the source used `sync_binlog=0`, `innodb_flush_log_at_trx_commit=1` and 2 GiB redo. Source-only controls with `sync_binlog=1` also fell behind; enlarging redo alone did not resolve that limitation. Do not treat the relaxed source binlog durability as the same configuration or as power-loss validation.

At the achieved load, 1200 control transactions had source-confirmation-to-replica-observation latency p50 **483 ms**, p95 **711 ms**, p99 **789 ms**, max **1332 ms**. Confirmation was completion of autocommit INSERT plus a CLI marker SELECT, not an internal COMMIT timestamp; observation polled every 20 ms. Source-call-to-observation p99 was **802 ms**. The integer-second plugin age metric was often UNKNOWN and was not used for these percentiles.

Drain wait after fixing P1 was **0.305 s**. Full ordered hashes of eight workload tables plus the probe table matched, as did the durable checkpoint. One background checkpoint completed without error; table compaction did not run in this short window. There were 9282 handled source retry errors 1020 in the measured window, with explicit ROLLBACK. A DuckDB shutdown warning, `Internal memory accounting error of -12115888 bytes`, remains undiagnosed; the servers exited 0. Results: `/tmp/cdc-plugin-x2b1ev0j/analysis.json` and `performance-summary.json`, status `source_limited_data_verified`.

This used a retained temporary runner, not a change to `cdc_benchmark.py` or its 2000-TPS safety cap. Source and target shared a host; this is neither an 80M-row gate nor proof of maximum replica throughput.

### What the new work on this branch changes

Measured against the state of `origin/cdc-apply-speed` before this work, on one 16-thread desktop machine (Ryzen 7 5800X3D), applying a stored backlog onto fresh tables of 8 x 200,000 rows, 4 to 5 runs per build, table hashes equal to the source after every run. The conditions and the full tables are in `docs/cdc-speed-plan.md`.

- **Steps 1 to 6** (no re-read of the pending batch, zlib CRC32, one write and one read per spool range, the spool mutex out of fsync and reads, decoding without per-copy strings, decoding the next batch while the workers inject the current one): 124,436 to 226,048 tx/s on the write mix, and 80.7 to 56.9 microseconds of CPU per transaction under a live load of 15,000 tx/s.
- **Step 8, BINLOG fallback per table**: one table of eight with a DECIMAL column used to send the whole batch through BINLOG; now only its statements do. 94,652 to 211,705 tx/s (2.2 times) on that fixture.
- **Step 10, winners picked in memory**: the native path no longer writes stage tables. CPU per transaction 17.5 to 7.0 on the write mix and 6.1 to 3.0 on an insert-only stream (medians of 5 runs, the step before it to the step); 124,436 to 257,482 tx/s from the base of the branch to its final code (2.1 times), and 28.9 microseconds per transaction under the live load against 80.7. A run under AddressSanitizer and UndefinedBehaviorSanitizer over the unit tests, fourteen scenarios and the plugin test is clean.
- **Removed after measuring**: `duckdb_cdc_skip_insert_deletes` and the asynchronous drop of stage tables; neither changed throughput, and both added risk.

Per change, with the place where it was measured. All of it is local, on the machine above. The names in the last column: `drain` is the stored backlog of 1.11 million transactions applied onto fresh tables of 8 x 200,000 rows; `live` is 15,000 transactions per second for 60 seconds to a replica that has caught up; `front` is the microbenchmark of the spool and event code on tmpfs; the DECIMAL fixture is the same backlog with a `DECIMAL(10,2)` column on one of the eight tables (1.21 million transactions); the insert-only fixture is `oltp_insert` (3.91 million transactions). None of the numbers in this section was measured on AWS: the table at the top of the page is the AWS measurement of the earlier work. Steps 2 and 4 still need an AWS run before they are kept or dropped, and the others should be confirmed there before the page is published.

| Change | Result | Where measured |
|---|---|---|
| 1. No re-read of the pending batch | one pending-batch check 20.6 ms to 3.9 microseconds; live CPU per transaction 80.7 to 61.8 (-23 %); drain unchanged | microbenchmark, 11 MiB and 6,000 records; live at 15,000 tx/s; drain |
| 2. zlib CRC32 | Crc32 2.15 to 5.14 GB/s in the run of the step (2.36 to 5.3 in the baseline run); no effect on drain or live (within noise) | `front` microbenchmark on tmpfs; drain; live |
| 3. One write and one read per spool range | `AppendBatch` 3.62 to 1.60 and `ReadAfter` 3.48 to 1.64 microseconds per transaction; drain +11 % over the previous build | `front`; drain |
| 4. Spool mutex out of fsync and reads | no effect on drain (within noise) and on live | drain; live |
| 5. Decoding without per-event copies | `DecodeEffects` with filtering 2.79 to 2.27 and the legacy path 0.55 to 0.37 microseconds per transaction; drain +8 % over the previous build | `front`; drain |
| 6. Decode the next batch while the workers inject | drain +39 % over the previous build; live unchanged (within noise) | drain; live |
| 8. BINLOG fallback per table | one DECIMAL table of eight: 94,652 to 211,705 tx/s and 53.2 to 22.4 microseconds of CPU per transaction; no effect when every table is native (within noise) | DECIMAL fixture, drain; write mix, drain |
| 10. Winners picked in memory | 227,110 to 257,482 tx/s on the write mix (+13 %) and 17.5 to 7.0 microseconds per transaction; insert-only 454,082 to 606,355 tx/s (+34 %) and 6.1 to 3.0 microseconds; live CPU per transaction 80.7 to 28.9 from the base to the final code | drain; insert-only fixture; live |
| 9, removed | insert-only CPU 6.0 to 5.5 microseconds, rate within noise, nothing on the write mix | insert-only fixture; write mix |
| 10a, removed | no measurable effect on either fixture | drain; insert-only fixture |
| DuckDB WAL delete patch, not adopted | 10M-row table, 23,000 scattered deletes: commit 34.3-35.9 to 22.0-22.9 ms, log 408.8 to 181.6 KB; no effect on the 200,000-row drain | standalone DuckDB 2.0.1 (`walbench.cc`); drain |
| Experiment 11, `duckdb_max_threads` | 0, 15, 14, 12 and 8 threads on 16 cores and 0, 8, 7, 6 and 4 on 8 pinned cores: 228k to 258k tx/s and 6.6 to 7.4 microseconds, no difference | drain, local, with the target pinned in the second series |


```
duckdb_cdc_inject_workers = 4
duckdb_cdc_apply_pipeline = ON
duckdb_cdc_apply_accumulate = ON
duckdb_cdc_native_decode = ON
duckdb_cdc_checkpoint_wal_bytes = 268435456      # 256 MiB
duckdb_checkpoint_threshold = 17179869184        # 16 GiB, so DuckDB does not checkpoint inside a commit
duckdb_cdc_vacuum_swap = ON
duckdb_cdc_vacuum_every = 4
duckdb_cdc_batch_bytes = 33554432                # 32 MiB
duckdb_cdc_batch_timeout_ms = 200
duckdb_disabled_compression_methods = dict_fsst,fsst
duckdb_cdc_vacuum_online = ON                    # on slow disks; measured less on fast ones
```

This is a database-mode tuning profile, not the plugin defaults or an initial-load profile. Set exactly one of `duckdb_cdc_database` and `duckdb_cdc_include_tables`. The active combination of `include_tables` with background checkpoint + `vacuum_swap`/`vacuum_every` is rejected; do not copy this profile unchanged into a filtered stream. Online compaction requires database mode, background checkpoints, swap/every settings, and staged apply (`inject_workers > 1` or pipeline); otherwise it falls back to copy-and-swap.

The background checkpoint should only be used together with compaction: without it a long run gets slower and the file grows. The source must send ROW events with `binlog_row_image=FULL`. `apply_hold` is a backlog measurement control, not a safe bootstrap barrier: use the [manual](cdc-mydumper-snapshot.md) or [helper](cdc-sysbench-bootstrap.md) workflow with CDC OFF throughout initial loading.

`duckdb_max_threads`: with the default 0 DuckDB starts one thread per core, and a colleague saw replication fall from about 100k to 50k tx/s when the cores were overloaded and had to limit DuckDB to 7 threads. A backlog drain on fresh tables did not show this. Rates and CPU per transaction were the same, within the noise, with 0, 15, 14, 12 and 8 threads on 16 cores and with 0, 8, 7, 6 and 4 threads when the server was pinned to 8 cores (median 228k to 258k tx/s, 6.6 to 7.4 microseconds of CPU per transaction; experiment 11 of `docs/cdc-speed-research.md`). A 10 million row aggregation was then run next to live replication at 15,000 tx/s, with the thread count varied: at cores minus one and cores minus two the aggregation took 1.02 to 1.06 times its time at all threads, and the age of replication stayed at 1 s (p99 3 to 7 s on a machine whose load average reached 22). Half the threads cost the aggregation 7 %, a quarter 1.9 times. The experiment ran the drain alone for the thread count itself. It did not put an analytical query on the same server next to the replication, and it did not run a live mixed load, so the colleague's case is neither confirmed nor ruled out. What was tried with busy cores was a live run of 15,000 tx/s with eight busy processes on the eight cores the target was pinned to: age stayed at 1 s and CPU per transaction at about 28 to 30 microseconds, the same as without them. A large aggregation next to the live replication, with `duckdb_max_threads` at 0, cores minus one and cores minus two, is still to be measured. Until it is tested, leave one or two cores free as a precaution where other work shares the machine: set the thread count to the cores minus the cores to leave free, as a number of threads, not a share of the cores.

`duckdb_max_threads`: with the default 0 DuckDB starts one thread per core, and a colleague saw replication fall from about 100k to 50k tx/s when the cores were overloaded and had to limit DuckDB to 7 threads. A backlog drain on fresh tables did not show this. Rates and CPU per transaction were the same, within the noise, with 0, 15, 14, 12 and 8 threads on 16 cores and with 0, 8, 7, 6 and 4 threads when the server was pinned to 8 cores (median 228k to 258k tx/s, 6.6 to 7.4 microseconds of CPU per transaction; experiment 11 of `docs/cdc-speed-research.md`). A 10 million row aggregation was then run next to live replication at 15,000 tx/s, with the thread count varied: at cores minus one and cores minus two the aggregation took 1.02 to 1.06 times its time at all threads, and the age of replication stayed at 1 s (p99 3 to 7 s on a machine whose load average reached 22). Half the threads cost the aggregation 7 %, a quarter 1.9 times. The experiment ran the drain alone for the thread count itself. It did not put an analytical query on the same server next to the replication, and it did not run a live mixed load, so the colleague's case is neither confirmed nor ruled out. What was tried with busy cores was a live run of 15,000 tx/s with eight busy processes on the eight cores the target was pinned to: age stayed at 1 s and CPU per transaction at about 28 to 30 microseconds, the same as without them. A large aggregation next to the live replication, with `duckdb_max_threads` at 0, cores minus one and cores minus two, is still to be measured. Until it is tested, leave one or two cores free as a precaution where other work shares the machine: set the thread count to the cores minus the cores to leave free, as a number of threads, not a share of the cores.

This is a database-mode tuning profile, not the plugin defaults or an initial-load profile. Set exactly one of `duckdb_cdc_database` and `duckdb_cdc_include_tables`. The active combination of `include_tables` with background checkpoint + `vacuum_swap`/`vacuum_every` is rejected; do not copy this profile unchanged into a filtered stream. Online compaction requires database mode, background checkpoints, swap/every settings, and staged apply (`inject_workers > 1` or pipeline); otherwise it falls back to copy-and-swap.

The background checkpoint should only be used together with compaction: without it a long run gets slower and the file grows. The source must send ROW events with `binlog_row_image=FULL`. `apply_hold` is a backlog measurement control, not a safe bootstrap barrier: use the [manual](cdc-mydumper-snapshot.md) or [helper](cdc-sysbench-bootstrap.md) workflow with CDC OFF throughout initial loading.

## Known limits and open questions

- Rows of the native path are held in memory until their flush ends, outside DuckDB's memory limit and not counted by `duckdb_cdc_accumulate_bytes`, which counts statement bytes. The memory grows with the number of tables touched: every table, worker and batch starts a buffer of 128 rows that doubles up to 2,048 rows, about 8 KB for a sysbench row at first. A flush that touches many small tables, or many batches accumulated into one flush, can therefore use far more memory than the size of its binlog suggests. Before this change the rows were in DuckDB tables that could spill to disk.
- With `duckdb_cdc_apply_hold` on, a batch that was already handed to the workers stays staged and uncommitted until the hold ends; before, its commit had been started. It is replayed from the spool if the server stops.
- `duckdb_cdc_native_fallbacks` now counts batches in which at least one statement went through BINLOG, not only batches that went wholly through BINLOG.
- With a case- or accent-insensitive collation on a key column (for example `utf8mb4_spanish_ci`, which DuckDB maps to `NOCASE.NOACCENT`) two keys that MariaDB keeps apart can be equal for DuckDB. The in-memory merge compares text keys by bytes: it keeps both rows and changes only the row that was changed on the source. The BINLOG path, and the path taken when a table has both native and BINLOG rows in one flush, compare with the DuckDB collation and keep only the last of such rows.
- One 15 s apply pause was seen once in 24 online compactions on the slow disk and was not reproduced later. The row group commits remove the one mechanism that was found for such pauses; whether that was the cause is not proven.
- With a reader holding an old snapshot, the first compaction swap still makes later checkpoints fail until the reader ends. No data is lost; the DuckDB log grows meanwhile.
- Online compaction was compared with the older copy-and-swap only on the slow disk, on an earlier version.
- Live rates above ~41k tx/s could not be tested: the source could not deliver them.

## Things not to break

- The flush of all batches and the position write are one DuckDB transaction.
- The position is never written with UPDATE.
- Engine and CDC plugin check each other's API version and refuse a mismatch. Current ABI/tag is 5 (`duckdb_plugin_api.h`), despite the legacy `*_v1` struct names.
- Test hooks (`DUCKDB_CDC_TEST_HOOKS`) are off in product builds.
- No compactions back to back: ordinary checkpoints must run between them.

Two rejected ideas, deleting rows by row id instead of a table scan and combining DuckDB's write-ahead log delete records, are described with their measurements in `docs/cdc-ideas-not-adopted.md`.
