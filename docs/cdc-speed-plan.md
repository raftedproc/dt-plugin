# CDC apply speed: work plan

This is the plan to execute. The reasons, measurements and references are in `docs/cdc-speed-research.md`; idea names like P2 refer to its section 6. Read that file's sections 0, 1 and 6 before starting.

If you are told "work by the plan": do the steps in order, one commit per step, and stop at the points marked **STOP**.

## Rules for the whole plan

1. **Branch.** All code is on `origin/cdc-apply-speed`. Create `cdc-apply-speed-2` from it and work there. Do not work on `repl`.
2. **One step, one commit.** Finish a step (code, tests, measurement, progress line) before starting the next.
3. **Do not break these** (from `docs/cdc-apply-speed-changes.md`):
   - the flush of all batches and the position write are one DuckDB transaction;
   - the position is never written with UPDATE;
   - a spool record is visible to the applier only after it is durable;
   - test hooks (`DUCKDB_CDC_TEST_HOOKS`) stay off in product builds;
   - engine and CDC plugin check each other's API version.
4. **Code style.** Match the surrounding code. Add no comments. Do not refactor code a step does not need.
5. **Tests.** Never weaken or delete a test to make it pass. If a step changes behaviour a test asserts, say so in the commit message.
6. **Commits.** Author and committer: Aleksei Bukhalov <33004359+liqlos@users.noreply.github.com>. No co-author or generated-by lines. Do not push unless asked.
7. **Numbers.** Report every measurement as a ratio to the baseline of the same session, next to the raw value. The machine is shared and noisy: run each measurement at least 5 times and report the median. Do not compare with numbers from another day.
8. **When to stop and ask.** Stop if a step needs a spool format change, a DuckDB patch, a change of what a setting means, or if a test fails for a reason you cannot explain within the step.
9. **Progress.** After each step, add one line to the table at the end of this file: step, commit, measurement before and after, tests run.

## Step 0. Set up and record the baseline

1. Build the CDC plugin and its unit tests the way `CLAUDE.md` describes (`cmake -S cdc -B build-cdc && cmake --build build-cdc -j 4`; unit targets are excluded from the default build and must be built by name).
2. Run the unit tests that cover the code this plan touches and record that they pass: `duckdb_cdc_spool_test`, `duckdb_cdc_spool_group_test`, `duckdb_cdc_events_test`, `duckdb_cdc_filter_events_test`, `duckdb_cdc_table_filter_test`.
3. Build the front benchmark and record its output as the baseline:

       mkdir -p /tmp/opencode/bench/front && cd /tmp/opencode/bench/front
       cp <repo>/mysql-test/duckdb/speed-bench/front.cc .
       S=<repo>/cdc; g++ -O2 -std=c++17 -msse4.2 -I$S front.cc $S/spool.cc $S/events.cc $S/table_filter.cc -lz -o front
       ./front 300000

   It prints microseconds per transaction for `AppendBatch`, `ReadAfter` and `DecodeEffects`, and checksum speeds. Reference values from the research session: 3.54, 3.25, 3.13 (filtered), 0.56 (legacy).
4. If the build or a test fails before any change, **STOP** and report.

Steps 1 to 6 are measured with this benchmark. Steps that it cannot measure say how to check them.

## Step 1. Stop re-reading the pending batch (P2)

- **Files:** `cdc/plugin.cc` (`Run()`, `Pause()`, the reader's `append` lambda), `cdc/spool.cc`, `cdc/spool.h`.
- **Change:**
  1. Add to `Spool` a method that returns, from the in-memory index only, the number of bytes of records after a given sequence, capped at a limit, and whether the cap was reached. No file reads.
  2. In `Run()`, call it before `ReadAfter`. If the pending bytes are below `batch_bytes` and `batch_timeout_ms` has not passed and the reader is running, do what the `BATCH_WAIT` branch does now, without reading records. Call `ReadAfter` only when the batch will be applied.
  3. In the reader, remove the `wake.notify_all()` that runs after every finished transaction. Keep the one in `flush_group()`.
- **Keep:** the timeout rule (a partial batch is applied after `batch_timeout_ms`), the full-batch rule, and the empty case (`Settle`, `reclaim`).
- **Tests:** `duckdb_cdc_spool_test` (add a case for the new method: empty, partial, capped), then `python3 -B mysql-test/duckdb/cdc_batch_ready_integration.py` and `cdc_spool_group_integration.py` if a server is available as `CLAUDE.md` describes. If no server is available, say so in the progress line.
- **Done when:** in `Run()` there is no path that reads records and then drops them.

## Step 2. Faster checksum without a format change (P3 item 2, first half)

- **Files:** `cdc/crc32.h`, `cdc/CMakeLists.txt` only if zlib is not already linked into every target that includes the header.
- **Change:** make `Crc32()` call zlib `crc32()`. The research session checked that both give the same value.
- **Tests:** all unit tests of step 0. They contain golden checksums; they must pass unchanged.
- **Measure:** `front` prints both speeds; after the change `Crc32 (cdc/crc32.h)` should be near the zlib line (reference: 2.36 to 5.38 GB/s).
- **Do not** change the spool's checksum algorithm here. That is a format change.

## Step 3. One write per group, one read per range (P3 items 1 and 3, spool part)

- **Files:** `cdc/spool.cc`.
- **Change:**
  1. `AppendBatch`: build all records of the call that go into one segment in one buffer and write it with one `write` loop. Keep the segment rotation rule, the per-record header and checksums, and the single `fsync` at the end.
  2. `ReadAfter`: for consecutive entries in the same segment, read the whole byte range with one `pread` loop and decode records from memory. Verify header and body checksums as now.
  3. Remove the `substr` copies that are not needed (for example, compute the header checksum over a view).
- **Keep:** the on-disk format byte for byte. A spool written before this step must be readable after it and the reverse.
- **Tests:** `duckdb_cdc_spool_test`, `duckdb_cdc_spool_group_test`. Add a test that writes with the old layout expectations (record by record through `Append`) and reads in a batch, and the reverse.
- **Measure:** `front`, lines `AppendBatch` and `ReadAfter`. Expect a clear drop (a third or more). If there is none, report it and continue.

## Step 4. Do not hold the spool mutex across fsync and reads (P3 item 6)

- **Files:** `cdc/spool.cc`.
- **Change:**
  1. `AppendBatch`: do the writes and the `fsync` without the mutex; take it only to publish the new entries, segment list, byte count and last sequence after the `fsync` succeeded. Only one thread appends, so a second small mutex or an assertion for the appender is enough.
  2. `ReadAfter`: under the mutex copy the entries to read; read the files after releasing it.
  3. `DiscardThrough` must not remove a segment that a concurrent `ReadAfter` has copied entries for. The applier calls both from one thread today; keep it that way and state it in the commit message.
- **Keep:** rule 3 of the plan (visible only after durable) and the `failed` flag behaviour.
- **Tests:** `duckdb_cdc_spool_test`, `duckdb_cdc_spool_group_test` (it wraps `fsync` and checks publication boundaries; it must pass unchanged).
- **Measure:** not visible in `front`. Check by review: no `fsync`, `write` or `pread` inside the main mutex.

## Step 5. Cheaper event decoding with filtering (P3 items 4 and 5, no format change)

- **Files:** `cdc/events.cc`.
- **Change:**
  1. In `DecodeSelected`, cache the result of `SelectedFormat()` for the last format event seen (compare bytes; on a match reuse the result). The cache is per call site thread; a `thread_local` is acceptable.
  2. Replace the per-transaction `std::map` of table maps and `std::set` of tables by small vectors (a transaction has a handful of tables).
  3. In `Events()` callers inside `events.cc`, iterate with `std::string_view` instead of building a `std::vector<std::string>`. Keep the public `Events()` function for other callers.
- **Keep:** every `Require` check and every error message. The event checksum verification stays in this step.
- **Tests:** `duckdb_cdc_events_test`, `duckdb_cdc_filter_events_test`, `duckdb_cdc_ddl_test`.
- **Measure:** `front`, line `DecodeEffects filtered` (reference 3.13 microseconds; the legacy path at 0.56 shows what is possible).

## Step 6. Read and split the next batch while the workers decode (P9 step 1)

- **Files:** `cdc/applier.cc` (`ApplyStaged`, `Apply`), `cdc/applier.h`, `cdc/plugin.cc` (`Run()`).
- **Today:** `ApplyStaged` submits slices to the workers and waits for all of them before it returns, so the apply thread and the workers never run at the same time.
- **Change:** split `ApplyStaged` into "submit" and "collect". After submitting batch N, return to `Run()`, which reads and runs `DecodeEffects` for batch N+1; before submitting N+1, collect N (wait for the workers, take errors) and hand it to the committer as now. One batch of look-ahead only.
- **Keep:**
  - order: batch N is collected and launched before N+1 is submitted;
  - a DDL record still ends a batch and still runs `Settle()` first, which now must also collect a submitted batch;
  - the `effects` vector of batch N must stay alive until its workers finish (they hold pointers into it);
  - on any error, behaviour is as now: the applier is marked failed and the stage is cleared on reopen.
- **Tests:** `python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py` and `cdc_plugin_integration.py` (see `docs/cdc-python-tests.md` for the environment variables). These need a server. If none is available, **STOP** after writing the code and report that the step is untested.
- **Measure:** on a replica, apply rate on a stored backlog onto fresh tables, before and after, with `duckdb_cdc_apply_hold`. This cannot be measured with `front`.

## Step 7. Document the thread limit

- **File:** `docs/cdc-apply-speed-changes.md`, section "Recommended settings".
- **Change:** add `duckdb_max_threads` with the rule from section 10 of the research file: leave 1 core below about 50k tx/s and 2 cores near 100k tx/s, as a number of threads, not a share of cores. Mark it as an estimate that experiment 11 of the research file must confirm.

**STOP here and report.** Steps 8 to 11 need decisions by the owner.

## Step 8. Fall back per table (P8) — needs a go-ahead

- **Files:** `runtime/cdc_native_stage.cc` (`NativeBatch::Prepare`, `Inject`), `cdc/applier.cc` (`ApplyStaged`).
- **Change:** `Prepare` returns which tables it cannot decode instead of failing the batch. Workers decode supported tables natively and send only statements of the other tables through `BINLOG`.
- **Risk to check first:** a row statement in the binlog can cover several tables (several table maps before one statement end). Such a statement must go one way as a whole.


Steps 9 and the first part of step 10 were implemented and measured, then removed from the code because they gave no gain: `duckdb_cdc_skip_insert_deletes` (step 9) and the asynchronous drop of stage tables. Their measurements are in "Separate measurements of steps 8 to 10" below, their removal in "Decisions taken".

## Step 9. Skip the delete for insert-only keys (P7) — needs a go-ahead

- Needs a switch for the catch-up after an initial copy, a new stage column or the reuse of `#mdb_trx_no`, and a decision on the default.

## Step 10. Choose winners in the decoder and drop stage tables (P4) — needs a go-ahead

- Replaces `CdcStage::Merge`, the stage tables and `RetainStageKeys`. Uses DuckDB internal interfaces. Plan it separately before coding.

**Status of step 10.** Done in two commits. The first drops stage tables on a dedicated engine thread (`StageDropper` in `runtime/delta_appender.cc`). The second removes the stage tables of the native path:

1. `NativeBatch::Inject` keeps, per table and worker, the decoded rows in memory as `DataChunk`s (`StageRows`, `runtime/cdc_stage_rows.h`) together with one key string per row, built from the raw primary key bytes (floats canonicalised). Rows of one table go to one `StageRows` whatever the table ids were, so the event order is kept.
2. `CdcStage::Merge` takes the winner of every key (the last row by generation, worker and position), builds the DELETE keys and the winning rows from those chunks, and needs no window query. The keys go into one table in `cdc_stage` that is created and filled on a second connection before the committer's statements, because a transaction cannot write two attached databases and cannot see a table created after it first touched `cdc_stage`; the DELETE reads that table, then the winners are appended to the target with a public `Appender` on the committer's connection. `duckdb_cdc_skip_insert_deletes` reads its tag from the same rows.
3. Rows that arrive through the BINLOG fallback still use stage tables. A table that has both kinds of source in one flush gets its rows materialised into stage tables and goes through the old SQL path. A table the online compaction follows is merged in memory like the others; after the commit its rows are materialised into stage tables only so that `RetainStageKeys` sees the keys as before.
4. A failed merge is now written to the error log with its cause.

Different from the first design: the public `Appender` is used instead of `DataTable::LocalAppend`, so no DuckDB internal interface is needed.

## Step 11. DuckDB patch for delete log records (P1), then the locator (P5 or P5b) — needs a go-ahead

- P1 is a change in `third_parties/duckdb` (`WALWriteState::WriteDelete`). The project builds DuckDB without local patches today; the owner decides between a local patch and an upstream pull request.
- Check P1 with `mysql-test/duckdb/speed-bench/delwal.py` on the patched build.

## Progress

| Step | Commit | Before | After | Ratio | Tests run |
|---|---|---|---|---|---|
| 0 | this commit | front: AppendBatch 3.64, ReadAfter 3.36, DecodeEffects filtered 2.83 us/tx; Crc32 2.36 GB/s | same (baseline) | 1.00 | spool, spool_group, events, filter_events, table_filter, ddl unit tests pass (built with g++ directly, no MariaDB SDK on this host) |
