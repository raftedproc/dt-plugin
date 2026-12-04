# CDC replica speed-up: what the branch `cdc-apply-speed` changes

The CDC replica is a MariaDB server with the DuckDB engine that copies a MariaDB source through its binlog. This branch makes it apply changes faster, removes long pauses and stops memory growth. Table contents and durability are unchanged: after a crash each batch is still applied exactly once.

This page is a short overview for people. Details are in the commit messages, the code and the tests (`mysql-test/duckdb/cdc_staged_apply_integration.py`).

## Result

Measured on AWS with sysbench (8 tables of 10M rows). Most numbers are single runs.

| | before (upstream plugin) | after (this branch) |
|---|---|---|
| Live load the replica keeps up with | ~5.6k tx/s with documented settings, ~10k tuned | ~40k tx/s, the most the source could deliver (applied 38.8k while the source delivered 39.9k) |
| Data age under live load | grows without bound above those rates | a few seconds |
| Memory | grows ~6-8 KB per transaction until the server is killed | flat |
| Apply capacity on a stored backlog (8-core replica, fast disk) | ~6k-10.6k tx/s | ~120k tx/s on fresh tables; ~52-63k when releasing an old backlog at a fixed rate |
| Longest apply pause on a slow disk (125 MB/s) | ~30 s per table compaction | ~3 s with online compaction (one comparison) |

Where the limit is now: the source (it could not hold more than ~41k tx/s live), and on the replica the single ordered flush, slowed by deleted rows still stored in the tables.

## What changed, by effect on speed

The order is approximate: some gains were measured live, others on a stored backlog, on different builds, mostly in single runs.

1. **Parallel staging and pipeline.** One thread did everything in sequence and was 91-94 % busy while the machine was mostly idle. Now several connections prepare parts of a batch at once (`duckdb_cdc_inject_workers`). One transaction then writes them in order together with the position, so a batch is still applied whole. The next batch is prepared while the previous one commits (`duckdb_cdc_apply_pipeline`). On a stored backlog: ~25k to ~52-57k tx/s.

2. **`-O2` build.** Without an explicit build type the package compiled the plugin at `-O0`, while the bundled DuckDB was optimised. With `-O2` the replica kept up with 14k tx/s (data age 3 s) where the `-O0` build fell behind (age 36 s). The largest live gain (+30 % applied at 14k).

3. **Native decode.** Row events went through the server as Base64 BINLOG statements, which cost about half of the applier's CPU. The plugin now decodes them straight into DuckDB data (`duckdb_cdc_native_decode`): +20 % on a backlog, a third less CPU per transaction. Column types it does not know send the whole batch through the old path, so results are the same.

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

## Recommended settings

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

The background checkpoint should only be used together with compaction: without it a long run gets slower and the file grows. The source must send ROW events with `binlog_row_image=FULL`.

## Known limits and open questions

- One 15 s apply pause was seen once in 24 online compactions on the slow disk and was not reproduced later. The row group commits remove the one mechanism that was found for such pauses; whether that was the cause is not proven.
- With a reader holding an old snapshot, the first compaction swap still makes later checkpoints fail until the reader ends. No data is lost; the DuckDB log grows meanwhile.
- Online compaction was compared with the older copy-and-swap only on the slow disk, on an earlier version.
- Live rates above ~41k tx/s could not be tested: the source could not deliver them.

## Things not to break

- The flush of all batches and the position write are one DuckDB transaction.
- The position is never written with UPDATE.
- Engine and CDC plugin check each other's API version and refuse a mismatch.
- Test hooks (`DUCKDB_CDC_TEST_HOOKS`) are off in product builds.
- No compactions back to back: ordinary checkpoints must run between them.

A rejected idea, deleting rows by row id instead of a table scan, is described in `docs/cdc-idea-delete-by-rowid.md`.
