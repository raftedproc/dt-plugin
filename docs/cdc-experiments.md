# CDC apply-speed experiments

This branch carries the apply-speed mechanisms, each behind its own switch and each with a counter
that proves the path ran. Six boolean switches are on by default, five because the AWS drain below
measured a faster drain with them and `crc32_hw` because it took 5.5% less process CPU at the same
rate: `key_arena` and `dedup_batch` in the engine, `crc32_hw`, `count_single_pass`,
`known_once` and `read_ahead` in the CDC plugin. `chunk_rows` is still being measured and defaults
to 0, the growth from 128 rows. A run that needs a switch off sets it off explicitly; a switch left
out runs at its default. With every switch set off the branch behaves like the pair before the
experiments (engine `b45c238`, plugin `4901890` on `cdc-apply-speed`) except for the timers and
counters that are always on, which the first matrix pair measures as part of the branch side, and for
the per-table merge dispatch, which a product build no longer takes from the environment. The matrix in
`mysql-test/duckdb/speed-bench` compares the two as its first pair.

## Why a branch of switches

The mechanisms answer questions that only a controlled A/B can settle: whether an arena beats a
string per key on the key shapes of a real schema, whether folding a repeated row pays for the
check that finds it, whether a second reader thread competes with the engine for cores. Answering
them one branch at a time would need one build per question and would make a combination
unmeasurable. One build with a switch per mechanism runs every combination, and the same build
runs the baseline with all of them off.

## Switch model

| Where | Prefix | Read by | Notes |
|-------|--------|---------|-------|
| engine plugin | `duckdb_cdc_exp_` | merge path | numeric switches take a value, not a set of booleans |
| cdc plugin | `duckdb_cdc_exp_` | spool and decode | a switch exists only while its mechanism does; each has a `Duckdb_cdc_<name>_runs` counter |
| build | `DUCKDB_CDC_TEST_HOOKS` | both plugins | test hooks only, never a product build |

The effective values are readable from a running server. The engine publishes
`Duckdb_cdc_stage_experiments`, the CDC plugin publishes `Duckdb_cdc_experiments`; both are built
from the settings themselves, so they answer what the merge will use and not what a copy of it
once was.

An engine mechanism is switched by its setting, read at the point of use. A copy in an atomic
filled by the sysvar update callback is not usable: MariaDB does not run that callback for a value
given at startup, so the copy stays at its default while `SHOW VARIABLES` reports the given value.

## Inventory

| ID | Hypothesis | Commit | Toggle | Default | Implemented | Correctness | AWS scenario | Limitations |
|----|-----------|--------|--------|---------|-------------|-------------|--------------|-------------|
| ARENA | one heap allocation per text key is avoidable | `576016d` | `exp_key_arena` | on | yes | drain 200k/8t, hash equal, 856 arenas | drain-text-200k carries composite text keys; integer keys show the overhead | arena per stage table; no reuse across batches yet; `key_arena_bytes` reports the keys and the index it holds, not a reserve |
| DEDUPB | most images of a batch repeat a key the batch already holds | `7fc6896` | `exp_dedup_batch` | on | yes | `dt_native_stage_test`: adjacent and non-adjacent repeats, insert then delete, delete then insert, key moves, NULL images, a fold into a flushed chunk, text keys with and without the arena | high repeat rate, live | a row is folded only into the row staged just before it in the same stage table; a repeat that is not adjacent stays a row and the merge resolves it |
| CHUNK | the chunk starts at 128 rows and doubles to the vector size | `be452db` | `exp_chunk_rows` (rows) | 0 | yes | drain 200k/8t, hash equal, allocations 6840 -> 4272 | 1M/10M | capacity, not layout; grows by doubling after the start |
| CRC32HW | zlib's table CRC is most of the spool read on Graviton | - | `exp_crc32_hw` | on | yes | `crc32_test`: every length 0-5000 and 64 KiB-4 MiB at alignments 0-15 and 2000 random buffers equal zlib, run for aarch64 under qemu with the instructions present | drain 3M on Graviton | aarch64 Linux with the CRC32 instructions only; elsewhere the switch is accepted, the checksum stays zlib's and the counter stays at zero |
| COUNT1 | the row counters walk every payload a second time and rebuild each table map's shape | - | `exp_count_single_pass` | on | yes | `row_counts_test` and `filter_events_test` decode every fixture both ways with one cache kept across payloads and require equal effects and counts, including a table id rebound to another shape | drain 3M | one cache per applier, bounded at 4096 table ids; an entry is reused only when the table map bytes are identical |
| KNOWN1 | every transaction asks the engine whether each of its tables is described | - | `exp_known_once` | on | yes | no unit test reaches the applier; the cache is cleared at the same point as the engine's table descriptions | drain 3M with native decode | requires `native_decode` to save anything beyond the copies; without it each table is still validated once, as with the switch off |
| RAHEAD | the apply thread waits for its own spool read before every batch | - | `exp_read_ahead` | on | yes | local two-server smoke: 5011-record backlog with DDL, a 5.7 MB transaction and all switches on, tables equal to the source, 61 batches served ahead and 11 discarded | drain 3M | one batch ahead; used only when the read was full and starts at the staged sequence |
| WAKE | the reader polls for work instead of waiting on an event | - | - | - | existing | idle and batch waits already wake on the spool notify | live replication | no switch remains: the wake already happens in `Pause`, so the mechanism was left as measured behaviour |
| DRESERVE | the decode output vectors grow while the payload is walked | - | - | - | existing | `EffectViews` already reserves the statement arrays from their exact counts | - | no switch: a payload does not say how many statements it holds before it is walked; reserving by size over-allocates row-event payloads |

## Per mechanism

### ARENA key arena
Every staged row owns a `std::string` key. For an integer key the bytes fit the small-string
buffer; for a text or composite key each row pays a heap allocation and the merge pays the frees.
The switch appends the keys of a stage table to one arena and lets the winner selection read views
into it. `Duckdb_cdc_key_arena_runs` counts the stage tables and `Duckdb_cdc_key_arena_bytes` the
bytes they held.

Expected: `selection_us` falls and the resident bytes of the arena stay below the string heap it
replaces on text keys. The branch has no key-allocation counter, so the allocation claim is read
from process RSS and from `key_arena_bytes`, which is the bytes the arena and its index hold — the
arena starts empty and grows with the keys, so the figure is not a reserve. On integer keys little
changes, which is itself the answer to what the string object costs.

### DEDUPB collapse within a batch
The merge picks the last image of every key, but only after every image was encoded, stored in a
chunk and carried into the winner map. The switch folds a staged row into the row staged just before
it in the same stage table when both carry the same key: the later image overwrites that row in
place, also when it already sits in a flushed chunk, and a delete that follows an insert leaves the
marker it would have left. The check compares the key with the last stored key, so the path
allocates nothing. A repeat that is not adjacent stays a row of its own and the winner selection of
the merge resolves it, as it does for repeats across batches. `Duckdb_cdc_dedup_batch_rows` counts
the folded rows and `Duckdb_cdc_dedup_batch_runs` the stage tables that folded any.

Expected: staged rows, the key bytes and `selection_us` fall by the adjacent repeat rate of the
batch. The fold has no timer of its own: its cost is inside `injection_us`, so the verdict is read
from `injection_us`, `stage_rows_in` and `merge_us`, and the row reduction is the counter.

### CHUNK initial chunk capacity
The staging chunk starts at 128 rows and doubles until `STANDARD_VECTOR_SIZE`. A numeric switch
starts it at the configured capacity instead. `Duckdb_cdc_chunk_rows_runs` counts the stage tables that started from it, `Duckdb_cdc_stage_chunk_allocs`
the allocations.

Expected: allocations fall; the rows and the data are identical. The AWS question is whether the
allocation count matters at 1M and 10M rows, not whether it falls.

### CRC32HW hardware CRC32
On the AWS drain the spool read was 3.9 s of a 3M-record drain and `crc32_z` was 57% of it: the
zlib on the replica computes the checksum with tables. ARMv8 has CRC32 instructions for the same
polynomial, so the switch computes the spool header and body checksums, and the binlog event
checksums the decoder verifies, with `__crc32d` when `getauxval(AT_HWCAP)` reports `HWCAP_CRC32`.
The result is bit-identical to zlib, so the spool files and their checksums do not change and the
switch can be flipped while the replica runs. `Duckdb_cdc_crc32_hw_runs` counts the spool reads
whose records were verified that way; it stays at zero when the switch is off or the CPU lacks the
instructions, which is the case on every x86 host.

Expected: `spool_read_us` falls by most of the checksum share. Refuted if `spool_read_us` does not
move with the counter rising.

### COUNT1 row counts in the decode pass
CountRows, added with the tracing counters, walks each payload once more after the decoder and
builds the row shape of every table map again: two strings and two vectors per map per
transaction. On the AWS drain it was 45% of `decode_us`, and most of that was building shapes, not
stepping over rows. With the switch on, the decoder feeds every event to the counter as it walks
the payload, and the counter keeps the shape of each table map by table id. A cached shape is used
only when the table map bytes are identical, so a table id the source rebinds after DDL gets a new
shape; within a payload the first map of an id still wins, as in CountRows. The counts are the same
as CountRows gives. `Duckdb_cdc_count_single_pass_runs` counts the batches decoded this way.

Expected: `decode_us` falls by most of the CountRows share. `row_counts_test` prints both paths for
a one-row transaction; on the x86 workstation 340 ns became 258 ns per transaction.

### KNOWN1 native table check once per table
For every table of every transaction the applier copied its name into a pair, looked it up in the
set of validated tables and, with `native_decode`, asked the engine through `native_known`, which
takes a shared lock and searches a map keyed by two strings: 3.8% of the drain profile. The engine
forgets its table descriptions only when the applier calls `native_forget`, which happens at the end
of a DDL, where the validated set is cleared too. With the switch on, the applier keeps one map from
table to "already described", looked up with the table name the decoder produced and without a
copy, and asks the engine only the first time a table appears after a start or a DDL. The map is
cleared together with the validated set. `Duckdb_cdc_known_once_runs` counts the table checks the
map answered without asking the engine or validating the table again.

Expected: the `NativeKnown` and `_Rb_tree` frames leave the profile of the apply thread.

### RAHEAD spool read-ahead
The spool read (pread, the record checksums and the copy of each record out of the range) ran on
the apply thread before every batch. With the switch on, once a batch is read and the spool already
holds a full batch beyond it, the plugin starts reading that next batch on a second thread, from the
last sequence of the current batch with the same byte budget, while the current batch is decoded
and applied. At the end of a backlog, when the next batch would be partial, no read is started. The next pass takes the result only
when it starts exactly at the staged sequence and was cut by the byte budget; such a read returns
the same records a synchronous read would, because later appends cannot change a prefix that is
already full. Anything else (a partial read at the end of a backlog, a batch the applier stopped
early at a DDL or a format change, a failed read, the switch turned off) is discarded and the batch
is read on the apply thread as before. Only one read-ahead is ever in flight, and the apply thread
waits for it before its own next batch read. Other spool calls (the size check that starts the
read-ahead, the reclaim of applied segments, the reader's appends) run alongside it under the
spool's mutex; the reclaim drops only segments at or below the checkpoint, which is never past the
staged sequence, and the read-ahead reads only records after it. `Duckdb_cdc_read_ahead_runs` counts the batches taken from the read-ahead,
`Duckdb_cdc_read_ahead_discards` the reads thrown away and `Duckdb_cdc_read_ahead_us` the time the
second thread spent reading. `spool_read_us` stays the time the apply thread spent getting its
batch, which now includes waiting for the read-ahead.

Expected: `spool_read_us` falls towards zero on a drain while `read_ahead_us` carries the read.
The measured build `e33cfc9` started the read after every batch, full or not; on the drain below
that discarded 1 read of 172.
Refuted if the drain rate does not move, which would mean the second thread competes with the
engine's threads for the same cores.

### WAKE event wait (existing)
The reader's waits already take the plugin's condition variable, which the spool append notifies:
a new group wakes the idle wait and the batch wait instead of leaving them to their timeout. There
is no second mechanism to switch on; the experiment reduced to keeping `idle_wait_us` and
`wait_batch_us` published so the effect stays measurable.

## AWS drain, 2026-12-17

The result that decides the switches kept in this branch. Run label `drain-main-a1`; the run files
are kept with the bench infrastructure, outside this repository.

Stand: AWS m7g.2xlarge replica (`arm-article`, Graviton3), us-east-1; 8 sysbench tables of 10M
rows, `oltp_write_only`; every run drains a backlog of 3,000,000 transactions (3,000,006 records)
from a fresh fixture, with FSST off. The pair is engine `db24fd3` with plugin `e33cfc9`, native
decode, 4 injection workers, pipeline and accumulation on, 32 MiB batches.

Method: `base` has every experiment switch off. `all` has every experiment switch the measured pair
offered on, with `chunk_rows` left at 0, so the initial chunk capacity was not part of the
comparison. `all_but_X` is `all` with switch X off: the difference from `all` is what X adds to the
whole configuration. Every variant ran 3 times, interleaved in rounds so that a drift of the
machine falls on every variant alike; the figures are medians with the range of the three runs.
`applied` is records per second until the replica had applied the whole backlog. CPU is the
`mariadbd` process CPU per record, over the applied window unless the column says durable, which
also covers the FORCE CHECKPOINT after the drain (see the durable window below). Per-record phase
figures are the plugin counters divided by the records of the run.

| Variant | Applied, records/s | `all` against it | Process CPU, ns/record |
|---------|--------------------|------------------|------------------------|
| base | 162988 [161262-165639] | +64.6% | 17088 [16779-17402] |
| all | 268208 [265770-270076] | - | 11150 [11104-11233] |
| all_but_count_single_pass | 230800 [220181-237152] | +16.2% | 12647 [12546-12759] |
| all_but_read_ahead | 230982 [230932-231310] | +16.1% | 12301 [12263-12411] |
| all_but_known_once | 232386 [232312-234026] | +15.4% | 12798 [12746-12801] |
| all_but_dedup_batch | 259772 [249871-265462] | +3.2% | 11183 [11166-11361] |
| all_but_key_arena | 263689 [259234-265918] | +1.7% | 11189 [11070-11222] |
| all_but_crc32_hw | 266453 [261040-271658] | +0.7% | 11794 [11794-11960] |

The third column is how much faster `all` is than the variant: `all` is 15.4% faster than
`all_but_known_once`, so turning `known_once` off loses 13.4% of the rate.

All switches together: 162988 to 268208 records/s (+64.6%), and CPU per record over the durable
window from 18.9 to 12.9 us (process CPU over the applied window 17.09 to 11.15 us).

### What each kept switch gave

- `known_once` (KNOWN1): +15.4%. The table check runs once per table until the next DDL instead
  of once per transaction. Apply-thread CPU 3.68 to 3.11 us per record and `apply_us` 3531 to
  2968 ns per record.
- `count_single_pass` (COUNT1): +16.2%. Measured on `e33cfc9`, before the row counter read table-map
  metadata at the right offset (the fix in the parent pull request): that walker counted the
  sysbench tables as unknown, so the figure compares against a second walk that was not doing the
  full work. The row counts come out of the decode pass instead of a
  second walk over every payload: `decode_us` 1661 to 1036 ns per record, apply-thread CPU 3.67 to
  3.11 us per record.
- `read_ahead` (RAHEAD): +16.1%. The next batch is read on a second thread while the current one
  is decoded and applied. The apply thread's own spool read went from 646 to 6 ns per record; the
  read itself, 698 ns per record, now runs in the read-ahead thread. 170 of 172 batches were taken
  from the read-ahead and 1 read was discarded.
- `dedup_batch` (DEDUPB): +3.2%. 2.99M row images were folded into the row staged just before
  them, so 8.96M rows were staged instead of 11.95M and fewer reach the winner selection:
  `selection_us` 491 to 421 ns per record and the key bytes held by the arenas 299 to 224 MB.
- `key_arena` (ARENA): +1.7%. The keys of a stage table live in one arena instead of a string per
  row: `merge_us` 2275 to 2083 and `commit_us` 1239 to 1013 ns per record. The keys of this stand
  are single integers, 9 bytes encoded, which fit the inline buffer of `std::string`; a local
  benchmark shows the arena about twice as fast on keys over 15 bytes, which no longer fit it.
- `crc32_hw` (CRC32HW): +0.7%, inside the run-to-run range. The checksum work is real: the spool
  read in the read-ahead thread halves, 1369 to 698 ns per record, and process CPU falls 5.5%,
  11794 to 11150 ns per record. The drain rate hides it because `read_ahead` has already taken the
  read off the apply thread. The switch stays for the CPU it saves.

### Inject workers

With every switch off, 1, 2 and 8 inject workers against the 4 of this stand (the sysvar defaults
to 1) gave 164610, 163732 and 161198 records/s against 162988: within about 1% of each other, and process CPU 16.9-17.0 us per
record in every case. On this stand the number of inject workers does not change the drain rate.

### The durable window

The durable rate counts until the FORCE CHECKPOINT after the drain has finished, and that
checkpoint is bimodal. When a background checkpoint completed late in the drain, the final
checkpoint takes 0.4-0.9 s and the durable rate of a configuration close to `all` is about
245-251k records/s; otherwise it takes about 5 s and the durable rate of `all` is about 185k. The
run file's `checkpoint_contended` flag marks most of the fast cases but also two runs whose final
checkpoint still took 4.5-4.7 s, so the two kinds are told apart by `checkpoint_secs`. Durable
rates are only comparable between runs with a slow final checkpoint: `all` 185-188k,
`all_but_known_once`, `all_but_count_single_pass` and `all_but_read_ahead` about 167k, `base` about
129k. A median over a mix of the two kinds measures how many runs had a background checkpoint at
the right moment, not the switch. A background checkpoint during the drain can lower the applied
rate as well: the two flagged runs with a slow final checkpoint are the slowest of their groups.

## Not implemented

Every hypothesis of the research notes has a decision: the table below covers the mechanisms this
branch does not carry, and the table after it covers the rest of the research list. A switch exists
only while a mechanism reads it, because a switch an operator can set and an echo can confirm is
evidence of nothing.

| ID | Hypothesis | Decision | Reason | Next step |
|---|---|---|---|---|
| BATCH | batch bytes, batch timeout, accumulation, pipeline depth | EXISTING | the sysvars and the pipeline/accumulation path already exist; the matrix varies 32, 64, 128 and 256 MiB and the pipeline on the same binaries | measure in AWS |
| ADAPT | adaptive accumulation while the backlog changes | REJECTED | nothing in the applier observes the arrival rate early enough to choose a batch size that the matrix cannot vary directly | revisit only with a producer-side signal |
| SPOOLCOPY | payload views into the range read instead of a copy per record | BLOCKED | the decoder copies every event into the statement buffer it builds, and each range read is replaced by the next before the batch is decoded, so a view would dangle unless the batch decoder is restructured to decode range by range | a decoder that owns the range lifetime |
| MPREP | parallel preparation of independent tables before the ordered write | BLOCKED | separating preparation from the write transaction changes who owns the staged rows and where a failure unwinds; the unsafe multi-connection write stays a test-only path until the position protocol is redesigned | separate design with fault tests |
| MERGEW | transactional write over several connections | REJECTED | it breaks the one-transaction flush and the position update, measured 3.6 times slower in merge time (not the whole drain), and is compiled only with `DUCKDB_CDC_TEST_HOOKS` | none |
| GROUPCOMMIT | group commit | OPEN | the register prices `group_commit` at +5.9 % with measured support and keeps it open; it prices the overlap of the WAL fsync with the next batch, and one committer with one transaction in flight has nothing to overlap, so the gain needs the write protocol redesigned first | a write protocol with more than one transaction in flight |
| NOWAL | `NO_WAL_WRITES` for replicated tables | BLOCKED | needs a recovery protocol whose last durable checkpoint is consistent with the spool position; without it the switch trades confirmed data for speed | recovery design and tests |
| ART, ROWID, UPSERT | alternative key or row identity paths | REJECTED | ART and rowid are refused with measurements in `docs/cdc-ideas-not-adopted.md`; the register has no upsert row and the independent review says the one-upsert price was never established, so it stays unmeasured; no mechanism has appeared since | none |
| WIDEVEC | wide vectors | OPEN | open in the register; only a build variant can measure it, and the branch carries the vector-size variant, not a wide-vector one | VECSIZE variant |
| VECSIZE | `STANDARD_VECTOR_SIZE` variant | IMPLEMENTED (build) | `DUCKDB_EXPERIMENT_VECTOR_SIZE` forwards to the DuckDB ExternalProject and defines `STANDARD_VECTOR_SIZE` for the engine when set, so both sides of the library agree; `tools/build-duckdb-variant.sh` builds it into its own directory | AWS variant series |
| WALDEL | WAL delete combining in DuckDB | BLOCKED | the project pins DuckDB without local patches; a variant needs a maintained patch and its own build and data directories, and a worktree where that patch is applied; the build script builds a variant but carries no patch | a patch reviewed against the pin |
| CHECKPOINT | checkpoint settings | EXISTING | `duckdb_cdc_checkpoint_*` and the matrix flags already control it | measure in AWS |

### The rest of the research hypotheses

These are the hypotheses of the research notes (kept outside this repository) that are neither in the inventory nor in the
table above. None of them has a switch in this branch; the decision and the reason are recorded so
that an AWS series does not silently leave a hypothesis unanswered.

| ID | Hypothesis | Decision | Reason |
|---|---|---|---|
| H1 | sort stage keys per table before applying | NOT CARRIED | the DELETE of a merge is a hash join that scans the whole target, which has no index on the key, so the order of the keys cannot change the vectors it touches; the WAL-record half of H1 needs a row-id delete path, which is a separate mechanism |
| H2 | reuse stage tables and appenders across flushes | REJECTED | the register records `stage_reuse` as refuted; a stage table is per generation, and the drop it would save was not the cost the experiment assumed |
| H3 | double the byte budget (32 to 64 MiB) | EXISTING | the batch bytes sysvar exists and the matrix varies 32, 64, 128 and 256 MiB on the same binaries |
| H4 | flush immediately when the spool holds a full batch | REJECTED | the register records `fast_tail` as refuted; the existing batch-ready path still takes a full batch without waiting for the timeout |
| H5 | combine WAL delete records in DuckDB | BLOCKED | a local DuckDB patch against the pin; the project builds the pinned source without patches, so this is a build variant with a maintained patch and separate data directories, not a runtime switch |
| H6 | skip the DELETE for keys that cannot exist | REJECTED | measured in `docs/cdc-ideas-not-adopted.md`: skipping the delete of inserted rows moved the delete from 6.0 to 5.5 CPU units and gained no throughput; the target has no index on the key to make absence cheap |
| H7 | leaner spool and event path (10 to 2 us per transaction) | BLOCKED | the batch fold is implemented; the remaining copies sit in the decoder that builds one statement per table, and a view into a range read cannot outlive it (see SPOOLCOPY) |
| H8 | wider DuckDB vectors (2048 to 4096) | IMPLEMENTED (build) | `DUCKDB_EXPERIMENT_VECTOR_SIZE` and `tools/build-duckdb-variant.sh`; only a variant and its own data directory |
| H9 | measure, then remove, insert-WAL serialisation | BLOCKED | the measurement exists in the research notes, the removal is a DuckDB change and would need the same recovery argument as NO_WAL_WRITES |
| H10 | adaptive batch timeout from the offered rate | REJECTED | the applier does not observe the offered rate before a batch closes; the matrix varies the timeout directly |
| H11 | checkpoint on WAL bytes only at low load | OPEN | the checkpoint sysvars exist, but the matrix has no checkpoint arm, so the hypothesis has no scenario |
| H12 | provision gp3 throughput above the baseline | NOT APPLICABLE | a property of the AWS instance, not of the engine; the matrix records the machine and the disk so the scenario can be repeated |
| H13 | `sync_binlog=0` on the source, or a group commit above 40 | BLOCKED | a property of the source server; group commit in the applier has one transaction in flight, so there is nothing to group |
| H14 | parallelise the ordered section by PK hash | BLOCKED | the register carries two rows: `shard4` was measured and refuted, `shard2` is still open; both split the one-transaction flush and its position update across connections, the defect the branch compiles out of product builds, so a correct design needs the write protocol first |
| H15 | reuse one key buffer instead of a string per row | SUPERSEDED | the key arena covers the allocation without changing the decoder interface |
| H16 | bulk-copy single-column integer keys | BLOCKED | an InternalAppender path replaces the staged insert, but it touches the write protocol and constraints the same way as the parallel write; no correctness test exists yet |
| H17 | CRC32C with SSE4.2 instead of zlib CRC32 | NOT MEASURED | the decoder's checksum share was not profiled in this session; without that number a change to the CRC is a guess, and it can be added behind its own switch later |
| H18 | one `writev` per batch instead of a copy per payload | BLOCKED | the spool still copies every payload into the group buffer, which is exactly the copy H18 is about; one write is not one copy |
| H19 | cheaper per-record header checksum | NOT MEASURED | same as H17: the per-record check cost has no profile in this session |
| H20 | the serial front cap contradicts the drain rate | OPEN | the reader rate cap does not answer the serial-front contradiction; it needs a measurement of the front and the tail, which the stand does not take |
| merge_delta | merge only the affected row groups | OPEN | the register prices it at +4.7 % with measured support and keeps it open; it needs a key-to-row-group mapping from the source keys, which the ART experiment failed to justify, so the price is not reachable from this branch and a row-group mapping would need its own experiment |
| per_table_flush | one flush per table | OPEN | the register prices it at +4.2 % with partial support and keeps it open; it would split the one-transaction flush and the position update is per flush, so it needs a position update per table before it can be tried |
| no_insert_wal, insert_wal_half | insert without the DuckDB WAL, or with half of it | BLOCKED | same recovery argument as NO_WAL_WRITES: a durable checkpoint watermark consistent with the spool position |
| bulk_append | bulk append path for inserts | BLOCKED | the register records bulk append as confirmed in its own experiment; carrying it needs the internal-appender protocol this branch does not change |
| lean_spool | the leaner spool of H7 | BLOCKED | see SPOOLCOPY |
| no_compress | disable WAL compression | OPEN | unbacked: the setting the register mentions is storage compression, not the WAL |
| pin_memory | pin the buffer pool memory | OPEN | unbacked in the register, and the branch uses no pin setting |

## Measurement harness

`matrix.py` expands a declarative description into the commands of the stand. A variant names the
two modules and its own flags, so the two sides of a pair can differ. The matrix is staged: the
baseline against the branch with everything off, then one mechanism on against that baseline, then
all compatible mechanisms on, then the same with one left out. The last shape measures the marginal
contribution of a mechanism to the whole configuration. `exp-off`, the batch, worker, pipeline and
thread variants and `vec4096` name the six boolean switches off, because a switch left out is on;
`baseline` is the build before the switches and names none.

Each repeat of a pair reverses the two variants, so a warm cache or a drift in the machine cannot be
read as a property of one side, while a run id stays tied to its planned pair and a resumed series
keeps its identity. The aggregate records which side ran first (the order field: AB or BA) and keeps
the ratio on the planned pair, so a reversal is visible in the result and cannot be read as a
difference between the mechanisms. An entry names its mode, a drain of the backlog or a live run at
a fixed rate for a fixed time, and the stand arguments that vary DuckDB threads, inject workers or
the pipeline. A single entry runs one variant against its own fixture, which is the only shape a
vector-size variant can take. The fixtures cover 200 thousand, one million and ten million rows per
table, eight tables and one, the insert workload and batch sizes from 32 to 256 MiB. A fixture belongs to the build that prepared it: DuckDB records the vector size in its file, so a
vector-size variant needs its own fixture root, prepared with that variant's modules in
CDC_TEST_PLUGIN and CDC_TEST_CDC_PLUGIN. A vector-size comparison therefore uses one fixture per build and compares the two scenario
medians; it cannot be a paired run, because DuckDB refuses to open a file whose recorded vector
size differs from its own. The matrix carries that comparison as two single entries, one per
fixture, and the medians are read from the groups of the aggregate. Composite text keys come from
the drain-text-200k fixture: its sbtest_txt table has a two-column
text primary key, it is loaded before the target snapshot, and two writers change it during the
backlog.

A live run writes its own result: applied transactions, cpu per transaction, the age percentiles and
the per-table source and target hashes, which must match. It carries no stage counters, so the
counter evidence of a series comes from its drain runs; a live result answers how far behind the
replica stayed and at what cost, and whether the tables matched afterwards.

The phase timers nest: `apply_us` contains `wait_committer_us` and the committer spend it waits
for, `flush_us` contains `merge_us`, and `merge_us` contains the selection, the key-table
statements and the delete and insert. `decode_us` is not inside that chain and does not sit beside
`injection_us` either: the batch is decoded while the injection workers of the previous batch are
running, so the two overlap and must never be added. Summing any of them counts the same time more
than once; the per-flush figures of the aggregate and the volume counters are the comparable ones.

`drain.py` writes one JSON per run under `<root>/runs`, with both module hashes, the effective
`duckdb*` settings, the machine, the arguments, `hash_ok` and the per-table source and target hashes
after the run. The commit belongs to the checkout the harness ran from; the build each module came
from is identified by its hash and, when its build directory sits in a worktree, by that worktree's
commit. `--series` and `--resume` continue an interrupted series instead of repeating it, and a
run file is reused only while the module hashes still match the modules of the run.

Commands:

```
cd mysql-test/duckdb/speed-bench
python3 matrix.py plan     --config cdc-experiments-matrix.json --out /data/cdc-matrix/plan
python3 matrix.py dry-run  --config cdc-experiments-matrix.json --out /data/cdc-matrix/plan
python3 matrix.py prepare  --config cdc-experiments-matrix.json --out /data/cdc-matrix/plan
python3 matrix.py run      --config cdc-experiments-matrix.json --out /data/cdc-matrix/plan
python3 matrix.py aggregate --out /data/cdc-matrix/plan
python3 matrix.py verify    --config cdc-experiments-matrix.json --out /data/cdc-matrix/plan
```

A local smoke of one mechanism against the same build with that switch off:

```
sudo python3 drain.py drain --root .cache/perf \
  --variants "off|<engine>/build/ha_duckdb.so|<plugin>/build/duckdb_cdc.so|--duckdb-cdc-exp-key_arena=OFF,\
on|<engine>/build/ha_duckdb.so|<plugin>/build/duckdb_cdc.so|--duckdb-cdc-exp-key_arena=ON" \
  --runs 1 --series smoke-key-arena
```

## Builds

The product build carries no test hooks. The staged integration suite needs them: it pauses and
kills the applier at named phases, and those hooks only exist with `DUCKDB_CDC_TEST_HOOKS=ON`.
The engine and the plugin are built in their own repositories, here checked out side by side as
`<engine>` (duckdb-engine) and `<plugin>` (dt-plugin); the matrix resolves relative module paths
from `<plugin>`, so `../duckdb-engine/build/ha_duckdb.so` is the engine of the sibling checkout.

```
cd <engine>
CXXFLAGS=-fpermissive ./build.sh -c -t RelWithDebInfo --build-dir build --stage-sdk
cd <plugin>
./build.sh --sdk <engine>/build/sdk --build-dir build

cd <engine>
cmake -S . -B build-hooks -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_CXX_FLAGS=-fpermissive \
  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache -DWITH_DUCKDB_HTTPFS=ON -DDUCKDB_CDC_TEST_HOOKS=ON
cmake --build build-hooks -j 8
cd <plugin>
./build.sh --sdk <engine>/build/sdk --build-dir build-hooks --test-hooks

sudo env CDC_TEST_PLUGIN=<engine>/build-hooks/ha_duckdb.so \
  CDC_TEST_CDC_PLUGIN=<plugin>/build-hooks/duckdb_cdc.so \
  python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py
```

`-fpermissive` is needed only where the Quack extension meets OpenSSL 4.

DuckDB variants that need a different engine build (vector size, WAL delete combining) get their
own build and data directories and never replace the default build; the commands live in
`tools/build-duckdb-variant.sh` of the engine repository. The plugin does not depend on the DuckDB
build, so every variant uses the plugin of `<plugin>/build`.

The baseline of the matrix is the pair before the experiments: a worktree of the engine at `b45c238`
and one of the plugin at `4901890`, each built on its own. The commands are replaced rather than
created where they can be, so a host that already has the worktrees can rerun the block:

```
cd <engine>
git worktree list | grep -q ' /data/cdc-baseline/engine ' || \
  git worktree add /data/cdc-baseline/engine b45c238
git -C /data/cdc-baseline/engine submodule update --init --depth 1
CXXFLAGS=-fpermissive sh tools/build-duckdb-variant.sh --name baseline \
  --source /data/cdc-baseline/engine --out /data/cdc-variants/baseline
(cd /data/cdc-baseline/engine && CXXFLAGS=-fpermissive ./build.sh -c -t RelWithDebInfo \
  --build-dir /data/cdc-variants/baseline/sdk-build --stage-sdk)
cd <plugin>
git worktree list | grep -q ' /data/cdc-baseline/plugin ' || \
  git worktree add /data/cdc-baseline/plugin 4901890
(cd /data/cdc-baseline/plugin && ./build.sh --sdk /data/cdc-variants/baseline/sdk-build/sdk \
  --build-dir /data/cdc-variants/baseline/build-cdc)
cd <engine>
sh tools/build-duckdb-variant.sh --name vec4096 --vector-size 4096 --source "$PWD" \
  --out /data/cdc-variants/vec4096
```

The matrix refuses to start a run or a dry run while either module of a variant is missing, and a
prepare while a module a fixture names is missing, so a series cannot begin with a baseline that was
never built.

## Evidence so far

Measured on the local 8-table 200k-row fixture, one run per side, hashes of every table compared
before and after. The figures are not a performance result: they prove the path ran and the data
did not change. The performance answer belongs to the AWS matrix.

| Mechanism | Counter that proves the run | Hash |
|-----------|------------------------------|------|
| key arena | 856 arenas | equal |
| dedup batch | adjacent fold: a local two-server drain with the engine at `db24fd3` matched the source tables; 2.99M of 11.95M staged rows folded in 5472 stage tables on the AWS drain below | equal |
| chunk rows | 856 stage tables, allocations 6840 -> 4272 | equal |

The byte figure of the arena is not carried over: it was measured while the counter added the
capacity of a fixed reserve, and the counter now reports the keys the arena holds.

## Reviews

Two independent rounds read the branch against its baseline and the research notes.

Round one reviewed correctness: transaction atomicity and recovery in one pair of eyes, memory,
lifetime, concurrency and the honesty of the counters in another. It found spool counters written by
the caller instead of the spool (`73b2994`), switches no code read (`dd66a54`), counters and a null-flag clear
on the off path (`1ad1cab`), CPU gauges sampled on every idle pass (`9bde723`), retention work inside
the merge timer (`9bde723`) and a parallel write path compiled into a product build (`cabc703`).

Round two reviewed performance and experimental design. It found the winner map emptied before its
keys were counted (`988fc2e`), a numeric switch whose leave-one-out value equalled its on value, live
runs outside the summary, a pipeline pair that was on against on, acceptance rules naming counters
that do not exist and decision rows that contradicted the register (`85e99d9`, `37dfdc1`), a
documented baseline that could not be built as printed (`378c2c3`, `b5f9b7d`), and no fixture for
composite text keys (`f5b1ab8`).

A third read went through the branch against this text and the harness. It found a run id the
aggregate could never pair (the drain appends its own variant and run to the series), a thread sweep
that raised before it wrote its result, a live run that compared the two sides before the replica
caught up and writers that outlived the run, an arena counter dominated by a fixed reserve, status gauges read as differences, a fingerprint that
named the harness checkout instead of the build, and three decision rows that contradicted the
register. The code and this text carry the corrections.

What the reviews left open is stated where it belongs: a live run carries no stage counters, the
matrix has no load-tolerance gate yet, and the internal-appender, group-commit and NO_WAL paths are
blocked for the reasons in the decision tables above.

## Sources

`PERFORMANCE-NEXT.md` and `REVIEW-PERFORMANCE-NEXT.md` in the research repository; the ledger in
`model/state/ledger.jsonl`; the measurements under `measurements/`; the audit reports in
`~/.cache/cdc-experiments/audit/`.

The commit hashes in this text are not on this branch. The measured pair (engine `db24fd3`, the
baseline engine `b45c238`, plugin `e33cfc9` and `4901890`) is on the `cdc-apply-speed` branches of
the engine and plugin repositories, which stay as the record of what was measured. The per-mechanism
commits of the inventory and the review fixes are on the `archive/cdc-experiments` branch of the
research repository. The mechanisms reach the product branches as the squashed commits of these
pull requests.
