#include "applier.h"
#include "ddl.h"
#include "ddl_recovery.h"
#include "events.h"
#include "table_filter.h"
#include "plugin.h"
#include "thd_memory.h"
#include "engine_stage.h"
#include "native_stage.h"

#include <mysql/service_sql.h>

#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <exception>
#include <ctime>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <stdexcept>
#include <thread>
#include <utility>
#include <vector>

#ifndef MYSQL_DYNAMIC_PLUGIN
#error CDC applier requires the dynamic plugin SQL service
#endif

namespace myduck::cdc
{
namespace
{
struct Duration
{
  uint64_t &value;
  std::chrono::steady_clock::time_point start = std::chrono::steady_clock::now();
  ~Duration()
  {
    value += std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now() - start).count();
  }
};
bool LockFailure(const std::exception_ptr &failure)
{
  try { std::rethrow_exception(failure); }
  catch (const LockConflict &) { return true; }
  catch (...) { return false; }
}
void Require(bool ok, const char *message)
{
  if (!ok) throw std::runtime_error(std::string("CDC applier: ") + message);
}
// CPU time of the calling thread. The injection workers run in process, so their share of the
// phase is a thread CPU figure, not a process one: it must not be confused with the wall time of
// the phase, where the workers wait on the local SQL service.
uint64_t ThreadCpuUs()
{
  timespec now{};
  if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now) != 0) return 0;
  return uint64_t(now.tv_sec) * 1000000 + uint64_t(now.tv_nsec) / 1000;
}
uint64_t UsSince(std::chrono::steady_clock::time_point since)
{
  return uint64_t(std::chrono::duration_cast<std::chrono::microseconds>(
      std::chrono::steady_clock::now() - since).count());
}
#ifdef DUCKDB_CDC_TEST_HOOKS
// Test hooks for the committer path. DUCKDB_CDC_TEST_COMMIT_FAIL names a marker file: while it
// exists the next COMMIT fails and the marker is removed, so a test decides from outside the
// server which flush has to fail. DUCKDB_CDC_TEST_COMMIT_SLEEP_US stretches the COMMIT that
// follows, which keeps a flush in flight long enough for a stop to catch it there. Neither hook
// exists in a normal build, and no environment is read on the commit path of one.
void CommitHook()
{
  static const std::string marker = [] {
    const char *value = std::getenv("DUCKDB_CDC_TEST_COMMIT_FAIL");
    return value ? std::string(value) : std::string();
  }();
  static const uint64_t sleep_us = [] {
    const char *value = std::getenv("DUCKDB_CDC_TEST_COMMIT_SLEEP_US");
    return value ? std::strtoull(value, nullptr, 10) : 0;
  }();
  if (sleep_us)
    std::this_thread::sleep_for(std::chrono::microseconds(sleep_us));
  if (marker.empty())
    return;
  struct stat info
  {
  };
  if (stat(marker.c_str(), &info) != 0)
    return;
  unlink(marker.c_str());
  throw std::runtime_error("CDC applier: injected COMMIT failure (DUCKDB_CDC_TEST_COMMIT_FAIL)");
}
#else
void CommitHook() {}
#endif
std::string Hex(const std::string &s)
{
  static const char digits[] = "0123456789ABCDEF";
  std::string out = "X'";
  for (unsigned char c : s) { out += digits[c >> 4]; out += digits[c & 15]; }
  return out + "'";
}
std::string Quote(const std::string &s)
{
  Require(!s.empty() && s.size() <= 64 && s.find('\0') == std::string::npos,
          "invalid identifier");
  std::string out = "`";
  for (char c : s) { out += c; if (c == '`') out += c; }
  return out + "`";
}
uint64_t Number(const std::string &s)
{
  Require(!s.empty(), "empty numeric metadata");
  uint64_t out = 0;
  for (unsigned char c : s)
  {
    Require(c >= '0' && c <= '9' &&
            out <= (std::numeric_limits<uint64_t>::max() - (c - '0')) / 10,
            "invalid numeric metadata");
    out = out * 10 + c - '0';
  }
  return out;
}
bool IsDuckdb(std::string engine)
{
  for (char &c : engine) if (c >= 'a' && c <= 'z') c -= 'a' - 'A';
  return engine == "DUCKDB";
}
using Rows = std::vector<std::vector<std::string>>;
constexpr const char *CP = "`_duckdb_cdc`.`checkpoints`";
constexpr const char *INTENT = "`_duckdb_cdc`.`ddl_intents`";
constexpr const char *JOURNAL = "`_duckdb_cdc`.`ddl_recovery`";

void Cell(std::string &out, const std::string &value)
{
  out += std::to_string(value.size()) + ":" + value;
}
}

static std::atomic<bool> native_decode{true};
static std::atomic<bool> count_single_pass{true};
static std::atomic<bool> known_once{true};

struct TableKeyLess
{
  bool operator()(const TableKey &a, const TableKey &b) const
  {
    const int database = a.database.compare(b.database);
    return database ? database < 0 : a.table < b.table;
  }
};
static std::atomic<uint64_t> native_batches{0}, native_fallbacks{0};
static std::atomic<uint64_t> position_compactions{0}, position_compaction_skips{0}, position_compaction_failures{0};
constexpr uint64_t kPositionCompactWrites = 1024;
constexpr uint64_t kPositionCompactRetryWrites = 16;

static uint64_t PositionCompactWrites()
{
#ifdef DUCKDB_CDC_TEST_HOOKS
  static const uint64_t configured = [] {
    const char *value = std::getenv("DUCKDB_CDC_TEST_COMPACT_WRITES");
    const uint64_t parsed = value ? std::strtoull(value, nullptr, 10) : 0;
    return parsed > kPositionCompactRetryWrites ? parsed : kPositionCompactWrites;
  }();
  return configured;
#else
  return kPositionCompactWrites;
#endif
}

struct Link
{
  MYSQL *mysql = nullptr;
  bool connected = false;
  uint64_t packet = std::numeric_limits<unsigned long>::max();

  Link() = default;
  Link(const Link &) = delete;
  Link &operator=(const Link &) = delete;
  ~Link() { Close(); }
  void Close()
  {
    if (mysql)
    {
      if (connected) mysql_real_query(mysql, "ROLLBACK", 8);
      mysql_close(mysql);
    }
    mysql = nullptr;
    connected = false;
  }
  struct StatementMemory
  {
    MYSQL *mysql;
    ~StatementMemory() { ReleaseStatementMemory(mysql->thd); }
  };
  Rows Sql(const std::string &sql, unsigned fields = 0)
  {
    StatementMemory release{mysql};
    Require(sql.size() < packet && sql.size() <= std::numeric_limits<unsigned long>::max(),
            "statement exceeds target max_allowed_packet");
    if (mysql_real_query(mysql, sql.data(), static_cast<unsigned long>(sql.size())))
    {
      // the error text is the only thing that says which statement and why; without
      // it every failure reads as "errno 1296" and the statement is lost
      const unsigned code = mysql_errno(mysql);
      std::string message = "CDC applier: local SQL failed (errno " + std::to_string(code) + ": " +
                            mysql_error(mysql) + ") while running: " + sql.substr(0, 300);
      if (IsLockConflict(code)) throw LockConflict(code, message);
      throw std::runtime_error(message);
    }
    MYSQL_RES *raw = mysql_store_result(mysql);
    std::unique_ptr<MYSQL_RES, void (*)(MYSQL_RES *)> result(raw,
        [](MYSQL_RES *r) { if (r) mysql_free_result(r); });
    Require(raw || (!fields && !mysql_errno(mysql)), "missing SQL result");
    Rows rows;
    if (!raw) return rows;
    Require(fields && mysql_num_fields(raw) == fields && mysql_num_rows(raw) <= 2048,
            "unexpected metadata result");
    while (auto row = mysql_fetch_row(raw))
    {
      auto lengths = mysql_fetch_lengths(raw);
      Require(lengths != nullptr, "missing metadata lengths");
      std::vector<std::string> values;
      for (unsigned i = 0; i < fields; ++i)
      {
        Require(row[i] && lengths[i] <= 1024 * 1024, "invalid metadata value");
        values.emplace_back(row[i], lengths[i]);
      }
      rows.push_back(std::move(values));
    }
    Require(!mysql_errno(mysql), "metadata fetch failed");
    return rows;
  }
  void Open()
  {
    Close();
    mysql = mysql_init(nullptr);
    Require(mysql && mysql_real_connect_local(mysql), "cannot open local SQL service");
    connected = true;
    Sql("SET SESSION sql_log_bin=0");
    Sql("SET SESSION autocommit=1");
    Sql("SET SESSION lock_wait_timeout=2");
    Sql("SET SESSION sql_quote_show_create=1");
    Sql("SET SESSION sql_if_exists=0");
    Sql("SET SESSION sql_mode='NO_BACKSLASH_ESCAPES,STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION'");
    Require(mysql_set_character_set(mysql, "utf8mb4") == 0, "cannot set SQL character set");
    auto rows = Sql("SELECT @@max_allowed_packet", 1);
    Require(rows.size() == 1, "missing packet limit");
    packet = Number(rows[0][0]);
  }
  void SendBinlog(const std::string &bytes)
  {
    Sql("BINLOG '" + Base64(bytes) + "'");
  }
};

class Worker
{
public:
  Worker() { thread_ = std::thread([this] { Main(); }); }
  ~Worker()
  {
    {
      std::lock_guard<std::mutex> guard(mutex_);
      stopping_ = true;
    }
    wake_.notify_all();
    thread_.join();
  }
  void Submit(std::function<void(Link &)> work)
  {
    {
      std::lock_guard<std::mutex> guard(mutex_);
      job_ = std::move(work);
      pending_ = true;
      idle_ = false;
      error_ = nullptr;
    }
    wake_.notify_all();
  }
  std::exception_ptr Wait()
  {
    std::unique_lock<std::mutex> guard(mutex_);
    finished_.wait(guard, [this] { return idle_; });
    return error_;
  }
  bool Busy()
  {
    std::lock_guard<std::mutex> guard(mutex_);
    return !idle_;
  }
  // Duration and thread CPU time of the job this worker ran last. Read after Wait() returned, so
  // the job that just ended is the one described here.
  uint64_t LastBusyUs()
  {
    std::lock_guard<std::mutex> guard(mutex_);
    return last_busy_us_;
  }
  uint64_t LastCpuUs()
  {
    std::lock_guard<std::mutex> guard(mutex_);
    return last_cpu_us_;
  }

private:
  void Main()
  {
    const bool ready = InitServerThread();
    Link link;
    bool opened = false;
    for (;;)
    {
      std::function<void(Link &)> work;
      {
        std::unique_lock<std::mutex> guard(mutex_);
        wake_.wait(guard, [this] { return pending_ || stopping_; });
        if (!pending_) break;
        work = std::move(job_);
        pending_ = false;
      }
      std::exception_ptr failure;
      const auto started = std::chrono::steady_clock::now();
      const uint64_t cpu_started = ThreadCpuUs();
      try
      {
        Require(ready, "cannot initialize worker thread");
        if (!opened)
        {
          link.Open();
          opened = true;
        }
        work(link);
      }
      catch (...) { failure = std::current_exception(); }
      // A failed slice still took its time, and the connection setup above is not part of the
      // slice: the figures describe the work the applier submitted, not the worker's lifetime.
      const uint64_t busy_us = UsSince(started);
      const uint64_t cpu_end = ThreadCpuUs();
      if (failure && opened)
      {
        try { link.Sql("ROLLBACK"); } catch (...) {}
      }
      {
        std::lock_guard<std::mutex> guard(mutex_);
        error_ = failure;
        last_busy_us_ = busy_us;
        last_cpu_us_ = cpu_end - cpu_started;
        idle_ = true;
      }
      finished_.notify_all();
    }
    link.Close();
    if (ready) EndServerThread();
  }

  std::thread thread_;
  std::mutex mutex_;
  std::condition_variable wake_, finished_;
  std::function<void(Link &)> job_;
  std::exception_ptr error_;
  uint64_t last_busy_us_ = 0, last_cpu_us_ = 0;
  bool pending_ = false, stopping_ = false, idle_ = true;
};

std::atomic<const char *> committer_phase{"IDLE"};
std::atomic<uint64_t> committer_batches{0};
std::atomic<uint64_t> committer_target{0};
// Running totals of the committer thread's checkpoint UPDATE and COMMIT time; Timings()
// publishes the difference since the previous call.
std::atomic<uint64_t> committer_checkpoint_us_total{0};
std::atomic<uint64_t> committer_commit_us_total{0};
std::atomic<uint64_t> committer_clear_us_total{0};
// Successful COMMITs and the ones that threw. Both the applier thread (the synchronous and the
// DDL path) and the committer thread count here, and Timings() publishes the difference since the
// previous call, so the figure is a window and not a lifetime one.
std::atomic<uint64_t> commit_calls_total{0};
std::atomic<uint64_t> commit_failures_total{0};

struct Applier::Impl : Link
{
  std::string database, stream, identity, predicate;
  Checkpoint checkpoint;
  ApplyTimings timings;
  std::set<std::pair<std::string, std::string>> validated;
  std::map<TableKey, bool, TableKeyLess> checked;
  NativeBatch native;
  RowShapeCache shapes;
  std::unique_ptr<TableSelection> selection;
  bool recovered = false;
  bool failed = false;
  unsigned inject_count = 1;
  bool pipeline = false;
  bool commit_pending = false;
  bool accumulate = false;
  uint64_t accumulate_bytes = 0;
  uint64_t generation = 0;
  uint64_t open_first = 0, open_batches = 0, open_bytes = 0;
  // Input batches of the flush that is with the committer. The committed and failed counters are
  // updated from Collect(), where the outcome of that flush is known.
  uint64_t pending_batches = 0;
  Checkpoint staged, pending_checkpoint, open_target;
  std::atomic<uint64_t> position_writes{PositionCompactWrites() - 1};
  uint64_t published_committer_checkpoint_us = committer_checkpoint_us_total.load();
  uint64_t published_committer_commit_us = committer_commit_us_total.load();
  uint64_t published_committer_clear_us = committer_clear_us_total.load();
  uint64_t published_commits = commit_calls_total.load();
  uint64_t published_commit_failures = commit_failures_total.load();
  FlushCounters flushes;
  std::unique_ptr<Worker> committer;
  std::vector<std::unique_ptr<Worker>> workers;
  bool inject_pending = false;
  std::vector<Effects> inflight_effects;
  std::vector<std::pair<size_t, size_t>> inflight_slices;
  std::vector<unsigned char> inflight_native;
  std::vector<size_t> inflight_offsets;
  uint64_t inflight_batch = 0, inflight_total = 0;
  Checkpoint inflight_target;
  std::chrono::steady_clock::time_point inflight_submitted;

  ~Impl()
  {
    workers.clear();
    committer.reset();
    if (inject_count > 1 || pipeline)
    {
      std::string error;
      EngineStage::ClearAll(error);
    }
  }

  std::string TableFilter(const std::string &db, const std::string &table)
  {
    return "TABLE_SCHEMA=" + Hex(db) + " AND TABLE_NAME=" + Hex(table);
  }
  void Validate(const std::string &db, const std::string &table, bool primary = true)
  {
    Quote(table);
    auto filter = TableFilter(db, table);
    auto rows = Sql("SELECT ENGINE FROM information_schema.TABLES WHERE " + filter, 1);
    Require(rows.size() == 1 && IsDuckdb(rows[0][0]), "target table must use DuckDB");
    if (!primary) return;
    rows = Sql("SELECT COUNT(*) FROM information_schema.STATISTICS WHERE " + filter +
               " AND INDEX_NAME='PRIMARY'", 1);
    Require(rows.size() == 1 && Number(rows[0][0]) > 0, "target table requires a primary key");
  }
  void Init(const std::string &db, const std::string &name, const std::string &binding,
            const std::string &file, uint64_t position, const TableSelection *filter,
            unsigned inject_requested, bool pipeline_requested)
  {
    if (filter)
    {
      Require(db.empty(), "database and include_tables are mutually exclusive");
      selection = std::make_unique<TableSelection>(*filter);
    }
    else
    {
      Quote(db);
      for (unsigned char c : db)
        Require(c >= 32 && c <= 126 && c != '\\' && c != '/' && c != '.',
                "source database must use unambiguous ASCII identifiers");
      Require(db.back() != ' ' && db.rfind("#mysql50#", 0) != 0,
              "legacy source database aliases are unsupported");
      std::string lower = db;
      for (char &c : lower) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
      Require(lower != "mysql" && lower != "information_schema" && lower != "performance_schema" &&
              lower != "sys" && lower != "_duckdb_cdc", "reserved source database");
    }
    Require(!name.empty() && name.size() <= 255 && !binding.empty() && binding.size() <= 65536 &&
            file.size() <= 4096 && position >= 4, "invalid stream binding or position");
    database = db; stream = name; identity = binding;
    predicate = " WHERE `stream`=" + Hex(stream);
    Open();
    Sql("CREATE DATABASE IF NOT EXISTS `_duckdb_cdc`");
    Sql(std::string("CREATE TABLE IF NOT EXISTS ") + CP +
        " (`stream` VARBINARY(255) PRIMARY KEY, `identity` LONGBLOB NOT NULL,"
        " `source_database` VARBINARY(256) NOT NULL, `sequence` BIGINT UNSIGNED NOT NULL,"
        " `file` BLOB NOT NULL, `position` BIGINT UNSIGNED NOT NULL) ENGINE=DuckDB");
    Sql(std::string("CREATE TABLE IF NOT EXISTS ") + INTENT +
        " (`stream` VARBINARY(255) PRIMARY KEY, `sequence` BIGINT UNSIGNED NOT NULL,"
        " `file` BLOB NOT NULL, `position` BIGINT UNSIGNED NOT NULL,"
        " `ddl` LONGBLOB NOT NULL) ENGINE=DuckDB");
    Sql(std::string("CREATE TABLE IF NOT EXISTS ") + JOURNAL +
        " (`stream` VARBINARY(255) PRIMARY KEY, `sequence` BIGINT UNSIGNED NOT NULL,"
        " `file` BLOB NOT NULL, `position` BIGINT UNSIGNED NOT NULL, `ddl` LONGBLOB NOT NULL,"
        " `before_table` LONGBLOB NOT NULL, `before_new` LONGBLOB NOT NULL,"
        " `after_table` LONGBLOB NOT NULL, `after_new` LONGBLOB NOT NULL, `done` INT NOT NULL) ENGINE=DuckDB");
    Validate("_duckdb_cdc", "checkpoints");
    Validate("_duckdb_cdc", "ddl_intents");
    Validate("_duckdb_cdc", "ddl_recovery");
    Require(Sql(std::string("SELECT `stream` FROM ") + INTENT + " LIMIT 1", 1).empty(),
            "unresolved DDL intent from legacy format; manual catalog reconciliation required");
    auto rows = Sql(std::string("SELECT `identity`,`source_database`,`sequence`,`file`,`position` FROM ") +
               CP + predicate, 5);
    if (rows.empty())
    {
      Sql(std::string("INSERT INTO ") + CP + " VALUES (" + Hex(stream) + "," + Hex(identity) +
          "," + Hex(database) + ",0," + Hex(file) + "," + std::to_string(position) + ")");
      checkpoint = {0, file, position};
    }
    else
    {
      Require(rows.size() == 1 && rows[0][0] == identity && rows[0][1] == database,
              "stream identity or database mismatch");
      checkpoint = {Number(rows[0][2]), rows[0][3], Number(rows[0][4])};
    }
    Require(checkpoint.file.size() <= 4096 && checkpoint.position >= 4,
            "invalid stored checkpoint coordinates");
    inject_count = inject_requested;
    pipeline = pipeline_requested;
    staged = checkpoint;
    if (inject_count > 1 || pipeline) ClearStage();
    if (!selection) { Recover(); recovered = true; }
  }
  void CheckBinlog(const std::string &bytes)
  {
    Require(packet > 16 && bytes.size() <= ((packet - 16) / 4) * 3,
            "BINLOG exceeds target max_allowed_packet");
  }
  void Binlog(const std::string &bytes)
  {
    Duration duration{timings.injection_us};
    CheckBinlog(bytes);
    SendBinlog(bytes);
  }
  std::string PositionRow(const Checkpoint &at) const
  {
    return std::string("INSERT INTO ") + CP + " VALUES (" + Hex(stream) + "," + Hex(identity) + "," +
        Hex(database) + "," + std::to_string(at.sequence) + "," + Hex(at.file) + "," +
        std::to_string(at.position) + ")";
  }
  static void CompactPosition(std::atomic<uint64_t> &writes)
  {
    if (writes.fetch_add(1) + 1 < PositionCompactWrites()) return;
    char error[512] = {0};
    const int result = EngineApi()->compact_alone("_duckdb_cdc", "checkpoints", error, sizeof(error));
    if (result == DUCKDB_API_SKIPPED)
    {
      ++position_compaction_skips;
      writes = PositionCompactWrites() - kPositionCompactRetryWrites;
      return;
    }
    if (result == DUCKDB_API_OK)
      ++position_compactions;
    else
    {
      ++position_compaction_failures;
      WarnPositionCompaction(error);
    }
    writes = 0;
  }
  static void WritePosition(Link &link, const std::string &erase, const std::string &row)
  {
    link.Sql(erase);
    Require(mysql_affected_rows(link.mysql) == 1, "checkpoint row changed or disappeared");
    link.Sql(row);
    Require(mysql_affected_rows(link.mysql) == 1, "checkpoint row not written");
  }
  void Save(const SpoolRecord &record)
  {
    Duration duration{timings.checkpoint_us};
    Require(record.source_file.size() <= 4096 && record.source_position >= 4,
            "invalid checkpoint coordinates");
    WritePosition(*this, std::string("DELETE FROM ") + CP + predicate,
                  PositionRow({record.sequence, record.source_file, record.source_position}));
  }
  std::string Snapshot(const std::string &db, const std::string &table)
  {
    if (table.empty()) return {};
    const bool folded = selection && selection->CaseMode();
    auto lookup_db = db, lookup_table = table;
    if (folded)
      for (auto *name : {&lookup_db, &lookup_table})
        for (char &c : *name) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    auto filter = folded ? "LOWER(TABLE_SCHEMA)=" + Hex(lookup_db) +
                          " AND LOWER(TABLE_NAME)=" + Hex(lookup_table) : TableFilter(db, table);
    auto tables = Sql("SELECT TABLE_SCHEMA,TABLE_NAME,ENGINE FROM information_schema.TABLES WHERE " + filter, 3);
    Require(tables.empty() || (tables.size() == 1 && IsDuckdb(tables[0][2])),
            "DDL target table must use DuckDB");
    auto actual_db = tables.empty() ? db : tables[0][0];
    auto actual_table = tables.empty() ? table : tables[0][1];
    auto sql_rows = Sql("SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE " +
                        TableFilter(actual_db, actual_table) + " ORDER BY ORDINAL_POSITION", 1);
    auto *api = EngineApi();
    Require(api != nullptr, "DuckDB catalog API unavailable");
    std::vector<char> buffer;
    size_t required = 0;
    int status = DUCKDB_API_BUFFER_TOO_SMALL;
    for (unsigned attempt = 0; attempt < 3; ++attempt)
    {
      status = api->catalog_snapshot(lookup_db.c_str(), lookup_table.c_str(), folded,
                                    buffer.empty() ? nullptr : buffer.data(), buffer.size(), &required);
      if (status != DUCKDB_API_BUFFER_TOO_SMALL) break;
      Require(required > buffer.size() && required <= buffer.max_size(),
              "invalid DuckDB catalog buffer size");
      buffer.resize(required);
    }
    Require(status == DUCKDB_API_OK && required <= buffer.size(),
            "DuckDB catalog snapshot failed");
    std::string providerpayload(buffer.begin(), buffer.begin() + required);
    size_t offset = 0, fields = 0;
    while (offset < providerpayload.size())
    {
      auto colon = providerpayload.find(':', offset);
      Require(colon != std::string::npos, "invalid DuckDB catalog cell length");
      auto length = Number(providerpayload.substr(offset, colon - offset));
      offset = colon + 1;
      Require(length > 0 && length <= providerpayload.size() - offset,
              "invalid DuckDB catalog cell bounds");
      Require(providerpayload[offset] == 'V' ||
              (length == 1 && providerpayload[offset] == 'N'), "invalid DuckDB catalog cell");
      Require(fields / 4 < sql_rows.size(), "DDL catalog mismatch");
      if (fields % 4 == 0)
        Require(providerpayload.compare(offset, static_cast<size_t>(length),
                                        "V" + sql_rows[fields / 4][0]) == 0,
                "DDL column catalog mismatch");
      offset += static_cast<size_t>(length);
      ++fields;
    }
    Require(fields % 4 == 0 && fields / 4 == sql_rows.size() &&
            (tables.empty() ? sql_rows.empty() : !sql_rows.empty()), "DDL catalog mismatch");
    std::string snapshot = providerpayload;
    if (tables.empty()) return {};
    auto definition = Sql("SHOW CREATE TABLE " + Quote(actual_db) + "." + Quote(actual_table), 2);
    Require(definition.size() == 1, "missing table definition");
    Cell(snapshot, SchemaDefinition(definition[0][1], actual_table));
    return snapshot;
  }
  void VerifyDdl(const DdlPlan &plan, const std::string &current, const std::string &current_new)
  {
    bool old_exists = plan.operation != "DROP" && plan.operation != "RENAME";
    Require(old_exists == !current.empty(), "DDL table presence mismatch");
    Require(plan.new_table.empty() == current_new.empty(), "DDL destination presence mismatch");
  }
  void Commit()
  {
    Duration duration{timings.commit_us};
    try
    {
      Sql("COMMIT");
    }
    catch (...)
    {
      commit_failures_total.fetch_add(1, std::memory_order_relaxed);
      throw;
    }
    commit_calls_total.fetch_add(1, std::memory_order_relaxed);
  }
  void FinishDdl(const SpoolRecord &record)
  {
    Sql("BEGIN");
    ++position_writes;
    Save(record);
    Sql(std::string("DELETE FROM ") + JOURNAL + predicate);
    Commit();
    checkpoint = {record.sequence, record.source_file, record.source_position};
    staged = checkpoint;
    validated.clear();
    checked.clear();
    native.Forget();
  }
  void ExecuteDdl(const DdlPlan &plan, const SpoolRecord &record)
  {
    Sql(plan.sql);
    auto after = Snapshot(plan.database, plan.table);
    auto after_new = Snapshot(plan.new_database, plan.new_table);
    VerifyDdl(plan, after, after_new);
    Sql(std::string("UPDATE ") + JOURNAL + " SET `after_table`=" + Hex(after) +
        ",`after_new`=" + Hex(after_new) + ",`done`=1" + predicate);
    Require(mysql_affected_rows(mysql) == 1, "DDL journal row changed or disappeared");
    FinishDdl(record);
  }
  void Recover()
  {
    auto owners = Sql(std::string("SELECT `stream` FROM ") + JOURNAL, 1);
    Require(owners.empty() || (owners.size() == 1 && owners[0][0] == stream),
            "DDL journal belongs to another stream");
    auto rows = Sql(std::string("SELECT `sequence`,`file`,`position`,`ddl`,`before_table`,"
        "`before_new`,`after_table`,`after_new`,`done` FROM ") + JOURNAL + predicate, 9);
    if (rows.empty()) return;
    const auto &row = rows.front();
    SpoolRecord record{Number(row[0]), row[1], Number(row[2]), {}};
    Require(checkpoint.sequence != std::numeric_limits<uint64_t>::max() &&
            record.sequence == checkpoint.sequence + 1 && (row[8] == "0" || row[8] == "1"),
            "DDL journal checkpoint mismatch");
    auto plan = selection ? PlanFilteredDdl(row[3], "", *selection) : PlanDdl(row[3], database, database);
    Require(plan.selected, "DDL journal outside table selection");
    Require(plan.sql == row[3], "noncanonical DDL journal");
    auto current = Snapshot(plan.database, plan.table);
    auto current_new = Snapshot(plan.new_database, plan.new_table);
    auto action = RecoveryAction(plan.operation, row[8] == "1", row[4], row[5],
                                 row[6], row[7], current, current_new);
    if (action == DdlRecoveryAction::Execute) ExecuteDdl(plan, record);
    else
    {
      VerifyDdl(plan, current, current_new);
      FinishDdl(record);
    }
  }
  void Ddl(const SpoolRecord &record, const Effects &effects)
  {
    Duration duration{timings.ddl_us};
    auto plan = selection ? PlanFilteredDdl(effects.ddl.query, effects.ddl.database, *selection) :
                            PlanDdl(effects.ddl.query, effects.ddl.database, database);
    if (!plan.selected)
    {
      Sql("BEGIN");
      ++position_writes;
      Save(record);
      Commit();
      checkpoint = {record.sequence, record.source_file, record.source_position};
      staged = checkpoint;
      return;
    }
    auto before = Snapshot(plan.database, plan.table);
    auto before_new = Snapshot(plan.new_database, plan.new_table);
    if (plan.operation != "CREATE" && plan.operation != "DROP")
      Require(!before.empty(), "DDL target table is missing");
    Require(before_new.empty(), "DDL destination already exists");
    Sql(std::string("INSERT INTO ") + JOURNAL + " VALUES (" + Hex(stream) + "," +
        std::to_string(record.sequence) + "," + Hex(record.source_file) + "," +
        std::to_string(record.source_position) + "," + Hex(plan.sql) + "," + Hex(before) +
        "," + Hex(before_new) + ",X'',X'',0)");
    ExecuteDdl(plan, record);
  }
  void DescribeNative(const std::string &db, const std::string &table)
  {
    NativeTableMeta meta;
    meta.database = db;
    meta.table = table;
    auto filter = TableFilter(db, table);
    auto keys = Sql("SELECT COLUMN_NAME FROM information_schema.STATISTICS WHERE " + filter +
                    " AND INDEX_NAME='PRIMARY'", 1);
    auto columns = Sql("SELECT COLUMN_NAME, COALESCE(CHARACTER_SET_NAME,''), COLUMN_TYPE "
                       "FROM information_schema.COLUMNS WHERE " + filter + " ORDER BY ORDINAL_POSITION", 3);
    for (const auto &row : columns)
    {
      NativeColumn column;
      column.name = row[0];
      column.charset = row[1];
      column.is_unsigned = row[2].find("unsigned") != std::string::npos;
      for (const auto &key : keys)
        if (key[0] == column.name) column.primary = true;
      meta.columns.push_back(std::move(column));
    }
    native.Describe(std::move(meta));
  }
  void ClearStage()
  {
    std::string error;
    if (EngineStage::ClearAll(error))
      throw std::runtime_error("CDC applier: stage cleanup failed: " + error);
  }
  // The only place where a flush stops being in flight. The committer runs asynchronously, so the
  // outcome of a flush is known here and nowhere else: a flush counts as committed only when its
  // COMMIT returned and the stage was released, and it counts as failed once, here, whoever
  // collects it (Poll, Settle, Quiesce).
  void Collect()
  {
    if (!commit_pending) return;
    std::exception_ptr failure;
    {
      Duration duration{timings.wait_committer_us};
      failure = committer->Wait();
    }
    commit_pending = false;
    if (failure)
    {
      flushes.Fail();
      std::rethrow_exception(failure);
    }
    flushes.Commit(pending_batches);
    checkpoint = pending_checkpoint;
  }
  void Launch()
  {
    const uint64_t first = open_first, last = generation;
    const std::string erase = std::string("DELETE FROM ") + CP + predicate;
    const std::string row = PositionRow(open_target);
    const uint64_t batches = open_batches, target = open_target.sequence;
    auto *writes = &position_writes;
    auto finish = [erase, row, first, last, batches, target, writes](Link &link) {
      struct PhaseReset
      {
        ~PhaseReset() { committer_phase = "IDLE"; }
      } phase_reset;
      committer_batches = batches;
      committer_target = target;
      const auto flush_started = std::chrono::steady_clock::now();
      auto elapsed_us = [](std::chrono::steady_clock::time_point since) {
        return uint64_t(std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now() - since).count());
      };
      committer_phase = "FLUSHING";
      CompactPosition(*writes);
      link.Sql("BEGIN");
      EngineStage::RequestMerge(first, last);
      try
      {
        WritePosition(link, erase, row);
      }
      catch (...)
      {
        committer_checkpoint_us_total+= elapsed_us(flush_started);
        uint64_t ignored_first, ignored_last;
        EngineStage::TakeMerge(ignored_first, ignored_last);
        throw;
      }
      committer_checkpoint_us_total+= elapsed_us(flush_started);
      committer_phase = "COMMITTING";
      const auto commit_started = std::chrono::steady_clock::now();
      try
      {
        CommitHook();
        link.Sql("COMMIT");
      }
      catch (...)
      {
        commit_failures_total.fetch_add(1, std::memory_order_relaxed);
        uint64_t ignored_first, ignored_last;
        EngineStage::TakeMerge(ignored_first, ignored_last);
        throw;
      }
      commit_calls_total.fetch_add(1, std::memory_order_relaxed);
      committer_commit_us_total+= elapsed_us(commit_started);
      committer_phase = "CLEARING";
      std::string error;
      const auto clear_started = std::chrono::steady_clock::now();
      bool failed = EngineStage::Clear(first, last, error);
      committer_clear_us_total+= elapsed_us(clear_started);
      if (failed)
        throw std::runtime_error("CDC applier: stage cleanup failed: " + error);
    };
    // Sent, not committed: the flush is counted when Collect() sees the outcome. The batches that
    // went into it are remembered for the same reason.
    flushes.Submit(open_batches);
    pending_batches = open_batches;
    pending_checkpoint = open_target;
    open_batches = 0;
    open_bytes = 0;
    commit_pending = true;
    committer->Submit(finish);
  }
  void Poll()
  {
    if (inject_pending && !InjectBusy()) JoinInject();
    if (inject_pending) return;
    if (commit_pending && committer->Busy()) return;
    Collect();
    if (!open_batches) return;
    Launch();
    if (!pipeline) Collect();
  }
  void Settle()
  {
    FinishInject();
    Collect();
    if (!open_batches) return;
    Launch();
    Collect();
  }
  // No Launch() and no FinishInject(): the flush of whatever is still open belongs to the next
  // start, which replays its records from the spool. This only waits for work that was already
  // sent.
  void Quiesce()
  {
    std::exception_ptr failure;
    if (inject_pending)
    {
      try { JoinInject(); }
      catch (...) { failure = std::current_exception(); }
    }
    if (commit_pending)
    {
      try { Collect(); }
      catch (...)
      {
        auto error = std::current_exception();
        if (!failure || (LockFailure(failure) && !LockFailure(error))) failure = error;
      }
    }
    if (failure) std::rethrow_exception(failure);
  }
  bool InjectBusy()
  {
    for (size_t w = 0; w < inflight_slices.size(); ++w)
      if (workers[w]->Busy()) return true;
    return false;
  }
  // Joins the slices that are already running. The phase is measured around the workers, not
  // around the entry: the wall time runs from the submit to the last worker finishing, and the
  // wait is the part of it this thread spent blocked in Worker::Wait(). Whatever the workers did
  // while this thread was decoding the next batch is therefore inside the phase and outside the
  // wait, instead of the wait being reported as the whole phase.
  void JoinInject()
  {
    inject_pending = false;
    const auto wait_started = std::chrono::steady_clock::now();
    {
      std::exception_ptr failure;
      for (size_t w = 0; w < inflight_slices.size(); ++w)
      {
        auto error = workers[w]->Wait();
        if (error && (!failure || (LockFailure(failure) && !LockFailure(error)))) failure = error;
      }
      // The measurements belong to the phase whether or not a slice was accepted: the time was
      // spent either way, and a failed phase that reports nothing hides the cost of the failure.
      std::vector<InjectionWorker> measured;
      measured.reserve(inflight_slices.size());
      for (size_t w = 0; w < inflight_slices.size(); ++w)
        measured.push_back({workers[w]->LastBusyUs(), workers[w]->LastCpuUs()});
      const auto done = std::chrono::steady_clock::now();
      timings.AddInjection(InjectionFromWorkers(
          uint64_t(std::chrono::duration_cast<std::chrono::microseconds>(
              done - inflight_submitted).count()),
          uint64_t(std::chrono::duration_cast<std::chrono::microseconds>(
              done - wait_started).count()),
          measured));
      if (failure) std::rethrow_exception(failure);
    }
    if (!committer) committer = std::make_unique<Worker>();
    if (!open_batches) open_first = inflight_batch;
    ++open_batches;
    open_bytes += inflight_total;
    open_target = inflight_target;
    inflight_effects.clear();
    inflight_slices.clear();
  }
  void FinishInject()
  {
    if (inject_pending) JoinInject();
    if (!open_batches) return;
    if (accumulate && pipeline && commit_pending && committer->Busy() && open_bytes < accumulate_bytes) return;
    Collect();
    Launch();
    // Without the pipeline the commit runs right here, and the committer worker times its own
    // flush and COMMIT. Wrapping the wait in another Duration would count both twice: once as
    // checkpoint_us for the whole wait and again as the committer's two parts.
    if (!pipeline) Collect();
  }
  void ApplyStaged(const std::vector<SpoolRecord> &records, size_t end,
                   std::vector<Effects> &&batch_effects)
  {
    FinishInject();
    inflight_effects = std::move(batch_effects);
    const auto &effects = inflight_effects;
    const std::string &format = effects.front().format;
    const uint64_t budget = ((packet - 16) / 4) * 3;
    const uint64_t batch = ++generation;
    uint64_t total = 0;
    for (const auto &effect : effects)
      for (const auto &statement : effect.statements) total += statement.size();
    timings.staged_statement_bytes+= total;
    while (workers.size() < inject_count) workers.push_back(std::make_unique<Worker>());
    auto &slices = inflight_slices;
    slices.clear();
    const uint64_t share = total / inject_count + 1;
    size_t first = 0;
    uint64_t filled = 0;
    for (size_t i = 0; i < effects.size(); ++i)
    {
      for (const auto &statement : effects[i].statements) filled += statement.size();
      if (filled >= share && slices.size() + 1 < inject_count)
      {
        slices.emplace_back(first, i + 1);
        first = i + 1;
        filled = 0;
      }
    }
    if (first < effects.size()) slices.emplace_back(first, effects.size());
    inflight_offsets.assign(1, 0);
    for (const auto &effect : effects) inflight_offsets.push_back(inflight_offsets.back() + effect.statements.size());
    inflight_native.assign(inflight_offsets.back(), 0);
    if (native_decode.load(std::memory_order_relaxed))
    {
      std::string reason;
      const bool all = native.Prepare(effects, static_cast<unsigned char>(format[format.size() - 5]) == 1,
                                      inflight_native, reason);
      ++(all ? native_batches : native_fallbacks);
    }
    const SpoolRecord &last = records[end - 1];
    Require(last.source_file.size() <= 4096 && last.source_position >= 4,
            "invalid checkpoint coordinates");
    inflight_batch = batch;
    inflight_total = total;
    inflight_target = {last.sequence, last.source_file, last.source_position};
    inject_pending = true;
    inflight_submitted = std::chrono::steady_clock::now();
    {
      for (size_t w = 0; w < slices.size(); ++w)
        workers[w]->Submit([this, &effects, &format, &slices, budget, batch, w](Link &link) {
          const unsigned char *native_flags = inflight_native.data() + inflight_offsets[slices[w].first];
          bool any_native = false, any_fallback = false;
          for (size_t i = 0; i < inflight_offsets[slices[w].second] - inflight_offsets[slices[w].first]; ++i)
            (native_flags[i] ? any_native : any_fallback) = true;
          if (any_native)
            native.Inject(effects, slices[w].first, slices[w].second, native_flags, static_cast<unsigned>(w),
                          (uint64_t(w) + 1) << 40, batch);
          if (!any_fallback) return;
          struct StageScope
          {
            ~StageScope() { EngineStage::SetWorker(false, 0, 0, 0); }
          } scope;
          EngineStage::SetWorker(true, static_cast<unsigned>(w), (uint64_t(w) + 1) << 40, batch);
          link.SendBinlog(format);
          link.Sql("BEGIN");
          std::string chunk;
          size_t index = 0;
          for (size_t i = slices[w].first; i < slices[w].second; ++i)
            for (const auto &statement : effects[i].statements)
            {
              if (native_flags[index++]) continue;
              if (statement.size() > budget - chunk.size())
              {
                link.SendBinlog(chunk);
                chunk.clear();
              }
              chunk += statement;
            }
          if (!chunk.empty()) link.SendBinlog(chunk);
          link.Sql("COMMIT");
        });
    }
    staged = inflight_target;
  }
  size_t Apply(const std::vector<SpoolRecord> &records)
  {
    Require(!failed, "applier failed; reopen and reconcile any DDL intent");
    Require(recovered, "applier recovery has not completed");
    const bool staging = inject_count > 1 || pipeline;
    const uint64_t done = staging ? staged.sequence : checkpoint.sequence;
    size_t begin = 0;
    while (begin < records.size() && records[begin].sequence <= done) ++begin;
    if (begin == records.size()) return begin;
    uint64_t next = done;
    std::vector<Effects> effects;
    std::string format;
    size_t end = begin;
    RowShapeCache *single_pass = count_single_pass.load(std::memory_order_relaxed) ? &shapes : nullptr;
    if (single_pass) ++timings.count_single_pass_runs;
    const bool once = known_once.load(std::memory_order_relaxed);
    for (; end < records.size(); ++end)
    {
      const auto &record = records[end];
      Require(next != std::numeric_limits<uint64_t>::max() && record.sequence == next + 1,
              "nonconsecutive spool sequence");
      Require(record.source_file.size() <= 4096 && record.source_position >= 4,
              "invalid checkpoint coordinates");
      Effects effect;
      {
        Duration duration{timings.decode_us};
        effect = DecodeEffects(record.payload, database, selection.get(), single_pass);
      }
      Require(!selection || effect.transaction_end || record.payload == effect.format,
              "incomplete filtered transaction payload");
      Require(!selection || static_cast<unsigned char>(effect.format[effect.format.size() - 5]) == 1,
              "table selection requires CRC32 events");
      if (!effect.ddl.query.empty())
      {
        if (end != begin) break;
        Require(!effect.rollback, "DDL with rollback is unsupported");
        Settle();
        Ddl(record, effect);
        checkpoint = {record.sequence, record.source_file, record.source_position};
        staged = checkpoint;
        return end + 1;
      }
      auto key = FormatKey(effect.format);
      if (!effects.empty() && key != format) break;
      timings.row_events+= effect.rows.images;
      timings.row_changes+= effect.rows.changes;
      timings.row_events_unknown+= effect.rows.unknown;
      format = std::move(key);
      CheckBinlog(effect.format);
      for (const auto &statement : effect.statements) CheckBinlog(statement);
      if (once)
      {
        const bool native_on = native_decode.load(std::memory_order_relaxed);
        for (const auto &table : effect.tables)
        {
          auto found = checked.find(table);
          if (found != checked.end()) ++timings.known_once_runs;
          if (found == checked.end())
          {
            auto key = std::make_pair(table.database, table.table);
            if (!validated.count(key)) { Validate(table.database, table.table); validated.insert(std::move(key)); }
            found = checked.emplace(table, false).first;
          }
          if (native_on && !found->second)
          {
            if (!native.Known(table.database, table.table)) DescribeNative(table.database, table.table);
            found->second = true;
          }
        }
      }
      else
        for (const auto &table : effect.tables)
        {
          auto key = std::make_pair(table.database, table.table);
          if (!validated.count(key)) { Validate(table.database, table.table); validated.insert(std::move(key)); }
          if (native_decode.load(std::memory_order_relaxed) && !native.Known(table.database, table.table))
            DescribeNative(table.database, table.table);
        }
      effects.push_back(std::move(effect));
      next = record.sequence;
    }
    if (inject_count > 1 || pipeline)
    {
      ApplyStaged(records, end, std::move(effects));
      return end;
    }
    CompactPosition(position_writes);
    Binlog(effects.front().format);
    Sql("BEGIN");
    std::string chunk;
    const uint64_t budget = ((packet - 16) / 4) * 3;
    for (const auto &effect : effects)
    {
      for (const auto &statement : effect.statements)
      {
        timings.staged_statement_bytes+= statement.size();
        if (statement.size() > budget - chunk.size())
        {
          Binlog(chunk);
          chunk.clear();
        }
        chunk += statement;
      }
    }
    if (!chunk.empty()) Binlog(chunk);
    Save(records[end - 1]);
    Commit();
    checkpoint = {records[end - 1].sequence, records[end - 1].source_file,
                  records[end - 1].source_position};
    return end;
  }
};

Applier::Applier(const std::string &database, const std::string &stream,
                 const std::string &identity, const std::string &initial_file,
                 uint64_t initial_position, const TableSelection *selection,
                 unsigned inject_workers, bool pipeline) : impl_(std::make_unique<Impl>())
{
  impl_->Init(database, stream, identity, initial_file, initial_position, selection,
              inject_workers ? inject_workers : 1, pipeline);
}
Applier::~Applier() = default;
Checkpoint Applier::Current() { return impl_->checkpoint; }
void Applier::SetNativeDecode(bool enabled) { native_decode.store(enabled); }
void Applier::SetCountSinglePass(bool enabled) { count_single_pass.store(enabled, std::memory_order_relaxed); }
void Applier::SetKnownOnce(bool enabled) { known_once.store(enabled, std::memory_order_relaxed); }
uint64_t Applier::NativeBatches() { return native_batches.load(); }
uint64_t Applier::NativeFallbacks() { return native_fallbacks.load(); }
uint64_t Applier::PositionCompactions() { return position_compactions.load(); }
uint64_t Applier::PositionCompactionSkips() { return position_compaction_skips.load(); }
uint64_t Applier::PositionCompactionFailures() { return position_compaction_failures.load(); }
Checkpoint Applier::Staged()
{
  return impl_->inject_count > 1 || impl_->pipeline ? impl_->staged : impl_->checkpoint;
}
void Applier::Settle()
{
  try { impl_->Settle(); }
  catch (...)
  {
    impl_->failed = true;
    throw;
  }
}
void Applier::Poll()
{
  try { impl_->Poll(); }
  catch (...)
  {
    impl_->failed = true;
    throw;
  }
}
void Applier::Quiesce()
{
  try { impl_->Quiesce(); }
  catch (...)
  {
    // A failed COMMIT leaves the local transaction open and the position at the last good flush:
    // the records stay in the spool and are replayed by the next start, but this applier must not
    // be used for anything else.
    impl_->failed = true;
    mysql_real_query(impl_->mysql, "ROLLBACK", 8);
    throw;
  }
}
void Applier::Accumulate(bool enabled, uint64_t bytes)
{
  impl_->accumulate = enabled;
  impl_->accumulate_bytes = bytes;
}
FlushCounters Applier::Flushes() const { return impl_->flushes; }
CommitterState CommitterNow()
{
  return {committer_phase.load(), committer_batches.load(), committer_target.load()};
}
ApplyTimings Applier::Timings()
{
  auto timings = impl_->timings;
  impl_->timings = {};
  // The committer thread owns the flush and the COMMIT in the staged modes; take the
  // difference of its running totals so that nothing is lost or counted twice.
  const auto flush_total = committer_checkpoint_us_total.load();
  const auto commit_total = committer_commit_us_total.load();
  const auto clear_total = committer_clear_us_total.load();
  const auto commits_total = commit_calls_total.load();
  const auto failures_total = commit_failures_total.load();
  timings.committer_checkpoint_us = flush_total - impl_->published_committer_checkpoint_us;
  timings.committer_commit_us = commit_total - impl_->published_committer_commit_us;
  timings.committer_clear_us = clear_total - impl_->published_committer_clear_us;
  timings.commits = commits_total - impl_->published_commits;
  timings.commit_failures = failures_total - impl_->published_commit_failures;
  impl_->published_committer_checkpoint_us = flush_total;
  impl_->published_committer_commit_us = commit_total;
  impl_->published_committer_clear_us = clear_total;
  impl_->published_commits = commits_total;
  impl_->published_commit_failures = failures_total;
  return timings;
}
void Applier::Recover()
{
  Require(!impl_->failed, "applier failed; reopen and reconcile any DDL intent");
  if (impl_->recovered) return;
  try
  {
    impl_->Recover();
    impl_->recovered = true;
  }
  catch (...)
  {
    impl_->failed = true;
    mysql_real_query(impl_->mysql, "ROLLBACK", 8);
    throw;
  }
}
size_t Applier::Apply(const std::vector<SpoolRecord> &records)
{
  try { return impl_->Apply(records); }
  catch (...)
  {
    impl_->failed = true;
    mysql_real_query(impl_->mysql, "ROLLBACK", 8);
    throw;
  }
}

}
