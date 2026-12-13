#pragma once

#include "spool.h"

#include <cstddef>
#include <memory>

namespace myduck::cdc
{

class TableSelection;

struct Checkpoint
{
  uint64_t sequence = 0;
  std::string file;
  uint64_t position = 4;
};

struct ApplyTimings
{
  uint64_t injection_us = 0;
  uint64_t checkpoint_us = 0;
  uint64_t commit_us = 0;
  // With duckdb_cdc_apply_pipeline or more than one inject worker the checkpoint UPDATE and
  // the COMMIT run on the committer thread. They are published here as deltas of that
  // thread's running totals, so one flush that covers several batches is counted once.
  uint64_t committer_checkpoint_us = 0;
  uint64_t committer_commit_us = 0;
  uint64_t ddl_us = 0;
};

struct FlushCounters
{
  uint64_t flushes = 0;
  uint64_t batches = 0;
  uint64_t max_batches = 0;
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
  void Accumulate(bool enabled, uint64_t bytes);
  FlushCounters Flushes() const;
  ApplyTimings Timings();
  void Recover();
  static void SetNativeDecode(bool enabled);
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
