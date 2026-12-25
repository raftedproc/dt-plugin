#pragma once

#include "cascade.h"
#include "ddl_recovery.h"
#include "metrics.h"
#include "spool.h"

#include <cstddef>
#include <functional>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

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

inline bool OutOfMemory(const std::string &error)
{
  bool named = false;
  for (const char *text : {"Out of Memory Error", "Out of Memory error", "Failed to commit: failed to offload data block",
                           "Failed to commit: failed to pin block", "Failed to commit: could not allocate block"})
    named |= error.find(text) != std::string::npos;
  return named && error.find("FATAL") == std::string::npos && error.find("invalidated") == std::string::npos;
}

inline bool ChangedMeanwhile(const std::string &error)
{
  return error.find("Failed to commit: Attempting to modify table") != std::string::npos;
}

inline bool ChangedRows(const std::string &error)
{
  const std::string text = error.substr(0, error.find('"'));
  if (text.find("FATAL") != std::string::npos || text.find("invalidated") != std::string::npos) return false;
  const size_t type = text.find("TransactionContext Error");
  return text.find("TransactionContext error") != std::string::npos ||
         (type != std::string::npos && text.find("onflict", type) != std::string::npos);
}

inline bool Passes(const std::string &error)
{
  return OutOfMemory(error) || ChangedMeanwhile(error) || ChangedRows(error);
}

inline std::string FailureCause(const std::string &error)
{
  if (error.find("invalidated") != std::string::npos)
    return ": DuckDB stopped after an earlier error, restart the server of the target";
  if (error.find("No space left on device") != std::string::npos) return ": no space left on the disk of the target";
  if (OutOfMemory(error))
    return ": DuckDB has no free memory or temporary space (duckdb_memory_limit)";
  if (error.find("Violates foreign key constraint") != std::string::npos)
    return ": a table of the target has a FOREIGN KEY of its own; the source has already checked the rows, so create the "
           "tables of the target without foreign keys and take a new snapshot";
  if (ChangedMeanwhile(error)) return ": another session changed the definition of this table on the target";
  if (error.find("IO Error") != std::string::npos || error.find("IO error") != std::string::npos)
    return ": DuckDB could not read or write its files";
  if (ChangedRows(error))
    return ": another session changes the same rows, or DuckDB left them half deleted when it ran out of memory; if it "
           "stays, restart the server of the target";
  if (error.find("Constraint error") != std::string::npos || error.find("Constraint Error") != std::string::npos ||
      error.find("Duplicate entry") != std::string::npos)
    return ": the target already has the key of a new row; if two keys that differ on the source are equal in the collation of "
           "the target, set duckdb_ignore_pk=ON and rebuild the table there";
  return {};
}

inline std::string SqlFailureMessage(unsigned errno_value, const std::string &sql, const std::string &tables)
{
  std::string operation;
  size_t begin = sql.find_first_not_of(" \t\r\n");
  while (begin != std::string::npos && begin < sql.size() && operation.size() < 16 &&
         ((sql[begin] >= 'A' && sql[begin] <= 'Z') || (sql[begin] >= 'a' && sql[begin] <= 'z')))
    operation += static_cast<char>(sql[begin++] & ~0x20);
  std::string message = "CDC applier: local SQL failed (errno " + std::to_string(errno_value);
  if (!operation.empty()) message += ", " + operation;
  message += tables.empty() ? ")" : ") on " + tables;
  return message;
}

using SourceQuery = std::function<std::vector<std::vector<std::string>>(const std::string &, unsigned)>;
using LockRetry = std::function<bool(const LockConflict &)>;

template <class Step>
void RetryLockConflicts(const LockRetry &wait, Step &&step)
{
  for (;;)
  {
    try
    {
      step();
      return;
    }
    catch (const LockConflict &error)
    {
      if (!wait || !wait(error)) throw;
    }
  }
}

struct Checkpoint
{
  uint64_t sequence = 0;
  std::string file;
  uint64_t position = 4;
};

struct ApplyTimings
{
  uint64_t injection_us = 0;
  uint64_t injection_wait_us = 0;
  uint64_t injection_cpu_us = 0;
  uint64_t injection_busy_us = 0;
  uint64_t injection_slowest_worker_us = 0;
  uint64_t injection_slices = 0;
  uint64_t checkpoint_us = 0;
  uint64_t commit_us = 0;
  uint64_t clear_us = 0;
  uint64_t commits = 0;
  uint64_t commit_failures = 0;
  uint64_t committer_checkpoint_us = 0;
  uint64_t committer_commit_us = 0;
  uint64_t committer_clear_us = 0;
  uint64_t ddl_us = 0;
  uint64_t decode_us = 0;
  uint64_t wait_committer_us = 0;
  uint64_t row_events = 0;
  uint64_t row_events_unknown = 0;
  uint64_t row_changes = 0;
  uint64_t staged_statement_bytes = 0;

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
          unsigned inject_workers = 1, bool pipeline = false, LockRetry lock_retry = {},
          DdlMarkerDirectory ddl_directory = {});
  ~Applier();
  void UseDdlDirectory(DdlMarkerDirectory directory);
  void UseForeignKeys(bool enabled, bool folded);
  void UseSourceQuery(SourceQuery query);
  bool NeedsForeignKeys() const;
  void WhileActive(std::function<bool()> active);
  std::pair<std::string, uint32_t> SourceLog() const;
  const char *CascadeState() const;
  void PrepareSourceState();
  std::vector<TableKey> TransferredTables();
  void AdoptForeignKeys(SourceSchema schema, const std::pair<std::string, uint32_t> &log);
  Checkpoint Current();
  Checkpoint Staged();
  void Settle();
  void Poll();
  void Quiesce();
  void Accumulate(bool enabled, uint64_t bytes);
  FlushCounters Flushes() const;
  ApplyTimings Timings();
  void Recover();
  static void SetNativeDecode(bool enabled);
  static uint64_t SkippedDdl();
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
