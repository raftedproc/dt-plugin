#pragma once

#include "metrics.h"
#include "spool.h"

#include <cstddef>
#include <memory>
#include <stdexcept>
#include <string>

namespace myduck::cdc
{

class TableSelection;

class LockConflict : public std::runtime_error
{
public:
  LockConflict(unsigned errno_value, const std::string &message)
      : std::runtime_error(message), code(errno_value) {}
  unsigned code;
};

inline bool IsLockConflict(unsigned errno_value)
{
  return errno_value == 1205 || errno_value == 1213;
}

struct Checkpoint
{
  uint64_t sequence = 0;
  std::string file;
  uint64_t position = 4;
};

struct ApplyTimings
{
  // Wall time of an injection phase: from submitting the slices to the last worker finishing. The
  // phase contains the wait of the applying thread, so injection_wait_us is a part of
  // injection_us and the two must never be added: the rest of the phase is the workers running
  // while the applying thread decoded the next batch.
  uint64_t injection_us = 0;
  uint64_t injection_wait_us = 0;
  // The workers' own CPU time, the sum of their durations and the slowest single worker. The sum
  // of the durations is not comparable with the phase: slices run in parallel.
  uint64_t injection_cpu_us = 0;
  uint64_t injection_busy_us = 0;
  uint64_t injection_slowest_worker_us = 0;
  uint64_t injection_slices = 0;
  uint64_t checkpoint_us = 0;
  uint64_t commit_us = 0;
  // The stage release that follows a successful COMMIT, measured around EngineStage::Clear() and
  // not around the ClearAll() a start or a stop runs: those release what a previous run left.
  uint64_t clear_us = 0;
  // Successful COMMITs and the ones that threw, since the previous Timings() call. A COMMIT that
  // failed moved no position, so it is counted apart and never inside commits.
  uint64_t commits = 0;
  uint64_t commit_failures = 0;
  // With duckdb_cdc_apply_pipeline or more than one inject worker the checkpoint UPDATE, the
  // COMMIT and the stage release run on the committer thread. They are published here as deltas
  // of that thread's running totals, so one flush that covers several batches is counted once.
  uint64_t committer_checkpoint_us = 0;
  uint64_t committer_commit_us = 0;
  uint64_t committer_clear_us = 0;
  uint64_t ddl_us = 0;
  uint64_t decode_us = 0;
  uint64_t wait_committer_us = 0;
  // What the decode of this window's records saw, counted where the row events were still in front
  // of the decoder. Unknown row events are counted apart and never inside the other two.
  uint64_t row_events = 0;
  uint64_t row_events_unknown = 0;
  uint64_t row_changes = 0;
  // Bytes of the statements the applier handed to the engine: a BINLOG chunk per slice in the
  // staged modes and one per statement in the synchronous path, counted before they are sent.
  uint64_t staged_statement_bytes = 0;
  uint64_t count_single_pass_runs = 0;
  uint64_t known_once_runs = 0;

  // Adds one completed phase to the deltas published since the previous Timings() call. The
  // slowest worker is a maximum, not a sum: it describes one flush, not the window.
  void AddInjection(const InjectionPhase &phase)
  {
    injection_us += phase.wall_us;
    injection_wait_us += phase.wait_us;
    injection_cpu_us += phase.cpu_us;
    injection_busy_us += phase.busy_us;
    injection_slices += phase.slices;
    if (phase.slowest_us > injection_slowest_worker_us)
      injection_slowest_worker_us = phase.slowest_us;
  }
};

struct CommitterState
{
  const char *phase = "IDLE";
  uint64_t batches = 0;
  uint64_t target = 0;
};
CommitterState CommitterNow();

class Applier
{
public:
  Applier(const std::string &database, const std::string &stream,
          const std::string &identity, const std::string &initial_file,
          uint64_t initial_position, const TableSelection *selection = nullptr,
          unsigned inject_workers = 1, bool pipeline = false);
  ~Applier();
  Checkpoint Current();
  Checkpoint Staged();
  void Settle();
  void Poll();
  // Waits for the work that was already submitted when the plugin stops: the injection that is
  // in flight and the flush the committer is running (its COMMIT and the stage release included).
  // It starts nothing new, so the records of a staged batch stay in the spool for the next start, and
  // it is idempotent: a second call after a successful one does nothing. Exceptions propagate; the
  // checkpoint stays at the last committed flush when the COMMIT fails.
  void Quiesce();
  void Accumulate(bool enabled, uint64_t bytes);
  FlushCounters Flushes() const;
  ApplyTimings Timings();
  void Recover();
  static void SetNativeDecode(bool enabled);
  static void SetCountSinglePass(bool enabled);
  static void SetKnownOnce(bool enabled);
  static uint64_t NativeBatches();
  static uint64_t NativeFallbacks();
  static uint64_t PositionCompactions();
  static uint64_t PositionCompactionSkips();
  static uint64_t PositionCompactionFailures();
  size_t Apply(const std::vector<SpoolRecord> &records);

private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}
