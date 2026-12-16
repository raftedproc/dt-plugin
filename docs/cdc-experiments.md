# CDC apply-speed experiments

This branch carries the apply-speed mechanisms that are still worth an experiment, each behind
its own switch and each with a counter that proves the path ran. Nothing here is on by default:
with every switch off the branch behaves like the pair before the experiments (engine `b45c238`,
plugin `4901890` on `cdc-apply-speed`) except for the timers and
counters that are always on, which the first matrix pair measures as part of the branch side, and for
the per-table merge dispatch, which a product build no longer takes from the environment. The matrix in
`mysql-test/duckdb/speed-bench` compares the two as its first pair.

## Why a branch of switches

The mechanisms answer questions that only a controlled A/B can settle: whether an arena beats a
string per key on the key shapes of a real schema, whether sorting the deleted keys changes what
DuckDB does with them, whether collapsing a repeated row pays for the map that finds it. Answering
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
| KTR | a key table per target per flush is DDL paid every flush | `f52cb30` | `exp_key_table_reuse`, `exp_key_table_reuse_limit` | off, 32 | removed: rejected, gone from the engine and the stage report at duckdb-engine db24fd3 | drain 200k/8t, hash equal, 784 releases, 752 reuses, 32 creates at the limit | drain 1M/10M, 8 tables | one table per target, whichever key shape the entry was created for; a failed merge drops and evicts it; recreated after the limit, and the deleted rows of the flushes it served stay in it until then |
| SORT | hash order of deleted keys costs DuckDB work | `9dcc23c` | `exp_sort_keys` | off | removed: rejected, gone from the engine and the stage report at duckdb-engine db24fd3 | drain 200k/8t, hash equal, 768 sorted runs | 1M/10M; drain-text-200k carries composite text keys | sorts only the delete side; the insert side keeps the order of the winner map; a key column the comparator cannot read falls back to the encoded order |
| DMAP | the winner map rehashes and reallocates every flush | `fe130f8` | `exp_dedup_map` | off | removed: rejected, gone from the engine and the stage report at duckdb-engine db24fd3 | drain 200k/8t, hash equal, 768 reserved runs | 1M/10M, high repeat rate | FNV hash; thread-local container kept between flushes |
| ARENA | one heap allocation per text key is avoidable | `576016d` | `exp_key_arena` | off | yes | drain 200k/8t, hash equal, 856 arenas | drain-text-200k carries composite text keys; integer keys show the overhead | arena per stage table; no reuse across batches yet; `key_arena_bytes` reports the keys and the index it holds, not a reserve |
| INTKEY | a single integer key does not need the generic encoding | `8c36944` | `exp_int_key` | off | removed: rejected, gone from the engine and the stage report at duckdb-engine db24fd3 | drain 200k/8t, hash equal, 856 tables | integer keys, 1M/10M | staging key only; key table and predicates unchanged |
| DEDUPB | most images of a batch repeat a key the batch already holds | `7fc6896` | `exp_dedup_batch` | off | yes | drain 200k/8t, hash equal, stage rows 7.53M -> 2.58M, folded 4.95M | high repeat rate, live | one map per stage table; rows folded in place |
| CHUNK | the chunk starts at 128 rows and doubles to the vector size | `be452db` | `exp_chunk_rows` (rows) | 0 | yes | drain 200k/8t, hash equal, allocations 6840 -> 4272 | 1M/10M | capacity, not layout; grows by doubling after the start |
| CLEARB | one DROP per stage table per flush is avoidable | `d360534` | `exp_stage_clear_batch` | off | refuted on the drain path | drain 200k/8t, hash equal, zero clear calls in 96 flushes | a fallback path that materialises stage tables | the native path never stages, so the drop this batches is never reached there; see below |
| RDBUF | every spool read allocates and frees its buffer | `3ab69ca` | `exp_spool_read_buffer` | off | yes | drain 200k/8t, hash equal, 1066 ranges read in 3.59 GB, 1057 without growing the buffer | drain 1M/10M, live | one buffer per spool; it grows to the largest range read and is released after a range above 4 MiB |
| CRC32HW | zlib's table CRC is most of the spool read on Graviton | - | `exp_crc32_hw` | off | yes | `crc32_test`: every length 0-5000 and 64 KiB-4 MiB at alignments 0-15 and 2000 random buffers equal zlib, run for aarch64 under qemu with the instructions present | drain 3M on Graviton | aarch64 Linux only; elsewhere the switch is accepted and the counter stays at zero |
| COUNT1 | the row counters walk every payload a second time and rebuild each table map's shape | - | `exp_count_single_pass` | off | yes | `row_counts_test` and `filter_events_test` decode every fixture both ways with one cache kept across payloads and require equal effects and counts, including a table id rebound to another shape | drain 3M | one cache per applier, bounded at 4096 table ids; an entry is reused only when the table map bytes are identical |
| KNOWN1 | every transaction asks the engine whether each of its tables is described | - | `exp_known_once` | off | yes | no unit test reaches the applier; the cache is cleared at the same point as the engine's table descriptions | drain 3M with native decode | requires `native_decode` to save anything beyond the copies |
| RAHEAD | the apply thread waits for its own spool read before every batch | - | `exp_read_ahead` | off | yes | local two-server smoke: 5011-record backlog with DDL, a 5.7 MB transaction and all switches on, tables equal to the source, 61 batches served ahead and 11 discarded | drain 3M | one batch ahead; used only when the read was full and starts at the staged sequence |
| WAKE | the reader polls for work instead of waiting on an event | - | - | - | existing | idle and batch waits already wake on the spool notify | live replication | no switch remains: the wake already happens in `Pause`, so the mechanism was left as measured behaviour |
| DRESERVE | the decode output vectors grow while the payload is walked | - | - | - | existing / rejected | `EffectViews` already reserves the statement arrays from their exact counts | - | no switch: a payload does not say how many statements it holds before it is walked; reserving by size over-allocates row-event payloads |

## Per mechanism

### KTR key table reuse
The merge creates a key table for every changed target on every flush and drops it after the
delete: two catalogue statements and the storage work around them, about 0.46 ms per table on the
measured fixture, for a table that lives for one merge. With the switch on, the merge keeps one
table per target and clears it before appending the next flush's keys. The entry is keyed by the name
and type of every key column, so a schema change creates a fresh table; the table itself is named
after the target, so a second shape replaces the first rather than sitting beside it. A failed merge
drops the table and evicts the entry; `ClearAll` drops every table of `cdc_stage` and clears the
cache, so the next run starts from an empty catalogue.
The table is cleared again after the delete of the merge that used it, so it never holds keys while
the applier is idle, and it is recreated after `duckdb_cdc_exp_key_table_reuse_limit` merges
(default 32). That limit is the only bound on the deleted rows: a cleared table keeps the row
versions of every flush it served, and nothing compacts them out of `cdc_stage` while it lives, so
the limit is what keeps that memory finite. A limit of zero keeps them for the life of the process.
`Duckdb_cdc_key_table_reuse_runs` counts the flushes that reused a table, `Duckdb_cdc_key_table_reuse_creates` the ones that had to
create it or recreate a spent one, and `Duckdb_cdc_key_table_releases` the merges that cleared their
table after the delete; `Duckdb_cdc_keys_clear_us` and `Duckdb_cdc_keys_release_us` time the two clears.

Expected if the hypothesis holds: `keys_create_us` falls by roughly the number of tables per flush,
`keys_shape_us` and `keys_drop_us` price the describe and the drop the reuse still pays, `keys_clear_us`
and `keys_release_us` rise by a smaller amount, and `delete_us` per flush does not grow with the age
of the table. `keys_create_us` is the CREATE alone on both sides: the seconds spent on the shape read
are published apart, or the two sides would be timing different statements. Refuted if clearing
costs as much as creating, or if the cache measurably changes the merge's plan.

### SORT deleted keys in key order
The winner map hands its keys out in hash order, so the key table receives them scattered. The
switch sorts the deleted keys before appending them and appends them in that order, one vector at a
time, so the key table of the flush is ordered by the key columns rather than a concatenation of
sorted runs. The order is the order of the values: the staging key is a marker, a length and the
little-endian bytes of each column, so ordering the encoded keys would not order the columns; the
comparison reads the typed vectors of the key columns, and a column type it cannot read (anything
outside the integer, floating and string types) falls back to the encoded order for that table.
The insert side keeps the order of the winner map; the row count and the set of keys are identical,
only the order in the delete statement changes. `Duckdb_cdc_sort_keys_runs` counts the merges that
took the sorted path.

Expected: `delete_us` falls if DuckDB's delete benefits from sorted keys, and `sort_keys_us` is the
cost of the ordering (the append it feeds is timed as `keys_fill_us` on both sides); refuted if
`sort_keys_us` plus the delete is not below the unsorted delete. The sort orders the keys inside one
merge; the DELETE still scans the key column of the target, so the touched-vector effect H1 predicts
cannot follow from this order alone.

### DMAP winner map
The map that keeps the last image of every key starts empty on every merge and grows through
rehashes. The switch reserves the number of staged rows before the first insert and reuses one
container per thread across merges, with a byte-wise FNV hash over the key. `Duckdb_cdc_dedup_map_runs`
counts the merges that took it.

Expected: `merge_us` falls, because the reservation runs before the selection timer and that timer
cannot see it; `selection_us` should stay close to the baseline, and a fall there would mean the map
is not the owner of the difference.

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

### INTKEY integer key
The generic key is a marker, a length and the bytes of every primary column. With one integer
primary column the length and the marker are constant, so the switch keeps the marker and the raw
bytes. The key never leaves the process; the key table and the predicates still use the typed
column. `Duckdb_cdc_int_key_runs` counts the stage tables that took the path.

Expected: `selection_us` falls a little on integer keys, nothing on text keys.

### DEDUPB collapse within a batch
The merge picks the last image of every key, but only after every image was encoded, stored in a
chunk and carried into the winner map. The switch folds a repeated key into the row that already
holds it: the later image replaces the columns, the row keeps its position, and a delete that
follows an insert leaves the marker it would have left. `Duckdb_cdc_dedup_batch_rows` counts the
folded rows, `Duckdb_cdc_dedup_cross_hits` the ones that still had to wait for the merge.

Expected: staged rows and `selection_us` fall by the repeat rate of the batch; row images that
differ only across batches still pay the map. Refuted if the fold's hash lookups cost more than the
rows they remove. The fold has no timer of its own: its cost is inside `injection_us`, so the verdict
is read from `injection_us`, `stage_rows_in` and `merge_us`, and the row reduction is the counter.

### CHUNK initial chunk capacity
The staging chunk starts at 128 rows and doubles until `STANDARD_VECTOR_SIZE`. A numeric switch
starts it at the configured capacity instead. `Duckdb_cdc_chunk_rows_runs` counts the stage tables that started from it, `Duckdb_cdc_stage_chunk_allocs`
the allocations.

Expected: allocations fall; the rows and the data are identical. The AWS question is whether the
allocation count matters at 1M and 10M rows, not whether it falls.

### CLEARB batched stage drop
A finished flush drops its stage tables one statement at a time. The switch drops them in one
script inside one transaction. `Duckdb_cdc_stage_clear_batch_runs` and
`Duckdb_cdc_stage_clear_batch_tables` count the flushes and the tables.

The switch does not fire on the drain path: the native decode path never materialises stage tables
in `cdc_stage`, so the path that calls the batched drop is never reached during a drain, and
`Duckdb_cdc_stage_clear_calls` stayed at zero through ninety-six flushes. A stage table that a
fallback path does create lives until `ClearAll` drops it, so the mechanism is untested on that path
rather than refuted in general. The counters are the evidence that a switch being on is not evidence
that its code ran.

### RDBUF spool read buffer
Every read of a batch allocates a buffer for the bytes it reads and frees it once the records are
decoded out of it, so a drain hands the allocator a buffer of the batch size on every batch. The
switch keeps one buffer in the spool and reads the next range into it, growing it only when a range
is larger than any read before. A batch reads several ranges of at most 4 MiB, so the figures count
ranges rather than batches. The records are copied out before the next read starts, so nothing
points into the buffer after the call. `Duckdb_cdc_spool_read_buffer_reuses` counts the ranges that took the buffer without growing it,
`Duckdb_cdc_spool_read_buffer_bytes` the bytes through it, and
`Duckdb_cdc_spool_read_buffer_capacity` the largest size it reached. A record larger than 4 MiB
is read as one range of its own size; after such a read the buffer is released, so one large
transaction does not pin its size for the rest of the run. `Duckdb_cdc_spool_read_buffer_shrinks`
counts those releases and `Duckdb_cdc_spool_read_buffer_runs` the spool reads made with the switch
on, which is the counter the drain harness looks for.

Expected: the allocator's share of the read path falls, which `spool_read_us` may not show at all
because the read itself dominates it; the counters are what say the path ran. Refuted if the capacity it keeps costs more time than the allocations it removes at the row counts
of the AWS scenarios; the capacity gauge and `spool_read_us` are the two sides.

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
cleared together with the validated set. `Duckdb_cdc_known_once_runs` counts the batches checked
this way.

Expected: the `NativeKnown` and `_Rb_tree` frames leave the profile of the apply thread.

### RAHEAD spool read-ahead
The spool read (pread, the record checksums and the copy of each record out of the range) ran on
the apply thread before every batch. With the switch on, as soon as a batch is read the plugin
starts reading the next one on a second thread, from the last sequence of that batch with the same
byte budget, while the current batch is decoded and applied. The next pass takes the result only
when it starts exactly at the staged sequence and was cut by the byte budget; such a read returns
the same records a synchronous read would, because later appends cannot change a prefix that is
already full. Anything else (a partial read at the end of a backlog, a batch the applier stopped
early at a DDL or a format change, a failed read, the switch turned off) is discarded and the batch
is read on the apply thread as before. Only one read is ever in flight and the apply thread waits
for it before any other spool read, so the shared read buffer and its counters are never touched by
two threads at once. `Duckdb_cdc_read_ahead_runs` counts the batches taken from the read-ahead,
`Duckdb_cdc_read_ahead_discards` the reads thrown away and `Duckdb_cdc_read_ahead_us` the time the
second thread spent reading. `spool_read_us` stays the time the apply thread spent getting its
batch, which now includes waiting for the read-ahead.

Expected: `spool_read_us` falls towards zero on a drain while `read_ahead_us` carries the read.
Refuted if the drain rate does not move, which would mean the second thread competes with the
engine's threads for the same cores.

### WAKE event wait (existing)
The reader's waits already take the plugin's condition variable, which the spool append notifies:
a new group wakes the idle wait and the batch wait instead of leaving them to their timeout. There
is no second mechanism to switch on; the experiment reduced to keeping `idle_wait_us` and
`wait_batch_us` published so the effect stays measurable.

## Not implemented

Every hypothesis of the research notes has a decision: the table below covers the mechanisms this
branch does not carry, and the table after it covers the rest of the research list. A switch exists
only while a mechanism reads it; the ones that were removed are listed rather than left in the
catalogue, because a switch an operator can set and an echo can confirm is evidence of nothing.

| ID | Hypothesis | Decision | Reason | Next step |
|---|---|---|---|---|
| BATCH | batch bytes, batch timeout, accumulation, pipeline depth | EXISTING | the sysvars and the pipeline/accumulation path already exist; the matrix varies 32, 64, 128 and 256 MiB and the pipeline on the same binaries | measure in AWS |
| ADAPT | adaptive accumulation while the backlog changes | REJECTED | nothing in the applier observes the arrival rate early enough to choose a batch size that the matrix cannot vary directly | revisit only with a producer-side signal |
| SPOOLCOPY | payload views into the read buffer instead of a copy per record | BLOCKED | the decoder copies every event into the statement buffer it builds, and the read buffer is reused per range before the batch is decoded, so a view would dangle unless the batch decoder is restructured to decode range by range | a decoder that owns the range lifetime |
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

These are the hypotheses of `fde-research/HYPOTHESES.md` that are neither in the inventory nor in the
table above. None of them has a switch in this branch; the decision and the reason are recorded so
that an AWS series does not silently leave a hypothesis unanswered.

| ID | Hypothesis | Decision | Reason |
|---|---|---|---|
| H1 | sort stage keys per table before applying | PARTIAL | the SORT switch orders the deleted keys within a merge and has its own timer, but a DELETE in DuckDB scans the key column, so touched vectors cannot follow the order; the WAL-record half of H1 needs a row-id delete path, which is a separate mechanism |
| H2 | reuse stage tables and appenders across flushes | REJECTED | the register records `stage_reuse` as refuted; a stage table is per generation, and the drop it would save was not the cost the experiment assumed |
| H3 | double the byte budget (32 to 64 MiB) | EXISTING | the batch bytes sysvar exists and the matrix varies 32, 64, 128 and 256 MiB on the same binaries |
| H4 | flush immediately when the spool holds a full batch | REJECTED | the register records `fast_tail` as refuted; the existing batch-ready path still takes a full batch without waiting for the timeout |
| H5 | combine WAL delete records in DuckDB | BLOCKED | a local DuckDB patch against the pin; the project builds the pinned source without patches, so this is a build variant with a maintained patch and separate data directories, not a runtime switch |
| H6 | skip the DELETE for keys that cannot exist | REJECTED | measured in `docs/cdc-ideas-not-adopted.md`: skipping the delete of inserted rows moved the delete from 6.0 to 5.5 CPU units and gained no throughput; the target has no index on the key to make absence cheap |
| H7 | leaner spool and event path (10 to 2 us per transaction) | BLOCKED | the read buffer and the batch fold are implemented; the remaining copies sit in the decoder that builds one statement per table, and a view into the read buffer cannot outlive the range read (see SPOOLCOPY) |
| H8 | wider DuckDB vectors (2048 to 4096) | IMPLEMENTED (build) | `DUCKDB_EXPERIMENT_VECTOR_SIZE` and `tools/build-duckdb-variant.sh`; only a variant and its own data directory |
| H9 | measure, then remove, insert-WAL serialisation | BLOCKED | the measurement exists in the research notes, the removal is a DuckDB change and would need the same recovery argument as NO_WAL_WRITES |
| H10 | adaptive batch timeout from the offered rate | REJECTED | the applier does not observe the offered rate before a batch closes; the matrix varies the timeout directly |
| H11 | checkpoint on WAL bytes only at low load | OPEN | the checkpoint sysvars exist, but the matrix has no checkpoint arm, so the hypothesis has no scenario |
| H12 | provision gp3 throughput above the baseline | NOT APPLICABLE | a property of the AWS instance, not of the engine; the matrix records the machine and the disk so the scenario can be repeated |
| H13 | `sync_binlog=0` on the source, or a group commit above 40 | BLOCKED | a property of the source server; group commit in the applier has one transaction in flight, so there is nothing to group |
| H14 | parallelise the ordered section by PK hash | BLOCKED | the register carries two rows: `shard4` was measured and refuted, `shard2` is still open; both split the one-transaction flush and its position update across connections, the defect the branch compiles out of product builds, so a correct design needs the write protocol first |
| H15 | reuse one key buffer instead of a string per row | SUPERSEDED | the arena and the integer key cover the allocation without changing the decoder interface |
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
contribution of a mechanism to the whole configuration.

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
for, `flush_us` contains `merge_us`, and `merge_us` contains the selection, the sort, the key-table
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

A local smoke of one mechanism against the off build:

```
sudo python3 drain.py drain --root .cache/perf \
  --variants "off|<engine>/build/ha_duckdb.so|<plugin>/build/duckdb_cdc.so,\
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
| key table reuse | 32 creates at the limit of 32, 752 reuses, 784 releases | equal |
| sort keys | 768 sorted merges | equal |
| dedup map | 768 reserved merges | equal |
| key arena | 856 arenas | equal |
| int key | 856 tables | equal |
| dedup batch | 4.95M rows folded, stage rows 7.53M -> 2.58M | equal |
| chunk rows | 856 stage tables, allocations 6840 -> 4272 | equal |
| stage clear batch | zero calls on the drain path, so no work was removed | equal |
| spool read buffer | 1066 ranges read, 1057 of them into the existing buffer, 3.59 GB through it | equal |

The byte figure of the arena is not carried over: it was measured while the counter added the
capacity of a fixed reserve, and the counter now reports the keys the arena holds.

## Reviews

Two independent rounds read the branch against its baseline and the research notes.

Round one reviewed correctness: transaction atomicity and recovery in one pair of eyes, memory,
lifetime, concurrency and the honesty of the counters in another. It found a batch that could carry
two encodings of one key (`a2a07f0`), a key-table cache keyed without the key types (`40aae33`),
release and limit bugs in the same cache (`f5a8572`, `cbaf38b`), spool counters written by the caller
instead of the spool (`73b2994`), switches no code read (`dd66a54`), counters and a null-flag clear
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
caught up and writers that outlived the run, a sort that ordered the encoded key instead of the key
columns and a key table regrouped by stage chunk, a create timer that contained the shape read, an
arena counter dominated by a fixed reserve, status gauges read as differences, a fingerprint that
named the harness checkout instead of the build, and three decision rows that contradicted the
register. The code and this text carry the corrections.

What the reviews left open is stated where it belongs: a live run carries no stage counters, the
matrix has no load-tolerance gate yet, and the internal-appender, group-commit and NO_WAL paths are
blocked for the reasons in the decision tables above.

## Sources

`PERFORMANCE-NEXT.md` and `REVIEW-PERFORMANCE-NEXT.md` in the research repository; the ledger in
`model/state/ledger.jsonl`; the measurements under `measurements/`; the audit reports in
`~/.cache/cdc-experiments/audit/`.
