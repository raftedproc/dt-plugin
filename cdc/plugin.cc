#define MYSQL_SERVER 1
#include <my_global.h>
#include <mysql/plugin.h>
#include "mysqld.h"
#include "sql_class.h"
#include "sql_plugin.h"
#include "log.h"
#undef UNKNOWN
#include "handler.h"
#include "plugin.h"
#include "reader.h"
#include "spool.h"
#include "events.h"
#include "applier.h"
#include "crc32.h"
#include "metrics.h"
#include "table_filter.h"
#include "server_build.h"
#include <openssl/sha.h>
#include <dlfcn.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <future>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <thread>
#include <utility>

#include <pthread.h>
#include <sys/resource.h>

namespace myduck
{
namespace cdc
{

static my_bool enabled= false;
static my_bool apply_hold= false;
static my_bool native_decode= true;
// The reader and apply threads read these while a SQL thread may change them, so each sysvar
// keeps its plain variable and every update is mirrored into an atomic.
static std::atomic<my_bool> apply_hold_now{false};
static std::atomic<my_bool> native_decode_now{true};
static std::atomic<ulonglong> reader_max_tps_now{0};
static std::atomic<bool> exp_count_single_pass_now{true};
static std::atomic<bool> exp_known_once_now{true};
static std::atomic<bool> exp_read_ahead_now{true};
static char *source_host= nullptr;
static char *source_user= nullptr;
static char *source_password= nullptr;
static char *source_tls_ca= nullptr;
static char *source_tls_cert= nullptr;
static char *source_tls_key= nullptr;
static char *source_file= nullptr;
static char *database= nullptr;
static char *include_tables= nullptr;
static char *stream= nullptr;
static char *spool_directory= nullptr;
static unsigned int source_port= 3306;
static unsigned int server_id= 0;
static ulonglong source_position= 4;
static ulonglong batch_bytes= 4 * 1024 * 1024;
static ulonglong batch_timeout_ms= 100;
static ulonglong spool_bytes= 1024ULL * 1024 * 1024;
static ulonglong spool_group_bytes= 4 * 1024 * 1024;
static ulonglong spool_group_timeout_ms= 1000;
static ulonglong checkpoint_wal_bytes= 0;
static ulonglong checkpoint_max_interval_ms= 0;
static unsigned int vacuum_every= 0;
static my_bool vacuum_swap= false;
static unsigned int vacuum_min_dead_percent= 10;
static ulonglong vacuum_max_table_rows= 20000000;
static my_bool vacuum_online= false;
static ulonglong vacuum_copy_rows_per_sec= 0;
static unsigned int inject_workers= 1;
static my_bool apply_pipeline= true;
static ulonglong reader_max_tps= 0;
static my_bool apply_accumulate= true;
static ulonglong accumulate_bytes= 512ULL * 1024 * 1024;
static my_bool exp_crc32_hw= true;
static my_bool exp_count_single_pass= true;
static my_bool exp_known_once= true;
static my_bool exp_read_ahead= true;
static constexpr size_t max_transaction= 64 * 1024 * 1024;

struct Statistics
{
  std::string state= "STOPPED";
  std::string error;
  ulonglong received= 0;
  ulonglong applied= 0;
  ulonglong retained= 0;
  ulonglong batches= 0;
  ulonglong native_batches= 0;
  ulonglong native_fallbacks= 0;
  ulonglong position_compactions= 0;
  ulonglong position_compaction_skips= 0;
  ulonglong position_compaction_failures= 0;
  std::string received_file;
  std::string applied_file;
  std::string apply_stage= "STOPPED";
  ulonglong received_position= 0;
  ulonglong applied_position= 0;
  ulonglong pending_records= 0;
  ulonglong pending_bytes= 0;
  ulonglong oldest_pending_timestamp= 0;
  ulonglong received_commit_timestamp= 0;
  ulonglong applied_commit_timestamp= 0;
  ulonglong source_connected= 0;
  ulonglong metrics_ready= 0;
  ulonglong batch_records= 0;
  ulonglong batch_payload_bytes= 0;
  ulonglong last_apply_us= 0;
  ulonglong apply_us= 0;
  // time the applier spends in its wait-for-a-batch branch. Every stage timer covers work
  // inside one apply; this is the part between applies that no timer used to own, and on a
  // drain it is the biggest unexplained share of the window.
  ulonglong wait_batch_us= 0;
  // Housekeeping - publishing counters and discarding spool segments - runs on the same
  // thread that hands batches to the committer. Its share of the window is what decides
  // whether it belongs there.
  ulonglong reclaim_us= 0;
  // The sum of the stage times is not the span the committer was alive for. The difference
  // between the two is the idle between flushes, which no per-stage counter can show.
  ulonglong first_flush_offset_us= 0;
  ulonglong last_flush_offset_us= 0;
  bool flush_span_started= false;
  ulonglong idle_wait_us= 0;
  ulonglong idle_calls= 0;
  ulonglong reclaim_calls= 0;
  ulonglong wait_batch_calls= 0;
  ulonglong spool_read_us= 0;
  ulonglong crc32_hw_runs= 0;
  ulonglong count_single_pass_runs= 0;
  ulonglong known_once_runs= 0;
  ulonglong read_ahead_runs= 0;
  ulonglong read_ahead_discards= 0;
  ulonglong read_ahead_us= 0;
  ulonglong decode_us= 0;
  ulonglong wait_committer_us= 0;
  ulonglong apply_calls= 0;
  ulonglong last_injection_us= 0;
  ulonglong last_injection_wait_us= 0;
  ulonglong last_injection_cpu_us= 0;
  ulonglong last_injection_workers_us= 0;
  ulonglong last_injection_slowest_worker_us= 0;
  ulonglong last_injection_slices= 0;
  ulonglong last_checkpoint_us= 0;
  ulonglong last_commit_us= 0;
  ulonglong last_ddl_us= 0;
  ulonglong injection_us= 0;
  ulonglong injection_wait_us= 0;
  ulonglong injection_cpu_us= 0;
  ulonglong injection_workers_us= 0;
  ulonglong injection_slices= 0;
  ulonglong flush_us= 0;
  ulonglong commit_us= 0;
  ulonglong last_clear_us= 0;
  ulonglong clear_us= 0;
  ulonglong commit_calls= 0;
  ulonglong commit_failures= 0;
  // The stage path belongs to the engine: the merge runs inside the checkpoint DELETE and the
  // stage-table flushes inside the inject workers' statements, where only the engine can time them.
  // These are absolute totals read through the engine API, not deltas.
  ulonglong flush_only_us= 0;
  ulonglong merge_us= 0;
  ulonglong last_flush_only_us= 0;
  ulonglong last_merge_us= 0;
  ulonglong stage_rows= 0;
  ulonglong rows_deleted= 0;
  ulonglong rows_inserted= 0;
  ulonglong rows_deleted_unknown= 0;
  ulonglong merge_rows_targets= 0;
  ulonglong merge_table_targets= 0;
  ulonglong merge_parallel_runs= 0;
  ulonglong merge_parallel_tables= 0;
  ulonglong merge_cpu_us= 0;
  ulonglong last_merge_cpu_us= 0;
  ulonglong selection_us= 0;
  ulonglong keys_create_us= 0;
  ulonglong keys_drop_us= 0;
  ulonglong keys_fill_us= 0;
  ulonglong materialize_us= 0;
  ulonglong retention_materialize_us= 0;
  ulonglong delete_us= 0;
  ulonglong insert_us= 0;
  ulonglong stage_rows_in= 0;
  ulonglong dedup_cross_hits= 0;
  ulonglong stage_chunk_allocs= 0;
  ulonglong stage_chunk_rows= 0;
  ulonglong key_arena_runs= 0;
  ulonglong key_arena_bytes= 0;
  ulonglong dedup_batch_runs= 0;
  ulonglong dedup_batch_rows= 0;
  ulonglong chunk_rows_runs= 0;
  ulonglong flush_stage_rows= 0;
  ulonglong flush_keys= 0;
  ulonglong flush_keys_total= 0;
  // Gauge: spool records received and not applied, computed from received and applied under the
  // same lock that publishes both, so the three never describe two different instants.
  ulonglong backlog_records= 0;
  VolumeCounters volume;
  ulonglong buffered_records= 0;
  ulonglong buffered_bytes= 0;
  ulonglong spool_groups= 0;
  ulonglong last_spool_group_records= 0;
  ulonglong last_spool_group_bytes= 0;
  ulonglong last_spool_group_us= 0;
  ulonglong flushes= 0;
  ulonglong flushed_batches= 0;
  ulonglong max_flush_batches= 0;
  ulonglong flushes_submitted= 0;
  ulonglong flush_failures= 0;
  ulonglong flush_batches_submitted= 0;
  ulonglong spool_index_bytes= 0;
  ulonglong spool_records= 0;
  ulonglong background_checkpoints= 0;
  ulonglong vacuum_checkpoints= 0;
  ulonglong vacuum_checkpoint_failures= 0;
  ulonglong last_vacuum_checkpoint_us= 0;
  ulonglong max_vacuum_checkpoint_us= 0;
  ulonglong compaction_phase= 0;
  ulonglong compactions= 0;
  ulonglong compaction_failures= 0;
  ulonglong compaction_rounds= 0;
  ulonglong last_compaction_copy_us= 0;
  ulonglong last_compaction_swap_us= 0;
  ulonglong max_compaction_swap_us= 0;
  ulonglong last_compaction_keys= 0;
  ulonglong background_checkpoint_failures= 0;
  ulonglong last_background_checkpoint_us= 0;
  ulonglong max_background_checkpoint_us= 0;
  ulonglong apply_lock_waits= 0;
  ulonglong apply_lock_retries= 0;
  ulonglong apply_lock_wait_us= 0;
  bool apply_lock_waiting= false;
};

static Statistics statistics;
// One publication epoch for the status block, advanced under `lock` by the flush, timing and spool
// publications. Not every writer advances it (the reader's volume, the idle and wait counters, the
// checkpoint and compaction reports do not), so equal epochs before and after a read show that no
// such publication ran in between, not that the block is one instant.
static StatusEpoch status_epoch;
static std::mutex lock;
// How long threads wait to enter the statistics mutex. The lock guards a struct of plain
// integers that is published several times per batch from the applier, from the committer
// and from every status poll; if the wait is a real share of the window the struct wants
// atomics or a seqlock instead.
static std::atomic<ulonglong> stats_lock_wait_us(0);
static std::atomic<ulonglong> stats_lock_calls(0);

struct StatsLock
{
  StatsLock()
  {
    auto started= std::chrono::steady_clock::now();
    lock.lock();
    stats_lock_wait_us.fetch_add(
        static_cast<ulonglong>(std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now() - started).count()), std::memory_order_relaxed);
    stats_lock_calls.fetch_add(1, std::memory_order_relaxed);
  }
  ~StatsLock() { lock.unlock(); }
  StatsLock(const StatsLock &)= delete;
  StatsLock &operator=(const StatsLock &)= delete;
};
static std::condition_variable wake;
static std::thread worker;
static std::atomic<bool> terminating{false};
static std::atomic<bool> requested{false};
static std::atomic<uint64_t> generation{0};
static plugin_ref engine= nullptr;
static const duckdb_engine_api_v1 *engine_api= nullptr;
static std::mutex shutdown_lock;

const duckdb_engine_api_v1 *EngineApi()
{
  return engine_api;
}

void WarnPositionCompaction(const char *error)
{
  static std::atomic<int64_t> last{0};
  const int64_t now= std::chrono::duration_cast<std::chrono::seconds>(
      std::chrono::steady_clock::now().time_since_epoch()).count() + 1;
  int64_t before= last.load();
  if (before != 0 && now - before < 60) return;
  if (!last.compare_exchange_strong(before, now)) return;
  sql_print_warning("DuckDB CDC: compaction of the CDC position table failed: %s", error);
}

static bool EngineComplete(const duckdb_engine_api_v1 *api)
{
  return api->checkpointer_start && api->checkpointer_stop && api->checkpointer_vacuum_due &&
         api->checkpointer_run_vacuum && api->stage_set_worker &&
         api->stage_request_merge && api->stage_take_merge && api->stage_clear &&
         api->stage_clear_all && api->native_create && api->native_destroy && api->native_known &&
         api->native_describe && api->native_forget && api->native_prepare && api->native_inject &&
         api->compact_alone && api->checkpointer_start_online;
}

static std::string Value(const char *s)
{
  return s ? s : "";
}

static std::string FilterHash(const TableSelection &selection)
{
  const auto &canonical= selection.Canonical();
  unsigned char digest[SHA256_DIGEST_LENGTH];
  if (!SHA256(reinterpret_cast<const unsigned char *>(canonical.data()), canonical.size(), digest))
    throw std::runtime_error("CDC: cannot hash table selection");
  static const char hex[]= "0123456789abcdef";
  std::string result;
  for (auto byte : digest) { result+= hex[byte >> 4]; result+= hex[byte & 15]; }
  return result;
}

static void State(const std::string &value)
{
  StatsLock guard;
  statistics.state= value;
  if (value == "STOPPED")
  {
    statistics.source_connected= 0;
    statistics.apply_stage= "STOPPED";
  }
  status_epoch.Publish();
}

static bool Active()
{
  return requested.load() && !terminating.load();
}

static void Pause(unsigned milliseconds)
{
  std::unique_lock<std::mutex> guard(lock);
  wake.wait_for(guard, std::chrono::milliseconds(milliseconds));
}

static void PauseWhileActive(std::chrono::milliseconds total)
{
  const auto deadline= std::chrono::steady_clock::now() + total;
  std::unique_lock<std::mutex> guard(lock);
  while (Active() && std::chrono::steady_clock::now() < deadline)
    wake.wait_until(guard, deadline);
}

class LockWait
{
public:
  void Conflict(const std::string &error)
  {
    const auto now= std::chrono::steady_clock::now();
    const bool started= !active_;
    bool remind= false;
    if (started)
    {
      active_= true;
      since_= now;
      mark_= now;
      reminded_= now;
      attempts_= 0;
    }
    else if (now - reminded_ >= std::chrono::seconds(60))
    {
      remind= true;
      reminded_= now;
    }
    ++attempts_;
    {
      StatsLock guard;
      if (started) ++statistics.apply_lock_waits;
      ++statistics.apply_lock_retries;
      statistics.apply_lock_wait_us+= Micros(now - mark_);
      statistics.apply_lock_waiting= true;
      status_epoch.Publish();
    }
    mark_= now;
    if (started)
      sql_print_warning("DuckDB CDC: a lock held by another session blocks the applier; the open "
                        "transaction was rolled back and the batches after the last committed "
                        "position are retried until the lock is released: %s", error.c_str());
    else if (remind)
      sql_print_warning("DuckDB CDC: the applier has been waiting for a lock for %llu s "
                        "(%llu attempts): %s", static_cast<ulonglong>(Micros(now - since_) / 1000000),
                        static_cast<ulonglong>(attempts_), error.c_str());
  }
  void End(bool resumed)
  {
    if (!active_) return;
    const auto now= std::chrono::steady_clock::now();
    active_= false;
    {
      StatsLock guard;
      statistics.apply_lock_wait_us+= Micros(now - mark_);
      statistics.apply_lock_waiting= false;
      status_epoch.Publish();
    }
    if (resumed)
      sql_print_information("DuckDB CDC: the lock wait ended after %llu ms and %llu attempts; "
                            "the applier resumed", static_cast<ulonglong>(Micros(now - since_) / 1000),
                            static_cast<ulonglong>(attempts_));
  }
  std::chrono::milliseconds Backoff() const
  {
    uint64_t delay= 250;
    for (uint64_t i= 1; i < attempts_ && delay < 4000; ++i) delay*= 2;
    return std::chrono::milliseconds(std::min<uint64_t>(delay, 4000));
  }

private:
  static uint64_t Micros(std::chrono::steady_clock::duration span)
  {
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(span).count());
  }
  bool active_= false;
  uint64_t attempts_= 0;
  std::chrono::steady_clock::time_point since_, mark_, reminded_;
};

static ulonglong ClockMicros(clockid_t clock)
{
  timespec now{};
  if (clock_gettime(clock, &now) != 0) return 0;
  return ulonglong(now.tv_sec) * 1000000 + ulonglong(now.tv_nsec) / 1000;
}

static std::mutex apply_clock_lock;
static clockid_t apply_clock{};
static bool apply_clock_live= false;
static ulonglong apply_cpu_final= 0;

struct ApplyClock
{
  ApplyClock()
  {
    clockid_t clock;
    if (pthread_getcpuclockid(pthread_self(), &clock) != 0) return;
    std::lock_guard<std::mutex> guard(apply_clock_lock);
    apply_clock= clock;
    apply_clock_live= true;
  }
  ~ApplyClock()
  {
    std::lock_guard<std::mutex> guard(apply_clock_lock);
    if (apply_clock_live) apply_cpu_final= ClockMicros(CLOCK_THREAD_CPUTIME_ID);
    apply_clock_live= false;
  }
};

static ulonglong ApplyThreadCpuNow()
{
  std::lock_guard<std::mutex> guard(apply_clock_lock);
  return apply_clock_live ? ClockMicros(apply_clock) : apply_cpu_final;
}

static ulonglong ProcessCpuNow()
{
  rusage usage{};
  if (getrusage(RUSAGE_SELF, &usage) != 0) return 0;
  return ulonglong(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000000 +
         ulonglong(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec);
}

static bool ServerReady()
{
  mysql_mutex_lock(&LOCK_server_started);
  bool ready= mysqld_server_started != 0;
  mysql_mutex_unlock(&LOCK_server_started);
  if (!ready)
    return false;
  mysql_mutex_lock(&LOCK_plugin);
  ready= engine && plugin_state(engine) == PLUGIN_IS_READY;
  mysql_mutex_unlock(&LOCK_plugin);
  return ready && engine_api && engine_api->is_ready();
}

static void PendingSnapshot(const PendingMetrics &pending)
{
  statistics.pending_records= pending.Records();
  statistics.pending_bytes= pending.Bytes();
  statistics.oldest_pending_timestamp= pending.Oldest();
}

static void ReportVacuum(void *, const duckdb_checkpoint_report *result)
{
  bool failed= false;
  {
    StatsLock guard;
    ++statistics.vacuum_checkpoints;
    statistics.last_vacuum_checkpoint_us= result->microseconds;
    if (result->microseconds > statistics.max_vacuum_checkpoint_us)
      statistics.max_vacuum_checkpoint_us= result->microseconds;
    failed= result->failed != 0;
    if (failed) ++statistics.vacuum_checkpoint_failures;
  }
  // Error logging writes a file; do it without the statistics lock, which the applier's
  // Pause() and every SHOW STATUS function also take.
  if (failed)
    sql_print_warning("DuckDB CDC: vacuum checkpoint failed: %s",
                      result->error ? result->error : "");
}

static void ReportCheckpoint(void *, const duckdb_checkpoint_report *result)
{
  bool failed= false;
  {
    StatsLock guard;
    ++statistics.background_checkpoints;
    statistics.last_background_checkpoint_us= result->microseconds;
    if (result->microseconds > statistics.max_background_checkpoint_us)
      statistics.max_background_checkpoint_us= result->microseconds;
    failed= result->failed != 0;
    if (failed) ++statistics.background_checkpoint_failures;
  }
  if (failed)
    sql_print_warning("DuckDB CDC: background checkpoint failed: %s",
                      result->error ? result->error : "");
}

static void ReportCompaction(void *, const duckdb_compaction_report *result)
{
  bool failed= false;
  {
    StatsLock guard;
    statistics.compaction_phase= result->phase;
    if (!result->finished) return;
    statistics.last_compaction_copy_us= result->copy_us;
    statistics.compaction_rounds+= result->rounds;
    failed= result->failed != 0;
    if (failed)
      ++statistics.compaction_failures;
    else
    {
      ++statistics.compactions;
      statistics.last_compaction_swap_us= result->swap_us;
      statistics.last_compaction_keys= result->keys;
      if (result->swap_us > statistics.max_compaction_swap_us)
        statistics.max_compaction_swap_us= result->swap_us;
    }
  }
  if (failed)
    sql_print_warning("DuckDB CDC: online compaction failed: %s",
                      result->error ? result->error : "");
}

class BackgroundCheckpointer
{
public:
  BackgroundCheckpointer(uint64_t wal_bytes, uint32_t vacuum_every, const std::string &swap_schema,
                         bool online)
      : handle_(online ? Online(wal_bytes, vacuum_every, swap_schema)
                       : engine_api->checkpointer_start(wal_bytes, ReportCheckpoint, vacuum_every, ReportVacuum,
                                                        swap_schema.c_str(), vacuum_min_dead_percent,
                                                        vacuum_max_table_rows, checkpoint_max_interval_ms, nullptr))
  {
    if (!handle_)
      throw std::runtime_error("CDC: cannot start the background checkpoint");
  }
  ~BackgroundCheckpointer() { engine_api->checkpointer_stop(handle_); }
  bool VacuumDue() { return engine_api->checkpointer_vacuum_due(handle_) != 0; }
  void RunVacuum() { engine_api->checkpointer_run_vacuum(handle_); }
  BackgroundCheckpointer(const BackgroundCheckpointer &)= delete;
  BackgroundCheckpointer &operator=(const BackgroundCheckpointer &)= delete;

private:
  static void *Online(uint64_t wal_bytes, uint32_t vacuum_every, const std::string &swap_schema)
  {
    if (!engine_api->checkpointer_start_online)
      throw std::runtime_error("CDC: the DuckDB engine has no online compaction");
    return engine_api->checkpointer_start_online(wal_bytes, ReportCheckpoint, vacuum_every, ReportVacuum,
                                                 swap_schema.c_str(), vacuum_min_dead_percent,
                                                 vacuum_max_table_rows, vacuum_copy_rows_per_sec,
                                                 ReportCompaction, checkpoint_max_interval_ms, nullptr);
  }
  void *handle_;
};

static void Run()
{
  // A batch is read from the spool into memory in one piece, so a batch budget close to the
  // spool budget multiplies the memory the applier needs without making applying faster.
  if (batch_bytes * 4 > spool_bytes)
    throw std::runtime_error("CDC: duckdb_cdc_batch_bytes must not exceed a quarter of "
                             "duckdb_cdc_spool_bytes");
  {
    StatsLock guard;
    statistics.metrics_ready= 0;
    statistics.source_connected= 0;
    statistics.state= "RECOVERING";
    statistics.apply_stage= "RECOVERING";
  }
  if (Value(source_host).empty() || Value(source_user).empty() || Value(source_file).empty())
    throw std::runtime_error("CDC: source_host, source_user and source_file are required");
  const bool filtered= include_tables != nullptr;
  if (filtered == !Value(database).empty())
    throw std::runtime_error("CDC: configure exactly one of database and include_tables");
  if (filtered && vacuum_swap && vacuum_every && checkpoint_wal_bytes)
    throw std::runtime_error("CDC: duckdb_cdc_vacuum_swap compacts the tables of duckdb_cdc_database and cannot be used with include_tables");
  if (!server_id)
    throw std::runtime_error("CDC: configure a unique nonzero server_id for this reader");
  std::unique_ptr<TableSelection> selection;
  if (filtered) selection= std::make_unique<TableSelection>(Value(include_tables), lower_case_table_names);
  std::string name= Value(stream);
  std::string identity= Value(source_host) + ":" + std::to_string(source_port) + "/" +
                        Value(database) + "/" + Value(source_file) + ":" +
                        std::to_string(source_position);
  if (filtered) identity= "CDC_FILTER_V1:" + identity + ":" + FilterHash(*selection);
  LockWait lock_wait;
  struct LockWaitScope
  {
    LockWait &wait;
    ~LockWaitScope() { wait.End(false); }
  } lock_wait_scope{lock_wait};
  std::unique_ptr<Applier> applier;
  auto open_applier= [&](bool recover) {
    while (Active())
    {
      try
      {
        auto opened= std::make_unique<Applier>(Value(database), name, identity, Value(source_file),
                                               source_position, selection.get(), inject_workers,
                                               apply_pipeline);
        opened->Accumulate(apply_accumulate, accumulate_bytes);
        if (recover) opened->Recover();
        applier= std::move(opened);
        return true;
      }
      catch (const LockConflict &error)
      {
        lock_wait.Conflict(error.what());
      }
      PauseWhileActive(lock_wait.Backoff());
    }
    return false;
  };
  if (!open_applier(false))
    return;
  lock_wait.End(true);
  auto checkpoint= applier->Current();
  std::string directory= Value(spool_directory);
  if (directory.empty())
    directory= std::string(mysql_real_data_home) + "/duckdb_cdc";
  Spool spool(directory, identity + "/" + name, checkpoint.sequence + 1, spool_bytes);
  auto last= spool.Last();
  if (last.sequence && last.sequence < checkpoint.sequence)
    throw std::runtime_error("CDC: spool precedes applied checkpoint; restore the matching spool");
  if (last.sequence > checkpoint.sequence)
  {
    auto pending= spool.ReadAfter(checkpoint.sequence, 1);
    if (pending.empty() || pending.front().sequence != checkpoint.sequence + 1)
      throw std::runtime_error("CDC: gap between spool and checkpoint");
  }
  // These options only act through the background checkpointer, so a configuration that sets
  // them while the checkpointer is off looks enabled and does nothing.
  if (!checkpoint_wal_bytes && (vacuum_every || vacuum_swap || vacuum_online))
    sql_print_warning("DuckDB CDC: duckdb_cdc_vacuum_every, duckdb_cdc_vacuum_swap and "
                      "duckdb_cdc_vacuum_online act only inside the background checkpoint; "
                      "set duckdb_cdc_checkpoint_wal_bytes above 0 to enable them");
  if (!apply_pipeline && apply_accumulate)
    sql_print_warning("DuckDB CDC: duckdb_cdc_apply_accumulate needs duckdb_cdc_apply_pipeline; "
                      "the applier commits every batch");
  std::unique_ptr<BackgroundCheckpointer> background_checkpointer;
  if (checkpoint_wal_bytes)
  {
    const bool online= vacuum_online && vacuum_swap && vacuum_every && !Value(database).empty() &&
                       (inject_workers > 1 || apply_pipeline);
    if (vacuum_online && !online)
      sql_print_warning("DuckDB CDC: duckdb_cdc_vacuum_online needs duckdb_cdc_vacuum_swap, "
                        "duckdb_cdc_vacuum_every, duckdb_cdc_database and staged apply; using copy-and-swap");
    background_checkpointer= std::make_unique<BackgroundCheckpointer>(
        checkpoint_wal_bytes, vacuum_every, vacuum_swap ? Value(database) : std::string(), online);
  }
  PendingMetrics pending_metrics;
  uint64_t recovered_commit= 0;
  for (uint64_t sequence= checkpoint.sequence; sequence < last.sequence;)
  {
    auto records= spool.ReadAfter(sequence, batch_bytes);
    if (records.empty())
      throw std::runtime_error("CDC: missing replay backlog");
    for (const auto &record : records)
    {
      auto times= PayloadTimes(record.payload);
      pending_metrics.Add(record.sequence, record.payload.size(), times);
      if (times.commit)
        recovered_commit= times.commit;
      sequence= record.sequence;
    }
  }
  ReaderConfig config;
  config.host= Value(source_host);
  config.port= source_port;
  config.user= Value(source_user);
  config.password= Value(source_password);
  config.server_id= server_id;
  if (filtered) config.expected_lower_case_table_names= lower_case_table_names;
  config.tls_ca= Value(source_tls_ca);
  config.tls_cert= Value(source_tls_cert);
  config.tls_key= Value(source_tls_key);
  std::atomic<bool> reading{true};
  std::atomic<bool> source_verified{!filtered};
  std::string reader_error;
  std::mutex reader_lock;
  std::mutex publication_lock;
  // The spool's disk bytes and its resident index are reported together, and the index is not
  // part of any budget: it grows with the record count, not with the payload.
  struct SpoolFigures
  {
    uint64_t bytes;
    uint64_t index_bytes;
    uint64_t records;
  };
  auto spool_figures= [&] {
    return SpoolFigures{spool.Bytes(), spool.IndexBytes(), spool.Records()};
  };
  auto publish_spool= [&](const SpoolFigures &figures) {
    statistics.retained= figures.bytes;
    statistics.spool_index_bytes= figures.index_bytes;
    statistics.spool_records= figures.records;
    status_epoch.Publish();
  };
  auto retained= spool.Bytes();
  uint64_t reader_retained= retained;
  const uint64_t reader_reserve= max_transaction + spool_group_bytes + 1024 * 1024;
  auto backpressure= [&] {
    if (reader_retained + reader_reserve >= spool_bytes)
      reader_retained= spool.Bytes();
    return reader_retained + reader_reserve >= spool_bytes;
  };
  {
    StatsLock guard;
    statistics.received= last.sequence ? last.sequence : checkpoint.sequence;
    statistics.applied= checkpoint.sequence;
    statistics.received_file= last.sequence ? last.source_file : checkpoint.file;
    statistics.received_position= last.sequence ? last.source_position : checkpoint.position;
    statistics.applied_file= checkpoint.file;
    statistics.applied_position= checkpoint.position;
    statistics.received_commit_timestamp= recovered_commit;
    statistics.applied_commit_timestamp= 0;
    PendingSnapshot(pending_metrics);
    statistics.metrics_ready= filtered ? 0 : 1;
    statistics.apply_stage= filtered ? "RECOVERING" : "IDLE";
    statistics.backlog_records= BacklogRecords(statistics.received, statistics.applied);
    publish_spool(spool_figures());
    statistics.buffered_records= 0;
    statistics.buffered_bytes= 0;
    statistics.error.clear();
    statistics.state= "CONNECTING";
  }
  std::vector<SpoolRecord> receive_group;
  uint64_t receive_group_bytes= 0;
  auto group_started= std::chrono::steady_clock::now();
  auto flush_group= [&] {
    if (receive_group.empty()) return;
    std::vector<EventTimes> times;
    times.reserve(receive_group.size());
    for (const auto &record : receive_group) times.push_back(PayloadTimes(record.payload));
    // AppendBatch fsyncs the group. It must run outside publication_lock: the applier takes
    // that lock in publish_applied() and reclaim() after every commit and would otherwise wait
    // for the reader's fsync, and the wait would also delay spool reclamation.
    auto started= std::chrono::steady_clock::now();
    auto last_sequence= spool.AppendBatch(receive_group);
    auto us= std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now() - started).count();
    std::lock_guard<std::mutex> publication(publication_lock);
    // Read the spool figures under the lock: the applier publishes its own, smaller figures from
    // reclaim() under the same lock, and a snapshot taken earlier would overwrite them with a
    // stale value.
    auto figures= spool_figures();
    reader_retained= figures.bytes;
    {
      StatsLock guard;
      // The applier may have read and applied this group before it is published here, because
      // the append no longer excludes it. The records still go through the queue so that their
      // commit timestamp is not lost, and the queue is pruned immediately afterwards.
      uint64_t sequence= last_sequence - receive_group.size() + 1;
      for (size_t i= 0; i < receive_group.size(); ++i, ++sequence)
      {
        pending_metrics.Add(sequence, receive_group[i].payload.size(), times[i]);
        if (times[i].commit) statistics.received_commit_timestamp= times[i].commit;
      }
      const uint64_t commit= pending_metrics.AppliedThrough(statistics.applied);
      if (commit) statistics.applied_commit_timestamp= commit;
      // received must never fall below applied: a monitor that subtracts them would otherwise
      // see a nonsense number while this group is being published.
      statistics.received=
          std::max<ulonglong>(statistics.received, std::max<ulonglong>(statistics.applied, last_sequence));
      statistics.received_file= receive_group.back().source_file;
      statistics.received_position= receive_group.back().source_position;
      PendingSnapshot(pending_metrics);
      publish_spool(figures);
      statistics.backlog_records= BacklogRecords(statistics.received, statistics.applied);
      status_epoch.Publish();
      statistics.buffered_records= 0;
      statistics.buffered_bytes= 0;
      ++statistics.spool_groups;
      statistics.last_spool_group_records= receive_group.size();
      statistics.last_spool_group_bytes= receive_group_bytes;
      statistics.last_spool_group_us= us;
    }
    receive_group.clear();
    receive_group_bytes= 0;
    wake.notify_all();
  };
  auto flush_due= [&] {
    if (!receive_group.empty() && std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - group_started).count() >=
        static_cast<int64_t>(spool_group_timeout_ms))
      flush_group();
  };
  auto throttle_start= std::chrono::steady_clock::now();
  uint64_t throttled= 0;
  ulonglong throttle_rate= 0;
  auto throttle= [&] {
    const ulonglong rate= reader_max_tps_now.load(std::memory_order_relaxed);
    if (!rate)
    {
      throttle_rate= 0;
      return;
    }
    auto now= std::chrono::steady_clock::now();
    if (rate != throttle_rate)
    {
      throttle_rate= rate;
      throttle_start= now;
      throttled= 0;
    }
    ++throttled;
    auto due= throttle_start + std::chrono::microseconds(throttled * 1000000 / rate);
    if (now - due > std::chrono::seconds(1))
    {
      throttle_start= now;
      throttled= 0;
      return;
    }
    if (due - now > std::chrono::milliseconds(1))
    {
      flush_due();
      std::this_thread::sleep_until(due);
    }
  };
  auto append= [&](const std::string &file, uint64_t position, std::string payload) {
    throttle();
    uint64_t size= SPOOL_RECORD_HEADER_BYTES + file.size() + payload.size();
    if (!receive_group.empty() && size > spool_group_bytes - receive_group_bytes)
      flush_group();
    if (receive_group.empty()) group_started= std::chrono::steady_clock::now();
    const uint64_t payload_bytes= payload.size();
    receive_group.push_back({0, file, position, std::move(payload)});
    receive_group_bytes+= size;
    {
      StatsLock guard;
      statistics.buffered_records= receive_group.size();
      statistics.buffered_bytes= receive_group_bytes;
      // Payload and framed bytes are two different answers to "how much": the record as the spool
      // stores it and the record as it came off the wire. They are counted here, where the record
      // is still whole, instead of being derived from the spool size later.
      statistics.volume.Receive(payload_bytes, size);
    }
    if (receive_group_bytes >= spool_group_bytes) flush_group();
  };
  auto publish_applied= [&] {
    std::lock_guard<std::mutex> publication(publication_lock);
    StatsLock guard;
    statistics.applied= checkpoint.sequence;
    statistics.applied_file= checkpoint.file;
    statistics.applied_position= checkpoint.position;
    // The reader publishes received after its own group, and the applier can be ahead of it: a
    // monitor that subtracts the two would then see a negative backlog in unsigned arithmetic, so
    // received is raised here rather than left to the next group publication.
    statistics.received=
        std::max<ulonglong>(statistics.received, std::max<ulonglong>(statistics.applied, 0));
    auto commit= pending_metrics.AppliedThrough(checkpoint.sequence);
    if (commit)
      statistics.applied_commit_timestamp= commit;
    PendingSnapshot(pending_metrics);
    statistics.backlog_records= BacklogRecords(statistics.received, statistics.applied);
    status_epoch.Publish();
  };
  const std::string resume_file= last.sequence ? last.source_file : checkpoint.file;
  const uint64_t resume_position= last.sequence ? last.source_position : checkpoint.position;
  std::thread reader([&] {
    try
    {
      std::string file= resume_file;
      uint64_t position= resume_position;
      while (reading.load() && Active())
      {
        flush_due();
        if (backpressure())
        {
          flush_group();
          State("BACKPRESSURE");
          Pause(100);
          continue;
        }
        try
        {
          Reader connection(config);
          connection.Open(file, position);
          source_verified.store(true);
          {
            StatsLock guard;
            statistics.state= "RUNNING";
            statistics.source_connected= 1;
            statistics.error.clear();
          }
          std::string format;
          std::string transaction;
          bool standalone= false;
          RawEvent event;
          while (reading.load() && Active())
          {
            flush_due();
            if (!connection.Next(event)) break;
            if (event.bytes.size() < 19)
              throw std::runtime_error("CDC: invalid upstream event");
            unsigned type= static_cast<unsigned char>(event.bytes[4]);
            if (type == 15)
            {
              if (!transaction.empty())
                throw std::runtime_error("CDC: format changed inside a transaction");
              format= event.bytes;
              continue;
            }
            if (filtered && type == 28)
              throw std::runtime_error("CDC: upstream incident event is unsupported with table selection");
            if (type == 28 || ((type == 5 || type == 13 || type == 14) && transaction.empty()))
              continue;
            if (type == 4 || type == 27 || type == 161 || type == 163 || type == 3)
            {
              if (!transaction.empty())
                throw std::runtime_error("CDC: unexpected metadata inside a transaction");
              if (type == 4 && !format.empty() &&
                  (event.file != file || event.next_position != position))
              {
                append(event.file, event.next_position, format);
                file= event.file;
                position= event.next_position;
              }
              continue;
            }
            if (type == 162)
            {
              if (!transaction.empty() || format.empty() || event.bytes.size() < 32)
                throw std::runtime_error("CDC: invalid GTID boundary");
              auto flags= static_cast<unsigned char>(event.bytes[31]);
              if (flags & 0xc0)
                throw std::runtime_error("CDC: XA is unsupported");
              standalone= flags & 1;
              transaction= format;
            }
            if (transaction.empty())
              throw std::runtime_error("CDC: upstream transaction has no MariaDB GTID");
            if (event.bytes.size() > max_transaction - transaction.size())
              throw std::runtime_error("CDC: source transaction exceeds 64 MiB MVP limit");
            transaction+= event.bytes;
            bool finished= type == 16 || (standalone && type == 2);
            if (type == 2 && !standalone)
              finished= DecodeEffects(format + event.bytes, Value(database)).transaction_end;
            if (finished)
            {
              append(event.file, event.next_position, std::move(transaction));
              file= event.file;
              position= event.next_position;
              transaction.clear();
              {
                StatsLock guard;
                if (statistics.state == "CONNECTING" || statistics.state == "BACKPRESSURE")
                  statistics.state= "RUNNING";
              }
              if (backpressure())
                break;
            }
          }
          {
            StatsLock guard;
            statistics.source_connected= 0;
          }
        }
        catch (const ReaderError &error)
        {
          if (!error.retryable)
            throw;
          StatsLock guard;
          statistics.state= "CONNECTING";
          statistics.source_connected= 0;
          statistics.error= error.what();
        }
        flush_due();
        if (reading.load() && Active())
          Pause(100);
      }
      flush_group();
    }
    catch (const std::exception &error)
    {
      std::lock_guard<std::mutex> guard(reader_lock);
      reader_error= error.what();
    }
    catch (...)
    {
      std::lock_guard<std::mutex> guard(reader_lock);
      reader_error= "CDC: unexpected reader failure";
    }
    {
      StatsLock guard;
      statistics.source_connected= 0;
      statistics.buffered_records= 0;
      statistics.buffered_bytes= 0;
    }
    reading.store(false);
    wake.notify_all();
  });
  // Flushes() belongs to this Applier and starts at zero, so the status counters are published
  // as deltas against the values already reported from it: disabling and enabling CDC must not
  // make them fall. The state has to live outside the loop, or every pass would add the whole
  // accumulated count again.
  FlushCounters published_flushes;
  auto publish_flushes= [&] {
    if (!applier) return;
    auto counters= applier->Flushes();
    // The committed figures describe flushes whose COMMIT returned and whose stage was released;
    // the sent and failed ones are different events and have their own counters, so the ratio of
    // flushes to elapsed time is never inflated by a flush that never committed.
    statistics.flushes+= counters.flushes - published_flushes.flushes;
    {
      // wall clock since the first flush, so a reader can compare the span the committer
      // was alive with the sum of the stage times it reports
      static const auto origin= std::chrono::steady_clock::now();
      auto now_us= static_cast<ulonglong>(std::chrono::duration_cast<std::chrono::microseconds>(
          std::chrono::steady_clock::now() - origin).count());
      if (counters.flushes != published_flushes.flushes)
      {
        if (!statistics.flush_span_started) { statistics.first_flush_offset_us= now_us; statistics.flush_span_started= true; }
        statistics.last_flush_offset_us= now_us;
      }
    }
    statistics.flushed_batches+= counters.batches - published_flushes.batches;
    statistics.max_flush_batches=
        std::max<ulonglong>(statistics.max_flush_batches, counters.max_batches);
    statistics.flushes_submitted+= counters.submitted - published_flushes.submitted;
    statistics.flush_batches_submitted+= counters.submitted_batches -
                                         published_flushes.submitted_batches;
    statistics.flush_failures+= counters.failed - published_flushes.failed;
    published_flushes= counters;
  };
  // Timings() hands out the work done since the last call, and the committer can finish the last
  // flush of a batch after Apply() has returned, in Settle(). It has to live outside the loop:
  // the Settle before a vacuum and the exit path both publish from it, not only Apply().
  auto publish_timings= [&]() {
    if (!applier) return;
    auto stages= applier->Timings();
    // In the staged modes the checkpoint UPDATE and the COMMIT run on the committer thread,
    // which reports its own time; both parts belong to the same counters.
    const uint64_t checkpoint= stages.checkpoint_us + stages.committer_checkpoint_us;
    const uint64_t commit= stages.commit_us + stages.committer_commit_us;
    StatsLock guard;
    // This also runs on idle passes, and the deltas are zero when nothing finished. The last
    // measurements describe the last completed operation, so an empty pass must not clear them:
    // only a non-zero delta replaces the figure it belongs to.
    // The injection figures of one phase belong together: the wait is a part of the phase and
    // the workers' sums describe the same flush, so they are published as one sample whenever a
    // phase completed. The wait of a phase that never blocked the applying thread is a real
    // zero and is published as such.
    if (stages.injection_us)
    {
      statistics.last_injection_us= stages.injection_us;
      statistics.last_injection_wait_us= stages.injection_wait_us;
      statistics.last_injection_cpu_us= stages.injection_cpu_us;
      statistics.last_injection_workers_us= stages.injection_busy_us;
      statistics.last_injection_slowest_worker_us= stages.injection_slowest_worker_us;
      statistics.last_injection_slices= stages.injection_slices;
    }
    // The stage release is a gauge of its own: a flush that released nothing leaves the last
    // measurement alone, exactly like the checkpoint and the COMMIT above.
    const uint64_t clear= stages.clear_us + stages.committer_clear_us;
    if (checkpoint) statistics.last_checkpoint_us= checkpoint;
    if (commit) statistics.last_commit_us= commit;
    if (clear) statistics.last_clear_us= clear;
    if (stages.ddl_us) statistics.last_ddl_us= stages.ddl_us;
    statistics.clear_us+= clear;
    statistics.commit_calls+= stages.commits;
    statistics.commit_failures+= stages.commit_failures;
    statistics.volume.row_events+= stages.row_events;
    statistics.volume.row_events_unknown+= stages.row_events_unknown;
    statistics.volume.row_changes+= stages.row_changes;
    statistics.volume.staged_statement_bytes+= stages.staged_statement_bytes;
    // One call for the whole block. The engine fills it with separate atomic loads, so it is not a
    // snapshot of a single flush. An engine of the same API version without the report leaves the
    // pointer NULL and these stay zero.
    if (const auto *api= EngineApi(); api && api->stage_report)
    {
      duckdb_cdc_stage_report report{};
      api->stage_report(&report, sizeof(report));
      statistics.flush_only_us= report.flush_only_us;
      statistics.merge_us= report.merge_us;
      statistics.last_flush_only_us= report.last_flush_only_us;
      statistics.last_merge_us= report.last_merge_us;
      statistics.stage_rows= report.stage_rows;
      statistics.rows_deleted= report.rows_deleted;
      statistics.rows_inserted= report.rows_inserted;
      statistics.rows_deleted_unknown= report.rows_deleted_unknown;
      statistics.flush_stage_rows= report.flush_stage_rows;
      statistics.flush_keys= report.flush_keys;
      statistics.flush_keys_total= report.flush_keys_total;
      statistics.merge_rows_targets= report.merge_rows_targets;
      statistics.merge_table_targets= report.merge_table_targets;
      statistics.merge_parallel_runs= report.merge_parallel_runs;
      statistics.merge_parallel_tables= report.merge_parallel_tables;
      statistics.merge_cpu_us= report.merge_cpu_us;
      statistics.last_merge_cpu_us= report.last_merge_cpu_us;
      statistics.selection_us= report.selection_us;
      statistics.keys_create_us= report.keys_create_us;
      statistics.keys_drop_us= report.keys_drop_us;
      statistics.keys_fill_us= report.keys_fill_us;
      statistics.materialize_us= report.materialize_us;
      statistics.retention_materialize_us= report.retention_materialize_us;
      statistics.delete_us= report.delete_us;
      statistics.insert_us= report.insert_us;
      statistics.stage_rows_in= report.stage_rows_in;
      statistics.dedup_cross_hits= report.dedup_cross_hits;
      statistics.stage_chunk_allocs= report.stage_chunk_allocs;
      statistics.stage_chunk_rows= report.stage_chunk_rows;
      statistics.key_arena_runs= report.key_arena_runs;
      statistics.key_arena_bytes= report.key_arena_bytes;
      statistics.dedup_batch_runs= report.dedup_batch_runs;
      statistics.dedup_batch_rows= report.dedup_batch_rows;
      statistics.chunk_rows_runs= report.chunk_rows_runs;
    }
    statistics.injection_us+= stages.injection_us;
    statistics.injection_wait_us+= stages.injection_wait_us;
    statistics.injection_cpu_us+= stages.injection_cpu_us;
    statistics.injection_workers_us+= stages.injection_busy_us;
    statistics.injection_slices+= stages.injection_slices;
    statistics.decode_us+= stages.decode_us;
    statistics.count_single_pass_runs+= stages.count_single_pass_runs;
    statistics.known_once_runs+= stages.known_once_runs;
    statistics.wait_committer_us+= stages.wait_committer_us;
    statistics.flush_us+= checkpoint;
    statistics.commit_us+= commit;
    statistics.native_batches= Applier::NativeBatches();
    statistics.native_fallbacks= Applier::NativeFallbacks();
    statistics.position_compactions= Applier::PositionCompactions();
    statistics.position_compaction_skips= Applier::PositionCompactionSkips();
    statistics.position_compaction_failures= Applier::PositionCompactionFailures();
    status_epoch.Publish();
  };
  auto reopen= [&](const LockConflict &error, bool recover) {
    lock_wait.Conflict(error.what());
    try { applier->Quiesce(); } catch (const LockConflict &) {}
    try { publish_timings(); } catch (...) {}
    {
      StatsLock guard;
      publish_flushes();
    }
    applier.reset();
    published_flushes= FlushCounters();
    PauseWhileActive(lock_wait.Backoff());
    if (!open_applier(recover))
      return false;
    if (applier->Current().sequence != checkpoint.sequence)
    {
      checkpoint= applier->Current();
      publish_applied();
      spool.DiscardThrough(checkpoint.sequence);
      std::lock_guard<std::mutex> publication(publication_lock);
      auto figures= spool_figures();
      StatsLock guard;
      publish_spool(figures);
    }
    return true;
  };
  try
  {
    auto pending_since= std::chrono::steady_clock::now();
    struct Prefetched
    {
      std::vector<SpoolRecord> records;
      bool full= false;
      uint64_t us= 0;
    };
    std::future<Prefetched> ahead;
    uint64_t ahead_after= 0;
    bool recovery_ready= !filtered;
    bool pending= false;
    while (Active())
    {
      try
      {
        {
          std::lock_guard<std::mutex> guard(reader_lock);
          if (!reader_error.empty())
            throw std::runtime_error(reader_error);
        }
        if (!source_verified.load()) { Pause(20); continue; }
        if (apply_hold_now.load(std::memory_order_relaxed) && recovery_ready)
        {
          lock_wait.End(false);
          Pause(20);
          continue;
        }
        if (recovery_ready && background_checkpointer && background_checkpointer->VacuumDue())
        {
          {
            StatsLock guard;
            statistics.apply_stage= "VACUUM";
          }
          applier->Settle();
          publish_timings();
          background_checkpointer->RunVacuum();
          {
            StatsLock guard;
            statistics.apply_stage= "IDLE";
          }
          continue;
        }
        if (!recovery_ready)
        {
          {
            StatsLock guard;
            statistics.apply_stage= "RECOVERING";
          }
          applier->Recover();
          checkpoint= applier->Current();
          publish_applied();
          spool.DiscardThrough(checkpoint.sequence);
          {
            std::lock_guard<std::mutex> publication(publication_lock);
            auto figures= spool_figures();
            StatsLock guard;
            publish_spool(figures);
            statistics.metrics_ready= 1;
            statistics.apply_stage= "IDLE";
          }
          recovery_ready= true;
          wake.notify_all();
        }
        bool batch_full= false;
        auto pending_bytes= spool.PendingBytes(applier->Staged().sequence, batch_bytes, &batch_full);
        auto reclaim= [&] {
          auto reclaim_started= std::chrono::steady_clock::now();
          auto reclaim_done= [&] {
            auto us= std::chrono::duration_cast<std::chrono::microseconds>(
                std::chrono::steady_clock::now() - reclaim_started).count();
            StatsLock guard;
            statistics.reclaim_us+= static_cast<ulonglong>(us);
            ++statistics.reclaim_calls;
          };
          {
            StatsLock guard;
            publish_flushes();
          }
          if (applier->Current().sequence == checkpoint.sequence)
          {
            reclaim_done();
            return;
          }
          checkpoint= applier->Current();
          lock_wait.End(true);
          publish_applied();
          spool.DiscardThrough(checkpoint.sequence);
          std::lock_guard<std::mutex> publication(publication_lock);
          auto figures= spool_figures();
          reclaim_done();
          StatsLock guard;
          publish_spool(figures);
        };
        if (!pending_bytes)
        {
          auto idle_started= std::chrono::steady_clock::now();
          const bool settling= applier->Staged().sequence != applier->Current().sequence;
          if (settling)
          {
            StatsLock guard;
            statistics.apply_stage= "APPLYING";
          }
          applier->Settle();
          reclaim();
          lock_wait.End(true);
          if (settling)
          {
            StatsLock guard;
            statistics.apply_stage= "IDLE";
          }
          publish_timings();
          pending= false;
          Pause(20);
          {
            auto us= std::chrono::duration_cast<std::chrono::microseconds>(
                std::chrono::steady_clock::now() - idle_started).count();
            std::lock_guard<std::mutex> guard(lock);
            ++statistics.idle_calls;
            statistics.idle_wait_us+= static_cast<ulonglong>(us);
          }
          continue;
        }
        auto now= std::chrono::steady_clock::now();
        if (!pending)
        {
          pending= true;
          pending_since= now;
        }
        auto elapsed= std::chrono::duration_cast<std::chrono::milliseconds>(now - pending_since).count();
        if (!batch_full && uint64_t(elapsed) < batch_timeout_ms && reading.load())
        {
          applier->Poll();
          reclaim();
          publish_timings();
          {
            StatsLock guard;
            statistics.apply_stage= "BATCH_WAIT";
          }
          {
            auto paused= std::chrono::steady_clock::now();
            Pause(10);
            auto waited= std::chrono::duration_cast<std::chrono::microseconds>(
                std::chrono::steady_clock::now() - paused).count();
            StatsLock guard;
            statistics.wait_batch_us+= static_cast<ulonglong>(waited);
            ++statistics.wait_batch_calls;
          }
          continue;
        }
        auto read_started= std::chrono::steady_clock::now();
        const bool crc32_hw= Crc32HardwareActive();
        const bool read_ahead= exp_read_ahead_now.load(std::memory_order_relaxed);
        const uint64_t staged_sequence= applier->Staged().sequence;
        std::vector<SpoolRecord> records;
        bool prefetched= false, discarded= false;
        uint64_t prefetch_us= 0;
        if (ahead.valid())
        {
          discarded= true;
          auto fetched= ahead.get();
          prefetch_us= fetched.us;
          if (read_ahead && fetched.full && ahead_after == staged_sequence && !fetched.records.empty())
          {
            records= std::move(fetched.records);
            prefetched= true;
            discarded= false;
          }
        }
        if (!prefetched)
          records= spool.ReadAfter(staged_sequence, batch_bytes);
        {
          auto read_us= std::chrono::duration_cast<std::chrono::microseconds>(
              std::chrono::steady_clock::now() - read_started).count();
          StatsLock guard;
          statistics.spool_read_us+= static_cast<ulonglong>(read_us);
          if (crc32_hw && !records.empty()) ++statistics.crc32_hw_runs;
          statistics.read_ahead_us+= prefetch_us;
          if (prefetched) ++statistics.read_ahead_runs;
          if (discarded) ++statistics.read_ahead_discards;
        }
        size_t bytes= 0;
        for (const auto &record : records)
          bytes+= record.payload.size();
        bool next_full= false;
        if (read_ahead && !records.empty())
          spool.PendingBytes(records.back().sequence, batch_bytes, &next_full);
        if (next_full)
        {
          ahead_after= records.back().sequence;
          try
          {
            ahead= std::async(std::launch::async, [&spool, after= ahead_after, budget= uint64_t(batch_bytes)] {
              Prefetched result;
              const auto started= std::chrono::steady_clock::now();
              result.records= spool.ReadAfter(after, budget, &result.full);
              result.us= static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(
                  std::chrono::steady_clock::now() - started).count());
              return result;
            });
          }
          catch (const std::system_error &e)
          {
            sql_print_warning("DuckDB CDC: cannot start the read-ahead thread, the next batch is read on the apply "
                              "thread: %s",
                              e.what());
          }
        }
        {
          StatsLock guard;
          statistics.batch_records= records.size();
          statistics.batch_payload_bytes= bytes;
          statistics.apply_stage= "APPLYING";
        }
        auto apply_started= std::chrono::steady_clock::now();
        auto finish_apply= [&](const char *stage) {
          auto us= std::chrono::duration_cast<std::chrono::microseconds>(
              std::chrono::steady_clock::now() - apply_started).count();
          publish_timings();
          StatsLock guard;
          // Apply() may throw after its flush reached the committer, and the failed flush is counted
          // there; publishing here is what makes the failure visible without waiting for the next
          // successful pass.
          publish_flushes();
          statistics.last_apply_us= us;
          statistics.apply_us+= us;
          ++statistics.apply_calls;
          statistics.apply_stage= stage;
        };
        size_t count;
        try
        {
          Applier::SetNativeDecode(native_decode_now.load(std::memory_order_relaxed) != 0);
          Applier::SetCountSinglePass(exp_count_single_pass_now.load(std::memory_order_relaxed));
          Applier::SetKnownOnce(exp_known_once_now.load(std::memory_order_relaxed));
          count= applier->Apply(records);
        }
        catch (const LockConflict &)
        {
          finish_apply("LOCK_WAIT");
          throw;
        }
        catch (...)
        {
          finish_apply("ERROR");
          checkpoint= applier->Current();
          publish_applied();
          throw;
        }
        finish_apply("RECLAIMING");
        if (!count)
          throw std::runtime_error("CDC: applier made no progress");
        if (applier->Current().sequence != checkpoint.sequence)
          lock_wait.End(true);
        checkpoint= applier->Current();
        publish_applied();
        spool.DiscardThrough(checkpoint.sequence);
        pending= false;
        {
          std::lock_guard<std::mutex> publication(publication_lock);
          auto figures= spool_figures();
          StatsLock guard;
          publish_spool(figures);
          statistics.apply_stage= "IDLE";
          ++statistics.batches;
          publish_flushes();
        }
        wake.notify_all();
      }
      catch (const LockConflict &error)
      {
        if (!reopen(error, filtered && recovery_ready)) break;
        StatsLock guard;
        statistics.apply_stage= recovery_ready ? "IDLE" : "RECOVERING";
      }
    }
    // The last flush of a burst can finish after the final publication in the loop, and a flush
    // that was already sent when the loop ended is still waiting for its COMMIT. Quiesce waits for
    // exactly that submitted work and starts nothing new, so the counters and the position cover
    // it instead of leaving it to a successor that starts from the raised totals.
    bool quiesced= true;
    bool quiesce_lock= false;
    std::string quiesce_error;
    try
    {
      if (applier) applier->Quiesce();
    }
    catch (const LockConflict &error)
    {
      quiesced= false;
      quiesce_lock= true;
      quiesce_error= error.what();
    }
    catch (const std::exception &error)
    {
      // A COMMIT that failed here did not move the position: the records are still in the stage
      // and the next start replays them. Stopping is not a failure of the daemon, so the message
      // and the failed-flush counter are published and the thread still stops cleanly.
      quiesced= false;
      quiesce_error= error.what();
    }
    if (quiesced && applier)
    {
      checkpoint= applier->Current();
      publish_applied();
    }
    publish_timings();
    {
      StatsLock guard;
      publish_flushes();
      if (!quiesced && !quiesce_lock)
        statistics.error= quiesce_error;
    }
    if (quiesce_lock)
      sql_print_warning("DuckDB CDC: the last flush waited for a lock at shutdown and was rolled "
                        "back; the next start replays it: %s", quiesce_error.c_str());
    else if (!quiesced)
      sql_print_error("DuckDB CDC: the last flush did not commit before shutdown: %s",
                      quiesce_error.c_str());
  }
  catch (...)
  {
    // A flush that failed inside Apply, Settle or Poll is already counted in the applier. The
    // figures have to reach the status variables before the thread reports the error, or the one
    // flush that failed would never be visible to a monitor.
    try { publish_timings(); } catch (...) {}
    {
      StatsLock guard;
      publish_flushes();
    }
    reading.store(false);
    wake.notify_all();
    reader.join();
    throw;
  }
  reading.store(false);
  wake.notify_all();
  reader.join();
}

static void Loop()
{
  if (my_thread_init())
  {
    StatsLock guard;
    statistics.state= "ERROR";
    statistics.apply_stage= "ERROR";
    statistics.error= "CDC: thread initialization failed";
    return;
  }
  ApplyClock apply_clock_scope;
  uint64_t attempted= 0;
  while (!terminating.load())
  {
    if (!requested.load())
    {
      State("STOPPED");
      Pause(100);
      continue;
    }
    if (generation.load() == attempted)
    {
      Pause(100);
      continue;
    }
    if (!ServerReady())
    {
      State("WAITING_FOR_ENGINE");
      Pause(100);
      continue;
    }
    attempted= generation.load();
    try
    {
      Run();
      State("STOPPED");
    }
    catch (const std::exception &error)
    {
      std::string message= error.what();
      {
        StatsLock guard;
        statistics.state= "ERROR";
        statistics.apply_stage= "ERROR";
        statistics.error= message;
      }
      sql_print_error("DuckDB CDC: %s", message.c_str());
    }
    catch (...)
    {
      StatsLock guard;
      statistics.state= "ERROR";
      statistics.apply_stage= "ERROR";
      statistics.error= "CDC: unexpected worker failure";
    }
    if (!requested.load())
      State("STOPPED");
  }
  my_thread_end();
  State("STOPPED");
}

static void UpdateEnabled(MYSQL_THD, st_mysql_sys_var *, void *ptr, const void *save)
{
  bool value= *static_cast<const my_bool *>(save);
  *static_cast<my_bool *>(ptr)= value;
  {
    std::lock_guard<std::mutex> guard(lock);
    requested.store(value);
    generation.fetch_add(1);
  }
  wake.notify_all();
}

static void UpdateApplyHold(MYSQL_THD, st_mysql_sys_var *, void *ptr, const void *save)
{
  const my_bool value= *static_cast<const my_bool *>(save);
  *static_cast<my_bool *>(ptr)= value;
  apply_hold_now.store(value, std::memory_order_relaxed);
  wake.notify_all();
}

static void UpdateNativeDecode(MYSQL_THD, st_mysql_sys_var *, void *ptr, const void *save)
{
  const my_bool value= *static_cast<const my_bool *>(save);
  *static_cast<my_bool *>(ptr)= value;
  native_decode_now.store(value, std::memory_order_relaxed);
  wake.notify_all();
}

static void UpdateReaderMaxTps(MYSQL_THD, st_mysql_sys_var *, void *ptr, const void *save)
{
  const ulonglong value= *static_cast<const ulonglong *>(save);
  *static_cast<ulonglong *>(ptr)= value;
  reader_max_tps_now.store(value, std::memory_order_relaxed);
  wake.notify_all();
}

template <std::atomic<bool> *mirror>
static void UpdateSwitch(MYSQL_THD, st_mysql_sys_var *, void *ptr, const void *save)
{
  const my_bool value= *static_cast<const my_bool *>(save);
  *static_cast<my_bool *>(ptr)= value;
  mirror->store(value != false, std::memory_order_relaxed);
  wake.notify_all();
}

static void *ServerSymbol(const char *name)
{
  return dlsym(RTLD_DEFAULT, name);
}

static const myduck::cdc::BuildFlavour plugin_build{
#ifdef DBUG_OFF
  false,
#else
  true,
#endif
#ifdef SAFE_MUTEX
  true,
#else
  false,
#endif
#ifdef __SANITIZE_ADDRESS__
  true,
#else
  false,
#endif
#if defined(HAVE_valgrind) && !__has_feature(memory_sanitizer)
  true,
#else
  false,
#endif
};

int Init(void *)
{
  std::lock_guard<std::mutex> guard(shutdown_lock);
  if (const char *mismatch= myduck::cdc::BuildMismatch(server_version, MYSQL_SERVER_VERSION, plugin_build,
                                                      ServerSymbol))
  {
    sql_print_error("DuckDB CDC: built for MariaDB %s, refusing to run in %s (%s build differs)",
                    MYSQL_SERVER_VERSION, server_version, mismatch);
    return 1;
  }
  LEX_CSTRING name= {"DUCKDB", 6};
  engine= plugin_lock_by_name(nullptr, &name, MYSQL_STORAGE_ENGINE_PLUGIN);
  if (!engine)
  {
    sql_print_error("DuckDB CDC: required DUCKDB engine plugin is unavailable");
    return 1;
  }
  auto *declaration= plugin_decl(engine);
  auto *api= duckdb_engine_api_get(declaration->version_info,
                                  PLUGIN_VERSION DUCKDB_PLUGIN_API_TAG,
                                  declaration->info, MYSQL_HANDLERTON_INTERFACE_VERSION);
  if (!api || !EngineComplete(api))
  {
    sql_print_error("DuckDB CDC: incompatible DUCKDB engine version, API tag or descriptor");
    plugin_unlock(nullptr, engine);
    engine= nullptr;
    return 1;
  }
  engine_api= api;
  // The mirror atomics are what the reader and apply threads read, and the update callbacks are
  // their only writers once the server runs. Seeding them here, before any of those threads
  // exists, is what makes a setting from the configuration file visible when no callback ran for
  // it: copying them again at the start of every Run() races with a concurrent SET, which would
  // then be overwritten by the value read before it.
  apply_hold_now.store(apply_hold, std::memory_order_relaxed);
  native_decode_now.store(native_decode, std::memory_order_relaxed);
  reader_max_tps_now.store(reader_max_tps, std::memory_order_relaxed);
  SetCrc32Hardware(exp_crc32_hw != false);
  exp_count_single_pass_now.store(exp_count_single_pass != false, std::memory_order_relaxed);
  exp_known_once_now.store(exp_known_once != false, std::memory_order_relaxed);
  exp_read_ahead_now.store(exp_read_ahead != false, std::memory_order_relaxed);
  terminating.store(false);
  requested.store(enabled);
  generation.store(1);
  try
  {
    worker= std::thread(Loop);
    return 0;
  }
  catch (...)
  {
    sql_print_error("DuckDB CDC: cannot start worker thread");
    engine_api= nullptr;
    plugin_unlock(nullptr, engine);
    engine= nullptr;
    return 1;
  }
}

void Shutdown()
{
  std::lock_guard<std::mutex> guard(shutdown_lock);
  {
    std::lock_guard<std::mutex> wake_guard(lock);
    terminating.store(true);
    requested.store(false);
  }
  wake.notify_all();
  if (worker.joinable())
    worker.join();
}

int Deinit(void *)
{
  Shutdown();
  engine_api= nullptr;
  if (engine)
    plugin_unlock(nullptr, engine);
  engine= nullptr;
  return 0;
}

static int ShowText(st_mysql_show_var *var, void *buf, const std::string &value)
{
  auto size= std::min(value.size(), size_t(SHOW_VAR_FUNC_BUFF_SIZE - 1));
  std::memcpy(buf, value.data(), size);
  static_cast<char *>(buf)[size]= 0;
  var->type= SHOW_CHAR;
  var->value= static_cast<char *>(buf);
  return 0;
}

template <std::string Statistics::*member>
static int ShowString(MYSQL_THD, st_mysql_show_var *var, void *buf,
                      system_status_var *, enum_var_type)
{
  std::string value;
  {
    StatsLock guard;
    value= statistics.*member;
  }
  return ShowText(var, buf, value);
}

static int ShowApplyStage(MYSQL_THD, st_mysql_show_var *var, void *buf,
                          system_status_var *, enum_var_type)
{
  std::string value;
  {
    StatsLock guard;
    value= statistics.apply_stage;
    if (statistics.apply_lock_waiting && value != "STOPPED" && value != "ERROR")
      value= "LOCK_WAIT";
  }
  return ShowText(var, buf, value);
}

static int ShowCommitterPhase(MYSQL_THD, st_mysql_show_var *var, void *buf,
                              system_status_var *, enum_var_type)
{
  return ShowText(var, buf, CommitterNow().phase);
}

template <uint64_t CommitterState::*member>
static int ShowCommitter(MYSQL_THD, st_mysql_show_var *var, void *buf,
                         system_status_var *, enum_var_type)
{
  ulonglong value= CommitterNow().*member;
  std::memcpy(buf, &value, sizeof(value));
  var->type= SHOW_LONGLONG;
  var->value= static_cast<char *>(buf);
  return 0;
}

static int ShowEpoch(MYSQL_THD, st_mysql_show_var *var, void *buf,
                     system_status_var *, enum_var_type)
{
  ulonglong value;
  {
    StatsLock guard;
    value= status_epoch.Value();
  }
  std::memcpy(buf, &value, sizeof(value));
  var->type= SHOW_LONGLONG;
  var->value= static_cast<char *>(buf);
  return 0;
}

template <bool lag>
static int ShowAge(MYSQL_THD, st_mysql_show_var *var, void *buf,
                   system_status_var *, enum_var_type)
{
  ulonglong records, oldest, connected, ready;
  {
    StatsLock guard;
    records= statistics.pending_records;
    oldest= statistics.oldest_pending_timestamp;
    connected= statistics.source_connected;
    ready= statistics.metrics_ready;
  }
  auto seconds= std::chrono::duration_cast<std::chrono::seconds>(
      std::chrono::system_clock::now().time_since_epoch()).count();
  uint64_t now= seconds > 0 ? seconds : 0;
  return ShowText(var, buf, !ready ? "UNKNOWN" :
      (lag ? ApplyLag(connected, records, oldest, now) : PendingAge(records, oldest, now)));
}

template <uint64_t VolumeCounters::*member>
static int ShowVolume(MYSQL_THD, st_mysql_show_var *var, void *buf,
                      system_status_var *, enum_var_type)
{
  ulonglong value;
  {
    StatsLock guard;
    value= statistics.volume.*member;
  }
  static_assert(sizeof(value) <= SHOW_VAR_FUNC_BUFF_SIZE, "CDC status buffer too small");
  std::memcpy(buf, &value, sizeof(value));
  var->type= SHOW_LONGLONG;
  var->value= static_cast<char *>(buf);
  return 0;
}

static int ShowAtomic(MYSQL_THD, st_mysql_show_var *var, void *buf, system_status_var *,
                      enum_var_type, const std::atomic<ulonglong> *value)
{
  ulonglong copy= value->load(std::memory_order_relaxed);
  std::memcpy(buf, &copy, sizeof(copy));
  var->type= SHOW_LONGLONG;
  var->value= static_cast<char *>(buf);
  return 0;
}

static int ShowStatsLockWait(MYSQL_THD thd, st_mysql_show_var *var, void *buf,
                             system_status_var *status, enum_var_type type)
{
  return ShowAtomic(thd, var, buf, status, type, &stats_lock_wait_us);
}

static int ShowStatsLockCalls(MYSQL_THD thd, st_mysql_show_var *var, void *buf,
                              system_status_var *status, enum_var_type type)
{
  return ShowAtomic(thd, var, buf, status, type, &stats_lock_calls);
}

template <ulonglong Statistics::*member>
static int ShowCounter(MYSQL_THD, st_mysql_show_var *var, void *buf,
                       system_status_var *, enum_var_type)
{
  ulonglong value;
  {
    StatsLock guard;
    value= statistics.*member;
  }
  static_assert(sizeof(value) <= SHOW_VAR_FUNC_BUFF_SIZE, "CDC status buffer too small");
  std::memcpy(buf, &value, sizeof(value));
  var->type= SHOW_LONGLONG;
  var->value= static_cast<char *>(buf);
  return 0;
}

static int ShowNumber(st_mysql_show_var *var, void *buf, ulonglong value)
{
  static_assert(sizeof(value) <= SHOW_VAR_FUNC_BUFF_SIZE, "CDC status buffer too small");
  std::memcpy(buf, &value, sizeof(value));
  var->type= SHOW_LONGLONG;
  var->value= static_cast<char *>(buf);
  return 0;
}

static int ShowApplyThreadCpu(MYSQL_THD, st_mysql_show_var *var, void *buf,
                              system_status_var *, enum_var_type)
{
  return ShowNumber(var, buf, ApplyThreadCpuNow());
}

static int ShowProcessCpu(MYSQL_THD, st_mysql_show_var *var, void *buf,
                          system_status_var *, enum_var_type)
{
  return ShowNumber(var, buf, ProcessCpuNow());
}

static int ShowExperiments(MYSQL_THD, st_mysql_show_var *var, void *buf,
                           system_status_var *, enum_var_type)
{
  auto flag= [](bool value) { return value ? "on" : "off"; };
  std::snprintf(static_cast<char *>(buf), SHOW_VAR_FUNC_BUFF_SIZE,
                "crc32_hw=%s count_single_pass=%s known_once=%s read_ahead=%s",
                flag(Crc32HardwareActive()),
                flag(exp_count_single_pass_now.load(std::memory_order_relaxed)),
                flag(exp_known_once_now.load(std::memory_order_relaxed)),
                flag(exp_read_ahead_now.load(std::memory_order_relaxed)));
  var->type= SHOW_CHAR;
  var->value= static_cast<char *>(buf);
  return 0;
}

static MYSQL_SYSVAR_BOOL(enabled, enabled, PLUGIN_VAR_OPCMDARG,
                         "Enable the DuckDB CDC worker", nullptr, UpdateEnabled, false);
static MYSQL_SYSVAR_BOOL(native_decode, native_decode, PLUGIN_VAR_OPCMDARG,
                         "Decode row events in the plugin into in-memory per-table buffers instead of BINLOG statements when every column type of the batch is supported (staged modes only)",
                         nullptr, UpdateNativeDecode, true);
static MYSQL_SYSVAR_BOOL(apply_hold, apply_hold, PLUGIN_VAR_OPCMDARG,
                         "Keep receiving into the spool but do not apply (for drain tests)",
                         nullptr, UpdateApplyHold, false);
#define CDC_STRING(name, def) \
  static MYSQL_SYSVAR_STR(name, name, PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG, \
                          "CDC " #name, nullptr, nullptr, def)
CDC_STRING(source_host, "localhost");
CDC_STRING(source_user, "");
CDC_STRING(source_tls_ca, "");
CDC_STRING(source_tls_cert, "");
CDC_STRING(source_tls_key, "");
CDC_STRING(source_file, "");
CDC_STRING(database, "");
CDC_STRING(include_tables, nullptr);
CDC_STRING(stream, "main");
CDC_STRING(spool_directory, "");
static MYSQL_SYSVAR_STR(source_password, source_password,
                        PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG | PLUGIN_VAR_NOSYSVAR,
                        "CDC upstream password", nullptr, nullptr, "");
static MYSQL_SYSVAR_UINT(source_port, source_port, PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
                         "CDC source TCP port", nullptr, nullptr, 3306, 1, 65535, 0);
static MYSQL_SYSVAR_UINT(server_id, server_id, PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
                         "CDC replication server ID (unique, nonzero when enabled)", nullptr, nullptr, 0, 0, UINT_MAX, 0);
#define CDC_NUMBER(name, def, min) \
  static MYSQL_SYSVAR_ULONGLONG(name, name, PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG, \
                                "CDC " #name, nullptr, nullptr, def, min, ULONGLONG_MAX, 0)
CDC_NUMBER(source_position, 4, 4);
static MYSQL_SYSVAR_ULONGLONG(batch_bytes, batch_bytes,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "CDC reads spool records into memory up to this many bytes per batch; the batch and the statements staged from it are charged to the process, so the maximum is 256 MiB",
    nullptr, nullptr, 4 * 1024 * 1024, 1024, 256ULL * 1024 * 1024, 0);
static MYSQL_SYSVAR_ULONGLONG(batch_timeout_ms, batch_timeout_ms,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "CDC waits this many milliseconds for a batch that did not reach duckdb_cdc_batch_bytes before applying it; it is the only trigger for a partial batch, so it is capped at 60000 like duckdb_cdc_spool_group_timeout_ms",
    nullptr, nullptr, 100, 1, 60000, 0);
CDC_NUMBER(spool_bytes, 1024ULL * 1024 * 1024, 256 * 1024 * 1024);
static MYSQL_SYSVAR_ULONGLONG(spool_group_bytes, spool_group_bytes,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG, "CDC durable spool group byte budget",
    nullptr, nullptr, 4 * 1024 * 1024, 1024, 64 * 1024 * 1024, 0);
static MYSQL_SYSVAR_ULONGLONG(spool_group_timeout_ms, spool_group_timeout_ms,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG, "CDC spool group accumulation timeout",
    nullptr, nullptr, 1000, 1, 60000, 0);
static MYSQL_SYSVAR_UINT(inject_workers, inject_workers, PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "CDC connections that stage a batch in parallel before one ordered flush (1 disables)", nullptr, nullptr, 1, 1, 64, 0);
static MYSQL_SYSVAR_BOOL(apply_pipeline, apply_pipeline, PLUGIN_VAR_READONLY | PLUGIN_VAR_OPCMDARG,
    "CDC stages the next batch while the previous one is flushed and committed", nullptr, nullptr, true);
static MYSQL_SYSVAR_BOOL(apply_accumulate, apply_accumulate, PLUGIN_VAR_READONLY | PLUGIN_VAR_OPCMDARG,
    "CDC pipeline flushes every batch staged so far in one transaction when the previous flush ends", nullptr, nullptr, true);
static MYSQL_SYSVAR_ULONGLONG(accumulate_bytes, accumulate_bytes, PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "CDC staged statement bytes at which staging waits for the running flush; staged statements live in memory, so the maximum is 2 GiB", nullptr, nullptr,
    512ULL * 1024 * 1024, 1024, 2ULL * 1024 * 1024 * 1024, 0);
static MYSQL_SYSVAR_BOOL(exp_crc32_hw, exp_crc32_hw, PLUGIN_VAR_OPCMDARG,
    "CDC experiment: compute the spool and binlog CRC32 with the ARMv8 CRC32 instructions when the CPU has them; the polynomial is zlib's, so the files do not change", nullptr,
    UpdateSwitch<&crc32_hardware_requested>, true);
static MYSQL_SYSVAR_BOOL(exp_count_single_pass, exp_count_single_pass, PLUGIN_VAR_OPCMDARG,
    "CDC experiment: count the row images while the payload is decoded, with the row shape of each table map cached by table id and map bytes, instead of a second pass", nullptr,
    UpdateSwitch<&exp_count_single_pass_now>, true);
static MYSQL_SYSVAR_BOOL(exp_known_once, exp_known_once, PLUGIN_VAR_OPCMDARG,
    "CDC experiment: check each table against the native decoder once until the next DDL instead of once per transaction, without copying its name", nullptr,
    UpdateSwitch<&exp_known_once_now>, true);
static MYSQL_SYSVAR_BOOL(exp_read_ahead, exp_read_ahead, PLUGIN_VAR_OPCMDARG,
    "CDC experiment: read, checksum and split the next full batch from the spool on a second thread while the current batch is decoded and applied", nullptr,
    UpdateSwitch<&exp_read_ahead_now>, true);
static MYSQL_SYSVAR_ULONGLONG(reader_max_tps, reader_max_tps, PLUGIN_VAR_OPCMDARG,
    "CDC reader releases at most this many source transactions per second (0 = no limit)", nullptr, UpdateReaderMaxTps, 0, 0, ULONGLONG_MAX, 0);
static MYSQL_SYSVAR_ULONGLONG(checkpoint_wal_bytes, checkpoint_wal_bytes,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "DuckDB WAL size at which a background thread checkpoints while CDC runs; 0 leaves checkpoints to DuckDB",
    nullptr, nullptr, 0, 0, ULONGLONG_MAX, 0);
static MYSQL_SYSVAR_ULONGLONG(checkpoint_max_interval_ms, checkpoint_max_interval_ms,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "Background checkpoint also runs when this many milliseconds passed since the last one and the WAL is not empty, so that commits bypassing the WAL do not stretch the time between checkpoints and compactions; 0 checks only the WAL size; takes effect only when duckdb_cdc_checkpoint_wal_bytes is above 0",
    nullptr, nullptr, 0, 0, 86400000ULL, 0);
static MYSQL_SYSVAR_BOOL(vacuum_swap, vacuum_swap, PLUGIN_VAR_READONLY | PLUGIN_VAR_OPCMDARG,
    "The vacuum step copies one table of the replicated database into a new table and swaps it in one transaction instead of running CHECKPOINT",
    nullptr, nullptr, false);
static MYSQL_SYSVAR_UINT(vacuum_every, vacuum_every, PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "Every N-th background checkpoint is run by the applier between batches so that DuckDB drops deleted rows (or one table is compacted with duckdb_cdc_vacuum_swap); 0 never, 1 counts as 2 so ordinary checkpoints still run",
    nullptr, nullptr, 0, 0, UINT_MAX, 0);
static MYSQL_SYSVAR_UINT(vacuum_min_dead_percent, vacuum_min_dead_percent,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "With duckdb_cdc_vacuum_swap, compact only a table whose deleted rows are at least this percent of its stored rows; the table with the highest share goes first",
    nullptr, nullptr, 10, 0, 100, 0);
static MYSQL_SYSVAR_ULONGLONG(vacuum_max_table_rows, vacuum_max_table_rows,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "With duckdb_cdc_vacuum_swap, never compact a table with more live rows than this (0 means no limit; the copy still scans the whole table, deleted rows included); a table is also skipped while the free disk space is below twice its estimated size",
    nullptr, nullptr, 20000000, 0, ULONGLONG_MAX, 0);
static MYSQL_SYSVAR_BOOL(vacuum_online, vacuum_online, PLUGIN_VAR_READONLY | PLUGIN_VAR_OPCMDARG,
    "With duckdb_cdc_vacuum_swap and staged apply, a background thread copies the table in a pinned snapshot and the applier only replays the keys changed since then before the swap; a copy starts after duckdb_cdc_vacuum_every ordinary background checkpoints since the last one",
    nullptr, nullptr, false);
static MYSQL_SYSVAR_ULONGLONG(vacuum_copy_rows_per_sec, vacuum_copy_rows_per_sec,
    PLUGIN_VAR_READONLY | PLUGIN_VAR_RQCMDARG,
    "With duckdb_cdc_vacuum_online, copy at most this many rows per second; 0 means no limit",
    nullptr, nullptr, 0, 0, ULONGLONG_MAX, 0);

st_mysql_sys_var *variables[]= {
    MYSQL_SYSVAR(enabled), MYSQL_SYSVAR(apply_hold), MYSQL_SYSVAR(native_decode), MYSQL_SYSVAR(source_host), MYSQL_SYSVAR(source_port),
    MYSQL_SYSVAR(source_user), MYSQL_SYSVAR(source_password), MYSQL_SYSVAR(source_tls_ca),
    MYSQL_SYSVAR(source_tls_cert), MYSQL_SYSVAR(source_tls_key), MYSQL_SYSVAR(source_file),
    MYSQL_SYSVAR(source_position), MYSQL_SYSVAR(database), MYSQL_SYSVAR(include_tables), MYSQL_SYSVAR(stream),
    MYSQL_SYSVAR(spool_directory), MYSQL_SYSVAR(server_id), MYSQL_SYSVAR(batch_bytes),
    MYSQL_SYSVAR(batch_timeout_ms), MYSQL_SYSVAR(spool_bytes),
    MYSQL_SYSVAR(spool_group_bytes), MYSQL_SYSVAR(spool_group_timeout_ms),
    MYSQL_SYSVAR(checkpoint_wal_bytes), MYSQL_SYSVAR(checkpoint_max_interval_ms), MYSQL_SYSVAR(vacuum_every), MYSQL_SYSVAR(vacuum_swap), MYSQL_SYSVAR(vacuum_min_dead_percent), MYSQL_SYSVAR(vacuum_max_table_rows), MYSQL_SYSVAR(vacuum_online), MYSQL_SYSVAR(vacuum_copy_rows_per_sec), MYSQL_SYSVAR(inject_workers), MYSQL_SYSVAR(apply_pipeline), MYSQL_SYSVAR(reader_max_tps),
    MYSQL_SYSVAR(apply_accumulate), MYSQL_SYSVAR(accumulate_bytes),
    MYSQL_SYSVAR(exp_crc32_hw), MYSQL_SYSVAR(exp_count_single_pass), MYSQL_SYSVAR(exp_known_once), MYSQL_SYSVAR(exp_read_ahead), nullptr};

st_mysql_show_var status[]= {
    {"Duckdb_cdc_state", reinterpret_cast<char *>(ShowString<&Statistics::state>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_error", reinterpret_cast<char *>(ShowString<&Statistics::error>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_received_file", reinterpret_cast<char *>(ShowString<&Statistics::received_file>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_applied_file", reinterpret_cast<char *>(ShowString<&Statistics::applied_file>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_apply_stage", reinterpret_cast<char *>(ShowApplyStage), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_apply_lock_waits", reinterpret_cast<char *>(ShowCounter<&Statistics::apply_lock_waits>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_apply_lock_retries", reinterpret_cast<char *>(ShowCounter<&Statistics::apply_lock_retries>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_apply_lock_wait_us", reinterpret_cast<char *>(ShowCounter<&Statistics::apply_lock_wait_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_received_position", reinterpret_cast<char *>(ShowCounter<&Statistics::received_position>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_applied_position", reinterpret_cast<char *>(ShowCounter<&Statistics::applied_position>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_pending_records", reinterpret_cast<char *>(ShowCounter<&Statistics::pending_records>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_pending_bytes", reinterpret_cast<char *>(ShowCounter<&Statistics::pending_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_oldest_pending_timestamp", reinterpret_cast<char *>(ShowCounter<&Statistics::oldest_pending_timestamp>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_received_commit_timestamp", reinterpret_cast<char *>(ShowCounter<&Statistics::received_commit_timestamp>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_applied_commit_timestamp", reinterpret_cast<char *>(ShowCounter<&Statistics::applied_commit_timestamp>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_source_connected", reinterpret_cast<char *>(ShowCounter<&Statistics::source_connected>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_metrics_ready", reinterpret_cast<char *>(ShowCounter<&Statistics::metrics_ready>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_status_epoch", reinterpret_cast<char *>(ShowEpoch), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_backlog_records", reinterpret_cast<char *>(ShowCounter<&Statistics::backlog_records>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_batch_records", reinterpret_cast<char *>(ShowCounter<&Statistics::batch_records>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_batch_bytes", reinterpret_cast<char *>(ShowCounter<&Statistics::batch_payload_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_apply_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_apply_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_injection_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_injection_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_injection_wait_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_injection_wait_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_injection_cpu_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_injection_cpu_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_injection_workers_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_injection_workers_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_injection_slowest_worker_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_injection_slowest_worker_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_injection_slices", reinterpret_cast<char *>(ShowCounter<&Statistics::last_injection_slices>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_checkpoint_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_checkpoint_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_commit_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_commit_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_ddl_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_ddl_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_apply_us", reinterpret_cast<char *>(ShowCounter<&Statistics::apply_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_wait_batch_us", reinterpret_cast<char *>(ShowCounter<&Statistics::wait_batch_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_wait_batch_calls", reinterpret_cast<char *>(ShowCounter<&Statistics::wait_batch_calls>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_spool_read_us", reinterpret_cast<char *>(ShowCounter<&Statistics::spool_read_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_crc32_hw_runs", reinterpret_cast<char *>(ShowCounter<&Statistics::crc32_hw_runs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_count_single_pass_runs", reinterpret_cast<char *>(ShowCounter<&Statistics::count_single_pass_runs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_known_once_runs", reinterpret_cast<char *>(ShowCounter<&Statistics::known_once_runs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_read_ahead_runs", reinterpret_cast<char *>(ShowCounter<&Statistics::read_ahead_runs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_read_ahead_discards", reinterpret_cast<char *>(ShowCounter<&Statistics::read_ahead_discards>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_read_ahead_us", reinterpret_cast<char *>(ShowCounter<&Statistics::read_ahead_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_decode_us", reinterpret_cast<char *>(ShowCounter<&Statistics::decode_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_wait_committer_us", reinterpret_cast<char *>(ShowCounter<&Statistics::wait_committer_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_apply_thread_cpu_us", reinterpret_cast<char *>(ShowApplyThreadCpu), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_process_cpu_us", reinterpret_cast<char *>(ShowProcessCpu), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_reclaim_us", reinterpret_cast<char *>(ShowCounter<&Statistics::reclaim_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_reclaim_calls", reinterpret_cast<char *>(ShowCounter<&Statistics::reclaim_calls>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_stats_lock_wait_us", reinterpret_cast<char *>(ShowStatsLockWait), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_stats_lock_calls", reinterpret_cast<char *>(ShowStatsLockCalls), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_first_flush_offset_us", reinterpret_cast<char *>(ShowCounter<&Statistics::first_flush_offset_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_flush_offset_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_flush_offset_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_idle_wait_us", reinterpret_cast<char *>(ShowCounter<&Statistics::idle_wait_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_idle_calls", reinterpret_cast<char *>(ShowCounter<&Statistics::idle_calls>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_injection_us", reinterpret_cast<char *>(ShowCounter<&Statistics::injection_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_injection_wait_us", reinterpret_cast<char *>(ShowCounter<&Statistics::injection_wait_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_injection_cpu_us", reinterpret_cast<char *>(ShowCounter<&Statistics::injection_cpu_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_injection_workers_us", reinterpret_cast<char *>(ShowCounter<&Statistics::injection_workers_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_injection_slices", reinterpret_cast<char *>(ShowCounter<&Statistics::injection_slices>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flush_us", reinterpret_cast<char *>(ShowCounter<&Statistics::flush_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_commit_us", reinterpret_cast<char *>(ShowCounter<&Statistics::commit_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flush_only_us", reinterpret_cast<char *>(ShowCounter<&Statistics::flush_only_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_merge_us", reinterpret_cast<char *>(ShowCounter<&Statistics::merge_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_merge_cpu_us", reinterpret_cast<char *>(ShowCounter<&Statistics::merge_cpu_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_merge_cpu_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_merge_cpu_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_selection_us", reinterpret_cast<char *>(ShowCounter<&Statistics::selection_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_keys_create_us", reinterpret_cast<char *>(ShowCounter<&Statistics::keys_create_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_keys_drop_us", reinterpret_cast<char *>(ShowCounter<&Statistics::keys_drop_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_keys_fill_us", reinterpret_cast<char *>(ShowCounter<&Statistics::keys_fill_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_materialize_us", reinterpret_cast<char *>(ShowCounter<&Statistics::materialize_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_retention_materialize_us", reinterpret_cast<char *>(ShowCounter<&Statistics::retention_materialize_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_delete_us", reinterpret_cast<char *>(ShowCounter<&Statistics::delete_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_insert_us", reinterpret_cast<char *>(ShowCounter<&Statistics::insert_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_stage_rows_in", reinterpret_cast<char *>(ShowCounter<&Statistics::stage_rows_in>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_dedup_cross_hits", reinterpret_cast<char *>(ShowCounter<&Statistics::dedup_cross_hits>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_stage_chunk_allocs", reinterpret_cast<char *>(ShowCounter<&Statistics::stage_chunk_allocs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_stage_chunk_rows", reinterpret_cast<char *>(ShowCounter<&Statistics::stage_chunk_rows>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_key_arena_runs", reinterpret_cast<char *>(ShowCounter<&Statistics::key_arena_runs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_key_arena_bytes", reinterpret_cast<char *>(ShowCounter<&Statistics::key_arena_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_dedup_batch_runs", reinterpret_cast<char *>(ShowCounter<&Statistics::dedup_batch_runs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_dedup_batch_rows", reinterpret_cast<char *>(ShowCounter<&Statistics::dedup_batch_rows>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_chunk_rows_runs", reinterpret_cast<char *>(ShowCounter<&Statistics::chunk_rows_runs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_flush_only_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_flush_only_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_merge_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_merge_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_clear_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_clear_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_clear_us", reinterpret_cast<char *>(ShowCounter<&Statistics::clear_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_commit_calls", reinterpret_cast<char *>(ShowCounter<&Statistics::commit_calls>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_commit_failures", reinterpret_cast<char *>(ShowCounter<&Statistics::commit_failures>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_src_transactions", reinterpret_cast<char *>(ShowVolume<&VolumeCounters::transactions>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_row_events", reinterpret_cast<char *>(ShowVolume<&VolumeCounters::row_events>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_row_events_unknown", reinterpret_cast<char *>(ShowVolume<&VolumeCounters::row_events_unknown>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_row_changes", reinterpret_cast<char *>(ShowVolume<&VolumeCounters::row_changes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_payload_bytes", reinterpret_cast<char *>(ShowVolume<&VolumeCounters::payload_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_framed_bytes", reinterpret_cast<char *>(ShowVolume<&VolumeCounters::framed_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_staged_statement_bytes", reinterpret_cast<char *>(ShowVolume<&VolumeCounters::staged_statement_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_stage_rows", reinterpret_cast<char *>(ShowCounter<&Statistics::stage_rows>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_rows_deleted", reinterpret_cast<char *>(ShowCounter<&Statistics::rows_deleted>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_rows_inserted", reinterpret_cast<char *>(ShowCounter<&Statistics::rows_inserted>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_rows_deleted_unknown", reinterpret_cast<char *>(ShowCounter<&Statistics::rows_deleted_unknown>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_merge_rows_targets", reinterpret_cast<char *>(ShowCounter<&Statistics::merge_rows_targets>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_merge_table_targets", reinterpret_cast<char *>(ShowCounter<&Statistics::merge_table_targets>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_merge_parallel_runs", reinterpret_cast<char *>(ShowCounter<&Statistics::merge_parallel_runs>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_merge_parallel_tables", reinterpret_cast<char *>(ShowCounter<&Statistics::merge_parallel_tables>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flush_stage_rows", reinterpret_cast<char *>(ShowCounter<&Statistics::flush_stage_rows>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flush_keys", reinterpret_cast<char *>(ShowCounter<&Statistics::flush_keys>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flush_keys_total", reinterpret_cast<char *>(ShowCounter<&Statistics::flush_keys_total>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_apply_calls", reinterpret_cast<char *>(ShowCounter<&Statistics::apply_calls>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_pending_age_seconds", reinterpret_cast<char *>(ShowAge<false>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_apply_lag_seconds", reinterpret_cast<char *>(ShowAge<true>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_received", reinterpret_cast<char *>(ShowCounter<&Statistics::received>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_applied", reinterpret_cast<char *>(ShowCounter<&Statistics::applied>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_spool_bytes", reinterpret_cast<char *>(ShowCounter<&Statistics::retained>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_spool_index_bytes", reinterpret_cast<char *>(ShowCounter<&Statistics::spool_index_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_spool_records", reinterpret_cast<char *>(ShowCounter<&Statistics::spool_records>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_buffered_records", reinterpret_cast<char *>(ShowCounter<&Statistics::buffered_records>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_buffered_bytes", reinterpret_cast<char *>(ShowCounter<&Statistics::buffered_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_spool_groups", reinterpret_cast<char *>(ShowCounter<&Statistics::spool_groups>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_spool_group_records", reinterpret_cast<char *>(ShowCounter<&Statistics::last_spool_group_records>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_spool_group_bytes", reinterpret_cast<char *>(ShowCounter<&Statistics::last_spool_group_bytes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_spool_group_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_spool_group_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_batches", reinterpret_cast<char *>(ShowCounter<&Statistics::batches>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_committer_phase", reinterpret_cast<char *>(ShowCommitterPhase), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_committer_batches", reinterpret_cast<char *>(ShowCommitter<&CommitterState::batches>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_committer_target", reinterpret_cast<char *>(ShowCommitter<&CommitterState::target>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flushes", reinterpret_cast<char *>(ShowCounter<&Statistics::flushes>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flushed_batches", reinterpret_cast<char *>(ShowCounter<&Statistics::flushed_batches>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_max_flush_batches", reinterpret_cast<char *>(ShowCounter<&Statistics::max_flush_batches>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flushes_submitted", reinterpret_cast<char *>(ShowCounter<&Statistics::flushes_submitted>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flush_failures", reinterpret_cast<char *>(ShowCounter<&Statistics::flush_failures>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_flush_batches_submitted", reinterpret_cast<char *>(ShowCounter<&Statistics::flush_batches_submitted>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_native_batches", reinterpret_cast<char *>(ShowCounter<&Statistics::native_batches>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_native_fallbacks", reinterpret_cast<char *>(ShowCounter<&Statistics::native_fallbacks>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_position_compactions", reinterpret_cast<char *>(ShowCounter<&Statistics::position_compactions>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_position_compaction_skips", reinterpret_cast<char *>(ShowCounter<&Statistics::position_compaction_skips>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_position_compaction_failures", reinterpret_cast<char *>(ShowCounter<&Statistics::position_compaction_failures>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_background_checkpoints", reinterpret_cast<char *>(ShowCounter<&Statistics::background_checkpoints>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_background_checkpoint_failures", reinterpret_cast<char *>(ShowCounter<&Statistics::background_checkpoint_failures>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_background_checkpoint_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_background_checkpoint_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_max_background_checkpoint_us", reinterpret_cast<char *>(ShowCounter<&Statistics::max_background_checkpoint_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_vacuum_checkpoints", reinterpret_cast<char *>(ShowCounter<&Statistics::vacuum_checkpoints>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_vacuum_checkpoint_failures", reinterpret_cast<char *>(ShowCounter<&Statistics::vacuum_checkpoint_failures>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_vacuum_checkpoint_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_vacuum_checkpoint_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_max_vacuum_checkpoint_us", reinterpret_cast<char *>(ShowCounter<&Statistics::max_vacuum_checkpoint_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_compaction_phase", reinterpret_cast<char *>(ShowCounter<&Statistics::compaction_phase>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_compactions", reinterpret_cast<char *>(ShowCounter<&Statistics::compactions>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_compaction_failures", reinterpret_cast<char *>(ShowCounter<&Statistics::compaction_failures>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_compaction_rounds", reinterpret_cast<char *>(ShowCounter<&Statistics::compaction_rounds>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_compaction_copy_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_compaction_copy_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_compaction_swap_us", reinterpret_cast<char *>(ShowCounter<&Statistics::last_compaction_swap_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_max_compaction_swap_us", reinterpret_cast<char *>(ShowCounter<&Statistics::max_compaction_swap_us>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_last_compaction_keys", reinterpret_cast<char *>(ShowCounter<&Statistics::last_compaction_keys>), SHOW_SIMPLE_FUNC},
    {"Duckdb_cdc_experiments", reinterpret_cast<char *>(ShowExperiments), SHOW_SIMPLE_FUNC},
    {nullptr, nullptr, SHOW_LONG}};

}
}
